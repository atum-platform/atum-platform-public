"""Boundary tests for paid-store execution instructions.

These exercise the gateway side of the service assertion rather than trusting a
mocked Marketplace response.  A paid prefix must be earned by a current server
execution binding before a request can leave the gateway.
"""
from __future__ import annotations

from decimal import Decimal
from types import SimpleNamespace

import httpx
import pytest
from fastapi import FastAPI, HTTPException
from fastapi.testclient import TestClient

import atum_gateway.hooks as hooks
from atum_gateway.context import current_request
from atum_gateway.pricing import ModelPrice, Rates
from atum_gateway.settings import Settings
from atum_gateway.store import (
    PromptRevisionCache,
    _prompt_revision_cache,
    assertion,
    install_readiness_route,
    protected_prefix,
    readiness_statement,
)

PRINCIPAL = "20000000-0000-4000-8000-000000000001"
ASSISTANT = "30000000-0000-4000-8000-000000000002"
EXECUTOR = "40000000-0000-4000-8000-000000000003"
TASK = "10000000-0000-4000-8000-000000000004"
LEASE = "50000000-0000-4000-8000-000000000005"
ROOM = "!paid:example.org"
KEY = "x" * 32


class Request:
    def __init__(self, headers: dict[str, str]):
        self.headers = headers


def native_request(*, assistant: str = ASSISTANT, room: str = ROOM) -> Request:
    return Request({
        "x-atum-store-task": TASK,
        "x-atum-store-assistant": assistant,
        "x-atum-store-executor": EXECUTOR,
        "x-atum-store-conversation": room,
        "x-atum-store-lease": LEASE,
    })


class StoreLedger:
    def __init__(self, binding: object | None = None):
        self.calls: list[tuple[object, ...]] = []
        self.binding = binding if binding is not None else {
            "assistantId": ASSISTANT, "executorId": EXECUTOR, "conversationId": ROOM,
        }

    async def store_model_binding(self, principal, execution):
        self.calls.append(("native", principal, execution))
        return self.binding

    async def store_cloud_binding(self, cloud):
        self.calls.append(("cloud", cloud))
        return self.binding


def configured() -> SimpleNamespace:
    return SimpleNamespace(store_origin="https://store.test", store_key=KEY)


def response(value: dict, status: int = 200) -> httpx.Response:
    return httpx.Response(status, json=value, headers={"content-type": "application/json"})


async def test_assertion_has_a_fixed_cross_service_byte_vector():
    body = (f'{{"taskId":"{TASK}","assistantId":"{ASSISTANT}",'
            f'"conversationId":"{ROOM}"}}')
    assert assertion(PRINCIPAL, ASSISTANT, "/atum-store/tasks/resolve", body, KEY, 1_735_689_600) == (
        "eyJhdWRpZW5jZSI6ImF0dW0tbWFya2V0cGxhY2Utc3RvcmUtdjEiLCJwcmluY2lwYWwiOiIyMDAwMDAwMC0wMDAwLTQwMDAtODAwMC0wMDAwMDAwMDAwMDEiLCJhc3Npc3RhbnRJZCI6IjMwMDAwMDAwLTAwMDAtNDAwMC04MDAwLTAwMDAwMDAwMDAwMiIsIm1ldGhvZCI6IlBPU1QiLCJwYXRoIjoiL2F0dW0tc3RvcmUvdGFza3MvcmVzb2x2ZSIsImRpZ2VzdCI6IjRjOGY4YmIwODhlNzIyNWIzNjcwZWJhNThkMjE2NDE5MzU4YThkZDBiODQ1YmVjMTk0NTJkNTY1ZWZlNGM4MTgiLCJpc3N1ZWRBdCI6MTczNTY4OTYwMCwiZXhwaXJlc0F0IjoxNzM1Njg5NjMwfQ.zpxbkr2h2UyFGxDLqkO6WygF9lvAaxm7PqALCFJrMbw"
    )
    with pytest.raises(ValueError):
        assertion(PRINCIPAL, ASSISTANT, "/atum-store/purchases", body, KEY)


def test_store_readiness_is_a_fixed_signed_cross_service_byte_vector(monkeypatch):
    monkeypatch.setenv("ATUM_STORE_SERVICE_KEY", KEY)
    monkeypatch.delenv("ATUM_STORE_MATRIX_ENABLED", raising=False)
    assert readiness_statement(now=1_735_689_600) == {
        "body": {"mode": "off", "at": 1_735_689_600},
        "signature": "82895b9b4bed5b0a1c8214716efc8a1edd4b5f4f79cb7c3560ec2515b6e8d555",
    }


