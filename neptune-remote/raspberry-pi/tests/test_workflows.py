"""Guided calibration workflows.

The invariant every test here circles: a later stage never runs after an earlier
safety check failed.
"""

from __future__ import annotations

import asyncio

import pytest

from app.doctor.workflows import WORKFLOW_BUILDERS, WorkflowRunner, WorkflowState
from app.config import MoonrakerConfig
from app.klipper.model import parse_config
from app.moonraker import MoonrakerClient
from app.safety.engine import PrinterSafetyEngine, SafetyContext

CFG = """
[printer]
kinematics: cartesian
max_velocity: 300
max_accel: 3000
[stepper_x]
position_min: 0
position_max: 330
[stepper_y]
position_min: 0
position_max: 330
[stepper_z]
position_min: 0
position_max: 410
[probe]
z_offset: 2.1
[safe_z_home]
home_xy_position: 160, 160
[bed_mesh]
mesh_min: 30, 30
[screws_tilt_adjust]
screw1: 30, 30
"""


class FakeMoonraker(MoonrakerClient):
    """The real client with its transport replaced, so a method that does not
    exist on it cannot exist here either. The previous double invented
    ``recent_console`` and hid that the wizards never saw any output."""

    def __init__(self) -> None:
        super().__init__(MoonrakerConfig())
        self.sent: list[str] = []
        self.entries: list[dict] = []

    async def gcode_store(self, count: int = 100):
        return self.entries[-count:]


def make_runner(context: SafetyContext):
    moonraker = FakeMoonraker()

    def run(command: str) -> None:
        moonraker.sent.append(command)
        moonraker.entries.append(
            {"time": float(len(moonraker.sent)), "message": f"// ran {command}", "type": "response"})

    async def read_probe():
        run("QUERY_PROBE")
        return context.probe_triggered

    runner = WorkflowRunner(
        PrinterSafetyEngine(runner=run), moonraker, context_factory=lambda: context)
    runner.probe_reader = read_probe
    return runner, moonraker


def moved(moonraker: FakeMoonraker) -> list[str]:
    return [c for c in moonraker.sent if c != "QUERY_PROBE"]


@pytest.fixture()
def ready_context():
    return SafetyContext(
        klippy_ready=True,
        klippy_state="ready",
        homed_axes="xyz",
        probe_triggered=False,
        config=parse_config(CFG),
    )


# --------------------------------------------------------------------------- #
# Shape of the workflows
# --------------------------------------------------------------------------- #


def test_the_bed_calibrations_are_not_offered_here_any_more():
    """They are sessions in app.calibration; two paths would be two sets of rules."""
    assert set(WORKFLOW_BUILDERS) == {"safe_home", "axis_health", "input_shaper"}


def test_every_workflow_checks_the_probe_or_the_sensor_first():
    for kind, builder in WORKFLOW_BUILDERS.items():
        steps = builder(None) if kind == "axis_health" else builder()
        assert steps[0].id in {"probe_check", "detect"}, kind


def test_the_axis_health_test_stays_inside_the_configured_travel():
    from app.doctor.workflows import axis_health_workflow

    steps = axis_health_workflow(parse_config(CFG))
    commands = [c for s in steps for c in s.commands if c.startswith("G1")]
    assert commands
    for command in commands:
        for token in command.split():
            if token[0] in "XY":
                value = float(token[1:])
                assert 0 <= value <= 330, command


# --------------------------------------------------------------------------- #
# Running
# --------------------------------------------------------------------------- #


async def test_a_workflow_runs_step_by_step(ready_context):
    runner, moonraker = make_runner(ready_context)
    runner.start("safe_home")
    await runner.advance()
    assert moonraker.sent == ["QUERY_PROBE"]
    await runner.advance()
    assert moved(moonraker) == ["G28 X Y"]
    workflow = await runner.advance()
    assert moved(moonraker) == ["G28 X Y", "G28 Z"]
    assert workflow.state is WorkflowState.DONE
    assert workflow.progress == 1.0


