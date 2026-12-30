"""PR-W5 tests for the unified fenced pull helper and pooled host_read across token_pull routes."""
import asyncio
import gc
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import session_pool  # noqa: E402
from app import Bridge, PAYMENT_AUTHORITY_PROFILE, VERSION  # noqa: E402
from errors import Failure  # noqa: E402
from rpc import SQLRPC  # noqa: E402
from test_company_s2_seam import (  # noqa: E402
    AGENT_COS, AGENT_PAIR, COMPANY_ID, COMPUTER, DIGEST, INC, TOKEN,
    make_company_row, make_member_row,
)
from test_http import AGENT, FOREIGN, OWNER, ROW  # noqa: E402
from test_payment_authority import PG_BIN, free_port  # noqa: E402
from test_sql_session_pool import Relay, until  # noqa: E402

try:
    import psycopg
    import psycopg_pool  # noqa: F401
    DRIVER = True
except ImportError:
    DRIVER = False

E = 'agent_runtime_host_enrollments'
C = 'agent_runtime_credential_check'
S = 'agent_runtime_host_snapshot'
F = 'host_payment_authority_floor'
ROLE_PASSWORD = 'T' * 48
PROFILED = {
    'x-atum-contract-version': VERSION,
    'authorization': 'Bearer ' + TOKEN,
    'x-atum-computer': COMPUTER,
    'x-atum-incarnation': INC,
    'x-atum-host-profile': PAYMENT_AUTHORITY_PROFILE,
}
HEADERLESS = {k: v for k, v in PROFILED.items() if k != 'x-atum-host-profile'}
TURN_REQUEST = {
    'room': '!u0DefaultChannel:example.invalid',
    'event': '$ev1',
    'phase': 'reserve',
    'request': {'capabilityDigest': 'a' * 64},
}
HEALTH_REQUEST = {
    'schemaVersion': 1,
    'healthy': True,
    'pluginRevision': '2026.12.21-prw5',
    'imageLabel': True,
    'joinedRooms': ['!u0DefaultChannel:example.invalid'],
    'pendingInvites': [],
    'containerStartedAt': '2026-12-21T00:00:00Z',
}
HEALTH_REPLY = {
    'profile': 'atum.company-host/1',
    'health': {'schemaVersion': 1, 'recorded': True, 'restartPending': False, 'outsidePartition': False},
}
TURN_REPLY = {'profile': 'atum.company-host/1', 'wire': 'atum.company-turn/2', 'receipt': {'state': 'reserved'}}
MATRIX_REPLY = {'accessToken': 'synthetic-matrix-secret', 'expiresAt': '2099-01-01T00:00:00Z'}
GUEST_REPLY = {'state': 'current', 'secretMarker': 'synthetic-guest-secret'}
OWNER_ROW = {**ROW, 'computer': COMPUTER, 'incarnation': INC}


def _wire(status, body):
    return status, json.dumps(body, sort_keys=True, separators=(',', ':')).encode('utf-8')


class RecordingSharedRPC:
    """In-memory RPC that records exact login groupings for plain vs host_read modes."""

    def __init__(self, *, host_reads=True):
        self.host_reads = host_reads
        self.digest = DIGEST
        self.owners = [OWNER, COMPANY_ID]
        self.rows = [dict(OWNER_ROW), make_company_row(), make_member_row()]
        self.by_cred = {
            'cred-owner': self.rows[0],
            'cred-company': self.rows[1],
            'cred-member': self.rows[2],
        }
        self.floor = None
        self.logins = []

    def _run(self, name, params):
        if name == E:
            return [dict(computer=COMPUTER, incarnation=INC, digest=self.digest, owners=list(self.owners))]
        if name == F:
            return self.floor
        if name == S:
            return list(self.rows)
        if name == C:
            cred = params['p_credential']
            if cred not in self.by_cred:
                raise Failure('credential_denied', 403)
            return dict(self.by_cred[cred])
        if name == 'host_model_key_check':
            return True
        if name == 'host_google_route':
            return True
        raise AssertionError(f'unexpected rpc {name}')

    async def call(self, name, params):
        self.logins.append([name])
        return self._run(name, params)

    async def host_read(self, name, admit, *, followup=None):
        login = [E]
        self.logins.append(login)
        host, params = admit(self._run(E, {}))
        login.append(name)
        result = self._run(name, params)
        if followup is not None:
            step, step_params = followup(host, result)
            login.append(step)
            result = self._run(step, step_params)
        return host, result


