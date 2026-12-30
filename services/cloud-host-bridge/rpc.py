"""Narrow SQL dispatcher using the platform's adopted psycopg 3 driver.

Connection credentials stay in the trusted platform service. Every invocation is
one short transaction. G12/G13 remain the sole fencing/claim implementations.
"""
import asyncio
import concurrent.futures
import contextvars
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing, contextmanager
import functools
import hashlib
import logging
import threading
from time import monotonic
from types import SimpleNamespace
from errors import Failure, notice_refusal, sql_failure, unavailable
from filtering import runtime_row, timestamp

log = logging.getLogger('atum_cloud_host_bridge')
PAYMENT_AUTHORITY_PROFILE = 'atum.payment-authority/1'
HOST_COMMIT_LOCK_DOMAIN = 'atum.payment-authority.host-commit'

RPC_NAMES = frozenset(('host_company_brain', 'company_hire_host_ready', 'agent_runtime_host_enrollments', 'agent_runtime_host_discovery', 'agent_runtime_host_account', 'agent_runtime_host_snapshot', 'host_bridge_start',
    'agent_runtime_credential_check', 'agent_runtime_credential_renew',
    'host_bridge_lease', 'host_bridge_stop', 'host_bridge_upgrade', 'host_alert_record', 'host_owner_notice','host_owner_notice_ack','host_drain_request','host_drain_status','host_drain_poll','host_drain_ack','host_model_key_check','host_drive_token_mint','host_native_mac_list','host_native_mac_publish_key','host_google_route','host_model_selection','host_chatgpt_relay','host_write_card_soul',
    'host_payment_authority','host_payment_authority_commit','host_payment_authority_floor'))
ENROLLMENTS = 'agent_runtime_host_enrollments'
# Only the request may dispatch these after admitting its own enrollment rows.
# Even snapshot can write (expired moves). Never pipeline past a Python gate.
SHARED_LOGIN_CALLS = frozenset((
    'agent_runtime_host_discovery',
    'agent_runtime_host_snapshot',
    'agent_runtime_credential_check',
    'host_drain_poll',
    'host_drain_ack',
    'host_payment_authority_commit',
    'host_company_brain',
))
SNAPSHOT_FOLLOWUPS = frozenset((
    'host_owner_notice', 'host_owner_notice_ack', 'agent_runtime_host_account',
    'host_payment_authority', 'host_model_selection', 'host_alert_record',
    'host_bridge_lease', 'host_model_key_check', 'host_drive_token_mint',
    'host_native_mac_list', 'host_native_mac_publish_key', 'host_google_route',
    'host_bridge_start', 'host_bridge_stop', 'host_bridge_upgrade',
    'company_hire_host_ready', 'host_write_card_soul',
))

# Native libpq liveness for every bridge connection. A Supavisor socket that
# goes half-open (no FIN/RST) must surface as a socket error, never park a
# worker thread in recv() forever: keepalives detect a dead idle peer in
# ~30s, and TCP_USER_TIMEOUT (Linux; libpq ignores it where unsupported)
# bounds unacknowledged writes to 10s. The caller's DSN is never rewritten.
CONNECT_KWARGS = {
    'connect_timeout': 5,
    'keepalives': 1,
    'keepalives_idle': 15,
    'keepalives_interval': 5,
    'keepalives_count': 3,
    'tcp_user_timeout': 10000,
    'options': ('-c statement_timeout=4500 -c lock_timeout=4000 '
                '-c idle_in_transaction_session_timeout=5000 -c timezone=UTC'),
}
# Upper bound on one RPC including executor queueing. A wedged connection
# yields a retryable 503 instead of an indefinitely hung host request.
CALL_TIMEOUT_SECONDS = 15.0
# Leave five of the 15 Supavisor session slots for other services.
SQL_MAX_WORKERS = 10
# Session reuse only: calls admitted at once, running or queued. One more is
# refused immediately as retryable unavailable instead of queueing unbounded.
SESSION_POOL_ADMISSION = 256
STATEMENT_TIMEOUT_MS = 4500
# Set by the HTTP layer around a request whose work may be dropped once its
# caller has left (app.DROPPABLE). The value is the caller's own monotonic
# deadline, or DROPPABLE when it sent none. Unset: the request is never dropped.
DROPPABLE = float('inf')
CALLER = contextvars.ContextVar('bridge_caller', default=None)

