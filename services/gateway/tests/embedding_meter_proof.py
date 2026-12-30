#!/usr/bin/env python3
"""Credential-free real PostgreSQL + ASGI/fake-OpenRouter embedding proof.

The script creates its own bounded local PostgreSQL cluster, applies only the
meter's real schema dependencies and migrations, and removes the cluster on exit.
It never accepts an existing DSN and never performs a paid/network provider call.
"""

from __future__ import annotations

import asyncio
import hashlib
import json
import os
import secrets
import shutil
import socket
import subprocess
import sys
import tempfile
import types
from pathlib import Path
from typing import Any

import httpx
from fastapi import FastAPI

ROOT = Path(__file__).resolve().parents[3]
GATEWAY = ROOT / "services" / "gateway"
sys.path.insert(0, str(GATEWAY))

# The production image contains psycopg. The host proof deliberately reuses the
# installed psql client instead of installing Python packages; stubs make the
# real Ledger method definitions importable while PsqlMeter overrides transport.
try:
    import psycopg  # noqa: F401
except ModuleNotFoundError:
    psycopg_module = types.ModuleType("psycopg")
    psycopg_module.errors = types.SimpleNamespace(RaiseException=RuntimeError)
    pool_module = types.ModuleType("psycopg_pool")
    pool_module.AsyncConnectionPool = object
    sys.modules["psycopg"] = psycopg_module
    sys.modules["psycopg_pool"] = pool_module

import atum_gateway.embeddings as embeddings  # noqa: E402
from atum_gateway.ledger import Ledger  # noqa: E402
from atum_gateway.pricing import Rates  # noqa: E402

PG_BIN = Path(
    os.environ.get("ATUM_TEST_POSTGRES_BIN", "/opt/homebrew/opt/postgresql@17/bin")
)
OWNER = "10000000-0262-4000-8000-000000000001"
OWNER_ZERO = "10000000-0262-4000-8000-000000000002"
OWNER_EMPTY = "10000000-0262-4000-8000-000000000003"
OWNER_RACE = "10000000-0262-4000-8000-000000000004"
OWNER_PRIVACY = "10000000-0262-4000-8000-000000000005"
OWNER_PUBLISH = "10000000-0262-4000-8000-000000000006"
OWNER_QUERY = "10000000-0264-4000-8000-000000000007"
OWNER_RECONCILE = "10000000-0264-4000-8000-000000000008"
OWNER_LEGACY = "10000000-0264-4000-8000-000000000009"
checks = 0


def check(value: Any, label: str) -> None:
    global checks
    if not value:
        raise AssertionError(label)
    checks += 1
    print(f"ok {checks} - {label}")


def run(*args: str, timeout: int = 60) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        args, text=True, capture_output=True, check=True, timeout=timeout
    )


def sql_literal(value: Any) -> str:
    if value is None:
        return "null"
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, (int, float)):
        return str(value)
    if isinstance(value, list):
        return "array[" + ",".join(sql_literal(item) for item in value) + "]"
    text = str(value)
    return "'" + text.replace("'", "''") + "'"


class PsqlError(Exception):
    def __init__(self, code: str, stderr: str):
        super().__init__(code)
        self.code = code
        self.stderr = stderr


class PsqlMeter(Ledger):
    def __init__(self, dsn: str):
        self.dsn = dsn
        self.last_error = ""

    def query(self, sql: str, *, role: str = "ledger_service") -> str:
        self.last_error = ""
        statement = f"set role {role}; {sql}" if role else sql
        process = subprocess.run(
            [
                str(PG_BIN / "psql"),
                self.dsn,
                "-X",
                "-q",
                "-t",
                "-A",
                "-v",
                "ON_ERROR_STOP=1",
                "-c",
                statement,
            ],
            text=True,
            capture_output=True,
        )
        if process.returncode:
            self.last_error = process.stderr.strip()
            for code in (
                "ledger_insufficient_protons",
                "ledger_idempotency_conflict",
                "brain_embedding_conflict",
                "brain_embedding_duplicate_item",
                "brain_embedding_capability_denied",
                "brain_embedding_privacy_denied",
                "brain_embedding_budget_denied",
                "brain_embedding_repair_unfunded",
                "brain_embedding_reconcile_not_due",
                "brain_embedding_state_conflict",
            ):
                if code in process.stderr:
                    raise PsqlError(code, process.stderr)
            raise RuntimeError(process.stderr.strip())
        lines = [line for line in process.stdout.splitlines() if line.strip()]
        return lines[-1] if lines else ""

    async def _call(self, sql: str, *args: Any) -> dict:
        rendered = sql
        for value in args:
            rendered = rendered.replace("%s", sql_literal(value), 1)
        if "%s" in rendered:
            raise AssertionError(f"unbound SQL: {rendered}")
        raw = await asyncio.to_thread(self.query, rendered)
        return json.loads(raw)

    async def _value(self, sql: str, *args: Any) -> Any:
        rendered = sql
        for value in args:
            rendered = rendered.replace("%s", sql_literal(value), 1)
        return await asyncio.to_thread(self.query, rendered)

    def admin(self, sql: str) -> str:
        return self.query(sql, role="")

    def service(self, sql: str) -> str:
        return self.query(sql, role="service_role")


def request_body(text: str) -> dict[str, Any]:
    return {"input": [text], "model": embeddings.MODEL, "encoding_format": "float"}


def provider_body(
    prompt_tokens: int, *, cost: float | int | None = 0, request_id: str = "embd-proof"
) -> dict:
    usage: dict[str, Any] = {
        "prompt_tokens": prompt_tokens,
        "total_tokens": prompt_tokens,
    }
    if cost is not None:
        usage["cost"] = cost
    return {
        "id": request_id,
        "object": "list",
        "model": embeddings.MODEL,
        "data": [
            {
                "object": "embedding",
                "index": 0,
                "embedding": [0.125] * embeddings.DIMENSIONS,
            }
        ],
        "usage": usage,
    }


class FakeProvider:
    def __init__(
        self,
        *,
        cost: float | int | None = 0,
        block: bool = False,
        fail: str | None = None,
    ):
        self.cost = cost
        self.calls = 0
        self.fail = fail
        self.request_prefix = secrets.token_hex(6)
        self.entered = asyncio.Event()
        self.release = asyncio.Event()
        if not block:
            self.release.set()

    async def __call__(
        self, parsed: embeddings.ParsedRequest, _key: str
    ) -> embeddings.ProviderReply:
        self.calls += 1
        self.entered.set()
        await self.release.wait()
        if self.fail:
            raise embeddings.ProviderAmbiguousFailure(self.fail)
        body = provider_body(
            min(parsed.token_bound, 3),
            cost=self.cost,
            request_id=f"embd-proof-{self.request_prefix}-{parsed.payload_sha256[:16]}-{self.calls}",
        )
        return embeddings.ProviderReply(
            json.dumps(body, separators=(",", ":")).encode(), None
        )


