"""Proton metering around every managed AI call (spec/proton-ledger/v1).

Before the call: drop client fields that could change the cost (a reasoning effort the
alias lists is re-sent in the provider's own field), cap the output, add the protected
instructions, estimate everything billed as input (tools, schemas and
images too) and hold the worst case. After success: settle the actual cost
(provider-reported when available, else from token usage and the pinned prices, else
the full hold; never free), retrying with the same idempotency key. A stream the client
abandoned is settled at what OpenRouter finally billed for that generation (it keeps
generating after a disconnect), or its full hold when that is unknown. The protected
Google route never settles above its pinned price (its tokens at that price, else its
hold's worst case at that price), and settles a call that failed after output reached the
client then, rather than leaving it for the sweep. After a
failure before any output reached the client: release, except company turns, which
release only on proof of non-dispatch or a definitive refusal. Holds nobody closes (a restart,
a crash, a settlement that kept failing) are charged in full by the ledger's
settle_stale_usage_hold, which this process runs on a schedule, one hold per call.

Only holds this process opened can be closed: they live in a server-side registry
keyed by a random hold key, and any atum_* metadata a client sends is discarded.

The protected Google route (google_route.py) is checked here too, just before every
provider call: a call of a protected request that is not exactly the pinned route is
refused, and its hold released, before the provider sees a byte.
"""

from __future__ import annotations

import asyncio
import copy
import json
import logging
import math
import os
import re
import time
import uuid
from datetime import datetime
from decimal import Decimal
from typing import Any

import httpx

import litellm
from fastapi import HTTPException
from litellm.integrations.custom_logger import CustomLogger

from atum_gateway import company_turn, google_route
from atum_gateway.cloud import MANAGED_ALIASES, cloud_headers
from atum_gateway.company_work import CompanyWorkHeaders, company_work_enabled
from atum_gateway.context import current_request, protected_call, request_received
from atum_gateway.http_client import borrowed_async_client
from atum_gateway.store import protected_prefix, store_mode_off
from atum_gateway.ledger import LedgerError, PetDraftError
from atum_gateway.mac_cap import AgentClaimError, agent_claim, daily_cap_body
from atum_gateway.pricing import ModelPrice, hold_micro_protons, usd_to_micro_protons
from atum_gateway.pet import (HATCH_ALIAS, HATCH_MAX_CALLS_PER_ROUND,
                              HATCH_MAX_INPUT_TOKENS, HATCH_MAX_REQUEST_BYTES, HATCH_MAX_ROUND_CEILING,
                              operation_id, reservation_id)
from atum_gateway.settings import ledger, settings

log = logging.getLogger("atum.gateway")
if not log.handlers:  # LiteLLM leaves the root at WARNING; settlement records are INFO
    _handler = logging.StreamHandler()
    _handler.setFormatter(logging.Formatter("%(asctime)s atum.gateway %(levelname)s %(message)s"))
    log.addHandler(_handler)
    log.setLevel(logging.INFO)
    log.propagate = False

BILLED_CALL_TYPES = {"completion", "acompletion"}
DENIALS = {
    "ledger_insufficient_protons": (402, "insufficient_protons"),
    "ledger_unknown_principal": (403, "atum_no_account"),
    # Matrix Mac attribution.  `daily_cap_exhausted` carries the structured 1.11 facts and is
    # raised separately so its diagnostic body is never flattened into a status line.
    "matrix_denied": (403, "atum_agent_denied"),
    "matrix_hold_conflict": (409, "atum_agent_conflict"),
    "matrix_invalid": (400, "atum_agent_invalid"),
}
# OpenAI chat-completion fields a client may send; anything else (extra_body, reasoning
# or provider overrides) could change what the provider bills, so it is dropped.
CLIENT_FIELDS = frozenset({
    "model", "messages", "max_tokens", "max_completion_tokens", "temperature", "top_p", "stream",
    "stream_options", "stop", "presence_penalty", "frequency_penalty", "tools", "tool_choice",
    "parallel_tool_calls", "response_format", "seed", "user", "n", "best_of", "metadata", "logit_bias",
})
# LiteLLM parameters a client can reach (through the body, a query parameter or request
# headers: x-litellm-*, anthropic-*, Cache-Control) that change timeouts, retries, routing,
# caching, headers or credentials, and so what the provider bills. `client_side_timeout` is
# LiteLLM's note that the client chose the timeout; with the client's timeout dropped, the
# deployment's applies, so the note would be false.
LITELLM_OVERRIDES = frozenset({
    "timeout", "stream_timeout", "num_retries", "max_retries", "fallbacks", "context_window_fallback_dict",
    "api_base", "base_url", "api_key", "api_version", "headers", "extra_headers", "mock_response",
    "custom_llm_provider", "client_side_timeout", "keepalive_seconds", "provider_specific_header", "ttl",
})
# Reasoning effort. A client asks with the OpenAI field `reasoning_effort`; it is never
# forwarded as sent. The hook reads it, drops it (and any raw provider field a client sends
# for the same thing), checks it against the alias's `efforts` in atum-models.yaml, and only
# then writes the provider's own field itself: every alias that lists efforts is served
# through OpenRouter, whose field is `reasoning: {effort}` (LiteLLM drops `reasoning_effort`
# for models its price list doesn't know, such as the GPT-6 aliases). An explicit
# unsupported value is refused before a hold or provider call; omission uses default.
CLIENT_EFFORT = "reasoning_effort"
PROVIDER_EFFORT = "reasoning"
UNSPECIFIED_EFFORT = object()
OPENROUTER_SHELF = MANAGED_ALIASES - {"default"}
ATTRIBUTED_SHELF = OPENROUTER_SHELF - {"nguyet-thuc", "nhat-thuc"}
# Non-cloud SQL admission has no model identity; S3 activation must open this gate.
CURATED_CLOUD_ONLY = frozenset({"muse"}) | ATTRIBUTED_SHELF
# Metadata the router writes for itself (the call's model group, the group a fallback came
# from). A client's value means nothing and is discarded; nothing here trusts either name.
ROUTER_METADATA = frozenset({"model_group", "original_model_group"})
# What the managed models' catalogue lists as input (spec/model-choice policy rows:
# file, image, text), plus text. Audio and video come with a model that advertises them.
PRICED_PARTS = frozenset({"text", "image_url", "file"})
# Pet drafts keep their own fixed subsidy shape: text and images only.
HATCH_PRICED_PARTS = frozenset({"text", "image_url"})
IMAGE_TOKENS = 6_000  # per image, above Gemini's tiling of a large image (258 tokens per tile)
MAX_IMAGES = 8
IMAGE_URL = re.compile(r"^(https://\S+|data:image/(png|jpeg|jpg|webp|gif|heic|heif);base64,)", re.IGNORECASE)
# A file part whose content is inline (OpenRouter's `file_data` data URL) can be priced from
# its bytes; a URL or provider file id cannot, and is refused before any hold.
FILE_DATA = re.compile(r"^data:[^,\s]+;base64,\S", re.IGNORECASE)
# The gateway buffers each request body in its own memory (2 GiB, many calls in flight), so
# per request the total encoded bytes of inline `file` parts are capped here whatever the
# model's context budget: a request over this ceiling is refused before any hold, like the
# hatch's HATCH_MAX_REQUEST_BYTES. A memory guard for the shared gateway, not a pricing rule
# (the hold already counts these bytes); a file part's total tokens must also fit the
# selected alias's context budget.
MAX_INLINE_FILE_BYTES = 32 * 1024 * 1024
STALE_MINUTES = 15
# OpenRouter finalizes a generation's bill after the stream ends, even one a client left
# (GET <OpenRouter>/generation, google_route.generation_url()).
RECONCILE_DELAYS = (15, 45, 120)  # seconds; all well inside STALE_MINUTES
_reconciling: set[asyncio.Task] = set()
SWEEP_SECONDS = 300
SETTLE_ATTEMPTS = 3
# One ledger attempt, connection included, never waits longer than this (F2): a hold, a
# settlement or a release. Settle and release also keep their idempotent retries.
HOLD_TIMEOUT_SECONDS = 10
# A hold whose acknowledgment never came (or whose release failed) may still be open:
# replay its key after these delays and release it, so a call that never reached the
# provider is not charged by the sweep. Only these ledger answers mean nothing is held.
ORPHAN_DELAYS = (5, 30, 120)
NOTHING_HELD = frozenset({"ledger_insufficient_protons", "ledger_unknown_principal",
    "ledger_idempotency_conflict", "daily_cap_exhausted", "matrix_denied",
    "matrix_hold_conflict", "matrix_invalid"})
