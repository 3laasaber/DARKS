"""Keep printer control off the public internet, whatever the router does.

The service binds to every interface so the phone can reach it over Wi-Fi and
Tailscale. That also means one forwarded port, or a Pi with a public IPv6
address, would hand strangers a machine with a 300 degree heater. Documentation
saying "do not expose this" is not a control; this is.

Two checks, both before any route runs:

* **Who is calling.** Only loopback, private LAN, link-local, IPv6 unique-local
  and Tailscale (100.64.0.0/10) addresses, unless ``server.allow_public`` is
  explicitly turned on *and* an API token is set.
* **What is calling.** A browser attaches ``Origin``. A web page the user
  happens to have open must not be able to move the printer by posting to a LAN
  address, so an unknown origin may not send anything that changes state. The
  iPhone app sends no ``Origin`` and is unaffected.
"""

from __future__ import annotations

import ipaddress
import logging
from typing import Any, List, Optional
from urllib.parse import urlparse

from .config import AppConfig

log = logging.getLogger("neptune.guard")

_TAILSCALE = ipaddress.ip_network("100.64.0.0/10")
_SAFE_METHODS = {"GET", "HEAD", "OPTIONS"}


def is_trusted_network(host: Optional[str]) -> bool:
    if not host:
        return True
    try:
        address = ipaddress.ip_address(host.split("%", 1)[0])
    except ValueError:
        return True  # a unix socket or the test client; never a remote peer
    mapped = getattr(address, "ipv4_mapped", None)
    if mapped is not None:
        address = mapped
    if address.is_loopback or address.is_link_local:
        return True
    if address.version == 4 and address in _TAILSCALE:
        return True
    return address.is_private and not address.is_unspecified


def effective_origins(config: AppConfig) -> List[str]:
    """``*`` is only honoured together with a token.

    Without one, "any website may call this" and "no password" combine into
    "any website may heat the nozzle".
    """
    origins = [o.rstrip("/") for o in config.server.cors_origins if o.strip()]
    if "*" in origins and not config.server.auth_required:
        return [o for o in origins if o != "*"]
    return origins


class NetworkGuard:
    def __init__(self, app: Any, config: AppConfig) -> None:
        self.app = app
        self.config = config
        self._reported: set[str] = set()

    async def __call__(self, scope: Any, receive: Any, send: Any) -> None:
        if scope["type"] not in {"http", "websocket"}:
            await self.app(scope, receive, send)
            return
        client = scope.get("client")
        host = client[0] if client else None
        server = self.config.server
        if not is_trusted_network(host) and not (server.allow_public and server.auth_required):
            if host not in self._reported and len(self._reported) < 200:
                self._reported.add(str(host))
                log.warning("Refused a request from public address %s", host)
            await self._refuse(scope, send, "public_network")
            return
        if not self._origin_allowed(scope):
            await self._refuse(scope, send, "origin")
            return
        await self.app(scope, receive, send)

    def _origin_allowed(self, scope: Any) -> bool:
        if scope["type"] == "http" and scope.get("method") in _SAFE_METHODS:
            return True
        headers = {k.lower(): v.decode("latin-1") for k, v in scope.get("headers") or []}
        origin = headers.get(b"origin", "").rstrip("/")
        if not origin:
            return True
        allowed = effective_origins(self.config)
        if "*" in allowed or origin in allowed:
            return True
        # The service's own /docs page.
        return bool(headers.get(b"host")) and urlparse(origin).netloc == headers.get(b"host")

    @staticmethod
    async def _refuse(scope: Any, send: Any, reason: str) -> None:
        if scope["type"] == "websocket":
            await send({"type": "websocket.close", "code": 1008, "reason": reason})
            return
        body = (
            b'{"detail": {"key": "conn.' + reason.encode() + b'", '
            b'"message": "This service only answers the local network and Tailscale."}}'
        )
        await send({"type": "http.response.start", "status": 403,
                    "headers": [(b"content-type", b"application/json"),
                                (b"content-length", str(len(body)).encode())]})
        await send({"type": "http.response.body", "body": body})