class OffBeforePublishMeter:
    """Proof seam: commit Off after settlement but before the final publication read."""

    def __init__(self, meter: PsqlMeter, owner: str):
        self.meter = meter
        self.owner = owner

    def __getattr__(self, name: str) -> Any:
        return getattr(self.meter, name)

    async def embedding_record_evidence(self, **values: Any) -> dict:
        result = await self.meter.embedding_record_evidence(**values)
        self.meter.service(
            f"select atum_private.brain_memory_control({sql_literal(self.owner)}::uuid,'off')"
        )
        return result


def make_app(meter: PsqlMeter, provider: FakeProvider) -> FastAPI:
    app = FastAPI()

    async def get_meter():
        return meter

    embeddings.install_embedding_route(
        app,
        meter_provider=get_meter,
        enabled=lambda: True,
        rates=lambda: Rates(),
        api_key=lambda: "fixture-openrouter-key-1234567890",
        provider=provider,
    )
    return app


async def post(app: FastAPI, token: str, body: dict[str, Any]) -> httpx.Response:
    async with httpx.AsyncClient(
        transport=httpx.ASGITransport(app=app), base_url="http://proof"
    ) as client:
        return await client.post(
            embeddings.PATH, json=body, headers={"Authorization": f"Bearer {token}"}
        )


def capability() -> str:
    return "embcap_v1_" + secrets.token_urlsafe(32)


def payload_sha(body: dict[str, Any]) -> str:
    return embeddings.parse_request(
        json.dumps(body, ensure_ascii=False).encode()
    ).payload_sha256


def bind(
    meter: PsqlMeter,
    owner: str,
    token: str,
    operation_key: str,
    body: dict[str, Any],
    *,
    payer: str = "account",
    ceiling: int = 500_000_000,
    purpose: str = "query",
    revision: int = 1,
) -> dict:
    digest = hashlib.sha256(token.encode()).hexdigest()
    raw = meter.service(
        "select atum_private.brain_embedding_capability_bind("
        f"{sql_literal(owner)}::uuid,{sql_literal(digest)},{sql_literal(operation_key)},{revision},"
        f"{sql_literal(purpose)},{sql_literal(purpose + ':' + operation_key)},'rev:1',"
        f"{sql_literal(payload_sha(body))},"
        f"{sql_literal(payer)},{ceiling},clock_timestamp()+interval '4 minutes')"
    )
    return json.loads(raw)


def control_revision(meter: PsqlMeter, owner: str) -> int:
    return int(
        json.loads(
            meter.service(
                "select atum_private.brain_memory_control("
                f"{sql_literal(owner)}::uuid,'read')"
            )
        )["revision"]
    )


async def admit(
    meter: PsqlMeter,
    token: str,
    body: dict[str, Any],
) -> dict:
    """Admit without dispatching, used to seed reserved/orphan proof states."""
    parsed = embeddings.parse_request(
        json.dumps(body, ensure_ascii=False).encode()
    )
    rates = Rates()
    return await meter.embedding_admit(
        capability_sha256=hashlib.sha256(token.encode()).hexdigest(),
        payload_sha256=parsed.payload_sha256,
        item_sha256=list(parsed.item_sha256),
        input_count=len(parsed.inputs),
        token_bound=parsed.token_bound,
        hold_amount=embeddings.hold_amount(parsed.token_bound, rates),
        embedding_space=embeddings.EMBEDDING_SPACE,
        model=embeddings.MODEL,
        provider_route=embeddings.PROVIDER_ROUTE,
        dimensions=embeddings.DIMENSIONS,
        input_recipe=embeddings.INPUT_RECIPE,
        rate_usd_per_million=str(embeddings.RATE_USD_PER_MILLION),
        rate_version=embeddings.RATE_VERSION,
        usd_vnd_rate=rates.usd_vnd_rate,
        markup_bps=rates.markup_bps,
    )


def operation_id(meter: PsqlMeter, owner: str, key: str) -> str:
    return meter.admin(
        "select id from atum_private.brain_embedding_operations "
        f"where owner={sql_literal(owner)}::uuid and operation_key={sql_literal(key)}"
    )


def status(meter: PsqlMeter, owner: str, key: str) -> dict:
    return json.loads(
        meter.service(
            "select atum_private.brain_embedding_operation_status("
            f"{sql_literal(owner)}::uuid,{sql_literal(key)})"
        )
    )


def operation(meter: PsqlMeter, owner: str, key: str) -> dict:
    raw = meter.admin(
        "select row_to_json(x) from (select id,state,hold_id,charged_micro_protons,"
        "actual_micro_protons,suppress_result,tariff_mismatch,response_sha256,provider_request_id "
        "from atum_private.brain_embedding_operations "
        f"where owner={sql_literal(owner)}::uuid and operation_key={sql_literal(key)}) x"
    )
    return json.loads(raw)


