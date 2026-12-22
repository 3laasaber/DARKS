"""The calibration sessions: probe Z offset, bed screws, bed mesh, heater PID.

How this differs from the wizard it replaces
--------------------------------------------
The old wizard ran each printer command *inside* the phone's HTTP request. A
G28 takes longer than an HTTP timeout, so the request failed with "Moonraker
unreachable" while the toolhead was still moving, the session was marked failed,
and the obvious next tap sent a second G28.

Here a session lives on the Pi. An action is accepted, becomes a background
task, and the phone watches the session. Locking the phone, walking out of
Wi-Fi range or losing Tailscale changes nothing about what the printer is
doing or what the app shows when it comes back.

Rules every path obeys
----------------------
* Nothing moves until a person has said they are standing at the printer.
* The probe is read immediately before anything that relies on it. Triggered
  *or unreadable* refuses; there is no "continue anyway".
* A command is never sent twice. A lost answer is reported as "it may have
  happened", and the printer is re-read instead.
* The step is done when Klipper's own state says so - axes homed, manual probe
  active, results present - not when a request returned 200.
* ``SAVE_CONFIG`` needs an explicit confirmation carrying the exact value being
  approved, needs a backup of ``printer.cfg`` that actually succeeded, and is
  followed by reading the value back after the restart.
* The nozzle is never lowered by anything but a tap on a step button.
"""

from __future__ import annotations

import asyncio
import logging
import re
import time
import uuid
from dataclasses import dataclass, field
from typing import Any, Awaitable, Callable, Dict, List, Optional

from ..moonraker import FailureKind, MoonrakerError
from . import readings

log = logging.getLogger("neptune.calibration")

KINDS = ("z_offset", "screws", "bed_screws", "mesh", "z_apply", "pid")

#: The nudges offered during the paper test, millimetres.
FINE_STEPS = (0.01, 0.025, 0.05, 0.1)
#: Bigger steps, for the few millimetres of clear air PROBE_CALIBRATE leaves.
#: Downwards they are only allowed while the nozzle stays above the paired
#: height, because after a repair the bed may not be where Klipper thinks.
APPROACH_STEPS = {1.0: 3.0, 0.5: 1.5}
#: Total downward travel in one session. Needing more means the probe offset or
#: the mount is wrong, and more travel is not the fix.
MAX_TRAVEL_DOWN = 12.0

#: Live (baby-step) adjustment while printing.
LIVE_STEPS = (0.01, 0.025, 0.05, 0.1)
MAX_LIVE_OFFSET = 1.0

RAISE_MM = 10.0
#: How long "I am standing at the printer" stays true without a tap.
SUPERVISION_EXPIRES = 600.0
RESTART_TIMEOUT = 120.0
POLL_SECONDS = 1.0
#: The longest a heater test is waited for once its answer has been lost.
TUNING_TIMEOUT = 45 * 60.0
#: Below this the nozzle is close enough to the bed to mark it while heating.
CLEAR_OF_BED_MM = 10.0

PROFILE_RE = re.compile(r"^[A-Za-z0-9_-]{1,32}$")

FINISHED = {"done", "aborted", "failed"}


class CalibrationRefused(Exception):
    """A refusal with a key the app translates, before anything was sent."""

    def __init__(self, key: str, *, status: int = 409, detail: str = "", **values: Any) -> None:
        super().__init__(key)
        self.key = key
        self.status = status
        self.detail = detail
        self.values = values

    def as_dict(self) -> Dict[str, Any]:
        return {"key": self.key, "detail": self.detail, "values": self.values}


class _StepFailed(Exception):
    """Something went wrong after a command was sent."""

    def __init__(self, key: str, detail: str = "", *, phase: Optional[str] = None) -> None:
        super().__init__(key)
        self.key = key
        self.detail = detail
        self.phase = phase


@dataclass
class Session:
    id: str
    kind: str
    phase: str = "prepare"
    #: What is happening right now ("homing", "probing", ...), empty when idle.
    busy: str = ""
    #: Bumped on every change; an action must quote the one it was decided on.
    revision: int = 1
    supervised: bool = False
    started_at: float = 0.0
    updated_at: float = 0.0
    error: Optional[Dict[str, Any]] = None
    data: Dict[str, Any] = field(default_factory=dict)
    #: Set when an abort arrives mid-movement; honoured when it finishes.
    abort_requested: bool = False

    @property
    def finished(self) -> bool:
        return self.phase in FINISHED

    def actions(self) -> List[str]:
        """What a person may do now. The app draws exactly these buttons."""
        if self.finished:
            return []
        if self.busy:
            return ["abort"]
        table = {
            "z_offset": {
                "prepare": ["home"],
                "homed": ["probe", "home"],
                "adjust": ["move", "accept"],
                "review": ["save", "discard", "raise"],
            },
            "z_apply": {"review": ["save", "discard"]},
            "screws": {"prepare": ["measure"], "measured": ["measure", "finish"]},
            "bed_screws": {
                "prepare": ["begin"],
                "adjust": ["screw_ok", "screw_adjusted"],
            },
            "mesh": {
                "prepare": ["measure"],
                "measured": ["save", "measure", "discard"],
            },
            # From the review the other heater can be tuned too, so one save
            # and one restart cover both.
            "pid": {"prepare": ["tune"], "review": ["save", "tune", "discard"]},
        }
        return table.get(self.kind, {}).get(self.phase, []) + ["abort"]

    def as_dict(self) -> Dict[str, Any]:
        return {
            "id": self.id,
            "kind": self.kind,
            "phase": self.phase,
            "busy": self.busy,
            "revision": self.revision,
            "supervised": self.supervised,
            "started_at": self.started_at,
            "updated_at": self.updated_at,
            "finished": self.finished,
            "abort_requested": self.abort_requested,
            "error": self.error,
            "actions": self.actions(),
            "data": self.data,
        }


