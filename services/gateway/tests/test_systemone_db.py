"""Opt-in real SQL + ASGI integration: ATUM_GROUP_ROUTING_TEST_DSN must be disposable."""
import asyncio
import os
from types import SimpleNamespace

import httpx
import psycopg
import pytest
from fastapi import FastAPI

from atum_gateway.ledger import Ledger
from atum_gateway.pricing import Rates
import atum_gateway.systemone as systemone

DSN = os.environ.get("ATUM_GROUP_ROUTING_TEST_DSN")
pytestmark = pytest.mark.skipif(not DSN, reason="disposable migrated PostgreSQL required")
OWNER = "00000000-0218-4000-8000-000000000011"
AGENT = "00000000-0218-4000-8000-000000000012"


async def test_two_devices_share_one_inference_and_one_billed_result(monkeypatch):
    async with await psycopg.AsyncConnection.connect(DSN, autocommit=True) as conn:
        await conn.execute("insert into atum.principals(id,kind) values(%s,'human'),(%s,'agent') on conflict do nothing", (OWNER, AGENT))
        await conn.execute("delete from atum.matrix_group_routes where owner=%s", (OWNER,))
        await conn.execute("delete from atum.matrix_agents where owner=%s", (OWNER,))
        await conn.execute("insert into atum.matrix_agents(owner,principal,issuer,mas_user,matrix_user) values(%s,%s,'test-0218-db','bot','@test-jev:local')", (OWNER, AGENT))
        await conn.execute("select ledger.topup(%s,100000000,'test-0218-db','topup:test-0218-db')", (OWNER,))
    real = Ledger(DSN)
    await real.open()
    calls = []
    entered, release = asyncio.Event(), asyncio.Event()

    class IntegrationLedger:
        group_route_claim = real.group_route_claim

        async def hold(self, *args):
            calls.append("hold")
            return await real.hold(*args)

        async def group_route_resolve(self, *args):
            calls.append("resolve")
            return await real.group_route_resolve(*args)

    ledger = IntegrationLedger()

    async def get_ledger():
        return ledger

    async def authenticate(*_):
        return SimpleNamespace(metadata={"atum_principal": OWNER})

    async def provider(*_):
        calls.append("provider")
        entered.set()
        await release.wait()
        return {"model": "typesafe/jev-1.13-20260917", "answers": {"agent_0": {"type": "noul", "noul": 0.95}},
                "usage": {"input_tokens": 381, "output_tokens": 40, "cost": 0.000016002}}

    monkeypatch.setattr(systemone, "ledger", get_ledger)
    monkeypatch.setattr(systemone, "settings", lambda: SimpleNamespace(rates=Rates()))
    monkeypatch.setattr(systemone, "request_openrouter", provider)
    monkeypatch.setenv("OPENROUTER_API_KEY", "test-only")
    app = FastAPI()
    systemone.install_systemone_route(authenticate, app)
    body = {"roomId": "!jev:local", "eventId": "$two-devices", "candidateIds": ["@test-jev:local"], "version": 1,
            "state": {"message": "Room text must not be retained"},
            "questions": {"agent_0": {"type": "noul", "instructions": "Is this useful?"}}}
    try:
        async with httpx.AsyncClient(transport=httpx.ASGITransport(app=app), base_url="http://test") as client:
            first = asyncio.create_task(client.post(systemone.PATH, json=body))
            await asyncio.wait_for(entered.wait(), 5)
            pending = await client.post(systemone.PATH, json=body)
            assert pending.status_code == 202
            release.set()
            response = await first
            replay = await client.post(systemone.PATH, json=body)
            assert response.status_code == replay.status_code == 200
            assert response.json() == replay.json() == {"answers": {"agent_0": {"type": "noul", "noul": 0.95}}}
            assert calls == ["hold", "provider", "resolve"]
        async with await psycopg.AsyncConnection.connect(DSN) as conn:
            row = await (await conn.execute("select candidates,response,request_sha256 from atum.matrix_group_routes where owner=%s", (OWNER,))).fetchone()
            assert row[0] == ["@test-jev:local"] and row[1] == response.json() and len(row[2]) == 64
            billed = await (await conn.execute(
                "select count(*),min(state),min(charged) from ledger.holds where principal=%s and purpose='usage'",
                (OWNER,),
            )).fetchone()
            assert billed[0] == 1 and billed[1] == "settled" and billed[2] > 0
    finally:
        release.set()
        await real._pool.close()
        async with await psycopg.AsyncConnection.connect(DSN, autocommit=True) as conn:
            await conn.execute("delete from atum.matrix_group_routes where owner=%s", (OWNER,))
            await conn.execute("delete from atum.matrix_agents where owner=%s", (OWNER,))
