#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11,<3.14"
# dependencies = [
#   "rapidocr>=2.0",
#   "onnxruntime>=1.17; sys_platform != 'linux' or platform_machine != 'x86_64'",
#   "onnxruntime-gpu[cuda,cudnn]>=1.21; sys_platform == 'linux' and platform_machine == 'x86_64'",
#   "numpy", "pillow>=10.0", "pillow-heif>=0.18",
# ]
# ///
"""
ocr.py — extract text from photos (receipts, scans, documents, signs, screenshots) into `tags` and FTS5 `search` (#19).

  run     run OCR on images not scanned yet (resumable; reads cached 1600px previews first, falls back to --store)
  stats   how many images have been scanned and how many carry readable text

  uv run ocr.py --db /Volumes/estate/estate.db run --store /Volumes/estate/store --cache /Volumes/estate/review
  uv run ocr.py --db /Volumes/estate/estate.db run --store /Volumes/estate/store --screenshots
  uv run ocr.py --db /Volumes/estate/estate.db stats

Uses RapidOCR (PP-OCRv4/v5 via ONNX Runtime: CUDA on Linux with an NVIDIA GPU, CPU otherwise). Stores one row per
scanned image in `tags(model='ppocr-v5', caption=<joined lines>, data=<json {lines, conf, text_area}>)` — empty
caption marks an image scanned with no text so it is never rescanned — and updates the FTS5 `search` index via
`estate.reindex(con, shas)` on every committed batch.
"""
from __future__ import annotations

import argparse
import json
import re
import sqlite3
import time
from collections import deque
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
from itertools import islice
from pathlib import Path

from core import events, schema
from core.media import EMBED_SKIP_EXT as SKIP_EXT   # RAW: Pillow can't decode it

MODEL = "ppocr-v5"
SIDE = 1600           # matches images.py's cached previews (<cache>/previews/<sha>.jpg)
MIN_CONF = 0.5        # ignore low-confidence hallucinated lines
DEVICES = ("auto", "cuda", "cpu")
_TOKEN_RE = re.compile(r"[\w]+", re.UNICODE)


def now() -> str:
    return datetime.now(timezone.utc).isoformat(timespec="seconds")


def connect(db: str) -> sqlite3.Connection:
    con = sqlite3.connect(db, timeout=60)
    con.execute("PRAGMA journal_mode=WAL")
    con.execute("PRAGMA synchronous=NORMAL")
    schema.ensure(con, "catalog")
    return con


def fts_query(raw: str) -> str:
    """Turn arbitrary user text into a safe SQLite FTS5 MATCH expression (every word quoted, last word prefix-matched).
    Returns '' when there are no searchable word tokens."""
    toks = [t.lower() for t in _TOKEN_RE.findall(raw or "") if t]
    if not toks:
        return ""
    out = [f'"{t}"' for t in toks[:-1]]
    out.append(f'"{toks[-1]}"*')
    return " ".join(out)


def preview_or_store(sha: str, ext: str, store: Path, cache: Path | None) -> Path:
    """Prefer the already-decoded 1600px JPEG preview in --cache; fall back to the original in --store."""
    if cache is not None:
        p = cache / "previews" / f"{sha}.jpg"
        if p.exists():
            return p
    return store / sha[:2] / sha[2:4] / f"{sha}{ext}"


def _poly_area(pts) -> float:
    """Shoelace area of a 4-point quad [[x1,y1], ...]."""
    try:
        xs = [float(p[0]) for p in pts]
        ys = [float(p[1]) for p in pts]
        n = len(xs)
        if n < 3:
            return 0.0
        return 0.5 * abs(sum(xs[i] * ys[(i + 1) % n] - xs[(i + 1) % n] * ys[i] for i in range(n)))
    except Exception:
        return 0.0