class SQLRPC:
    """One fresh database login per call by default.

    host_read() shares a login across enrollment, a host call and optionally
    verified snapshot follow-ups. Each runs in a separate transaction.

    session_pool=True is the opt-in alternative: calls reuse at most
    session_pool.MAX_SESSIONS logins. The mode is fixed at construction. A
    failure in either mode is returned once: never replayed, and never
    retried in the other mode.
    """

    def __init__(self, dsn, *, call_timeout_seconds=CALL_TIMEOUT_SECONDS, max_workers=SQL_MAX_WORKERS,
                 session_pool=False):
        self.dsn = dsn
        self.call_timeout_seconds = call_timeout_seconds
        self._sessions = None
        self._current = threading.local()
        self._closing = threading.Event()
        if session_pool:
            # A missing psycopg_pool refuses startup: no silent fallback.
            import session_pool as reuse
            self._sessions = reuse.Sessions(dsn, CONNECT_KWARGS, self._current)
            # One worker per session: the executor's FIFO queue is the only
            # queue, and no thread ever parks waiting for another call's session.
            max_workers = reuse.MAX_SESSIONS
            self._admission = threading.BoundedSemaphore(SESSION_POOL_ADMISSION)
        # Dedicated bounded pool: SQL never shares (or exhausts) the event
        # loop's default executor used by peer/token HTTP calls.
        self._executor = ThreadPoolExecutor(max_workers=min(max_workers, SQL_MAX_WORKERS), thread_name_prefix='bridge-sql')

    def close(self):
        self._closing.set()
        self._executor.shutdown(wait=False, cancel_futures=True)
        if self._sessions is not None:
            self._sessions.close()

    @functools.cached_property
    def _connection_class(self):
        from sql_wire import connection_class
        return connection_class(self._current)

    @contextmanager
    def _direct_connection(self):
        # psycopg 3.3.10 can skip close when __exit__ raises during COMMIT.
        # The outer close is idempotent and only owns unpooled connections.
        with closing(self._connection_class.connect(self.dsn, **CONNECT_KWARGS)) as conn, conn:
            yield conn

    @contextmanager
    def _connect(self):
        previous = getattr(self._current, 'call', None)
        # Synchronous invocations also get a full-call budget.
        call = self._current.call = previous or self._new_call()
        try:
            connection = (self._sessions.session(call.deadline, self._check)
                          if self._sessions is not None else self._direct_connection())
            with connection as conn:
                yield conn
        finally:
            self._current.call = previous

    def _check(self):
        """Refuse expired work before login or the next statement."""
        if self._sessions is not None and self._closing.is_set():
            raise unavailable()
        call = getattr(self._current, 'call', None)
        if call is not None and (call.abandoned.is_set() or monotonic() >= call.deadline):
            raise unavailable()

    def _new_call(self):
        """One SQL call's stop conditions. A droppable request's own deadline bounds every call it makes."""
        caller = CALLER.get()
        deadline = monotonic() + self.call_timeout_seconds
        if caller is not None:
            deadline = min(deadline, caller)
        return SimpleNamespace(deadline=deadline, abandoned=threading.Event(), droppable=caller is not None)

    def _work(self, call, fn):
        self._current.call = call
        try:
            self._check()
            return fn()
        finally:
            self._current.call = None

    def _droppable(self):
        """A droppable request only: also stop after login and before COMMIT."""
        call = getattr(self._current, 'call', None)
        if call is not None and call.droppable:
            self._check()

    def _clamp(self, cursor):
        """A droppable request with a tighter deadline: the server cancels its statement at that deadline."""
        call = getattr(self._current, 'call', None)
        if call is not None and call.droppable:
            self._check()
            remaining = int((call.deadline - monotonic()) * 1000)
            if remaining <= 0:
                raise unavailable()
            if remaining < STATEMENT_TIMEOUT_MS:
                # SELECT set_config would pin the REPEATABLE READ payment snapshot
                # before the decision query. SET LOCAL leaves that snapshot untouched.
                from psycopg import sql
                cursor.execute(sql.SQL('SET LOCAL statement_timeout = {}').format(sql.Literal(remaining)))
                self._check()  # The caller can leave during this round trip.

    async def _run(self, name, fn, *args, **kwargs):
        """Queueing, login and all transaction I/O share one absolute deadline."""
        call = self._new_call()
        work = functools.partial(self._work, call, functools.partial(fn, *args, **kwargs))
        if monotonic() >= call.deadline:
            log.warning('sql_rpc_timeout name=%s', name)
            raise unavailable()
        pooled = self._sessions is not None
        if pooled and not self._admission.acquire(blocking=False):
            log.warning('sql_rpc_overloaded name=%s', name)
            raise unavailable()
        try:
            pending = self._executor.submit(work)
        except RuntimeError:  # closed
            log.warning('sql_rpc_closed name=%s', name)
            if pooled:
                self._admission.release()
            raise unavailable() from None
        if pooled:
            # Hold admission until dequeued and finished, or drained by shutdown.
            pending.add_done_callback(lambda _: self._admission.release())
        future = asyncio.wrap_future(pending)
        try:
            done, _ = await asyncio.wait({future}, timeout=max(0.0, call.deadline - monotonic()))
            if done and not future.cancelled() and monotonic() < call.deadline:
                return future.result()
            raise unavailable()
        finally:
            if monotonic() >= call.deadline:
                log.warning('sql_rpc_timeout name=%s', name)
            if (pooled or call.droppable) and not future.done():
                call.abandoned.set()
            if not pooled:
                pending.cancel()  # queued work only
            future.add_done_callback(lambda f: None if f.cancelled() else f.exception())

    async def call(self, name, params):
        return await self._run(name, self._call, name, params)

    @staticmethod
    def _map_psycopg_error(name, params, exc):
        if (name == 'host_write_card_soul' and exc.sqlstate == 'PT409'
                and exc.diag.message_primary == 'revision_conflict'):
            return Failure('revision_conflict', 409)
        return sql_failure(exc.sqlstate, exc.diag.message_primary or '',
                           media_selection=name == 'host_model_selection' and 'p_media' in params,
                           native_mac=name in ('host_native_mac_list', 'host_native_mac_publish_key'))

    @staticmethod
    def _after_commit(name, params, result):
        # SQL includes the previous digest only when the transaction changed
        # the card. Log after commit and strip it from the host wire response.
        if name == 'host_write_card_soul' and isinstance(result, dict) and 'previousDigest' in result:
            previous_digest = result.pop('previousDigest')
            log.info('soul_writeback owner=%s agent=%s previous_revision=%s revision=%s '
                     'previous_digest=%s written_digest=%s', params['p_owner'], params['p_agent'],
                     params['p_expected_definition_revision'], result['definitionRevision'], previous_digest,
                     hashlib.sha256(params['p_soul'].encode('utf-8')).hexdigest())
        return result

    def _call(self, name, params):
        import psycopg
        if name not in RPC_NAMES:
            raise ValueError('unsupported RPC')
        try:
            with self._connect() as conn:
                result = self._execute(conn, name, params)
        except psycopg.Error as exc:
            raise self._map_psycopg_error(name, params, exc) from None
        return self._after_commit(name, params, result)

    def _execute(self, conn, name, params):
        """One statement on an idle login. The caller owns the commit."""
        import psycopg
        from psycopg import sql
        arguments = sql.SQL(',').join(sql.SQL('{} => %s').format(sql.Identifier(key)) for key in params)
        for key in ('p_targets','p_agents','p_input'):
            if key in params:
                from psycopg.types.json import Jsonb
                params[key] = Jsonb(params[key])
        query = sql.SQL('select atum.{}({})').format(sql.Identifier(name), arguments)
        self._droppable()
        if name == 'host_payment_authority':
            conn.isolation_level = psycopg.IsolationLevel.REPEATABLE_READ
        with conn.cursor() as cursor:
            if name == 'host_payment_authority_commit':
                cursor.execute(
                    'select pg_advisory_xact_lock(hashtext(%s), hashtext(%s))',
                    (HOST_COMMIT_LOCK_DOMAIN, str(params['p_computer'])),
                )
                self._check()
            self._clamp(cursor)
            cursor.execute(query, list(params.values()) or None)
            result = cursor.fetchone()[0]
        # The caller left while the statement ran: roll back instead of committing for nobody.
        self._droppable()
        return result

    @property
    def host_reads(self):
        """host_read works in both direct and pooled modes (separate committed transactions)."""
        return True

    async def host_read(self, name, admit, *, followup=None):
        """Dispatch only after each commit and request-side gate. Never replay a lost reply.

        Existing two-transaction routes retain their per-step budgets. A snapshot
        with follow-ups shares one absolute deadline across all transactions.
        Works in both direct mode (one login) and pooled mode (one checked-out
        session, returned to the pool after the final transaction).
        """
        if (name not in SHARED_LOGIN_CALLS
                or (followup is not None and name != 'agent_runtime_host_snapshot')):
            raise ValueError('unsupported host read')
        loop = asyncio.get_running_loop()
        gates = [(loop.create_future(), concurrent.futures.Future())
                 for _ in range(1 if followup is None else 2)]
        call = self._new_call()
        if monotonic() >= call.deadline:
            log.warning('sql_rpc_timeout name=%s', ENROLLMENTS)
            raise unavailable()

        def report(index, rows):
            loop.call_soon_threadsafe(gates[index][0].set_result, rows)

        if call.droppable:
            await asyncio.sleep(0)  # let an already disconnected caller cancel before login
        pooled = self._sessions is not None
        if pooled and not self._admission.acquire(blocking=False):
            log.warning('sql_rpc_overloaded name=%s', name)
            raise unavailable()
        work = functools.partial(self._host_read, gates, report)
        try:
            pending = self._executor.submit(self._work, call, work)
        except RuntimeError:  # closed
            log.warning('sql_rpc_closed name=%s', name)
            if pooled:
                self._admission.release()
            raise unavailable() from None
        if pooled:
            # Hold admission until dequeued and finished, or drained by shutdown.
            pending.add_done_callback(lambda _: self._admission.release())
        job = asyncio.wrap_future(pending)
        try:
            step = ENROLLMENTS
            for index, (ready, go) in enumerate(gates):
                await self._step(step, call, ready, job)
                rows = ready.result() if ready.done() else job.result()  # worker failed
                if index == 0:
                    host, params = admit(rows)
                    step = name
                else:
                    step, params = followup(host, rows)
                    if step not in SNAPSHOT_FOLLOWUPS:
                        raise ValueError('unsupported snapshot follow-up')
                if followup is None:
                    call.deadline = self._new_call().deadline
                if call.droppable:
                    # Deliver a pending disconnect before releasing the worker.
                    await asyncio.sleep(0)
                if monotonic() >= call.deadline or not go.set_running_or_notify_cancel():
                    raise unavailable()
                go.set_result((step, params))
            await self._step(step, call, job)
            return host, job.result()
        finally:
            if (pooled or call.droppable) and not job.done():
                call.abandoned.set()
            for _, go in gates:
                go.cancel()  # denial or cancellation releases a worker waiting at either gate
            if not pooled:
                pending.cancel()  # queued work only
            job.add_done_callback(lambda f: None if f.cancelled() else f.exception())

    async def _step(self, name, call, *futures):
        """Wait for a committed result or a worker failure within the remaining budget."""
        done, _ = await asyncio.wait(futures, timeout=max(0.0, call.deadline - monotonic()),
                                     return_when=asyncio.FIRST_COMPLETED)
        if not done or monotonic() >= call.deadline:
            # Name only: never log DSN, credentials, or parameters.
            log.warning('sql_rpc_timeout name=%s', name)
            raise unavailable()

    def _host_read(self, gates, report):
        """Hold one login/session across gates. A notice batch commits each poll explicitly."""
        import psycopg
        name, params = ENROLLMENTS, {}
        try:
            with self._connect() as conn:
                for index, (_, go) in enumerate(gates):
                    self._check()
                    rows = self._execute(conn, name, params)
                    conn.commit()
                    report(index, rows)
                    name, params = self._dispatched(go)
                self._check()
                if name == 'host_owner_notice' and isinstance(params, list):
                    results = {}
                    for call in params:
                        self._check()
                        try:
                            data = self._execute(conn, name, call)
                            conn.commit()
                            results[call['p_agent']] = {'ok': True, 'data': data}
                        except psycopg.Error as exc:
                            conn.rollback()
                            failure = sql_failure(exc.sqlstate, exc.diag.message_primary or '')
                            results[call['p_agent']] = notice_refusal(failure)
                    return results
                result = self._execute(conn, name, params)
        except psycopg.Error as exc:
            raise self._map_psycopg_error(name, params, exc) from None
        return self._after_commit(name, params, result)

    def _dispatched(self, go):
        """Worker: hold the login until the caller dispatches the host read, or refuse it."""
        try:
            call = getattr(self._current, 'call', None)
            params = go.result(max(0, call.deadline - monotonic()) if call else self.call_timeout_seconds)
        except concurrent.futures.CancelledError:
            raise unavailable() from None
        except concurrent.futures.TimeoutError:
            # The caller's event loop gave no answer within a whole budget:
            # stop holding the login, unless it dispatched this instant.
            if go.cancel():
                raise unavailable() from None
            params = go.result()
        if self._closing.is_set():
            raise unavailable()
        return params

    async def headerless_credential_renew(self, credential, *, allow_member=False):
        return await self._run('headerless_credential_renew', self._headerless_credential_renew,
                               credential, allow_member=allow_member)

    def _headerless_credential_renew(self, credential, *, allow_member=False, _before_lock=None, _after_floor=None, _after_renew=None):
        """Atomic single-transaction headerless renewal serialized against host commit.

        Order inside one READ COMMITTED transaction:
        1. Read-only agent_runtime_credential_check to extract computer (no lock/write on denied).
        2. Shared advisory xact lock per computer (serializes against host_payment_authority_commit).
        3. Floor read: if non-null, ROLLBACK without calling agent_runtime_credential_renew.
        4. Call agent_runtime_credential_renew in the same transaction.
        5. Re-check floor before COMMIT (defense-in-depth vs out-of-band direct SQL commit):
           if non-null, ROLLBACK so expiry extension is never committed.
        """
        import psycopg
        try:
            with self._connect() as conn:
                self._droppable()
                with conn.cursor() as cursor:
                    self._clamp(cursor)
                    cursor.execute('select atum.agent_runtime_credential_check(p_credential => %s)', (credential,))
                    checked = cursor.fetchone()[0]
                    runtime_row(checked, allow_member=allow_member)
                    computer = checked['computer']
                    if _before_lock is not None:
                        _before_lock(computer)
                    self._check()
                    self._clamp(cursor)
                    cursor.execute(
                        'select pg_advisory_xact_lock_shared(hashtext(%s), hashtext(%s))',
                        (HOST_COMMIT_LOCK_DOMAIN, computer),
                    )
                    self._check()
                    self._clamp(cursor)
                    cursor.execute('select atum.host_payment_authority_floor(p_computer => %s)', (computer,))
                    floor = cursor.fetchone()[0]
                    if floor is not None:
                        conn.rollback()
                        if floor == PAYMENT_AUTHORITY_PROFILE:
                            raise Failure('credential_denied', 403)
                        raise Failure('authority_unavailable', 503)
                    if _after_floor is not None:
                        _after_floor(computer)
                    self._check()
                    self._clamp(cursor)
                    cursor.execute('select atum.agent_runtime_credential_renew(p_credential => %s)', (credential,))
                    data = cursor.fetchone()[0]
                    if _after_renew is not None:
                        _after_renew(computer)
                    self._check()
                    self._clamp(cursor)
                    cursor.execute('select atum.host_payment_authority_floor(p_computer => %s)', (computer,))
                    floor_after = cursor.fetchone()[0]
                    if floor_after is not None:
                        conn.rollback()
                        if floor_after == PAYMENT_AUTHORITY_PROFILE:
                            raise Failure('credential_denied', 403)
                        raise Failure('authority_unavailable', 503)
                    row = data.get('binding') if isinstance(data, dict) else None
                    runtime_row(row, allow_member=allow_member)
                    if set(data) != {'expires_at', 'binding'}:
                        conn.rollback()
                        raise Failure('authority_unavailable', 503)
                    timestamp(data['expires_at'])
                # The caller left while the statement ran: roll back instead of committing for nobody.
                self._droppable()
                return data
        except Failure:
            raise
        except psycopg.Error as exc:
            raise sql_failure(exc.sqlstate, exc.diag.message_primary or '') from None
