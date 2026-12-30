"""Regression and efficiency proofs for the Gateway 10x Wave (GW-01 through GW-06)."""

from __future__ import annotations

import asyncio
from contextlib import contextmanager, nullcontext
from dataclasses import asdict, replace
from decimal import Decimal
import json
from pathlib import Path
import shutil
import threading
from types import SimpleNamespace
from unittest.mock import Mock, patch

import httpx
import pytest
from fastapi import FastAPI
from fastapi.testclient import TestClient

from atum_gateway import (
    auth,
    chat_key_policy,
    embeddings,
    guest_authority,
    guest_dispatch,
    hooks,
    http_client,
    ledger as ledger_module,
    model_key,
    settings as settings_module,
    store,
    systemone,
    usage_billing as billing,
)
from atum_gateway.pricing import Rates
from atum_gateway.settlement import MICRO, State, money


KEY_A = "a" * 64
OWNER = "05440000-0000-4000-8000-0000000000a1"
AGENT = "05440000-0000-4000-8000-0000000000a2"
CONTACT = "05440000-0000-4000-8000-0000000000a3"
COMPUTER = "05440000-0000-4000-8000-0000000000a4"
INCARNATION = "05440000-0000-4000-8000-0000000000a5"


class _Cursor:
    def __init__(self, rows):
        self._rows = rows

    def fetchone(self):
        return self._rows[0] if self._rows else None

    def fetchall(self):
        return self._rows


class _BillingConn:
    """Fake psycopg connection tracking exact SQL statements and simulating a live DB."""

    def __init__(self, state: State, *, cacheable: bool = True, has_0522: bool = True, has_0632: bool = True,
                 active_runtime: bool = True, pending_outbox: bool = False):
        self.state_doc = asdict(state)
        self.state = state
        self.has_0522 = has_0522
        self.has_0632 = has_0632
        self.active_runtime = active_runtime
        self.pending_outbox = pending_outbox
        self.queries: list[str] = []
        self.info = SimpleNamespace(backend_pid=4242) if cacheable else None
        self.raise_undefined_on_obs = False
        self.raise_undefined_on_counter = False

    def transaction(self):
        return nullcontext()

    def execute(self, sql, params=()):
        self.queries.append(sql)
        if "pg_advisory_lock(" in sql or "pg_advisory_unlock(" in sql:
            return _Cursor([(None,)])
        if "hermes_wallet_lock" in sql:
            return _Cursor([(self.state.payer, AGENT, self.state.audience_type, self.state.audience_scope_id, self.state.wallet)])
        if "for update of k" in sql:
            ceiling = 1_000_000 if self.state.audience_type in ("guest", "stranger_pool", "company") else None
            return _Cursor([(self.state_doc, self.state.purpose, False, None, self.state.clock or 100, [], [], ceiling)])
        if "pg_attribute" in sql and "filter" in sql:
            return _Cursor([(self.has_0522, self.has_0632)])
        if "pg_attribute" in sql and "counter_state" in sql:
            return _Cursor([(self.has_0632,)])
        if "pg_attribute" in sql:
            return _Cursor([(self.has_0522,)])
        if "set observed_micro_usd" in sql:
            if self.raise_undefined_on_obs:
                exc = RuntimeError("column observed_micro_usd does not exist")
                exc.sqlstate = "42703"
                raise exc
            return _Cursor([])
        if "set counter_state" in sql:
            if self.raise_undefined_on_counter:
                exc = RuntimeError("column counter_state does not exist")
                exc.sqlstate = "42703"
                raise exc
            return _Cursor([])
        if "update atum_private.hermes_usage_keys set state=" in sql:
            self.state_doc = json.loads(params[0])
            return _Cursor([])
        if "revision>delivered" in sql:
            return _Cursor([(self.pending_outbox,)])
        if "select revision from atum_private.hermes_cap_outbox" in sql:
            return _Cursor([(1,)])
        if "update atum_private.hermes_cap_outbox" in sql:
            return _Cursor([])
        if "hermes_wallet_notice" in sql:
            return _Cursor([(None,)])
        if "from atum_private.agent_runtime" in sql:
            return _Cursor([(self.active_runtime,)])
        if "delete from atum_private.hermes_key_writes" in sql:
            return _Cursor([])
        if "hermes.write_budget" in sql:
            return _Cursor([(None,)])
        if "hermes_key_writes" in sql and "count(*)" in sql:
            return _Cursor([(0,)])
        if "to_regclass('atum_private.hermes_provision_writes')" in sql:
            return _Cursor([(True,)])
        if "hermes_provision_writes" in sql:
            return _Cursor([(0,)])
        if "usage_overruns" in sql and "sum(" in sql:
            return _Cursor([(0,)])
        if "usage_overruns" in sql and "exists(" in sql:
            return _Cursor([(False,)])
        if "insert into atum_private.hermes_key_writes" in sql:
            return _Cursor([])
        if "usage_model" in sql:
            return _Cursor([(True,)])
        if "ledger.charge" in sql:
            return _Cursor([("op-1",)])
        if "update atum_private.hermes_usage_keys set last_usage_at" in sql:
            return _Cursor([])
        if "insert into atum_private.hermes_usage_receipts" in sql:
            return _Cursor([])
        raise AssertionError(f"unexpected SQL: {sql}")