def test_store_readiness_only_claims_on_after_gateway_settings_validate(monkeypatch):
    monkeypatch.setenv("ATUM_STORE_SERVICE_KEY", KEY)
    monkeypatch.setenv("ATUM_STORE_MATRIX_ENABLED", "true")
    import atum_gateway.settings as settings_module
    calls = []
    monkeypatch.setattr(settings_module, "settings", lambda: calls.append(True))
    on = readiness_statement(now=1_735_689_600)
    assert on["body"] == {"mode": "on", "at": 1_735_689_600}
    assert on["signature"] == "ffa3f310d4f393e95b74acdef170b7db2034f52400d44b99b1972cf2afd72297"
    assert calls == [True]
    monkeypatch.delenv("ATUM_STORE_SERVICE_KEY")
    with pytest.raises(HTTPException) as unavailable:
        readiness_statement(now=1)
    assert unavailable.value.status_code == 503 and unavailable.value.detail == "atum_store_readiness_unavailable"


def test_store_readiness_route_returns_only_the_signed_statement(monkeypatch):
    monkeypatch.setenv("ATUM_STORE_SERVICE_KEY", KEY)
    monkeypatch.delenv("ATUM_STORE_MATRIX_ENABLED", raising=False)
    app = FastAPI()
    install_readiness_route(app)
    response = TestClient(app).get("/store/ready")
    assert response.status_code == 200
    value = response.json()
    assert set(value) == {"body", "signature"}
    assert value["body"]["mode"] == "off" and isinstance(value["body"]["at"], int)
    assert len(value["signature"]) == 64


async def test_native_binding_precedes_the_exact_signed_provider_request():
    ledger = StoreLedger()
    sent: list[httpx.Request] = []

    def provider(request: httpx.Request) -> httpx.Response:
        sent.append(request)
        assert request.method == "POST"
        assert request.url == httpx.URL("https://store.test/atum-store/tasks/resolve")
        assert request.content == (f'{{"taskId":"{TASK}","assistantId":"{ASSISTANT}",'
                                   f'"conversationId":"{ROOM}"}}').encode()
        assert request.headers["x-atum-store-assertion"].count(".") == 1
        assert "origin" not in request.headers and "cookie" not in request.headers
        return response({"taskId": TASK, "prefix": "private instructions", "revision": "a" * 64})

    async with httpx.AsyncClient(transport=httpx.MockTransport(provider)) as client:
        prefix = await protected_prefix(PRINCIPAL, native_request(), ledger, configured(), client=client)
    assert prefix == "private instructions"
    assert len(ledger.calls) == 1 and ledger.calls[0][0:2] == ("native", PRINCIPAL)
    assert len(sent) == 1


@pytest.mark.parametrize("binding,execution_request", [
    ({"assistantId": "60000000-0000-4000-8000-000000000006", "executorId": EXECUTOR, "conversationId": ROOM}, native_request()),
    ({"assistantId": ASSISTANT, "executorId": EXECUTOR, "conversationId": "!foreign:example.org"}, native_request()),
    ({"assistantId": ASSISTANT, "executorId": "70000000-0000-4000-8000-000000000007", "conversationId": ROOM}, native_request()),
])
async def test_foreign_execution_binding_is_denied_before_provider_call(binding, execution_request):
    ledger = StoreLedger(binding)
    called = False

    def provider(_request):
        nonlocal called
        called = True
        return response({})

    async with httpx.AsyncClient(transport=httpx.MockTransport(provider)) as client:
        with pytest.raises(HTTPException) as denied:
            await protected_prefix(PRINCIPAL, execution_request, ledger, configured(), client=client)
    assert denied.value.status_code == 403 and denied.value.detail == "atum_store_execution_denied"
    assert called is False


