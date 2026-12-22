"""Printer status and control endpoints (thin, validated proxy to Moonraker)."""

from __future__ import annotations

import time

from typing import Any, Dict, List

from fastapi import APIRouter, Depends, HTTPException, Query

from ..errors import moonraker_http_error
from ..deps import get_state
from ..emergency import emergency_stop
from ..moonraker import MoonrakerError
from ..safety.engine import CommandKind, classify
from ..printer_state import fetch_status
from ..schemas import (
    GCodeCommandRequest,
    OKResponse,
    PrinterActionRequest,
    PrinterStatusResponse,
)
from ..security import require_token
from ..state import AppState

router = APIRouter(dependencies=[Depends(require_token)])

# Commands we refuse to forward blindly. Everything else is passed to Klipper,
# which validates it and returns a proper error we surface to the app.
BLOCKED_PREFIXES = ("M112",)  # emergency stop has its own explicit endpoint

ACTIONS = {
    "start",
    "pause",
    "resume",
    "cancel",
    "emergency_stop",
    "restart_klipper",
    "restart_firmware",
    "restart_moonraker",
}


# How stale the polled status may be before this endpoint refetches. The
# monitor polls every second, so the cached one is almost always current.
STATUS_MAX_AGE_SECONDS = 3.0


@router.get("/printer/status", response_model=PrinterStatusResponse)
async def printer_status(state: AppState = Depends(get_state)) -> PrinterStatusResponse:
    """The same status the WebSocket broadcasts, including the same estimate.

    Served from the monitor's own last poll when it is fresh. Refetching here
    used to hand back a *different* remaining-time value than the socket,
    because the estimator lives on the monitor - one API, two answers to the
    same question.
    """
    age = time.time() - state._last_status_at
    if state.last_status.online and age <= STATUS_MAX_AGE_SECONDS:
        return state.last_status

    status = await fetch_status(state.moonraker)
    await state.apply_estimate(status)
    state.last_status = status
    return status


@router.get("/printer/anomalies")
async def printer_anomalies(state: AppState = Depends(get_state)) -> Dict[str, Any]:
    """What the telemetry says is going wrong, with the numbers behind it.

    Separate from the camera monitor on purpose: this catches the things a
    lens cannot see - a clog forming as a slow drift in layer time, the
    extruder quietly slipping, a heater losing its grip - and it reports the
    arithmetic so a wrong finding can be argued with rather than shrugged at.
    """
    return state.anomalies.status()


@router.get("/printer/objects")
async def printer_objects(state: AppState = Depends(get_state)) -> Dict[str, List[str]]:
    try:
        return {"objects": await state.moonraker.list_objects()}
    except MoonrakerError as exc:
        raise moonraker_http_error(exc) from exc


@router.get("/printer/query")
async def printer_query(
    objects: str = Query(..., description="Comma separated Klipper object names"),
    state: AppState = Depends(get_state),
) -> Dict[str, Any]:
    requested = {name.strip(): None for name in objects.split(",") if name.strip()}
    if not requested:
        raise HTTPException(status_code=400, detail="No objects requested")
    try:
        return await state.moonraker.query_objects(requested)
    except MoonrakerError as exc:
        raise moonraker_http_error(exc) from exc


@router.get("/printer/info")
async def printer_info(state: AppState = Depends(get_state)) -> Dict[str, Any]:
    try:
        return await state.moonraker.printer_info()
    except MoonrakerError as exc:
        raise moonraker_http_error(exc) from exc


@router.get("/server/info")
async def server_info(state: AppState = Depends(get_state)) -> Dict[str, Any]:
    try:
        return await state.moonraker.server_info()
    except MoonrakerError as exc:
        raise moonraker_http_error(exc) from exc


