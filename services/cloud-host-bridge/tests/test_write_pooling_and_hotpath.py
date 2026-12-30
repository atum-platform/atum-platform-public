"""PR-7 regression tests: pooled write/lifecycle routes and hot-path cleanup.

Covers:
- Checkout-count reduction (2 -> 1 and 3 -> 1) and byte-identical responses across
  all 7 newly pooled write/lifecycle routes:
    /v1/host/payment-authority/commit
    /v1/host/drain/ack
    /v1/runtime/start
    /v1/runtime/stop
    /v1/runtime/upgrade
    /v1/runtime/company-hire-ready
    /v1/runtime/account/instructions (SOUL_WRITE)
- Auth, owner-gate, snapshot-fencing, headerless-floor, and pre-checkout body validation
  equivalence across shared and plain paths
- SQLRPC._host_read handling of host_write_card_soul PT409 revision_conflict and
  post-commit previousDigest stripping + audit logging
- Hot-path module-level constants and unhandled-500 security/contract response headers
- Real PostgreSQL 17 + psycopg_pool verification (separate committed transactions on
  one backend pid / single pooled checkout, advisory lock on commit, JSONB agents on
  drain/ack, PT409 + previousDigest on soul write)
"""
from contextlib import nullcontext
import gc
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import types
import unittest
from unittest.mock import MagicMock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import app as app_module  # noqa: E402
from app import Bridge, PAYMENT_AUTHORITY_PROFILE, SOUL_WRITE, VERSION  # noqa: E402
from auth import Enrollment  # noqa: E402
from errors import Failure  # noqa: E402
from rpc import ENROLLMENTS, SHARED_LOGIN_CALLS, SNAPSHOT_FOLLOWUPS, SQLRPC  # noqa: E402
from test_http import AGENT, COMPUTER, FOREIGN, INC, KEY, OWNER, ROW, TOKEN  # noqa: E402
from test_payment_authority import PG_BIN, free_port  # noqa: E402
from test_sql_session_pool import DSN, Relay, until  # noqa: E402

try:
    import psycopg
    import psycopg_pool  # noqa: F401
    DRIVER = True
except ImportError:
    DRIVER = False

E = ENROLLMENTS
S = 'agent_runtime_host_snapshot'
F = 'host_payment_authority_floor'
DIGEST = hashlib.sha256(TOKEN.encode()).hexdigest()
ROLE_PASSWORD = 'W' * 48
IMAGE = 'atum/cloud-computer:' + 'b' * 40
PROFILED = {
    'x-atum-contract-version': VERSION,
    'authorization': 'Bearer ' + TOKEN,
    'x-atum-computer': COMPUTER,
    'x-atum-incarnation': INC,
    'idempotency-key': KEY,
    'x-atum-host-profile': PAYMENT_AUTHORITY_PROFILE,
}
HEADERLESS = {k: v for k, v in PROFILED.items() if k != 'x-atum-host-profile'}
COMMIT_REPLY = {'profile': PAYMENT_AUTHORITY_PROFILE, 'cleanupArmed': False}
DRAIN_ACK_BODY = {
    'owner': OWNER,
    'requestId': KEY,
    'phase': 'drain',
    'agents': [{'agent': AGENT, 'generation': 1, 'state': 'drained'}],
    'overall': 'drained',
}
DRAIN_ACK_REPLY = {'requestId': KEY, 'state': 'drained', 'resume_requested': False}
START_BODY = {'owner': OWNER, 'agent': AGENT, 'generation': 1, 'audience': 'owner'}
START_REPLY = {'credential': 'synthetic-start-cred', 'expires_at': '2099-01-01T00:00:00Z', 'binding': ROW}
STOP_BODY = {'owner': OWNER, 'agent': AGENT, 'generation': 1}
STOP_REPLY = dict(ROW, desired='stopped')
UPGRADE_BODY = {'owner': OWNER, 'agent': AGENT, 'generation': 1, 'image': IMAGE}
UPGRADE_REPLY = dict(ROW, generation=2, image=IMAGE)
HIRE_READY_BODY = {'owner': OWNER, 'agent': AGENT, 'generation': 1}
SOUL_BODY = {
    'owner': OWNER,
    'agent': AGENT,
    'generation': 1,
    'expectedDefinitionRevision': 7,
    'expectedIdentityRevision': 12,
    'soul': 'Updated persona instructions',
}


def _wire(status, body):
    return status, json.dumps(body, sort_keys=True, separators=(',', ':')).encode('utf-8')