@pytest.mark.parametrize("reading,word,key", [
    (True, "triggered", "calib.probe_triggered"),
    (None, "could not read", "calib.probe_unreadable")])
async def test_a_bad_probe_reading_stops_before_anything_moves(ready_context, reading, word, key):
    """The reading used to be thrown away and force=True went on to home."""
    ready_context.probe_triggered = reading
    runner, moonraker = make_runner(ready_context)
    runner.start("safe_home")
    workflow = await runner.advance(force=True)
    assert workflow.state is WorkflowState.FAILED
    assert word in workflow.message.lower()
    # The app translates the key; the English above is only its fallback.
    assert workflow.steps[0].as_dict()["message_key"] == key
    assert moved(moonraker) == []

    again = await runner.advance(force=True)
    assert again.state is WorkflowState.FAILED
    assert moved(moonraker) == []


async def test_a_probe_that_sticks_between_steps_blocks_homing_z(ready_context):
    runner, moonraker = make_runner(ready_context)
    runner.start("safe_home")
    await runner.advance()
    await runner.advance()
    ready_context.probe_triggered = True
    workflow = await runner.advance(force=True)
    assert workflow.state is WorkflowState.FAILED
    assert "G28 Z" not in moonraker.sent


async def test_a_second_tap_while_a_step_runs_is_refused(ready_context):
    runner, moonraker = make_runner(ready_context)
    started, release = asyncio.Event(), asyncio.Event()

    async def slow(command: str) -> None:
        moonraker.sent.append(command)
        started.set()
        await release.wait()

    runner.safety = PrinterSafetyEngine(runner=slow)
    runner.start("safe_home")
    await runner.advance()
    first = asyncio.create_task(runner.advance())
    await started.wait()
    with pytest.raises(RuntimeError, match="still running"):
        await runner.advance()
    release.set()
    await first
    assert moved(moonraker) == ["G28 X Y"]


async def test_only_one_workflow_runs_at_a_time(ready_context):
    runner, _ = make_runner(ready_context)
    runner.start("safe_home")
    with pytest.raises(RuntimeError, match="already running"):
        runner.start("axis_health", config=ready_context.config)


async def test_a_workflow_cannot_start_under_a_calibration(ready_context):
    runner, _ = make_runner(ready_context)
    runner.external_busy = lambda: "calibration"
    with pytest.raises(RuntimeError, match="in use"):
        runner.start("safe_home")


async def test_cancelling_frees_the_runner(ready_context):
    runner, _ = make_runner(ready_context)
    runner.start("safe_home")
    runner.cancel()
    assert runner.active.state is WorkflowState.CANCELLED
    runner.start("axis_health", config=ready_context.config)


async def test_a_step_keeps_only_its_own_console_output(ready_context):
    runner, moonraker = make_runner(ready_context)
    moonraker.entries.append({"time": 0.5, "message": "// from yesterday", "type": "response"})
    runner.start("safe_home")
    await runner.advance()
    workflow = await runner.advance()
    assert "ran G28 X Y" in workflow.steps[1].output
    assert "yesterday" not in workflow.steps[1].output


async def test_console_collection_failure_does_not_fail_the_workflow(ready_context):
    runner, moonraker = make_runner(ready_context)

    async def broken(count: int = 100):
        raise RuntimeError("moonraker went away")

    moonraker.gcode_store = broken
    runner.start("safe_home")
    assert (await runner.advance()).state is WorkflowState.RUNNING


def test_an_unknown_workflow_is_rejected(ready_context):
    runner, _ = make_runner(ready_context)
    with pytest.raises(ValueError, match="Unknown workflow"):
        runner.start("make_me_a_sandwich")


async def test_the_workflow_serialises_for_the_api(ready_context):
    runner, _ = make_runner(ready_context)
    runner.start("safe_home")
    await runner.advance()
    payload = runner.active.as_dict()
    assert payload["steps"][0]["state"] == "done"
    assert 0.0 < payload["progress"] < 1.0