async def test_resolver_failure_and_malformed_prefix_do_not_expose_private_text():
    ledger = StoreLedger()

    def forbidden(_request):
        return httpx.Response(403, content=b"lapsed: secret paid prompt", headers={"content-type": "text/plain"})

    async with httpx.AsyncClient(transport=httpx.MockTransport(forbidden)) as client:
        with pytest.raises(HTTPException) as denied:
            await protected_prefix(PRINCIPAL, native_request(), ledger, configured(), client=client)
    assert denied.value.status_code == 403
    assert denied.value.detail == "atum_store_execution_denied"
    assert "secret" not in str(denied.value.detail)

    def malformed(_request):
        return response({"taskId": TASK, "prefix": "secret body", "revision": "not-a-revision"})

    async with httpx.AsyncClient(transport=httpx.MockTransport(malformed)) as client:
        with pytest.raises(HTTPException) as unavailable:
            await protected_prefix(PRINCIPAL, native_request(), ledger, configured(), client=client)
    assert unavailable.value.status_code == 503 and unavailable.value.detail == "atum_store_unavailable"

@pytest.mark.parametrize("failed_path", ["/atum-store/tasks", "/atum-store/tasks/resolve"])
async def test_free_cloud_store_outage_still_reserves_the_authenticated_model_call(monkeypatch, failed_path):
    import atum_gateway.store as store_module
    monkeypatch.setattr(store_module, "_paid_cloud", set())
    monkeypatch.setattr(store_module, "_cloud_guard_full", False)
    class CloudLedger(StoreLedger):
        async def cloud_reserve_model(self, cloud, alias, effort, inputs, outputs, amount, key, **kwargs):
            self.calls.append(("reserve", alias, amount))
            return SimpleNamespace(reservation=TASK)
    ledger = CloudLedger({"owner": PRINCIPAL, "assistantId": ASSISTANT, "conversationId": ROOM})
    settings = Settings("unused", "unused", Rates(), {"default": ModelPrice(Decimal("0.30"), Decimal("2.50"), 4096)}, None, None, "https://store.test", KEY)
    def provider(request):
        return httpx.Response(503) if request.url.path == failed_path else response({"taskId": TASK, "prefix": "", "revision": "b" * 64})
    async def get_ledger(): return ledger
    async with httpx.AsyncClient(transport=httpx.MockTransport(provider)) as client:
        async def prefix(principal, request, bound_ledger, settings, cloud):
            return await protected_prefix(principal, request, bound_ledger, settings, cloud, client)
        monkeypatch.setattr(hooks, "settings", lambda: settings)
        monkeypatch.setattr(hooks, "ledger", get_ledger)
        monkeypatch.setattr(hooks, "protected_prefix", prefix)
        monkeypatch.setattr(hooks, "_ensure_sweeper", lambda: None)
        token = current_request.set(Request({"authorization": "Bearer " + "c" * 43, "x-atum-controller": EXECUTOR, "x-atum-model-grant": "g" * 43}))
        try:
            result = await hooks.proton_meter.async_pre_call_hook(SimpleNamespace(metadata={}, user_id="cloud:" + EXECUTOR), None, {"model": "default", "messages": [{"role": "user", "content": "hello"}]}, "acompletion")
        finally:
            current_request.reset(token)
            hooks._open.clear()
    assert result["messages"] == [{"role": "user", "content": "hello"}]
    assert ledger.calls[-1][0] == "reserve"

async def test_known_paid_cloud_fails_closed_during_outage_and_all_cloud_denials_stay_denied(monkeypatch):
    import atum_gateway.store as store_module
    monkeypatch.setattr(store_module, "_paid_cloud", set())
    monkeypatch.setattr(store_module, "_cloud_guard_full", False)
    cloud = SimpleNamespace(controller=EXECUTOR, credential="c" * 43, grant="g" * 43)
    ledger = StoreLedger({"owner": PRINCIPAL, "assistantId": ASSISTANT, "conversationId": ROOM})
    def healthy(request):
        return response({"taskId": TASK}) if request.url.path.endswith("/tasks") else response({"taskId": TASK, "prefix": "paid instruction", "revision": "a" * 64})
    async with httpx.AsyncClient(transport=httpx.MockTransport(healthy)) as client:
        assert await protected_prefix(PRINCIPAL, None, ledger, configured(), cloud, client) == "paid instruction"
    async with httpx.AsyncClient(transport=httpx.MockTransport(lambda _: httpx.Response(503))) as client:
        with pytest.raises(HTTPException) as error:
            await protected_prefix(PRINCIPAL, None, ledger, configured(), cloud, client)
        assert error.value.status_code == 503
    store_module._paid_cloud.clear()
    async with httpx.AsyncClient(transport=httpx.MockTransport(lambda _: httpx.Response(403))) as client:
        with pytest.raises(HTTPException) as error:
            await protected_prefix(PRINCIPAL, None, ledger, configured(), cloud, client)
        assert error.value.status_code == 403


