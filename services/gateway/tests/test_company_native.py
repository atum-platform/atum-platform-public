"""Real active company grants through the gateway, on a disposable production-shaped DB."""
import hashlib
import json
import os
from contextlib import asynccontextmanager
from datetime import datetime
from decimal import Decimal
from pathlib import Path
from types import SimpleNamespace
from urllib.parse import urlsplit

import psycopg
import pytest
import pytest_asyncio
from fastapi import HTTPException

import atum_gateway.hooks as hooks
from atum_gateway.cloud import CloudHeaders, grant_result
from atum_gateway.context import current_request
from atum_gateway.ledger import Ledger
from atum_gateway.pricing import ModelPrice, Rates
from atum_gateway.settings import Settings

DSN = os.environ.get('ATUM_GATEWAY_TEST_DSN')
pytestmark = pytest.mark.skipif(not DSN, reason='disposable native DB required')
ROOT = Path(__file__).resolve().parents[3]
CREDENTIAL = 'c' * 43

class Pool:
    def __init__(self, conn): self.conn = conn
    @asynccontextmanager
    async def connection(self): yield self.conn

@pytest_asyncio.fixture(params=['channel', 'private'])
async def company(request):
    assert urlsplit(DSN).hostname in ('127.0.0.1', 'localhost')
    conn = await psycopg.AsyncConnection.connect(DSN, autocommit=True)
    try:
        private = request.param == 'private'
        filename = '0395_company_private_cos.test.sql' if private else '0323_company_ai_execution.test.sql'
        marker = "select throws_ok(format('select atum.cloud_model_grant_check" if private else "select set_config('c323.token_digest'"
        source = (ROOT / 'supabase/tests' / filename).read_text()
        assert marker in source
        setup = source[:source.index(marker)]
        if private:
            setup = "begin; set local search_path=public,extensions; select no_plan();\n" + setup[setup.index("select set_config('t5.issuer'"):]
        await conn.execute(setup)
        prefix = 't5' if private else 'c323'
        dispatch_key = 't5.storage_dispatch' if private else 'c323.dispatch1'
        row = await (await conn.execute(f"select current_setting('{prefix}.controller'), current_setting('{dispatch_key}')::jsonb")).fetchone()
        controller, dispatch = row
        token = dispatch['token'] if private else dispatch['grant']['token']
        await conn.execute('update atum_private.cloud_controller_credentials set digest=%s where controller=%s',
                           (hashlib.sha256(CREDENTIAL.encode()).hexdigest(), controller))
        headers = CloudHeaders(controller, CREDENTIAL, token)
        digest = hashlib.sha256(token.encode()).hexdigest()
        g = await (await conn.execute('select reservation,company_funding_reservation,company_task from atum_private.cloud_model_grants where token_digest=%s', (digest,))).fetchone()
        # Keep the real admission state, substituting only the test transaction.
        ledger = Ledger(DSN)
        ledger._pool = Pool(conn)
        yield SimpleNamespace(conn=conn, headers=headers, ledger=ledger, digest=digest,
                              admission=str(g[0]), funding=str(g[1]), task=str(g[2]))
    finally:
        await conn.execute('rollback')
        await conn.close()

async def checked(c):
    return (await (await c.conn.execute('select atum.cloud_model_grant_check(%s,%s,%s)',
        (c.digest, c.headers.controller, hashlib.sha256(CREDENTIAL.encode()).hexdigest()))).fetchone())[0]

async def test_active_company_store_sql(company):
    c = company
    await c.conn.execute('set local role ledger_service')
    value = await (await c.conn.execute('select atum.matrix_store_cloud_model_binding(%s,%s,%s)',
        (c.digest,c.headers.controller,hashlib.sha256(CREDENTIAL.encode()).hexdigest()))).fetchone()
    assert value[0] == {'kind':'company_wallet'}

async def test_active_company_store_binding(company):
    c = company
    await c.conn.execute('set local role ledger_service')
    assert (await checked(c))['state'] == 'active'
    # Before 0399 this raises 22P02 on the structured owner (not expired-grant 42501).
    assert await c.ledger.store_cloud_binding(c.headers) == {'kind': 'company_wallet'}

