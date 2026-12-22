"""The app decodes recorded answers; this keeps the recording honest."""

from __future__ import annotations

import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


def test_the_apps_session_fixtures_match_what_the_engine_sends():
    result = subprocess.run(
        [sys.executable, str(ROOT / "scripts" / "generate_session_fixtures.py"), "--check"],
        capture_output=True, text=True, timeout=120,
    )
    assert result.returncode == 0, result.stdout + result.stderr