async def test_binding_failure_is_redacted_before_any_provider_call():
    class LeakyLedger(StoreLedger):
        async def store_model_binding(self, principal, execution):
            self.calls.append(("native", principal, execution))
            raise HTTPException(403, "revoked entitlement contains private prompt")

    ledger = LeakyLedger()
    async with httpx.AsyncClient(transport=httpx.MockTransport(lambda _: pytest.fail("provider called"))) as client:
        with pytest.raises(HTTPException) as denied:
            await protected_prefix(PRINCIPAL, native_request(), ledger, configured(), client=client)
    assert denied.value.status_code == 403 and denied.value.detail == "atum_store_execution_denied"
    assert "private" not in str(denied.value.detail)


async def test_disabled_store_performs_no_binding_or_network_call():
    ledger = StoreLedger()
    # The request object is intentionally invalid.  Feature-off exits before it
    # is parsed, so it cannot trigger a provider request or ledger lookup.
    result = await protected_prefix(PRINCIPAL, Request({"origin": "https://evil.test"}), ledger,
                                    SimpleNamespace(store_origin=None, store_key=None))
    assert result == "" and ledger.calls == []


async def test_enabled_store_allows_headerless_regular_chat_without_provider_lookup():
    ledger = StoreLedger()
    assert await protected_prefix(PRINCIPAL, Request({}), ledger, configured()) == ""
    assert ledger.calls == []


async def test_enabled_store_rejects_a_partial_execution_tuple():
    ledger = StoreLedger()
    with pytest.raises(HTTPException) as denied:
        await protected_prefix(PRINCIPAL, Request({"x-atum-store-task": TASK}), ledger, configured())
    assert denied.value.status_code == 403 and ledger.calls == []


async def test_enabled_store_still_holds_an_ordinary_headerless_chat(monkeypatch):
    class MeterLedger:
        def __init__(self):
            self.calls: list[str] = []

        async def hold(self, *_args):
            self.calls.append("hold")
            return {"hold": "regular-chat"}

    ledger = MeterLedger()
    configured_settings = Settings("unused", "unused", Rates(), {
        "binh-minh": ModelPrice(Decimal("0.30"), Decimal("2.50"), 4096),
    }, None, None, "https://store.test", KEY)

    async def get_ledger():
        return ledger

    monkeypatch.setattr(hooks, "settings", lambda: configured_settings)
    monkeypatch.setattr(hooks, "ledger", get_ledger)
    monkeypatch.setattr(hooks, "_ensure_sweeper", lambda: None)
    token = current_request.set(Request({}))
    try:
        result = await hooks.proton_meter.async_pre_call_hook(
            SimpleNamespace(metadata={"atum_principal": PRINCIPAL}, user_id=PRINCIPAL), None,
            {"model": "binh-minh", "messages": []}, "acompletion",
        )
    finally:
        current_request.reset(token)
        hooks._open.clear()
    assert ledger.calls == ["hold"]
    assert result["metadata"]["atum_hold_key"].startswith("gw:")


async def test_cloud_binding_is_required_and_mints_then_resolves_only_after_validation():
    cloud = SimpleNamespace(controller="80000000-0000-4000-8000-000000000008", credential="c" * 43, grant="g" * 43)

    class RejectedLedger(StoreLedger):
        async def store_cloud_binding(self, value):
            self.calls.append(("cloud", value))
            raise HTTPException(403, "atum_store_execution_denied")

    rejected = RejectedLedger()
    async with httpx.AsyncClient(transport=httpx.MockTransport(lambda _: pytest.fail("provider called"))) as client:
        with pytest.raises(HTTPException):
            await protected_prefix(PRINCIPAL, None, rejected, configured(), cloud, client)
    assert len(rejected.calls) == 1

    ledger = StoreLedger({"owner": PRINCIPAL, "assistantId": ASSISTANT, "conversationId": ROOM})
    paths: list[str] = []

    def provider(request: httpx.Request) -> httpx.Response:
        paths.append(request.url.path)
        if request.url.path.endswith("/tasks"):
            return response({"taskId": TASK})
        return response({"taskId": TASK, "prefix": "cloud paid prompt", "revision": "b" * 64})

    async with httpx.AsyncClient(transport=httpx.MockTransport(provider)) as client:
        assert await protected_prefix("foreign-principal-is-ignored", None, ledger, configured(), cloud, client) == "cloud paid prompt"
    assert paths == ["/atum-store/tasks", "/atum-store/tasks/resolve"]


