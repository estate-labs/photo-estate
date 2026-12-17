"""The server that runs before there is a library to show: the setup page and the intake API, nothing
else, so it starts in a moment (no PyTorch, no catalog to read).

`embed.py serve` runs this when there is no catalog with photos in it yet. When the first job's photos
are searchable it turns itself into the full app in place (exec, same port, same process id): the page,
which has been polling, sees the app answer and opens the library. The job carries on with faces in
the new process, which resumes it from intake.db."""
from __future__ import annotations

import os
import sys
import threading
import time
from http.server import ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse

import pages
from http_util import BodyHandler, HTTPError, Request, guard, local_request, read_json

from .api import IntakeAPI, Library
from .engine import Engine

HERE = Path(__file__).resolve().parent.parent


def is_local(handler) -> bool:
    """A request from this computer to itself, not one forwarded by a proxy (tailscale serve), nor one another
    site's page had a browser here send (http_util.local_request)."""
    return handler.client_address[0] in ("127.0.0.1", "::1") and local_request(handler.headers, handler.server.server_address[1])


def make_handler(api: IntakeAPI, extra=None):
    app_dir = HERE / "app"
    icons = {f"/{p.name}": p for p in app_dir.glob("icon-*.png")} if app_dir.is_dir() else {}

    class Handler(BodyHandler):
        protocol_version = "HTTP/1.1"
        timeout = 60

        def log_message(self, *args):
            pass

        def send(self, code, body: bytes, ctype: str, headers=()):
            self.send_response(code)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            for k, v in (*pages.headers(ctype).items(), *headers):
                self.send_header(k, v)
            self.end_headers()
            self.wfile.write(body)

        def route(self, method):
            u = urlparse(self.path)
            body = None
            if (no := guard(Request(method, self.path, self.headers))) is not None:
                return self.send(no.status, no.body, no.content_type)
            if method == "POST":
                try:   # 400 for a bad Content-Length or a body that isn't JSON, 413 over http_util.MAX_BODY
                    body = read_json(self.rfile, self.headers)
                    self.body_read()
                except HTTPError as e:
                    self.close_connection = True       # the body may be unread: don't take it for the next request
                    r = e.response
                    return self.send(r.status, r.body, r.content_type)
            if method == "GET" and u.path in ("/", "/index.html", "/people", "/stats"):
                return self.send(302, b"", "text/plain", [("Location", "/setup")])
            if method == "GET" and u.path in icons:
                return self.send(200, icons[u.path].read_bytes(), "image/png")
            if method == "GET" and (mod := pages.module(u.path)) is not None:   # what setup.html imports
                return self.send(200, mod, pages.MODULE_TYPE)
            if method == "GET" and u.path == "/sw.js":   # an old service worker from the full app: retire it
                return self.send(200, b"self.addEventListener('install',()=>self.skipWaiting());"
                                      b"self.addEventListener('activate',()=>self.registration.unregister());",
                                 "text/javascript")
            got = api.handle(method, u.path, parse_qs(u.query), body, is_local(self))
            if got is None:
                return self.send(404, b"not found", "text/plain")
            self.send(*got)

        def do_GET(self):
            try:
                self.route("GET")
            except (BrokenPipeError, ConnectionResetError):
                pass

        def do_POST(self):
            try:
                self.route("POST")
            except (BrokenPipeError, ConnectionResetError):
                pass

    return Handler


def run_setup(library: Library, port: int, app_argv, *, practice: bool = False, skip=None) -> None:
    """Serve the setup page until the first photos are searchable, then exec `app_argv(library)`: the full app."""
    srv_box = {}

    def become_app(jid: int) -> None:
        # Called on the engine's thread, between `embed` and `faces`, so nothing else is running.
        api.becoming_app = True
        argv = app_argv(library)
        print(f"first photos are in: starting the photo app ({' '.join(argv[1:])})", flush=True)
        time.sleep(2.5)                      # long enough for the page to see "starting"
        sys.stdout.flush()
        if srv := srv_box.get("srv"):
            srv.socket.close()
        os.execv(argv[0], argv)

    def make_engine(lib: Library) -> Engine:
        e = Engine(*lib.chosen(), HERE, on_ready=become_app, practice=practice, skip=skip)
        e.start()
        return e

    api = IntakeAPI(library, make_engine, setup_mode=True, practice=practice)

    class Server(ThreadingHTTPServer):
        daemon_threads = True
        request_queue_size = 64

    srv = srv_box["srv"] = Server(("127.0.0.1", port), make_handler(api))
    where = f" in {library.root}" if library.root else ""
    print(f"No library{where} yet. Set it up at http://127.0.0.1:{port}/setup  (Ctrl-C to stop)", flush=True)
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass
    except OSError:                          # the socket closed under it: become_app is exec'ing
        threading.Event().wait()
