"""OCR text extraction and search (issue #19): ocr.py helpers, resumable batch OCR + FTS5 reindex,
`text:` filter bypassing Hide Screenshots, privacy isolation, blended visual+OCR ranking, and MCP exposure.

  uv run pytest tests/test_ocr.py
"""
from __future__ import annotations

import hashlib
import json
import sqlite3
import sys
from pathlib import Path
from types import SimpleNamespace

import numpy as np
import pytest  # noqa: F401
from PIL import Image

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))
import browse  # noqa: E402
import catalog  # noqa: E402
import estate  # noqa: E402
import estate_mcp  # noqa: E402
import members  # noqa: E402
import ocr  # noqa: E402
import private  # noqa: E402
from core import schema  # noqa: E402


def _unit(seed: int, dim: int = 768) -> np.ndarray:
    rng = np.random.default_rng(seed)
    v = rng.standard_normal(dim).astype(np.float32)
    return v / np.linalg.norm(v)


def _write_jpg(path: Path, color: tuple[int, int, int]) -> bytes:
    path.parent.mkdir(parents=True, exist_ok=True)
    im = Image.new("RGB", (64, 64), color)
    im.save(path, format="JPEG")
    return path.read_bytes()


def test_fts_query_quotes_and_prefixes_cleanly():
    assert ocr.fts_query("Costco Wholesale") == '"costco" "wholesale"*'
    assert ocr.fts_query('  "Wi-Fi": $42.50! ') == '"wi" "fi" "42" "50"*'
    assert ocr.fts_query("   ---   ") == ""


def test_extract_lines_supports_rapidocr_v2():
    v2 = SimpleNamespace(
        txts=["COSTCO WHOLESALE", "  ", "Total $84.19", "blurry noise"],
        scores=[0.96, 0.99, 0.88, 0.31],
        boxes=[
            [[0, 0], [100, 0], [100, 20], [0, 20]],
            [[0, 0], [10, 0], [10, 10], [0, 10]],
            [[0, 30], [100, 30], [100, 50], [0, 50]],
            [[0, 60], [50, 60], [50, 70], [0, 70]],
        ],
    )
    lines, conf, area = ocr.extract_lines(v2, (200, 100), min_conf=0.5)
    assert lines == ["COSTCO WHOLESALE", "Total $84.19"]
    assert conf == pytest.approx(0.92, abs=1e-4)
    assert area == pytest.approx((2000 + 2000) / 20000, abs=1e-4)


def test_select_todo_screenshots_finds_xmp_phone_screenshot(tmp_path):
    con = sqlite3.connect(str(tmp_path / "estate.db"))
    schema.ensure(con, *schema.CATALOG_AREAS)
    sha_shot = "a" * 64
    sha_cam = "b" * 64
    for sha in (sha_shot, sha_cam):
        con.execute("INSERT INTO assets(sha256, ext, kind, size, width, height) VALUES (?,?,?,?,?,?)",
                    (sha, ".jpg", "image", 100, 1200, 900))
        con.execute("INSERT INTO exif(sha256, camera) VALUES (?,?)", (sha, "Apple iPhone 16"))
    con.execute("INSERT INTO occurrences(sha256, path, dir, filename) VALUES (?,?,?,?)",
                (sha_shot, "inbox/s.jpg", "inbox", "s.jpg"))
    con.execute("INSERT INTO occurrences(sha256, path, dir, filename) VALUES (?,?,?,?)",
                (sha_cam, "inbox/c.jpg", "inbox", "c.jpg"))
    con.execute("INSERT INTO xmp(dir, filename, data) VALUES (?,?,?)",
                ("inbox", "s.jpg.xmp", json.dumps({"keywords": ["screenshot"]})))
    con.commit()
    assert ocr.select_todo(con, screenshots_only=True) == [(sha_shot, ".jpg")]
    con.close()


def test_preview_or_store_prefers_cached_preview(tmp_path):
    store = tmp_path / "store"
    cache = tmp_path / "review"
    sha = "ab" + "cd" + "0" * 60
    fallback = store / "ab" / "cd" / f"{sha}.heic"
    assert ocr.preview_or_store(sha, ".heic", store, cache) == fallback
    preview = cache / "previews" / f"{sha}.jpg"
    preview.parent.mkdir(parents=True, exist_ok=True)
    preview.write_bytes(b"jpg")
    assert ocr.preview_or_store(sha, ".heic", store, cache) == preview