@pytest.mark.parametrize("delivered", [True, False])
async def test_company_gateway_pre_call_charge_and_settlement(company, monkeypatch, delivered):
    c = company
    await c.conn.execute('set local role ledger_service')
    grant = grant_result(await checked(c))
    assert grant.reservation == c.admission
    price = ModelPrice(Decimal('0.30'), Decimal('2.50'), grant.max_output_tokens,
                       ('low', 'medium', 'high'), {}, grant.context_tokens, grant.effort)
    settings = Settings('unused', 'unused', Rates(), {'default': price}, None, None,
                        'https://store.invalid', 'x' * 32)
    async def ledger(): return c.ledger
    async def no_store(*args, **kwargs): raise AssertionError('company grant reached paid Store')
    monkeypatch.setattr(hooks, 'ledger', ledger)
    monkeypatch.setattr(hooks, 'settings', lambda: settings)
    monkeypatch.setattr(hooks, '_ensure_sweeper', lambda: None)
    monkeypatch.setattr('atum_gateway.store._request', no_store)
    token = current_request.set(SimpleNamespace(headers={
        'authorization': 'Bearer ' + CREDENTIAL, 'x-atum-controller': c.headers.controller,
        'x-atum-model-grant': c.headers.grant}))
    try:
        data = await hooks.proton_meter.async_pre_call_hook(SimpleNamespace(metadata={}, user_id='cloud:'+c.headers.controller), None,
            {'model':'default','messages':[{'role':'user','content':'hello'}], 'max_tokens':16}, 'acompletion')
        key = data['metadata']['atum_hold_key']
        assert hooks._open[key].cloud_reservation == c.admission
        assert data['messages'] == [{'role':'user','content':'hello'}]
        kwargs = {'litellm_params': {'metadata': data['metadata']}}
        response = {'choices':[{'message':{'content':'hello'}}], 'usage':{'prompt_tokens':10,'completion_tokens':2,'cost':0.000001}}
        if delivered:
            await hooks.proton_meter.async_log_success_event(kwargs, response, datetime.now(), datetime.now())
            # Same receipt callback can never charge twice.
            await hooks.proton_meter.async_log_success_event(kwargs, response, datetime.now(), datetime.now())
        else:
            await hooks.proton_meter.async_post_call_failure_hook(data, RuntimeError('offline'), None)
        await c.conn.execute('reset role')
        rows = await (await c.conn.execute('select charged_micro_protons,ceiling_micro_protons from atum.cloud_admission_model_calls where reservation=%s',(c.admission,))).fetchall()
        assert len(rows) == 1 and 0 <= rows[0][0] <= rows[0][1]
        assert (rows[0][0] > 0) == delivered
        await c.conn.execute('select atum_private.cloud_admission_settle_outcome(%s,%s,%s::jsonb,%s,%s)',
            (c.admission,'native-company-complete',json.dumps([{'requestKey':key,'chargedMicroProtons':rows[0][0]}]),1,'answered' if delivered else 'uncertain'))
        result = await (await c.conn.execute('select f.charged,h.state,h.charged from atum_private.company_funding_reservations f join ledger.holds h on h.id=f.hold where f.id=%s',(c.funding,))).fetchone()
        assert result[1] == 'settled' and result[0] == result[2] and result[0] >= rows[0][0]
        if not delivered: assert result[0] == 0
    finally:
        current_request.reset(token)
        hooks._open.clear()

async def test_company_revoked_funding_cannot_allocate(company):
    c = company
    await c.conn.execute('update atum_private.company_funding_reservations set revoked_at=now() where id=%s',(c.funding,))
    await c.conn.execute('set local role ledger_service')
    await c.conn.execute('reset role')
    value = (await (await c.conn.execute('select atum.company_funding_check_v2(%s)',(c.funding,))).fetchone())[0]
    assert value['state'] == 'revoked'
    await c.conn.execute('set local role ledger_service')
    with pytest.raises(HTTPException):
        await c.ledger.cloud_reserve_model(c.headers,'default','medium',10,16,100,'native-revoked')

async def test_bad_controller_credential_cannot_skip_store(company):
    await company.conn.execute('set local role ledger_service')
    bad = CloudHeaders(company.headers.controller, 'x' * 43, company.headers.grant)
    with pytest.raises(HTTPException) as error:
        await company.ledger.store_cloud_binding(bad)
    assert error.value.status_code == 403

async def test_company_envelope_does_not_accept_personal_or_foreign_payers(company):
    c = company
    await c.conn.execute('set local role ledger_service')
    value = await checked(c)
    for change in ({'funding':'wallet'}, {'grantProfile':'atum.unknown/1'},
                   {'payer':{'kind':'company_wallet','companyId':'10000000-0000-4000-8000-000000000001'}},
                   {'tools':[{'name':'terminal'}]}, {'alias':'nguyet-thuc'}):
        with pytest.raises(HTTPException) as error:
            grant_result({**value,**change})
        assert error.value.status_code == 401
