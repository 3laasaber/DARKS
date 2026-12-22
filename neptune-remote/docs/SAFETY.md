# The safety layer

Everything in this project that can move the printer goes through one place.

## The Safety Command Engine

`raspberry-pi/app/safety/engine.py`. Nothing else sends a movement command to
Klipper — not the routers, not the calibration wizards, not the AI assistant,
not the app. They all call `evaluate()` or `execute()`, which:

1. classifies the command,
2. checks the preconditions that class needs,
3. clamps coordinates to the **live `printer.cfg`**, never to hardcoded printer
   dimensions,
4. refuses, with a reason the UI can show.

When the engine cannot establish that a command is safe, it refuses. It never
assumes.

### The rules

| Command | What is checked |
| --- | --- |
| `G28`, `G28 Z` | **BLOCKED** when the probe is already triggered, and when its state could not be read — unknown is never treated as fine, and nothing overrides it |
| `G0/G1` | Axis must be homed; coordinates clamped to `position_min`/`position_max`; feedrate capped for diagnostic moves; refused while printing |
| `PROBE`, `PROBE_CALIBRATE` | Probe must exist, must not be triggered, printer must be homed |
| `TESTZ` | Only inside a calibration session, and only once the last move is confirmed finished. The app offers 0.01, 0.025, 0.05 and 0.1 mm, and larger steps only while the nozzle is still well clear; cumulative downward travel capped at 12 mm per session |
| `ACCEPT` / `ABORT` | Only inside a calibration session |
| `BED_MESH_CALIBRATE` | `[bed_mesh]` must exist; printer must be homed |
| `SCREWS_TILT_CALCULATE` | `[screws_tilt_adjust]` must exist; printer must be homed |
| `SAVE_CONFIG` | Refused unless a `printer.cfg` backup was written first and the new value was confirmed; the value is read back after the restart |
| `SHAPER_CALIBRATE`, `TEST_RESONANCES` | Blocked without a configured accelerometer |
| `M104/M140` | Absurd targets refused (>300 °C hotend, >130 °C bed) |
| Emergency stop | Never gated on anything. Uses Moonraker's own `/printer/emergency_stop`, and says "stopped" only when Klipper reports it |

`force` acknowledges a **warning**. It can never override a **block** — the
engine raises regardless, and nothing reaches the printer.

A sequence stops at the first refusal, which is what stops a later calibration
stage running after an earlier safety check failed.

### The audit log

Every decision is recorded — command, verdict, adjustments, whether it ran.
`GET /api/doctor/command/audit`.

## Why the live config, not the printer model

The Neptune 3 Plus profile in `app/klipper/validator.py` exists to *advise*: it
says "X position_max is 220 mm, but a Neptune 3 Plus is about 320 mm — is this
config from a different printer?" It never overrides what the config says.

Clamping always uses the live `printer.cfg`. If you have modified your machine,
the app follows your machine.

## Guided workflows

Z offset, bed screws, bed mesh and heater PID are calibration sessions, in
`app/calibration/engine.py`. One at a time, never during a print, each step
waiting for Klipper's own state to confirm the one before. A phone that locks,
loses Wi-Fi or quits comes back to the same session. If the connection to the
printer drops, nothing more is sent.

The heater test (`PID_CALIBRATE`) moves nothing, but Klipper takes no order
while it runs: an abort waits until it ends, and only the emergency stop cuts
the heat at once. The app says so before and during. Targets are capped below
the heater's own `max_temp`, and a heater whose limit cannot be read is not
offered.

`app/doctor/workflows.py` drives the rest:

| Workflow | Replaces remembering |
| --- | --- |
| Home safely | `QUERY_PROBE` → `G28 X Y` → `G28 Z` |
| Axis health test | conservative sweeps, then re-home and compare |
| Input shaper | `ACCELEROMETER_QUERY` → `SHAPER_CALIBRATE` → `SAVE_CONFIG` |

Level the screws **before** meshing, because a mesh cannot
compensate for a badly tilted bed.

## The three Z numbers

These get confused constantly, so the app keeps them apart and labels each:

* **Current Z coordinate** — where Klipper believes the nozzle is right now.
* **TESTZ nudges** — temporary, relative, and normally negative as you step down.
* **probe `z_offset`** — what `SAVE_CONFIG` stores. For an inductive or BLTouch
  probe this is normally **positive**: it is how far below the trigger point the
  nozzle sits.

A negative temporary nudge does not mean the saved offset will be negative. The
app shows the calculated value and asks before writing it.

## Screw clock notation

Klipper's `SCREWS_TILT_CALCULATE` reports one full turn per hour, so `00:21` is
21/60 = **0.35 of a turn**, and `01:12` is **1.2 turns**. The app states the
fraction rather than the clock alone, with a direction and a severity per screw,
and identifies the reference screw as the one never to turn.

Klipper compares every screw with `screw1`. When that corner is the high one, it
asks for the others to be raised, which means loosening them, and on a bed that
is far out they come off first. The app takes Klipper's measured heights and
uses the **lowest** screw as the reference, so every other knob is only
tightened. Klipper's console and Mainsail still show the `screw1` version, so
follow one or the other, not both.

## Lost position

Standard steppers are open loop. Klipper assumes a commanded move happened, and
nothing in the machine reports otherwise. **The app never pretends there is
position feedback.**

The Axis Health Test gathers indirect evidence: it moves each axis across its
travel at a conservative speed, re-homes, and compares. It reports "possible
skipped Y steps", never "Y lost 3.2 mm". Detecting it for certain needs hardware
that is not installed.
