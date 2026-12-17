"""
http_util.py — what the photo app's HTTP servers share (standard library only): a response as a value,
bounded JSON bodies, query parameters that answer 400 instead of failing, and who may do what.

  Response(status, body, content_type, cache, headers)   frozen; Response.of(module tuple | None) -> Response
  RouteAnswer                                            the type of what Response.of takes (a route module's answer)
  json_response(obj, status=200) -> Response             application/json, no-store
  NOT_FOUND                                              404 text/plain
  HTTPError(status, message)                             raised by the parsers below; .response is a JSON {"error"}
  Request(method, target, headers, body, local)          one request, as PhotoApp.handle takes it
  Headers                                                what Request.headers is: a dict or the handler's Message
  content_length(headers) -> int                         0 when absent; HTTPError 400 when not a whole number
  read_body(rfile, headers, limit=MAX_BODY) -> bytes     the body; 413 over `limit` (left unread: close the connection)
  parse_json(raw) -> object                              an empty body is {}; HTTPError 400 when it is not JSON
  read_json(rfile, headers, limit=MAX_BODY) -> object    read_body, then parse_json
  BodyHandler                                            the request handler every keep-alive server here starts from: a body
                                                         nobody read ends the connection
  guard(request) -> Response | None                      403 for a write (or a GET that writes: WRITING_GETS) sent by a page
                                                         of another site, or for a Host that is not this app's; None lets it on
  local_request(headers, port) -> bool                   whether one with no proxy's headers is this computer's own (is_local)
  own_hosts() -> frozenset                               the names the app is published at: PHOTO_ESTATE_HOSTS
  int_param(qs, name, default, min=, max=) -> int        a whole number, clamped to [min, max]; 400 on garbage
  byte_range(header, size) -> (first, last) | None       a Range header's one range, for a file of `size` bytes
  Auth.PUBLIC | MEMBER | SYSADMIN | LOCAL                 who may make a request; Auth.allows(member)

Who may do what. Every request is for a member (members.py) or for nobody: PhotoApp.who() finds it from
the `Tailscale-User-Login` header that `tailscale serve` adds (the demo's own header or cookie instead,
with --demo). A request `local` comes from this computer itself, not through `tailscale serve`,
and was sent to this computer's own name, not by another site's page (intake/server.py's is_local): that is where the headless agent (tasks.py), an MCP client and the CLI's
tools run, and whoever is there can already change the catalog's files, so it is the sysadmin. MEMBER (an
active member, whatever its role) is what every request takes unless photo_app.ROUTE_AUTH says otherwise;
SYSADMIN is for the pages that let people in and that reach the computer itself; PUBLIC is only what a
browser needs to ask to be let in. LOCAL (this computer only) is for a route that must not be open to any
member; none needs it today.

Phone uploads stream to disk and are not JSON: they never go through read_body (admin.py has its own
limits). MAX_BODY is for the JSON bodies every other POST takes: a change set or album of a few
thousand photos with their reasons is well under it.
"""
from __future__ import annotations

import enum
import json
import os
from dataclasses import dataclass, field
from http.server import BaseHTTPRequestHandler
from types import MappingProxyType
from typing import Any, Iterable, Mapping, Protocol, TypeAlias
from urllib.parse import urlsplit

MAX_BODY = 8 * 1024 * 1024     # bytes of JSON a POST may carry


