"""Video face recognition (issue #20): keyframe decoding, per-video ArcFace deduplication, Live Photo clip skipping,
faces.t timestamp storage, and person: search jumping straight to the detected moment in a video.

  uv run pytest tests/test_video_faces.py
"""
from __future__ import annotations

import hashlib
import json
import sqlite3
import sys
from fractions import Fraction
from pathlib import Path
from types import SimpleNamespace

import numpy as np
import pytest  # noqa: F401
from PIL import Image

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))
import browse  # noqa: E402
import catalog  # noqa: E402
import faces  # noqa: E402
import images  # noqa: E402
from core import schema  # noqa: E402


def _make_video(path: Path, seconds: float = 4.0, fps: int = 4) -> None:
    import av
    with av.open(str(path), "w") as out:
        stream = out.add_stream("mpeg4", rate=fps)
        stream.width = 160
        stream.height = 120
        stream.pix_fmt = "yuv420p"
        stream.time_base = Fraction(1, fps)
        for i in range(int(seconds * fps)):
            val = int(40 + (i * 12) % 180)
            arr = np.full((120, 160, 3), val, dtype=np.uint8)
            frame = av.VideoFrame.from_ndarray(arr, format="rgb24")
            frame.pts = i
            for pkt in stream.encode(frame):
                out.mux(pkt)
        for pkt in stream.encode():
            out.mux(pkt)


def _unit(seed: int, dim: int = 512) -> np.ndarray:
    rng = np.random.default_rng(seed)
    v = rng.standard_normal(dim).astype(np.float32)
    return v / np.linalg.norm(v)


def test_dedupe_video_faces_keeps_best_crop_per_person_in_chronological_order():
    v_alice = _unit(1)
    v_alice_2 = v_alice + 0.05 * _unit(2)
    v_alice_2 /= np.linalg.norm(v_alice_2)
    v_bob = _unit(3)
    crop = Image.new("RGB", (160, 160), (120, 120, 120))
    cands = [
        (1.0, 0.1, 0.1, 0.2, 0.2, 0.72, 60, v_alice, crop),       # lower-score Alice at 1.0s
        (3.5, 0.2, 0.1, 0.2, 0.2, 0.94, 140, v_alice_2, crop),    # sharper Alice at 3.5s -> should win
        (2.0, 0.5, 0.1, 0.2, 0.2, 0.88, 110, v_bob, crop),        # distinct Bob at 2.0s
    ]
    kept = faces.dedupe_video_faces(cands)
    assert len(kept) == 2
    assert [round(c[0], 1) for c in kept] == [2.0, 3.5]
    assert kept[0][5] == 0.88 and kept[1][5] == 0.94


