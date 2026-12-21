"""Naming the broken link, proving an emergency stop, and staying off the internet."""

from __future__ import annotations

from pathlib import Path

import httpx
import pytest
from fastapi.testclient import TestClient

from app.config import AppConfig, MoonrakerConfig
from app.connection import configured_port, diagnose
from app.emergency import emergency_stop
from app.main import create_app
from app.moonraker import MoonrakerClient
from app.network_guard import effective_origins, is_trusted_network

from .fake_klipper import FakePrinter


def client_for(printer: FakePrinter) -> MoonrakerClient:
    client = MoonrakerClient(MoonrakerConfig(timeout_seconds=0.3))
    client._client = httpx.AsyncClient(transport=printer.transport(), base_url="http://moonraker")
    return client


async def check(printer: FakePrinter, *, port=None, service="active", conf=7125, host="127.0.0.1"):
    async def tcp(_host, _port):
        return port

    async def state(_name):
        return service

    return await diagnose(MoonrakerConfig(host=host), client_for(printer), tcp_open=tcp,
                          service_state=state, conf_port=lambda: conf)


# ------------------------------------------------------------------ diagnosis
async def test_a_healthy_chain():
    report = await check(FakePrinter())
    assert report["ok"] is True and report["is_loopback"] is True
    assert [s["id"] for s in report["steps"]] == ["port", "moonraker", "klipper"]


@pytest.mark.parametrize("arguments,verdict", [
    ({"port": "refused", "service": "failed"}, "moonraker_stopped"),
    ({"port": "refused", "conf": 7126}, "wrong_port"),
    ({"port": "refused"}, "moonraker_refused"),
    ({"port": "timeout", "host": "192.168.1.9"}, "host_unreachable"),
])
async def test_a_closed_port_says_why(arguments, verdict):
    assert (await check(FakePrinter(), **arguments))["verdict"] == verdict


async def test_the_links_after_the_port():
    printer = FakePrinter()
    printer.unauthorized = True
    assert (await check(printer))["verdict"] == "unauthorized"
    printer.unauthorized, printer.klippy_connected = False, False
    assert (await check(printer))["verdict"] == "klipper_disconnected"
    printer.klippy_connected = True
    printer._shutdown("Lost communication with MCU 'mcu'")
    report = await check(printer)
    assert report["verdict"] == "klipper_shutdown"
    assert report["steps"][-1]["values"]["detail"] == "Lost communication with MCU 'mcu'"
    printer.klippy_state = "startup"
    assert (await check(printer))["verdict"] == "klipper_starting"
    printer.klippy_state = "error"
    assert (await check(printer))["verdict"] == "klipper_error"


async def test_something_else_on_the_port():
    client = MoonrakerClient(MoonrakerConfig())
    client._client = httpx.AsyncClient(
        transport=httpx.MockTransport(lambda r: httpx.Response(200, json={"hello": 1})),
        base_url="http://moonraker")

    async def open_port(*_):
        return None

    assert (await diagnose(MoonrakerConfig(), client, tcp_open=open_port))["verdict"] == "not_moonraker"


def test_the_port_is_read_from_the_server_section(tmp_path: Path):
    path = tmp_path / "moonraker.conf"
    path.write_text("[mqtt]\nport: 1883\n[server]\nhost: 0.0.0.0\nport: 7130\n")
    assert configured_port((str(path),)) == 7130
    assert configured_port((str(tmp_path / "missing"),)) is None


# ------------------------------------------------------------------ emergency stop
async def test_a_stop_is_stopped_only_when_klipper_says_shutdown():
    printer = FakePrinter()
    result = await emergency_stop(client_for(printer), confirm_seconds=0.5, interval=0.01)
    assert result["outcome"] == "stopped"
    assert printer.requests[0] == "POST /printer/emergency_stop"      # not a queued M112
    assert printer.scripts == []


async def test_an_unanswered_stop_is_a_failure():
    printer = FakePrinter()
    printer.estop_works = False
    result = await emergency_stop(client_for(printer), confirm_seconds=0.05, interval=0.01)
    assert result["outcome"] == "failed" and result["kind"] == "outcome_unknown"
    printer.offline = True
    assert (await emergency_stop(client_for(printer), confirm_seconds=0.05, interval=0.01)
            )["outcome"] == "failed"


async def test_an_acknowledged_stop_that_is_not_seen_is_not_called_stopped():
    printer = FakePrinter()
    printer._shutdown = lambda message: None
    result = await emergency_stop(client_for(printer), confirm_seconds=0.05, interval=0.01)
    assert result["outcome"] == "acknowledged"


# ------------------------------------------------------------------ guard
@pytest.mark.parametrize("address,trusted", [
    ("127.0.0.1", True), ("::1", True), ("192.168.1.20", True), ("10.0.0.4", True),
    ("172.20.1.1", True), ("100.78.2.66", True), ("fd7a:115c:a1e0::1", True),
    ("fe80::1%wlan0", True), ("::ffff:192.168.1.5", True),
    ("8.8.8.8", False), ("100.128.0.1", False), ("2a00:1450:4009::1", False),
    ("::ffff:8.8.8.8", False), ("0.0.0.0", False),
])
def test_which_networks_are_trusted(address: str, trusted: bool):
    assert is_trusted_network(address) is trusted


@pytest.fixture()
def make(config: AppConfig):
    opened: list[TestClient] = []

    def build(address: str = "192.168.1.20", **server) -> TestClient:
        for key, value in server.items():
            setattr(config.server, key, value)
        client = TestClient(create_app(config), client=(address, 5000))
        client.__enter__()
        opened.append(client)
        return client

    yield build
    for client in opened:
        client.__exit__(None, None, None)


def test_a_public_address_is_refused_even_with_the_token(make):
    client = make("8.8.8.8", api_token="secret")
    response = client.get("/api/health", headers={"Authorization": "Bearer secret"})
    assert response.status_code == 403
    assert response.json()["detail"]["key"] == "conn.public_network"


def test_allow_public_does_nothing_without_a_token(make):
    assert make("8.8.8.8", allow_public=True).get("/api/health").status_code == 403


def test_lan_and_tailscale_are_served(make):
    assert make("192.168.1.20").get("/api/health").status_code == 200
    assert make("100.78.2.66").get("/api/health").status_code == 200


def test_a_web_page_cannot_move_the_printer(make):
    client = make()
    body = {"action": "emergency_stop"}
    response = client.post("/api/printer/action", json=body, headers={"Origin": "https://evil.example"})
    assert response.status_code == 403
    assert response.json()["detail"]["key"] == "conn.origin"
    # The service's own docs page, and an app with no Origin, are fine.
    for headers in ({"Origin": "http://testserver"}, {}):
        assert client.post("/api/calibration/session", json={"kind": "x"}, headers=headers).status_code != 403


def test_a_wildcard_origin_needs_a_token(config: AppConfig):
    config.server.cors_origins = ["*"]
    assert effective_origins(config) == []
    config.server.api_token = "secret"
    assert effective_origins(config) == ["*"]
