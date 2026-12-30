import asyncio
import logging
from decimal import Decimal
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import AsyncMock

import httpx
import pytest
import yaml
from fastapi import HTTPException

import atum_gateway.hooks as hooks
from atum_gateway import google_route
from atum_gateway.ledger import LedgerError, PetDraftError
from atum_gateway.pricing import ModelPrice, Rates, hold_micro_protons
from atum_gateway.settings import Settings, load_models
from atum_gateway.cloud import CloudGrant
from atum_gateway.context import current_request, protected_call

PRINCIPAL = "20000000-0000-4000-8000-000000000001"
HELD = 1_000_000_000


class FakeLedger:
    def __init__(self):
        self.calls, self.fail, self.settle_errors, self.hold_errors = [], None, [], []
        self.stale = ["h-old-1", "h-old-2"]

    async def hold(self, principal, amount, purpose, key):
        self.calls.append(("hold", principal, amount, purpose, key))
        if self.fail:
            raise LedgerError(self.fail)
        if self.hold_errors:
            raise self.hold_errors.pop(0)
        return {"hold": "h-1"}

    async def settle_usage(self, hold, amount, key):
        self.calls.append(("settle", hold, amount, key))
        if self.settle_errors:
            raise self.settle_errors.pop(0)

    async def release(self, hold, key):
        self.calls.append(("release", hold, key))

    async def settle_stale_usage_hold(self, minutes):
        self.calls.append(("sweep", minutes))
        return self.stale.pop(0) if self.stale else None

    async def cloud_reserve_model(self, headers, alias, effort, inputs, outputs, amount, key, **kwargs):
        self.calls.append(("cloud_reserve", alias, effort, inputs, outputs, amount, key))
        return CloudGrant(owner=PRINCIPAL, reservation="15800000-0000-4000-8000-000000000002",
                          aliases=frozenset([alias]), ceiling=amount, alias=alias,
                          model="nguyet-thuc" if alias == "default" else alias,
                          effort=effort or "medium", policy_digest="a" * 64,
                          context_tokens=2_000_000, max_output_tokens=outputs,
                          max_turn_micro_protons=amount)

    async def cloud_charge_model(self, reservation, key, amount):
        self.calls.append(("cloud_charge", reservation, key, amount))

    async def pet_draft_reserve(self, principal, operation, ceiling):
        self.calls.append(("pet_reserve", principal, operation, ceiling))
        return {"reservation": "20000000-0000-4000-8000-000000000002", "expiresAt": "2026-10-03T00:02:00Z"}

    async def pet_draft_settle(self, reservation, amount):
        self.calls.append(("pet_settle", reservation, amount))
        return {"state": "settled"}


@pytest.fixture
def ledger(monkeypatch):
    fake = FakeLedger()
    configured = Settings("unused", "unused", Rates(),
                          {"binh-minh": ModelPrice(Decimal("0.30"), Decimal("2.50"), 4096),
                           "default": ModelPrice(Decimal("0.30"), Decimal("2.50"), 4096,
                                                 ("low", "medium", "high"), {}, 2_000_000, "medium")}, "Be Atum.", None)

    async def get_ledger():
        return fake

    monkeypatch.setattr(hooks, "settings", lambda: configured)
    monkeypatch.setattr(hooks, "ledger", get_ledger)
    monkeypatch.setattr(hooks, "_ensure_sweeper", lambda: None)
    monkeypatch.setattr(hooks.asyncio, "sleep", _no_sleep)
    hooks._open.clear()
    yield fake
    hooks._open.clear()
    for task in list(hooks._reconciling):  # background releases a test left running
        task.cancel()


async def _no_sleep(_seconds):
    return None


def caller():
    return SimpleNamespace(metadata={"atum_principal": PRINCIPAL}, user_id=PRINCIPAL)


async def pre_call(data, call_type="acompletion"):
    return await hooks.proton_meter.async_pre_call_hook(caller(), None, data, call_type)


def held_amount(ledger):
    return next(call[2] for call in ledger.calls if call[0] == "hold")


async def test_caps_output_adds_instructions_and_holds(ledger):
    data = await pre_call({"model": "binh-minh", "messages": [{"role": "user", "content": "hi"}], "max_tokens": 10**6})
    assert data["max_tokens"] == 4096
    assert data["messages"][0] == {"role": "system", "content": "Be Atum."}
    kind, principal, amount, purpose, key = ledger.calls[0]
    assert (kind, principal, purpose) == ("hold", PRINCIPAL, "usage")
    assert amount > 0 and key.startswith("gw:")
    assert data["metadata"] == {"atum_hold_key": key}
    assert hooks._open[key].hold == "h-1" and hooks._open[key].amount == amount


async def test_cloud_default_is_bounded_before_upstream_without_an_ordinary_wallet_hold(ledger):
    token = current_request.set(SimpleNamespace(headers={"authorization": "Bearer "+"c"*43,
        "x-atum-controller": "15800000-0000-4000-8000-000000000001", "x-atum-model-grant": "g"*43}))
    try:
        data = await pre_call({"model": "default", "messages": [{"role":"user","content":"hello"}], "max_tokens": 10**6})
        assert data["max_tokens"] == 4096
        kind, alias, effort, inputs, outputs, amount, key = ledger.calls[0]
        assert kind == "cloud_reserve" and alias == "default" and effort == "medium" and inputs > 0 and outputs == 4096 and amount > 0
        assert not any(call[0] == "hold" for call in ledger.calls)
        entry = hooks._open[key]
        assert entry.cloud_reservation and entry.cloud_request_key == key
        # A missing provider receipt charges the bounded allocation, using the
        # existing reservation; it cannot create another wallet hold.
        await hooks._reconcile(entry, key, "unknown-provider-receipt")
        assert ledger.calls[-1] == ("cloud_charge", entry.cloud_reservation, key, amount)
        assert not any(call[0] in ("hold", "settle", "release") for call in ledger.calls)
    finally:
        current_request.reset(token)


async def test_default_alias_refuses_human_calls_and_cloud_aliases_are_checked_by_the_live_grant(ledger):
    with pytest.raises(HTTPException) as error:
        await pre_call({"model":"default","messages":[]})
    assert error.value.status_code == 403 and not ledger.calls
    token = current_request.set(SimpleNamespace(headers={"authorization":"Bearer "+"c"*43,
        "x-atum-controller":"15800000-0000-4000-8000-000000000001","x-atum-model-grant":"g"*43}))
    try:
        await pre_call({"model":"binh-minh","messages":[]})
        assert ledger.calls[0][0:2] == ("cloud_reserve", "binh-minh")
    finally:
        current_request.reset(token)


async def test_curated_cloud_aliases_require_a_live_cloud_grant(ledger):
    hooks.settings().models.update(load_models(Path(__file__).parents[1] / "atum-models.yaml"))
    with pytest.raises(HTTPException) as refused:
        await pre_call({"model": "sonnet", "messages": []})
    assert refused.value.status_code == 403 and not ledger.calls
    token = current_request.set(SimpleNamespace(headers={"authorization": "Bearer " + "c" * 43,
        "x-atum-controller": "15800000-0000-4000-8000-000000000001", "x-atum-model-grant": "g" * 43}))
    try:
        result = await pre_call({"model": "sonnet", "messages": []})
    finally:
        current_request.reset(token)
    assert result[hooks.PROVIDER_EFFORT] == {"effort": "high"}
    assert ledger.calls[0][0:3] == ("cloud_reserve", "sonnet", "high")


@pytest.mark.parametrize(("alias", "model", "input_budget", "output_budget", "hold", "effort"), [
    ("nguyet-thuc", "openai/gpt-6-luna", 140_000, 65_536, 3_749_611_500, "medium"),
    ("nhat-thuc", "openai/gpt-6.1-terra", 120_000, 65_536, 21_757_248_000, "medium"),
    ("sonnet", "anthropic/claude-sonnet-5.5", 128_000, 16_384, 32_845_824_000, "high"),
])
async def test_governed_shortlist_pins_and_live_ledger_refusal(
    ledger, monkeypatch, alias, model, input_budget, output_budget, hold, effort,
):
    root = Path(__file__).parents[1]
    hooks.settings().models.update(load_models(root / "atum-models.yaml"))
    config = yaml.safe_load((root / "config.yaml").read_text())
    route = next(row["litellm_params"] for row in config["model_list"] if row["model_name"] == alias)
    provider = route["extra_body"]["provider"]
    assert route["model"] == "openrouter/" + model
    assert provider["data_collection"] == "deny" and "zdr" not in provider
    assert provider["allow_fallbacks"] is False
    if alias == "sonnet":
        assert provider["only"] == ["amazon-bedrock", "google-vertex/global"]
    price = hooks.settings().models[alias]
    assert hold_micro_protons(price, input_budget, output_budget, Rates()) == hold

    def payload():
        return {"model": alias, "messages": [{"role": "user", "content": "test"}], "max_tokens": output_budget + 1}

    token = current_request.set(SimpleNamespace(headers={"authorization": "Bearer " + "c" * 43,
        "x-atum-controller": "15800000-0000-4000-8000-000000000001", "x-atum-model-grant": "g" * 43}))
    try:
        with monkeypatch.context() as denied:
            async def refuse(*args, **kwargs):
                raise HTTPException(403, "atum_cloud_budget_denied")

            denied.setattr(ledger, "cloud_reserve_model", refuse)
            with pytest.raises(HTTPException, match="atum_cloud_budget_denied"):
                await pre_call(payload())
            assert not hooks._open
        result = await pre_call(payload())
        assert result["max_tokens"] == output_budget
        assert result[hooks.PROVIDER_EFFORT] == {"effort": effort}
        assert ledger.calls[0][:3] == ("cloud_reserve", alias, effort)
    finally:
        current_request.reset(token)