class RecordingWriteRPC:
    """In-memory RPC tracking checkout groupings for plain vs host_read modes."""

    def __init__(self, *, host_reads=True):
        self.host_reads = host_reads
        self.owners = [OWNER]
        self.rows = [dict(ROW), dict(ROW, owner=FOREIGN, agent=FOREIGN)]
        self.floor = None
        self.logins = []
        self.calls = []
        self.overrides = {}

    def _run(self, name, params):
        self.calls.append((name, params))
        if name in self.overrides:
            override = self.overrides[name]
            return override(params) if callable(override) else override
        if name == E:
            return [dict(computer=COMPUTER, incarnation=INC, digest=DIGEST, owners=list(self.owners))]
        if name == F:
            return self.floor
        if name == S:
            return [dict(row) for row in self.rows]
        if name == 'host_payment_authority_commit':
            return dict(COMMIT_REPLY)
        if name == 'host_drain_ack':
            return dict(DRAIN_ACK_REPLY)
        if name == 'host_bridge_start':
            return dict(START_REPLY)
        if name == 'host_bridge_stop':
            return dict(STOP_REPLY)
        if name == 'host_bridge_upgrade':
            return dict(UPGRADE_REPLY)
        if name == 'company_hire_host_ready':
            return None
        if name == 'host_write_card_soul':
            return {'definitionRevision': 8}
        raise AssertionError(f'unexpected rpc {name}')

    async def call(self, name, params):
        self.logins.append([name])
        return self._run(name, params)

    async def host_read(self, name, admit, *, followup=None):
        if name not in SHARED_LOGIN_CALLS or (followup is not None and name != S):
            raise ValueError('unsupported host read')
        login = [E]
        self.logins.append(login)
        host, params = admit(self._run(E, {}))
        login.append(name)
        result = self._run(name, params)
        if followup is not None:
            step, step_params = followup(host, result)
            if step not in SNAPSHOT_FOLLOWUPS:
                raise ValueError('unsupported snapshot follow-up')
            login.append(step)
            result = self._run(step, step_params)
        return host, result


class FakeWriteDriver:
    """psycopg stand-in supporting Jsonb and simulated SQL errors / commit failures."""

    def __init__(self, replies=()):
        self.module = types.ModuleType('psycopg')
        self.error_cls = type('Error', (Exception,), {
            'sqlstate': None, 'diag': types.SimpleNamespace(message_primary='')})
        self.module.Error = self.error_cls
        self.module.IsolationLevel = types.SimpleNamespace(REPEATABLE_READ='repeatable read')
        self.module.sql = MagicMock(name='psycopg.sql')
        self.module.connect = self.connect
        self.json_module = types.ModuleType('psycopg.types.json')
        self.json_module.Jsonb = lambda val: ('Jsonb', val)
        self.types_module = types.ModuleType('psycopg.types')
        self.types_module.json = self.json_module
        self.replies = list(replies)
        self.events = []
        self.connects = []
        self.fail_on_commit = False

    def make_error(self, sqlstate, message):
        exc = self.error_cls(message)
        exc.sqlstate = sqlstate
        exc.diag = types.SimpleNamespace(message_primary=message)
        return exc

    def connect(self, *args, **kwargs):
        self.connects.append((args, kwargs))
        return self

    def __enter__(self):
        return self

    def __exit__(self, kind, *_):
        if kind:
            self.events.append('rollback')
            return False
        if self.fail_on_commit:
            self.events.append('rollback')
            raise self.make_error('40001', 'commit_serialization_failure')
        self.events.append('commit')
        return False

    def close(self):
        self.events.append('close')

    def cursor(self):
        return nullcontext(self)

    def execute(self, query, params=None):
        self.events.append(('execute', str(query)))
        if 'pg_advisory_xact_lock' in str(query):
            return
        if self.replies and isinstance(self.replies[0], Exception):
            raise self.replies.pop(0)

    def fetchone(self):
        return (self.replies.pop(0),)

    def commit(self):
        self.events.append('commit')


