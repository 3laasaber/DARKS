"""The calibration sessions against a printer that behaves like Klipper."""

from __future__ import annotations

import asyncio
import itertools
from typing import Any, Dict, Optional

import httpx
import pytest

from app.calibration import CalibrationEngine, CalibrationRefused
from app.calibration import readings
from app.config import MoonrakerConfig
from app.moonraker import MoonrakerClient

from .fake_klipper import NEPTUNE_SETTINGS, FakePrinter

_ids = itertools.count(1)


class Bench:
    """A printer, a client and an engine, with the phone's side of the talk."""

    def __init__(self, printer: Optional[FakePrinter] = None, **engine: Any) -> None:
        self.printer = printer or FakePrinter()
        self.client = MoonrakerClient(MoonrakerConfig(timeout_seconds=0.3))
        self.client._client = httpx.AsyncClient(
            transport=self.printer.transport(), base_url="http://moonraker")
        self.backups: list = []
        self.published: list = []
        self.state: Dict[str, Any] = {}
        self.external = ""

        async def backup(note: str) -> Optional[str]:
            if self.printer.config_unreadable:
                return None
            self.backups.append(note)
            return f"backup-{len(self.backups)}"

        async def publish(session: Dict[str, Any]) -> None:
            self.published.append(session)

        self.engine = CalibrationEngine(
            self.client, backup=backup, on_change=publish,
            load=lambda k, d: self.state.get(k, d), store=self.state.__setitem__,
            external_busy=lambda: self.external,
            poll_seconds=0.001, restart_timeout=engine.pop("restart_timeout", 2.0), **engine)

    async def do(self, action: str, *, settle: bool = True, **params: Any):
        session = self.engine.session
        await self.engine.act(
            session.id, action, revision=session.revision, request_id=f"request-{next(_ids)}",
            params={"supervised": True, **params}, wait=5.0 if settle else 0.0)
        return self.engine.session

    async def to_paper_test(self):
        await self.engine.start("z_offset")
        await self.do("home")
        return await self.do("probe")


@pytest.fixture()
def bench() -> Bench:
    return Bench()


async def refusal(awaitable) -> CalibrationRefused:
    with pytest.raises(CalibrationRefused) as caught:
        await awaitable
    return caught.value


# --------------------------------------------------------------------------- the bug
async def test_a_slow_g28_is_not_an_unreachable_moonraker():
    """The reported failure, reproduced: homing outlasts the request timeout.

    With the old client this raised "Moonraker unreachable at
    http://127.0.0.1:7125" while the toolhead was still moving.
    """
    bench = Bench(FakePrinter(move_seconds=0.8))       # timeout_seconds is 0.3
    await bench.engine.start("z_offset")
    session = await bench.do("home")
    assert session.error is None
    assert session.phase == "homed"
    assert bench.printer.moves("G28") == 1


async def test_a_second_tap_while_homing_does_not_queue_a_second_g28():
    bench = Bench(FakePrinter(move_seconds=0.3))
    session = await bench.engine.start("z_offset")
    await bench.do("home", settle=False)
    for _ in range(5):
        error = await refusal(bench.do("home", settle=False))
        assert error.key == "calib.busy"
    await bench.engine._task
    assert bench.printer.moves("G28") == 1
    assert session.phase == "homed"


async def test_a_resent_request_is_answered_and_not_run_again(bench: Bench):
    session = await bench.to_paper_test()
    arguments = dict(revision=session.revision, request_id="the-same-tap",
                     params={"delta": -0.1}, wait=5.0)
    await bench.engine.act(session.id, "move", **arguments)
    height = session.data["z_position"]
    await bench.engine.act(session.id, "move", **arguments)
    assert bench.printer.moves("TESTZ") == 1
    assert session.data["z_position"] == height


async def test_a_tap_on_a_stale_screen_is_refused(bench: Bench):
    session = await bench.to_paper_test()
    old = session.revision
    await bench.do("move", delta=-0.1)
    error = await refusal(bench.engine.act(
        session.id, "move", revision=old, request_id="stale-tap-1", params={"delta": -0.1}))
    assert error.key == "calib.stale"
    assert bench.printer.moves("TESTZ") == 1


# --------------------------------------------------------------------------- the probe
async def test_a_triggered_probe_blocks_before_anything_moves(bench: Bench):
    bench.printer.probe_triggered = True
    error = await refusal(bench.engine.start("z_offset"))
    assert error.key == "calib.check.probe_open"
    assert bench.printer.scripts == ["QUERY_PROBE"]
    assert bench.engine.session is None


async def test_an_unreadable_probe_is_not_treated_as_open(bench: Bench):
    bench.printer.probe_triggered = None
    assert (await refusal(bench.engine.start("screws"))).key == "calib.check.probe_open"


