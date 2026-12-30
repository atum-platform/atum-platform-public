"""Opt-in SQL session reuse: FIFO admission and the native psycopg pool adapter.

Regression for the 2026-12-19 connection storm: one database login per SQL RPC
produced 19,016 host bridge logins in 28 minutes.

The first classes need no driver and cover the queue, deadline, cancellation
and shutdown rules. SessionReusePostgresTests uses real psycopg, psycopg_pool
and a disposable PostgreSQL cluster behind a loopback relay that injects
transport faults. It skips when the pool package or PostgreSQL is absent.
"""
import asyncio
from contextlib import contextmanager
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import threading
import time
import types
import unittest
from unittest.mock import MagicMock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import rpc as rpc_module  # noqa: E402
import session_pool  # noqa: E402
from errors import Failure  # noqa: E402
from rpc import CONNECT_KWARGS, HOST_COMMIT_LOCK_DOMAIN, PAYMENT_AUTHORITY_PROFILE, SQLRPC  # noqa: E402
from test_http import COMPUTER, ROW  # noqa: E402
from test_payment_authority import PG_BIN, free_port  # noqa: E402

try:
    import psycopg
    import psycopg_pool  # noqa: F401
    DRIVER = True
except ImportError:
    DRIVER = False

DSN = 'postgresql://atum_host_bridge:dsn-secret-never-logged@db.invalid:5432/postgres'
ROLE_PASSWORD = 'S' * 48
STOP = 'host_bridge_stop'
COMMIT = 'host_payment_authority_commit'
DISCOVERY = 'agent_runtime_host_discovery'


async def until(condition, timeout=8.0):
    end = time.monotonic() + timeout
    while not condition():
        if time.monotonic() > end:
            raise AssertionError('condition not reached')
        await asyncio.sleep(0.01)


class FakeConnection:
    def __init__(self, sessions):
        self.sessions = sessions
        self.isolation_level = None

    def cursor(self):
        return self

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        return False

    def rollback(self):
        self.sessions.rollbacks += 1

    def execute(self, query, params=()):
        text = str(query)
        self.sessions.statements.append(text)
        if self.sessions.on_statement:
            self.sessions.on_statement(text)
        self.result = ROW if 'credential_check' in text else None

    def fetchone(self):
        return (self.result,)


class FakeSessions:
    """Stands in for session_pool.Sessions: no driver and no network."""

    def __init__(self, dsn, connect_kwargs, current):
        assert connect_kwargs == CONNECT_KWARGS
        self.statements = []
        self.commits = self.rollbacks = 0
        self.on_statement = None
        self.closed = False

    @contextmanager
    def session(self, deadline, guard):
        guard()
        try:
            yield FakeConnection(self)
        except BaseException:
            self.rollbacks += 1
            raise
        self.commits += 1

    def close(self):
        self.closed = True


class QueueRPC(SQLRPC):
    """Session reuse with a recording `_call`; `gate` holds work like a slow statement."""

    def __init__(self, **kwargs):
        with patch.object(session_pool, 'Sessions', FakeSessions):
            super().__init__(DSN, session_pool=True, **kwargs)
        self.gate = threading.Event()
        self.gate.set()
        self.lock = threading.Lock()
        self.started = []
        self.wrote = []
        self.active = self.peak = 0

    def _call(self, name, params):
        with self.lock:
            self.started.append(params['i'])
            self.active += 1
            self.peak = max(self.peak, self.active)
        try:
            assert self.gate.wait(10)
            self._check()  # the boundary before the next statement
            with self.lock:
                self.wrote.append(params['i'])
            return params['i']
        finally:
            with self.lock:
                self.active -= 1


class SessionQueueTests(unittest.IsolatedAsyncioTestCase):
    def make(self, **kwargs):
        sql_rpc = QueueRPC(**kwargs)
        self.addCleanup(sql_rpc.close)
        self.addCleanup(sql_rpc.gate.set)
        return sql_rpc

    def assert_unavailable(self, failure):
        self.assertIsInstance(failure, Failure)
        self.assertEqual((failure.code, failure.status), ('authority_unavailable', 503))
        self.assertIs(getattr(failure, 'retryable', None), True)

    def test_default_keeps_one_login_per_call(self):
        sql_rpc = SQLRPC(DSN)
        self.addCleanup(sql_rpc.close)
        self.assertIsNone(sql_rpc._sessions)
        self.assertEqual(sql_rpc._executor._max_workers, 10)
        self.assertIsNone(sql_rpc._check())

    def test_reuse_runs_one_worker_per_session(self):
        sql_rpc = self.make()
        self.assertEqual(session_pool.MAX_SESSIONS, 5)
        self.assertEqual(sql_rpc._executor._max_workers, session_pool.MAX_SESSIONS)

    def test_missing_pool_package_refuses_construction(self):
        with patch.dict(sys.modules, {'psycopg_pool': None}):
            with self.assertRaises(ImportError):
                SQLRPC(DSN, session_pool=True)

    async def test_128_simultaneous_calls_complete_in_arrival_order(self):
        sql_rpc = self.make()
        results = await asyncio.gather(*(sql_rpc.call(STOP, {'i': i}) for i in range(128)))
        self.assertEqual(results, list(range(128)))
        self.assertEqual(sorted(sql_rpc.wrote), list(range(128)))
        self.assertLessEqual(sql_rpc.peak, session_pool.MAX_SESSIONS)
        # MAX_SESSIONS workers drain one FIFO queue: no later item can overtake
        # the queue by more than MAX_SESSIONS - 1 slots (an earlier thread may
        # still be OS-preempted briefly between dequeue and acquiring self.lock).
        for position, index in enumerate(sql_rpc.started):
            self.assertLessEqual(index - position, session_pool.MAX_SESSIONS - 1)

    async def test_admission_is_bounded_and_recovers(self):
        limit = session_pool.MAX_SESSIONS + 2
        with patch.object(rpc_module, 'SESSION_POOL_ADMISSION', limit):
            sql_rpc = self.make()
        sql_rpc.gate.clear()
        admitted = [asyncio.ensure_future(sql_rpc.call(STOP, {'i': i})) for i in range(limit)]
        await until(lambda: len(sql_rpc.started) == session_pool.MAX_SESSIONS)
        with self.assertLogs('atum_cloud_host_bridge', 'WARNING') as logs:
            with self.assertRaises(Failure) as refused:
                await sql_rpc.call(STOP, {'i': 'extra'})
        self.assert_unavailable(refused.exception)
        self.assertEqual(logs.output, ['WARNING:atum_cloud_host_bridge:sql_rpc_overloaded name=host_bridge_stop'])
        sql_rpc.gate.set()
        self.assertEqual(await asyncio.gather(*admitted), list(range(limit)))
        self.assertEqual(await sql_rpc.call(STOP, {'i': 'later'}), 'later')

    async def test_queued_call_expires_at_its_deadline_and_never_starts(self):
        n = session_pool.MAX_SESSIONS
        sql_rpc = self.make(call_timeout_seconds=0.2)
        sql_rpc.gate.clear()
        started = time.monotonic()
        with self.assertLogs('atum_cloud_host_bridge', 'WARNING') as logs:
            results = await asyncio.gather(*(sql_rpc.call(STOP, {'i': i}) for i in range(n + 1)),
                                           return_exceptions=True)
        self.assertLess(time.monotonic() - started, 2)
        for failure in results:
            self.assert_unavailable(failure)
        self.assertEqual(len(logs.output), n + 1)
        self.assertNotIn('secret', ''.join(logs.output))
        sql_rpc.gate.set()
        await until(lambda: sql_rpc.active == 0)
        # The queued call never ran. The running calls stopped at their next boundary.
        self.assertEqual(sorted(sql_rpc.started), list(range(n)))
        self.assertEqual(sql_rpc.wrote, [])
        sql_rpc.call_timeout_seconds = 5
        self.assertEqual(await sql_rpc.call(STOP, {'i': 'next'}), 'next')

    async def test_cancelled_calls_hold_admission_until_dequeued(self):
        n = session_pool.MAX_SESSIONS
        with patch.object(rpc_module, 'SESSION_POOL_ADMISSION', n + 1):
            sql_rpc = self.make()
        sql_rpc.gate.clear()
        tasks = [asyncio.ensure_future(sql_rpc.call(STOP, {'i': i})) for i in range(n + 1)]
        await until(lambda: len(sql_rpc.started) == n)
        for task in tasks:
            task.cancel()
        results = await asyncio.gather(*tasks, return_exceptions=True)
        self.assertTrue(all(isinstance(result, asyncio.CancelledError) for result in results))
        # Cancelling a concurrent Future doesn't remove its executor work item.
        # Repeated cancellations must not make space for unbounded queued items.
        with patch.object(sql_rpc._executor, 'submit', wraps=sql_rpc._executor.submit) as submit:
            extra = asyncio.create_task(sql_rpc.call(STOP, {'i': 'extra'}))
            await asyncio.sleep(0)
            if not extra.done():
                extra.cancel()
            result, = await asyncio.gather(extra, return_exceptions=True)
            submit.assert_not_called()
            self.assert_unavailable(result)
        sql_rpc.gate.set()
        await until(lambda: sql_rpc.active == 0)
        self.assertEqual(sorted(sql_rpc.started), list(range(n)))
        self.assertEqual(sql_rpc.wrote, [])
        self.assertEqual(await asyncio.gather(*(sql_rpc.call(STOP, {'i': i}) for i in range(n + 1))), list(range(n + 1)))

    async def test_worker_enforces_the_deadline_while_the_event_loop_is_stalled(self):
        n = session_pool.MAX_SESSIONS
        sql_rpc = self.make(call_timeout_seconds=0.15)
        sql_rpc.gate.clear()
        tasks = [asyncio.ensure_future(sql_rpc.call(STOP, {'i': i})) for i in range(n + 1)]
        await until(lambda: len(sql_rpc.started) == n)
        time.sleep(0.25)  # the loop cannot deliver the timeout or the cancellation
        sql_rpc.gate.set()
        time.sleep(0.15)
        results = await asyncio.gather(*tasks, return_exceptions=True)
        for failure in results:
            self.assert_unavailable(failure)
        self.assertEqual(sorted(sql_rpc.started), list(range(n)))
        self.assertEqual(sql_rpc.wrote, [])

    async def test_close_answers_queued_and_new_calls_as_unavailable(self):
        n = session_pool.MAX_SESSIONS
        sql_rpc = self.make()
        sql_rpc.gate.clear()
        tasks = [asyncio.ensure_future(sql_rpc.call(STOP, {'i': i})) for i in range(n + 3)]
        await until(lambda: len(sql_rpc.started) == n)
        with self.assertLogs('atum_cloud_host_bridge', 'WARNING'):
            sql_rpc.close()
            queued = await asyncio.gather(*tasks[n:], return_exceptions=True)
            with self.assertRaises(Failure) as refused:
                await sql_rpc.call(STOP, {'i': 'new'})
        for failure in queued:
            self.assert_unavailable(failure)
        self.assert_unavailable(refused.exception)
        self.assertTrue(sql_rpc._sessions.closed)
        sql_rpc.gate.set()
        for failure in await asyncio.gather(*tasks[:n], return_exceptions=True):
            self.assert_unavailable(failure)
        self.assertEqual(sorted(sql_rpc.started), list(range(n)))
        self.assertEqual(sql_rpc.wrote, [])


