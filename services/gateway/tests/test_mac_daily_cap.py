"""Gateway integration for the Matrix Mac daily cap (ordinary bearer calls only).

The real hook is exercised with a recording ledger: the header claim selects the atomic
`mac_model_hold`; a refusal is terminal and never falls back to an unattributed hold; the
cloud grant, pet hatch and staging operator keep their own paths; and the orphan-release
reconciliation replays the attributed function so a lost acknowledgment can always be
released.  The SQL behavior is covered by `supabase/tests/0269_daily_cap_mac.test.sql`.
"""

import json
from decimal import Decimal
from pathlib import Path
from types import SimpleNamespace

import pytest
from fastapi import HTTPException
from litellm.proxy.common_request_processing import proxy_exception_from_http_exception

import atum_gateway.hooks as hooks
from atum_gateway.cloud import CloudGrant
from atum_gateway.context import current_request
from atum_gateway.ledger import LedgerError
from atum_gateway.mac_cap import daily_cap_body
from atum_gateway.pet import HATCH_ALIAS
from atum_gateway.pricing import ModelPrice, Rates
from atum_gateway.settings import Settings

PRINCIPAL = "20000000-0000-4000-8000-000000000001"
AGENT = "26900000-0000-4000-8000-0000000000a1"
HOLD = "26900000-0000-4000-8000-0000000000b1"
CAP = {"dailyProtons": 6, "timeZone": "Asia/Ho_Chi_Minh", "warningPercent": 80,
       "counts": "atum_billed_only"}
SPEND = {"day": "2026-10-21", "usedProtons": 6}
FIXTURE = Path(__file__).parent / "fixtures" / "mac_daily_cap_litellm_403.json"


class Request:
    def __init__(self, headers=None, gone=False):
        self.headers = headers or {}
        self.gone = gone

    async def is_disconnected(self):
        return self.gone


class MacLedger:
    def __init__(self):
        self.calls = []
        self.mac = []  # queued ("hold"|"error", value) results for mac_model_hold

    async def hold(self, principal, amount, purpose, key):
        self.calls.append(("hold", principal, amount, purpose, key))
        return {"hold": HOLD}

    async def mac_model_hold(self, principal, agent, amount, key):
        self.calls.append(("mac_hold", principal, agent, amount, key))
        if self.mac:
            kind, value = self.mac.pop(0)
            if kind == "error":
                raise value
            return value
        return {"hold": HOLD}

    async def settle_usage(self, hold, amount, key):
        self.calls.append(("settle", hold, amount, key))

    async def release(self, hold, key):
        self.calls.append(("release", hold, key))

    async def settle_stale_usage_hold(self, minutes):
        self.calls.append(("sweep", minutes))
        return None

    async def cloud_reserve_model(self, headers, alias, effort, inputs, outputs, amount, key, **kwargs):
        self.calls.append(("cloud_reserve", alias, key))
        return CloudGrant(owner=PRINCIPAL, reservation="15800000-0000-4000-8000-000000000002",
                          aliases=frozenset([alias]), ceiling=amount, alias=alias,
                          model="nguyet-thuc", effort=effort or "medium", policy_digest="a" * 64,
                          context_tokens=2_000_000, max_output_tokens=outputs,
                          max_turn_micro_protons=amount)

    async def cloud_charge_model(self, reservation, key, amount):
        self.calls.append(("cloud_charge", reservation, key, amount))

    async def pet_draft_reserve(self, principal, operation, ceiling):
        self.calls.append(("pet_reserve", principal, operation, ceiling))
        return {"reservation": "20000000-0000-4000-8000-000000000002",
                "expiresAt": "2026-10-03T00:02:00Z"}

    async def pet_draft_settle(self, reservation, amount):
        self.calls.append(("pet_settle", reservation, amount))


async def _no_sleep(_seconds):
    return None


@pytest.fixture
def ledger(monkeypatch):
    fake = MacLedger()
    configured = Settings(
        "unused", "unused", Rates(),
        {"binh-minh": ModelPrice(Decimal("0.30"), Decimal("2.50"), 4096),
         "hatch": ModelPrice(Decimal("2.70"), Decimal("13.50"), 8192),
         "default": ModelPrice(Decimal("0.30"), Decimal("2.50"), 4096,
                               ("low", "medium", "high"), {}, 2_000_000, "medium")},
        "Be Atum.", None)

    async def get_ledger():
        return fake

    monkeypatch.setattr(hooks, "settings", lambda: configured)
    monkeypatch.setattr(hooks, "ledger", get_ledger)
    monkeypatch.setattr(hooks, "_ensure_sweeper", lambda: None)
    monkeypatch.setattr(hooks.asyncio, "sleep", _no_sleep)
    hooks._open.clear()
    hooks._reconciling.clear()
    yield fake
    hooks._open.clear()
    for task in list(hooks._reconciling):
        task.cancel()
    hooks._reconciling.clear()


