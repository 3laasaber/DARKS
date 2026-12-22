"""An update can be undone, and undoing it never writes printer.cfg."""

from __future__ import annotations

import os
import sqlite3
import subprocess
from pathlib import Path

SCRIPT = Path(__file__).parents[1] / "backup.sh"


def test_backup_and_restore(tmp_path: Path):
    installed, storage, klipper = tmp_path / "opt", tmp_path / "store", tmp_path / "config"
    for folder in (installed / "app", installed / "profiles", storage / "database", klipper):
        folder.mkdir(parents=True)
    (installed / "app" / "main.py").write_text("old")
    (installed / "config.yaml").write_text("host: mine")
    (klipper / "printer.cfg").write_text("z_offset: 1.5")
    database = storage / "database" / "neptune.db"
    with sqlite3.connect(database) as db:
        db.execute("create table t(x)")
        db.execute("insert into t values (1)")
    env = {
        **os.environ, "NEPTUNE_INSTALL_DIR": str(installed), "NEPTUNE_STORAGE_ROOT": str(storage),
        "NEPTUNE_KLIPPER_CONFIG": str(klipper), "NEPTUNE_BACKUP_DIR": str(tmp_path / "backups"), "SKIP_SERVICE": "1",
    }

    def run(*arguments: str) -> subprocess.CompletedProcess:
        return subprocess.run(["bash", str(SCRIPT), *arguments], env=env, capture_output=True, text=True)

    made = run()
    assert made.returncode == 0, made.stderr
    folder = next((tmp_path / "backups").iterdir())
    assert (folder / "klipper" / "printer.cfg").read_text() == "z_offset: 1.5"
    assert (folder / "service" / "config.yaml").stat().st_mode & 0o077 == 0 or folder.stat().st_mode & 0o077 == 0

    (installed / "app" / "main.py").write_text("new")
    (installed / "config.yaml").write_text("broken")
    (klipper / "printer.cfg").write_text("z_offset: 2.0")
    with sqlite3.connect(database) as db:
        db.execute("delete from t")

    back = run("--restore", str(folder))
    assert back.returncode == 0, back.stderr
    assert (installed / "app" / "main.py").read_text() == "old"
    assert (installed / "config.yaml").read_text() == "host: mine"
    with sqlite3.connect(database) as db:
        assert db.execute("select x from t").fetchall() == [(1,)]
    assert (klipper / "printer.cfg").read_text() == "z_offset: 2.0"

    (folder / "service" / "app" / "main.py").write_text("damaged")
    assert run("--restore", str(folder)).returncode != 0
    assert (installed / "app" / "main.py").read_text() == "old"