class WritePoolingUnitTests(unittest.IsolatedAsyncioTestCase):
    def route_cases(self):
        return (
            ('commit', '/v1/host/payment-authority/commit', {}, [[E, 'host_payment_authority_commit']], 2),
            ('drain_ack', '/v1/host/drain/ack', DRAIN_ACK_BODY, [[E, 'host_drain_ack']], 2),
            ('start', '/v1/runtime/start', START_BODY, [[E, S, 'host_bridge_start']], 3),
            ('stop', '/v1/runtime/stop', STOP_BODY, [[E, S, 'host_bridge_stop']], 3),
            ('upgrade', '/v1/runtime/upgrade', UPGRADE_BODY, [[E, S, 'host_bridge_upgrade']], 3),
            ('hire_ready', '/v1/runtime/company-hire-ready', HIRE_READY_BODY, [[E, S, 'company_hire_host_ready']], 3),
            ('soul_write', SOUL_WRITE, SOUL_BODY, [[E, S, 'host_write_card_soul']], 3),
        )

    async def test_all_seven_write_routes_reduce_checkouts_and_preserve_wire_bytes(self):
        for label, path, body, expected_shared, plain_count in self.route_cases():
            with self.subTest(label=label):
                plain_rpc = RecordingWriteRPC(host_reads=False)
                shared_rpc = RecordingWriteRPC(host_reads=True)
                plain_wire = _wire(*await Bridge(plain_rpc, [], dynamic=True).handle(path, PROFILED, body))
                shared_wire = _wire(*await Bridge(shared_rpc, [], dynamic=True).handle(path, PROFILED, body))
                self.assertEqual(shared_wire, plain_wire)
                self.assertEqual(shared_wire[0], 200)
                self.assertEqual(shared_rpc.logins, expected_shared)
                self.assertEqual(len(plain_rpc.logins), plain_count)
                self.assertEqual(shared_rpc.calls, plain_rpc.calls)

    async def test_headerless_and_static_modes_keep_plain_paths_and_floor_enforcement(self):
        static_host = [Enrollment(COMPUTER, INC, DIGEST, frozenset([OWNER]))]
        for label, path, body, _, _ in self.route_cases():
            with self.subTest(headerless=label):
                rpc = RecordingWriteRPC(host_reads=True)
                rpc.floor = PAYMENT_AUTHORITY_PROFILE
                status, reply = await Bridge(rpc, [], dynamic=True).handle(path, HEADERLESS, body)
                self.assertEqual((status, reply['error']['code']), (503, 'authority_unavailable'))
                self.assertEqual(rpc.logins, [[E], [F]])

                rpc_open = RecordingWriteRPC(host_reads=True)
                status, _ = await Bridge(rpc_open, [], dynamic=True).handle(path, HEADERLESS, body)
                self.assertEqual(status, 200)
                self.assertTrue(all(len(login) == 1 for login in rpc_open.logins))
                self.assertIn([F], rpc_open.logins)

            with self.subTest(static=label):
                rpc_static = RecordingWriteRPC(host_reads=True)
                status, _ = await Bridge(rpc_static, static_host, dynamic=False).handle(path, PROFILED, body)
                self.assertEqual(status, 200)
                self.assertTrue(all(len(login) == 1 for login in rpc_static.logins))

    async def test_drain_ack_preserves_auth_floor_and_owner_refusals_before_report_validation(self):
        path = '/v1/host/drain/ack'
        missing = {k: v for k, v in PROFILED.items() if k != 'authorization'}
        reports = (
            {**DRAIN_ACK_BODY, 'phase': 'bogus'},
            {**DRAIN_ACK_BODY, 'overall': 'bogus'},
            {**DRAIN_ACK_BODY, 'agents': 'not-a-list'},
            {**DRAIN_ACK_BODY, 'agents': [
                {'agent': AGENT, 'generation': 1, 'state': 'resumed'}]},  # invalid for drain phase
            {**DRAIN_ACK_BODY, 'agents': [
                {'agent': AGENT, 'generation': 1, 'state': 'drained'},
                {'agent': AGENT, 'generation': 1, 'state': 'drained'}]},  # duplicate agent
            {**DRAIN_ACK_BODY, 'agents': [dict(DRAIN_ACK_BODY['agents'][0], agent='bad')]},
        )
        cases = (
            (missing, OWNER, None, 401, 'credential_denied', [[E]]),
            (dict(PROFILED, authorization='Bearer wrong'), OWNER, None, 403, 'host_denied', [[E]]),
            (HEADERLESS, OWNER, PAYMENT_AUTHORITY_PROFILE, 503, 'authority_unavailable', [[E], [F]]),
            (PROFILED, FOREIGN, None, 403, 'binding_denied', [[E]]),
            (PROFILED, OWNER, None, 400, 'invalid_request', [[E]]),
        )
        for shared in (False, True):
            for report in reports:
                for headers, owner, floor, expected, code, logins in cases:
                    with self.subTest(shared=shared, report=report, code=code):
                        rpc = RecordingWriteRPC(host_reads=shared)
                        rpc.floor = floor
                        status, reply = await Bridge(rpc, [], dynamic=True).handle(
                            path, headers, dict(report, owner=owner))
                        self.assertEqual((status, reply['error']['code']), (expected, code))
                        self.assertEqual(reply['error']['retryable'], expected == 503)
                        self.assertEqual(rpc.logins, logins)

        # JSON syntax, envelope shape and top-level IDs still fail before enrollment.
        import httpx
        rpc = RecordingWriteRPC()
        app = app_module.create_app(Bridge(rpc, [], dynamic=True))
        async with httpx.AsyncClient(transport=httpx.ASGITransport(app=app), base_url='http://bridge') as client:
            for payload in (b'{', b'{}', json.dumps(dict(DRAIN_ACK_BODY, requestId='bad')).encode()):
                response = await client.post(path, headers={**missing, 'content-type': 'application/json'},
                                             content=payload)
                self.assertEqual(response.status_code, 400)
                self.assertEqual(response.json()['error']['code'], 'invalid_request')
        self.assertEqual(rpc.logins, [])

    async def test_pre_checkout_validation_and_fencing_fail_closed_equivalently(self):
        bad_inputs = (
            ('/v1/host/payment-authority/commit', {'extra': 1}),
            ('/v1/runtime/start', {**START_BODY, 'audience': 'bogus'}),
            ('/v1/runtime/upgrade', {**UPGRADE_BODY, 'image': 'atum/cloud-computer:latest'}),
            (SOUL_WRITE, {**SOUL_BODY, 'soul': '   \n\t'}),
            (SOUL_WRITE, {**SOUL_BODY, 'soul': 'abc\0def'}),
            (SOUL_WRITE, {**SOUL_BODY, 'expectedIdentityRevision': 0}),
        )
        for path, body in bad_inputs:
            with self.subTest(bad_input=path):
                rpc = RecordingWriteRPC(host_reads=True)
                status, reply = await Bridge(rpc, [], dynamic=True).handle(path, PROFILED, body)
                self.assertEqual((status, reply['error']['code']), (400, 'invalid_request'))
                self.assertEqual(rpc.logins, [])

        # Auth and owner-gate refusals stop at [E] without running snapshot or write RPC.
        bad_auth = {**PROFILED, 'authorization': 'Bearer wrong-token'}
        for label, path, body, _, _ in self.route_cases():
            with self.subTest(bad_auth=label):
                rpc = RecordingWriteRPC(host_reads=True)
                status, reply = await Bridge(rpc, [], dynamic=True).handle(path, bad_auth, body)
                self.assertEqual((status, reply['error']['code']), (403, 'host_denied'))
                self.assertEqual(rpc.logins, [[E]])
            if 'owner' in body:
                with self.subTest(foreign_owner=label):
                    rpc = RecordingWriteRPC(host_reads=True)
                    status, reply = await Bridge(rpc, [], dynamic=True).handle(
                        path, PROFILED, {**body, 'owner': FOREIGN})
                    self.assertEqual((status, reply['error']['code']), (403, 'binding_denied'))
                    self.assertEqual(rpc.logins, [[E]])

        # Snapshot/fencing refusals stop at [E, S] without running the write RPC.
        snapshot_refusals = (
            ('/v1/runtime/start', PROFILED, {**START_BODY, 'generation': 2}, None, 403, 'binding_denied'),
            ('/v1/runtime/start', PROFILED, {**START_BODY, 'audience': 'company'}, None, 403, 'binding_denied'),
            ('/v1/runtime/start', {k: v for k, v in PROFILED.items() if k != 'idempotency-key'},
             START_BODY, None, 400, 'invalid_request'),
            ('/v1/runtime/stop', PROFILED, {**STOP_BODY, 'agent': FOREIGN}, None, 403, 'binding_denied'),
            ('/v1/runtime/upgrade', PROFILED, {**UPGRADE_BODY, 'agent': FOREIGN}, None, 403, 'binding_denied'),
            ('/v1/runtime/company-hire-ready', PROFILED, HIRE_READY_BODY,
             [dict(ROW, state='moving')], 403, 'binding_denied'),
            ('/v1/runtime/company-hire-ready', PROFILED, HIRE_READY_BODY,
             [dict(ROW, desired='stopped')], 403, 'binding_denied'),
            (SOUL_WRITE, PROFILED, SOUL_BODY, [], 403, 'binding_denied'),
            (SOUL_WRITE, PROFILED, SOUL_BODY, [dict(ROW, desired='draining')], 403, 'runtime_stale'),
            (SOUL_WRITE, PROFILED, SOUL_BODY, [dict(ROW, state='moving')], 403, 'runtime_stale'),
        )
        for path, hdrs, body, rows, expected_status, expected_code in snapshot_refusals:
            with self.subTest(snapshot_refusal=path, code=expected_code):
                plain_rpc = RecordingWriteRPC(host_reads=False)
                shared_rpc = RecordingWriteRPC(host_reads=True)
                if rows is not None:
                    plain_rpc.rows = list(rows)
                    shared_rpc.rows = list(rows)
                p_st, p_res = await Bridge(plain_rpc, [], dynamic=True).handle(path, hdrs, body)
                s_st, s_res = await Bridge(shared_rpc, [], dynamic=True).handle(path, hdrs, body)
                self.assertEqual(_wire(s_st, s_res), _wire(p_st, p_res))
                self.assertEqual((s_st, s_res['error']['code']), (expected_status, expected_code))
                self.assertEqual(shared_rpc.logins, [[E, S]])

        # Post-result validation catches malformed write responses on the shared path too.
        malformed_replies = (
            ('/v1/host/payment-authority/commit', {}, 'host_payment_authority_commit', {'profile': 'wrong'}, 503),
            ('/v1/runtime/start', START_BODY, 'host_bridge_start', {'credential': '', 'expires_at': '2099-01-01T00:00:00Z', 'binding': ROW}, 503),
            ('/v1/runtime/upgrade', UPGRADE_BODY, 'host_bridge_upgrade', dict(UPGRADE_REPLY, desired='stopped'), 503),
            (SOUL_WRITE, SOUL_BODY, 'host_write_card_soul', {'definitionRevision': 9}, 503),
            (SOUL_WRITE, SOUL_BODY, 'host_write_card_soul', {'definitionRevision': 8, 'extra': 1}, 503),
        )
        for path, body, rpc_name, bad_reply, expected_status in malformed_replies:
            with self.subTest(malformed_reply=path):
                rpc = RecordingWriteRPC(host_reads=True)
                rpc.overrides[rpc_name] = bad_reply
                status, _ = await Bridge(rpc, [], dynamic=True).handle(path, PROFILED, body)
                self.assertEqual(status, expected_status)

    def _install_fake_driver(self, replies=()):
        driver = FakeWriteDriver(replies)
        modules = patch.dict(sys.modules, {
            'psycopg': driver.module,
            'psycopg.sql': driver.module.sql,
            'psycopg.types': driver.types_module,
            'psycopg.types.json': driver.json_module,
        })
        modules.start()
        self.addCleanup(modules.stop)
        conn = patch.object(SQLRPC, '_connection_class', driver.module)
        conn.start()
        self.addCleanup(conn.stop)
        return driver

    async def test_sqlrpc_host_read_commit_lock_drain_jsonb_and_soul_post_commit_semantics(self):
        enrollment = [dict(computer=COMPUTER, incarnation=INC, digest=DIGEST, owners=[OWNER])]

        # 1. host_payment_authority_commit runs advisory lock + commit on 1 login / 2 commits.
        driver = self._install_fake_driver([enrollment, COMMIT_REPLY])
        sql_rpc = SQLRPC(DSN)
        self.addCleanup(sql_rpc.close)
        status, reply = await Bridge(sql_rpc, [], dynamic=True).handle(
            '/v1/host/payment-authority/commit', PROFILED, {})
        self.assertEqual((status, reply['data']), (200, COMMIT_REPLY))
        self.assertEqual(len(driver.connects), 1)
        self.assertTrue(any(isinstance(e, tuple) and 'pg_advisory_xact_lock' in e[1] for e in driver.events))
        self.assertEqual([e for e in driver.events if e in ('commit', 'rollback', 'close')],
                         ['commit', 'commit', 'close'])

        # 2. host_drain_ack wraps p_agents in Jsonb without mutating caller body, on 1 login / 2 commits.
        driver.events.clear()
        driver.connects.clear()
        driver.replies = [enrollment, DRAIN_ACK_REPLY]
        body_copy = json.loads(json.dumps(DRAIN_ACK_BODY))
        status, reply = await Bridge(sql_rpc, [], dynamic=True).handle('/v1/host/drain/ack', PROFILED, body_copy)
        self.assertEqual((status, reply['data']), (200, DRAIN_ACK_REPLY))
        self.assertEqual(body_copy, DRAIN_ACK_BODY)
        self.assertEqual(len(driver.connects), 1)
        self.assertEqual([e for e in driver.events if e in ('commit', 'rollback', 'close')],
                         ['commit', 'commit', 'close'])

        # 3. SOUL_WRITE strips previousDigest and logs soul_writeback AFTER commit on host_read.
        driver.events.clear()
        driver.connects.clear()
        prev_digest = 'd' * 64
        driver.replies = [enrollment, [ROW], {'definitionRevision': 8, 'previousDigest': prev_digest}]
        with self.assertLogs('atum_cloud_host_bridge', level='INFO') as logs:
            status, reply = await Bridge(sql_rpc, [], dynamic=True).handle(SOUL_WRITE, PROFILED, SOUL_BODY)
        self.assertEqual((status, reply['data']), (200, {'definitionRevision': 8}))
        self.assertEqual(len(driver.connects), 1)
        self.assertEqual([e for e in driver.events if e in ('commit', 'rollback', 'close')],
                         ['commit', 'commit', 'commit', 'close'])
        self.assertEqual(len(logs.output), 1)
        self.assertIn(f'previous_digest={prev_digest}', logs.output[0])
        self.assertIn('written_digest=' + hashlib.sha256(SOUL_BODY['soul'].encode()).hexdigest(), logs.output[0])
        self.assertNotIn(SOUL_BODY['soul'], logs.output[0])

        # 4. SOUL_WRITE PT409 revision_conflict maps to 409 revision_conflict on host_read.
        driver.events.clear()
        driver.connects.clear()
        driver.replies = [enrollment, [ROW], driver.make_error('PT409', 'revision_conflict')]
        status, reply = await Bridge(sql_rpc, [], dynamic=True).handle(SOUL_WRITE, PROFILED, SOUL_BODY)
        self.assertEqual((status, reply['error']), (409, {
            'kind': 'refused', 'code': 'revision_conflict', 'retryable': False}))
        self.assertEqual(len(driver.connects), 1)
        self.assertEqual([e for e in driver.events if e in ('commit', 'rollback', 'close')],
                         ['commit', 'commit', 'rollback', 'close'])

        # 5. SOUL_WRITE commit failure does NOT emit soul_writeback audit log and returns 503.
        driver.events.clear()
        driver.connects.clear()
        driver.replies = [enrollment, [ROW], {'definitionRevision': 8, 'previousDigest': prev_digest}]
        driver.fail_on_commit = True
        try:
            with self.assertNoLogs('atum_cloud_host_bridge', level='INFO'):
                status, reply = await Bridge(sql_rpc, [], dynamic=True).handle(SOUL_WRITE, PROFILED, SOUL_BODY)
        finally:
            driver.fail_on_commit = False
        self.assertEqual((status, reply['error']['code']), (503, 'authority_unavailable'))

    async def test_hotpath_constants_and_unhandled_500_headers(self):
        source = (Path(__file__).resolve().parents[1] / 'app.py').read_text()
        self.assertNotIn("__import__('re')", source)
        for attr in ('HEX64', 'IMAGE_REF', 'PUBLISHED_EVENT', 'ALERT_CODE', 'ALERT_SINCE',
                     'DEADLINE_MS', 'ROUTE_FIELDS', 'CREDENTIAL_ROUTES', 'ROUTE_BODY_LIMITS', 'UNIQUE_HEADERS'):
            self.assertTrue(hasattr(app_module, attr), attr)

        import httpx
        rpc = RecordingWriteRPC(host_reads=True)
        bridge = Bridge(rpc, [], dynamic=True)
        app = app_module.create_app(bridge)
        http_headers = {**PROFILED, 'content-type': 'application/json'}
        async with httpx.AsyncClient(
            transport=httpx.ASGITransport(app=app, raise_app_exceptions=False),
            base_url='http://bridge',
        ) as client:
            ok = await client.post('/v1/runtime/stop', headers=http_headers, json=STOP_BODY)
            self.assertEqual(ok.status_code, 200)
            self.assertEqual(rpc.logins, [[E, S, 'host_bridge_stop']])

            async def boom(*_args):
                raise RuntimeError('synthetic unhandled crash')

            bridge.handle = boom
            crashed = await client.post('/v1/runtime/stop', headers=http_headers, json=STOP_BODY)
        self.assertEqual(crashed.status_code, 500)
        for resp in (ok, crashed):
            self.assertEqual(resp.headers['cache-control'], 'no-store')
            self.assertEqual(resp.headers['x-atum-contract-version'], VERSION)


