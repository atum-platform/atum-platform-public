"""The narrow, metered OpenRouter System One route used for group relevance.

System One is not a chat-completions model.  Keeping this endpoint here makes
the managed OpenRouter credential and Proton accounting server-only, while the
database gives every device one canonical answer for a room event.
"""

from __future__ import annotations

import asyncio
import hashlib
import json
import logging
import math
import os
import re
import uuid
from decimal import Decimal
from typing import Any, Awaitable, Callable

import httpx
from fastapi import HTTPException, Request
from fastapi.responses import JSONResponse, Response

from atum_gateway.http_client import borrowed_async_client
from atum_gateway.ledger import LedgerError
from atum_gateway.pricing import ModelPrice, hold_micro_protons, usd_to_micro_protons
from atum_gateway.settings import ledger, settings

PATH = "/v1/systemone"
OPENROUTER_SYSTEMONE = "https://openrouter.ai/api/v1/systemone"
JEV_MODEL = "jev-1.13"
ROUTER_VERSION = 1
MAX_REQUEST_BYTES = 64 * 1024
MAX_STATE_BYTES = 48 * 1024
MAX_RESPONSE_BYTES = 64 * 1024
MAX_INSTRUCTION_BYTES = 4096
HOLD_TIMEOUT_SECONDS = 5
RESOLVE_ATTEMPTS = 3
PROVIDER_RETRY_ATTEMPTS = 3
PROVIDER_RETRY_MAX_SECONDS = 2.0
UPSTREAM_TIMEOUT_SECONDS = 15
ROOM = re.compile(r"^![^\s:]+:[^\s]+$")
EVENT = re.compile(r"^\$\S{1,511}$")
USER_ID = re.compile(r"^@[^\s:]+:[^\s]+$")
JEV_RESPONSE_MODEL = re.compile(r"^(?:jev-1\.13|typesafe/jev-1\.13(?:-[0-9]{8})?)$")
log = logging.getLogger("atum_gateway.systemone")

# Jev is input-priced only.  The small nonzero output cap makes ModelPrice
# constructible; route reservations always pass zero output tokens.
JEV_PRICE = ModelPrice(Decimal("0.042"), Decimal("0"), 1)


class ProviderCleanRefusal(Exception):
    """The upstream definitely did not process a usable decision; release it."""


class ProviderAmbiguousFailure(Exception):
    """The upstream may have processed the decision; settle the reservation."""


def _problem(status: int, code: str, *, retry_after: int | None = None) -> JSONResponse:
    headers = {"Cache-Control": "no-store"}
    if retry_after is not None:
        headers["Retry-After"] = str(retry_after)
    return JSONResponse({"error": {"code": code, "type": code, "message": code}}, status_code=status, headers=headers)


async def _read_limited(request: Request, limit: int) -> bytes:
    size = 0
    parts: list[bytes] = []
    async for part in request.stream():
        size += len(part)
        if size > limit:
            raise HTTPException(413, "atum_systemone_request_too_large")
        parts.append(part)
    return b"".join(parts)


def _json_object(raw: bytes) -> dict[str, Any]:
    try:
        value = json.loads(raw)
    except (UnicodeDecodeError, json.JSONDecodeError):
        raise HTTPException(400, "atum_systemone_invalid_request") from None
    if not isinstance(value, dict):
        raise HTTPException(400, "atum_systemone_invalid_request")
    return value


def _json_bytes(value: Any) -> bytes:
    try:
        return json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":"), allow_nan=False).encode()
    except (TypeError, ValueError):
        raise HTTPException(400, "atum_systemone_invalid_request") from None


def _bounded_json(value: Any, *, depth: int = 0, nodes: list[int] | None = None) -> None:
    """Accept ordinary JSON only, with a finite structure rather than a huge tree."""
    nodes = nodes if nodes is not None else [0]
    nodes[0] += 1
    if nodes[0] > 4096 or depth > 16:
        raise HTTPException(400, "atum_systemone_invalid_request")
    if value is None or isinstance(value, (str, bool, int)):
        return
    if isinstance(value, float):
        if not math.isfinite(value):
            raise HTTPException(400, "atum_systemone_invalid_request")
        return
    if isinstance(value, list):
        for item in value:
            _bounded_json(item, depth=depth + 1, nodes=nodes)
        return
    if isinstance(value, dict):
        for key, item in value.items():
            if not isinstance(key, str):
                raise HTTPException(400, "atum_systemone_invalid_request")
            _bounded_json(item, depth=depth + 1, nodes=nodes)
        return
    raise HTTPException(400, "atum_systemone_invalid_request")