# A provider's response id as it may appear in a log line: nothing that could forge one.
LOGGABLE_ID = re.compile(r"[A-Za-z0-9._:-]{1,100}")


class OpenHold:
    # Not a dataclass: LiteLLM loads this file by path without registering the module,
    # and dataclasses need sys.modules to resolve annotations (startup then fails).
    __slots__ = ("hold", "amount", "model", "stream", "streamed", "created", "received", "hold_seconds",
                 "first_byte", "cloud_reservation", "cloud_request_key", "company_work_reservation",
                 "turn", "pet_reservation", "ceiling", "pending_release", "cloud_expires_at")

    def __init__(self, hold: str, amount: int, model: str, stream: bool = False, received: float | None = None,
                 hold_seconds: float | None = None, cloud_reservation: str | None = None, cloud_request_key: str | None = None,
                 company_work_reservation: str | None = None):
        self.hold, self.amount, self.model, self.stream = hold, amount, model, stream
        self.streamed = False
        self.created = time.monotonic()
        # For the settlement log (time.monotonic()): when the request reached this layer,
        # how long its hold took, and when its first streamed chunk went to the client.
        self.received = received if received is not None else self.created
        self.hold_seconds = hold_seconds
        self.first_byte = None
        self.cloud_reservation = cloud_reservation
        self.cloud_request_key = cloud_request_key
        self.company_work_reservation = company_work_reservation
        self.turn: company_turn.Call | None = None
        self.pet_reservation = None
        self.pending_release = False
        self.cloud_expires_at = None
        # The protected Google route only: the hold's worst case (estimated input plus the
        # output cap) at the pinned price, without the hold's safety margin. A call whose
        # tokens are never known settles at no more than this.
        self.ceiling: int | None = None


_open: dict[str, OpenHold] = {}
_sweeper: asyncio.Task | None = None


def _hold_key(container: dict) -> str | None:
    params = container.get("litellm_params") or {}
    for candidate in (params.get("metadata"), container.get("metadata"), container.get("litellm_metadata")):
        if isinstance(candidate, dict) and isinstance(candidate.get("atum_hold_key"), str):
            return candidate["atum_hold_key"]
    return None


def _usage(response: Any) -> dict:
    usage = getattr(response, "usage", None)
    if usage is None and isinstance(response, dict):
        usage = response.get("usage")
    if usage is None:
        return {}
    return usage if isinstance(usage, dict) else usage.model_dump() if hasattr(usage, "model_dump") else dict(usage)


def _usage_cost_usd(usage: dict, observed_usd: Decimal | None = None) -> Decimal | None:
    """The transport receipt first: LiteLLM's reassembled usage drops the BYOK flag and
    upstream cost but keeps OpenRouter's fee, which alone would undercharge a BYOK call."""
    if observed_usd is not None and observed_usd.is_finite() and observed_usd > 0:
        return observed_usd
    return company_turn.usage_cost_usd(usage)


def _response_id(response: Any) -> str | None:
    value = getattr(response, "id", None) if not isinstance(response, dict) else response.get("id")
    return value if isinstance(value, str) else None


def _generation(response: Any) -> str:
    """The provider's id for the answer (OpenRouter's generation), safe to log, or '-'."""
    value = _response_id(response)
    return value if value and LOGGABLE_ID.fullmatch(value) else "-"


def _ms(seconds: float | None) -> str:
    return "-" if seconds is None or seconds < 0 else str(round(seconds * 1000))


def _timing(entry: OpenHold, details: dict | None = None) -> str:
    """How long the caller waited, for the log line that closes a call:
    - wait_ms: from authentication until the first chunk is handed on toward the client
      (before the socket write); for a call that does not stream, or has not streamed yet,
      until now (its answer, or its failure);
    - hold_ms: the ledger hold;
    - provider_ms: from LiteLLM's request to the provider until the provider's first chunk
      (network, OpenRouter and the model), or its whole answer when the call does not
      stream, when LiteLLM recorded both.
    The gateway's own share of the wait is wait_ms minus provider_ms. Never raises, so it
    can never stand in the way of settling."""
    try:
        first = entry.first_byte if entry.first_byte is not None else time.monotonic()
        provider = None
        started = (details or {}).get("api_call_start_time")
        first_chunk = (details or {}).get("completion_start_time")
        if isinstance(started, datetime) and isinstance(first_chunk, datetime):
            provider = (first_chunk - started).total_seconds()
        return f"wait_ms={_ms(first - entry.received)} hold_ms={_ms(entry.hold_seconds)} provider_ms={_ms(provider)}"
    except Exception:
        return "wait_ms=- hold_ms=- provider_ms=-"


def _tokens(record: dict, native: str, plain: str) -> int | None:
    for name in (native, plain):
        value = record.get(name)
        if isinstance(value, int) and not isinstance(value, bool) and value >= 0:
            return value
    return None