def caller(metadata=None):
    return SimpleNamespace(metadata=metadata or {"atum_principal": PRINCIPAL}, user_id=PRINCIPAL)


async def pre_call(data, request=None, metadata=None):
    token = current_request.set(request) if request is not None else None
    try:
        return await hooks.proton_meter.async_pre_call_hook(caller(metadata), None, data, "acompletion")
    finally:
        if token is not None:
            current_request.reset(token)


def body():
    return {"model": "binh-minh", "messages": [{"role": "user", "content": "hi"}]}


async def test_an_agent_header_uses_the_atomic_mac_hold(ledger):
    data = await pre_call(body(), Request({"x-atum-agent": AGENT}))
    key = data["metadata"]["atum_hold_key"]
    assert [call[0] for call in ledger.calls] == ["mac_hold"]
    kind, principal, agent, amount, held_key = ledger.calls[0]
    assert (principal, agent, held_key) == (PRINCIPAL, AGENT, key)
    assert amount == hooks._open[key].amount


async def test_no_header_keeps_old_client_compatibility(ledger):
    data = await pre_call(body(), Request())
    assert [call[0] for call in ledger.calls] == ["hold"]
    assert data["metadata"]["atum_hold_key"] == ledger.calls[0][4]


@pytest.mark.parametrize("headers", [
    {"x-atum-agent": AGENT.upper()},
    {"x-atum-agent": [AGENT, AGENT]},
    {"x-atum-agent": "not-a-uuid"},
    {"x-atum-agent": AGENT, "cookie": "sid=x"},
    {"x-atum-agent": AGENT, "origin": "https://atum.test"},
])
async def test_a_malformed_claim_is_refused_before_any_hold(ledger, headers):
    with pytest.raises(HTTPException) as refused:
        await pre_call(body(), Request(headers))
    assert (refused.value.status_code, refused.value.detail) == (403, "atum_agent_denied")
    assert ledger.calls == [] and hooks._open == {}


async def test_a_foreign_claim_is_refused_and_never_downgraded(ledger):
    ledger.mac = [("error", LedgerError("matrix_denied"))]
    with pytest.raises(HTTPException) as refused:
        await pre_call(body(), Request({"x-atum-agent": AGENT}))
    assert (refused.value.status_code, refused.value.detail) == (403, "atum_agent_denied")
    assert [call[0] for call in ledger.calls] == ["mac_hold"]
    assert not any(call[0] == "hold" for call in ledger.calls)
    assert hooks._open == {} and not hooks._reconciling


async def test_a_daily_cap_refusal_is_terminal_with_the_closed_envelope(ledger):
    detail = {"state": "denied", "reason": "daily_cap_exhausted", "cap": CAP, "spend": SPEND}
    ledger.mac = [("error", LedgerError("daily_cap_exhausted", json.dumps(detail)))]
    with pytest.raises(HTTPException) as refused:
        await pre_call(body(), Request({"x-atum-agent": AGENT}))
    assert refused.value.status_code == 403
    assert refused.value.detail == "atum_daily_cap_exhausted"
    assert refused.value.provider_specific_fields == daily_cap_body(json.dumps(detail))
    assert [call[0] for call in ledger.calls] == ["mac_hold"]
    assert not any(call[0] in {"hold", "settle", "release", "cloud_reserve"} for call in ledger.calls)
    assert hooks._open == {} and not hooks._reconciling


async def test_the_hook_refusal_serializes_to_the_exact_wire_fixture(ledger):
    detail = {
        "state": "denied", "reason": "daily_cap_exhausted",
        "cap": {"dailyProtons": 200000, "timeZone": "Asia/Ho_Chi_Minh",
                "warningPercent": 80, "counts": "atum_billed_only"},
        "spend": {"day": "2026-10-21", "usedProtons": 200123},
    }
    ledger.mac = [("error", LedgerError("daily_cap_exhausted", json.dumps(detail)))]
    with pytest.raises(HTTPException) as refused:
        await pre_call(body(), Request({"x-atum-agent": AGENT}))
    assert refused.value.detail == "atum_daily_cap_exhausted"
    assert "200123" not in str(refused.value)
    wire = {"error": proxy_exception_from_http_exception(refused.value, {}).to_dict()}
    assert wire == json.loads(FIXTURE.read_text())


