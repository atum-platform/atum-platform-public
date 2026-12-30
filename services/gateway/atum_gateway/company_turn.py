"""One company turn, one SQL-owned hold. Each completion consumes a bounded slice."""

from __future__ import annotations

import hashlib
import json
import os
import re
import uuid
from contextvars import ContextVar
from dataclasses import dataclass, field
from decimal import Decimal
from typing import Any

import httpx
from fastapi import HTTPException, Request

HEADER = "x-atum-company-turn"
PLACEHOLDER = "atum-company-turn-unbillable"
ALIAS = "nguyet-thuc"
_FORBIDDEN = frozenset({
    "cookie", "origin", "x-atum-principal", "x-atum-controller", "x-atum-mac-job-signature",
    "x-atum-model-grant", "x-atum-agent", "x-atum-company-work", "x-atum-pet-operation",
})


@dataclass(frozen=True)
class CompanyTurnHeaders:
    digest: str = field(repr=False)


def nonnegative_usd(value: Any) -> Decimal | None:
    """Accept only finite, non-negative JSON numbers from the provider."""
    if type(value) not in (int, float):
        return None
    amount = Decimal(str(value))
    return amount if amount.is_finite() and amount >= 0 else None


def usage_cost_usd(usage: dict) -> Decimal | None:
    """A BYOK receipt covers both the OpenRouter fee and the upstream bill."""
    cost = nonnegative_usd(usage.get("cost", 0))
    if cost is None:
        return None
    if usage.get("is_byok") is True:
        details = usage.get("cost_details")
        upstream = nonnegative_usd(details.get("upstream_inference_cost")) if isinstance(details, dict) else None
        if upstream is None:
            return None
        cost += upstream
    return cost if cost > 0 else None


@dataclass
class Call:
    reservation: str
    key: str
    dispatched: bool = False
    sent: bool = False
    refused: bool = False
    body_error: bool = False
    generation: str | None = None
    observed_cost_usd: Decimal | None = None

    def observe(self, response: httpx.Response) -> None:
        """Only called at the provider transport, before LiteLLM translates errors.

        HTTPX exposes content only after a complete read. No SDK exception, proxy
        status, partial read or body code can stand in for a provider status line.
        """
        try:
            body = response.content
        except httpx.ResponseNotRead:
            return
        status = response.status_code
        if status in (401, 402, 404, 413, 422, 429):
            self.refused = True
            return
        try:
            document = json.loads(body)
        except (ValueError, RecursionError):
            return
        if not isinstance(document, dict):
            return
        if status == 200:
            self.observe_body(document)
            return
        error = document.get("error")
        if status not in (400, 403) or not isinstance(error, dict):
            return
        kind = error.get("error_type")
        if not isinstance(kind, str) or not re.fullmatch("[a-z_]{1,64}", kind) or kind in ("absent", "unreadable"):
            return
        self.refused = kind != "max_tokens_exceeded" if status == 400 else kind not in (
            "content_policy_violation", "refusal")

    def observe_body(self, document: dict) -> None:
        self.body_error |= "error" in document
        value = document.get("id")
        if isinstance(value, str) and re.fullmatch(r"gen-[A-Za-z0-9-]{8,100}", value):
            self.generation = value
        usage = document.get("usage")
        if isinstance(usage, dict):
            cost = usage_cost_usd(usage)
            if cost is not None:
                self.observed_cost_usd = cost


current_call: ContextVar[Call | None] = ContextVar("atum_company_turn_call", default=None)


async def _before_send(request: httpx.Request) -> None:
    # LiteLLM 1.102.2 AsyncHTTPHandler.post can retry a connection failure
    # below the router even with num_retries=0. Its new client inherits these hooks.
    call = current_call.get()
    if call is None or not call.dispatched or call.sent:
        raise HTTPException(403, "atum_company_turn_dispatch_denied")
    call.sent = True


async def _response(response: httpx.Response) -> None:
    call = current_call.get()
    if call is None or not call.sent:
        return
    if response.status_code == 200 and response.headers.get("content-type", "").startswith("text/event-stream"):
        # LiteLLM can drop the generation id on errors and BYOK details on
        # reassembly. Observe the decoded lines without buffering the stream.
        lines = response.aiter_lines

        async def observed_lines():
            async for line in lines():
                if line.startswith("data:") and (call.generation is None or '"error"' in line or '"usage"' in line):
                    try:
                        chunk = json.loads(line[5:])
                    except (ValueError, RecursionError):
                        chunk = None
                    if isinstance(chunk, dict):
                        call.observe_body(chunk)
                yield line

        response.aiter_lines = observed_lines
    else:
        await response.aread()
        call.observe(response)


def provider_client(shared_session):
    """LiteLLM's pooled OpenRouter client, isolated by its event_hooks cache key."""
    from litellm import LlmProviders
    from litellm.llms.custom_httpx.http_handler import get_async_httpx_client

    return get_async_httpx_client(
        llm_provider=LlmProviders("openrouter"), shared_session=shared_session,
        params={"event_hooks": {"request": [_before_send], "response": [_response]}},
    )


def company_turn_enabled() -> bool:
    return os.environ.get("ATUM_COMPANY_TURN_ENABLED") == "true"