class FencedHelperUnitTests(unittest.IsolatedAsyncioTestCase):
    def make_bridge(self, *, host_reads=True, on_io=None):
        rpc = RecordingSharedRPC(host_reads=host_reads)

        async def wrap(reply):
            if on_io is not None:
                on_io(rpc)
            return reply

        bridge = Bridge(
            rpc, [], dynamic=True, company_s2_enabled=True,
            matrix_read=lambda h, p: wrap(MATRIX_REPLY),
            company_turn_read=lambda h, p: wrap(TURN_REPLY),
            company_health_read=lambda h, p: wrap(HEALTH_REPLY),
            guest_read=lambda h, p: wrap(GUEST_REPLY),
            token_read=lambda h, p: wrap({'access_token': 'synthetic-codex-secret'}),
            model_read=lambda h, p: wrap({'api_key': 'sk-or-synthetic', 'key_hash': 'a' * 64}),
            openrouter_free_read=lambda h, p: wrap({'api_key': 'sk-or-free-synthetic'}),
        )
        return bridge, rpc

    async def test_model_key_and_google_route_fold_followups_into_shared_login(self):
        from google_route import GoogleRoute

        body = {k: OWNER_ROW[k] for k in ('owner', 'agent', 'generation', 'computer', 'incarnation')}
        for path in ('/v1/runtime/model-key', '/v1/runtime/account/openrouter-free/mint'):
            with self.subTest(path=path):
                bridge, rpc = self.make_bridge(host_reads=True)
                status, _ = await bridge.handle(path, PROFILED, body)
                self.assertEqual(status, 200)
                self.assertEqual(rpc.logins, [[E, S, 'host_model_key_check'], [E, S, 'host_model_key_check']])

        for action in ('check', 'publish'):
            with self.subTest(google_route=action):
                bridge, rpc = self.make_bridge(host_reads=True)
                bridge.google_route = GoogleRoute(dict(
                    url='http://127.0.0.1:18793/v1', revision='s2-test-1', certified_images=[OWNER_ROW['image']],
                ))
                status, _ = await bridge.handle('/v1/runtime/google-route/' + action, PROFILED, body)
                self.assertEqual(status, 200)
                self.assertEqual(rpc.logins, [[E, S, 'host_google_route']])

    def route_cases(self):
        return (
            ('matrix_owner', '/v1/runtime/matrix-token',
             {**PROFILED, 'x-atum-runtime-credential': 'cred-owner'},
             {'owner': OWNER, 'agent': AGENT, 'generation': 1}, [[E, C], [E, C]], 4),
            ('matrix_member', '/v1/runtime/matrix-token',
             {**PROFILED, 'x-atum-runtime-credential': 'cred-member'},
             {'owner': COMPANY_ID, 'agent': AGENT_PAIR, 'generation': 4}, [[E, C], [E, C]], 4),
            ('company_turn', '/v1/runtime/company-turn',
             {**PROFILED, 'x-atum-runtime-credential': 'cred-company'},
             {'owner': COMPANY_ID, 'agent': AGENT_COS, 'generation': 4, **TURN_REQUEST}, [[E, C], [E, C]], 4),
            ('company_health', '/v1/runtime/company-health',
             {**PROFILED, 'x-atum-runtime-credential': 'cred-company'},
             {'owner': COMPANY_ID, 'agent': AGENT_COS, 'generation': 4, **HEALTH_REQUEST}, [[E, C], [E, C]], 4),
            ('guest_current', '/v1/runtime/guest',
             {**PROFILED, 'x-atum-runtime-credential': 'cred-owner'},
             {'owner': OWNER, 'agent': AGENT, 'generation': 1, 'phase': 'current', 'payload': {}}, [[E, C], [E, C]], 4),
            ('guest_delivery_claim', '/v1/runtime/guest',
             {**PROFILED, 'x-atum-runtime-credential': 'cred-owner'},
             {'owner': OWNER, 'agent': AGENT, 'generation': 1, 'phase': 'delivery_claim', 'payload': {}}, [[E, C]], 2),
        )

    async def test_byte_identical_responses_and_halved_logins_across_all_fenced_routes(self):
        for label, path, headers, body, shared_logins, plain_count in self.route_cases():
            with self.subTest(label=label):
                plain_bridge, plain_rpc = self.make_bridge(host_reads=False)
                shared_bridge, shared_rpc = self.make_bridge(host_reads=True)
                plain_wire = _wire(*await plain_bridge.handle(path, headers, body))
                shared_wire = _wire(*await shared_bridge.handle(path, headers, body))
                self.assertEqual(shared_wire, plain_wire)
                self.assertEqual(shared_wire[0], 200)
                self.assertEqual(shared_rpc.logins, shared_logins)
                self.assertEqual(len(plain_rpc.logins), plain_count)
                self.assertTrue(all(len(login) == 1 for login in plain_rpc.logins))

        # Headerless dynamic requests still run the floor check and never share the enrollment login.
        for label, path, headers, body, _, _ in self.route_cases():
            with self.subTest(headerless=label):
                bridge, rpc = self.make_bridge(host_reads=True)
                hdrs = {**HEADERLESS, 'x-atum-runtime-credential': headers['x-atum-runtime-credential']}
                status, _ = await bridge.handle(path, hdrs, body)
                self.assertEqual(status, 200)
                self.assertTrue(all(len(login) == 1 for login in rpc.logins))
                self.assertIn([F], rpc.logins)

    async def test_post_io_revocation_and_drift_fail_closed_and_never_leak_tokens(self):
        secrets = ('synthetic-matrix-secret', 'synthetic-guest-secret', 'reserved', 'recorded')

        def mutate_gen(rpc, cred):
            row = dict(rpc.by_cred[cred])
            row['generation'] += 1
            if row.get('company_binding') is not None:
                row['company_binding'] = {**row['company_binding'], 'generation': row['generation']}
            rpc.by_cred[cred] = row

        def mutate_stopped(rpc, cred):
            rpc.by_cred[cred] = {**rpc.by_cred[cred], 'desired': 'stopped'}

        def mutate_draining(rpc, cred):
            rpc.by_cred[cred] = {**rpc.by_cred[cred], 'desired': 'draining'}

        def mutate_host_rotate(rpc, _cred):
            rpc.digest = hashlib.sha256(b'rotated-secret').hexdigest()

        def mutate_owner_removed(rpc, _cred):
            rpc.owners = [FOREIGN]

        mutations = (
            ('generation', mutate_gen, 'binding_denied'),
            ('stopped', mutate_stopped, 'binding_denied'),
            ('draining', mutate_draining, 'binding_denied'),
            ('host_rotate', mutate_host_rotate, 'host_denied'),
            ('owner_removed', mutate_owner_removed, 'binding_denied'),
        )
        for label, path, headers, body, _, _ in self.route_cases():
            if label == 'guest_delivery_claim':
                continue
            cred = headers['x-atum-runtime-credential']
            for kind, mutator, expected_code in mutations:
                with self.subTest(route=label, mutation=kind):
                    plain_bridge, _ = self.make_bridge(host_reads=False, on_io=lambda r, m=mutator, c=cred: m(r, c))
                    shared_bridge, _ = self.make_bridge(host_reads=True, on_io=lambda r, m=mutator, c=cred: m(r, c))
                    plain_st, plain_res = await plain_bridge.handle(path, headers, body)
                    shared_st, shared_res = await shared_bridge.handle(path, headers, body)
                    self.assertEqual(_wire(shared_st, shared_res), _wire(plain_st, plain_res))
                    self.assertEqual((shared_st, shared_res['error']['code']), (403, expected_code))
                    raw = json.dumps(shared_res)
                    for secret in secrets:
                        self.assertNotIn(secret, raw)

        # Company membershipEpoch drift during I/O also fails closed identically.
        def bump_epoch(rpc):
            row = make_member_row()
            row['company_binding']['membershipEpoch'] += 1
            rpc.by_cred['cred-member'] = row

        for host_reads in (False, True):
            bridge, _ = self.make_bridge(host_reads=host_reads, on_io=bump_epoch)
            st, res = await bridge.handle(
                '/v1/runtime/matrix-token',
                {**PROFILED, 'x-atum-runtime-credential': 'cred-member'},
                {'owner': COMPANY_ID, 'agent': AGENT_PAIR, 'generation': 4},
            )
            self.assertEqual((st, res['error']['code']), (403, 'binding_denied'))
            self.assertNotIn('synthetic-matrix-secret', json.dumps(res))

    async def test_refused_admission_on_shared_login_never_dispatches_credential_check(self):
        # Invalid host bearer or missing runtime credential stops before agent_runtime_credential_check.
        bridge, rpc = self.make_bridge(host_reads=True)
        bad_host = {**PROFILED, 'authorization': 'Bearer wrong', 'x-atum-runtime-credential': 'cred-owner'}
        st, res = await bridge.handle('/v1/runtime/matrix-token', bad_host,
                                      {'owner': OWNER, 'agent': AGENT, 'generation': 1})
        self.assertEqual((st, res['error']['code']), (403, 'host_denied'))
        self.assertEqual(rpc.logins, [[E]])

        rpc.logins.clear()
        no_cred_guest = dict(PROFILED)
        st, res = await bridge.handle('/v1/runtime/guest', no_cred_guest,
                                      {'owner': OWNER, 'agent': AGENT, 'generation': 1, 'phase': 'current', 'payload': {}})
        self.assertEqual((st, res['error']['code']), (401, 'credential_denied'))
        self.assertEqual(rpc.logins, [[E]])


