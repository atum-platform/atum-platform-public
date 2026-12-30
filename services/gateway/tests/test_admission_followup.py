"""Permanent regressions adapted from the round-four follow-up reproduction."""

import asyncio
import time
from types import SimpleNamespace
from contextlib import asynccontextmanager
import pytest
from fastapi import HTTPException
from atum_gateway import hooks
from test_admission import bridge, child, settle, RESERVATION
from test_hooks import ledger

async def tick():
    event = asyncio.Event()
    asyncio.get_running_loop().call_soon(event.set)
    await event.wait()

@pytest.mark.asyncio
@pytest.mark.parametrize('partial', [False, True])
async def test_cancel_release_oserror_and_idempotent_sweep(bridge, partial):
    db, client = bridge
    original = db.execute
    entered, unblock = asyncio.Event(), asyncio.Event()
    releases = []
    async def broken(sql, args):
        if 'cloud_admission_charge' in sql:
            releases.append(args)
            if partial:
                await original(sql, args)  # model committed success, response lost
            raise OSError('lost settlement acknowledgement')
        result = await original(sql, args)
        if 'model_reserve' in sql:
            entered.set()
            await unblock.wait()
        return result
    db.execute = broken
    task = asyncio.create_task(child())
    await entered.wait()
    task.cancel()
    unblock.set()
    with pytest.raises(asyncio.CancelledError):
        await task
    key, entry = next(iter(hooks._open.items()))
    assert entry.pending_release
    db.execute = original
    async def no_stale(_): return None
    client.settle_stale_usage_hold = no_stale
    await hooks.sweep_once()
    await hooks.sweep_once()
    assert db.holds[key] == 0
    assert releases[0][1:] == (key, 0)
    assert not hooks._open and not client._admission.slices

@pytest.mark.asyncio
async def test_double_cancel(bridge):
    db, client = bridge
    original = db.execute
    reserved, reserve_go, releasing, release_go = [asyncio.Event() for _ in range(4)]
    async def delayed(sql, args):
        result = await original(sql, args)
        if 'model_reserve' in sql:
            reserved.set()
            await reserve_go.wait()
        elif 'cloud_admission_charge' in sql:
            releasing.set()
            await release_go.wait()
        return result
    db.execute = delayed
    task = asyncio.create_task(child())
    await reserved.wait()
    task.cancel()
    reserve_go.set()
    await releasing.wait()
    task.cancel()
    await tick()
    assert not task.done()
    release_go.set()
    with pytest.raises(asyncio.CancelledError): await task
    assert list(db.holds.values()) == [0]
    assert not hooks._open and not client._admission.slices

@pytest.mark.asyncio
async def test_abandoned_stream_and_live_owner(bridge):
    db, client = bridge
    data = await child()
    key = data['metadata']['atum_hold_key']
    entry = hooks._open[key]
    async def no_stale(_): return None
    client.settle_stale_usage_hold = no_stale
    await hooks.sweep_once()
    assert db.holds[key] == entry.amount and not entry.pending_release
    entry.stream = entry.streamed = True
    await hooks.proton_meter.async_post_call_failure_hook(data, OSError('lost stream'), None)
    entry.created -= 2 * hooks.STALE_MINUTES * 60 + 1
    await hooks.sweep_once()
    assert not hooks._open and not client._admission.slices
    assert db.holds[key] == entry.amount
    with pytest.raises(HTTPException) as exc: await child()
    assert exc.value.status_code == 402

@pytest.mark.asyncio
@pytest.mark.parametrize('queued', [False, True])
async def test_attempt_timeout_identity(bridge, queued):
    db, client = bridge
    data = await child() if queued else None
    original = db.execute
    failure = TimeoutError('infra timeout')
    count = 0
    async def broken(sql, args):
        nonlocal count
        if 'model_reserve' in sql:
            count += 1
            if not queued or count >= 2: raise failure
        return await original(sql, args)
    db.execute = broken
    with pytest.raises(TimeoutError) as exc: await child()
    assert exc.value is failure
    if data: await settle(data)

@pytest.mark.asyncio
async def test_one_transaction(bridge):
    db, client = bridge
    count = 0
    @asynccontextmanager
    async def transaction():
        nonlocal count
        count += 1
        yield
    db.transaction = transaction
    data = await child()
    assert count == 1
    await settle(data)

