"""Frozen atum.company-turn/2 vectors through the Gateway's actual auth, callbacks and RPC client."""
import asyncio
import hashlib
import json
from contextlib import asynccontextmanager
from decimal import Decimal
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import AsyncMock, Mock

import httpx
import pytest
from fastapi import HTTPException
from starlette.datastructures import Headers

from atum_gateway import auth, company_turn, hooks
from atum_gateway.cloud import cloud_headers
from atum_gateway.context import current_request
from atum_gateway.hooks import generation_bill
from atum_gateway.ledger import Ledger
from atum_gateway.pricing import Rates
from atum_gateway.settings import Settings, load_models

ROOT = Path(__file__).resolve().parents[1]
PACK = ROOT.parents[1] / "spec/company-turn/v2"
FIXTURES = PACK / "fixtures/gateway"
TURN = "0a000000-0000-4000-8000-000000000001"
PAYER = "0a000000-0000-4000-8000-000000000002"
ALIAS = "nguyet-thuc"
FLAG = "ATUM_COMPANY_TURN_ENABLED"
TOKEN = "U0FixtureCapabilityNotASecret0000000000000A"
DIGEST = hashlib.sha256(TOKEN.encode()).hexdigest()
HEADERS = {"authorization": "Bearer atum-company-turn-unbillable", "x-atum-company-turn": TOKEN}


def request(headers, method="POST", path="/v1/chat/completions", query=""):
    return SimpleNamespace(headers=Headers(headers), method=method,
                           url=SimpleNamespace(path=path, query=query), state=SimpleNamespace())


class Database:
    """Stub only the SQL boundary. One turn with just enough room for its first call."""
    def __init__(self):
        self.calls = {}
        self.transactions = []
        self.queries = []
        self.active = DIGEST
        self.limit = None
        self.fail_charge = False
        self.lost_ack = False
        self.closed = False
        self.closed_reason = "turn_closed"
        # 0655's dispatch mark is an audit fact on its own transaction. It is tracked apart from the
        # money queries so the reserve/charge assertions below keep counting only those.
        self.dispatches = []
        self.dispatch_transactions = []
        self.dispatch_reason = None
        self._dispatching = False

    @asynccontextmanager
    async def connection(self):
        yield self

    @asynccontextmanager
    async def transaction(self):
        try:
            yield
        except Exception:
            (self.dispatch_transactions if self._dispatching else self.transactions).append("rollback")
            raise
        else:
            (self.dispatch_transactions if self._dispatching else self.transactions).append("commit")
        finally:
            self._dispatching = False

    async def execute(self, sql, args):
        if sql == "select atum.company_turn_model_dispatched(%s::uuid, %s)":
            self._dispatching = True
            reservation, key = args
            assert reservation == TURN and key in self.calls
            self.dispatches.append(key)
            if self.dispatch_reason is not None:
                result = {"state": "denied", "reason": self.dispatch_reason}
            else:
                result = {"state": "dispatched", "reservationId": TURN, "requestKey": key}
            return SimpleNamespace(fetchone=AsyncMock(return_value=(result,)))
        self.queries.append((sql, args))
        if sql == "select atum.company_turn_model_reserve(%s, %s, %s, %s)":
            digest, key, alias, ceiling = args
            assert alias == ALIAS and key.startswith("gw:") and type(ceiling) is int
            if digest != self.active:
                result = {"state": "denied", "reason": "turn_closed"}
            elif key not in self.calls and self.limit is not None and ceiling > self.remaining:
                result = {"state": "denied", "reason": "budget_exhausted"}
            else:
                self.limit = self.limit or ceiling
                self.calls.setdefault(key, None)
                if self.lost_ack:
                    self.lost_ack = False
                    raise ConnectionError("reserve receipt lost")
                result = {"state": "reserved", "reservationId": TURN, "payer": PAYER,
                          "requestKey": key, "ceilingMicroProtons": ceiling, "remainingMicroProtons": self.remaining}
        else:
            assert sql == "select atum.company_turn_model_charge(%s::uuid, %s, %s)"
            reservation, key, amount = args
            assert reservation == TURN and self.calls[key] in (None, amount) and 0 <= amount <= self.limit
            if self.fail_charge:
                raise ConnectionError
            if self.closed:
                result = {"state": "denied", "reason": self.closed_reason}
            else:
                self.calls[key] = amount
                result = {"state": "charged", "reservationId": TURN, "requestKey": key,
                          "chargedMicroProtons": amount, "remainingMicroProtons": self.remaining}
        return SimpleNamespace(fetchone=AsyncMock(return_value=(result,)))

    @property
    def remaining(self):
        return self.limit - sum(self.limit if value is None else value for value in self.calls.values())