# ---------------------------------------------------------------------------
# GW-01: usage_billing.py SQL round-trip reduction & lock contention fix
# ---------------------------------------------------------------------------


def test_gw01_load_consolidates_to_two_queries_and_single_wallet_lock():
    for audience in ("owner", "guest", "stranger_pool", "company"):
        scope = AGENT if audience == "stranger_pool" else CONTACT if audience == "guest" else OWNER
        state = State(OWNER, audience, scope, KEY_A, money(10 * MICRO), applied_limit=2 * MICRO, applied_rev=0, clock=100)
        conn = _BillingConn(state)
        loaded = billing.load(conn, KEY_A)
        assert len(conn.queries) == 2, f"{audience}: expected 2 queries, got {len(conn.queries)}"
        assert sum("hermes_wallet_lock" in q for q in conn.queries) == 1
        assert conn.queries[0].index("atum.answering") < conn.queries[0].index("hermes_wallet_lock")
        assert "for update of k" in conn.queries[1]
        assert loaded.wallet == money(10 * MICRO)
        assert loaded.clock == 100


def test_gw01_drain_noop_skips_write_budget_lock_and_aggregate_scans():
    # Already-synced key: target == applied_limit == $2 -> no-op drain.
    synced = State(OWNER, "owner", OWNER, KEY_A, money(10 * MICRO),
                   applied_limit=2 * MICRO, applied_rev=0, desired_rev=0, clock=100)
    conn = _BillingConn(synced)
    provider = Mock()
    assert billing.drain(conn, KEY_A, provider, at=100) is None
    assert not any("hermes.write_budget" in q for q in conn.queries)
    assert not any("delete from atum_private.hermes_key_writes" in q for q in conn.queries)
    assert not any("usage_overruns" in q and "sum(" in q for q in conn.queries)
    assert not any("from atum_private.agent_runtime" in q for q in conn.queries)
    provider.write.assert_not_called()

    # Key needing a raise MUST acquire hermes.write_budget and write.
    needs_raise = State(OWNER, "owner", OWNER, KEY_A, money(10 * MICRO),
                        applied_limit=0, applied_rev=-1, desired_rev=1, clock=100)
    conn2 = _BillingConn(needs_raise)
    provider2 = Mock()
    provider2.write.return_value = {"hash": KEY_A, "limit": "2", "disabled": False}
    req = billing.drain(conn2, KEY_A, provider2, at=100)
    assert req is not None and req["limit_micro_usd"] == 2 * MICRO
    assert any("hermes.write_budget" in q for q in conn2.queries)
    provider2.write.assert_called_once_with(KEY_A, 2 * MICRO, False)


def test_gw01_tick_query_count_reduction_and_cached_schema_probes():
    synced = State(OWNER, "owner", OWNER, KEY_A, money(10 * MICRO),
                   gateway=2000 * MICRO, applied_limit=2 * MICRO, applied_rev=0, desired_rev=0, clock=100)
    conn = _BillingConn(synced, cacheable=True)
    provider = Mock()
    provider.read.return_value = {"hash": KEY_A, "usage": "0.01", "limit": "2", "disabled": False}

    audit1 = billing.tick(conn, KEY_A, provider, at=100)
    assert audit1["event"] == "poll"
    tick1_queries = list(conn.queries)
    # Previously ~95 queries/tick; consolidated must stay <= 16 queries.
    assert len(tick1_queries) <= 16, f"expected <=16 queries on tick 1, got {len(tick1_queries)}: {tick1_queries}"
    assert not any("hermes.write_budget" in q for q in tick1_queries)
    assert not any("hermes_consumer_holds" in q for q in tick1_queries)
    assert not any("guest_key_months" in q for q in tick1_queries)
    assert sum("pg_attribute" in q for q in tick1_queries) == 1

    # Tick 2 on the same connection reuses cached schema capabilities (0 pg_attribute probes).
    conn.queries.clear()
    audit2 = billing.tick(conn, KEY_A, provider, at=115)
    assert audit2["event"] == "poll"
    assert sum("pg_attribute" in q for q in conn.queries) == 0
    assert len(conn.queries) <= 15


def test_gw01_schema_cache_invalidates_on_live_column_rollback_and_caches_pg_proc():
    state = State(OWNER, "owner", OWNER, KEY_A, money(10 * MICRO), applied_limit=2 * MICRO, applied_rev=0, clock=100)
    conn = _BillingConn(state, cacheable=True)
    billing.record_observation(conn, KEY_A, "0.05", state)
    assert sum("pg_attribute" in q for q in conn.queries) == 1

    # Simulate live rollback of 0632 counter_state column: fails with 42703 inside savepoint,
    # invalidates cache, and does not fail the tick.
    conn.queries.clear()
    conn.raise_undefined_on_counter = True
    billing.record_observation(conn, KEY_A, "0.06", state)
    assert sum("pg_attribute" in q for q in conn.queries) == 0

    # Subsequent settlement() calls cache usage_model pg_proc probe per connection.
    conn.queries.clear()
    billing.settlement(conn, KEY_A, "0.10", at=100)
    billing.settlement(conn, KEY_A, "0.10", at=101)
    assert sum("pg_proc" in q for q in conn.queries) == 1


