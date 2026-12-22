"""The emergency stop, and proof that it happened.

Moonraker has a dedicated endpoint that Klipper handles immediately, outside the
G-code queue. A 200 from it means Klipper was told; Klipper then reports itself
as ``shutdown``. This waits for that second fact, because "sent" and "stopped"
are different claims and only one of them is safe to walk towards the machine
on.
"""

from __future__ import annotations

import asyncio
import time
from typing import Any, Dict, Optional

from .moonraker import MoonrakerClient, MoonrakerError

CONFIRM_SECONDS = 3.0


async def emergency_stop(client: MoonrakerClient, *, confirm_seconds: Optional[float] = None,
                         interval: float = 0.2) -> Dict[str, Any]:
    """``outcome``: stopped | acknowledged | failed.

    * ``stopped`` - Klipper itself reports shutdown.
    * ``acknowledged`` - Moonraker accepted it, but the shutdown state was not
      seen in time. Probably stopped; not proven.
    * ``failed`` - no acknowledgement. Use the power switch.
    """
    if confirm_seconds is None:
        confirm_seconds = CONFIRM_SECONDS
    acknowledged, detail, kind = False, "", ""
    try:
        await client.emergency_stop()
        acknowledged = True
    except MoonrakerError as error:
        detail, kind = error.message, error.kind

    # Look even when the request failed: a lost answer is not a lost command.
    deadline = time.monotonic() + (confirm_seconds if acknowledged else interval)
    while True:
        try:
            info = await client.server_info()
            if str(info.get("klippy_state") or "") == "shutdown":
                return {"outcome": "stopped", "state": "shutdown", "detail": "", "kind": ""}
        except MoonrakerError as error:
            detail = detail or error.message
        if time.monotonic() >= deadline:
            break
        await asyncio.sleep(interval)
    return {
        "outcome": "acknowledged" if acknowledged else "failed",
        "state": "unknown",
        "detail": detail,
        "kind": kind,
    }