async def test_human_omission_and_context_behavior_stays_unchanged(ledger):
    hooks.settings().models["nguyet-thuc"] = ModelPrice(Decimal("0.20"), Decimal("0.75"), 4096,
        ("low", "medium", "high"), {}, 1, "medium")
    result = await pre_call({"model": "nguyet-thuc", "messages": [{"role": "user", "content": "longer than one token"}]})
    assert hooks.PROVIDER_EFFORT not in result
    assert [call[0] for call in ledger.calls] == ["hold"]


async def test_the_protected_google_alias_is_an_ordinary_hold_marked_for_the_provider_call_check(ledger):
    hooks.settings().models[google_route.ALIAS] = ModelPrice(Decimal("0.30"), Decimal("2.50"), 16384)
    data = await pre_call({"model": google_route.ALIAS, "messages": [{"role": "user", "content": "hi"}],
                           "metadata": {google_route.MARK: False}})
    assert data["metadata"][google_route.MARK] is True
    assert [call[0] for call in ledger.calls] == ["hold"]
    # The request's own state, which no fallback or retry path can drop: its hold, no
    # provider call yet.
    state = protected_call.get()
    assert state.key == data["metadata"]["atum_hold_key"] and state.attempts == 0
    assert hooks._open[state.key].model == google_route.ALIAS
    # The mark is the server's: a client can't put it on another alias's call either, and
    # another call is never taken for a protected one.
    other = await pre_call({"model": "binh-minh", "messages": [{"role": "user", "content": "hi"}],
                            "metadata": {google_route.MARK: True}})
    assert google_route.MARK not in other["metadata"] and protected_call.get() is None


async def test_metadata_only_the_server_writes_is_discarded_from_client_input(ledger):
    """atum_* keys (holds, the protected mark) and the router's own model-group names: a
    client's value would forge a hold, a protected call, or a fallback's origin."""
    forged = {"atum_hold_key": "gw:victim", google_route.MARK: True, "model_group": google_route.ALIAS,
              "original_model_group": google_route.ALIAS, "keep": "me"}
    data = await pre_call({"model": "binh-minh", "messages": [], "metadata": dict(forged),
                           "litellm_metadata": dict(forged), "litellm_params": {"metadata": dict(forged)}})
    for container in (data["metadata"], data["litellm_metadata"], data["litellm_params"]["metadata"]):
        assert container.get("keep") == "me"
        assert not set(container) & {google_route.MARK, "model_group", "original_model_group"}
        assert container.get("atum_hold_key") != "gw:victim"
    assert protected_call.get() is None


async def test_a_cloud_grant_cannot_use_the_protected_google_alias(ledger):
    """Cloud tasks never read Google (spec/awareness/v1 §4, item 8): a grant holds Default only."""
    hooks.settings().models[google_route.ALIAS] = ModelPrice(Decimal("0.30"), Decimal("2.50"), 16384)
    token = current_request.set(SimpleNamespace(headers={"authorization": "Bearer " + "c" * 43,
        "x-atum-controller": "15800000-0000-4000-8000-000000000001", "x-atum-model-grant": "g" * 43}))
    try:
        with pytest.raises(HTTPException) as error:
            await pre_call({"model": google_route.ALIAS, "messages": [{"role": "user", "content": "hi"}]})
        assert error.value.status_code == 403 and not ledger.calls
    finally:
        current_request.reset(token)


async def test_hatch_is_an_authenticated_human_subsidy_not_a_customer_hold(ledger):
    operation = "20000000-0000-4000-8000-000000000044"
    token = current_request.set(SimpleNamespace(headers={"x-atum-pet-operation": operation}))
    try:
        configured = hooks.settings()
        configured.models["hatch"] = ModelPrice(Decimal("2.70"), Decimal("13.50"), 8192)
        data = await pre_call({"model": "hatch", "messages": [{"role": "user", "content": "design a dog"}], "max_tokens": 2500})
        key = data["metadata"]["atum_hold_key"]
        assert [call[0] for call in ledger.calls] == ["pet_reserve"]
        assert ledger.calls[0][1:3] == (PRINCIPAL, operation)
        assert not any(call[0] in {"hold", "settle", "release", "cloud_reserve"} for call in ledger.calls)
        await hooks.proton_meter.async_log_success_event(
            {"litellm_params": {"metadata": {"atum_hold_key": key}}},
            {"usage": {"cost": 0.0001}}, None, None)
        assert ledger.calls[-1][0] == "pet_settle"
        assert ledger.calls[-1][2] > 0
    finally:
        current_request.reset(token)


@pytest.mark.parametrize("headers, caller_value, body", [
    ({}, caller(), {"model": "hatch", "messages": [], "metadata": {"atum_pet_operation": "20000000-0000-4000-8000-000000000044"}}),
    ({"x-atum-pet-operation": "not-a-uuid"}, caller(), {"model": "hatch", "messages": []}),
    ({"x-atum-pet-operation": "20000000-0000-4000-8000-000000000044"},
     SimpleNamespace(metadata={"atum_cloud_controller": "x"}, user_id="cloud:x"), {"model": "hatch", "messages": []}),
    ({"x-atum-pet-operation": "20000000-0000-4000-8000-000000000044"},
     SimpleNamespace(metadata={"atum_principal": PRINCIPAL, "atum_operator": True}, user_id=PRINCIPAL), {"model": "hatch", "messages": []}),
])
async def test_hatch_refuses_missing_or_forged_identity_context(ledger, headers, caller_value, body):
    configured = hooks.settings()
    configured.models["hatch"] = ModelPrice(Decimal("2.70"), Decimal("13.50"), 8192)
    token = current_request.set(SimpleNamespace(headers=headers))
    try:
        with pytest.raises(HTTPException):
            await hooks.proton_meter.async_pre_call_hook(caller_value, None, body, "acompletion")
        assert not ledger.calls
    finally:
        current_request.reset(token)


async def test_hatch_refuses_client_cost_controls_and_settles_failure_without_a_user_debit(ledger):
    operation = "20000000-0000-4000-8000-000000000044"
    token = current_request.set(SimpleNamespace(headers={"x-atum-pet-operation": operation}))
    try:
        configured = hooks.settings()
        configured.models["hatch"] = ModelPrice(Decimal("2.70"), Decimal("13.50"), 8192)
        for field in ({"stream": True}, {"tools": [{"type": "function"}]}, {"tool_choice": "required"}):
            with pytest.raises(HTTPException):
                await pre_call({"model": "hatch", "messages": [], **field})
            assert not ledger.calls
        data = await pre_call({"model": "hatch", "messages": []})
        key = data["metadata"]["atum_hold_key"]
        amount = hooks._open[key].amount
        await hooks.proton_meter.async_post_call_failure_hook(data, RuntimeError(), caller())
        assert ledger.calls[-1] == ("pet_settle", "20000000-0000-4000-8000-000000000002", amount)
        assert not any(call[0] in {"hold", "settle", "release"} for call in ledger.calls)
    finally:
        current_request.reset(token)


@pytest.mark.parametrize(("code", "status", "detail"), [
    ("matrix_invalid", 400, "atum_pet_invalid_request"),
    ("pet_daily_limit", 429, "atum_pet_daily_limit"),
    ("pet_draft_denied", 403, "atum_pet_draft_denied"),
    ("pet_unavailable", 403, "atum_pet_unavailable"),
    ("pet_temporary", 503, "atum_pet_unavailable"),
])
async def test_hatch_maps_private_reservation_errors_without_leaking_them(ledger, code, status, detail):
    operation = "20000000-0000-4000-8000-000000000044"
    configured = hooks.settings()
    configured.models["hatch"] = ModelPrice(Decimal("2.70"), Decimal("13.50"), 8192)
    async def denied(*_args):
        raise PetDraftError(code)
    ledger.pet_draft_reserve = denied
    token = current_request.set(SimpleNamespace(headers={"x-atum-pet-operation": operation}))
    try:
        with pytest.raises(HTTPException) as refused:
            await pre_call({"model": "hatch", "messages": []})
        assert (refused.value.status_code, refused.value.detail) == (status, detail)
    finally:
        current_request.reset(token)


@pytest.mark.parametrize("data, call_type", [
    ({"model": "unpriced", "messages": []}, "acompletion"),
    ({"model": "binh-minh", "input": "x"}, "aembedding"),
])
async def test_refuses_unpriced_models_and_unbilled_calls(ledger, data, call_type):
    with pytest.raises(HTTPException) as refused:
        await pre_call(data, call_type)
    assert refused.value.status_code == 400 and not ledger.calls