def test_ocr_run_and_browse_search_privacy_and_mcp(tmp_path, monkeypatch):
    db = str(tmp_path / "estate.db")
    store = tmp_path / "store"
    cache = tmp_path / "review"
    con = sqlite3.connect(db)
    schema.ensure(con, *schema.CATALOG_AREAS, "members")
    alice = members.add(con, "Alice", "alice@example.com", role="sysadmin", status="active").id
    bob = members.add(con, "Bob", "bob@example.com", status="active").id

    # 3 images:
    # 1) Receipt screenshot (PNG, no camera -> detected as screenshot) with "COSTCO WHOLESALE Total 84.19"
    # 2) Normal Canon DSLR photo with NO text in image (tests: EXIF camera "Canon" must NOT match text:canon)
    # 3) Private receipt held by Alice with "SECRET TAX RETURN 2026" (Bob must never find it)
    p_receipt = _write_jpg(tmp_path / "r.jpg", (240, 240, 240))
    p_canon = _write_jpg(tmp_path / "c.jpg", (40, 120, 180))
    p_secret = _write_jpg(tmp_path / "s.jpg", (250, 230, 200))
    sha_receipt = hashlib.sha256(p_receipt).hexdigest()
    sha_canon = hashlib.sha256(p_canon).hexdigest()
    sha_secret = hashlib.sha256(p_secret).hexdigest()

    for sha, ext, raw in [
        (sha_receipt, ".png", p_receipt),
        (sha_canon, ".jpg", p_canon),
        (sha_secret, ".png", p_secret),
    ]:
        # Put receipt in cached previews to verify cache fast-path; others in store
        if sha == sha_receipt:
            dest = cache / "previews" / f"{sha}.jpg"
        else:
            dest = store / sha[:2] / sha[2:4] / f"{sha}{ext}"
        dest.parent.mkdir(parents=True, exist_ok=True)
        dest.write_bytes(raw)

    model_name = "google/siglip2-base-patch16-256"
    v_receipt = _unit(1)
    v_canon = _unit(2)
    v_secret = _unit(3)

    con.executemany(
        "INSERT INTO assets(sha256, ext, kind, size, taken_at, width, height) VALUES (?,?,?,?,?,?,?)",
        [
            (sha_receipt, ".png", "image", len(p_receipt), "2026-06-01T12:00:00Z", 1170, 2532),
            (sha_canon, ".jpg", "image", len(p_canon), "2026-06-02T12:00:00Z", 4000, 3000),
            (sha_secret, ".png", "image", len(p_secret), "2026-06-03T12:00:00Z", 1170, 2532),
        ],
    )
    con.executemany(
        "INSERT INTO occurrences(sha256, source, dir, filename) VALUES (?,?,?,?)",
        [
            (sha_receipt, "iphone", "screenshots", "IMG_0001.PNG"),
            (sha_canon, "dslr", "vacations", "IMG_0002.JPG"),
            (sha_secret, "iphone", "screenshots", "IMG_0003.PNG"),
        ],
    )
    con.execute("INSERT INTO exif(sha256, camera) VALUES (?,?)", (sha_canon, "Canon EOS R5"))
    con.executemany(
        "INSERT INTO embeddings(sha256, model, dim, vec, error, created_at) VALUES (?,?,?,?,?,?)",
        [
            (sha_receipt, model_name, 768, v_receipt.astype(np.float16).tobytes(), None, "2026-06-01T12:00:00Z"),
            (sha_canon, model_name, 768, v_canon.astype(np.float16).tobytes(), None, "2026-06-02T12:00:00Z"),
            (sha_secret, model_name, 768, v_secret.astype(np.float16).tobytes(), None, "2026-06-03T12:00:00Z"),
        ],
    )
    private.record_sharer(con, sha_secret, alice, new=True, image=True, upload=True)
    private.change(con, alice, [sha_secret], private=True)
    con.commit()

    # Check --screenshots mode only selects the two screenshots, skipping the Canon photo
    shots_todo = ocr.select_todo(con, screenshots_only=True)
    assert {s for s, _ in shots_todo} == {sha_receipt, sha_secret}
    con.close()

    # Stub ocr.Engine so test runs offline with zero model download
    class FakeEngine:
        device = "cpu"

        def __init__(self, device="auto"):
            pass

        def run(self, arr):
            # Distinguish images by their RGB pixel fill color
            r, _, b = int(arr[0, 0, 0]), int(arr[0, 0, 1]), int(arr[0, 0, 2])
            if r > 220 and b > 220:
                return SimpleNamespace(
                    txts=["COSTCO WHOLESALE", "Kirkland Coffee $19.99", "TOTAL 84.19"],
                    scores=[0.95, 0.91, 0.93],
                    boxes=[[[0, 0], [60, 0], [60, 10], [0, 10]]] * 3,
                )
            if r > 220 and b < 220:
                return SimpleNamespace(
                    txts=["SECRET TAX RETURN 2026"],
                    scores=[0.97],
                    boxes=[[[0, 0], [60, 0], [60, 10], [0, 10]]],
                )
            return SimpleNamespace(txts=[], scores=[], boxes=[])

    monkeypatch.setattr(ocr, "Engine", FakeEngine)

    args = SimpleNamespace(
        db=db, store=str(store), cache=str(cache),
        after_rowid=None, screenshots=False, min_conf=0.5, device="cpu", limit=0,
    )
    ocr.cmd_run(args)

    # Resumability: all 3 images (including empty-text Canon photo) are marked scanned, so re-run is a no-op
    con = sqlite3.connect(db)
    assert ocr.select_todo(con) == []
    # Verify EXPLAIN QUERY PLAN for FTS5 MATCH uses virtual table index
    plan = con.execute("EXPLAIN QUERY PLAN SELECT sha256 FROM search WHERE search MATCH ?", ('"costco"*',)).fetchall()
    assert any("search" in str(row).lower() and "virtual table" in str(row).lower() for row in plan)

    # Load catalog + Browse
    priv_state = private.read(con, alice)
    cat = catalog.load(con, model_name, cache, cache)
    assert "COSTCO WHOLESALE" in cat.ocr[sha_receipt]
    assert sha_canon not in cat.ocr
    assert "SECRET TAX RETURN 2026" in cat.ocr[sha_secret]

    # Query vector orthogonal/low cosine to all embeddings so SigLIP2 alone would miss the receipt
    q_low = np.zeros(768, dtype=np.float32)

    def looks(c: catalog.Catalog, member: int | None):
        shared = np.array([not priv_state.refused(sha, member) for sha in c.shas], bool)
        return shared, np.zeros(c.N, bool), c.said_fav

    live = catalog.Live(cat, looks)
    b = browse.Browse(live, SimpleNamespace(text=lambda _: q_low), db, model_name, tmp_path / "q.jsonl", 0.08, 0.06, 0.04)

    # 1. text:costco and quoted "costco" / smart-quoted “costco” find receipt screenshot EVEN WITH shots=0
    for q_text in ("text:costco", '"costco"', "\u201ccostco\u201d"):
        st, body, *_ = b.handle("GET", "/api/search", {"q": [q_text], "shots": ["0"]}, {}, {}, member=bob)
        assert st == 200
        res = json.loads(body)
        assert [r["sha"] for r in res["results"]] == [sha_receipt], q_text
        assert "text:costco" in res["filters"], q_text

    # 2. text:canon does NOT match Canon DSLR photo whose EXIF camera is "Canon EOS R5"
    st, body, *_ = b.handle("GET", "/api/search", {"q": ["text:canon"], "shots": ["1"]}, {}, {}, member=bob)
    assert st == 200
    assert json.loads(body)["results"] == []

    # 3. Privacy isolation: Alice finds her private receipt via text:secret; Bob gets []
    st_a, body_a, *_ = b.handle("GET", "/api/search", {"q": ["text:secret"], "shots": ["0"]}, {}, {}, member=alice)
    assert st_a == 200 and [r["sha"] for r in json.loads(body_a)["results"]] == [sha_secret]
    st_b, body_b, *_ = b.handle("GET", "/api/search", {"q": ["text:secret"], "shots": ["0"]}, {}, {}, member=bob)
    assert st_b == 200 and json.loads(body_b)["results"] == []

    # 4. Unquoted free-text search falls back to OCR when visual similarity is below match_floor
    st_q, body_q, *_ = b.handle("GET", "/api/search", {"q": ["costco"], "shots": ["1"]}, {}, {}, member=bob)
    assert st_q == 200
    assert [r["sha"] for r in json.loads(body_q)["results"]] == [sha_receipt]

    # 5. GET /api/photos/<sha> and MCP browse.row() include "ocr"
    st_p, body_p, *_ = b.handle("GET", f"/api/photos/{sha_receipt}", {}, {}, {}, member=bob)
    assert st_p == 200
    assert "COSTCO WHOLESALE" in json.loads(body_p)["ocr"]
    row_mcp = b.row(sha_receipt, member=bob)
    assert row_mcp is not None and "COSTCO WHOLESALE" in row_mcp["ocr"]
    assert b.row(sha_secret, member=bob) is None

    # 6. MCP browse.find({"text": ...}) and estate_mcp schema exposure
    ids, scores = b.find({"text": "costco"}, member=bob)
    assert ids == [sha_receipt] and scores is None
    assert "text" in estate_mcp.FILTERS


