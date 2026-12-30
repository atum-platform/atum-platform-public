"""Unified S2 U1 seam: the Gateway's real company-turn RPC client against migration 0655 on PostgreSQL 17.

Nothing here is stubbed below the Gateway's own functions. The database is a disposable local cluster with
the migrations replayed through 0655 (see docs/session-logs/2026-12-15-unified-s2-u1-assembly.md). The test
seeds it once with the committed prefix of 0655's own pgTAP fixture (a serving shared agent with a released
plugin and a healthy partition report), then drives:

  atum.company_turn (reserve)                -> admitted turn, one SQL-owned hold
  company_turn_model_reserve  (Gateway)      -> allocation under the turn
  company_turn_model_dispatched (Gateway)    -> the dispatch mark
  company_turn_model_charge   (Gateway)      -> the actual charge
  atum.host_key_release('chat', null)        -> {"scope": "company_turn"} -> model_key.pull refusal

Skipped unless ATUM_COMPANY_TURN_PG0655_DSN names such a database. Use a database of its own: the seed
commits fixture rows.
"""
from __future__ import annotations

import hashlib
import os
import subprocess
import time
import uuid
from pathlib import Path
from unittest.mock import Mock

import pytest
from fastapi import HTTPException

DSN = os.environ.get("ATUM_COMPANY_TURN_PG0655_DSN")
pytestmark = pytest.mark.skipif(not DSN, reason="needs ATUM_COMPANY_TURN_PG0655_DSN (PG17 with 0655 applied)")

REPO = Path(__file__).resolve().parents[3]
SUITE = REPO / "supabase/tests/0655_unified_s2_company_runtime_u1.test.sql"
PG_BIN = Path(os.environ.get("ATUM_S1_PG_BIN", "/opt/homebrew/opt/postgresql@17/bin"))
ALIAS = "nguyet-thuc"
CAPABILITY = "U1AssemblySeamCapabilityNotASecret000000A"  # 43 base64url characters, never a real one
OTHER_CAPABILITY = "U1AssemblySeamUnknownCapability000000000B"


def _digest(text: str) -> str:
    return hashlib.sha256(text.encode("ascii")).hexdigest()


def _seed_sql() -> str:
    """0655's own pgTAP fixture, up to its first turn, committed, with the ids it set kept in one table."""
    lines = SUITE.read_text().splitlines()
    cut = lines.index("-- Turn 1 (owner).")
    keep = """
create table public.u1_assembly_seam as select
  current_setting('d0.owner')::uuid as owner, current_setting('d0.company')::uuid as company,
  current_setting('d0.agent')::uuid as agent, pg_temp.room() as room,
  pg_temp.csrc(pg_temp.g('d0.owner')) - 'readersProved' - 'originServerTs' as source;
commit;
"""
    return "\n".join(lines[:cut]) + "\n" + keep


@pytest.fixture(scope="module")
def seam():
    import psycopg

    with psycopg.connect(DSN, autocommit=True) as conn:
        seeded = conn.execute("select to_regclass('public.u1_assembly_seam') is not null").fetchone()[0]
    if not seeded:
        result = subprocess.run(
            [str(PG_BIN / "psql"), "-X", "-q", "-t", "-A", "-v", "ON_ERROR_STOP=1", "-d", DSN],
            input=_seed_sql(), text=True, capture_output=True, cwd=SUITE.parent,
        )
        assert result.returncode == 0, result.stderr[-4000:]
        assert "not ok" not in result.stdout, result.stdout[-4000:]
    with psycopg.connect(DSN, autocommit=True) as conn:
        row = conn.execute("select owner, company, agent, room, source from public.u1_assembly_seam").fetchone()
    return dict(zip(("owner", "company", "agent", "room", "source"), row))


def _service(conn, sql: str, args: tuple = ()):
    """One service_role statement, committed, exactly as Shell's PostgREST call would run it."""
    with conn.transaction():
        conn.execute("set local role service_role")
        return conn.execute(sql, args).fetchone()[0]


async def _ledger(dsn: str):
    import psycopg

    conn = await psycopg.AsyncConnection.connect(dsn)
    await conn.execute("set role ledger_service")
    await conn.commit()
    return conn


async def _in_tx(conn, fn, *args):
    async with conn.transaction():
        return await fn(conn, *args)


