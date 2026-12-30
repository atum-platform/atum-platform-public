"""0447 facts through the real hook, FIFO queue, Ledger and SQL adapter."""
import asyncio
from copy import deepcopy

import pytest
from fastapi import HTTPException

from atum_gateway import hooks
from test_admission import bridge, child, settle
from test_hooks import ledger, pre_call
from test_cloud import RESERVATION


@pytest.fixture
async def classified(bridge, monkeypatch):
    db, client = bridge
    original = db.execute
    db.facts = {'classification': 'capacity_pending', 'retryable': True, 'reservationId': RESERVATION}
    db.sql_calls = []
    db.bodies = []

    async def execute(sql, args):
        assert db.connections == 1
        db.sql_calls.append((sql, args))
        cursor = await original(sql, args)
        result = (await cursor.fetchone())[0]
        if 'model_reserve' in sql:
            if hasattr(db, 'request_body'):
                db.bodies.append(deepcopy(db.request_body))
            result['admission'] = (deepcopy(db.facts) if result['state'] != 'reserved' else
                                   {'classification': 'admitted', 'retryable': False,
                                    'reservationId': RESERVATION})
        return type(cursor)(fetchone=db.row(result))

    monkeypatch.setattr(db, 'execute', execute)
    return db, client


def reserves(db):
    return [args for sql, args in db.sql_calls if 'model_reserve' in sql]


@pytest.mark.asyncio
@pytest.mark.parametrize('classification,status,detail', [
    ('funding_exhausted', 402, 'atum_cloud_budget_denied'),
    ('settled_budget_exhausted', 402, 'atum_cloud_budget_denied'),
    ('single_call_exceeds_slice', 402, 'atum_cloud_budget_denied'),
    ('daily_cap_exhausted', 403, 'atum_daily_cap_exhausted'),
    ('reservation_closed', 403, 'atum_cloud_budget_denied'),
    ('authority_revoked', 403, 'atum_cloud_budget_denied'),
    ('capacity_pending', 402, 'atum_cloud_budget_denied'),
    ('unknown_classification', 402, 'atum_cloud_budget_denied'),
])
@pytest.mark.parametrize('queued', [False, True])
async def test_terminal_classification_never_waits(classified, classification, status, detail, queued):
    db, client = classified
    first = await child()
    await asyncio.wait_for(db.attempts.get(), 1)
    if queued:
        task = asyncio.create_task(child())
        await asyncio.wait_for(db.attempts.get(), 1)
        assert not task.done() and db.connections == 0
    db.facts = {'classification': classification, 'retryable': classification != 'capacity_pending'}
    before = len(reserves(db))
    with pytest.raises(HTTPException) as exc:
        await asyncio.wait_for(task if queued else child(), 1)
    assert (exc.value.status_code, exc.value.detail) == (status, detail)
    assert len(reserves(db)) == before + 1
    assert len(hooks._open) == 1 and len(db.holds) == 1
    await settle(first)
    assert not client._admission.slices


@pytest.mark.asyncio
@pytest.mark.parametrize('retryable', [False, 'true', 1, None])
async def test_capacity_requires_literal_true(classified, retryable):
    db, _ = classified
    db.reason = 'budget_exhausted'
    db.facts['retryable'] = retryable
    with pytest.raises(HTTPException):
        await child()
    assert len(reserves(db)) == 1


@pytest.mark.asyncio
async def test_remote_pressure_polls_without_local_siblings_and_preserves_request(classified):
    db, client = classified
    db.reason = 'budget_exhausted'
    body = {'model': 'default', 'messages': [{'role': 'user', 'content': 'full effort'}],
            'max_tokens': 65536, 'reasoning_effort': 'medium'}
    original = deepcopy(body)
    db.request_body = body
    task = asyncio.create_task(pre_call(body))
    await asyncio.wait_for(db.attempts.get(), 1)
    await asyncio.wait_for(db.attempts.get(), 1)
    assert db.connections == 0 and not db.holds and not task.done()
    client._admission.slices[RESERVATION].charged = db.ceiling * 10
    await asyncio.wait_for(db.attempts.get(), 1)
    assert not task.done()
    db.reason = None
    result = await asyncio.wait_for(task, 1)
    assert all(args == reserves(db)[0] for args in reserves(db))
    assert db.bodies and all(body == db.bodies[0] for body in db.bodies)
    assert result['messages'] == [{'role': 'system', 'content': 'Be Atum.'}, *original['messages']]
    assert result['max_tokens'] == original['max_tokens']
    assert result['reasoning'] == {'effort': original['reasoning_effort']}
    assert sum('grant_check' in sql for sql, _ in db.sql_calls) >= len(reserves(db))
    assert len(db.order) == 1
    await settle(result)