async def generation_bill(generation: str | None) -> tuple[Decimal, dict] | None:
    """What OpenRouter billed for one generation once it is final, and its final token
    counts as usage ({} when the record has none); None if unknown. Billing counts native
    tokens, so those come first."""
    api_key = os.environ.get("OPENROUTER_API_KEY")
    if not api_key or not generation or not re.fullmatch(r"gen-[A-Za-z0-9-]{8,100}", generation):
        return None
    try:
        async with borrowed_async_client(timeout=10, httpx_module=httpx) as client:
            response = await client.get(google_route.generation_url(), params={"id": generation},
                                        headers={"Authorization": f"Bearer {api_key}"})
        if response.status_code != 200:
            return None
        record = response.json().get("data") or {}
        total = company_turn.nonnegative_usd(record.get("total_cost"))
        if total is None:
            return None
        if record.get("is_byok") is True:
            upstream = company_turn.nonnegative_usd(record.get("upstream_inference_cost"))
            if upstream is not None:
                total += upstream
            elif total == 0:
                return None  # OpenRouter hasn't finalized the upstream bill yet.
        prompt = _tokens(record, "native_tokens_prompt", "tokens_prompt")
        completion = _tokens(record, "native_tokens_completion", "tokens_completion")
        usage = {"prompt_tokens": prompt, "completion_tokens": completion} if None not in (prompt, completion) else {}
        return total, usage
    except Exception:
        return None


async def generation_cost(generation: str | None) -> Decimal | None:
    """What OpenRouter billed for one generation, once it is final; None if unknown."""
    bill = await generation_bill(generation)
    return bill[0] if bill is not None else None


def _pinned_cap(entry: "OpenHold", cost: int, source: str, usage: dict | None) -> tuple[int, str]:
    """The protected Google route never settles above the pinned price: its tokens at that
    price when they are known, else the worst case its hold covered at that price. Any
    higher charge is cut to it, and the error line is the alert. Other aliases unchanged."""
    if entry.model != google_route.ALIAS:
        return cost, source
    pinned, basis = (pinned_charge(entry.model, usage) if usage else None), "tokens"
    if pinned is None:
        pinned, basis = entry.ceiling, "worst_case"
    if pinned is not None and cost > pinned:
        log.error("atum_google_price_exceeded hold=%s cost=%d pinned=%d basis=%s", entry.hold, cost, pinned, basis)
        return pinned, "pinned_price"
    return cost, source


async def _reconcile(entry: "OpenHold", key: str, generation: str | None, timing: str = "") -> None:
    if entry.pet_reservation:
        await _close(entry, key, entry.amount)
        return
    if entry.cloud_reservation:
        # A cloud grant is single-task bounded.  Once a streamed result is uncertain,
        # retain its full allocation rather than querying a third-party billing API and
        # accidentally treating an unresolved charge as free.
        await _close(entry, key, entry.amount)
        return
    # Only the generation record's final tokens price an abandoned answer: what streamed
    # before the client left is a part of it (the provider keeps generating).
    for delay in RECONCILE_DELAYS if generation else ():
        await asyncio.sleep(delay)
        bill = await generation_bill(generation)
        if bill is not None and (entry.turn is None or bill[0] > 0):
            cost, usage = bill
            amount, source = _pinned_cap(entry, min(usd_to_micro_protons(cost, settings().rates), entry.amount),
                                         "reconciled", usage)
            log.info("settle hold=%s held=%d charged=%d source=%s generation=%s %s",
                     entry.hold, entry.amount, amount, source, generation, timing)
            await _close(entry, key, amount)
            return
    if entry.turn is not None:
        # Only SQL may finalize an uncertain turn allocation, at its call deadline.
        return
    amount, source = _pinned_cap(entry, entry.amount, "abandoned_unreconciled", None)
    log.info("settle hold=%s held=%d charged=%d source=%s %s", entry.hold, entry.amount, amount, source, timing)
    await _close(entry, key, amount)


def _reconcile_later(entry: "OpenHold", key: str, generation: str | None, timing: str = "") -> None:
    task = asyncio.get_running_loop().create_task(_reconcile(entry, key, generation, timing))
    _reconciling.add(task)
    task.add_done_callback(_reconciling.discard)


def _client_disconnected(container: dict) -> bool:
    """LiteLLM flags a client that left mid-stream before it bills the partial answer."""
    params = container.get("litellm_params") or {}
    return any(isinstance(m, dict) and m.get("client_disconnected") is True
               for m in (params.get("metadata"), container.get("metadata"), container.get("litellm_metadata")))


def _finished(response: Any) -> bool:
    """Whether the provider ended the answer itself (stop, length, tool calls)."""
    choices = getattr(response, "choices", None)
    if choices is None and isinstance(response, dict):
        choices = response.get("choices")
    for choice in choices or []:
        reason = getattr(choice, "finish_reason", None) if not isinstance(choice, dict) else choice.get("finish_reason")
        if reason:
            return True
    return False


def charge_for(held: int, model: str, usage: dict) -> int:
    """The call's cost in micro-Protons, uncapped; the caller settles at most `held`.
    OpenRouter's reported cost is what Atum is billed. Without it, the token usage at the
    alias's pinned price. LiteLLM's own price list is not used: it may not know the model
    behind an alias (the GPT-6 models are newer than the pinned image) and then reports 0,
    which would make the call free."""
    # OpenRouter usage accounting: what we are billed. Every served model is paid, so a
    # reported 0 is an accounting gap, never a free call: it falls through to the price.
    cost = _usage_cost_usd(usage)
    if cost is not None:
        return usd_to_micro_protons(cost, settings().rates)
    pinned = pinned_charge(model, usage)
    return pinned if pinned is not None else held


def pinned_charge(model: str, usage: dict) -> int | None:
    """The call's token usage at the alias's pinned price, in micro-Protons; None without
    a price or token counts."""
    s = settings()
    price = s.models.get(model)
    if price is None or usage.get("prompt_tokens") is None:
        return None
    return usd_to_micro_protons(
        price.usd(int(usage.get("prompt_tokens") or 0), int(usage.get("completion_tokens") or 0)), s.rates)


def reasoning_effort(price: ModelPrice, requested: Any) -> str | None:
    """Reject an explicit unsupported effort before any hold or provider call."""
    if requested is UNSPECIFIED_EFFORT:
        return None
    if not isinstance(requested, str) or requested not in price.efforts:
        raise HTTPException(status_code=400, detail={"code": "atum_invalid_effort", "allowed": list(price.efforts)})
    return requested


def client_reasoning_effort(data: dict, body: dict) -> Any:
    """Read one requested level; raw provider objects are still dropped below.

    The explicit OpenAI scalar wins when both forms are present. Never fall back
    from an invalid scalar to a different (possibly billable) nested choice.
    """
    requested = data.get(CLIENT_EFFORT, body.get(CLIENT_EFFORT, UNSPECIFIED_EFFORT))
    if requested is not UNSPECIFIED_EFFORT:
        return requested
    nested = data.get(PROVIDER_EFFORT, body.get(PROVIDER_EFFORT))
    return nested.get("effort", UNSPECIFIED_EFFORT) if isinstance(nested, dict) else UNSPECIFIED_EFFORT


