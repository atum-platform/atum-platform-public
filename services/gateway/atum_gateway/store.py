"""Paid instructions resolve only behind a live server execution binding.

The native request carries an opaque task and a lease/dispatch proof. The
database verifies that proof against its existing executor records. Marketplace
rechecks grants and returns immutable conversation bytes to this service only.
"""
from __future__ import annotations
import base64
import hashlib
import hmac
import json
import logging
import os
import re
import time
import uuid
from collections import OrderedDict
from dataclasses import dataclass
from typing import Any
import httpx
from fastapi import HTTPException

from atum_gateway.http_client import borrowed_async_client

# Only capability hints are retained, never private bodies. A known paid cloud
# assistant must fail closed during an outage; ordinary cloud chat may continue.
_paid_cloud: set[tuple[str, str]] = set()
_cloud_guard_full = False

_PRIVATE_PATH = re.compile(r"^/atum-store/tasks(?:/resolve)?$")
_REVISION_RE = re.compile(r"^[a-f0-9]{64}$")
_MAX_PREFIX_BYTES = 1_048_576
PROMPT_CACHE_MAX_ENTRIES = 256
PROMPT_CACHE_MAX_BYTES = 16 * 1024 * 1024


class PromptRevisionCache:
    """Bounded LRU cache for immutable paid prompt prefixes keyed by (assistant_id, revision).

    Cached bytes are NEVER served without a successful, live `/atum-store/tasks/resolve`
    (the only Store step that re-checks entitlement, retirement and pinned context) naming
    the exact immutable SHA-256 revision, and any authorization denial purges the assistant.
    Values are immutable `str`, so a hit can never be mutated through an alias.
    """

    def __init__(self, *, max_entries: int = PROMPT_CACHE_MAX_ENTRIES, max_bytes: int = PROMPT_CACHE_MAX_BYTES) -> None:
        self._max_entries = max(1, int(max_entries))
        self._max_bytes = max(1, int(max_bytes))
        self._entries: OrderedDict[tuple[str, str], tuple[str, int]] = OrderedDict()
        self._total_bytes = 0

    def get(self, assistant_id: str, revision: str) -> str | None:
        if not isinstance(revision, str) or _REVISION_RE.fullmatch(revision) is None:
            return None
        key = (assistant_id, revision)
        hit = self._entries.get(key)
        if hit is None:
            return None
        self._entries.move_to_end(key)
        return hit[0]

    def put(self, assistant_id: str, revision: str, prefix: str) -> bool:
        if not isinstance(revision, str) or _REVISION_RE.fullmatch(revision) is None or not isinstance(prefix, str):
            return False
        size = len(prefix.encode("utf-8"))
        if size > _MAX_PREFIX_BYTES or size > self._max_bytes:
            return False
        key = (assistant_id, revision)
        existing = self._entries.pop(key, None)
        if existing is not None:
            self._total_bytes -= existing[1]
        while self._entries and (len(self._entries) >= self._max_entries or self._total_bytes + size > self._max_bytes):
            _, (_, evicted_size) = self._entries.popitem(last=False)
            self._total_bytes -= evicted_size
        self._entries[key] = (prefix, size)
        self._total_bytes += size
        return True

    def invalidate(self, assistant_id: str, revision: str | None = None) -> int:
        if revision is not None:
            removed = self._entries.pop((assistant_id, revision), None)
            if removed is None:
                return 0
            self._total_bytes -= removed[1]
            return 1
        stale = [key for key in self._entries if key[0] == assistant_id]
        for key in stale:
            _, size = self._entries.pop(key)
            self._total_bytes -= size
        return len(stale)

    def clear(self) -> None:
        self._entries.clear()
        self._total_bytes = 0

    def __len__(self) -> int:
        return len(self._entries)

    @property
    def total_bytes(self) -> int:
        return self._total_bytes


_prompt_revision_cache = PromptRevisionCache()
_BINDING_HEADERS = (
    "x-atum-store-task", "x-atum-store-assistant", "x-atum-store-executor",
    "x-atum-store-conversation", "x-atum-store-lease", "x-atum-store-invocation",
)
log = logging.getLogger("atum_gateway.store")
_READY_PREFIX = "atum.store-ready/1\0"