@pytest.mark.asyncio
@pytest.mark.parametrize('fence', ['stop', 'daily'])
async def test_classified_retry_refreshes_live_fences(classified, fence):
    db, _ = classified
    db.reason = 'budget_exhausted'
    task = asyncio.create_task(child())
    await asyncio.wait_for(db.attempts.get(), 1)
    await asyncio.wait_for(db.attempts.get(), 1)
    assert db.connections == 0
    if fence == 'stop':
        db.stopped = True
    else:
        db.reason = 'daily_cap_exhausted'
        db.facts['classification'] = 'daily_cap_exhausted'
    with pytest.raises(HTTPException) as exc:
        await asyncio.wait_for(task, 1)
    assert exc.value.status_code == (401 if fence == 'stop' else 403)
    assert not db.holds and not hooks._open


@pytest.mark.asyncio
async def test_old_server_without_admission_keeps_local_bridge(bridge):
    db, _ = bridge
    db.reason = 'budget_exhausted'
    with pytest.raises(HTTPException) as exc:
        await child()
    assert exc.value.status_code == 402
    assert db.attempts.qsize() == 2
    db.reason = None
    first = await child()
    while not db.attempts.empty():
        await asyncio.wait_for(db.attempts.get(), 1)
    waiting = asyncio.create_task(child())
    await asyncio.wait_for(db.attempts.get(), 1)
    assert db.connections == 0 and not waiting.done()
    await settle(first)
    await settle(await asyncio.wait_for(waiting, 1))


@pytest.mark.asyncio
@pytest.mark.parametrize('streamed', [False, True])
async def test_possible_provider_acceptance_never_reenters_admission(classified, streamed):
    db, _ = classified
    db.reason = 'budget_exhausted'
    task = asyncio.create_task(child())
    await asyncio.wait_for(db.attempts.get(), 1)
    await asyncio.wait_for(db.attempts.get(), 1)
    db.reason = None
    data = await asyncio.wait_for(task, 1)
    key = data['metadata']['atum_hold_key']
    entry = hooks._open[key]
    entry.streamed = streamed
    provider_calls = []

    async def provider():
        provider_calls.append(key)
        raise TimeoutError('provider acknowledgement lost')

    before = len(reserves(db))
    db.reason = 'budget_exhausted'
    with pytest.raises(TimeoutError) as exc:
        await provider()
    await hooks.proton_meter.async_post_call_failure_hook(data, exc.value, None)
    if streamed:
        entry.received -= 2 * hooks.STALE_MINUTES * 60 + 1
        await hooks.sweep_once()
    assert provider_calls == [key] and len(reserves(db)) == before
    assert task.done()


@pytest.mark.asyncio
@pytest.mark.parametrize('children', [3, 10])
async def test_classified_pressure_uses_existing_fifo(classified, children):
    from test_admission import test_axe_parallel_full_output_fifo
    await test_axe_parallel_full_output_fifo(classified, children)


@pytest.mark.asyncio
async def test_classified_remote_pressure_remains_bounded(classified, monkeypatch):
    db, client = classified
    db.reason = 'budget_exhausted'
    monkeypatch.setattr(hooks, '_admission_deadline', lambda request, received: received + 0.02)
    with pytest.raises(HTTPException) as exc:
        await asyncio.wait_for(child(), 1)
    assert (exc.value.status_code, exc.value.detail) == (402, 'atum_cloud_budget_denied')
    assert not db.holds and not hooks._open and not client._admission.slices


@pytest.mark.asyncio
@pytest.mark.parametrize('facts', [{}, [], 'capacity_pending'])
async def test_present_unknown_admission_does_not_use_legacy_bridge(classified, facts):
    db, _ = classified
    db.reason = 'budget_exhausted'
    db.facts = facts
    with pytest.raises(HTTPException):
        await child()
    assert len(reserves(db)) == 1