class CalibrationEngine:
    """One session at a time; every movement goes through here."""

    def __init__(
        self,
        moonraker: Any,
        *,
        backup: Callable[[str], Awaitable[Optional[str]]],
        on_change: Optional[Callable[[Dict[str, Any]], Awaitable[None]]] = None,
        load: Optional[Callable[[str, Any], Any]] = None,
        store: Optional[Callable[[str, Any], None]] = None,
        on_screws: Optional[Callable[[Dict[str, Any]], None]] = None,
        external_busy: Optional[Callable[[], str]] = None,
        clock: Callable[[], float] = time.time,
        poll_seconds: float = POLL_SECONDS,
        restart_timeout: float = RESTART_TIMEOUT,
    ) -> None:
        self.moonraker = moonraker
        self._backup = backup
        self._on_change = on_change
        self._load = load or (lambda key, default: default)
        self._store = store or (lambda key, value: None)
        self._on_screws = on_screws
        self._external_busy = external_busy or (lambda: "")
        self._clock = clock
        self._poll = poll_seconds
        self._restart_timeout = restart_timeout
        self.session: Optional[Session] = None
        self._task: Optional[asyncio.Task[Any]] = None
        self._recent_requests: List[str] = []
        self._last_sync = 0.0
        self._live_busy = False

    # ====================================================================== state
    @property
    def active(self) -> bool:
        return self.session is not None and not self.session.finished

    @property
    def holds_printer(self) -> bool:
        """True while nothing else may move, heat or start a print."""
        return self.active or self._live_busy

    async def _changed(self, session: Session) -> None:
        session.revision += 1
        session.updated_at = self._clock()
        if self._on_change is not None:
            try:
                await self._on_change(session.as_dict())
            except Exception:  # noqa: BLE001 - telling the app must not stop the work
                log.debug("Could not publish the calibration session", exc_info=True)

    async def _query(self, *names: str) -> Dict[str, Any]:
        return await self.moonraker.query_objects({name: None for name in names})

    # ================================================================== readiness
    async def readiness(self, kind: str) -> Dict[str, Any]:
        """Every precondition, checked against the live printer. Moves nothing.

        ``state`` is ok | warn | fail. Only ``fail`` blocks; each check carries
        a key the app explains in the user's language.
        """
        if kind not in KINDS:
            raise CalibrationRefused("calib.unknown_kind", status=404)
        checks: List[Dict[str, Any]] = []

        def add(check: str, state: str, /, **values: Any) -> None:
            checks.append({"id": check, "state": state, "values": values})

        def result() -> Dict[str, Any]:
            return {
                "kind": kind,
                "ready": all(c["state"] != "fail" for c in checks),
                "checks": checks,
            }

        try:
            info = await self.moonraker.server_info()
        except MoonrakerError as error:
            add("moonraker", "fail", kind=error.kind, detail=error.message)
            return result()
        add("moonraker", "ok")

        state = str(info.get("klippy_state") or "unknown")
        if not info.get("klippy_connected", state == "ready") or state != "ready":
            detail = ""
            try:
                detail = str((await self.moonraker.printer_info()).get("state_message") or "")
            except MoonrakerError:
                pass
            add("klipper", "fail", state=state, detail=detail)
            return result()
        add("klipper", "ok")

        status = await self._query(
            "configfile", "print_stats", "toolhead", "extruder", "heater_bed", "probe",
            "manual_probe", "bed_screws", "idle_timeout", "gcode_move",
        )
        settings = (status.get("configfile") or {}).get("settings") or {}

        printing = str((status.get("print_stats") or {}).get("state") or "")
        add("not_printing", "fail" if printing in {"printing", "paused"} else "ok", state=printing)

        helper = self._klipper_helper(status)
        add("no_other_tool", "fail" if helper else "ok", tool=helper)

        external = self._external_busy()
        if external:
            add("app_idle", "fail", what=external)

        section = readings.probe_section_name(settings, status.get("probe") or {})
        needs_probe = kind not in {"bed_screws", "pid"}
        if needs_probe:
            add("probe_configured", "ok" if section else "fail")
            if section:
                reading = await self._read_probe()
                add(
                    "probe_open",
                    "ok" if reading is False else "fail",
                    reading="triggered" if reading else "unreadable" if reading is None else "open",
                )

        required = {
            "screws": "screws_tilt_adjust", "bed_screws": "bed_screws", "mesh": "bed_mesh",
        }.get(kind)
        if required:
            add("section", "ok" if required in settings else "fail", section=required)

        if needs_probe and section:
            has_home = "safe_z_home" in settings or "homing_override" in settings
            add("safe_home", "ok" if has_home else "warn")

        heaters = readings.tunable_heaters(settings) if kind == "pid" else []
        if kind == "pid":
            add("heaters", "ok" if heaters else "fail")
            toolhead = status.get("toolhead") or {}
            height = readings.number((toolhead.get("position") or [0, 0, None])[2])
            if "z" in str(toolhead.get("homed_axes") or "") and height is not None:
                near = height < CLEAR_OF_BED_MM
                add("nozzle_clear", "warn" if near else "ok", height=round(height, 1))

        nozzle = readings.number((status.get("extruder") or {}).get("temperature")) or 0.0
        targets = [
            readings.number((status.get(name) or {}).get("target")) or 0.0
            for name in ("extruder", "heater_bed")
        ]
        if kind in {"z_offset", "bed_screws"}:
            # "Always perform the paper test when both nozzle and bed are at
            # room temperature!" - Klipper's Bed_Level.md
            hot = nozzle > 50 or any(t > 0 for t in targets)
            add("cold", "warn" if hot else "ok", nozzle=round(nozzle))

        pending = readings.pending_items(status.get("configfile") or {})
        if pending:
            add("unsaved", "warn", sections=sorted(pending))

        payload = result()
        payload["bounds"] = readings.bed_bounds(settings, status.get("toolhead") or {})
        if section:
            payload["probe"] = {
                "section": section,
                **{f"{k}_offset": v for k, v in readings.probe_offsets(settings, section).items()},
            }
        if required in {"screws_tilt_adjust", "bed_screws"}:
            payload["screws"] = readings.screw_layout(settings, required)
            payload["thread"] = readings.thread_info(settings)
        if kind == "pid":
            payload["heaters"] = heaters
        return payload

    @staticmethod
    def _klipper_helper(status: Dict[str, Any]) -> str:
        if (status.get("manual_probe") or {}).get("is_active"):
            return "manual_probe"
        if (status.get("bed_screws") or {}).get("is_active"):
            return "bed_screws"
        return ""

    async def _read_probe(self) -> Optional[bool]:
        """True triggered, False open, None when it could not be read.

        ``QUERY_PROBE`` moves nothing. The answer is taken from
        ``probe.last_query`` rather than from console text.
        """
        try:
            await self.moonraker.run_gcode("QUERY_PROBE")
            value = (await self.moonraker.object_status("probe")).get("last_query")
        except MoonrakerError as error:
            log.warning("QUERY_PROBE failed: %s", error.message)
            return None
        if isinstance(value, bool):
            return value
        if isinstance(value, (int, float)):
            return bool(value)
        return None

    # =================================================================== starting
    async def start(self, kind: str) -> Session:
        if kind not in KINDS or kind == "z_apply":
            raise CalibrationRefused("calib.unknown_kind", status=404)
        if self.active:
            raise CalibrationRefused("calib.already_running", kind=self.session.kind)  # type: ignore[union-attr]
        if self._live_busy:
            raise CalibrationRefused("calib.busy")

        # Claim the slot before the first await, so two phones starting at once
        # cannot both get past the check above.
        session = Session(
            id=uuid.uuid4().hex[:12], kind=kind, busy="checking",
            started_at=self._clock(), updated_at=self._clock(),
        )
        previous, self.session = self.session, session
        try:
            ready = await self.readiness(kind)
        except MoonrakerError as error:
            self.session = previous
            raise CalibrationRefused(f"conn.{error.kind}", status=502, detail=error.message)
        except BaseException:
            self.session = previous
            raise

        if not ready["ready"]:
            self.session = previous
            failed = [c for c in ready["checks"] if c["state"] == "fail"]
            raise CalibrationRefused(
                f"calib.check.{failed[0]['id']}", detail=str(failed[0]["values"].get("detail") or ""),
                checks=ready["checks"],
            )

        session.data = {
            "bounds": ready.get("bounds", {}),
            "probe": ready.get("probe"),
            "warnings": [c for c in ready["checks"] if c["state"] == "warn"],
        }
        if kind in {"screws", "bed_screws"}:
            session.data["layout"] = ready["screws"]
            session.data["thread"] = ready["thread"]
            session.data["history"] = []
        if kind == "pid":
            session.data["heaters"] = ready["heaters"]
            session.data["tuned"] = []
        if kind == "mesh":
            session.data["previous"] = self._load("calibration.mesh_last", None)
        session.busy = ""
        await self._changed(session)
        return session

    # ==================================================================== actions
    async def act(
        self,
        session_id: str,
        action: str,
        *,
        revision: int,
        request_id: str,
        params: Optional[Dict[str, Any]] = None,
        wait: float = 0.0,
    ) -> Session:
        """Accept one action and return the session as it is once accepted.

        ``request_id`` makes a retried HTTP request harmless: the phone may
        resend after a dropped connection without the nozzle moving twice.
        ``revision`` makes a stale tap harmless: a button drawn for a state
        that no longer exists is refused instead of applied to the new one.
        """
        session = self.session
        if session is None or session.id != session_id:
            raise CalibrationRefused("calib.no_session", status=404)
        if request_id in self._recent_requests:
            return session
        params = params or {}

        if action == "abort":
            # Never refused for being stale: getting out must always work.
            self._remember(request_id)
            await self._abort(session)
            return session

        if session.finished:
            raise CalibrationRefused("calib.finished")
        if session.busy:
            raise CalibrationRefused("calib.busy", what=session.busy)
        if revision != session.revision:
            raise CalibrationRefused("calib.stale")
        if action not in session.actions():
            raise CalibrationRefused("calib.not_now", action=action, phase=session.phase)

        if self._clock() - session.updated_at > SUPERVISION_EXPIRES:
            # Nobody has touched this for a while; "I am at the printer" was
            # true then and has to be said again.
            session.supervised = False
        if not session.supervised:
            if params.get("supervised") is not True:
                raise CalibrationRefused("calib.supervision_required")
            session.supervised = True

        handler, label = self._handler(session, action, params)
        self._remember(request_id)
        # From here to create_task there is no await, so nothing can interleave.
        session.busy = label
        session.error = None
        self._task = asyncio.create_task(self._run(session, handler), name=f"calibration-{action}")
        await self._changed(session)
        if wait > 0:
            # A nudge finishes in a second; answering with the new height saves
            # the phone a poll. Shielded: the caller leaving changes nothing.
            await asyncio.wait({self._task}, timeout=wait)
        return session

    def _remember(self, request_id: str) -> None:
        self._recent_requests.append(request_id)
        del self._recent_requests[:-50]

    def _handler(
        self, session: Session, action: str, params: Dict[str, Any]
    ) -> tuple[Callable[[], Awaitable[None]], str]:
        """Validate parameters now (so a refusal is immediate), run later."""
        if action == "home":
            return (lambda: self._do_home(session)), "homing"
        if action == "probe":
            return (lambda: self._do_probe_calibrate(session)), "probing"
        if action == "move":
            delta = readings.number(params.get("delta"))
            allowed = set(FINE_STEPS) | set(APPROACH_STEPS)
            if delta is None or round(abs(delta), 4) not in allowed:
                raise CalibrationRefused("calib.bad_step", status=422)
            self._check_step(session, delta)
            return (lambda: self._do_testz(session, delta)), "moving"
        if action == "accept":
            z, start = session.data.get("z_position"), session.data.get("z_start")
            if z is None or start is None or z >= start - 1e-6:
                # Klipper refuses this too, and ends the session when it does.
                raise CalibrationRefused("calib.not_lowered")
            return (lambda: self._do_accept(session)), "accepting"
        if action == "raise":
            return (lambda: self._do_raise(session)), "raising"
        if action == "measure":
            if session.kind == "screws":
                return (lambda: self._do_screws(session)), "homing"
            name = str(params.get("profile") or "default")
            if not PROFILE_RE.match(name):
                raise CalibrationRefused("calib.bad_profile", status=422)
            return (lambda: self._do_mesh(session, name)), "homing"
        if action == "tune":
            heater = next(
                (h for h in session.data["heaters"] if h["id"] == params.get("heater")), None
            )
            target = readings.number(params.get("target"))
            if heater is None or target is None:
                raise CalibrationRefused("calib.bad_target", status=422)
            if not heater["min_target"] <= target <= heater["max_target"]:
                raise CalibrationRefused(
                    "calib.bad_target", status=422,
                    min=heater["min_target"], max=heater["max_target"],
                )
            return (lambda: self._do_tune(session, heater, round(target))), "tuning"
        if action == "begin":
            if params.get("offset_trusted") is not True:
                raise CalibrationRefused("calib.offset_not_confirmed")
            return (lambda: self._do_bed_screws(session)), "homing"
        if action in {"screw_ok", "screw_adjusted"}:
            command = "ACCEPT" if action == "screw_ok" else "ADJUSTED"
            return (lambda: self._do_screw_answer(session, command)), "moving"
        if action == "save":
            expected = params.get("expected")
            if params.get("confirm") is not True or expected != session.data.get("confirm_token"):
                raise CalibrationRefused("calib.confirm_required")
            return (lambda: self._do_save(session)), "saving"
        if action == "discard":
            return (lambda: self._do_discard(session)), "finishing"
        if action == "finish":
            return (lambda: self._do_finish(session)), "finishing"
        raise CalibrationRefused("calib.not_now", action=action, phase=session.phase)

    async def _run(self, session: Session, handler: Callable[[], Awaitable[None]]) -> None:
        try:
            await handler()
        except _StepFailed as failure:
            session.error = {"key": failure.key, "detail": failure.detail}
            if failure.phase:
                session.phase = failure.phase
            if not session.finished:
                await self._resync_after_error(session, failure.detail)
        except MoonrakerError as error:
            session.error = {"key": f"conn.{error.kind}", "detail": error.message}
            await self._resync_after_error(session, error.message)
        except asyncio.CancelledError:
            raise
        except Exception as error:  # noqa: BLE001
            log.exception("Calibration step failed")
            session.error = {"key": "calib.internal", "detail": str(error)}
        finally:
            session.busy = ""
        if session.abort_requested and not session.finished:
            session.error = None
            await self._leave_helper(session)
            await self._note_pending(session)
            session.phase = "aborted"
        await self._changed(session)

    async def _resync_after_error(self, session: Session, detail: str) -> None:
        """After a failed command, ask the printer where things really stand."""
        try:
            status = await self._query("webhooks", "toolhead", "manual_probe", "bed_screws")
        except MoonrakerError:
            return
        if str((status.get("webhooks") or {}).get("state") or "ready") != "ready":
            session.phase = "failed"
            session.error = {
                "key": "conn.klippy_shutdown",
                "detail": str((status.get("webhooks") or {}).get("state_message") or detail),
            }
            return
        homed = str((status.get("toolhead") or {}).get("homed_axes") or "")
        helper = self._klipper_helper(status)
        if session.phase == "adjust" and not helper:
            # A failed TESTZ move makes Klipper end the manual probe itself.
            session.phase = "homed" if len(set(homed) & set("xyz")) == 3 else "prepare"
        elif session.phase == "homed" and len(set(homed) & set("xyz")) != 3:
            session.phase = "prepare"

    # ================================================================ aborting
    async def _abort(self, session: Session) -> None:
        if session.finished:
            return
        if session.busy:
            # Klipper cannot be interrupted mid-move by anything short of an
            # emergency stop, and pretending otherwise would be dangerous.
            session.abort_requested = True
            await self._changed(session)
            return
        await self._leave_helper(session)
        await self._note_pending(session)
        session.phase = "aborted"
        await self._changed(session)

    async def _note_pending(self, session: Session) -> None:
        """What an aborted session leaves in Klipper's memory.

        Klipper keeps a measured value until it restarts, so any later
        SAVE_CONFIG would still write it. Not something to leave unsaid.
        """
        try:
            configfile = await self.moonraker.object_status("configfile")
        except MoonrakerError:
            return
        session.data["saved"] = False
        session.data["left_pending"] = sorted(readings.pending_items(configfile))

    async def _leave_helper(self, session: Session) -> None:
        """End Klipper's manual-probe / bed-screws tool, if it is open.

        Leaving it open is what made the next G28 fail with "Already in a
        manual Z probe. Use ABORT to abort it."
        """
        try:
            status = await self._query("manual_probe", "bed_screws")
            if self._klipper_helper(status):
                await self.moonraker.run_gcode("ABORT")
        except MoonrakerError as error:
            session.error = {"key": "calib.abort_failed", "detail": error.message}

    async def release_helper(self) -> bool:
        """Close a manual-probe tool left open by a crash or another client."""
        if self.active:
            raise CalibrationRefused("calib.already_running", kind=self.session.kind)  # type: ignore[union-attr]
        status = await self._query("manual_probe", "bed_screws")
        if not self._klipper_helper(status):
            return False
        await self.moonraker.run_gcode("ABORT")
        return True

    # ============================================================ shared steps
    async def _guard(self) -> Dict[str, Any]:
        """Re-check, right before moving, everything that can have changed."""
        status = await self._query(
            "webhooks", "print_stats", "toolhead", "manual_probe", "bed_screws", "configfile"
        )
        webhooks = status.get("webhooks") or {}
        if str(webhooks.get("state") or "ready") != "ready":
            raise _StepFailed(
                "conn.klippy_shutdown", str(webhooks.get("state_message") or ""), phase="failed"
            )
        if str((status.get("print_stats") or {}).get("state") or "") in {"printing", "paused"}:
            raise _StepFailed("calib.check.not_printing", phase="failed")
        external = self._external_busy()
        if external:
            raise _StepFailed("calib.check.app_idle", external)
        return status

    async def _require_open_probe(self, session: Session) -> None:
        reading = await self._read_probe()
        session.data["probe_reading"] = (
            "unreadable" if reading is None else "triggered" if reading else "open"
        )
        if reading is None:
            raise _StepFailed("calib.probe_unreadable")
        if reading:
            raise _StepFailed("calib.probe_triggered")

    async def _home(self, session: Session) -> None:
        """G28, with the probe read first and the result verified after."""
        status = await self._guard()
        if self._klipper_helper(status):
            raise _StepFailed("calib.check.no_other_tool")
        if (session.data.get("probe") or {}).get("section"):
            await self._require_open_probe(session)
        session.busy = "homing"
        await self._changed(session)
        try:
            await self.moonraker.run_gcode("G28")
        except MoonrakerError as error:
            if error.kind == FailureKind.REJECTED:
                raise _StepFailed("calib.homing_failed", error.message, phase="prepare")
            raise
        homed = str((await self.moonraker.object_status("toolhead")).get("homed_axes") or "")
        session.data["homed_axes"] = homed
        if set("xyz") - set(homed.lower()):
            raise _StepFailed("calib.homing_incomplete", homed or "-", phase="prepare")
        self._stop_if_aborted(session)

    def _stop_if_aborted(self, session: Session) -> None:
        if session.abort_requested:
            raise _StepFailed("calib.aborted")

    async def _do_home(self, session: Session) -> None:
        await self._home(session)
        session.phase = "homed"

    async def _do_raise(self, session: Session) -> None:
        """Lift the nozzle clear. Up only, and never past the top."""
        await self._guard()
        toolhead = await self.moonraker.object_status("toolhead")
        z = readings.number((toolhead.get("position") or [0, 0, None])[2])
        top = (session.data.get("bounds") or {}).get("max_z")
        if z is None or top is None or z + RAISE_MM > top:
            raise _StepFailed("calib.cannot_raise")
        await self.moonraker.run_gcode(
            "SAVE_GCODE_STATE NAME=neptune_raise\nG91\n"
            f"G1 Z{RAISE_MM:g} F600\nRESTORE_GCODE_STATE NAME=neptune_raise"
        )
        session.data["raised"] = True

    # ================================================================ Z offset
    async def _do_probe_calibrate(self, session: Session) -> None:
        status = await self._guard()
        toolhead = status.get("toolhead") or {}
        if set("xyz") - set(str(toolhead.get("homed_axes") or "").lower()):
            raise _StepFailed("calib.not_homed", phase="prepare")
        await self._require_open_probe(session)
        await self._move_to_centre(session, toolhead)
        self._stop_if_aborted(session)

        try:
            await self.moonraker.run_gcode("PROBE_CALIBRATE")
        except MoonrakerError as error:
            if error.kind == FailureKind.REJECTED:
                raise _StepFailed("calib.probing_failed", error.message)
            raise
        manual = await self.moonraker.object_status("manual_probe")
        if not manual.get("is_active"):
            raise _StepFailed("calib.manual_probe_missing")
        z = readings.number(manual.get("z_position"))
        if z is None:
            raise _StepFailed("calib.manual_probe_missing")

        settings = (status.get("configfile") or {}).get("settings") or {}
        bounds = readings.bed_bounds(settings, toolhead)
        session.data.update(
            z_start=z, z_min=bounds.get("min_z"), travel_down=0.0, moves=[], last_move=None,
        )
        self._set_height(session, manual)
        session.phase = "adjust"

    async def _move_to_centre(self, session: Session, toolhead: Dict[str, Any]) -> None:
        """Klipper's guide: "move the head to a position near the center of the
        bed" before PROBE_CALIBRATE. safe_z_home usually left it there; when it
        did not, go there - lifted, and inside the machine's own limits."""
        bounds = session.data.get("bounds") or {}
        position = toolhead.get("position") or []
        try:
            centre = [(bounds[f"min_{a}"] + bounds[f"max_{a}"]) / 2 for a in "xy"]
            span = [bounds[f"max_{a}"] - bounds[f"min_{a}"] for a in "xy"]
            current = [float(position[0]), float(position[1])]
            top = bounds["max_z"]
        except (KeyError, IndexError, TypeError, ValueError):
            raise _StepFailed("calib.limits_unknown")
        if all(abs(current[i] - centre[i]) <= span[i] * 0.25 for i in (0, 1)):
            return
        lift = min(max(10.0, readings.number(position[2]) or 0.0), top)
        await self.moonraker.run_gcode(
            "SAVE_GCODE_STATE NAME=neptune_centre\nG90\n"
            f"G1 Z{lift:.3f} F600\nG1 X{centre[0]:.3f} Y{centre[1]:.3f} F6000\n"
            "RESTORE_GCODE_STATE NAME=neptune_centre"
        )

    def _set_height(self, session: Session, manual: Dict[str, Any]) -> None:
        z = readings.number(manual.get("z_position"))
        session.data["z_position"] = z
        session.data["z_lower"] = readings.number(manual.get("z_position_lower"))
        session.data["z_upper"] = readings.number(manual.get("z_position_upper"))
        session.data["steps"] = self._allowed_steps(session)

    def _allowed_steps(self, session: Session) -> List[Dict[str, Any]]:
        steps = []
        for size in (*FINE_STEPS, *sorted(APPROACH_STEPS)):
            steps.append(
                {
                    "size": size,
                    "approach": size in APPROACH_STEPS,
                    "down": self._step_problem(session, -size) is None,
                    "up": self._step_problem(session, size) is None,
                }
            )
        return steps

    def _step_problem(self, session: Session, delta: float) -> Optional[str]:
        z = session.data.get("z_position")
        if z is None:
            return "calib.manual_probe_missing"
        target = z + delta
        size = round(abs(delta), 4)
        if delta > 0:
            top = (session.data.get("bounds") or {}).get("max_z")
            return "calib.above_max" if top is not None and target > top else None
        floor = session.data.get("z_min")
        if floor is not None and target < floor - 1e-9:
            # Klipper would refuse the move *and* throw the session away.
            return "calib.below_min"
        if size in APPROACH_STEPS and target < APPROACH_STEPS[size] - 1e-9:
            return "calib.step_too_big_here"
        if session.data.get("travel_down", 0.0) + size > MAX_TRAVEL_DOWN + 1e-9:
            return "calib.travel_exhausted"
        return None

    def _check_step(self, session: Session, delta: float) -> None:
        problem = self._step_problem(session, delta)
        if problem:
            raise CalibrationRefused(
                problem, z=session.data.get("z_position"), min=session.data.get("z_min")
            )

    async def _do_testz(self, session: Session, delta: float) -> None:
        manual = await self.moonraker.object_status("manual_probe")
        if not manual.get("is_active"):
            raise _StepFailed("calib.manual_probe_ended", phase="homed")
        before = readings.number(manual.get("z_position"))
        await self.moonraker.run_gcode(f"TESTZ Z={delta:+.3f}")
        manual = await self.moonraker.object_status("manual_probe")
        after = readings.number(manual.get("z_position"))
        if not manual.get("is_active") or before is None or after is None:
            raise _StepFailed("calib.manual_probe_ended", phase="homed")
        moved = round(after - before, 6)
        if moved < 0:
            session.data["travel_down"] = round(session.data.get("travel_down", 0.0) - moved, 4)
        session.data["last_move"] = {
            "requested": delta,
            "actual": moved,
            # "WARNING: No change in position (reached stepper resolution)"
            "no_change": abs(moved) < 1e-6,
        }
        session.data["moves"] = (session.data.get("moves") or [])[-29:] + [round(after, 4)]
        self._set_height(session, manual)

    async def _do_accept(self, session: Session) -> None:
        section = (session.data.get("probe") or {}).get("section")
        await self.moonraker.run_gcode("ACCEPT")
        await self._enter_review(session, str(section))

    async def _enter_review(self, session: Session, section: str) -> None:
        configfile = await self.moonraker.object_status("configfile")
        pending = readings.pending_items(configfile)
        proposed = readings.number((pending.get(section) or {}).get("z_offset"))
        if proposed is None:
            raise _StepFailed("calib.accept_failed", phase="homed")
        old = readings.number(
            ((configfile.get("settings") or {}).get(section) or {}).get("z_offset")
        )
        others = {name: opts for name, opts in pending.items() if name != section}
        session.data["review"] = {
            "section": section,
            "old": old,
            "proposed": proposed,
            "change": round(proposed - old, 4) if old is not None else None,
            # A big jump is normal after a repair and alarming otherwise; the
            # app says which and lets the person decide.
            "large_change": old is not None and abs(proposed - old) > 0.5,
            # SAVE_CONFIG writes *everything* pending, not just this.
            "also_saved": sorted(others),
        }
        session.data["confirm_token"] = f"{section}.z_offset={proposed:.3f}"
        session.phase = "review"

    # ================================================================== saving
    async def _do_save(self, session: Session) -> None:
        await self._guard()
        configfile = await self.moonraker.object_status("configfile")
        pending = readings.pending_items(configfile)
        expected = self._expected_after_save(session, pending)

        backup = await self._backup(f"before calibration ({session.kind})")
        if not backup:
            raise _StepFailed("calib.backup_failed")
        session.data["backup_id"] = backup

        try:
            await self.moonraker.run_gcode("SAVE_CONFIG")
        except MoonrakerError as error:
            if error.kind == FailureKind.REJECTED:
                raise _StepFailed("calib.save_rejected", error.message)
            # Anything else is what a restart looks like from out here: the
            # process that would have answered is the one being replaced.
            log.info("SAVE_CONFIG ended the connection (%s); waiting for Klipper", error.kind)

        session.busy = "restarting"
        await self._changed(session)
        await self._wait_for_restart()

        session.busy = "verifying"
        await self._changed(session)
        await self._verify_saved(session, expected)
        session.data["saved"] = True
        session.data["verified"] = True
        session.phase = "done"

    def _expected_after_save(
        self, session: Session, pending: Dict[str, Dict[str, str]]
    ) -> Dict[str, Any]:
        if session.kind == "pid":
            wanted = {row["id"]: row["new"] for row in session.data["tuned"]}
            if not wanted:
                raise _StepFailed("calib.nothing_pending")
            for heater, terms in wanted.items():
                if not self._same_terms(readings.pid_terms(pending.get(heater)), terms):
                    raise _StepFailed("calib.pending_changed")
            return {"pid": wanted}
        if session.kind == "mesh":
            name = f"bed_mesh {session.data.get('profile')}"
            if name not in pending:
                raise _StepFailed("calib.nothing_pending")
            return {"mesh": session.data.get("profile")}
        review = session.data.get("review") or {}
        current = readings.number((pending.get(review.get("section")) or {}).get("z_offset"))
        if current is None or abs(current - review["proposed"]) > 5e-4:
            # Something changed it since the person read the number.
            raise _StepFailed("calib.pending_changed")
        return {"section": review["section"], "z_offset": review["proposed"]}

    async def _wait_for_restart(self) -> None:
        """Until Klipper is ready with nothing left to save.

        ``save_config_pending`` is what tells a restarted Klipper from one that
        has not begun restarting yet: both say "ready".
        """
        deadline = self._clock() + self._restart_timeout
        last = ""
        while self._clock() < deadline:
            await asyncio.sleep(self._poll)
            try:
                info = await self.moonraker.server_info()
                state = str(info.get("klippy_state") or "")
                if state == "ready":
                    configfile = await self.moonraker.object_status("configfile")
                    if configfile and not configfile.get("save_config_pending"):
                        return
                elif state == "error":
                    detail = str((await self.moonraker.printer_info()).get("state_message") or "")
                    raise _StepFailed("calib.restart_error", detail, phase="failed")
                last = state
            except MoonrakerError as error:
                last = error.message
        raise _StepFailed("calib.restart_timeout", last, phase="failed")

    async def _verify_saved(self, session: Session, expected: Dict[str, Any]) -> None:
        """The number is saved when the restarted printer says so, not before."""
        if "pid" in expected:
            configfile = await self.moonraker.object_status("configfile")
            settings = configfile.get("settings") or {}
            for heater, terms in expected["pid"].items():
                block = settings.get(heater) or {}
                if block.get("control") != "pid" or not self._same_terms(
                    readings.pid_terms(block), terms
                ):
                    raise _StepFailed("calib.not_persisted", heater, phase="failed")
            return
        if "mesh" in expected:
            mesh = await self.moonraker.object_status("bed_mesh")
            stored = next(
                (p for p in readings.mesh_profiles(mesh) if p["name"] == expected["mesh"]), None
            )
            wanted = (session.data.get("mesh") or {}).get("points")
            found = ((stored or {}).get("mesh") or {}).get("points")
            same = bool(wanted and found) and len(wanted) == len(found) and all(
                len(a) == len(b) and all(abs(x - y) < 2e-3 for x, y in zip(a, b))
                for a, b in zip(wanted, found)
            )
            if not same:
                raise _StepFailed("calib.not_persisted", phase="failed")
            return
        configfile = await self.moonraker.object_status("configfile")
        value = readings.number(
            ((configfile.get("settings") or {}).get(expected["section"]) or {}).get("z_offset")
        )
        session.data["loaded_value"] = value
        if value is None or abs(value - expected["z_offset"]) > 5e-4:
            raise _StepFailed("calib.not_persisted", str(value), phase="failed")

    async def _do_discard(self, session: Session) -> None:
        """Finish without saving, and say what that leaves behind."""
        pending = readings.pending_items(await self.moonraker.object_status("configfile"))
        session.data["saved"] = False
        # Klipper keeps the value in memory until it restarts, so any later
        # SAVE_CONFIG would still write it. Not something to leave unsaid.
        session.data["left_pending"] = sorted(pending)
        session.phase = "done"

    async def _do_finish(self, session: Session) -> None:
        session.phase = "done"

    # ================================================================== heaters
    async def _do_tune(self, session: Session, heater: Dict[str, Any], target: int) -> None:
        """PID_CALIBRATE: heat, let it swing around the target, measure.

        Moves nothing. Klipper answers only when the test is over, minutes
        later, and turns the heater off itself. Nothing short of an emergency
        stop interrupts it, which the app says while it runs.
        """
        name = heater["id"]
        status = await self._guard()
        if self._klipper_helper(status):
            raise _StepFailed("calib.check.no_other_tool")
        earlier = readings.pid_terms(
            readings.pending_items(status.get("configfile") or {}).get(name)
        )
        started = self._clock()
        session.data["tuning"] = {"heater": name, "target": target, "started_at": started}
        await self._changed(session)
        lost = False
        try:
            await self.moonraker.run_gcode(f"PID_CALIBRATE HEATER={name} TARGET={target}")
        except MoonrakerError as error:
            if error.kind == FailureKind.REJECTED:
                raise _StepFailed("calib.tuning_failed", error.message)
            if error.kind != FailureKind.OUTCOME_UNKNOWN:
                raise
            # The heater may well be on. Watch it until it is off rather than
            # offer a button that would queue a second test behind the first.
            log.info("Lost the answer to PID_CALIBRATE; watching the heater instead")
            lost = True
            await self._wait_for_heater(name)
        finally:
            session.data["tuning"] = None

        configfile = await self.moonraker.object_status("configfile")
        pending = readings.pending_items(configfile)
        terms = readings.pid_terms(pending.get(name))
        if terms is None or (lost and self._same_terms(terms, earlier)):
            raise _StepFailed("calib.no_pid_result")

        row = {
            "id": name, "target": target, "old": heater["pid"], "new": terms,
            "control": heater["control"], "seconds": round(self._clock() - started),
        }
        tuned = [r for r in session.data["tuned"] if r["id"] != name] + [row]
        session.data["tuned"] = tuned
        names = [r["id"] for r in tuned]
        session.data["review"] = {
            "section": ", ".join(names),
            "also_saved": sorted(section for section in pending if section not in names),
        }
        session.data["confirm_token"] = ";".join(
            f"{r['id']}=" + ",".join(f"{r['new'][term]:.3f}" for term in readings.PID_TERMS)
            for r in tuned
        )
        session.phase = "review"

    @staticmethod
    def _same_terms(a: Optional[Dict[str, float]], b: Optional[Dict[str, float]]) -> bool:
        if a is None or b is None:
            return False
        return all(abs(a[term] - b[term]) < 5e-4 for term in readings.PID_TERMS)

    async def _wait_for_heater(self, name: str) -> None:
        """Until Klipper has turned ``name`` off, however the link behaves."""
        deadline = self._clock() + TUNING_TIMEOUT
        while self._clock() < deadline:
            await asyncio.sleep(self._poll)
            try:
                status = await self._query("webhooks", name)
            except MoonrakerError:
                continue
            webhooks = status.get("webhooks") or {}
            if str(webhooks.get("state") or "ready") != "ready":
                raise _StepFailed(
                    "conn.klippy_shutdown", str(webhooks.get("state_message") or ""),
                    phase="failed",
                )
            target = readings.number((status.get(name) or {}).get("target"))
            if target is not None and target <= 0:
                return
        raise _StepFailed("calib.tuning_failed")

    # ================================================================== screws
    async def _do_screws(self, session: Session) -> None:
        # Always home again: turning a knob moves the bed, and Klipper's guide
        # is "Always run G28 first and then run SCREWS_TILT_CALCULATE".
        await self._home(session)
        await self._require_open_probe(session)
        session.busy = "measuring"
        await self._changed(session)
        try:
            await self.moonraker.run_gcode("SCREWS_TILT_CALCULATE")
        except MoonrakerError as error:
            if error.kind == FailureKind.REJECTED:
                raise _StepFailed("calib.probing_failed", error.message)
            raise
        results = (await self.moonraker.object_status("screws_tilt_adjust")).get("results") or {}
        measurement = readings.screw_results(session.data["layout"], results, session.data["thread"])
        if measurement is None:
            raise _StepFailed("calib.no_screw_results")
        measurement["measured_at"] = self._clock()

        history = session.data["history"]
        previous = history[-1] if history else None
        session.data["comparison"] = readings.compare_screws(previous, measurement)
        session.data["measurement"] = measurement
        session.data["history"] = (history + [measurement])[-8:]
        offsets = session.data.get("probe") or {}
        # "adjusting the bed tilt will invalidate any previous probe
        # calibration" when the probe sits beside the nozzle.
        session.data["recheck_z_offset"] = bool(offsets.get("x_offset") or offsets.get("y_offset"))
        session.phase = "measured"
        if self._on_screws is not None:
            self._on_screws(measurement)

    async def _do_bed_screws(self, session: Session) -> None:
        await self._home(session)
        session.busy = "moving"
        await self._changed(session)
        await self.moonraker.run_gcode("BED_SCREWS_ADJUST")
        await self._read_bed_screws(session, starting=True)

    async def _do_screw_answer(self, session: Session, command: str) -> None:
        if not (await self.moonraker.object_status("bed_screws")).get("is_active"):
            raise _StepFailed("calib.manual_probe_ended", phase="prepare")
        await self.moonraker.run_gcode(command)
        await self._read_bed_screws(session, starting=False)

    async def _read_bed_screws(self, session: Session, *, starting: bool) -> None:
        tool = await self.moonraker.object_status("bed_screws")
        if not tool.get("is_active"):
            if starting:
                raise _StepFailed("calib.manual_probe_missing")
            session.phase = "done"
            return
        session.data["current_screw"] = int(tool.get("current_screw") or 0)
        session.data["accepted_screws"] = int(tool.get("accepted_screws") or 0)
        session.data["screw_pass"] = str(tool.get("state") or "adjust")
        session.phase = "adjust"

    # ==================================================================== mesh
    async def _do_mesh(self, session: Session, profile: str) -> None:
        await self._home(session)
        await self._require_open_probe(session)
        session.busy = "measuring"
        await self._changed(session)
        try:
            await self.moonraker.run_gcode(f"BED_MESH_CALIBRATE PROFILE={profile}")
        except MoonrakerError as error:
            if error.kind == FailureKind.REJECTED:
                raise _StepFailed("calib.probing_failed", error.message)
            raise
        summary = readings.active_mesh(await self.moonraker.object_status("bed_mesh"))
        if summary is None:
            raise _StepFailed("calib.no_mesh")
        summary["measured_at"] = self._clock()
        if session.data.get("mesh"):
            session.data["previous"] = session.data["mesh"]
        session.data["mesh"] = summary
        session.data["profile"] = profile
        session.data["confirm_token"] = f"bed_mesh {profile}"
        pending = readings.pending_items(await self.moonraker.object_status("configfile"))
        session.data["review"] = {
            "section": f"bed_mesh {profile}",
            "also_saved": sorted(name for name in pending if name != f"bed_mesh {profile}"),
        }
        session.phase = "measured"
        self._store("calibration.mesh_last", summary)

    async def mesh(self) -> Dict[str, Any]:
        """The active mesh and every stored profile. Reads only."""
        status = await self._query("bed_mesh", "configfile")
        configfile = status.get("configfile") or {}
        mesh = status.get("bed_mesh") or {}
        return {
            "configured": "bed_mesh" in (configfile.get("settings") or {}),
            "active": readings.active_mesh(mesh),
            "profiles": readings.mesh_profiles(mesh),
            "pending": sorted(
                name for name in readings.pending_items(configfile) if name.startswith("bed_mesh")
            ),
        }

    async def mesh_profile(self, action: str, name: str = "") -> Dict[str, Any]:
        """Load, clear or remove a mesh. None of these move the printer."""
        if self.active:
            raise CalibrationRefused("calib.already_running", kind=self.session.kind)  # type: ignore[union-attr]
        if action != "clear" and not PROFILE_RE.match(name):
            raise CalibrationRefused("calib.bad_profile", status=422)
        await self._refuse_while_printing()
        known = {p["name"] for p in (await self.mesh())["profiles"]}
        if action in {"load", "remove"} and name not in known:
            raise CalibrationRefused("calib.no_such_profile", status=404)
        command = {
            "load": f"BED_MESH_PROFILE LOAD={name}",
            "remove": f"BED_MESH_PROFILE REMOVE={name}",
            "clear": "BED_MESH_CLEAR",
        }.get(action)
        if command is None:
            raise CalibrationRefused("calib.not_now", status=422)
        await self.moonraker.run_gcode(command)
        return await self.mesh()

    async def _refuse_while_printing(self) -> None:
        status = await self._query("print_stats")
        if str((status.get("print_stats") or {}).get("state") or "") in {"printing", "paused"}:
            raise CalibrationRefused("calib.check.not_printing")

    # ================================================================== live Z
    async def live_z(self) -> Dict[str, Any]:
        """The temporary offset, kept apart from the saved probe offset."""
        status = await self._query("gcode_move", "toolhead", "print_stats", "configfile", "probe")
        origin = (status.get("gcode_move") or {}).get("homing_origin") or []
        settings = (status.get("configfile") or {}).get("settings") or {}
        section = readings.probe_section_name(settings, status.get("probe") or {})
        homed = str((status.get("toolhead") or {}).get("homed_axes") or "")
        return {
            "offset": readings.number(origin[2]) if len(origin) > 2 else None,
            "probe_offset": readings.probe_offsets(settings, section)["z"],
            "homed": "z" in homed.lower(),
            "printing": str((status.get("print_stats") or {}).get("state") or "") == "printing",
            "steps": list(LIVE_STEPS),
            "limit": MAX_LIVE_OFFSET,
        }

    async def adjust_live_z(self, delta: float, *, request_id: str) -> Dict[str, Any]:
        """Baby-step. Meant for the first layer, so allowed while printing."""
        if self.active:
            raise CalibrationRefused("calib.already_running", kind=self.session.kind)  # type: ignore[union-attr]
        if self._live_busy:
            raise CalibrationRefused("calib.busy")
        if round(abs(delta), 4) not in LIVE_STEPS:
            raise CalibrationRefused("calib.bad_step", status=422)
        self._live_busy = True
        try:
            if request_id in self._recent_requests:
                return await self.live_z()
            current = await self.live_z()
            if not current["homed"] or current["offset"] is None:
                raise CalibrationRefused("calib.not_homed")
            if abs(current["offset"] + delta) > MAX_LIVE_OFFSET + 1e-9:
                raise CalibrationRefused("calib.live_limit", limit=MAX_LIVE_OFFSET)
            self._remember(request_id)
            await self.moonraker.run_gcode(f"SET_GCODE_OFFSET Z_ADJUST={delta:+.3f} MOVE=1")
            return await self.live_z()
        finally:
            self._live_busy = False

    async def make_live_z_permanent(self) -> Session:
        """Turn the live offset into a proposed probe offset, for review.

        Uses Klipper's own ``Z_OFFSET_APPLY_PROBE``; nothing is written until
        the same review-confirm-verify path the paper test uses.
        """
        if self.holds_printer:
            raise CalibrationRefused("calib.already_running")
        await self._refuse_while_printing()
        current = await self.live_z()
        if not current["offset"]:
            raise CalibrationRefused("calib.live_zero")
        status = await self._query("configfile", "probe")
        settings = (status.get("configfile") or {}).get("settings") or {}
        section = readings.probe_section_name(settings, status.get("probe") or {})
        if section is None:
            raise CalibrationRefused("calib.check.probe_configured")
        if self.holds_printer:
            raise CalibrationRefused("calib.already_running")
        session = Session(
            id=uuid.uuid4().hex[:12], kind="z_apply", busy="accepting", supervised=True,
            started_at=self._clock(), updated_at=self._clock(),
            data={"probe": {"section": section}, "live_offset": current["offset"]},
        )
        self.session = session
        try:
            await self.moonraker.run_gcode("Z_OFFSET_APPLY_PROBE")
            await self._enter_review(session, section)
        except (_StepFailed, MoonrakerError) as error:
            session.phase = "failed"
            session.error = {
                "key": getattr(error, "key", None) or f"conn.{getattr(error, 'kind', 'server')}",
                "detail": getattr(error, "detail", "") or getattr(error, "message", ""),
            }
        finally:
            session.busy = ""
        await self._changed(session)
        return session

    # ================================================================ watching
    async def observe(self, *, online: bool, klippy_state: str) -> None:
        """Called on every status poll, to notice what happened behind our back:
        a firmware restart, an emergency stop, an ABORT typed in Mainsail."""
        session = self.session
        if session is None or session.finished or session.busy:
            return
        lost = not online
        if session.data.get("connection_lost", False) != lost:
            session.data["connection_lost"] = lost
            await self._changed(session)
        if lost:
            return
        if klippy_state != "ready":
            session.phase = "failed"
            session.error = {"key": "calib.interrupted", "detail": klippy_state}
            await self._changed(session)
            return
        if session.phase != "adjust" or self._clock() - self._last_sync < 3.0:
            return
        self._last_sync = self._clock()
        name = "bed_screws" if session.kind == "bed_screws" else "manual_probe"
        try:
            tool = await self.moonraker.object_status(name)
        except MoonrakerError:
            return
        if session.busy or session.finished:
            return
        if tool and not tool.get("is_active"):
            session.phase = "prepare"
            session.supervised = False
            session.error = {"key": "calib.manual_probe_ended", "detail": ""}
            await self._changed(session)

    async def shutdown(self) -> None:
        """The service is stopping. The command in flight belongs to Klipper
        now; only our waiting for it is cancelled."""
        if self._task is not None and not self._task.done():
            self._task.cancel()
            try:
                await self._task
            except (asyncio.CancelledError, Exception):  # noqa: BLE001
                pass
