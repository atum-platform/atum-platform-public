"""Real hook -> Ledger -> cloud SQL adapter, with only SQL/provider I/O faked."""
import asyncio
import time
from contextlib import asynccontextmanager
from dataclasses import replace
from decimal import Decimal
from types import SimpleNamespace

import pytest
from fastapi import HTTPException

from atum_gateway import hooks
from atum_gateway.context import current_request
from atum_gateway.ledger import Ledger
from atum_gateway.pricing import ModelPrice, hold_micro_protons
from test_hooks import ledger, pre_call
from test_cloud import live, RESERVATION


class Database:
    def __init__(self):
        self.holds = {}
        self.order = []
        self.attempts = asyncio.Queue()
        self.reason = None
        self.stopped = False
        self.connections = 0
        self.ceiling = 21_757_248_000

    @asynccontextmanager
    async def connection(self):
        self.connections += 1
        try:
            yield self
        finally:
            self.connections -= 1

    @asynccontextmanager
    async def transaction(self):
        yield

    async def execute(self, sql, args):
        if 'grant_check' in sql:
            result = {**live(), 'ceilingMicroProtons': self.ceiling,
                      'maxTurnMicroProtons': self.ceiling, 'contextBudget': 120000,
                      'outputBudget': 65536, 'expiresAt': int((time.time() + 300) * 1000)}
            if self.stopped:
                result = {'state': 'denied'}
        elif 'model_reserve' in sql:
            _, key, _, amount = args
            self.attempts.put_nowait(key)
            if self.reason or (key not in self.holds and sum(self.holds.values()) + amount > self.ceiling):
                result = {'state': 'denied', 'reason': self.reason or 'budget_exhausted'}
            else:
                self.holds.setdefault(key, amount)
                self.order.append(key)
                result = {'state': 'reserved', 'reservationId': RESERVATION}
        else:
            _, key, amount = args
            self.holds[key] = amount
            result = {'state': 'charged'}
        return SimpleNamespace(fetchone=self.row(result))

    @staticmethod
    def row(result):
        async def fetch():
            return (result,)
        return fetch


@pytest.fixture
async def bridge(ledger, monkeypatch):
    db = Database()
    client = Ledger('unused')
    client._pool = db
    async def get():
        return client
    monkeypatch.setattr(hooks, 'ledger', get)
    configured = hooks.settings()
    price = ModelPrice(Decimal('1'), Decimal('5'), 65536, ('medium',), {}, 120000, 'medium')
    monkeypatch.setattr(hooks, 'settings', lambda: replace(configured, models={'default': price}))
    token = current_request.set(SimpleNamespace(headers={'authorization': 'Bearer ' + 'c'*43,
        'x-atum-controller': '15800000-0000-4000-8000-000000000001', 'x-atum-model-grant': 'g'*43}))
    yield db, client
    current_request.reset(token)


async def child():
    return await pre_call({'model': 'default', 'messages': [{'role': 'user', 'content': 'hello ' * 10000}],
                           'max_tokens': 65536})


async def settle(data):
    key = data['metadata']['atum_hold_key']
    assert await hooks._close(hooks._open.pop(key), key, 90_000_000)


@pytest.mark.asyncio
@pytest.mark.parametrize('children', [3, 10])
async def test_axe_parallel_full_output_fifo(bridge, children):
    db, client = bridge
    first = await child()
    await db.attempts.get()
    amount = hooks._open[first['metadata']['atum_hold_key']].amount
    assert amount * 2 > db.ceiling
    tasks = [asyncio.create_task(child()) for _ in range(children - 1)]
    second_key = await db.attempts.get()
    assert all(not task.done() for task in tasks)
    assert db.connections == 0
    assert len(db.holds) == 1
    previous = first
    admitted = [first['metadata']['atum_hold_key']]
    for task in tasks:
        await settle(previous)
        previous = await asyncio.wait_for(task, 1)
        admitted.append(previous['metadata']['atum_hold_key'])
    assert admitted[1] == second_key
    assert db.order == admitted and len(set(admitted)) == children
    await settle(previous)
    assert not client._admission.slices


