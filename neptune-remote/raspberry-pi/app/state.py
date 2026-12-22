"""Application service container and background orchestration.

The monitor polls Moonraker, derives discrete printer events, and drives every
subsystem from one place:

    print started   -> history entry, recording, timelapse, vision monitor,
                       library print counter
    layer change    -> timelapse frame (layer mode), recording edge modes
    print finished  -> stop recording, render timelapse, stop vision,
                       subtract filament, close history, arm auto power off

Ordering rule enforced here: printer control and safety always win. Recording,
timelapse and vision failures are logged and surfaced, never fatal.
"""

from __future__ import annotations

import asyncio
import contextlib
import logging
import time
import uuid
from pathlib import Path
from typing import Any, Dict, List, Optional

from . import system_info
from .backup.daily import DailyBackup
from .backup.service import BackupService
from .camera.ptz import PTZController
from .camera.service import CameraService
from .config import AppConfig
from .cost.calculator import CostCalculator
from .db import Database
from .filament.store import FilamentStore, grams_from_mm
from .hub import EventHub
from .knowledge import translate_error
from .doctor.engine import DiagnosticInput, DiagnosticsEngine
from .doctor.workflows import WorkflowRunner
from .eject import DEFAULT_MIN_EXTRUDE_C, MAX_BED_C, EjectWaiter
from .gcode.validator import GCodeReport, analyse_gcode
from .klipper.model import ParsedConfig, parse_config
from .klipper.store import ConfigStore
from .klipper.validator import NEPTUNE_3_PLUS
from .library.store import LibraryStore
from .preflight import PreflightReport, run_preflight
from .safety.engine import PrinterSafetyEngine, SafetyContext
from .slicer import bed_mesh as print_mesh
from .slicer.colors import color_from_display
from .slicer.golden import GoldenProfileStore
from .maintenance.store import MaintenanceStore
from .calibration import CalibrationEngine, readings
from .moonraker import FailureKind, MoonrakerClient, MoonrakerError
from .paths import StorageLayout
from .anomaly import AnomalyDetector
from .estimate import PrintTimeEstimator, learn_calibration, slicer_seconds_from_metadata
from .learning import Outcome, report
from .notify import HeartbeatPinger, NotificationService
from .power import (
    OutageWatcher,
    PowerError,
    PowerProvider,
    PowerState,
    build_power_provider,
    evaluate_power_off,
    snapshot_from_status,
)
from .printer_state import fetch_status
from .printqueue.store import PrintQueueStore
from .products.store import ProductStore
from .business.store import BusinessStore
from .recording.service import RecordingError, RecordingService
from .recording.store import VideoStore
from .schemas import PrinterEvent, PrinterStatusResponse, SliceJob
from .slicer import ProfileStore, SliceJobManager, build_engine
from .storage import GCodeStore, HistoryDB, ModelStore
from .timelapse.service import TimelapseService
from .vision.detector import VisionDetector, VisionEvent

log = logging.getLogger("neptune.state")


def _optional_float(value: Any) -> Optional[float]:
    try:
        number = float(value)
    except (TypeError, ValueError):
        return None
    return number if number > 0 else None

PRINTER_POLL_SECONDS = 1.0
POWER_POLL_SECONDS = 15.0
TARGET_REACHED_TOLERANCE = 2.0

STATE_KEY_TOTAL_HOURS = "printer.total_print_hours"
STATE_KEY_TOTAL_PRINTS = "printer.total_prints"
STATE_KEY_TOTAL_FILAMENT = "printer.total_filament_grams"
STATE_KEY_LAST_SCREWS = "calibration.last_screws"
#: Which bed mesh the files sliced here use: off, saved or adaptive.
STATE_KEY_PRINT_MESH = "calibration.print_mesh"
#: Seconds a QUERY_PROBE answer may be relied on for a movement decision.
PROBE_READING_MAX_AGE = 60.0
#: Whether the queue may sweep the bed and start the next job by itself.
#: Kept in the database rather than config.yaml: it is a decision the user makes
#: in the app, and one they will want to switch off from the app in a hurry.
STATE_KEY_QUEUE_AUTO = "queue.auto_continue"

BACKUP_CHECK_SECONDS = 300.0


