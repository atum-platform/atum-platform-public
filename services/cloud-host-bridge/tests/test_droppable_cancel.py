"""Stage 1 droppable cancellation and caller deadline clamp tests.

Covers:
- Strict DROPPABLE route scoping (`runtime/credential/renew`, `runtime/payment-authority` only)
- `X-Atum-Deadline-Ms` header validation (1..15000, duplicates, malformed, absent, non-droppable ignore)
- `CALLER` ContextVar hygiene across success, disconnect (499), timeout (503), and admission refusal (400)
- Queued call drop before SQL starts on client disconnect (default mode and session-pool mode)
- Multi-call `runtime/payment-authority` stopping between SQL calls when caller departs
- Headerless `runtime/credential/renew` (`_headerless_credential_renew`) stopping before SQL and rolling back before COMMIT
- Real PostgreSQL statement cancellation via `SET LOCAL statement_timeout`
  and verification that `statement_timeout` resets to 4500ms after both COMMIT and ROLLBACK
- Real PostgreSQL rollback when caller departs before COMMIT
- Non-droppable routes (`runtime/stop`, `host/payment-authority/commit`, `runtime/credential/check`) unaffected
- Real `uvicorn` loopback disconnect propagation and zero false disconnects on healthy calls
"""
import asyncio
import hashlib
import http.client
import json
import os
import re
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest.mock import patch
import urllib.error
import urllib.request

sys.path.insert(0, str(Path(__file__).resolve().parent))
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import app as app_module  # noqa: E402
import rpc as rpc_module  # noqa: E402
from app import Bridge, DEADLINE_HEADER, DROPPABLE, PAYMENT_AUTHORITY_PROFILE, VERSION, create_app  # noqa: E402
from auth import Enrollment  # noqa: E402
from errors import Failure  # noqa: E402
from rpc import CALLER, HOST_COMMIT_LOCK_DOMAIN, SQLRPC, STATEMENT_TIMEOUT_MS  # noqa: E402
from test_http import AGENT, COMPUTER, INC, OWNER, ROW, TOKEN  # noqa: E402
from test_payment_authority import PG_BIN, free_port, valid_decision  # noqa: E402
from test_sql_session_pool import until  # noqa: E402

try:
    import fastapi  # noqa: F401
    FASTAPI = True
except ImportError:
    FASTAPI = False

try:
    import uvicorn  # noqa: F401
    UVICORN = True
except ImportError:
    UVICORN = False

try:
    import psycopg
    import psycopg_pool  # noqa: F401
    DRIVER = True
except ImportError:
    DRIVER = False

DIGEST = hashlib.sha256(TOKEN.encode()).hexdigest()
ROLE_PASSWORD = 'D' * 48
ENROLLMENT_ROW = {'computer': COMPUTER, 'incarnation': INC, 'digest': DIGEST, 'owners': [OWNER]}
DECISION = valid_decision()
COMMIT_REPLY = {'profile': PAYMENT_AUTHORITY_PROFILE, 'cleanupArmed': False}
HOST_HEADERS = (
    ('content-type', 'application/json'),
    ('x-atum-contract-version', VERSION),
    ('authorization', 'Bearer ' + TOKEN),
    ('x-atum-computer', COMPUTER),
    ('x-atum-incarnation', INC),
    ('x-atum-host-profile', PAYMENT_AUTHORITY_PROFILE),
)
RENEW_HEADERS = (
    ('content-type', 'application/json'),
    ('x-atum-contract-version', VERSION),
    ('authorization', 'Bearer good'),
    ('x-atum-host-profile', PAYMENT_AUTHORITY_PROFILE),
)
HEADERLESS_RENEW_HEADERS = (
    ('content-type', 'application/json'),
    ('x-atum-contract-version', VERSION),
    ('authorization', 'Bearer good'),
)
DECISION_BODY = {'owner': OWNER, 'agent': AGENT, 'generation': 1}


async def asgi_post(app, path, headers, body, *, disconnect=None):
    """Drive an ASGI app directly with exact header pairs and deterministic disconnect."""
    raw_body = json.dumps(body).encode() if not isinstance(body, (bytes, bytearray)) else bytes(body)
    scope = {
        'type': 'http',
        'asgi': {'version': '3.0'},
        'http_version': '1.1',
        'method': 'POST',
        'scheme': 'http',
        'path': path,
        'raw_path': path.encode(),
        'query_string': b'',
        'headers': [(k.lower().encode(), v.encode()) for k, v in headers],
        'client': ('127.0.0.1', 50000),
        'server': ('127.0.0.1', 8080),
    }
    body_sent = False

    async def receive():
        nonlocal body_sent
        if not body_sent:
            body_sent = True
            return {'type': 'http.request', 'body': raw_body, 'more_body': False}
        if disconnect is not None:
            await disconnect.wait()
            return {'type': 'http.disconnect'}
        await asyncio.Future()

    status = None
    resp_headers = {}
    chunks = bytearray()

    async def send(message):
        nonlocal status
        if message['type'] == 'http.response.start':
            status = message['status']
            resp_headers.update({k.decode().lower(): v.decode() for k, v in message.get('headers', [])})
        elif message['type'] == 'http.response.body':
            chunks.extend(message.get('body', b''))

    await app(scope, receive, send)
    payload = json.loads(chunks) if chunks else {}
    return status, resp_headers, payload