@router.post("/printer/command", response_model=OKResponse)
async def printer_command(
    payload: GCodeCommandRequest, state: AppState = Depends(get_state)
) -> OKResponse:
    script = payload.script.strip()
    if not script:
        raise HTTPException(status_code=400, detail="Empty G-code command")

    uppers = [line.strip().upper() for line in script.splitlines()]
    for blocked in BLOCKED_PREFIXES:
        if any(line.startswith(blocked) for line in uppers):
            raise HTTPException(
                status_code=400,
                detail="Use POST /api/printer/action with action=emergency_stop for M112",
            )

    # Every line, not just the first: "QUERY_PROBE\nG28" is also a G28.
    lines = [line for line in script.splitlines() if line.strip()]
    if state.calibration.holds_printer and any(
        classify(line) is not CommandKind.QUERY for line in lines
    ):
        raise HTTPException(
            status_code=409,
            detail={"key": "calib.already_running",
                    "message": "A calibration is using the printer. Finish or cancel it first."},
        )

    try:
        await state.moonraker.run_gcode(script)
    except MoonrakerError as exc:
        raise moonraker_http_error(exc) from exc
    return OKResponse(ok=True, message=f"Sent: {script}")


@router.post("/printer/action", response_model=OKResponse)
async def printer_action(
    payload: PrinterActionRequest, state: AppState = Depends(get_state)
) -> OKResponse:
    action = payload.action.strip().lower()
    if action not in ACTIONS:
        raise HTTPException(
            status_code=400,
            detail=f"Unknown action '{action}'. Supported: {', '.join(sorted(ACTIONS))}",
        )

    client = state.moonraker
    if action in {"restart_klipper", "restart_firmware"}:
        # Restarting kills a running print. A shut down Klipper is not printing,
        # and restarting it is the way out.
        status = await state.ensure_status_fresh(max_age=0)
        if status.klippy_state == "ready" and status.state in {"printing", "paused"}:
            raise HTTPException(
                status_code=409, detail="Restarting now would stop the print. Cancel it first."
            )
    try:
        if action == "start":
            if not payload.filename:
                raise HTTPException(status_code=400, detail="filename is required to start a print")
            await state.begin_print(payload.filename)
            message = f"Started {payload.filename}"
        elif action == "pause":
            await client.pause_print()
            message = "Paused"
        elif action == "resume":
            await client.resume_print()
            message = "Resumed"
        elif action == "cancel":
            await client.cancel_print()
            message = "Cancelled"
        elif action == "emergency_stop":
            result = await emergency_stop(client)
            if result["outcome"] == "failed":
                raise MoonrakerError(
                    "The emergency stop was NOT confirmed. Cut the power. " + result["detail"],
                    kind=result["kind"] or "server",
                )
            message = (
                "Stopped - Klipper confirms shutdown. FIRMWARE_RESTART before using it again."
                if result["outcome"] == "stopped"
                else "Moonraker accepted the stop, but Klipper has not confirmed shutdown yet."
            )
        elif action == "restart_klipper":
            await client.restart_klipper()
            message = "Klipper restarting"
        elif action == "restart_firmware":
            await client.restart_firmware()
            message = "Firmware restarting"
        else:  # restart_moonraker
            await client.restart_service("moonraker")
            message = "Moonraker restarting"
    except MoonrakerError as exc:
        raise moonraker_http_error(exc) from exc

    return OKResponse(ok=True, message=message)


@router.get("/printer/events")
async def printer_events(limit: int = 50, state: AppState = Depends(get_state)) -> Dict[str, Any]:
    """Recent discrete events, for clients that reconnect after being suspended."""
    events = state.events[-max(1, min(limit, 200)) :]
    return {"events": [event.model_dump() for event in events]}


# --------------------------------------------------------------------------- #
# Cool down, then eject
# --------------------------------------------------------------------------- #


@router.get("/printer/eject")
async def eject_state(state: AppState = Depends(get_state)) -> Dict[str, Any]:
    """Whether a sweep is armed, and what is still standing in the way."""
    return state.eject_status()


@router.post("/printer/eject/arm")
async def eject_arm(state: AppState = Depends(get_state)) -> Dict[str, Any]:
    """Turn the heaters off and sweep the part off once the bed is cold.

    The waiting is the point. Adhesion is thermal, so the part only lets go as
    the bed cools - and the app used to grey the button out and leave the
    person to turn the heaters off elsewhere, guess how long, and come back.
    """
    try:
        return await state.arm_eject()
    except ValueError as exc:
        raise HTTPException(status_code=409, detail=str(exc)) from exc


@router.delete("/printer/eject/arm", response_model=OKResponse)
async def eject_cancel(state: AppState = Depends(get_state)) -> OKResponse:
    if not state.eject.cancel():
        raise HTTPException(status_code=409, detail="مفيش انتظار شغال")
    return OKResponse(ok=True, message="الانتظار اتلغى")