@dataclass(frozen=True)
class Response:
    """What a route answers. `headers` are extra headers (an "ETag" among them makes the answer
    revalidatable: the handler answers 304 to a matching If-None-Match). Immutable, headers included."""
    status: int
    body: bytes = b""
    content_type: str = "text/plain"
    cache: str = "no-store"
    headers: Mapping[str, str] = field(default_factory=dict)

    def __post_init__(self):
        object.__setattr__(self, "headers", MappingProxyType(dict(self.headers)))

    @property
    def etag(self) -> str | None:
        return self.headers.get("ETag")

    @classmethod
    def of(cls, got: RouteAnswer) -> Response:
        """A module's answer: a Response, or (status, body, content type[, Cache-Control[, headers]]).
        None (not ours) is a 404."""
        if isinstance(got, Response):
            return got
        if got is None:
            return NOT_FOUND
        match got:
            case (code, body, ctype):
                return cls(code, body, ctype)
            case (code, body, ctype, cache):
                return cls(code, body, ctype, cache)
            case (code, body, ctype, cache, headers):
                return cls(code, body, ctype, cache, dict(headers))
        raise ValueError(f"not a route's answer: a tuple of {len(got)}")

    def json(self) -> Any:
        """The body, read as JSON (for tests)."""
        return json.loads(self.body) if self.body else None


# What a route module's handle() answers, before Response.of makes it a Response: a Response, None (not
# this module's route), or the legacy tuple (status, body, content type[, Cache-Control[, headers]]).
RouteAnswer: TypeAlias = (Response | tuple[int, bytes, str] | tuple[int, bytes, str, str]
                          | tuple[int, bytes, str, str, Mapping[str, str]] | None)


def json_response(obj, status: int = 200, headers: Mapping[str, str] | None = None) -> Response:
    return Response(status, json.dumps(obj, separators=(",", ":")).encode(), "application/json", "no-store",
                    headers or {})


NOT_FOUND = Response(404, b"not found", "text/plain", "no-store")


class HTTPError(Exception):
    """A request that can't be answered as asked: 400 (malformed), 403 (not allowed), 413 (too large)."""

    def __init__(self, status: int, message: str):
        super().__init__(message)
        self.status, self.message = status, message

    @property
    def response(self) -> Response:
        return json_response({"error": self.message}, self.status)


FORBIDDEN = HTTPError(403, "not allowed").response


class Headers(Protocol):
    """A request's headers: a dict (tests, PhotoApp.request) or the handler's email.message.Message
    (whose get() ignores case)."""
    def get(self, name: str, default: Any = None, /) -> Any: ...
    def keys(self) -> Iterable[str]: ...
    def __getitem__(self, name: str, /) -> Any: ...


@dataclass(frozen=True)
class Request:
    """One request as PhotoApp.handle takes it. `target` is the path with its query string; `local` is
    is_local() of the connection it came on (see the module docstring)."""
    method: str
    target: str
    headers: Headers = field(default_factory=dict)
    body: bytes = b""
    local: bool = False


def content_length(headers) -> int:
    raw = (headers.get("Content-Length") or "").strip()
    if not raw:
        return 0
    if not (raw.isascii() and raw.isdigit()):    # also refuses "-1", "1e3" and "²"
        raise HTTPError(400, "Content-Length must be a whole number")
    return int(raw)


def read_body(rfile, headers, limit: int = MAX_BODY) -> bytes:
    """The request's body, at most `limit` bytes. Over it, HTTPError 413 with nothing read: the caller
    must close the connection, or the unread body would be taken for the next request. A body sent in
    chunks is a 411: no client of this app sends one, and nothing here reads one."""
    if headers.get("Transfer-Encoding"):
        raise HTTPError(411, "send the body with a Content-Length")
    n = content_length(headers)
    if n > limit:
        raise HTTPError(413, f"the body is over {limit} bytes")
    return rfile.read(n) if n else b""


def parse_json(raw: bytes):
    """A JSON body. An empty one is {} (a POST that needs no arguments sends none)."""
    if not raw or not raw.strip():
        return {}
    try:
        return json.loads(raw)
    except ValueError:               # JSONDecodeError and UnicodeDecodeError
        raise HTTPError(400, "the body is not JSON") from None


def read_json(rfile, headers, limit: int = MAX_BODY):
    return parse_json(read_body(rfile, headers, limit))