_DATABASE: list = []


def company_turn_database():
    return _DATABASE[-1]


@pytest.fixture
def db(monkeypatch):
    database = Database()
    _DATABASE.append(database)
    client = Ledger.__new__(Ledger)
    client._pool = database
    client.settle_stale_usage_hold = AsyncMock(return_value=None)
    monkeypatch.setattr(hooks, "ledger", AsyncMock(return_value=client))
    monkeypatch.setattr(hooks, "_ensure_sweeper", lambda: None)
    monkeypatch.setattr(hooks, "_open", {})
    monkeypatch.setattr(hooks, "_reconciling", set())
    monkeypatch.setattr(hooks, "SETTLE_ATTEMPTS", 1)
    monkeypatch.setattr(hooks, "RECONCILE_DELAYS", (0, 0))
    monkeypatch.setattr(hooks, "generation_bill", AsyncMock(return_value=None))
    monkeypatch.setattr(auth, "resolve_principal", AsyncMock(side_effect=AssertionError("MAS lookup")))
    configured = Settings("unused", "unused", Rates(), load_models(ROOT / "atum-models.yaml"),
                          None, None, "https://store.invalid", "unused")
    monkeypatch.setattr(hooks, "settings", lambda: configured)
    monkeypatch.setenv(FLAG, "true")
    return database


async def admit(headers=HEADERS, **changes):
    identity = await auth.user_api_key_auth(request(headers), company_turn.PLACEHOLDER)
    data = {"model": ALIAS, "messages": [{"role": "user", "content": "hello"}], "max_tokens": 128,
            "metadata": {"headers": headers}, **changes}
    return await hooks.proton_meter.async_pre_call_hook(identity, None, data, "acompletion")


@pytest.mark.parametrize("path", sorted(FIXTURES.glob("request-headers*.json")), ids=str)
async def test_header_vectors(db, path):
    headers = json.loads(path.read_text())
    if ".reject." in path.name:
        with pytest.raises(HTTPException) as error:
            await auth.user_api_key_auth(request(headers), headers["authorization"])
        assert error.value.status_code == 401
        assert not db.queries
    else:
        vector = json.loads((PACK / "fixtures/vector/capability-digest.json").read_text())
        assert cloud_headers(request(headers)).digest == vector["capabilityDigest"]
        data = await admit(headers)
        assert db.queries[0][1][0] == vector["capabilityDigest"]
        assert TOKEN not in repr((db.queries, data))
    auth.resolve_principal.assert_not_called()


@pytest.mark.parametrize("other", ["origin", "x-atum-agent", "x-atum-controller", "x-atum-model-grant",
                                   "x-atum-mac-job-signature", "x-atum-pet-operation", "x-atum-store-binding"])
async def test_mixed_class_denied(db, other):
    with pytest.raises(HTTPException) as error:
        await admit({**HEADERS, other: ""})
    assert error.value.status_code == 401 and not db.queries