@pytest.mark.asyncio
@pytest.mark.parametrize('reason,status,detail', [
    ('budget_exhausted', 402, 'atum_cloud_budget_denied'),
    ('daily_cap_exhausted', 403, 'atum_daily_cap_exhausted'),
    ('reservation_closed', 403, 'atum_cloud_budget_denied'),
])
async def test_terminal_refusal(bridge, reason, status, detail):
    db, client = bridge
    db.reason = reason
    with pytest.raises(HTTPException) as error:
        await child()
    assert (error.value.status_code, error.value.detail) == (status, detail)
    assert not db.holds and not hooks._open and not client._admission.slices


@pytest.mark.asyncio
@pytest.mark.parametrize('action', ['cancel', 'disconnect', 'bound', 'stop', 'daily'])
async def test_wait_interruption(bridge, monkeypatch, action):
    db, client = bridge
    first = await child()
    await db.attempts.get()
    if action == 'bound':
        monkeypatch.setattr('atum_gateway.admission.WAIT_SECONDS', 0.02)
    task = asyncio.create_task(child())
    await db.attempts.get()
    if action == 'cancel':
        task.cancel()
        with pytest.raises(asyncio.CancelledError):
            await task
    else:
        if action == 'disconnect':
            async def gone(): return True
            monkeypatch.setattr(hooks, '_client_gone', gone)
            # Existing closure reads _client_gone at creation, so use request state.
            current_request.get().is_disconnected = gone
        elif action == 'stop':
            db.stopped = True
        elif action == 'daily':
            db.reason = 'daily_cap_exhausted'
        with pytest.raises(HTTPException) as error:
            await asyncio.wait_for(task, 1)
        assert error.value.status_code == {'disconnect': 499, 'bound': 402, 'stop': 401, 'daily': 403}[action]
    assert len(db.holds) == 1 and len(hooks._open) == 1
    await settle(first)
    assert not client._admission.slices


@pytest.mark.asyncio
async def test_actual_prompt_hold_contract(bridge, monkeypatch):
    db, _ = bridge
    base = hooks.settings()
    values = []
    for context in (120000, 1000000):
        price = replace(base.models['default'], context_tokens=context)
        monkeypatch.setattr(hooks, 'settings', lambda: replace(base, models={'default': price}))
        data = await child()
        entry = hooks._open[data['metadata']['atum_hold_key']]
        estimate = hooks.input_tokens(data, file_context_tokens=context)
        assert entry.amount == hold_micro_protons(price, estimate, 65536, base.rates)
        values.append(entry.amount)
        await settle(data)
    assert values[0] == values[1]
    assert values[0] < hold_micro_protons(price, 120000, 65536, base.rates)


@pytest.mark.asyncio
async def test_cancel_during_transaction_releases_committed_hold(bridge):
    db, client = bridge
    entered, finish = asyncio.Event(), asyncio.Event()
    original = db.execute

    async def delayed(sql, args):
        result = await original(sql, args)
        if 'model_reserve' in sql:
            entered.set()
            await finish.wait()
        return result

    db.execute = delayed
    task = asyncio.create_task(child())
    await entered.wait()
    task.cancel()
    finish.set()
    with pytest.raises(asyncio.CancelledError):
        await task
    assert list(db.holds.values()) == [0]
    assert not hooks._open and not client._admission.slices


@pytest.mark.asyncio
async def test_short_sdk_deadline_leaves_no_waiting_hold(bridge):
    db, _ = bridge
    first = await child()
    current_request.get().headers['x-stainless-timeout'] = '0.001'
    with pytest.raises(HTTPException) as error:
        await child()
    assert (error.value.status_code, error.value.detail) == (402, 'atum_cloud_budget_denied')
    assert len(db.holds) == 1
    await settle(first)


@pytest.mark.asyncio
async def test_known_settled_exhaustion_is_immediate_with_sibling_still_active(bridge):
    db, client = bridge
    first = await child()
    tiny = await pre_call({'model': 'default', 'messages': [{'role': 'user', 'content': 'x'}],
                           'max_tokens': 16})
    key = first['metadata']['atum_hold_key']
    assert await hooks._close(hooks._open.pop(key), key, 6_000_000_000)
    with pytest.raises(HTTPException) as error:
        await asyncio.wait_for(child(), 0.1)
    assert error.value.status_code == 402
    await settle(tiny)
    assert not client._admission.slices