def test_gw01_consolidated_load_and_tick_sql_on_real_pg17():
    """Execute the consolidated 2-query load(), cached pg_attribute probe, and no-op drain/tick
    against a real PostgreSQL 17 cluster to verify SQL syntax, answering lock order, and jsonb_agg."""
    psycopg = pytest.importorskip("psycopg")
    import os
    import subprocess
    import tempfile

    pg = Path("/opt/homebrew/opt/postgresql@17/bin")
    if not (pg / "initdb").exists():
        found = shutil.which("initdb")
        pg = Path(found).parent if found else pg
    if not (pg / "initdb").exists():
        pytest.skip("PostgreSQL 17 binaries required")

    env = {**os.environ, "LC_ALL": "en_US.UTF-8"}
    with tempfile.TemporaryDirectory(prefix="atum-gw01-pg17-", dir="/tmp") as tmp_dir:
        base = Path(tmp_dir)
        data_dir = base / "pgdata"
        subprocess.run(
            [str(pg / "initdb"), "-D", str(data_dir), "-U", "postgres", "-A", "trust", "--no-locale", "-E", "UTF8"],
            check=True, capture_output=True, env=env,
        )
        subprocess.run(
            [str(pg / "pg_ctl"), "-D", str(data_dir), "-l", str(base / "pg.log"),
             "-o", f"-h '' -k {base} -p 55497", "-w", "start"],
            check=True, capture_output=True, env=env,
        )
        try:
            dsn = f"postgresql://postgres@/postgres?host={base}&port=55497"
            with psycopg.connect(dsn, **billing.BILLING_CONNECTION) as conn:
                conn.execute("""
                    create schema atum;
                    create schema atum_private;
                    create schema ledger;
                    create table atum_private.hermes_usage_keys (
                        key_hash text primary key,
                        payer uuid not null,
                        agent uuid not null,
                        audience_type text not null,
                        audience_scope_id uuid not null,
                        purpose text not null default 'chat',
                        state jsonb not null,
                        retired_at timestamptz,
                        last_polled_at timestamptz,
                        observed_micro_usd bigint,
                        observed_at timestamptz,
                        counter_state text
                    );
                    create table atum_private.hermes_payer_stops (payer uuid primary key, reason text not null);
                    create table atum_private.usage_overruns (
                        id bigserial primary key,
                        key_hash text not null,
                        payer uuid not null,
                        micro_protons bigint not null,
                        created_at timestamptz not null default clock_timestamp()
                    );
                    create table atum_private.hermes_cap_outbox (
                        key_hash text primary key,
                        revision bigint not null default 1,
                        delivered bigint not null default 1
                    );
                    create function atum_private.hermes_wallet_lock(p_payer uuid) returns bigint
                    language plpgsql as $$
                    begin
                        if not exists (select from pg_locks where pid=pg_backend_pid()
                            and locktype='advisory' and mode='ShareLock' and granted) then
                            raise exception 'answering lock missing before wallet';
                        end if;
                        return 405000000000::bigint;
                    end $$;
                    create function atum_private.video_funding_current(p_payer uuid) returns boolean
                    language sql as $$ select false $$;
                    create function atum.hermes_wallet_notice(p_key text, p_flag boolean) returns text
                    language sql as $$ select null::text $$;
                """)
                initial = State(OWNER, "owner", OWNER, KEY_A, money(10 * MICRO),
                                gateway=2000 * MICRO, applied_limit=2 * MICRO, applied_rev=0, desired_rev=0, clock=100)
                sibling = State(OWNER, "owner", OWNER, "b" * 64, 0, applied_limit=500_000, applied_rev=0)
                conn.execute(
                    "insert into atum_private.hermes_usage_keys(key_hash,payer,agent,audience_type,audience_scope_id,purpose,state) values(%s,%s,%s,%s,%s,%s,%s::jsonb)",
                    (KEY_A, OWNER, AGENT, "owner", OWNER, "chat", json.dumps(asdict(initial))),
                )
                conn.execute(
                    "insert into atum_private.hermes_usage_keys(key_hash,payer,agent,audience_type,audience_scope_id,purpose,state) values(%s,%s,%s,%s,%s,%s,%s::jsonb)",
                    ("b" * 64, OWNER, AGENT, "owner", OWNER, "video", json.dumps(asdict(sibling))),
                )
                conn.execute("insert into atum_private.hermes_cap_outbox(key_hash,revision,delivered) values(%s,1,1)", (KEY_A,))
                conn.execute(
                    "insert into atum_private.usage_overruns(key_hash,payer,micro_protons) values(%s,%s,%s)",
                    (KEY_A, OWNER, 1000),
                )

                with conn.transaction():
                    loaded = billing.load(conn, KEY_A)
                # Wallet subtracts sibling outstanding headroom ($0.50 = 20,250,000,000 micro-protons).
                assert loaded.wallet == 405_000_000_000 - money(500_000)
                assert len(loaded.losses) == 1 and loaded.losses[0].micro_protons == 1000
                assert loaded.clock > 0

                # Full tick on real PG17 with cached schema probes & no-op drain (no hermes_key_writes table needed!).
                provider = Mock()
                provider.read.return_value = {"hash": KEY_A, "usage": "0.01", "limit": "1.5", "disabled": False}
                # Another writer commits a lower while the prefetched read is
                # outstanding. State is idle again by the time tick acquires the lock.
                [(key, old_version)] = billing.due_keys(conn)
                assert key == KEY_A
                stale = (old_version, billing.time.monotonic(), {**provider.read.return_value, "limit": "2"})
                with psycopg.connect(dsn, **billing.BILLING_CONNECTION) as writer:
                    writer.execute(
                        "update atum_private.hermes_usage_keys set state=jsonb_set(state,'{applied_limit}','1500000'::jsonb) where key_hash=%s",
                        (KEY_A,),
                    )
                audit = billing.tick(conn, KEY_A, provider, _prefetched_read=stale)
                provider.read.assert_called_once_with(KEY_A)
                assert audit["event"] == "poll"
                row = conn.execute(
                    "select observed_micro_usd, counter_state from atum_private.hermes_usage_keys where key_hash=%s",
                    (KEY_A,),
                ).fetchone()
                assert row == (10_000, "verified")
                # Confirm schema capability probe was cached on this real psycopg.Connection.
                assert billing._SCHEMA_CACHE.get(conn, {}).get("observation_supported") is True
                assert billing._SCHEMA_CACHE.get(conn, {}).get("counter_evidence_supported") is True
        finally:
            subprocess.run([str(pg / "pg_ctl"), "-D", str(data_dir), "-m", "immediate", "stop"],
                           capture_output=True, env=env)