async def test_route_and_auxiliary_refusals(db):
    for req in (request(HEADERS, path="/models"), request(HEADERS, query="foo=1"), request(HEADERS, method="GET"),
                request({}), request({"authorization": HEADERS["authorization"]})):
        with pytest.raises(HTTPException) as error:
            await auth.user_api_key_auth(req, company_turn.PLACEHOLDER)
        assert error.value.status_code == 401
    for name in HEADERS:
        req = request(HEADERS)
        req.headers = Headers(raw=[*req.headers.raw, (name.encode(), HEADERS[name].encode())])
        with pytest.raises(HTTPException):
            await auth.user_api_key_auth(req, company_turn.PLACEHOLDER)
    with pytest.raises(HTTPException):
        await auth.user_api_key_auth(request(HEADERS), "another-bearer")
    for alias in ("default", "sonnet", "openai/gpt-6-luna"):
        with pytest.raises(HTTPException):
            await admit(model=alias)
    identity = await auth.user_api_key_auth(request(HEADERS), company_turn.PLACEHOLDER)
    current_request.set(None)
    with pytest.raises(HTTPException):
        await hooks.proton_meter.async_pre_call_hook(identity, None, {"model": ALIAS}, "acompletion")
    auth.resolve_principal.assert_not_called()
    assert not db.queries


async def test_off_by_default_and_after_auth(db, monkeypatch):
    identity = await auth.user_api_key_auth(request(HEADERS), company_turn.PLACEHOLDER)
    monkeypatch.delenv(FLAG)
    with pytest.raises(HTTPException, match="capability_off"):
        await hooks.proton_meter.async_pre_call_hook(identity, None, {"model": ALIAS}, "acompletion")
    for value in (None, "false", "TRUE", "1"):
        if value:
            monkeypatch.setenv(FLAG, value)
        with pytest.raises(HTTPException, match="capability_off"):
            await admit()
    assert not db.queries
    auth.resolve_principal.assert_not_called()


async def upstream(data, response=None):
    """Use the deployment's actual HTTPX hooks with a local, deterministic transport."""
    deployed = await hooks.proton_meter.async_pre_call_deployment_hook(data, "acompletion")
    call = company_turn.current_call.get()
    assert call.dispatched and company_turn_database().dispatches[-1] == call.key

    def handle(request):
        assert call.sent
        if response is None:
            raise httpx.ReadError("lost response")
        return response

    async with httpx.AsyncClient(transport=httpx.MockTransport(handle),
                                 event_hooks=deployed["client"].event_hooks) as client:
        try:
            await client.post("https://provider.invalid/v1/chat/completions")
        except httpx.ReadError:
            pass
    return call


async def fail(data, status=429):
    # A translated error may carry a totally different status or even a
    # fabricated httpx.Response. Neither is evidence of a raw refusal.
    exc = RuntimeError("translated by the SDK")
    exc.status_code = status
    exc.response = httpx.Response(status, json={"error": {"error_type": "invalid_request"}})
    await hooks.proton_meter.async_post_call_failure_hook(data, exc, None)
    await asyncio.gather(*hooks._reconciling)


class Truncated(httpx.AsyncByteStream):
    async def __aiter__(self):
        yield b'{"error":'
        raise httpx.ReadError("incomplete body")


@pytest.mark.parametrize("path", sorted(FIXTURES.glob("failure.*.json")), ids=str)
async def test_outcome_vectors(db, path):
    facts = json.loads(path.read_text())
    data = await admit()
    key = data["metadata"]["atum_hold_key"]
    usage = facts["usage"]
    status = facts["upstreamHttpStatus"]
    if facts["dispatched"]:
        response = None
        if usage.startswith("generation_"):
            response = httpx.Response(200, json={"id": "gen-example123", "error": {"code": 429}})
            if usage != "generation_missing":
                hooks.generation_bill.return_value = (Decimal("0.000001" if usage == "generation_positive" else "0"), {})
        elif status is not None:
            error = {"code": 429 if facts["statusSource"] == "body_error_code" else status}
            kind = facts["errorType"]
            if kind != "absent":
                error["error_type"] = kind
            if not facts["completeErrorResponse"]:
                response = httpx.Response(status, stream=Truncated())
            elif kind == "unreadable":
                response = httpx.Response(status, content=b"{")
            else:
                response = httpx.Response(status, json={"error": error})
        elif usage == "success_callback":
            response = httpx.Response(200, json={"id": "gen-example123"})
        await upstream(data, response)
    if usage == "success_callback":
        await hooks.proton_meter.async_log_success_event(data, {"usage": {"cost": 0.000001}}, None, None)
    else:
        await fail(data, 400 if facts["statusSource"] == "sdk_synthetic" else 429)
    if usage.startswith("generation_"):
        hooks.generation_bill.assert_called_with("gen-example123")
    assert key not in hooks._open
    amount = db.calls[key]
    if amount is None:
        observed = ("ambiguous", "nothing", "unresolved")
        assert len(db.queries) == 1
    elif amount == 0:
        observed = ("definitive_no_charge" if facts["dispatched"] else "proved_non_dispatch", "zero", "released")
    else:
        observed = ("known_charge", "amount", "resolved")
        assert amount == 40500
    expected = (facts["class"], facts["record"], facts["allocation"])
    assert (observed == expected) == (".reject." not in path.name)