async def test_a_probe_that_sticks_after_starting_still_blocks_homing(bench: Bench):
    await bench.engine.start("z_offset")
    bench.printer.probe_triggered = True
    session = await bench.do("home")
    assert session.error["key"] == "calib.probe_triggered"
    assert bench.printer.moves("G28") == 0


async def test_nothing_moves_without_a_person_at_the_printer(bench: Bench):
    session = await bench.engine.start("z_offset")
    error = await refusal(bench.engine.act(
        session.id, "home", revision=session.revision, request_id="no-one-here", params={}))
    assert error.key == "calib.supervision_required"
    assert bench.printer.moves("G28") == 0


# --------------------------------------------------------------------------- homing
async def test_a_failed_g28_reports_klippers_own_reason(bench: Bench):
    bench.printer.errors["G28"] = "No trigger on probe after full movement"
    await bench.engine.start("z_offset")
    session = await bench.do("home")
    assert session.error == {"key": "calib.homing_failed",
                             "detail": "No trigger on probe after full movement"}
    assert session.phase == "prepare"
    assert "home" in session.actions()


async def test_homing_is_verified_not_assumed(bench: Bench):
    """A 200 from G28 with an axis still unhomed is not a homed printer."""
    bench.printer._do_g28 = lambda line: setattr(bench.printer, "homed", "xy")
    await bench.engine.start("z_offset")
    session = await bench.do("home")
    assert session.error["key"] == "calib.homing_incomplete"
    assert session.phase == "prepare"


async def test_a_lost_answer_says_so_and_does_not_retry(bench: Bench):
    bench.printer.drop_answers = {"G28"}
    await bench.engine.start("z_offset")
    session = await bench.do("home")
    assert session.error["key"] == "conn.outcome_unknown"
    assert bench.printer.moves("G28") == 1


# --------------------------------------------------------------------------- paper test
async def test_the_paper_test_shows_the_height_klipper_reports(bench: Bench):
    session = await bench.to_paper_test()
    assert session.phase == "adjust"
    assert session.data["z_position"] == pytest.approx(7.15)
    await bench.do("move", delta=-0.1)
    assert session.data["z_position"] == pytest.approx(7.05)
    assert session.data["last_move"]["actual"] == pytest.approx(-0.1)


async def test_the_reported_move_is_the_real_one_not_the_requested_one(bench: Bench):
    """0.01 mm on a 0.0125 mm stepper is either nothing or 0.0125."""
    bench.printer.z_resolution = 0.0125
    session = await bench.to_paper_test()
    await bench.do("move", delta=-0.01)
    assert session.data["last_move"]["actual"] == pytest.approx(-0.0125, abs=1e-6)
    bench.printer.z_resolution = 0.05
    bench.printer.position[2] = 6.0
    await bench.do("move", delta=-0.01)
    assert session.data["last_move"]["no_change"] is True


@pytest.mark.parametrize("size", [0.01, 0.025, 0.05, 0.1])
async def test_every_required_increment_works_both_ways(bench: Bench, size: float):
    session = await bench.to_paper_test()
    start = session.data["z_position"]
    await bench.do("move", delta=-size)
    assert session.data["z_position"] == pytest.approx(start - size, abs=0.0026)
    await bench.do("move", delta=size)
    assert session.data["z_position"] == pytest.approx(start, abs=0.0026)


@pytest.mark.parametrize("delta", [-2.0, -0.2, 0.0, 5.0, None, "down"])
async def test_steps_outside_the_list_are_refused(bench: Bench, delta: Any):
    await bench.to_paper_test()
    assert (await refusal(bench.do("move", delta=delta))).key == "calib.bad_step"
    assert bench.printer.moves("TESTZ") == 0


async def test_big_steps_stop_being_offered_near_the_bed(bench: Bench):
    session = await bench.to_paper_test()                       # 7.15 mm up
    for _ in range(4):
        await bench.do("move", delta=-1.0)                      # 3.15
    assert (await refusal(bench.do("move", delta=-1.0))).key == "calib.step_too_big_here"
    down = {s["size"]: s["down"] for s in session.data["steps"]}
    assert down[1.0] is False and down[0.5] is True and down[0.1] is True


async def test_the_floor_in_printer_cfg_is_respected_without_losing_the_session(bench: Bench):
    """Klipper refuses such a move and *ends* the manual probe. Ours does not
    send it, so the person keeps their place."""
    settings = {**NEPTUNE_SETTINGS, "stepper_z": {"position_min": 7.1, "position_max": 400.0}}
    bench = Bench(FakePrinter(settings))
    session = await bench.to_paper_test()
    assert (await refusal(bench.do("move", delta=-0.1))).key == "calib.below_min"
    assert session.phase == "adjust"
    assert bench.printer.manual is not None


async def test_downward_travel_is_capped(bench: Bench):
    session = await bench.to_paper_test()
    session.data["travel_down"] = 11.95
    assert (await refusal(bench.do("move", delta=-0.1))).key == "calib.travel_exhausted"
    await bench.do("move", delta=0.1)       # up is always fine