def extract_lines(result, img_size: tuple[int, int], min_conf: float = MIN_CONF) -> tuple[list[str], float, float]:
    """Normalize RapidOCR v2 output (or list of (box, txt, score) tuples) into (lines, avg_conf, text_area_ratio)."""
    items: list[tuple] = []
    if result is None:
        return [], 0.0, 0.0
    if hasattr(result, "txts") and hasattr(result, "scores"):
        txts = result.txts or ()
        scores = result.scores or ()
        boxes = getattr(result, "boxes", None)
        if boxes is None:
            boxes = [None] * len(txts)
        items = list(zip(boxes, txts, scores))
    elif isinstance(result, (list, tuple)):
        # rapidocr_onnxruntime legacy returns (entries, elapse) where elapse may be a list of floats
        seq = result[0] if isinstance(result, tuple) and len(result) == 2 and isinstance(result[0], list) else result
        if isinstance(seq, list):
            for entry in seq:
                if isinstance(entry, (list, tuple)) and len(entry) >= 3:
                    items.append((entry[0], entry[1], entry[2]))

    lines: list[str] = []
    confs: list[float] = []
    area = 0.0
    for box, txt, sc in items:
        try:
            score = float(sc)
        except (TypeError, ValueError):
            continue
        cleaned = " ".join(str(txt or "").split())
        if not cleaned or score < min_conf:
            continue
        lines.append(cleaned)
        confs.append(score)
        if box is not None:
            area += _poly_area(box)
    total_px = max(1.0, float(img_size[0] * img_size[1]))
    avg_conf = round(sum(confs) / len(confs), 4) if confs else 0.0
    area_ratio = round(min(1.0, area / total_px), 4) if lines else 0.0
    return lines, avg_conf, area_ratio


class Engine:
    """Thin wrapper over RapidOCR (PP-OCRv4/v5 on ONNX Runtime)."""

    def __init__(self, device: str = "auto"):
        import onnxruntime as ort   # pyright: ignore[reportMissingImports]
        from rapidocr import RapidOCR   # pyright: ignore[reportMissingImports]
        ort.set_default_logger_severity(3)
        avail = ort.get_available_providers()
        use_cuda = device != "cpu" and "CUDAExecutionProvider" in avail
        if device == "cuda" and not use_cuda:
            raise RuntimeError("onnxruntime has no CUDAExecutionProvider (install onnxruntime-gpu)")
        if use_cuda and hasattr(ort, "preload_dlls"):
            ort.preload_dlls()
        params: dict[str, object] = {
            "EngineConfig.onnxruntime.use_cuda": use_cuda,
            "Global.use_cls": False,         # _load_rgb already applies ImageOps.exif_transpose upright
            "Global.log_level": "error",     # silence per-image "The text detection result is empty" warnings
            "Det.limit_side_len": 960,
        }
        if use_cuda:
            # Avoid cuDNN exhaustive conv benchmarking on every varying image/crop aspect ratio
            params["EngineConfig.onnxruntime.cuda_ep_cfg.cudnn_conv_algo_search"] = "HEURISTIC"
        try:
            self.ocr = RapidOCR(params=params)
        except TypeError:
            self.ocr = RapidOCR()
        self.device = "cuda" if use_cuda else "cpu"

    def run(self, img_rgb):
        return self.ocr(img_rgb)


_PIL_READY = False


def _ensure_pil() -> None:
    global _PIL_READY
    if _PIL_READY:
        return
    from PIL import Image
    try:
        import pillow_heif
        pillow_heif.register_heif_opener()
    except ImportError:
        pass
    Image.MAX_IMAGE_PIXELS = None
    _PIL_READY = True


def _load_rgb(path: Path):
    import numpy as np
    from PIL import Image, ImageOps
    _ensure_pil()
    with Image.open(path) as im:
        im = ImageOps.exif_transpose(im).convert("RGB")
        if max(im.size) > SIDE:
            im.thumbnail((SIDE, SIDE))
        return np.asarray(im), im.size


def _decode_one(job: tuple[str, Path]):
    """Decode one image for the bounded prefetch pool -> (sha, arr, size, err)."""
    sha, src = job
    try:
        arr, size = _load_rgb(src)
        return sha, arr, size, None
    except Exception as e:
        return sha, None, None, f"{type(e).__name__}: {e}"[:300]