def test_gw01_model_allowlist_cached_by_mtime_and_size(tmp_path):
    src = Path(__file__).resolve().parents[1]
    for name in ("atum-models.yaml", "config.yaml", "managed-media-policy.json"):
        shutil.copy2(src / name, tmp_path / name)
    billing._MODEL_ALLOWLIST_CACHE.clear()
    import yaml

    with patch.object(yaml, "safe_load", wraps=yaml.safe_load) as load_yaml:
        first = billing.model_allowlist(tmp_path)
        assert load_yaml.call_count == 2
        second = billing.model_allowlist(tmp_path)
        assert load_yaml.call_count == 2  # Cache hit: zero YAML re-parses.
        assert first == second and first is not second  # Independent list copy.

        # Mutating file size/mtime invalidates cache immediately.
        policy_path = tmp_path / "managed-media-policy.json"
        policy_path.write_text(policy_path.read_text() + "\n  \n")
        third = billing.model_allowlist(tmp_path)
        assert load_yaml.call_count == 4
        assert third == first


# ---------------------------------------------------------------------------
# GW-02: Persistent httpx.Client in OpenRouterManagement & resilient DB conns
# ---------------------------------------------------------------------------


def test_gw02_openrouter_management_uses_persistent_httpx_client_no_redirects():
    seen: list[tuple[str, str, bytes, str]] = []

    def handler(request: httpx.Request) -> httpx.Response:
        seen.append((request.method, str(request.url), request.content, request.headers.get("authorization", "")))
        if request.url.path.endswith("/redirect"):
            return httpx.Response(302, headers={"Location": "https://evil.example/steal"})
        if request.method == "GET" and request.url.path.endswith(KEY_A):
            return httpx.Response(200, content=b'{"data":{"hash":"' + KEY_A.encode() + b'","usage":0.000000123,"limit":2.0,"disabled":false}}')
        if request.method == "PATCH":
            return httpx.Response(200, content=b'{"data":{"hash":"' + KEY_A.encode() + b'","limit":1.25,"disabled":false}}')
        return httpx.Response(200, content=b'{"data":[]}')

    transport = httpx.MockTransport(handler)
    client = httpx.Client(transport=transport, follow_redirects=False, timeout=20.0)
    with billing.OpenRouterManagement("mgmt-secret", client=client) as mgmt:
        read_data = mgmt.read(KEY_A)
        assert read_data["usage"] == Decimal("0.000000123")
        patched = mgmt.write(KEY_A, 1_250_000, False)
        assert patched["limit"] == Decimal("1.25")
        mgmt.request("GET", "guardrails")
        with pytest.raises(httpx.HTTPStatusError):
            mgmt.request("GET", "redirect")

    assert len(seen) == 4
    assert seen[0][0] == "GET" and seen[0][3] == "Bearer mgmt-secret"
    assert seen[1][0] == "PATCH" and seen[1][2] == b'{"limit":1.25,"limit_reset":null,"disabled":false}'
    client.close()

    # Default constructor owns a persistent httpx.Client(follow_redirects=False, timeout=20.0) and closes cleanly.
    with billing.OpenRouterManagement("mgmt-secret") as owned:
        assert isinstance(owned._client, httpx.Client)
        assert owned._client.follow_redirects is False
        assert owned._client.timeout.read == 20.0
        inner = owned._client
    assert inner.is_closed

    # retire(reason='account_deleted') handles httpx.HTTPStatusError 404 identically to urllib HTTPError 404.
    conn = Mock()
    conn.transaction.return_value = nullcontext()
    retired_state = replace(State(OWNER, "owner", OWNER, KEY_A, 0), final=True, provider_disabled=True)
    provider = Mock()
    req = httpx.Request("GET", "https://openrouter.ai/api/v1/keys/" + KEY_A)
    provider.read.side_effect = httpx.HTTPStatusError("404", request=req, response=httpx.Response(404, request=req))
    with patch.object(billing, "locked", return_value=nullcontext()), patch.object(billing, "load", return_value=retired_state):
        billing.retire(conn, KEY_A, provider, reason="account_deleted")
    assert "account_deletion_verified_at" in conn.execute.call_args.args[0]