async def test_last_unit_lost_response_late_positive_then_deadline(db, monkeypatch):
    data = await admit()
    call = await upstream(data)
    with pytest.raises(HTTPException, match="dispatch_denied"):
        await hooks.proton_meter.async_pre_call_deployment_hook(data, "acompletion")
    await fail(data)
    assert db.calls == {call.key: None} and db.remaining == 0
    with pytest.raises(HTTPException, match="budget_exhausted"):
        await admit()
    assert db.transactions == ["commit", "commit"] and len(db.calls) == 1
    monkeypatch.delenv(FLAG)
    ledger = await hooks.ledger()
    await ledger.company_turn_charge_model(call.reservation, call.key, 123)
    assert db.remaining == db.limit - 123
    db.closed = True
    await ledger.company_turn_charge_model(call.reservation, call.key, 123)
    assert db.transactions[-1] == "commit" and db.calls[call.key] == 123


@pytest.mark.parametrize("when", ["disconnected", "validation", "refusal"])
@pytest.mark.parametrize("transient", [False, True])
async def test_proof_releases_only_this_unit_and_retries(db, monkeypatch, when, transient):
    db.fail_charge = transient
    if when == "disconnected":
        with monkeypatch.context() as patch:
            patch.setattr(hooks, "_client_gone", AsyncMock(return_value=True))
            with pytest.raises(HTTPException) as raised:
                await admit()
            assert raised.value.status_code == 499
    else:
        data = await admit()
        if when == "refusal":
            await upstream(data, httpx.Response(429))
        await fail(data)
    key, = db.calls
    if transient:
        assert hooks._open[key].pending_release and db.calls[key] is None
        db.fail_charge = False
        with monkeypatch.context() as patch:
            patch.delenv(FLAG)
            await hooks.sweep_once()
    assert db.calls == {key: 0} and key not in hooks._open
    assert (await admit())["metadata"]["atum_hold_key"] != key


@pytest.mark.parametrize("reason,terminal", [("turn_closed", True), ("reservation_closed", True),
                                             ("request_conflict", False)])
async def test_a_zero_refused_after_sql_finalized_the_turn_stops_retrying(db, monkeypatch, reason, terminal):
    # Plan 6.3 names the late-charge refusal reservation_closed (Company Work's reason).
    # Either finalization reason ends the retry. Any other refusal keeps the entry for the sweep.
    monkeypatch.setattr(hooks, "_client_gone", AsyncMock(return_value=True))
    db.closed, db.closed_reason = True, reason
    with pytest.raises(HTTPException) as raised:
        await admit()
    assert raised.value.status_code == 499
    key, = db.calls
    assert db.calls[key] is None and (key not in hooks._open) == terminal
    assert db.transactions[-1] == ("commit" if terminal else "rollback")
    await hooks.sweep_once()
    assert db.calls[key] is None and (key not in hooks._open) == terminal


async def test_delayed_turn_does_not_borrow_from_next_member(db):
    next_token = "B" * 43
    db.active = hashlib.sha256(next_token.encode()).hexdigest()
    with pytest.raises(HTTPException, match="turn_closed"):
        await admit()
    assert db.transactions == ["commit"] and db.queries[0][1][0] == DIGEST
    assert db.limit is None and not db.calls and not hooks._open
    await admit({**HEADERS, "x-atum-company-turn": next_token})
    assert len(db.calls) == 1 and db.queries[-1][1][0] == db.active