async def test_a_malformed_daily_cap_detail_publishes_only_reason(ledger):
    ledger.mac = [("error", LedgerError("daily_cap_exhausted", "not-json"))]
    with pytest.raises(HTTPException) as refused:
        await pre_call(body(), Request({"x-atum-agent": AGENT}))
    assert refused.value.detail == "atum_daily_cap_exhausted"
    assert refused.value.provider_specific_fields == daily_cap_body("not-json")


async def test_a_cloud_grant_ignores_the_agent_header_and_keeps_its_grant_path(ledger):
    request = Request({"authorization": "Bearer " + "c" * 43,
                       "x-atum-controller": "15800000-0000-4000-8000-000000000001",
                       "x-atum-model-grant": "g" * 43, "x-atum-agent": AGENT})
    await pre_call({"model": "binh-minh", "messages": []}, request)
    assert [call[0] for call in ledger.calls] == ["cloud_reserve"]
    assert not any(call[0] in {"hold", "mac_hold"} for call in ledger.calls)


async def test_the_pet_hatch_ignores_the_agent_header_and_keeps_its_subsidy(ledger):
    request = Request({"x-atum-pet-operation": "20000000-0000-4000-8000-000000000044",
                       "x-atum-agent": AGENT})
    await pre_call({"model": HATCH_ALIAS, "messages": [], "max_tokens": 10}, request)
    assert [call[0] for call in ledger.calls] == ["pet_reserve"]
    assert not any(call[0] in {"hold", "mac_hold"} for call in ledger.calls)


async def test_the_operator_escape_hatch_ignores_the_agent_header(ledger):
    await pre_call(body(), Request({"x-atum-agent": AGENT}),
                   {"atum_principal": PRINCIPAL, "atum_operator": True})
    assert [call[0] for call in ledger.calls] == ["hold"]
    assert not any(call[0] == "mac_hold" for call in ledger.calls)


async def test_a_store_binding_is_still_refused_before_the_mac_hold(ledger):
    request = Request({"x-atum-store-task": "10000000-0000-4000-8000-000000000004",
                       "x-atum-store-assistant": "30000000-0000-4000-8000-000000000002",
                       "x-atum-store-executor": "40000000-0000-4000-8000-000000000003",
                       "x-atum-store-conversation": "!paid:example.org",
                       "x-atum-store-lease": "50000000-0000-4000-8000-000000000005",
                       "x-atum-agent": AGENT})
    with pytest.raises(HTTPException) as refused:
        await pre_call(body(), request)
    assert (refused.value.status_code, refused.value.detail) == (503, "atum_store_delivery_off")
    assert ledger.calls == [] and hooks._open == {}


async def test_a_commit_then_lost_ack_replays_the_attributed_hold_and_releases_it(ledger):
    ledger.mac = [
        ("error", TimeoutError()),
        ("error", TimeoutError()),
        ("hold", {"hold": HOLD}),
    ]
    with pytest.raises(HTTPException) as refused:
        await pre_call(body(), Request({"x-atum-agent": AGENT}))
    assert refused.value.status_code == 503
    for task in list(hooks._reconciling):
        await task
    assert [call[0] for call in ledger.calls] == ["mac_hold", "mac_hold", "mac_hold", "release"]
    assert {call[2] for call in ledger.calls if call[0] == "mac_hold"} == {AGENT}
    assert ledger.calls[-1] == ("release", HOLD, ledger.calls[-1][2])
    assert not any(call[0] == "hold" for call in ledger.calls)


async def test_a_never_committed_hold_refused_by_the_cap_is_not_created(ledger):
    ledger.mac = [
        ("error", TimeoutError()),
        ("error", TimeoutError()),
        ("error", LedgerError("daily_cap_exhausted", json.dumps(
            {"state": "denied", "reason": "daily_cap_exhausted", "cap": CAP, "spend": SPEND}))),
    ]
    with pytest.raises(HTTPException) as refused:
        await pre_call(body(), Request({"x-atum-agent": AGENT}))
    assert refused.value.status_code == 503
    for task in list(hooks._reconciling):
        await task
    assert [call[0] for call in ledger.calls] == ["mac_hold", "mac_hold", "mac_hold"]
    assert not any(call[0] in {"hold", "release"} for call in ledger.calls)
    assert hooks._open == {}


