"""Tests for Phase A Slice A1: Library scope (everyone/mine/private), contributor filtering,
multi-sharer privacy attribution, sync feed sharers/private fields, and member default_scope preferences."""
from __future__ import annotations

import sqlite3
import sys
import time
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))

import embed  # noqa: E402
import private  # noqa: E402
from photo_app import PhotoApp  # noqa: E402

ADA, BEN, CLEO = {"X-Demo-Member": "ada"}, {"X-Demo-Member": "ben"}, {"X-Demo-Member": "cleo"}


@pytest.fixture
def env():
    a = embed.parser().parse_args(["serve", "--demo", "--no-pregenerate"])
    app = PhotoApp(a)
    shas = app.live.cat.shas[:6]
    ada = app.roster["ada"].id
    ben = app.roster["ben"].id
    cleo = app.roster["cleo"].id
    assert ada and ben and cleo

    # Assign deterministic sharers on the first 6 demo photos:
    # shas[0]: Ada only (shared)
    # shas[1]: Ben only (shared)
    # shas[2]: Ben only (withdrawn -> strictly private to Ben)
    # shas[3]: Ada + Ben (both shared)
    # shas[4]: Ada + Ben (Ada withdrew hers; Ben still shares -> visible to Cleo with ONLY Ben as sharer!)
    # shas[5]: no sharer row -> legacy photo owned by first sysadmin (Ada)
    con = sqlite3.connect(app.a.db)
    with con:
        con.execute("INSERT INTO sharers(sha256, member_id, shared_at) VALUES (?,?,?)", (shas[0], ada, "2026-01-01"))
        con.execute("INSERT INTO sharers(sha256, member_id, shared_at) VALUES (?,?,?)", (shas[1], ben, "2026-01-02"))
        con.execute("INSERT INTO sharers(sha256, member_id, shared_at) VALUES (?,?,?)", (shas[2], ben, "2026-01-03"))
        con.execute("INSERT INTO sharers(sha256, member_id, shared_at) VALUES (?,?,?)", (shas[3], ada, "2026-01-04"))
        con.execute("INSERT INTO sharers(sha256, member_id, shared_at) VALUES (?,?,?)", (shas[3], ben, "2026-01-04"))
        con.execute("INSERT INTO sharers(sha256, member_id, shared_at) VALUES (?,?,?)", (shas[4], ada, "2026-01-05"))
        con.execute("INSERT INTO sharers(sha256, member_id, shared_at) VALUES (?,?,?)", (shas[4], ben, "2026-01-05"))
    private.change(con, ben, [shas[2]], True)
    private.change(con, ada, [shas[4]], True)
    con.close()

    app.reload_whole = True
    app.reload_catalog()
    app.relook()
    app.feed_update()
    return app, shas, ada, ben, cleo


def test_default_scope_by_role_and_self_update(env):
    app, _shas, _ada, _ben, _cleo = env
    assert app.request("GET", "/api/me", ADA).json()["default_scope"] == "everyone"
    assert app.request("GET", "/api/me", BEN).json()["default_scope"] == "mine"
    assert app.request("GET", "/api/me", CLEO).json()["default_scope"] == "mine"

    updated = app.request("POST", "/api/me", BEN, {"default_scope": "everyone"})
    assert updated.status == 200
    assert updated.json()["default_scope"] == "everyone"
    assert app.request("GET", "/api/me", BEN).json()["default_scope"] == "everyone"

    bad = app.request("POST", "/api/me", BEN, {"default_scope": "bogus"})
    assert bad.status == 400