class AppState:
    def __init__(self, config: AppConfig) -> None:
        self.config = config
        config.ensure_directories()
        paths = config.paths.resolved()

        # ---- storage ------------------------------------------------------
        self.layout = StorageLayout.create(config.storage.root)
        self.db = Database(self.layout.database / "neptune.db")

        # ---- printer ------------------------------------------------------
        self.moonraker = MoonrakerClient(config.moonraker)
        self.power: PowerProvider = build_power_provider(config, self.moonraker)
        self.profiles = ProfileStore(paths["profiles_dir"])
        # The library's own model folder is registered as a read-only extra
        # source so a library item can be sliced by its id directly.
        self.models = ModelStore(paths["models_dir"], extra_directories=[self.layout.models])
        self.gcodes = GCodeStore(paths["gcode_dir"])
        self.history = HistoryDB(paths["database"]) if config.history.enabled else None
        self.hub = EventHub()

        # ---- slicing ------------------------------------------------------
        self.engine = build_engine(
            config.slicer.engine,
            self.profiles,
            prusaslicer_bin=config.slicer.prusaslicer_bin,
            orcaslicer_bin=config.slicer.orcaslicer_bin,
            timeout=config.slicer.timeout_seconds,
        )
        self.slice_jobs = SliceJobManager(
            self.engine,
            self.models,
            self.gcodes,
            max_concurrent=config.slicer.max_concurrent_jobs,
            keep_jobs=config.slicer.keep_jobs,
        )
        self.slice_jobs.add_listener(self._on_slice_progress)
        self.slice_jobs.apply_bed_mesh = self._apply_print_mesh

        # ---- product / library domain -------------------------------------
        self.library = LibraryStore(self.db, self.layout)
        self.filament = FilamentStore(self.db)
        self.cost = CostCalculator(self.db)
        self.products = ProductStore(self.db)
        self.maintenance = MaintenanceStore(self.db)
        self.queue = PrintQueueStore(self.db)
        self.business = BusinessStore(
            self.db,
            self.cost,
            library_item=self.library.get_item,
            library_gcodes=self.library.list_gcodes,
            product=self.products.get,
        )
        self.backups = BackupService(config, self.layout)
        self.daily_backup = DailyBackup(config, self.layout, self.db)
        self._daily_backup_lock = asyncio.Lock()

        # ---- safety, diagnosis and calibration ----------------------------
        # Every printer command in this project goes through `self.safety`.
        # Nothing calls moonraker.run_gcode directly for movement.
        self.config_store = ConfigStore(self.db, self.layout.root / "config_versions")
        self.slicer_profiles = GoldenProfileStore(self.db)
        self.printer_profile = NEPTUNE_3_PLUS
        self.diagnostics = DiagnosticsEngine(profile=self.printer_profile)
        self.safety = PrinterSafetyEngine(
            runner=self._run_safe_gcode,
            on_backup=self._backup_before_save_config,
        )
        self.workflows = WorkflowRunner(
            self.safety, self.moonraker, context_factory=self.safety_context
        )
        self.workflows.probe_reader = self.query_probe
        self.workflows.external_busy = lambda: "calibration" if self.calibration.active else ""
        #: Z offset, bed screws and mesh. Owns the printer while a session runs.
        self.calibration = CalibrationEngine(
            self.moonraker,
            backup=self.backup_printer_cfg,
            on_change=lambda session: self.hub.broadcast("calibration", session),
            load=self.db.get_state,
            store=self.db.set_state,
            on_screws=self._remember_screws_session,
            external_busy=self._calibration_blocker,
        )
        #: Parsed live printer.cfg, refreshed on demand and cached.
        self.live_config: Optional[ParsedConfig] = None
        self.live_config_text: str = ""
        self.live_config_error: str = ""
        self.live_config_fetched_at: float = 0.0
        #: Probe / endstop readings, only ever set from a real query.
        self.probe_triggered: Optional[bool] = None
        self.probe_read_at: float = 0.0
        #: The probe's reading with nothing touching it, kept between the two
        #: halves of the wiring test. Asking for it again during the second half
        #: would mean asking the user to let go of the probe.
        self.probe_at_rest: Optional[bool] = None
        self.endstop_states: Dict[str, str] = {}
        # Waits for the printer to cool and then sweeps the part off. On the Pi
        # rather than in the phone: iOS suspends an app seconds after it leaves
        # the screen, so a wait implemented there only works while somebody is
        # watching it - which is the one case where nobody needed it.
        self.eject = EjectWaiter()
        self._last_status_at: float = 0.0

        # ---- prediction ---------------------------------------------------
        # Replaces "elapsed / file progress", which divides by a byte count
        # during the warm-up and is wrong in both directions for the first
        # third of every print.
        self.estimator = PrintTimeEstimator()
        # Watches the telemetry that is already streaming for the things a
        # camera cannot see: a clog forming, the extruder slipping, a heater
        # losing its grip. Findings only - it never pauses anything.
        self.anomalies = AnomalyDetector()
        #: Metadata already fetched, keyed by filename, so the same file is not
        #: re-requested from Moonraker on every poll.
        self._metadata_cache: Dict[str, Dict[str, Any]] = {}

        # ---- alerting -----------------------------------------------------
        # The WebSocket only reaches a phone with the app open in the
        # foreground. Everything that matters when nobody is home goes out
        # through these instead.
        self.notifications = NotificationService(config.notifications, db=self.db)
        self.heartbeat = HeartbeatPinger(config.notifications.heartbeat)
        self.outage = OutageWatcher(
            self.layout.state,
            serial_path=config.outage.serial_path,
            snapshot_interval=config.outage.snapshot_interval_seconds,
        )
        #: Set once printer.cfg has been read, so [mcu] serial is discovered
        #: rather than assumed.
        self._outage_serial_resolved = bool(config.outage.serial_path)

        # ---- media --------------------------------------------------------
        self.camera = CameraService(config.camera, self.layout)
        self.ptz = PTZController(config.camera)
        self.videos = VideoStore(self.db, self.layout)
        self.recording = RecordingService(config.recording, self.camera, self.videos, self.layout)
        self.timelapse = TimelapseService(config.timelapse, self.camera, self.videos, self.layout)
        self.vision = VisionDetector(config.vision, self.camera, self.db, self.layout)

        self.recording.on_status = self._broadcast_recording
        self.timelapse.on_status = self._broadcast_timelapse
        self.vision.on_event = self._on_vision_event
        self.vision.on_pause_requested = self._vision_pause_print
        self.vision.printer_status = self._vision_printer_status
        self.vision.system_load = self._vision_system_load

        # ---- live state ---------------------------------------------------
        self.last_status: PrinterStatusResponse = PrinterStatusResponse(online=False)
        self.last_power: PowerState = PowerState()
        self.last_system: Dict[str, Any] = {}
        self.events: List[PrinterEvent] = []
        self.current_item_id: Optional[str] = None

        self._previous_state: Optional[str] = None
        self._previous_online: Optional[bool] = None
        self._previous_klippy: Optional[str] = None
        self._previous_layer: Optional[int] = None
        self._nozzle_target_pending = False
        self._bed_target_pending = False
        self._active_history_id: Optional[int] = None
        self._cooldown_started_at: Optional[float] = None
        self._auto_power_off_armed = False
        self._notified_halfway = False
        self._notified_first_layer = False
        self._print_started_at: Optional[float] = None
        self._extra_objects_ready = False
        #: finding id -> the severity it was last announced at, so a condition
        #: that persists for hundreds of polls is reported once.
        self._announced_anomalies: Dict[str, str] = {}

        self._tasks: List[asyncio.Task[Any]] = []
        self._stopping = asyncio.Event()

    # ------------------------------------------------------------- lifecycle
    async def start(self) -> None:
        self._stopping.clear()

        # Before anything else: did we come back from something that killed us
        # mid-print? This is the only chance to notice, because the evidence is
        # a file that the next print would overwrite.
        await self._reconcile_interrupted_print()

        self._tasks = [
            asyncio.create_task(self._printer_loop(), name="printer-loop"),
            asyncio.create_task(self._power_loop(), name="power-loop"),
            asyncio.create_task(self._system_loop(), name="system-loop"),
            asyncio.create_task(self._backup_loop(), name="backup-loop"),
        ]
        if self.heartbeat.enabled:
            self._tasks.append(asyncio.create_task(self.heartbeat.run(), name="heartbeat"))
        log.info(
            "Neptune Remote started (moonraker=%s power=%s slicer=%s camera=%s vision=%s)",
            self.config.moonraker.base_url,
            self.power.name,
            self.engine.name,
            self.camera.status(probe_devices=False).source,
            self.vision.provider.name,
        )

    async def stop(self) -> None:
        self._stopping.set()
        for task in self._tasks:
            task.cancel()
        for task in self._tasks:
            with contextlib.suppress(asyncio.CancelledError, Exception):
                await task
        self._tasks.clear()

        with contextlib.suppress(Exception):
            await self.vision.shutdown()
        with contextlib.suppress(Exception):
            await self.recording.shutdown()
        with contextlib.suppress(Exception):
            await self.timelapse.shutdown()
        with contextlib.suppress(Exception):
            await self.camera.aclose()
        with contextlib.suppress(Exception):
            await self.ptz.aclose()

        # A clean stop means nothing was interrupted. Deleting the snapshot is
        # what makes its presence on the next boot meaningful.
        with contextlib.suppress(Exception):
            self.outage.clear()
        with contextlib.suppress(Exception):
            await self.notifications.aclose()
        with contextlib.suppress(Exception):
            await self.heartbeat.aclose()

        with contextlib.suppress(Exception):
            await self.calibration.shutdown()
        await self.moonraker.aclose()
        await self.power.aclose()
        if self.history is not None:
            self.history.close()
        self.db.close()

    # ---------------------------------------------------------------- events
    def _record_event(self, kind: str, title: str, message: str = "", filename: str = "") -> PrinterEvent:
        event = PrinterEvent(
            id=uuid.uuid4().hex[:12],
            kind=kind,
            timestamp=time.time(),
            title=title,
            message=message,
            filename=filename,
        )
        self.events.append(event)
        if len(self.events) > 200:
            del self.events[: len(self.events) - 200]
        return event

    async def _emit_event(self, kind: str, title: str, message: str = "", filename: str = "") -> None:
        event = self._record_event(kind, title, message, filename)
        await self.hub.broadcast("event", event.model_dump())

        # Same event, second delivery path. The broadcast above reaches an open
        # app; this one reaches a phone in a pocket on another network, which
        # is the only one that matters when something goes wrong at 3am.
        # A notification failure must never disturb the printer loop.
        with contextlib.suppress(Exception):
            await self.notifications.dispatch_event(
                kind,
                title=title,
                message=message,
                filename=filename,
                timestamp=event.timestamp,
            )

    # ------------------------------------------------------------ slice jobs
    async def _on_slice_progress(self, job: SliceJob) -> None:
        await self.hub.broadcast(
            "slice",
            {
                "id": job.id,
                "status": job.status,
                "progress": job.progress,
                "stage": job.stage,
                "stage_key": _slice_stage_key(job.stage, job.status),
                "output_filename": job.output_filename,
                "error": job.error,
                "stats": job.stats.model_dump(),
                "log_tail": job.logs[-5:],
            },
        )

    async def upload_sliced_gcode(self, job: SliceJob) -> None:
        """Post-slice hook: push into Moonraker and attach to the library."""
        request = job.request
        if request is None:
            return

        path = Path(job.output_path)
        moonraker_path: Optional[str] = None

        if request.upload_to_moonraker and path.is_file():
            try:
                result = await self.moonraker.upload_gcode(
                    path.name, path.read_bytes(), start_print=request.start_print_after_upload
                )
                item = result.get("item") if isinstance(result, dict) else None
                moonraker_path = str(item.get("path")) if isinstance(item, dict) else path.name
                job.moonraker_path = moonraker_path
                job.logs.append(f"Uploaded to Moonraker as {moonraker_path}")
            except (MoonrakerError, OSError) as exc:
                message = getattr(exc, "message", None) or str(exc)
                job.logs.append(f"Upload to Moonraker failed: {message}")

        # Link the slice back to the library item so the printing screen can
        # show the model picture instead of a filename.
        item_id = (request.custom_overrides or {}).get("__library_item_id") or None
        if item_id:
            self.library.add_gcode(
                item_id,
                filename=path.name,
                path=self.layout.relative(path) if path.is_file() else "",
                moonraker_path=moonraker_path,
                material=request.filament_profile,
                quality=request.print_profile,
                layer_height=job.stats.layer_height or request.layer_height,
                estimated_seconds=job.stats.estimated_time_seconds,
                filament_g=job.stats.filament_grams,
                layer_count=job.stats.layer_count,
                profile={
                    "printer_profile": request.printer_profile,
                    "filament_profile": request.filament_profile,
                    "print_profile": request.print_profile,
                    "layer_height": request.layer_height,
                    "infill_percent": request.infill_percent,
                    "supports": request.supports,
                },
            )

        await self._on_slice_progress(job)

    # ---------------------------------------------------------- printer loop
    async def _printer_loop(self) -> None:
        while not self._stopping.is_set():
            try:
                await self._ensure_extra_objects()
                status = await fetch_status(self.moonraker)
                await self._handle_status(status)
            except asyncio.CancelledError:
                raise
            except Exception:
                log.exception("Printer poll failed")
            with contextlib.suppress(asyncio.TimeoutError):
                await asyncio.wait_for(self._stopping.wait(), timeout=PRINTER_POLL_SECONDS)

    async def _handle_status(self, status: PrinterStatusResponse) -> None:
        previous = self.last_status
        self.last_status = status
        self._last_status_at = time.time()

        # Before the payload is built, so the broadcast carries the good number
        # rather than the file-progress division build_status fell back to.
        await self.apply_estimate(status)

        payload = status.model_dump()
        payload["item"] = self._current_item_payload()
        await self.hub.broadcast("printer", payload)

        with contextlib.suppress(Exception):
            await self.calibration.observe(
                online=status.online, klippy_state=status.klippy_state
            )

        # ---- connectivity --------------------------------------------------
        if self._previous_online is not None and self._previous_online != status.online:
            if status.online:
                await self._emit_event("connected", "Printer reconnected")
            else:
                await self._emit_event(
                    "disconnected", "Printer disconnected",
                    status.error or "Moonraker is unreachable",
                )
        self._previous_online = status.online

        # ---- power loss, told apart from a Klipper crash --------------------
        detection = await self._check_outage(status)

        # ---- klipper errors ------------------------------------------------
        klippy = status.klippy_state
        if klippy != self._previous_klippy and klippy in {"shutdown", "error"}:
            already_reported = detection is not None and detection.cause in {
                "printer_power",
                "mcu_lost",
            }
            if not already_reported:
                raw = status.klippy_message or status.state_message or klippy
                translated = translate_error(raw)
                await self._emit_event("klipper_error", translated.title_en or "Klipper error", raw)
        self._previous_klippy = klippy

        # ---- mirror the running print to disk -------------------------------
        self._track_inflight_print(status)

        # ---- filament ------------------------------------------------------
        await self._check_filament(previous, status)

        # ---- print lifecycle -----------------------------------------------
        state = status.state
        if self._previous_state is not None and state != self._previous_state:
            await self._handle_state_transition(self._previous_state, state, status)
        elif self._previous_state is None and state == "printing":
            self._ensure_history_entry(status)
            self.current_item_id = self._resolve_item_id(status.filename)
        self._previous_state = state

        # ---- layer changes -------------------------------------------------
        if status.current_layer is not None and status.current_layer != self._previous_layer:
            previous_layer = self._previous_layer
            self._previous_layer = status.current_layer
            if previous_layer is not None and status.state == "printing":
                await self._handle_layer_change(status)

        # ---- progress milestones -------------------------------------------
        if status.state == "printing" and status.progress >= 0.5 and not self._notified_halfway:
            self._notified_halfway = True
            await self._emit_event("print_halfway", "Print is 50% done", status.filename, status.filename)

        # ---- target temperature reached -------------------------------------
        await self._check_targets(previous, status)

        # ---- automatic power off --------------------------------------------
        await self._check_auto_power_off(status)

        # ---- sweep the finished part off, once it is cold enough ------------
        await self._check_armed_eject(status)

    # ----------------------------------------------------------- prediction
    async def apply_estimate(self, status: PrinterStatusResponse) -> None:
        """Work out how long is left, and overwrite the naive fallback."""
        if status.state not in {"printing", "paused"} or not status.filename:
            if self.estimator.filename:
                self.estimator.reset()
                self.anomalies.reset()
                self._announced_anomalies.clear()
            return

        if status.filename != self.estimator.filename:
            metadata = await self._gcode_metadata(status.filename)
            filament_total = _optional_float((metadata or {}).get("filament_total"))
            self.estimator.begin(
                status.filename,
                slicer_seconds_from_metadata(metadata),
                filament_total_mm=filament_total,
            )
            self.anomalies.begin(status.filename, filament_total)
            self._announced_anomalies.clear()
            self._refresh_calibration()

        # A paused print is not progressing, so folding in samples would make
        # it look like it slowed down. The last estimate stands.
        if status.state == "paused":
            status.estimated_time_left = self.estimator.last.remaining_seconds
            status.estimate = self.estimator.last.to_dict()
            return

        estimate = self.estimator.update(
            progress=status.progress,
            print_duration=status.print_duration,
            speed_factor=status.speed_factor,
            filename=status.filename,
            filament_used_mm=status.filament_used_mm,
        )
        # None means "not enough evidence yet", which the UI shows as such.
        # Keeping the old division as a fallback would put a confidently wrong
        # number exactly where the honest answer is "I do not know yet".
        status.estimated_time_left = estimate.remaining_seconds
        status.estimate = estimate.to_dict()

        await self._observe_anomalies(status)

    async def _observe_anomalies(self, status: PrinterStatusResponse) -> None:
        """Fold this poll into the anomaly watcher and announce new findings."""
        try:
            self.anomalies.observe(
                layer=status.current_layer,
                print_duration=status.print_duration,
                filament_used_mm=status.filament_used_mm,
                nozzle_actual=status.nozzle.actual,
                nozzle_target=status.nozzle.target,
                bed_actual=status.bed.actual,
                bed_target=status.bed.target,
            )
            findings = self.anomalies.evaluate(
                progress=status.progress, filament_used_mm=status.filament_used_mm
            )
        except Exception:  # noqa: BLE001 - analysis must never stop the loop
            log.debug("Anomaly evaluation failed", exc_info=True)
            return

        for finding in findings:
            if finding.severity.value not in {"warning", "urgent"}:
                continue
            # Announced once per print, and again only if it gets worse. These
            # are computed every second on a condition that persists for
            # hundreds of polls; without this it would be the same alert over
            # and over until nobody read any of them.
            previous = self._announced_anomalies.get(finding.id)
            if previous == finding.severity.value:
                continue
            self._announced_anomalies[finding.id] = finding.severity.value
            await self._emit_event(
                "anomaly",
                finding.title_en,
                f"{finding.detail_ar}\n{finding.suggestion_ar}".strip(),
                status.filename,
            )

    async def _gcode_metadata(self, filename: str) -> Optional[Dict[str, Any]]:
        """The slicer's own numbers for this file, fetched once and cached."""
        if filename in self._metadata_cache:
            return self._metadata_cache[filename]
        try:
            metadata = await self.moonraker.metadata(filename)
        except (MoonrakerError, OSError) as exc:
            log.debug("No metadata for %s: %s", filename, exc)
            return None
        if isinstance(metadata, dict):
            self._metadata_cache[filename] = metadata
            if len(self._metadata_cache) > 50:
                self._metadata_cache.pop(next(iter(self._metadata_cache)))
            return metadata
        return None

    def _refresh_calibration(self) -> None:
        """Re-learn how wrong the slicer is on this machine."""
        if self.history is None:
            return
        try:
            pairs = self.history.calibration_pairs()
        except Exception:  # noqa: BLE001 - a bad query must not stop a print
            log.debug("Could not read calibration pairs", exc_info=True)
            return
        calibration = learn_calibration(pairs)
        self.estimator.set_calibration(calibration)
        if calibration.is_learned:
            log.info(
                "Slicer estimates on this printer run %.0f%% %s (%d samples)",
                abs(calibration.percent_off),
                "long" if calibration.percent_off > 0 else "short",
                calibration.samples,
            )

    # ---------------------------------------------------------- calibration
    def _remember_screws_measurement(self, measurement: Dict[str, Any]) -> None:
        with contextlib.suppress(Exception):
            self.db.set_state(STATE_KEY_LAST_SCREWS, measurement)

    def _remember_screws_session(self, measurement: Dict[str, Any]) -> None:
        """Keep what the "is my printer calibrated?" card needs from a session."""
        worst = next(
            (s["name"] for s in measurement["screws"] if s["id"] == measurement["worst_id"]), ""
        )
        self._remember_screws_measurement(
            {
                "level": measurement["level"],
                "worst": worst,
                "measured_at": measurement["measured_at"],
                "spread_mm": measurement["spread_mm"],
            }
        )

    def _calibration_blocker(self) -> str:
        """Anything of ours that could move the toolhead under a calibration."""
        if self.workflows.running:
            return "workflow"
        if self.eject.is_armed:
            return "eject"
        return ""

    async def begin_print(self, filename: str) -> None:
        """Every print this service starts goes through here."""
        if self.calibration.holds_printer:
            raise MoonrakerError(
                "A calibration is using the printer. Finish or cancel it first.",
                409, FailureKind.REJECTED,
            )
        await self.moonraker.start_print(filename)

    # ------------------------------------------------------- bed mesh in prints
    def print_mesh_mode(self) -> str:
        mode = self.db.get_state(STATE_KEY_PRINT_MESH, "off")
        return mode if mode in print_mesh.MODES else "off"

    def set_print_mesh_mode(self, mode: str) -> None:
        self.db.set_state(STATE_KEY_PRINT_MESH, mode)

    async def _mesh_facts(self) -> Dict[str, Any]:
        """What Klipper itself says about its mesh. Raises when it cannot."""
        return await self.moonraker.query_objects(
            {name: None for name in ("configfile", "bed_mesh", "exclude_object")}
        )

    async def print_mesh_report(self) -> Dict[str, Any]:
        """Each choice, and what this printer has against it. Moves nothing."""
        report: Dict[str, Any] = {"mode": self.print_mesh_mode(), "online": False, "options": []}
        try:
            facts = await self._mesh_facts()
        except MoonrakerError:
            return report
        settings = (facts.get("configfile") or {}).get("settings") or {}
        if not settings:
            return report
        mesh = facts.get("bed_mesh") or {}
        saved = print_mesh.saved_profiles(mesh)
        stored = {p["name"]: p["mesh"] for p in readings.mesh_profiles(mesh)}
        report.update(
            online=True,
            options=[
                {"mode": mode, "problem": print_mesh.problem(mode, settings, mesh)}
                for mode in print_mesh.MODES
            ],
            profile=saved[0] if saved else "",
            range_mm=(stored.get(saved[0]) or {}).get("range_mm") if saved else None,
            # For files sliced elsewhere, Klipper's own ADAPTIVE=1. A setting
            # Klipper read is listed even at its default, so this is the
            # running version answering and not a guess from its number.
            native={
                "klipper": "adaptive_margin" in (settings.get("bed_mesh") or {}),
                "exclude_object": "exclude_object" in facts,
                "line": f"BED_MESH_CALIBRATE ADAPTIVE=1 ADAPTIVE_MARGIN={print_mesh.MARGIN_MM:g}",
            },
        )
        return report

    async def _apply_print_mesh(self, job: SliceJob, path: Path) -> None:
        """Never fails the slice: a file without a mesh still prints, and the
        job says it has none."""
        mode = self.print_mesh_mode()
        if mode == "off":
            return
        try:
            facts = await self._mesh_facts()
            settings = (facts.get("configfile") or {}).get("settings") or {}
            mesh = facts.get("bed_mesh") or {}
            reason = print_mesh.problem(mode, settings, mesh) if settings else "offline"
            if reason:
                outcome = print_mesh.MeshOutcome(mode, False, reason)
            else:
                plan = print_mesh.make_plan(mode, settings, mesh)
                outcome = await asyncio.to_thread(print_mesh.apply, path, plan)
        except MoonrakerError:
            outcome = print_mesh.MeshOutcome(mode, False, "offline")
        except Exception:  # noqa: BLE001
            log.exception("Could not add the bed mesh to %s", path.name)
            outcome = print_mesh.MeshOutcome(mode, False, "failed")
        job.bed_mesh = outcome.as_dict()
        job.logs.append(f"Bed mesh ({mode}): " + ("added" if outcome.applied else outcome.reason))

    async def _drop_print_area_mesh(self) -> None:
        """A cancelled print never reaches the line that clears its mesh."""
        mesh = await self.moonraker.object_status("bed_mesh")
        if mesh.get("profile_name") == readings.PRINT_AREA_PROFILE:
            await self.moonraker.run_gcode("BED_MESH_CLEAR")

    def last_screws_measurement(self) -> Optional[Dict[str, Any]]:
        value = self.db.get_state(STATE_KEY_LAST_SCREWS)
        return value if isinstance(value, dict) else None

    async def _ensure_extra_objects(self) -> None:
        """Ask Klipper once what else it has worth polling.

        Deferred to the loop rather than done at construction because Klipper
        is frequently not up yet when the backend starts, and retried until it
        answers - a printer that gains a filament sensor after a config change
        is picked up on the next Klipper restart.
        """
        if self._extra_objects_ready:
            return
        if not self.last_status.online or self.last_status.klippy_state != "ready":
            return
        with contextlib.suppress(Exception):
            discovered = await self.moonraker.discover_extra_objects()
            self._extra_objects_ready = True
            if discovered:
                log.info("Also polling: %s", ", ".join(discovered))

    # ------------------------------------------------------------- filament
    async def _check_filament(
        self, previous: PrinterStatusResponse, status: PrinterStatusResponse
    ) -> None:
        """Report a runout as itself, not as a generic pause.

        Klipper's `pause_on_runout: True` calls PAUSE, so without this the only
        thing anyone sees is "print paused" - which is also what a person
        pressing pause produces. The sensor state is read from the printer
        objects; the pause is the consequence, not the evidence.
        """
        for name, sensor in status.filament_sensors.items():
            if not sensor.enabled:
                continue
            was = previous.filament_sensors.get(name)
            if was is None or was.filament_detected == sensor.filament_detected:
                continue
            if sensor.filament_detected:
                continue

            # A switch cannot see a jam - only that the filament is gone. Say
            # exactly which of the two this printer can actually detect rather
            # than implying a safety net that is not installed.
            detail = (
                "الفيلامنت خلص أو اتقطع، والطباعة اتوقفت أوتوماتيك."
                if sensor.kind == "switch"
                else "الفيلامنت وقف عن الحركة (خلص أو حصل انحشار)."
            )
            await self._emit_event("filament_runout", "Filament runout", detail, status.filename)

    # ------------------------------------------------------------- outages
    async def _resolve_outage_serial(self) -> None:
        """Learn the MCU device path from printer.cfg rather than assuming it.

        Without it every Klipper shutdown looks the same, so the watcher
        deliberately refuses to guess a cause - see OutageWatcher.serial_present.
        """
        if self._outage_serial_resolved:
            return
        config = self.live_config
        if config is None:
            with contextlib.suppress(Exception):
                config = await self.refresh_live_config()
        if config is None:
            return

        section = config.section("mcu")
        serial = (section.get("serial") if section else "") or ""
        self._outage_serial_resolved = True
        if serial:
            self.outage.serial_path = serial.strip()
            log.info("Outage detection is watching %s", self.outage.serial_path)
        else:
            # A CAN-bus or network MCU has no serial device to watch. Say so
            # once instead of silently reporting every shutdown as a power cut.
            log.info(
                "No [mcu] serial: in printer.cfg - power loss cannot be told "
                "apart from a Klipper shutdown on this machine."
            )

    async def _check_outage(self, status: PrinterStatusResponse):
        if not self.config.outage.enabled:
            return None

        await self._resolve_outage_serial()

        detection = self.outage.classify(
            klippy_state=status.klippy_state,
            klippy_message=status.klippy_message or status.state_message,
            online=status.online,
        )

        if detection is None:
            if self.outage.in_outage:
                record = self.outage.close_outage()
                if self.config.outage.notify_on_restore and record is not None:
                    await self._emit_event(
                        "power_restored",
                        "Power is back",
                        record.advice_ar(),
                        record.snapshot.filename if record.snapshot else "",
                    )
                    await self._maybe_power_off_after_outage(record)
            return None

        if not detection.is_outage or self.outage.in_outage:
            return detection

        snapshot = self.outage.live_snapshot if self._was_printing(status) else None
        record = self.outage.open_outage(detection, snapshot)

        kind = "power_lost" if detection.cause == "printer_power" else "print_interrupted"
        if not record.was_printing and detection.cause != "printer_power":
            # Klipper stopped with nothing running. Real, but not an emergency.
            kind = "klipper_error"

        await self._emit_event(
            kind,
            detection.cause.replace("_", " ").title(),
            f"{detection.detail}\n{record.advice_ar()}".strip(),
            record.snapshot.filename if record.snapshot else "",
        )

        # Tell the external watchdog too: if the outage also takes the Pi down
        # a moment later, this is the last thing that gets out.
        if record.was_printing:
            with contextlib.suppress(Exception):
                await self.heartbeat.ping(failing=True, body=record.detail)

        return detection

    def _was_printing(self, status: PrinterStatusResponse) -> bool:
        """Was a print running immediately before this?

        Read from the tracked snapshot, not from the current status: by the
        time Klipper reports a shutdown it has already forgotten the job.
        """
        if self.outage.live_snapshot is not None:
            return True
        return status.state in {"printing", "paused"}

    async def _maybe_power_off_after_outage(self, record) -> None:
        """Optionally cut mains once we know the print is dead.

        Off by default. Turning someone's printer off is an action, and the
        printer coming back to an idle, powered, un-homed state is not itself
        dangerous - Klipper starts with the heaters off.
        """
        if not self.config.outage.power_off_after_outage or not record.was_printing:
            return
        try:
            await self.power.turn_off()
            await self._emit_event(
                "auto_power_off", "Printer powered off after the outage", record.detail
            )
        except PowerError as exc:
            await self._emit_event(
                "auto_power_off_failed", "Could not power off after the outage", exc.message
            )

    def _track_inflight_print(self, status: PrinterStatusResponse) -> None:
        """Keep the on-disk mirror of the running print current."""
        if not self.config.outage.enabled:
            return
        if status.state not in {"printing", "paused"}:
            return
        with contextlib.suppress(Exception):
            self.outage.track(
                snapshot_from_status(
                    status,
                    started_at=self._print_started_at or 0.0,
                    item_id=self.current_item_id,
                )
            )

    async def _print_survived_our_restart(self) -> bool:
        """Is the print we left behind still running on the printer?

        The leftover snapshot means *this process* died mid-print. It does not
        mean the print did. Klipper and Moonraker are separate services, so a
        `systemctl restart neptune-remote` - to pick up a camera setting, say -
        leaves the print running untouched, and reporting that as "your print
        was interrupted" is a false alarm that also closes the history row of a
        print that is still going.

        So the printer is asked before anything is written down. Only what it
        answers counts: unreachable, idle, or printing something else all mean
        we cannot claim the print survived, and the normal reconciliation runs.
        """
        pending = self.outage.pending_snapshot()
        if pending is None or not pending.filename:
            return False
        try:
            status = await fetch_status(self.moonraker)
        except Exception:
            log.exception("Could not ask the printer whether the print survived")
            return False
        if not status.online or status.state not in {"printing", "paused"}:
            return False
        if (status.filename or "") != pending.filename:
            return False
        # Same file, but less filament through the extruder than we had already
        # watched go through it: this is a *second* print of that file, which
        # means the first one did end without us - exactly the case the outage
        # record exists for. Filament is used because it only ever goes up
        # within a print, unlike progress on a file that was restarted.
        if status.filament_used_mm + 1.0 < pending.filament_used_mm:
            return False

        log.info(
            "The backend restarted while %s was printing; the print is still "
            "running, so this was not an interruption",
            pending.filename,
        )
        # Drop the stale snapshot: the printer loop rewrites it on its next
        # poll, so a real outage after this point is still caught.
        self.outage.clear()
        return True

    async def _reconcile_interrupted_print(self) -> None:
        """Startup: find out whether we died in the middle of something."""
        if not self.config.outage.enabled:
            return

        if await self._print_survived_our_restart():
            return

        record = None
        try:
            record = self.outage.reconcile_on_start()
        except Exception:
            # Suppressed so a bad snapshot cannot stop the backend starting,
            # but logged loudly: a silent failure here means the one thing this
            # whole path exists for - telling someone their print died while
            # they were out - just does not happen, and nothing says so.
            log.exception("Could not reconcile the interrupted print")
            return
        if record is None:
            return

        log.warning("Recovered an interrupted print: %s", record.detail)
        await self._emit_event(
            "print_interrupted" if record.cause == "pi_power" else "klipper_error",
            "A print was interrupted",
            f"{record.detail}\n{record.advice_ar()}".strip(),
            record.snapshot.filename if record.snapshot else "",
        )

        # Close the history row so the print does not sit "in progress" forever
        # and skew every total after it.
        if self.history is not None and record.snapshot:
            try:
                closed = self.history.close_open_entries(result="interrupted")
                if closed:
                    log.info("Closed %d interrupted print(s) in the history", closed)
            except Exception:
                log.exception("Could not close the interrupted print in the history")

    async def _handle_layer_change(self, status: PrinterStatusResponse) -> None:
        layer = status.current_layer or 0

        # Forced write: a layer boundary is the most useful moment to know
        # about after the fact, and it is the number a person actually asks
        # for - "how far did it get?"
        if self.config.outage.enabled:
            with contextlib.suppress(Exception):
                self.outage.track(
                    snapshot_from_status(
                        status,
                        started_at=self._print_started_at or 0.0,
                        item_id=self.current_item_id,
                    ),
                    force=True,
                )

        if layer == 2 and not self._notified_first_layer:
            self._notified_first_layer = True
            await self._emit_event(
                "first_layer_complete", "First layer complete", status.filename, status.filename
            )

        with contextlib.suppress(Exception):
            await self.timelapse.handle_layer_change()
        with contextlib.suppress(Exception):
            await self.recording.handle_layer_change(layer, status.total_layer)

    async def _handle_state_transition(
        self, old: str, new: str, status: PrinterStatusResponse
    ) -> None:
        filename = status.filename

        if new == "printing" and old in {"standby", "complete", "cancelled", "error", "unknown"}:
            self._print_started_at = time.time()
            self._notified_halfway = False
            self._notified_first_layer = False
            self._previous_layer = None
            self.current_item_id = self._resolve_item_id(filename)

            await self._emit_event("print_started", "Print started", filename, filename)
            self._ensure_history_entry(status)
            self._auto_power_off_armed = False
            self._cooldown_started_at = None

            with contextlib.suppress(Exception):
                await self.recording.handle_print_started(filename, self.current_item_id)
            with contextlib.suppress(Exception):
                await self.timelapse.handle_print_started(filename, self.current_item_id)
            with contextlib.suppress(Exception):
                await self.vision.handle_print_started()

        elif new == "printing" and old == "paused":
            await self._emit_event("print_resumed", "Print resumed", filename, filename)

        elif new == "paused":
            # A colour change is a pause too, and the two need different words:
            # "print paused" tells you something might be wrong, when in fact
            # the printer is waiting for you and will wait all night. The colour
            # travels in the printer's own display message, put there by the
            # M117 the slicer wrote next to the COLOR_CHANGE call - so this
            # works for any file carrying that marker, not only ones this
            # session sliced.
            color = color_from_display(status.display_message)
            if color:
                await self._emit_event(
                    "color_change",
                    "غيّر لون الفيلامنت",
                    f"الطابعة واقفة ومستنياك تحط «{color}». بعد ما تغيّر، اضغط استئناف.",
                    filename,
                )
            else:
                await self._emit_event("print_paused", "Print paused", filename, filename)

        elif new in {"complete", "cancelled", "error"}:
            result = {"complete": "completed", "cancelled": "cancelled", "error": "error"}[new]
            await self._finish_print(status, result=result)

    async def _finish_print(self, status: PrinterStatusResponse, *, result: str) -> None:
        filename = status.filename

        # We watched this print end, so nothing was lost to an outage. Removing
        # the mirror is what keeps a leftover file on the next boot meaningful.
        with contextlib.suppress(Exception):
            self.outage.clear()
        with contextlib.suppress(Exception):
            await self._drop_print_area_mesh()

        if result == "completed":
            await self._emit_event("print_finished", "Print finished", filename, filename)
        elif result == "cancelled":
            await self._emit_event("print_failed", "Print cancelled", filename, filename)
        else:
            await self._emit_event(
                "print_failed", "Print failed",
                status.state_message or "Printer reported an error", filename,
            )

        # Media first so the video is finalised while we still have the context.
        with contextlib.suppress(Exception):
            await self.recording.handle_print_finished(result)
        with contextlib.suppress(Exception):
            await self.timelapse.handle_print_finished(result)
        with contextlib.suppress(Exception):
            await self.vision.handle_print_finished()

        # Completion snapshot for the history card.
        snapshot_path: Optional[Path] = None
        if result == "completed" and self.camera.status(probe_devices=False).available:
            with contextlib.suppress(Exception):
                snapshot_path = await self.camera.save_snapshot(prefix="complete")

        history_id = self._close_history_entry(result, status, snapshot_path)

        # Filament accounting.
        used_grams = 0.0
        if status.filament_used_mm > 0:
            material = ""
            if self.current_item_id:
                item = self.library.get_item(self.current_item_id)
                material = item.recommended_material if item else ""
            active = self.filament.active_spool()
            used_grams = grams_from_mm(
                status.filament_used_mm, material or (active.material if active else "PLA")
            )
            if used_grams > 0:
                with contextlib.suppress(Exception):
                    self.filament.consume(used_grams, reason="print", history_id=history_id)

        # Library counters + totals for maintenance.
        if self.current_item_id and result == "completed":
            with contextlib.suppress(Exception):
                self.library.record_print(self.current_item_id)

        self._update_totals(status, used_grams, result)

        # Queue: mark the running job finished and require a clear bed.
        with contextlib.suppress(Exception):
            for job in self.queue.list():
                if job.status == "printing":
                    self.queue.mark(job.id, "done" if result == "completed" else "failed")
                    # A part made for an order counts against that order.
                    if result == "completed" and job.order_item_id:
                        self.business.record_printed(job.order_item_id)
            self.queue.set_bed_clear(False)

        # ...and, if the user asked for it, earn that clear bed back by
        # sweeping. Arming rather than sweeping: the ejector waits for a real
        # temperature reading, so the part is only pushed once it will actually
        # release.
        with contextlib.suppress(Exception):
            await self._arm_queue_continuation(result)

        # Maintenance reminders.
        with contextlib.suppress(Exception):
            due = self._maintenance_due()
            if due:
                await self._emit_event(
                    "maintenance_due", "Maintenance due", ", ".join(due[:3])
                )

        if result == "completed" and self.config.auto_power_off.enabled:
            self._auto_power_off_armed = True
            self._cooldown_started_at = None
        elif (
            result == "cancelled"
            and self.config.auto_power_off.enabled
            and not self.config.auto_power_off.only_after_successful_print
        ):
            self._auto_power_off_armed = True

        self.current_item_id = None
        self._print_started_at = None

    def _update_totals(self, status: PrinterStatusResponse, used_grams: float, result: str) -> None:
        hours = self.db.get_state(STATE_KEY_TOTAL_HOURS, 0.0) or 0.0
        prints = self.db.get_state(STATE_KEY_TOTAL_PRINTS, 0) or 0
        filament = self.db.get_state(STATE_KEY_TOTAL_FILAMENT, 0.0) or 0.0

        self.db.set_state(STATE_KEY_TOTAL_HOURS, float(hours) + status.print_duration / 3600.0)
        self.db.set_state(STATE_KEY_TOTAL_PRINTS, int(prints) + 1)
        self.db.set_state(STATE_KEY_TOTAL_FILAMENT, float(filament) + used_grams)

    def totals(self) -> Dict[str, float]:
        return {
            "total_print_hours": float(self.db.get_state(STATE_KEY_TOTAL_HOURS, 0.0) or 0.0),
            "total_prints": int(self.db.get_state(STATE_KEY_TOTAL_PRINTS, 0) or 0),
            "total_filament_grams": float(self.db.get_state(STATE_KEY_TOTAL_FILAMENT, 0.0) or 0.0),
        }

    def _maintenance_due(self) -> List[str]:
        totals = self.totals()
        status = self.maintenance.status(
            total_prints=int(totals["total_prints"]),
            total_print_hours=totals["total_print_hours"],
            total_filament_grams=totals["total_filament_grams"],
        )
        return [task.name_ar for task in status.tasks if task.due and task.enabled]

    # ------------------------------------------------------- library linking
    def _resolve_item_id(self, filename: str) -> Optional[str]:
        if not filename:
            return None
        try:
            item = self.library.find_item_for_gcode(filename)
        except Exception:
            return None
        return item.id if item else None

    def _current_item_payload(self) -> Optional[Dict[str, Any]]:
        if not self.current_item_id:
            return None
        item = self.library.get_item(self.current_item_id)
        if item is None:
            return None
        return {
            "id": item.id,
            "name_ar": item.name_ar,
            "name_en": item.name_en,
            "thumbnail": item.thumbnail,
            "hero_image": item.hero_image,
            "category": item.category,
            "recommended_material": item.recommended_material,
        }

    # ---------------------------------------------------------- temperature
    async def _check_targets(
        self, previous: PrinterStatusResponse, status: PrinterStatusResponse
    ) -> None:
        if status.nozzle.target > 0:
            if status.nozzle.actual < status.nozzle.target - TARGET_REACHED_TOLERANCE:
                self._nozzle_target_pending = True
            elif self._nozzle_target_pending:
                self._nozzle_target_pending = False
                await self._emit_event(
                    "target_reached", "Nozzle at target",
                    f"{status.nozzle.actual:.0f}C / {status.nozzle.target:.0f}C",
                )
        else:
            self._nozzle_target_pending = False

        if status.bed.target > 0:
            if status.bed.actual < status.bed.target - TARGET_REACHED_TOLERANCE:
                self._bed_target_pending = True
            elif self._bed_target_pending:
                self._bed_target_pending = False
                await self._emit_event(
                    "target_reached", "Bed at target",
                    f"{status.bed.actual:.0f}C / {status.bed.target:.0f}C",
                )
        else:
            self._bed_target_pending = False

    # -------------------------------------------------------------- history
    def learning_report(self) -> Dict[str, Any]:
        """What this printer's own history says about what works."""
        if self.history is None:
            return report([])
        entries = self.history.list(limit=500)
        return report(
            [
                Outcome(
                    result=entry.result,
                    duration=entry.duration,
                    estimated_seconds=entry.estimated_seconds,
                    filament_type=entry.filament_type,
                    print_profile=entry.print_profile,
                    layer_height=entry.layer_height,
                )
                for entry in entries
            ]
        )

    def _ensure_history_entry(self, status: PrinterStatusResponse) -> None:
        if self.history is None or not status.filename:
            return
        if self._active_history_id is not None:
            return
        existing = self.history.active_entry()
        if existing is not None and existing.filename == status.filename:
            self._active_history_id = existing.id
            return
        self._active_history_id = self.history.start_print(
            status.filename,
            start_time=time.time() - status.print_duration,
            # Recorded now, while we still know what the slicer promised. Paired
            # with the measured duration when the print ends, it becomes one
            # calibration sample for the estimator.
            estimated_seconds=self.estimator.slicer_seconds,
            # From the G-code metadata, so a result can be attributed to a
            # material and a profile instead of to a filename.
            **self._print_descriptors(status.filename),
            nozzle_temp=status.nozzle.target or status.nozzle.actual,
            bed_temp=status.bed.target or status.bed.actual,
        )

    def _print_descriptors(self, filename: str) -> Dict[str, Any]:
        """Material, profile and layer height for this file, if known.

        Read from the cached metadata rather than re-fetched: this runs on the
        transition into printing, and a Moonraker round trip there would delay
        the history row for no benefit.
        """
        metadata = self._metadata_cache.get(filename) or {}
        return {
            "filament_type": (metadata.get("filament_type") or "").strip() or None,
            "print_profile": (metadata.get("slicer") or "").strip() or None,
            "layer_height": _optional_float(metadata.get("layer_height")),
        }

    def _close_history_entry(
        self,
        result: str,
        status: PrinterStatusResponse,
        snapshot: Optional[Path] = None,
    ) -> Optional[int]:
        if self.history is None:
            return None
        entry_id = self._active_history_id
        if entry_id is None:
            active = self.history.active_entry()
            entry_id = active.id if active else None
        if entry_id is None:
            return None

        self.history.finish_print(
            entry_id,
            result=result,
            filament_used_mm=status.filament_used_mm or None,
            duration=status.print_duration or None,
        )
        if snapshot is not None:
            with contextlib.suppress(Exception):
                self.history.set_thumbnail(entry_id, self.layout.relative(snapshot))
        self.history.prune(self.config.history.max_entries)
        self._active_history_id = None
        return entry_id

    # ---------------------------------------------------------- power loops
    async def _power_loop(self) -> None:
        while not self._stopping.is_set():
            try:
                state = await self.power.status()
                changed = state.state != self.last_power.state
                self.last_power = state
                if changed:
                    await self.hub.broadcast("power", _power_payload(self.power.name, state))
            except PowerError as exc:
                self.last_power = PowerState(
                    state="error", available=False, message=exc.message, device=self.power.name
                )
                await self.hub.broadcast("power", _power_payload(self.power.name, self.last_power))
            except asyncio.CancelledError:
                raise
            except Exception:
                log.exception("Power poll failed")
            with contextlib.suppress(asyncio.TimeoutError):
                await asyncio.wait_for(self._stopping.wait(), timeout=POWER_POLL_SECONDS)

    # ------------------------------------------------------------- ejection
    async def arm_eject(self) -> Dict[str, Any]:
        """Turn the heaters off and wait for the printer to cool, then sweep.

        Refused outright when the macro is not installed: arming a wait for
        something that will end in "Unknown command" is worse than saying no,
        because the answer arrives twenty minutes later when nobody is looking.
        """
        config = await self.refresh_live_config()
        if config is None or not self._has_eject_macro(config):
            raise ValueError(
                "مفيش ماكرو EJECT_PART في printer.cfg. ركّبه الأول من شاشة الماكروهات."
            )

        extruder = config.section("extruder")
        max_nozzle = DEFAULT_MIN_EXTRUDE_C
        if extruder is not None:
            max_nozzle = extruder.get_float("min_extrude_temp") or DEFAULT_MIN_EXTRUDE_C

        # Nothing cools while a target is held, and after a cancelled print one
        # usually is. This is the difference between a wait and a wait forever.
        with contextlib.suppress(Exception):
            await self.safety.execute("TURN_OFF_HEATERS", self.safety_context())

        self.eject.start(max_nozzle_c=max_nozzle)
        log.info("Eject armed; waiting for bed under %.0fC", MAX_BED_C)
        return self.eject_status()

    def eject_status(self) -> Dict[str, Any]:
        config = self.live_config
        return self.eject.to_dict(
            self.last_status,
            macro_installed=bool(config and self._has_eject_macro(config)),
        )

    @staticmethod
    def _has_eject_macro(config: ParsedConfig) -> bool:
        return any(
            section.label.upper() == "EJECT_PART"
            for section in config.sections_of_kind("gcode_macro")
        )

    @property
    def queue_auto_continue(self) -> bool:
        return bool(self.db.get_state(STATE_KEY_QUEUE_AUTO, False))

    def set_queue_auto_continue(self, value: bool) -> None:
        self.db.set_state(STATE_KEY_QUEUE_AUTO, bool(value))

    async def queue_auto_conditions(self, *, last_result: str = "") -> "auto.Conditions":
        """Everything the automatic queue depends on, gathered in one place."""
        from .printqueue import auto

        config = None
        with contextlib.suppress(Exception):
            config = await self.refresh_live_config()
        state = self.queue.state(printer_state=self.last_status.state)
        return auto.Conditions(
            enabled=self.queue_auto_continue,
            has_eject_macro=bool(config and self._has_eject_macro(config)),
            printer_state=self.last_status.state,
            last_result=last_result,
            bed_temp=self.last_status.bed.actual,
            nozzle_temp=self.last_status.nozzle.actual,
            bed_clear=state.bed_clear,
            waiting_jobs=len([job for job in state.jobs if job.status == "waiting"]),
        )

    async def _arm_queue_continuation(self, result: str) -> None:
        """Set the sweep going after a print that finished, if asked to.

        Only after `completed`. A cancelled or failed print leaves something on
        the bed that nobody has looked at, and the next job would print on top
        of whatever went wrong.
        """
        from .printqueue import auto

        conditions = await self.queue_auto_conditions(last_result=result)
        decision = auto.decide(conditions)
        if decision.action == "sweep":
            self.eject.start(max_nozzle_c=auto.NOZZLE_SAFE_C)
            log.info("Queue: armed the ejector to clear the bed for the next job")
        elif decision.action == "blocked":
            await self._emit_event(
                "queue_auto_blocked",
                "الطابور وقف",
                decision.detail_ar or "الطابور مش هيكمّل لوحده دلوقتي.",
            )

    async def _continue_queue_after_sweep(self) -> None:
        """Start the next job now that the bed has actually been cleared.

        The sweep is the confirmation. Nothing else is allowed to set it: a bed
        marked clear by a timer is a bed nobody looked at.
        """
        if not self.queue_auto_continue:
            return
        self.queue.set_bed_clear(True)
        job = self.queue.take_next(printer_state=self.last_status.state)
        if job is None:
            return
        try:
            await self.begin_print(job.gcode_path)
        except MoonrakerError as exc:
            if exc.kind != FailureKind.OUTCOME_UNKNOWN:
                self.queue.mark(job.id, "waiting")
            self.set_queue_auto_continue(False)
            await self._emit_event(
                "queue_auto_blocked",
                "الطابور وقف",
                f"مقدرتش أبدأ «{job.gcode_path}»: {exc.message}",
            )
            return
        await self._emit_event(
            "queue_started_next",
            "بدأت اللي بعدها",
            f"السرير اتكنس والطابعة بدأت «{job.gcode_path}».",
        )

    async def _check_armed_eject(self, status: PrinterStatusResponse) -> None:
        """Fire the sweep the moment this reading says it is safe.

        Driven by the status poll rather than a timer, so the decision is always
        made against a real temperature and never against an elapsed guess.
        """
        if self.calibration.holds_printer or not self.eject.should_fire(status):
            return
        try:
            # force=True acknowledges warnings only - a block still blocks, and
            # every reason this could be blocked was already checked against
            # this same reading a moment ago.
            await self.safety.execute("EJECT_PART", self.safety_context(), force=True)
        except Exception as exc:                             # noqa: BLE001
            message = getattr(exc, "message", None) or str(exc)
            self.eject.record_fired(False, message)
            log.error("Armed eject failed: %s", message)
            await self._emit_event(
                "eject_failed", "مقدرتش أزق القطعة", message, status.filename
            )
            return

        self.eject.record_fired(True)
        # The sweep is what earns the "bed is clear" the queue insists on.
        with contextlib.suppress(Exception):
            await self._continue_queue_after_sweep()
        await self._emit_event(
            "part_ejected",
            "القطعة اتزقت",
            "الطابعة بردت والقطعة اتزقت من على السرير. السرير فاضي للطبعة اللي بعدها.",
            status.filename,
        )

    async def _check_auto_power_off(self, status: PrinterStatusResponse) -> None:
        settings = self.config.auto_power_off
        if not settings.enabled or not self._auto_power_off_armed:
            return
        if status.state in {"printing", "paused"}:
            self._auto_power_off_armed = False
            self._cooldown_started_at = None
            return
        if not status.online:
            return

        cool = (
            status.nozzle.actual < settings.nozzle_below
            and status.bed.actual < settings.bed_below
        )
        if not cool:
            self._cooldown_started_at = None
            return

        now = time.time()
        if self._cooldown_started_at is None:
            self._cooldown_started_at = now
            await self._emit_event(
                "auto_power_off_pending", "Auto power off armed",
                f"Printer cooled down; switching off in {settings.delay_seconds}s",
            )
            return

        if now - self._cooldown_started_at < settings.delay_seconds:
            return

        self._auto_power_off_armed = False
        self._cooldown_started_at = None
        report = evaluate_power_off(status, self.config.power.safety)
        if not report.safe:
            await self._emit_event(
                "auto_power_off_blocked", "Automatic power off cancelled",
                "; ".join(report.blockers),
            )
            return
        try:
            state = await self.power.turn_off()
            self.last_power = state
            await self.hub.broadcast("power", _power_payload(self.power.name, state))
            await self._emit_event("auto_power_off", "Printer powered off automatically")
        except PowerError as exc:
            await self._emit_event("auto_power_off_failed", "Automatic power off failed", exc.message)

    # --------------------------------------------------------- system loop
    async def _system_loop(self) -> None:
        while not self._stopping.is_set():
            try:
                info = system_info.collect()
                self.last_system = info.model_dump()
                await self.hub.broadcast("system", self.last_system)
            except asyncio.CancelledError:
                raise
            except Exception:
                log.exception("System poll failed")
            with contextlib.suppress(asyncio.TimeoutError):
                await asyncio.wait_for(self._stopping.wait(), timeout=20.0)

    # ---------------------------------------------------------- daily backup
    async def run_daily_backup(self) -> bool:
        async with self._daily_backup_lock:
            return await asyncio.to_thread(self.daily_backup.run)

    async def _backup_loop(self) -> None:
        """Checked often and done once a day, so a Pi that is switched off at
        night still makes its copy whenever it is next on."""
        while not self._stopping.is_set():
            with contextlib.suppress(asyncio.TimeoutError):
                await asyncio.wait_for(self._stopping.wait(), timeout=BACKUP_CHECK_SECONDS)
                return
            try:
                await self.check_daily_backup()
            except asyncio.CancelledError:
                raise
            except Exception:
                log.exception("Daily backup check failed")

    async def check_daily_backup(self) -> None:
        status = self.daily_backup.status
        if not self.daily_backup.is_due():
            return
        already_failing = bool(status.error_key)
        if not await self.run_daily_backup() and not already_failing:
            await self._emit_event(
                "backup_failed", "Daily backup failed", status.error_detail
            )

    # ------------------------------------------------------------- media IO
    async def _broadcast_recording(self, status: Dict[str, Any]) -> None:
        await self.hub.broadcast("recording", status)

    async def _broadcast_timelapse(self, status: Dict[str, Any]) -> None:
        await self.hub.broadcast("timelapse", status)

    # ---------------------------------------------------------------- vision
    def _vision_printer_status(self) -> Dict[str, Any]:
        return {
            "state": self.last_status.state,
            "filename": self.last_status.filename,
            "current_layer": self.last_status.current_layer,
            "progress": self.last_status.progress,
        }

    def _vision_system_load(self) -> Dict[str, Any]:
        return {
            "cpu_percent": self.last_system.get("cpu_percent", 0.0),
            "cpu_temp_c": self.last_system.get("cpu_temp_c") or 0.0,
        }

    async def _on_vision_event(self, event: VisionEvent) -> None:
        await self.hub.broadcast("vision", event.as_dict())
        await self._emit_event(
            "ai_anomaly",
            "Possible print problem",
            f"{event.kind} ({event.confidence:.0%})",
            event.gcode_name,
        )

    async def _vision_pause_print(self) -> None:
        """Only ever pauses. Mains power is never touched by the detector."""
        try:
            await self.moonraker.pause_print()
            await self._emit_event(
                "ai_paused", "Print paused by the failure monitor",
                "A confirmed anomaly paused the print. Check the camera.",
            )
        except MoonrakerError as exc:
            log.error("Vision pause failed: %s", exc.message)
            await self._emit_event("ai_pause_failed", "Could not pause the print", exc.message)

    # ------------------------------------------------------------ utilities
    async def safety_report(self):
        return evaluate_power_off(self.last_status, self.config.power.safety)

    async def capture_snapshot(self, *, prefix: str = "snapshot") -> Optional[Path]:
        return await self.camera.save_snapshot(prefix=prefix)

    async def start_recording_manual(self) -> Any:
        return await self.recording.start(
            gcode_name=self.last_status.filename, item_id=self.current_item_id, mode="manual"
        )

    # --------------------------------------------------------------- safety
    async def _run_safe_gcode(self, command: str) -> Any:
        """The only path from this project to a printer movement command.

        Called by the safety engine after it has approved and possibly adjusted
        the command. Nothing else should call ``moonraker.run_gcode`` for motion.
        """
        log.info("safe gcode: %s", command)
        return await self.moonraker.run_gcode(command)

    async def backup_printer_cfg(
        self, note: str = "", *, reason: str = "pre_save_config", label: str = ""
    ) -> Optional[str]:
        """Snapshot printer.cfg. Returns the version id, or None if it failed."""
        try:
            text = await self.moonraker.read_config_file("printer.cfg")
            if not text.strip():
                raise ValueError("printer.cfg came back empty")
            version = self.config_store.snapshot(text, reason=reason, label=label, note=note)
        except Exception as error:                        # noqa: BLE001
            log.warning("Could not back up printer.cfg: %s", error)
            return None
        return version.id

    async def _backup_before_save_config(self, _command: str) -> None:
        """SAVE_CONFIG rewrites printer.cfg, so snapshot it first.

        This used to log a warning and carry on, which made "a backup is taken
        automatically" untrue in exactly the case where it mattered.
        """
        if await self.backup_printer_cfg() is None:
            raise MoonrakerError(
                "printer.cfg could not be backed up, so SAVE_CONFIG was not sent."
            )

    async def ensure_status_fresh(self, *, max_age: float = 5.0) -> PrinterStatusResponse:
        """Make sure ``last_status`` is recent enough to make a safety decision on.

        The poll loop normally keeps it current, but a request that arrives
        immediately after startup would otherwise see ``klippy_state: unknown``
        and be refused for the wrong reason. Refusing because we genuinely do
        not know is correct; refusing because nobody has looked yet is not.
        """
        # A cached *good* reading can be reused. A cached offline/unknown one
        # cannot: it may simply predate the connection coming up, and refusing
        # a command on stale bad news is the wrong kind of caution.
        cached_is_usable = self.last_status.online and self.last_status.klippy_state == "ready"
        if cached_is_usable and time.time() - self._last_status_at <= max_age:
            return self.last_status
        try:
            status = await fetch_status(self.moonraker)
        except Exception as error:                        # noqa: BLE001
            log.debug("Status refresh failed: %s", error)
            return self.last_status
        self.last_status = status
        self._last_status_at = time.time()
        return status

    def safety_context(self) -> SafetyContext:
        """Assemble the engine's view of the printer from live state."""
        status = self.last_status
        return SafetyContext(
            klippy_ready=status.klippy_state == "ready",
            klippy_state=status.klippy_state,
            klippy_message=status.klippy_message,
            printing=status.state == "printing",
            paused=status.state == "paused",
            homed_axes=status.homed_axes,
            position=tuple(status.position or (0.0, 0.0, 0.0)),
            nozzle_temp=status.nozzle.actual,
            nozzle_target=status.nozzle.target,
            bed_temp=status.bed.actual,
            bed_target=status.bed.target,
            # A reading goes stale: "open" from an hour ago says nothing about
            # a probe somebody has since knocked, unplugged or lowered.
            probe_triggered=(
                self.probe_triggered
                if time.time() - self.probe_read_at <= PROBE_READING_MAX_AGE
                else None
            ),
            endstops=dict(self.endstop_states),
            config=self.live_config,
            calibration_session=(
                self.calibration.session.kind if self.calibration.active else None
            ),
        )

    # ---------------------------------------------------------- live config
    async def refresh_live_config(self, *, force: bool = False) -> Optional[ParsedConfig]:
        """Read printer.cfg from Moonraker and parse it.

        Cached for 30 s: the safety engine consults it on every command, and
        re-reading the file each time would hammer Moonraker for no benefit.
        """
        fresh_enough = time.time() - self.live_config_fetched_at < 30.0
        if not force and self.live_config is not None and fresh_enough:
            return self.live_config

        try:
            text = await self.moonraker.read_config_file("printer.cfg")
        except Exception as error:                        # noqa: BLE001
            self.live_config_error = str(error)
            log.warning("Could not read printer.cfg: %s", error)
            return self.live_config

        self.live_config_text = text
        self.live_config = parse_config(text)
        # Settings kept in an [include]d file are invisible in printer.cfg
        # itself; without this a bed mesh or screw section moved to its own
        # file read as "not configured".
        with contextlib.suppress(Exception):
            running = (await self.moonraker.object_status("configfile")).get("config")
            if isinstance(running, dict):
                self.live_config.add_included_sections(running)
        self.live_config_error = ""
        self.live_config_fetched_at = time.time()

        # First sight of a config with no history: record it so there is
        # something to roll back to.
        if self.config_store.latest() is None:
            self.config_store.snapshot(text, reason="imported", label="First seen")
        return self.live_config

    @property
    def live_config_sha(self) -> str:
        import hashlib

        if not self.live_config_text:
            return ""
        return hashlib.sha256(self.live_config_text.encode("utf-8")).hexdigest()

    # ------------------------------------------------------------ readings
    async def query_probe(self) -> Optional[bool]:
        """Read the probe. Sets ``probe_triggered`` only from a real answer -
        a failed query leaves it None, which the engine treats as unknown."""
        self.probe_read_at = time.time()
        try:
            output = await self.moonraker.run_gcode_and_collect("QUERY_PROBE")
            # The typed value Klipper publishes, when this version has it.
            reported = (await self.moonraker.object_status("probe")).get("last_query")
        except Exception as error:                        # noqa: BLE001
            log.warning("QUERY_PROBE failed: %s", error)
            self.probe_triggered = None
            return None
        if isinstance(reported, (bool, int)):
            self.probe_triggered = bool(reported)
            return self.probe_triggered
        lowered = output.lower()
        if "probe: triggered" in lowered:
            self.probe_triggered = True
        elif "probe: open" in lowered:
            self.probe_triggered = False
        else:
            self.probe_triggered = None
        return self.probe_triggered

    async def query_endstops(self) -> Dict[str, str]:
        try:
            output = await self.moonraker.run_gcode_and_collect("QUERY_ENDSTOPS")
        except Exception as error:                        # noqa: BLE001
            log.warning("QUERY_ENDSTOPS failed: %s", error)
            return {}
        states: Dict[str, str] = {}
        for part in output.replace("\n", " ").split():
            if ":" in part:
                name, _, value = part.partition(":")
                if name.strip().lower() in {"x", "y", "z"} and value.strip():
                    states[name.strip().lower()] = value.strip().lower()
        if states:
            self.endstop_states = states
        return states

    # ---------------------------------------------------------- diagnosis
    async def diagnose(self, *, deep: bool = False) -> Dict[str, Any]:
        """Run the full "Fix My Printer" inspection.

        ``deep`` additionally queries the probe and endstops, which sends
        read-only G-code. It still never moves the printer.
        """
        await self.ensure_status_fresh()
        await self.refresh_live_config()

        if deep:
            await self.query_probe()
            await self.query_endstops()

        klipper_log: List[str] = []
        try:
            klipper_log = await self.moonraker.klipper_log_tail(200)
        except Exception:                                 # noqa: BLE001
            pass

        status = self.last_status
        raw = status.raw or {}
        mcu = raw.get("mcu", {}) if isinstance(raw, dict) else {}
        heaters: Dict[str, Dict[str, float]] = {}
        for key in ("extruder", "heater_bed"):
            block = raw.get(key) if isinstance(raw, dict) else None
            if isinstance(block, dict):
                heaters[key] = {
                    "temperature": block.get("temperature", 0.0),
                    "target": block.get("target", 0.0),
                    "power": block.get("power", 0.0),
                }

        fans: Dict[str, float] = {}
        if isinstance(raw, dict):
            for key, block in raw.items():
                if key.startswith("fan") and isinstance(block, dict):
                    fans[key] = block.get("speed", 0.0)

        sensor = None
        sensor_enabled = None
        if isinstance(raw, dict):
            for key, block in raw.items():
                if key.startswith(("filament_switch_sensor", "filament_motion_sensor")):
                    if isinstance(block, dict):
                        sensor = block.get("filament_detected")
                        sensor_enabled = block.get("enabled")
                    break

        system = self.last_system or {}
        known_good = self.config_store.last_known_good()

        data = DiagnosticInput(
            moonraker_reachable=status.online,
            klippy_state=status.klippy_state,
            klippy_message=status.klippy_message,
            printing=status.state == "printing",
            paused=status.state == "paused",
            config=self.live_config,
            config_error=self.live_config_error,
            homed_axes=status.homed_axes,
            endstops=dict(self.endstop_states),
            probe_triggered=self.probe_triggered,
            heaters=heaters,
            fans=fans,
            filament_detected=sensor,
            filament_sensor_enabled=sensor_enabled,
            mcu_awake=bool(mcu) if mcu else (True if status.online and status.klippy_state == "ready" else None),
            mcu_version=str(mcu.get("mcu_version", "")) if isinstance(mcu, dict) else "",
            mcu_load=(mcu.get("last_stats", {}) or {}).get("mcu_task_avg") if isinstance(mcu, dict) else None,
            host_cpu_percent=system.get("cpu_percent"),
            host_temp_c=system.get("cpu_temp_c"),
            disk_free_gb=(
                (system.get("disk_total_gb", 0.0) - system.get("disk_used_gb", 0.0))
                if system.get("disk_total_gb") is not None
                else None
            ),
            camera_available=self.camera.status(probe_devices=False).available,
            accelerometer_present=None,
            klipper_log_tail=klipper_log,
            config_sha=self.live_config_sha,
            known_good_sha=known_good.sha256 if known_good else "",
            known_good_label=known_good.label if known_good else "",
        )
        return self.diagnostics.run(data).as_dict()

    # ----------------------------------------------------------- preflight
    async def analyse_gcode_path(self, filename: str) -> GCodeReport:
        """Statically analyse a G-code file. Reads only - never rewrites."""
        await self.refresh_live_config()
        text = ""
        local = self.gcodes.path_for(filename)
        if local.is_file():
            text = local.read_text(encoding="utf-8", errors="replace")
        else:
            data = await self.moonraker.download_gcode(filename)
            text = data.decode("utf-8", errors="replace")
        return analyse_gcode(
            text,
            config=self.live_config,
            golden_profiles=self.slicer_profiles.golden_names(),
        )

    async def preflight(self, filename: str, *, strict: bool = False) -> Dict[str, Any]:
        await self.ensure_status_fresh()
        await self.refresh_live_config()
        health = self.diagnostics.run(
            DiagnosticInput(
                moonraker_reachable=self.last_status.online,
                klippy_state=self.last_status.klippy_state,
                klippy_message=self.last_status.klippy_message,
                config=self.live_config,
                homed_axes=self.last_status.homed_axes,
                probe_triggered=self.probe_triggered,
                mcu_awake=True if self.last_status.klippy_state == "ready" else None,
            )
        )
        try:
            gcode = await self.analyse_gcode_path(filename)
        except Exception as error:                        # noqa: BLE001
            log.warning("Could not analyse %s: %s", filename, error)
            gcode = None

        filament_ok = None
        filament_message = ""
        if gcode is not None and gcode.filament_mm:
            check = self.filament.check_enough(grams_from_mm(gcode.filament_mm))
            filament_ok = check.get("ok")
            filament_message = check.get("message_key", "")

        report = run_preflight(
            health=health,
            gcode=gcode,
            strict=strict,
            filament_ok=filament_ok,
            filament_message=filament_message,
        )
        return report.as_dict()

    def status_summary(self) -> Dict[str, Any]:
        """Everything the Home screen needs in one payload."""
        totals = self.totals()
        return {
            "printer": self.last_status.model_dump(),
            "item": self._current_item_payload(),
            "power": _power_payload(self.power.name, self.last_power),
            "camera": self.camera.status(probe_devices=False).as_dict(),
            "recording": self.recording.status(),
            "timelapse": self.timelapse.status(),
            "vision": self.vision.status(),
            "queue": self.queue.summary(),
            "filament": self.filament.summary(),
            "library": self.library.stats(),
            "totals": totals,
            "maintenance_due": len(self._maintenance_due()),
        }