PG_FIXTURE_SQL = """
create schema atum;
create table atum.hosts(computer uuid primary key, incarnation uuid not null, digest text not null, owners jsonb not null);
create table atum.creds(cred text primary key, row jsonb not null);
create table atum.calls(id bigserial primary key, fn text not null, pid int not null, xid text not null,
  isolation text not null);

create function atum.agent_runtime_host_enrollments() returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  insert into atum.calls(fn, pid, xid, isolation)
    values ('enrollments', pg_backend_pid(), pg_current_xact_id()::text, current_setting('transaction_isolation'));
  return coalesce((select jsonb_agg(jsonb_build_object(
    'computer', computer, 'incarnation', incarnation, 'digest', digest, 'owners', owners))
    from atum.hosts), '[]'::jsonb);
end $$;

create function atum.agent_runtime_credential_check(p_credential text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_row jsonb;
begin
  insert into atum.calls(fn, pid, xid, isolation)
    values ('credential_check', pg_backend_pid(), pg_current_xact_id()::text, current_setting('transaction_isolation'));
  select row into v_row from atum.creds where cred = p_credential;
  if v_row is null then
    raise exception 'runtime_credential_denied' using errcode = 'P0001';
  end if;
  return v_row;
end $$;

create function atum.host_payment_authority_floor(p_computer uuid) returns text
language sql security definer set search_path = pg_catalog, pg_temp as $$
  select null::text;
$$;

revoke all on all functions in schema atum from public;
create role atum_host_bridge login password {password};
grant usage on schema atum to atum_host_bridge;
grant execute on function atum.agent_runtime_host_enrollments(),
  atum.agent_runtime_credential_check(text),
  atum.host_payment_authority_floor(uuid) to atum_host_bridge;
"""


