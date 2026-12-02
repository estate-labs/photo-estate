"""Phase A unified multiplayer UX in a real browser, as Ada (steward) and Ben (member):

- Ada opens to Everyone; Ben opens to Mine with only his photos and his Private sub-pill;
- Ben switches to Private to me, switches to Everyone, opens Tidy Rules, and toggles default home view in #libMore;
- Ada filters Everyone by contributor Ben, seeing only Ben's openly shared photos (never his private one);
- Ben withdraws a photo in one tap from the top-bar Viewer #vShareState pill, and releases it from #vPriv.

  uv run pytest tests/test_scope_browser.py
"""
from __future__ import annotations

import json
import sqlite3
import sys
import threading
import urllib.request
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))
sys.path.insert(0, str(Path(__file__).resolve().parent))
import embed  # noqa: E402
import photo_app  # noqa: E402
import private  # noqa: E402
from test_lenses_browser import be, until  # noqa: E402,F401
from test_pages_browser import browser  # noqa: E402,F401

pytestmark = [pytest.mark.slow, pytest.mark.server]


def call(base: str, who: str, path: str, body=None):
    req = urllib.request.Request(base + path, data=None if body is None else json.dumps(body).encode(),
                                 headers={"Content-Type": "application/json", "X-Demo-Member": who})
    with urllib.request.urlopen(req, timeout=60) as r:
        return json.loads(r.read())


@pytest.fixture(scope="module")
def env():
    """Demo PhotoApp with Ben owning 3 photos (1 held private, 2 openly shared) and Ada owning 10."""
    args = embed.parser().parse_args(["serve", "--demo", "--no-pregenerate"])
    app = photo_app.PhotoApp(args)
    srv = app.make_server("127.0.0.1", 0)
    port = srv.server_address[1]
    base = f"http://127.0.0.1:{port}"
    t = threading.Thread(target=srv.serve_forever, daemon=True)
    t.start()
    try:
        found = call(base, "ada", "/api/search?limit=500&dedupe=0")["results"]
        con = sqlite3.connect(app.a.db)
        ada = con.execute("SELECT member_id FROM member_logins WHERE login='ada'").fetchone()[0]
        ben = con.execute("SELECT member_id FROM member_logins WHERE login='ben'").fetchone()[0]
        ben_rows = [r for r in found if r.get("event") is not None][:3]
        ben_shas = [r["sha"] for r in ben_rows]
        ada_shas = [r["sha"] for r in found if r["sha"] not in ben_shas]
        con.executemany("INSERT OR IGNORE INTO sharers VALUES (?,?,'2026-11-22')", ((s, ben) for s in ben_shas))
        con.executemany("INSERT OR IGNORE INTO sharers VALUES (?,?,'2026-11-22')", ((s, ada) for s in ada_shas[:10]))
        with con:
            private._hold(con, ben, [ben_shas[0]], "upload", private.now())
        con.close()
        app.reload_catalog()
        app.on_hidden_change()
        until(lambda: app.settling == 0 and app.reload_state["state"] == "idle", "catalog reloaded")
        yield {"base": base, "ada": ada, "ben": ben, "ben_private": ben_shas[0],
               "ben_open": ben_shas[1:], "ben_open_row": ben_rows[1]}
    finally:
        srv.shutdown()
        srv.server_close()


