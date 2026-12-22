"""One way to tell the phone what went wrong between the Pi and the printer."""

from __future__ import annotations

from fastapi import HTTPException

from .moonraker import FailureKind, MoonrakerError

_STATUS = {
    # 504: "sent, no answer" - the app must not offer a plain retry.
    FailureKind.OUTCOME_UNKNOWN: 504,
    FailureKind.REJECTED: 422,
    FailureKind.NOT_FOUND: 404,
}


def moonraker_http_error(error: MoonrakerError) -> HTTPException:
    """``detail.key`` names the failure; ``detail.message`` is Klipper's own text."""
    return HTTPException(
        status_code=_STATUS.get(error.kind, 502),
        detail={"key": f"conn.{error.kind}", "message": error.message, "kind": error.kind},
    )