async def test_no_receipt_never_dispatches_or_falls_back(db, monkeypatch):
    monkeypatch.setattr(db, "execute", AsyncMock(return_value=SimpleNamespace(
        fetchone=AsyncMock(return_value=({"state": "reserved"},)))))
    with pytest.raises(HTTPException) as caught:
        await admit()
    assert caught.value.status_code == 503 and db.transactions == ["rollback"] and not hooks._open


async def test_lost_reserve_ack_replays_same_key_before_dispatch(db):
    db.lost_ack = True
    data = await admit()
    assert len(db.queries) == 2 and db.queries[0] == db.queries[1]
    assert list(db.calls) == [data["metadata"]["atum_hold_key"]]
    assert not company_turn.current_call.get().dispatched


async def test_concurrent_continuations_have_separate_keys_for_one_last_unit(db):
    responses = await asyncio.gather(admit(), admit(), return_exceptions=True)
    assert len(db.calls) == 1 and db.remaining == 0
    assert len({args[1] for _, args in db.queries}) == 2
    assert len([r for r in responses if isinstance(r, dict)]) == 1
    assert [r.detail for r in responses if isinstance(r, HTTPException)] == ["budget_exhausted"]



@pytest.mark.parametrize("response", [
    {"error": {"code": 429}, "id": "gen-example123"},
    {"id": "gen-example123"},
])
async def test_no_early_charge_for_error_body_or_missing_usage(db, response):
    data = await admit()
    call = await upstream(data, httpx.Response(200, json=response))
    usage = {"prompt_tokens": 100, "completion_tokens": 1} if "error" in response else {}
    await hooks.proton_meter.async_log_success_event(data, {"usage": usage}, None, None)
    await asyncio.gather(*hooks._reconciling)
    hooks.generation_bill.assert_called_with("gen-example123")
    assert db.calls == {call.key: None}


STREAM_USAGE = {"prompt_tokens": 8, "completion_tokens": 5, "cost": 0}


async def byok_stream(data, *, error=False):
    # The generation is already known when the final receipt arrives. LiteLLM
    # drops the two BYOK fields when it builds the streamed success callback.
    usage = {**STREAM_USAGE, "is_byok": True, "cost_details": {"upstream_inference_cost": 3.3e-6}}
    lines = ['data: {"id":"gen-example123"}', 'data: ' + json.dumps({"usage": usage})]
    if error:
        lines.append('data: {"error":{"code":429}}')
    lines.append("data: [DONE]")
    response = httpx.Response(200, headers={"content-type": "text/event-stream"},
                              content="\n\n".join(lines) + "\n\n")
    call = await upstream(data, response)
    assert [line async for line in response.aiter_lines() if line] == lines
    assert call.observed_cost_usd == Decimal("0.0000033")
    return call


@pytest.mark.parametrize("stream,expected", [(True, 162_000), (False, 364_500)])
async def test_byok_settles_immediately(db, monkeypatch, stream, expected):
    data = await admit(stream=stream)
    if stream:
        call = await byok_stream(data)
        usage = STREAM_USAGE
    else:
        usage = {**STREAM_USAGE, "is_byok": True, "cost_details": {"upstream_inference_cost": 8.8e-6}}
        call = await upstream(data, httpx.Response(200, json={"id": "gen-example123", "usage": usage}))
    info = Mock()
    monkeypatch.setattr(hooks.log, "info", info)
    await hooks.proton_meter.async_log_success_event(data, {"usage": usage}, None, None)
    assert db.calls == {call.key: expected}
    assert not hooks._reconciling
    hooks.generation_bill.assert_not_called()
    fmt, *args = info.call_args.args
    line = fmt % tuple(args)
    assert f"charged={expected} source=provider_cost" in line and "hold=company_turn" in line
    assert TOKEN not in line and "hello" not in line and "tokens" not in line