@pytest.mark.parametrize("extra", [{"n": 5}, {"best_of": 3}, {"max_tokens": -1}, {"max_tokens": "4096"},
                                   {"max_completion_tokens": 0.5}, {"max_tokens": True}])
async def test_refuses_parameters_that_escape_the_hold(ledger, extra):
    with pytest.raises(HTTPException) as refused:
        await pre_call({"model": "binh-minh", "messages": [], **extra})
    assert refused.value.status_code == 400 and not ledger.calls


@pytest.mark.parametrize("code, status", [
    ("ledger_insufficient_protons", 402), ("ledger_unknown_principal", 403), ("ledger_error", 503)])
async def test_ledger_denials_map_to_http(ledger, code, status):
    ledger.fail = code
    with pytest.raises(HTTPException) as refused:
        await pre_call({"model": "binh-minh", "messages": []})
    assert refused.value.status_code == status


async def test_drops_client_fields_that_could_change_the_bill(ledger):
    _with_efforts("binh-minh")
    body = {"model": "binh-minh", "messages": [], "extra_body": {"max_tokens": 10**6}, "reasoning_effort": "high",
            "provider": {"order": ["expensive"]}, "temperature": 0.2}
    data = await pre_call({**body, "proxy_server_request": {"body": dict(body)}, "litellm_call_id": "internal"})
    assert "extra_body" not in data and "reasoning_effort" not in data and "provider" not in data
    assert data["temperature"] == 0.2 and data["litellm_call_id"] == "internal"  # allowed and internal fields stay


async def test_tools_schemas_and_images_are_counted_as_input(ledger):
    plain = {"model": "binh-minh", "messages": [{"role": "user", "content": "hi"}]}
    await pre_call(dict(plain))
    small = held_amount(ledger)
    ledger.calls.clear()
    tools = [{"type": "function", "function": {"name": f"tool_{i}", "description": "x" * 2000,
                                               "parameters": {"type": "object"}}} for i in range(20)]
    await pre_call({**plain, "tools": tools, "response_format": {"type": "json_object"}})
    with_tools = held_amount(ledger)
    ledger.calls.clear()
    image = {"role": "user", "content": [{"type": "text", "text": "look"},
                                         {"type": "image_url", "image_url": {"url": "data:image/png;base64," + "A" * 10}}]}
    await pre_call({"model": "binh-minh", "messages": [image]})
    with_image = held_amount(ledger)
    # 40,000 bytes of tool text is at least ~13,000 input tokens; an image at least 3,000.
    price = ModelPrice(Decimal("0.30"), Decimal("2.50"), 4096)
    assert with_tools - small >= hooks.hold_micro_protons(price, 13_000, 1, Rates()) - hooks.hold_micro_protons(price, 0, 1, Rates())
    assert with_image > small


async def test_an_inline_file_part_is_admitted_and_priced_from_its_bytes(ledger):
    """The line-up's catalogue rows list `file` input (spec/model-choice v1.2): the part
    goes on to the provider, and the hold counts its encoded bytes at the same
    three-bytes-per-token bound the rest of the estimate uses."""
    part = {"type": "file", "file": {"filename": "policy.pdf",
                                     "file_data": "data:application/pdf;base64," + "A" * 120_000}}
    message = {"role": "user", "content": [{"type": "text", "text": "summarize"}, part]}
    data = await pre_call({"model": "binh-minh", "messages": [message]})
    with_file = held_amount(ledger)
    assert part in data["messages"][-1]["content"]
    ledger.calls.clear()
    await pre_call({"model": "binh-minh", "messages": [{"role": "user", "content": [{"type": "text", "text": "summarize"}]}]})
    without = held_amount(ledger)
    # 120,000 encoded bytes are at least 40,000 input tokens at the gateway's bound.
    price = ModelPrice(Decimal("0.30"), Decimal("2.50"), 4096)
    assert with_file - without >= hooks.hold_micro_protons(price, 40_000, 1, Rates()) - hooks.hold_micro_protons(price, 0, 1, Rates())


async def test_refuses_a_file_over_the_models_context_budget(ledger):
    """An attachment's token bound must fit the selected alias's context budget on its
    own: the hold is sized from the same bytes, so one over-budget file is refused
    before any hold rather than held for and buffered."""
    hooks.settings().models["binh-minh"] = ModelPrice(Decimal("0.30"), Decimal("2.50"), 4096, context_tokens=1_000)
    part = {"type": "file", "file": {"filename": "big.pdf",
                                     "file_data": "data:application/pdf;base64," + "A" * 299_972}}
    with pytest.raises(HTTPException) as refused:
        await pre_call({"model": "binh-minh", "messages": [{"role": "user", "content": [part]}]})
    assert refused.value.status_code == 400 and refused.value.detail == "atum_context_too_large"
    assert not ledger.calls


async def test_refuses_an_inline_file_payload_over_the_shared_gateway_ceiling(ledger):
    """A huge context budget cannot make the gateway buffer an unbounded body: the total
    encoded bytes of inline file parts stay under MAX_INLINE_FILE_BYTES, refused before
    any hold (the 2 GiB gateway memory is shared by every in-flight call)."""
    hooks.settings().models["binh-minh"] = ModelPrice(Decimal("0.30"), Decimal("2.50"), 4096, context_tokens=10**9)
    part = {"type": "file", "file": {"filename": "huge.pdf",
                                     "file_data": "data:application/pdf;base64," + "A" * hooks.MAX_INLINE_FILE_BYTES}}
    with pytest.raises(HTTPException) as refused:
        await pre_call({"model": "binh-minh", "messages": [{"role": "user", "content": [part]}]})
    assert refused.value.status_code == 400 and refused.value.detail == "atum_input_too_large"
    assert not ledger.calls


async def test_admits_a_file_just_under_both_caps_and_prices_it(ledger):
    """At the boundary: 300,000 encoded bytes are exactly 100,000 tokens, the model's
    budget, and under the shared ceiling, so the file is admitted and held for."""
    hooks.settings().models["binh-minh"] = ModelPrice(Decimal("0.30"), Decimal("2.50"), 4096, context_tokens=100_000)
    part = {"type": "file", "file": {"filename": "policy.pdf",
                                     "file_data": "data:application/pdf;base64," + "A" * 299_972}}
    text = {"type": "text", "text": "summarize"}
    data = await pre_call({"model": "binh-minh", "messages": [{"role": "user", "content": [text, part]}]})
    with_file = held_amount(ledger)
    assert part in data["messages"][-1]["content"]
    ledger.calls.clear()
    await pre_call({"model": "binh-minh", "messages": [{"role": "user", "content": [text]}]})
    without = held_amount(ledger)
    price = ModelPrice(Decimal("0.30"), Decimal("2.50"), 4096)
    assert with_file - without >= hooks.hold_micro_protons(price, 100_000, 1, Rates()) - hooks.hold_micro_protons(price, 0, 1, Rates())


@pytest.mark.parametrize("file", [
    {"filename": "x.pdf", "file_data": "https://example.test/x.pdf"},
    {"filename": "x.pdf", "file_data": "data:application/pdf," + "A" * 8},
    {"filename": "x.pdf", "file_id": "file-123"},
    {"filename": "x.pdf"},
    {},
    "x.pdf",
])
async def test_refuses_a_file_part_it_cannot_price(ledger, file):
    """A file the gateway cannot size (a URL, a provider file id, no content at all) is
    refused before any hold, like an image that is not https or inline."""
    message = {"role": "user", "content": [{"type": "file", "file": file}]}
    with pytest.raises(HTTPException) as refused:
        await pre_call({"model": "binh-minh", "messages": [message]})
    assert refused.value.detail == "atum_unsupported_content" and not ledger.calls


async def test_a_hatch_draft_does_not_admit_file_parts(ledger):
    """Hatch keeps its own fixed subsidy shape (text and images); a file part is refused."""
    operation = "20000000-0000-4000-8000-000000000044"
    hooks.settings().models["hatch"] = ModelPrice(Decimal("2.70"), Decimal("13.50"), 8192)
    part = {"type": "file", "file": {"filename": "x.pdf",
                                     "file_data": "data:application/pdf;base64," + "A" * 8}}
    token = current_request.set(SimpleNamespace(headers={"x-atum-pet-operation": operation}))
    try:
        with pytest.raises(HTTPException) as refused:
            await pre_call({"model": "hatch", "messages": [{"role": "user", "content": [part]}]})
        assert refused.value.detail == "atum_unsupported_content" and not ledger.calls
    finally:
        current_request.reset(token)


@pytest.mark.parametrize("part", [
    {"type": "input_audio", "input_audio": {"data": "x", "format": "wav"}},
    {"type": "video_url", "video_url": {"url": "https://video.test/a.mp4"}},
])
async def test_refuses_content_parts_no_served_model_lists(ledger, part):
    """Audio and video wait for a model whose catalogue row advertises them."""
    content = {"role": "user", "content": [part]}
    with pytest.raises(HTTPException) as refused:
        await pre_call({"model": "binh-minh", "messages": [content]})
    assert refused.value.detail == "atum_unsupported_content" and not ledger.calls