async def proof(meter: PsqlMeter, dsn: str) -> None:
    # Exact private privileges: no direct table access, only narrow runtime/gateway RPCs.
    privilege = meter.admin(
        "select json_build_object('anon',has_table_privilege('anon','atum_private.brain_embedding_operations','select'),"
        "'auth',has_table_privilege('authenticated','atum_private.brain_embedding_operations','select'),"
        "'ledgerTable',has_table_privilege('ledger_service','atum_private.brain_embedding_operations','select'),"
        "'apiFunctions',(select count(*) from pg_proc where pronamespace='atum_private'::regnamespace "
        "and proname like 'brain_embedding_%' and (has_function_privilege('anon',oid,'execute') "
        "or has_function_privilege('authenticated',oid,'execute'))),"
        "'admit',has_function_privilege('ledger_service','atum_private.brain_embedding_admit(text,text,text[],integer,integer,bigint,text,text,text,integer,text,numeric,text,integer,integer)','execute'),"
        "'bind',has_function_privilege('ledger_service','atum_private.brain_embedding_capability_bind(uuid,text,text,bigint,text,text,text,text,text,bigint,timestamptz)','execute'))"
    )
    grants = json.loads(privilege)
    check(
        grants
        == {
            "anon": False,
            "auth": False,
            "ledgerTable": False,
            "apiFunctions": 0,
            "admit": True,
            "bind": False,
        },
        "private tables deny API/gateway reads; gateway admits but cannot mint capabilities",
    )

    # Concurrent duplicate, durable replay and changed-body conflict.
    duplicate_body = request_body("xin chào")
    duplicate_token = capability()
    bind(meter, OWNER, duplicate_token, "duplicate", duplicate_body, purpose="index")
    provider = FakeProvider(cost=0.000001, block=True)
    app = make_app(meter, provider)
    first_task = asyncio.create_task(post(app, duplicate_token, duplicate_body))
    await asyncio.wait_for(provider.entered.wait(), 5)
    duplicate = await post(app, duplicate_token, duplicate_body)
    check(
        duplicate.status_code == 202 and provider.calls == 1,
        "concurrent duplicate sees the dispatch fence and cannot POST twice",
    )
    provider.release.set()
    first = await first_task
    restart_provider = FakeProvider(cost=0.000001)
    replay = await post(
        make_app(meter, restart_provider), duplicate_token, duplicate_body
    )
    check(
        first.status_code == replay.status_code == 200
        and first.json() == replay.json()
        and restart_provider.calls == 0,
        "restart replays the durable private result without provider POST or second charge"
        + (f" ({meter.last_error})" if meter.last_error else ""),
    )
    meter.service(
        "select atum_private.brain_embedding_result_ack("
        f"{sql_literal(OWNER)}::uuid,'duplicate',{sql_literal(payload_sha(duplicate_body))})"
    )
    acknowledged = await post(
        make_app(meter, restart_provider), duplicate_token, duplicate_body
    )
    check(
        acknowledged.status_code == 409 and restart_provider.calls == 0,
        "durable install acknowledgement removes replay vectors and never regenerates them",
    )
    duplicate_op = operation(meter, OWNER, "duplicate")
    hold_count = int(
        meter.admin(
            f"select count(*) from ledger.holds where principal={sql_literal(OWNER)}::uuid and purpose='usage'"
        )
    )
    check(
        hold_count == 1
        and duplicate_op["state"] == "settled"
        and duplicate_op["charged_micro_protons"] == 40500,
        "one duplicate operation owns one settled hold at verified actual cost",
    )

    changed_body = request_body("different body")
    changed_token = capability()
    bind(meter, OWNER, changed_token, "duplicate", changed_body, purpose="index")
    changed_provider = FakeProvider()
    changed = await post(make_app(meter, changed_provider), changed_token, changed_body)
    check(
        changed.status_code == 409 and changed_provider.calls == 0,
        "same operation key with changed canonical body conflicts before provider",
    )

    reshaped_token = capability()
    bind(meter, OWNER, reshaped_token, "reshaped", duplicate_body, purpose="index")
    reshaped_provider = FakeProvider()
    reshaped = await post(
        make_app(meter, reshaped_provider), reshaped_token, duplicate_body
    )
    check(
        reshaped.status_code == 409 and reshaped_provider.calls == 0,
        "account/vector item claim prevents rebilling under a different request id",
    )

    # No money means no dispatch/content.
    empty_body = request_body("no funds")
    empty_token = capability()
    bind(meter, OWNER_EMPTY, empty_token, "empty", empty_body)
    empty_provider = FakeProvider()
    empty = await post(make_app(meter, empty_provider), empty_token, empty_body)
    check(
        empty.status_code == 402 and empty_provider.calls == 0,
        "insufficient balance refuses before provider content leaves the gateway",
    )

    # Verified zero differs from absent cost.
    zero_body = request_body("free receipt")
    zero_token = capability()
    bind(meter, OWNER_ZERO, zero_token, "zero", zero_body)
    zero = await post(make_app(meter, FakeProvider(cost=0)), zero_token, zero_body)
    zero_op = operation(meter, OWNER_ZERO, "zero")
    check(
        zero.status_code == 200
        and zero_op["charged_micro_protons"] == 0
        and zero_op["actual_micro_protons"] == 0,
        "explicit provider cost zero settles zero and releases the full hold",
    )
    meter.service(
        "select atum_private.brain_embedding_result_ack("
        f"{sql_literal(OWNER_ZERO)}::uuid,'zero',{sql_literal(payload_sha(zero_body))})"
    )
    fresh_query_token = capability()
    bind(meter, OWNER_ZERO, fresh_query_token, "zero-fresh-query", zero_body)
    fresh_query_provider = FakeProvider(cost=0)
    fresh_query = await post(
        make_app(meter, fresh_query_provider), fresh_query_token, zero_body
    )
    check(
        fresh_query.status_code == 200 and fresh_query_provider.calls == 1,
        "query acknowledgement ends replay/coalescing so a later query is fresh paid work",
    )

    missing_body = request_body("missing receipt")
    missing_token = capability()
    bind(meter, OWNER_ZERO, missing_token, "missing", missing_body)
    missing_provider = FakeProvider(cost=None)
    missing = await post(make_app(meter, missing_provider), missing_token, missing_body)
    missing_op = operation(meter, OWNER_ZERO, "missing")
    missing_hold = missing_op["hold_id"]
    check(
        missing.status_code == 503
        and missing_op["state"] == "reconciliation-pending"
        and missing_provider.calls == 1,
        "missing cost is ambiguous: the hold remains and no estimate is labelled actual",
    )
    replay_missing = await post(
        make_app(meter, missing_provider), missing_token, missing_body
    )
    check(
        replay_missing.status_code == 202 and missing_provider.calls == 1,
        "ambiguous operation never blindly retries the provider",
    )

    # Both generic stale paths skip the embedding hold while retaining ordinary behavior.
    generic_usage = json.loads(
        meter.service(
            f"select ledger.hold({sql_literal(OWNER_ZERO)}::uuid,40500,'usage','proof:generic-usage')"
        )
    )
    generic_purchase = json.loads(
        meter.service(
            f"select ledger.hold({sql_literal(OWNER_ZERO)}::uuid,40500,'purchase','proof:generic-purchase')"
        )
    )
    meter.admin(
        "update ledger.holds set created_at=clock_timestamp()-interval '20 minutes' "
        f"where id in ({sql_literal(missing_hold)}::uuid,{sql_literal(generic_usage['hold'])}::uuid,"
        f"{sql_literal(generic_purchase['hold'])}::uuid)"
    )
    swept = meter.query("select ledger.settle_stale_usage_hold(interval '15 minutes')")
    released = meter.query(
        "select ledger.release_stale_holds(interval '15 minutes',100)",
        role="service_role",
    )
    states = json.loads(
        meter.admin(
            "select json_object_agg(id,state) from ledger.holds where id in ("
            f"{sql_literal(missing_hold)}::uuid,{sql_literal(generic_usage['hold'])}::uuid,"
            f"{sql_literal(generic_purchase['hold'])}::uuid)"
        )
    )
    check(
        swept == generic_usage["hold"]
        and int(released) == 1
        and states[missing_hold] == "open"
        and states[generic_usage["hold"]] == "settled"
        and states[generic_purchase["hold"]] == "released",
        "both generic sweep paths exclude embedding holds and retain other-hold behavior",
    )

    meter.admin(
        "update atum_private.brain_embedding_operations set reconcile_after=clock_timestamp()-interval '1 second' "
        f"where id={sql_literal(missing_op['id'])}::uuid"
    )
    reconciled = await meter.embedding_reconcile_release(
        missing_op["id"], "bounded_window_elapsed"
    )
    late = await meter.embedding_record_evidence(
        operation=missing_op["id"],
        payload_sha256=payload_sha(missing_body),
        response_sha256=missing_op["response_sha256"],
        provider_request_id=missing_op["provider_request_id"],
        prompt_tokens=3,
        total_tokens=3,
        provider_cost_usd="0.000001",
        evidence_origin="openrouter_activity",
        result=provider_body(3, cost=0.000001),
    )
    missing_hold_state = meter.admin(
        f"select state || ':' || coalesce(charged::text,'null') from ledger.holds where id={sql_literal(missing_hold)}::uuid"
    )
    check(
        reconciled["state"] == "released"
        and late["lateEvidence"] is True
        and late["chargedMicroProtons"] == 0
        and missing_hold_state == "released:null",
        "bounded explicit reconciliation releases uncertainty; late evidence cannot debit",
    )

    receipt_only_body = request_body("receipt without vector")
    receipt_only_token = capability()
    bind(meter, OWNER_ZERO, receipt_only_token, "receipt-only", receipt_only_body)
    receipt_only_provider = FakeProvider(fail="provider_timeout")
    receipt_pending = await post(
        make_app(meter, receipt_only_provider), receipt_only_token, receipt_only_body
    )
    receipt_op = operation(meter, OWNER_ZERO, "receipt-only")
    receipt_settled = await meter.embedding_record_evidence(
        operation=receipt_op["id"],
        payload_sha256=payload_sha(receipt_only_body),
        response_sha256="e" * 64,
        provider_request_id="activity-receipt-only",
        prompt_tokens=3,
        total_tokens=3,
        provider_cost_usd="0.000001",
        evidence_origin="openrouter_activity",
        result=None,
    )
    receipt_results = meter.admin(
        "select count(*) from atum_private.brain_embedding_results "
        f"where operation_id={sql_literal(receipt_op['id'])}::uuid"
    )
    check(
        receipt_pending.status_code == 503
        and receipt_settled["state"] == "settled"
        and receipt_settled["suppressed"] is True
        and receipt_settled["chargedMicroProtons"] == 40500
        and receipt_results == "0",
        "authoritative activity evidence can settle exact cost without publishing a lost result",
    )

    overrun_body = request_body("tariff overrun")
    overrun_token = capability()
    bind(meter, OWNER_ZERO, overrun_token, "overrun", overrun_body)
    overrun_response = await post(
        make_app(meter, FakeProvider(cost=1)), overrun_token, overrun_body
    )
    overrun_op = operation(meter, OWNER_ZERO, "overrun")
    check(
        overrun_response.status_code == 503
        and overrun_op["tariff_mismatch"] is True
        and overrun_op["charged_micro_protons"] == 40500
        and overrun_op["actual_micro_protons"] == 40500000000,
        "cost above the hold is capped, recorded Atum-absorbed and never published or re-held",
    )

    # Concurrent distinct work against one small balance cannot overspend.
    race_a = request_body("race-a")
    race_b = request_body("race-b")
    race_token_a, race_token_b = capability(), capability()
    bind(meter, OWNER_RACE, race_token_a, "race-a", race_a, ceiling=40500)
    bind(meter, OWNER_RACE, race_token_b, "race-b", race_b, ceiling=40500)
    race_provider = FakeProvider(cost=0, block=True)
    race_app = make_app(meter, race_provider)
    race_task_a = asyncio.create_task(post(race_app, race_token_a, race_a))
    race_task_b = asyncio.create_task(post(race_app, race_token_b, race_b))
    await asyncio.wait_for(race_provider.entered.wait(), 5)
    await asyncio.sleep(0.1)
    race_provider.release.set()
    race_results = await asyncio.gather(race_task_a, race_task_b)
    check(
        sorted(response.status_code for response in race_results) == [200, 402]
        and race_provider.calls == 1,
        "two concurrent batches against one small balance admit one and never overspend",
    )
    invariant_rows = meter.admin(
        "select count(*) from ledger.check_invariants() where not ok and check_name<>'holds_resolved_within_1h'"
    )
    check(
        invariant_rows == "0", "ledger balance and held-bucket invariants remain exact"
    )

    # Atum repair is typed but closed until it has operator-funded budget authority.
    repair_body = request_body("repair")
    repair_token = capability()
    before_holds = meter.admin(
        f"select count(*) from ledger.holds where principal={sql_literal(OWNER)}::uuid"
    )
    try:
        bind(meter, OWNER, repair_token, "repair", repair_body, payer="atum_repair")
        raise AssertionError("repair unexpectedly admitted")
    except PsqlError as exc:
        check(
            exc.code == "brain_embedding_repair_unfunded",
            "Atum repair fails closed without a customer hold",
        )
    after_holds = meter.admin(
        f"select count(*) from ledger.holds where principal={sql_literal(OWNER)}::uuid"
    )
    check(
        before_holds == after_holds,
        "Atum repair cannot debit or reserve the customer wallet",
    )

    publish_body = request_body("publication race")
    publish_token = capability()
    bind(meter, OWNER_PUBLISH, publish_token, "publish-race", publish_body)
    publish_response = await post(
        make_app(
            OffBeforePublishMeter(meter, OWNER_PUBLISH), FakeProvider(cost=0.000001)
        ),
        publish_token,
        publish_body,
    )
    publish_op = operation(meter, OWNER_PUBLISH, "publish-race")
    publish_results = meter.admin(
        "select count(*) from atum_private.brain_embedding_results "
        f"where owner={sql_literal(OWNER_PUBLISH)}::uuid"
    )
    check(
        publish_response.status_code == 503
        and publish_op["suppress_result"] is True
        and publish_results == "0",
        "final publication recheck suppresses Off committed after settlement",
    )

    # Off after dispatch settles only attributable actual usage and suppresses publication.
    privacy_body = request_body("late private vector")
    privacy_token = capability()
    bind(meter, OWNER_PRIVACY, privacy_token, "privacy", privacy_body)
    privacy_provider = FakeProvider(cost=0.000001, block=True)
    privacy_task = asyncio.create_task(
        post(make_app(meter, privacy_provider), privacy_token, privacy_body)
    )
    await asyncio.wait_for(privacy_provider.entered.wait(), 5)
    meter.service(
        f"select atum_private.brain_memory_control({sql_literal(OWNER_PRIVACY)}::uuid,'off')"
    )
    privacy_provider.release.set()
    privacy_response = await privacy_task
    privacy_op = operation(meter, OWNER_PRIVACY, "privacy")
    result_count = meter.admin(
        f"select count(*) from atum_private.brain_embedding_results where owner={sql_literal(OWNER_PRIVACY)}::uuid"
    )
    check(
        privacy_response.status_code == 503
        and privacy_op["state"] == "settled"
        and privacy_op["suppress_result"] is True
        and result_count == "0",
        "Off after dispatch permits actual settlement but suppresses late vector publication",
    )
    meter.service(
        f"select atum_private.brain_memory_control({sql_literal(OWNER_PRIVACY)}::uuid,'forget')"
    )
    audit = meter.admin(
        "select json_build_object('results',(select count(*) from atum_private.brain_embedding_results "
        f"where owner={sql_literal(OWNER_PRIVACY)}::uuid),'digest',response_sha256 is not null,"
        "'cost',provider_cost_usd is not null) from atum_private.brain_embedding_operations "
        f"where id={sql_literal(privacy_op['id'])}::uuid"
    )
    audit_value = json.loads(audit)
    check(
        audit_value == {"results": 0, "digest": True, "cost": True},
        "Forget removes vector replay material while retaining body-free cost evidence",
    )

    # ---- 0264: query work is owned by its exact operation, not by text. ----
    query_body = request_body("repeated routine recall")
    lost_token = capability()
    bind(meter, OWNER_QUERY, lost_token, "query-lost", query_body)
    lost_provider = FakeProvider(cost=0.000001)
    lost_response = await post(make_app(meter, lost_provider), lost_token, query_body)
    fresh_token = capability()
    bind(meter, OWNER_QUERY, fresh_token, "query-fresh", query_body)
    fresh_provider = FakeProvider(cost=0.000001)
    fresh_response = await post(make_app(meter, fresh_provider), fresh_token, query_body)
    replay_provider = FakeProvider(cost=0.000001)
    replay_same_key = await post(
        make_app(meter, replay_provider), lost_token, query_body
    )
    changed_body = request_body("changed routine recall")
    changed_token = capability()
    bind(meter, OWNER_QUERY, changed_token, "query-fresh", changed_body)
    changed_provider = FakeProvider(cost=0.000001)
    changed_response = await post(
        make_app(meter, changed_provider), changed_token, changed_body
    )
    query_claim_count = meter.admin(
        "select count(*) from atum_private.brain_embedding_item_claims claim "
        "join atum_private.brain_embedding_operations operation "
        "on operation.id=claim.operation_id "
        f"where operation.owner={sql_literal(OWNER_QUERY)}::uuid "
        "and operation.purpose='query'"
    )
    check(
        lost_response.status_code == 200
        and fresh_response.status_code == 200
        and lost_provider.calls == fresh_provider.calls == 1
        and replay_same_key.status_code == 200
        and replay_provider.calls == 0
        and changed_response.status_code == 409
        and changed_provider.calls == 0
        and query_claim_count == "0",
        "lost-reply query text admits fresh work with no text claim; the same operation replays and a changed body conflicts",
    )

    deadline_body = request_body("deadline routine recall")
    deadline_token = capability()
    bind(meter, OWNER_QUERY, deadline_token, "query-deadline", deadline_body)
    deadline_pending = await post(
        make_app(meter, FakeProvider(cost=None)), deadline_token, deadline_body
    )
    deadline_op = operation(meter, OWNER_QUERY, "query-deadline")
    meter.admin(
        "update atum_private.brain_embedding_operations "
        "set reconcile_after=clock_timestamp()-interval '1 second' "
        f"where id={sql_literal(deadline_op['id'])}::uuid"
    )
    released_query = await meter.embedding_reconcile_release(
        deadline_op["id"], "bounded_window_elapsed"
    )
    after_deadline_token = capability()
    bind(
        meter,
        OWNER_QUERY,
        after_deadline_token,
        "query-deadline-fresh",
        deadline_body,
    )
    after_deadline_provider = FakeProvider(cost=0.000001)
    after_deadline = await post(
        make_app(meter, after_deadline_provider), after_deadline_token, deadline_body
    )
    check(
        deadline_pending.status_code == 503
        and released_query["state"] == "released"
        and after_deadline.status_code == 200
        and after_deadline_provider.calls == 1,
        "same query text is admitted after the deadline release, with no cross-operation claim",
    )

    off_body = request_body("off routine recall")
    off_token = capability()
    bind(meter, OWNER_QUERY, off_token, "query-off", off_body)
    off_response = await post(
        make_app(meter, FakeProvider(cost=0.000001)), off_token, off_body
    )
    meter.service(
        f"select atum_private.brain_memory_control({sql_literal(OWNER_QUERY)}::uuid,'off')"
    )
    meter.service(
        f"select atum_private.brain_memory_control({sql_literal(OWNER_QUERY)}::uuid,'on')"
    )
    on_token = capability()
    bind(
        meter,
        OWNER_QUERY,
        on_token,
        "query-on",
        off_body,
        revision=control_revision(meter, OWNER_QUERY),
    )
    on_provider = FakeProvider(cost=0.000001)
    on_response = await post(make_app(meter, on_provider), on_token, off_body)
    check(
        off_response.status_code == 200
        and on_response.status_code == 200
        and on_provider.calls == 1,
        "same query text is admitted after Off->On at the new privacy revision",
    )

    # ---- 0264: bounded reconciliation of stale reserved work. ----
    stale_body = request_body("stale reserved index")
    stale_token = capability()
    bind(
        meter,
        OWNER_RECONCILE,
        stale_token,
        "stale-reserved",
        stale_body,
        purpose="index",
    )
    stale_admitted = await admit(meter, stale_token, stale_body)
    stale_id = stale_admitted["operation"]
    stale_claim_count = meter.admin(
        "select count(*) from atum_private.brain_embedding_item_claims "
        f"where operation_id={sql_literal(stale_id)}::uuid"
    )
    early_candidates = await meter.embedding_reconcile_candidates(50)
    try:
        await meter.embedding_reconcile_release(stale_id, "too_early")
        raise AssertionError("fresh reserved work unexpectedly reconciled")
    except PsqlError as exc:
        check(
            stale_admitted["state"] == "reserved"
            and stale_claim_count == "1"
            and not any(
                candidate["operation"] == stale_id for candidate in early_candidates
            )
            and exc.code == "brain_embedding_reconcile_not_due",
            "fresh reserved work is not due and keeps its index claim",
        )
    meter.admin(
        "update atum_private.brain_embedding_operations "
        "set reserved_at=clock_timestamp()-interval '16 minutes',"
        "created_at=clock_timestamp()-interval '16 minutes' "
        f"where id={sql_literal(stale_id)}::uuid"
    )
    stale_candidates = await meter.embedding_reconcile_candidates(50)
    first_release, second_release = await asyncio.gather(
        meter.embedding_reconcile_release(stale_id, "uncertainty_window_elapsed"),
        meter.embedding_reconcile_release(stale_id, "uncertainty_window_elapsed"),
    )
    stale_hold = meter.admin(
        "select state || ':' || coalesce(charged::text,'null') from ledger.holds "
        "where id=(select hold_id from atum_private.brain_embedding_operations "
        f"where id={sql_literal(stale_id)}::uuid)"
    )
    stale_claim_after = meter.admin(
        "select count(*) from atum_private.brain_embedding_item_claims "
        f"where operation_id={sql_literal(stale_id)}::uuid"
    )
    check(
        any(candidate["operation"] == stale_id for candidate in stale_candidates)
        and first_release["state"] == second_release["state"] == "released"
        and stale_hold == "released:null"
        and stale_claim_after == "0",
        "concurrent workers release stale reserved work exactly once without charge or a stranded claim",
    )
    dispatch_after_release = await meter.embedding_mark_dispatched(
        stale_id, payload_sha(stale_body)
    )
    check(
        dispatch_after_release["shouldDispatch"] is False,
        "released reserved work cannot be dispatched later",
    )
    late_stale = await meter.embedding_record_evidence(
        operation=stale_id,
        payload_sha256=payload_sha(stale_body),
        response_sha256="a" * 64,
        provider_request_id="activity-late-stale",
        prompt_tokens=3,
        total_tokens=3,
        provider_cost_usd="0.000001",
        evidence_origin="openrouter_activity",
        result=None,
    )
    stale_status = status(meter, OWNER_RECONCILE, "stale-reserved")
    check(
        late_stale["lateEvidence"] is True
        and late_stale["chargedMicroProtons"] == 0
        and stale_status["state"] == "released"
        and stale_status["operationKey"] == "stale-reserved"
        and stale_status["suppressResult"] is True
        and stale_status["retryable"] is True,
        "late evidence cannot debit a released reservation; clean status is retryable",
    )

    # ---- 0264: dispatched without receipt keeps the ambiguous index claim. ----
    orphan_body = request_body("dispatched orphan index")
    orphan_token = capability()
    bind(
        meter,
        OWNER_RECONCILE,
        orphan_token,
        "dispatched-orphan",
        orphan_body,
        purpose="index",
    )
    orphan_admitted = await admit(meter, orphan_token, orphan_body)
    orphan_id = orphan_admitted["operation"]
    await meter.embedding_mark_dispatched(orphan_id, payload_sha(orphan_body))
    orphan_not_due = await meter.embedding_reconcile_candidates(50)
    try:
        await meter.embedding_reconcile_release(orphan_id, "too_early")
        raise AssertionError("fresh dispatched work unexpectedly reconciled")
    except PsqlError as exc:
        check(
            not any(
                candidate["operation"] == orphan_id
                for candidate in orphan_not_due
            )
            and exc.code == "brain_embedding_reconcile_not_due",
            "dispatched work before its uncertainty deadline is not reconciled",
        )
    meter.admin(
        "update atum_private.brain_embedding_operations "
        "set dispatched_at=clock_timestamp()-interval '16 minutes',"
        "reconcile_after=clock_timestamp()-interval '1 second' "
        f"where id={sql_literal(orphan_id)}::uuid"
    )
    orphan_candidates = await meter.embedding_reconcile_candidates(50)
    orphan_released = await meter.embedding_reconcile_release(
        orphan_id, "uncertainty_window_elapsed"
    )
    orphan_hold = meter.admin(
        "select state || ':' || coalesce(charged::text,'null') from ledger.holds "
        "where id=(select hold_id from atum_private.brain_embedding_operations "
        f"where id={sql_literal(orphan_id)}::uuid)"
    )
    orphan_claim_count = meter.admin(
        "select count(*) from atum_private.brain_embedding_item_claims "
        f"where operation_id={sql_literal(orphan_id)}::uuid"
    )
    orphan_status = status(meter, OWNER_RECONCILE, "dispatched-orphan")
    check(
        any(candidate["operation"] == orphan_id for candidate in orphan_candidates)
        and orphan_released["state"] == "released"
        and orphan_hold == "released:null"
        and orphan_claim_count == "1"
        and orphan_status["retryable"] is False
        and orphan_status["state"] == "released",
        "dispatched-without-receipt releases the hold, absorbs uncertainty and keeps its ambiguous index claim non-retryable",
    )

    # ---- 0264: due pending work, enumerated by a restarted worker. ----
    pending_body = request_body("due ambiguous query")
    pending_token = capability()
    bind(meter, OWNER_RECONCILE, pending_token, "pending-due", pending_body)
    pending_admitted = await admit(meter, pending_token, pending_body)
    pending_id = pending_admitted["operation"]
    await meter.embedding_mark_dispatched(pending_id, payload_sha(pending_body))
    await meter.embedding_mark_ambiguous(
        pending_id,
        payload_sha(pending_body),
        "provider_timeout",
        None,
        None,
    )
    meter.admin(
        "update atum_private.brain_embedding_operations "
        "set reconcile_after=clock_timestamp()-interval '1 second' "
        f"where id={sql_literal(pending_id)}::uuid"
    )
    restarted = PsqlMeter(dsn)
    restarted_candidates = await restarted.embedding_reconcile_candidates(50)
    pending_released = await restarted.embedding_reconcile_release(
        pending_id, "uncertainty_window_elapsed"
    )
    pending_status = status(meter, OWNER_RECONCILE, "pending-due")
    check(
        any(
            candidate["operation"] == pending_id
            and candidate["state"] == "reconciliation-pending"
            for candidate in restarted_candidates
        )
        and pending_released["state"] == "released"
        and pending_status["retryable"] is False
        and pending_status["state"] == "released",
        "a restarted worker enumerates and releases due pending ambiguity; ambiguous status is not retryable",
    )

    missing_status = status(meter, OWNER_RECONCILE, "absent-operation")
    wrong_owner_status = status(meter, OWNER_QUERY, "pending-due")
    check(
        missing_status == {"state": "missing"}
        and wrong_owner_status == {"state": "missing"},
        "status RPC returns missing for an absent or foreign owned key",
    )
    try:
        await meter.embedding_operation_status(OWNER_QUERY, "query-lost")
        raise AssertionError("ledger role unexpectedly read service-only status")
    except RuntimeError as exc:
        check(
            "permission denied" in str(exc).lower(),
            "status RPC is service-role-only; the gateway ledger role cannot read it",
        )

    open_embedding_holds = meter.admin(
        "select count(*) from atum_private.brain_embedding_operations operation "
        "join ledger.holds hold on hold.id=operation.hold_id "
        "where hold.state='open'"
    )
    check(
        open_embedding_holds == "0",
        "bounded reconciliation leaves no embedding customer hold open forever",
    )