async def test_byok_fee_kept_by_litellm_does_not_hide_the_upstream_cost(db):
    # Past OpenRouter's free BYOK allowance the fee is non-zero. LiteLLM keeps that
    # fee as `cost` but drops `is_byok` and the upstream bill: the transport receipt wins.
    data = await admit(stream=True)
    usage = {**STREAM_USAGE, "cost": 1e-6, "is_byok": True, "cost_details": {"upstream_inference_cost": 8.8e-6}}
    lines = ['data: {"id":"gen-example123"}', 'data: ' + json.dumps({"usage": usage}), "data: [DONE]"]
    response = httpx.Response(200, headers={"content-type": "text/event-stream"},
                              content="\n\n".join(lines) + "\n\n")
    call = await upstream(data, response)
    assert [line async for line in response.aiter_lines() if line] == lines
    assert call.observed_cost_usd == Decimal("0.0000098")
    await hooks.proton_meter.async_log_success_event(data, {"usage": {**STREAM_USAGE, "cost": 1e-6}}, None, None)
    assert db.calls == {call.key: 405_000}  # 10 micro-USD, not the 1 micro-USD fee alone.
    assert not hooks._reconciling


def mock_generation_record(monkeypatch, upstream_usd):
    # Exercise the real generation_bill parser with only its HTTP request stubbed.
    monkeypatch.setenv("OPENROUTER_API_KEY", "fixture")
    record = {"is_byok": True, "total_cost": 0, "upstream_inference_cost": upstream_usd}
    get = AsyncMock(return_value=httpx.Response(200, json={"data": record}))
    monkeypatch.setattr(httpx.AsyncClient, "get", get)
    monkeypatch.setattr(hooks, "generation_bill", generation_bill)
    return get


async def test_stream_without_explicit_byok_cannot_use_upstream_cost(db):
    data = await admit(stream=True)
    usage = {**STREAM_USAGE, "cost_details": {"upstream_inference_cost": 3.3e-6}}
    call = await upstream(data, httpx.Response(200, json={"id": "gen-example123", "usage": usage}))
    assert call.observed_cost_usd is None
    await hooks.proton_meter.async_log_success_event(data, {"usage": usage}, None, None)
    await asyncio.gather(*hooks._reconciling)
    hooks.generation_bill.assert_called_with("gen-example123")
    assert db.calls == {call.key: None}


async def test_byok_callback_cost_is_capped_at_reservation(db):
    data = await admit()
    call = await upstream(data, httpx.Response(200, json={"id": "gen-example123"}))
    usage = {"is_byok": True, "cost": 0, "cost_details": {"upstream_inference_cost": 42}}
    await hooks.proton_meter.async_log_success_event(data, {"usage": usage}, None, None)
    assert db.calls == {call.key: db.limit}
    assert not hooks._reconciling


@pytest.mark.parametrize("reason", ["error", "disconnect"])
async def test_byok_incomplete_stream_waits_for_final_generation(db, monkeypatch, reason):
    data = await admit(stream=True)
    call = await byok_stream(data, error=reason == "error")
    if reason == "disconnect":
        data["metadata"]["client_disconnected"] = True
    get = mock_generation_record(monkeypatch, 8.8e-6)  # Final bill differs from the observed one.
    await hooks.proton_meter.async_log_success_event(data, {"usage": STREAM_USAGE}, None, None)
    assert db.calls == {call.key: None}
    await asyncio.gather(*hooks._reconciling)
    assert get.await_args.kwargs["params"] == {"id": "gen-example123"}
    assert db.calls == {call.key: 364_500}


@pytest.mark.parametrize("upstream_usd,expected", [(None, None), (0, None), (3.3e-6, 162_000)])
async def test_byok_reconciliation_requires_positive_generation(db, monkeypatch, upstream_usd, expected):
    data = await admit(stream=True)
    call = await upstream(data, httpx.Response(200, json={"id": "gen-example123"}))
    get = mock_generation_record(monkeypatch, upstream_usd)
    await fail(data)
    assert get.await_count == (len(hooks.RECONCILE_DELAYS) if expected is None else 1)
    assert db.calls == {call.key: expected}


