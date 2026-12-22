"""Read calibration facts out of Klipper's own status objects.

Pure functions over the dictionaries Moonraker returns. Nothing here talks to
the printer, so every rule can be tested against payloads copied from Klipper's
documentation and source rather than against a printer.

Object fields used, all from https://www.klipper3d.org/Status_Reference.html:

* ``configfile``: ``settings``, ``save_config_pending``,
  ``save_config_pending_items``
* ``probe``: ``name``, ``last_query``
* ``manual_probe``: ``is_active``, ``z_position``, ``z_position_lower``,
  ``z_position_upper``
* ``screws_tilt_adjust``: ``results``
* ``bed_screws``: ``is_active``, ``state``, ``current_screw``,
  ``accepted_screws``
* ``bed_mesh``: ``profile_name``, ``mesh_min``, ``mesh_max``,
  ``probed_matrix``, ``mesh_matrix``, ``profiles``
"""

from __future__ import annotations

import re
from typing import Any, Dict, List, Optional, Sequence, Tuple

#: Config sections that can provide the automatic Z probe, most common first.
PROBE_SECTIONS = ("probe", "bltouch", "smart_effector", "load_cell_probe")
PROBE_SECTION_PREFIXES = ("probe_eddy_current ",)

#: "normally when all adjustments are below 6 minutes" - Klipper's
#: Manual_Level.md. Under this a knob is left alone.
SCREW_TOLERANCE_MINUTES = 6

#: Millimetres of travel per full turn, per screw_thread, exactly as in
#: klippy/extras/screws_tilt_adjust.py.
THREAD_PITCH = {"M3": 0.5, "M4": 0.7, "M5": 0.8, "M6": 1.0}


#: The mesh a print measures for itself. It describes one part's corner of the
#: bed, so it is never offered as a saved mesh and never worth saving.
PRINT_AREA_PROFILE = "print_area"

#: What PID_CALIBRATE may be asked for. ``margin`` is room under ``max_temp``
#: for the overshoot the test causes on purpose: reaching max_temp shuts
#: Klipper down.
TUNABLE_HEATERS = {
    "extruder": {"floor": 170, "ceiling": 250, "margin": 15, "typical": 210},
    "heater_bed": {"floor": 40, "ceiling": 100, "margin": 10, "typical": 60},
}
PID_TERMS = ("kp", "ki", "kd")


def number(value: Any) -> Optional[float]:
    if isinstance(value, bool) or value is None:
        return None
    if isinstance(value, (int, float)):
        return float(value)
    try:
        return float(str(value).strip())
    except ValueError:
        return None


def pair(value: Any) -> Optional[Tuple[float, float]]:
    """``[30, 30]`` from ``settings`` or ``"30, 30"`` from raw ``config``."""
    if isinstance(value, str):
        parts: Sequence[Any] = re.split(r"[,\s]+", value.strip())
    elif isinstance(value, (list, tuple)):
        parts = value
    else:
        return None
    numbers = [number(part) for part in parts[:2]]
    if len(numbers) < 2 or numbers[0] is None or numbers[1] is None:
        return None
    return numbers[0], numbers[1]


# ------------------------------------------------------------------------ probe
def probe_section_name(settings: Dict[str, Any], probe_status: Dict[str, Any]) -> Optional[str]:
    """The config section holding the probe's ``z_offset``."""
    reported = str(probe_status.get("name") or "")
    if reported and reported in settings:
        return reported
    for name in PROBE_SECTIONS:
        if name in settings:
            return name
    for name in settings:
        if name.startswith(PROBE_SECTION_PREFIXES):
            return name
    return None


def probe_offsets(settings: Dict[str, Any], section: Optional[str]) -> Dict[str, Optional[float]]:
    block = settings.get(section or "", {}) or {}
    return {axis: number(block.get(f"{axis}_offset")) for axis in ("x", "y", "z")}