class HookLedger:
    def __init__(self):
        self.calls: list[str] = []

    async def hold(self, *_args):
        self.calls.append("hold")
        return {"hold": "unused"}


@pytest.mark.parametrize("state", ["lapsed", "revoked"])
async def test_lapsed_or_revoked_resolver_refusal_happens_before_wallet_hold(monkeypatch, state):
    ledger = HookLedger()
    configured_settings = Settings("unused", "unused", Rates(), {
        "binh-minh": ModelPrice(0.30, 2.50, 4096),
    }, None, None, "https://store.test", KEY)

    async def get_ledger():
        return ledger

    async def rejected_prefix(*_args):
        # Marketplace intentionally does not reveal whether the subscription
        # lapsed or was revoked to an untrusted inference caller.
        raise HTTPException(403, "atum_store_execution_denied")

    monkeypatch.setattr(hooks, "settings", lambda: configured_settings)
    monkeypatch.setattr(hooks, "ledger", get_ledger)
    monkeypatch.setattr(hooks, "protected_prefix", rejected_prefix)
    monkeypatch.setattr(hooks, "_ensure_sweeper", lambda: None)
    token = current_request.set(native_request())
    try:
        with pytest.raises(HTTPException) as denied:
            await hooks.proton_meter.async_pre_call_hook(
                SimpleNamespace(metadata={"atum_principal": PRINCIPAL}, user_id=PRINCIPAL), None,
                {"model": "binh-minh", "messages": []}, "acompletion",
            )
    finally:
        current_request.reset(token)
    assert denied.value.status_code == 403 and denied.value.detail == "atum_store_execution_denied"
    assert ledger.calls == []

@pytest.mark.parametrize("size", [262922, 1048576, 1048577])
async def test_full_shelf_body_is_preserved_and_combined_prefix_bound_is_enforced(size):
    body = "x" * size
    ledger = StoreLedger()
    async with httpx.AsyncClient(transport=httpx.MockTransport(
        lambda _: response({"taskId": TASK, "prefix": body, "revision": "a" * 64})
    )) as client:
        if size <= 1048576:
            assert await protected_prefix(PRINCIPAL, native_request(), ledger, configured(), client=client) == body
        else:
            with pytest.raises(HTTPException) as error:
                await protected_prefix(PRINCIPAL, native_request(), ledger, configured(), client=client)
            assert error.value.status_code == 503
            assert error.value.detail == "atum_store_unavailable"


# Store mode off (production today): a paid binding fails closed instead of running the
# generic model without the body the buyer paid for; every other call is unchanged.

@pytest.mark.parametrize("headers", [
    native_request().headers,
    {"x-atum-store-task": TASK},
    {"x-atum-store-invocation": LEASE, "x-atum-store-conversation": ROOM},
])
async def test_store_mode_off_refuses_any_paid_binding_without_lookup(headers):
    ledger = StoreLedger()
    with pytest.raises(HTTPException) as refused:
        await protected_prefix(PRINCIPAL, Request(headers), ledger, SimpleNamespace(store_origin=None, store_key=None))
    assert refused.value.status_code == 503 and refused.value.detail == "atum_store_delivery_off"
    assert ledger.calls == []


async def test_store_mode_off_leaves_cloud_and_headerless_calls_alone():
    ledger = StoreLedger()
    off = SimpleNamespace(store_origin=None, store_key=None)
    cloud = SimpleNamespace(controller=EXECUTOR, credential="c" * 43, grant="g" * 43)
    assert await protected_prefix(PRINCIPAL, Request({}), ledger, off) == ""
    assert await protected_prefix(PRINCIPAL, None, ledger, off) == ""
    assert await protected_prefix(PRINCIPAL, native_request(), ledger, off, cloud) == ""
    assert ledger.calls == []


