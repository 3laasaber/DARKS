"""The calibration endpoints through the real app and a realistic printer."""

from __future__ import annotations

import itertools
import time

import httpx
import pytest
from fastapi.testclient import TestClient

from app.config import AppConfig
from app.main import create_app

from .fake_klipper import FakePrinter

_ids = itertools.count(1)


class Phone:
    def __init__(self, app, printer: FakePrinter, http: TestClient) -> None:
        self.app, self.printer, self.http = app, printer, http

    @property
    def state(self):
        return self.app.state.services

    def start(self, kind: str) -> dict:
        response = self.http.post("/api/calibration/session", json={"kind": kind})
        assert response.status_code == 200, response.text
        return response.json()["session"]

    def tap(self, action: str, **params):
        session = self.session()
        return self.http.post("/api/calibration/session/action", json={
            "session_id": session["id"], "action": action, "revision": session["revision"],
            "request_id": f"phone-tap-{next(_ids)}", "params": {"supervised": True, **params}})

    def session(self) -> dict:
        return self.http.get("/api/calibration/session").json()["session"]

    def settled(self) -> dict:
        for _ in range(500):
            session = self.session()
            if not session["busy"]:
                return session
            time.sleep(0.01)
        raise AssertionError("still busy")


@pytest.fixture()
def phone(config: AppConfig):
    printer = FakePrinter()
    app = create_app(config)
    with TestClient(app) as http:
        state = app.state.services
        state.moonraker._client = httpx.AsyncClient(
            transport=printer.transport(), base_url="http://moonraker")
        state.calibration._poll = 0.01
        yield Phone(app, printer, http)


def test_z_offset_from_first_tap_to_verified_save(phone: Phone):
    ready = phone.http.get("/api/calibration/readiness", params={"kind": "z_offset"}).json()
    assert ready["ready"] is True and ready["probe"]["z_offset"] == 2.15
    phone.start("z_offset")
    phone.tap("home"); assert phone.settled()["phase"] == "homed"
    phone.tap("probe"); assert phone.settled()["phase"] == "adjust"
    for delta in [-1.0] * 4 + [-0.5] * 3 + [-0.1] * 16:
        assert phone.tap("move", delta=delta).status_code == 200
    phone.tap("accept")
    session = phone.settled()
    assert session["phase"] == "review"
    phone.tap("save", confirm=True, expected=session["data"]["confirm_token"])
    session = phone.settled()
    assert session["phase"] == "done", session["error"]
    assert session["data"]["verified"] is True
    # The backup is a real config version, taken before the write.
    versions = phone.http.get("/api/config/versions").json()["versions"]
    assert any(v["id"] == session["data"]["backup_id"] for v in versions)


def test_a_refusal_carries_a_key_the_app_can_translate(phone: Phone):
    phone.printer.probe_triggered = True
    response = phone.http.post("/api/calibration/session", json={"kind": "screws"})
    assert response.status_code == 409
    detail = response.json()["detail"]
    assert detail["key"] == "calib.check.probe_open"
    assert detail["values"]["checks"]


def test_the_phone_disappearing_changes_nothing(phone: Phone):
    """Start a slow move, drop the request, come back and read the result."""
    phone.printer.move_seconds = 0.3
    phone.start("screws")
    assert phone.tap("measure").status_code == 200
    session = phone.settled()                      # a different request entirely
    assert session["phase"] == "measured"
    assert len(session["data"]["measurement"]["screws"]) == 6


def test_nothing_else_may_use_the_printer_during_a_session(phone: Phone):
    phone.start("mesh")
    assert phone.http.post("/api/printer/command", json={"script": "G28"}).status_code == 409
    sneaky = phone.http.post("/api/printer/command", json={"script": "QUERY_PROBE\nG28"})
    assert sneaky.status_code == 409
    assert phone.http.post("/api/doctor/command/execute", json={"command": "G28"}).status_code == 409
    assert phone.http.post("/api/doctor/workflows/start", json={"kind": "safe_home"}).status_code == 409
    assert phone.http.post("/api/printer/action", json={"action": "start", "filename": "a.gcode"}).status_code >= 400
    assert not any(s != "QUERY_PROBE" for s in phone.printer.scripts)


def test_emergency_stop_reports_what_was_proved(phone: Phone):
    phone.start("mesh")
    assert phone.http.post("/api/printer/emergency-stop").json()["outcome"] == "stopped"


def test_a_failed_emergency_stop_never_looks_like_success(phone: Phone):
    phone.printer.offline = True
    assert phone.http.post("/api/printer/emergency-stop").json()["outcome"] == "failed"
    old = phone.http.post("/api/printer/action", json={"action": "emergency_stop"})
    assert old.status_code >= 500


def test_measuring_screws_updates_the_calibration_card(phone: Phone):
    phone.printer.bed_at["screw2"] = -0.35
    phone.start("screws")
    phone.tap("measure"); phone.settled()
    card = phone.http.get("/api/calibration/status").json()
    screws = next(i for i in card["items"] if i["id"] == "screws_tilt")
    assert screws["state"] == "missing" and "front right" in screws["detail_ar"]


def test_mesh_and_live_z_endpoints(phone: Phone):
    phone.printer.homed = "xyz"
    assert phone.http.get("/api/calibration/mesh").json()["configured"] is True
    body = {"delta": 0.05, "request_id": "live-tap-9"}
    assert phone.http.post("/api/calibration/live-z", json=body).json()["offset"] == 0.05
    assert phone.http.post("/api/calibration/live-z", json=body).json()["offset"] == 0.05
    assert phone.http.get("/api/calibration/live-z").json()["probe_offset"] == 2.15


def test_diagnose_answers_even_when_everything_is_down(phone: Phone):
    body = phone.http.get("/api/connection/diagnose").json()
    assert body["ok"] is False and body["verdict"]          # nothing listens on 7125 here
