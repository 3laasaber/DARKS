"""The copy that is made every day without anybody asking for it."""

from __future__ import annotations

import sqlite3
import tarfile
import time
from pathlib import Path

import pytest
from fastapi.testclient import TestClient

from app.backup import daily as daily_module
from app.backup.daily import KEEP, DailyBackup
from app.backup.service import REDACTED, redact, redact_text
from app.config import AppConfig
from app.db import Database
from app.library.backup import FULL_PREFIX, BackupError, check_archive, restore_archive
from app.main import create_app
from app.paths import StorageLayout

DAY = 86400.0


@pytest.fixture()
def backup(tmp_path: Path) -> DailyBackup:
    config = AppConfig()
    printer_cfg = tmp_path / "printer.cfg"
    printer_cfg.write_text("[probe]\nz_offset: 2.1\n", encoding="utf-8")
    config.storage.backup_sources = [str(printer_cfg)]
    layout = StorageLayout.create(tmp_path / "storage")
    return DailyBackup(config, layout, Database(layout.database / "neptune.db"))


def read(path: Path, name: str) -> str:
    with tarfile.open(path) as archive:
        return archive.extractfile(name).read().decode("utf-8")


def newest(backup: DailyBackup) -> Path:
    return backup.layout.backups / backup.files()[0]["filename"]


# ------------------------------------------------------------------------ when
def test_it_is_due_once_a_day(backup: DailyBackup):
    assert backup.is_due()
    assert backup.run()
    assert not backup.is_due()
    assert backup.is_due(time.time() + DAY)


def test_switched_off_means_off(backup: DailyBackup):
    backup.set_enabled(False)
    assert not backup.is_due(time.time() + 9 * DAY)
    again = DailyBackup(backup.config, backup.layout, backup.db)
    assert again.status.enabled is False


def test_a_clock_that_is_behind_waits(backup: DailyBackup):
    """A Pi 5 with no network after a power cut can boot weeks in the past."""
    backup.run()
    assert not backup.is_due(time.time() - 30 * DAY)


def test_a_failure_is_reported_and_retried_later(backup: DailyBackup, monkeypatch):
    def full_card(*_args, **_kwargs):
        raise OSError("No space left on device")

    monkeypatch.setattr(daily_module, "create_archive", full_card)
    assert backup.run() is False
    assert backup.status.error_key == "backup.error.failed"
    assert backup.status.last_ok_at == 0
    assert not backup.is_due()
    assert backup.is_due(time.time() + daily_module.RETRY_SECONDS + 1)


def test_a_copy_that_does_not_open_is_not_kept(backup: DailyBackup, monkeypatch):
    def damaged(_path):
        raise BackupError("damaged")

    monkeypatch.setattr(daily_module, "check_archive", damaged)
    assert backup.run() is False
    assert backup.files() == []


# ------------------------------------------------------------------------ what
def test_it_holds_the_newest_data_and_printer_cfg(backup: DailyBackup):
    backup.db.set_state("order", "last one")
    assert backup.run()
    path = newest(backup)
    assert check_archive(path).database_bytes > 0
    assert "z_offset: 2.1" in read(path, "printer_config/printer.cfg")

    other = backup.layout.root / "elsewhere" / "neptune.db"
    restore_archive(path, database=other, models=other.parent / "m", thumbnails=other.parent / "t")
    assert Database(other).get_state("order") == "last one"


def test_no_credential_gets_into_a_copy(backup: DailyBackup, tmp_path: Path):
    config = backup.config
    config.server.api_token = "LEAK-1"
    config.moonraker.api_key = "LEAK-2"
    config.tuya.access_secret = "LEAK-3"
    config.notifications.ntfy.topic = "LEAK-4"
    config.notifications.ntfy.token = "LEAK-5"
    config.notifications.telegram.bot_token = "LEAK-6"
    config.notifications.heartbeat.url = "https://hc-ping.com/LEAK-7"
    config.notifications.webhook.url = "https://hooks.example/LEAK-8"
    config.notifications.webhook.headers = {"Authorization": "LEAK-9"}
    config.library.thingiverse_key = "LEAK-10"
    config.camera.rtsp_url = "rtsp://admin:LEAK-11@10.0.0.9/stream"
    moonraker = tmp_path / "moonraker.conf"
    moonraker.write_text("[notifier a]\nurl: tgram://LEAK-12/1\n[server]\nport: 7125\n", "utf-8")
    config.storage.backup_sources.append(str(moonraker))

    assert backup.run()
    path = newest(backup)
    everything = read(path, "config.redacted.yaml") + read(path, "printer_config/moonraker.conf")
    assert "LEAK" not in everything
    assert REDACTED in everything
    assert "port: 7125" in everything