@pytest.mark.asyncio
@pytest.mark.parametrize('partial', [False, True])
@pytest.mark.parametrize('resistant', [False, True])
async def test_stalled_accounting_repeated_cancel_bounded_sweep(bridge, monkeypatch, partial, resistant):
    db, client = bridge
    monkeypatch.setattr(hooks, 'HOLD_TIMEOUT_SECONDS', 0.05)
    original = db.execute
    reserved, reserve_go, releasing, release_stopped, release_go = [asyncio.Event() for _ in range(5)]
    async def stalled(sql, args):
        if 'cloud_admission_charge' in sql:
            if partial:
                await original(sql, args)  # commit succeeded; acknowledgement never arrived
            releasing.set()
            try:
                try:
                    await release_go.wait()
                except asyncio.CancelledError:
                    if not resistant:
                        raise
                    await release_go.wait()
            finally:
                release_stopped.set()
        result = await original(sql, args)
        if 'model_reserve' in sql:
            reserved.set()
            await reserve_go.wait()
        return result
    db.execute = stalled
    task = asyncio.create_task(child())
    await reserved.wait()
    task.cancel()
    reserve_go.set()
    await releasing.wait()
    for _ in range(3):
        task.cancel()
        await tick()
    done, _ = await asyncio.wait({task}, timeout=0.3)
    assert task in done
    with pytest.raises(asyncio.CancelledError):
        await task
    if not resistant:
        await asyncio.wait_for(release_stopped.wait(), 0.1)
    key, entry = next(iter(hooks._open.items()))
    assert entry.pending_release
    assert key in client._admission.slices[RESERVATION].calls
    assert db.connections == int(resistant)
    db.execute = original
    async def no_stale(_): return None
    client.settle_stale_usage_hold = no_stale
    await hooks.sweep_once()
    await hooks.sweep_once()
    assert db.holds[key] == 0
    assert not hooks._open and not client._admission.slices
    release_go.set()
    await asyncio.wait_for(release_stopped.wait(), 0.1)
    for _ in range(4):
        await tick()
    assert db.holds[key] == 0 and db.connections == 0
    assert not hooks._open and not client._admission.slices


@pytest.mark.asyncio
async def test_cancelled_reserve_drain_bounded_late_ack_swept(bridge, monkeypatch):
    db, client = bridge
    monkeypatch.setattr(hooks, 'HOLD_TIMEOUT_SECONDS', 0.05)
    original = db.execute
    entered, cancelled, unblock = [asyncio.Event() for _ in range(3)]
    async def stalled(sql, args):
        result = await original(sql, args)
        if 'model_reserve' in sql:
            entered.set()
            try:
                await unblock.wait()
            except asyncio.CancelledError:
                cancelled.set()
                await unblock.wait()
        return result
    db.execute = stalled
    task = asyncio.create_task(child())
    await entered.wait()
    for _ in range(3):
        task.cancel()
        await tick()
    done, _ = await asyncio.wait({task}, timeout=0.3)
    assert task in done
    with pytest.raises(asyncio.CancelledError):
        await task
    await asyncio.wait_for(cancelled.wait(), 0.1)
    unblock.set()
    for _ in range(10):
        await tick()
    key, entry = next(iter(hooks._open.items()))
    assert entry.pending_release and db.connections == 0
    db.execute = original
    async def no_stale(_): return None
    client.settle_stale_usage_hold = no_stale
    await hooks.sweep_once()
    await hooks.sweep_once()
    assert db.holds[key] == 0
    assert not hooks._open and not client._admission.slices


@pytest.mark.asyncio
async def test_new_arrivals_preserve_fifo_waiter(bridge):
    db, client = bridge
    first = await child()
    original = db.execute
    waiter_retry, allow_retry = asyncio.Event(), asyncio.Event()
    waiting_key = None
    attempts = 0
    async def delayed(sql, args):
        nonlocal waiting_key, attempts
        if 'model_reserve' in sql:
            if waiting_key is None: waiting_key = args[1]
            if args[1] == waiting_key:
                attempts += 1
                if attempts == 2:
                    waiter_retry.set()
                    await allow_retry.wait()
        return await original(sql, args)
    db.execute = delayed
    waiter = asyncio.create_task(child())
    await waiter_retry.wait()
    assert client._admission.slices[RESERVATION].lock.locked()
    await settle(first)
    newcomers = []
    for _ in range(10):
        newcomers.append(asyncio.create_task(child()))
        # Let each arrival finish live authentication and join the FIFO.
        for _ in range(8):
            await tick()
        assert db.order == [first['metadata']['atum_hold_key']]
    allow_retry.set()
    previous = await asyncio.wait_for(waiter, 1)
    assert previous['metadata']['atum_hold_key'] == waiting_key
    admitted = [first['metadata']['atum_hold_key'], waiting_key]
    for newcomer in newcomers:
        await settle(previous)
        previous = await asyncio.wait_for(newcomer, 1)
        admitted.append(previous['metadata']['atum_hold_key'])
    assert db.order == admitted
    await settle(previous)
    assert not hooks._open and not client._admission.slices

@pytest.mark.asyncio
async def test_recovery_and_expiry_prune_memory(bridge):
    db, client = bridge
    # Expired admission records and expired pre-dispatch recovery records prune together.
    for i in range(250):
        reservation = f'expired-{i}'
        grant = SimpleNamespace(reservation=reservation, expires_at=time.time()+300)
        client._admission.acknowledged(grant, str(i), 10)
        entry = hooks.OpenHold('cloud', 10, 'default', cloud_reservation=reservation, cloud_request_key=str(i))
        entry.pending_release = True
        entry.cloud_expires_at = time.time()-1
        hooks._open[str(i)] = entry
    for state in client._admission.slices.values(): state.expires_at = time.time()-1
    async def no_stale(_): return None
    client.settle_stale_usage_hold = no_stale
    await hooks.sweep_once()
    assert not hooks._open and not client._admission.slices