def test_gw02_billing_connection_kwargs_and_attestation_loop_reuse_and_reconnect():
    assert billing.BILLING_CONNECTION["autocommit"] is True
    assert billing.BILLING_CONNECTION["connect_timeout"] == 10
    assert (billing.BILLING_CONNECTION["keepalives"], billing.BILLING_CONNECTION["keepalives_idle"]) == (1, 30)
    assert (billing.BILLING_CONNECTION["keepalives_interval"], billing.BILLING_CONNECTION["keepalives_count"]) == (10, 3)
    assert "statement_timeout=" in billing.BILLING_CONNECTION["options"]

    class FakeConn:
        def __init__(self, idx):
            self.idx = idx
            self.closed = False
            self.broken = False

        def close(self):
            self.closed = True

    created: list[FakeConn] = []
    sweeps: list[int] = []

    def fake_connect(dsn, **kwargs):
        assert kwargs == billing.BILLING_CONNECTION
        c = FakeConn(len(created) + 1)
        created.append(c)
        return c

    class StopAfterThree:
        def __init__(self):
            self.n = 0

        def is_set(self):
            return self.n >= 3

        def wait(self, _seconds):
            self.n += 1

    def fake_configured_sweep(conn, provider, directory):
        sweeps.append(conn.idx)
        if len(sweeps) == 2:
            conn.broken = True  # Simulate mid-loop connection drop after sweep 2.

    with patch("psycopg.connect", side_effect=fake_connect), \
         patch.object(chat_key_policy, "configured_sweep", side_effect=fake_configured_sweep):
        chat_key_policy.attestation_loop("postgresql://unused", Mock(), "/tmp", StopAfterThree())

    # Sweeps 1 & 2 reused connection #1; sweep 3 reconnected with connection #2; both closed cleanly.
    assert sweeps == [1, 1, 2]
    assert len(created) == 2
    assert all(c.closed for c in created)


def test_gw02_chat_key_policy_sweep_and_attest_eliminate_n_plus_1_and_wallet_locks():
    queries: list[str] = []

    class FakeConn:
        def transaction(self):
            return nullcontext()

        def execute(self, sql, params=()):
            queries.append(sql)
            if "to_regclass" in sql:
                return _Cursor([(True,)])
            if "select key_hash, audience_type, guest_model" in sql:
                return _Cursor([(KEY_A, "owner", None), ("b" * 64, "guest", "openai/gpt-6-luna")])
            if "select purpose, coalesce((state->>'final')" in sql:
                return _Cursor([("chat", False)])
            if "insert into atum_private.chat_key_policy_attestations" in sql:
                return _Cursor([(0,)])
            raise AssertionError(f"unexpected SQL: {sql}")

    with patch.object(billing, "locked", return_value=nullcontext()), \
         patch.object(chat_key_policy, "assignments", return_value=[]), \
         patch.object(chat_key_policy, "observation", return_value=("ok", "d" * 64)):
        chat_key_policy.sweep(FakeConn(), Mock(), ["openai/gpt-6-luna"])

    # Zero N+1 guest_model lookups, zero hermes_wallet_lock calls on healthy keys!
    assert not any("select guest_model from" in q for q in queries)
    assert not any("hermes_wallet_lock" in q for q in queries)


# ---------------------------------------------------------------------------
# GW-03: settings.ledger() init lock, timeouts, and lifespan shutdown close
# ---------------------------------------------------------------------------


async def test_gw03_concurrent_ledger_init_opens_once_and_lifespan_closes_resources(monkeypatch, tmp_path):
    models = tmp_path / "models.yaml"
    models.write_text("binh-minh:\n  input_usd_per_mtok: '0.30'\n  output_usd_per_mtok: '2.50'\n  max_output_tokens: 4096\n")
    monkeypatch.setenv("ATUM_LEDGER_DSN", "postgresql://unused")
    monkeypatch.setenv("ATUM_MODELS_FILE", str(models))
    settings_module.settings.cache_clear()
    await settings_module.close_ledger()

    created: list[object] = []

    class SlowLedger:
        def __init__(self, dsn):
            self.dsn = dsn
            self.opened = 0
            self.closed = 0
            created.append(self)

        async def open(self):
            await asyncio.sleep(0.02)
            self.opened += 1

        async def close(self):
            self.closed += 1

    monkeypatch.setattr(settings_module, "Ledger", SlowLedger)
    try:
        results = await asyncio.gather(*(settings_module.ledger() for _ in range(16)))
        assert len(created) == 1
        assert created[0].opened == 1
        assert all(item is created[0] for item in results)

        # Verify Ledger pool timeout & statement_timeout defaults.
        real_ledger = ledger_module.Ledger("host=127.0.0.1 dbname=unused")
        assert real_ledger._pool.timeout == 5.0
        assert "statement_timeout=" in ledger_module.CONNECTION["options"]
        assert real_ledger._pool.kwargs == ledger_module.CONNECTION
    finally:
        await settings_module.close_ledger()
        settings_module.settings.cache_clear()

    assert created[0].closed == 1