class StatementBoundaryTests(unittest.IsolatedAsyncioTestCase):
    """A caller that leaves during an advisory lock wait never gets its write started."""

    def setUp(self):
        module = types.ModuleType('psycopg')
        module.Error = type('Error', (Exception,), {})
        module.IsolationLevel = types.SimpleNamespace(REPEATABLE_READ='repeatable read')
        module.sql = types.SimpleNamespace(
            SQL=lambda text: types.SimpleNamespace(
                join=lambda parts: ','.join(parts), format=lambda *args: text.format(*args)),
            Identifier=str)
        modules = patch.dict(sys.modules, {'psycopg': module, 'psycopg.sql': module.sql})
        modules.start()
        self.addCleanup(modules.stop)
        with patch.object(session_pool, 'Sessions', FakeSessions):
            self.rpc = SQLRPC(DSN, session_pool=True)
        self.addCleanup(self.rpc.close)
        self.sessions = self.rpc._sessions

    def leave_during_lock(self, text):
        if 'pg_advisory_xact_lock' in text:
            self.rpc._current.call.abandoned.set()

    async def test_abandoned_host_commit_stops_after_the_lock(self):
        self.sessions.on_statement = self.leave_during_lock
        with self.assertRaises(Failure) as caught:
            await self.rpc.call(COMMIT, {'p_computer': COMPUTER})
        self.assertEqual((caught.exception.code, caught.exception.status), ('authority_unavailable', 503))
        self.assertEqual(len(self.sessions.statements), 1)
        self.assertIn('pg_advisory_xact_lock(', self.sessions.statements[0])
        self.assertEqual((self.sessions.commits, self.sessions.rollbacks), (0, 1))

    async def test_abandoned_headerless_renewal_never_renews(self):
        self.sessions.on_statement = self.leave_during_lock
        with self.assertRaises(Failure) as caught:
            await self.rpc.headerless_credential_renew('opaque-credential')
        self.assertEqual((caught.exception.code, caught.exception.status), ('authority_unavailable', 503))
        self.assertEqual(len(self.sessions.statements), 2)
        self.assertFalse(any('credential_renew' in text for text in self.sessions.statements))
        self.assertEqual((self.sessions.commits, self.sessions.rollbacks), (0, 1))

    async def test_live_caller_runs_every_statement_and_commits(self):
        with self.assertRaises(Failure):  # the fake floor row is not a renewal result
            await self.rpc.headerless_credential_renew('opaque-credential')
        self.assertTrue(any('credential_renew' in text for text in self.sessions.statements))
        self.sessions.statements.clear()
        await self.rpc.call(COMMIT, {'p_computer': COMPUTER})
        self.assertEqual(len(self.sessions.statements), 2)
        self.assertEqual(self.sessions.commits, 1)


class ConfigurationTests(unittest.IsolatedAsyncioTestCase):
    def test_factory_passes_boolean_opt_in_and_defaults_on(self):
        from main import application

        with patch.dict(os.environ, {'ATUM_HOST_BRIDGE_CONFIG': 'synthetic-config', 'DATABASE_URL': 'unused'}), \
             patch('main.Path.read_text') as config, patch('main.SQLRPC') as factory, \
             patch('main.create_app', side_effect=lambda bridge: bridge), patch('token_pull.ShellTokenReader'):
            config.return_value = '{}'
            application()
            factory.assert_called_once_with('unused', session_pool=True)
            for flag, expected in ((False, False), (True, True)):
                factory.reset_mock()
                config.return_value = json.dumps({'sql_session_pool': flag})
                application()
                factory.assert_called_once_with('unused', session_pool=expected)
            for flag in ('true', 1, None):
                config.return_value = json.dumps({'sql_session_pool': flag})
                with self.assertRaisesRegex(ValueError, 'sql_session_pool must be a boolean'):
                    application()

    async def test_application_shutdown_closes_the_dispatcher(self):
        try:
            import fastapi  # noqa: F401
        except ImportError:
            self.skipTest('fastapi not installed')
        from app import Bridge, create_app

        sql_rpc = MagicMock()
        app = create_app(Bridge(sql_rpc, []))
        async with app.router.lifespan_context(app):
            sql_rpc.close.assert_not_called()
        sql_rpc.close.assert_called_once_with()


