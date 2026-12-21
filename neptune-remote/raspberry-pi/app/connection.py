"""Find out which link between the Pi and the printer is actually broken.

"Moonraker unreachable" used to cover five different faults with five different
fixes. This walks the chain one link at a time and stops blaming a link it has
already proved good:

    this service -> TCP port -> Moonraker HTTP -> credentials -> Klipper -> MCU

Read-only. It opens connections and asks questions; it changes nothing.
"""

from __future__ import annotations

import asyncio
import re
import time
from pathlib import Path
from typing import Any, Dict, List, Optional

from .config import MoonrakerConfig
from .moonraker import FailureKind, MoonrakerClient, MoonrakerError

LOOPBACK = {"127.0.0.1", "::1", "localhost"}

#: Where a MainsailOS install keeps moonraker.conf.
MOONRAKER_CONF = ("~/printer_data/config/moonraker.conf", "~/klipper_config/moonraker.conf")


async def _tcp_open(host: str, port: int, timeout: float = 3.0) -> Optional[str]:
    """None when the port accepts a connection, otherwise why it does not."""
    try:
        _, writer = await asyncio.wait_for(asyncio.open_connection(host, port), timeout)
    except asyncio.TimeoutError:
        return "timeout"
    except ConnectionRefusedError:
        return "refused"
    except OSError as error:
        return error.strerror or error.__class__.__name__
    writer.close()
    try:
        await writer.wait_closed()
    except OSError:
        pass
    return None


async def _service_state(name: str) -> Optional[str]:
    """``systemctl is-active``, or None where there is no systemd to ask."""
    try:
        process = await asyncio.create_subprocess_exec(
            "systemctl", "is-active", name,
            stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL,
        )
        output, _ = await asyncio.wait_for(process.communicate(), 4.0)
    except (OSError, asyncio.TimeoutError):
        return None
    state = output.decode("utf-8", "replace").strip()
    return state if state in {"active", "inactive", "failed", "activating", "deactivating"} else None


def configured_port(paths: tuple = MOONRAKER_CONF) -> Optional[int]:
    """The port moonraker.conf asks for, when that file is readable here."""
    for candidate in paths:
        path = Path(candidate).expanduser()
        try:
            text = path.read_text("utf-8", "replace")
        except OSError:
            continue
        section = ""
        for line in text.splitlines():
            header = re.match(r"^\s*\[([^\]]+)\]", line)
            if header:
                section = header.group(1).strip()
                continue
            option = re.match(r"^\s*port\s*[:=]\s*(\d+)", line)
            if option and section == "server":
                return int(option.group(1))
        return 7125
    return None


async def diagnose(
    config: MoonrakerConfig,
    client: MoonrakerClient,
    *,
    tcp_open: Any = _tcp_open,
    service_state: Any = _service_state,
    conf_port: Any = configured_port,
) -> Dict[str, Any]:
    """Each link's result, plus one ``verdict`` key naming the first fault."""
    steps: List[Dict[str, Any]] = []

    def step(name: str, state: str, /, **values: Any) -> None:
        steps.append({"id": name, "state": state, "values": values})

    def report(verdict: str) -> Dict[str, Any]:
        return {
            "verdict": verdict,
            "ok": verdict == "ok",
            "url": config.base_url,
            # The address in every old error message. It belongs to the Pi:
            # this service runs next to Moonraker and talks to it locally.
            "is_loopback": config.host in LOOPBACK,
            "has_api_key": bool(config.api_key),
            "steps": steps,
            "checked_at": time.time(),
        }

    problem = await tcp_open(config.host, config.port)
    if problem:
        local = config.host in LOOPBACK
        service = await service_state("moonraker") if local else None
        wanted = conf_port() if local else None
        step("port", "fail", reason=problem, service=service, configured_port=wanted)
        if service is not None and service != "active":
            return report("moonraker_stopped")
        if wanted is not None and wanted != config.port:
            return report("wrong_port")
        return report("moonraker_refused" if problem == "refused" else "host_unreachable")
    step("port", "ok")

    started = time.monotonic()
    try:
        info = await client.server_info()
    except MoonrakerError as error:
        step("moonraker", "fail", kind=error.kind, detail=error.message)
        return report(
            {
                FailureKind.UNAUTHORIZED: "unauthorized",
                FailureKind.TIMEOUT: "moonraker_stuck",
                FailureKind.NOT_FOUND: "not_moonraker",
            }.get(error.kind, "moonraker_error")
        )
    if not isinstance(info, dict) or "klippy_state" not in info:
        step("moonraker", "fail", detail="no klippy_state in /server/info")
        return report("not_moonraker")
    step(
        "moonraker", "ok",
        version=str(info.get("moonraker_version") or ""),
        latency_ms=round((time.monotonic() - started) * 1000),
        warnings=len(info.get("warnings") or []),
        failed_components=list(info.get("failed_components") or []),
    )

    state = str(info.get("klippy_state") or "")
    if not info.get("klippy_connected", state == "ready"):
        service = await service_state("klipper") if config.host in LOOPBACK else None
        step("klipper", "fail", state=state or "disconnected", service=service)
        return report("klipper_disconnected")
    if state != "ready":
        detail = ""
        try:
            detail = str((await client.printer_info()).get("state_message") or "")
        except MoonrakerError:
            pass
        step("klipper", "fail", state=state, detail=detail)
        return report(
            {"startup": "klipper_starting", "shutdown": "klipper_shutdown"}.get(state, "klipper_error")
        )
    step("klipper", "ok", state=state)
    return report("ok")
