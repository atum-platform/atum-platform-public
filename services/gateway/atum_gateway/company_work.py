"""Company Work gateway admission class (Plan Rev 4 §7.3, 0646).

A third gateway header class beside the cloud controller and Mac-job classes.
It is checked before the human MAS bearer resolver in auth.py and again in the
pre-call hook in hooks.py, and never falls through to a human hold.

Only the SHA-256 digest of the 43-character run grant crosses the database
boundary. New company-work model calls require ATUM_COMPANY_WORK_ENABLED=true;
charging and settling an already-open run remains allowed even while the flag
is off (§10.2).
"""

from __future__ import annotations

import hashlib
import json
import logging
import os
import re
import uuid
from dataclasses import dataclass, field
from typing import Any

from fastapi import HTTPException, Request

COMPANY_WORK_CLASS_HEADER = "x-atum-company-work"
COMPANY_WORK_CLASS_VALUE = "1"
_TOKEN = re.compile(r"^[A-Za-z0-9_-]{43}$")
_FORBIDDEN_HEADERS = (
    "cookie",
    "origin",
    "x-atum-principal",
    "x-atum-controller",
    "x-atum-mac-job-signature",
    "x-atum-model-grant",
    "x-atum-agent",
)

log = logging.getLogger("atum.gateway")


@dataclass(frozen=True)
class CompanyWorkHeaders:
    grant: str = field(repr=False)


@dataclass(frozen=True)
class CompanyWorkReservation:
    reservation: str
    request_key: str
    payer: str
    ceiling: int
    remaining: int


def company_work_enabled() -> bool:
    return os.environ.get("ATUM_COMPANY_WORK_ENABLED") == "true"


def _digest(value: str) -> str:
    return hashlib.sha256(value.encode("ascii")).hexdigest()


def _json(value: Any) -> Any:
    return value if isinstance(value, dict) else json.loads(value)


def _deny_unauthorized() -> None:
    raise HTTPException(status_code=401, detail="atum_company_work_unauthorized")


def company_work_headers(
    request: Request,
    api_key: str | None = None,
) -> CompanyWorkHeaders | None:
    """Parse and strictly validate the Company Work gateway header class.

    A request with the company-work marker and any cookie, Origin,
    x-atum-principal, controller/Mac-job/Store header, or a token that is not a
    43-char base64url run grant is refused 401 before any hold.
    """
    headers = request.headers
    marker = headers.get(COMPANY_WORK_CLASS_HEADER)
    if marker is None:
        return None
    if marker != COMPANY_WORK_CLASS_VALUE:
        _deny_unauthorized()
    if any(headers.get(name) is not None for name in _FORBIDDEN_HEADERS):
        _deny_unauthorized()
    if any(str(name).lower().startswith("x-atum-store-") for name in headers.keys()):
        _deny_unauthorized()
    authorization = headers.get("authorization")
    if not authorization:
        _deny_unauthorized()
    matched = re.fullmatch(r"Bearer ([A-Za-z0-9_-]{43})", authorization)
    if matched is None:
        _deny_unauthorized()
    grant = matched.group(1)
    if not _TOKEN.fullmatch(grant):
        _deny_unauthorized()
    if api_key is not None and api_key not in (grant, authorization):
        _deny_unauthorized()
    return CompanyWorkHeaders(grant=grant)


class CompanyWorkReserveDenied(HTTPException):
    """A completed SQL decision whose run state must commit before the HTTP refusal."""


_RESERVE_DENIALS: dict[str, tuple[int, str]] = {
    "grant_superseded": (401, "grant_superseded"),
    "grant_unknown": (401, "atum_company_work_unauthorized"),
    "reservation_closed": (403, "reservation_closed"),
    "host_suspended": (403, "host_suspended"),
    "host_unavailable": (503, "host_unavailable"),
    "funding_unavailable": (402, "funding_unavailable"),
    "payer_stopped": (402, "payer_stopped"),
    "budget_exhausted": (402, "funding_unavailable"),
    "request_conflict": (409, "idempotency_conflict"),
}


