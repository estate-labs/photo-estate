"""Tests for deploy/backup-to-mini.sh and deploy/drain-estate-inbox.sh (append-only backup + unplugged SSD inbox failover)."""
from __future__ import annotations

import os
import shutil
import subprocess
import time
from pathlib import Path

import pytest

pytestmark = pytest.mark.skipif(shutil.which("rsync") is None, reason="rsync required")

ROOT = Path(__file__).resolve().parent.parent
BACKUP = ROOT / "deploy" / "backup-to-mini.sh"
DRAIN = ROOT / "deploy" / "drain-estate-inbox.sh"


def _write(path: Path, data: bytes) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(data)


def _env(tmp_path: Path, *, drive: Path, min_free_gb: int = 0) -> dict[str, str]:
    env = dict(os.environ)
    env.update({
        "SRC": str(tmp_path / "src"),
        "DB": str(tmp_path / "missing.db"),
        "REMOTE": "",
        "REMOTE_DRIVE": str(drive),
        "REMOTE_INBOX": str(tmp_path / "inbox"),
        "REMOTE_DRAIN": str(DRAIN),
        "LOCAL_MANIFEST": str(tmp_path / "state" / "manifest.txt"),
        "PENDING_FILE": str(tmp_path / "state" / "inbox-pending"),
        "BACKUP_LOCK": str(tmp_path / "backup.lock"),
        "DRAIN_LOCK": str(tmp_path / "drain.lock"),
        "CHECK_MOUNT": "0",
        "SKIP_DB_BACKUP": "1",
        "MIN_INBOX_FREE_GB": str(min_free_gb),
        "KEEP_INBOX_CATALOG_BACKUPS": "2",
    })
    return env


