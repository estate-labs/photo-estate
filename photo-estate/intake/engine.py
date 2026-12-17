"""The intake engine: one job per "bring in photos from X", run one at a time, through the same stages
for every source:

  acquire   the source fetches its files (signing in through the app if it has to)
  ingest    estate.py ingest: every photo into the store, once        } the catalogue pipeline,
  link      estate.py link: dates, places, albums from sidecars       } the same commands
  exif      estate.py exif: camera and lens (needs exiftool)          } ingest-iphone.sh and
  places    places.py run: places, local time, events, trips          } the book's chapter 16 run
  embed     embed.py run: what is in each photo, for search           } by hand
  faces     faces.py run: faces for the People page (optional: a failure here still leaves the photos in)

Each stage runs with PHOTO_ESTATE_EVENTS=1, so it reports how far it has got as progress events
(core/events.py, issue #84): those move the job's bar (done, total, detail) and never go in its log; every
other line of its output (stdout and stderr together) is a line of the log, as written.

After `embed` the job is *ready*: its photos are searchable, and `on_ready` is called (the app reloads
its catalog, or in setup mode becomes the full app). Faces run on after that.

Jobs live in intake.db beside the catalog, never in it, so the catalog keeps a single writer of what it
holds (estate.py). Every stage can run again and does only new work, so a job stopped anywhere (a
restart, a crash, a cancel) resumes from the stage it was in. What a person types to sign in is held in
memory for the running job only: never written down, never returned by the API.

A job's state moves only as core.states.JOB_MOVES allows, and only through Store.move, which checks the
step and writes it in one conditional UPDATE under the store's lock (Store.set refuses `state`). The
engine's own view of the job it is running (`current`, `proc`, `asking`, `cancelled`) is read and written
under one lock, `guard`, so a cancel and the job starting or ending are ordered: a job cancelled while
queued is never claimed (queued -> running fails, and it is never run), and a running job's cancel
stops its stage's process with SIGTERM, then SIGKILL after `grace` seconds (core.procs.stop)."""
from __future__ import annotations

import json
import os
import shutil
import sqlite3
import subprocess
import threading
import time
from dataclasses import asdict
from pathlib import Path

from core import events, schema   # photo-estate/core, beside this package
from core.procs import stop
from core.states import JOB_ACTIVE, JOB_MOVES, JOB_RETRYABLE, JobState, StageState, check_move

from .base import SOURCES, Cancelled, Context, Prompt

STAGES = [
    ("acquire", "Fetching your photos"),
    ("ingest", "Copying them into your library"),
    ("link", "Matching dates, places and albums"),
    ("exif", "Reading camera details"),
    ("places", "Working out places and trips"),
    ("embed", "Learning what is in each photo"),
    ("faces", "Finding faces"),
]
STAGE_IDS = [s for s, _ in STAGES]
READY_AFTER = "embed"
OPTIONAL = {"faces"}            # a failure here finishes the job with a warning
LOCK = Path(os.environ.get("TMPDIR", "/tmp")) / "photo-estate-ingest-iphone.lock"   # shared with ingest-iphone.sh

SCHEMA = schema.INTAKE
ACTIVE = JOB_ACTIVE            # queued, running or waiting: not finished
CLAIMED = frozenset({JobState.RUNNING, JobState.WAITING})   # a job the engine has taken up


