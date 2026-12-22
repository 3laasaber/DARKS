"""Read-only configuration backups.

The service copies files into a zip archive. It never writes to, moves or
deletes printer.cfg, moonraker.conf or anything else Klipper owns, and it
redacts secrets from its own configuration before adding it.
"""

from __future__ import annotations

import logging
import re
import tempfile
import time
import zipfile
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Dict, List, Optional

import yaml

from ..config import AppConfig
from ..library.backup import _copy_database
from ..paths import StorageLayout, expand

log = logging.getLogger("neptune.backup")

# Settings whose values never leave the Pi. A new one ending like a credential
# is caught without anybody remembering to add it here.
SECRET_KEY = re.compile(
    r"(secret|token|password|api_?key|_key|access_id|device_id|chat_id|topic|username)$", re.I
)
#: Under these, the address itself is the credential.
SECRET_URL_PARENTS = {"heartbeat", "webhook", "generic_webhook"}
_URL_WITH_LOGIN = re.compile(r"://[^/\s]*@|[?&](pass|pwd|password|user|token|key)[^=]*=", re.I)
# The same for moonraker.conf, where [notifier] keeps its token in `url`.
_SECRET_LINE = re.compile(
    r"^(\s*(?:url|\w*(?:secret|token|password|api_?key))\s*[:=][ \t]*)\S.*$", re.I | re.M
)

REDACTED = "***REDACTED***"


@dataclass
class BackupInfo:
    filename: str
    path: str
    size_bytes: int
    created_at: float
    contents: List[str]

    def as_dict(self) -> Dict[str, Any]:
        return {
            "filename": self.filename,
            "path": self.path,
            "size_bytes": self.size_bytes,
            "created_at": self.created_at,
            "contents": self.contents,
        }


def _is_secret(key: str, value: Any, parent: str) -> bool:
    if not value or not isinstance(value, (str, dict)):
        return False
    if isinstance(value, dict):
        return key.lower() == "headers"
    if SECRET_KEY.search(key) or _URL_WITH_LOGIN.search(value):
        return True
    return key.lower().endswith("url") and parent.lower() in SECRET_URL_PARENTS


def redact(value: Any, parent: str = "") -> Any:
    if isinstance(value, dict):
        return {
            key: (REDACTED if _is_secret(str(key), item, parent) else redact(item, str(key)))
            for key, item in value.items()
        }
    if isinstance(value, list):
        return [redact(item, parent) for item in value]
    return value


def redact_text(text: str) -> str:
    """The same for a Klipper-style config file."""
    return _SECRET_LINE.sub(lambda match: match.group(1) + REDACTED, text)


class BackupService:
    def __init__(self, config: AppConfig, layout: StorageLayout) -> None:
        self.config = config
        self.layout = layout

    # --------------------------------------------------------------- create
    def create(self, *, include_profiles: bool = True) -> BackupInfo:
        stamp = time.strftime("%Y%m%d-%H%M%S")
        filename = f"neptune-backup-{stamp}.zip"
        path = self.layout.backups / filename
        contents: List[str] = []

        with zipfile.ZipFile(path, "w", compression=zipfile.ZIP_DEFLATED) as archive:
            # 1. Klipper / Moonraker configuration (read only).
            for source in self.config.storage.backup_sources:
                candidate = expand(source)
                if candidate.is_file():
                    arcname = f"printer_config/{candidate.name}"
                    self._write_config(archive, candidate, arcname)
                    contents.append(arcname)
                elif candidate.is_dir():
                    for child in sorted(candidate.rglob("*")):
                        if child.is_file() and child.suffix in {".cfg", ".conf"}:
                            arcname = f"printer_config/{child.relative_to(candidate.parent)}"
                            self._write_config(archive, child, arcname)
                            contents.append(arcname)

            # 2. Neptune Remote configuration, with secrets stripped.
            redacted = redact(self.config.model_dump(exclude={"source_path"}))
            archive.writestr(
                "neptune_remote/config.redacted.yaml",
                yaml.safe_dump(redacted, allow_unicode=True, sort_keys=False),
            )
            contents.append("neptune_remote/config.redacted.yaml")

            # 3. Slicing profiles.
            if include_profiles:
                profiles_dir = self.config.paths.resolved()["profiles_dir"]
                if profiles_dir.is_dir():
                    for child in sorted(profiles_dir.rglob("*")):
                        if child.is_file() and child.suffix in {".ini", ".json"}:
                            arcname = f"profiles/{child.relative_to(profiles_dir)}"
                            archive.write(child, arcname)
                            contents.append(arcname)

            # 4. The application database (library, filament, products ...).
            database = self.layout.database / "neptune.db"
            if database.is_file():
                # Through SQLite: the file alone misses whatever is still in
                # the write-ahead log, which is the newest work.
                with tempfile.TemporaryDirectory(prefix="neptune-backup-") as folder:
                    staged = Path(folder) / "neptune.db"
                    _copy_database(database, staged)
                    archive.write(staged, "neptune_remote/neptune.db")
                contents.append("neptune_remote/neptune.db")

            archive.writestr(
                "README.txt",
                "Neptune 3 Plus Remote backup\n"
                f"Created: {time.strftime('%Y-%m-%d %H:%M:%S')}\n\n"
                "printer_config/  copies of your Klipper/Moonraker config (read only)\n"
                "profiles/        slicing profiles\n"
                "neptune_remote/  app database and a redacted copy of config.yaml\n\n"
                "Secrets (Tuya credentials, API tokens) are NOT included.\n",
            )
            contents.append("README.txt")

        self._prune()
        stat = path.stat()
        return BackupInfo(
            filename=filename,
            path=self.layout.relative(path),
            size_bytes=stat.st_size,
            created_at=stat.st_mtime,
            contents=contents,
        )

    @staticmethod
    def _write_config(archive: zipfile.ZipFile, source: Path, arcname: str) -> None:
        text = source.read_text(encoding="utf-8", errors="replace")
        archive.writestr(arcname, redact_text(text))

    # ----------------------------------------------------------------- list
    def list(self) -> List[BackupInfo]:
        result: List[BackupInfo] = []
        for path in sorted(self.layout.backups.glob("*.zip"), key=lambda item: item.stat().st_mtime, reverse=True):
            try:
                with zipfile.ZipFile(path) as archive:
                    contents = archive.namelist()
            except zipfile.BadZipFile:
                contents = []
            stat = path.stat()
            result.append(
                BackupInfo(
                    filename=path.name,
                    path=self.layout.relative(path),
                    size_bytes=stat.st_size,
                    created_at=stat.st_mtime,
                    contents=contents,
                )
            )
        return result

    def get(self, filename: str) -> Optional[Path]:
        path = self.layout.backups / Path(filename).name
        return path if path.is_file() else None

    def delete(self, filename: str) -> bool:
        path = self.get(filename)
        if path is None:
            return False
        path.unlink()
        return True

    def _prune(self) -> None:
        backups = sorted(
            self.layout.backups.glob("*.zip"), key=lambda item: item.stat().st_mtime, reverse=True
        )
        for path in backups[self.config.storage.max_backups:]:
            path.unlink(missing_ok=True)