async def test_turn_reserve_dispatch_charge_and_key_refusal_against_real_0655(seam, monkeypatch):
    import psycopg
    from atum_gateway import company_turn
    from atum_gateway.model_key import pull

    monkeypatch.setenv("ATUM_COMPANY_TURN_ENABLED", "true")
    event = f"$u1-assembly-{uuid.uuid4().hex}"
    capability_digest = _digest(CAPABILITY)

    with psycopg.connect(DSN, autocommit=True) as conn:
        # A fresh partition report for the live placement: the reserve gate needs one under 180 s old.
        receipt = _service(conn, """select atum.company_s2_health_report('d0-company-runtime', jsonb_build_object(
            'schemaVersion', 1, 'healthy', true, 'pluginRevision', 'u1-plugin', 'imageLabel', true,
            'joinedRooms', jsonb_build_array(%s::text), 'pendingInvites', '[]'::jsonb,
            'containerStartedAt', clock_timestamp() - interval '1 minute'))""", (seam["room"],))
        assert receipt == {"schemaVersion": 1, "recorded": True, "restartPending": False, "outsidePartition": False}
        # Shell's server-derived proof, exactly 0655's keys.
        source = {**seam["source"], "threadRootEventId": "$u1-assembly-root", "readersProved": True,
                  "originServerTs": int(time.time() * 1000)}
        reserved = _service(conn, "select atum.company_turn('d0-company-runtime', %s, %s, %s, 'reserve', %s)", (
            seam["room"], event, psycopg.types.json.Jsonb(source),
            psycopg.types.json.Jsonb({"capabilityDigest": capability_digest})))
        assert reserved == {"state": "reserved", "thread": "$u1-assembly-root"}
        turn_id, ceiling = conn.execute(
            "select id::text, ceiling from atum_private.company_turns where event = %s", (event,)).fetchone()
        assert ceiling > 400

    gw = await _ledger(DSN)
    try:
        headers = company_turn.CompanyTurnHeaders(capability_digest)
        reservation = await _in_tx(gw, company_turn.reserve_company_turn_call, headers, ALIAS, 400, "gw:u1-k1")
        assert reservation == turn_id
        # Idempotent per (turn, key); another ceiling on the same key is a committed conflict.
        assert await _in_tx(gw, company_turn.reserve_company_turn_call, headers, ALIAS, 400, "gw:u1-k1") == turn_id
        with pytest.raises(company_turn.CompanyTurnReserveDenied) as conflict:
            await _in_tx(gw, company_turn.reserve_company_turn_call, headers, ALIAS, 401, "gw:u1-k1")
        assert (conflict.value.status_code, conflict.value.detail) == (409, "request_conflict")
        with pytest.raises(company_turn.CompanyTurnReserveDenied) as exhausted:
            await _in_tx(gw, company_turn.reserve_company_turn_call, headers, ALIAS, ceiling, "gw:u1-k2")
        assert (exhausted.value.status_code, exhausted.value.detail) == (402, "budget_exhausted")
        with pytest.raises(company_turn.CompanyTurnReserveDenied) as unknown:
            await _in_tx(gw, company_turn.reserve_company_turn_call,
                         company_turn.CompanyTurnHeaders(_digest(OTHER_CAPABILITY)), ALIAS, 1, "gw:u1-k3")
        assert unknown.value.status_code == 401

        await _in_tx(gw, company_turn.mark_company_turn_dispatched, reservation, "gw:u1-k1")
        await _in_tx(gw, company_turn.mark_company_turn_dispatched, reservation, "gw:u1-k1")  # never moves
        with pytest.raises(company_turn.CompanyTurnDispatchDenied, match="reservation_closed"):
            await _in_tx(gw, company_turn.mark_company_turn_dispatched, reservation, "gw:u1-never-reserved")
        await _in_tx(gw, company_turn.charge_company_turn_call, reservation, "gw:u1-k1", 123)
        await _in_tx(gw, company_turn.charge_company_turn_call, reservation, "gw:u1-k1", 123)  # same answer
        with pytest.raises(company_turn.CompanyTurnDispatchDenied, match="reservation_closed"):
            await _in_tx(gw, company_turn.mark_company_turn_dispatched, reservation, "gw:u1-k1")
        # A definitive zero frees its unit at once.
        assert await _in_tx(gw, company_turn.reserve_company_turn_call, headers, ALIAS, 10, "gw:u1-k4") == turn_id
        await _in_tx(gw, company_turn.charge_company_turn_call, reservation, "gw:u1-k4", 0)
    finally:
        await gw.close()

    with psycopg.connect(DSN, autocommit=True) as conn:
        calls = conn.execute("""select request_key, charged, dispatched_at is not null from atum_private.company_turn_calls
            where reservation = %s::uuid order by request_key""", (turn_id,)).fetchall()
        assert calls == [("gw:u1-k1", 123, True), ("gw:u1-k4", 0, False)]
        settled = _service(conn, "select atum.company_turn('d0-company-runtime', %s, %s, null, 'settle', %s)", (
            seam["room"], event, psycopg.types.json.Jsonb({"capabilityDigest": capability_digest, "answered": True})))
        assert settled == {"state": "settled", "publication": "reply"}
        state, disposition = conn.execute(
            "select state, disposition from atum_private.company_turns where id = %s::uuid", (turn_id,)).fetchone()
        assert (state, disposition) == ("settled", "reply")

    gw = await _ledger(DSN)
    try:
        # After SQL settled the turn: a late replay is a committed reservation_closed, and nothing new allocates.
        await _in_tx(gw, company_turn.charge_company_turn_call, turn_id, "gw:u1-k1", 123)
        with pytest.raises(company_turn.CompanyTurnReserveDenied) as closed:
            await _in_tx(gw, company_turn.reserve_company_turn_call,
                         company_turn.CompanyTurnHeaders(capability_digest), ALIAS, 1, "gw:u1-k5")
        assert (closed.value.status_code, closed.value.detail) == (403, "turn_closed")
    finally:
        await gw.close()

    # No provider key for a cut-over agent: SQL answers company_turn, and the Gateway's pull refuses it.
    with psycopg.connect(DSN, autocommit=True) as conn:
        binding = conn.execute("""select jsonb_build_object('owner', owner::text, 'agent', agent::text,
            'generation', generation, 'computer', computer::text, 'incarnation', incarnation::text)
            from atum_private.agent_runtime where agent = %s""", (seam["agent"],)).fetchone()[0]
        with conn.transaction():
            conn.execute("set transaction isolation level repeatable read")
            conn.execute("set local role service_role")
            scope = conn.execute("select atum.host_key_release(%s,%s,%s,%s,%s,%s,'chat',null)", (
                binding["computer"], binding["incarnation"], _digest("d0-host-secret"), binding["owner"],
                binding["agent"], binding["generation"])).fetchone()[0]
        assert scope == {"scope": "company_turn"}
        custody = Mock()
        with pytest.raises(ValueError, match="binding denied"):
            pull(conn, custody, {"authorization": "Bearer d0-host-secret"}, binding)
        custody.open.assert_not_called()