def test_ordinary_settings_stay_readable():
    settings = {"camera": {"stream_url": "http://pi/webcam/?action=stream"}, "server": {"port": 8710}}
    assert redact(settings) == settings
    assert redact_text("[stepper_x]\nstep_pin: PE3\n") == "[stepper_x]\nstep_pin: PE3\n"


# ----------------------------------------------------------------------- where
def test_old_copies_go_and_full_archives_stay(backup: DailyBackup):
    full = backup.layout.backups / f"{FULL_PREFIX}20260101-000000.tar.gz"
    full.write_bytes(b"x")
    for index in range(KEEP + 3):
        (backup.layout.backups / f"neptune-data-old-{index:02}.tar.gz").write_bytes(b"x")
    assert backup.run()
    assert len(backup.files()) == KEEP
    assert full.exists()


def test_a_second_disk_gets_a_copy(backup: DailyBackup, tmp_path: Path, monkeypatch):
    stick = tmp_path / "usb"
    stick.mkdir()
    backup.config.storage.backup_mirror = str(stick)

    # The same folder with the disk unplugged: on the card, so not a second one.
    assert backup.run()
    assert backup.status.mirror_error_key == "backup.error.mirror_same_disk"
    assert list(stick.iterdir()) == []

    monkeypatch.setattr(daily_module, "_disk", lambda path: path == stick)
    backup._mirror(newest(backup))
    assert backup.status.mirror_error_key == ""
    assert [item.name for item in stick.iterdir()] == [newest(backup).name]


def test_a_missing_disk_does_not_fail_the_backup(backup: DailyBackup):
    backup.config.storage.backup_mirror = "/nowhere/usb"
    assert backup.run() is True
    assert backup.status.mirror_error_key == "backup.error.mirror_missing"


# --------------------------------------------------------------------- restore
def test_restoring_fills_the_open_database(backup: DailyBackup):
    """The service has the file open. It must see the restored data at once,
    and what it writes next must be in the same file."""
    db = backup.db
    db.set_state("order", "before")
    backup.run()
    db.set_state("order", "after")
    db.execute("CREATE TABLE newer (id TEXT)")

    restore_archive(
        newest(backup), database=db.path, models=backup.layout.models,
        thumbnails=backup.layout.thumbnails, keep_existing=False, live=db,
    )
    assert db.get_state("order") == "before"
    # A table a newer version added is still there for it to use.
    assert db.query("SELECT * FROM newer") == []

    db.set_state("order", "next")
    with sqlite3.connect(db.path) as other:
        assert other.execute("SELECT value FROM app_state WHERE key='order'").fetchone()[0] == '"next"'
    aside = next(db.path.parent.glob("*.replaced-*.db"))
    assert Database(aside).get_state("order") == "after"


# ------------------------------------------------------------------------- api
@pytest.fixture()
def client(tmp_path: Path):
    config = AppConfig()
    config.storage.root = str(tmp_path / "neptune")
    config.storage.backup_sources = []
    config.power.provider = "demo"
    with TestClient(create_app(config)) as test_client:
        yield test_client


def test_the_api_makes_lists_and_downloads_a_copy(client: TestClient):
    assert client.get("/api/backups/daily").json()["latest"] is None
    body = client.post("/api/backups/daily/run").json()
    assert body["error_key"] == "" and body["count"] == 1
    name = body["latest"]["filename"]
    assert name in [entry["filename"] for entry in client.get("/api/library/backups").json()]
    assert client.put("/api/backups/daily", json={"enabled": False}).json()["enabled"] is False

    # The phone's copy, coming back to a Pi with a new card.
    data = client.get(f"/api/library/backups/{name}/download").content
    reply = client.post("/api/library/backups/upload", files={"file": ("../../x.tar.gz", data)})
    assert reply.status_code == 200
    stored = reply.json()["filename"]
    assert stored.startswith("neptune-phone-") and "/" not in stored
    restored = client.post(
        "/api/library/backups/restore", json={"filename": stored, "keep_existing": False}
    ).json()
    assert restored["database_restored"] is True


def test_a_file_that_is_not_a_backup_is_not_stored(client: TestClient):
    reply = client.post("/api/library/backups/upload", files={"file": ("a.tar.gz", b"junk")})
    assert reply.status_code == 422
    assert client.get("/api/library/backups").json() == []


async def test_one_failure_sends_one_alert(client: TestClient, monkeypatch):
    services = client.app.state.services
    sent = []

    async def emit(kind, *_args, **_kwargs):
        sent.append(kind)

    def fail():
        services.daily_backup.status.error_key = "backup.error.failed"
        return False

    monkeypatch.setattr(services, "_emit_event", emit)
    monkeypatch.setattr(services.daily_backup, "run", fail)
    monkeypatch.setattr(services.daily_backup, "is_due", lambda: True)
    await services.check_daily_backup()
    await services.check_daily_backup()
    assert sent == ["backup_failed"]