def test_role_defaults_scope_switching_and_contributor_filter(env, be):   # noqa: F811
    base = env["base"]
    # Ada (steward) defaults to Everyone
    pa = be("ada")
    pa.goto(f"{base}/")
    pa.locator("#libScope").wait_for()
    pa.wait_for_function("() => document.querySelector('#libScope [data-lib-scope=everyone]')?.classList.contains('on')")
    pa.locator("#libGrid .t").first.wait_for()
    assert pa.locator("#libGrid .t[data-i]").count() >= 5

    # Ada opens the contributor dropdown by clicking Everyone again and filters by Ben
    pa.locator("#libScope [data-lib-scope=everyone]").click()
    pa.locator(f".menu [data-pick-sharer='{env['ben']}']").wait_for()
    pa.locator(f".menu [data-pick-sharer='{env['ben']}']").click()
    pa.wait_for_function("() => document.querySelector('#libScope [data-lib-scope=everyone] span')?.textContent === 'By Ben'")
    # Ben has 2 openly shared photos (his 1 private photo is never visible to Ada)
    pa.wait_for_function("() => { const n = document.querySelectorAll('#libGrid .t[data-i]').length; return n >= 1 && n <= 2; }")
    assert pa.locator(f"#libGrid .t img[data-src='/thumb/{env['ben_private']}']").count() == 0

    # Ben (member) defaults to Mine and sees his Private sub-pill and his tiles
    pb = be("ben")
    pb.goto(f"{base}/")
    pb.locator("#libScope").wait_for()
    pb.wait_for_function("() => document.querySelector('#libScope [data-lib-scope=mine]')?.classList.contains('on')")
    pb.locator("#libSub [data-sub-scope=private]").wait_for()
    pb.locator("#libGrid .t[data-i]").first.wait_for()
    assert 1 <= pb.locator("#libGrid .t[data-i]").count() <= 3

    # Clicking Private sub-pill shows only Ben's 1 private photo
    pb.locator("#libSub [data-sub-scope=private]").click()
    pb.wait_for_function("() => document.querySelectorAll('#libGrid .t[data-i]').length === 1")

    # Switching to Everyone shows the full family estate
    pb.locator("#libScope [data-lib-scope=everyone]").click()
    pb.wait_for_function("() => document.querySelectorAll('#libGrid .t[data-i]').length > 3")

    # Opening Tidy Rules popover works from the Library bar
    pb.locator("#libTidy").click()
    pb.locator(".menu").wait_for()
    assert "Tidy rules" in pb.locator(".menu").inner_text()
    pb.keyboard.press("Escape")

    # Ben changes his default home view to Everyone and his sharing posture to Private by default via #libMore
    pb.locator("#libMore").click()
    pb.locator(".menu [data-def-scope=everyone]").wait_for()
    pb.locator(".menu [data-def-scope=everyone]").click()
    until(lambda: call(base, "ben", "/api/me")["default_scope"] == "everyone", "default_scope saved")
    pb.locator(".menu [data-my-policy]").wait_for()
    pb.locator(".menu [data-my-policy]").select_option("manual")
    until(lambda: call(base, "ben", "/api/me")["upload_policy"] == "manual", "upload_policy saved")
    pb.goto(f"{base}/")
    pb.wait_for_function("() => document.querySelector('#libScope [data-lib-scope=everyone]')?.classList.contains('on')")
    pb.locator("#libMore").click()
    pb.locator(".menu [data-my-policy]").wait_for()
    assert pb.locator(".menu [data-my-policy]").input_value() == "manual"
    # Reset Ben back to mine + review
    call(base, "ben", "/api/me", {"default_scope": "mine", "upload_policy": "review"})


def test_viewer_one_tap_make_private_and_release(env, be):   # noqa: F811
    base = env["base"]
    sha = env["ben_open"][0]
    row = env["ben_open_row"]
    pb = be("ben")
    pb.goto(f"{base}/?event={row['event']}&dedupe=0")
    tile = pb.locator(f"#sGrid .t:has(img[data-src='/thumb/{sha}'])").first
    tile.wait_for()
    tile.click()
    pb.locator("#v.on").wait_for()
    btn = pb.locator("#vShareState button")
    btn.wait_for()
    assert "Make private" in btn.inner_text()
    btn.click()
    pb.locator("#vPriv").wait_for()
    assert pb.locator("#vShareState").is_hidden()
    # Ada can no longer see it
    until(lambda: sha not in {r["sha"] for r in call(base, "ada", "/api/search?limit=500&dedupe=0")["results"]}, "withdrawn from Ada")
    # Release it in one tap from #vPriv
    pb.locator("#vPriv").get_by_role("button", name="Release", exact=True).click()
    pb.locator("#vShareState button").wait_for()
    until(lambda: sha in {r["sha"] for r in call(base, "ada", "/api/search?limit=500&dedupe=0")["results"]}, "visible to Ada again")