def pending_items(configfile: Dict[str, Any]) -> Dict[str, Dict[str, str]]:
    """What ``SAVE_CONFIG`` would write, section -> option -> value.

    A section mapped to ``None`` is one Klipper will delete (a removed mesh
    profile); it is kept with an empty mapping so the review can say so.
    """
    raw = configfile.get("save_config_pending_items") or {}
    result: Dict[str, Dict[str, str]] = {}
    for section, options in raw.items():
        if options is None and str(section) == f"bed_mesh {PRINT_AREA_PROFILE}":
            continue  # measured by a print and thrown away again: nothing to say
        result[str(section)] = (
            {str(k): str(v) for k, v in options.items()} if isinstance(options, dict) else {}
        )
    return result


# ---------------------------------------------------------------------- heaters
def pid_terms(options: Any) -> Optional[Dict[str, float]]:
    """``{"kp", "ki", "kd"}`` from a config section or a pending save.

    ``settings`` lower-cases option names, ``save_config_pending_items`` keeps
    the ``pid_Kp`` Klipper wrote.
    """
    if not isinstance(options, dict):
        return None
    lowered = {str(key).lower(): value for key, value in options.items()}
    values = {term: number(lowered.get(f"pid_{term}")) for term in PID_TERMS}
    if any(value is None or value <= 0 for value in values.values()):
        return None
    return {term: float(value) for term, value in values.items() if value is not None}


def tunable_heaters(settings: Dict[str, Any]) -> List[Dict[str, Any]]:
    """The heaters this printer has, and what each may safely be tuned at.

    A heater whose ``max_temp`` cannot be read, or leaves no room above the
    lowest useful temperature, is left out rather than guessed at.
    """
    heaters: List[Dict[str, Any]] = []
    for name, limits in TUNABLE_HEATERS.items():
        block = settings.get(name)
        top = number((block or {}).get("max_temp"))
        if not isinstance(block, dict) or top is None:
            continue
        highest = int(min(limits["ceiling"], top - limits["margin"]))
        if highest < limits["floor"]:
            continue
        control = str(block.get("control") or "")
        heaters.append(
            {
                "id": name,
                "control": control,
                "pid": pid_terms(block) if control == "pid" else None,
                "min_target": limits["floor"],
                "max_target": highest,
                "target": min(limits["typical"], highest),
            }
        )
    return heaters


# ----------------------------------------------------------------------- screws
def thread_info(settings: Dict[str, Any]) -> Dict[str, Any]:
    raw = str((settings.get("screws_tilt_adjust") or {}).get("screw_thread") or "CW-M3").upper()
    direction, _, size = raw.partition("-")
    return {
        "name": raw,
        "size": size or "M3",
        "pitch_mm": THREAD_PITCH.get(size, 0.5),
        # "A clockwise rotation of the knob decreases the gap between the
        # nozzle and the bed" for CW threads - i.e. it raises the bed.
        "clockwise_raises_bed": direction != "CCW",
    }


def screw_layout(
    settings: Dict[str, Any], section: str = "screws_tilt_adjust"
) -> List[Dict[str, Any]]:
    """Every screw this printer's config defines, in Klipper's own order.

    ``x``/``y`` are where the *nozzle* goes. With ``screws_tilt_adjust`` that
    is the position that puts the **probe** over the screw, so the screw itself
    is offset by the probe's X/Y offset - which is what the picture of the bed
    has to use, or every screw is drawn a couple of centimetres out.
    """
    block = settings.get(section) or {}
    offsets = {"x": 0.0, "y": 0.0}
    if section == "screws_tilt_adjust":
        probe = probe_offsets(settings, probe_section_name(settings, {}))
        offsets = {"x": probe["x"] or 0.0, "y": probe["y"] or 0.0}

    screws: List[Dict[str, Any]] = []
    for index in range(1, 100):
        coordinate = pair(block.get(f"screw{index}"))
        if coordinate is None:
            break
        x, y = coordinate
        name = str(block.get(f"screw{index}_name") or "").strip()
        screws.append(
            {
                "id": f"screw{index}",
                "index": index,
                "name": name or f"screw at {x:.3f},{y:.3f}",
                "named": bool(name),
                "x": x,
                "y": y,
                "bed_x": round(x + offsets["x"], 3),
                "bed_y": round(y + offsets["y"], 3),
            }
        )
    return screws