@pytest.mark.parametrize("paid", [True, False])
async def test_store_mode_off_hook_refuses_a_paid_turn_before_the_hold_and_meters_the_rest(monkeypatch, paid):
    ledger = HookLedger()
    off_settings = Settings("unused", "unused", Rates(), {
        "binh-minh": ModelPrice(Decimal("0.30"), Decimal("2.50"), 4096),
    }, None, None)
    assert off_settings.store_origin is None

    async def get_ledger():
        return ledger

    monkeypatch.setattr(hooks, "settings", lambda: off_settings)
    monkeypatch.setattr(hooks, "ledger", get_ledger)
    monkeypatch.setattr(hooks, "_ensure_sweeper", lambda: None)
    token = current_request.set(native_request() if paid else Request({}))
    try:
        call = hooks.proton_meter.async_pre_call_hook(
            SimpleNamespace(metadata={"atum_principal": PRINCIPAL}, user_id=PRINCIPAL), None,
            {"model": "binh-minh", "messages": [{"role": "user", "content": "hello"}]}, "acompletion",
        )
        if paid:
            with pytest.raises(HTTPException) as refused:
                await call
            assert refused.value.status_code == 503 and refused.value.detail == "atum_store_delivery_off"
            assert ledger.calls == []
        else:
            result = await call
            assert ledger.calls == ["hold"]
            assert result["messages"] == [{"role": "user", "content": "hello"}]
    finally:
        current_request.reset(token)
        hooks._open.clear()


def test_prompt_revision_cache_lru_entry_and_byte_bounds():
    rev_a, rev_b, rev_c = "a" * 64, "b" * 64, "c" * 64
    cache = PromptRevisionCache(max_entries=2, max_bytes=20)
    assert cache.get(ASSISTANT, rev_a) is None
    assert cache.put(ASSISTANT, "not-a-sha256", "bad") is False
    assert cache.put(ASSISTANT, rev_a, "x" * 21) is False

    assert cache.put(ASSISTANT, rev_a, "1234567890") is True
    assert cache.put(ASSISTANT, rev_b, "abcdefghij") is True
    assert len(cache) == 2 and cache.total_bytes == 20
    # Touch rev_a so rev_b becomes the LRU entry.
    assert cache.get(ASSISTANT, rev_a) == "1234567890"
    assert cache.put(ASSISTANT, rev_c, "zzzzz") is True
    assert cache.get(ASSISTANT, rev_b) is None
    assert cache.get(ASSISTANT, rev_a) == "1234567890"
    assert cache.get(ASSISTANT, rev_c) == "zzzzz"
    assert cache.total_bytes == 15

    # Invalidating a single revision or an entire assistant clears tracked bytes accurately.
    assert cache.invalidate(ASSISTANT, rev_c) == 1
    assert cache.total_bytes == 10
    assert cache.invalidate(ASSISTANT) == 1
    assert len(cache) == 0 and cache.total_bytes == 0


