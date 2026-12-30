"""Private, metered OpenRouter embedding route for managed account brains.

This route is deliberately separate from LiteLLM's chat hooks and ordinary MAS
user authentication.  A trusted managed-brain runtime binds an opaque, short-lived
capability in the control database; this module hashes that bearer and lets the
database derive the payer and immutable operation.  The upstream key, payer,
provider route, tariff and cost never come from the HTTP caller.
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
from dataclasses import dataclass
from decimal import Decimal, InvalidOperation
from typing import Any, Awaitable, Callable, Protocol

import httpx
from fastapi import HTTPException, Request
from fastapi.responses import JSONResponse, Response

from atum_gateway.http_client import borrowed_async_client
from atum_gateway.pricing import Rates, usd_to_micro_protons

PATH = "/atum/brain/v1/embeddings"
OPENROUTER_EMBEDDINGS = "https://openrouter.ai/api/v1/embeddings"
MODEL = "baai/bge-m3"
# OpenRouter reports the pinned provider's exact spelling in responses.  The
# request and published result stay canonical; only this observed response
# spelling is accepted and normalized back to MODEL.
PROVIDER_MODEL_SPELLINGS = frozenset({MODEL, "BAAI/bge-m3"})
DIMENSIONS = 1024
EMBEDDING_SPACE = "openrouter:baai/bge-m3:1024:float:v1"
PROVIDER_ROUTE = "openrouter:DeepInfra:baai/bge-m3"
INPUT_RECIPE = "gbrain-openai-compatible:v1"
RATE_USD_PER_MILLION = Decimal("0.01")
RATE_VERSION = "openrouter-public-2026-10-20:deepinfra-bge-m3"
SAFETY_BPS = 12_000
MAX_REQUEST_BYTES = 256 * 1024
MAX_RESPONSE_BYTES = 4 * 1024 * 1024
MAX_INPUTS = 32
MAX_INPUT_TOKEN_BOUND = 2_000
MAX_TOTAL_TOKEN_BOUND = 32_000
# BGE-M3 adds boundary tokens around every input; the recorded 2-byte "hi"
# billed 3 provider tokens.  Two tokens of documented per-input headroom keep
# the UTF-8 byte estimate conservative.  The frozen contract still caps an item
# at 2,000 tokens, so the largest accepted single payload is 1,998 UTF-8 bytes.
TOKEN_BOUND_OVERHEAD_PER_INPUT = 2
UPSTREAM_TIMEOUT_SECONDS = 20
CAPABILITY = re.compile(r"^embcap_v1_[A-Za-z0-9_-]{43}$")
PROVIDER_ID = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._:/-]{0,199}$")
log = logging.getLogger("atum_gateway.embeddings")


class EmbeddingMeter(Protocol):
    async def embedding_admit(self, **values: Any) -> dict: ...
    async def embedding_mark_dispatched(
        self, operation: str, payload_sha256: str
    ) -> dict: ...
    async def embedding_record_evidence(self, **values: Any) -> dict: ...
    async def embedding_result_for_publish(
        self, operation: str, payload_sha256: str
    ) -> dict: ...
    async def embedding_clean_rejection(
        self, operation: str, payload_sha256: str, status: int, reason: str
    ) -> dict: ...
    async def embedding_mark_ambiguous(
        self,
        operation: str,
        payload_sha256: str,
        reason: str,
        provider_request_id: str | None,
        response_sha256: str | None,
    ) -> dict: ...


class ProviderCleanRefusal(Exception):
    """A closed upstream 4xx that proves no usable embedding was returned."""

    def __init__(self, status: int):
        super().__init__(str(status))
        self.status = status


class ProviderAmbiguousFailure(Exception):
    """The provider may have accepted/billed the request; never retry it."""

    def __init__(
        self,
        reason: str,
        *,
        provider_request_id: str | None = None,
        response_sha256: str | None = None,
    ):
        super().__init__(reason)
        self.reason = reason
        self.provider_request_id = provider_request_id
        self.response_sha256 = response_sha256


@dataclass(frozen=True)
class ParsedRequest:
    canonical: bytes
    payload_sha256: str
    item_sha256: tuple[str, ...]
    inputs: tuple[str, ...]
    token_bound: int


@dataclass(frozen=True)
class ProviderReply:
    raw: bytes
    request_id: str | None


@dataclass(frozen=True)
class ParsedResponse:
    body: dict[str, Any]
    response_sha256: str
    provider_request_id: str | None
    prompt_tokens: int
    total_tokens: int
    cost_usd: Decimal


def _problem(status: int, code: str, *, retry_after: int | None = None) -> JSONResponse:
    headers = {"Cache-Control": "no-store"}
    if retry_after is not None:
        headers["Retry-After"] = str(retry_after)
    return JSONResponse(
        {"error": {"code": code, "type": code, "message": code}},
        status_code=status,
        headers=headers,
    )


async def _read_limited(request: Request, limit: int) -> bytes:
    size = 0
    parts: list[bytes] = []
    async for part in request.stream():
        size += len(part)
        if size > limit:
            raise HTTPException(413, "atum_embedding_request_too_large")
        parts.append(part)
    return b"".join(parts)


_JSON_STRUCTURE_TOKEN = re.compile(r'["{}\[\]]')
_JSON_WHITESPACE = " \t\r\n"


def _reject_json_constant(_: str) -> None:
    raise ValueError("non-finite JSON")


def _unique_json_object(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
    result: dict[str, Any] = {}
    for key, value in pairs:
        if key in result:
            raise ValueError("duplicate JSON key")
        result[key] = value
    return result


_DECIMAL_JSON_DECODER = json.JSONDecoder(
    parse_float=Decimal,
    parse_int=int,
    parse_constant=_reject_json_constant,
    object_pairs_hook=_unique_json_object,
)


def _json_loads(raw: bytes | str, *, decimals: bool = False) -> Any:
    return json.loads(
        raw,
        parse_float=Decimal if decimals else float,
        parse_int=int,
        parse_constant=_reject_json_constant,
        object_pairs_hook=_unique_json_object,
    )


def _parse_top_level_usage_decimal(text: str) -> dict[str, Any] | None:
    """Parse only the top-level ``"usage"`` JSON value using ``Decimal`` floats.

    The caller has already validated ``text`` via ``_json_loads`` (valid JSON
    object with unique keys and no non-finite constants). Scanning only quoted
    strings and structural delimiters skips up to 32k embedding vector floats
    in C without allocating per-element ``Decimal`` instances.
    """
    # Let the JSON decoder consume strings including escapes. Repeating a
    # regex alternation per character allocated >100 MiB per MiB of string.
    depth = 0
    pos = 0
    while match := _JSON_STRUCTURE_TOKEN.search(text, pos):
        pos = match.end()
        token = match.group()
        if token == '"':
            string, pos = _DECIMAL_JSON_DECODER.raw_decode(text, match.start())
            if depth != 1 or string != "usage":
                continue
            while pos < len(text) and text[pos] in _JSON_WHITESPACE:
                pos += 1
            # Only object keys are followed by a colon in validated JSON.
            if pos == len(text) or text[pos] != ":":
                continue
            pos += 1
            while pos < len(text) and text[pos] in _JSON_WHITESPACE:
                pos += 1
            value, _ = _DECIMAL_JSON_DECODER.raw_decode(text, pos)
            return value if isinstance(value, dict) else None
        elif token in "{[":
            depth += 1
        else:
            depth -= 1
            if depth == 0:
                break
    return None


def _canonical_json(value: Any) -> bytes:
    return json.dumps(
        value,
        ensure_ascii=False,
        sort_keys=True,
        separators=(",", ":"),
        allow_nan=False,
    ).encode("utf-8")


def parse_request(raw: bytes) -> ParsedRequest:
    try:
        body = _json_loads(raw)
    except (UnicodeDecodeError, json.JSONDecodeError, ValueError):
        raise HTTPException(400, "atum_embedding_invalid_request") from None
    if not isinstance(body, dict) or not {"input", "model"} <= set(body):
        raise HTTPException(400, "atum_embedding_invalid_request")
    if set(body) - {"input", "model", "encoding_format", "dimensions"}:
        raise HTTPException(400, "atum_embedding_invalid_request")
    if body.get("model") != MODEL:
        raise HTTPException(400, "atum_embedding_model_denied")
    if body.get("encoding_format", "float") != "float":
        raise HTTPException(400, "atum_embedding_encoding_denied")
    dimensions = body.get("dimensions", DIMENSIONS)
    if isinstance(dimensions, bool) or dimensions != DIMENSIONS:
        raise HTTPException(400, "atum_embedding_dimensions_denied")
    source = body["input"]
    values = [source] if isinstance(source, str) else source
    if not isinstance(values, list) or not 1 <= len(values) <= MAX_INPUTS:
        raise HTTPException(400, "atum_embedding_invalid_request")
    inputs: list[str] = []
    item_sha256: list[str] = []
    token_bound = 0
    for value in values:
        if not isinstance(value, str) or not value.strip() or "\x00" in value:
            raise HTTPException(400, "atum_embedding_invalid_request")
        encoded = value.encode("utf-8")
        # UTF-8 bytes plus the documented BGE-M3 boundary overhead are a
        # provider-independent conservative upper bound.
        bound = len(encoded) + TOKEN_BOUND_OVERHEAD_PER_INPUT
        if bound > MAX_INPUT_TOKEN_BOUND:
            raise HTTPException(413, "atum_embedding_input_too_large")
        token_bound += bound
        inputs.append(value)
        item_sha256.append(hashlib.sha256(encoded).hexdigest())
    if token_bound > MAX_TOTAL_TOKEN_BOUND or len(set(item_sha256)) != len(item_sha256):
        raise HTTPException(400, "atum_embedding_invalid_request")
    canonical = _canonical_json(
        {
            "dimensions": DIMENSIONS,
            "encoding_format": "float",
            "input": inputs,
            "model": MODEL,
        }
    )
    return ParsedRequest(
        canonical=canonical,
        payload_sha256=hashlib.sha256(canonical).hexdigest(),
        item_sha256=tuple(item_sha256),
        inputs=tuple(inputs),
        token_bound=token_bound,
    )


def capability_digest(request: Request) -> str:
    if (
        request.headers.get("origin") is not None
        or request.headers.get("cookie") is not None
        or request.url.query
        or any(name.lower().startswith("x-atum-") for name in request.headers)
    ):
        raise HTTPException(403, "atum_embedding_capability_denied")
    authorization = request.headers.get("authorization", "")
    if not authorization.startswith("Bearer "):
        raise HTTPException(401, "atum_embedding_capability_required")
    token = authorization.removeprefix("Bearer ").strip()
    if not CAPABILITY.fullmatch(token):
        raise HTTPException(401, "atum_embedding_capability_required")
    return hashlib.sha256(token.encode("ascii")).hexdigest()


def hold_amount(token_bound: int, rates: Rates) -> int:
    estimated = (
        Decimal(token_bound)
        * RATE_USD_PER_MILLION
        / Decimal(1_000_000)
        * Decimal(SAFETY_BPS)
        / Decimal(10_000)
    )
    return max(usd_to_micro_protons(estimated, rates), 1)


def _provider_payload(parsed: ParsedRequest) -> dict[str, Any]:
    return {
        "model": MODEL,
        "input": list(parsed.inputs),
        "encoding_format": "float",
        # Server-owned route: no client provider/fallback/retention choice.
        "provider": {
            "order": ["DeepInfra"],
            "only": ["DeepInfra"],
            "allow_fallbacks": False,
            "data_collection": "deny",
        },
    }


async def _request_openrouter(
    parsed: ParsedRequest, api_key: str, client: httpx.AsyncClient | None = None
) -> ProviderReply:
    try:
        async with borrowed_async_client(
            client, timeout=UPSTREAM_TIMEOUT_SECONDS, httpx_module=httpx
        ) as http:
            stream_kwargs = {"timeout": UPSTREAM_TIMEOUT_SECONDS} if client is None else {}
            async with http.stream(
                "POST",
                OPENROUTER_EMBEDDINGS,
                json=_provider_payload(parsed),
                headers={
                    "Authorization": f"Bearer {api_key}",
                    "Accept": "application/json",
                },
                **stream_kwargs,
            ) as response:
                if response.status_code in {400, 401, 403, 404, 422, 429}:
                    raise ProviderCleanRefusal(response.status_code)
                if response.status_code != 200:
                    raise ProviderAmbiguousFailure("provider_status")
                request_id = response.headers.get("x-request-id")
                if request_id is not None and not PROVIDER_ID.fullmatch(request_id):
                    request_id = None
                size = 0
                parts: list[bytes] = []
                async for part in response.aiter_bytes():
                    size += len(part)
                    if size > MAX_RESPONSE_BYTES:
                        raise ProviderAmbiguousFailure("response_too_large")
                    parts.append(part)
                return ProviderReply(b"".join(parts), request_id)
    except (ProviderCleanRefusal, ProviderAmbiguousFailure):
        raise
    except (httpx.HTTPError, asyncio.TimeoutError):
        raise ProviderAmbiguousFailure("provider_transport") from None


async def request_openrouter(
    parsed: ParsedRequest, api_key: str, client: httpx.AsyncClient | None = None
) -> ProviderReply:
    try:
        return await asyncio.wait_for(
            _request_openrouter(parsed, api_key, client), UPSTREAM_TIMEOUT_SECONDS
        )
    except asyncio.TimeoutError:
        raise ProviderAmbiguousFailure("provider_timeout") from None


def _finite_number(value: Any) -> bool:
    if not isinstance(value, (int, float)) or isinstance(value, bool):
        return False
    try:
        return math.isfinite(value)
    except (OverflowError, ValueError):
        return False


def parse_response(
    reply: ProviderReply, expected_count: int, token_bound: int
) -> ParsedResponse:
    try:
        text = reply.raw.decode("utf-8-sig")
        body = _json_loads(text)
    except (UnicodeDecodeError, json.JSONDecodeError, ValueError, RecursionError):
        raise ProviderAmbiguousFailure("malformed_json") from None
    if not isinstance(body, dict):
        raise ProviderAmbiguousFailure("malformed_response")
    response_model = body.get("model")
    if (
        body.get("object") != "list"
        or not isinstance(response_model, str)
        or response_model not in PROVIDER_MODEL_SPELLINGS
    ):
        raise ProviderAmbiguousFailure("model_mismatch")
    data = body.get("data")
    if not isinstance(data, list) or len(data) != expected_count:
        raise ProviderAmbiguousFailure("cardinality_mismatch")
    clean_data: list[dict[str, Any] | None] = [None] * expected_count
    for row in data:
        if not isinstance(row, dict) or row.get("object") != "embedding":
            raise ProviderAmbiguousFailure("malformed_embedding")
        index = row.get("index")
        vector = row.get("embedding")
        if (
            isinstance(index, bool)
            or not isinstance(index, int)
            or not 0 <= index < expected_count
            or clean_data[index] is not None
            or not isinstance(vector, list)
            or len(vector) != DIMENSIONS
            or any(not _finite_number(value) for value in vector)
        ):
            raise ProviderAmbiguousFailure("malformed_embedding")
        clean_data[index] = {"object": "embedding", "embedding": vector, "index": index}
    usage = body.get("usage")
    if not isinstance(usage, dict) or "cost" not in usage:
        raise ProviderAmbiguousFailure("missing_cost")
    try:
        decimal_usage = _parse_top_level_usage_decimal(text)
    except (json.JSONDecodeError, ValueError, InvalidOperation):
        raise ProviderAmbiguousFailure("malformed_json") from None
    if not isinstance(decimal_usage, dict) or "cost" not in decimal_usage:
        raise ProviderAmbiguousFailure("missing_cost")
    prompt = usage.get("prompt_tokens")
    total = usage.get("total_tokens")
    cost = decimal_usage.get("cost")
    if (
        isinstance(prompt, bool)
        or not isinstance(prompt, int)
        or prompt < 0
        or prompt > token_bound
        or isinstance(total, bool)
        or not isinstance(total, int)
        or total < prompt
        or isinstance(cost, bool)
        or not isinstance(cost, (int, Decimal))
        or not Decimal(cost).is_finite()
        or Decimal(cost) < 0
    ):
        raise ProviderAmbiguousFailure("invalid_cost")
    body_request_id = body.get("id")
    if body_request_id is not None and (
        not isinstance(body_request_id, str)
        or not PROVIDER_ID.fullmatch(body_request_id)
    ):
        raise ProviderAmbiguousFailure("invalid_request_id")
    if (
        body_request_id is not None
        and reply.request_id is not None
        and body_request_id != reply.request_id
    ):
        raise ProviderAmbiguousFailure("request_id_mismatch")
    provider_request_id = body_request_id or reply.request_id
    clean: dict[str, Any] = {
        "object": "list",
        "data": clean_data,
        "model": MODEL,
        "usage": {
            "prompt_tokens": prompt,
            "total_tokens": total,
        },
    }
    if provider_request_id is not None:
        clean["id"] = provider_request_id
    return ParsedResponse(
        body=clean,
        response_sha256=hashlib.sha256(reply.raw).hexdigest(),
        provider_request_id=provider_request_id,
        prompt_tokens=prompt,
        total_tokens=total,
        cost_usd=Decimal(cost),
    )


def _operation(value: Any) -> str:
    try:
        operation = str(uuid.UUID(str(value)))
    except (TypeError, ValueError):
        raise RuntimeError("invalid embedding operation") from None
    if operation != value:
        raise RuntimeError("invalid embedding operation")
    return operation


def _meter_problem(exc: Exception) -> JSONResponse:
    code = getattr(exc, "code", "")
    if code == "ledger_insufficient_protons":
        return _problem(402, "paused_insufficient_protons")
    if code in {"brain_embedding_budget_denied"}:
        return _problem(402, "brain_embedding_budget_denied")
    if code in {
        "brain_embedding_capability_denied",
        "brain_embedding_privacy_denied",
        "brain_embedding_principal_denied",
    }:
        return _problem(403, "brain_embedding_capability_denied")
    if code in {
        "brain_embedding_conflict",
        "brain_embedding_duplicate_item",
        "brain_embedding_receipt_conflict",
        "brain_embedding_state_conflict",
        "ledger_idempotency_conflict",
    }:
        return _problem(409, "brain_embedding_conflict")
    return _problem(503, "brain_embedding_unavailable")


async def _default_meter() -> EmbeddingMeter:
    # Deferred import keeps this typed route independently testable and avoids
    # opening a ledger connection until an enabled, authorized request arrives.
    from atum_gateway.settings import ledger

    return await ledger()


def _default_enabled() -> bool:
    from atum_gateway.settings import settings

    return settings().brain_embeddings_enabled


def _default_rates() -> Rates:
    from atum_gateway.settings import settings

    return settings().rates


def install_embedding_route(
    app: Any | None = None,
    *,
    meter_provider: Callable[[], Awaitable[EmbeddingMeter]] = _default_meter,
    enabled: Callable[[], bool] = _default_enabled,
    rates: Callable[[], Rates] = _default_rates,
    api_key: Callable[[], str] = lambda: os.environ.get("OPENROUTER_API_KEY", ""),
    provider: Callable[
        [ParsedRequest, str], Awaitable[ProviderReply]
    ] = request_openrouter,
) -> None:
    """Register once on LiteLLM's ASGI app. Default state is fail-closed/off."""
    if app is None:
        try:
            from litellm.proxy.proxy_server import app
        except ImportError:
            return
    if getattr(app.state, "atum_embedding_route", False):
        return

    async def route(request: Request) -> Response:
        if not enabled():
            return _problem(503, "brain_embedding_disabled")
        key = api_key()
        if (
            not key
            or not 32 <= len(key.encode("utf-8")) <= 512
            or any(c in key for c in "\r\n\x00")
        ):
            return _problem(503, "brain_embedding_service_authority_missing")
        try:
            cap_digest = capability_digest(request)
            parsed = parse_request(await _read_limited(request, MAX_REQUEST_BYTES))
        except HTTPException as exc:
            return _problem(exc.status_code, str(exc.detail))

        configured_rates = rates()
        amount = hold_amount(parsed.token_bound, configured_rates)
        try:
            meter = await meter_provider()
            admitted = await meter.embedding_admit(
                capability_sha256=cap_digest,
                payload_sha256=parsed.payload_sha256,
                item_sha256=list(parsed.item_sha256),
                input_count=len(parsed.inputs),
                token_bound=parsed.token_bound,
                hold_amount=amount,
                embedding_space=EMBEDDING_SPACE,
                model=MODEL,
                provider_route=PROVIDER_ROUTE,
                dimensions=DIMENSIONS,
                input_recipe=INPUT_RECIPE,
                rate_usd_per_million=str(RATE_USD_PER_MILLION),
                rate_version=RATE_VERSION,
                usd_vnd_rate=configured_rates.usd_vnd_rate,
                markup_bps=configured_rates.markup_bps,
            )
        except Exception as exc:
            return _meter_problem(exc)
        if not isinstance(admitted, dict):
            return _problem(503, "brain_embedding_unavailable")
        state = admitted.get("state")
        if state == "settled":
            try:
                published = await meter.embedding_result_for_publish(
                    _operation(admitted.get("operation")), parsed.payload_sha256
                )
            except Exception as exc:
                return _meter_problem(exc)
            result = published.get("result") if isinstance(published, dict) else None
            if isinstance(result, dict) and published.get("publish") is True:
                return JSONResponse(result, headers={"Cache-Control": "no-store"})
            return _problem(
                409 if admitted.get("resultAcknowledged") else 503,
                "brain_embedding_result_acknowledged"
                if admitted.get("resultAcknowledged")
                else "brain_embedding_suppressed",
            )
        if state in {"dispatched", "reconciliation-pending", "evidence-recorded"}:
            return _problem(
                202, "brain_embedding_pending_reconciliation", retry_after=15
            )
        if state in {"released", "cancelled"}:
            return _problem(409, "brain_embedding_terminal")
        if state != "reserved":
            return _problem(503, "brain_embedding_unavailable")
        try:
            operation = _operation(admitted.get("operation"))
            dispatched = await meter.embedding_mark_dispatched(
                operation, parsed.payload_sha256
            )
        except Exception as exc:
            return _meter_problem(exc)
        if not isinstance(dispatched, dict) or not dispatched.get("shouldDispatch"):
            if isinstance(dispatched, dict) and dispatched.get("state") == "settled":
                try:
                    published = await meter.embedding_result_for_publish(
                        operation, parsed.payload_sha256
                    )
                except Exception as exc:
                    return _meter_problem(exc)
                if (
                    isinstance(published, dict)
                    and isinstance(published.get("result"), dict)
                    and published.get("publish") is True
                ):
                    return JSONResponse(
                        published["result"], headers={"Cache-Control": "no-store"}
                    )
            return _problem(
                202, "brain_embedding_pending_reconciliation", retry_after=15
            )

        try:
            reply = await provider(parsed, key)
            try:
                evidence = parse_response(reply, len(parsed.inputs), parsed.token_bound)
            except ProviderAmbiguousFailure as exc:
                request_id = reply.request_id
                if request_id is None:
                    try:
                        candidate = _json_loads(reply.raw).get("id")
                        if isinstance(candidate, str) and PROVIDER_ID.fullmatch(
                            candidate
                        ):
                            request_id = candidate
                    except (
                        AttributeError,
                        RecursionError,
                        UnicodeDecodeError,
                        json.JSONDecodeError,
                        ValueError,
                    ):
                        pass
                exc.provider_request_id = request_id
                exc.response_sha256 = hashlib.sha256(reply.raw).hexdigest()
                raise
        except ProviderCleanRefusal as exc:
            try:
                await meter.embedding_clean_rejection(
                    operation,
                    parsed.payload_sha256,
                    exc.status,
                    f"provider_{exc.status}",
                )
            except Exception:
                return _problem(503, "brain_embedding_unavailable")
            return _problem(
                429 if exc.status == 429 else 502,
                "brain_embedding_provider_refused",
            )
        except ProviderAmbiguousFailure as exc:
            try:
                await meter.embedding_mark_ambiguous(
                    operation,
                    parsed.payload_sha256,
                    exc.reason,
                    exc.provider_request_id,
                    exc.response_sha256,
                )
            except Exception:
                log.warning(
                    "embedding ambiguous outcome could not be fenced operation=%s",
                    operation,
                )
            return _problem(
                503, "brain_embedding_pending_reconciliation", retry_after=900
            )

        try:
            settled = await meter.embedding_record_evidence(
                operation=operation,
                payload_sha256=parsed.payload_sha256,
                response_sha256=evidence.response_sha256,
                provider_request_id=evidence.provider_request_id,
                prompt_tokens=evidence.prompt_tokens,
                total_tokens=evidence.total_tokens,
                provider_cost_usd=str(evidence.cost_usd),
                evidence_origin="openrouter_response",
                result=evidence.body,
            )
        except Exception as exc:
            # The receipt may have committed. A replay re-reads the durable result;
            # this request never exposes provider bytes before settlement commits.
            log.warning(
                "embedding settlement unavailable operation=%s type=%s",
                operation,
                type(exc).__name__,
            )
            return _problem(503, "brain_embedding_unavailable")
        if not (
            isinstance(settled, dict)
            and settled.get("state") == "settled"
            and not settled.get("suppressed")
            and not settled.get("tariffMismatch")
        ):
            return _problem(503, "brain_embedding_suppressed")
        try:
            published = await meter.embedding_result_for_publish(
                operation, parsed.payload_sha256
            )
        except Exception as exc:
            return _meter_problem(exc)
        if (
            isinstance(published, dict)
            and isinstance(published.get("result"), dict)
            and published.get("publish") is True
        ):
            return JSONResponse(
                published["result"], headers={"Cache-Control": "no-store"}
            )
        return _problem(503, "brain_embedding_suppressed")

    app.add_api_route(PATH, route, methods=["POST"], include_in_schema=False)
    app.state.atum_embedding_route = True