def input_tokens(data: dict, priced_parts: frozenset[str] = PRICED_PARTS,
                 file_context_tokens: int | None = None) -> int:
    """Everything billed as input, estimated from above: messages, tools, schemas, images,
    and the encoded size of inline file parts. `file_context_tokens`: the alias's context
    budget; file tokens that cannot fit it are refused here, and so is an inline payload
    over MAX_INLINE_FILE_BYTES whatever the budget (shared gateway memory)."""
    images, file_chars, messages = 0, 0, []
    for message in data.get("messages") or []:
        content = message.get("content") if isinstance(message, dict) else None
        if isinstance(content, list):
            parts = []
            for part in content:
                kind = part.get("type") if isinstance(part, dict) else None
                if kind not in priced_parts:
                    raise HTTPException(status_code=400, detail="atum_unsupported_content")
                if kind == "image_url":
                    url = (part.get("image_url") or {}).get("url") if isinstance(part.get("image_url"), dict) else part.get("image_url")
                    if not isinstance(url, str) or not IMAGE_URL.match(url):
                        raise HTTPException(status_code=400, detail="atum_unsupported_content")
                    images += 1
                elif kind == "file":
                    file = part.get("file")
                    encoded = file.get("file_data") if isinstance(file, dict) else None
                    if not isinstance(encoded, str) or not FILE_DATA.match(encoded):
                        raise HTTPException(status_code=400, detail="atum_unsupported_content")
                    file_chars += len(encoded)
                else:
                    parts.append(part)
            message = {**message, "content": parts}
        messages.append(message)
    if file_chars > MAX_INLINE_FILE_BYTES:
        raise HTTPException(status_code=400, detail="atum_input_too_large")
    if file_context_tokens is not None and file_chars // 3 > file_context_tokens:
        raise HTTPException(status_code=400, detail="atum_context_too_large")
    if images > MAX_IMAGES:
        raise HTTPException(status_code=400, detail="atum_too_many_images")
    extras = {k: data[k] for k in ("tools", "functions", "response_format", "tool_choice") if data.get(k)}
    # Dense text can tokenize to more than one token per three UTF-8 bytes.
    # Keep both the native count and the serialized floor for structured extras.
    counted = litellm.token_counter(messages=messages) if messages else 0
    by_size = len(json.dumps([messages, extras], ensure_ascii=False, default=str).encode()) // 3 + 1
    # A file is billed by what the provider parses out of it, so its encoded bytes are
    # counted at the same three-bytes-per-token bound rather than forwarding them to the
    # counter (transport bytes must not change the count on their own).
    return max(counted, by_size) + images * IMAGE_TOKENS + file_chars // 3


def hatch_input_tokens(data: dict) -> int:
    """Price a normalized vision request without charging base64 transport bytes.

    ``input_tokens`` already adds the conservative fixed visual-token allowance.
    A base64 image itself is transport encoding, so it cannot make the round
    ceiling vary with its bytes; its separately bounded request size still
    protects the gateway.
    """
    try:
        encoded = json.dumps(data.get("messages") or [], ensure_ascii=False).encode()
    except (TypeError, ValueError):
        raise HTTPException(status_code=400, detail="atum_pet_invalid_request") from None
    if len(encoded) > HATCH_MAX_REQUEST_BYTES:
        raise HTTPException(status_code=400, detail="atum_pet_input_too_large")
    sanitized = copy.deepcopy(data)
    for message in sanitized.get("messages") or []:
        if not isinstance(message, dict) or not isinstance(message.get("content"), list):
            continue
        for part in message["content"]:
            if not isinstance(part, dict) or part.get("type") != "image_url":
                continue
            value = part.get("image_url")
            if isinstance(value, dict) and isinstance(value.get("url"), str):
                value["url"] = "data:image/jpeg;base64,"
            elif isinstance(value, str):
                part["image_url"] = "data:image/jpeg;base64,"
    return input_tokens(sanitized, HATCH_PRICED_PARTS)


async def _close(entry: OpenHold, key: str, amount: int | None, fallback: bool = False) -> bool:
    """Settles `amount` (None releases), retrying the same idempotency key. `fallback`: the
    caller will retry in the background, so a failure here is not yet a sweep charge."""
    op, suffix = ("settle", ":settle") if amount is not None else ("release", ":release")
    for attempt in range(SETTLE_ATTEMPTS):
        try:
            if entry.pet_reservation is not None:
                # A failed/ambiguous upstream call may have been billed.  The platform,
                # never the customer, conservatively books its full fixed ceiling.
                await asyncio.wait_for((await ledger()).pet_draft_settle(
                    entry.pet_reservation, entry.amount if amount is None else amount), HOLD_TIMEOUT_SECONDS)
                return True
            if entry.turn is not None:
                await asyncio.wait_for((await ledger()).company_turn_charge_model(
                    entry.turn.reservation, key, 0 if amount is None else amount), HOLD_TIMEOUT_SECONDS)
                return True
            if entry.company_work_reservation is not None:
                await asyncio.wait_for((await ledger()).company_work_charge_model(entry.company_work_reservation,
                  entry.cloud_request_key or key, 0 if amount is None else amount), HOLD_TIMEOUT_SECONDS)
                return True
            if entry.cloud_reservation is not None:
                await asyncio.wait_for((await ledger()).cloud_charge_model(entry.cloud_reservation,
                  entry.cloud_request_key or key, 0 if amount is None else amount), HOLD_TIMEOUT_SECONDS)
                return True
            await asyncio.wait_for(_close_once(entry, key + suffix, amount), HOLD_TIMEOUT_SECONDS)
            return True
        except LedgerError as exc:
            if exc.code == "ledger_hold_not_open":  # the sweep or a replay already closed it
                log.info("%s %s: already closed (a late callback after the stale sweep)", op, entry.hold)
                return True
            log.warning("%s %s attempt %d: %s", op, entry.hold, attempt + 1, exc.code)
        except Exception as exc:  # connection loss, pool exhaustion, a bounded wait that ran out
            log.warning("%s %s attempt %d: %s", op, entry.hold, attempt + 1, type(exc).__name__)
        if attempt + 1 < SETTLE_ATTEMPTS:
            await asyncio.sleep(0.5 * (attempt + 1))
    if fallback:
        log.warning("%s %s failed; retrying in the background", op, entry.hold)
    else:
        log.error("%s %s failed; settle_stale_usage_hold will charge the reservation", op, entry.hold)
    return False