@pytest.mark.asyncio
async def test_disconnect_at_fifo_tail_does_not_wait_for_head(bridge):
    db, client = bridge
    first = await child()
    await db.attempts.get()
    head = asyncio.create_task(child())
    await db.attempts.get()
    gone = asyncio.Event()
    async def disconnected(): return gone.is_set()
    original = current_request.get()
    token = current_request.set(SimpleNamespace(headers=original.headers, is_disconnected=disconnected))
    tail = asyncio.create_task(child())
    current_request.reset(token)
    gone.set()
    with pytest.raises(HTTPException) as error:
        await asyncio.wait_for(tail, 0.5)
    assert error.value.status_code == 499 and not head.done()
    head.cancel()
    with pytest.raises(asyncio.CancelledError):
        await head
    await settle(first)
    assert not client._admission.slices


@pytest.mark.asyncio
@pytest.mark.parametrize('requested,expected', [(16, 16), (1000000, 65536)])
async def test_prompt_contract_bounded_output(bridge, requested, expected):
    db, _ = bridge
    data = await pre_call({'model': 'default', 'messages': [{'role': 'user', 'content': 'hello'}],
                           'max_tokens': requested})
    price = hooks.settings().models['default']
    assert data['max_tokens'] == expected
    entry = hooks._open[data['metadata']['atum_hold_key']]
    assert entry.amount == hold_micro_protons(price, hooks.input_tokens(data), expected, hooks.settings().rates)
    await settle(data)


@pytest.mark.asyncio
async def test_grant_expiry_bounds_queue(bridge, monkeypatch):
    db, _ = bridge
    first = await child()
    from atum_gateway import cloud
    original = cloud.check_model_call
    async def expiring(*args):
        return replace(await original(*args), expires_at=time.time() + 5.02)
    monkeypatch.setattr(cloud, 'check_model_call', expiring)
    with pytest.raises(HTTPException) as error:
        await asyncio.wait_for(child(), 0.2)
    assert (error.value.status_code, error.value.detail) == (402, 'atum_cloud_budget_denied')
    assert len(db.holds) == 1
    await settle(first)


@pytest.mark.asyncio
async def test_ledger_outage_does_not_dispatch_or_retry(bridge):
    db, client = bridge
    original = db.execute
    calls = []
    async def broken(sql, args):
        if 'model_reserve' in sql:
            calls.append(args)
            raise OSError('fixture outage before commit')
        return await original(sql, args)
    db.execute = broken
    with pytest.raises(OSError):
        await child()
    assert len(calls) == 1 and not db.holds and not hooks._open
    assert not client._admission.slices


@pytest.mark.asyncio
@pytest.mark.parametrize('phase', ['first', 'retry'])
async def test_attempt_timeout_keeps_infrastructure_error(bridge, phase):
    db, client = bridge
    first = await child() if phase == 'retry' else None
    original = db.execute
    attempts = 0
    failure = TimeoutError('accounting fixture timeout')

    async def timeout(sql, args):
        nonlocal attempts
        if 'model_reserve' in sql:
            attempts += 1
            if phase == 'first' or attempts > 1:
                raise failure
        return await original(sql, args)

    db.execute = timeout
    with pytest.raises(TimeoutError) as error:
        await child()
    assert error.value is failure
    assert attempts == (1 if phase == 'first' else 2)
    if first:
        await settle(first)
    assert not client._admission.slices


@pytest.mark.asyncio
@pytest.mark.parametrize('second_cancel_at', ['commit', 'release'])
async def test_double_cancel_drains_accounting(bridge, second_cancel_at):
    db, client = bridge
    entered, commit, releasing, release = (asyncio.Event() for _ in range(4))
    original = db.execute

    async def delayed(sql, args):
        result = await original(sql, args)
        if 'model_reserve' in sql:
            entered.set()
            await commit.wait()
        elif 'cloud_admission_charge' in sql:
            releasing.set()
            await release.wait()
        return result

    db.execute = delayed
    task = asyncio.create_task(child())
    await entered.wait()
    task.cancel()
    # Observe that the first cancellation is being drained before cancelling again.
    await asyncio.wait_for(wait_cancelling(task), 1)
    if second_cancel_at == 'commit':
        task.cancel()
        commit.set()
    else:
        commit.set()
        await releasing.wait()
        task.cancel()
    await releasing.wait()
    release.set()
    with pytest.raises(asyncio.CancelledError):
        await task
    assert list(db.holds.values()) == [0]
    assert not hooks._open and not client._admission.slices


