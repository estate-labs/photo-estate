#!/usr/bin/env python3
"""check_public.py: this repository is public, so no tracked file holds a personal webmail address or a tailnet's
real name. Prints each place (file and line, not what is there: a log is public too) and exits 1. An example uses
example.com, and <tailnet>; an address that has to be here goes in ALLOWED, with the one file it may be in.

  python3 tools/check_public.py [folder]      # standard library only; CI runs it on every pull request
"""
from __future__ import annotations

import re
import subprocess
import sys
from pathlib import Path

PROVIDERS = ("gmail|googlemail|icloud|me|mac|outlook|hotmail|live|msn|yahoo|ymail|aol|proton|protonmail|pm|gmx|fastmail|"
             "hey|zoho|qq|163|126|yandex|mail")
WEBMAIL = re.compile(rf"[a-z0-9][a-z0-9._%+-]*(?:@|%40)(?:{PROVIDERS})\.[a-z]{{2,3}}(?:\.[a-z]{{2}})?(?![a-z0-9.-]*[a-z0-9])", re.I)
TAILNET = re.compile(r"\btail[0-9a-f]{4,}\.ts\.net\b", re.I)
ALLOWED: frozenset[tuple[str, str]] = frozenset()      # (file, address in lower case)


def found(root: Path) -> list[str]:
    out = []
    names = subprocess.run(["git", "-C", str(root), "ls-files", "-z", "--full-name", "."], capture_output=True, check=True).stdout
    top = Path(subprocess.run(["git", "-C", str(root), "rev-parse", "--show-toplevel"], capture_output=True, text=True, check=True).stdout.strip())
    for name in filter(None, names.decode().split("\0")):
        try:
            data = (top / name).read_bytes()
        except (FileNotFoundError, IsADirectoryError):      # deleted and not yet committed, or a submodule
            continue
        if b"\0" in data[:8192]:                            # a picture, a catalog
            continue
        for n, line in enumerate(data.decode("utf-8", "replace").splitlines(), 1):
            if any((name, m[0].lower()) not in ALLOWED for m in WEBMAIL.finditer(line)):
                out.append(f"{name}:{n}: a personal webmail address")
            if TAILNET.search(line):
                out.append(f"{name}:{n}: a tailnet's name")
    return out


if __name__ == "__main__":
    got = found(Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).resolve().parents[2])
    print("\n".join(got) if got else "no personal address in a tracked file")
    sys.exit(1 if got else 0)