async def _release_company_call(entry: OpenHold, key: str) -> None:
    # SQL charges unresolved allocations at their ceiling. Keep a failed
    # zero-charge release for the existing sweeper until it is recorded.
    entry.pending_release = True
    if await _close(entry, key, 0, fallback=True):
        _open.pop(key, None)


async def _close_once(entry: OpenHold, key: str, amount: int | None) -> None:
    client = await ledger()
    if amount is None:
        await client.release(entry.hold, key)
    else:
        await client.settle_usage(entry.hold, amount, key)


async def sweep_once(limit: int = 100) -> int:
    """Charges abandoned usage holds one per call (each its own transaction)."""
    settled = 0
    client = None
    try:
        client = await ledger()
        while settled < limit and await client.settle_stale_usage_hold(STALE_MINUTES):
            settled += 1
        if settled:
            log.warning("charged %d abandoned usage holds their reservation", settled)
    except Exception as exc:
        log.warning("stale usage sweep failed after %d: %s", settled, type(exc).__name__)
    if hasattr(client, "_admission"):
        client._admission.expire()
    cutoff = time.monotonic() - 2 * STALE_MINUTES * 60
    for key, entry in list(_open.items()):
        if entry.pending_release:
            expired = entry.cloud_expires_at is not None and entry.cloud_expires_at <= time.time()
            if not expired and not await _close(entry, key, None):
                continue
            _open.pop(key, None)
        elif entry.created < cutoff:
            _open.pop(key, None)
            if entry.cloud_reservation is not None and hasattr(client, "_admission"):
                # Unknown provider usage remains conservatively committed in SQL.
                # It is no longer an outstanding local call that can free capacity.
                client._admission.settled(entry.cloud_reservation, key, entry.amount)
    return settled


async def _sweep_forever() -> None:
    while True:
        await asyncio.sleep(SWEEP_SECONDS)
        try:
            await sweep_once()
        except asyncio.CancelledError:
            raise
        except Exception as exc:
            log.error("stale usage sweeper iteration failed: %s", type(exc).__name__)


def _admission_deadline(request, received: float) -> float:
    # SDK callers advertise their effective read timeout. Headerless callers
    # use 120s, below the controller's 125s setup timeout.
    seconds = math.inf
    if request is not None:
        # OpenAI Python sends read-timeout. Keep the older header supported too.
        for header in ("x-stainless-read-timeout", "x-stainless-timeout"):
            try:
                value = float(request.headers.get(header, math.inf))
                if math.isfinite(value) and value >= 0:
                    seconds = min(seconds, value)
            except (TypeError, ValueError):
                pass
    return received + (seconds if math.isfinite(seconds) else 120.0) - 5.0


async def _client_gone() -> bool:
    """Whether the HTTP client of this request has already disconnected (F1)."""
    request = current_request.get()
    if request is None:
        return False
    try:
        return await request.is_disconnected()
    except Exception:
        return False


async def _hold(principal: str, amount: int, key: str, agent: str | None = None) -> dict:
    return await asyncio.wait_for(_hold_once(principal, amount, key, agent), HOLD_TIMEOUT_SECONDS)


async def _hold_once(principal: str, amount: int, key: str, agent: str | None = None) -> dict:
    client = await ledger()
    if agent is None:
        return await client.hold(principal, amount, "usage", key)
    return await client.mac_model_hold(principal, agent, amount, key)


async def _release_unacknowledged(principal: str, amount: int, key: str, reason: str,
                                  agent: str | None = None) -> None:
    """Replays a hold by its key (the ledger returns the one it committed, or makes one) and
    releases it: the caller was refused or has gone, nothing reached the provider. Keeps
    trying through transient ledger failures; stops only on success or proof that nothing
    can be held under this key. An attributed Mac hold is replayed through the same atomic
    function, so a commit-then-lost-ack hold stays attributed and a never-committed hold is
    refused by the current cap instead of being created unattributed. Its cap/identity
    refusals mean nothing was held under this key."""
    for delay in ORPHAN_DELAYS:
        await asyncio.sleep(delay)
        try:
            held = await _hold(principal, amount, key, agent)
        except LedgerError as exc:
            if exc.code in NOTHING_HELD:
                return
            continue
        except Exception:
            continue
        if await _close(OpenHold(held["hold"], amount, ""), key, None, fallback=True):
            log.info("release hold=%s reason=%s (background)", held["hold"], reason)
            return
    log.error("hold key=%s not released (%s); settle_stale_usage_hold will close it", key, reason)


def _release_later(principal: str, amount: int, key: str, reason: str,
                   agent: str | None = None) -> None:
    task = asyncio.get_running_loop().create_task(
        _release_unacknowledged(principal, amount, key, reason, agent))
    _reconciling.add(task)
    task.add_done_callback(_reconciling.discard)


def _ensure_sweeper() -> None:
    global _sweeper
    if _sweeper is None or _sweeper.done():
        _sweeper = asyncio.get_running_loop().create_task(_sweep_forever())


def _inert(callback: Any) -> bool:
    """A CustomLogger whose provider-call hook, as LiteLLM will call it, is the base no-op."""
    if not isinstance(callback, CustomLogger):
        return False
    hook = getattr(callback, "async_pre_call_deployment_hook", None)
    return getattr(hook, "__func__", None) is CustomLogger.async_pre_call_deployment_hook