def company_turn_headers(request: Request, api_key: str | None = None) -> CompanyTurnHeaders | None:
    # The guest's placeholder alone (including on auxiliary calls) must never
    # enter MAS, operator, Mac-job or standing-grant authentication.
    headers = request.headers
    capability = headers.get(HEADER)
    authorization = headers.get("authorization", "")
    if capability is None and all(
        (value or "").strip().removeprefix("Bearer ").strip() != PLACEHOLDER for value in (authorization, api_key)
    ):
        return None
    if (
        not isinstance(capability, str) or not re.fullmatch(r"[A-Za-z0-9_-]{43}", capability)
        or authorization != f"Bearer {PLACEHOLDER}"
        or api_key not in (None, PLACEHOLDER, authorization)
        or any(name.lower() in _FORBIDDEN or name.lower().startswith("x-atum-store-") for name in headers)
        or (hasattr(headers, "getlist") and any(len(headers.getlist(name)) != 1 for name in (HEADER, "authorization")))
    ):
        raise HTTPException(401, "atum_company_turn_unauthorized")
    return CompanyTurnHeaders(hashlib.sha256(capability.encode("ascii")).hexdigest())


class CompanyTurnReserveDenied(HTTPException):
    """Commit the live-authority decision even when it closed the turn."""


class CompanyTurnDispatchDenied(HTTPException):
    """SQL refused the dispatch mark: nothing was sent. Commit what it observed (it may close the turn)."""


# Every reason 0655's company_turn_model_reserve can answer (§4), plus the pack's generic ones. A
# denial is a completed SQL decision: it commits even when it closed the turn's spending.
_DENIALS = {
    "denied": (401, "atum_company_turn_unauthorized"),
    "turn_unknown": (401, "atum_company_turn_unauthorized"),
    "turn_closed": (403, "turn_closed"),
    "reservation_closed": (403, "reservation_closed"),
    "authority_lost": (403, "authority_lost"),
    "model_refused": (403, "atum_company_turn_model_denied"),
    "policy_refused": (403, "policy_refused"),
    "payer_stopped": (402, "payer_stopped"),
    "funding_unavailable": (402, "funding_unavailable"),
    "budget_exhausted": (402, "budget_exhausted"),
    "request_conflict": (409, "request_conflict"),
}


async def _result(conn: Any, query: str, args: tuple) -> dict:
    row = await (await conn.execute(query, args)).fetchone()
    try:
        value = row[0] if row else None
        result = value if isinstance(value, dict) else json.loads(value)
        if not isinstance(result, dict):
            raise ValueError
        return result
    except (TypeError, ValueError):
        raise HTTPException(503, "atum_company_turn_unavailable") from None


async def reserve_company_turn_call(
    conn: Any, headers: CompanyTurnHeaders, alias: str, ceiling: int, request_key: str,
) -> str:
    if not company_turn_enabled():
        raise HTTPException(403, "capability_off")
    if (alias != ALIAS or type(ceiling) is not int or ceiling <= 0
            or not isinstance(request_key, str) or not 1 <= len(request_key) <= 200):
        raise HTTPException(400, "atum_company_turn_invalid")
    result = await _result(conn, "select atum.company_turn_model_reserve(%s, %s, %s, %s)",
                           (headers.digest, request_key, alias, ceiling))
    if result.get("state") == "denied" and isinstance(result.get("reason"), str):
        raise CompanyTurnReserveDenied(*_DENIALS.get(result["reason"], (503, "atum_company_turn_unavailable")))
    try:
        if (result["state"] != "reserved" or result["requestKey"] != request_key
                or type(result["ceilingMicroProtons"]) is not int or result["ceilingMicroProtons"] != ceiling
                or type(result["remainingMicroProtons"]) is not int or result["remainingMicroProtons"] < 0):
            raise ValueError
        uuid.UUID(str(result["payer"]))
        return str(uuid.UUID(str(result["reservationId"])))
    except (KeyError, TypeError, ValueError):
        raise HTTPException(503, "atum_company_turn_unavailable") from None


async def mark_company_turn_dispatched(conn: Any, reservation: str, request_key: str) -> None:
    """0655 company_turn_model_dispatched: set once as the provider call leaves (an audit fact).

    A refusal means the turn closed or this allocation is already resolved, so nothing may be sent.
    """
    result = await _result(conn, "select atum.company_turn_model_dispatched(%s::uuid, %s)",
                           (reservation, request_key))
    if result.get("state") == "denied" and result.get("reason") in ("turn_closed", "reservation_closed"):
        raise CompanyTurnDispatchDenied(403, result["reason"])
    try:
        if (result["state"] != "dispatched" or result["requestKey"] != request_key
                or str(uuid.UUID(str(result["reservationId"]))) != reservation):
            raise ValueError
    except (KeyError, TypeError, ValueError):
        raise HTTPException(503, "atum_company_turn_unavailable") from None


async def charge_company_turn_call(conn: Any, reservation: str, request_key: str, amount: int) -> None:
    # A rollback must still admit accounting for calls that already left.
    if (type(amount) is not int or amount < 0
            or not isinstance(request_key, str) or not 1 <= len(request_key) <= 200):
        raise HTTPException(503, "atum_company_turn_accounting_unavailable")
    result = await _result(conn, "select atum.company_turn_model_charge(%s::uuid, %s, %s)",
                           (reservation, request_key, amount))
    if result.get("state") == "denied" and result.get("reason") in ("turn_closed", "reservation_closed"):
        # SQL finalized the turn. Commit and stop retrying. The plan (6.3) names this
        # refusal reservation_closed, the reason Company Work's charge returns.
        return
    if result.get("state") != "charged":
        raise HTTPException(503, "atum_company_turn_accounting_unavailable")