class BodyHandler(BaseHTTPRequestHandler):
    """A connection carries another request only after this one's body has been read to its end. Whoever reads a
    body says so (body_read); until then a request with one closes its connection when it is answered, whatever
    its method or path, so bytes nobody read are never taken for a request. A request whose length can be read two
    ways (more than one Content-Length, or one beside Transfer-Encoding) is a 400."""
    client_closes = True       # the client asked to close (or speaks HTTP/1.0), or the body has no length to read to

    def parse_request(self) -> bool:
        if not super().parse_request():
            return False
        lengths, chunked = self.headers.get_all("Content-Length") or [], self.headers.get_all("Transfer-Encoding")
        if len(lengths) > 1 or (lengths and chunked):
            self.send_error(400, "Ambiguous request length")     # (and it closes the connection)
            return False
        self.client_closes = self.close_connection or bool(chunked)
        if chunked or (lengths and lengths[0].strip() != "0"):
            self.close_connection = True
        return True

    def body_read(self) -> None:
        """The whole body was read: the connection stays open if the client wants it to."""
        self.close_connection = self.client_closes


def int_param(qs: Mapping, name: str, default: int, *, min: int | None = None, max: int | None = None) -> int:
    """`qs` as parse_qs gives it ({name: [values]}). Absent or empty is `default`; otherwise a whole
    number (optionally signed), clamped to [min, max]; anything else is HTTPError 400."""
    v = qs.get(name)
    raw = (v[0] if isinstance(v, (list, tuple)) else v) if v else ""
    raw = str(raw).strip()
    if not raw:
        n = default
    else:
        try:
            n = int(raw)
        except ValueError:
            raise HTTPError(400, f"{name} must be a whole number") from None
    if min is not None and n < min:
        n = min
    if max is not None and n > max:
        n = max
    return n


def byte_range(header: str | None, size: int) -> tuple[int, int] | None:
    """The bytes a `Range` header asks for, as (first, last), both inclusive and inside the file. None when
    there is no header, or it is one this server answers with the whole file (not `bytes=`, several ranges,
    or not numbers: RFC 9110 lets a server ignore a Range it does not understand). ValueError when it is
    well formed and cannot be satisfied (it starts at or after the end, or asks for the last 0 bytes): a 416."""
    if not header or not header.strip().lower().startswith("bytes="):
        return None
    spec = header.strip()[6:].strip()
    first, dash, last = spec.partition("-")
    first, last = first.strip(), last.strip()
    if "," in spec or not dash or not ((first == "" or first.isascii() and first.isdigit())
                                       and (last == "" or last.isascii() and last.isdigit())) or (first == last == ""):
        return None
    if first == "":                      # the last N bytes
        n = int(last)
        if n == 0 or size == 0:
            raise ValueError("unsatisfiable")
        return max(0, size - n), size - 1
    start = int(first)
    if start >= size:
        raise ValueError("unsatisfiable")
    end = min(int(last), size - 1) if last else size - 1
    if end < start:
        return None
    return start, end


# Who is asking is known from the connection, so a page of any site a member opens could send a request that
# arrives as theirs. Every server here asks guard() before it routes a request (or reads its body).
READS = ("GET", "HEAD", "OPTIONS")
# GETs that write something: the query log, questions dealt to the inbox (stories.deal), the disk measured again
WRITING_GETS = ("/api/log", "/api/inbox", "/api/questions", "/api/stats")


def forwarded(headers) -> bool:
    """The request came through a proxy (`tailscale serve`, Caddy), which says for whom, or from where."""
    return bool(headers.get("Tailscale-User-Login") or headers.get("X-Forwarded-For") or headers.get("Forwarded"))


def split_host(value: str | None) -> tuple[str, int | None]:
    """A Host header's (name, port), the name in lower case; ("", None) for one that cannot be read."""
    try:
        u = urlsplit(f"//{(value or '').strip()}")
        return (u.hostname or "").rstrip("."), u.port
    except ValueError:
        return "", None