def bed_bounds(settings: Dict[str, Any], toolhead: Dict[str, Any]) -> Dict[str, float]:
    """The travel area, from the machine itself: live limits, then the config."""
    low = toolhead.get("axis_minimum") or []
    high = toolhead.get("axis_maximum") or []
    bounds: Dict[str, float] = {}
    for index, axis in enumerate(("x", "y", "z")):
        block = settings.get(f"stepper_{axis}") or {}
        minimum = number(low[index]) if len(low) > index else None
        maximum = number(high[index]) if len(high) > index else None
        if minimum is None:
            minimum = number(block.get("position_min"))
        if maximum is None:
            maximum = number(block.get("position_max"))
        if maximum is not None:
            bounds[f"min_{axis}"] = minimum if minimum is not None else 0.0
            bounds[f"max_{axis}"] = maximum
    return bounds


def _minutes(millimetres: float, pitch: float) -> int:
    """Height as a turn of the knob, sixty minutes to the turn."""
    return int(round(abs(millimetres) / pitch * 60))


def screw_results(
    layout: List[Dict[str, Any]], results: Dict[str, Any], thread: Dict[str, Any]
) -> Optional[Dict[str, Any]]:
    """What ``screws_tilt_adjust.results`` measured, and which knobs to tighten.

    Klipper compares every screw with ``screw1``. When that corner is the high
    one it asks for all the others to be raised, which is done by *loosening*
    them, and on a bed that is far out they come off before it is level. So the
    heights are Klipper's and the reference is the **lowest** screw: every
    other knob is only ever tightened down to it, which is also what
    ``SCREWS_TILT_CALCULATE DIRECTION=`` does for one chosen direction.

    Returns ``None`` when Klipper has no results, which is not the same as a
    level bed and must never be shown as one.
    """
    if not results:
        return None

    heights: Dict[str, float] = {}
    for screw in layout:
        reading = results.get(screw["id"])
        z = number(reading.get("z")) if isinstance(reading, dict) else None
        if z is None:
            return None  # a screw Klipper did not measure: not a usable result
        heights[screw["id"]] = z

    pitch = thread["pitch_mm"]

    def furthest(reference: str) -> int:
        return max(_minutes(z - heights[reference], pitch) for z in heights.values())

    # Level by Klipper's own rule - "all adjustments are below 6 minutes" -
    # against whichever screw suits it best, not only against the lowest.
    base = min(heights, key=furthest)
    level = furthest(base) < SCREW_TOLERANCE_MINUTES
    if not level:
        base = min(heights, key=lambda name: heights[name])
    tighten, loosen = ("CCW", "CW") if thread["clockwise_raises_bed"] else ("CW", "CCW")

    screws: List[Dict[str, Any]] = []
    for screw in layout:
        delta = heights[screw["id"]] - heights[base]
        total_minutes = _minutes(delta, pitch)
        turns, minutes = divmod(total_minutes, 60)
        screws.append(
            {
                **screw,
                "z": heights[screw["id"]],
                # Positive: the bed is higher here than at the reference.
                "delta_mm": round(delta, 4),
                "is_base": screw["id"] == base,
                "direction": "" if total_minutes == 0 else tighten if delta > 0 else loosen,
                "full_turns": turns,
                "minutes": minutes,
                "total_minutes": total_minutes,
                "turns": round(total_minutes / 60.0, 3),
                "degrees": total_minutes * 6,
                "needs_turn": total_minutes >= SCREW_TOLERANCE_MINUTES,
            }
        )

    pending = [s for s in screws if s["needs_turn"]]
    worst = max(screws, key=lambda s: s["total_minutes"])
    return {
        "screws": screws,
        "level": level,
        "pending": len(pending),
        "spread_mm": round(max(heights.values()) - min(heights.values()), 4),
        "worst_id": worst["id"] if worst["needs_turn"] else None,
        "max_minutes": worst["total_minutes"],
        "tolerance_minutes": SCREW_TOLERANCE_MINUTES,
        "thread": thread,
    }