def test_mounted_sync_then_unplugged_incremental_spool_then_mount_drain(tmp_path):
    src = tmp_path / "src"
    drive = tmp_path / "drive"
    inbox = tmp_path / "inbox"
    unplugged = tmp_path / "unplugged_drive"  # does not exist -> simulates unplugged external drive

    # Initial library + existing backup drive with store/
    _write(src / "store" / "aa" / "bb" / ("a" * 64 + ".jpg"), b"photo-1")
    _write(src / "iphone" / "m1" / "IMG_1.JPG", b"upload-1")
    _write(src / "catalog-backups" / "estate-01.db", b"db-1")
    (drive / "store").mkdir(parents=True)

    # 1. Mounted sync: direct copy to drive + manifest created; inbox remains empty
    r1 = subprocess.run(["bash", str(BACKUP)], env=_env(tmp_path, drive=drive), capture_output=True, text=True, check=True)
    assert "direct backup complete" in r1.stdout
    assert (drive / "store" / "aa" / "bb" / ("a" * 64 + ".jpg")).read_bytes() == b"photo-1"
    assert (drive / "iphone" / "m1" / "IMG_1.JPG").read_bytes() == b"upload-1"
    assert (drive / "catalog-backups" / "estate-01.db").read_bytes() == b"db-1"
    assert not (inbox / "store").exists()
    manifest_lines = (inbox / ".manifest").read_text().splitlines()
    assert len(manifest_lines) == 3

    # 2. Drive is unplugged; new photo, new upload, and 3 new catalog backups arrive on home-compute
    _write(src / "store" / "cc" / "dd" / ("b" * 64 + ".heic"), b"photo-2")
    _write(src / "iphone" / "m1" / "IMG_2.HEIC", b"upload-2")
    for idx in (2, 3, 4):
        p = src / "catalog-backups" / f"estate-0{idx}.db"
        _write(p, f"db-{idx}".encode())
        # Ensure distinct mtimes so ls -1t retention keeps the newest 2 deterministically
        os.utime(p, (time.time() + idx * 10, time.time() + idx * 10))

    r2 = subprocess.run(["bash", str(BACKUP)], env=_env(tmp_path, drive=unplugged), capture_output=True, text=True, check=True)
    assert "SPOOLED 4 incremental file(s)" in r2.stdout

    # ONLY incremental files landed in inbox — old photo-1 MUST NOT be copied onto internal SSD!
    assert not (inbox / "store" / "aa" / "bb" / ("a" * 64 + ".jpg")).exists()
    assert (inbox / "store" / "cc" / "dd" / ("b" * 64 + ".heic")).read_bytes() == b"photo-2"
    assert (inbox / "iphone" / "m1" / "IMG_2.HEIC").read_bytes() == b"upload-2"
    # Catalog backups in inbox capped to latest 2 (03 and 04 spooled; 02 skipped on sender side)
    assert sorted(p.name for p in (inbox / "catalog-backups").iterdir()) == ["estate-03.db", "estate-04.db"]

    # 2b. Second unplugged day: new DB snapshot arrives -> remote inbox prunes estate-03.db to keep cap at 2
    p5 = src / "catalog-backups" / "estate-05.db"
    _write(p5, b"db-5")
    os.utime(p5, (time.time() + 50, time.time() + 50))
    r2b = subprocess.run(["bash", str(BACKUP)], env=_env(tmp_path, drive=unplugged), capture_output=True, text=True, check=True)
    assert "SPOOLED 4 incremental file(s)" in r2b.stdout
    assert sorted(p.name for p in (inbox / "catalog-backups").iterdir()) == ["estate-04.db", "estate-05.db"]
    pending = tmp_path / "state" / "inbox-pending"
    assert pending.exists()

    # 2c. --drain-only while still unplugged exits cleanly and keeps pending marker
    r2c = subprocess.run(
        ["bash", str(BACKUP), "--drain-only"], env=_env(tmp_path, drive=unplugged), capture_output=True, text=True, check=True
    )
    assert "waiting" in r2c.stdout
    assert pending.exists()

    # 3. Drive is plugged back in: --drain-only (5-min SSH timer) drains inbox and clears pending marker
    r3 = subprocess.run(
        ["bash", str(BACKUP), "--drain-only"], env=_env(tmp_path, drive=drive), capture_output=True, text=True, check=True
    )
    assert "inbox drained" in r3.stdout
    assert not pending.exists()

    # Everything spooled moved onto the external drive, and inbox has zero files left (only .manifest)
    assert (drive / "store" / "cc" / "dd" / ("b" * 64 + ".heic")).read_bytes() == b"photo-2"
    assert (drive / "iphone" / "m1" / "IMG_2.HEIC").read_bytes() == b"upload-2"
    assert (drive / "catalog-backups" / "estate-05.db").read_bytes() == b"db-5"
    remaining = [p for p in inbox.rglob("*") if p.is_file() and p.name != ".manifest"]
    assert remaining == []
    assert "store/cc/dd/" + ("b" * 64 + ".heic") in (inbox / ".manifest").read_text()

    # 4. Next backup while mounted catches up estate-02.db & estate-03.db without overwriting anything
    r4 = subprocess.run(["bash", str(BACKUP)], env=_env(tmp_path, drive=drive), capture_output=True, text=True, check=True)
    assert "direct backup complete (9 files confirmed" in r4.stdout
    assert (drive / "catalog-backups" / "estate-02.db").read_bytes() == b"db-2"
    assert (drive / "catalog-backups" / "estate-03.db").read_bytes() == b"db-3"


def test_refuses_unplugged_spool_without_manifest_or_low_space(tmp_path):
    src = tmp_path / "src"
    unplugged = tmp_path / "unplugged_drive"
    _write(src / "store" / "aa" / "bb" / ("a" * 64 + ".jpg"), b"photo-1")

    # No manifest yet -> refuses to spool entire store onto SSD
    r_no_man = subprocess.run(["bash", str(BACKUP)], env=_env(tmp_path, drive=unplugged), capture_output=True, text=True)
    assert r_no_man.returncode != 0
    assert "no confirmed backup manifest" in r_no_man.stdout

    # Seed manifest, then test impossibly high MIN_INBOX_FREE_GB guard -> refuses cleanly
    _write(tmp_path / "inbox" / ".manifest", b"store/zz/yy/other.jpg\n")
    r_low = subprocess.run(["bash", str(BACKUP)], env=_env(tmp_path, drive=unplugged, min_free_gb=9999999),
                           capture_output=True, text=True)
    assert r_low.returncode != 0
    assert "guard" in r_low.stdout