async def test_accept_before_lowering_is_refused_here_not_by_klipper(bench: Bench):
    await bench.to_paper_test()
    assert (await refusal(bench.do("accept"))).key == "calib.not_lowered"
    assert bench.printer.moves("ACCEPT") == 0


async def test_a_move_error_ends_the_test_and_says_so(bench: Bench):
    session = await bench.to_paper_test()
    bench.printer.errors["TESTZ"] = "Move out of range"
    await bench.do("move", delta=-0.1)
    assert session.error["key"] == "conn.rejected"
    assert session.phase == "homed"          # manual probe is gone; start it again


# --------------------------------------------------------------------------- saving
async def reach_review(bench: Bench):
    session = await bench.to_paper_test()
    for _ in range(4):
        await bench.do("move", delta=-1.0)
    for _ in range(3):
        await bench.do("move", delta=-0.5)
    for _ in range(16):
        await bench.do("move", delta=-0.1)   # 7.15 -> 0.05
    return await bench.do("accept")


async def test_review_shows_old_and_new_before_anything_is_written(bench: Bench):
    session = await reach_review(bench)
    review = session.data["review"]
    assert review["old"] == 2.150
    assert review["proposed"] == pytest.approx(2.100)
    assert review["change"] == pytest.approx(-0.05)
    assert bench.printer.moves("SAVE_CONFIG") == 0


async def test_saving_needs_the_exact_value_that_was_shown(bench: Bench):
    session = await reach_review(bench)
    assert (await refusal(bench.do("save"))).key == "calib.confirm_required"
    assert (await refusal(bench.do("save", confirm=True, expected="probe.z_offset=9.999"))
            ).key == "calib.confirm_required"
    assert bench.printer.moves("SAVE_CONFIG") == 0
    await bench.do("save", confirm=True, expected=session.data["confirm_token"])
    assert session.phase == "done", session.error


async def test_a_saved_offset_is_read_back_after_the_restart(bench: Bench):
    session = await reach_review(bench)
    await bench.do("save", confirm=True, expected=session.data["confirm_token"])
    assert session.data["verified"] is True
    assert session.data["loaded_value"] == pytest.approx(2.100)
    assert bench.backups and session.data["backup_id"] == "backup-1"
    assert "restarting" in {s["busy"] for s in bench.published}


async def test_a_save_that_does_not_stick_is_a_failure(bench: Bench):
    session = await reach_review(bench)
    bench.printer.lose_saves = True
    await bench.do("save", confirm=True, expected=session.data["confirm_token"])
    assert session.phase == "failed"
    assert session.error["key"] == "calib.not_persisted"
    assert "verified" not in session.data


async def test_no_backup_means_no_save(bench: Bench):
    session = await reach_review(bench)
    bench.printer.config_unreadable = True
    await bench.do("save", confirm=True, expected=session.data["confirm_token"])
    assert session.error["key"] == "calib.backup_failed"
    assert bench.printer.moves("SAVE_CONFIG") == 0
    assert session.phase == "review"         # nothing lost; try again


async def test_klipper_refusing_to_save_is_reported(bench: Bench):
    session = await reach_review(bench)
    bench.printer.errors["SAVE_CONFIG"] = (
        "SAVE_CONFIG section 'probe' option 'z_offset' conflicts with included value")
    await bench.do("save", confirm=True, expected=session.data["confirm_token"])
    assert session.error["key"] == "calib.save_rejected"
    assert "included value" in session.error["detail"]
    assert session.phase == "review"


async def test_klipper_that_never_comes_back_is_not_called_saved():
    bench = Bench(restart_timeout=0.05)
    session = await reach_review(bench)
    bench.printer.restart_polls = 10_000
    await bench.do("save", confirm=True, expected=session.data["confirm_token"])
    assert session.phase == "failed"
    assert session.error["key"] == "calib.restart_timeout"


async def test_a_value_changed_behind_our_back_is_not_saved(bench: Bench):
    session = await reach_review(bench)
    bench.printer.pending = {"probe": {"z_offset": "3.333"}}
    await bench.do("save", confirm=True, expected=session.data["confirm_token"])
    assert session.error["key"] == "calib.pending_changed"
    assert bench.printer.moves("SAVE_CONFIG") == 0


async def test_other_pending_changes_are_listed_because_they_are_saved_too(bench: Bench):
    bench.printer.pending = {"bed_mesh default": {"version": "1"}}
    session = await reach_review(bench)
    assert session.data["review"]["also_saved"] == ["bed_mesh default"]


async def test_discarding_says_the_value_is_still_in_memory(bench: Bench):
    session = await reach_review(bench)
    await bench.do("discard")
    assert session.phase == "done" and session.data["saved"] is False
    assert session.data["left_pending"] == ["probe"]
    assert bench.printer.moves("SAVE_CONFIG") == 0


