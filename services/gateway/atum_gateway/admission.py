"""Bounded local FIFO admission queue. SQL is authoritative on every attempt."""
import asyncio
import logging
import time
from contextlib import asynccontextmanager
from dataclasses import dataclass, field

from fastapi import HTTPException
from litellm.proxy._types import ProxyException

log = logging.getLogger("atum.gateway")
WAIT_SECONDS = 30.0
DEADLINE_MARGIN = 5.0


class ContextOverflow(ProxyException):
    """Native proxy exception with separate HTTP status and OpenAI error code.

    LiteLLM 1.102.2's handler uses .code for HTTP status, and its to_dict()
    also emits that numeric code despite accepting openai_code. Adapt only
    this refusal's serialization; all other errors keep the stock contract.
    """

    def __init__(self):
        super().__init__(message="Maximum context length exceeded.",
                         type="invalid_request_error", param=None, code=400,
                         openai_code="context_length_exceeded")
        self.status_code = 400

    def to_dict(self):
        return {**super().to_dict(), "code": self.openai_code}


class ReserveRefused(HTTPException):
    """SQL refusal facts kept internal; the public HTTP contract is unchanged."""

    def __init__(self, status, detail, admission):
        super().__init__(status, detail)
        # None is an old server. Present but unknown/malformed facts fail closed.
        self.retryable = (None if admission is None else
                          isinstance(admission, dict)
                          and admission.get("classification") == "capacity_pending"
                          and admission.get("retryable") is True)


def retry_admission(exc):
    return (exc.status_code == 402 and exc.detail == "atum_cloud_budget_denied"
            and getattr(exc, "retryable", None) is not False)


class WaitExpired(Exception):
    """Only admission waiting, never database I/O, exceeded its bound."""


@dataclass
class Slice:
    lock: asyncio.Lock = field(default_factory=asyncio.Lock)
    changed: asyncio.Event = field(default_factory=asyncio.Event)
    calls: dict[str, int] = field(default_factory=dict)
    users: int = 0
    charged: int = 0
    expires_at: float | None = None
    capacity_pending: bool = False


class QueueRequired(Exception):
    def __init__(self, grant):
        self.grant = grant


async def finish(task):
    """Drain cancellation-resistant accounting within the native settlement bound."""
    from atum_gateway.hooks import HOLD_TIMEOUT_SECONDS

    deadline = time.monotonic() + HOLD_TIMEOUT_SECONDS
    while True:
        if task.done():
            return task.result()
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            task.cancel()
            # Do not wait for cancellation-resistant database teardown. Recovery
            # retains ownership, including when the commit acknowledgement was lost.
            task.add_done_callback(lambda done: None if done.cancelled() else done.exception())
            raise TimeoutError("cloud admission accounting deadline")
        try:
            await asyncio.wait({task}, timeout=remaining)
        except asyncio.CancelledError:
            pass  # Recheck the absolute bound even under continuous cancellation.


@asynccontextmanager
async def fifo_lock(lock, gone, deadline, wait_deadline):
    waiter = asyncio.create_task(lock.acquire())
    try:
        timer = asyncio.timeout_at(deadline)
        try:
            async with timer:
                while not waiter.done():
                    remaining = wait_deadline() - time.monotonic()
                    if remaining <= 0:
                        raise WaitExpired
                    if await gone():
                        raise HTTPException(499, "atum_client_gone")
                    try:
                        await asyncio.wait_for(asyncio.shield(waiter), min(0.25, remaining))
                    except TimeoutError:
                        pass
        except TimeoutError:
            if timer.expired():
                raise WaitExpired from None
            raise
        yield
    finally:
        waiter.cancel()
        try:
            acquired = await finish(waiter)
        except asyncio.CancelledError:
            acquired = False
        if acquired:
            lock.release()


