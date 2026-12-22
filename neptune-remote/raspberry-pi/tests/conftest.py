from __future__ import annotations

import ipaddress
import socket
import sys
from pathlib import Path

import pytest

BASE_DIR = Path(__file__).resolve().parent.parent
if str(BASE_DIR) not in sys.path:
    sys.path.insert(0, str(BASE_DIR))

from app.config import AppConfig, reset_config, set_config  # noqa: E402


@pytest.fixture()
def config(tmp_path: Path) -> AppConfig:
    cfg = AppConfig()
    cfg.paths.data_dir = str(tmp_path / "data")
    cfg.paths.models_dir = str(tmp_path / "data" / "models")
    cfg.paths.gcode_dir = str(tmp_path / "data" / "gcode")
    cfg.paths.database = str(tmp_path / "data" / "neptune.db")
    cfg.paths.profiles_dir = str(BASE_DIR / "profiles")
    # The default is a folder in the home directory, which would carry one
    # test's settings into the next.
    cfg.storage.root = str(tmp_path / "storage")
    cfg.power.provider = "demo"
    cfg.history.enabled = True
    cfg.ensure_directories()
    set_config(cfg)
    yield cfg
    reset_config()


@pytest.fixture(autouse=True)
def _offline_dns(monkeypatch: pytest.MonkeyPatch) -> None:
    """Resolve names without a network.

    The importer refuses links that resolve to a private address, which it can
    only decide by resolving them - so these tests failed on any machine with no
    DNS. Public names get a fixed public address here; ``localhost`` and literal
    addresses keep their real meaning, so the check itself is still tested.
    """
    real = socket.getaddrinfo

    def resolve(host, port, *args, **kwargs):
        name = host.decode() if isinstance(host, bytes) else str(host or "")
        try:
            ipaddress.ip_address(name)
        except ValueError:
            if name and name != "localhost" and "." in name and not name.endswith((".invalid", ".local")):
                return [(socket.AF_INET, socket.SOCK_STREAM, 6, "", ("93.184.216.34", port or 0))]
        return real(host, port, *args, **kwargs)

    monkeypatch.setattr(socket, "getaddrinfo", resolve)