PG_WRITE_FIXTURE_SQL = """
create schema atum;
create table atum.hosts(computer uuid primary key, incarnation uuid not null, digest text not null, owners jsonb not null);
create table atum.runtime(agent uuid primary key, row jsonb not null);
create table atum.calls(id bigserial primary key, fn text not null, pid int not null, xid text not null,
  advisory_locked boolean not null default false);
create table atum.drain_acks(request uuid primary key, owner uuid not null, phase text not null,
  agents jsonb not null, overall text not null);
create table atum.souls(agent uuid primary key, revision bigint not null, soul text not null);
create table atum.commits(computer uuid primary key, count int not null default 0);

create function atum.agent_runtime_host_enrollments() returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  insert into atum.calls(fn, pid, xid) values ('enrollments', pg_backend_pid(), pg_current_xact_id()::text);
  return (select coalesce(jsonb_agg(jsonb_build_object(
    'computer', computer, 'incarnation', incarnation, 'digest', digest, 'owners', owners)), '[]'::jsonb)
    from atum.hosts);
end $$;

create function atum.agent_runtime_host_snapshot(p_computer uuid, p_incarnation uuid, p_digest text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  insert into atum.calls(fn, pid, xid) values ('snapshot', pg_backend_pid(), pg_current_xact_id()::text);
  if not exists (select 1 from atum.hosts where computer = p_computer and incarnation = p_incarnation and digest = p_digest) then
    raise exception 'runtime_host_denied';
  end if;
  return (select coalesce(jsonb_agg(row order by agent), '[]'::jsonb) from atum.runtime);
end $$;

create function atum.host_payment_authority_floor(p_computer uuid) returns text
language sql security definer set search_path = pg_catalog, pg_temp as $$ select null::text $$;

create function atum.host_payment_authority_commit(p_computer uuid, p_incarnation uuid, p_digest text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_locked boolean;
begin
  select exists (
    select 1 from pg_locks
    where pid = pg_backend_pid() and locktype = 'advisory' and mode = 'ExclusiveLock' and granted
  ) into v_locked;
  insert into atum.calls(fn, pid, xid, advisory_locked)
    values ('commit', pg_backend_pid(), pg_current_xact_id()::text, v_locked);
  insert into atum.commits values (p_computer, 1)
    on conflict (computer) do update set count = atum.commits.count + 1;
  return jsonb_build_object('profile', 'atum.payment-authority/1', 'cleanupArmed', false);
end $$;

create function atum.host_drain_ack(p_computer uuid, p_incarnation uuid, p_digest text,
  p_owner uuid, p_request uuid, p_phase text, p_agents jsonb, p_overall text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  insert into atum.calls(fn, pid, xid) values ('drain_ack', pg_backend_pid(), pg_current_xact_id()::text);
  insert into atum.drain_acks values (p_request, p_owner, p_phase, p_agents, p_overall)
    on conflict (request) do update set phase = excluded.phase, agents = excluded.agents, overall = excluded.overall;
  return jsonb_build_object('requestId', p_request, 'state', p_overall, 'resume_requested', false);
end $$;

create function atum.host_bridge_start(p_computer uuid, p_incarnation uuid, p_digest text,
  p_owner uuid, p_agent uuid, p_generation bigint, p_audience text, p_key uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_row jsonb;
begin
  insert into atum.calls(fn, pid, xid) values ('start', pg_backend_pid(), pg_current_xact_id()::text);
  select row into v_row from atum.runtime where agent = p_agent;
  return jsonb_build_object('credential', 'pg-cred-' || p_key::text, 'expires_at', '2099-01-01T00:00:00Z', 'binding', v_row);
end $$;

create function atum.host_bridge_stop(p_computer uuid, p_incarnation uuid, p_digest text,
  p_owner uuid, p_agent uuid, p_generation bigint) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_row jsonb;
begin
  insert into atum.calls(fn, pid, xid) values ('stop', pg_backend_pid(), pg_current_xact_id()::text);
  select jsonb_set(row, '{desired}', '"stopped"') into v_row from atum.runtime where agent = p_agent;
  return v_row;
end $$;

create function atum.host_bridge_upgrade(p_computer uuid, p_incarnation uuid, p_digest text,
  p_owner uuid, p_agent uuid, p_generation bigint, p_image text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_row jsonb;
begin
  insert into atum.calls(fn, pid, xid) values ('upgrade', pg_backend_pid(), pg_current_xact_id()::text);
  select jsonb_set(jsonb_set(row, '{generation}', to_jsonb(p_generation + 1)), '{image}', to_jsonb(p_image))
    into v_row from atum.runtime where agent = p_agent;
  return v_row;
end $$;

create function atum.company_hire_host_ready(p_computer uuid, p_incarnation uuid, p_digest text,
  p_owner uuid, p_agent uuid, p_generation bigint) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  insert into atum.calls(fn, pid, xid) values ('hire_ready', pg_backend_pid(), pg_current_xact_id()::text);
  return null;
end $$;

create function atum.host_write_card_soul(p_computer uuid, p_incarnation uuid, p_digest text,
  p_owner uuid, p_agent uuid, p_generation bigint, p_expected_definition_revision bigint,
  p_expected_identity_revision bigint, p_soul text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare cur atum.souls;
begin
  insert into atum.calls(fn, pid, xid) values ('soul_write', pg_backend_pid(), pg_current_xact_id()::text);
  select * into cur from atum.souls where agent = p_agent for update;
  if cur.soul = p_soul and cur.revision in (p_expected_definition_revision, p_expected_definition_revision + 1) then
    return jsonb_build_object('definitionRevision', cur.revision);
  end if;
  if cur.revision <> p_expected_definition_revision then
    raise exception 'revision_conflict' using errcode = 'PT409';
  end if;
  update atum.souls set revision = cur.revision + 1, soul = p_soul where agent = p_agent;
  return jsonb_build_object('definitionRevision', cur.revision + 1, 'previousDigest', encode(sha256(convert_to(cur.soul, 'UTF8')), 'hex'));
end $$;

revoke all on all functions in schema atum from public;
create role atum_host_bridge login password {password};
grant usage on schema atum to atum_host_bridge;
grant execute on function
  atum.agent_runtime_host_enrollments(),
  atum.agent_runtime_host_snapshot(uuid, uuid, text),
  atum.host_payment_authority_floor(uuid),
  atum.host_payment_authority_commit(uuid, uuid, text),
  atum.host_drain_ack(uuid, uuid, text, uuid, uuid, text, jsonb, text),
  atum.host_bridge_start(uuid, uuid, text, uuid, uuid, bigint, text, uuid),
  atum.host_bridge_stop(uuid, uuid, text, uuid, uuid, bigint),
  atum.host_bridge_upgrade(uuid, uuid, text, uuid, uuid, bigint, text),
  atum.company_hire_host_ready(uuid, uuid, text, uuid, uuid, bigint),
  atum.host_write_card_soul(uuid, uuid, text, uuid, uuid, bigint, bigint, bigint, text)
  to atum_host_bridge;
"""


