"""Tests for the Company Work gateway admission class (Plan Rev 4 §7.3, 0646)."""

from __future__ import annotations

import hashlib
import importlib
import sys
import types
from contextlib import asynccontextmanager
from decimal import Decimal
from types import SimpleNamespace

import pytest
from fastapi import HTTPException
from starlette.datastructures import Headers

from atum_gateway.company_work import (
    COMPANY_WORK_CLASS_HEADER,
    CompanyWorkHeaders,
    CompanyWorkReservation,
    charge_company_work_call,
    company_work_headers,
    reserve_company_work_call,
)

GRANT = "w" * 43
SUPERSEDED_GRANT = "s" * 43
RESERVATION = "cf111111-1111-4111-8111-111111111111"
COMPANY = "c1111111-1111-4111-8111-111111111111"
CONTROLLER = "15800000-0000-4000-8000-000000000001"


def make_request(headers: dict[str, str], *, method: str = "POST", path: str = "/v1/chat/completions", query: str = ""):
    return SimpleNamespace(
        headers=Headers(headers),
        method=method,
        url=SimpleNamespace(path=path, query=query),
        state=SimpleNamespace(),
    )


class FakeCursor:
    def __init__(self, row):
        self.row = row

    async def fetchone(self):
        return self.row


class FakeConn:
    def __init__(self, rows):
        self.rows = list(rows)
        self.calls: list[tuple[str, tuple]] = []

    async def execute(self, sql, args):
        self.calls.append((sql, args))
        return FakeCursor((self.rows.pop(0),))


def _ensure_litellm_stub():
    """Allow importing auth/cloud/hooks in environments without the LiteLLM container image."""
    if "litellm" in sys.modules:
        return
    litellm_mod = types.ModuleType("litellm")
    proxy_mod = types.ModuleType("litellm.proxy")
    types_mod = types.ModuleType("litellm.proxy._types")
    integrations_mod = types.ModuleType("litellm.integrations")
    logger_mod = types.ModuleType("litellm.integrations.custom_logger")
    server_mod = types.ModuleType("litellm.proxy.proxy_server")

    class ProxyException(Exception):
        def __init__(self, message="", type="error", param=None, code=400, openai_code=None):
            super().__init__(message)
            self.message = message
            self.type = type
            self.param = param
            self.code = code
            self.openai_code = openai_code

        def to_dict(self):
            return {"error": {"message": self.message, "type": self.type, "code": self.openai_code}}

    class UserAPIKeyAuth:
        def __init__(self, **kwargs):
            self.__dict__.update(kwargs)

    class CustomLogger:
        async def async_pre_call_deployment_hook(self, kwargs, call_type):
            return None

    class FakeApp:
        def __init__(self):
            self.state = SimpleNamespace()
            self.routes = []

        def add_api_route(self, *args, **kwargs):
            return None

        def get(self, *args, **kwargs):
            return lambda fn: fn

        def post(self, *args, **kwargs):
            return lambda fn: fn

    litellm_mod.api_base = None
    litellm_mod.token_counter = lambda **kwargs: 16
    types_mod.ProxyException = ProxyException
    types_mod.UserAPIKeyAuth = UserAPIKeyAuth
    logger_mod.CustomLogger = CustomLogger
    server_mod.app = FakeApp()

    sys.modules["litellm"] = litellm_mod
    sys.modules["litellm.proxy"] = proxy_mod
    sys.modules["litellm.proxy._types"] = types_mod
    sys.modules["litellm.integrations"] = integrations_mod
    sys.modules["litellm.integrations.custom_logger"] = logger_mod
    sys.modules["litellm.proxy.proxy_server"] = server_mod