async def open_call(ledger):
    data = await pre_call({"model": "binh-minh", "messages": [{"role": "user", "content": "hi"}]})
    return data, data["metadata"]["atum_hold_key"]


async def drain():
    await asyncio.gather(*list(hooks._reconciling))


async def success(ledger, response, response_cost=None, key=None):
    await hooks.proton_meter.async_log_success_event(
        {"litellm_params": {"metadata": {"atum_hold_key": key}}, "response_cost": response_cost}, response, None, None)
    await drain()
    return ledger.calls[-1]


async def test_settles_the_provider_reported_cost(ledger):
    _, key = await open_call(ledger)
    call = await success(ledger, {"usage": {"cost": 0.0001, "prompt_tokens": 10, "completion_tokens": 20}}, 0.5, key)
    assert call == ("settle", "h-1", 4_050_000, key + ":settle")  # 0.0001 USD = 4.05 Protons
    assert key not in hooks._open


async def test_falls_back_to_token_usage_at_pinned_prices(ledger):
    _, key = await open_call(ledger)
    call = await success(ledger, {"usage": {"prompt_tokens": 1000, "completion_tokens": 1000}}, key=key)
    assert call[2] == 113_400_000  # 0.0028 USD = 113.4 Protons


async def test_litellm_price_list_is_not_trusted(ledger):
    # LiteLLM reports 0 for a model missing from its price list; the pinned price wins.
    _, key = await open_call(ledger)
    call = await success(ledger, {"usage": {"prompt_tokens": 1000, "completion_tokens": 1000}}, 0.0, key)
    assert call[2] == 113_400_000  # 0.0028 USD at the pinned price = 113.4 Protons


async def test_a_reported_zero_cost_is_not_a_free_call(ledger):
    _, key = await open_call(ledger)
    call = await success(ledger, {"usage": {"cost": 0, "prompt_tokens": 1000, "completion_tokens": 1000}}, key=key)
    assert call[2] == 113_400_000  # the pinned price, not 0
    _, key = await open_call(ledger)
    assert (await success(ledger, {"usage": {"cost": 0.0}}, key=key))[2] == held_amount(ledger)


async def test_never_free_without_cost_or_usage(ledger):
    _, key = await open_call(ledger)
    assert (await success(ledger, {}, key=key))[2] == held_amount(ledger)


async def test_charge_never_exceeds_the_hold_and_overage_is_logged(ledger, caplog, monkeypatch):
    monkeypatch.setattr(hooks.log, "propagate", True)  # caplog listens on the root logger
    _, key = await open_call(ledger)
    with caplog.at_level(logging.WARNING, logger="atum.gateway"):
        call = await success(ledger, {"usage": {"cost": 1.0}}, key=key)
    assert call[2] == held_amount(ledger)
    assert "atum_cost_exceeds_hold" in caplog.text


async def test_the_protected_google_route_never_settles_above_its_pinned_price(ledger, caplog, monkeypatch):
    """OpenRouter's max_price should make a higher bill impossible; if one ever comes, the
    customer pays the pinned price for the tokens used, and the error line is the alert."""
    monkeypatch.setattr(hooks.log, "propagate", True)  # caplog listens on the root logger
    price = ModelPrice(Decimal("0.30"), Decimal("2.50"), 16384)
    hooks.settings().models[google_route.ALIAS] = price
    pinned = hooks.usd_to_micro_protons(price.usd(1000, 1000), Rates())
    data = await pre_call({"model": google_route.ALIAS, "messages": [{"role": "user", "content": "hi"}]})
    key = data["metadata"]["atum_hold_key"]
    with caplog.at_level(logging.WARNING, logger="atum.gateway"):
        call = await success(ledger, {"usage": {"cost": 0.01, "prompt_tokens": 1000, "completion_tokens": 1000}},
                             key=key)
    assert call[2] == pinned and pinned < held_amount(ledger)
    assert "atum_google_price_exceeded" in caplog.text
    # A bill at or under the pinned price (cached input is cheaper) settles as billed.
    caplog.clear()
    data = await pre_call({"model": google_route.ALIAS, "messages": [{"role": "user", "content": "hi"}]})
    call = await success(ledger, {"usage": {"cost": 0.0001, "prompt_tokens": 1000, "completion_tokens": 1000}},
                         key=data["metadata"]["atum_hold_key"])
    assert call[2] == hooks.usd_to_micro_protons("0.0001", Rates()) < pinned
    assert "atum_google_price_exceeded" not in caplog.text


async def test_other_aliases_still_settle_what_openrouter_billed(ledger):
    """The pinned-price cap is the protected route's; elsewhere the provider's bill (up to
    the hold) is what Atum pays and charges."""
    _, key = await open_call(ledger)
    usage = {"cost": 0.01, "prompt_tokens": 1000, "completion_tokens": 1000}
    call = await success(ledger, {"usage": usage}, key=key)
    assert call[2] == min(hooks.usd_to_micro_protons("0.01", Rates()), held_amount(ledger))
    assert call[2] > hooks.pinned_charge("binh-minh", usage)


async def test_settlement_retries_the_same_key_through_connection_loss(ledger):
    _, key = await open_call(ledger)
    ledger.settle_errors = [ConnectionError("pooler reset"), LedgerError("ledger_error")]
    await success(ledger, {"usage": {"cost": 0.0001}}, key=key)
    settles = [call for call in ledger.calls if call[0] == "settle"]
    assert len(settles) == 3 and {call[3] for call in settles} == {key + ":settle"}


async def test_a_hold_the_sweep_already_closed_counts_as_settled(ledger):
    _, key = await open_call(ledger)
    ledger.settle_errors = [LedgerError("ledger_hold_not_open")]
    await success(ledger, {"usage": {"cost": 0.0001}}, key=key)
    assert len([call for call in ledger.calls if call[0] == "settle"]) == 1


async def test_failure_before_output_releases(ledger):
    data, key = await open_call(ledger)
    await hooks.proton_meter.async_post_call_failure_hook(data, RuntimeError(), caller())
    assert ledger.calls[-1] == ("release", "h-1", key + ":release")


async def test_failure_after_streamed_output_is_left_for_the_sweep(ledger):
    data, key = await open_call(ledger)

    async def provider():
        yield "chunk"

    chunks = [c async for c in hooks.proton_meter.async_post_call_streaming_iterator_hook(caller(), provider(), data)]
    assert chunks == ["chunk"] and hooks._open[key].streamed
    await hooks.proton_meter.async_post_call_failure_hook(data, RuntimeError(), caller())
    assert ledger.calls[-1][0] == "hold"  # neither released nor settled here


async def test_client_named_holds_are_never_closed(ledger):
    forged = {"atum_hold_key": "gw:someone-else", "atum_hold": "h-victim", "atum_hold_amount": 1}
    data = {"model": "unpriced", "messages": [], "metadata": dict(forged)}
    with pytest.raises(HTTPException):
        await pre_call(data)
    assert not any(k.startswith("atum_") for k in data["metadata"])
    await hooks.proton_meter.async_post_call_failure_hook({"metadata": dict(forged)}, RuntimeError(), caller())
    await hooks.proton_meter.async_log_success_event({"litellm_params": {"metadata": dict(forged)}}, {}, None, None)
    assert not ledger.calls


async def test_sweep_charges_abandoned_usage_one_hold_per_call(ledger):
    _, key = await open_call(ledger)
    hooks._open[key].created -= 3 * hooks.STALE_MINUTES * 60
    assert await hooks.sweep_once() == 2
    assert [c for c in ledger.calls if c[0] == "sweep"] == [("sweep", hooks.STALE_MINUTES)] * 3  # until none is left
    assert key not in hooks._open
    ledger.stale = [f"h-{i}" for i in range(10)]
    assert await hooks.sweep_once(limit=4) == 4


def streamed_response(finish_reason, usage):
    return {"choices": [{"finish_reason": finish_reason}], "usage": usage}


async def test_an_abandoned_stream_is_charged_its_reservation(ledger):
    data, key = await open_call(ledger)

    async def provider():
        yield "chunk"

    [c async for c in hooks.proton_meter.async_post_call_streaming_iterator_hook(caller(), provider(), data)]
    call = await success(ledger, streamed_response(None, {"prompt_tokens": 10, "completion_tokens": 3}), key=key)
    assert call[2] == held_amount(ledger)


async def test_a_completed_stream_pays_its_actual_cost(ledger):
    data, key = await open_call(ledger)

    async def provider():
        yield "chunk"

    [c async for c in hooks.proton_meter.async_post_call_streaming_iterator_hook(caller(), provider(), data)]
    # A completed OpenRouter stream ends with its usage chunk, cost included.
    call = await success(ledger, streamed_response("stop", {"cost": 0.0028, "prompt_tokens": 1000}), key=key)
    assert call[2] == 113_400_000