def test_visual_first_ocr_and_life_stage_born_filter(tmp_path):
    """Unquoted visual searches must not be hijacked by incidental background OCR text (like 'baby' on a bookstore
    shelf), quoted '"baby"' explicitly finds OCR text, and person + life-stage words narrow by persons.born."""
    db = str(tmp_path / "estate.db")
    store = tmp_path / "store"
    cache = tmp_path / "cache"
    store.mkdir()
    cache.mkdir()

    con = sqlite3.connect(db)
    schema.ensure(con, *schema.CATALOG_AREAS, "members")
    model_name = "siglip2-test"
    sha_baby = "1" * 64
    sha_bookstore = "2" * 64

    v_baby = np.zeros(768, dtype=np.float32)
    v_baby[0] = 1.0
    v_book = np.zeros(768, dtype=np.float32)
    v_book[1] = 1.0

    for sha, taken, fname, vec in (
        (sha_baby, "2004-06-15T12:00:00Z", "IMG_0001.JPG", v_baby),
        (sha_bookstore, "2017-09-19T12:00:00Z", "IMG_5933.JPG", v_book),
    ):
        con.execute(
            "INSERT INTO assets(sha256, ext, kind, size, taken_at, width, height) VALUES (?, '.jpg', 'image', 1000, ?, 1600, 1200)",
            (sha, taken),
        )
        con.execute(
            "INSERT INTO occurrences(sha256, source, dir, filename) VALUES (?, 'iphone', 'photos', ?)",
            (sha, fname),
        )
        con.execute(
            "INSERT INTO embeddings(sha256, model, dim, vec, error, created_at) VALUES (?, ?, 768, ?, NULL, '2026-01-01T00:00:00Z')",
            (sha, model_name, vec.astype(np.float16).tobytes()),
        )

    # Person Matthew Lam born 2003-09 appears in both photos (2004 as baby, 2017 as teen in bookstore)
    con.execute("INSERT INTO persons (id, name, born, created_at) VALUES (1, 'Matthew Lam', '2003-09', '2026-01-01T00:00:00Z')")
    for sha in (sha_baby, sha_bookstore):
        con.execute(
            "INSERT INTO faces (sha256, idx, model, x, y, w, h, score, px, vec, person_id, source)"
            " VALUES (?, 0, 'test', 0.1, 0.1, 0.2, 0.2, 0.99, 100, ?, 1, 'you')",
            (sha, b"\x00" * 16),
        )

    # Bookstore photo has incidental OCR text containing "baby" (e.g. a book cover on a shelf)
    con.execute(
        "INSERT INTO tags (sha256, model, caption, data, created_at) VALUES (?, ?, ?, ?, '2026-01-01T00:00:00')",
        (sha_bookstore, ocr.MODEL, "what if?\nbaby owner's manual\nTHERMOFLAS", json.dumps({"lines": ["baby"], "conf": 0.9, "text_area": 0.03})),
    )
    estate.reindex(con, [sha_baby, sha_bookstore])
    con.commit()

    cat = catalog.load(con, model_name, cache, cache)
    assert cat.person_born == {"Matthew Lam": "2003-09"}
    live = catalog.Live(cat, lambda c, m: (np.ones(c.N, bool), np.zeros(c.N, bool), c.said_fav))

    # Visual query vector strongly matches sha_baby (cos=1.0), zero match to sha_bookstore (cos=0.0)
    def encode(text: str):
        if "baby" in text:
            return v_baby
        return v_book

    b = browse.Browse(live, SimpleNamespace(text=encode), db, model_name, tmp_path / "q.jsonl", 0.08, 0.06, 0.025)

    # 1. Unquoted "baby" (even without Matthew!) is visual-first: bookstore OCR hit must NOT hijack results
    st, body, *_ = b.handle("GET", "/api/search", {"q": ["baby"], "sort": ["best"]}, {}, {})
    assert st == 200
    assert [r["sha"] for r in json.loads(body)["results"]] == [sha_baby]

    # 2. Quoted '"baby"' explicitly finds text-in-photo (the bookstore photo!)
    st, body, *_ = b.handle("GET", "/api/search", {"q": ['"baby"']}, {}, {})
    assert st == 200
    res = json.loads(body)
    assert [r["sha"] for r in res["results"]] == [sha_bookstore]
    assert "text:baby" in res["filters"]

    # 3. "matthew baby" narrows by Matthew's birth date (2003-09 -> 2003-2005) AND strips "baby" from visual text
    st, body, *_ = b.handle("GET", "/api/search", {"q": ["matthew baby"]}, {}, {})
    assert st == 200
    res = json.loads(body)
    assert [r["sha"] for r in res["results"]] == [sha_baby]
    assert res["text"] == ""
    assert any(f.startswith("age:baby (2003-2005)") for f in res["filters"])

    # 4. "matthew teen" and "matthew as a teenager" narrow to 2016-2023 and strip life-stage + "as a" filler
    for q_teen in ("matthew teen", "matthew as a teenager"):
        st, body, *_ = b.handle("GET", "/api/search", {"q": [q_teen]}, {}, {})
        assert st == 200
        res = json.loads(body)
        assert [r["sha"] for r in res["results"]] == [sha_bookstore]
        assert res["text"] == ""
        assert any(f.startswith("age:teen (2016-2023)") for f in res["filters"])

    # 5. 'matthew "baby"' finds photos of Matthew containing the written word "baby" (the 2017 bookstore photo!)
    st, body, *_ = b.handle("GET", "/api/search", {"q": ['matthew "baby"']}, {}, {})
    assert st == 200
    assert [r["sha"] for r in json.loads(body)["results"]] == [sha_bookstore]