def _store_service_key() -> str:
    key = os.environ.get("ATUM_STORE_SERVICE_KEY", "")
    if (not 32 <= len(key.encode()) <= 256 or key.strip() != key
            or any(char in key for char in "\r\n\0")):
        raise HTTPException(503, "atum_store_readiness_unavailable")
    return key


def readiness_statement(*, now: int | None = None) -> dict[str, object]:
    """Return the signed Store-mode statement consumed by Marketplace purchases.

    This is not an authentication credential: callers can read it, but Marketplace only
    trusts the HMAC and its short signed lifetime.  A missing or malformed service key
    leaves the endpoint unavailable, which keeps paid purchases fail-closed.
    """
    key = _store_service_key()
    if os.environ.get("ATUM_STORE_MATRIX_ENABLED") == "true":
        # Validate the whole Store configuration before claiming delivery is active.
        from atum_gateway.settings import settings
        settings()
        mode = "on"
    else:
        mode = "off"
    at = int(time.time()) if now is None else now
    if not isinstance(at, int) or isinstance(at, bool) or at < 0:
        raise ValueError("invalid_store_readiness_time")
    body = {"mode": mode, "at": at}
    wire = json.dumps(body, separators=(",", ":"), ensure_ascii=False)
    signature = hmac.new(key.encode(), (_READY_PREFIX + wire).encode(), hashlib.sha256).hexdigest()
    return {"body": body, "signature": signature}


async def readiness_route() -> dict[str, object]:
    return readiness_statement()


def install_readiness_route(app: Any | None = None) -> None:
    """Attach the narrow unauthenticated readiness route to the LiteLLM ASGI app.

    `auth.py` is imported by the configured custom-auth loader during proxy startup, after
    LiteLLM has created its app.  The route is registered once per worker and returns only
    a signed, short-lived mode statement; it never exposes the shared service key.
    """
    if app is None:
        try:
            from litellm.proxy.proxy_server import app
        except ImportError:
            return
    if getattr(app.state, "atum_store_readiness_route", False):
        return
    app.add_api_route("/store/ready", readiness_route, methods=["GET"], include_in_schema=False)
    app.state.atum_store_readiness_route = True


def has_binding(request: Any) -> bool:
    """Whether the call carries any member of a paid Store execution binding.

    This is the single test for a Store-bound call: the Store-off guard below, the
    protected-prefix resolution, and the sign-in re-check in auth.py all use it.
    """
    headers = getattr(request, "headers", None) or {}
    return any(headers.get(name) is not None for name in _BINDING_HEADERS)


def store_mode_off(request: Any) -> str:
    """Store mode is off: a request carrying a paid execution binding is refused.

    The desktop sends X-Atum-Store-* only for a turn of an assistant holding an active paid
    skill or agent entitlement (atum-app electron/matrix/store-context.ts), so an ordinary
    call never carries them and is unaffected. Running such a turn without its protected
    body would silently deliver the generic model for something the buyer paid for; the
    refusal happens before any hold, so nothing is charged for it either.
    """
    if has_binding(request):
        log.warning("atum_store_delivery_off: a paid Store binding arrived while Store mode is off")
        raise HTTPException(503, "atum_store_delivery_off")
    return ""

@dataclass(frozen=True)
class StoreExecution:
    task: str
    assistant: str
    executor: str
    conversation: str
    lease: str | None
    invocation: str | None

def _uuid(value: Any) -> str:
    try:
        result = str(uuid.UUID(value))
        if value != result:
            raise ValueError()
        return result
    except (ValueError, TypeError, AttributeError):
        raise HTTPException(403, "atum_store_execution_denied") from None