@unittest.skipUnless(DRIVER and PG_BIN, 'psycopg, psycopg_pool, and PostgreSQL required')
class FencedHelperPostgresTests(unittest.IsolatedAsyncioTestCase):
    @classmethod
    def setUpClass(cls):
        tmp = tempfile.TemporaryDirectory(prefix='atum-bridge-prw5-')
        cls.addClassCleanup(tmp.cleanup)
        data = Path(tmp.name) / 'data'
        port = free_port()
        env = {**os.environ, 'LC_ALL': 'C'}
        subprocess.run([str(PG_BIN / 'initdb'), '-N', '-D', str(data), '--wal-segsize=1', '-U', 'postgres',
                        '-A', 'trust', '--no-locale', '-E', 'UTF8'], check=True, capture_output=True, env=env)
        (data / 'pg_hba.conf').write_text('host all postgres 127.0.0.1/32 trust\n'
                                          'host all atum_host_bridge 127.0.0.1/32 scram-sha-256\n')
        cls.server_log = Path(tmp.name) / 'server.log'
        options = (f'-h 127.0.0.1 -p {port} -F -c unix_socket_directories= -c shared_buffers=4MB '
                   '-c min_wal_size=2MB -c max_wal_size=8MB -c max_connections=60 -c log_connections=on')
        started = subprocess.run([str(PG_BIN / 'pg_ctl'), '-D', str(data), '-l', str(cls.server_log),
                                  '-o', options, '-w', 'start'], capture_output=True, text=True, env=env)
        if started.returncode != 0:
            raise RuntimeError('pg_ctl start failed: ' + started.stderr)
        cls.addClassCleanup(subprocess.run, [str(PG_BIN / 'pg_ctl'), '-D', str(data), '-m', 'immediate', 'stop'],
                            capture_output=True, env=env)
        cls.admin_dsn = f'host=127.0.0.1 port={port} user=postgres dbname=postgres'
        with psycopg.connect(cls.admin_dsn, autocommit=True) as admin:
            admin.execute(psycopg.sql.SQL(PG_FIXTURE_SQL).format(password=psycopg.sql.Literal(ROLE_PASSWORD)))
        cls.relay = Relay(port)
        cls.addClassCleanup(cls.relay.close)
        cls.dsn = (f'host=127.0.0.1 port={cls.relay.port} sslmode=disable gssencmode=disable '
                   f'user=atum_host_bridge dbname=postgres password={ROLE_PASSWORD}')

    def setUp(self):
        self.admin = psycopg.connect(self.admin_dsn, autocommit=True)
        self.addCleanup(self.admin.close)
        self.seed()

    def seed(self):
        self.admin.execute('truncate atum.hosts, atum.creds, atum.calls')
        self.admin.execute('insert into atum.hosts values (%s, %s, %s, %s)',
                           (COMPUTER, INC, DIGEST, json.dumps([OWNER, COMPANY_ID])))
        for cred, row in (('cred-owner', OWNER_ROW), ('cred-company', make_company_row()),
                          ('cred-member', make_member_row())):
            self.admin.execute('insert into atum.creds values (%s, %s)', (cred, json.dumps(row)))
        self.relay.reset()

    def role_sessions(self, state=None):
        if state is None:
            return self.admin.execute("select count(*) from pg_stat_activity where usename = 'atum_host_bridge'").fetchone()[0]
        return self.admin.execute(
            "select count(*) from pg_stat_activity where usename = 'atum_host_bridge' and state = %s", (state,)
        ).fetchone()[0]

    def idle_in_pool(self, sql_rpc):
        return sql_rpc._sessions._pool.get_stats().get('pool_available', 0)

    def logins(self):
        return self.server_log.read_text(errors='replace').count('connection authorized: user=atum_host_bridge')

    def make_rpc(self, *, session_pool_enabled=False):
        sql_rpc = SQLRPC(self.dsn, session_pool=session_pool_enabled)
        self.addCleanup(sql_rpc.close)
        return sql_rpc

    def make_bridge(self, sql_rpc, *, on_io=None):
        async def wrap(reply):
            if on_io is not None:
                await on_io()
            return reply

        return Bridge(
            sql_rpc, [], dynamic=True, company_s2_enabled=True,
            matrix_read=lambda h, p: wrap(MATRIX_REPLY),
            company_turn_read=lambda h, p: wrap(TURN_REPLY),
            company_health_read=lambda h, p: wrap(HEALTH_REPLY),
            guest_read=lambda h, p: wrap(GUEST_REPLY),
        )

    def routes(self):
        return (
            ('/v1/runtime/matrix-token', {**PROFILED, 'x-atum-runtime-credential': 'cred-member'},
             {'owner': COMPANY_ID, 'agent': AGENT_PAIR, 'generation': 4}, (4, 2)),
            ('/v1/runtime/company-turn', {**PROFILED, 'x-atum-runtime-credential': 'cred-company'},
             {'owner': COMPANY_ID, 'agent': AGENT_COS, 'generation': 4, **TURN_REQUEST}, (4, 2)),
            ('/v1/runtime/company-health', {**PROFILED, 'x-atum-runtime-credential': 'cred-company'},
             {'owner': COMPANY_ID, 'agent': AGENT_COS, 'generation': 4, **HEALTH_REQUEST}, (4, 2)),
            ('/v1/runtime/guest', {**PROFILED, 'x-atum-runtime-credential': 'cred-owner'},
             {'owner': OWNER, 'agent': AGENT, 'generation': 1, 'phase': 'current', 'payload': {}}, (4, 2)),
            ('/v1/runtime/guest', {**PROFILED, 'x-atum-runtime-credential': 'cred-owner'},
             {'owner': OWNER, 'agent': AGENT, 'generation': 1, 'phase': 'delivery_claim', 'payload': {}}, (2, 1)),
        )

    async def test_direct_and_pooled_modes_are_byte_identical_and_reduce_sql_logins(self):
        # 1. Direct mode: compare plain (host_reads=False) vs shared (host_reads=True) on real PG17.
        direct_wires = {}
        for path, headers, body, (plain_expected, shared_expected) in self.routes():
            key = (path, body.get('phase'))
            for shared, expected_logins in ((False, plain_expected), (True, shared_expected)):
                self.seed()
                rpc = self.make_rpc(session_pool_enabled=False)
                bridge = self.make_bridge(rpc)
                before_logins = self.logins()
                with (patch.object(SQLRPC, 'host_reads', False) if not shared else patch.object(SQLRPC, 'host_reads', True)):
                    status, reply = await bridge.handle(path, headers, body)
                await until(lambda: self.role_sessions() == 0)
                self.assertEqual(status, 200, reply)
                self.assertEqual(self.relay.accepted, expected_logins)
                self.assertEqual(self.logins() - before_logins, expected_logins)
                calls = self.admin.execute('select fn, pid, xid, isolation from atum.calls order by id').fetchall()
                self.assertEqual({c[3] for c in calls}, {'read committed'})
                self.assertEqual(len({c[2] for c in calls}), len(calls))  # every RPC in its own committed xid
                if shared:
                    # Each (enrollments, credential_check) pair shares one backend PID.
                    for i in range(0, len(calls), 2):
                        self.assertEqual((calls[i][0], calls[i + 1][0]), ('enrollments', 'credential_check'))
                        self.assertEqual(calls[i][1], calls[i + 1][1])
                wire = _wire(status, reply)
                if key in direct_wires:
                    self.assertEqual(wire, direct_wires[key])
                else:
                    direct_wires[key] = wire

        # 2. Pooled mode (sql_session_pool=True with RESET ALL): all 5 calls share 1 single SQL login!
        self.seed()
        pooled_rpc = self.make_rpc(session_pool_enabled=True)

        async def wait_reset():
            # Realistic outbound HTTP latency lets the background RESET ALL complete before post-check.
            await until(lambda: self.idle_in_pool(pooled_rpc) == self.role_sessions() == 1)

        pooled_bridge = self.make_bridge(pooled_rpc, on_io=wait_reset)
        before_logins = self.logins()
        for path, headers, body, _ in self.routes():
            key = (path, body.get('phase'))
            status, reply = await pooled_bridge.handle(path, headers, body)
            self.assertEqual(_wire(status, reply), direct_wires[key])
            await until(lambda: self.idle_in_pool(pooled_rpc) == self.role_sessions() == 1)
        # 5 fenced routes (18 total SQL RPCs!) executed on 1 single PostgreSQL login!
        self.assertEqual(self.relay.accepted, 1)
        self.assertEqual(self.logins() - before_logins, 1)
        pooled_rpc.close()
        await until(lambda: self.role_sessions() == 0)
        gc.collect()

    async def test_pooled_fenced_pulls_release_db_session_before_http_and_fence_revocation(self):
        self.seed()
        pooled_rpc = self.make_rpc(session_pool_enabled=True)

        # Prove ZERO DB sessions are checked out or idle-in-transaction during outbound HTTP I/O
        # AND post-I/O revocation committed in Postgres during HTTP I/O fails closed without leaking.
        for path, headers, body, _ in self.routes()[:4]:
            self.seed()
            cred = headers['x-atum-runtime-credential']
            in_http = asyncio.Event()
            release_http = asyncio.Event()

            async def on_io(cred=cred, in_http=in_http, release_http=release_http):
                in_http.set()
                await release_http.wait()
                # Revoke binding in Postgres while outbound HTTP is completing.
                with psycopg.connect(self.admin_dsn, autocommit=True) as other:
                    other.execute(
                        "update atum.creds set row = jsonb_set(row, '{desired}', '\"stopped\"') where cred = %s",
                        (cred,),
                    )

            bridge = self.make_bridge(pooled_rpc, on_io=on_io)
            task = asyncio.create_task(bridge.handle(path, headers, body))
            await asyncio.wait_for(in_http.wait(), 2.0)

            # While HTTP I/O is blocked, DB session is cleanly returned to pool (never idle in transaction).
            await until(lambda: self.idle_in_pool(pooled_rpc) == self.role_sessions() and self.role_sessions() >= 1)
            self.assertEqual(self.role_sessions('idle in transaction'), 0)
            dials_mid = self.relay.accepted

            release_http.set()
            status, reply = await asyncio.wait_for(task, 2.0)
            self.assertEqual((status, reply['error']['code']), (403, 'binding_denied'))
            self.assertNotIn('synthetic-matrix-secret', json.dumps(reply))
            self.assertNotIn('synthetic-guest-secret', json.dumps(reply))
            # Post-check reused the warm pooled session with ZERO new SQL logins!
            self.assertEqual(self.relay.accepted, dials_mid)

        pooled_rpc.close()
        await until(lambda: self.role_sessions() == 0)


if __name__ == '__main__':
    unittest.main()