def test_company_work_headers_parsing_and_strict_mixing_refusals():
    # Absent marker -> None (human/cloud/mac-job paths untouched)
    assert company_work_headers(make_request({"authorization": "Bearer human-token"})) is None

    # Valid class marker + 43-char grant
    valid = company_work_headers(
        make_request({COMPANY_WORK_CLASS_HEADER: "1", "authorization": f"Bearer {GRANT}"}),
        api_key=GRANT,
    )
    assert isinstance(valid, CompanyWorkHeaders)
    assert valid.grant == GRANT
    # Raw grant must never appear in repr()
    assert GRANT not in repr(valid)

    # Bad marker, bad/missing token, or any mixed/forbidden header -> 401 before any hold
    base = {COMPANY_WORK_CLASS_HEADER: "1", "authorization": f"Bearer {GRANT}"}
    for patch in [
        {COMPANY_WORK_CLASS_HEADER: "2"},
        {"authorization": None},
        {"authorization": "Bearer short"},
        {"authorization": f"Basic {GRANT}"},
        {"authorization": f"Bearer {GRANT}x"},
        {"cookie": "sb-access-token=forged"},
        {"origin": "https://evil.example"},
        {"x-atum-principal": COMPANY},
        {"x-atum-controller": CONTROLLER},
        {"x-atum-mac-job-signature": "abc"},
        {"x-atum-model-grant": GRANT},
        {"x-atum-agent": COMPANY},
        {"x-atum-store-binding": "1"},
    ]:
        headers = dict(base)
        for k, v in patch.items():
            if v is None:
                headers.pop(k, None)
            else:
                headers[k] = v
        with pytest.raises(HTTPException) as exc:
            company_work_headers(make_request(headers))
        assert exc.value.status_code == 401, patch

    # Mismatched api_key -> 401
    with pytest.raises(HTTPException) as exc:
        company_work_headers(make_request(base), api_key="x" * 43)
    assert exc.value.status_code == 401


@pytest.mark.asyncio
async def test_reserve_company_work_call_hashes_grant_and_handles_grant_superseded(monkeypatch, caplog):
    monkeypatch.setenv("ATUM_COMPANY_WORK_ENABLED", "true")
    headers = CompanyWorkHeaders(grant=GRANT)

    # Successful reserve passes SHA-256 digest only (never plaintext grant)
    conn = FakeConn(
        [
            {
                "state": "reserved",
                "reservationId": RESERVATION,
                "requestKey": "gw:req-1",
                "payer": COMPANY,
                "ceilingMicroProtons": 250_000,
                "remainingMicroProtons": 750_000,
            }
        ]
    )
    reserved = await reserve_company_work_call(conn, headers, "sonnet", 250_000, "gw:req-1")
    assert reserved == CompanyWorkReservation(
        reservation=RESERVATION,
        request_key="gw:req-1",
        payer=COMPANY,
        ceiling=250_000,
        remaining=750_000,
    )
    assert len(conn.calls) == 1
    sql, args = conn.calls[0]
    assert "atum.company_work_model_reserve(" in sql
    assert args == (hashlib.sha256(GRANT.encode("ascii")).hexdigest(), "gw:req-1", "sonnet", 250_000)
    assert GRANT not in str(conn.calls) and GRANT not in caplog.text

    # Superseded grant -> 401 grant_superseded
    superseded_conn = FakeConn([{"state": "denied", "reason": "grant_superseded"}])
    with pytest.raises(HTTPException) as exc:
        await reserve_company_work_call(
            superseded_conn, CompanyWorkHeaders(grant=SUPERSEDED_GRANT), "sonnet", 1000, "gw:req-2"
        )
    assert (exc.value.status_code, exc.value.detail) == (401, "grant_superseded")


@pytest.mark.asyncio
@pytest.mark.parametrize(
    ("reason", "expected_status", "expected_detail"),
    [
        ("grant_superseded", 401, "grant_superseded"),
        ("grant_unknown", 401, "atum_company_work_unauthorized"),
        ("reservation_closed", 403, "reservation_closed"),
        ("host_suspended", 403, "host_suspended"),
        ("host_unavailable", 503, "host_unavailable"),
        ("funding_unavailable", 402, "funding_unavailable"),
        ("payer_stopped", 402, "payer_stopped"),
        ("budget_exhausted", 402, "funding_unavailable"),
        ("request_conflict", 409, "idempotency_conflict"),
    ],
)
async def test_reserve_company_work_call_refusal_mapping(monkeypatch, reason, expected_status, expected_detail):
    monkeypatch.setenv("ATUM_COMPANY_WORK_ENABLED", "true")
    conn = FakeConn([{"state": "denied", "reason": reason}])
    with pytest.raises(HTTPException) as exc:
        await reserve_company_work_call(conn, CompanyWorkHeaders(grant=GRANT), "sonnet", 1000, "gw:req")
    assert (exc.value.status_code, exc.value.detail) == (expected_status, expected_detail)


@pytest.mark.asyncio
async def test_run_closure_commits_before_reserve_denial_but_invalid_results_roll_back(monkeypatch):
    _ensure_litellm_stub()
    from atum_gateway.ledger import Ledger

    monkeypatch.setenv("ATUM_COMPANY_WORK_ENABLED", "true")
    outcomes = []
    conn = FakeConn([{"state": "denied", "reason": "payer_stopped"}, {"state": "reserved"}])

    @asynccontextmanager
    async def connection():
        yield conn

    @asynccontextmanager
    async def transaction():
        try:
            yield
        except Exception:
            outcomes.append("rollback")
            raise
        else:
            outcomes.append("commit")

    conn.transaction = transaction
    client = SimpleNamespace(_pool=SimpleNamespace(connection=connection))
    for status, detail in [(402, "payer_stopped"), (503, "unavailable")]:
        with pytest.raises(HTTPException) as exc:
            await Ledger.company_work_reserve_model(client, CompanyWorkHeaders(GRANT), "sonnet", 1000, "gw:req")
        assert (exc.value.status_code, exc.value.detail) == (status, detail)
    assert outcomes == ["commit", "rollback"]