@pytest.mark.parametrize("url", ["http://example.test/x.png", "file:///etc/passwd", "data:text/plain;base64,QQ==", None])
async def test_refuses_images_that_are_not_https_or_inline_images(ledger, url):
    image = {"role": "user", "content": [{"type": "image_url", "image_url": {"url": url}}]}
    with pytest.raises(HTTPException) as refused:
        await pre_call({"model": "binh-minh", "messages": [image]})
    assert refused.value.detail == "atum_unsupported_content" and not ledger.calls


async def test_caps_the_number_of_images(ledger):
    parts = [{"type": "image_url", "image_url": {"url": "https://img.test/a.png"}}] * (hooks.MAX_IMAGES + 1)
    with pytest.raises(HTTPException) as refused:
        await pre_call({"model": "binh-minh", "messages": [{"role": "user", "content": parts}]})
    assert refused.value.detail == "atum_too_many_images" and not ledger.calls


async def test_drops_litellm_overrides_even_outside_the_body(ledger):
    # As LiteLLM leaves them after reading x-litellm-timeout, x-litellm-num-retries,
    # x-litellm-keepalive-seconds, anthropic-beta, Cache-Control and ?api-version=
    # (client_side_timeout is its note that the client chose the timeout).
    overrides = {"timeout": 0.01, "num_retries": 9, "fallbacks": ["pricey"], "api_base": "https://elsewhere.test",
                 "mock_response": "x", "client_side_timeout": True, "keepalive_seconds": 1.0, "api_version": "x",
                 "provider_specific_header": {"custom_llm_provider": "anthropic", "extra_headers": {"x": "1"}},
                 "ttl": 60}
    data = await pre_call({"model": "binh-minh", "messages": [], **overrides})
    assert not set(overrides) & set(data)


async def test_a_hold_whose_reply_was_lost_is_replayed_with_the_same_key(ledger):
    ledger.hold_errors = [ConnectionError("pooler reset")]
    data = await pre_call({"model": "binh-minh", "messages": []})
    holds = [c for c in ledger.calls if c[0] == "hold"]
    assert len(holds) == 2 and holds[0][4] == holds[1][4]
    assert data["metadata"]["atum_hold_key"] in hooks._open
    ledger.calls.clear()
    ledger.hold_errors = [ConnectionError("down"), ConnectionError("down")]
    with pytest.raises(HTTPException) as refused:
        await pre_call({"model": "binh-minh", "messages": []})
    assert refused.value.status_code == 503



async def test_litellm_disconnect_billing_is_charged_the_reservation(ledger):
    """LiteLLM assembles the partial answer with a default finish_reason of "stop"."""
    _, key = await open_call(ledger)
    meta = {"atum_hold_key": key, "client_disconnected": True}
    await hooks.proton_meter.async_log_success_event(
        {"litellm_params": {"metadata": meta}}, streamed_response("stop", {"prompt_tokens": 10, "completion_tokens": 3}),
        None, None)
    await drain()
    assert ledger.calls[-1][2] == held_amount(ledger)


async def test_a_disconnect_settles_what_openrouter_finally_billed(ledger, monkeypatch):
    """The partial cost only covers streamed chunks; the provider bills the whole answer."""
    asked = []

    async def billed(generation):
        asked.append(generation)
        return None if len(asked) < 2 else (hooks.Decimal("0.0001"), {})  # final on the second try

    monkeypatch.setattr(hooks, "generation_bill", billed)
    _, key = await open_call(ledger)
    meta = {"atum_hold_key": key, "client_disconnected": True}
    response = {**streamed_response("stop", {"cost": 0.00001}), "id": "gen-1790404607-BMc5r6MLIhBxaruB"}
    await hooks.proton_meter.async_log_success_event({"litellm_params": {"metadata": meta}}, response, None, None)
    assert [c for c in ledger.calls if c[0] == "settle"] == []  # held open until OpenRouter's final bill
    await drain()
    assert ledger.calls[-1][2] == 4_050_000 and asked == ["gen-1790404607-BMc5r6MLIhBxaruB"] * 2


async def test_an_unreconcilable_disconnect_is_charged_the_reservation(ledger, monkeypatch):
    async def unknown(generation):
        return None

    monkeypatch.setattr(hooks, "generation_bill", unknown)
    _, key = await open_call(ledger)
    meta = {"atum_hold_key": key, "client_disconnected": True}
    response = {**streamed_response("stop", {"cost": 0.00001}), "id": "gen-abcdefgh12345678"}
    await hooks.proton_meter.async_log_success_event({"litellm_params": {"metadata": meta}}, response, None, None)
    await drain()
    assert ledger.calls[-1][2] == held_amount(ledger)


async def _protected_stream(ledger):
    """A protected stream, held and open: (key, entry)."""
    hooks.settings().models[google_route.ALIAS] = ModelPrice(Decimal("0.30"), Decimal("2.50"), 16384)
    data = await pre_call({"model": google_route.ALIAS, "messages": [{"role": "user", "content": "hi"}],
                           "stream": True})
    key = data["metadata"]["atum_hold_key"]
    return key, hooks._open[key]


async def _abandon(key, generation="gen-abcdefgh12345678"):
    meta = {"atum_hold_key": key, "client_disconnected": True}
    response = {**streamed_response("stop", {"cost": 0.00001, "prompt_tokens": 1, "completion_tokens": 1}),
                "id": generation}
    await hooks.proton_meter.async_log_success_event({"litellm_params": {"metadata": meta}}, response, None, None)
    await drain()


async def test_an_abandoned_protected_stream_settles_at_most_its_final_tokens_at_the_pinned_price(
        ledger, caplog, monkeypatch):
    """OpenRouter's final bill for the generation, cut to its final tokens at the pinned price
    (and the alert written) when it is higher."""
    async def billed(generation):
        return hooks.Decimal("0.01"), {"prompt_tokens": 1000, "completion_tokens": 1000}

    monkeypatch.setattr(hooks, "generation_bill", billed)
    monkeypatch.setattr(hooks.log, "propagate", True)
    key, entry = await _protected_stream(ledger)
    pinned = hooks.usd_to_micro_protons(ModelPrice(Decimal("0.30"), Decimal("2.50"), 16384).usd(1000, 1000), Rates())
    with caplog.at_level(logging.INFO, logger="atum.gateway"):
        await _abandon(key)
    assert ledger.calls[-1][0] == "settle" and ledger.calls[-1][2] == pinned < entry.amount
    alert = _gateway_lines(caplog, "atum_google_price_exceeded ")
    assert alert and _fields(alert[-1])["basis"] == "tokens" and int(_fields(alert[-1])["pinned"]) == pinned
    assert "source=pinned_price" in _gateway_lines(caplog, "settle ")[-1]


async def test_an_abandoned_protected_stream_billed_under_the_pinned_price_settles_as_billed(
        ledger, caplog, monkeypatch):
    async def billed(generation):
        return hooks.Decimal("0.0001"), {"prompt_tokens": 1000, "completion_tokens": 1000}

    monkeypatch.setattr(hooks, "generation_bill", billed)
    monkeypatch.setattr(hooks.log, "propagate", True)
    key, _ = await _protected_stream(ledger)
    with caplog.at_level(logging.INFO, logger="atum.gateway"):
        await _abandon(key)
    assert ledger.calls[-1][2] == hooks.usd_to_micro_protons("0.0001", Rates())
    assert not _gateway_lines(caplog, "atum_google_price_exceeded ")


@pytest.mark.parametrize("bill", [None, (Decimal("1"), {})], ids=["unknown", "no-tokens"])
async def test_an_abandoned_protected_stream_without_final_tokens_settles_at_most_its_pinned_worst_case(
        ledger, caplog, monkeypatch, bill):
    """No final token counts (no record, or one without them): the hold's worst case at the
    pinned price, without the hold's safety margin, never the hold itself. The partial usage
    the stream carried when it was left is not a basis: the provider kept generating."""
    async def lookup(generation):
        return bill

    monkeypatch.setattr(hooks, "generation_bill", lookup)
    monkeypatch.setattr(hooks.log, "propagate", True)
    key, entry = await _protected_stream(ledger)
    assert entry.ceiling is not None and entry.ceiling * 12_000 <= entry.amount * 10_000 + 12_000
    with caplog.at_level(logging.INFO, logger="atum.gateway"):
        await _abandon(key)
    assert ledger.calls[-1][0] == "settle" and ledger.calls[-1][2] == entry.ceiling < entry.amount
    alert = _gateway_lines(caplog, "atum_google_price_exceeded ")
    assert alert and _fields(alert[-1])["basis"] == "worst_case"


async def test_a_protected_stream_that_fails_after_output_settles_at_most_its_pinned_worst_case(ledger):
    """Output reached the client, so it is charged, not refunded; on the protected route now,
    at no more than the pinned price, rather than the full hold by the stale sweep."""
    key, entry = await _protected_stream(ledger)
    entry.streamed = True
    await hooks.proton_meter.async_post_call_failure_hook({"metadata": {"atum_hold_key": key}}, RuntimeError(), None)
    await drain()
    assert key not in hooks._open
    assert ledger.calls[-1] == ("settle", "h-1", entry.ceiling, key + ":settle") and entry.ceiling < entry.amount