# --------------------------------------------------------------------------- leaving
async def test_abort_closes_klippers_manual_probe(bench: Bench):
    session = await bench.to_paper_test()
    await bench.do("abort")
    assert session.phase == "aborted"
    assert bench.printer.manual is None
    assert not bench.engine.holds_printer
    await bench.engine.start("z_offset")
    assert (await bench.do("home")).phase == "homed"   # used to fail: "Already in a manual Z probe"


async def test_abort_during_a_move_waits_for_it_and_starts_nothing_else():
    bench = Bench(FakePrinter(move_seconds=0.2))
    session = await bench.engine.start("screws")
    await bench.do("measure", settle=False)
    await asyncio.sleep(0.05)
    await bench.do("abort", settle=False)
    assert session.abort_requested and not session.finished
    await bench.engine._task
    assert session.phase == "aborted"
    assert bench.printer.moves("SCREWS_TILT_CALCULATE") == 0


async def test_a_manual_probe_left_open_elsewhere_is_named_and_can_be_closed(bench: Bench):
    bench.printer.homed = "xyz"
    bench.printer._do_probe_calibrate("")
    assert (await refusal(bench.engine.start("z_offset"))).key == "calib.check.no_other_tool"
    assert await bench.engine.release_helper() is True
    await bench.engine.start("z_offset")


async def test_a_firmware_restart_ends_the_session_instead_of_pretending(bench: Bench):
    session = await bench.to_paper_test()
    await bench.engine.observe(online=True, klippy_state="shutdown")
    assert session.phase == "failed"
    assert session.error["key"] == "calib.interrupted"


async def test_losing_the_link_keeps_the_session_and_sends_nothing(bench: Bench):
    session = await bench.to_paper_test()
    sent = len(bench.printer.scripts)
    await bench.engine.observe(online=False, klippy_state="unknown")
    assert session.data["connection_lost"] is True and session.phase == "adjust"
    assert len(bench.printer.scripts) == sent
    await bench.engine.observe(online=True, klippy_state="ready")
    assert session.data["connection_lost"] is False


async def test_an_abort_typed_in_mainsail_is_noticed(bench: Bench):
    session = await bench.to_paper_test()
    bench.printer.manual = None
    await bench.engine.observe(online=True, klippy_state="ready")
    assert session.phase == "prepare"
    assert session.error["key"] == "calib.manual_probe_ended"


async def test_an_emergency_stop_mid_session_is_a_failure_not_a_retry(bench: Bench):
    session = await bench.to_paper_test()
    bench.printer._shutdown("Shutdown due to webhooks request")
    await bench.do("move", delta=-0.1)
    assert session.phase == "failed"
    assert session.error["key"] == "conn.klippy_shutdown"


# --------------------------------------------------------------------------- conflicts
@pytest.mark.parametrize("state", ["printing", "paused"])
async def test_no_calibration_while_a_print_is_loaded(bench: Bench, state: str):
    bench.printer.print_state = state
    for kind in ("z_offset", "screws", "mesh"):
        assert (await refusal(bench.engine.start(kind))).key == "calib.check.not_printing"
    assert not any(s != "QUERY_PROBE" for s in bench.printer.scripts)


async def test_a_print_started_elsewhere_stops_the_next_step(bench: Bench):
    session = await bench.engine.start("z_offset")
    bench.printer.print_state = "printing"
    await bench.do("home")
    assert session.error["key"] == "calib.check.not_printing"
    assert bench.printer.moves("G28") == 0


async def test_two_sessions_cannot_overlap_even_when_started_together(bench: Bench):
    results = await asyncio.gather(
        bench.engine.start("z_offset"), bench.engine.start("mesh"), return_exceptions=True)
    refused = [r for r in results if isinstance(r, CalibrationRefused)]
    assert len(refused) == 1 and refused[0].key == "calib.already_running"


async def test_another_job_of_ours_blocks_calibration(bench: Bench):
    bench.external = "eject"
    assert (await refusal(bench.engine.start("mesh"))).key == "calib.check.app_idle"


# --------------------------------------------------------------------------- readiness
async def test_each_broken_link_gets_its_own_answer(bench: Bench):
    async def first_failure() -> Dict[str, Any]:
        checks = (await bench.engine.readiness("z_offset"))["checks"]
        return next(c for c in checks if c["state"] == "fail")

    bench.printer.offline = True
    assert (await first_failure())["values"]["kind"] == "offline"
    bench.printer.offline, bench.printer.unauthorized = False, True
    assert (await first_failure())["values"]["kind"] == "unauthorized"
    bench.printer.unauthorized, bench.printer.klippy_connected = False, False
    assert (await first_failure())["id"] == "klipper"
    bench.printer.klippy_connected = True
    bench.printer._shutdown("MCU 'mcu' shutdown: Timer too close")
    failure = await first_failure()
    assert failure["values"] == {"state": "shutdown", "detail": "MCU 'mcu' shutdown: Timer too close"}