def test_multi_person_life_stage_per_event_and_mcp_tier(tmp_path):
    """Multi-person life-stage ('baby Ben and Carolyn') binds age:baby to Ben, strips 'baby' from visual text
    while preserving extra visual terms ('baby Ben beach'), supports native /api/search?per_event=, and maps
    quality >= 1000 sort keys to tier='top' + taste in MCP rows."""
    import estate_mcp

    db = str(tmp_path / "estate.db")
    cache = tmp_path / "cache"
    cache.mkdir()
    con = sqlite3.connect(db)
    schema.ensure(con, *schema.CATALOG_AREAS, "members")
    model_name = "siglip2-test"

    sha_ev1_a = "a" * 64
    sha_ev1_b = "b" * 64
    sha_ev2 = "c" * 64
    sha_teen = "d" * 64

    v_beach = np.zeros(768, dtype=np.float32)
    v_beach[0] = 1.0
    v_other = np.zeros(768, dtype=np.float32)
    v_other[1] = 1.0

    con.execute("INSERT INTO events (id, title, start_local, end_local, n) VALUES (10, 'First Day', '2006-01-01', '2006-01-01', 2)")
    con.execute("INSERT INTO events (id, title, start_local, end_local, n) VALUES (11, 'Summer Park', '2006-08-01', '2006-08-01', 1)")

    for sha, taken, ev_id, vec in (
        (sha_ev1_a, "2006-01-01T10:00:00Z", 10, v_beach),
        (sha_ev1_b, "2006-01-01T10:05:00Z", 10, v_other),
        (sha_ev2, "2006-08-01T12:00:00Z", 11, v_other),
        (sha_teen, "2019-06-01T12:00:00Z", None, v_other),
    ):
        con.execute(
            "INSERT INTO assets(sha256, ext, kind, size, taken_at, width, height) VALUES (?, '.jpg', 'image', 1000, ?, 1600, 1200)",
            (sha, taken),
        )
        if ev_id is not None:
            con.execute("INSERT INTO places(sha256, local_time, event_id) VALUES (?, ?, ?)", (sha, taken[:19], ev_id))
        con.execute("INSERT INTO occurrences(sha256, source, dir, filename) VALUES (?, 'iphone', 'p', ?)", (sha, f"{sha[:6]}.jpg"))
        con.execute(
            "INSERT INTO embeddings(sha256, model, dim, vec, error, created_at) VALUES (?, ?, 768, ?, NULL, '2026-01-01T00:00:00Z')",
            (sha, model_name, vec.astype(np.float16).tobytes()),
        )

    con.execute("INSERT INTO persons (id, name, born, created_at) VALUES (1, 'Ben Lam', '2005-12', '2026-01-01T00:00:00Z')")
    con.execute("INSERT INTO persons (id, name, born, created_at) VALUES (2, 'Carolyn Kerr', NULL, '2026-01-01T00:00:00Z')")
    for sha in (sha_ev1_a, sha_ev1_b, sha_ev2, sha_teen):
        for idx, pid in ((0, 1), (1, 2)):
            con.execute(
                "INSERT INTO faces (sha256, idx, model, x, y, w, h, score, px, vec, person_id, source)"
                " VALUES (?, ?, 'test', 0.1, 0.1, 0.2, 0.2, 0.99, 100, ?, ?, 'you')",
                (sha, idx, b"\x00" * 16, pid),
            )
    estate.reindex(con, [sha_ev1_a, sha_ev1_b, sha_ev2, sha_teen])
    con.commit()

    cat = catalog.load(con, model_name, cache, cache)
    # Give sha_ev1_a a top-tier (>1000) score and others < 5
    cat.score = np.array([1000.49 if s == sha_ev1_a else 4.5 for s in cat.shas], dtype=np.float64)
    cat.best = np.argsort(-cat.score)
    cat.rank = np.empty_like(cat.best)
    cat.rank[cat.best] = np.arange(len(cat.best))
    live = catalog.Live(cat, lambda c, m: (np.ones(c.N, bool), np.zeros(c.N, bool), c.said_fav))

    encode_calls: list[str] = []

    def encode(text: str):
        encode_calls.append(text)
        return v_beach if "beach" in text else v_other

    b = browse.Browse(live, SimpleNamespace(text=encode), db, model_name, tmp_path / "q.jsonl", 0.08, 0.06, 0.025)

    # 1. Multi-person life stage: 'baby Ben and Carolyn Kerr' narrows to 2005-2007 WITHOUT calling SigLIP!
    st, body, *_ = b.handle("GET", "/api/search", {"q": ["baby Ben and Carolyn Kerr"], "sort": ["best"]}, {}, {})
    assert st == 200
    res = json.loads(body)
    assert set(res["people"]) == {"Ben Lam", "Carolyn Kerr"}
    assert res["text"] == ""
    assert any(f.startswith("age:baby (2005-2007)") for f in res["filters"])
    assert [r["sha"] for r in res["results"]] == [sha_ev1_a, sha_ev1_b, sha_ev2]
    assert encode_calls == [], "consumed life-stage word must not trigger SigLIP text encoding"

    # 2. Native per_event=1 cap on /api/search leaves only 1 photo from event 10 + 1 from event 11
    st, body, *_ = b.handle("GET", "/api/search", {"q": ["baby Ben and Carolyn Kerr"], "sort": ["best"], "per_event": ["1"]}, {}, {})
    assert st == 200
    res = json.loads(body)
    assert [r["sha"] for r in res["results"]] == [sha_ev1_a, sha_ev2]
    assert res["matching"] == 2

    # 3. Extra visual words alongside life stage are preserved for SigLIP ('baby Ben beach')
    st, body, *_ = b.handle("GET", "/api/search", {"q": ["baby Ben beach"]}, {}, {})
    assert st == 200
    res = json.loads(body)
    assert res["text"] == "beach"
    assert [r["sha"] for r in res["results"]] == [sha_ev1_a]
    assert encode_calls == ["beach"]

    # 4. MCP rows map quality >= 1000 to tier='top' + taste (no confusing quality: 1000.49)
    facade = estate_mcp.AppFacade(
        find=b.find, row=b.row, faces=b.faces, overview=b.overview,
        changes=None, tasks=None, ask=None, stories=None, family=lambda: [], journal=None,
        ui_search=b.ui_search,
    )
    tools = estate_mcp.Tools(facade)
    mcp_res = tools.search({"search_bar": "baby Ben and Carolyn Kerr", "sort": "best", "per_event": 1}, estate_mcp.Caller())
    assert len(mcp_res["photos"]) == 2
    top_row = mcp_res["photos"][0]
    assert top_row["id"] == sha_ev1_a
    assert top_row.get("tier") == "top" and top_row.get("taste") == 0.49 and "quality" not in top_row
    assert "per_event=1" in mcp_res["view"]