def test_gw03_lifespan_shutdown_closes_ledger_and_shared_http_client(monkeypatch, tmp_path):
    models = tmp_path / "models.yaml"
    models.write_text("binh-minh:\n  input_usd_per_mtok: '0.30'\n  output_usd_per_mtok: '2.50'\n  max_output_tokens: 4096\n")
    monkeypatch.setenv("ATUM_LEDGER_DSN", "postgresql://unused")
    monkeypatch.setenv("ATUM_MODELS_FILE", str(models))
    settings_module.settings.cache_clear()

    closed = {"ledger": 0}

    class FakeLedger:
        def __init__(self, dsn):
            pass

        async def open(self):
            pass

        async def close(self):
            closed["ledger"] += 1

    monkeypatch.setattr(settings_module, "Ledger", FakeLedger)
    captured_http: list[httpx.AsyncClient] = []
    app = FastAPI()
    settings_module.install_shutdown_handler(app)

    @app.get("/warm")
    async def warm():
        await settings_module.ledger()
        async with http_client.borrowed_async_client(timeout=10) as client:
            captured_http.append(client)
        return {"ok": True}

    try:
        with TestClient(app) as client:
            assert client.get("/warm").status_code == 200
            assert len(captured_http) == 1 and not captured_http[0].is_closed
        assert closed["ledger"] == 1
        assert captured_http[0].is_closed
        assert captured_http[0] not in http_client._clients.values()
    finally:
        settings_module.settings.cache_clear()


# ---------------------------------------------------------------------------
# GW-04: Shared pooled httpx.AsyncClient across all 5 hot-path sites
# ---------------------------------------------------------------------------


async def test_gw04_shared_httpx_async_client_reused_across_all_five_sites(monkeypatch):
    await http_client.close_async_client()
    seen_clients: list[tuple[str, int]] = []

    async def fake_get(self, url, *args, **kwargs):
        seen_clients.append((str(url), id(self)))
        if "matrix/v1/me" in str(url):
            return httpx.Response(200, json={"principal": OWNER})
        return httpx.Response(200, json={"data": {"total_cost": 0.001, "native_tokens_prompt": 5, "native_tokens_completion": 5}})

    @contextmanager
    def _dummy_cm(resp):
        yield resp

    class _AsyncResp:
        def __init__(self, payload: bytes, headers: dict[str, str]):
            self.status_code = 200
            self.headers = headers
            self._payload = payload

        async def __aenter__(self):
            return self

        async def __aexit__(self, *exc):
            return False

        async def aiter_bytes(self):
            yield self._payload

    def fake_stream(self, method, url, *args, **kwargs):
        seen_clients.append((str(url), id(self)))
        if "/atum-store/tasks" in str(url):
            return _AsyncResp(b'{"taskId":"t","prefix":"ok","revision":"' + b"a" * 64 + b'"}', {"content-type": "application/json"})
        if "systemone" in str(url):
            return _AsyncResp(b'{"model":"typesafe/jev-1.13-20260917","answers":{}}', {"content-type": "application/json"})
        return _AsyncResp(b'{"object":"list","data":[]}', {"content-type": "application/json"})

    monkeypatch.setattr(httpx.AsyncClient, "get", fake_get)
    monkeypatch.setattr(httpx.AsyncClient, "stream", fake_stream)
    monkeypatch.setattr(auth, "settings", lambda: SimpleNamespace(platform_me_url="https://platform.test/api/matrix/v1/me"))
    monkeypatch.setenv("OPENROUTER_API_KEY", "sk-or-test-key-" + "x" * 32)
    auth._cache.clear()

    try:
        # 1. auth.resolve_principal
        assert await auth.resolve_principal("tok-1", fresh=True) == OWNER
        # 2. store._request
        await store._request("https://store.test", "k" * 32, OWNER, AGENT, "/atum-store/tasks/resolve", {"a": 1})
        # 3. hooks.generation_bill
        assert await hooks.generation_bill("gen-abcdefgh12345678") is not None
        # 4. systemone._request_openrouter
        await systemone._request_openrouter({"state": {}, "questions": {}}, "sk-or-key")
        # 5. embeddings._request_openrouter
        parsed = embeddings.parse_request(json.dumps({"model": embeddings.MODEL, "input": "hello"}).encode())
        await embeddings._request_openrouter(parsed, "sk-or-key")

        assert len(seen_clients) == 5
        client_ids = {cid for _, cid in seen_clients}
        assert len(client_ids) == 1, f"expected 1 shared httpx.AsyncClient across all 5 sites, got {client_ids}"
        shared = http_client._clients[asyncio.get_running_loop()]
        assert not shared.is_closed
        assert shared.follow_redirects is False
    finally:
        await http_client.close_async_client()

    assert asyncio.get_running_loop() not in http_client._clients


# ---------------------------------------------------------------------------
# GW-05: guest_dispatch & guest_authority single-checkout proof (1-conn pool)
# ---------------------------------------------------------------------------