class RecordingFakeRPC:
    """Async RPC stand-in that observes CALLER ContextVar and supports gated steps."""

    def __init__(self):
        self.calls = []
        self.seen_callers = []
        self.gates = {}
        self.entered = {}
        self.fail_on = {}

    async def call(self, name, params):
        self.calls.append(name)
        self.seen_callers.append((name, CALLER.get()))
        if name in self.entered:
            self.entered[name].set()
        if name in self.gates:
            await self.gates[name].wait()
        if name in self.fail_on:
            raise self.fail_on[name]
        if name == 'agent_runtime_host_enrollments':
            return [ENROLLMENT_ROW]
        if name == 'agent_runtime_host_snapshot':
            return [ROW]
        if name == 'host_payment_authority':
            return DECISION
        if name == 'host_payment_authority_commit':
            return COMMIT_REPLY
        if name == 'host_payment_authority_floor':
            return None
        if name == 'agent_runtime_credential_check':
            return ROW
        if name == 'agent_runtime_credential_renew':
            return {'expires_at': '2099-01-01T00:00:00Z', 'binding': ROW}
        return ROW


@unittest.skipUnless(FASTAPI, 'fastapi required')
class HeaderAndScopingTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.rpc = RecordingFakeRPC()
        self.bridge = Bridge(
            self.rpc,
            [Enrollment(COMPUTER, INC, DIGEST, frozenset([OWNER]))],
            dynamic=True,
        )
        self.app = create_app(self.bridge)

    def test_droppable_route_set_is_strictly_scoped(self):
        self.assertEqual(DROPPABLE, frozenset(('runtime/credential/renew', 'runtime/payment-authority')))
        self.assertEqual(DEADLINE_HEADER, 'x-atum-deadline-ms')
        self.assertEqual(STATEMENT_TIMEOUT_MS, 4500)

    async def test_deadline_header_validation_on_droppable_routes(self):
        # Valid boundary and typical values on both droppable routes.
        for val in ('1', '250', '4500', '15000'):
            status, headers, payload = await asgi_post(
                self.app, '/v1/runtime/credential/renew',
                RENEW_HEADERS + ((DEADLINE_HEADER, val),), {})
            self.assertEqual(status, 200, val)
            self.assertEqual(headers['x-atum-contract-version'], VERSION)
            self.assertEqual(headers['cache-control'], 'no-store')
            self.assertIn('expires_at', payload['data'])
            self.assertIsNone(CALLER.get())

            status, _, payload = await asgi_post(
                self.app, '/v1/runtime/payment-authority',
                HOST_HEADERS + ((DEADLINE_HEADER, val),), DECISION_BODY)
            self.assertEqual(status, 200, val)
            self.assertEqual(payload['data']['decision'], 'authorized')
            self.assertIsNone(CALLER.get())

        # Absent header (backward compatibility: old host + new bridge).
        self.rpc.calls.clear()
        self.rpc.seen_callers.clear()
        status, _, _ = await asgi_post(self.app, '/v1/runtime/credential/renew', RENEW_HEADERS, {})
        self.assertEqual(status, 200)
        self.assertEqual(self.rpc.seen_callers[-1], ('agent_runtime_credential_renew', rpc_module.DROPPABLE))
        self.assertIsNone(CALLER.get())

        # Invalid / out-of-range values rejected with standard 400 admission refusal, zero SQL calls.
        for bad in ('0', '00', '0100', '15001', '999999', '9' * 5000, '-1', 'abc', '', ' 100', '100 ', '1.5', '+100'):
            self.rpc.calls.clear()
            for path, hdrs, body in (
                ('/v1/runtime/credential/renew', RENEW_HEADERS, {}),
                ('/v1/runtime/payment-authority', HOST_HEADERS, DECISION_BODY),
            ):
                status, _, payload = await asgi_post(
                    self.app, path, hdrs + ((DEADLINE_HEADER, bad),), body)
                self.assertEqual(status, 400, (path, bad))
                self.assertEqual(payload['error'], {
                    'kind': 'refused', 'code': 'invalid_request', 'retryable': False,
                })
                self.assertEqual(self.rpc.calls, [], (path, bad))
                self.assertIsNone(CALLER.get())

        # Only the two routes that consume the header reject duplicates.
        for path, hdrs, body in (
            ('/v1/runtime/credential/renew', RENEW_HEADERS, {}),
            ('/v1/runtime/payment-authority', HOST_HEADERS, DECISION_BODY),
        ):
            self.rpc.calls.clear()
            dup = hdrs + ((DEADLINE_HEADER, '1000'), (DEADLINE_HEADER, '2000'))
            status, _, payload = await asgi_post(self.app, path, dup, body)
            self.assertEqual(status, 400, path)
            self.assertEqual(payload['error']['code'], 'invalid_request')
            self.assertEqual(self.rpc.calls, [])
            self.assertIsNone(CALLER.get())

    async def test_non_droppable_routes_ignore_deadline_and_survive_disconnect(self):
        # Deadline headers (even duplicate, invalid or tiny) are ignored on non-droppable routes,
        # and CALLER stays None throughout execution.
        for path, hdrs, body, expected_rpc in (
            ('/v1/runtime/stop', HOST_HEADERS, DECISION_BODY, 'host_bridge_stop'),
            ('/v1/host/payment-authority/commit', HOST_HEADERS, {}, 'host_payment_authority_commit'),
            ('/v1/runtime/credential/check', RENEW_HEADERS, {}, 'agent_runtime_credential_check'),
        ):
            for values in (('1',), ('not-a-number',), ('99999',), ('1', '2')):
                self.rpc.calls.clear()
                self.rpc.seen_callers.clear()
                status, _, _ = await asgi_post(
                    self.app, path, hdrs + tuple((DEADLINE_HEADER, v) for v in values), body)
                self.assertEqual(status, 200, (path, values))
                self.assertIn(expected_rpc, self.rpc.calls)
                self.assertTrue(all(caller is None for _, caller in self.rpc.seen_callers))

        # Disconnect while non-droppable route is running does NOT cancel it.
        for path, hdrs, body, gate_rpc in (
            ('/v1/runtime/stop', HOST_HEADERS, DECISION_BODY, 'host_bridge_stop'),
            ('/v1/host/payment-authority/commit', HOST_HEADERS, {}, 'host_payment_authority_commit'),
            ('/v1/runtime/credential/check', RENEW_HEADERS, {}, 'agent_runtime_credential_check'),
        ):
            self.rpc.calls.clear()
            self.rpc.gates = {gate_rpc: asyncio.Event()}
            self.rpc.entered = {gate_rpc: asyncio.Event()}
            disconnect = asyncio.Event()
            req = asyncio.create_task(asgi_post(self.app, path, hdrs, body, disconnect=disconnect))
            await self.rpc.entered[gate_rpc].wait()
            disconnect.set()
            await asyncio.sleep(0.05)
            self.assertFalse(req.done(), f'non-droppable {path} must not cancel on disconnect')
            self.rpc.gates[gate_rpc].set()
            status, _, _ = await req
            self.assertEqual(status, 200)
            self.assertIn(gate_rpc, self.rpc.calls)
            self.assertIsNone(CALLER.get())

    async def test_multi_call_payment_authority_stops_between_calls_on_disconnect(self):
        # Disconnect arrives while call #1 (agent_runtime_host_enrollments) is blocked.
        # Calls #2 (snapshot) and #3 (host_payment_authority) must never start.
        self.rpc.gates = {'agent_runtime_host_enrollments': asyncio.Event()}
        self.rpc.entered = {'agent_runtime_host_enrollments': asyncio.Event()}
        disconnect = asyncio.Event()
        req = asyncio.create_task(asgi_post(
            self.app, '/v1/runtime/payment-authority', HOST_HEADERS, DECISION_BODY, disconnect=disconnect))
        await self.rpc.entered['agent_runtime_host_enrollments'].wait()
        disconnect.set()
        status, _, _ = await req
        self.assertEqual(status, 499)
        self.assertEqual(self.rpc.calls, ['agent_runtime_host_enrollments'])
        self.assertIsNone(CALLER.get())

        # Also check disconnect between snapshot (#2) and host_payment_authority (#3).
        self.rpc.calls.clear()
        self.rpc.gates = {'agent_runtime_host_snapshot': asyncio.Event()}
        self.rpc.entered = {'agent_runtime_host_snapshot': asyncio.Event()}
        disconnect = asyncio.Event()
        req = asyncio.create_task(asgi_post(
            self.app, '/v1/runtime/payment-authority', HOST_HEADERS, DECISION_BODY, disconnect=disconnect))
        await self.rpc.entered['agent_runtime_host_snapshot'].wait()
        disconnect.set()
        status, _, _ = await req
        self.assertEqual(status, 499)
        self.assertEqual(self.rpc.calls, ['agent_runtime_host_enrollments', 'agent_runtime_host_snapshot'])
        self.assertIsNone(CALLER.get())

    async def test_caller_contextvar_reset_after_503_failure(self):
        self.rpc.fail_on = {'agent_runtime_credential_renew': Failure('authority_unavailable', 503)}
        status, _, payload = await asgi_post(
            self.app, '/v1/runtime/credential/renew',
            RENEW_HEADERS + ((DEADLINE_HEADER, '500'),), {})
        self.assertEqual(status, 503)
        self.assertEqual(payload['error']['code'], 'authority_unavailable')
        self.assertTrue(payload['error']['retryable'])
        self.assertIsNone(CALLER.get())