def execution_headers(request: Any) -> StoreExecution:
    headers = request.headers if request is not None else {}
    conversation = headers.get("x-atum-store-conversation")
    lease = headers.get("x-atum-store-lease")
    invocation = headers.get("x-atum-store-invocation")
    if (headers.get("origin") is not None or headers.get("cookie") is not None
        or not isinstance(conversation, str) or len(conversation.encode()) > 512
        or re.fullmatch(r"![^\s]+:[^\s]+", conversation) is None
        or bool(lease) == bool(invocation)):
        raise HTTPException(403, "atum_store_execution_denied")
    return StoreExecution(_uuid(headers.get("x-atum-store-task")), _uuid(headers.get("x-atum-store-assistant")),
        _uuid(headers.get("x-atum-store-executor")), conversation,
        _uuid(lease) if lease else None, _uuid(invocation) if invocation else None)

def assertion(principal: str, assistant: str, path: str, body: str, key: str, now: int | None = None) -> str:
    # This helper has a deliberately tiny surface: neither callers nor a future
    # route may turn it into a general service credential for arbitrary paths.
    # The platform verifies the same byte-for-byte JSON payload that we sign.
    if (not isinstance(body, str) or len(body.encode()) > 32768 or not _PRIVATE_PATH.fullmatch(path)
        or not isinstance(key, str) or not 32 <= len(key.encode()) <= 256
        or key.strip() != key or any(char in key for char in "\r\n\0")):
        raise ValueError("invalid_store_service_assertion")
    issued = int(time.time()) if now is None else now
    claims = {"audience":"atum-marketplace-store-v1", "principal":_uuid(principal), "assistantId":_uuid(assistant),
        "method":"POST", "path":path, "digest":hashlib.sha256(body.encode()).hexdigest(), "issuedAt":issued, "expiresAt":issued+30}
    payload = base64.urlsafe_b64encode(json.dumps(claims,separators=(",",":"),ensure_ascii=False).encode()).decode().rstrip("=")
    signature = base64.urlsafe_b64encode(hmac.new(key.encode(),payload.encode(),hashlib.sha256).digest()).decode().rstrip("=")
    return payload+"."+signature

async def _request(origin: str, key: str, principal: str, assistant: str, path: str, value: dict,
                   client: httpx.AsyncClient | None = None) -> dict:
    body = json.dumps(value,separators=(",",":"),ensure_ascii=False)
    try:
        async with borrowed_async_client(client, timeout=10, httpx_module=httpx) as http:
            async with http.stream("POST",origin+path,content=body.encode(),headers={
                "Content-Type":"application/json", "Accept":"application/json",
                "X-Atum-Store-Assertion":assertion(principal,assistant,path,body,key)}) as response:
                if response.status_code != 200 or not response.headers.get("content-type","").startswith("application/json"):
                    if response.status_code in (401,403,404):
                        raise HTTPException(403,"atum_store_execution_denied")
                    raise HTTPException(503,"atum_store_unavailable")
                parts=[]; size=0
                async for part in response.aiter_bytes():
                    size+=len(part)
                    if size>2097152:
                        raise HTTPException(503,"atum_store_unavailable")
                    parts.append(part)
                value=json.loads(b"".join(parts))
                if not isinstance(value,dict):
                    raise ValueError()
                return value
    except HTTPException:
        raise
    except (httpx.HTTPError,ValueError,UnicodeError):
        raise HTTPException(503,"atum_store_unavailable") from None

