"""Admission patience follows SQL facts and caller/authority deadlines."""
import asyncio
import time
from types import SimpleNamespace

import pytest
from fastapi import HTTPException

from atum_gateway import admission, hooks
from atum_gateway.context import current_request
from test_admission import bridge, child, settle
from test_admission_classification import classified, reserves
from test_cloud import RESERVATION
from test_hooks import ledger


@pytest.fixture
def clock(monkeypatch):
    start = time.monotonic()
    wall = time.time()
    clock = SimpleNamespace(elapsed=0, on_tick=None)
    monkeypatch.setattr(admission, 'time', SimpleNamespace(
        monotonic=lambda: start + clock.elapsed,
        time=lambda: wall + clock.elapsed))

    class Changed(asyncio.Event):
        async def wait(self):
            # The real FIFO/attempt machinery runs. Only idle time is simulated.
            await asyncio.sleep(0)
            clock.elapsed += 1
            if clock.on_tick:
                await clock.on_tick()
            return self.is_set()

    clock.changed = Changed()
    return clock


@pytest.mark.asyncio
async def test_capacity_pending_siblings_keep_fifo_beyond_thirty_seconds(classified, clock):
    db, client = classified
    first = await child()
    state = client._admission.slices[RESERVATION]
    state.changed = clock.changed
    previous = first

    async def tick():
        assert db.connections == 0
        if clock.elapsed in (60, 90):
            await settle(previous)

    clock.on_tick = tick
    second = asyncio.create_task(child())
    third = asyncio.create_task(child())
    previous = await second
    assert clock.elapsed == 60
    previous = await third
    assert clock.elapsed == 90
    keys = [data['metadata']['atum_hold_key'] for data in (first, second.result(), third.result())]
    assert db.order == keys and len(set(keys)) == 3
    await settle(previous)
    assert not client._admission.slices


@pytest.mark.asyncio
async def test_old_server_refusal_keeps_thirty_second_bound(bridge, clock):
    db, client = bridge
    first = await child()
    client._admission.slices[RESERVATION].changed = clock.changed

    async def tick():
        assert db.connections == 0

    clock.on_tick = tick
    with pytest.raises(HTTPException) as exc:
        await child()
    assert exc.value.status_code == 402
    assert clock.elapsed == 30
    assert len(db.order) == 1
    await settle(first)


@pytest.mark.asyncio
@pytest.mark.parametrize('bound', ['request', 'grant', 'sdk', 'sdk_long', 'fallback'])
async def test_classified_wait_stops_at_effective_deadline(classified, clock, monkeypatch, bound):
    db, client = classified
    first = await child()
    client._admission.slices[RESERVATION].changed = clock.changed
    expected = 45
    if bound == 'request':
        monkeypatch.setattr(hooks, '_admission_deadline', lambda request, received: admission.time.monotonic() + 45)
    elif bound == 'grant':
        original = db.execute
        expiry = admission.time.time() + 45 + admission.DEADLINE_MARGIN

        async def execute(sql, args):
            cursor = await original(sql, args)
            result = (await cursor.fetchone())[0]
            if 'grant_check' in sql:
                result['expiresAt'] = int(expiry * 1000)
            return type(cursor)(fetchone=db.row(result))

        monkeypatch.setattr(db, 'execute', execute)
    elif bound == 'sdk_long':
        current_request.get().headers['x-stainless-read-timeout'] = '200'
        expected = 195
    elif bound == 'sdk':
        current_request.get().headers['x-stainless-read-timeout'] = '50'
    else:
        expected = 115
    before = len(reserves(db))
    with pytest.raises(HTTPException) as exc:
        await child()
    assert (exc.value.status_code, exc.value.detail) == (402, 'atum_cloud_budget_denied')
    assert abs(clock.elapsed - expected) <= 1
    assert len(reserves(db)) > before + 1
    assert len(db.order) == 1 and db.connections == 0
    await settle(first)


@pytest.mark.parametrize('headers,seconds', [
    ({}, 115),
    ({'x-stainless-read-timeout': '600'}, 595),
    ({'x-stainless-read-timeout': '50'}, 45),
    ({'x-stainless-timeout': '20'}, 15),
    ({'x-stainless-read-timeout': '50', 'x-stainless-timeout': '20'}, 15),
    ({'x-stainless-read-timeout': 'nan', 'x-stainless-timeout': '20'}, 15),
    ({'x-stainless-read-timeout': 'bad'}, 115),
    ({'x-stainless-read-timeout': '-1'}, 115),
    ({'x-stainless-read-timeout': '0'}, -5),
])
def test_caller_timeout_headers(headers, seconds):
    assert hooks._admission_deadline(SimpleNamespace(headers=headers), 1000) == 1000 + seconds



def test_openai_sdk_advertises_effective_read_timeout():
    import httpx
    from openai import OpenAI

    captured = []

    def respond(request):
        captured.append(request)
        return httpx.Response(200, json={'id': 'test', 'choices': [], 'model': 'default',
                                        'object': 'chat.completion', 'created': 0})

    with OpenAI(api_key='test-only', base_url='https://gateway.invalid/v1', max_retries=0,
                http_client=httpx.Client(transport=httpx.MockTransport(respond))) as client:
        client.chat.completions.create(model='default', messages=[],
                                       timeout=httpx.Timeout(600, read=50))
    assert len(captured) == 1
    assert captured[0].headers['x-stainless-read-timeout'] == '50'
    assert hooks._admission_deadline(captured[0], 1000) == 1045