FIXTURE_SQL = """
create schema atum;
create table atum.writes(tag text not null);
create table atum.statements(fn text not null, stmt_timeout text not null);
create table atum.floor(computer text primary key, profile text);
create table atum.lock_rows(id text primary key, touched int not null default 0);
insert into atum.lock_rows(id) values ('renew'), ('decision');

create function atum.agent_runtime_host_enrollments() returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  insert into atum.statements values ('enrollments', current_setting('statement_timeout'));
  return %(enrollments)s::jsonb;
end $$;

create function atum.agent_runtime_host_snapshot(p_computer text, p_incarnation text, p_digest text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  insert into atum.statements values ('snapshot', current_setting('statement_timeout'));
  return %(snapshot)s::jsonb;
end $$;

create function atum.host_payment_authority(p_computer text, p_incarnation text, p_digest text,
    p_owner text, p_agent text, p_generation bigint) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  insert into atum.statements values ('decision', current_setting('statement_timeout'));
  if exists (select 1 from atum.floor where computer = p_computer) then
    raise exception 'runtime_host_denied';
  end if;
  perform 1 from atum.lock_rows where id = 'decision' for update;
  return %(decision)s::jsonb;
end $$;

create function atum.host_payment_authority_commit(p_computer text, p_incarnation text, p_digest text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  insert into atum.statements values ('commit', current_setting('statement_timeout'));
  insert into atum.writes values ('commit');
  return %(commit_reply)s::jsonb;
end $$;

create function atum.host_payment_authority_floor(p_computer text) returns text
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  insert into atum.statements values ('floor', current_setting('statement_timeout'));
  return (select profile from atum.floor where computer = p_computer);
end $$;

create function atum.agent_runtime_credential_check(p_credential text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  insert into atum.statements values ('check', current_setting('statement_timeout'));
  if p_credential <> 'good' then raise exception 'runtime_credential_denied'; end if;
  return %(row)s::jsonb;
end $$;

create function atum.agent_runtime_credential_renew(p_credential text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  insert into atum.statements values ('renew', current_setting('statement_timeout'));
  update atum.lock_rows set touched = touched + 1 where id = 'renew';
  insert into atum.writes values ('renew');
  return jsonb_build_object('expires_at', '2099-01-01T00:00:00Z', 'binding', %(row)s::jsonb);
end $$;

create function atum.host_bridge_stop(p_computer text, p_incarnation text, p_digest text,
    p_owner text, p_agent text, p_generation bigint) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  insert into atum.statements values ('stop', current_setting('statement_timeout'));
  perform 1 from atum.lock_rows where id = 'renew' for update;
  insert into atum.writes values ('stop');
  return %(row)s::jsonb;
end $$;

create function atum.agent_runtime_host_discovery(p_tag text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  return jsonb_build_object('statement_timeout', current_setting('statement_timeout'));
end $$;

revoke all on all functions in schema atum from public;
create role atum_host_bridge login password %(password)s connection limit 20;
grant usage on schema atum to atum_host_bridge;
grant execute on all functions in schema atum to atum_host_bridge;
"""


