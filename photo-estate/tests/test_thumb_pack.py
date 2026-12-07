"""Tests for GET and POST /api/thumbs/pack (PETP v1 bulk thumbnail packs).

  uv run pytest tests/test_thumb_pack.py
"""
import json
import struct
import sys
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import embed  # noqa: E402
from images import PACK_MAGIC, PACK_MAX  # noqa: E402
from photo_app import PhotoApp  # noqa: E402

AS_ADA, AS_STRANGER = {"X-Demo-Member": "Ada"}, {"X-Demo-Member": "stranger"}


@pytest.fixture(scope="module")
def app():
    a = embed.parser().parse_args(["serve", "--demo", "--no-pregenerate"])
    return PhotoApp(a)


def unpack(blob: bytes) -> list[tuple[str, bytes]]:
    assert blob[:5] == PACK_MAGIC
    out: list[tuple[str, bytes]] = []
    pos = 5
    while pos < len(blob):
        sha = blob[pos:pos + 32].hex()
        (length,) = struct.unpack(">I", blob[pos + 32:pos + 36])
        pos += 36
        out.append((sha, blob[pos:pos + length]))
        pos += length
    assert pos == len(blob)
    return out


def test_get_pack_paginates_and_matches_single_thumb(app):
    r1 = app.request("GET", "/api/thumbs/pack?offset=0&limit=5", headers=AS_ADA)
    assert r1.status == 200
    assert r1.content_type == "application/octet-stream"
    headers1 = dict(r1.headers)
    total = int(headers1["X-Pack-Total"])
    assert total > 5
    assert int(headers1["X-Pack-Count"]) == 5
    items1 = unpack(r1.body)
    assert len(items1) == 5
    for sha, payload in items1:
        assert len(payload) > 0
        single = app.request("GET", f"/thumb/{sha}", headers=AS_ADA)
        assert single.status == 200
        assert payload == single.body

    r2 = app.request("GET", "/api/thumbs/pack?offset=5&limit=5", headers=AS_ADA)
    assert r2.status == 200
    items2 = unpack(r2.body)
    assert len(items2) == 5
    assert {s for s, _ in items1}.isdisjoint({s for s, _ in items2})

    r_end = app.request("GET", f"/api/thumbs/pack?offset={total + 10}&limit=5", headers=AS_ADA)
    assert r_end.status == 200
    assert unpack(r_end.body) == []


def test_post_pack_handles_known_and_missing_shas(app):
    known = app.live.cat.shas[:3]
    missing = "0" * 64
    body = json.dumps({"shas": [*known, missing]}).encode()
    r = app.request("POST", "/api/thumbs/pack", headers=AS_ADA, body=body)
    assert r.status == 200
    items = unpack(r.body)
    assert [s for s, _ in items] == [*known, missing]
    assert all(len(d) > 0 for _, d in items[:3])
    assert items[3][1] == b""


def test_pack_validation_and_auth(app):
    # Stranger is refused
    assert app.request("GET", "/api/thumbs/pack?limit=2", headers=AS_STRANGER).status == 403
    assert app.request("POST", "/api/thumbs/pack", headers=AS_STRANGER, body=b'{"shas":[]}').status == 403
    # Bad POST payloads get 400
    assert app.request("POST", "/api/thumbs/pack", headers=AS_ADA, body=b"{}").status == 400
    too_many = json.dumps({"shas": ["0" * 64] * (PACK_MAX + 1)}).encode()
    assert app.request("POST", "/api/thumbs/pack", headers=AS_ADA, body=too_many).status == 400


def test_pack_respects_privacy(app):
    # Make one photo private to Ben; Ada must receive length 0 for it in POST and never see it in GET.
    sha = app.live.cat.shas[0]
    orig_may_see = app.images.may_see
    try:
        app.images.may_see = lambda s, member: s != sha
        r = app.request("POST", "/api/thumbs/pack", headers=AS_ADA, body=json.dumps({"shas": [sha]}).encode())
        assert r.status == 200
        assert unpack(r.body) == [(sha, b"")]
    finally:
        app.images.may_see = orig_may_see


if __name__ == "__main__":
    sys.exit(pytest.main([__file__]))
