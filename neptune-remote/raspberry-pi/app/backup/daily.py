"""One small copy a day, without anybody remembering to make it.

It holds what cannot be typed in again: the database (orders, customers,
accounts, library entries, filament, history), printer.cfg, and the service's
settings with the secrets removed. Model files are not in it. They are large,
they rarely change, and copying them every day would wear out the card this is
here to protect against; a full library archive is still one button away.

A copy on the same card is lost with the card, so each one also goes to
``storage.backup_mirror`` when that is set, and the phone fetches the newest
one by itself when the app is opened.
"""

from __future__ import annotations

import logging
import os
import shutil
import time
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Any, Dict, List, Optional

import yaml

from ..config import AppConfig
from ..library.backup import (
    DAILY_PREFIX, BackupError, check_archive, create_archive, list_archives, prune,
)
from ..paths import StorageLayout, expand
from ..version import VERSION
from .service import redact, redact_text

log = logging.getLogger("neptune.backup.daily")

STATE_KEY = "backup.daily"
KEEP = 14
#: How long to leave a failure before trying again.
RETRY_SECONDS = 3600.0


def _disk(path: Path) -> int:
    return os.stat(path).st_dev


@dataclass
class DailyStatus:
    enabled: bool = True
    last_ok_at: float = 0.0
    last_attempt_at: float = 0.0
    #: ``backup.error.*`` keys, which the app translates. Empty when it worked.
    error_key: str = ""
    error_detail: str = ""
    mirror_ok_at: float = 0.0
    mirror_error_key: str = ""


class DailyBackup:
    def __init__(self, config: AppConfig, layout: StorageLayout, db: Any) -> None:
        self.config = config
        self.layout = layout
        self.db = db
        self.status = self._load()

    def _load(self) -> DailyStatus:
        saved = self.db.get_state(STATE_KEY, {})
        known = DailyStatus.__dataclass_fields__
        if not isinstance(saved, dict):
            return DailyStatus()
        return DailyStatus(**{key: value for key, value in saved.items() if key in known})

    def _save(self) -> None:
        self.db.set_state(STATE_KEY, asdict(self.status))

    def set_enabled(self, enabled: bool) -> None:
        self.status.enabled = bool(enabled)
        self._save()

    def files(self) -> List[Dict[str, Any]]:
        return list_archives(self.layout.backups, prefix=DAILY_PREFIX)

    def as_dict(self) -> Dict[str, Any]:
        files = self.files()
        return {
            **asdict(self.status),
            "latest": files[0] if files else None,
            "count": len(files),
            "mirror_configured": bool(self.config.storage.backup_mirror.strip()),
        }

    # ------------------------------------------------------------------ when
    def is_due(self, now: Optional[float] = None) -> bool:
        now = time.time() if now is None else now
        if not self.status.enabled:
            return False
        # A Pi that has just booted without a network can think it is last
        # month. Wait for the clock instead of making copies in the past.
        if now < self.status.last_ok_at:
            return False
        if self.status.error_key and 0 <= now - self.status.last_attempt_at < RETRY_SECONDS:
            return False
        return time.localtime(now)[:3] != time.localtime(self.status.last_ok_at)[:3]

    # ------------------------------------------------------------------ work
    def run(self) -> bool:
        """Make today's copy. Returns whether a checked copy now exists."""
        self.status.last_attempt_at = time.time()
        try:
            path = self._write()
        except (BackupError, OSError) as error:
            log.warning("Daily backup failed: %s", error)
            self.status.error_key = "backup.error.failed"
            self.status.error_detail = str(error)
            self._save()
            return False

        self.status.last_ok_at = time.time()
        self.status.error_key = self.status.error_detail = ""
        self._mirror(path)
        self._save()
        prune(self.layout.backups, keep=KEEP, prefix=DAILY_PREFIX)
        return True

    def _write(self) -> Path:
        path = self.layout.backups / f"{DAILY_PREFIX}{time.strftime('%Y%m%d-%H%M%S')}.tar.gz"
        create_archive(
            path, database=self.db.path, models=None, thumbnails=None,
            app_version=VERSION, extras=self._extras(),
        )
        try:
            check_archive(path)
        except BackupError:
            path.unlink(missing_ok=True)
            raise
        return path

    def _extras(self) -> Dict[str, bytes]:
        settings = redact(self.config.model_dump(exclude={"source_path"}))
        extras = {
            "config.redacted.yaml": yaml.safe_dump(
                settings, allow_unicode=True, sort_keys=False
            ).encode("utf-8")
        }
        for source in self.config.storage.backup_sources:
            candidate = expand(source)
            if candidate.is_file():
                text = candidate.read_text(encoding="utf-8", errors="replace")
                extras[f"printer_config/{candidate.name}"] = redact_text(text).encode("utf-8")
        return extras

    def _mirror(self, path: Path) -> None:
        """Copy to the second disk. Its failure never spoils the first copy."""
        target = self.config.storage.backup_mirror.strip()
        self.status.mirror_error_key = ""
        if not target:
            return
        folder = expand(target)
        if not folder.is_dir():
            self.status.mirror_error_key = "backup.error.mirror_missing"
            return
        # An unplugged USB disk leaves its empty folder behind on the card, and
        # copying there would look like a second disk without being one.
        if _disk(folder) == _disk(self.layout.root):
            self.status.mirror_error_key = "backup.error.mirror_same_disk"
            return
        partial = folder / f"{path.name}.partial"
        try:
            shutil.copyfile(path, partial)
            check_archive(partial)
            partial.replace(folder / path.name)
        except (BackupError, OSError) as error:
            log.warning("Could not copy the backup to %s: %s", folder, error)
            partial.unlink(missing_ok=True)
            self.status.mirror_error_key = "backup.error.mirror_failed"
            return
        self.status.mirror_ok_at = time.time()
        prune(folder, keep=KEEP, prefix=DAILY_PREFIX)
