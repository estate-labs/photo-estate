"""What the pages' headers do, in a real browser (pages.headers, http_util.guard): every page runs its own script
and breaks no rule of its policy, markup that carries script runs nothing, another site can neither frame a page
nor change anything, and the pages' own writes (a favourite, an album, a change set, a member, an upload, the
request-access form) go through.

Slow tier (`uv run pytest -m slow`): the app is `uv run --locked embed.py serve --demo` on a free port. The browser and the
page checks are tests/test_pages_browser.py's.

  uv run pytest tests/test_headers_browser.py
"""
from __future__ import annotations

import http.server
import sys
import threading
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_pages_browser import browser, free_port, page, serve, stop  # noqa: E402,F401  (browser, page: the fixtures)

pytestmark = [pytest.mark.slow, pytest.mark.server]
PAGES = ("/", "/changes", "/held", "/stats", "/members", "/inbox", "/agents", "/request-access", "/?view=albums")
SEND = """async ([url, method, body, type]) => {
  try { const r = await fetch(url, { method, body, headers: type ? { "Content-Type": type } : {} }); return r.status; } catch { return "unread"; } }"""


@pytest.fixture(scope="module")
def app(tmp_path_factory):
    tmp, port = tmp_path_factory.mktemp("headers"), free_port()
    proc, base = serve(["embed.py", "serve", "--demo", "--port", str(port), "--no-pregenerate", "--inbox", str(tmp / "in"),
                        "--ingest-script", "/bin/true"], port, "/api/info", tmp / "server.log")
    yield base, tmp / "in"
    stop(proc)


@pytest.fixture(scope="module")
def elsewhere():
    """Another site: a page of no consequence on another port of this computer, by another name for it."""
    class Blank(http.server.BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_GET(self):
            self.send_response(200)
            self.send_header("Content-Type", "text/html")
            self.end_headers()
            self.wfile.write(b"<!doctype html><title>Elsewhere</title><body></body>")

    srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Blank)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    yield f"http://localhost:{srv.server_address[1]}/"
    srv.shutdown()
    srv.server_close()


@pytest.mark.parametrize("path", PAGES)
def test_a_page_keeps_to_its_policy(page, app, path):  # noqa: F811
    """(The page fixture fails on a console error, which a broken rule is.)"""
    page.add_init_script("window.broken = []; addEventListener('securitypolicyviolation', e => broken.push(e.violatedDirective + ' ' + e.blockedURI))")
    r = page.goto(app[0] + path)
    assert r.headers["content-security-policy"] and r.headers["x-content-type-options"] == "nosniff"
    page.wait_for_timeout(1200)
    assert page.evaluate("broken") == []


def test_pictures_show_themselves(page, app):  # noqa: F811
    page.goto(app[0] + "/?view=albums")
    page.goto(app[0] + "/")
    page.wait_for_function("document.querySelectorAll('img[data-in].in').length > 3", timeout=15000)


def test_markup_runs_no_script(browser, app):  # noqa: F811
    ctx = browser.new_context(service_workers="block")
    p = ctx.new_page()
    p.goto(app[0] + "/")
    p.evaluate("""() => { const d = document.createElement('div'); document.body.append(d);
        d.innerHTML = '<img src="/nothing" onerror="window.ran = 1"><iframe srcdoc="<script>parent.ran = 2</scr' + 'ipt>"></iframe>';
        const s = document.createElement('script'); s.textContent = 'window.ran = 3'; document.body.append(s); }""")
    p.wait_for_timeout(800)
    assert p.evaluate("window.ran") is None
    ctx.close()


def test_another_site_can_neither_frame_nor_change(browser, app, elsewhere):  # noqa: F811
    base, inbox = app
    ctx = browser.new_context(service_workers="block")
    p = ctx.new_page()
    p.goto(elsewhere)
    p.evaluate("""url => new Promise(done => { const f = document.createElement('iframe'); f.onload = done; f.src = url; document.body.append(f); })""", base + "/")
    assert not any(f.url.startswith(base) for f in p.frames)                              # (the browser's own error page)
    sha = ctx.request.get(base + "/api/search?limit=1&dedupe=0").json()["results"][0]["sha"]
    before = ctx.request.get(base + "/api/info").json()["fav"]
    for path, body in (("/api/favorite", f'{{"sha":"{sha}","fav":true}}'), ("/api/members/2", '{"role":"sysadmin"}'),
                       ("/api/upload/2026/01/01/x.jpg", "hello")):
        p.evaluate(SEND, [base + path, "POST", body, "text/plain"])
    p.evaluate("""url => { const f = document.createElement('form'); f.method = 'post'; f.action = url; f.target = 'w';
        document.body.append(f); f.submit(); }""", base + "/api/request-access")
    p.wait_for_timeout(800)
    assert ctx.request.get(base + "/api/info").json()["fav"] == before and not list(inbox.rglob("*.jpg"))
    assert next(m for m in ctx.request.get(base + "/api/members").json()["members"] if m["id"] == 2)["role"] == "member"
    ctx.close()


def test_the_pages_own_writes_go_through(page, app):  # noqa: F811
    base, inbox = app
    page.goto(base + "/")
    sha = page.evaluate("fetch('/api/search?limit=1&dedupe=0').then(r => r.json()).then(d => d.results[0].sha)")
    for path, method, body in (("/api/favorite", "POST", f'{{"sha":"{sha}","fav":true}}'), ("/api/albums", "POST", '{"title":"Ours"}'),
                               ("/api/changes", "POST", f'{{"title":"Ours","items":[{{"sha":"{sha}"}}]}}'),
                               ("/api/members/2", "POST", '{"upload_policy":"review"}'), ("/api/inbox", "GET", None),
                               ("/api/log?ev=open&sha=" + sha, "GET", None), ("/api/upload/2026/01/02/y.jpg", "PUT", "hello")):
        assert page.evaluate(SEND, [path, method, body, "application/json" if body else None]) in (200, 201, 204), path
    assert len(list(inbox.rglob("y.jpg"))) == 1


def test_a_stranger_asks_with_the_form(browser, app):  # noqa: F811
    ctx = browser.new_context(service_workers="block", extra_http_headers={"X-Demo-Member": "stranger"})
    p = ctx.new_page()
    p.goto(app[0] + "/")
    p.locator("input[name=name]").fill("Dana")
    p.locator("form button").click()
    p.get_by_text("You have asked").wait_for(timeout=10000)
    ctx.close()