def _power_payload(provider: str, state: PowerState) -> Dict[str, Any]:
    return {
        "provider": provider,
        "state": state.state,
        "available": state.available,
        "device": state.device,
        "message": state.message,
    }


# Localisation keys for the Arabic slicing stages the app displays.
SLICE_STAGE_KEYS = {
    "queued": "slicer.stage.queued",
    "preparing": "slicer.stage.uploading",
    "processing mesh": "slicer.stage.analysing",
    "orienting": "slicer.stage.analysing",
    "generating perimeters": "slicer.stage.layers",
    "preparing infill": "slicer.stage.layers",
    "infilling layers": "slicer.stage.layers",
    "skirt / brim": "slicer.stage.layers",
    "support material": "slicer.stage.layers",
    "estimating time": "slicer.stage.gcode",
    "exporting g-code": "slicer.stage.gcode",
    "finishing": "slicer.stage.saving",
    "completed": "slicer.stage.ready",
    "failed": "slicer.stage.failed",
    "cancelled": "slicer.stage.cancelled",
}


def _slice_stage_key(stage: str, status: str) -> str:
    if status == "failed":
        return "slicer.stage.failed"
    if status == "cancelled":
        return "slicer.stage.cancelled"
    if status == "done":
        return "slicer.stage.ready"
    return SLICE_STAGE_KEYS.get((stage or "").strip().lower(), "slicer.stage.working")