class Store:
    """intake.db: the jobs and what each one printed. Thread-safe."""

    def __init__(self, path: Path):
        path.parent.mkdir(parents=True, exist_ok=True)
        self.con = sqlite3.connect(path, check_same_thread=False, isolation_level=None)
        self.con.execute("PRAGMA journal_mode=WAL")
        schema.ensure(self.con, "intake")
        self.lock = threading.Lock()

    def q(self, sql, args=()):
        with self.lock:
            return self.con.execute(sql, args).fetchall()

    def new(self, source: str, config: dict) -> int:
        with self.lock:
            t = time.time()
            jid = self.con.execute("INSERT INTO jobs(source, config, state, stage, created_at, updated_at)"
                                   " VALUES (?,?,?,?,?,?)", (source, json.dumps(config), JobState.QUEUED, "acquire", t, t)).lastrowid
        assert jid is not None
        return jid

    COLS = frozenset({"source", "config", "stage", "detail", "done", "total", "paths", "prompt", "warnings", "error",
                      "media_before", "media_after", "ready_at", "finished_at"})   # what set() may write

    @staticmethod
    def _row(kv: dict) -> dict:
        kv["updated_at"] = time.time()
        for k in ("paths", "prompt", "warnings"):
            if k in kv and not isinstance(kv[k], (str, type(None))):
                kv[k] = json.dumps(kv[k])
        return kv

    def set(self, job_id: int, **kv) -> None:
        """Write some of a job's COLS. Its state is move()'s: ValueError for `state` or any other column."""
        if bad := set(kv) - self.COLS:
            raise ValueError(f"not a job field set() writes: {', '.join(sorted(bad))}")
        kv = self._row(kv)
        with self.lock:
            self.con.execute(f"UPDATE jobs SET {', '.join(f'{k}=?' for k in kv)} WHERE id=?", (*kv.values(), job_id))

    def move(self, job_id: int, to: JobState, only_from=None, **kv) -> bool:
        """Move a job to state `to` (with COLS beside it), checked against JOB_MOVES. With `only_from` (a set
        of states), a job found in any other state is left as it is and the answer is False: the caller lost
        a race (a cancel came first). Otherwise any step JOB_MOVES does not allow raises IllegalMove.
        KeyError if there is no such job."""
        if bad := set(kv) - self.COLS:
            raise ValueError(f"not a job field: {', '.join(sorted(bad))}")
        kv = self._row(kv)
        with self.lock:      # the read and the write together: nothing else touches the job in between
            row = self.con.execute("SELECT state FROM jobs WHERE id=?", (job_id,)).fetchone()
            if row is None:
                raise KeyError(f"no intake job {job_id}")
            was = JobState(row[0])
            if only_from is not None and was not in only_from:
                return False
            check_move(JOB_MOVES, was, to, f"intake job {job_id}")
            cur = self.con.execute(f"UPDATE jobs SET {', '.join(f'{k}=?' for k in ('state', *kv))} WHERE id=? AND state=?",
                                   (to, *kv.values(), job_id, was))
            return cur.rowcount == 1

    def event(self, job_id: int, text: str) -> None:
        with self.lock:
            self.con.execute("INSERT INTO events(job_id, at, text) VALUES (?,?,?)", (job_id, time.time(), text))

    def get(self, job_id: int) -> dict | None:
        with self.lock:
            cur = self.con.execute("SELECT * FROM jobs WHERE id=?", (job_id,))
            row = cur.fetchone()
            names = [d[0] for d in cur.description]
        if not row:
            return None
        j = dict(zip(names, row))
        for k, empty in (("config", {}), ("paths", []), ("prompt", None), ("warnings", [])):
            j[k] = json.loads(j[k]) if j[k] else empty
        return j

    def job(self, job_id: int) -> dict:
        """get() for a job that must be there (the one running): KeyError if it is not."""
        if (j := self.get(job_id)) is None:
            raise KeyError(f"no intake job {job_id}")
        return j

    def all(self) -> list[dict]:
        return [j for r in self.q("SELECT id FROM jobs ORDER BY id DESC") if (j := self.get(r[0])) is not None]

    def events(self, job_id: int, after: int = 0, limit: int = 400) -> list[dict]:
        rows = self.q("SELECT id, at, text FROM (SELECT * FROM events WHERE job_id=? AND id>? ORDER BY id DESC LIMIT ?)"
                      " ORDER BY id", (job_id, after, limit))
        return [{"id": i, "at": at, "text": t} for i, at, t in rows]