class Relay:
    """Loopback TCP relay to the disposable server. Counts dials and injects faults."""

    def __init__(self, upstream_port):
        self.upstream_port = upstream_port
        self.listener = socket.create_server(('127.0.0.1', 0))
        self.port = self.listener.getsockname()[1]
        self.lock = threading.Lock()
        self.live = set()
        self.reset()
        threading.Thread(target=self.accept, daemon=True).start()

    def reset(self):
        self.kill_all()
        with self.lock:
            self.accepted = 0  # every TCP dial, successful or not
            self.peak = 0  # most sessions open at once, including dialing and closing
            self.refuse = False
            self.drop_reply_to = None  # one-shot: the server answers, the client never hears
            self.delay_reply_to = None  # (marker, seconds)
            self.silence_on = None  # keep TCP open but swallow all further replies
            self.silent_peers = 0
            self.client_closed = 0

    def accept(self):
        while True:
            try:
                client, _ = self.listener.accept()
            except OSError:
                return
            with self.lock:
                self.accepted += 1
                refuse = self.refuse
            if refuse:
                client.close()
                continue
            pair = (client, socket.create_connection(('127.0.0.1', self.upstream_port)))
            with self.lock:
                self.live.add(pair)
                self.peak = max(self.peak, len(self.live))
            state = {'drop': False, 'delay': 0.0, 'silent': False}
            for source, sink, from_client in ((pair[0], pair[1], True), (pair[1], pair[0], False)):
                threading.Thread(target=self.pump, args=(pair, source, sink, state, from_client),
                                 daemon=True).start()

    def pump(self, pair, source, sink, state, from_client):
        try:
            while data := source.recv(65536):
                if from_client:
                    if state['silent']:
                        continue  # consume through client EOF, including Terminate
                    with self.lock:
                        if self.silence_on and self.silence_on in data:
                            self.silent_peers += 1
                            state['silent'] = True
                        if self.drop_reply_to and self.drop_reply_to in data:
                            self.drop_reply_to = None
                            state['drop'] = True
                        if self.delay_reply_to and self.delay_reply_to[0] in data:
                            state['delay'] = self.delay_reply_to[1]
                elif state['silent']:
                    continue
                elif state['drop']:
                    break
                elif state['delay']:
                    time.sleep(state['delay'])
                    state['delay'] = 0.0
                sink.sendall(data)
            if from_client:
                with self.lock:
                    self.client_closed += 1  # EOF observed on the client-facing socket
        except ConnectionResetError:
            if from_client:
                with self.lock:
                    self.client_closed += 1
        except OSError:
            pass
        finally:
            self.sever(pair)

    def sever(self, pair):
        with self.lock:
            self.live.discard(pair)
        for sock in pair:
            try:
                sock.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            sock.close()

    def kill_all(self):
        with self.lock:
            pairs = list(self.live)
        for pair in pairs:
            self.sever(pair)

    def close(self):
        self.listener.close()
        self.kill_all()


FIXTURE_SQL = """
create schema atum;
create table atum.writes(tag text not null);
create table atum.floor(computer text primary key, profile text);
create sequence atum.plan_builds;
create function atum.plan_probe() returns bigint
language plpgsql immutable as $$
begin
  return nextval('atum.plan_builds');
end $$;
create function atum.agent_runtime_host_enrollments() returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_plan bigint;
begin
  -- Constant-folded at PL/pgSQL plan compile time only; stays constant while
  -- the cached plan survives RESET ALL, increments after DISCARD PLANS/ALL.
  select atum.plan_probe() into v_plan;
  return jsonb_build_array(jsonb_build_object(
    'pid', pg_backend_pid(), 'xid', txid_current(),
    'isolation', current_setting('transaction_isolation'), 'plan_build', v_plan));
end $$;
create function atum.agent_runtime_host_snapshot(p_tag text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_plan bigint;
begin
  select atum.plan_probe() into v_plan;
  return jsonb_build_object(
    'pid', pg_backend_pid(), 'xid', txid_current(),
    'isolation', current_setting('transaction_isolation'), 'plan_build', v_plan);
end $$;
create function atum.agent_runtime_host_discovery(p_tag text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  if p_tag = 'abort_me' then
    raise exception 'runtime_binding_invalid';
  end if;
  return jsonb_build_object('pid', pg_backend_pid(),
    'isolation', current_setting('transaction_isolation'), 'timezone', current_setting('TimeZone'),
    'statement_timeout', current_setting('statement_timeout'),
    'lock_timeout', current_setting('lock_timeout'),
    'search_path', current_setting('search_path'),
    'default_isolation', current_setting('default_transaction_isolation'),
    'custom_guc', coalesce(current_setting('atum.leaked_guc', true), ''),
    'prepared', (select count(*) from pg_prepared_statements),
    'temp', to_regclass('pg_temp.session_probe') is not null);
end $$;
create function atum.host_payment_authority(p_tag text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  -- Leaves session-level GUCs behind on purpose: RESET ALL must clear every one.
  perform set_config('TimeZone', 'Asia/Ho_Chi_Minh', false);
  perform set_config('statement_timeout', '123ms', false);
  perform set_config('lock_timeout', '456ms', false);
  perform set_config('idle_in_transaction_session_timeout', '987ms', false);
  perform set_config('search_path', 'pg_catalog', false);
  perform set_config('default_transaction_isolation', 'serializable', false);
  perform set_config('atum.leaked_guc', 'must-not-leak', false);
  return jsonb_build_object('pid', pg_backend_pid(), 'xid', txid_current(),
    'isolation', current_setting('transaction_isolation'));
end $$;
create function atum.host_bridge_stop(p_tag text, p_seconds double precision default 0) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  insert into atum.writes values (p_tag);
  perform pg_sleep(p_seconds);
  return jsonb_build_object('written', p_tag);
end $$;
create function atum.host_payment_authority_commit(p_computer text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  insert into atum.writes values ('commit:' || p_computer);
  return jsonb_build_object('computer', p_computer);
end $$;
create function atum.host_payment_authority_floor(p_computer text) returns text
language sql security definer set search_path = pg_catalog, pg_temp as $$
  select profile from atum.floor where computer = p_computer $$;
create function atum.agent_runtime_credential_check(p_credential text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  if p_credential <> 'good' then raise exception 'runtime_credential_denied'; end if;
  return %(row)s::jsonb;
end $$;
create function atum.agent_runtime_credential_renew(p_credential text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  insert into atum.writes values ('renew');
  return jsonb_build_object('expires_at', '2099-01-01T00:00:00Z', 'binding', %(row)s::jsonb);
end $$;
revoke all on all functions in schema atum from public;
create role atum_host_bridge login password %(password)s connection limit 10;
grant usage on schema atum to atum_host_bridge;
grant usage, select on sequence atum.plan_builds to atum_host_bridge;
grant execute on all functions in schema atum to atum_host_bridge;
"""