async def test_a_warm_nozzle_warns_but_does_not_block(bench: Bench):
    bench.printer.nozzle, bench.printer.nozzle_target = 210.0, 210.0
    ready = await bench.engine.readiness("z_offset")
    assert ready["ready"] is True
    assert next(c for c in ready["checks"] if c["id"] == "cold")["state"] == "warn"


@pytest.mark.parametrize("kind,section", [
    ("screws", "screws_tilt_adjust"), ("mesh", "bed_mesh"), ("bed_screws", "bed_screws")])
async def test_a_missing_section_is_named(kind: str, section: str):
    settings = {k: v for k, v in NEPTUNE_SETTINGS.items() if k != section}
    bench = Bench(FakePrinter(settings))
    error = await refusal(bench.engine.start(kind))
    assert error.key == "calib.check.section"
    failed = next(c for c in error.values["checks"] if c["id"] == "section")
    assert failed["values"]["section"] == section


# --------------------------------------------------------------------------- screws
async def test_every_screw_is_tightened_down_to_the_lowest_one(bench: Bench):
    bench.printer.bed_at.update(screw2=-0.35, screw3=0.07, screw4=-0.315, screw5=0.7, screw6=0.0)
    await bench.engine.start("screws")
    session = await bench.do("measure")
    assert session.error is None
    result = session.data["measurement"]
    by_id = {s["id"]: s for s in result["screws"]}
    assert len(by_id) == 6
    assert [s["id"] for s in result["screws"] if s["is_base"]] == ["screw2"]
    assert by_id["screw2"]["direction"] == "" and by_id["screw2"]["needs_turn"] is False
    # M4 is 0.7 mm a turn: 0.35 mm above the lowest is half a turn down.
    assert (by_id["screw1"]["direction"], by_id["screw1"]["total_minutes"]) == ("CCW", 30)
    assert by_id["screw1"]["degrees"] == 180
    assert (by_id["screw5"]["full_turns"], by_id["screw5"]["minutes"]) == (1, 30)
    # 3 minutes is inside Klipper's own "below 6 minutes" tolerance.
    assert by_id["screw4"]["total_minutes"] == 3 and by_id["screw4"]["needs_turn"] is False
    assert result["worst_id"] == "screw5" and result["level"] is False


async def test_a_high_first_screw_never_asks_for_the_others_to_be_loosened(bench: Bench):
    """Seen on the real printer: four knobs were loosened until they came off."""
    bench.printer.bed_at.update(
        screw1=0.0, screw2=0.0, screw3=-0.0933, screw4=-1.3067, screw5=-0.8167, screw6=-0.07)
    await bench.engine.start("screws")
    session = await bench.do("measure")
    # What Klipper itself says is "raise them".
    assert bench.printer.screw_results["screw4"]["sign"] == "CW"
    assert bench.printer.screw_results["screw4"]["adjust"] == "01:52"
    screws = session.data["measurement"]["screws"]
    assert {s["direction"] for s in screws if s["needs_turn"]} == {"CCW"}
    assert next(s["id"] for s in screws if s["is_base"]) == "screw4"
    # Doing exactly what it says levels the bed in one round.
    for screw in screws:
        bench.printer.bed_at[screw["id"]] -= screw["total_minutes"] / 60 * 0.7
    session = await bench.do("measure")
    assert session.data["measurement"]["level"] is True


@pytest.mark.parametrize("spread,level", [(0.12, True), (0.16, False)])
async def test_level_is_judged_from_the_middle_like_klipper_does(bench: Bench, spread: float, level: bool):
    """0.12 mm is five minutes either side of a middle screw: that is level."""
    half = spread / 2
    bench.printer.bed_at.update(screw1=0.0, screw2=half, screw3=-half, screw4=0.0, screw5=0.0, screw6=0.0)
    await bench.engine.start("screws")
    result = (await bench.do("measure")).data["measurement"]
    assert result["level"] is level
    assert (result["pending"] == 0) is level


def test_tightening_follows_the_configured_thread():
    settings = {**NEPTUNE_SETTINGS, "screws_tilt_adjust": {
        **NEPTUNE_SETTINGS["screws_tilt_adjust"], "screw_thread": "CCW-M4"}}
    layout = readings.screw_layout(settings)
    results = {s["id"]: {"z": 0.0 if s["index"] > 1 else 0.7} for s in layout}
    result = readings.screw_results(layout, results, readings.thread_info(settings))
    assert result["screws"][0]["direction"] == "CW"


async def test_the_picture_uses_where_the_screw_is_not_where_the_nozzle_goes(bench: Bench):
    session = await bench.engine.start("screws")
    first = session.data["layout"][0]
    assert (first["x"], first["y"]) == (58.0, 10.0)
    assert (first["bed_x"], first["bed_y"]) == (30.0, 30.0)     # + probe offset (-28, +20)