async def test_an_ordinary_stream_that_fails_after_output_is_still_left_for_the_sweep(ledger):
    data, key = await open_call(ledger)
    hooks._open[key].streamed = True
    await hooks.proton_meter.async_post_call_failure_hook({"metadata": {"atum_hold_key": key}}, RuntimeError(), None)
    await drain()
    assert key in hooks._open and ledger.calls[-1][0] == "hold"


@pytest.mark.parametrize("total,upstream,byok,expected", [
    (0, 3.3e-6, True, Decimal("0.0000033")),
    (0.0001, 0.002, True, Decimal("0.0021")),
    (0, None, True, None),
    (0, 0, True, Decimal(0)),
    (0, True, True, None),
    (0, float("inf"), True, None),
    (0, -1, True, None),
    (0.0001, None, True, Decimal("0.0001")),
    (False, 0.002, True, None),
    (float("inf"), 0.002, True, None),
    (0, 0.002, False, Decimal(0)),
    (0.0001, 0.002, 1, Decimal("0.0001")),
])
async def test_generation_byok_cost(monkeypatch, total, upstream, byok, expected):
    record = {"total_cost": total, "upstream_inference_cost": upstream, "is_byok": byok,
              "native_tokens_prompt": 8, "native_tokens_completion": 5}
    response = SimpleNamespace(status_code=200, json=lambda: {"data": record})
    monkeypatch.setenv("OPENROUTER_API_KEY", "fixture")
    monkeypatch.setattr(httpx.AsyncClient, "get", AsyncMock(return_value=response))
    bill = await hooks.generation_bill("gen-example123")
    assert bill == (None if expected is None else (expected, {"prompt_tokens": 8, "completion_tokens": 5}))


@pytest.mark.parametrize("invalid", [True, False, None, "0.1", -1, float("inf"), float("nan")])
def test_invalid_byok_component_cannot_make_a_receipt(invalid):
    for fee, upstream in [(invalid, 0.002), (0.0001, invalid)]:
        usage = {"cost": fee, "is_byok": True, "cost_details": {"upstream_inference_cost": upstream}}
        assert hooks._usage_cost_usd(usage) is None
        call = hooks.company_turn.Call("reservation", "key")
        call.observe_body({"usage": usage})
        assert call.observed_cost_usd is None


def test_byok_usage_adds_before_rounding_and_requires_explicit_flag(ledger):
    usage = {"prompt_tokens": 100, "completion_tokens": 20,
             "cost_details": {"upstream_inference_cost": 3.3e-6}}
    pinned = hooks.pinned_charge("default", usage)
    for flag in ({}, {"is_byok": False}, {"is_byok": 1}, {"is_byok": "true"}):
        receipt = {**usage, **flag, "cost": 0}
        assert hooks._usage_cost_usd(receipt) is None
        assert hooks.charge_for(HELD, "default", receipt) == pinned
    usage["is_byok"] = True
    assert hooks._usage_cost_usd(usage) == Decimal("0.0000033")
    usage["cost"] = 0.5e-6
    assert hooks._usage_cost_usd(usage) == Decimal("0.0000038")
    assert hooks.charge_for(HELD, "default", usage) == 162_000


async def test_the_generation_record_gives_its_final_native_tokens(monkeypatch):
    seen = {}

    class Response:
        status_code = 200

        @staticmethod
        def json():
            return {"data": {"total_cost": 0.002, "tokens_prompt": 10, "tokens_completion": 20,
                             "native_tokens_prompt": 11, "native_tokens_completion": 22}}

    class Client:
        def __init__(self, **kwargs):
            pass

        async def __aenter__(self):
            return self

        async def __aexit__(self, *exc):
            return False

        async def get(self, url, params=None, headers=None):
            seen["url"] = url
            return Response()

    monkeypatch.setenv("OPENROUTER_API_KEY", "sk-or-test")
    monkeypatch.delenv("OPENROUTER_API_BASE", raising=False)
    monkeypatch.setattr(hooks.httpx, "AsyncClient", Client)
    assert await hooks.generation_bill("gen-abcdefgh12345678") == (
        Decimal("0.002"), {"prompt_tokens": 11, "completion_tokens": 22})
    assert seen["url"] == google_route.OPENROUTER + "/generation"
    # Anywhere but staging, a moved OpenRouter base never receives the managed key.
    monkeypatch.setenv("OPENROUTER_API_BASE", "https://elsewhere.test/api/v1")
    monkeypatch.delenv("ATUM_GATEWAY_ENVIRONMENT", raising=False)
    await hooks.generation_bill("gen-abcdefgh12345678")
    assert seen["url"] == google_route.OPENROUTER + "/generation"


async def test_generation_lookup_refuses_ids_that_are_not_openrouter_generations(monkeypatch):
    monkeypatch.setenv("OPENROUTER_API_KEY", "sk-or-test")
    for generation in [None, "", "../../admin", "gen-", "gen-x/y?z=1"]:
        assert await hooks.generation_cost(generation) is None



async def test_a_stream_abandoned_before_its_first_chunk_is_charged_the_reservation(ledger):
    data = await pre_call({"model": "binh-minh", "messages": [{"role": "user", "content": "hi"}], "stream": True})
    key = data["metadata"]["atum_hold_key"]
    # LiteLLM bills only the prompt it saw; no chunk passed through, no provider cost.
    await success(ledger, {"usage": {"prompt_tokens": 12, "completion_tokens": 0}}, key=key)
    assert ledger.calls[-1][2] == held_amount(ledger)


async def test_a_non_stream_call_without_provider_cost_uses_token_prices(ledger):
    _, key = await open_call(ledger)
    call = await success(ledger, {"usage": {"prompt_tokens": 1000, "completion_tokens": 1000}}, key=key)
    assert call[2] == 113_400_000


# --- F1/F2 (plan 2026-09-26 reliable local-first chat) --------------------------------


class _Request:
    def __init__(self, gone):
        self.gone = gone
        self.headers = {}

    async def is_disconnected(self):
        return self.gone


def _with_request(gone):
    from atum_gateway.context import current_request

    return current_request.set(_Request(gone))


async def test_a_client_that_already_left_is_released_before_the_upstream_call(ledger):
    from atum_gateway.context import current_request

    token = _with_request(True)
    try:
        with pytest.raises(HTTPException) as caught:
            await pre_call({"model": "binh-minh", "messages": [{"role": "user", "content": "hi"}]})
    finally:
        current_request.reset(token)
    assert caught.value.status_code == 499 and caught.value.detail == "atum_client_gone"
    kinds = [call[0] for call in ledger.calls]
    assert kinds == ["hold", "release"]
    assert hooks._open == {}


async def test_a_client_still_there_goes_on_to_the_upstream_call(ledger):
    from atum_gateway.context import current_request

    token = _with_request(False)
    try:
        data = await pre_call({"model": "binh-minh", "messages": [{"role": "user", "content": "hi"}]})
    finally:
        current_request.reset(token)
    assert "atum_hold_key" in data["metadata"]
    assert [call[0] for call in ledger.calls] == ["hold"]


async def test_no_request_context_changes_nothing(ledger):
    data = await pre_call({"model": "binh-minh", "messages": [{"role": "user", "content": "hi"}]})
    assert "atum_hold_key" in data["metadata"]


async def test_the_request_set_in_auth_reaches_a_task_created_later(ledger):
    """LiteLLM may run the hook in a task it creates after authentication: contexts copy."""
    from atum_gateway.context import current_request

    token = current_request.set(_Request(True))
    try:
        gone = await asyncio.get_running_loop().create_task(hooks._client_gone())
    finally:
        current_request.reset(token)
    assert gone is True


async def test_each_hold_attempt_is_bounded_and_an_unacknowledged_hold_is_released(ledger, monkeypatch):
    monkeypatch.setattr(hooks, "HOLD_TIMEOUT_SECONDS", 0.05)
    hanging = {"left": 2}
    original = ledger.hold

    async def slow_hold(principal, amount, purpose, key):
        if hanging["left"]:
            hanging["left"] -= 1
            ledger.calls.append(("hold-hung", principal, amount, purpose, key))
            await asyncio.Event().wait()  # a database that never answers
        return await original(principal, amount, purpose, key)

    monkeypatch.setattr(ledger, "hold", slow_hold)
    with pytest.raises(HTTPException) as caught:
        await pre_call({"model": "binh-minh", "messages": [{"role": "user", "content": "hi"}]})
    assert caught.value.status_code == 503 and caught.value.detail == "atum_ledger_unavailable"

    # The refused call may have committed a hold: its key is replayed and released.
    for task in list(hooks._reconciling):
        await task
    kinds = [call[0] for call in ledger.calls]
    assert kinds == ["hold-hung", "hold-hung", "hold", "release"]
    keys = {call[4] for call in ledger.calls if call[0].startswith("hold")}
    assert len(keys) == 1


def test_ledger_connections_fail_fast_and_keep_alive():
    from atum_gateway.ledger import CONNECTION, Ledger

    assert CONNECTION["connect_timeout"] == 5
    assert (CONNECTION["keepalives"], CONNECTION["keepalives_idle"]) == (1, 30)
    assert (CONNECTION["keepalives_interval"], CONNECTION["keepalives_count"]) == (10, 3)
    pool = Ledger("host=127.0.0.1 dbname=unused")._pool
    assert pool.kwargs == CONNECTION