@unittest.skipUnless(DRIVER and PG_BIN, 'psycopg, psycopg_pool, and PostgreSQL required')
class WritePoolingPostgresTests(unittest.IsolatedAsyncioTestCase):
    @classmethod
    def setUpClass(cls):
        tmp = tempfile.TemporaryDirectory(prefix='atum-bridge-write-pool-')
        cls.addClassCleanup(tmp.cleanup)
        cls.root = Path(tmp.name)
        cls.pg_log = cls.root / 'pg.log'
        data = cls.root / 'data'
        env = {**os.environ, 'LC_ALL': 'C'}
        subprocess.run([str(PG_BIN / 'initdb'), '-D', str(data), '-U', 'postgres',
                        '-A', 'trust', '--no-locale', '-E', 'UTF8'],
                       check=True, capture_output=True, env=env)
        cls.port = free_port()
        subprocess.run([
            str(PG_BIN / 'pg_ctl'), '-D', str(data), '-l', str(cls.pg_log),
            '-o', f"-h 127.0.0.1 -k {cls.root} -p {cls.port} -c log_connections=on",
            '-w', 'start',
        ], check=True, capture_output=True, env=env)
        cls.addClassCleanup(lambda: subprocess.run(
            [str(PG_BIN / 'pg_ctl'), '-D', str(data), '-m', 'fast', '-w', 'stop'],
            capture_output=True, env=env))
        cls.admin = psycopg.connect(f'postgresql://postgres@127.0.0.1:{cls.port}/postgres', autocommit=True)
        cls.addClassCleanup(cls.admin.close)
        cls.admin.execute(PG_WRITE_FIXTURE_SQL.replace('{password}', f"'{ROLE_PASSWORD}'"))
        cls.relay = Relay(cls.port)
        cls.addClassCleanup(cls.relay.close)
        cls.dsn = f'postgresql://atum_host_bridge:{ROLE_PASSWORD}@127.0.0.1:{cls.relay.port}/postgres'

    def seed(self):
        self.admin.execute('truncate atum.hosts, atum.runtime, atum.calls, atum.drain_acks, atum.souls, atum.commits')
        self.admin.execute('insert into atum.hosts values (%s, %s, %s, %s)',
                           (COMPUTER, INC, DIGEST, json.dumps([OWNER])))
        self.admin.execute('insert into atum.runtime values (%s, %s)', (AGENT, json.dumps(ROW)))
        self.admin.execute('insert into atum.souls values (%s, 7, %s)', (AGENT, 'Original persona'))
        self.relay.reset()

    def calls(self):
        return self.admin.execute('select fn, pid, xid, advisory_locked from atum.calls order by id').fetchall()

    async def test_all_seven_write_routes_in_direct_and_pooled_pg17(self):
        cases = (
            ('/v1/host/payment-authority/commit', {}, ['enrollments', 'commit']),
            ('/v1/host/drain/ack', DRAIN_ACK_BODY, ['enrollments', 'drain_ack']),
            ('/v1/runtime/start', START_BODY, ['enrollments', 'snapshot', 'start']),
            ('/v1/runtime/stop', STOP_BODY, ['enrollments', 'snapshot', 'stop']),
            ('/v1/runtime/upgrade', UPGRADE_BODY, ['enrollments', 'snapshot', 'upgrade']),
            ('/v1/runtime/company-hire-ready', HIRE_READY_BODY, ['enrollments', 'snapshot', 'hire_ready']),
            (SOUL_WRITE, SOUL_BODY, ['enrollments', 'snapshot', 'soul_write']),
        )

        # Direct mode: each route executes on 1 TCP dial / 1 backend pid with separate xids.
        for path, body, expected_fns in cases:
            with self.subTest(mode='direct', path=path):
                self.seed()
                rpc = SQLRPC(self.dsn, session_pool=False)
                self.addCleanup(rpc.close)
                bridge = Bridge(rpc, [], dynamic=True)
                status, reply = await bridge.handle(path, PROFILED, body)
                self.assertEqual(status, 200, reply)
                rows = self.calls()
                self.assertEqual([r[0] for r in rows], expected_fns)
                self.assertEqual(len({r[1] for r in rows}), 1)  # single backend pid
                self.assertEqual(len({r[2] for r in rows}), len(expected_fns))  # distinct committed xids
                self.assertEqual(self.relay.accepted, 1)
                if path == '/v1/host/payment-authority/commit':
                    self.assertTrue(rows[-1][3], 'expected advisory xact lock held during commit')
                if path == '/v1/host/drain/ack':
                    stored = self.admin.execute(
                        'select agents, overall from atum.drain_acks where request = %s', (KEY,)).fetchone()
                    self.assertEqual(stored, (DRAIN_ACK_BODY['agents'], 'drained'))
                rpc.close()

        # Pooled mode: all 7 routes share warm pool session(s) with 1 checkout per route,
        # plus soul replay + PT409 conflict verification against real PG17.
        self.seed()
        rpc = SQLRPC(self.dsn, session_pool=True)
        self.addCleanup(rpc.close)
        bridge = Bridge(rpc, [], dynamic=True)
        checkouts = []
        orig_session = rpc._sessions.session

        def counting_session(deadline, guard):
            checkouts.append(1)
            return orig_session(deadline, guard)

        with patch.object(rpc._sessions, 'session', side_effect=counting_session):
            for path, body, expected_fns in cases:
                with self.subTest(mode='pooled', path=path):
                    self.admin.execute('truncate atum.calls')
                    checkouts.clear()
                    if path == SOUL_WRITE:
                        with self.assertLogs('atum_cloud_host_bridge', level='INFO') as logs:
                            status, reply = await bridge.handle(path, PROFILED, body)
                        self.assertEqual((status, reply['data']), (200, {'definitionRevision': 8}))
                        self.assertEqual(len(logs.output), 1)
                        self.assertNotIn(SOUL_BODY['soul'], logs.output[0])
                        self.assertIn(
                            'previous_digest=' + hashlib.sha256(b'Original persona').hexdigest(),
                            logs.output[0],
                        )
                    else:
                        status, reply = await bridge.handle(path, PROFILED, body)
                        self.assertEqual(status, 200, reply)
                    self.assertEqual(len(checkouts), 1)
                    rows = self.calls()
                    self.assertEqual([r[0] for r in rows], expected_fns)
                    self.assertEqual(len({r[1] for r in rows}), 1)
                    self.assertEqual(len({r[2] for r in rows}), len(expected_fns))

            # Idempotent soul replay: 1 checkout, 200, zero new audit log.
            checkouts.clear()
            status, reply = await bridge.handle(SOUL_WRITE, PROFILED, SOUL_BODY)
            self.assertEqual((status, reply['data']), (200, {'definitionRevision': 8}))
            self.assertEqual(len(checkouts), 1)

            # Conflicting soul draft: 1 checkout, real SQL PT409 -> 409 revision_conflict.
            checkouts.clear()
            status, reply = await bridge.handle(SOUL_WRITE, PROFILED, {**SOUL_BODY, 'soul': 'Conflicting draft'})
            self.assertEqual((status, reply['error']), (409, {
                'kind': 'refused', 'code': 'revision_conflict', 'retryable': False}))
            self.assertEqual(len(checkouts), 1)
            stored_soul = self.admin.execute('select soul from atum.souls where agent = %s', (AGENT,)).fetchone()[0]
            self.assertEqual(stored_soul, SOUL_BODY['soul'])

        rpc.close()
        gc.collect()
        await until(lambda: self.admin.execute(
            "select count(*) from pg_stat_activity where usename = 'atum_host_bridge'"
        ).fetchone()[0] == 0)


if __name__ == '__main__':
    unittest.main()