async def main() -> None:
    if not all((PG_BIN / name).is_file() for name in ("initdb", "pg_ctl", "psql")):
        raise RuntimeError(f"PostgreSQL 17 tools unavailable at {PG_BIN}")
    if shutil.disk_usage("/private/tmp").free < 512 * 1024 * 1024:
        raise RuntimeError("embedding proof requires 512 MiB free in /private/tmp")
    root = Path(tempfile.mkdtemp(prefix="atum-embedding-meter-", dir="/private/tmp"))
    data = root / "postgres"
    log = root / "postgres.log"
    started = False
    sock = socket.socket()
    sock.bind(("127.0.0.1", 0))
    port = sock.getsockname()[1]
    sock.close()
    dsn = f"postgresql://proof_admin@127.0.0.1:{port}/postgres"
    try:
        run(
            str(PG_BIN / "initdb"),
            "-D",
            str(data),
            "-U",
            "proof_admin",
            "--auth-local=trust",
            "--auth-host=trust",
            "--no-locale",
            "--encoding=UTF8",
        )
        run(
            str(PG_BIN / "pg_ctl"),
            "-D",
            str(data),
            "-l",
            str(log),
            "-o",
            f"-p {port} -k {root} -c listen_addresses=127.0.0.1 -c shared_buffers=16MB -c max_connections=30",
            "-w",
            "start",
        )
        started = True
        meter = PsqlMeter(dsn)
        meter.admin(
            "create role anon; create role authenticated; create role service_role; "
            "create schema atum; create schema atum_private; revoke all on schema atum_private from public; "
            "grant usage on schema atum_private to service_role; "
            "create table atum.principals(id uuid primary key,kind text not null,state text not null default 'active')"
        )
        for migration in ("0142_proton_ledger_core.sql", "0143_proton_ledger.sql"):
            run(
                str(PG_BIN / "psql"),
                dsn,
                "-X",
                "-1",
                "-v",
                "ON_ERROR_STOP=1",
                "-f",
                str(ROOT / "supabase" / "migrations" / migration),
            )
        for migration in (
            "0259_brain_memory_control.sql",
            "0262_brain_embedding_meter.sql",
        ):
            run(
                str(PG_BIN / "psql"),
                dsn,
                "-X",
                "-v",
                "ON_ERROR_STOP=1",
                "-f",
                str(ROOT / "supabase" / "migrations" / migration),
            )
        run(
            str(PG_BIN / "psql"),
            dsn,
            "-X",
            "-v",
            "ON_ERROR_STOP=1",
            "-f",
            str(
                ROOT / "supabase" / "rollbacks" / "0262_brain_embedding_meter.down.sql"
            ),
        )
        run(
            str(PG_BIN / "psql"),
            dsn,
            "-X",
            "-v",
            "ON_ERROR_STOP=1",
            "-f",
            str(ROOT / "supabase" / "migrations" / "0262_brain_embedding_meter.sql"),
        )
        check(True, "unused 0262 rolls back and reapplies on real PostgreSQL")
        for owner in (
            OWNER,
            OWNER_ZERO,
            OWNER_EMPTY,
            OWNER_RACE,
            OWNER_PRIVACY,
            OWNER_PUBLISH,
            OWNER_QUERY,
            OWNER_RECONCILE,
            OWNER_LEGACY,
        ):
            meter.admin(
                f"insert into atum.principals(id,kind) values({sql_literal(owner)}::uuid,'human')"
            )
            meter.service(
                f"select atum_private.brain_memory_control({sql_literal(owner)}::uuid,'create')"
            )
        meter.service(
            f"select ledger.topup({sql_literal(OWNER)}::uuid,2000000,'proof-owner','proof:owner')"
        )
        meter.service(
            f"select ledger.topup({sql_literal(OWNER_ZERO)}::uuid,500000,'proof-zero','proof:zero')"
        )
        meter.service(
            f"select ledger.topup({sql_literal(OWNER_RACE)}::uuid,40500,'proof-race','proof:race')"
        )
        meter.service(
            f"select ledger.topup({sql_literal(OWNER_PRIVACY)}::uuid,500000,'proof-privacy','proof:privacy')"
        )
        meter.service(
            f"select ledger.topup({sql_literal(OWNER_PUBLISH)}::uuid,500000,'proof-publish','proof:publish')"
        )
        meter.service(
            f"select ledger.topup({sql_literal(OWNER_QUERY)}::uuid,500000,'proof-query','proof:query')"
        )
        meter.service(
            f"select ledger.topup({sql_literal(OWNER_RECONCILE)}::uuid,500000,'proof-reconcile','proof:reconcile')"
        )
        meter.service(
            f"select ledger.topup({sql_literal(OWNER_LEGACY)}::uuid,500000,'proof-legacy','proof:legacy')"
        )

        # Seed pre-0264 data: both purposes took a permanent text claim. The query
        # claim must be removed by 0264 while the index claim stays.
        legacy_query_body = request_body("legacy query claim")
        legacy_query_token = capability()
        bind(
            meter,
            OWNER_LEGACY,
            legacy_query_token,
            "legacy-query",
            legacy_query_body,
            purpose="query",
        )
        legacy_query_admitted = await admit(
            meter, legacy_query_token, legacy_query_body
        )
        await meter.embedding_mark_dispatched(
            legacy_query_admitted["operation"], payload_sha(legacy_query_body)
        )
        await meter.embedding_record_evidence(
            operation=legacy_query_admitted["operation"],
            payload_sha256=payload_sha(legacy_query_body),
            response_sha256="b" * 64,
            provider_request_id="legacy-query-receipt",
            prompt_tokens=3,
            total_tokens=3,
            provider_cost_usd="0.000001",
            evidence_origin="openrouter_activity",
            result=provider_body(3, cost=0.000001),
        )
        legacy_index_body = request_body("legacy index claim")
        legacy_index_token = capability()
        bind(
            meter,
            OWNER_LEGACY,
            legacy_index_token,
            "legacy-index",
            legacy_index_body,
            purpose="index",
        )
        await admit(meter, legacy_index_token, legacy_index_body)
        before_0264 = json.loads(
            meter.admin(
                "select json_build_object("
                "'query',(select count(*) from atum_private.brain_embedding_item_claims claim "
                "join atum_private.brain_embedding_operations operation on operation.id=claim.operation_id "
                f"where operation.owner={sql_literal(OWNER_LEGACY)}::uuid and operation.purpose='query'),"
                "'index',(select count(*) from atum_private.brain_embedding_item_claims claim "
                "join atum_private.brain_embedding_operations operation on operation.id=claim.operation_id "
                f"where operation.owner={sql_literal(OWNER_LEGACY)}::uuid and operation.purpose='index'))"
            )
        )
        run(
            str(PG_BIN / "psql"),
            dsn,
            "-X",
            "-v",
            "ON_ERROR_STOP=1",
            "-f",
            str(
                ROOT
                / "supabase"
                / "migrations"
                / "0264_brain_embedding_query_reconcile.sql"
            ),
        )
        after_0264 = json.loads(
            meter.admin(
                "select json_build_object("
                "'query',(select count(*) from atum_private.brain_embedding_item_claims claim "
                "join atum_private.brain_embedding_operations operation on operation.id=claim.operation_id "
                f"where operation.owner={sql_literal(OWNER_LEGACY)}::uuid and operation.purpose='query'),"
                "'index',(select count(*) from atum_private.brain_embedding_item_claims claim "
                "join atum_private.brain_embedding_operations operation on operation.id=claim.operation_id "
                f"where operation.owner={sql_literal(OWNER_LEGACY)}::uuid and operation.purpose='index'),"
                "'operations',(select count(*) from atum_private.brain_embedding_operations "
                f"where owner={sql_literal(OWNER_LEGACY)}::uuid),"
                "'holds',(select count(*) from ledger.holds hold "
                "join atum_private.brain_embedding_operations operation on operation.hold_id=hold.id "
                f"where operation.owner={sql_literal(OWNER_LEGACY)}::uuid),"
                "'state',(select state from atum_private.brain_embedding_operations "
                f"where owner={sql_literal(OWNER_LEGACY)}::uuid and operation_key='legacy-query'),"
                "'charged',(select charged_micro_protons from atum_private.brain_embedding_operations "
                f"where owner={sql_literal(OWNER_LEGACY)}::uuid and operation_key='legacy-query'),"
                "'results',(select count(*) from atum_private.brain_embedding_results result "
                "join atum_private.brain_embedding_operations operation on operation.id=result.operation_id "
                f"where operation.owner={sql_literal(OWNER_LEGACY)}::uuid "
                "and operation.operation_key='legacy-query'))"
            )
        )
        check(
            before_0264 == {"query": 1, "index": 1}
            and after_0264
            == {
                "query": 0,
                "index": 1,
                "operations": 2,
                "holds": 2,
                "state": "settled",
                "charged": 40500,
                "results": 1,
            },
            "0264 removes legacy query-only claims and preserves index dedupe plus settled cost/result evidence",
        )
        meter.service(
            f"select atum_private.brain_memory_control({sql_literal(OWNER_LEGACY)}::uuid,'off')"
        )
        if (
            meter.admin(
                "select exists(select 1 from pg_available_extensions where name='plpgsql_check')"
            )
            == "t"
        ):
            try:
                run(
                    "supabase",
                    "db",
                    "lint",
                    "--db-url",
                    f"{dsn}?sslmode=disable",
                    "--schema",
                    "atum_private,ledger",
                    "--level",
                    "error",
                    "--fail-on",
                    "error",
                )
            except subprocess.CalledProcessError as exc:
                raise RuntimeError(
                    f"Supabase database lint failed:\n{exc.stdout}\n{exc.stderr}"
                ) from exc
            check(True, "Supabase database lint reports no schema/function error")
        else:
            print(
                "boundary - Supabase db lint unavailable: disposable PG17 has no plpgsql_check"
            )
        await proof(meter, dsn)

        rollback = subprocess.run(
            [
                str(PG_BIN / "psql"),
                dsn,
                "-X",
                "-v",
                "ON_ERROR_STOP=1",
                "-f",
                str(
                    ROOT
                    / "supabase"
                    / "rollbacks"
                    / "0262_brain_embedding_meter.down.sql"
                ),
            ],
            text=True,
            capture_output=True,
        )
        check(
            rollback.returncode != 0
            and "0262 rollback refused: durable embedding authority/evidence exists"
            in rollback.stderr,
            "rollback refuses to erase durable embedding authority or financial evidence",
        )
        print(
            f"PASS {checks} checks; fake HTTP only, no paid API, shared DB, deploy or secret"
        )
    finally:
        if started:
            subprocess.run(
                [str(PG_BIN / "pg_ctl"), "-D", str(data), "-m", "fast", "-w", "stop"],
                text=True,
                capture_output=True,
                timeout=30,
            )
        shutil.rmtree(root, ignore_errors=True)


if __name__ == "__main__":
    asyncio.run(main())
