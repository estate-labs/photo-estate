"""tools/check_public.py: what it finds in a repository's tracked files, and that this one has none of it.

  uv run pytest tests/test_check_public.py
"""
import os
import subprocess
import sys
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "tools"))
import check_public  # noqa: E402

AT = "@"      # (so that this file holds no address itself)


@pytest.mark.parametrize("line,hit", [
    (f"write to someone{AT}gmail.com.", True), (f"<Some.One+x{AT}iCloud.com>", True), (f"a{AT}yahoo.co.uk,", True),
    ("login=someone%40" + "gmail.com&x=1", True), ("https://host.tail" + "12ab3.ts.net:8766", True),
    (f"alice{AT}example.com", False), (f"a{AT}gmail.com.example.com", False), (f"noreply{AT}anthropic.com", False),
    ("https://<host>.<tailnet>.ts.net", False), ("https://mini.example.ts.net:8766", False), (f"x{AT}me", False)])
def test_what_is_found(tmp_path, monkeypatch, line, hit):
    for name in [k for k in os.environ if k.startswith("GIT_")]:      # run from a hook, git would mean that repository
        monkeypatch.delenv(name)
    git = lambda *a: subprocess.run(["git", "-C", str(tmp_path), *a], check=True, capture_output=True)   # noqa: E731
    git("init", "-q")
    (tmp_path / "a.md").write_text(f"one\n{line}\n")
    assert check_public.found(tmp_path) == []             # not tracked: not published
    git("add", "a.md")
    got = check_public.found(tmp_path)
    assert bool(got) is hit and all(g.startswith("a.md:2: ") and line not in g for g in got)


def test_this_repository_has_none():
    assert check_public.found(Path(__file__).resolve().parents[2]) == []