def test_scope_everyone_mine_private_and_sharer_filter(env):
    app, shas, ada, ben, _cleo = env

    # Ben's Mine: shas[1], shas[2] (private), shas[3], shas[4]
    r_mine = app.request("GET", "/api/search?scope=mine&limit=500&dedupe=0", BEN).json()
    assert {x["sha"] for x in r_mine["results"]} == {shas[1], shas[2], shas[3], shas[4]}

    # Ben's Everyone: excludes Ben's strictly private shas[2], includes shared family photos
    r_ev = app.request("GET", "/api/search?scope=everyone&limit=500&dedupe=0", BEN).json()
    ev_shas = {x["sha"] for x in r_ev["results"]}
    assert shas[2] not in ev_shas
    assert {shas[0], shas[1], shas[3], shas[4], shas[5]} <= ev_shas

    # Ben's Private: only shas[2]
    r_priv = app.request("GET", "/api/search?scope=private&limit=500&dedupe=0", BEN).json()
    assert {x["sha"] for x in r_priv["results"]} == {shas[2]}

    # Cleo filtering by sharer=Ada: sees shas[0], shas[3], shas[5], NOT shas[4] (Ada withdrew her copy!)
    r_by_ada = app.request("GET", f"/api/search?sharer={ada}&limit=500&dedupe=0", CLEO).json()
    by_ada_shas = {x["sha"] for x in r_by_ada["results"]}
    assert {shas[0], shas[3], shas[5]} <= by_ada_shas
    assert shas[4] not in by_ada_shas
    assert shas[1] not in by_ada_shas

    # Multi-sharer privacy attribution check on shas[4]:
    # Cleo sees ONLY Ben in sharers (never leaks Ada's withdrawn copy)
    p4_cleo = app.request("GET", f"/api/photos/{shas[4]}", CLEO).json()
    assert p4_cleo["sharers"] == [ben]
    # Ada sees herself and Ben (plus private='withdrawn')
    p4_ada = app.request("GET", f"/api/photos/{shas[4]}", ADA).json()
    assert set(p4_ada["sharers"]) == {ada, ben}
    assert p4_ada["private"] == "withdrawn"

    # /api/periods honors scope=mine
    per_ben = app.request("GET", "/api/periods?scope=mine&dedupe=0", BEN).json()
    assert per_ben["matching"] == 4


def test_info_member_counts_and_sync_feed_carry_sharers_and_private(env):
    app, shas, ada, ben, _cleo = env

    info_ben = app.request("GET", "/api/info", BEN).json()
    assert info_ben["private_count"] == 1
    by_id = {m["id"]: m for m in info_ben["members"]}
    assert by_id[ben]["n"] == 3  # shas[1], shas[3], shas[4] (excludes strictly private shas[2])
    assert by_id[ada]["n"] == app.live.cat.N - 3  # everything except shas[1], shas[2], shas[4]

    # Sync feed for Ben carries `sharers` and `private`
    sync_ben = app.request("GET", "/api/sync", BEN).json()
    rows = {r["sha"]: r for r in sync_ben["photos"]}
    assert rows[shas[2]]["private"] == "withdrawn"
    assert rows[shas[2]]["sharers"] == [ben]
    assert rows[shas[4]]["sharers"] == [ben]
    assert "private" not in rows[shas[1]]

    # When Ben releases shas[2], wait for background feed_update to settle, then next sync page updates its row
    res = app.request("POST", "/api/private", BEN, {"shas": [shas[2]], "private": False})
    assert res.status == 200
    end = time.time() + 10
    while app.settling or app.reload_state["state"] != "idle":
        assert time.time() < end
        time.sleep(0.01)
    sync_ben2 = app.request(
        "GET",
        f"/api/sync?epoch={sync_ben['epoch']}&since={sync_ben['since']}&after={sync_ben['after']}",
        BEN,
    ).json()
    updated_rows = {r["sha"]: r for r in sync_ben2["photos"]}
    assert shas[2] in updated_rows
    assert "private" not in updated_rows[shas[2]]


@pytest.mark.parametrize("scope", ["everyone", "mine", "private"])
def test_layout_honors_scope(env, scope):
    app, _shas, _ada, _ben, _cleo = env
    per = app.request("GET", f"/api/periods?scope={scope}", BEN).json()
    lay = app.request("GET", f"/api/layout?scope={scope}", BEN)
    assert lay.status == 200
    assert len(lay.body) == per["matching"]


def test_self_service_upload_policy_and_manual_posture(env):
    app, _shas, _ada, _ben, _cleo = env
    # Regular member Ben switches himself to 'manual' (Private by Default) via POST /api/me
    r = app.request("POST", "/api/me", BEN, {"upload_policy": "manual"})
    assert r.status == 200 and r.json()["upload_policy"] == "manual"
    assert app.request("GET", "/api/me", BEN).json()["upload_policy"] == "manual"

    # Both default_scope and upload_policy can be updated together
    r2 = app.request("POST", "/api/me", BEN, {"default_scope": "everyone", "upload_policy": "review_flagged"})
    assert r2.status == 200
    assert r2.json()["default_scope"] == "everyone"
    assert r2.json()["upload_policy"] == "review_flagged"

    # Invalid policy rejected with 400; role/status cannot be escalated via /api/me
    bad = app.request("POST", "/api/me", BEN, {"upload_policy": "bogus"})
    assert bad.status == 400
    esc = app.request("POST", "/api/me", BEN, {"role": "sysadmin", "upload_policy": "manual"})
    assert esc.status == 200
    assert esc.json()["role"] == "member"
    assert esc.json()["upload_policy"] == "manual"

    # Reset Ben back to original review + mine
    app.request("POST", "/api/me", BEN, {"default_scope": "mine", "upload_policy": "review"})