async def test_the_client_gone_release_keeps_the_agent(ledger):
    with pytest.raises(HTTPException) as refused:
        await pre_call(body(), Request({"x-atum-agent": AGENT}, gone=True))
    assert refused.value.status_code == 499
    assert [call[0] for call in ledger.calls] == ["mac_hold", "release"]
    assert not any(call[0] == "hold" for call in ledger.calls)

from atum_gateway.cloud import MANAGED_ALIASES
SHELF_ALIASES = sorted(MANAGED_ALIASES - {"default"})

@pytest.mark.parametrize("alias", ["nguyet-thuc", "nhat-thuc"])
async def test_shelf_uses_same_attributed_hold_and_cap(ledger, alias):
    from atum_gateway.settings import load_models
    hooks.settings().models.update(load_models(Path(__file__).parents[1] / "atum-models.yaml"))
    data = await pre_call({**body(), "model": alias}, Request({"x-atum-agent": AGENT}))
    assert ledger.calls[0][0:3] == ("mac_hold", PRINCIPAL, AGENT)
    assert data["max_tokens"] == hooks.settings().models[alias].max_output_tokens
    ledger.mac.append(("error", LedgerError("daily_cap_exhausted")))
    with pytest.raises(HTTPException) as denied:
        await pre_call({**body(), "model": alias}, Request({"x-atum-agent": AGENT}))
    assert denied.value.status_code == 403
    assert not any(c[0] == "hold" for c in ledger.calls)

@pytest.mark.parametrize("alias", [a for a in SHELF_ALIASES if a not in ("nguyet-thuc", "nhat-thuc")])
async def test_shelf_refuses_unattributed_mac(ledger, alias):
    from atum_gateway.settings import load_models
    hooks.settings().models.update(load_models(Path(__file__).parents[1] / "atum-models.yaml"))
    with pytest.raises(HTTPException) as denied:
        await pre_call({**body(), "model": alias}, Request())
    assert denied.value.detail == "atum_cloud_unauthorized"
    assert not ledger.calls

@pytest.mark.parametrize("alias", ["nguyet-thuc", "nhat-thuc"])
async def test_live_mac_claim_keeps_large_prompt_behavior(ledger, alias, monkeypatch):
    from atum_gateway.settings import load_models
    hooks.settings().models.update(load_models(Path(__file__).parents[1] / "atum-models.yaml"))
    from dataclasses import replace
    # Even if the settings carry a cloud-sized budget, a legacy Mac claim must
    # not be subjected to that input gate.
    hooks.settings().models[alias] = replace(hooks.settings().models[alias],
        context_tokens=140000 if alias == "nguyet-thuc" else 120000)
    monkeypatch.setattr(hooks, "input_tokens", lambda *args, **kwargs: 300000)
    data = await pre_call({**body(), "model": alias}, Request({"x-atum-agent": AGENT}))
    assert data["max_tokens"] == 65536
    assert ledger.calls[0][0] == "mac_hold"


async def test_new_alias_is_closed_before_claimed_input_admission(ledger, monkeypatch):
    from atum_gateway.settings import load_models
    hooks.settings().models.update(load_models(Path(__file__).parents[1] / "atum-models.yaml"))
    monkeypatch.setattr(hooks, "input_tokens", lambda *args, **kwargs: 300000)
    with pytest.raises(HTTPException) as error:
        await pre_call({**body(), "model": "opus"}, Request({"x-atum-agent": AGENT}))
    assert error.value.detail == "atum_cloud_unauthorized" and not ledger.calls


@pytest.mark.parametrize("alias", [a for a in SHELF_ALIASES if a not in ("nguyet-thuc", "nhat-thuc")])
async def test_inactive_shelf_refuses_attributed_mac_before_any_hold(ledger, alias):
    from atum_gateway.settings import load_models
    hooks.settings().models.update(load_models(Path(__file__).parents[1] / "atum-models.yaml"))
    with pytest.raises(HTTPException) as denied:
        await pre_call({**body(), "model": alias}, Request({"x-atum-agent": AGENT}))
    assert denied.value.status_code == 403 and denied.value.detail == "atum_cloud_unauthorized"
    assert not ledger.calls
