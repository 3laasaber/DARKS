"""Async Moonraker HTTP client.

Only documented Moonraker endpoints are used:
https://moonraker.readthedocs.io/en/latest/web_api/
"""

from __future__ import annotations

import asyncio

import logging
from typing import Any, Dict, Iterable, List, Optional

import httpx

from .config import MoonrakerConfig

log = logging.getLogger("neptune.moonraker")

#: An emergency stop that takes longer than this has not worked, and the person
#: needs to be told to reach for the power switch.
EMERGENCY_TIMEOUT_SECONDS = 5.0

# Objects the dashboard needs. Keys map to the field list Moonraker expects
# (None == "give me every field of this object").
DEFAULT_OBJECTS: Dict[str, Optional[List[str]]] = {
    "print_stats": None,
    "display_status": None,
    "virtual_sdcard": None,
    "toolhead": None,
    "extruder": None,
    "heater_bed": None,
    "fan": None,
    "gcode_move": None,
    "idle_timeout": None,
    "webhooks": None,
}


class FailureKind:
    """Why a request to Moonraker failed. Each one needs a different fix.

    These used to be one thing. Every ``httpx.HTTPError`` - a refused
    connection, a DNS failure, *and a read timeout on a G28 that was still
    moving the toolhead* - came back as "Moonraker unreachable at
    http://127.0.0.1:7125". The address was right and Moonraker was fine; the
    message sent people to debug a network while the printer was mid-move.
    """

    #: Nothing is listening, or the host does not answer at all.
    OFFLINE = "offline"
    #: Connected, but a read-only query got no answer in time.
    TIMEOUT = "timeout"
    #: A *command* was handed over and the answer never came back. It may be
    #: running, it may have finished. Never re-send on this.
    OUTCOME_UNKNOWN = "outcome_unknown"
    UNAUTHORIZED = "unauthorized"
    #: Moonraker is fine; the Klipper process is not connected to it.
    KLIPPY_DISCONNECTED = "klippy_disconnected"
    #: Klipper is connected but shut down (emergency stop, MCU error, ...).
    KLIPPY_SHUTDOWN = "klippy_shutdown"
    #: Klipper understood the command and refused it.
    REJECTED = "rejected"
    NOT_FOUND = "not_found"
    SERVER = "server"


class MoonrakerError(RuntimeError):
    """Raised when Moonraker answers with an error payload or is unreachable."""

    def __init__(
        self,
        message: str,
        status_code: Optional[int] = None,
        kind: str = FailureKind.SERVER,
    ) -> None:
        super().__init__(message)
        self.message = message
        self.status_code = status_code
        self.kind = kind

    @property
    def is_unreachable(self) -> bool:
        return self.kind == FailureKind.OFFLINE


def _classify_response(status_code: int, message: str) -> str:
    """Which failure an HTTP error answer from Moonraker is."""
    lowered = message.lower()
    if status_code in (401, 403):
        return FailureKind.UNAUTHORIZED
    if status_code == 503 and "klippy" in lowered:
        # "Klippy Host not connected", "Klippy Disconnected" - Moonraker's own
        # wording in components/klippy_connection.py.
        return FailureKind.KLIPPY_DISCONNECTED
    if "shutdown" in lowered or "firmware_restart" in lowered:
        return FailureKind.KLIPPY_SHUTDOWN
    if status_code == 404:
        return FailureKind.NOT_FOUND
    if status_code == 400:
        return FailureKind.REJECTED
    return FailureKind.SERVER