async def wait_cancelling(task):
    # A scheduling barrier without sleeping (the hook fixture replaces sleep).
    event = asyncio.Event()
    asyncio.get_running_loop().call_soon(event.set)
    await event.wait()
    assert task.cancelling()


@pytest.mark.asyncio
@pytest.mark.parametrize('failure', [OSError('settlement offline'), TimeoutError('settlement timeout')])
async def test_cancel_release_failure_is_recovered_by_hook_sweep(bridge, failure):
    db, client = bridge
    entered, finish = asyncio.Event(), asyncio.Event()
    original = db.execute

    async def broken(sql, args):
        result = await original(sql, args) if 'cloud_admission_charge' not in sql else None
        if 'model_reserve' in sql:
            entered.set()
            await finish.wait()
        elif 'cloud_admission_charge' in sql:
            raise failure
        return result

    db.execute = broken
    task = asyncio.create_task(child())
    await entered.wait()
    task.cancel()
    finish.set()
    with pytest.raises(asyncio.CancelledError):
        await task
    key, entry = next(iter(hooks._open.items()))
    assert entry.pending_release and db.holds[key] > 0
    assert key in client._admission.slices[RESERVATION].calls
    db.execute = original
    async def no_stale(_): return None
    client.settle_stale_usage_hold = no_stale
    await hooks.sweep_once()
    assert db.holds[key] == 0
    assert not hooks._open and not client._admission.slices


@pytest.mark.asyncio
async def test_abandoned_cloud_stream_sweep_removes_admission_capacity(bridge):
    db, client = bridge
    data = await child()
    key = data['metadata']['atum_hold_key']
    entry = hooks._open[key]
    entry.stream = entry.streamed = True
    await hooks.proton_meter.async_post_call_failure_hook(data, OSError('stream lost'), None)
    assert key in hooks._open
    entry.created -= 2 * hooks.STALE_MINUTES * 60 + 1
    async def no_stale(_): return None
    client.settle_stale_usage_hold = no_stale
    await hooks.sweep_once()
    assert not hooks._open and not client._admission.slices
    # SQL's outstanding ceiling remains authoritative; stale local knowledge
    # cannot cause the next refusal to wait for capacity that will never signal.
    with pytest.raises(HTTPException) as error:
        await asyncio.wait_for(child(), 0.1)
    assert error.value.status_code == 402
    assert not client._admission.slices


@pytest.mark.asyncio
async def test_expired_reservation_no_longer_counts_as_local_capacity(bridge):
    db, client = bridge
    data = await child()
    state = client._admission.slices[RESERVATION]
    state.expires_at = time.time() - 1
    async def no_stale(_): return None
    client.settle_stale_usage_hold = no_stale
    await hooks.sweep_once()
    assert not client._admission.slices
    await settle(data)


@pytest.mark.asyncio
async def test_disconnect_cleanup_timeout_is_not_a_budget_refusal(bridge):
    db, client = bridge
    original = db.execute
    failure = TimeoutError('release infrastructure timeout')

    async def broken(sql, args):
        if 'model_reserve' in sql:
            async def gone(): return True
            current_request.get().is_disconnected = gone
        elif 'cloud_admission_charge' in sql:
            raise failure
        return await original(sql, args)

    db.execute = broken
    with pytest.raises(TimeoutError) as error:
        await child()
    assert error.value is failure
    assert len(hooks._open) == 1
    assert next(iter(hooks._open.values())).pending_release
    db.execute = original
    async def no_stale(_): return None
    client.settle_stale_usage_hold = no_stale
    await hooks.sweep_once()
    assert not hooks._open and not client._admission.slices