def _prefetch(jobs: list[tuple[str, Path]], workers: int):
    """Yield decoded (sha, arr, size, err) in order using a bounded background thread pool so
    HEIC/JPEG decoding overlaps with GPU inference without piling decoded arrays in RAM."""
    if workers <= 1:
        for job in jobs:
            yield _decode_one(job)
        return
    _ensure_pil()
    ahead = max(4, 2 * workers)
    with ThreadPoolExecutor(max_workers=workers) as ex:
        it = iter(jobs)
        pending = deque(ex.submit(_decode_one, job) for job in islice(it, ahead))
        while pending:
            yield pending.popleft().result()
            for job in islice(it, 1):
                pending.append(ex.submit(_decode_one, job))


def select_todo(con: sqlite3.Connection, after_rowid: int | None = None,
                screenshots_only: bool = False, limit: int = 0) -> list[tuple[str, str]]:
    """Images not yet scanned by MODEL. When screenshots_only is True, restricts to likely screenshots/held items."""
    rows = con.execute(
        "SELECT a.sha256, a.ext, a.width, a.height, a.taken_at FROM assets a WHERE a.kind='image' AND a.rowid > ?"
        " AND NOT EXISTS (SELECT 1 FROM tags t WHERE t.sha256=a.sha256 AND t.model=?) ORDER BY a.sha256",
        (after_rowid or 0, MODEL),
    ).fetchall()
    rows = [r for r in rows if (r[1] or "").lower() not in SKIP_EXT]
    if not screenshots_only:
        return [(s, e) for s, e, *_ in rows][: limit or None]

    from catalog import is_screenshot
    held = set()
    try:
        held = {s for s, in con.execute("SELECT DISTINCT sha256 FROM private WHERE released_at IS NULL")}
    except sqlite3.OperationalError:
        pass
    phone_shots = set()
    try:
        phone_shots = {s for s, in con.execute("SELECT sha256 FROM xmp WHERE phone_screenshot=1")}
    except sqlite3.OperationalError:
        pass
    cameras = {}
    try:
        cameras = {s: c for s, c in con.execute("SELECT sha256, camera FROM exif WHERE camera IS NOT NULL")}
    except sqlite3.OperationalError:
        pass
    paths = {}
    for s, p in con.execute("SELECT sha256, dir || '/' || filename FROM occurrences"):
        paths.setdefault(s, p)

    out: list[tuple[str, str]] = []
    for sha, ext, w, h, _ in rows:
        if sha in held or sha in phone_shots or is_screenshot(
            {"ext": ext, "w": w, "h": h, "camera": cameras.get(sha), "path": paths.get(sha)}
        ):
            out.append((sha, ext))
            if limit and len(out) >= limit:
                break
    return out