class Admission:
    def __init__(self):
        self.slices: dict[str, Slice] = {}

    def settled(self, reservation, key, amount):
        state = self.slices.get(reservation)
        if state is not None:
            if key in state.calls:
                state.charged += amount
            state.calls.pop(key, None)
            state.changed.set()
            self._prune(reservation, state)

    def expire(self):
        for reservation, state in list(self.slices.items()):
            if state.expires_at is not None and state.expires_at <= time.time():
                state.calls.clear()
                state.changed.set()
                self._prune(reservation, state)

    def _prune(self, reservation, state):
        if not state.users and not state.calls:
            self.slices.pop(reservation, None)

    def acknowledged(self, grant, key, amount):
        self.expire()
        state = self.slices.setdefault(grant.reservation, Slice(expires_at=grant.expires_at))
        state.calls[key] = amount

    @asynccontextmanager
    async def fast_path(self, grant):
        """Claim the slice lock without jumping ahead of registered FIFO users."""
        self.expire()
        state = self.slices.setdefault(grant.reservation, Slice(expires_at=grant.expires_at))
        # No await between the queue check and uncontended acquire: asyncio's
        # lock serializes this decision with reserve() on this event loop.
        if state.users or state.lock.locked():
            raise QueueRequired(grant)
        await state.lock.acquire()
        state.users += 1
        try:
            yield
        finally:
            state.users -= 1
            state.lock.release()
            self._prune(grant.reservation, state)

    async def attempt(self, key, amount, attempt, release, gone, recover):
        async def cleanup(result):
            # Register before the next await: failed releases remain sweepable.
            if recover is not None:
                recover(result)
            try:
                await finish(asyncio.create_task(release(result)))
                if recover is not None:
                    recover(result, released=True)
            except Exception as exc:
                log.warning("cloud admission release failed; retained for recovery: %s", type(exc).__name__)
                raise

        task = asyncio.create_task(attempt())
        try:
            result = await asyncio.shield(task)
        except asyncio.CancelledError:
            try:
                result = await finish(task)
            except TimeoutError:
                def late_ack(done):
                    if not done.cancelled() and done.exception() is None:
                        grant = done.result()
                        self.acknowledged(grant, key, amount)
                        if recover is not None:
                            recover(grant)
                task.add_done_callback(late_ack)
                raise asyncio.CancelledError from None
            except Exception:
                raise asyncio.CancelledError from None
            self.acknowledged(result, key, amount)
            try:
                await cleanup(result)
            except Exception:
                pass  # Preserve cancellation; the sweeper owns the registered hold.
            raise
        self.acknowledged(result, key, amount)
        try:
            disconnected = await gone()
        except BaseException:
            await cleanup(result)
            raise
        if disconnected:
            await cleanup(result)
            raise HTTPException(499, "atum_client_gone")
        return result

    async def reserve(self, grant, key, amount, attempt, release, gone, deadline, recover=None):
        self.expire()
        state = self.slices.setdefault(grant.reservation, Slice(expires_at=grant.expires_at))
        state.users += 1
        started = time.monotonic()
        if grant.expires_at is not None:
            deadline = min(deadline, started + grant.expires_at - time.time() - DEADLINE_MARGIN)

        def wait_deadline():
            # FIFO followers share the active waiter's explicit SQL pressure.
            # Unknown/old-server pressure retains the original total 30s bound.
            return deadline if state.capacity_pending else min(deadline, started + WAIT_SECONDS)

        refused = HTTPException(402, "atum_cloud_budget_denied")
        outcome = "cancelled"
        try:
            async with fifo_lock(state.lock, gone, deadline, wait_deadline):
                while True:
                    if time.monotonic() >= wait_deadline():
                        raise WaitExpired
                    if await gone():
                        raise HTTPException(499, "atum_client_gone")
                    state.changed.clear()
                    try:
                        result = await self.attempt(key, amount, attempt, release, gone, recover)
                    except HTTPException as exc:
                        if not retry_admission(exc):
                            raise
                        refused = exc
                        state.capacity_pending = getattr(exc, "retryable", None) is True
                        self.expire()
                        if getattr(exc, "retryable", None) is None:
                            # Old-server bridge: only locally observed sibling pressure.
                            if state.charged + amount > grant.ceiling:
                                raise
                            if not any(other != key for other in state.calls) and not state.changed.is_set():
                                raise
                        # Explicit SQL pressure may originate on another replica and
                        # funded growth can exceed the immutable grant ceiling.
                        if state.changed.is_set():
                            continue
                    else:
                        outcome = "reserved"
                        return result
                    # Only admission waiting is bounded; infrastructure timeouts
                    # retain their original semantics, including during cleanup.
                    remaining = wait_deadline() - time.monotonic()
                    if remaining <= 0:
                        raise WaitExpired
                    try:
                        await asyncio.wait_for(state.changed.wait(), min(0.25, remaining))
                    except TimeoutError:
                        pass
        except WaitExpired:
            outcome = refused.detail
            raise refused from None
        except HTTPException as exc:
            outcome = exc.detail
            raise
        except Exception:
            outcome = "accounting_error"
            raise
        finally:
            state.users -= 1
            self._prune(grant.reservation, state)
            log.info("cloud_admission_wait seconds=%.3f outstanding=%d outstanding_micro_protons=%d "
                     "settled_micro_protons=%d code=%s", time.monotonic() - started,
                     len(state.calls), sum(state.calls.values()), state.charged, outcome)
