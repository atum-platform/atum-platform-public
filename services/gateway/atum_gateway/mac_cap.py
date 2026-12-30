"""The Matrix Mac daily-cap edge: the frozen agent claim and the diagnostic refusal.

The Matrix desktop sends one `X-Atum-Agent` header naming the agent a call runs for.  The
gateway already resolved the request's MAS bearer to a Matrix human principal; that principal
is the only owner authority.  This module parses the claim strictly (one value, a canonical
UUID, no browser cookie/origin) and never turns a missing or malformed claim into an
unattributed hold.  The SQL validates that the claimed agent belongs to the authenticated
owner (`atum.matrix_model_hold`).

A `daily_cap_exhausted` database refusal arrives with the 1.11 facts in the PostgreSQL DETAIL
field.  `daily_cap_body` keeps only the closed diagnostic shape and drops everything else.  The
gateway raises `HTTPException(403, detail="atum_daily_cap_exhausted")` and attaches that body as
the exception's `provider_specific_fields`.  LiteLLM 1.102.2 serializes the string detail into
the OpenAI-style `error.message` and merges the attached body into
`error.provider_specific_fields`, so the actual wire result (the exact fixture is
`tests/fixtures/mac_daily_cap_litellm_403.json`) is:

    HTTP/1.1 403
    {"error": {"message": "atum_daily_cap_exhausted", "type": "permission_error",
               "param": null, "code": "403",
               "provider_specific_fields": {
                 "error": "atum_daily_cap_exhausted", "retryable": false,
                 "details": {"reason": "daily_cap_exhausted",
                             "cap": {"dailyProtons": 200000,
                                     "timeZone": "Asia/Ho_Chi_Minh",
                                     "warningPercent": 80,
                                     "counts": "atum_billed_only"},
                             "spend": {"day": "2026-10-21",
                                       "usedProtons": 200123}}}}}

The app's Hermes classifier reads the closed code from `error.message` (it also accepts
`code`/`type`/`detail` or an error string).  The facts are diagnostics for the queued app worker
only; they are never a meter or a balance and are not rendered.  A malformed DETAIL still
produces the closed `error.message` and `provider_specific_fields.details.reason`; no raw
database text reaches the caller.  The gateway's own logs keep only the exception type, never
these numbers.
"""

from __future__ import annotations

import json
import re
import uuid
from datetime import date
from typing import Any

AGENT_HEADER = "x-atum-agent"
DAILY_CAP_CODE = "atum_daily_cap_exhausted"
_DAY = re.compile(r"^\d{4}-\d{2}-\d{2}$")


class AgentClaimError(ValueError):
    """A present but invalid agent claim.  The call is refused, never downgraded."""


def _header_values(headers: Any) -> list[Any]:
    getlist = getattr(headers, "getlist", None)
    if getlist is not None:
        try:
            return list(getlist(AGENT_HEADER))
        except Exception:
            pass
    value = getattr(headers, "get", lambda _name: None)(AGENT_HEADER)
    if value is None:
        return []
    if isinstance(value, (list, tuple)):
        return list(value)
    return [value]


def agent_claim(headers: Any) -> str | None:
    """The canonical claimed agent, or None when the request carries no claim.

    A claim is valid only when it is exactly one canonical UUID string and the request carries
    no browser cookie or Origin.  Anything else raises `AgentClaimError`; the caller refuses it
    with 403 and never falls back to a plain, unattributed hold.
    """
    values = _header_values(headers)
    if not values:
        return None
    if len(values) != 1:
        raise AgentClaimError("multiple")
    raw = values[0]
    if not isinstance(raw, str) or not raw:
        raise AgentClaimError("shape")
    try:
        canonical = str(uuid.UUID(raw))
    except (TypeError, ValueError, AttributeError):
        raise AgentClaimError("shape") from None
    if raw != canonical:
        raise AgentClaimError("shape")
    if headers.get("origin") is not None or headers.get("cookie") is not None:
        raise AgentClaimError("browser")
    return canonical


def _object(value: Any) -> dict | None:
    return value if isinstance(value, dict) and not isinstance(value, list) else None


def _integer(value: Any, minimum: int) -> bool:
    return isinstance(value, int) and not isinstance(value, bool) and value >= minimum


def _cap(value: Any) -> dict | None:
    cap = _object(value)
    if cap is None:
        return None
    if (not _integer(cap.get("dailyProtons"), 1)
            or cap.get("timeZone") != "Asia/Ho_Chi_Minh"
            or cap.get("warningPercent") != 80
            or cap.get("counts") != "atum_billed_only"):
        return None
    return {
        "dailyProtons": cap["dailyProtons"],
        "timeZone": "Asia/Ho_Chi_Minh",
        "warningPercent": 80,
        "counts": "atum_billed_only",
    }


def _spend(value: Any) -> dict | None:
    spend = _object(value)
    if spend is None:
        return None
    day = spend.get("day")
    if (not isinstance(day, str) or _DAY.fullmatch(day) is None
            or not _integer(spend.get("usedProtons"), 0)):
        return None
    try:
        date.fromisoformat(day)
    except ValueError:
        return None
    return {"day": day, "usedProtons": spend["usedProtons"]}


def daily_cap_body(detail: str | None) -> dict:
    """The frozen external refusal body for one malformed-or-valid database DETAIL."""
    facts: dict = {"reason": "daily_cap_exhausted"}
    parsed: Any = detail
    if isinstance(parsed, str):
        try:
            parsed = json.loads(parsed)
        except (TypeError, ValueError):
            parsed = None
    refusal = _object(parsed)
    if refusal is not None and refusal.get("state") == "denied" \
            and refusal.get("reason") == "daily_cap_exhausted":
        cap = _cap(refusal.get("cap"))
        spend = _spend(refusal.get("spend"))
        if cap is not None:
            facts["cap"] = cap
        if spend is not None:
            facts["spend"] = spend
    return {"error": DAILY_CAP_CODE, "retryable": False, "details": facts}