def compare_screws(
    previous: Optional[Dict[str, Any]], current: Dict[str, Any]
) -> Optional[Dict[str, Any]]:
    """Did the last round of turning help? Per screw, and overall."""
    if not previous:
        return None
    before = {s["id"]: s for s in previous.get("screws", [])}
    rows = []
    for screw in current["screws"]:
        old = before.get(screw["id"])
        if old is None or old["is_base"]:
            continue  # it was the one to leave alone
        rows.append(
            {
                "id": screw["id"],
                "before_minutes": old["total_minutes"],
                "after_minutes": screw["total_minutes"],
                "improved": screw["total_minutes"] < old["total_minutes"],
                # Tightened past the others: it is the low one now.
                "reversed": bool(screw["is_base"] and old["needs_turn"] and not current["level"]),
            }
        )
    return {
        "spread_before": previous.get("spread_mm"),
        "spread_after": current.get("spread_mm"),
        "screws": rows,
    }


# ------------------------------------------------------------------------- mesh
def _matrix(value: Any) -> List[List[float]]:
    rows: List[List[float]] = []
    for row in value or []:
        if not isinstance(row, (list, tuple)):
            return []
        numbers = [number(cell) for cell in row]
        if any(cell is None for cell in numbers):
            return []
        rows.append([float(cell) for cell in numbers if cell is not None])
    width = len(rows[0]) if rows else 0
    if not width or any(len(row) != width for row in rows):
        return []
    return rows


def mesh_summary(
    points: Any, mesh_min: Any, mesh_max: Any, *, profile: str = ""
) -> Optional[Dict[str, Any]]:
    """The measured points with where each one is and how far out the bed is.

    ``points`` is ``probed_matrix``: row 0 is the front (minimum Y), column 0
    the left (minimum X). These are the probed values themselves - the
    interpolated ``mesh_matrix`` would be drawing Klipper's guesses.
    """
    rows = _matrix(points)
    low, high = pair(mesh_min), pair(mesh_max)
    if not rows or low is None or high is None:
        return None

    flat = [
        (value, column, row)
        for row, line in enumerate(rows)
        for column, value in enumerate(line)
    ]
    lowest, highest = min(flat), max(flat)
    values = [value for value, _, _ in flat]
    mean = sum(values) / len(values)

    def place(column: int, row: int) -> Dict[str, float]:
        columns, count = len(rows[0]), len(rows)
        step_x = (high[0] - low[0]) / (columns - 1) if columns > 1 else 0.0
        step_y = (high[1] - low[1]) / (count - 1) if count > 1 else 0.0
        return {"x": round(low[0] + column * step_x, 2), "y": round(low[1] + row * step_y, 2)}

    return {
        "profile": profile,
        "points": rows,
        "columns": len(rows[0]),
        "rows": len(rows),
        "min_x": low[0], "min_y": low[1], "max_x": high[0], "max_y": high[1],
        "lowest": {"value": round(lowest[0], 4), **place(lowest[1], lowest[2])},
        "highest": {"value": round(highest[0], 4), **place(highest[1], highest[2])},
        "range_mm": round(highest[0] - lowest[0], 4),
        "mean_mm": round(mean, 4),
        "rms_mm": round((sum((v - mean) ** 2 for v in values) / len(values)) ** 0.5, 4),
    }


def active_mesh(status: Dict[str, Any]) -> Optional[Dict[str, Any]]:
    return mesh_summary(
        status.get("probed_matrix"),
        status.get("mesh_min"),
        status.get("mesh_max"),
        profile=str(status.get("profile_name") or ""),
    )


def mesh_profiles(status: Dict[str, Any]) -> List[Dict[str, Any]]:
    """Stored profiles, each with its own points so they can be compared."""
    active = str(status.get("profile_name") or "")
    entries: List[Dict[str, Any]] = []
    for name, value in sorted((status.get("profiles") or {}).items()):
        if str(name) == PRINT_AREA_PROFILE:
            continue
        params = value.get("mesh_params") or {} if isinstance(value, dict) else {}
        points = value.get("points") if isinstance(value, dict) else None
        summary = mesh_summary(
            points,
            [params.get("min_x"), params.get("min_y")],
            [params.get("max_x"), params.get("max_y")],
            profile=str(name),
        )
        entries.append({"name": str(name), "active": str(name) == active, "mesh": summary})
    return entries