def test_gw05_single_checkout_zero_deadlock_on_one_connection_pool(monkeypatch):
    monkeypatch.setenv("ATUM_PEER_BOT_MODEL", "openai/gpt-6-luna")

    class OneConnPool:
        """Strict 1-slot pool: any nested simultaneous checkout immediately fails."""

        def __init__(self, handler):
            self.handler = handler
            self.in_use = 0
            self.max_concurrent = 0
            self.total_checkouts = 0

        @contextmanager
        def connect(self):
            if self.in_use >= 1:
                raise AssertionError("nested simultaneous DB checkout deadlock on 1-connection pool!")
            self.in_use += 1
            self.total_checkouts += 1
            self.max_concurrent = max(self.max_concurrent, self.in_use)
            try:
                yield self
            finally:
                self.in_use -= 1

        def transaction(self):
            return nullcontext()

        def execute(self, sql, params=()):
            return self.handler(sql, params)

    custody = Mock()
    custody.open.return_value = "sk-or-decrypted-key"
    headers = {"authorization": "Bearer host-secret"}

    # 1) Guest DM reserve + progress through guest_dispatch on a 1-connection pool.
    def guest_sql(sql, params):
        if "host_model_key_check" in sql:
            return _Cursor([(True,)])
        if "guest_contact_lock_for_turn" in sql:
            return _Cursor([(CONTACT, 1)])
        if "select key_hash,sealed_key,guest_model" in sql:
            return _Cursor([(KEY_A, "sealed", "openai/gpt-6-luna")])
        if "guest_usage_ceiling" in sql and "from atum_private.hermes_usage_keys" in sql:
            return _Cursor([({"applied_limit": 500_000, "settled": 0}, 500_000)])
        if "guest_usage_ceiling" in sql:
            return _Cursor([(500_000,)])
        if "hermes_usage_keys" in sql and "for share" in sql:
            return _Cursor([({"applied_limit": 500_000, "settled": 0},)])
        if "insert into atum_private.guest_events" in sql:
            return _Cursor([("$e1",)])
        if "select state,result,publication,lease_until" in sql:
            return _Cursor([("reserved", None, None, False)])
        if "select state,result,publication" in sql:
            return _Cursor([("reserved", None, None)])
        if "select state from atum_private.guest_events" in sql:
            return _Cursor([("reserved",)])
        if "select exists(select 1 from atum_private.guest_contacts" in sql:
            return _Cursor([(True,)])
        if "update atum_private.guest_events" in sql:
            return _Cursor([])
        raise AssertionError(f"unexpected guest SQL: {sql}")

    pool = OneConnPool(guest_sql)
    guest_proof = {"private": True, "sender": "@guest:test", "members": ["@guest:test", "@bot:test"], "invited": []}
    reserve_body = {
        "owner": OWNER, "agent": AGENT, "computer": COMPUTER, "incarnation": INCARNATION, "generation": 1,
        "phase": "reserve",
        "payload": {"room": "!g:test", "sender": "@guest:test", "event": "$e1", "assistant": "@bot:test", "proof": guest_proof},
    }
    grant = asyncio.run(guest_dispatch.dispatch(pool.connect, custody, headers, reserve_body))
    assert grant["contact"] == CONTACT and grant["key"] == "sk-or-decrypted-key"
    assert pool.max_concurrent == 1 and pool.total_checkouts == 1

    # Progress (running) also uses exactly 1 checkout (combines host_check + current + update + trailing host_check).
    pool.total_checkouts = 0
    progress_body = {**reserve_body, "phase": "running", "payload": {**reserve_body["payload"], "grant": grant}}
    prog = asyncio.run(guest_dispatch.dispatch(pool.connect, custody, headers, progress_body))
    assert prog["state"] == "running"
    assert pool.max_concurrent == 1 and pool.total_checkouts == 1

    # 2) Stranger DM fallback (guest_contact returns None -> stranger_turn_admit -> enroll stranger_pool) on 1-conn pool.
    def stranger_sql(sql, params):
        if "host_model_key_check" in sql:
            return _Cursor([(True,)])
        if "guest_contact_lock_for_turn" in sql:
            return _Cursor([])
        if "stranger_turn_admit" in sql:
            return _Cursor([({"mode": "stranger", "status": "admitted", "session": "s1", "revision": 1,
                              "room": "!s:test", "event": "$s1", "sender": "@vis:test", "state": "reserved"},)])
        if "select key_hash,sealed_key,guest_model" in sql:
            return _Cursor([(KEY_A, "sealed-s", "openai/gpt-6-luna")])
        if "stranger_usage_ceiling" in sql:
            return _Cursor([(500_000,)])
        if "hermes_usage_keys" in sql and "for share" in sql:
            return _Cursor([({"applied_limit": 500_000, "settled": 0},)])
        raise AssertionError(f"unexpected stranger SQL: {sql}")

    spool = OneConnPool(stranger_sql)
    stranger_proof = {"private": True, "sender": "@vis:test", "members": ["@vis:test", "@bot:test"], "invited": []}
    s_body = {
        "owner": OWNER, "agent": AGENT, "computer": COMPUTER, "incarnation": INCARNATION, "generation": 1,
        "phase": "reserve",
        "payload": {"room": "!s:test", "sender": "@vis:test", "event": "$s1", "assistant": "@bot:test",
                    "proof": stranger_proof, "public_bio_enforced": True},
    }
    s_grant = asyncio.run(guest_dispatch.dispatch(spool.connect, custody, headers, s_body))
    assert s_grant["mode"] == "stranger" and s_grant["key"] == "sk-or-decrypted-key"
    assert spool.max_concurrent == 1 and spool.total_checkouts == 1

    # 3) Direct GuestAuthority.progress() (outside dispatch) combines current() + update into 1 checkout.
    direct_pool = OneConnPool(guest_sql)

    async def verify_guest(room, event):
        return guest_proof

    authority = guest_authority.GuestAuthority(
        direct_pool.connect, verify_guest, None, owner=OWNER, agent=AGENT, assistant_mxid="@bot:test",
    )
    res = asyncio.run(authority.progress(grant, "running"))
    assert res["state"] == "running"
    assert direct_pool.max_concurrent == 1 and direct_pool.total_checkouts == 1


