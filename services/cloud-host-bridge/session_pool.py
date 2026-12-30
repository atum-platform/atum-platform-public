"""Opt-in bounded session reuse for SQLRPC: a thin adapter over psycopg_pool.

The native synchronous ConnectionPool owns the session lifecycle: demand
growth one dial at a time, the working check at checkout, rollback and reset
on return, idle contraction, maximum age and shutdown. This module adds only
what the pool does not provide: a local dial gate, a bound on each driver
wait and a fast answer when no session can exist before a caller's deadline.

Nothing here caches a credential, an enrollment or a decision. A session is
only an authenticated transport; every call still runs its own transaction.
"""
from contextlib import contextmanager
import logging
import threading
from time import monotonic
from errors import unavailable

log = logging.getLogger('atum_cloud_host_bridge')

# Hard cap per process, counting sessions being dialed, used, reset or closed.
# Role atum_host_bridge has connection limit 10 (deploy/activation/bridge-login.sql)
# and SQL_MAX_WORKERS is 10. MAX_SESSIONS = 5 gives 5 concurrent sessions during
# normal operation and 10 across P = 2 overlapping rollout processes (5 * 2 = 10 <= 10).
MAX_SESSIONS = 5
# The pool closes one unused session per sweep: an idle process holds none
# after at most three sweeps.
IDLE_SWEEP_SECONDS = 20.0
# After a failed dial or a session lost in use, no new dial starts for this long.
DIAL_COOLDOWN_SECONDS = 2.0
# A waiting caller re-reads the gate this often instead of sleeping to its deadline.
WAIT_SLICE_SECONDS = 0.1
SHUTDOWN_SECONDS = 1.0
# Longer than statement_timeout (4.5s), shorter than the caller budget (15s).
# TCP keepalives cannot detect a peer that accepts bytes but never replies.
IO_TIMEOUT_SECONDS = 10.0