async def test_measuring_again_homes_first_and_compares(bench: Bench):
    bench.printer.bed_at["screw2"] = 0.35
    await bench.engine.start("screws")
    await bench.do("measure")
    bench.printer.bed_at["screw2"] = -0.14                     # tightened too far
    session = await bench.do("measure")
    assert bench.printer.moves("G28") == 2
    row = next(r for r in session.data["comparison"]["screws"] if r["id"] == "screw2")
    assert (row["before_minutes"], row["after_minutes"]) == (30, 0)
    assert row["improved"] is True and row["reversed"] is True
    assert len(session.data["history"]) == 2


async def test_no_results_is_not_a_level_bed(bench: Bench):
    bench.printer._do_screws_tilt_calculate = lambda line: None
    await bench.engine.start("screws")
    session = await bench.do("measure")
    assert session.error["key"] == "calib.no_screw_results"
    assert "measurement" not in session.data


async def test_a_probe_error_while_measuring_is_reported(bench: Bench):
    bench.printer.errors["SCREWS_TILT_CALCULATE"] = "Probe samples exceed samples_tolerance"
    await bench.engine.start("screws")
    session = await bench.do("measure")
    assert session.error == {"key": "calib.probing_failed",
                             "detail": "Probe samples exceed samples_tolerance"}


def test_counter_clockwise_threads_and_raw_config_strings_are_understood():
    settings = {"screws_tilt_adjust": {"screw1": "30, 30", "screw2": "200,30", "screw3": "115 200",
                                       "screw_thread": "CCW-M3"}}
    layout = readings.screw_layout(settings)
    assert [(s["x"], s["y"]) for s in layout] == [(30, 30), (200, 30), (115, 200)]
    assert layout[0]["named"] is False                       # no invented names
    thread = readings.thread_info(settings)
    assert thread["pitch_mm"] == 0.5 and thread["clockwise_raises_bed"] is False


async def test_a_partial_result_set_is_rejected():
    layout = readings.screw_layout(NEPTUNE_SETTINGS)
    assert readings.screw_results(layout, {"screw1": {"z": 0, "is_base": True}},
                                  readings.thread_info(NEPTUNE_SETTINGS)) is None


# --------------------------------------------------------------------------- bed_screws
async def test_the_manual_screw_tool_follows_klippers_screw():
    settings = {**NEPTUNE_SETTINGS, "bed_screws": {
        "screw1": [30, 30], "screw2": [270, 30], "screw3": [150, 280]}}
    bench = Bench(FakePrinter(settings))
    await bench.engine.start("bed_screws")
    assert (await refusal(bench.do("begin"))).key == "calib.offset_not_confirmed"
    session = await bench.do("begin", offset_trusted=True)
    assert session.data["current_screw"] == 0
    await bench.do("screw_adjusted")
    assert session.data["current_screw"] == 1
    for _ in range(3):
        await bench.do("screw_ok")
    assert session.phase == "done", (session.phase, session.data)
    assert bench.printer.bed_screws is None


# --------------------------------------------------------------------------- mesh
async def test_a_mesh_reports_real_extremes_and_where_they_are(bench: Bench):
    await bench.engine.start("mesh")
    session = await bench.do("measure", profile="pla")
    mesh = session.data["mesh"]
    assert (mesh["rows"], mesh["columns"]) == (3, 3)
    assert mesh["highest"] == {"value": 0.11, "x": 20.0, "y": 300.0}
    assert mesh["lowest"] == {"value": -0.03, "x": 290.0, "y": 20.0}
    assert mesh["range_mm"] == pytest.approx(0.14)
    assert bench.printer.moves("SAVE_CONFIG") == 0


async def test_a_mesh_is_saved_and_verified(bench: Bench):
    await bench.engine.start("mesh")
    session = await bench.do("measure", profile="pla")
    await bench.do("save", confirm=True, expected=session.data["confirm_token"])
    assert session.phase == "done", session.error
    assert session.data["verified"] is True


async def test_a_mesh_lost_in_the_restart_is_a_failure(bench: Bench):
    await bench.engine.start("mesh")
    session = await bench.do("measure")
    bench.printer.lose_saves = True
    await bench.do("save", confirm=True, expected=session.data["confirm_token"])
    assert session.error["key"] == "calib.not_persisted"


async def test_the_next_mesh_is_compared_with_the_last_one(bench: Bench):
    await bench.engine.start("mesh")
    await bench.do("measure")
    await bench.do("abort")
    session = await bench.engine.start("mesh")
    assert session.data["previous"]["range_mm"] == pytest.approx(0.14)


