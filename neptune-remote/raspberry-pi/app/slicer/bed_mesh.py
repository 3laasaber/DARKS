"""Make a sliced print use the bed's shape.

The files the Pi slices start with ``G28`` and go straight to the purge line.
Since 2023 Klipper no longer loads the ``default`` mesh by itself
(Config_Changes.md, 20230201), so a mesh somebody carefully measured and saved
reached none of those prints.

Two ways to fix it, chosen by the user, both done to the finished file:

* ``saved`` - load the stored mesh right after homing.
* ``adaptive`` - measure only the area this print covers, just before it.

``adaptive`` gives ``BED_MESH_CALIBRATE`` the area and the number of points
itself instead of using its ``ADAPTIVE=1``. That needs a Klipper from 2024, an
``[exclude_object]`` section and a slicer that labels its objects; spelling the
area out works on every Klipper with a ``[bed_mesh]``. The arithmetic is
Klipper's own (``set_adaptive_mesh`` in klippy/extras/bed_mesh.py).

Nothing here talks to the printer, and a file it cannot be sure about is left
exactly as the slicer wrote it.
"""

from __future__ import annotations

import math
import os
import re
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

from ..calibration import readings
from ..gcode.preview import _LAYER_MARKERS, _parse_move

MODES = ("off", "saved", "adaptive")

MARGIN_MM = 5.0
#: Three points a side need some distance between them to mean anything.
MIN_SIDE_MM = 30.0
#: Warm enough to be ready soon, too cool to ooze on the bed while probing.
STANDBY_C = 150
#: A start sequence longer than this is not one this understands.
MAX_HEADER_BYTES = 8 * 1024 * 1024

_HOME = re.compile(rb"^\s*G28\b(?P<axes>[^;]*)", re.I)
_WAIT_NOZZLE = re.compile(rb"^(\s*)M109\s+S(\d+(?:\.\d+)?)\s*(;.*)?$", re.I)
_MESH = re.compile(rb"^\s*BED_MESH_", re.I)

Pair = Tuple[float, float]


@dataclass(frozen=True)
class MeshPlan:
    """What the printer allows, read from it just before slicing ends."""

    mode: str
    profile: str = ""
    low: Pair = (0.0, 0.0)
    high: Pair = (0.0, 0.0)
    count: Tuple[int, int] = (3, 3)


@dataclass(frozen=True)
class MeshOutcome:
    mode: str
    applied: bool
    #: Why not, as a key the app explains; empty when it was applied.
    reason: str = ""
    area: Optional[Tuple[float, float, float, float]] = None
    points: Optional[Tuple[int, int]] = None

    def as_dict(self) -> Dict[str, Any]:
        return {
            "mode": self.mode, "applied": self.applied, "reason": self.reason,
            "area": list(self.area) if self.area else None,
            "points": list(self.points) if self.points else None,
        }


def _count(value: Any) -> Tuple[int, int]:
    if isinstance(value, str):
        value = [part for part in re.split(r"[,\s]+", value.strip()) if part]
    if isinstance(value, (list, tuple)) and value:
        numbers = [int(readings.number(part) or 3) for part in value]
        return numbers[0], numbers[1] if len(numbers) > 1 else numbers[0]
    single = readings.number(value)
    return (int(single), int(single)) if single else (3, 3)


def saved_profiles(bed_mesh: Dict[str, Any]) -> List[str]:
    """Stored meshes, the one to use first. Never a print's own."""
    names = [str(n) for n in (bed_mesh.get("profiles") or {}) if n != readings.PRINT_AREA_PROFILE]
    return sorted(names, key=lambda name: (name != "default", name))


def problem(mode: str, settings: Dict[str, Any], bed_mesh: Dict[str, Any]) -> str:
    """Why this printer cannot do ``mode``, or an empty string."""
    block = settings.get("bed_mesh")
    if mode == "off":
        return ""
    if not isinstance(block, dict):
        return "no_bed_mesh"
    if mode == "saved":
        return "" if saved_profiles(bed_mesh) else "no_saved_mesh"
    if readings.number(block.get("mesh_radius")) is not None:
        return "round_bed"
    if readings.pair(block.get("mesh_min")) is None or readings.pair(block.get("mesh_max")) is None:
        return "no_area"
    # An index into the full grid means a different point in a smaller one.
    index = readings.number(block.get("relative_reference_index"))
    if index is not None and index >= 0:
        return "reference_index"
    if readings.probe_section_name(settings, {}) is None:
        return "no_probe"
    return ""


def make_plan(mode: str, settings: Dict[str, Any], bed_mesh: Dict[str, Any]) -> MeshPlan:
    """Only for a mode :func:`problem` has nothing against."""
    if mode == "saved":
        return MeshPlan(mode=mode, profile=saved_profiles(bed_mesh)[0])
    block = settings["bed_mesh"]
    low, high = readings.pair(block["mesh_min"]), readings.pair(block["mesh_max"])
    assert low is not None and high is not None
    return MeshPlan(mode=mode, low=low, high=high, count=_count(block.get("probe_count")))