class Sessions:
    def __init__(self, dsn, connect_kwargs, current):
        from sql_wire import connection_class
        from psycopg.errors import _WaitTimeout
        from psycopg_pool import ConnectionPool

        # The pool logs connection summaries and libpq messages (host, user,
        # database). This service logs event names only.
        logging.getLogger('psycopg.pool').setLevel(logging.ERROR)
        self.dials = 0
        self._lock = threading.Lock()
        self._current = current
        self._waiting = {}
        self._dialing = 0
        self._dial_after = 0.0
        self._closed = False
        gate = self

        class Session(connection_class(current)):
            @classmethod
            def connect(cls, conninfo='', **kwargs):
                current.call = gate._admit_dial()
                try:
                    return super().connect(conninfo, **kwargs)
                except Exception:
                    # A caller budget expiring is not evidence of a failed backend.
                    if monotonic() < current.call.deadline and not current.call.abandoned.is_set():
                        gate._cool('sql_session_dial_failed')
                    raise
                finally:
                    gate._finish_dial()
                    current.call = None

            def wait(self, gen, interval=0.1, timeout=None):
                # psycopg drives checkout, statements, transaction completion
                # and pool-worker reset through the same native wait loop.
                limit = IO_TIMEOUT_SECONDS if timeout is None else min(timeout, IO_TIMEOUT_SECONDS)
                maintenance = getattr(current, 'call', None) is None
                if maintenance:
                    # Reset runs on a separate pool worker after putconn().
                    limit = min(limit, self.reset_deadline - monotonic())
                    if limit <= 0:
                        # A zero psycopg timeout still advances the generator.
                        self.close()
                        raise unavailable()
                try:
                    return super().wait(gen, interval=interval, timeout=limit)
                except _WaitTimeout:
                    # The wire state is unknown. Close on the owning thread
                    # before __exit__ can attempt rollback on the same socket.
                    if not maintenance or monotonic() < self.reset_deadline:
                        gate._cool('sql_session_io_timeout')
                    self.close()
                    raise

        # min_size=0 and open() start threads only: no session exists before
        # the first call. reconnect_timeout=0 ends the pool's own retry chain
        # at once; the gate refuses its single immediate retry locally.
        self._pool = ConnectionPool(
            dsn, connection_class=Session, kwargs={**connect_kwargs, 'prepare_threshold': None},
            min_size=0, max_size=MAX_SESSIONS, open=False, name='bridge-sql',
            check=ConnectionPool.check_connection, reset=self._reset,
            max_idle=IDLE_SWEEP_SECONDS, reconnect_timeout=0)
        self._pool.open()

    def _admit_dial(self):
        """Dial only for a live waiting caller, never more dials than live waiters, never inside a cooldown."""
        import psycopg
        with self._lock:
            now = monotonic()
            if self._closed or now < self._dial_after:
                raise psycopg.OperationalError('dial refused locally')
            live = [c for c in self._waiting.values() if not c.abandoned.is_set() and now < c.deadline]
            if not live or self._dialing >= len(live):
                raise psycopg.OperationalError('dial refused locally')
            self._dialing += 1
            self.dials += 1
            return live[0]

    def _finish_dial(self):
        with self._lock:
            self._dialing -= 1

    def _cool(self, event):
        with self._lock:
            self._dial_after = monotonic() + DIAL_COOLDOWN_SECONDS
        # Event name only: never the DSN, the libpq message or parameters.
        log.warning(event)

    def _reset(self, conn):
        """Runs on a pool worker after the pool's own rollback, off the caller's thread.

        Uses RESET ALL instead of DISCARD ALL so PostgreSQL retains PL/pgSQL
        cached plans from migrations 0663/0668 across pooled calls. Safe because:
        - psycopg_pool rolls back any open/failed transaction before calling _reset,
        - conn.isolation_level = None clears REPEATABLE READ back to server default,
        - RESET ALL resets all session GUCs (statement_timeout, lock_timeout,
          idle_in_transaction_session_timeout, TimeZone, search_path,
          default_transaction_isolation, and custom GUCs) to startup values,
        - prepare_threshold=None prevents client-side PREPARE accumulation, and
        - atum_host_bridge RPCs create no temp tables, LISTEN channels, or
          session-level advisory locks (only pg_advisory_xact_lock, released at tx end).
        """
        try:
            conn.isolation_level = None
            conn.autocommit = True
            conn.execute('RESET ALL')
            conn.autocommit = False
        except Exception:
            # A short caller deadline can expire after a successful COMMIT.
            # Discard this session without refusing other callers' dials.
            if monotonic() < conn.reset_deadline:
                self._cool('sql_session_reset_failed')
            raise  # the pool discards the session

    def _checkout(self, deadline, guard):
        from psycopg_pool import PoolClosed, PoolTimeout
        while True:
            guard()
            with self._lock:
                cooling = monotonic() < self._dial_after
            # No session exists and none may be dialed yet: answer now. A caller
            # past its deadline stops here even when it has no guard of its own.
            if (self._closed or monotonic() >= deadline
                    or (cooling and not self._pool.get_stats()['pool_size'])):
                raise unavailable()
            try:
                return self._pool.getconn(timeout=max(min(WAIT_SLICE_SECONDS, deadline - monotonic()), 0.001))
            except PoolTimeout:
                continue
            except PoolClosed:
                raise unavailable() from None

    @contextmanager
    def session(self, deadline, guard):
        """One transaction on a reused session: commit on success, rollback on error.

        Nothing is replayed. A session that breaks under a call is discarded
        and the call fails once.
        """
        with self._lock:
            self._waiting[threading.get_ident()] = self._current.call
        try:
            conn = self._checkout(deadline, guard)
        finally:
            with self._lock:
                del self._waiting[threading.get_ident()]
        try:
            guard()
            with conn:
                yield conn
        finally:
            if conn.broken:
                self._cool('sql_session_lost')
            active = getattr(self._current, 'call', None)
            conn.reset_deadline = active.deadline if active is not None else deadline
            self._pool.putconn(conn)

    def close(self):
        """Close idle sessions now; a session in use closes when its call returns it."""
        with self._lock:
            self._closed = True
        self._pool.close(timeout=SHUTDOWN_SECONDS)