def test_faces_cmd_run_scans_videos_skips_live_clips_and_sets_person_moment(tmp_path, monkeypatch):
    db = str(tmp_path / "estate.db")
    store = tmp_path / "store"
    cache = tmp_path / "cache"
    con = sqlite3.connect(db)
    schema.ensure(con, *schema.CATALOG_AREAS)

    vid_bytes_path = tmp_path / "sample.mp4"
    _make_video(vid_bytes_path, seconds=4.0)
    raw = vid_bytes_path.read_bytes()
    sha_vid = hashlib.sha256(raw).hexdigest()
    dest_vid = store / sha_vid[:2] / sha_vid[2:4] / f"{sha_vid}.mp4"
    dest_vid.parent.mkdir(parents=True, exist_ok=True)
    dest_vid.write_bytes(raw)

    # A second video paired as a Live Photo clip: must be skipped by faces.py run
    sha_clip = hashlib.sha256(raw + b"live").hexdigest()
    dest_clip = store / sha_clip[:2] / sha_clip[2:4] / f"{sha_clip}.mp4"
    dest_clip.parent.mkdir(parents=True, exist_ok=True)
    dest_clip.write_bytes(raw)

    img_vec = _unit(99, dim=768).astype(np.float16).tobytes()
    con.execute("INSERT INTO assets(sha256, ext, kind, size, taken_at, width, height) VALUES (?,?,?,?,?,?,?)",
                (sha_vid, ".mp4", "video", len(raw), "2026-06-01T12:00:00Z", 160, 120))
    con.execute("INSERT INTO assets(sha256, ext, kind, size, taken_at, width, height) VALUES (?,?,?,?,?,?,?)",
                (sha_clip, ".mp4", "video", len(raw), "2026-06-01T12:00:00Z", 160, 120))
    con.execute("INSERT INTO live_pairs(clip, still, how, paired_at) VALUES (?,?,?,?)",
                (sha_clip, "a" * 64, "id", "2026-06-01T12:00:00Z"))
    con.execute("INSERT INTO embeddings(sha256, model, dim, vec, error, created_at) VALUES (?,?,?,?,?,?)",
                (sha_vid, "google/siglip2-base-patch16-256", 768, img_vec, None, "2026-06-01T12:00:00Z"))
    con.executemany("INSERT INTO video_frames(sha256, model, t, vec) VALUES (?,?,?,?)", [
        (sha_vid, "google/siglip2-base-patch16-256", 0.5, img_vec),
        (sha_vid, "google/siglip2-base-patch16-256", 2.5, img_vec),
    ])
    con.commit()
    con.close()

    # Stub InsightFace Models so the test runs offline without downloading 280MB weights
    v_alice = _unit(10)
    call_n = {"n": 0}

    class FakeModels:
        device = "cpu"

        def __init__(self, threads, device="auto"):
            pass

        def detect(self, im):
            call_n["n"] += 1
            # Return Alice on both frames, with higher confidence on the second frame (2.5s)
            score = 0.70 if call_n["n"] == 1 else 0.95
            boxes = np.array([[20.0, 20.0, 100.0, 100.0]], dtype=np.float32)
            scores = np.array([score], dtype=np.float32)
            kps = np.zeros((1, 5, 2), dtype=np.float32)
            return boxes, scores, kps

        def aligned(self, im, kps):
            return Image.new("RGB", (112, 112))

        def embed(self, crops):
            return np.stack([v_alice for _ in crops])

    monkeypatch.setattr(faces, "Models", FakeModels)
    args = SimpleNamespace(db=db, store=str(store), cache=str(cache), workers=1,
                           after_rowid=None, threads=1, device="cpu", limit=0, no_videos=False)
    faces.cmd_run(args)

    con = sqlite3.connect(db)
    scanned = {r[0]: r[2] for r in con.execute("SELECT sha256, model, n FROM face_scans")}
    assert sha_vid in scanned and scanned[sha_vid] == 1       # deduplicated from 2 frames to 1 best crop
    assert sha_clip not in scanned                            # Live Photo clip skipped

    face_rows = con.execute("SELECT id, sha256, idx, score, t FROM faces WHERE sha256=?", (sha_vid,)).fetchall()
    assert len(face_rows) == 1
    fid, _, idx, sc, ft = face_rows[0]
    assert idx == 0 and sc == 0.95 and ft is not None and ft >= 2.0
    assert faces.crop_path(cache, sha_vid, 0).exists()

    # Name the detected video face "Alice" and verify catalog.load() + Browse person:Alice jumps to `at`
    con.execute("INSERT INTO persons(id, name, created_at) VALUES (1, 'Alice', '2026-06-01T12:00:00Z')")
    con.execute("UPDATE faces SET person_id=1, source='you' WHERE id=?", (fid,))
    con.commit()
    con.close()

    con = sqlite3.connect(db)
    cat = catalog.load(con, "google/siglip2-base-patch16-256", cache, cache)
    con.close()
    assert "Alice" in cat.meta[sha_vid]["people"]
    assert cat.person_moment(sha_vid, ["Alice"]) == round(float(ft), 1)

    live = catalog.Live(cat)
    b = browse.Browse(live, lambda q: np.zeros(768, dtype=np.float32), db, "google/siglip2-base-patch16-256",
                      tmp_path / "qlog.jsonl", 0.15, 0.25, 0.15)
    resp = b.handle("GET", "/api/search", {"person": ["Alice"]}, b"", {}, member=None)
    assert resp is not None and resp[0] == 200
    data = json.loads(resp[1])
    assert len(data["results"]) == 1
    assert data["results"][0]["sha"] == sha_vid
    assert data["results"][0]["at"] == round(float(ft), 1)

    # Typed person: substring filter (`q=person:ali`) also resolves to Alice and jumps to `at`
    resp_typed = b.handle("GET", "/api/search", {"q": ["person:ali"]}, b"", {}, member=None)
    assert resp_typed is not None and resp_typed[0] == 200
    data_typed = json.loads(resp_typed[1])
    assert [r["sha"] for r in data_typed["results"]] == [sha_vid]
    assert data_typed["results"][0]["at"] == round(float(ft), 1)

    # /api/moments returns video timestamps for local iOS person searches (both exact and substring)
    resp_m = b.handle("GET", "/api/moments", {"person": ["ali"]}, b"", {}, member=None)
    assert resp_m is not None and resp_m[0] == 200
    assert json.loads(resp_m[1])["moments"] == {sha_vid: round(float(ft), 1)}

    # /api/photos/<sha> includes chronological video moments and optional ?person= `at`
    resp_p = b.handle("GET", f"/api/photos/{sha_vid}", {"person": ["ali"]}, b"", {}, member=None)
    assert resp_p is not None and resp_p[0] == 200
    pdata = json.loads(resp_p[1])
    assert pdata["at"] == round(float(ft), 1)
    assert pdata["moments"] == [{"person": "Alice", "t": round(float(ft), 1)}]


