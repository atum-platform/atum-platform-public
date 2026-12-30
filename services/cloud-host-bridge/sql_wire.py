"""Bound psycopg 3.3.10's nonblocking waits on the owning SQL/pool thread."""
from contextlib import closing
from time import monotonic

from psycopg import Connection, generators, waiting
from psycopg.errors import _WaitTimeout

from errors import Failure, unavailable

# psycopg sends READY_NONE to its generator at each idle interval. Only
# disconnects need polling: the native timeout handles the absolute deadline.
DISCONNECT_INTERVAL = 0.025


def _guarded(gen, call):
    """Stop even an in-progress login, without ever sharing a socket or fd."""
    with closing(gen):
        ready = None
        while True:
            if call.abandoned.is_set() or monotonic() >= call.deadline:
                raise unavailable()
            try:
                request = gen.send(ready)
            except StopIteration as done:
                return done.value
            ready = yield request


def connection_class(current):
    class DeadlineConnection(Connection):
        @classmethod
        def _connect_attempt(cls, conninfo, *, timeout):
            # Keep Connection.connect's DSN parsing, address attempts and setup.
            # wait_conn closes the generator on interruption, which finishes
            # the PGconn even before a Connection object exists.
            call = current.call
            remaining = call.deadline - monotonic()
            if remaining <= 0 or call.abandoned.is_set():
                raise unavailable()
            gen = generators.connect(conninfo)
            pgconn = waiting.wait_conn(_guarded(gen, call), interval=DISCONNECT_INTERVAL,
                                       timeout=min(timeout, remaining))
            return cls(pgconn)

        def wait(self, gen, interval=0.1, timeout=None):
            call = getattr(current, 'call', None)
            if call is None:  # pool maintenance has its own bounded wait
                return super().wait(gen, interval=interval, timeout=timeout)
            remaining = max(0.0, call.deadline - monotonic())
            limit = remaining if timeout is None else min(timeout, remaining)
            if call.droppable:
                gen = _guarded(gen, call)
                interval = DISCONNECT_INTERVAL
            try:
                if not remaining:
                    raise unavailable()
                return super().wait(gen, interval=interval, timeout=limit)
            except _WaitTimeout:
                self.close()
                if limit == remaining:
                    raise unavailable() from None
                raise
            except Failure:
                # Never issue ROLLBACK on a connection still waiting for a reply.
                self.close()
                raise

    return DeadlineConnection