async def test_the_background_release_keeps_trying_after_a_failed_release(ledger, monkeypatch):
    monkeypatch.setattr(hooks, "HOLD_TIMEOUT_SECONDS", 0.05)
    releases = {"failures": hooks.SETTLE_ATTEMPTS}  # the whole first release fails
    original_release = ledger.release

    async def flaky_release(hold, key):
        if releases["failures"]:
            releases["failures"] -= 1
            ledger.calls.append(("release-failed", hold, key))
            raise ConnectionError("pooler reset")
        return await original_release(hold, key)

    monkeypatch.setattr(ledger, "release", flaky_release)
    await hooks._release_unacknowledged(PRINCIPAL, 100, "gw:k", "unacknowledged_hold")
    kinds = [call[0] for call in ledger.calls]
    assert kinds.count("release-failed") == hooks.SETTLE_ATTEMPTS
    assert kinds[-1] == "release"
    assert kinds.count("hold") == 2  # replayed again on the next delay


async def test_the_background_release_keeps_trying_through_a_transient_ledger_error(ledger, monkeypatch):
    errors = [LedgerError("ledger_error")]
    original = ledger.hold

    async def hold(principal, amount, purpose, key):
        if errors:
            ledger.calls.append(("hold-error", key))
            raise errors.pop(0)
        return await original(principal, amount, purpose, key)

    monkeypatch.setattr(ledger, "hold", hold)
    await hooks._release_unacknowledged(PRINCIPAL, 100, "gw:k", "unacknowledged_hold")
    assert [call[0] for call in ledger.calls] == ["hold-error", "hold", "release"]


@pytest.mark.parametrize("code", sorted(hooks.NOTHING_HELD))
async def test_the_background_release_stops_when_nothing_can_be_held(ledger, code):
    ledger.fail = code
    await hooks._release_unacknowledged(PRINCIPAL, 100, "gw:k", "unacknowledged_hold")
    assert [call[0] for call in ledger.calls] == ["hold"]


async def test_a_gone_client_whose_release_fails_is_released_in_the_background(ledger, monkeypatch):
    from atum_gateway.context import current_request

    failures = {"left": hooks.SETTLE_ATTEMPTS}
    original_release = ledger.release

    async def flaky_release(hold, key):
        if failures["left"]:
            failures["left"] -= 1
            raise ConnectionError("down")
        return await original_release(hold, key)

    monkeypatch.setattr(ledger, "release", flaky_release)
    token = _with_request(True)
    try:
        with pytest.raises(HTTPException) as caught:
            await pre_call({"model": "binh-minh", "messages": [{"role": "user", "content": "hi"}]})
    finally:
        current_request.reset(token)
    assert caught.value.status_code == 499
    for task in list(hooks._reconciling):
        await task
    assert [call[0] for call in ledger.calls][-1] == "release"


async def test_each_release_attempt_is_bounded(ledger, monkeypatch):
    monkeypatch.setattr(hooks, "HOLD_TIMEOUT_SECONDS", 0.05)
    hangs = {"left": 1}
    original_release = ledger.release

    async def slow_release(hold, key):
        if hangs["left"]:
            hangs["left"] -= 1
            await asyncio.Event().wait()
        return await original_release(hold, key)

    monkeypatch.setattr(ledger, "release", slow_release)
    assert await hooks._close(hooks.OpenHold("h-1", 100, "binh-minh"), "gw:k", None) is True
    assert [call[0] for call in ledger.calls] == ["release"]


# --- How long the caller waited (2026-09-27: a first call waited 64 s at the gateway) ---


def _gateway_lines(caplog, prefix):
    return [record.getMessage() for record in caplog.records
            if record.name == "atum.gateway" and record.getMessage().startswith(prefix)]


def _fields(line):
    return dict(part.split("=", 1) for part in line.split() if "=" in part)


async def test_a_streamed_call_logs_its_wait_its_hold_and_the_providers_share(ledger, caplog, monkeypatch):
    from datetime import datetime, timedelta

    from atum_gateway.context import request_received

    monkeypatch.setattr(hooks.log, "propagate", True)  # caplog listens on the root logger
    token = request_received.set(hooks.time.monotonic() - 2.0)  # authenticated two seconds ago
    try:
        data = await pre_call({"model": "binh-minh", "messages": [{"role": "user", "content": "hi"}], "stream": True})
    finally:
        request_received.reset(token)
    key = data["metadata"]["atum_hold_key"]

    async def provider():
        yield "chunk"

    [c async for c in hooks.proton_meter.async_post_call_streaming_iterator_hook(caller(), provider(), data)]
    asked = datetime(2026, 9, 27, 4, 57, 4)
    details = {"litellm_params": {"metadata": {"atum_hold_key": key}},
               "api_call_start_time": asked, "completion_start_time": asked + timedelta(milliseconds=1500)}
    with caplog.at_level(logging.INFO, logger="atum.gateway"):
        await hooks.proton_meter.async_log_success_event(
            details, {"id": "gen-1234567890", **streamed_response("stop", {"cost": 0.0001})}, None, None)
        await drain()
    assert ledger.calls[-1] == ("settle", "h-1", 4_050_000, key + ":settle")
    fields = _fields(_gateway_lines(caplog, "settle ")[-1])
    assert int(fields["wait_ms"]) >= 2000 and int(fields["hold_ms"]) >= 0
    assert fields["provider_ms"] == "1500" and fields["generation"] == "gen-1234567890"


async def test_unreadable_timings_and_ids_never_stop_a_settlement(ledger, caplog, monkeypatch):
    monkeypatch.setattr(hooks.log, "propagate", True)
    _, key = await open_call(ledger)
    details = {"litellm_params": {"metadata": {"atum_hold_key": key}},
               "api_call_start_time": "yesterday", "completion_start_time": None}
    with caplog.at_level(logging.INFO, logger="atum.gateway"):
        await hooks.proton_meter.async_log_success_event(
            details, {"id": "gen-1\nsettle hold=forged", "usage": {"cost": 0.0001}}, None, None)
        await drain()
    assert ledger.calls[-1] == ("settle", "h-1", 4_050_000, key + ":settle")
    line = _gateway_lines(caplog, "settle ")[-1]
    assert "provider_ms=- generation=-" in line and "forged" not in line
    assert int(_fields(line)["wait_ms"]) >= 0

    _, key = await open_call(ledger)
    hooks._open[key].received = None  # a broken timing is logged as unknown, and settles anyway
    with caplog.at_level(logging.INFO, logger="atum.gateway"):
        await success(ledger, {"usage": {"cost": 0.0001}}, key=key)
    assert ledger.calls[-1] == ("settle", "h-1", 4_050_000, key + ":settle")
    assert "wait_ms=- hold_ms=- provider_ms=-" in _gateway_lines(caplog, "settle ")[-1]


async def test_a_failed_call_logs_how_long_it_waited_and_only_the_error_type(ledger, caplog, monkeypatch):
    monkeypatch.setattr(hooks.log, "propagate", True)
    data, key = await open_call(ledger)
    with caplog.at_level(logging.INFO, logger="atum.gateway"):
        await hooks.proton_meter.async_post_call_failure_hook(data, TimeoutError("the provider's text"), caller())
    line = _gateway_lines(caplog, "failed ")[-1]
    assert line.startswith("failed hold=h-1 error=TimeoutError streamed=False wait_ms=")
    assert "provider's text" not in line
    assert ledger.calls[-1] == ("release", "h-1", key + ":release")


async def test_a_failure_after_streamed_output_logs_its_wait_and_is_left_for_the_sweep(ledger, caplog, monkeypatch):
    monkeypatch.setattr(hooks.log, "propagate", True)
    data, key = await open_call(ledger)

    async def provider():
        yield "chunk"

    [c async for c in hooks.proton_meter.async_post_call_streaming_iterator_hook(caller(), provider(), data)]
    with caplog.at_level(logging.INFO, logger="atum.gateway"):
        await hooks.proton_meter.async_post_call_failure_hook(data, RuntimeError(), caller())
    line = _gateway_lines(caplog, "failed ")[-1]
    assert line.startswith("failed hold=h-1 error=RuntimeError streamed=True wait_ms=")
    assert int(_fields(line)["wait_ms"]) >= 0
    assert ledger.calls[-1][0] == "hold"  # neither released nor settled here


async def test_an_abandoned_stream_logs_its_wait_when_it_is_finally_settled(ledger, caplog, monkeypatch):
    async def unknown(generation):
        return None

    monkeypatch.setattr(hooks, "generation_bill", unknown)
    monkeypatch.setattr(hooks.log, "propagate", True)
    _, key = await open_call(ledger)
    meta = {"atum_hold_key": key, "client_disconnected": True}
    response = {**streamed_response("stop", {"cost": 0.00001}), "id": "gen-abcdefgh12345678"}
    with caplog.at_level(logging.INFO, logger="atum.gateway"):
        await hooks.proton_meter.async_log_success_event({"litellm_params": {"metadata": meta}}, response, None, None)
        await drain()
    line = _gateway_lines(caplog, "settle ")[-1]
    assert "source=abandoned_unreconciled" in line and int(_fields(line)["wait_ms"]) >= 0
    assert ledger.calls[-1][2] == held_amount(ledger)


