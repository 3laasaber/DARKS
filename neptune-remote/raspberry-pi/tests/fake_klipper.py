"""A Moonraker + Klipper stand-in that behaves like the real pair.

Written from the sources rather than from what the backend happened to expect:
klippy/extras/{manual_probe,probe,screws_tilt_adjust,bed_screws,bed_mesh}.py,
klippy/configfile.py, and Moonraker's klippy_connection.py. The things that
matter and that the previous mock got wrong or left out:

* ``/printer/gcode/script`` answers only when the G-code has *finished*
  (Moonraker applies no timeout), so ``move_seconds`` makes a G28 slow.
* Console lines carry Klipper's ``// `` prefix, and the reference screw is
  written ``name (base) : x=...`` with nothing after the Z.
* Scripts run one at a time, in order. A second G28 is a second movement.
* An error in a TESTZ move ends the manual probe; a second PROBE_CALIBRATE
  while one is open is refused with Klipper's own message.
* SAVE_CONFIG drops the connection, restarts, un-homes and clears the pending
  flag; only values written to ``autosave`` survive.
"""

from __future__ import annotations

import asyncio
import json
import math
import re
from typing import Any, Dict, List, Optional

import httpx


class GCodeError(Exception):
    pass


NEPTUNE_SETTINGS: Dict[str, Any] = {
    "printer": {"kinematics": "cartesian", "max_velocity": 300.0, "max_accel": 3000.0},
    "stepper_x": {"position_min": -6.0, "position_max": 330.0},
    "stepper_y": {"position_min": -14.0, "position_max": 330.0},
    "stepper_z": {"position_min": -2.0, "position_max": 400.0},
    "probe": {"x_offset": -28.0, "y_offset": 20.0, "z_offset": 2.150},
    "safe_z_home": {"home_xy_position": [160.0, 160.0], "z_hop": 10.0},
    "bed_mesh": {"mesh_min": [20.0, 20.0], "mesh_max": [290.0, 300.0]},
    "screws_tilt_adjust": {
        "screw1": [58.0, 10.0], "screw1_name": "front left",
        "screw2": [298.0, 10.0], "screw2_name": "front right",
        "screw3": [58.0, 140.0], "screw3_name": "center left",
        "screw4": [298.0, 140.0], "screw4_name": "center right",
        "screw5": [58.0, 270.0], "screw5_name": "rear left",
        "screw6": [298.0, 270.0], "screw6_name": "rear right",
        "screw_thread": "CW-M4",
    },
    "extruder": {"min_extrude_temp": 170.0, "max_temp": 300.0, "control": "pid",
                 "pid_kp": 22.2, "pid_ki": 1.08, "pid_kd": 114.0},
    "heater_bed": {"max_temp": 110.0, "control": "watermark"},
}