class MoonrakerClient:
    def __init__(self, config: MoonrakerConfig) -> None:
        self.config = config
        self._client: Optional[httpx.AsyncClient] = None
        #: Objects beyond DEFAULT_OBJECTS that this specific printer exposes,
        #: discovered at runtime rather than hardcoded per model.
        self.extra_objects: List[str] = []

    # ----------------------------------------------------------------- setup
    @property
    def base_url(self) -> str:
        return self.config.base_url

    def _headers(self) -> Dict[str, str]:
        headers = {"Accept": "application/json"}
        if self.config.api_key:
            headers["X-Api-Key"] = self.config.api_key
        return headers

    async def client(self) -> httpx.AsyncClient:
        if self._client is None or self._client.is_closed:
            self._client = httpx.AsyncClient(
                base_url=self.base_url,
                timeout=httpx.Timeout(self.config.timeout_seconds),
                headers=self._headers(),
                follow_redirects=True,
            )
        return self._client

    async def aclose(self) -> None:
        if self._client is not None and not self._client.is_closed:
            await self._client.aclose()
        self._client = None

    # --------------------------------------------------------------- request
    async def request(
        self,
        method: str,
        path: str,
        *,
        params: Optional[Dict[str, Any]] = None,
        json_body: Optional[Any] = None,
        content: Optional[bytes] = None,
        files: Optional[Any] = None,
        data: Optional[Dict[str, Any]] = None,
        timeout: Optional[float] = None,
        is_command: bool = False,
    ) -> Any:
        """One request. ``is_command`` marks anything that makes the machine act.

        A command may legitimately take minutes: Moonraker holds
        ``/printer/gcode/script`` open until Klipper finishes and applies no
        timeout of its own. So commands get a short *connect* timeout - a dead
        Moonraker is still reported at once - and a very long read timeout.

        Nothing here retries, ever. A repeated G28 or TESTZ is a second
        movement, not a second attempt at the first one.
        """
        client = await self.client()
        short = timeout or self.config.timeout_seconds
        limits: httpx.Timeout | float = short
        if is_command:
            limits = httpx.Timeout(
                connect=min(short, 10.0),
                write=short,
                pool=short,
                read=timeout or self.config.command_timeout_seconds,
            )
        try:
            response = await client.request(
                method,
                path,
                params=params,
                json=json_body,
                content=content,
                files=files,
                data=data,
                timeout=limits,
            )
        except httpx.HTTPError as exc:
            raise self._transport_error(exc, is_command=is_command) from exc

        payload: Any
        if response.headers.get("content-type", "").startswith("application/json"):
            try:
                payload = response.json()
            except ValueError:
                payload = None
        else:
            payload = None

        if response.status_code >= 400:
            message = f"HTTP {response.status_code}"
            if isinstance(payload, dict):
                err = payload.get("error")
                if isinstance(err, dict):
                    message = str(err.get("message") or err)
                elif err:
                    message = str(err)
                elif "message" in payload:
                    message = str(payload["message"])
            raise MoonrakerError(
                message, response.status_code, _classify_response(response.status_code, message)
            )

        if isinstance(payload, dict) and "result" in payload:
            return payload["result"]
        if payload is None:
            return response.content
        return payload

    def _transport_error(self, exc: httpx.HTTPError, *, is_command: bool) -> MoonrakerError:
        """Say what actually happened to a request that got no answer."""
        # httpx leaves str(exc) empty for timeouts, which is why the old
        # message ended in a bare colon.
        detail = str(exc) or exc.__class__.__name__

        if isinstance(exc, (httpx.ConnectError, httpx.ConnectTimeout)):
            return MoonrakerError(
                f"Moonraker is not answering at {self.base_url} ({detail}).",
                kind=FailureKind.OFFLINE,
            )
        if is_command:
            # The bytes went out (or may have). The printer may be moving.
            return MoonrakerError(
                "The command was sent but Moonraker's answer was lost "
                f"({detail}). It may still be running - check the printer "
                "before sending anything else.",
                kind=FailureKind.OUTCOME_UNKNOWN,
            )
        if isinstance(exc, httpx.TimeoutException):
            return MoonrakerError(
                f"Moonraker at {self.base_url} accepted the connection but did "
                "not answer in time. It is running, but busy or stuck.",
                kind=FailureKind.TIMEOUT,
            )
        return MoonrakerError(
            f"The connection to Moonraker at {self.base_url} dropped ({detail}).",
            kind=FailureKind.OFFLINE,
        )

    # ------------------------------------------------------------- read APIs
    async def server_info(self) -> Dict[str, Any]:
        return await self.request("GET", "/server/info")

    async def printer_info(self) -> Dict[str, Any]:
        return await self.request("GET", "/printer/info")

    async def list_objects(self) -> List[str]:
        result = await self.request("GET", "/printer/objects/list")
        return list(result.get("objects", [])) if isinstance(result, dict) else []

    async def query_objects(
        self, objects: Optional[Dict[str, Optional[List[str]]]] = None
    ) -> Dict[str, Any]:
        """POST /printer/objects/query - returns the ``status`` mapping."""
        payload = {"objects": objects if objects is not None else DEFAULT_OBJECTS}
        result = await self.request("POST", "/printer/objects/query", json_body=payload)
        if isinstance(result, dict):
            return result.get("status", {})
        return {}

    async def query_status(self) -> Dict[str, Any]:
        """The dashboard set, plus whatever this particular machine also has.

        ``extra_objects`` is filled in by :meth:`discover_extra_objects` from
        the printer's own object list. Asking for an object Klipper does not
        have makes Moonraker reject the *whole* query, so nothing is ever added
        here speculatively.
        """
        objects = dict(DEFAULT_OBJECTS)
        for name in self.extra_objects:
            objects.setdefault(name, None)
        return await self.query_objects(objects)

    async def discover_extra_objects(self) -> List[str]:
        """Find the per-machine objects worth polling - filament sensors first.

        A filament switch is the difference between "the print paused" and "the
        print paused because the filament ran out", which is the difference
        between a notification someone can act on and one they cannot.
        """
        try:
            available = await self.list_objects()
        except MoonrakerError:
            return list(self.extra_objects)

        wanted = [
            name
            for name in available
            if name.startswith("filament_switch_sensor ")
            or name.startswith("filament_motion_sensor ")
            or name == "pause_resume"
        ]
        self.extra_objects = sorted(wanted)
        return self.extra_objects

    # ---------------------------------------------------------- print control
    async def run_gcode(self, script: str) -> Any:
        """Run G-code and return when Klipper has *finished* it.

        Raises with kind ``rejected`` when Klipper refuses, and
        ``outcome_unknown`` when the answer is lost - which callers must treat
        as "it may have happened", never as "it did not".
        """
        return await self.request(
            "POST", "/printer/gcode/script", params={"script": script}, is_command=True
        )

    async def start_print(self, filename: str) -> Any:
        return await self.request(
            "POST", "/printer/print/start", params={"filename": filename}, is_command=True
        )

    async def pause_print(self) -> Any:
        return await self.request("POST", "/printer/print/pause", is_command=True)

    async def resume_print(self) -> Any:
        return await self.request("POST", "/printer/print/resume", is_command=True)

    async def cancel_print(self) -> Any:
        return await self.request("POST", "/printer/print/cancel", is_command=True)

    async def emergency_stop(self) -> Any:
        """Moonraker's dedicated endpoint, not ``M112`` through the script queue.

        A script waits behind whatever is running - which is precisely the
        movement someone is trying to stop. Klipper handles this one out of
        band. Its own connection, too, so it cannot sit in a pool behind a G28
        that has been holding a socket open.
        """
        async with httpx.AsyncClient(
            base_url=self.base_url,
            timeout=httpx.Timeout(EMERGENCY_TIMEOUT_SECONDS),
            headers=self._headers(),
            transport=self._emergency_transport(),
        ) as client:
            try:
                response = await client.post("/printer/emergency_stop")
            except httpx.HTTPError as exc:
                raise self._transport_error(exc, is_command=True) from exc
        if response.status_code >= 400:
            raise MoonrakerError(
                f"Moonraker refused the emergency stop (HTTP {response.status_code}).",
                response.status_code,
                _classify_response(response.status_code, response.text[:200]),
            )
        return "ok"

    def _emergency_transport(self) -> Optional[httpx.AsyncBaseTransport]:
        """The transport tests installed, so a fake printer sees the stop too."""
        transport = getattr(self._client, "_transport", None)
        return transport if isinstance(transport, httpx.MockTransport) else None

    async def restart_klipper(self) -> Any:
        return await self.request("POST", "/printer/restart")

    async def restart_firmware(self) -> Any:
        return await self.request("POST", "/printer/firmware_restart")

    async def restart_service(self, service: str) -> Any:
        return await self.request("POST", "/machine/services/restart", params={"service": service})

    async def host_action(self, action: str) -> Any:
        """action is one of: shutdown, reboot."""
        if action not in {"shutdown", "reboot"}:
            raise MoonrakerError(f"Unsupported host action: {action}")
        return await self.request("POST", f"/machine/{action}")

    # ------------------------------------------------------- config & logs
    async def read_config_file(self, name: str = "printer.cfg") -> str:
        """Fetch a file from Moonraker's ``config`` root.

        This is the live config Klipper is actually running, which is the only
        thing the safety engine is allowed to trust for travel limits.
        """
        data = await self.download_file(f"config/{name}")
        return data.decode("utf-8", errors="replace")

    async def write_config_file(self, name: str, text: str) -> Any:
        """Upload a config file. Callers must have taken a backup first - the
        safety engine and the config router both enforce that."""
        files = {"file": (name, text.encode("utf-8"), "text/plain")}
        result = await self.request(
            "POST", "/server/files/upload", files=files, data={"root": "config", "path": ""}
        )
        return result if isinstance(result, dict) else {}

    async def config_files(self) -> List[Dict[str, Any]]:
        result = await self.request("GET", "/server/files/list", params={"root": "config"})
        return result if isinstance(result, list) else []

    async def download_file(self, relative_path: str) -> bytes:
        client = await self.client()
        try:
            response = await client.get(f"/server/files/{relative_path}", headers=self._headers())
        except httpx.HTTPError as exc:
            raise self._transport_error(exc, is_command=False) from exc
        if response.status_code >= 400:
            raise MoonrakerError(
                f"Could not read {relative_path}",
                response.status_code,
                _classify_response(response.status_code, ""),
            )
        return response.content

    async def klipper_log_tail(self, lines: int = 200) -> List[str]:
        """Last lines of klippy.log. Returns [] when the log is unavailable
        rather than raising - a missing log must not break a diagnosis."""
        return await self._log_tail("klippy.log", lines)

    async def moonraker_log_tail(self, lines: int = 200) -> List[str]:
        return await self._log_tail("moonraker.log", lines)

    async def _log_tail(self, name: str, lines: int) -> List[str]:
        try:
            data = await self.download_file(f"logs/{name}")
        except (MoonrakerError, httpx.HTTPError):
            return []
        text = data.decode("utf-8", errors="replace")
        return text.splitlines()[-lines:]

    # ------------------------------------------------------ gcode responses
    async def gcode_help(self) -> Dict[str, str]:
        result = await self.request("GET", "/printer/gcode/help")
        return result if isinstance(result, dict) else {}

    async def gcode_store(self, count: int = 100) -> List[Dict[str, Any]]:
        """Moonraker's rolling buffer of console output.

        This is how the app reads the *result* of a command such as
        SCREWS_TILT_CALCULATE or QUERY_PROBE: the REST call that runs the
        command returns only "ok", and the answer arrives as console text.
        """
        result = await self.request(
            "GET", "/server/gcode_store", params={"count": count}
        )
        if isinstance(result, dict):
            store = result.get("gcode_store", [])
            return store if isinstance(store, list) else []
        return []

    async def run_gcode_and_collect(
        self,
        script: str,
        *,
        settle: float = 0.35,
        count: int = 60,
    ) -> str:
        """Run ``script`` and return the console output it produced.

        Works by noting where the console buffer ends, running the command, then
        reading the lines that appeared after that point. ``settle`` gives
        Klipper a moment to finish writing before the buffer is read; long
        operations should poll :meth:`gcode_store` themselves instead.
        """
        before = await self.gcode_store(count=count)
        marker = before[-1].get("time") if before else None

        await self.run_gcode(script)
        await asyncio.sleep(settle)

        after = await self.gcode_store(count=count)
        fresh: List[str] = []
        for entry in after:
            if marker is not None and entry.get("time", 0) <= marker:
                continue
            message = entry.get("message", "")
            if message:
                fresh.append(message)
        return "\n".join(fresh)

    async def object_status(self, name: str) -> Dict[str, Any]:
        """One Klipper object's live status, or ``{}`` when it has none.

        Preferred over reading console text wherever Klipper publishes the same
        thing as an object: ``probe.last_query``, ``screws_tilt_adjust.results``
        and ``manual_probe.z_position`` are typed values, the console is prose.
        """
        status = await self.query_objects({name: None})
        value = status.get(name)
        return value if isinstance(value, dict) else {}

    async def recent_console(self, *, seconds: float = 0.0, count: int = 100) -> str:
        """Console output Klipper printed, newest last, commands excluded.

        The calibration wizards had always asked for this through
        ``getattr(moonraker, "recent_console", None)`` - and it did not exist
        on the real client, only on the test double. So every probe reading and
        every screw measurement came back as an empty string in production
        while the tests passed.
        """
        entries = await self.gcode_store(count=count)
        if seconds > 0 and entries:
            newest = max(float(entry.get("time") or 0.0) for entry in entries)
            entries = [e for e in entries if float(e.get("time") or 0.0) >= newest - seconds]
        return "\n".join(
            str(entry.get("message") or "")
            for entry in entries
            if entry.get("type", "response") != "command" and entry.get("message")
        )

    # ----------------------------------------------------------------- files
    async def list_gcodes(self, root: str = "gcodes") -> List[Dict[str, Any]]:
        result = await self.request("GET", "/server/files/list", params={"root": root})
        return result if isinstance(result, list) else []

    async def metadata(self, filename: str) -> Dict[str, Any]:
        return await self.request("GET", "/server/files/metadata", params={"filename": filename})

    async def delete_gcode(self, path: str) -> Any:
        clean = path.lstrip("/")
        return await self.request("DELETE", f"/server/files/gcodes/{clean}")

    async def upload_gcode(
        self,
        filename: str,
        content: bytes,
        *,
        root: str = "gcodes",
        path: str = "",
        start_print: bool = False,
    ) -> Dict[str, Any]:
        files = {"file": (filename, content, "application/octet-stream")}
        data: Dict[str, Any] = {"root": root, "print": "true" if start_print else "false"}
        if path:
            data["path"] = path
        result = await self.request(
            "POST", "/server/files/upload", files=files, data=data, timeout=300.0
        )
        return result if isinstance(result, dict) else {}

    async def download_gcode(self, path: str) -> bytes:
        client = await self.client()
        clean = path.lstrip("/")
        try:
            response = await client.get(f"/server/files/gcodes/{clean}", timeout=300.0)
        except httpx.HTTPError as exc:
            raise self._transport_error(exc, is_command=False) from exc
        if response.status_code >= 400:
            raise MoonrakerError(
                f"HTTP {response.status_code}",
                response.status_code,
                _classify_response(response.status_code, ""),
            )
        return response.content

    async def thumbnail(self, relative_path: str) -> bytes:
        """Thumbnails are served from the gcodes root at the path reported in metadata."""
        return await self.download_gcode(relative_path)

    # ---------------------------------------------------------- power devices
    async def power_devices(self) -> List[Dict[str, Any]]:
        result = await self.request("GET", "/machine/device_power/devices")
        if isinstance(result, dict):
            return list(result.get("devices", []))
        return []

    async def power_device_status(self, device: str) -> Optional[str]:
        result = await self.request(
            "GET", "/machine/device_power/device", params={"device": device}
        )
        if isinstance(result, dict):
            value = result.get(device)
            return str(value) if value is not None else None
        return None

    async def set_power_device(self, device: str, action: str) -> Optional[str]:
        if action not in {"on", "off", "toggle"}:
            raise MoonrakerError(f"Unsupported power action: {action}")
        result = await self.request(
            "POST", "/machine/device_power/device", params={"device": device, "action": action}
        )
        if isinstance(result, dict):
            value = result.get(device)
            return str(value) if value is not None else None
        return None

    # ------------------------------------------------------------ convenience
    async def is_reachable(self) -> bool:
        try:
            await self.server_info()
            return True
        except MoonrakerError:
            return False


def flatten_temperatures(status: Dict[str, Any]) -> Dict[str, float]:
    """Pull the four temperature numbers out of a printer objects status blob."""
    extruder = status.get("extruder") or {}
    bed = status.get("heater_bed") or {}
    return {
        "nozzle_actual": float(extruder.get("temperature") or 0.0),
        "nozzle_target": float(extruder.get("target") or 0.0),
        "bed_actual": float(bed.get("temperature") or 0.0),
        "bed_target": float(bed.get("target") or 0.0),
    }


def progress_from_status(status: Dict[str, Any]) -> float:
    """Progress 0..1 preferring display_status, falling back to virtual_sdcard."""
    display = status.get("display_status") or {}
    if isinstance(display.get("progress"), (int, float)):
        return max(0.0, min(1.0, float(display["progress"])))
    sdcard = status.get("virtual_sdcard") or {}
    if isinstance(sdcard.get("progress"), (int, float)):
        return max(0.0, min(1.0, float(sdcard["progress"])))
    return 0.0


def object_names(objects: Iterable[str], prefix: str) -> List[str]:
    return [name for name in objects if name == prefix or name.startswith(prefix + " ")]