@pytest.mark.asyncio
async def test_rollout_flag_off_refuses_new_reserves_but_allows_open_run_charge(monkeypatch):
    # Default OFF (unset or "false")
    monkeypatch.delenv("ATUM_COMPANY_WORK_ENABLED", raising=False)
    conn = FakeConn([])
    with pytest.raises(HTTPException) as exc:
        await reserve_company_work_call(conn, CompanyWorkHeaders(grant=GRANT), "sonnet", 1000, "gw:req-off")
    assert (exc.value.status_code, exc.value.detail) == (403, "capability_off")
    # Zero DB queries executed when flag is off
    assert conn.calls == []

    # Charging/settling an already-open run STILL succeeds with flag OFF!
    charge_conn = FakeConn(
        [
            {
                "state": "charged",
                "reservationId": RESERVATION,
                "requestKey": "gw:req-open",
                "chargedMicroProtons": 42_000,
                "remainingMicroProtons": 958_000,
            }
        ]
    )
    await charge_company_work_call(charge_conn, RESERVATION, "gw:req-open", 42_000)
    assert len(charge_conn.calls) == 1
    assert "atum.company_work_model_charge(" in charge_conn.calls[0][0]
    assert charge_conn.calls[0][1] == (RESERVATION, "gw:req-open", 42_000)

    # Late charge after reservation_closed is handled cleanly without raising
    closed_conn = FakeConn([{"state": "denied", "reason": "reservation_closed"}])
    await charge_company_work_call(closed_conn, RESERVATION, "gw:req-late", 10_000)
    assert len(closed_conn.calls) == 1