async def test_cloud_prompt_revision_cache_never_skips_resolve_and_invalidates_on_denial(monkeypatch):
    import atum_gateway.store as store_module
    monkeypatch.setattr(store_module, "_paid_cloud", set())
    monkeypatch.setattr(store_module, "_cloud_guard_full", False)
    _prompt_revision_cache.clear()

    rev1, rev2 = "1" * 64, "2" * 64
    cloud = SimpleNamespace(controller=EXECUTOR, credential="c" * 43, grant="g" * 43)
    ledger = StoreLedger({"owner": PRINCIPAL, "assistantId": ASSISTANT, "conversationId": ROOM})
    paths: list[str] = []
    active_rev = rev1

    def provider(request: httpx.Request) -> httpx.Response:
        paths.append(request.url.path)
        if request.url.path.endswith("/tasks"):
            return response({"taskId": TASK, "revision": active_rev})
        body = "prompt-v1" if active_rev == rev1 else "prompt-v2"
        return response({"taskId": TASK, "prefix": body, "revision": active_rev})

    async with httpx.AsyncClient(transport=httpx.MockTransport(provider)) as client:
        # Turn 1: cache miss -> calls /tasks and /tasks/resolve, populating cache.
        assert await protected_prefix(PRINCIPAL, None, ledger, configured(), cloud, client) == "prompt-v1"
        assert paths == ["/atum-store/tasks", "/atum-store/tasks/resolve"]
        assert _prompt_revision_cache.get(ASSISTANT, rev1) == "prompt-v1"

        # Turn 2: same immutable revision, even when the mint names it. Minting authorizes
        # nothing (no entitlement/retirement/context check), so resolve must still run.
        paths.clear()
        assert await protected_prefix(PRINCIPAL, None, ledger, configured(), cloud, client) == "prompt-v1"
        assert paths == ["/atum-store/tasks", "/atum-store/tasks/resolve"]

        # Turn 3: new revision -> cache miss, resolves and caches rev2.
        paths.clear()
        active_rev = rev2
        assert await protected_prefix(PRINCIPAL, None, ledger, configured(), cloud, client) == "prompt-v2"
        assert paths == ["/atum-store/tasks", "/atum-store/tasks/resolve"]

    # Outage on /tasks must NEVER fall back to cache for a known paid assistant.
    async with httpx.AsyncClient(transport=httpx.MockTransport(lambda _: httpx.Response(503))) as client:
        with pytest.raises(HTTPException) as outage:
            await protected_prefix(PRINCIPAL, None, ledger, configured(), cloud, client)
        assert outage.value.status_code == 503

    # A revoked entitlement: the mint still succeeds and names a cached revision, but resolve
    # refuses. The cached prefix must never be served and the assistant must be purged.
    _prompt_revision_cache.put(ASSISTANT, rev1, "prompt-v1")

    def revoked(request: httpx.Request) -> httpx.Response:
        if request.url.path.endswith("/tasks"):
            return response({"taskId": TASK, "revision": rev1})
        return httpx.Response(403)

    async with httpx.AsyncClient(transport=httpx.MockTransport(revoked)) as client:
        with pytest.raises(HTTPException) as revoked_denial:
            await protected_prefix(PRINCIPAL, None, ledger, configured(), cloud, client)
        assert revoked_denial.value.status_code == 403
    assert _prompt_revision_cache.get(ASSISTANT, rev1) is None
    _prompt_revision_cache.put(ASSISTANT, rev1, "prompt-v1")

    # Denial (403) must fail closed AND purge all cached revisions for that assistant.
    async with httpx.AsyncClient(transport=httpx.MockTransport(lambda _: httpx.Response(403))) as client:
        with pytest.raises(HTTPException) as denied:
            await protected_prefix(PRINCIPAL, None, ledger, configured(), cloud, client)
        assert denied.value.status_code == 403
    assert _prompt_revision_cache.get(ASSISTANT, rev1) is None
    assert _prompt_revision_cache.get(ASSISTANT, rev2) is None
    _prompt_revision_cache.clear()


async def test_native_prompt_revision_cache_supports_revision_only_hit_and_fails_closed_on_miss():
    _prompt_revision_cache.clear()
    rev = "d" * 64
    ledger = StoreLedger()

    # Revision-only response with empty cache must fail closed 503.
    async with httpx.AsyncClient(transport=httpx.MockTransport(
        lambda _: response({"taskId": TASK, "revision": rev})
    )) as client:
        with pytest.raises(HTTPException) as miss:
            await protected_prefix(PRINCIPAL, native_request(), ledger, configured(), client=client)
        assert miss.value.status_code == 503

    # Full response populates cache; subsequent revision-only response hits cache.
    async with httpx.AsyncClient(transport=httpx.MockTransport(
        lambda _: response({"taskId": TASK, "prefix": "native-paid", "revision": rev})
    )) as client:
        assert await protected_prefix(PRINCIPAL, native_request(), ledger, configured(), client=client) == "native-paid"
    async with httpx.AsyncClient(transport=httpx.MockTransport(
        lambda _: response({"taskId": TASK, "revision": rev})
    )) as client:
        assert await protected_prefix(PRINCIPAL, native_request(), ledger, configured(), client=client) == "native-paid"

    # Binding mismatch / denial purges cached entry immediately.
    bad_ledger = StoreLedger({"assistantId": "60000000-0000-4000-8000-000000000006", "executorId": EXECUTOR, "conversationId": ROOM})
    async with httpx.AsyncClient(transport=httpx.MockTransport(lambda _: pytest.fail("provider called"))) as client:
        with pytest.raises(HTTPException) as denied:
            await protected_prefix(PRINCIPAL, native_request(), bad_ledger, configured(), client=client)
        assert denied.value.status_code == 403
    assert _prompt_revision_cache.get(ASSISTANT, rev) is None
    _prompt_revision_cache.clear()
