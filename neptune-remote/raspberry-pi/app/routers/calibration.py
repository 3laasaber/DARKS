"""Calibration sessions, the live Z offset, bed meshes, link diagnosis and the
emergency stop."""

from __future__ import annotations

from typing import Any, Dict, Optional

from fastapi import APIRouter, Depends, HTTPException, Query
from pydantic import BaseModel, Field

from ..calibration import CalibrationRefused
from ..connection import diagnose as diagnose_connection
from ..deps import get_state
from ..emergency import emergency_stop
from ..moonraker import MoonrakerError
from ..security import require_token
from ..slicer.bed_mesh import MODES
from ..state import AppState

router = APIRouter(dependencies=[Depends(require_token)])


def refused(error: CalibrationRefused) -> HTTPException:
    return HTTPException(status_code=error.status, detail=error.as_dict())


def link_failed(error: MoonrakerError) -> HTTPException:
    return HTTPException(
        status_code=502, detail={"key": f"conn.{error.kind}", "detail": error.message, "values": {}}
    )


class StartRequest(BaseModel):
    kind: str


class ActionRequest(BaseModel):
    session_id: str
    action: str = Field(max_length=40)
    #: The revision the button was drawn for; a stale tap is refused.
    revision: int
    #: Unique per tap; a repeat of the same one is answered, not re-run.
    request_id: str = Field(min_length=8, max_length=64)
    params: Dict[str, Any] = Field(default_factory=dict)


class LiveZRequest(BaseModel):
    delta: float
    request_id: str = Field(min_length=8, max_length=64)


class PrintMeshRequest(BaseModel):
    mode: str


class MeshProfileRequest(BaseModel):
    action: str
    name: str = ""


@router.get("/calibration/session")
async def current_session(state: AppState = Depends(get_state)) -> Dict[str, Any]:
    session = state.calibration.session
    return {"session": session.as_dict() if session is not None else None}


@router.get("/calibration/readiness")
async def readiness(kind: str = Query(...), state: AppState = Depends(get_state)) -> Dict[str, Any]:
    """Whether this can start, and exactly what stands in the way. No motion."""
    try:
        return await state.calibration.readiness(kind)
    except CalibrationRefused as error:
        raise refused(error) from error
    except MoonrakerError as error:
        raise link_failed(error) from error


@router.post("/calibration/session")
async def start_session(payload: StartRequest, state: AppState = Depends(get_state)) -> Dict[str, Any]:
    try:
        session = await state.calibration.start(payload.kind)
    except CalibrationRefused as error:
        raise refused(error) from error
    return {"session": session.as_dict()}


@router.post("/calibration/session/action")
async def session_action(payload: ActionRequest, state: AppState = Depends(get_state)) -> Dict[str, Any]:
    """Accept an action. Long movements carry on after this answers; the
    session shows ``busy`` until they are done."""
    try:
        session = await state.calibration.act(
            payload.session_id, payload.action,
            revision=payload.revision, request_id=payload.request_id,
            params=payload.params, wait=4.0,
        )
    except CalibrationRefused as error:
        raise refused(error) from error
    return {"session": session.as_dict()}


@router.post("/calibration/release")
async def release_helper(state: AppState = Depends(get_state)) -> Dict[str, Any]:
    """ABORT a manual-probe tool some other client (or a crash) left open."""
    try:
        return {"released": await state.calibration.release_helper()}
    except CalibrationRefused as error:
        raise refused(error) from error
    except MoonrakerError as error:
        raise link_failed(error) from error


# ------------------------------------------------------------------- live Z
@router.get("/calibration/live-z")
async def live_z(state: AppState = Depends(get_state)) -> Dict[str, Any]:
    try:
        return await state.calibration.live_z()
    except MoonrakerError as error:
        raise link_failed(error) from error


@router.post("/calibration/live-z")
async def adjust_live_z(payload: LiveZRequest, state: AppState = Depends(get_state)) -> Dict[str, Any]:
    try:
        return await state.calibration.adjust_live_z(payload.delta, request_id=payload.request_id)
    except CalibrationRefused as error:
        raise refused(error) from error
    except MoonrakerError as error:
        raise link_failed(error) from error


@router.post("/calibration/live-z/permanent")
async def live_z_permanent(state: AppState = Depends(get_state)) -> Dict[str, Any]:
    try:
        return {"session": (await state.calibration.make_live_z_permanent()).as_dict()}
    except CalibrationRefused as error:
        raise refused(error) from error
    except MoonrakerError as error:
        raise link_failed(error) from error


# --------------------------------------------------------------------- mesh
@router.get("/calibration/mesh")
async def mesh(state: AppState = Depends(get_state)) -> Dict[str, Any]:
    try:
        return await state.calibration.mesh()
    except MoonrakerError as error:
        raise link_failed(error) from error


@router.post("/calibration/mesh/profile")
async def mesh_profile(payload: MeshProfileRequest, state: AppState = Depends(get_state)) -> Dict[str, Any]:
    try:
        return await state.calibration.mesh_profile(payload.action, payload.name)
    except CalibrationRefused as error:
        raise refused(error) from error
    except MoonrakerError as error:
        raise link_failed(error) from error


@router.get("/calibration/print-mesh")
async def print_mesh(state: AppState = Depends(get_state)) -> Dict[str, Any]:
    """Which mesh the files sliced here use, and what this printer allows."""
    return await state.print_mesh_report()


@router.put("/calibration/print-mesh")
async def set_print_mesh(payload: PrintMeshRequest, state: AppState = Depends(get_state)) -> Dict[str, Any]:
    """Changes only what goes into files sliced from now on."""
    if payload.mode not in MODES:
        raise refused(CalibrationRefused("print_mesh.unknown", status=422))
    if payload.mode != "off":
        report = await state.print_mesh_report()
        if not report["online"]:
            raise refused(CalibrationRefused("print_mesh.offline", status=502))
        problem = next(o["problem"] for o in report["options"] if o["mode"] == payload.mode)
        if problem:
            raise refused(CalibrationRefused(f"print_mesh.{problem}"))
    state.set_print_mesh_mode(payload.mode)
    return await state.print_mesh_report()


# --------------------------------------------------------------- link + stop
@router.get("/connection/diagnose")
async def connection_diagnose(state: AppState = Depends(get_state)) -> Dict[str, Any]:
    return await diagnose_connection(state.config.moonraker, state.moonraker)


@router.post("/printer/emergency-stop")
async def stop_now(state: AppState = Depends(get_state)) -> Dict[str, Any]:
    """Always answers 200 with what was *proved*: stopped, acknowledged, failed."""
    return await emergency_stop(state.moonraker)