LOOPBACK = frozenset({"127.0.0.1", "localhost", "::1"})
HOSTS_ENV = "PHOTO_ESTATE_HOSTS"


def own_hosts() -> frozenset[str]:
    """The names this app is published at through a proxy, from PHOTO_ESTATE_HOSTS (commas or spaces between them,
    a port allowed and not looked at). Empty when it is not set."""
    return frozenset(n for x in os.environ.get(HOSTS_ENV, "").replace(",", " ").split() if (n := split_host(x)[0]))


def known_host(headers) -> bool:
    """Whether the request was sent to a name of this app's: this computer's own, or one of own_hosts(). Any other
    name that leads here was pointed here by someone else. Through a proxy any name is taken until own_hosts() is
    set, so nobody is locked out by not having set it; with no Host at all it was no browser."""
    if headers.get("Host") is None:
        return True
    name, ours = split_host(headers.get("Host"))[0], own_hosts()
    return name in LOOPBACK or name in ours or (forwarded(headers) and not ours)


def local_request(headers, port: int) -> bool:
    """Whether a request that came from this computer is its own, so the sysadmin's: no proxy forwarded it, and it was
    sent to this computer by its own name. A browser's (it has an Origin, or any Sec-Fetch- header) must also
    be to the port this is served on, and not from another site's page."""
    if forwarded(headers):
        return False
    browser = any(k.lower() == "origin" or k.lower().startswith("sec-fetch-") for k in headers.keys())
    if headers.get("Host") is None:
        return not browser
    name, to = split_host(headers.get("Host"))
    return name in LOOPBACK and (not browser or ((to or 80) == port and not cross_site(headers)))


def cross_site(headers) -> bool:
    """A browser says a page of another site (or another app of this one) made this request: Sec-Fetch-Site is
    neither same-origin nor none (typed, or a bookmark), or Origin is not the address the request was sent to.
    False when it has neither header: the iPhone app, the phone's system uploader, a script or an agent, none of
    which another site's page can drive."""
    site, origin = headers.get("Sec-Fetch-Site"), headers.get("Origin")
    if site is not None and site.strip().lower() not in ("same-origin", "none"):
        return True
    if origin is None:
        return False
    scheme, sep, host = origin.strip().lower().partition("://")
    if not sep or scheme not in ("http", "https"):           # "null": a sandboxed page, or one that hides where it is
        return True
    said = (headers.get("X-Forwarded-Proto") or ("" if forwarded(headers) else "http")).split(",")[0].strip().lower()
    if said and said != scheme:
        return True
    usual = 443 if scheme == "https" else 80
    (name, port), (own, own_port) = split_host(host), split_host(headers.get("Host"))
    return not name or (name, port or usual) != (own, own_port or usual)


def guard(req: Request) -> Response | None:
    """None, or the 403 for a request sent to a name that is not this app's, and for one that another site's page
    sent and that would change something."""
    if not known_host(req.headers):
        return json_response({"error": f"this app does not answer to that name; if it should, add it to {HOSTS_ENV}"}, 403)
    if (req.method not in READS or urlsplit(req.target).path in WRITING_GETS) and cross_site(req.headers):
        return json_response({"error": "cross-origin requests are refused"}, 403)
    return None


class Auth(enum.Enum):
    PUBLIC = "public"         # anyone who can reach the app, member or not
    MEMBER = "member"         # an active member, or this computer
    SYSADMIN = "sysadmin"     # an active sysadmin, or this computer
    LOCAL = "local"           # this computer only

    def allows(self, member) -> bool:
        """`member`: who the request is for (members.Member: .active, .is_sysadmin, .local), or None."""
        if self is Auth.PUBLIC:
            return True
        if member is None:
            return False
        if self is Auth.LOCAL:
            return member.local
        if self is Auth.SYSADMIN:
            return member.local or member.is_sysadmin
        return member.local or member.active