def cmd_run(a) -> None:
    import estate
    con = connect(a.db)
    store = Path(a.store)
    cache = Path(a.cache) if a.cache else (Path(a.db).resolve().parent / "review")
    todo = select_todo(con, after_rowid=a.after_rowid, screenshots_only=a.screenshots, limit=a.limit)
    if a.after_rowid is None:
        done = con.execute("SELECT count(*) FROM tags WHERE model=?", (MODEL,)).fetchone()[0]
        with_text = con.execute("SELECT count(*) FROM tags WHERE model=? AND caption != ''", (MODEL,)).fetchone()[0]
        print(f"{MODEL}: {done} already scanned ({with_text} with text), {len(todo)} to do", flush=True)
    else:
        print(f"{MODEL}: {len(todo)} new images to scan", flush=True)
    events.emit_progress("ocr", 0, len(todo))
    if not todo:
        con.close()
        return

    workers = max(1, int(getattr(a, "workers", 4)))
    engine = Engine(device=a.device)
    print(f"ocr engine on {engine.device} ({workers} decode workers)", flush=True)
    jobs = [(sha, preview_or_store(sha, ext, store, cache)) for sha, ext in todo]
    t0 = last = time.time()
    n = with_text = errors = 0
    batch_rows: list[tuple] = []
    batch_shas: list[str] = []

    def flush():
        nonlocal batch_rows, batch_shas
        if not batch_rows:
            return
        with con:
            con.executemany(
                "INSERT OR REPLACE INTO tags(sha256, model, caption, tags, data, seconds, created_at)"
                " VALUES (?,?,?,?,?,?,?)",
                batch_rows,
            )
            estate.reindex(con, batch_shas)
        batch_rows, batch_shas = [], []

    for sha, arr, size, dec_err in _prefetch(jobs, workers):
        n += 1
        ts = time.time()
        try:
            if dec_err or arr is None or size is None:
                raise RuntimeError(dec_err or "decode failed")
            raw = engine.run(arr)
            lines, avg_conf, area = extract_lines(raw, size, min_conf=a.min_conf)
            caption = "\n".join(lines)
            if caption:
                with_text += 1
            data = json.dumps({"lines": lines, "conf": avg_conf, "text_area": area}, ensure_ascii=False)
            batch_rows.append((sha, MODEL, caption, "[]", data, round(time.time() - ts, 3), now()))
            batch_shas.append(sha)
        except Exception as e:
            errors += 1
            data = json.dumps({"error": f"{type(e).__name__}: {e}"[:300]}, ensure_ascii=False)
            batch_rows.append((sha, MODEL, "", "[]", data, round(time.time() - ts, 3), now()))
            batch_shas.append(sha)
        if len(batch_rows) >= 128:
            flush()
        if time.time() - last >= 60:
            rate = n / max(time.time() - t0, 1e-6)
            eta = (len(todo) - n) / max(rate, 1e-6) / 60
            print(f"{datetime.now():%H:%M:%S} {n}/{len(todo)} ({rate:.1f} img/s), {with_text} with text,"
                  f" {errors} errors, ~{eta:.1f} m left", flush=True)
            events.emit_progress("ocr", n, len(todo))
            last = time.time()
    flush()
    dt = max(time.time() - t0, 1e-6)
    print(f"done: {n} images in {dt / 60:.1f} m ({n / dt:.1f} img/s), {with_text} with text, {errors} errors", flush=True)
    con.close()


def cmd_stats(a) -> None:
    con = connect(a.db)
    total = con.execute("SELECT count(*) FROM assets WHERE kind='image'").fetchone()[0]
    scanned = con.execute("SELECT count(*) FROM tags WHERE model=?", (MODEL,)).fetchone()[0]
    with_text = con.execute("SELECT count(*) FROM tags WHERE model=? AND caption IS NOT NULL AND caption != ''", (MODEL,)).fetchone()[0]
    print(f"{MODEL}: {scanned}/{total} images scanned ({with_text} with text, {max(0, total - scanned)} remaining)")
    con.close()


def main() -> None:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--db", default="estate.db")
    sub = p.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("run", help="extract text from images not scanned yet")
    s.add_argument("--store", required=True)
    s.add_argument("--cache", help="thumbnail/preview cache dir (default: <db dir>/review)")
    s.add_argument("--after-rowid", type=int, help="only assets added after this rowid (incremental runs)")
    s.add_argument("--screenshots", action="store_true", help="only scan screenshots and held private items (Stage 1)")
    s.add_argument("--min-conf", type=float, default=MIN_CONF, help=f"minimum line confidence (default {MIN_CONF})")
    s.add_argument("--device", choices=DEVICES, default="auto")
    s.add_argument("--workers", type=int, default=4, help="background image decode threads (default 4)")
    s.add_argument("--limit", type=int, default=0)
    s.set_defaults(fn=cmd_run)
    sub.add_parser("stats", help="show OCR coverage").set_defaults(fn=cmd_stats)
    a = p.parse_args()
    a.fn(a)


if __name__ == "__main__":
    main()