def parse_request(raw: bytes) -> tuple[dict[str, Any], bytes]:
    body = _json_object(raw)
    if set(body) != {"roomId", "eventId", "candidateIds", "version", "state", "questions"}:
        raise HTTPException(400, "atum_systemone_invalid_request")
    room, event, candidates = body["roomId"], body["eventId"], body["candidateIds"]
    if not isinstance(room, str) or not ROOM.fullmatch(room) or not isinstance(event, str) or not EVENT.fullmatch(event):
        raise HTTPException(400, "atum_systemone_invalid_request")
    if body["version"] != ROUTER_VERSION or not isinstance(candidates, list) or not 1 <= len(candidates) <= 5:
        raise HTTPException(400, "atum_systemone_invalid_request")
    if (any(not isinstance(item, str) or not USER_ID.fullmatch(item) for item in candidates)
            or candidates != sorted(candidates) or len(set(candidates)) != len(candidates)):
        raise HTTPException(400, "atum_systemone_invalid_request")
    state = body["state"]
    if not isinstance(state, dict):
        raise HTTPException(400, "atum_systemone_invalid_request")
    _bounded_json(state)
    if len(_json_bytes(state)) > MAX_STATE_BYTES:
        raise HTTPException(413, "atum_systemone_request_too_large")
    questions = body["questions"]
    expected = {f"agent_{index}" for index in range(len(candidates))}
    if not isinstance(questions, dict) or set(questions) != expected:
        raise HTTPException(400, "atum_systemone_invalid_request")
    for key in expected:
        question = questions[key]
        if not isinstance(question, dict) or set(question) != {"type", "instructions"} or question.get("type") != "noul":
            raise HTTPException(400, "atum_systemone_invalid_request")
        instructions = question.get("instructions")
        if not isinstance(instructions, str) or not instructions or len(instructions.encode()) > MAX_INSTRUCTION_BYTES:
            raise HTTPException(400, "atum_systemone_invalid_request")
    canonical = _json_bytes(body)
    return body, canonical


def _usage(value: Any) -> dict[str, Any] | None:
    if not isinstance(value, dict):
        return None
    result: dict[str, Any] = {}
    for key in ("input_tokens", "prompt_tokens"):
        tokens = value.get(key)
        if isinstance(tokens, int) and not isinstance(tokens, bool) and tokens > 0:
            result["input_tokens"] = tokens
            break
    cost = value.get("cost", value.get("total_cost"))
    if isinstance(cost, (int, float)) and not isinstance(cost, bool) and math.isfinite(cost) and cost > 0:
        result["cost"] = cost
    return result or None


def parse_response(value: Any, candidates: list[str], *, upstream: bool) -> tuple[dict[str, Any], dict[str, Any] | None]:
    if (not isinstance(value, dict) or (upstream and (not isinstance(value.get("model"), str)
        or not JEV_RESPONSE_MODEL.fullmatch(value["model"])))
            or not isinstance(value.get("answers"), dict)):
        raise ProviderAmbiguousFailure()
    if not upstream and set(value) != {"answers"}:
        raise ProviderAmbiguousFailure()
    expected = {f"agent_{index}" for index in range(len(candidates))}
    answers = value["answers"]
    if set(answers) != expected:
        raise ProviderAmbiguousFailure()
    clean: dict[str, Any] = {}
    for key in expected:
        answer = answers[key]
        score = answer.get("noul") if isinstance(answer, dict) and set(answer) == {"type", "noul"} and answer.get("type") == "noul" else None
        if (not isinstance(score, (int, float)) or isinstance(score, bool)
                or not math.isfinite(score) or not 0 <= score <= 1):
            raise ProviderAmbiguousFailure()
        clean[key] = {"type": "noul", "noul": score}
    usage = _usage(value.get("usage")) if upstream else None
    return {"answers": clean}, usage