@pytest.mark.asyncio
async def test_auth_and_hooks_company_work_class_never_falls_through_to_human_hold(monkeypatch):
    _ensure_litellm_stub()
    auth = importlib.import_module("atum_gateway.auth")
    hooks = importlib.import_module("atum_gateway.hooks")
    pricing = importlib.import_module("atum_gateway.pricing")
    settings_mod = importlib.import_module("atum_gateway.settings")
    context = importlib.import_module("atum_gateway.context")

    # 1. auth.user_api_key_auth admits Company Work class BEFORE human resolve_principal
    async def fail_resolve(*args, **kwargs):
        raise AssertionError("human resolve_principal must never be called for Company Work")

    monkeypatch.setattr(auth, "resolve_principal", fail_resolve)

    req = make_request({COMPANY_WORK_CLASS_HEADER: "1", "authorization": f"Bearer {GRANT}"})

    # Flag off -> 403 capability_off
    monkeypatch.setenv("ATUM_COMPANY_WORK_ENABLED", "false")
    with pytest.raises(HTTPException) as exc:
        await auth.user_api_key_auth(req, GRANT)
    assert (exc.value.status_code, exc.value.detail) == (403, "capability_off")

    # Wrong path / query / method -> 401
    monkeypatch.setenv("ATUM_COMPANY_WORK_ENABLED", "true")
    for bad_req in [
        make_request({COMPANY_WORK_CLASS_HEADER: "1", "authorization": f"Bearer {GRANT}"}, method="GET"),
        make_request({COMPANY_WORK_CLASS_HEADER: "1", "authorization": f"Bearer {GRANT}"}, path="/models"),
        make_request({COMPANY_WORK_CLASS_HEADER: "1", "authorization": f"Bearer {GRANT}"}, query="foo=1"),
    ]:
        with pytest.raises(HTTPException) as exc:
            await auth.user_api_key_auth(bad_req, GRANT)
        assert exc.value.status_code == 401

    auth_result = await auth.user_api_key_auth(req, GRANT)
    assert auth_result.user_id.startswith("company-work:")
    assert auth_result.metadata == {"atum_company_work": True}

    # 2. hooks.ProtonMeter pre-call reserves via company_work_reserve_model (NEVER human hold)
    #    and _close charges via company_work_charge_model even after flag is turned OFF!
    class FakeLedger:
        def __init__(self):
            self.reserved = []
            self.charged = []

        async def hold(self, *args, **kwargs):
            raise AssertionError("human hold must never be called for Company Work")

        async def company_work_reserve_model(self, cw_headers, alias, ceiling, request_key):
            self.reserved.append((cw_headers, alias, ceiling, request_key))
            return CompanyWorkReservation(
                reservation=RESERVATION,
                request_key=request_key,
                payer=COMPANY,
                ceiling=ceiling,
                remaining=1_000_000,
            )

        async def company_work_charge_model(self, reservation, request_key, amount):
            self.charged.append((reservation, request_key, amount))

        async def store_cloud_binding(self, _cloud):
            raise AssertionError("Company Work must never query store_cloud_binding")

    fake_ledger = FakeLedger()

    async def get_ledger():
        return fake_ledger

    model_price = pricing.ModelPrice(
        input_usd_per_mtok=Decimal("3"),
        output_usd_per_mtok=Decimal("15"),
        max_output_tokens=4096,
        efforts=("medium",),
        effort_caps={"medium": 4096},
        context_tokens=200_000,
        default_effort="medium",
    )
    fake_settings = settings_mod.Settings(
        ledger_dsn="unused",
        platform_me_url="https://platform.test/me",
        rates=pricing.Rates(27000, 15000),
        models={"sonnet": model_price},
        protected_instructions=None,
        operator_token=None,
        store_origin="https://store.atum.test",
        store_key="test-store-key",
    )
    monkeypatch.setattr(hooks, "settings", lambda: fake_settings)
    monkeypatch.setattr(hooks, "ledger", get_ledger)
    monkeypatch.setattr(hooks, "_ensure_sweeper", lambda: None)

    async def not_gone():
        return False

    monkeypatch.setattr(hooks, "_client_gone", not_gone)

    token = context.current_request.set(req)
    try:
        meter = hooks.ProtonMeter()
        data = {"model": "sonnet", "messages": [{"role": "user", "content": "Hello"}]}
        out = await meter.async_pre_call_hook(auth_result, None, data, "acompletion")
        hold_key = out["metadata"]["atum_hold_key"]
        assert len(fake_ledger.reserved) == 1
        assert hold_key in hooks._open
        entry = hooks._open.pop(hold_key)
        assert entry.company_work_reservation == RESERVATION

        # Flip rollout flag OFF mid-run: settlement of already-open run STILL succeeds!
        monkeypatch.setenv("ATUM_COMPANY_WORK_ENABLED", "false")
        closed = await hooks._close(entry, hold_key, 12345)
        assert closed is True
        assert fake_ledger.charged == [(RESERVATION, hold_key, 12345)]

        # A disconnect before dispatch costs zero. A failed release must survive
        # until the next sweep, even across a rollout rollback.
        async def disconnected():
            return True

        async def no_stale_holds(_minutes):
            return None

        async def unavailable(*args):
            raise ConnectionError

        monkeypatch.setenv("ATUM_COMPANY_WORK_ENABLED", "true")
        monkeypatch.setattr(hooks, "_client_gone", disconnected)
        monkeypatch.setattr(hooks, "SETTLE_ATTEMPTS", 1)
        monkeypatch.setattr(fake_ledger, "settle_stale_usage_hold", no_stale_holds, raising=False)
        with monkeypatch.context() as patch:
            patch.setattr(fake_ledger, "company_work_charge_model", unavailable)
            with pytest.raises(HTTPException) as exc:
                await meter.async_pre_call_hook(auth_result, None, data, "acompletion")
            assert exc.value.status_code == 499
        disconnected_key = fake_ledger.reserved[-1][3]
        assert hooks._open[disconnected_key].pending_release
        monkeypatch.setenv("ATUM_COMPANY_WORK_ENABLED", "false")
        await hooks.sweep_once()
        assert disconnected_key not in hooks._open
        assert fake_ledger.charged[-1] == (RESERVATION, disconnected_key, 0)

        monkeypatch.setenv("ATUM_COMPANY_WORK_ENABLED", "true")
        monkeypatch.setattr(hooks, "_client_gone", not_gone)
        retry = await meter.async_pre_call_hook(auth_result, None, data, "acompletion")
        failed_key = retry["metadata"]["atum_hold_key"]
        with monkeypatch.context() as patch:
            patch.setattr(fake_ledger, "company_work_charge_model", unavailable)
            await meter.async_post_call_failure_hook(retry, ConnectionError(), auth_result)
        assert hooks._open[failed_key].pending_release
        await hooks.sweep_once()
        assert failed_key not in hooks._open
        assert fake_ledger.charged[-1] == (RESERVATION, failed_key, 0)
    finally:
        context.current_request.reset(token)