def media_count(db: str) -> int:
    try:
        c = sqlite3.connect(f"file:{db}?mode=ro", uri=True, timeout=10)
        try:
            return c.execute("SELECT count(*) FROM assets").fetchone()[0]
        finally:
            c.close()
    except sqlite3.Error:
        return 0


class CatalogLock:
    """The lock ingest-iphone.sh takes (a directory), so a phone's upload run and an intake job never
    write the catalog at once. A lock this process took and then died holding is taken over."""

    def __init__(self, path: Path = LOCK, poll: float = 2.0):
        self.path = path
        self.poll = poll
        self.held = False

    def acquire(self, cancelled, waiting) -> None:
        told = False
        while True:
            try:
                self.path.mkdir()
                (self.path / "owner").write_text(str(os.getpid()))
                self.held = True
                return
            except FileExistsError:
                if self._stale():
                    shutil.rmtree(self.path, ignore_errors=True)
                    continue
                if not told:
                    waiting()
                    told = True
                if cancelled():
                    raise Cancelled()
                time.sleep(self.poll)

    def _stale(self) -> bool:
        try:
            pid = int((self.path / "owner").read_text())
        except (OSError, ValueError):
            return False                   # ingest-iphone.sh's: it removes its own on exit
        if pid == os.getpid():
            return not self.held           # ours from before a restart in place (exec keeps the pid)
        try:
            os.kill(pid, 0)
            return False
        except ProcessLookupError:
            return True
        except PermissionError:
            return False

    def release(self) -> None:
        if self.held:
            self.held = False
            shutil.rmtree(self.path, ignore_errors=True)