class FakePrinter:
    def __init__(self, settings: Optional[Dict[str, Any]] = None, *, move_seconds: float = 0.0) -> None:
        self.settings = json.loads(json.dumps(settings or NEPTUNE_SETTINGS))
        self.move_seconds = move_seconds
        self.scripts: List[str] = []        # every command Klipper executed
        self.console: List[Dict[str, Any]] = []
        self._clock = 1000.0
        self._lock = asyncio.Lock()

        self.klippy_state = "ready"
        self.klippy_connected = True
        self.state_message = "Printer is ready"
        self.print_state = "standby"
        self.homed = ""
        self.position = [0.0, 0.0, 0.0]
        self.z_resolution = 0.0025
        self.nozzle, self.nozzle_target, self.bed_target = 24.0, 0.0, 0.0
        self.gcode_offset = 0.0

        self.probe_triggered: Optional[bool] = False
        self.last_query = False
        #: Where the bed really is, for the nozzle: contact height per screw.
        self.bed_at: Dict[str, float] = {f"screw{i}": 0.0 for i in range(1, 7)}
        self.mesh_points = [[0.02, 0.00, -0.03], [0.05, 0.01, -0.02], [0.11, 0.06, 0.04]]

        self.manual: Optional[Dict[str, Any]] = None
        self.screw_results: Dict[str, Any] = {}
        self.bed_screws: Optional[Dict[str, Any]] = None
        self.mesh: Optional[Dict[str, Any]] = None
        self.profiles: Dict[str, Any] = {}
        self.pending: Dict[str, Any] = {}
        self.autosave: Dict[str, Dict[str, str]] = {}

        # Failure injection.
        self.errors: Dict[str, str] = {}      # command word -> Klipper error
        self.offline = False                  # nothing listening
        self.unauthorized = False
        self.drop_answers: set[str] = set()   # run it, then lose the reply
        self.lose_saves = False               # SAVE_CONFIG that does not stick
        self.config_unreadable = False
        self.tuned = {"extruder": (24.512, 1.311, 114.581), "heater_bed": (66.112, 0.981, 1114.2)}
        self.tuning_polls = 0                 # polls a lost PID test keeps heating for
        self.restart_polls = 2                # status polls until ready again
        self._restarting = 0
        self.estop_works = True
        self.requests: List[str] = []

    # ------------------------------------------------------------------ http
    def transport(self) -> httpx.MockTransport:
        return httpx.MockTransport(self.handle)

    async def handle(self, request: httpx.Request) -> httpx.Response:
        path = request.url.path
        self.requests.append(f"{request.method} {path}")
        if self.offline:
            raise httpx.ConnectError("All connection attempts failed", request=request)
        if self.unauthorized:
            return self._error(401, "Unauthorized")

        if path == "/server/info":
            self._tick_restart()
            return self._ok({
                "klippy_connected": self.klippy_connected,
                "klippy_state": self.klippy_state if self.klippy_connected else "disconnected",
                "moonraker_version": "v0.9.3", "warnings": [], "failed_components": [],
            })
        if path == "/printer/emergency_stop":
            if self.estop_works:
                self._shutdown("Shutdown due to webhooks request")
                return self._ok("ok")
            raise httpx.ReadTimeout("", request=request)
        if path == "/server/gcode_store":
            count = int(request.url.params.get("count", 1000))
            return self._ok({"gcode_store": self.console[-count:]})
        if path == "/server/files/config/printer.cfg":
            if self.config_unreadable:
                return self._error(500, "read error")
            return httpx.Response(200, content=self._config_text().encode())
        if path.startswith("/server/files/logs/"):
            return httpx.Response(200, content=b"Starting Klippy...\n")

        if not self.klippy_connected:
            return self._error(503, "Klippy Host not connected")
        if path == "/printer/info":
            return self._ok({"state": self.klippy_state, "state_message": self.state_message})
        if path == "/printer/objects/list":
            return self._ok({"objects": sorted(self._objects())})
        if path == "/printer/objects/query":
            wanted = json.loads(request.content or b"{}").get("objects", {})
            # "If a requested printer object ... does not exist then the result
            # will be omitted from the response."
            known = self._objects()
            return self._ok({"eventtime": 1.0, "status": {k: known[k] for k in wanted if k in known}})
        if path == "/printer/gcode/script":
            return await self._script(request)
        if path == "/printer/print/start":
            self.print_state = "printing"
            self.scripts.append("PRINT " + request.url.params.get("filename", ""))
            return self._ok("ok")
        if path in {"/printer/restart", "/printer/firmware_restart"}:
            self._restart(keep_pending=False)
            return self._ok("ok")
        return self._ok({})

    @staticmethod
    def _ok(result: Any) -> httpx.Response:
        return httpx.Response(200, json={"result": result})

    @staticmethod
    def _error(code: int, message: str) -> httpx.Response:
        return httpx.Response(code, json={"error": {"code": code, "message": message}})

    async def _script(self, request: httpx.Request) -> httpx.Response:
        script = request.url.params.get("script", "")
        async with self._lock:
            if self.klippy_state != "ready":
                return self._error(400, self.state_message)
            for line in script.splitlines():
                try:
                    await self._run(line.strip())
                except GCodeError as error:
                    self._say(f"!! {error}", raw=True)
                    return self._error(400, str(error))
                if self._restarting:
                    # The process that would answer is the one being replaced.
                    raise httpx.RemoteProtocolError("Server disconnected", request=request)
        if any(word in script for word in self.drop_answers):
            raise httpx.ReadError("connection reset", request=request)
        return self._ok("ok")

    # --------------------------------------------------------------- objects
    def _objects(self) -> Dict[str, Any]:
        objects: Dict[str, Any] = {
            "webhooks": {"state": self.klippy_state, "state_message": self.state_message},
            "configfile": {
                "settings": self.settings,
                "config": {s: {k: str(v) for k, v in o.items()} for s, o in self.settings.items()},
                "save_config_pending": bool(self.pending),
                "save_config_pending_items": self.pending,
                "warnings": [],
            },
            "print_stats": {"state": self.print_state, "filename": ""},
            "toolhead": {
                "homed_axes": self.homed, "position": [*self.position, 0.0],
                "axis_minimum": [self.settings[f"stepper_{a}"]["position_min"] for a in "xyz"] + [0],
                "axis_maximum": [self.settings[f"stepper_{a}"]["position_max"] for a in "xyz"] + [0],
            },
            "extruder": {"temperature": self.nozzle, "target": self._heating() or self.nozzle_target},
            "heater_bed": {"temperature": 23.0, "target": self.bed_target},
            "gcode_move": {"homing_origin": [0.0, 0.0, self.gcode_offset, 0.0]},
            "idle_timeout": {"state": "Ready"},
            "manual_probe": {
                "is_active": self.manual is not None,
                **(self._manual_status() if self.manual else
                   {"z_position": None, "z_position_lower": None, "z_position_upper": None}),
            },
        }
        if "probe" in self.settings:
            objects["probe"] = {"name": "probe", "last_query": self.last_query, "last_z_result": 0.0}
        if "screws_tilt_adjust" in self.settings:
            objects["screws_tilt_adjust"] = {
                "error": False, "max_deviation": None, "results": self.screw_results}
        if "bed_screws" in self.settings:
            tool = self.bed_screws
            objects["bed_screws"] = {
                "is_active": tool is not None, "state": tool["state"] if tool else None,
                "current_screw": tool["current"] if tool else 0,
                "accepted_screws": tool["accepted"] if tool else 0,
            }
        if "bed_mesh" in self.settings:
            empty = {"profile_name": "", "mesh_min": [0, 0], "mesh_max": [0, 0],
                     "probed_matrix": [[]], "mesh_matrix": [[]]}
            objects["bed_mesh"] = {**empty, **(self.mesh or {}), "profiles": self.profiles}
        return objects

    def _heating(self) -> float:
        """A PID test whose answer was lost, still going for a few polls."""
        self.tuning_polls = max(0, self.tuning_polls - 1)
        return 210.0 if self.tuning_polls else 0.0

    def _manual_status(self) -> Dict[str, Any]:
        z, past = self.position[2], sorted(self.manual["past"])  # type: ignore[index]
        lower = [p for p in past if p < z - 1e-9]
        upper = [p for p in past if p > z + 1e-9]
        return {"z_position": z, "z_position_lower": lower[-1] if lower else None,
                "z_position_upper": upper[0] if upper else None}

    # ----------------------------------------------------------------- gcode
    def _say(self, text: str, *, raw: bool = False) -> None:
        self._clock += 0.01
        body = text if raw else "\n".join(f"// {line}" for line in text.split("\n"))
        self.console.append({"message": body, "time": self._clock, "type": "response"})

    async def _run(self, line: str) -> None:
        if not line:
            return
        word = line.split()[0].upper()
        self.scripts.append(line)
        self._clock += 0.01
        self.console.append({"message": line, "time": self._clock, "type": "command"})
        if word in {"G28", "PROBE_CALIBRATE", "SCREWS_TILT_CALCULATE", "BED_MESH_CALIBRATE",
                    "BED_SCREWS_ADJUST", "PROBE_ACCURACY", "PID_CALIBRATE"} and self.move_seconds:
            await asyncio.sleep(self.move_seconds)
        if word in self.errors:
            if word == "TESTZ":
                self.manual = None
            raise GCodeError(self.errors[word])
        handler = getattr(self, f"_do_{word.lower()}", None)
        if handler is not None:
            handler(line)

    @staticmethod
    def _param(line: str, key: str, default: Optional[str] = None) -> Optional[str]:
        match = re.search(rf"\b{key}=(\S+)", line, re.IGNORECASE)
        return match.group(1) if match else default

    def _need_home(self) -> None:
        if set("xyz") - set(self.homed):
            raise GCodeError("Must home axis first: "
                             f"{self.position[0]:.3f} {self.position[1]:.3f} {self.position[2]:.3f}")

    def _do_g28(self, line: str) -> None:
        if self.manual is not None:
            raise GCodeError("Already in a manual Z probe. Use ABORT to abort it.")
        axes = [a for a in "xyz" if re.search(rf"\b{a}", line[3:], re.IGNORECASE)] or list("xyz")
        self.homed = "".join(a for a in "xyz" if a in self.homed or a in axes)
        if "z" in axes:
            home = self.settings.get("safe_z_home", {}).get("home_xy_position", [0.0, 0.0])
            self.position = [home[0], home[1], 10.0]

    def _do_g1(self, line: str) -> None:
        for index, axis in enumerate("XYZ"):
            match = re.search(rf"{axis}(-?[\d.]+)", line)
            if match:
                self._need_home()
                value = float(match.group(1))
                self.position[index] = self.position[index] + value if self._relative else value

    _relative = False

    def _do_g91(self, _: str) -> None:
        self._saved_mode, self._relative = self._relative, True

    def _do_g90(self, _: str) -> None:
        self._relative = False

    def _do_restore_gcode_state(self, _: str) -> None:
        self._relative = False

    def _do_query_probe(self, _: str) -> None:
        if self.probe_triggered is None:
            raise GCodeError("Probe does not support QUERY_PROBE")
        self.last_query = self.probe_triggered
        self._say("probe: " + ("TRIGGERED" if self.probe_triggered else "open"))

    def _do_probe_calibrate(self, _: str) -> None:
        if self.manual is not None:
            raise GCodeError("Already in a manual Z probe. Use ABORT to abort it.")
        self._need_home()
        offset = self.settings["probe"]["z_offset"]
        self.position[2] = offset + 5.0
        self.manual = {"start": self.position[2], "past": [], "tool": "probe"}
        self._say("Starting manual Z probe. Use TESTZ to adjust position.\n"
                  "Finish with ACCEPT or ABORT command.")
        self._say(f"Z position: ?????? --> {self.position[2]:.3f} <-- ??????")

    def _do_testz(self, line: str) -> None:
        if self.manual is None:
            raise GCodeError('Unknown command:"TESTZ"')
        z = self.position[2]
        if z not in self.manual["past"]:
            self.manual["past"].append(z)
        target = z + float(self._param(line, "Z", "0") or 0)
        if target < self.settings["stepper_z"]["position_min"]:
            self.manual = None
            raise GCodeError(f"Move out of range: 160.000 160.000 {target:.3f} [0.000]")
        self.position[2] = round(round(target / self.z_resolution) * self.z_resolution, 6)
        self._say(f"Z position: ?????? --> {self.position[2]:.3f} <-- ??????")

    def _do_accept(self, _: str) -> None:
        if self.bed_screws is not None:
            self._screw_answer(adjusted=False)
            return
        if self.manual is None:
            raise GCodeError('Unknown command:"ACCEPT"')
        manual, self.manual = self.manual, None
        if self.position[2] >= manual["start"]:
            self._say("Manual probe failed! Use TESTZ commands to position the\n"
                      "nozzle prior to running ACCEPT.")
            return
        # probe_calibrate_finalize: z_offset = offsets[2] - bed_z + ppos.bed_z
        value = self.settings["probe"]["z_offset"] - self.position[2]
        self.pending = {**self.pending, "probe": {"z_offset": f"{value:.3f}"}}
        self._say(f"probe: z_offset: {value:.3f}\n"
                  "The SAVE_CONFIG command will update the printer config file\n"
                  "with the above and restart the printer.")

    def _do_abort(self, _: str) -> None:
        if self.manual is None and self.bed_screws is None:
            raise GCodeError('Unknown command:"ABORT"')
        self.manual = self.bed_screws = None

    def _do_screws_tilt_calculate(self, _: str) -> None:
        self._need_home()
        block = self.settings["screws_tilt_adjust"]
        direction, size = block.get("screw_thread", "CW-M3").split("-")
        pitch = {"M3": 0.5, "M4": 0.7, "M5": 0.8, "M6": 1.0}[size]
        clockwise = direction == "CW"
        self._say("01:20 means 1 full turn and 20 minutes, CW=clockwise, CCW=counter-clockwise")
        self.screw_results = {}
        count = sum(1 for key in block if re.fullmatch(r"screw\d+", key))
        base = self.bed_at["screw1"]
        for i in range(1, count + 1):
            x, y = block[f"screw{i}"]
            name, z = block.get(f"screw{i}_name", f"screw at {x:.3f},{y:.3f}"), self.bed_at[f"screw{i}"]
            if i == 1:
                self._say(f"{name} (base) : x={x:.1f}, y={y:.1f}, z={z:.5f}")
                self.screw_results["screw1"] = {
                    "z": z, "sign": "CW" if clockwise else "CCW", "adjust": "00:00", "is_base": True}
                continue
            diff = base - z
            adjust = 0.0 if abs(diff) < 0.001 else diff / pitch
            sign = ("CW" if adjust >= 0 else "CCW") if clockwise else ("CCW" if adjust >= 0 else "CW")
            adjust = abs(adjust)
            full = math.trunc(adjust)
            minutes = round((adjust - full) * 60, 0)
            self._say(f"{name} : x={x:.1f}, y={y:.1f}, z={z:.5f} : adjust {sign} {full:02d}:{int(minutes):02d}")
            self.screw_results[f"screw{i}"] = {
                "z": z, "sign": sign, "adjust": f"{full:02d}:{int(minutes):02d}", "is_base": False}

    def _do_bed_screws_adjust(self, _: str) -> None:
        self._need_home()
        if self.bed_screws is not None:
            raise GCodeError("Already in bed_screws helper; use ABORT to exit")
        self.bed_screws = {"state": "adjust", "current": 0, "accepted": 0}

    def _do_adjusted(self, _: str) -> None:
        if self.bed_screws is None:
            raise GCodeError('Unknown command:"ADJUSTED"')
        self._screw_answer(adjusted=True)

    def _screw_answer(self, *, adjusted: bool) -> None:
        tool = self.bed_screws
        assert tool is not None
        total = sum(1 for k in self.settings["bed_screws"] if re.fullmatch(r"screw\d+", k))
        tool["accepted"] = 0 if adjusted else tool["accepted"] + 1
        if tool["current"] + 1 < total and tool["accepted"] < total:
            tool["current"] += 1
        elif tool["accepted"] < total:
            tool["current"] = 0
        else:
            self.bed_screws = None

    def _do_bed_mesh_calibrate(self, line: str) -> None:
        self._need_home()
        name = self._param(line, "PROFILE", "default") or "default"
        low, high = self.settings["bed_mesh"]["mesh_min"], self.settings["bed_mesh"]["mesh_max"]
        points = [list(row) for row in self.mesh_points]
        self.mesh = {"profile_name": name, "mesh_min": low, "mesh_max": high,
                     "probed_matrix": points, "mesh_matrix": points}
        params = {"min_x": low[0], "max_x": high[0], "min_y": low[1], "max_y": high[1],
                  "x_count": 3, "y_count": 3, "algo": "lagrange"}
        self.profiles = {**self.profiles, name: {"points": points, "mesh_params": params}}
        self.pending = {**self.pending, f"bed_mesh {name}": {"version": "1", "points": "..."}}

    def _do_bed_mesh_profile(self, line: str) -> None:
        load, remove = self._param(line, "LOAD"), self._param(line, "REMOVE")
        if load:
            if load not in self.profiles:
                raise GCodeError(f"bed_mesh: Unknown profile [{load}]")
            stored = self.profiles[load]
            params = stored["mesh_params"]
            self.mesh = {"profile_name": load, "mesh_min": [params["min_x"], params["min_y"]],
                         "mesh_max": [params["max_x"], params["max_y"]],
                         "probed_matrix": stored["points"], "mesh_matrix": stored["points"]}
        if remove:
            self.profiles = {k: v for k, v in self.profiles.items() if k != remove}
            self.pending = {**self.pending, f"bed_mesh {remove}": None}

    def _do_bed_mesh_clear(self, _: str) -> None:
        self.mesh = None

    def _do_set_gcode_offset(self, line: str) -> None:
        self.gcode_offset = round(self.gcode_offset + float(self._param(line, "Z_ADJUST", "0") or 0), 6)

    def _do_z_offset_apply_probe(self, _: str) -> None:
        value = self.settings["probe"]["z_offset"] - self.gcode_offset
        self.pending = {**self.pending, "probe": {"z_offset": f"{value:.3f}"}}

    def _do_pid_calibrate(self, line: str) -> None:
        # pid_calibrate.py: the option names keep their capitals, and the heater
        # is off again by the time the command answers.
        heater, target = self._param(line, "HEATER") or "", float(self._param(line, "TARGET") or 0)
        if target > self.settings[heater]["max_temp"]:
            raise GCodeError(f"Requested temperature ({target:.1f}) out of range")
        kp, ki, kd = self.tuned[heater]
        self.pending = {**self.pending, heater: {
            "control": "pid", "pid_Kp": f"{kp:.3f}", "pid_Ki": f"{ki:.3f}", "pid_Kd": f"{kd:.3f}"}}
        self._say(f"PID parameters: pid_Kp={kp:.3f} pid_Ki={ki:.3f} pid_Kd={kd:.3f}")

    def _do_save_config(self, _: str) -> None:
        if not self.lose_saves:
            for section, options in self.pending.items():
                if options is None:
                    self.autosave.pop(section, None)
                    continue
                self.autosave.setdefault(section, {}).update(options)
                if "z_offset" in options:
                    self.settings[section]["z_offset"] = float(options["z_offset"])
                if "pid_Kp" in options:
                    self.settings[section].update(
                        control="pid", pid_kp=float(options["pid_Kp"]),
                        pid_ki=float(options["pid_Ki"]), pid_kd=float(options["pid_Kd"]))
        else:
            self.profiles = {}
        self._restart(keep_pending=False)
        self._restarting = self.restart_polls

    # --------------------------------------------------------------- restart
    def _restart(self, *, keep_pending: bool) -> None:
        self.homed, self.manual, self.bed_screws, self.mesh = "", None, None, None
        self.gcode_offset = 0.0
        if not keep_pending:
            self.pending = {}
        self.klippy_state, self.state_message = "startup", "Printer is not ready"
        self.klippy_connected = False
        self._restarting = self.restart_polls

    def _tick_restart(self) -> None:
        if self._restarting:
            self._restarting -= 1
            if not self._restarting:
                self.klippy_connected, self.klippy_state = True, "ready"
                self.state_message = "Printer is ready"

    def _shutdown(self, message: str) -> None:
        self.klippy_state, self.state_message = "shutdown", message
        self.homed, self.manual, self.bed_screws = "", None, None

    def _config_text(self) -> str:
        lines: List[str] = []
        for section, options in self.settings.items():
            lines.append(f"[{section}]")
            for key, value in options.items():
                text = ", ".join(str(v) for v in value) if isinstance(value, list) else value
                lines.append(f"{key}: {text}")
            lines.append("")
        if self.autosave:
            lines.append("#*# <---------------------- SAVE_CONFIG ---------------------->")
            for section, options in self.autosave.items():
                lines.append(f"#*# [{section}]")
                lines += [f"#*# {k} = {v}" for k, v in options.items()]
        return "\n".join(lines)

    # --------------------------------------------------------------- queries
    def moves(self, word: str) -> int:
        return sum(1 for line in self.scripts if line.split()[0].upper() == word)