async def protected_prefix(principal: str, request: Any, ledger: Any, settings: Any,
                           cloud: Any = None, client: httpx.AsyncClient | None = None) -> str:
    global _cloud_guard_full
    if not settings.store_origin:
        # A cloud assistant's binding is server-side and resolvable only in Store mode; a
        # native paid binding is refused rather than run without its body.
        return store_mode_off(request) if cloud is None else ""
    if cloud is None:
        # Most managed calls are ordinary account chats.  The store binding is
        # opt-in server metadata for a paid instruction only; its absence must
        # not turn normal model metering into a 403.  Once any binding member is
        # present, require the complete, server-issued tuple.
        if not has_binding(request):
            return ""
        execution=execution_headers(request)
        try:
            binding=await ledger.store_model_binding(principal,execution)
        except HTTPException as exc:
            if exc.status_code in (401,403,404):
                _prompt_revision_cache.invalidate(execution.assistant)
            raise HTTPException(403 if exc.status_code in (401,403,404) else 503,
                                "atum_store_execution_denied" if exc.status_code in (401,403,404) else "atum_store_unavailable") from None
        except Exception:
            raise HTTPException(503,"atum_store_unavailable") from None
        if (not isinstance(binding,dict) or binding.get("assistantId")!=execution.assistant or binding.get("executorId")!=execution.executor
            or binding.get("conversationId")!=execution.conversation):
            _prompt_revision_cache.invalidate(execution.assistant)
            raise HTTPException(403,"atum_store_execution_denied")
        assistant,conversation,task=execution.assistant,execution.conversation,execution.task
    else:
        try:
            binding=await ledger.store_cloud_binding(cloud)
        except HTTPException as exc:
            # Only the Mac occurrence form answers 409 (typed lease_lost, or a replayed
            # signature). Keep it: a 503 would read as retryable to the Mac.
            if exc.status_code == 409:
                raise
            raise HTTPException(403 if exc.status_code in (401,403,404) else 503,
                                "atum_store_execution_denied" if exc.status_code in (401,403,404) else "atum_store_unavailable") from None
        except Exception:
            raise HTTPException(503,"atum_store_unavailable") from None
        # Earned by the live SQL grant check, never by request metadata/headers. Both
        # company scopes have no personal assistant or paid Store instruction binding.
        if binding == {"kind": "company_wallet"}:
            return ""
        if not isinstance(binding,dict):
            raise HTTPException(403,"atum_store_execution_denied")
        principal=_uuid(binding.get("owner")); assistant=_uuid(binding.get("assistantId"))
        conversation=binding.get("conversationId")
        if not isinstance(conversation,str) or re.fullmatch(r"![^\s]+:[^\s]+",conversation) is None:
            raise HTTPException(403,"atum_store_execution_denied")
        try:
            minted=await _request(settings.store_origin,settings.store_key,principal,assistant,"/atum-store/tasks",
                {"assistantId":assistant,"conversationId":conversation},client)
            task=_uuid(minted.get("taskId"))
        except HTTPException as exc:
            if exc.status_code == 403:
                _prompt_revision_cache.invalidate(assistant)
            if exc.status_code == 503 and (principal,assistant) not in _paid_cloud and not _cloud_guard_full:
                return ""
            raise
    # Resolve is the only authorization step: it re-checks the live entitlement, retirement and
    # pinned context for this principal and task. Minting a task authorizes nothing, so a cached
    # prefix is never served without a successful resolve naming the exact immutable revision.
    try:
        result=await _request(settings.store_origin,settings.store_key,principal,assistant,"/atum-store/tasks/resolve",
            {"taskId":task,"assistantId":assistant,"conversationId":conversation},client)
    except HTTPException as exc:
        if exc.status_code == 403:
            _prompt_revision_cache.invalidate(assistant)
        if cloud is not None and exc.status_code == 503 and (principal,assistant) not in _paid_cloud and not _cloud_guard_full:
            return ""
        raise
    prefix,revision=result.get("prefix"),result.get("revision")
    if result.get("taskId")!=task or not isinstance(revision,str) or _REVISION_RE.fullmatch(revision) is None:
        raise HTTPException(503,"atum_store_unavailable")
    if prefix is None:
        cached = _prompt_revision_cache.get(assistant, revision)
        if cached is None:
            raise HTTPException(503,"atum_store_unavailable")
        prefix = cached
    elif not isinstance(prefix,str) or len(prefix.encode())>_MAX_PREFIX_BYTES:
        raise HTTPException(503,"atum_store_unavailable")
    else:
        _prompt_revision_cache.put(assistant, revision, prefix)
    if cloud is not None:
        key = (principal,assistant)
        if prefix:
            if len(_paid_cloud) >= 4096 and key not in _paid_cloud:
                _cloud_guard_full = True
            else:
                _paid_cloud.add(key)
        else:
            _paid_cloud.discard(key)
    return prefix