async def test_positive_reconciliation_after_zero_is_capped_and_survives_flag_off(db, monkeypatch):
    data = await admit()
    call = await upstream(data, httpx.Response(200, json={"id": "gen-example123", "error": {"code": 403}}))
    hooks.generation_bill.side_effect = [(Decimal(0), {}), (Decimal("42"), {})]
    monkeypatch.delenv(FLAG)
    await fail(data)
    assert db.calls == {call.key: db.limit}
    assert hooks.generation_bill.call_count == 2


async def test_timeout_after_dispatch_never_resolves_at_zero(db):
    data = await admit()
    call = await upstream(data)
    await hooks.proton_meter.async_post_call_failure_hook(data, httpx.ReadTimeout("timeout"), None)
    assert db.calls == {call.key: None} and call.key not in hooks._open


@pytest.mark.parametrize("reason,status", [
    ("turn_unknown", 401), ("turn_closed", 403), ("authority_lost", 403), ("funding_unavailable", 402),
    ("payer_stopped", 402), ("model_refused", 403), ("request_conflict", 409), ("budget_exhausted", 402),
    ("policy_refused", 403), ("denied", 401), ("reservation_closed", 403),
])
async def test_every_0655_reserve_denial_commits_and_maps(db, monkeypatch, reason, status):
    # 0655 section 4: authority_lost, funding_unavailable, payer_stopped and model_refused close the
    # turn's spending inside the same statement, so every recognized denial must commit, not roll back.
    monkeypatch.setattr(db, "execute", AsyncMock(return_value=SimpleNamespace(
        fetchone=AsyncMock(return_value=({"state": "denied", "reason": reason},)))))
    with pytest.raises(HTTPException) as caught:
        await admit()
    assert caught.value.status_code == status and caught.value.detail != "atum_company_turn_unavailable"
    assert db.transactions == ["commit"] and not hooks._open


@pytest.mark.parametrize("reason", ["turn_closed", "reservation_closed"])
async def test_refused_dispatch_mark_sends_nothing_and_releases(db, reason):
    data = await admit()
    key = data["metadata"]["atum_hold_key"]
    db.dispatch_reason = reason
    with pytest.raises(HTTPException, match="dispatch_denied"):
        await hooks.proton_meter.async_pre_call_deployment_hook(data, "acompletion")
    assert db.dispatches == [key] and db.dispatch_transactions == ["commit"]
    assert not company_turn.current_call.get().dispatched
    assert db.calls == {key: 0} and key not in hooks._open
    await fail(data)
    assert len(db.queries) == 2  # reserve, release; no second write from a late callback


async def test_unrecorded_dispatch_mark_sends_nothing_and_releases(db, monkeypatch):
    data = await admit()
    key = data["metadata"]["atum_hold_key"]
    ledger = await hooks.ledger()
    monkeypatch.setattr(ledger, "company_turn_dispatch_model", AsyncMock(side_effect=ConnectionError("lost")))
    with pytest.raises(HTTPException) as caught:
        await hooks.proton_meter.async_pre_call_deployment_hook(data, "acompletion")
    assert caught.value.status_code == 503 and not company_turn.current_call.get().dispatched
    assert db.calls == {key: 0} and key not in hooks._open
    await fail(data)
    assert len(db.queries) == 2


@pytest.mark.parametrize("cancel", [True, False], ids=["cancel-no-callback", "released-during-mark"])
async def test_interrupted_dispatch_releases_before_any_send(db, monkeypatch, cancel):
    data = await admit()
    key = data["metadata"]["atum_hold_key"]
    started = asyncio.Event()
    resume = asyncio.Event()

    async def blocked_mark(*args):
        started.set()
        await resume.wait()

    monkeypatch.setattr(await hooks.ledger(), "company_turn_dispatch_model", blocked_mark)
    pending = asyncio.create_task(hooks.proton_meter.async_pre_call_deployment_hook(data, "acompletion"))
    await asyncio.wait_for(started.wait(), 2)
    if cancel:
        pending.cancel()
        with pytest.raises(asyncio.CancelledError):
            await pending
    else:
        await fail(data)
        resume.set()
        with pytest.raises(HTTPException, match="dispatch_denied"):
            await pending
    assert not company_turn.current_call.get().dispatched
    assert db.calls == {key: 0} and key not in hooks._open