async def reserve_company_work_call(
    conn: Any,
    headers: CompanyWorkHeaders,
    alias: str,
    ceiling: int,
    request_key: str,
) -> CompanyWorkReservation:
    """Live-check a Company Work run grant and allocate one bounded model call.

    Refuses new runs/calls with 403 `capability_off` while ATUM_COMPANY_WORK_ENABLED
    is off, and maps SQL `grant_superseded` to 401 `grant_superseded`.
    """
    if not company_work_enabled():
        raise HTTPException(status_code=403, detail="capability_off")
    if (
        not isinstance(alias, str)
        or not 1 <= len(alias) <= 200
        or not isinstance(request_key, str)
        or not 1 <= len(request_key) <= 200
        or isinstance(ceiling, bool)
        or not isinstance(ceiling, int)
        or ceiling <= 0
    ):
        raise HTTPException(status_code=400, detail="atum_company_work_invalid")

    row = await (
        await conn.execute(
            "select atum.company_work_model_reserve(%s, %s, %s, %s)",
            (_digest(headers.grant), request_key, alias, ceiling),
        )
    ).fetchone()
    try:
        result = _json(row[0] if row else None)
        if not isinstance(result, dict):
            raise ValueError
    except (TypeError, ValueError, json.JSONDecodeError):
        raise HTTPException(status_code=503, detail="unavailable") from None

    state = result.get("state")
    if state == "denied":
        reason = result.get("reason")
        status, detail = _RESERVE_DENIALS.get(str(reason), (503, "unavailable"))
        log.info(
            "company_work_model_refused reason=%s request_key=%s alias=%s",
            reason if reason in _RESERVE_DENIALS else "unknown",
            request_key,
            alias,
        )
        raise CompanyWorkReserveDenied(status_code=status, detail=detail)

    if state != "reserved":
        raise HTTPException(status_code=503, detail="unavailable")

    try:
        reservation = str(uuid.UUID(str(result["reservationId"])))
        payer = str(uuid.UUID(str(result["payer"])))
        returned_key = result["requestKey"]
        returned_ceiling = result["ceilingMicroProtons"]
        remaining = result["remainingMicroProtons"]
        if (
            returned_key != request_key
            or isinstance(returned_ceiling, bool)
            or returned_ceiling != ceiling
            or isinstance(remaining, bool)
            or not isinstance(remaining, int)
            or remaining < 0
        ):
            raise ValueError
    except (KeyError, TypeError, ValueError):
        raise HTTPException(status_code=503, detail="unavailable") from None

    return CompanyWorkReservation(
        reservation=reservation,
        request_key=request_key,
        payer=payer,
        ceiling=ceiling,
        remaining=remaining,
    )


async def charge_company_work_call(
    conn: Any,
    reservation: str,
    request_key: str,
    amount: int,
) -> None:
    """Charge an allocated Company Work model call under the run lock.

    Deliberately exempt from ATUM_COMPANY_WORK_ENABLED so an already-open run
    always settles cleanly even if the rollout flag is turned off mid-run (§10.2).
    """
    if (
        not isinstance(request_key, str)
        or not 1 <= len(request_key) <= 200
        or isinstance(amount, bool)
        or not isinstance(amount, int)
        or amount < 0
    ):
        raise HTTPException(status_code=503, detail="atum_company_work_accounting_unavailable")
    try:
        canonical_reservation = str(uuid.UUID(str(reservation)))
    except ValueError:
        raise HTTPException(status_code=503, detail="atum_company_work_accounting_unavailable") from None

    row = await (
        await conn.execute(
            "select atum.company_work_model_charge(%s::uuid, %s, %s)",
            (canonical_reservation, request_key, amount),
        )
    ).fetchone()
    try:
        result = _json(row[0] if row else None)
        if not isinstance(result, dict):
            raise ValueError
    except (TypeError, ValueError, json.JSONDecodeError):
        raise HTTPException(status_code=503, detail="atum_company_work_accounting_unavailable") from None

    if result.get("state") == "denied" and result.get("reason") == "reservation_closed":
        log.info(
            "company_work_model_charge code=reservation_closed reservation=%s request_key=%s amount=%d",
            canonical_reservation,
            request_key,
            amount,
        )
        return
    if result.get("state") != "charged":
        raise HTTPException(status_code=503, detail="atum_company_work_accounting_unavailable")