async def _request_openrouter(payload: dict[str, Any], api_key: str,
                              client: httpx.AsyncClient | None = None) -> dict[str, Any]:
    """Call exactly System One and never forward an upstream error body."""
    try:
        upstream = {"model": JEV_MODEL, "state": payload["state"], "questions": payload["questions"]}
        parts: list[bytes] = []
        async with borrowed_async_client(client, timeout=30, httpx_module=httpx) as http:
            stream_kwargs = {"timeout": 30} if client is None else {}
            for attempt in range(PROVIDER_RETRY_ATTEMPTS):
                retry_after: float | None = None
                async with http.stream("POST", OPENROUTER_SYSTEMONE, json=upstream, headers={
                    "Authorization": f"Bearer {api_key}", "Accept": "application/json",
                }, **stream_kwargs) as response:
                    if response.status_code == 429:
                        try:
                            retry_after = float(response.headers.get("retry-after", "1"))
                        except ValueError:
                            retry_after = 1.0
                        retry_after = max(0.0, min(retry_after, PROVIDER_RETRY_MAX_SECONDS))
                    elif 400 <= response.status_code < 500:
                        raise ProviderCleanRefusal()
                    elif response.status_code != 200:
                        raise ProviderAmbiguousFailure()
                    else:
                        size, parts = 0, []
                        async for part in response.aiter_bytes():
                            size += len(part)
                            if size > MAX_RESPONSE_BYTES:
                                raise ProviderAmbiguousFailure()
                            parts.append(part)
                if retry_after is None:
                    break
                if attempt + 1 >= PROVIDER_RETRY_ATTEMPTS:
                    raise ProviderCleanRefusal()
                await asyncio.sleep(retry_after)
        try:
            value = json.loads(b"".join(parts))
        except (UnicodeDecodeError, json.JSONDecodeError):
            raise ProviderAmbiguousFailure() from None
        if not isinstance(value, dict):
            raise ProviderAmbiguousFailure()
        return value
    except ProviderCleanRefusal:
        raise
    except ProviderAmbiguousFailure:
        raise
    except (httpx.HTTPError, asyncio.TimeoutError):
        raise ProviderAmbiguousFailure() from None


async def request_openrouter(payload: dict[str, Any], api_key: str,
                             client: httpx.AsyncClient | None = None) -> dict[str, Any]:
    """Bound the whole upstream exchange, including a slow response stream."""
    try:
        return await asyncio.wait_for(_request_openrouter(payload, api_key, client), UPSTREAM_TIMEOUT_SECONDS)
    except asyncio.TimeoutError:
        raise ProviderAmbiguousFailure() from None


def _token(value: Any) -> str:
    try:
        result = str(uuid.UUID(str(value)))
        if result != value:
            raise ValueError
        return result
    except (TypeError, ValueError):
        raise HTTPException(503, "atum_systemone_unavailable") from None


async def _resolve(principal: str, body: dict[str, Any], token: str, response: dict[str, Any] | None,
                   hold: str | None, actual: int, charge: bool, key: str) -> bool:
    """Close billing and the canonical decision in one retried database transaction."""
    wanted = "failed" if response is None else "completed"
    for attempt in range(RESOLVE_ATTEMPTS):
        try:
            result = await asyncio.wait_for(
                (await ledger()).group_route_resolve(
                    principal, body["roomId"], body["eventId"], token, response, hold, actual, charge, key
                ),
                HOLD_TIMEOUT_SECONDS,
            )
            return isinstance(result, dict) and result.get("state") == wanted
        except Exception:
            if attempt + 1 < RESOLVE_ATTEMPTS:
                await asyncio.sleep(0.25 * (attempt + 1))
    return False


async def _authenticate(request: Request, authenticator: Callable[[Request, str], Awaitable[Any]]) -> str:
    # This endpoint needs none of the privileged gateway headers.  Rejecting all
    # of them also excludes cloud, Store, staging-operator and Google-fence paths.
    if request.headers.get("origin") is not None or request.headers.get("cookie") is not None or any(
        name.lower().startswith("x-atum-") for name in request.headers
    ):
        raise HTTPException(403, "atum_systemone_unauthorized")
    authenticated = await authenticator(request, request.headers.get("authorization", ""))
    metadata = getattr(authenticated, "metadata", None) or {}
    principal = metadata.get("atum_principal")
    if metadata.get("atum_operator") or not isinstance(principal, str):
        raise HTTPException(403, "atum_systemone_unauthorized")
    try:
        if str(uuid.UUID(principal)) != principal:
            raise ValueError
    except ValueError:
        raise HTTPException(403, "atum_systemone_unauthorized") from None
    return principal