async def test_the_time_set_in_auth_reaches_a_hook_run_in_a_later_task(ledger):
    """LiteLLM may run the hook in a task it creates after authentication: contexts copy."""
    from atum_gateway.context import request_received

    token = request_received.set(12.5)
    try:
        data = await asyncio.get_running_loop().create_task(
            pre_call({"model": "binh-minh", "messages": [{"role": "user", "content": "hi"}]}))
    finally:
        request_received.reset(token)
    assert hooks._open[data["metadata"]["atum_hold_key"]].received == 12.5


# Reasoning effort (MP-1): the client's `reasoning_effort` is read, dropped, checked against
# the alias's `efforts` and re-sent only as the provider's own field, written here.
THINKING = ("low", "medium", "high")


def _with_efforts(alias="nhat-thuc", efforts=THINKING):
    hooks.settings().models[alias] = ModelPrice(Decimal("2.00"), Decimal("10.00"), 4096, efforts)
    return alias


def _client(body):
    """A request as the proxy hands it on: the body's fields, and the body itself."""
    return {**body, "proxy_server_request": {"body": dict(body)}}


@pytest.mark.parametrize("effort", THINKING)
async def test_an_effort_the_alias_lists_is_sent_in_the_providers_own_field(ledger, effort):
    alias = _with_efforts()
    data = await pre_call(_client({"model": alias, "messages": [{"role": "user", "content": "hi"}],
                                   "reasoning_effort": effort}))
    assert data[hooks.PROVIDER_EFFORT] == {"effort": effort}
    assert hooks.CLIENT_EFFORT not in data
    assert [call[0] for call in ledger.calls] == ["hold"]


@pytest.mark.parametrize("effort", ["xhigh", "max", "minimal", "none", "HIGH", "", 3, True, None, ["high"],
                                    {"effort": "high"}])
async def test_an_effort_the_alias_does_not_list_is_refused_before_billing(ledger, effort):
    alias = _with_efforts()
    with pytest.raises(HTTPException) as refused:
        await pre_call(_client({"model": alias, "messages": [{"role": "user", "content": "hi"}],
                               "reasoning_effort": effort}))
    assert refused.value.status_code == 400
    assert refused.value.detail["code"] == "atum_invalid_effort"
    assert ledger.calls == [] and hooks._open == {}


async def test_an_alias_without_efforts_refuses_every_explicit_effort(ledger):
    with pytest.raises(HTTPException) as refused:
        await pre_call(_client({"model": "binh-minh", "messages": [], "reasoning_effort": "high"}))
    assert refused.value.status_code == 400 and refused.value.detail["allowed"] == []
    assert ledger.calls == []


async def test_a_clients_raw_provider_field_is_never_forwarded(ledger):
    """Only the server writes `reasoning`, and only `{effort}`: a client's own copy (which
    could carry a token budget or switch reasoning off for billing) is dropped, with or
    without a valid effort, and even when the proxy didn't pass the body along."""
    alias = _with_efforts()
    raw = {"effort": "high", "max_tokens": 10**6, "exclude": True}
    data = await pre_call(_client({"model": alias, "messages": [], "reasoning": dict(raw)}))
    assert data[hooks.PROVIDER_EFFORT] == {"effort": "high"}
    data = await pre_call(_client({"model": alias, "messages": [], "reasoning": dict(raw), "reasoning_effort": "low"}))
    assert data[hooks.PROVIDER_EFFORT] == {"effort": "low"}
    data = await pre_call({"model": alias, "messages": [], "reasoning": dict(raw), "reasoning_effort": "medium"})
    assert data[hooks.PROVIDER_EFFORT] == {"effort": "medium"} and hooks.CLIENT_EFFORT not in data


async def test_an_effort_with_equal_ceilings_holds_the_same(ledger):
    """Equal default/effort caps reserve the same output budget, including reasoning."""
    alias = _with_efforts()
    messages = [{"role": "user", "content": "the same question"}]
    await pre_call(_client({"model": alias, "messages": messages}))
    await pre_call(_client({"model": alias, "messages": messages, "reasoning_effort": "high"}))
    holds = [call[2] for call in ledger.calls if call[0] == "hold"]
    assert len(holds) == 2 and holds[0] == holds[1]


async def test_the_protected_google_alias_never_carries_an_effort(ledger):
    """The pinned route lists no efforts: refusal happens before the ledger/provider."""
    hooks.settings().models[google_route.ALIAS] = ModelPrice(Decimal("0.30"), Decimal("2.50"), 16384)
    with pytest.raises(HTTPException) as refused:
        await pre_call(_client({"model": google_route.ALIAS, "messages": [{"role": "user", "content": "hi"}],
                               "reasoning_effort": "high", "reasoning": {"effort": "high"}}))
    assert refused.value.status_code == 400 and ledger.calls == []
    assert google_route.unexpected({"model": google_route.MODEL, "reasoning": {"effort": "high"}})


async def test_a_cloud_grant_may_ask_its_default_alias_for_an_effort_it_lists(ledger):
    _with_efforts("default")
    token = current_request.set(SimpleNamespace(headers={"authorization": "Bearer " + "c" * 43,
        "x-atum-controller": "15800000-0000-4000-8000-000000000001", "x-atum-model-grant": "g" * 43}))
    try:
        data = await pre_call(_client({"model": "default", "messages": [{"role": "user", "content": "hi"}],
                                       "reasoning_effort": "medium"}))
    finally:
        current_request.reset(token)
    assert data[hooks.PROVIDER_EFFORT] == {"effort": "medium"}
    assert [call[0] for call in ledger.calls] == ["cloud_reserve"]

from atum_gateway.cloud import MANAGED_ALIASES
SHELF_ALIASES = sorted(MANAGED_ALIASES - {"default"})

@pytest.mark.parametrize("alias", SHELF_ALIASES)
def test_shelf_reported_cost_pinned_fallback_and_markup(ledger, alias):
    from pathlib import Path
    from atum_gateway.settings import load_models
    from atum_gateway.pricing import hold_micro_protons, usd_to_micro_protons
    hooks.settings().models.update(load_models(Path(__file__).parents[1] / "atum-models.yaml"))
    price = hooks.settings().models[alias]
    assert hooks.charge_for(HELD, alias, {"cost": 0.001}) == 40_500_000
    expected = usd_to_micro_protons(price.usd(100, 20), Rates())
    for missing in [None, float("nan"), float("inf"), True, -1]:
        assert hooks.charge_for(HELD, alias, {"cost": missing, "prompt_tokens": 100, "completion_tokens": 20}) == expected
    assert hooks.charge_for(HELD, alias, {}) == HELD
    held = hold_micro_protons(price, 100, 16384, Rates())
    assert held == usd_to_micro_protons(price.reservation_usd(100, 16384) * Decimal("1.20"), Rates())

@pytest.mark.parametrize("alias", SHELF_ALIASES)
async def test_shelf_cloud_disconnect_retains_only_existing_allocation(ledger, alias):
    from pathlib import Path
    from atum_gateway.settings import load_models
    hooks.settings().models.update(load_models(Path(__file__).parents[1] / "atum-models.yaml"))
    token = current_request.set(SimpleNamespace(headers={"authorization": "Bearer "+"c"*43,
        "x-atum-controller": "15800000-0000-4000-8000-000000000001", "x-atum-model-grant": "g"*43}))
    try:
        data = await pre_call({"model": alias, "messages": [{"role":"user","content":"hi"}]})
        key = data["metadata"]["atum_hold_key"]
        entry = hooks._open[key]
        await hooks._reconcile(entry, key, "disconnect")
        assert ledger.calls[-1] == ("cloud_charge", entry.cloud_reservation, key, entry.amount)
        assert not any(c[0] in ("hold", "settle") for c in ledger.calls)
    finally:
        current_request.reset(token)


async def test_sweep_forever_survives_unexpected_exception_and_propagates_cancellation(monkeypatch, caplog):
    """An unexpected exception inside sweep_once() must log and continue; CancelledError must stop the loop."""
    monkeypatch.setattr(hooks.log, "propagate", True)
    calls = 0

    async def flaky_sweep_once():
        nonlocal calls
        calls += 1
        if calls == 1:
            raise RuntimeError("transient_sweeper_boom")
        if calls == 2:
            return 0
        raise asyncio.CancelledError()

    monkeypatch.setattr(hooks, "sweep_once", flaky_sweep_once)
    monkeypatch.setattr(hooks.asyncio, "sleep", _no_sleep)
    with caplog.at_level(logging.ERROR, logger="atum.gateway"):
        with pytest.raises(asyncio.CancelledError):
            await hooks._sweep_forever()
    assert calls == 3
    assert "stale usage sweeper iteration failed: RuntimeError" in caplog.text
    assert "transient_sweeper_boom" not in caplog.text