def test_people_video_face_exposes_t_filters_sibling_boxes_and_serves_frame_preview(tmp_path):
    """People.photo() exposes `t` for video faces, returns only sibling faces from the same video frame,
    and Images GET /preview/<sha>?t=<sec> decodes and caches that exact video frame instead of the poster."""
    import io

    db = str(tmp_path / "estate.db")
    store = tmp_path / "store"
    cache = tmp_path / "cache"
    con = sqlite3.connect(db)
    schema.ensure(con, *schema.CATALOG_AREAS)

    vid_path = tmp_path / "clip.mp4"
    _make_video(vid_path, seconds=4.0, fps=4)
    raw = vid_path.read_bytes()
    sha_vid = hashlib.sha256(raw).hexdigest()
    dest = store / sha_vid[:2] / sha_vid[2:4] / f"{sha_vid}.mp4"
    dest.parent.mkdir(parents=True, exist_ok=True)
    dest.write_bytes(raw)

    img_vec = _unit(7, dim=768).astype(np.float16).tobytes()
    con.execute("INSERT INTO assets(sha256, ext, kind, size, taken_at, width, height) VALUES (?,?,?,?,?,?,?)",
                (sha_vid, ".mp4", "video", len(raw), "2026-06-01T12:00:00Z", 160, 120))
    con.execute("INSERT INTO embeddings(sha256, model, dim, vec, error, created_at) VALUES (?,?,?,?,?,?)",
                (sha_vid, "google/siglip2-base-patch16-256", 768, img_vec, None, "2026-06-01T12:00:00Z"))
    con.execute("INSERT INTO persons(id, name, created_at) VALUES (1, 'Matthew Lam', '2026-06-01T12:00:00Z')")
    v1 = _unit(11).astype(np.float16).tobytes()
    v2 = _unit(12).astype(np.float16).tobytes()
    v3 = _unit(13).astype(np.float16).tobytes()
    # Two faces at t=0.5s and one face at t=3.0s
    con.executemany(
        "INSERT INTO faces(id, sha256, idx, model, x, y, w, h, score, px, vec, person_id, source, t)"
        " VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
        [
            (101, sha_vid, 0, faces.MODEL, 0.1, 0.2, 0.2, 0.2, 0.9, 60, v1, 1, "you", 0.5),
            (102, sha_vid, 1, faces.MODEL, 0.6, 0.2, 0.2, 0.2, 0.85, 55, v2, None, None, 0.5),
            (103, sha_vid, 2, faces.MODEL, 0.7, 0.3, 0.2, 0.2, 0.92, 62, v3, 1, "auto", 3.0),
        ],
    )
    con.commit()

    people = faces.People(db, str(store), [cache])

    # Face 101 at t=0.5s sees only t=0.5s siblings (101, 102) — NOT face 103 from t=3.0s
    p_early = people.photo(101)
    assert p_early is not None
    assert p_early["face"]["t"] == 0.5
    assert sorted(f["id"] for f in p_early["faces"]) == [101, 102]

    # Face 103 at t=3.0s sees only t=3.0s (103) — NOT t=0.5s faces
    p_late = people.photo(103)
    assert p_late is not None
    assert p_late["face"]["t"] == 3.0
    assert [f["id"] for f in p_late["faces"]] == [103]

    # Images GET /preview/<sha>?t=3.0 returns the brighter t=3.0s frame instead of the darker poster frame
    cat = catalog.load(con, "google/siglip2-base-patch16-256", cache, cache)
    con.close()
    live = catalog.Live(cat)
    imgs = images.Images(live, store, cache, cache)

    r_poster = imgs.handle("GET", f"/preview/{sha_vid}", {}, None)
    r_frame = imgs.handle("GET", f"/preview/{sha_vid}", {"t": ["3.0"]}, None)
    assert r_poster is not None and r_poster[0] == 200
    assert r_frame is not None and r_frame[0] == 200
    mean_poster = float(np.asarray(Image.open(io.BytesIO(r_poster[1]))).mean())
    mean_frame = float(np.asarray(Image.open(io.BytesIO(r_frame[1]))).mean())
    assert abs(mean_frame - mean_poster) > 25.0, f"expected distinct frame at t=3.0s: poster={mean_poster}, frame={mean_frame}"
    assert (cache / "frames" / f"{sha_vid}_3.00.jpg").exists()