@unittest.skipUnless(DRIVER and PG_BIN, 'psycopg, psycopg_pool and PostgreSQL required')
class SessionReusePostgresTests(unittest.IsolatedAsyncioTestCase):
    @classmethod
    def setUpClass(cls):
        tmp = tempfile.TemporaryDirectory(prefix='atum-bridge-sessions-')
        cls.addClassCleanup(tmp.cleanup)
        data = Path(tmp.name) / 'data'
        port = free_port()
        env = {**os.environ, 'LC_ALL': 'C'}
        subprocess.run([str(PG_BIN / 'initdb'), '-N', '-D', str(data), '--wal-segsize=1', '-U', 'postgres',
                        '-A', 'trust', '--no-locale', '-E', 'UTF8'], check=True, capture_output=True, env=env)
        (data / 'pg_hba.conf').write_text('host all postgres 127.0.0.1/32 trust\n'
                                          'host all atum_host_bridge 127.0.0.1/32 scram-sha-256\n')
        options = (f'-h 127.0.0.1 -p {port} -F -c unix_socket_directories= -c shared_buffers=4MB '
                   '-c min_wal_size=2MB -c max_wal_size=8MB -c max_connections=20')
        started = subprocess.run([str(PG_BIN / 'pg_ctl'), '-D', str(data), '-l', str(data / 'log'),
                                  '-o', options, '-w', 'start'], capture_output=True, text=True, env=env)
        if started.returncode != 0:
            raise RuntimeError('pg_ctl start failed: ' + started.stderr)
        cls.addClassCleanup(subprocess.run, [str(PG_BIN / 'pg_ctl'), '-D', str(data), '-m', 'immediate', 'stop'],
                            capture_output=True, env=env)
        cls.admin_dsn = f'host=127.0.0.1 port={port} user=postgres dbname=postgres'
        with psycopg.connect(cls.admin_dsn, autocommit=True) as admin:
            admin.execute(psycopg.sql.SQL(FIXTURE_SQL % {
                'row': '{row}', 'password': '{password}'}).format(
                    row=psycopg.sql.Literal(json.dumps(ROW)), password=psycopg.sql.Literal(ROLE_PASSWORD)))
        cls.relay = Relay(port)
        cls.addClassCleanup(cls.relay.close)
        # No TLS on loopback, so the relay can read the protocol.
        cls.dsn = (f'host=127.0.0.1 port={cls.relay.port} sslmode=disable gssencmode=disable '
                   f'user=atum_host_bridge dbname=postgres password={ROLE_PASSWORD}')

    def setUp(self):
        self.admin = psycopg.connect(self.admin_dsn, autocommit=True)
        self.addCleanup(self.admin.close)
        self.admin.execute('truncate atum.writes, atum.floor')
        self.relay.reset()
        self.addCleanup(self.relay.reset)

    def make(self, **kwargs):
        sql_rpc = SQLRPC(self.dsn, session_pool=True, **kwargs)
        self.addCleanup(sql_rpc.close)
        return sql_rpc

    def one(self, query, *params):
        return self.admin.execute(query, params).fetchone()[0]

    def writes(self, tag=None):
        if tag is None:
            return self.one('select count(*) from atum.writes')
        return self.one('select count(*) from atum.writes where tag = %s', tag)

    def role_sessions(self, state=None):
        if state is None:
            return self.one("select count(*) from pg_stat_activity where usename = 'atum_host_bridge'")
        return self.one("select count(*) from pg_stat_activity where usename = 'atum_host_bridge' and state = %s",
                        state)

    def idle_in_pool(self, sql_rpc):
        return sql_rpc._sessions._pool.get_stats()['pool_available']

    async def warm_pool(self, sql_rpc):
        # Hold each write until every slot has checked out a distinct connection.
        # A fixed sleep can finish before the last login on a busy test host.
        n = session_pool.MAX_SESSIONS
        waiting = ("select count(*) from pg_locks where relation = 'atum.writes'::regclass "
                   "and mode = 'RowExclusiveLock' and not granted")
        with self.admin.transaction():
            self.admin.execute('lock table atum.writes in access exclusive mode')
            calls = asyncio.gather(*(sql_rpc.call(STOP, {'p_tag': f'warm-{i}'}) for i in range(n)))
            await until(lambda: self.one(waiting) == n or calls.done())
        await calls
        await until(lambda: self.idle_in_pool(sql_rpc) == n)
        self.assertEqual(self.relay.accepted, n)

    async def unavailable(self, job):
        with self.assertRaises(Failure) as caught:
            await job
        self.assertEqual((caught.exception.code, caught.exception.status), ('authority_unavailable', 503))

    async def assert_recovered(self, rpc, count):
        # No server close, fault removal or GC until every client has hung up.
        await until(lambda: not self.relay.live, timeout=0.4)
        self.assertEqual(self.relay.client_closed, self.relay.accepted)
        self.assertGreaterEqual(self.relay.silent_peers, 1)
        self.assertLessEqual(self.relay.peak, count)
        self.relay.silence_on = None
        reply = await asyncio.wait_for(rpc.call(STOP, {'p_tag': 'live'}), 0.5)
        self.assertEqual(reply, {'written': 'live'})
        # All slots must be available concurrently. A single free slot cannot
        # complete this barrier by working through the queue.
        barrier = threading.Barrier(count, timeout=1)
        loop = asyncio.get_running_loop()
        await asyncio.gather(*(loop.run_in_executor(rpc._executor, barrier.wait) for _ in range(count)))
        rpc.close()
        await until(lambda: not self.relay.live)

    async def test_silent_startup_and_query_bursts_release_every_socket_and_worker(self):
        for pooled, count in ((False, 10), (True, session_pool.MAX_SESSIONS)):
            for marker in (b'user', b'host_bridge_stop', b'agent_runtime_credential_check'):
                with self.subTest(pooled=pooled, marker=marker):
                    self.relay.reset()
                    self.relay.silence_on = marker  # user is in the very first StartupMessage
                    rpc = SQLRPC(self.dsn, session_pool=pooled, call_timeout_seconds=0.3)
                    self.addCleanup(rpc.close)
                    calls = [rpc.headerless_credential_renew('good') if marker.startswith(b'agent')
                             else rpc.call(STOP, {'p_tag': 'silent'}) for _ in range(20)]
                    started = time.monotonic()
                    # Give the entire burst the same cutoff. With staggered
                    # deadlines a freed worker can redial for a queued call
                    # before the relay thread observes the previous EOF.
                    new_call = rpc._new_call
                    def burst_call():
                        call = new_call()
                        call.deadline = started + rpc.call_timeout_seconds
                        return call
                    with patch.object(rpc, '_new_call', burst_call):
                        results = await asyncio.gather(*calls, return_exceptions=True)
                    self.assertLess(time.monotonic() - started, 0.6)
                    for failure in results:
                        self.assertIsInstance(failure, Failure)
                        self.assertEqual((failure.code, failure.status, failure.retryable),
                                         ('authority_unavailable', 503, True))
                    if not pooled or marker != b'user':  # the pool dials one at a time
                        self.assertGreaterEqual(self.relay.silent_peers, count)
                    await self.assert_recovered(rpc, count)
        self.assertEqual(self.writes('silent'), 0)

    async def test_silent_commit_and_rollback_close_at_call_deadline(self):
        for pooled, count in ((False, 10), (True, session_pool.MAX_SESSIONS)):
            for marker in (b'COMMIT', b'ROLLBACK'):
                with self.subTest(pooled=pooled, marker=marker):
                    self.relay.reset()
                    self.relay.silence_on = marker
                    rpc = SQLRPC(self.dsn, session_pool=pooled, call_timeout_seconds=0.3)
                    self.addCleanup(rpc.close)
                    job = (rpc.call(STOP, {'p_tag': 'ambiguous'}) if marker == b'COMMIT'
                           else rpc.headerless_credential_renew('bad'))
                    with self.assertRaises(Failure) as caught:
                        await job
                    self.assertEqual((caught.exception.status, caught.exception.retryable), (503, True))
                    await self.assert_recovered(rpc, count)
        self.assertEqual(self.writes('ambiguous'), 2)  # one per mode, no replay

    async def test_silent_query_respects_shorter_http_deadline(self):
        from app import Bridge, DEADLINE_HEADER, create_app
        from test_droppable_cancel import HEADERLESS_RENEW_HEADERS, asgi_post
        for pooled, count in ((False, 10), (True, session_pool.MAX_SESSIONS)):
            with self.subTest(pooled=pooled):
                self.relay.reset()
                self.relay.silence_on = b'agent_runtime_credential_check'
                rpc = SQLRPC(self.dsn, session_pool=pooled)
                self.addCleanup(rpc.close)
                headers = HEADERLESS_RENEW_HEADERS + ((DEADLINE_HEADER, '300'),)
                status, _, body = await asyncio.wait_for(asgi_post(
                    create_app(Bridge(rpc, [])), '/v1/runtime/credential/renew', headers, {}), 0.6)
                self.assertEqual((status, body['error']['code'], body['error']['retryable']),
                                 (503, 'authority_unavailable', True))
                self.assertEqual(self.relay.silent_peers, 1)
                await self.assert_recovered(rpc, count)

    async def test_silent_droppable_disconnect_aborts_dial_and_query(self):
        from app import Bridge, create_app
        from test_droppable_cancel import HEADERLESS_RENEW_HEADERS, asgi_post
        for pooled, count in ((False, 10), (True, session_pool.MAX_SESSIONS)):
            for marker in (b'user', b'agent_runtime_credential_check'):
                with self.subTest(pooled=pooled, marker=marker):
                    self.relay.reset()
                    self.relay.silence_on = marker
                    rpc = SQLRPC(self.dsn, session_pool=pooled)
                    self.addCleanup(rpc.close)
                    disconnect = asyncio.Event()
                    request = asyncio.create_task(asgi_post(
                        create_app(Bridge(rpc, [])), '/v1/runtime/credential/renew',
                        HEADERLESS_RENEW_HEADERS, {}, disconnect=disconnect))
                    await until(lambda: self.relay.silent_peers == 1, timeout=1)
                    disconnect.set()
                    self.assertEqual((await asyncio.wait_for(request, 0.5))[0], 499)
                    await self.assert_recovered(rpc, count)

    async def test_default_mode_still_logs_in_once_per_call(self):
        sql_rpc = SQLRPC(self.dsn)
        self.addCleanup(sql_rpc.close)
        for index in range(3):
            await sql_rpc.call(STOP, {'p_tag': f'one-shot-{index}'})
        self.assertEqual((self.relay.accepted, self.writes()), (3, 3))
        await until(lambda: self.role_sessions() == 0)

    async def test_mixed_reads_and_writes_reuse_at_most_max_sessions(self):
        sql_rpc = self.make()
        self.assertEqual((self.relay.accepted, self.role_sessions()), (0, 0))  # nothing before demand
        pids = set()
        for index in range(10):
            clean = await sql_rpc.call(DISCOVERY, {'p_tag': 'x'})
            pids.add(clean.pop('pid'))
            self.assertEqual(clean, {'isolation': 'read committed', 'timezone': 'UTC',
                                     'statement_timeout': '4500ms', 'lock_timeout': '4s',
                                     'search_path': 'pg_catalog, pg_temp', 'default_isolation': 'read committed',
                                     'custom_guc': '', 'prepared': 0, 'temp': False})
            decision = await sql_rpc.call('host_payment_authority', {'p_tag': 'x'})
            pids.add(decision['pid'])
            self.assertEqual(decision['isolation'], 'repeatable read')
            await sql_rpc.call(STOP, {'p_tag': f'stop-{index}'})
            await sql_rpc.call(COMMIT, {'p_computer': COMPUTER})
            self.assertEqual((await sql_rpc.headerless_credential_renew('good'))['binding'], ROW)
        self.assertEqual(self.writes(), 30)
        burst = await asyncio.gather(*(sql_rpc.call(STOP, {'p_tag': f'burst-{index}'}) for index in range(128)))
        self.assertEqual([item['written'] for item in burst], [f'burst-{index}' for index in range(128)])
        self.assertEqual(self.writes(), 158)
        self.assertLessEqual(len(pids), session_pool.MAX_SESSIONS)
        self.assertLessEqual(self.relay.accepted, session_pool.MAX_SESSIONS)
        self.assertLessEqual(self.relay.peak, session_pool.MAX_SESSIONS)
        self.assertEqual(sql_rpc._sessions.dials, self.relay.accepted)
        await until(lambda: self.idle_in_pool(sql_rpc) == self.role_sessions())
        self.assertEqual(self.role_sessions('idle in transaction'), 0)

    async def test_reset_all_preserves_plpgsql_cached_plans_and_clears_gucs_and_aborted_tx(self):
        self.admin.execute('alter sequence atum.plan_builds restart with 1')
        sql_rpc = self.make()
        # Single-session sequential calls: wait for pool return + RESET ALL between calls
        # so all 10 calls deterministically reuse the exact same backend session.
        seen_pids = set()
        plan_builds = set()
        for _ in range(10):
            rows = await sql_rpc.call('agent_runtime_host_enrollments', {})
            seen_pids.add(rows[0]['pid'])
            plan_builds.add(rows[0]['plan_build'])
            await until(lambda: self.idle_in_pool(sql_rpc) == 1)
        self.assertEqual(len(seen_pids), 1)
        self.assertEqual(self.relay.accepted, 1)
        # Cached PL/pgSQL plan survived 10 pooled calls + 10 RESET ALL resets!
        self.assertEqual(len(plan_builds), 1)

        # Leak every session GUC + REPEATABLE READ, then verify RESET ALL clears all of them
        # WITHOUT evicting the cached PL/pgSQL plan.
        decision = await sql_rpc.call('host_payment_authority', {'p_tag': 'leak'})
        self.assertEqual(decision['isolation'], 'repeatable read')
        await until(lambda: self.idle_in_pool(sql_rpc) == 1)
        # Also verify raw session search_path directly on the pooled connection (outside a SET search_path fn).
        with sql_rpc._connect() as conn:
            raw_search_path = conn.execute('show search_path').fetchone()[0]
            self.assertEqual(conn.execute('show idle_in_transaction_session_timeout').fetchone()[0], '5s')
        self.assertEqual(raw_search_path, '"$user", public')
        await until(lambda: self.idle_in_pool(sql_rpc) == 1)
        clean = await sql_rpc.call(DISCOVERY, {'p_tag': 'after-leak'})
        self.assertEqual(clean['pid'], next(iter(seen_pids)))
        self.assertEqual((clean['isolation'], clean['timezone'], clean['statement_timeout'],
                          clean['lock_timeout'], clean['default_isolation'],
                          clean['custom_guc'], clean['prepared'], clean['temp']),
                         ('read committed', 'UTC', '4500ms', '4s',
                          'read committed', '', 0, False))
        await until(lambda: self.idle_in_pool(sql_rpc) == 1)

        # Trigger an aborted transaction on the pooled session; pool rollback + RESET ALL
        # must leave the session clean and still preserve the cached PL/pgSQL plan.
        with self.assertRaises(Failure) as aborted:
            await sql_rpc.call(DISCOVERY, {'p_tag': 'abort_me'})
        self.assertEqual(aborted.exception.status, 403)
        await until(lambda: self.idle_in_pool(sql_rpc) == 1)
        after_abort = await sql_rpc.call('agent_runtime_host_enrollments', {})
        self.assertEqual(after_abort[0]['pid'], next(iter(seen_pids)))
        self.assertEqual(after_abort[0]['plan_build'], next(iter(plan_builds)))
        self.assertEqual(self.relay.accepted, 1)

        # Contrast proof: DISCARD ALL on a direct session DOES evict the cached plan.
        with psycopg.connect(self.dsn, autocommit=True) as direct:
            first = direct.execute('select atum.agent_runtime_host_enrollments()').fetchone()[0][0]['plan_build']
            direct.execute('RESET ALL')
            after_reset = direct.execute('select atum.agent_runtime_host_enrollments()').fetchone()[0][0]['plan_build']
            direct.execute('DISCARD ALL')
            after_discard = direct.execute('select atum.agent_runtime_host_enrollments()').fetchone()[0][0]['plan_build']
        self.assertEqual(after_reset, first)
        self.assertGreater(after_discard, first)

    async def test_pooled_host_read_zero_extra_logins_and_separate_committed_tx(self):
        sql_rpc = self.make()
        # Warm one pooled session.
        first = await sql_rpc.call('agent_runtime_host_enrollments', {})
        warm_pid = first[0]['pid']
        await until(lambda: self.idle_in_pool(sql_rpc) == 1)
        self.assertEqual(self.relay.accepted, 1)

        # 2-step host_read: enrollments -> snapshot on the warm pooled session (0 extra logins).
        host, snap = await sql_rpc.host_read(
            'agent_runtime_host_snapshot',
            lambda rows: (rows[0], {'p_tag': 'two-step'}),
        )
        self.assertEqual((host['pid'], snap['pid']), (warm_pid, warm_pid))
        self.assertNotEqual(host['xid'], snap['xid'])  # separate committed transactions
        self.assertEqual((host['isolation'], snap['isolation']), ('read committed', 'read committed'))
        self.assertEqual(self.relay.accepted, 1)
        await until(lambda: self.idle_in_pool(sql_rpc) == 1)

        # 3-step host_read with REPEATABLE READ payment-authority followup (0 extra logins).
        seen = {}
        def admit(rows):
            seen['enroll'] = rows[0]
            return rows[0], {'p_tag': 'three-step'}
        def followup(h, rows):
            seen['snap'] = rows
            return 'host_payment_authority', {'p_tag': 'decision'}
        _, decision = await sql_rpc.host_read('agent_runtime_host_snapshot', admit, followup=followup)
        self.assertEqual({seen['enroll']['pid'], seen['snap']['pid'], decision['pid']}, {warm_pid})
        self.assertEqual(len({seen['enroll']['xid'], seen['snap']['xid'], decision['xid']}), 3)
        self.assertEqual((seen['enroll']['isolation'], seen['snap']['isolation'], decision['isolation']),
                         ('read committed', 'read committed', 'repeatable read'))
        self.assertEqual(self.relay.accepted, 1)

        # After REPEATABLE READ followup, RESET ALL restored read committed for the next call.
        await until(lambda: self.idle_in_pool(sql_rpc) == 1)
        clean = await sql_rpc.call(DISCOVERY, {'p_tag': 'post-host-read'})
        self.assertEqual((clean['pid'], clean['isolation'], clean['timezone']), (warm_pid, 'read committed', 'UTC'))
        self.assertEqual(self.relay.accepted, 1)

        # Silent peer during pooled host_read aborts at deadline, discards dead socket, and recovers cleanly.
        await until(lambda: self.idle_in_pool(sql_rpc) == 1)
        sql_rpc.call_timeout_seconds = 0.3
        self.relay.silence_on = b'agent_runtime_host_snapshot'
        started = time.monotonic()
        with self.assertRaises(Failure) as caught:
            await sql_rpc.host_read('agent_runtime_host_snapshot', lambda rows: (rows[0], {'p_tag': 'silent'}))
        self.assertLess(time.monotonic() - started, 0.7)
        self.assertEqual((caught.exception.code, caught.exception.status), ('authority_unavailable', 503))
        await until(lambda: not self.relay.live, timeout=0.6)
        self.relay.silence_on = None
        sql_rpc.call_timeout_seconds = 5.0
        # Wait out cooldown if triggered by IO timeout, then verify clean recovery.
        await asyncio.sleep(0.05)
        sql_rpc._sessions._dial_after = 0.0
        recovered_host, recovered_snap = await sql_rpc.host_read(
            'agent_runtime_host_snapshot',
            lambda rows: (rows[0], {'p_tag': 'recovered'}),
        )
        self.assertEqual(recovered_host['pid'], recovered_snap['pid'])
        self.assertNotEqual(recovered_host['xid'], recovered_snap['xid'])

    async def test_pooled_token_pull_releases_db_session_before_outbound_http(self):
        from auth import Enrollment
        from app import Bridge, VERSION
        import hashlib
        from test_http import INC, OWNER, TOKEN
        import token_pull

        sql_rpc = self.make()
        digest = hashlib.sha256(TOKEN.encode()).hexdigest()
        enrollment = Enrollment(COMPUTER, INC, digest, frozenset([OWNER]))
        bridge = Bridge(sql_rpc, [enrollment], dynamic=False)
        headers = {
            'x-atum-contract-version': VERSION,
            'authorization': 'Bearer ' + TOKEN,
            'x-atum-computer': COMPUTER,
            'x-atum-incarnation': INC,
            'x-atum-host-profile': PAYMENT_AUTHORITY_PROFILE,
            'x-atum-runtime-credential': 'good',
        }
        in_http = asyncio.Event()
        release_http = asyncio.Event()

        async def slow_http_reader(hdrs, payload):
            in_http.set()
            await release_http.wait()
            return {'token': 'minted-over-http'}

        bridge.matrix_read = slow_http_reader
        body = {'owner': OWNER, 'agent': ROW['agent'], 'generation': ROW['generation']}
        task = asyncio.create_task(token_pull.matrix_read(bridge, headers, body))
        await asyncio.wait_for(in_http.wait(), 2.0)

        # While outbound HTTP is blocked, ZERO DB sessions are checked out or idle-in-transaction!
        await until(lambda: self.idle_in_pool(sql_rpc) == self.role_sessions() and self.role_sessions() >= 1)
        self.assertEqual(self.role_sessions('idle in transaction'), 0)
        # All MAX_SESSIONS pool slots are concurrently usable while outbound HTTP is in flight!
        concurrent = await asyncio.gather(*(sql_rpc.call(DISCOVERY, {'p_tag': f'c-{i}'})
                                            for i in range(session_pool.MAX_SESSIONS)))
        self.assertEqual(len(concurrent), session_pool.MAX_SESSIONS)
        await until(lambda: self.idle_in_pool(sql_rpc) == self.role_sessions() >= 1)
        dials_before_postcheck = self.relay.accepted

        release_http.set()
        result = await asyncio.wait_for(task, 2.0)
        self.assertEqual(result, {'token': 'minted-over-http'})
        # Post-check reused a warm pooled session with ZERO new logins!
        self.assertEqual(self.relay.accepted, dials_before_postcheck)

    async def test_payment_floor_is_read_fresh_and_renewal_rolls_back(self):
        sql_rpc = self.make()
        await sql_rpc.headerless_credential_renew('good')
        self.assertEqual(self.writes('renew'), 1)

        def commit_out_of_band(computer):
            with psycopg.connect(self.admin_dsn, autocommit=True) as other:
                other.execute('insert into atum.floor values (%s, %s)', (computer, PAYMENT_AUTHORITY_PROFILE))

        with self.assertRaises(Failure) as caught:
            await sql_rpc._run('headerless_credential_renew', sql_rpc._headerless_credential_renew, 'good',
                               _after_renew=commit_out_of_band)
        self.assertEqual((caught.exception.code, caught.exception.status), ('credential_denied', 403))
        self.assertEqual(self.writes('renew'), 1)  # the renewal on the reused session rolled back
        with self.assertRaises(Failure) as caught:
            await sql_rpc.headerless_credential_renew('good')
        self.assertEqual(caught.exception.status, 403)
        self.assertEqual(self.writes('renew'), 1)
        self.admin.execute('truncate atum.floor')  # no decision was cached: the next call reads it again
        await sql_rpc.headerless_credential_renew('good')
        self.assertEqual(self.writes('renew'), 2)
        with self.assertRaises(Failure) as caught:
            await sql_rpc.headerless_credential_renew('revoked')
        self.assertEqual((caught.exception.code, caught.exception.status), ('credential_denied', 403))
        self.assertLessEqual(self.relay.accepted, 2)

    async def test_outage_dials_once_per_cooldown_and_never_in_the_background(self):
        with patch.object(session_pool, 'DIAL_COOLDOWN_SECONDS', 0.5):
            sql_rpc = self.make()
            self.relay.refuse = True
            started = time.monotonic()
            with self.assertLogs('atum_cloud_host_bridge', 'WARNING') as logs:
                for _ in range(10):
                    await asyncio.gather(*(self.unavailable(sql_rpc.call(DISCOVERY, {'p_tag': 'x'}))
                                           for _ in range(32)))
            elapsed = time.monotonic() - started
            self.assertLess(elapsed, 5)  # failures are answered fast, not at each deadline
            self.assertLessEqual(self.relay.accepted, 1 + int(elapsed / 0.5))  # one-shot would dial 320 times
            self.assertEqual(set(logs.output), {'WARNING:atum_cloud_host_bridge:sql_session_dial_failed'})
            dials = self.relay.accepted
            self.relay.refuse = False
            await asyncio.sleep(1.2)
            self.assertEqual(self.relay.accepted, dials)  # the server is back; nothing redials without a call
            self.assertEqual((await sql_rpc.call(STOP, {'p_tag': 'back'}))['written'], 'back')
            self.assertEqual(self.relay.accepted, dials + 1)

    async def test_stale_idle_sessions_are_replaced_before_any_statement(self):
        n = session_pool.MAX_SESSIONS
        sql_rpc = self.make()
        await self.warm_pool(sql_rpc)
        self.relay.kill_all()
        self.assertEqual((await sql_rpc.call(STOP, {'p_tag': 'after'}))['written'], 'after')
        self.assertEqual(self.writes('after'), 1)
        self.assertLessEqual(self.relay.accepted, n * 2)  # at most one new dial per lost session
        self.assertLessEqual(self.relay.peak, n)

    async def test_session_lost_under_a_statement_fails_once_without_replay(self):
        with patch.object(session_pool, 'DIAL_COOLDOWN_SECONDS', 0.6):
            sql_rpc = self.make()
            with self.assertLogs('atum_cloud_host_bridge', 'WARNING') as logs:
                call = asyncio.ensure_future(sql_rpc.call(STOP, {'p_tag': 'lost', 'p_seconds': 1.0}))
                await until(lambda: self.role_sessions('active') == 1)
                self.relay.kill_all()
                await self.unavailable(call)
                dials = self.relay.accepted
                await self.unavailable(sql_rpc.call(STOP, {'p_tag': 'cooling'}))  # no redial inside the cooldown
            self.assertEqual(logs.output, ['WARNING:atum_cloud_host_bridge:sql_session_lost'])
            self.assertEqual(self.relay.accepted, dials)
            await asyncio.sleep(0.8)
            self.assertEqual(self.relay.accepted, dials)
            await until(lambda: self.role_sessions() == 0)
            self.assertEqual((await sql_rpc.call(STOP, {'p_tag': 'recovered'}))['written'], 'recovered')
            self.assertEqual(self.relay.accepted, dials + 1)
            self.assertEqual((self.writes('lost'), self.writes('cooling'), self.writes('recovered')), (0, 0, 1))

    async def test_lost_commit_reply_is_reported_once_and_never_replayed(self):
        with patch.object(session_pool, 'DIAL_COOLDOWN_SECONDS', 0.3):
            sql_rpc = self.make()
            await sql_rpc.call(DISCOVERY, {'p_tag': 'x'})
            await until(lambda: self.idle_in_pool(sql_rpc) == 1)
            self.relay.drop_reply_to = b'COMMIT'
            with self.assertLogs('atum_cloud_host_bridge', 'WARNING'):
                await self.unavailable(sql_rpc.call(STOP, {'p_tag': 'ack'}))
            # The commit is durable although the caller was told unavailable: the
            # outcome is ambiguous to the caller and the bridge sent it exactly once.
            await asyncio.sleep(0.5)
            self.assertEqual(self.writes('ack'), 1)
            self.assertEqual((await sql_rpc.call(STOP, {'p_tag': 'next'}))['written'], 'next')
            self.assertEqual((self.writes('ack'), self.writes('next')), (1, 1))

    async def silent_pair(self, marker, durable, *, caller_timeout=3.0):
        n = session_pool.MAX_SESSIONS
        sql_rpc = self.make()
        await self.warm_pool(sql_rpc)
        sql_rpc.call_timeout_seconds = caller_timeout
        with patch.object(session_pool, 'IO_TIMEOUT_SECONDS', 0.4), \
             patch.object(session_pool, 'DIAL_COOLDOWN_SECONDS', 0.4):
            self.relay.silence_on = marker
            results = await asyncio.gather(*(sql_rpc.call(STOP, {'p_tag': f'silent-{i}'}) for i in range(n)),
                                           return_exceptions=True)
            await until(lambda: self.relay.silent_peers == n, timeout=1)
            self.relay.silence_on = None  # existing peers stay silent forever
            for i, result in enumerate(results):
                if marker == b'RESET ALL':
                    self.assertEqual(result, {'written': f'silent-{i}'})
                else:
                    self.assertIsInstance(result, Failure)
                    self.assertEqual(result.status, 503)
            await until(lambda: self.role_sessions() == 0, timeout=1.5)
            await self.unavailable(sql_rpc.call(STOP, {'p_tag': 'cooling'}))
            await asyncio.sleep(0.5)
            self.assertEqual(self.relay.accepted, n)
            self.assertEqual((await sql_rpc.call(STOP, {'p_tag': 'back'}))['written'], 'back')
            self.assertEqual(self.relay.accepted, n + 1)
            self.assertEqual(self.writes('cooling'), 0)
            self.assertEqual([self.writes(f'silent-{i}') for i in range(n)], [durable] * n)

    async def test_two_silent_checkout_checks(self):
        await self.silent_pair(b'Q\x00\x00\x00\x05\x00', 0)  # empty simple query

    async def test_two_silent_statements(self):
        # Exercise the pool I/O timeout before the longer RPC deadline.
        await self.silent_pair(b'host_bridge_stop', 0)

    async def test_two_silent_commit_replies(self):
        await self.silent_pair(b'COMMIT', 1)

    async def test_two_silent_resets(self):
        await self.silent_pair(b'RESET ALL', 1)

    async def test_short_caller_reset_deadline_does_not_block_live_waiters(self):
        sql_rpc = self.make(call_timeout_seconds=0.3)
        self.relay.delay_reply_to = (b'RESET ALL', 0.6)
        self.assertEqual(await sql_rpc.call(STOP, {'p_tag': 'short'}), {'written': 'short'})
        await until(lambda: sql_rpc._sessions._pool.get_stats()['pool_size'] == 0, timeout=1)
        self.relay.delay_reply_to = None
        sql_rpc.call_timeout_seconds = 5
        self.assertEqual(await sql_rpc.call(STOP, {'p_tag': 'live'}), {'written': 'live'})

    async def test_slow_reset_stays_off_the_caller_and_inside_the_cap(self):
        n = session_pool.MAX_SESSIONS
        sql_rpc = self.make()
        await sql_rpc.call(DISCOVERY, {'p_tag': 'x'})
        await until(lambda: self.idle_in_pool(sql_rpc) == 1)
        self.relay.delay_reply_to = (b'RESET ALL', 0.6)
        started = time.monotonic()
        await sql_rpc.call(STOP, {'p_tag': 'reset-0'})
        self.assertLess(time.monotonic() - started, 0.4)  # the caller does not wait for the reset
        await asyncio.gather(*(sql_rpc.call(STOP, {'p_tag': f'reset-{index}'}) for index in range(1, 7)))
        self.relay.delay_reply_to = None
        self.assertEqual(self.writes(), 7)
        self.assertLessEqual(self.relay.accepted, n)  # a session being reset still counts toward the cap
        self.assertLessEqual(self.relay.peak, n)
        clean = await sql_rpc.call(DISCOVERY, {'p_tag': 'x'})
        self.assertEqual((clean['prepared'], clean['temp'], clean['timezone']), (0, False, 'UTC'))

    async def test_caller_timeout_discards_busy_sessions_before_commit(self):
        n = session_pool.MAX_SESSIONS
        sql_rpc = self.make()
        # Warm all MAX_SESSIONS slots first so every slow call deterministically
        # checks out a live session and enters pg_sleep(1.0) before the 0.3s deadline.
        await self.warm_pool(sql_rpc)
        sql_rpc.call_timeout_seconds = 0.3
        with self.assertLogs('atum_cloud_host_bridge', 'WARNING') as logs:
            results = await asyncio.gather(
                *(sql_rpc.call(STOP, {'p_tag': f'slow-{index}', 'p_seconds': 1.0}) for index in range(n)),
                sql_rpc.call(STOP, {'p_tag': 'queued'}), return_exceptions=True)
        for failure in results:
            self.assertEqual((failure.code, failure.status), ('authority_unavailable', 503))
        self.assertEqual(logs.output, ['WARNING:atum_cloud_host_bridge:sql_rpc_timeout name=host_bridge_stop'] * (n + 1))
        await until(lambda: self.role_sessions() == 0)
        # No COMMIT after a deadline. No timed-out session may be reused.
        self.assertEqual([self.writes(f'slow-{i}') for i in range(n)] + [self.writes('queued')], [0] * (n + 1))
        self.assertEqual(self.role_sessions('idle in transaction'), 0)
        dials_before_next = self.relay.accepted
        self.assertLessEqual(dials_before_next, n + 1)
        sql_rpc.call_timeout_seconds = 5
        self.assertEqual((await sql_rpc.call(STOP, {'p_tag': 'next'}))['written'], 'next')
        self.assertEqual(self.relay.accepted, dials_before_next + 1)

    async def test_abandoned_host_commit_waiting_on_the_lock_never_writes(self):
        sql_rpc = self.make()
        holder = psycopg.connect(self.admin_dsn, autocommit=True)
        self.addCleanup(holder.close)
        waiting = "select count(*) from pg_locks where locktype = 'advisory' and not granted"
        for leave in ('timeout', 'cancel'):
            holder.execute('select pg_advisory_lock(hashtext(%s), hashtext(%s))', (HOST_COMMIT_LOCK_DOMAIN, leave))
            sql_rpc.call_timeout_seconds = 0.6 if leave == 'timeout' else 5
            call = asyncio.ensure_future(sql_rpc.call(COMMIT, {'p_computer': leave}))
            await until(lambda: self.one(waiting) == 1)
            if leave == 'timeout':
                with self.assertLogs('atum_cloud_host_bridge', 'WARNING'):
                    await self.unavailable(call)
            else:
                call.cancel()
                with self.assertRaises(asyncio.CancelledError):
                    await call
            self.assertEqual(self.one(waiting), 1)  # the statement already sent is still waiting
            holder.execute('select pg_advisory_unlock_all()')
            # Only the deadline aborts this non-droppable transaction mid-wait.
            await until(lambda: self.role_sessions() == (0 if leave == 'timeout' else 1))
            await until(lambda: self.one(waiting) == 0)
            self.assertEqual(self.writes('commit:' + leave), 0)
        # Releasing the advisory lock precedes rollback and async reset.
        # Check reuse only when the cancelled call's session is available.
        await until(lambda: self.idle_in_pool(sql_rpc) == 1)
        sql_rpc.call_timeout_seconds = 5
        await sql_rpc.call(COMMIT, {'p_computer': 'live'})
        self.assertEqual((self.writes('commit:live'), self.relay.accepted), (1, 2))

    async def test_idle_sessions_close_and_reopen_only_on_demand(self):
        n = session_pool.MAX_SESSIONS
        with patch.object(session_pool, 'IDLE_SWEEP_SECONDS', 0.2):
            sql_rpc = self.make()
        await asyncio.gather(*(sql_rpc.call(STOP, {'p_tag': f'idle-{i}', 'p_seconds': 0.1}) for i in range(n)))
        self.assertEqual(self.relay.accepted, n)
        await until(lambda: self.role_sessions() == 0, timeout=4)
        await asyncio.sleep(0.5)
        self.assertEqual(self.relay.accepted, n)
        await sql_rpc.call(STOP, {'p_tag': 'c'})
        self.assertEqual(self.relay.accepted, n + 1)

    async def test_expired_session_is_not_replaced_until_a_caller_needs_one(self):
        sql_rpc = self.make()
        sql_rpc._sessions._pool.max_lifetime = 0.2  # the pool's own maximum session age
        await sql_rpc.call(STOP, {'p_tag': 'young'})
        await asyncio.sleep(0.3)
        await sql_rpc.call(STOP, {'p_tag': 'old'})  # returned past its age: the pool closes it
        await until(lambda: self.role_sessions() == 0)
        await asyncio.sleep(0.3)
        self.assertEqual(self.relay.accepted, 1)  # no replacement while nobody is waiting
        await sql_rpc.call(STOP, {'p_tag': 'new'})
        self.assertEqual((self.relay.accepted, self.writes()), (2, 3))

    async def test_shutdown_fences_host_commit_after_lock(self):
        sql_rpc = self.make()
        self.admin.execute('select pg_advisory_lock(hashtext(%s), hashtext(%s))', (HOST_COMMIT_LOCK_DOMAIN, COMPUTER))
        call = asyncio.create_task(sql_rpc.call(COMMIT, {'p_computer': COMPUTER}))
        await until(lambda: self.one("select count(*) from pg_locks where locktype = 'advisory' and not granted") == 1)
        sql_rpc.close()
        self.admin.execute('select pg_advisory_unlock_all()')
        await self.unavailable(call)
        await until(lambda: self.role_sessions() == 0)
        self.assertEqual(self.writes(), 0)

    async def test_shutdown_before_final_floor_rolls_back_renewal(self):
        sql_rpc = self.make()
        await self.unavailable(sql_rpc._run('headerless_credential_renew', sql_rpc._headerless_credential_renew,
                                            'good', _after_renew=lambda _: sql_rpc.close()))
        await until(lambda: self.role_sessions() == 0)
        self.assertEqual(self.writes('renew'), 0)

    async def test_shutdown_closes_idle_sessions_and_lets_a_running_call_finish(self):
        sql_rpc = self.make()
        running = asyncio.ensure_future(sql_rpc.call(STOP, {'p_tag': 'running', 'p_seconds': 0.6}))
        await until(lambda: self.role_sessions('active') == 1)
        await sql_rpc.call(DISCOVERY, {'p_tag': 'x'})
        await until(lambda: self.idle_in_pool(sql_rpc) == 1)
        dials = self.relay.accepted
        sql_rpc.close()
        await until(lambda: self.role_sessions() == 1)  # the idle session is gone at once
        await self.unavailable(sql_rpc.call(STOP, {'p_tag': 'late'}))
        self.assertEqual((await running)['written'], 'running')
        await until(lambda: self.role_sessions() == 0)
        self.assertEqual((self.writes('running'), self.writes('late'), self.relay.accepted), (1, 0, dials))


if __name__ == '__main__':
    unittest.main()