class UvicornThread:
    """Runs real uvicorn on loopback inside a daemon thread with clean shutdown."""

    def __init__(self, app, port, *, http_impl='h11'):
        config = uvicorn.Config(
            app, host='127.0.0.1', port=port, http=http_impl, log_level='critical', access_log=False)
        self.server = uvicorn.Server(config)
        self.server.install_signal_handlers = lambda: None
        self.thread = threading.Thread(target=self.server.run, daemon=True)

    def start(self):
        self.thread.start()
        deadline = time.monotonic() + 10.0
        while not self.server.started:
            if not self.thread.is_alive() or time.monotonic() > deadline:
                raise RuntimeError('uvicorn did not start')
            time.sleep(0.02)

    def stop(self):
        self.server.should_exit = True
        self.thread.join(timeout=10.0)


@unittest.skipUnless(FASTAPI and DRIVER and PG_BIN, 'fastapi, psycopg, psycopg_pool and PostgreSQL required')
class RealPostgresDroppableTests(unittest.IsolatedAsyncioTestCase):
    @classmethod
    def setUpClass(cls):
        tmp = tempfile.TemporaryDirectory(prefix='atum-bridge-droppable-')
        cls.addClassCleanup(tmp.cleanup)
        data = Path(tmp.name) / 'data'
        port = free_port()
        env = {**os.environ, 'LC_ALL': 'C'}
        subprocess.run([str(PG_BIN / 'initdb'), '-N', '-D', str(data), '--wal-segsize=1', '-U', 'postgres',
                        '-A', 'trust', '--no-locale', '-E', 'UTF8'], check=True, capture_output=True, env=env)
        (data / 'pg_hba.conf').write_text('host all postgres 127.0.0.1/32 trust\n'
                                          'host all atum_host_bridge 127.0.0.1/32 scram-sha-256\n')
        cls.server_log = data / 'log'
        options = (f'-h 127.0.0.1 -p {port} -F -c unix_socket_directories= -c shared_buffers=4MB '
                   '-c min_wal_size=2MB -c max_wal_size=8MB -c max_connections=40 -c log_statement=all')
        started = subprocess.run([str(PG_BIN / 'pg_ctl'), '-D', str(data), '-l', str(data / 'log'),
                                  '-o', options, '-w', 'start'], capture_output=True, text=True, env=env)
        if started.returncode != 0:
            raise RuntimeError('pg_ctl start failed: ' + started.stderr)
        cls.addClassCleanup(subprocess.run, [str(PG_BIN / 'pg_ctl'), '-D', str(data), '-m', 'immediate', 'stop'],
                            capture_output=True, env=env)
        cls.admin_dsn = f'host=127.0.0.1 port={port} user=postgres dbname=postgres'
        with psycopg.connect(cls.admin_dsn, autocommit=True) as admin:
            admin.execute(psycopg.sql.SQL(FIXTURE_SQL % {
                'enrollments': '{enrollments}',
                'snapshot': '{snapshot}',
                'decision': '{decision}',
                'commit_reply': '{commit_reply}',
                'row': '{row}',
                'password': '{password}',
            }).format(
                enrollments=psycopg.sql.Literal(json.dumps([ENROLLMENT_ROW])),
                snapshot=psycopg.sql.Literal(json.dumps([ROW])),
                decision=psycopg.sql.Literal(json.dumps(DECISION)),
                commit_reply=psycopg.sql.Literal(json.dumps(COMMIT_REPLY)),
                row=psycopg.sql.Literal(json.dumps(ROW)),
                password=psycopg.sql.Literal(ROLE_PASSWORD),
            ))
        cls.dsn = (f'host=127.0.0.1 port={port} sslmode=disable gssencmode=disable '
                   f'user=atum_host_bridge dbname=postgres password={ROLE_PASSWORD}')

    def setUp(self):
        self.admin = psycopg.connect(self.admin_dsn, autocommit=True)
        self.addCleanup(self.admin.close)
        self.admin.execute('truncate atum.writes, atum.statements, atum.floor')

    def make_app(self, *, session_pool=False, max_workers=32, dynamic=True):
        sql_rpc = SQLRPC(self.dsn, session_pool=session_pool, max_workers=max_workers)
        self.addCleanup(sql_rpc.close)
        bridge = Bridge(sql_rpc, [Enrollment(COMPUTER, INC, DIGEST, frozenset([OWNER]))], dynamic=dynamic)
        return sql_rpc, create_app(bridge)

    def one(self, query, *params):
        return self.admin.execute(query, params).fetchone()[0]

    def writes(self, tag=None):
        if tag is None:
            return self.one('select count(*) from atum.writes')
        return self.one('select count(*) from atum.writes where tag = %s', tag)

    def statements(self, fn=None):
        if fn is None:
            return self.admin.execute('select fn, stmt_timeout from atum.statements').fetchall()
        return self.admin.execute('select stmt_timeout from atum.statements where fn = %s', (fn,)).fetchall()

    def lock_holder(self):
        conn = psycopg.connect(self.admin_dsn, autocommit=False)
        self.addCleanup(conn.close)
        return conn

    async def test_queued_call_dropped_before_sql_starts_both_modes(self):
        for session_pool in (False, True):
            with self.subTest(session_pool=session_pool):
                self.admin.execute('truncate atum.writes, atum.statements')
                # Fill all SQL workers (1 in default mode, MAX_SESSIONS in session_pool mode) with locked calls.
                import session_pool as session_pool_mod
                workers = session_pool_mod.MAX_SESSIONS if session_pool else 1
                sql_rpc, app = self.make_app(session_pool=session_pool, max_workers=workers, dynamic=False)
                holder = self.lock_holder()
                holder.execute("select 1 from atum.lock_rows where id = 'renew' for update")

                blockers = [
                    asyncio.create_task(asgi_post(app, '/v1/runtime/credential/renew', RENEW_HEADERS, {}))
                    for _ in range(workers)
                ]
                await until(lambda: self.one(
                    "select count(*) from pg_stat_activity where usename = 'atum_host_bridge' and wait_event_type = 'Lock'"
                ) == workers)

                # Queue both droppable routes behind the saturated workers, then disconnect them.
                disc_renew = asyncio.Event()
                disc_dec = asyncio.Event()
                queued_renew = asyncio.create_task(asgi_post(
                    app, '/v1/runtime/credential/renew', RENEW_HEADERS, {}, disconnect=disc_renew))
                queued_dec = asyncio.create_task(asgi_post(
                    app, '/v1/runtime/payment-authority', HOST_HEADERS, DECISION_BODY, disconnect=disc_dec))
                await asyncio.sleep(0.05)

                disc_renew.set()
                disc_dec.set()
                self.assertEqual((await queued_renew)[0], 499)
                self.assertEqual((await queued_dec)[0], 499)

                # Release the row lock: blockers finish, queued calls NEVER start any SQL.
                holder.rollback()
                holder.close()
                for b in blockers:
                    self.assertEqual((await b)[0], 200)
                await asyncio.sleep(0.05)
                self.assertEqual(self.writes('renew'), workers)
                self.assertEqual(self.statements('decision'), [])
                self.assertEqual(self.statements('snapshot'), [])

    async def test_in_flight_statement_rolls_back_on_disconnect_before_commit(self):
        # Both profiled renew (_call) and headerless renew (_headerless_credential_renew),
        # in both default and session-pool modes.
        for session_pool in (False, True):
            for label, hdrs in (('profiled', RENEW_HEADERS), ('headerless', HEADERLESS_RENEW_HEADERS)):
                with self.subTest(session_pool=session_pool, path=label):
                    self.admin.execute('truncate atum.writes, atum.statements')
                    sql_rpc, app = self.make_app(session_pool=session_pool)
                    holder = self.lock_holder()
                    holder.execute("select 1 from atum.lock_rows where id = 'renew' for update")

                    disc = asyncio.Event()
                    req = asyncio.create_task(asgi_post(
                        app, '/v1/runtime/credential/renew', hdrs, {}, disconnect=disc))
                    await until(lambda: self.one(
                        "select count(*) from pg_stat_activity where usename = 'atum_host_bridge' and wait_event_type = 'Lock'"
                    ) == 1)

                    # Caller leaves while the SQL update is blocked on the row lock.
                    disc.set()
                    status, _, _ = await req
                    self.assertEqual(status, 499)

                    # Release the lock so the SQL statement returns: bridge must ROLLBACK, not COMMIT.
                    holder.rollback()
                    holder.close()
                    await until(lambda: self.one(
                        "select count(*) from pg_stat_activity where usename = 'atum_host_bridge' and state <> 'idle'"
                    ) == 0)
                    self.assertEqual(self.writes('renew'), 0)

    async def test_headerless_renew_stops_on_advisory_lock_disconnect_and_deadline_clamp(self):
        for session_pool in (False, True):
            with self.subTest(session_pool=session_pool):
                self.admin.execute('truncate atum.writes, atum.statements')
                sql_rpc, app = self.make_app(session_pool=session_pool)
                holder = self.lock_holder()
                holder.execute('select pg_advisory_lock(hashtext(%s), hashtext(%s))',
                               (HOST_COMMIT_LOCK_DOMAIN, COMPUTER))
                try:
                    # Deadline header cancels pg_advisory_xact_lock_shared inside _headerless_credential_renew.
                    started = time.monotonic()
                    status, _, payload = await asgi_post(
                        app, '/v1/runtime/credential/renew',
                        HEADERLESS_RENEW_HEADERS + ((DEADLINE_HEADER, '300'),), {})
                    elapsed = time.monotonic() - started
                    self.assertEqual(status, 503)
                    self.assertEqual(payload['error'], {
                        'kind': 'unavailable', 'code': 'authority_unavailable', 'retryable': True,
                    })
                    self.assertLess(elapsed, 2.0)
                    # Prove PostgreSQL itself cancelled the lock wait while holder STILL holds the lock.
                    await until(lambda: self.one(
                        "select count(*) from pg_locks where locktype = 'advisory' and not granted"
                    ) == 0, timeout=1.5)
                    self.assertEqual(self.writes('renew'), 0)

                    # Disconnect while waiting on advisory lock stops before renew runs.
                    disc = asyncio.Event()
                    req = asyncio.create_task(asgi_post(
                        app, '/v1/runtime/credential/renew', HEADERLESS_RENEW_HEADERS, {}, disconnect=disc))
                    await until(lambda: self.one(
                        "select count(*) from pg_locks where locktype = 'advisory' and not granted"
                    ) == 1)
                    disc.set()
                    self.assertEqual((await req)[0], 499)
                finally:
                    holder.execute('select pg_advisory_unlock_all()')
                    holder.rollback()
                    holder.close()
                await until(lambda: self.one(
                    "select count(*) from pg_stat_activity where usename = 'atum_host_bridge' and state <> 'idle'"
                ) == 0)
                self.assertEqual(self.writes('renew'), 0)

    async def test_profiled_payment_three_commits_one_login_clamped_before_each_query(self):
        rpc, app = self.make_app(max_workers=1)
        offset = self.server_log.stat().st_size
        with patch.object(rpc._connection_class, 'connect', wraps=rpc._connection_class.connect) as login:
            status, _, payload = await asgi_post(app, '/v1/runtime/payment-authority',
                                                HOST_HEADERS + ((DEADLINE_HEADER, '3000'),), DECISION_BODY)
        self.assertEqual(status, 200, payload)
        self.assertEqual(payload['data'], DECISION)
        self.assertEqual(login.call_count, 1)
        log = self.server_log.read_bytes()[offset:].decode()
        statements = re.findall(r'LOG:  (?:statement|execute [^:]+): (.*)', log)
        self.assertEqual(len(statements), 12, statements)
        for i, name in enumerate(('agent_runtime_host_enrollments', 'agent_runtime_host_snapshot',
                                  'host_payment_authority')):
            begin, clamp, query, commit = statements[i * 4:i * 4 + 4]
            self.assertEqual(begin, 'BEGIN ISOLATION LEVEL REPEATABLE READ' if i == 2 else 'BEGIN')
            self.assertIn('SET LOCAL statement_timeout', clamp)
            self.assertIn(name, query)
            self.assertEqual(commit, 'COMMIT')

    async def test_profiled_payment_already_disconnected_never_opens_a_login(self):
        rpc, app = self.make_app(max_workers=1)
        gone = asyncio.Event()
        gone.set()
        with patch.object(rpc._connection_class, 'connect', wraps=rpc._connection_class.connect) as login:
            status, _, _ = await asgi_post(app, '/v1/runtime/payment-authority',
                                           HOST_HEADERS, DECISION_BODY, disconnect=gone)
        self.assertEqual(status, 499)
        login.assert_not_called()

    async def test_profiled_payment_disconnect_or_deadline_at_either_commit_gate(self):
        for gate in ('agent_runtime_host_enrollments', 'agent_runtime_host_snapshot'):
            for disconnect in (True, False):
                with self.subTest(gate=gate, disconnect=disconnect):
                    self.admin.execute('truncate atum.statements')
                    rpc, app = self.make_app(max_workers=1)
                    step = rpc._step
                    gone = asyncio.Event()

                    async def pause_after_commit(name, call, *futures):
                        await step(name, call, *futures)
                        if name == gate:
                            if disconnect:
                                gone.set()
                                await asyncio.sleep(0)  # disconnect races dispatch on this loop turn
                            else:
                                await asyncio.sleep(max(0, call.deadline - time.monotonic()) + 0.02)

                    headers = HOST_HEADERS + ((DEADLINE_HEADER, '3000' if disconnect else '250'),)
                    with patch.object(rpc, '_step', pause_after_commit), patch.object(
                            rpc, '_execute', wraps=rpc._execute) as execute:
                        status, _, _ = await asgi_post(app, '/v1/runtime/payment-authority',
                                                       headers, DECISION_BODY, disconnect=gone)
                        await until(lambda: self.one(
                            "select count(*) from pg_stat_activity where usename = 'atum_host_bridge'") == 0)
                    self.assertEqual(status, 499 if disconnect else 503)
                    count = 1 if gate.endswith('enrollments') else 2
                    self.assertEqual(execute.call_count, count)
                    self.assertEqual([fn for fn, _ in self.statements()], ['enrollments', 'snapshot'][:count])
                    self.assertEqual((await asgi_post(app, '/v1/runtime/payment-authority',
                                                      HOST_HEADERS, DECISION_BODY))[0], 200)

    async def test_clamp_cannot_pin_a_pre_revocation_payment_snapshot(self):
        for pooled in (False, True):
            with self.subTest(pooled=pooled):
                self.admin.execute('truncate atum.floor')
                rpc, app = self.make_app(session_pool=pooled)
                clamp = rpc._clamp

                def revoke_after_clamp(cursor):
                    clamp(cursor)
                    if cursor.connection.isolation_level == psycopg.IsolationLevel.REPEATABLE_READ:
                        # Commit a denial between timeout configuration and the decision query.
                        self.admin.execute("insert into atum.floor values (%s, 'denied')", (COMPUTER,))

                with patch.object(rpc, '_clamp', revoke_after_clamp):
                    status, _, payload = await asgi_post(
                        app, '/v1/runtime/payment-authority',
                        HOST_HEADERS + ((DEADLINE_HEADER, '3000'),), DECISION_BODY)
                self.assertEqual(status, 403)
                self.assertEqual(payload['error']['code'], 'host_denied')

    async def test_abandoned_during_timeout_setup_starts_no_business_sql(self):
        for pooled in (False, True):
            for headers in (RENEW_HEADERS, HEADERLESS_RENEW_HEADERS):
                with self.subTest(pooled=pooled, profiled=headers == RENEW_HEADERS):
                    rpc, app = self.make_app(session_pool=pooled)
                    execute = psycopg.Cursor.execute
                    sent = []

                    def leave_during_setup(cursor, query, *args, **kwargs):
                        result = execute(cursor, query, *args, **kwargs)
                        call = getattr(rpc._current, 'call', None)
                        if call and query:
                            sent.append(str(query))
                            call.abandoned.set()
                        return result

                    with patch.object(psycopg.Cursor, 'execute', leave_during_setup):
                        status, _, _ = await asgi_post(
                            app, '/v1/runtime/credential/renew',
                            headers + ((DEADLINE_HEADER, '3000'),), {})
                    self.assertEqual(status, 503)
                    self.assertIn('statement_timeout', sent[0])
                    self.assertEqual(len(sent), 1, sent)

    async def test_deadline_clamp_cancels_statement_and_resets_statement_timeout(self):
        # Verify SET LOCAL statement_timeout cancels in-flight SQL
        # AND resets back to 4500ms after BOTH COMMIT and ROLLBACK on reused sessions.
        for session_pool in (False, True):
            with self.subTest(session_pool=session_pool):
                self.admin.execute('truncate atum.writes, atum.statements')
                sql_rpc, app = self.make_app(session_pool=session_pool)

                # 1) Healthy clamped call (COMMIT path): timeout clamped < 4500ms, next call sees 4500ms.
                status, _, _ = await asgi_post(
                    app, '/v1/runtime/credential/renew',
                    RENEW_HEADERS + ((DEADLINE_HEADER, '1200'),), {})
                self.assertEqual(status, 200)
                clamped = self.statements('renew')[0][0]
                self.assertNotEqual(clamped, '4500ms')
                after_commit = await sql_rpc.call('agent_runtime_host_discovery', {'p_tag': 'after-commit'})
                self.assertEqual(after_commit['statement_timeout'], '4500ms')

                # 2) Blocked clamped call (ROLLBACK / QueryCanceled path): cancelled well before 4500ms.
                holder = self.lock_holder()
                holder.execute("select 1 from atum.lock_rows where id = 'renew' for update")
                try:
                    started = time.monotonic()
                    status, _, payload = await asgi_post(
                        app, '/v1/runtime/credential/renew',
                        RENEW_HEADERS + ((DEADLINE_HEADER, '350'),), {})
                    elapsed = time.monotonic() - started
                    self.assertEqual(status, 503)
                    self.assertEqual(payload['error'], {
                        'kind': 'unavailable', 'code': 'authority_unavailable', 'retryable': True,
                    })
                    self.assertLess(elapsed, 2.0)
                    # Prove PostgreSQL cancelled the statement on the server while holder STILL holds the lock.
                    await until(lambda: self.one(
                        "select count(*) from pg_stat_activity where usename = 'atum_host_bridge' and wait_event_type = 'Lock'"
                    ) == 0, timeout=1.5)
                    self.assertEqual(self.writes('renew'), 1)  # only the first healthy renew committed
                finally:
                    holder.rollback()
                    holder.close()

                # Next call on the same pool must see default 4500ms (no leaked timeout after ROLLBACK).
                after_rollback = await sql_rpc.call('agent_runtime_host_discovery', {'p_tag': 'after-rollback'})
                self.assertEqual(after_rollback['statement_timeout'], '4500ms')

                # 3) Payment-authority REPEATABLE READ transaction also cancels cleanly under clamp.
                holder = self.lock_holder()
                holder.execute("select 1 from atum.lock_rows where id = 'decision' for update")
                try:
                    started = time.monotonic()
                    status, _, payload = await asgi_post(
                        app, '/v1/runtime/payment-authority',
                        HOST_HEADERS + ((DEADLINE_HEADER, '350'),), DECISION_BODY)
                    elapsed = time.monotonic() - started
                    self.assertEqual(status, 503)
                    self.assertEqual(payload['error']['code'], 'authority_unavailable')
                    self.assertTrue(payload['error']['retryable'])
                    self.assertLess(elapsed, 2.0)
                    await until(lambda: self.one(
                        "select count(*) from pg_stat_activity where usename = 'atum_host_bridge' and wait_event_type = 'Lock'"
                    ) == 0, timeout=1.5)
                finally:
                    holder.rollback()
                    holder.close()
                after_decision = await sql_rpc.call('agent_runtime_host_discovery', {'p_tag': 'after-decision'})
                self.assertEqual(after_decision['statement_timeout'], '4500ms')

    async def test_non_droppable_stop_ignores_tiny_deadline_and_commits(self):
        sql_rpc, app = self.make_app(session_pool=True)
        holder = self.lock_holder()
        holder.execute("select 1 from atum.lock_rows where id = 'renew' for update")
        req = asyncio.create_task(asgi_post(
            app, '/v1/runtime/stop',
            HOST_HEADERS + ((DEADLINE_HEADER, '100'),), DECISION_BODY))
        await until(lambda: self.one(
            "select count(*) from pg_stat_activity where usename = 'atum_host_bridge' and wait_event_type = 'Lock'"
        ) == 1)
        await asyncio.sleep(0.3)  # well past the 100ms header; stop must NOT be clamped
        holder.rollback()
        holder.close()
        status, _, _ = await req
        self.assertEqual(status, 200)
        self.assertEqual(self.writes('stop'), 1)
        self.assertEqual(self.statements('stop'), [('4500ms',)])

    @unittest.skipUnless(UVICORN, 'uvicorn required')
    def test_real_uvicorn_loopback_disconnect_and_healthy_calls(self):
        http_impls = ['h11']
        try:
            import httptools  # noqa: F401
            http_impls.append('httptools')
        except ImportError:
            pass
        for http_impl in http_impls:
            with self.subTest(http=http_impl):
                self.admin.execute('truncate atum.writes, atum.statements')
                port = free_port()
                sql_rpc, app = self.make_app(session_pool=True)
                server = UvicornThread(app, port, http_impl=http_impl)
                server.start()
                try:
                    def post_http(path, headers, body, timeout=5.0):
                        req = urllib.request.Request(
                            f'http://127.0.0.1:{port}{path}',
                            data=json.dumps(body).encode(),
                            headers=dict(headers),
                            method='POST',
                        )
                        with urllib.request.urlopen(req, timeout=timeout) as resp:
                            return resp.status, json.loads(resp.read())

                    # 1) 12 healthy renewals and 12 healthy payment-authority calls: zero false disconnects.
                    for _ in range(12):
                        status, payload = post_http('/v1/runtime/credential/renew', RENEW_HEADERS, {})
                        self.assertEqual(status, 200)
                        self.assertIn('expires_at', payload['data'])
                        status, payload = post_http('/v1/runtime/payment-authority', HOST_HEADERS, DECISION_BODY)
                        self.assertEqual(status, 200)
                        self.assertEqual(payload['data']['decision'], 'authorized')
                    self.assertEqual(self.writes('renew'), 12)

                    # 2) Client socket timeout while renewal holds a lock: real http.disconnect reaches bridge,
                    #    and releasing the lock rolls back the renewal instead of committing it.
                    holder = self.lock_holder()
                    holder.execute("select 1 from atum.lock_rows where id = 'renew' for update")
                    try:
                        with self.assertRaises((TimeoutError, socket.timeout, urllib.error.URLError)):
                            post_http('/v1/runtime/credential/renew', RENEW_HEADERS, {}, timeout=0.35)
                        # Give uvicorn a moment to deliver http.disconnect and cancel the handler task.
                        time.sleep(0.2)
                    finally:
                        holder.rollback()
                        holder.close()
                    deadline = time.monotonic() + 5.0
                    while self.one(
                        "select count(*) from pg_stat_activity where usename = 'atum_host_bridge' and state <> 'idle'"
                    ) != 0:
                        if time.monotonic() > deadline:
                            self.fail('backend did not return to idle')
                        time.sleep(0.02)
                    self.assertEqual(self.writes('renew'), 12)  # timed-out renewal rolled back!

                    # 3) Real uvicorn with X-Atum-Deadline-Ms cancels statement at server before client wait ends.
                    holder = self.lock_holder()
                    holder.execute("select 1 from atum.lock_rows where id = 'renew' for update")
                    try:
                        started = time.monotonic()
                        with self.assertRaises(urllib.error.HTTPError) as caught:
                            post_http(
                                '/v1/runtime/credential/renew',
                                RENEW_HEADERS + ((DEADLINE_HEADER, '300'),), {}, timeout=5.0)
                        elapsed = time.monotonic() - started
                        with caught.exception as exc:
                            self.assertEqual(exc.code, 503)
                            err = json.loads(exc.read())['error']
                        self.assertEqual(
                            err, {'kind': 'unavailable', 'code': 'authority_unavailable', 'retryable': True})
                        self.assertLess(elapsed, 2.0)
                    finally:
                        holder.rollback()
                        holder.close()
                    self.assertEqual(self.writes('renew'), 12)
                finally:
                    server.stop()


if __name__ == '__main__':
    unittest.main()