def test_gw05_model_key_app_serves_four_concurrent_guest_requests_without_half_pool_throttle():
    barrier = threading.Barrier(4, timeout=3.0)

    async def barrier_dispatch(connect, custody, headers, body):
        barrier.wait()
        return {"ok": True}

    app = model_key.application("unused", Mock(), connect=nullcontext)
    hdrs = {"x-atum-host-bridge-contract": model_key.VERSION}
    from concurrent.futures import ThreadPoolExecutor

    with patch("atum_gateway.guest_dispatch.dispatch", side_effect=barrier_dispatch), \
         TestClient(app) as client, ThreadPoolExecutor(max_workers=4) as executor:
        futures = [executor.submit(client.post, "/v1/runtime/guest", headers=hdrs, json={}) for _ in range(4)]
        statuses = [f.result(timeout=5).status_code for f in futures]
    assert statuses == [200, 200, 200, 200]


# ---------------------------------------------------------------------------
# GW-06: embeddings.py single-pass JSON parse with exact Decimal usage.cost
# ---------------------------------------------------------------------------


def test_gw06_embeddings_single_pass_parse_decimal_cost_and_float_vectors():
    exact_cost = "0.00000000000000000009876543210987654321"
    data_rows = [
        {"object": "embedding", "index": i, "embedding": [0.125] * embeddings.DIMENSIONS}
        for i in range(embeddings.MAX_INPUTS)
    ]
    payload = {
        "id": "embd-gw06",
        "object": "list",
        "model": embeddings.MODEL,
        "data": data_rows,
        "usage": {"prompt_tokens": 128, "total_tokens": 128, "cost": 0},
    }
    raw = json.dumps(payload, separators=(",", ":")).replace('"cost":0', f'"cost":{exact_cost}').encode("utf-8")

    loads_calls: list[bool] = []
    orig_loads = embeddings._json_loads

    def spy_loads(text, *, decimals=False):
        loads_calls.append(decimals)
        return orig_loads(text, decimals=decimals)

    with patch.object(embeddings, "_json_loads", side_effect=spy_loads):
        parsed = embeddings.parse_response(
            embeddings.ProviderReply(raw, None),
            expected_count=embeddings.MAX_INPUTS,
            token_bound=256,
        )

    assert loads_calls == [False]
    assert parsed.cost_usd == Decimal(exact_cost)
    assert len(parsed.body["data"]) == embeddings.MAX_INPUTS
    # Every vector element stays a native float (zero 32k Decimal allocations).
    assert type(parsed.body["data"][0]["embedding"][0]) is float
    assert type(parsed.body["data"][-1]["embedding"][-1]) is float


def test_shared_resources_belong_to_their_loop_and_discard_response_cookies(monkeypatch):
    monkeypatch.setattr(settings_module, "settings", lambda: SimpleNamespace(ledger_dsn="unused"))
    async def acquire():
        async with http_client.borrowed_async_client() as client:
            return await settings_module.ledger(), client

    with asyncio.Runner() as first, asyncio.Runner() as second:
        try:
            pool, client = first.run(acquire())
            other_pool, other_client = second.run(acquire())
            assert pool is not other_pool and client is not other_client
            assert first.run(acquire()) == (pool, client)
            response = httpx.Response(200, headers={"set-cookie": "session=first; Path=/"},
                                      request=client.build_request("GET", "https://platform.example/me"))
            client.cookies.extract_cookies(response)
            assert "cookie" not in client.build_request("GET", "https://platform.example/me").headers
            second.run(settings_module.close_shared_resources())
            assert other_client.is_closed and not client.is_closed
            assert first.run(acquire()) == (pool, client)
        finally:
            first.run(settings_module.close_shared_resources())
            second.run(settings_module.close_shared_resources())


def test_management_rejects_oversized_read_write_and_listing_even_with_valid_json_prefix():
    prefix = b'{"data":{}}'.ljust(1_048_576)
    with httpx.Client(transport=httpx.MockTransport(lambda _: httpx.Response(200, content=prefix+b' '))) as client:
        provider = billing.OpenRouterManagement('test', client=client)
        for call in (lambda: provider.read(KEY_A), lambda: provider.write(KEY_A, 0, True),
                     lambda: provider.request('GET', 'keys')):
            with pytest.raises(ValueError, match="too large"):
                call()