def area_for(
    bounds: Tuple[float, float, float, float], plan: MeshPlan
) -> Tuple[Pair, Pair, Tuple[int, int]]:
    """The part of the configured mesh this print needs, and how finely."""
    low, high, counts = [], [], []
    for axis in (0, 1):
        floor, ceiling = plan.low[axis], plan.high[axis]
        start = min(max(bounds[axis] - MARGIN_MM, floor), ceiling)
        end = max(min(bounds[axis + 2] + MARGIN_MM, ceiling), floor)
        side = min(MIN_SIDE_MM, ceiling - floor)
        if end - start < side:
            start = min(max((start + end - side) / 2, floor), ceiling - side)
            end = start + side
        low.append(round(start, 2))
        high.append(round(end, 2))
        counts.append(max(3, math.ceil(plan.count[axis] * (end - start) / (ceiling - floor))))
    # "Combination of 3 points on one axis with more than 6 on another is not
    # permitted."
    if max(counts) > 6:
        counts = [max(4, value) for value in counts]
    return (low[0], low[1]), (high[0], high[1]), (counts[0], counts[1])


def _scan(path: Path) -> Tuple[Optional[int], Optional[Tuple[float, float, float, float]]]:
    """Where the first layer starts, and the box around everything printed.

    The purge line is before the first layer marker and stays out of the box.
    """
    start: Optional[int] = None
    x = y = 0.0
    absolute = True
    box = [math.inf, math.inf, -math.inf, -math.inf]
    with path.open("rb") as handle:
        offset = 0
        for line in handle:
            length = len(line)
            stripped = line.lstrip()
            head = stripped[:4].upper()
            if head.startswith(b";"):
                if start is None and any(m.match(stripped) for m in _LAYER_MARKERS):
                    start = offset
            elif head.startswith(b"G90"):
                absolute = True
            elif head.startswith(b"G91"):
                absolute = False
            elif head[:3] in {b"G0 ", b"G1 ", b"G2 ", b"G3 "}:
                new_x, new_y, extruding = _parse_move(stripped)
                if new_x is not None:
                    x = new_x if absolute else x + new_x
                if new_y is not None:
                    y = new_y if absolute else y + new_y
                if extruding and start is not None and (new_x is not None or new_y is not None):
                    box = [min(box[0], x), min(box[1], y), max(box[2], x), max(box[3], y)]
            offset += length
    return start, (box[0], box[1], box[2], box[3]) if box[0] <= box[2] else None


def _rewrite(header: List[bytes], insert: List[str], *, probing: bool) -> Optional[List[bytes]]:
    """The start sequence with ``insert`` after homing, or None if it has none."""
    homes = [
        index for index, line in enumerate(header)
        if (match := _HOME.match(line))
        and (not match["axes"].strip() or b"Z" in match["axes"].upper())
    ]
    if not homes:
        return None
    at = homes[-1]
    before, waits = [], []
    for line in header[: at + 1]:
        wait = _WAIT_NOZZLE.match(line.rstrip(b"\r\n")) if probing else None
        if wait and float(wait[2]) > STANDBY_C:
            # Full heat waits until the probing is over: a hot nozzle drips on
            # the very spots about to be measured.
            waits.append(line if line.endswith(b"\n") else line + b"\n")
            before.append(f"M104 S{STANDBY_C}\n".encode())
        else:
            before.append(line)
    added = [f"{line}\n".encode() for line in insert]
    return before + added + waits + header[at + 1:]


def apply(path: Path, plan: MeshPlan) -> MeshOutcome:
    """Rewrite ``path`` so the print uses a mesh, or say why it was left alone."""
    path = Path(path)
    start, box = _scan(path)
    if start is None or start > MAX_HEADER_BYTES:
        return MeshOutcome(plan.mode, False, "no_layers")

    area = points = None
    if plan.mode == "saved":
        insert = [f"BED_MESH_PROFILE LOAD={plan.profile}"]
        ending: List[str] = []
    else:
        if box is None:
            return MeshOutcome(plan.mode, False, "no_layers")
        low, high, points = area_for(box, plan)
        area = (*low, *high)
        name = readings.PRINT_AREA_PROFILE
        insert = [
            f"BED_MESH_CALIBRATE PROFILE={name} MESH_MIN={low[0]:g},{low[1]:g} "
            f"MESH_MAX={high[0]:g},{high[1]:g} PROBE_COUNT={points[0]},{points[1]}",
            # Still in use after this; only the stored copy goes, so it cannot
            # be written to printer.cfg by some later SAVE_CONFIG.
            f"BED_MESH_PROFILE REMOVE={name}",
        ]
        # One part's corner of the bed says nothing about the next part's.
        ending = ["BED_MESH_CLEAR"]

    temporary = path.with_name(path.name + ".mesh.tmp")
    last = b"\n"
    try:
        with path.open("rb") as source:
            header = source.read(start).splitlines(keepends=True)
            if any(_MESH.match(line) for line in header):
                return MeshOutcome(plan.mode, False, "already")
            rewritten = _rewrite(
                header, ["; Neptune Remote: bed mesh for this print", *insert],
                probing=plan.mode == "adaptive",
            )
            if rewritten is None:
                # Homing happens inside a macro: only the macro can do this.
                return MeshOutcome(plan.mode, False, "macro_start")
            with temporary.open("wb") as target:
                target.writelines(rewritten)
                while chunk := source.read(1024 * 1024):
                    target.write(chunk)
                    last = chunk[-1:]
                if ending:
                    target.write((b"" if last == b"\n" else b"\n") + "\n".join(ending).encode() + b"\n")
        os.replace(temporary, path)
    except OSError:
        temporary.unlink(missing_ok=True)
        raise
    return MeshOutcome(plan.mode, True, "", area, points)
