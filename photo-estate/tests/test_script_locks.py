"""The scripts with a lock of their own (<script>.lock): each lock is for its script's header as it is now, holds a
hash for every file, and can be installed on both computers the app runs on; and what starts one asks for --locked.

  uv run pytest tests/test_script_locks.py

CI also has uv itself compare each lock with its header (`uv lock --check --script`).
"""
import re
import sys
import tomllib
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))
from intake.engine import Engine  # noqa: E402

SCRIPTS = ("embed", "faces", "ocr", "transcribe", "places")
NAME = "(?:" + "|".join(SCRIPTS) + r")\.py\b"


def lock(script: str) -> dict:
    return tomllib.loads((ROOT / f"{script}.py.lock").read_text())


def plain(name: str) -> str:
    return re.sub(r"[-_.]+", "-", name).lower()


@pytest.mark.parametrize("script", SCRIPTS)
def test_the_lock_is_for_the_header(script):
    head = re.search(r"^# /// script\n(.*?)^# ///$", (ROOT / f"{script}.py").read_text(), re.M | re.S)
    assert head
    meta = tomllib.loads(re.sub(r"^# ?", "", head[1], flags=re.M))
    got = lock(script)
    asked = [re.match(r"([\w.-]+)(?:\[[^]]*\])?([^;\s]*)", d) for d in meta["dependencies"]]
    assert sorted((plain(m[1]), m[2]) for m in asked if m) == \
        sorted((r["name"], r.get("specifier", "")) for r in got["manifest"]["requirements"])
    assert got["requires-python"].replace(" ", "") == meta["requires-python"].replace(" ", "")


@pytest.mark.parametrize("script", SCRIPTS)
def test_every_file_comes_from_pypi_with_a_hash(script):
    for p in lock(script)["package"]:
        assert p["source"] == {"registry": "https://pypi.org/simple"}, p["name"]
        files = p.get("wheels", []) + ([p["sdist"]] if "sdist" in p else [])
        assert files and all(f["hash"].startswith("sha256:") for f in files), p["name"]


@pytest.mark.parametrize("script,package", [("embed", "torch"), ("faces", "onnxruntime"), ("ocr", "onnxruntime"),
                                            ("transcribe", "mlx"), ("places", "numpy")])
def test_a_mac_can_install_it(script, package):
    urls = [w["url"] for p in lock(script)["package"] if p["name"] == package for w in p["wheels"]]
    assert any(re.search(r"-macosx_\d+_\d+_(arm64|universal2)\.whl$", u) for u in urls), urls


def test_what_starts_them_asks_for_the_lock():
    files = [p for d in ("", "deploy", "tools", "tests") for p in (ROOT / d).iterdir()
             if p.suffix in (".py", ".sh", ".service", ".plist", ".md")] + [ROOT.parent / "README.md", ROOT.parent / "CLAUDE.md"]
    command = re.compile(r"\buv run (?:--?\w[\w-]* )*(?:[^\s`]*/)?" + NAME + r'|"uv", "run", [^\n]*?' + NAME)
    seen = [(p.name, m[0]) for p in files for m in command.finditer(p.read_text())]
    assert len(seen) > 20
    assert [s for s in seen if "--locked" not in s[1]] == []
    for script in SCRIPTS:
        assert (ROOT / f"{script}.py").read_text().startswith("#!/usr/bin/env -S uv run --locked --script\n")
    for plist in (ROOT / "deploy").glob("*photo-search*.plist"):
        assert "<string>run</string><string>--locked</string>" in plist.read_text(), plist.name


def test_the_intake_steps_ask_for_the_lock(tmp_path):
    e = Engine.__new__(Engine)
    e.uv, e.here, e.db, e.store = "uv", ROOT, tmp_path / "estate.db", tmp_path / "store"
    for stage in ("places", "embed", "faces"):
        argv = e.command(stage, [])
        assert argv and argv[:3] == ["uv", "run", "--locked"], argv
    argv = e.command("ingest", ["a"])
    assert argv and "--locked" not in argv      # estate.py has no lock