class ProtonMeter(CustomLogger):
    async def async_pre_call_hook(self, user_api_key_dict, cache, data: dict, call_type: str):
        received = request_received.get() or time.monotonic()
        protected_call.set(None)  # this request's own state only (set below for the protected alias)
        company_turn.current_call.set(None)
        params = data.get("litellm_params")
        for container in (data.get("metadata"), data.get("litellm_metadata"),
                          params.get("metadata") if isinstance(params, dict) else None):
            if isinstance(container, dict):
                for name in [k for k in container if str(k).startswith("atum_") or k in ROUTER_METADATA]:
                    del container[name]
        if call_type not in BILLED_CALL_TYPES:
            raise HTTPException(status_code=400, detail="atum_unsupported_call")
        client_body = (data.get("proxy_server_request") or {}).get("body") or {}
        requested_effort = client_reasoning_effort(data, client_body)
        for name in (set(client_body) - CLIENT_FIELDS) | LITELLM_OVERRIDES | {"extra_body", CLIENT_EFFORT, PROVIDER_EFFORT}:
            data.pop(name, None)
        s = settings()
        request = current_request.get()
        cloud = cloud_headers(request) if request is not None else None
        alias = data.get("model", "")
        if isinstance(cloud, company_turn.CompanyTurnHeaders):
            if not company_turn.company_turn_enabled():
                raise HTTPException(403, "capability_off")
            if alias != company_turn.ALIAS:
                raise HTTPException(403, "atum_company_turn_model_denied")
            # LiteLLM copies incoming headers into its logging metadata.
            for container in (data.get("metadata"), data.get("litellm_metadata"), data.get("proxy_server_request")):
                if isinstance(container, dict) and isinstance(container.get("headers"), dict):
                    container["headers"] = {k: v for k, v in container["headers"].items()
                                            if k.lower() != company_turn.HEADER}
        elif (user_api_key_dict.metadata or {}).get("atum_company_turn"):
            raise HTTPException(401, "atum_company_turn_unauthorized")
        # Google-protected remains device-only. H-M expands only the curated
        # managed aliases and never creates a cloud Google credential/data path.
        if cloud is not None and alias == google_route.ALIAS:
            raise HTTPException(status_code=403, detail="atum_cloud_budget_denied")
        if cloud is None and alias in CURATED_CLOUD_ONLY:
            raise HTTPException(status_code=403, detail="atum_cloud_unauthorized")
        if cloud is None and alias == "default":
            raise HTTPException(status_code=403, detail="atum_cloud_unauthorized")
        price = s.models.get(alias)
        if price is None:
            raise HTTPException(status_code=400, detail="atum_unknown_model")
        protected = google_route.Call() if alias == google_route.ALIAS else None
        if protected is not None:
            # The provider-call check (async_pre_call_deployment_hook) holds every provider
            # call of this request to exactly the protected route, whatever model group or
            # retry it ends up in. It finds this request by the ContextVar, the mark and
            # the hold, all set here and none by a client.
            protected_call.set(protected)
            data.setdefault("metadata", {})[google_route.MARK] = True
        principal = (user_api_key_dict.metadata or {}).get("atum_principal") or user_api_key_dict.user_id
        # One completion per call: several choices would multiply the cost past the hold.
        for multiple in ("n", "best_of"):
            if data.get(multiple) not in (None, 1):
                raise HTTPException(status_code=400, detail="atum_single_completion_only")
        requested = data.pop("max_completion_tokens", None) or data.get("max_tokens")
        if requested is not None and (isinstance(requested, bool) or not isinstance(requested, int) or requested < 1):
            raise HTTPException(status_code=400, detail="atum_invalid_max_tokens")
        effort = reasoning_effort(price, requested_effort)
        # The managed cloud grant pins one explicit effective effort. Preserve
        # the existing human edge's omission bytes; only cloud calls normalize
        # an omitted effort to the catalog default.
        if cloud is not None and effort is None:
            effort = price.default_effort
        ceiling = price.output_cap(effort)
        cap = min(requested, ceiling) if requested else ceiling
        data["max_tokens"] = cap
        if effort is not None:
            data[PROVIDER_EFFORT] = {"effort": effort}
        if alias == HATCH_ALIAS:
            if cloud is not None or not isinstance((user_api_key_dict.metadata or {}).get("atum_principal"), str) or (user_api_key_dict.metadata or {}).get("atum_operator"):
                raise HTTPException(status_code=403, detail="atum_pet_unauthorized")
            if data.get("stream") is True or data.get("tools") or data.get("functions") or data.get("tool_choice"):
                raise HTTPException(status_code=400, detail="atum_pet_invalid_request")
            estimated_input = hatch_input_tokens(data)
            if estimated_input > HATCH_MAX_INPUT_TOKENS:
                raise HTTPException(status_code=400, detail="atum_pet_input_too_large")
            request = current_request.get()
            operation = operation_id(request)
            amount = hold_micro_protons(price, estimated_input, cap, s.rates)
            if amount * HATCH_MAX_CALLS_PER_ROUND > HATCH_MAX_ROUND_CEILING:
                raise HTTPException(status_code=400, detail="atum_pet_budget_exceeded")
            try:
                reserved = await (await ledger()).pet_draft_reserve(principal, operation, amount)
                reservation = reservation_id(reserved["reservation"])
            except PetDraftError as exc:
                status, detail = {
                    "matrix_invalid": (400, "atum_pet_invalid_request"),
                    "pet_daily_limit": (429, "atum_pet_daily_limit"),
                    "pet_draft_denied": (403, "atum_pet_draft_denied"),
                    "pet_unavailable": (403, "atum_pet_unavailable"),
                }.get(exc.code, (503, "atum_pet_unavailable"))
                raise HTTPException(status_code=status, detail=detail) from None
            except (KeyError, TypeError, ValueError):
                raise HTTPException(status_code=503, detail="atum_pet_unavailable") from None
            key = f"pet:{operation}:{uuid.uuid4()}"
            entry = OpenHold("pet", amount, alias, received=received,
                             hold_seconds=time.monotonic() - received)
            entry.pet_reservation = reservation
            _open[key] = entry
            if await _client_gone():
                _open.pop(key, None)
                await _close(entry, key, 0, fallback=True)
                raise HTTPException(status_code=499, detail="atum_client_gone")
            data.setdefault("metadata", {})["atum_hold_key"] = key
            return data
        # Matrix Mac attribution: only an ordinary bearer call may name an agent.  A cloud
        # grant's owner/agent come from its database grant; the pet hatch is a subsidy; the
        # staging operator is an escape hatch.  A present claim on those paths is ignored, not
        # reinterpreted.  On an ordinary call a present but invalid claim is refused before any
        # Store lookup or hold, and never falls back to an unattributed hold.
        operator = bool((user_api_key_dict.metadata or {}).get("atum_operator"))
        claim = None
        if cloud is None and not operator:
            try:
                claim = agent_claim(request.headers if request is not None else {})
            except AgentClaimError:
                raise HTTPException(status_code=403, detail="atum_agent_denied") from None
        if cloud is None and alias in ATTRIBUTED_SHELF and claim is None:
            raise HTTPException(status_code=403, detail="atum_agent_required")
        # Store mode off: a paid binding is refused before any hold (store.store_mode_off);
        # every other call runs exactly as before, with no lookup. Company Work and turns have
        # no personal assistant or paid Store instruction binding (and forbid x-atum-store-*).
        paid_prefix = ("" if isinstance(cloud, (CompanyWorkHeaders, company_turn.CompanyTurnHeaders))
                       else await protected_prefix(principal,request,await ledger(),s,cloud) if s.store_origin
                       else store_mode_off(request) if cloud is None else "")
        prefix = "\n".join(part for part in (s.protected_instructions,paid_prefix) if part)
        if prefix:
            data["messages"] = [{"role": "system", "content": prefix}, *(data.get("messages") or [])]
        # Estimate synchronously: an await here would let later arrivals overtake
        # earlier ones before admission and break the FIFO hold-queue contract.
        estimated = input_tokens(data, file_context_tokens=price.context_tokens)
        # H-M context budgets authorize cloud grants. Existing human aliases
        # retain their prior lifecycle; Hatch keeps its older explicit 12k gate.
        if (cloud is not None or alias in ATTRIBUTED_SHELF) and estimated > price.context_tokens:
            raise HTTPException(status_code=400, detail="atum_context_too_large")
        amount = hold_micro_protons(price, estimated, cap, s.rates)
        key = f"gw:{uuid.uuid4()}"
        _ensure_sweeper()
        if isinstance(cloud, company_turn.CompanyTurnHeaders):
            client = await ledger()
            reservation = await client.company_turn_reserve_model(cloud, alias, amount, key)
            entry = OpenHold("company_turn", amount, alias, stream=data.get("stream") is True,
                             received=received, hold_seconds=time.monotonic() - received)
            entry.turn = company_turn.Call(reservation, key)
            _open[key] = entry
            try:
                if await _client_gone():
                    raise HTTPException(499, "atum_client_gone")
                data.setdefault("metadata", {})["atum_hold_key"] = key
            except BaseException:
                await _release_company_call(entry, key)
                raise
            company_turn.current_call.set(entry.turn)
            return data
        if isinstance(cloud, CompanyWorkHeaders):
            if not company_work_enabled():
                raise HTTPException(status_code=403, detail="capability_off")
            client = await ledger()
            reserved = await client.company_work_reserve_model(cloud, alias, amount, key)
            entry = OpenHold(
                "company_work",
                amount,
                alias,
                stream=data.get("stream") is True,
                received=received,
                hold_seconds=time.monotonic() - received,
                cloud_request_key=key,
                company_work_reservation=reserved.reservation,
            )
            _open[key] = entry
            if await _client_gone():
                await _release_company_call(entry, key)
                raise HTTPException(status_code=499, detail="atum_client_gone")
            data.setdefault("metadata", {})["atum_hold_key"] = key
            return data
        if cloud is not None:
            # This database transaction checks all three live DA credentials and then
            # reserves the bounded request.  It executes before LiteLLM opens upstream.
            def recover(grant, released=False):
                if released:
                    _open.pop(key, None)
                    return
                entry = OpenHold("cloud", amount, alias, received=received,
                    cloud_reservation=grant.reservation, cloud_request_key=key)
                entry.pending_release = True
                entry.cloud_expires_at = grant.expires_at
                _open[key] = entry

            client = await ledger()
            grant = await client.cloud_reserve_model(
                cloud, alias, effort, estimated, cap, amount, key,
                gone=_client_gone, deadline=_admission_deadline(request, received), recover=recover)
            entry = OpenHold("cloud", amount, alias, stream=data.get("stream") is True, received=received,
              hold_seconds=time.monotonic() - received, cloud_reservation=grant.reservation, cloud_request_key=key)
            _open[key] = entry
            data.setdefault("metadata", {})["atum_hold_key"] = key
            return data
        held = None
        holding = time.monotonic()
        for attempt in (1, 2):
            try:
                held = await _hold(principal, amount, key, claim)
                break
            except LedgerError as exc:
                if exc.code == "daily_cap_exhausted":
                    # Terminal, no provider call and no retry: the crossing call already
                    # finished; this one is refused before any hold.  Keep the exception text
                    # to the closed code (LiteLLM logs str(exc)) and attach the closed facts as
                    # provider_specific_fields, which LiteLLM merges into the wire body.
                    refusal = HTTPException(status_code=403, detail="atum_daily_cap_exhausted")
                    refusal.provider_specific_fields = daily_cap_body(exc.detail)
                    raise refusal from None
                status, detail = DENIALS.get(exc.code, (503, "atum_ledger_unavailable"))
                raise HTTPException(status_code=status, detail=detail) from None
            except Exception as exc:  # a timeout, connection loss, pool exhaustion
                # The hold may have committed before the connection dropped: the same
                # key replays it rather than reserving twice, and it is then tracked.
                log.warning("hold attempt %d: %s", attempt, type(exc).__name__)
        if held is None:
            _release_later(principal, amount, key, "unacknowledged_hold", claim)
            raise HTTPException(status_code=503, detail="atum_ledger_unavailable")
        entry = OpenHold(held["hold"], amount, alias, stream=data.get("stream") is True, received=received,
                         hold_seconds=time.monotonic() - holding)
        _open[key] = entry
        if protected is not None:
            protected.key = key
            entry.ceiling = hold_micro_protons(price, estimated, cap, s.rates, safety_bps=10_000)
        # F1: the client may have left while this call waited for its hold (its own
        # deadline passed on a slow box, for instance). Nobody would read the answer, so
        # nothing is spent. One checkpoint, here: a client that leaves after it is settled
        # like any abandoned call.
        if await _client_gone():
            _open.pop(key, None)
            if await _close(entry, key, None, fallback=True):
                log.info("release hold=%s held=%d reason=client_gone", entry.hold, entry.amount)
            else:
                _release_later(principal, amount, key, "client_gone", claim)
            raise HTTPException(status_code=499, detail="atum_client_gone")
        data.setdefault("metadata", {})["atum_hold_key"] = key
        return data

    async def async_pre_call_deployment_hook(self, kwargs: dict, call_type):
        """The last check before a provider call leaves (google_route.py). A provider call
        of a protected request must be its first and be exactly the pinned route; anything
        else (a retry, a fallback to another model, a drifted route, a key outside the
        allowlist) is refused here, before the provider sees a byte, and the hold is
        released here too, whether or not LiteLLM then runs the failure hook."""
        turn = company_turn.current_call.get()
        if turn is not None:
            entry = _open.get(turn.key)
            if entry is None or entry.turn is not turn or entry.pending_release or turn.dispatched:
                raise HTTPException(403, "atum_company_turn_dispatch_denied")
            # No provider bytes can leave until this hook returns. Cancellation can skip the
            # proxy failure callback, so release here or SQL will charge the unresolved ceiling.
            try:
                client = company_turn.provider_client(kwargs.get("shared_session"))
                await asyncio.wait_for((await ledger()).company_turn_dispatch_model(turn.reservation, turn.key),
                                       HOLD_TIMEOUT_SECONDS)
            except (Exception, asyncio.CancelledError) as exc:
                if not turn.dispatched and not entry.pending_release and _open.get(turn.key) is entry:
                    await _release_company_call(entry, turn.key)
                if isinstance(exc, asyncio.CancelledError):
                    raise
                if isinstance(exc, HTTPException) and exc.status_code == 403:
                    raise HTTPException(403, "atum_company_turn_dispatch_denied") from exc
                raise HTTPException(503, "atum_company_turn_unavailable") from exc
            # A concurrent callback may have closed this allocation while the mark was pending.
            if _open.get(turn.key) is not entry or entry.pending_release or turn.dispatched:
                raise HTTPException(403, "atum_company_turn_dispatch_denied")
            turn.dispatched = True
            return {**kwargs, "client": client}
        state = protected_call.get()
        key = (state.key if state is not None else None) or _hold_key(kwargs)
        entry = _open.get(key) if key else None
        if entry is not None and entry.turn is not None:
            # Dispatch without the original turn context cannot be attributed.
            raise HTTPException(403, "atum_company_turn_dispatch_denied")
        if not (state is not None or google_route.marked(kwargs) or kwargs.get("model") == google_route.ALIAS
                or (entry is not None and entry.model == google_route.ALIAS)):
            return None
        if state is not None:
            state.attempts += 1
        reason = ("retry" if state is not None and state.attempts > 1
                  else google_route.drift(kwargs) or ("rewritten" if self._rewritten_after() else None))
        if reason is None:
            return None
        fields = ",".join(google_route.unexpected(kwargs)[:8]) or "-"
        log.error("google_route_refused reason=%s fields=%s", reason, fields)
        if entry is not None and not entry.streamed:
            _open.pop(key, None)
            if await _close(entry, key, None):
                log.info("release hold=%s held=%d reason=google_route_refused", entry.hold, entry.amount)
        elif entry is not None:
            # Output already reached the client: the provider billed an answer nobody can
            # price now, so it settles like an abandoned one (at most the pinned price).
            _open.pop(key, None)
            _reconcile_later(entry, key, None)
        raise HTTPException(status_code=503, detail="atum_google_route_unavailable")

    def _rewritten_after(self) -> bool:
        """Whether a callback after this one could still rewrite the provider call: LiteLLM
        runs async_pre_call_deployment_hook in callback order, each on the last one's result.
        Fails closed: every later callback that is not this meter counts, unless it is a
        CustomLogger whose hook (on the instance, not only its class) is the base no-op. A
        plain function, a name LiteLLM resolves later, or an override of any kind counts.
        If this meter isn't in the list, the order is unknown and every other callback counts."""
        callbacks = list(litellm.callbacks)
        later = callbacks[callbacks.index(self) + 1:] if self in callbacks else callbacks
        return any(callback is not self and not _inert(callback) for callback in later)

    async def async_post_call_streaming_iterator_hook(self, user_api_key_dict, response, request_data: dict):
        entry = _open.get(_hold_key(request_data) or "")
        async for item in response:
            if entry is not None:
                if entry.first_byte is None:
                    entry.first_byte = time.monotonic()
                entry.streamed = True
            yield item

    async def async_log_success_event(self, kwargs, response_obj, start_time, end_time):
        key = _hold_key(kwargs)
        entry = _open.pop(key, None) if key else None
        if entry is None:
            return
        usage = _usage(response_obj)
        if entry.turn is not None:
            if entry.pending_release or not entry.turn.dispatched:
                _open[key] = entry
                await _release_company_call(entry, key)
                return
            generation = entry.turn.generation or _response_id(response_obj)
            # A stream error can also produce a synthetic success callback
            # with partial token counts. Only a final bill resolves that call.
            reported_usd = _usage_cost_usd(usage, entry.turn.observed_cost_usd)
            tokens = (not entry.stream and type(usage.get("prompt_tokens")) is int
                      and usage["prompt_tokens"] > 0 and type(usage.get("completion_tokens")) is int
                      and usage["completion_tokens"] >= 0)
            if not entry.turn.body_error and not _client_disconnected(kwargs) and (reported_usd is not None or tokens):
                cost = (usd_to_micro_protons(reported_usd, settings().rates) if reported_usd is not None
                        else charge_for(entry.amount, entry.model, usage))
                amount = min(entry.amount, cost)
                if await _close(entry, key, amount):
                    log.info("settle hold=%s held=%d charged=%d source=%s stream=%s generation=%s",
                             entry.hold, entry.amount, amount, "provider_cost" if reported_usd is not None else "estimate",
                             entry.stream, entry.turn.generation or _generation(response_obj))
                return
            if generation:
                _reconcile_later(entry, key, generation)
            return
        # A completed stream ends with OpenRouter's usage chunk, cost included (LiteLLM's
        # reassembly keeps it). A stream without it was abandoned, before or after its
        # first chunk; Google cannot stop generating through OpenRouter, so the provider
        # bills the whole answer: charge the reservation.
        disconnected = _client_disconnected(kwargs)
        reported = usage.get("cost") is not None
        timing = _timing(entry, kwargs)
        if disconnected or ((entry.stream or entry.streamed) and not reported):
            # Abandoned mid-answer. Any cost seen so far only covers the chunks already
            # streamed, and Google keeps generating (OpenRouter cannot cancel it), so the
            # provider bills the whole answer: settle what OpenRouter finally billed.
            _reconcile_later(entry, key, _response_id(response_obj), timing)
            return
        else:
            cost = charge_for(entry.amount, entry.model, usage)
            source = "provider_cost" if _usage_cost_usd(usage) is not None else "estimate"
            # Never above the pinned price on the protected route. config.yaml's max_price
            # asks OpenRouter for that; this enforces it here, and the error line is the
            # alert if OpenRouter ever bills more.
            cost, source = _pinned_cap(entry, cost, source, usage)
            if cost > entry.amount:
                log.warning("atum_cost_exceeds_hold hold=%s cost=%d held=%d", entry.hold, cost, entry.amount)
            amount = min(cost, entry.amount)
        log.info("settle hold=%s held=%d charged=%d source=%s stream=%s streamed=%s disconnected=%s %s generation=%s",
                 entry.hold, entry.amount, amount, source, entry.stream, entry.streamed, _client_disconnected(kwargs),
                 timing, _generation(response_obj))
        await _close(entry, key, amount)

    async def async_post_call_failure_hook(self, request_data: dict, original_exception, user_api_key_dict,
                                           traceback_str=None):
        key = _hold_key(request_data)
        entry = _open.get(key) if key else None
        if entry is not None:
            # The error's type only: its message can carry the provider's text.
            log.info("failed hold=%s error=%s streamed=%s %s",
                     entry.hold, type(original_exception).__name__, entry.streamed, _timing(entry))
        if entry is None:
            return
        if entry.turn is not None:
            if not entry.turn.dispatched or entry.turn.refused:
                await _release_company_call(entry, key)
            else:
                _open.pop(key, None)
                if entry.turn.generation:
                    _reconcile_later(entry, key, entry.turn.generation)
            return
        if entry.streamed:
            # Output that already reached the client is charged, not refunded: by the stale
            # sweep, or, on the protected route, now and at no more than the pinned price.
            if entry.model == google_route.ALIAS:
                _open.pop(key, None)
                _reconcile_later(entry, key, None)
            return
        if entry.company_work_reservation is not None:
            await _release_company_call(entry, key)
            return
        _open.pop(key, None)
        await _close(entry, key, entry.amount if entry.pet_reservation else None)


proton_meter = ProtonMeter()