def install_systemone_route(authenticator: Callable[[Request, str], Awaitable[Any]], app: Any | None = None) -> None:
    """Register once on LiteLLM's ASGI app after its custom-auth module loads."""
    if app is None:
        try:
            from litellm.proxy.proxy_server import app
        except ImportError:
            return
    if getattr(app.state, "atum_systemone_route", False):
        return

    async def route(request: Request) -> Response:
        try:
            principal = await _authenticate(request, authenticator)
            raw = await _read_limited(request, MAX_REQUEST_BYTES)
            body, canonical = parse_request(raw)
        except HTTPException as exc:
            return _problem(exc.status_code, str(exc.detail))

        digest = hashlib.sha256(canonical).hexdigest()
        try:
            claim = await (await ledger()).group_route_claim(principal, body["roomId"], body["eventId"], body["candidateIds"], digest)
        except Exception:
            return _problem(503, "atum_systemone_unavailable")
        if not isinstance(claim, dict):
            return _problem(503, "atum_systemone_unavailable")
        state = claim.get("state")
        if state == "completed":
            try:
                cached, _ = parse_response(claim.get("response"), body["candidateIds"], upstream=False)
            except ProviderAmbiguousFailure:
                return _problem(503, "atum_systemone_unavailable")
            return JSONResponse(cached, headers={"Cache-Control": "no-store"})
        if state == "pending":
            return _problem(202, "atum_systemone_pending", retry_after=1)
        if state == "conflict":
            return _problem(409, "atum_systemone_conflict")
        if state != "claimed":
            return _problem(503, "atum_systemone_unavailable")
        token = _token(claim.get("token"))

        # One byte per token is deliberately conservative for the closed, UTF-8
        # request body.  Output is free, so only this bounded input is held.
        amount = hold_micro_protons(JEV_PRICE, len(canonical), 0, settings().rates)
        # The claim token is unique and durable.  Deriving the ledger key from it makes
        # database retries idempotent without retaining another secret or random value.
        hold_key = f"systemone:{token}"
        try:
            held = await asyncio.wait_for((await ledger()).hold(principal, amount, "usage", hold_key), HOLD_TIMEOUT_SECONDS)
            hold = str(held["hold"])
        except LedgerError as exc:
            # These three results prove no usage hold was opened.  Other ledger
            # errors can be an ambiguous commit after a lost connection, so retain
            # the canonical claim for its deadline rather than allow a duplicate.
            if exc.code in {"ledger_insufficient_protons", "ledger_unknown_principal", "ledger_idempotency_conflict"}:
                await _resolve(principal, body, token, None, None, 0, False, hold_key)
                return _problem(402 if exc.code == "ledger_insufficient_protons" else 503,
                                "insufficient_protons" if exc.code == "ledger_insufficient_protons" else "atum_systemone_unavailable")
            return _problem(503, "atum_systemone_unavailable")
        except Exception:
            # A timeout may have committed the hold.  The claim remains pending;
            # the next caller receives 202 until the database's short deadline.
            log.warning("systemone hold_outcome_unknown; stale usage hold settlement applies")
            return _problem(503, "atum_systemone_unavailable")

        api_key = os.environ.get("OPENROUTER_API_KEY", "")
        if not api_key:
            await _resolve(principal, body, token, None, hold, 0, False, hold_key)
            return _problem(503, "atum_systemone_unavailable")

        try:
            upstream = await request_openrouter(body, api_key)
            response, usage = parse_response(upstream, body["candidateIds"], upstream=True)
        except ProviderCleanRefusal:
            resolved = await _resolve(principal, body, token, None, hold, 0, False, hold_key)
            return _problem(502 if resolved else 503, "atum_systemone_unavailable")
        except ProviderAmbiguousFailure:
            await _resolve(principal, body, token, None, hold, amount, True, hold_key)
            return _problem(503, "atum_systemone_unavailable")

        charged = amount
        if usage is not None:
            if "cost" in usage:
                charged = min(amount, usd_to_micro_protons(usage["cost"], settings().rates))
            elif "input_tokens" in usage:
                charged = min(amount, usd_to_micro_protons(JEV_PRICE.usd(usage["input_tokens"], 0), settings().rates))
        # Unknown or zero provider billing remains the safe pinned reservation.  Settlement
        # and decision persistence are one SQL transaction, including on an acknowledgement retry.
        if not await _resolve(principal, body, token, response, hold, charged, True, hold_key):
            log.warning("systemone decision_and_settlement_unavailable quoted=%d", amount)
            return _problem(503, "atum_systemone_unavailable")
        log.info("systemone settled charged=%d", charged)
        return JSONResponse(response, headers={"Cache-Control": "no-store"})

    app.add_api_route(PATH, route, methods=["POST"], include_in_schema=False)
    app.state.atum_systemone_route = True