class Engine:
    def __init__(self, root: Path, db: str, store: Path, here: Path, *, on_ready=None, on_faces=None,
                 practice: bool = False, skip: set[str] | None = None, uv: str | None = None,
                 lock: CatalogLock | None = None, grace: float = 10.0):
        self.root, self.db, self.store, self.here = Path(root), db, Path(store), Path(here)
        self.on_ready, self.on_faces = on_ready, on_faces
        self.practice = practice
        self.skip = set(skip or ())         # stages to leave out (tests; --no-models)
        self.uv = uv or shutil.which("uv") or "uv"
        self.lock = lock or CatalogLock()
        self.jobs = Store(Path(db).resolve().parent / "intake.db")
        self.staging = Path(db).resolve().parent / "intake"
        self.wake = threading.Condition()
        self.grace = grace                  # seconds between SIGTERM and SIGKILL when a cancel stops a stage
        self.guard = threading.Lock()       # current, proc, asking and cancelled: read and written under it
        self.asking: dict[int, dict] = {}   # job id -> {"prompt", "event", "value"}: answers live only here
        self.cancelled: set[int] = set()
        self.proc: subprocess.Popen | None = None
        self.current: int | None = None
        self.stage_started: dict[int, float] = {}   # job id -> when its current stage began (the page shows it)
        self.thread: threading.Thread | None = None
        self._stopping = False

    # -- what the API calls

    def sources(self) -> list:
        return [s for s in SOURCES.values() if self.practice or not s.practice]

    def source(self, sid: str):
        s = SOURCES.get(sid)
        return s if s and (self.practice or not s.practice) else None

    def create(self, sid: str, config: dict) -> int:
        src = self.source(sid)
        if not src:
            raise ValueError(f"no source {sid!r}")
        config = {f.key: str(config.get(f.key, "")) for f in src.fields}
        p = src.preview(config)
        if not p.ok:
            raise ValueError(" ".join(p.problems) or "this source is not ready")
        jid = self.jobs.new(sid, config)
        self.jobs.event(jid, f"{src.name}: {p.summary}" if p.summary else src.name)
        self.jobs.set(jid, total=p.media, media_before=media_count(self.db))
        self.poke()
        return jid

    def answer(self, jid: int, value: str) -> bool:
        with self.guard:
            a = self.asking.get(jid)
            if not a:
                return False
            a["value"] = value
            a["event"].set()
            return True

    def cancel(self, jid: int) -> bool:
        proc = None
        with self.guard:     # against _run() claiming or finishing it: one of the two goes first
            j = self.jobs.get(jid)
            if not j or j["state"] not in ACTIVE:
                return False
            if self.current == jid:
                self.cancelled.add(jid)          # _run() ends it as cancelled at its next check
                if a := self.asking.get(jid):
                    a["event"].set()
                if self.proc and self.proc.poll() is None:
                    proc = self.proc
            elif not self.jobs.move(jid, JobState.CANCELLED, ACTIVE, finished_at=time.time(), prompt=None):
                return False                     # not ours to run, and no longer active
        if proc:             # SIGTERM, then SIGKILL after the grace: not in this request's thread
            threading.Thread(target=stop, args=(proc, self.grace), daemon=True, name=f"stop intake {jid}").start()
        self.jobs.event(jid, "cancelled")
        return True

    def retry(self, jid: int) -> bool:
        j = self.jobs.get(jid)
        if not j or not self.jobs.move(jid, JobState.QUEUED, JOB_RETRYABLE, error=None, finished_at=None):
            return False
        self.jobs.event(jid, f"trying again from “{dict(STAGES)[j['stage']]}”")
        self.poke()
        return True

    def view(self, jid: int, events_after: int = 0) -> dict | None:
        j = self.jobs.get(jid)
        if not j:
            return None
        src = SOURCES.get(j["source"])
        j["source_name"] = src.name if src else j["source"]
        j["stages"] = [{"id": s, "label": label, "skipped": s in self.skip, "optional": s in OPTIONAL,
                        "searchable_after": s == READY_AFTER,
                        "state": self._stage_state(j, s)} for s, label in STAGES]
        started = self.stage_started.get(jid) if j["state"] == JobState.RUNNING else None
        j["stage_seconds"] = round(time.time() - started) if started else None   # not a timestamp: clocks differ
        j["events"] = self.jobs.events(jid, events_after)
        j["ready"] = j["ready_at"] is not None
        return j

    def list(self) -> list[dict]:
        return [v | {"events": []} for j in self.jobs.all() if (v := self.view(j["id"])) is not None]

    @staticmethod
    def _stage_state(j: dict, s: str) -> StageState:
        at, here = STAGE_IDS.index(j["stage"]), STAGE_IDS.index(s)
        if j["state"] == JobState.DONE or here < at:
            return StageState.DONE
        if here > at:
            return StageState.PENDING
        return {JobState.RUNNING: StageState.RUNNING, JobState.WAITING: StageState.WAITING,
                JobState.FAILED: StageState.FAILED}.get(j["state"], StageState.PENDING)

    # -- running

    def start(self) -> None:
        self._stopping = False
        for j in self.jobs.all():        # stopped mid-job last time (a restart): carry on where it was
            if self.jobs.move(j["id"], JobState.QUEUED, CLAIMED, prompt=None):
                self.jobs.event(j["id"], "resuming after a restart")
        self.thread = threading.Thread(target=self._loop, daemon=True, name="intake")
        self.thread.start()

    def stop(self, timeout: float = 5.0) -> None:
        """Stop the worker loop cleanly (used by tests simulating a restart on the same intake.db)."""
        self._stopping = True
        self.poke()
        if self.thread and self.thread.is_alive():
            self.thread.join(timeout=timeout)

    def poke(self) -> None:
        with self.wake:
            self.wake.notify_all()

    def _loop(self) -> None:
        while not self._stopping:
            nxt = self.jobs.q("SELECT id FROM jobs WHERE state='queued' ORDER BY id LIMIT 1")
            if not nxt:
                with self.wake:
                    if not self._stopping:
                        self.wake.wait(5)
                continue
            self._run(nxt[0][0])

    def _run(self, jid: int) -> None:
        with self.guard:     # the claim: only a job still queued (a cancel may have landed since _loop's SELECT)
            if not self.jobs.move(jid, JobState.RUNNING, {JobState.QUEUED}, error=None):
                return
            self.current = jid
        j = self.jobs.job(jid)
        src = SOURCES.get(j["source"])
        log = lambda text: self.jobs.event(jid, text)
        try:
            if src is None:
                raise RuntimeError(f"unknown source {j['source']!r}")
            for stage in STAGE_IDS[STAGE_IDS.index(j["stage"]):]:
                self._check(jid)
                self.jobs.set(jid, stage=stage, done=None, detail=dict(STAGES)[stage])
                self.stage_started[jid] = time.time()
                if stage in self.skip:
                    pass
                elif stage == "acquire":
                    paths = self._acquire(jid, src, j)
                    self.jobs.set(jid, paths=[str(p) for p in paths])
                    j["paths"] = [str(p) for p in paths]
                else:
                    try:
                        self._pipeline(jid, stage, j["paths"])
                    except (RuntimeError, OSError) as e:
                        if stage not in OPTIONAL:
                            raise
                        log(f"warning: {dict(STAGES)[stage].lower()} did not finish: {e}")
                        self.jobs.set(jid, warnings=self.jobs.job(jid)["warnings"] + [f"{stage}: {e}"])
                if stage == READY_AFTER:
                    nxt = STAGE_IDS[STAGE_IDS.index(stage) + 1]
                    self.jobs.set(jid, stage=nxt, ready_at=time.time(), media_after=media_count(self.db))
                    log("your photos are in the library and searchable")
                    self._tell(self.on_ready, jid)
            after = media_count(self.db)
            with self.guard:     # a cancel that came in after the last stage still wins
                self._check(jid)
                self.jobs.move(jid, JobState.DONE, finished_at=time.time(), detail="Done", prompt=None, media_after=after)
            log("done")
            if "faces" not in self.skip:
                self._tell(self.on_faces, jid)
        except Cancelled:
            self.jobs.move(jid, JobState.CANCELLED, CLAIMED, finished_at=time.time(), prompt=None, detail="Cancelled")
        except Exception as e:   # a source or a stage failed: say why, keep the stage so a retry resumes there
            with self.guard:
                cancelled = jid in self.cancelled    # it failed because it was stopped: that was a cancel
            if cancelled:
                self.jobs.move(jid, JobState.CANCELLED, CLAIMED, finished_at=time.time(), prompt=None, detail="Cancelled")
            else:
                msg = str(e) or type(e).__name__
                self.jobs.move(jid, JobState.FAILED, CLAIMED, error=msg, finished_at=time.time(), prompt=None)
                log(f"failed: {msg}")
        finally:
            with self.guard:
                self.cancelled.discard(jid)
                self.asking.pop(jid, None)
                self.current = None

    def _check(self, jid):
        if jid in self.cancelled:     # a set's `in` is atomic: callers outside the guard see it or not
            raise Cancelled()

    def _acquire(self, jid: int, src, j: dict) -> list[Path]:
        staging = self.staging / f"job-{jid}"
        staging.mkdir(parents=True, exist_ok=True)

        def progress(done, total, detail):
            kv = {"detail": detail} if detail else {}
            if done is not None:
                kv["done"] = done
            if total is not None:
                kv["total"] = total
            self.jobs.set(jid, **kv)

        def ask(prompt: Prompt) -> str:
            ev = threading.Event()
            with self.guard:     # a cancel before this finds no question to wake: it is seen here instead
                self._check(jid)
                self.asking[jid] = {"prompt": prompt, "event": ev, "value": None}
            self.jobs.move(jid, JobState.WAITING, prompt=asdict(prompt), detail=prompt.label)
            self.jobs.event(jid, f"waiting for you: {prompt.label}")
            ev.wait()
            with self.guard:
                value = self.asking.pop(jid, {}).get("value")
                self._check(jid)
            self.jobs.move(jid, JobState.RUNNING, prompt=None)
            return value or ""

        ctx = Context(jid, staging, lambda t: self.jobs.event(jid, t), progress, ask,
                      lambda: jid in self.cancelled, self.here)
        paths = src.acquire(j["config"], ctx)
        if not paths:
            raise RuntimeError("the source found nothing to bring in")
        return paths

    def command(self, stage: str, paths: list[str]) -> list[str] | None:
        """The command line for a pipeline stage (None: leave it out, with a warning already logged)."""
        def script(name, *args):
            locked = [] if name == "estate.py" else ["--locked"]      # its <script>.lock, or not at all
            return [self.uv, "run", *locked, "--quiet", "--script", str(self.here / name), "--db", str(self.db), *args]
        store = str(self.store)
        if stage == "ingest":
            # --force: a folder's name may have been seen before (a second "Photos" folder, a re-run); files
            # already recorded are skipped, so this costs a scan, never a second copy.
            return script("estate.py", "ingest", "--store", store, "--force", "--progress", *paths)
        if stage == "link":
            # Only what this job brought in (ingest names a source after the folder or zip): a whole-library
            # link takes most of an hour on a hard disk (issue #13).
            return script("estate.py", "link", *(x for p in paths for x in ("--source", Path(p).name)))
        if stage == "exif":
            if not shutil.which("exiftool"):
                return None
            return script("estate.py", "exif", "--store", store)
        if stage == "places":
            return script("places.py", "run")
        if stage == "embed":
            return script("embed.py", "run", "--store", store)
        if stage == "faces":
            return script("faces.py", "run", "--store", store)
        raise ValueError(stage)

    def _pipeline(self, jid: int, stage: str, paths: list[str]) -> None:
        argv = self.command(stage, paths)
        if argv is None:
            msg = "exiftool is not installed (brew install exiftool): camera and lens details were skipped"
            self.jobs.event(jid, f"warning: {msg}")
            self.jobs.set(jid, warnings=self.jobs.job(jid)["warnings"] + [msg])
            return
        self.lock.acquire(lambda: jid in self.cancelled,
                          lambda: self.jobs.set(jid, detail="Waiting for the phone's upload to finish cataloguing"))
        try:
            self.jobs.set(jid, detail=dict(STAGES)[stage], done=None, total=None if stage != "ingest" else self.jobs.job(jid)["total"])
            self.stage_started[jid] = time.time()
            env = dict(os.environ, PYTHONUNBUFFERED="1", **{events.ENV: "1"})   # progress as events (issue #84)
            with self.guard:     # a cancel before this is seen here; one after finds the process to stop
                self._check(jid)
                proc = self.proc = subprocess.Popen(argv, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
                                                    stdin=subprocess.DEVNULL, env=env, cwd=self.here)
            assert proc.stdout is not None   # stdout=PIPE
            tail = []
            total = self.jobs.job(jid)["total"] if stage == "ingest" else None
            for line in proc.stdout:
                line = line.rstrip()
                if not line:
                    continue
                if line.startswith(events.PREFIX):   # the bar's, not the details': never in the job's log
                    if isinstance(ev := events.parse(line), events.Progress):
                        if ev.total is not None:         # a step's total holds for its later counts
                            total = ev.total
                        kv: dict[str, int | str] = {"done": ev.done}
                        if total is not None:
                            kv["total"] = total
                        if ev.what:
                            kv["detail"] = ev.what[:1].upper() + ev.what[1:]
                        self.jobs.set(jid, **kv)
                    continue
                self.jobs.event(jid, line)
                tail = (tail + [line])[-6:]
            code = proc.wait()
            self._check(jid)
            if code != 0:
                raise RuntimeError(f"{stage} stopped (exit {code}): " + (tail[-1] if tail else "no output"))
        finally:
            with self.guard:
                self.proc = None
            self.lock.release()

    @staticmethod
    def _tell(fn, jid) -> None:
        if fn:
            try:
                fn(jid)
            except Exception as e:
                print(f"intake: after job {jid}: {e}", flush=True)