@pytest.mark.parametrize("name", ["a b", "x;G28", "", "è", "a" * 40, "x\nG1 Z-5"])
async def test_a_profile_name_cannot_carry_gcode(bench: Bench, name: str):
    await bench.engine.start("mesh")
    if name:
        assert (await refusal(bench.do("measure", profile=name))).key == "calib.bad_profile"
    assert (await refusal(bench.engine.mesh_profile("load", name))).key in {
        "calib.bad_profile", "calib.already_running"}
    assert bench.printer.moves("BED_MESH_CALIBRATE") == 0


async def test_profiles_load_clear_and_remove(bench: Bench):
    bench.printer.homed = "xyz"
    bench.printer._do_bed_mesh_calibrate("BED_MESH_CALIBRATE PROFILE=pla")
    assert (await bench.engine.mesh_profile("clear"))["active"] is None
    assert (await bench.engine.mesh_profile("load", "pla"))["active"]["profile"] == "pla"
    after = await bench.engine.mesh_profile("remove", "pla")
    assert after["profiles"] == [] and after["pending"] == ["bed_mesh pla"]
    assert (await refusal(bench.engine.mesh_profile("load", "pla"))).key == "calib.no_such_profile"


def test_an_empty_mesh_is_no_mesh():
    assert readings.active_mesh({"profile_name": "", "mesh_min": [0, 0], "mesh_max": [0, 0],
                                 "probed_matrix": [[]]}) is None


# --------------------------------------------------------------------------- live Z
async def test_live_z_works_during_a_print_and_never_touches_the_probe_offset(bench: Bench):
    bench.printer.homed, bench.printer.print_state = "xyz", "printing"
    state = await bench.engine.adjust_live_z(-0.025, request_id="live-tap-01")
    assert state["offset"] == pytest.approx(-0.025) and state["probe_offset"] == 2.150
    again = await bench.engine.adjust_live_z(-0.025, request_id="live-tap-01")
    assert again["offset"] == pytest.approx(-0.025)
    assert bench.printer.moves("SET_GCODE_OFFSET") == 1
    assert (await refusal(bench.engine.make_live_z_permanent())).key == "calib.check.not_printing"


async def test_live_z_is_bounded_and_needs_homing(bench: Bench):
    assert (await refusal(bench.engine.adjust_live_z(0.05, request_id="live-tap-02"))
            ).key == "calib.not_homed"
    bench.printer.homed, bench.printer.gcode_offset = "xyz", -0.95
    assert (await refusal(bench.engine.adjust_live_z(-0.1, request_id="live-tap-03"))
            ).key == "calib.live_limit"
    assert (await refusal(bench.engine.adjust_live_z(-0.5, request_id="live-tap-04"))
            ).key == "calib.bad_step"


async def test_making_live_z_permanent_goes_through_the_same_review(bench: Bench):
    bench.printer.homed, bench.printer.gcode_offset = "xyz", -0.05
    session = await bench.engine.make_live_z_permanent()
    assert session.phase == "review"
    assert session.data["review"]["proposed"] == pytest.approx(2.200)   # 2.150 - (-0.050)
    assert bench.printer.moves("SAVE_CONFIG") == 0
    await bench.do("save", confirm=True, expected=session.data["confirm_token"])
    assert session.data["verified"] is True


# --------------------------------------------------------------------------- heaters
def _pid(bench: Bench) -> Dict[str, Any]:
    return bench.printer.settings["extruder"]


async def tune(bench: Bench, heater: str = "extruder", target: Any = 210, **kw: Any):
    if not bench.engine.active:
        await bench.engine.start("pid")
    return await bench.do("tune", heater=heater, target=target, **kw)


async def test_tuning_shows_old_and_new_and_writes_nothing(bench: Bench):
    session = await tune(bench)
    assert session.phase == "review" and session.data["tuning"] is None
    row = session.data["tuned"][0]
    assert row["old"] == {"kp": 22.2, "ki": 1.08, "kd": 114.0}
    assert row["new"] == {"kp": 24.512, "ki": 1.311, "kd": 114.581}
    assert bench.printer.moves("SAVE_CONFIG") == 0 and _pid(bench)["pid_kp"] == 22.2
    # Heat only: this must not home or move anything.
    assert not any(bench.printer.moves(word) for word in ("G28", "G1", "PROBE_CALIBRATE"))


async def test_no_heat_without_a_person_at_the_printer(bench: Bench):
    session = await bench.engine.start("pid")
    error = await refusal(bench.engine.act(
        session.id, "tune", revision=session.revision, request_id="request-pid-1",
        params={"heater": "extruder", "target": 210}))
    assert error.key == "calib.supervision_required" and bench.printer.moves("PID_CALIBRATE") == 0


@pytest.mark.parametrize("heater, target", [
    ("extruder", 260), ("extruder", 100), ("extruder", None), ("heater_bed", 110),
    ("chamber", 60), ("extruder TARGET=300", 210), (None, 210),
])
async def test_only_known_heaters_and_safe_targets(bench: Bench, heater: Any, target: Any):
    await bench.engine.start("pid")
    assert (await refusal(bench.do("tune", heater=heater, target=target))).key == "calib.bad_target"
    assert bench.printer.moves("PID_CALIBRATE") == 0


async def test_the_limit_leaves_room_below_this_printers_max_temp():
    settings = {**NEPTUNE_SETTINGS, "extruder": {**NEPTUNE_SETTINGS["extruder"], "max_temp": 245.0}}
    bench = Bench(FakePrinter(settings))
    heaters = {h["id"]: h for h in (await bench.engine.readiness("pid"))["heaters"]}
    assert heaters["extruder"]["max_target"] == 230 and heaters["heater_bed"]["max_target"] == 100
    assert heaters["heater_bed"]["pid"] is None and heaters["heater_bed"]["control"] == "watermark"


async def test_both_heaters_are_saved_with_one_restart(bench: Bench):
    await tune(bench)
    session = await tune(bench, "heater_bed", 60)
    assert [row["id"] for row in session.data["tuned"]] == ["extruder", "heater_bed"]
    assert (await refusal(bench.do("save", confirm=True, expected="old"))).key == "calib.confirm_required"
    session = await bench.do("save", confirm=True, expected=session.data["confirm_token"])
    assert session.phase == "done" and session.data["verified"] is True
    assert bench.printer.moves("SAVE_CONFIG") == 1 and len(bench.backups) == 1
    assert _pid(bench)["pid_kp"] == 24.512
    assert bench.printer.settings["heater_bed"]["control"] == "pid"


async def test_pid_values_that_do_not_stick_are_a_failure(bench: Bench):
    session = await tune(bench)
    bench.printer.lose_saves = True
    session = await bench.do("save", confirm=True, expected=session.data["confirm_token"])
    assert session.phase == "failed" and session.error["key"] == "calib.not_persisted"


async def test_pid_values_changed_behind_our_back_are_not_saved(bench: Bench):
    session = await tune(bench)
    bench.printer.pending = {"extruder": {
        "control": "pid", "pid_Kp": "9.000", "pid_Ki": "1.000", "pid_Kd": "9.000"}}
    session = await bench.do("save", confirm=True, expected=session.data["confirm_token"])
    assert session.error["key"] == "calib.pending_changed" and bench.printer.moves("SAVE_CONFIG") == 0


async def test_a_lost_answer_watches_the_heater_and_never_tunes_twice(bench: Bench):
    bench.printer.drop_answers = {"PID_CALIBRATE"}
    bench.printer.tuning_polls = 6
    session = await tune(bench)
    assert session.phase == "review" and bench.printer.moves("PID_CALIBRATE") == 1
    assert bench.printer.tuning_polls == 0


async def test_an_old_result_is_not_mistaken_for_a_lost_new_one(bench: Bench):
    await tune(bench)
    bench.printer.drop_answers = {"PID_CALIBRATE"}
    session = await tune(bench)
    assert session.error["key"] == "calib.no_pid_result"


async def test_klippers_reason_for_a_failed_test_is_shown(bench: Bench):
    bench.printer.errors["PID_CALIBRATE"] = "pid_calibrate interrupted"
    session = await tune(bench)
    assert session.phase == "prepare" and session.data["tuning"] is None
    assert session.error == {"key": "calib.tuning_failed", "detail": "pid_calibrate interrupted"}


async def test_an_emergency_stop_during_the_test_ends_the_session():
    bench = Bench(FakePrinter(move_seconds=0.05))
    await bench.engine.start("pid")
    await bench.do("tune", heater="extruder", target=210, settle=False)
    assert bench.engine.session.busy == "tuning" and bench.engine.holds_printer
    bench.printer._shutdown("Shutdown due to webhooks request")
    bench.printer.errors["PID_CALIBRATE"] = "Shutdown due to webhooks request"
    await bench.engine._task
    assert bench.engine.session.phase == "failed"


async def test_aborting_a_test_says_what_stays_in_memory():
    bench = Bench(FakePrinter(move_seconds=0.05))
    await bench.engine.start("pid")
    await bench.do("tune", heater="extruder", target=210, settle=False)
    await bench.do("abort")
    assert bench.engine.session.abort_requested
    await bench.engine._task
    session = bench.engine.session
    assert session.phase == "aborted" and session.data["left_pending"] == ["extruder"]


async def test_tuning_warns_when_the_nozzle_is_on_the_bed_and_refuses_while_printing(bench: Bench):
    bench.printer.homed, bench.printer.position = "xyz", [100.0, 100.0, 0.2]
    ready = await bench.engine.readiness("pid")
    assert ready["ready"] and {c["id"]: c["state"] for c in ready["checks"]}["nozzle_clear"] == "warn"
    # No probe is needed to heat something.
    assert "probe_open" not in {c["id"] for c in ready["checks"]}
    bench.printer.print_state = "printing"
    assert (await refusal(bench.engine.start("pid"))).key == "calib.check.not_printing"
