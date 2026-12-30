"""Profiled dynamic host logins with separate transactions and Python dispatch gates.

The first class needs no driver. HostReadPostgresTests uses real psycopg and a
disposable PostgreSQL cluster on loopback with synthetic rows. It counts
logins twice: TCP dials at a loopback relay, and the server's own
`connection authorized` log lines for the bridge role. It skips when psycopg
or PostgreSQL is absent.
"""
import asyncio
import concurrent.futures
from contextlib import ExitStack, nullcontext
import gc
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import time
import types
import unittest
from unittest.mock import MagicMock, patch
import uuid

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import app as app_module  # noqa: E402
import native_mac  # noqa: E402
import session_pool  # noqa: E402
from app import Bridge, PAYMENT_AUTHORITY_PROFILE, VERSION  # noqa: E402
from auth import Enrollment  # noqa: E402
from errors import Failure  # noqa: E402
from rpc import CONNECT_KWARGS, ENROLLMENTS, RPC_NAMES, SHARED_LOGIN_CALLS, SQLRPC  # noqa: E402
from test_http import AGENT, COMPUTER, FOREIGN, INC, KEY, OWNER, ROW, TOKEN  # noqa: E402
from test_payment_authority import PG_BIN, free_port, valid_decision  # noqa: E402
from test_sql_session_pool import DSN, FakeSessions, Relay, until  # noqa: E402

try:
    import psycopg
    DRIVER = True
except ImportError:
    DRIVER = False

DIGEST = hashlib.sha256(TOKEN.encode()).hexdigest()
ROLE_PASSWORD = 'H' * 48
SNAPSHOT = 'agent_runtime_host_snapshot'
DISCOVERY = 'agent_runtime_host_discovery'
CREDENTIAL_CHECK = 'agent_runtime_credential_check'
DRAIN = 'host_drain_poll'
REQUEST = '00000000-0000-0000-0000-0000000000d1'
NOTICE_BODY = {'owner': OWNER, 'agent': AGENT, 'failure_reason': None}
BATCH = '/v1/host/owner-notice/batch'
MISSING = '00000000-0000-0000-0000-000000000099'
EPISODE = str(uuid.UUID(hashlib.md5((OWNER + AGENT).encode()).hexdigest()))
PENDING = {'state': 'pending', 'notice': {'owner': OWNER, 'agent': AGENT, 'episode': EPISODE}}
HEADERS = {'x-atum-contract-version': VERSION, 'authorization': 'Bearer ' + TOKEN,
           'x-atum-computer': COMPUTER, 'x-atum-incarnation': INC,
           'x-atum-host-profile': PAYMENT_AUTHORITY_PROFILE}
UNAVAILABLE = (503, {'kind': 'unavailable', 'code': 'authority_unavailable', 'retryable': True})
FIXTURES = Path(__file__).resolve().parent / 'fixtures'
MAC_LIST = json.loads((FIXTURES / 'native-mac-list-positive.json').read_text())
MAC_PUBLISH = json.loads((FIXTURES / 'native-mac-publish-positive.json').read_text())
MAC_ROUTES = ((MAC_LIST['path'], MAC_LIST['body'], MAC_LIST['result']),
              (MAC_PUBLISH['path'], MAC_PUBLISH['body'], MAC_PUBLISH['result']))


def refusal(code):
    return {'kind': 'refused', 'code': code, 'retryable': False}


class FakeDriver:
    """psycopg stand-in that records what one login is asked to do."""

    def __init__(self, replies=()):
        self.module = types.ModuleType('psycopg')
        self.module.Error = type('Error', (Exception,), {
            'sqlstate': None, 'diag': types.SimpleNamespace(message_primary='')})
        self.module.IsolationLevel = types.SimpleNamespace(REPEATABLE_READ='repeatable read')
        self.module.sql = MagicMock(name='psycopg.sql')
        self.module.connect = self.connect
        self.replies = list(replies)
        self.events = []
        self.connects = []

    def connect(self, *args, **kwargs):
        self.connects.append((args, kwargs))
        if not self.replies:
            raise self.module.Error('synthetic connect failure')
        return self

    def __enter__(self):
        return self

    def __exit__(self, kind, *_):
        self.events.append('rollback' if kind else 'commit')
        return False

    def close(self):
        self.events.append('close')

    def cursor(self):
        return nullcontext(self)

    def execute(self, query, params=None):
        self.events.append('execute')

    def fetchone(self):
        return (self.replies.pop(0),)

    def commit(self):
        self.events.append('commit')


class HostReadUnitTests(unittest.IsolatedAsyncioTestCase):
    async def test_notice_batch_validates_before_authentication(self):
        driver = self.install()
        bridge = Bridge(self.make(), [], dynamic=True)
        headers = dict(HEADERS, authorization='bad')
        body = dict(owner=OWNER, agents=[AGENT])
        for bad in ({}, {'owner': OWNER}, {'agents': [AGENT]}, NOTICE_BODY, dict(body, owner='bad'),
                    dict(body, failure_reason=None), dict(body, agents=[]), dict(body, agents=AGENT),
                    dict(body, agents=[AGENT, AGENT]), dict(body, agents=[AGENT, 'bad']),
                    dict(body, agents=[{}]), dict(body, agents=[str(uuid.uuid4()) for _ in range(65)])):
            with self.subTest(bad):
                status, reply = await bridge.handle(BATCH, headers, bad)
                self.assertEqual((status, reply['error']), (400, refusal('invalid_request')))
        self.assertEqual(driver.connects, [])
        self.assertNotIn(BATCH[4:], app_module.DROPPABLE)

    async def test_notice_batch_boundary_and_host_refusals(self):
        agents = [str(uuid.uuid4()) for _ in range(64)]
        body = dict(owner=OWNER, agents=agents)
        host = Enrollment(COMPUTER, INC, DIGEST, frozenset([OWNER]))
        rpc = MagicMock(host_reads=False)
        bridge = Bridge(rpc, [host])
        for failure in (Failure('runtime_stale'), Failure('host_untrusted'), Failure('authority_unavailable', 503)):
            seen = []

            async def call(name, params):
                if name == SNAPSHOT:
                    return [dict(ROW, agent=agent) for agent in reversed(agents)]
                self.assertEqual(name, 'host_owner_notice')
                agent = agents[len(seen)]
                self.assertEqual(params, dict(p_computer=COMPUTER, p_incarnation=INC, p_digest=DIGEST,
                                              p_owner=OWNER, p_agent=agent, p_failure_reason=None))
                seen.append(agent)
                if len(seen) == 2:
                    raise failure
                return {'agent': agent}

            rpc.call = call
            status, reply = await bridge.handle(BATCH, HEADERS, body)
            if failure.code == 'runtime_stale':
                self.assertEqual(status, 200)
                self.assertEqual(seen, agents)
                results = reply['data']['results']
                self.assertEqual(list(results), agents)
                self.assertEqual(results[agents[1]], {'ok': False, 'error': refusal(failure.code)})
                self.assertEqual(results[agents[-1]], {'ok': True, 'data': {'agent': agents[-1]}})
            else:
                self.assertEqual((status, reply['error']['code']), (failure.status, failure.code))
                self.assertEqual(seen, agents[:2])

    def install(self, replies=()):
        driver = FakeDriver(replies)
        modules = patch.dict(sys.modules, {'psycopg': driver.module, 'psycopg.sql': driver.module.sql})
        modules.start()
        self.addCleanup(modules.stop)
        connection = patch.object(SQLRPC, '_connection_class', driver.module)
        connection.start()
        self.addCleanup(connection.stop)
        return driver

    def make(self, **kwargs):
        sql_rpc = SQLRPC(DSN, **kwargs)
        self.addCleanup(sql_rpc.close)
        return sql_rpc

    def test_only_allowed_calls_may_share_the_enrollment_login(self):
        # Deliberate: drain poll/ack, payment-authority commit and company_brain write,
        # and are listed because the request dispatches them after its own gates.
        # Snapshot-gated writes (notice, start, stop, upgrade, hire-ready, soul) are not listed.
        self.assertEqual(
            SHARED_LOGIN_CALLS,
            {DISCOVERY, SNAPSHOT, CREDENTIAL_CHECK, DRAIN,
             'host_drain_ack', 'host_payment_authority_commit', 'host_company_brain'},
        )
        self.assertLess(SHARED_LOGIN_CALLS | {ENROLLMENTS}, RPC_NAMES)

    async def test_verified_followups_use_one_login_and_three_commits(self):
        pair = dict(owner=OWNER, agent=AGENT)
        binding = dict(pair, generation=1)
        cases = [
            ('host/owner-notice', NOTICE_BODY, 'host_owner_notice'),
            ('host/owner-notice/ack', dict(pair, episode=KEY, published_event='$event'), 'host_owner_notice_ack'),
            ('host/alert', dict(pair, code='busy', since=ROW['updated_at'], resolved=False), 'host_alert_record'),
            ('runtime/account', binding, 'agent_runtime_host_account'),
            ('runtime/payment-authority', binding, 'host_payment_authority'),
            ('runtime/model-selection', binding, 'host_model_selection'),
            *((f'runtime/lease/{action}', dict(binding, lease_id=KEY), 'host_bridge_lease')
              for action in ('acquire', 'renew', 'release')),
        ]
        enrollment = [dict(computer=COMPUTER, incarnation=INC, digest=DIGEST, owners=[OWNER])]
        driver = self.install()
        bridge = Bridge(self.make(), [], dynamic=True)
        for route, body, name in cases:
            with self.subTest(route):
                driver.events.clear()
                driver.connects.clear()
                expected = valid_decision() if name == 'host_payment_authority' else {'result': name}
                driver.replies = [enrollment, [ROW], expected]
                with patch.object(bridge.rpc, '_execute', wraps=bridge.rpc._execute) as execute:
                    status, reply = await bridge.handle('/v1/' + route, HEADERS, body)
                self.assertEqual((status, reply), (200, {'contract_version': VERSION, 'data': expected}))
                self.assertEqual(len(driver.connects), 1)
                self.assertEqual(driver.events, ['execute', 'commit'] * 3 + ['close'])
                self.assertEqual([c.args[1] for c in execute.call_args_list], [ENROLLMENTS, SNAPSHOT, name])
                params = dict(p_computer=COMPUTER, p_incarnation=INC, p_digest=DIGEST)
                params.update({'p_' + k: v for k, v in body.items()})
                if '/lease/' in route:
                    params['p_action'] = route.split('/')[-1]
                self.assertEqual(execute.call_args.args[2], params)

                driver.replies = [enrollment, PAYMENT_AUTHORITY_PROFILE]
                headerless = {k: v for k, v in HEADERS.items() if k != 'x-atum-host-profile'}
                with patch.object(bridge.rpc, '_execute', wraps=bridge.rpc._execute) as execute:
                    status, reply = await bridge.handle('/v1/' + route, headerless, body)
                self.assertEqual((status, reply['error']), UNAVAILABLE)
                self.assertEqual([c.args[1] for c in execute.call_args_list], [ENROLLMENTS, 'host_payment_authority_floor'])

    async def test_drain_poll_is_sent_with_the_admitted_owner_only(self):
        driver = self.install([[{'computer': COMPUTER, 'incarnation': INC, 'digest': DIGEST, 'owners': [OWNER]}],
                               ['drains']])
        sent = []
        driver.execute = lambda query, params=None: (driver.events.append('execute'), sent.append(params))
        reply = await Bridge(self.make(), [], dynamic=True).handle('/v1/host/drain/poll', dict(HEADERS), {'owner': OWNER})
        self.assertEqual(reply, (200, {'contract_version': VERSION, 'data': ['drains']}))
        self.assertEqual(sent, [None, [COMPUTER, INC, DIGEST, OWNER]])
        self.assertEqual(driver.events, ['execute', 'commit', 'execute', 'commit', 'close'])

    async def test_one_login_with_native_liveness_and_a_commit_between_the_statements(self):
        driver = self.install([['rows'], {'snapshot': True}])
        seen = []
        result = await self.make().host_read(SNAPSHOT, lambda rows: (seen.append(rows) or 'host', {'p_computer': COMPUTER}))
        self.assertEqual((result, seen), (('host', {'snapshot': True}), [['rows']]))
        self.assertEqual(driver.connects, [((DSN,), CONNECT_KWARGS)])  # caller DSN and liveness untouched
        self.assertEqual(driver.events, ['execute', 'commit', 'execute', 'commit', 'close'])

    async def test_refused_admission_sends_one_statement_and_closes_the_login(self):
        driver = self.install([['rows'], 'never read'])

        def admit(rows):
            raise Failure('host_denied')

        with self.assertRaises(Failure) as caught:
            await self.make().host_read(SNAPSHOT, admit)
        self.assertEqual((caught.exception.code, caught.exception.status), ('host_denied', 403))
        await until(lambda: driver.events[-1:] == ['close'])
        self.assertEqual(driver.events, ['execute', 'commit', 'rollback', 'close'])

    async def test_connect_failure_is_unavailable_and_never_admits(self):
        driver = self.install()
        with self.assertRaises(Failure) as caught:
            await self.make().host_read(DISCOVERY, lambda rows: self.fail('admitted without rows'))
        self.assertEqual((caught.exception.code, caught.exception.status), ('authority_unavailable', 503))
        self.assertEqual(len(driver.connects), 1)

    async def test_other_calls_keep_plain_path_and_session_reuse_enables_host_read(self):
        sql_rpc = self.make()
        self.assertIs(sql_rpc.host_reads, True)
        for name in ('host_owner_notice', 'host_owner_notice_ack', 'host_drain_request',
                     'host_payment_authority', 'agent_runtime_credential_renew',
                     'host_bridge_lease', 'host_bridge_start', 'host_bridge_stop',
                     'host_bridge_upgrade', 'company_hire_host_ready', 'host_write_card_soul',
                     ENROLLMENTS):
            with self.assertRaises(ValueError):
                await sql_rpc.host_read(name, lambda rows: self.fail('admitted'))
        with patch.object(session_pool, 'Sessions', FakeSessions):
            pooled = self.make(session_pool=True)
        self.assertIs(pooled.host_reads, True)
        with self.assertRaises(ValueError):
            await pooled.host_read(ENROLLMENTS, lambda rows: self.fail('admitted'))
        static = [Enrollment(COMPUTER, INC, DIGEST, frozenset([OWNER]))]
        headerless = {key: value for key, value in HEADERS.items() if key != 'x-atum-host-profile'}
        self.assertIs(Bridge(sql_rpc, [], dynamic=True).shares_login(HEADERS), True)
        self.assertIs(Bridge(sql_rpc, [], dynamic=True).shares_login(headerless), False)
        self.assertIs(Bridge(sql_rpc, static).shares_login(HEADERS), False)
        self.assertIs(Bridge(pooled, [], dynamic=True).shares_login(HEADERS), True)
        self.assertIs(Bridge(pooled, [], dynamic=True).shares_login(headerless), False)
        self.assertIs(Bridge(MagicMock(), [], dynamic=True).shares_login(HEADERS), False)

    def test_worker_gives_up_a_dispatch_that_never_comes(self):
        sql_rpc = self.make(call_timeout_seconds=0.05)
        left, silent = concurrent.futures.Future(), concurrent.futures.Future()
        left.cancel()  # the caller timed out, was cancelled or failed admission
        for go in (left, silent):  # silent: the caller's event loop never answered
            with self.assertRaises(Failure) as caught:
                sql_rpc._dispatched(go)
            self.assertEqual((caught.exception.code, caught.exception.status), ('authority_unavailable', 503))
        self.assertFalse(silent.set_running_or_notify_cancel())  # a late caller cannot dispatch any more

    def test_worker_honours_a_dispatch_made_at_its_own_deadline(self):
        sql_rpc = self.make(call_timeout_seconds=0.05)
        go = concurrent.futures.Future()
        self.assertTrue(go.set_running_or_notify_cancel())  # dispatched: no longer refusable
        timer = threading.Timer(0.2, go.set_result, [{'p_computer': COMPUTER}])
        timer.start()
        self.addCleanup(timer.cancel)
        self.assertEqual(sql_rpc._dispatched(go), {'p_computer': COMPUTER})
        sql_rpc.close()
        with self.assertRaises(Failure):  # shutdown refuses even a dispatched host read
            sql_rpc._dispatched(go)


FIXTURE_SQL = """
create schema atum;
create table atum.hosts(computer uuid primary key, incarnation uuid not null, digest text not null);
create table atum.runtime(agent uuid primary key, row jsonb not null);
create table atum.moves(id int primary key, deadline timestamptz not null, expired boolean not null default false);
create table atum.calls(id bigserial primary key, fn text not null, pid int not null, xid text not null,
  isolation text not null, started timestamptz not null);
create table atum.knobs(fn text primary key, seconds double precision not null default 0,
  fail text, state text, shape text);
create sequence atum.started_enrollments;
create sequence atum.started_snapshot;
create sequence atum.started_discovery;
create sequence atum.started_drain;
create sequence atum.started_notice;
create table atum.drains(request uuid primary key, owner uuid not null, deadline timestamptz not null,
  state text not null default 'pending');
create table atum.drain_cursors(owner uuid, computer uuid, polls int not null, primary key (owner, computer));
create table atum.usage_keys(owner uuid, agent uuid, key text not null, primary key (owner, agent));
create table atum.wallets(owner uuid primary key, writes int not null default 0);
create table atum.notices(owner uuid primary key, agent uuid not null, episode uuid not null);
-- Runs at COMMIT: a test knob makes the commit itself fail after the statement succeeded.
create function atum.at_commit() returns trigger language plpgsql security definer
set search_path = pg_catalog, pg_temp as $$
declare k atum.knobs;
begin
  select * into k from atum.knobs where fn = 'commit';
  if k.fail is not null then raise exception '%', k.fail using errcode = coalesce(k.state, 'P0001'); end if;
  return null;
end $$;
create constraint trigger drain_cursor_commit after insert or update on atum.drain_cursors
  deferrable initially deferred for each row execute function atum.at_commit();
create constraint trigger wallet_commit after update on atum.wallets
  deferrable initially deferred for each row execute function atum.at_commit();
-- Counts every started call (a sequence survives rollback), then applies the test's knob.
create function atum.probe(p_fn text) returns void language plpgsql as $$
declare k atum.knobs;
begin
  perform nextval(('atum.started_' || p_fn)::regclass);
  select * into k from atum.knobs where fn = p_fn;
  if k.seconds > 0 then perform pg_sleep(k.seconds); end if;
  if k.fail is not null then raise exception '%', k.fail using errcode = coalesce(k.state, 'P0001'); end if;
  insert into atum.calls(fn, pid, xid, isolation, started)
    values (p_fn, pg_backend_pid(), pg_current_xact_id()::text, current_setting('transaction_isolation'), now());
end $$;
-- Shapes follow 0663 (enrollments), 0455 (snapshot: host check, then the expire-moves write) and 0480 (discovery).
create function atum.agent_runtime_host_enrollments() returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_shape text := (select shape from atum.knobs where fn = 'enrollments');
begin
  perform atum.probe('enrollments');
  if v_shape = 'object' then return '{{}}'::jsonb; end if;
  if v_shape = 'partial' then return '[{{"computer": "x"}}]'::jsonb; end if;
  return (select coalesce(jsonb_agg(jsonb_build_object('computer', h.computer, 'incarnation', h.incarnation,
    'digest', h.digest, 'owners', coalesce((select jsonb_agg(distinct r.row->'owner') from atum.runtime r
      where r.row->>'computer' = h.computer::text and r.row->>'incarnation' = h.incarnation::text), '[]'::jsonb))
    order by h.computer), '[]'::jsonb) from atum.hosts h);
end $$;
create function atum.agent_runtime_host_snapshot(p_computer uuid, p_incarnation uuid, p_digest text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  perform atum.probe('snapshot');
  if not exists (select 1 from atum.hosts where computer = p_computer and incarnation = p_incarnation
      and digest = p_digest) then
    raise exception 'runtime_host_denied';
  end if;
  update atum.moves set expired = true where not expired and deadline < clock_timestamp();
  return (select coalesce(jsonb_agg(r.row order by r.agent), '[]'::jsonb) from atum.runtime r
    where r.row->>'computer' = p_computer::text and r.row->>'incarnation' = p_incarnation::text);
end $$;
create function atum.agent_runtime_host_discovery(p_computer uuid, p_incarnation uuid, p_digest text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare rows jsonb;
begin
  perform atum.probe('discovery');
  rows := atum.agent_runtime_host_snapshot(p_computer, p_incarnation, p_digest);
  return jsonb_build_object('owners', coalesce((select jsonb_agg(distinct value->'owner')
    from jsonb_array_elements(rows)), '[]'::jsonb), 'bindings', rows);
end $$;
create function atum.host_payment_authority_floor(p_computer uuid) returns text
language sql security definer set search_path = pg_catalog, pg_temp as $$ select null::text $$;
-- Shape of 0634: its own snapshot (host check, expire-moves write), then the
-- transaction-scoped owner drain lock, drain timeouts and the cursor write. No
-- owner membership check: the bridge's owner gate is the only one.
create function atum.host_drain_poll(p_computer uuid, p_incarnation uuid, p_digest text, p_owner uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  perform atum.probe('drain');
  perform atum.agent_runtime_host_snapshot(p_computer, p_incarnation, p_digest);
  perform pg_advisory_xact_lock(hashtextextended('atum.owner-drain:' || p_owner::text, 0));
  update atum.drains set state = 'timed_out' where owner = p_owner and state = 'pending' and deadline < clock_timestamp();
  insert into atum.drain_cursors values (p_owner, p_computer, 1)
    on conflict (owner, computer) do update set polls = atum.drain_cursors.polls + 1;
  return (select coalesce(jsonb_agg(jsonb_build_object('owner', d.owner, 'requestId', d.request, 'state', d.state)
    order by d.request), '[]'::jsonb) from atum.drains d where d.owner = p_owner);
end $$;
-- Shape of 0462/0477: its own snapshot and owner/agent pair check, then the
-- usage key, the wallet row lock and write, and an episode for an exhausted allowance.
create function atum.host_owner_notice(p_computer uuid, p_incarnation uuid, p_digest text, p_owner uuid, p_agent uuid,
  p_failure_reason text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare k text; n atum.notices;
begin
  perform atum.probe('notice');
  if not exists (select 1 from jsonb_array_elements(atum.agent_runtime_host_snapshot(p_computer, p_incarnation, p_digest))
      where value->>'owner' = p_owner::text and value->>'agent' = p_agent::text) then
    raise exception 'runtime_binding_invalid';
  end if;
  if p_failure_reason is not null and p_failure_reason <> 'allowance_exhausted' then raise exception 'runtime_invalid'; end if;
  select key into k from atum.usage_keys where owner = p_owner and agent = p_agent;
  if k is null then return jsonb_build_object('state', 'none'); end if;
  perform 1 from atum.wallets where owner = p_owner for update;
  update atum.wallets set writes = writes + 1 where owner = p_owner;
  if p_failure_reason is not null then
    insert into atum.notices values (p_owner, p_agent, md5(p_owner::text || p_agent::text)::uuid) on conflict do nothing;
  end if;
  select * into n from atum.notices where owner = p_owner;
  if n.agent = p_agent then
    return jsonb_build_object('state', 'pending', 'notice',
      jsonb_build_object('owner', n.owner, 'agent', n.agent, 'episode', n.episode));
  end if;
  return jsonb_build_object('state', 'none');
end $$;
-- Native Mac list/publish, shape of 0514/0595/0662: each re-checks the host and
-- the live binding itself (host_model_key_check), then lists the devices, or
-- upserts the device key and writes nothing when it is unchanged. key_writes
-- counts committed key writes. An 'after' knob (shape) is a change this call
-- commits together with its own result.
create sequence atum.started_list;
create sequence atum.started_publish;
create table atum.mac_devices(device uuid primary key, payload jsonb not null);
create table atum.mac_keys(agent uuid, device uuid, epoch int not null, key text not null, computer uuid not null,
  incarnation uuid not null, updated_at bigint not null, primary key (agent, device));
create table atum.key_writes(id bigserial primary key, agent uuid not null, key text not null);
create function atum.count_key_write() returns trigger language plpgsql as $$
begin
  insert into atum.key_writes(agent, key) values (new.agent, new.key);
  return null;
end $$;
create trigger mac_key_write after insert or update on atum.mac_keys for each row execute function atum.count_key_write();
create function atum.native_mac_binding(p_fn text, p_computer uuid, p_incarnation uuid, p_digest text, p_owner uuid,
  p_agent uuid, p_generation bigint) returns void
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  perform atum.probe(p_fn);
  if not exists (select 1 from atum.hosts where computer = p_computer and incarnation = p_incarnation
      and digest = p_digest) then
    raise exception 'runtime_host_denied';
  end if;
  if not exists (select 1 from atum.runtime r where r.agent = p_agent and r.row->>'owner' = p_owner::text
      and (r.row->>'generation')::bigint = p_generation and r.row->>'state' = 'active'
      and r.row->>'desired' = 'running' and r.row->>'computer' = p_computer::text
      and r.row->>'incarnation' = p_incarnation::text) then
    raise exception 'runtime_binding_invalid';
  end if;
end $$;
create function atum.native_mac_after(p_fn text, p_agent uuid) returns void
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_shape text := (select shape from atum.knobs where fn = p_fn);
begin
  if v_shape = 'revoke' then delete from atum.hosts; end if;
  if v_shape = 'unbind' then delete from atum.runtime where agent = p_agent; end if;
  if v_shape = 'advance' then
    update atum.runtime set row = jsonb_set(row, '{{generation}}', '2') where agent = p_agent;
  end if;
  if v_shape = 'fail_enrollments' then insert into atum.knobs(fn, fail) values ('enrollments', 'boom'); end if;
  if v_shape = 'fail_snapshot' then insert into atum.knobs(fn, fail) values ('snapshot', 'runtime_fenced'); end if;
  if v_shape = 'slow_enrollments' then insert into atum.knobs(fn, seconds) values ('enrollments', 0.5); end if;
  if v_shape = 'slow_snapshot' then insert into atum.knobs(fn, seconds) values ('snapshot', 0.5); end if;
end $$;
create function atum.host_native_mac_list(p_computer uuid, p_incarnation uuid, p_digest text, p_owner uuid,
  p_agent uuid, p_generation bigint) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_result jsonb;
begin
  perform atum.native_mac_binding('list', p_computer, p_incarnation, p_digest, p_owner, p_agent, p_generation);
  v_result := jsonb_build_object('deviceServices',
    (select coalesce(jsonb_agg(d.payload order by d.device), '[]'::jsonb) from atum.mac_devices d));
  perform atum.native_mac_after('list', p_agent);
  return v_result;
end $$;
create function atum.host_native_mac_publish_key(p_computer uuid, p_incarnation uuid, p_digest text, p_owner uuid,
  p_agent uuid, p_generation bigint, p_device uuid, p_epoch int, p_purpose text, p_public_key text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_result jsonb;
begin
  perform atum.native_mac_binding('publish', p_computer, p_incarnation, p_digest, p_owner, p_agent, p_generation);
  if not exists (select 1 from atum.mac_devices d where d.device = p_device
      and (d.payload->>'enrollmentEpoch')::int = p_epoch and d.payload->'nativeSsh' is not null) then
    raise exception 'matrix_denied';
  end if;
  if exists (select 1 from atum.mac_keys k where k.key = p_public_key and (k.agent, k.device) <> (p_agent, p_device)) then
    raise exception 'matrix_conflict';
  end if;
  insert into atum.mac_keys values (p_agent, p_device, p_epoch, p_public_key, p_computer, p_incarnation,
    1794873600000 + (select count(*) from atum.key_writes))
  on conflict (agent, device) do update set epoch = excluded.epoch, key = excluded.key, computer = excluded.computer,
    incarnation = excluded.incarnation, updated_at = excluded.updated_at
  where (atum.mac_keys.epoch, atum.mac_keys.key, atum.mac_keys.computer, atum.mac_keys.incarnation)
    is distinct from (excluded.epoch, excluded.key, excluded.computer, excluded.incarnation);
  select jsonb_build_object('agentId', k.agent, 'publicKey', k.key, 'updatedAt', k.updated_at) into v_result
    from atum.mac_keys k where k.agent = p_agent and k.device = p_device;
  perform atum.native_mac_after('publish', p_agent);
  return v_result;
end $$;
revoke all on all functions in schema atum from public;
create role atum_host_bridge login password {password};
grant usage on schema atum to atum_host_bridge;
grant execute on function atum.agent_runtime_host_enrollments(), atum.agent_runtime_host_snapshot(uuid, uuid, text),
  atum.agent_runtime_host_discovery(uuid, uuid, text), atum.host_payment_authority_floor(uuid),
  atum.host_drain_poll(uuid, uuid, text, uuid), atum.host_owner_notice(uuid, uuid, text, uuid, uuid, text),
  atum.host_native_mac_list(uuid, uuid, text, uuid, uuid, bigint),
  atum.host_native_mac_publish_key(uuid, uuid, text, uuid, uuid, bigint, uuid, int, text, text)
  to atum_host_bridge;
"""


class Hooked(SQLRPC):
    """SQLRPC with test hooks around the enrollment report and the dispatch."""

    before = cancel_after_report = dispatched = None

    def cancel_on_report(self, task, moment):
        if moment == 'before':
            self.before = lambda: task.get_loop().call_soon_threadsafe(task.cancel)
        else:
            self.cancel_after_report = task.cancel

    def _host_read(self, gates, report):
        def hooked(index, rows):
            if self.before:
                self.before()
            if self.cancel_after_report:
                # Cancel when the report reaches the loop. A second post from
                # this worker can arrive after the caller has already dispatched.
                ready = gates[index][0]
                ready.get_loop().call_soon_threadsafe(ready.add_done_callback, lambda _: self.cancel_after_report())
            report(index, rows)
        return super()._host_read(gates, hooked)

    def _dispatched(self, go):
        if self.dispatched:
            go.result(5)
            self.dispatched()
        return super()._dispatched(go)


@unittest.skipUnless(DRIVER and PG_BIN, 'psycopg and PostgreSQL required')
class HostReadPostgresTests(unittest.IsolatedAsyncioTestCase):
    @classmethod
    def setUpClass(cls):
        tmp = tempfile.TemporaryDirectory(prefix='atum-bridge-host-read-')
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
            admin.execute(psycopg.sql.SQL(FIXTURE_SQL).format(password=psycopg.sql.Literal(ROLE_PASSWORD)))
        cls.relay = Relay(port)
        cls.addClassCleanup(cls.relay.close)
        cls.dsn = (f'host=127.0.0.1 port={cls.relay.port} sslmode=disable gssencmode=disable '
                   f'user=atum_host_bridge dbname=postgres password={ROLE_PASSWORD}')

    def setUp(self):
        self.admin = psycopg.connect(self.admin_dsn, autocommit=True)
        self.addCleanup(self.admin.close)
        self.seed()

    async def asyncSetUp(self):
        self.loop_errors = []
        asyncio.get_running_loop().set_exception_handler(lambda loop, context: self.loop_errors.append(context))

    async def asyncTearDown(self):
        # Nothing may outlive a request: no login, and no failure left unread.
        await until(lambda: self.role_sessions() == 0)
        await until(lambda: not self.relay.live)
        gc.collect()
        await asyncio.sleep(0)
        self.assertEqual(self.loop_errors, [])

    def seed(self):
        self.admin.execute('truncate atum.hosts, atum.runtime, atum.moves, atum.calls, atum.knobs, atum.drains, '
                           'atum.drain_cursors, atum.usage_keys, atum.wallets, atum.notices, '
                           'atum.mac_devices, atum.mac_keys, atum.key_writes')
        for name in ('enrollments', 'snapshot', 'discovery', 'drain', 'notice', 'list', 'publish'):
            self.admin.execute(f'alter sequence atum.started_{name} restart')
        self.admin.execute('insert into atum.hosts values (%s, %s, %s)', (COMPUTER, INC, DIGEST))
        for row in (ROW, dict(ROW, owner=FOREIGN, agent=FOREIGN)):
            self.admin.execute('insert into atum.runtime values (%s, %s)', (row['agent'], json.dumps(row)))
        self.admin.execute("insert into atum.moves values (1, clock_timestamp() - interval '1 hour')")
        # Synthetic drain and wallet state: one overdue drain per owner, one usage key and wallet for OWNER.
        self.admin.execute("insert into atum.drains values (%s, %s, clock_timestamp() - interval '1 hour'), "
                           "(%s, %s, clock_timestamp() - interval '1 hour')", (REQUEST, OWNER, KEY, FOREIGN))
        self.admin.execute("insert into atum.usage_keys values (%s, %s, 'synthetic-key-hash')", (OWNER, AGENT))
        self.admin.execute('insert into atum.wallets values (%s)', (OWNER,))
        # One enrolled Mac with native SSH, as the positive list fixture.
        device = MAC_LIST['result']['deviceServices'][0]
        self.admin.execute('insert into atum.mac_devices values (%s, %s)', (device['deviceServiceId'], json.dumps(device)))
        self.relay.reset()

    def one(self, query, *params):
        return self.admin.execute(query, params).fetchone()[0]

    def knob(self, fn, **values):
        self.admin.execute('insert into atum.knobs(fn, seconds, fail, state, shape) values (%s, %s, %s, %s, %s)',
                           (fn, values.get('seconds', 0), values.get('fail'), values.get('state'), values.get('shape')))

    def started(self, fn):
        return self.one(f'select case when is_called then last_value else 0 end from atum.started_{fn}')

    def expired(self):
        return self.one('select count(*) from atum.moves where expired')

    def role_sessions(self):
        return self.one("select count(*) from pg_stat_activity where usename = 'atum_host_bridge'")

    def logins(self):
        """Successful authentications of the bridge role, as the server recorded them."""
        return self.server_log.read_text(errors='replace').count('connection authorized: user=atum_host_bridge')

    def make(self, factory=SQLRPC, **kwargs):
        sql_rpc = factory(self.dsn, **kwargs)
        self.addCleanup(sql_rpc.close)
        return sql_rpc

    def bridge(self, sql_rpc=None, **kwargs):
        return Bridge(sql_rpc or self.make(**kwargs), [], dynamic=True, company_s2_enabled=False)

    @staticmethod
    def plain():
        """The path being replaced: every SQL RPC on its own login."""
        return patch.object(SQLRPC, 'host_reads', False)

    def effects(self):
        return {'enrollments': self.started('enrollments'), 'snapshot': self.started('snapshot'),
                'discovery': self.started('discovery'), 'expired': self.expired()}

    def writes(self):
        """Drain poll and owner notice: calls started (survives rollback) and what each committed."""
        return {'drain': self.started('drain'), 'notice': self.started('notice'),
                'cursor': self.one('select coalesce(sum(polls), 0)::int from atum.drain_cursors'),
                'timed_out': self.one("select count(*)::int from atum.drains where state = 'timed_out'"),
                'wallet': self.one('select coalesce(sum(writes), 0)::int from atum.wallets'),
                'episodes': self.one('select count(*)::int from atum.notices')}

    async def measure(self, path, body, *, shared, headers=HEADERS, bridge=None, during=None, arrange=None):
        """Compare results, writes and logins without forcing collection to release sessions."""
        self.seed()
        if arrange:
            arrange()
        bridge = bridge or self.bridge()
        before = self.logins()
        with (nullcontext() if shared else self.plain()), (during or nullcontext()):
            status, reply = await bridge.handle(path, dict(headers), dict(body))
        await until(lambda: self.role_sessions() == 0)
        self.assertEqual(self.relay.accepted, self.logins() - before)  # every dial authenticated once
        return (status, reply.get('error', reply.get('data'))), self.effects(), self.relay.accepted

    async def both(self, path, body, expect, logins, **kwargs):
        """The shared login must answer exactly as two logins do, with the same SQL effects."""
        plain_reply, plain_effects, plain_logins = await self.measure(path, body, shared=False, **kwargs)
        plain_writes = self.writes()
        shared_reply, shared_effects, shared_logins = await self.measure(path, body, shared=True, **kwargs)
        self.assertEqual(shared_reply, plain_reply)
        self.assertEqual(shared_effects, plain_effects)
        self.assertEqual(self.writes(), plain_writes)
        self.assertEqual(shared_reply, expect)
        self.assertEqual((plain_logins, shared_logins), logins)
        return shared_effects

    def between_steps(self, change, *params):
        """Commit a change on another session after the enrollment read was admitted."""
        original = app_module.authenticate

        def authenticate(headers, enrollments):
            host = original(headers, enrollments)
            with psycopg.connect(self.admin_dsn, autocommit=True) as other:
                other.execute(change, params)
            return host
        return patch.object(app_module, 'authenticate', authenticate)

    async def test_login_counts_before_and_after(self):
        binding = {'owner': OWNER, 'agent': AGENT, 'generation': 1}
        rows = [dict(ROW, owner=FOREIGN, agent=FOREIGN), ROW]  # ordered by agent, as the real snapshot
        discovery = {'owners': [OWNER, FOREIGN], 'bindings': rows}
        effects = await self.both('/v1/host/discovery', {}, (200, discovery), (2, 1))
        self.assertEqual(effects, {'enrollments': 1, 'snapshot': 1, 'discovery': 1, 'expired': 1})
        effects = await self.both('/v1/runtime/snapshot', {'owner': OWNER}, (200, [ROW]), (2, 1))
        self.assertEqual(effects, {'enrollments': 1, 'snapshot': 1, 'discovery': 0, 'expired': 1})
        await self.both('/v1/runtime/check', binding, (200, ROW), (2, 1))
        await self.both('/v1/runtime/check', {**binding, 'agent': KEY}, (200, None), (2, 1))
        # Unchanged: no profile header (the floor read sits between) and
        # statically configured enrollments. Drain poll and owner notice:
        # test_drain_poll_and_owner_notice_login_counts_and_writes.
        headerless = {key: value for key, value in HEADERS.items() if key != 'x-atum-host-profile'}
        await self.both('/v1/host/discovery', {}, (200, discovery), (3, 3), headers=headerless)
        await self.both('/v1/runtime/snapshot', {'owner': OWNER}, (200, [ROW]), (3, 3), headers=headerless)
        static = Bridge(self.make(), [Enrollment(COMPUTER, INC, DIGEST, frozenset([OWNER]))],
                        company_s2_enabled=False)
        await self.both('/v1/runtime/snapshot', {'owner': OWNER}, (200, [ROW]), (1, 1), bridge=static)

    async def test_two_fresh_read_committed_transactions_on_one_session(self):
        for shared in (False, True):
            await self.measure('/v1/runtime/check', {'owner': OWNER, 'agent': AGENT, 'generation': 1}, shared=shared)
            calls = self.admin.execute('select fn, pid, xid, isolation, started from atum.calls order by id').fetchall()
            self.assertEqual([call[0] for call in calls], ['enrollments', 'snapshot'])
            self.assertEqual({call[3] for call in calls}, {'read committed'})
            self.assertNotEqual(calls[0][2], calls[1][2])  # two transactions
            self.assertLess(calls[0][4], calls[1][4])  # the second began after the first committed
            self.assertEqual(calls[0][1] == calls[1][1], shared)  # one backend only when shared

    async def test_refusals_and_failures_match_and_never_reach_the_host_read(self):
        owner = {'owner': OWNER}
        untouched = {'snapshot': 0, 'discovery': 0, 'expired': 0}

        def headers(**changes):
            return {**HEADERS, **changes}

        cases = (
            ('wrong bearer', owner, {'headers': headers(authorization='Bearer wrong')}, (403, refusal('host_denied')), 1),
            ('digest as bearer', owner, {'headers': headers(authorization='Bearer ' + DIGEST)},
             (403, refusal('host_denied')), 1),
            ('no bearer', owner, {'headers': headers(authorization='')}, (401, refusal('credential_denied')), 1),
            ('another computer', owner, {'headers': headers(**{'x-atum-computer': KEY})},
             (403, refusal('host_denied')), 1),
            ('stale incarnation', owner, {'headers': headers(**{'x-atum-incarnation': KEY})},
             (403, refusal('host_denied')), 1),
            ('owner not enrolled', {'owner': KEY}, {}, (403, refusal('binding_denied')), 1),
            ('host revoked before the request', owner,
             {'arrange': lambda: self.admin.execute('delete from atum.hosts')}, (403, refusal('host_denied')), 1),
            ('owner unbound before the request', owner,
             {'arrange': lambda: self.admin.execute('delete from atum.runtime where agent = %s', (AGENT,))},
             (403, refusal('binding_denied')), 1),
            ('enrollment read fails', owner, {'arrange': lambda: self.knob('enrollments', fail='boom')}, UNAVAILABLE, 1),
            ('enrollment read refused', owner,
             {'arrange': lambda: self.knob('enrollments', fail='runtime_host_denied')}, (403, refusal('host_denied')), 1),
            ('enrollment serialization failure', owner,
             {'arrange': lambda: self.knob('enrollments', fail='conflict', state='40001')}, UNAVAILABLE, 1),
            ('enrollments not a list', owner, {'arrange': lambda: self.knob('enrollments', shape='object')},
             UNAVAILABLE, 1),
            ('enrollment rows incomplete', owner, {'arrange': lambda: self.knob('enrollments', shape='partial')},
             UNAVAILABLE, 1),
            ('contract mismatch', owner, {'headers': headers(**{'x-atum-contract-version': 'other'})},
             (409, refusal('contract_mismatch')), 0),
            ('unknown body key', {'owner': OWNER, 'extra': 1}, {}, (400, refusal('invalid_request')), 0),
            ('owner not canonical', {'owner': OWNER.upper().replace('0', 'A')}, {}, (400, refusal('invalid_request')), 0),
        )
        for label, body, options, expect, logins in cases:
            for path in ('/v1/runtime/snapshot', '/v1/runtime/check', '/v1/host/discovery'):
                if path.endswith('/check'):
                    body_for = {**body, 'agent': AGENT, 'generation': 1}
                elif path.endswith('/discovery'):
                    if body != owner or 'owner unbound' in label:
                        continue  # discovery takes no body and has no owner gate
                    body_for = {}
                else:
                    body_for = body
                with self.subTest(label, path=path):
                    quiet = self.assertLogs('atum_cloud_host_bridge', 'WARNING') if 'incomplete' in label else nullcontext()
                    with quiet:
                        effects = await self.both(path, body_for, expect, (logins, logins), **options)
                    self.assertEqual({key: effects[key] for key in untouched}, untouched)
        with self.subTest('discovery body'):
            await self.both('/v1/host/discovery', {'owner': OWNER}, (400, refusal('invalid_request')), (0, 0))

    async def test_host_read_failures_keep_their_mapping(self):
        binding = {'owner': OWNER, 'agent': AGENT, 'generation': 1}
        for fail, state, expect in (('runtime_host_denied', None, (403, refusal('host_denied'))),
                                    ('runtime_fenced', None, (403, refusal('runtime_stale'))),
                                    ('runtime_busy', None, (409, refusal('runtime_busy'))),
                                    ('conflict', '40001', UNAVAILABLE),
                                    ('private diagnostic text', None, UNAVAILABLE)):
            with self.subTest(fail):
                arrange = lambda: self.knob('snapshot', fail=fail, state=state)  # noqa: E731
                effects = await self.both('/v1/runtime/check', binding, expect, (2, 1), arrange=arrange)
                self.assertEqual((effects['snapshot'], effects['expired']), (1, 0))
                await self.both('/v1/host/discovery', {}, expect, (2, 1), arrange=arrange)
        other_owner = {'owner': OWNER, 'agent': FOREIGN, 'generation': 1}
        await self.both('/v1/runtime/check', other_owner, (403, refusal('binding_denied')), (2, 1))
        broken = lambda: self.admin.execute("update atum.runtime set row = row - 'image'")  # noqa: E731
        await self.both('/v1/runtime/snapshot', {'owner': OWNER}, UNAVAILABLE, (2, 1), arrange=broken)

    async def test_change_committed_between_the_steps_is_seen_by_the_host_read(self):
        binding = {'owner': OWNER, 'agent': AGENT, 'generation': 1}
        owner = {'owner': OWNER}
        newer = dict(ROW, generation=2)
        added = dict(ROW, agent=KEY)
        denied = (403, refusal('host_denied'))
        cases = (
            ('host revoked', ('delete from atum.hosts',), '/v1/runtime/snapshot', owner, denied, 0),
            ('host revoked', ('delete from atum.hosts',), '/v1/host/discovery', {}, denied, 0),
            ('credential rotated', ("update atum.hosts set digest = 'rotated'",), '/v1/runtime/check', binding, denied, 0),
            ('incarnation replaced', ('update atum.hosts set incarnation = %s', KEY), '/v1/runtime/snapshot', owner,
             denied, 0),
            ('owner unbound', ('delete from atum.runtime where agent = %s', AGENT), '/v1/runtime/snapshot', owner,
             (200, []), 1),
            ('owner unbound', ('delete from atum.runtime where agent = %s', AGENT), '/v1/runtime/check', binding,
             (200, None), 1),
            ('owner unbound', ('delete from atum.runtime where agent = %s', AGENT), '/v1/host/discovery', {},
             (200, {'owners': [FOREIGN], 'bindings': [dict(ROW, owner=FOREIGN, agent=FOREIGN)]}), 1),
            ('generation advanced', ('update atum.runtime set row = %s where agent = %s', json.dumps(newer), AGENT),
             '/v1/runtime/check', binding, (200, newer), 1),
            ('binding added', ('insert into atum.runtime values (%s, %s)', KEY, json.dumps(added)),
             '/v1/runtime/snapshot', owner, (200, [ROW, added]), 1),
        )
        for label, change, path, body, expect, expired in cases:
            with self.subTest(label, path=path):
                effects = await self.both(path, body, expect, (2, 1), during=self.between_steps(*change))
                self.assertEqual((effects['snapshot'], effects['expired']), (1, expired))

    async def test_account_denials_close_after_snapshot_without_a_third_statement(self):
        bridge = self.bridge(max_workers=1)
        for agent, generation, expected in ((FOREIGN, 1, (403, refusal('binding_denied'))),
                                             (KEY, 1, UNAVAILABLE),  # verify_binding rejects a missing row
                                             (AGENT, 2, (403, refusal('binding_denied')))):
            with self.subTest(agent=agent, generation=generation):
                with patch.object(bridge.rpc, '_execute', wraps=bridge.rpc._execute) as execute:
                    reply, _, used = await self.measure('/v1/runtime/account', dict(owner=OWNER, agent=agent,
                                                       generation=generation), shared=True, bridge=bridge)
                self.assertEqual((reply, used), (expected, 1))
                self.assertEqual([c.args[1] for c in execute.call_args_list], [ENROLLMENTS, SNAPSHOT])
                self.assertEqual(self.expired(), 1)
                await until(lambda: not self.relay.live)

    def batch_siblings(self):
        for agent in (KEY, REQUEST):
            self.admin.execute('insert into atum.runtime values (%s, %s)', (agent, json.dumps(dict(ROW, agent=agent))))
            self.admin.execute('insert into atum.usage_keys values (%s, %s, %s)', (OWNER, agent, agent))

    async def test_notice_batch_denials_and_missing_agents(self):
        denied = {'ok': False, 'error': refusal('binding_denied')}
        success = {'ok': True, 'data': {'state': 'none'}}
        for agents, expect, count in (
                ([AGENT, FOREIGN], (403, refusal('binding_denied')), 0),
                ([MISSING, COMPUTER], (200, {'results': {MISSING: denied, COMPUTER: denied}}), 0),
                ([KEY, MISSING, AGENT], (200, {'results': {KEY: success, MISSING: denied, AGENT: success}}), 2)):
            with self.subTest(agents):
                await self.both(BATCH, dict(owner=OWNER, agents=agents), expect, (2 + count, 1),
                                arrange=self.batch_siblings)
                self.assertEqual(self.started('notice'), count)
                # Each SQL notice also calls snapshot internally, in its own transaction.
                self.assertEqual(self.started('snapshot'), 1 + count)
                self.assertEqual(self.one('select count(distinct xid) from atum.calls'), 2 + count)
                self.assertEqual(self.one('select count(distinct pid) from atum.calls'), 1)
        for headers, owner, code in ((dict(HEADERS, authorization='Bearer bad'), OWNER, 'host_denied'),
                                     (HEADERS, MISSING, 'binding_denied')):
            await self.both(BATCH, dict(owner=owner, agents=[AGENT]), (403, refusal(code)), (1, 1), headers=headers)
            self.assertEqual((self.started('snapshot'), self.started('notice')), (0, 0))

    async def test_notice_batch_rollback_or_abort_on_second_poll(self):
        success = {'ok': True, 'data': {'state': 'none'}}
        denied = {'ok': False, 'error': refusal('binding_denied')}
        body = dict(owner=OWNER, agents=[AGENT, KEY, REQUEST])
        execute = SQLRPC._execute
        for fault, expected, count in (
                ('removed', (200, {'results': {AGENT: success, KEY: denied, REQUEST: success}}), 3),
                ('revoked', (403, refusal('host_denied')), 2),
                ('unavailable', UNAVAILABLE, 2)):
            def change(rpc, conn, name, params):
                if name == 'host_owner_notice' and params['p_agent'] == KEY:
                    if fault == 'removed':
                        self.admin.execute('delete from atum.runtime where agent=%s', (KEY,))
                    elif fault == 'revoked':
                        self.admin.execute('delete from atum.hosts')
                    else:
                        self.knob('notice', fail='busy', state='40001')
                return execute(rpc, conn, name, params)

            with self.subTest(fault), patch.object(SQLRPC, '_execute', change):
                await self.both(BATCH, body, expected, (2 + count, 1), arrange=self.batch_siblings)
                self.assertEqual(self.started('notice'), count)
                self.assertEqual(self.writes()['wallet'], count - 1)
                self.assertEqual(self.one('select count(distinct xid) from atum.calls'), 2 + count - 1)
                self.assertEqual(self.one('select count(distinct pid) from atum.calls'), 1)

    async def test_notice_batch_silent_second_poll_uses_remaining_budget(self):
        bridge = self.bridge(max_workers=1, call_timeout_seconds=0.6)
        self.batch_siblings()
        self.knob('enrollments', seconds=0.3)
        self.relay.silence_on = KEY.encode()
        started = time.monotonic()
        status, reply = await bridge.handle(BATCH, HEADERS, dict(owner=OWNER, agents=[AGENT, KEY, REQUEST]))
        self.assertEqual((status, reply['error']), UNAVAILABLE)
        await until(lambda: self.relay.client_closed == 1, timeout=0.2)
        self.assertLess(time.monotonic() - started, 0.85)
        self.assertEqual((self.relay.accepted, self.relay.silent_peers), (1, 1))
        self.assertEqual((self.started('notice'), self.writes()['wallet']), (2, 1))
        self.relay.silence_on = None
        self.assertEqual((await bridge.handle(BATCH, HEADERS, dict(owner=OWNER, agents=[AGENT])))[0], 200)

    async def test_silent_peer_at_each_transaction_releases_the_only_worker(self):
        bridge = self.bridge(max_workers=1, call_timeout_seconds=0.6)
        for marker in (ENROLLMENTS, SNAPSHOT, 'host_owner_notice'):
            with self.subTest(marker):
                self.seed()
                if marker != ENROLLMENTS:
                    self.knob('enrollments', seconds=0.3)  # a reset budget would take at least 0.9s
                self.relay.silence_on = marker.encode()
                started = time.monotonic()
                status, reply = await bridge.handle('/v1/host/owner-notice', HEADERS, NOTICE_BODY)
                self.assertEqual((status, reply['error']), UNAVAILABLE)
                await until(lambda: self.relay.client_closed == 1, timeout=0.2)
                self.assertLess(time.monotonic() - started, 0.85)
                self.assertEqual((self.relay.accepted, self.relay.silent_peers), (1, 1))
                self.assertEqual(self.started('notice'), int(marker == 'host_owner_notice'))
                self.relay.silence_on = None
                self.assertEqual((await bridge.handle('/v1/host/owner-notice', HEADERS, NOTICE_BODY))[0], 200)
                await until(lambda: not self.relay.live)

    async def test_silent_second_transaction_releases_shared_login(self):
        bridge = self.bridge(max_workers=1, call_timeout_seconds=0.3)
        self.relay.silence_on = SNAPSHOT.encode()
        status, reply = await bridge.handle('/v1/runtime/snapshot', dict(HEADERS), {'owner': OWNER})
        self.assertEqual((status, reply['error']), UNAVAILABLE)
        await until(lambda: self.relay.client_closed == 1, timeout=0.4)
        self.assertEqual((self.relay.accepted, self.relay.silent_peers), (1, 1))
        self.relay.silence_on = None
        self.assertEqual((await bridge.handle('/v1/runtime/snapshot', dict(HEADERS), {'owner': OWNER}))[0], 200)

    async def test_each_step_keeps_its_own_budget(self):
        binding = {'owner': OWNER, 'agent': AGENT, 'generation': 1}

        def slow(**seconds):
            return lambda: [self.knob(fn, seconds=value) for fn, value in seconds.items()]

        for shared, logins in ((False, 2), (True, 1)):
            with self.subTest('both steps inside their budgets, together over one', shared=shared):
                bridge = self.bridge(call_timeout_seconds=0.6)
                started = time.monotonic()
                reply, effects, used = await self.measure('/v1/runtime/check', binding, shared=shared, bridge=bridge,
                                                          arrange=slow(enrollments=0.4, snapshot=0.4))
                self.assertGreater(time.monotonic() - started, 0.8)
                self.assertEqual((reply, effects['expired'], used), ((200, ROW), 1, logins))
            with self.subTest('enrollment read over budget', shared=shared):
                bridge = self.bridge(call_timeout_seconds=0.3)
                started = time.monotonic()
                with self.assertLogs('atum_cloud_host_bridge', 'WARNING') as logs:
                    reply, effects, used = await self.measure('/v1/runtime/check', binding, shared=shared,
                                                              bridge=bridge, arrange=slow(enrollments=1.0))
                self.assertEqual(logs.output, ['WARNING:atum_cloud_host_bridge:sql_rpc_timeout name=' + ENROLLMENTS])
                self.assertEqual(reply, UNAVAILABLE)
                # The enrollment read finished after its caller left: the host read never started.
                self.assertEqual(effects, {'enrollments': 1, 'snapshot': 0, 'discovery': 0, 'expired': 0})
                self.assertEqual(used, 1)
            with self.subTest('host read over budget', shared=shared):
                bridge = self.bridge(call_timeout_seconds=0.3)
                with self.assertLogs('atum_cloud_host_bridge', 'WARNING') as logs:
                    reply, effects, used = await self.measure('/v1/runtime/check', binding, shared=shared,
                                                              bridge=bridge, arrange=slow(snapshot=1.0))
                self.assertEqual(logs.output, ['WARNING:atum_cloud_host_bridge:sql_rpc_timeout name=' + SNAPSHOT])
                self.assertEqual(reply, UNAVAILABLE)
                # Sent once, then disconnected before COMMIT. The write rolls back.
                self.assertEqual(effects, {'enrollments': 1, 'snapshot': 1, 'discovery': 0, 'expired': 0})
                self.assertEqual(used, logins)

    async def cancelled(self, bridge, path='/v1/runtime/snapshot', body=None, *, when):
        task = asyncio.ensure_future(bridge.handle(path, dict(HEADERS), {'owner': OWNER} if body is None else body))
        await until(when)
        task.cancel()
        with self.assertRaises(asyncio.CancelledError):
            await task
        await until(lambda: self.role_sessions() == 0)
        return task

    async def test_cancelled_during_the_enrollment_read_never_starts_the_host_read(self):
        for path, body in (('/v1/runtime/snapshot', {'owner': OWNER}), ('/v1/host/discovery', {})):
            with self.subTest(path=path):
                self.seed()
                self.knob('enrollments', seconds=0.5)
                await self.cancelled(self.bridge(), path, body, when=lambda: self.started('enrollments') == 1)
                self.assertEqual(self.effects(), {'enrollments': 1, 'snapshot': 0, 'discovery': 0, 'expired': 0})
                self.assertEqual(self.relay.accepted, 1)

    async def test_cancelled_between_the_steps_never_starts_the_host_read(self):
        # The enrollment transaction has committed and the worker is about to
        # report it. Cancellation requested just before or just after that
        # report reaches the caller first, so the host read is never dispatched.
        for moment in ('before', 'after'):
            with self.subTest(moment):
                self.seed()
                sql_rpc = self.make(Hooked)
                task = asyncio.ensure_future(self.bridge(sql_rpc).handle(
                    '/v1/runtime/snapshot', dict(HEADERS), {'owner': OWNER}))
                sql_rpc.cancel_on_report(task, moment)
                with self.assertRaises(asyncio.CancelledError):
                    await task
                await until(lambda: self.role_sessions() == 0)
                self.assertEqual(self.effects(), {'enrollments': 1, 'snapshot': 0, 'discovery': 0, 'expired': 0})
                self.assertEqual(self.relay.accepted, 1)

    async def test_cancelled_after_dispatch_runs_the_host_read_once_and_releases_the_login(self):
        for shared, logins in ((False, 2), (True, 1)):
            with self.subTest(shared=shared):
                self.seed()
                self.knob('snapshot', seconds=0.5)
                with nullcontext() if shared else self.plain():
                    await self.cancelled(self.bridge(), when=lambda: self.started('snapshot') == 1)
                self.assertEqual(self.effects(), {'enrollments': 1, 'snapshot': 1, 'discovery': 0, 'expired': 1})
                self.assertEqual(self.relay.accepted, logins)

    async def test_failure_arriving_with_the_cancellation_is_consumed(self):
        # The host read fails while the event loop is busy, and the caller is
        # cancelled before it can read that failure. asyncTearDown fails the
        # test if the failure is left unretrieved.
        loop = asyncio.get_running_loop()
        sql_rpc = self.make(Hooked)
        task = asyncio.ensure_future(self.bridge(sql_rpc).handle(
            '/v1/runtime/snapshot', dict(HEADERS), {'owner': OWNER}))
        failed = threading.Event()

        def busy_then_cancel():
            self.assertTrue(failed.wait(5))
            time.sleep(0.2)  # the worker's failure is queued behind this callback
            task.cancel()

        def fail():
            loop.call_soon_threadsafe(busy_then_cancel)
            failed.set()
            raise Failure('runtime_stale')

        sql_rpc.dispatched = fail
        with self.assertRaises(asyncio.CancelledError):
            await task
        await until(lambda: self.role_sessions() == 0)
        self.assertEqual(self.effects(), {'enrollments': 1, 'snapshot': 0, 'discovery': 0, 'expired': 0})

    async def test_cancelled_while_queued_never_opens_a_login(self):
        self.knob('enrollments', seconds=0.4)
        bridge = self.bridge(max_workers=1)
        first = asyncio.ensure_future(bridge.handle('/v1/runtime/snapshot', dict(HEADERS), {'owner': OWNER}))
        await until(lambda: self.started('enrollments') == 1)
        queued = asyncio.ensure_future(bridge.handle('/v1/runtime/snapshot', dict(HEADERS), {'owner': OWNER}))
        await asyncio.sleep(0.05)
        queued.cancel()
        with self.assertRaises(asyncio.CancelledError):
            await queued
        self.assertEqual((await first)[0], 200)
        await until(lambda: self.role_sessions() == 0)
        self.assertEqual((self.relay.accepted, self.started('enrollments'), self.started('snapshot')), (1, 1, 1))

    async def test_saturated_workers_fail_fast_without_a_login(self):
        self.knob('enrollments', seconds=0.8)
        bridge = self.bridge(max_workers=1, call_timeout_seconds=0.3)
        with self.assertLogs('atum_cloud_host_bridge', 'WARNING') as logs:
            first = asyncio.create_task(bridge.handle('/v1/runtime/snapshot', dict(HEADERS), {'owner': OWNER}))
            await until(lambda: self.started('enrollments') == 1)
            # Queued calls must expire while the worker is still occupied.
            # Staggered equal budgets allow a fresh login after the first abort.
            bridge.rpc.call_timeout_seconds = 0.1
            replies = await asyncio.gather(first, *(bridge.handle('/v1/runtime/snapshot', dict(HEADERS),
                                                                  {'owner': OWNER}) for _ in range(2)))
        self.assertEqual([(status, reply['error']) for status, reply in replies], [UNAVAILABLE] * 3)
        self.assertEqual(logs.output, ['WARNING:atum_cloud_host_bridge:sql_rpc_timeout name=' + ENROLLMENTS] * 3)
        await until(lambda: self.role_sessions() == 0)
        self.assertEqual((self.relay.accepted, self.started('enrollments'), self.started('snapshot'), self.expired()),
                         (1, 1, 0, 0))

    async def test_shutdown_between_the_steps_never_starts_the_host_read(self):
        with self.subTest('before the caller dispatches: same reply as two logins'):
            for shared in (False, True):
                self.seed()
                sql_rpc = self.make()
                original = app_module.authenticate

                def authenticate(headers, enrollments, sql_rpc=sql_rpc, original=original):
                    sql_rpc.close()
                    return original(headers, enrollments)

                with (nullcontext() if shared else self.plain()), \
                     patch.object(app_module, 'authenticate', authenticate), \
                     (nullcontext() if shared else self.assertLogs('atum_cloud_host_bridge', 'WARNING')):
                    status, reply = await self.bridge(sql_rpc).handle(
                        '/v1/runtime/snapshot', dict(HEADERS), {'owner': OWNER})
                self.assertEqual((status, reply['error']), UNAVAILABLE)
                await until(lambda: self.role_sessions() == 0)
                self.assertEqual(self.effects(), {'enrollments': 1, 'snapshot': 0, 'discovery': 0, 'expired': 0})
        for hook in ('before', 'dispatched'):
            with self.subTest('seen by the worker', hook=hook):
                self.seed()
                sql_rpc = self.make(Hooked)
                setattr(sql_rpc, hook, sql_rpc.close)
                status, reply = await self.bridge(sql_rpc).handle(
                    '/v1/runtime/snapshot', dict(HEADERS), {'owner': OWNER})
                self.assertEqual((status, reply['error']), UNAVAILABLE)
                await until(lambda: self.role_sessions() == 0)
                self.assertEqual(self.effects(), {'enrollments': 1, 'snapshot': 0, 'discovery': 0, 'expired': 0})

    async def test_worker_releases_the_login_when_the_event_loop_never_answers(self):
        sql_rpc = self.make(call_timeout_seconds=0.3)
        host = Enrollment(COMPUTER, INC, DIGEST, frozenset([OWNER]))

        def admit(rows):
            time.sleep(0.2)  # hold the event loop: the worker waits for its answer
            self.assertEqual(self.role_sessions(), 1)
            time.sleep(0.5)  # past the worker's whole budget
            self.assertEqual(self.role_sessions(), 0)
            return host, dict(p_computer=COMPUTER, p_incarnation=INC, p_digest=DIGEST)

        with self.assertRaises(Failure) as caught:
            await sql_rpc.host_read(SNAPSHOT, admit)
        self.assertEqual((caught.exception.code, caught.exception.status), ('authority_unavailable', 503))
        self.assertEqual(self.effects(), {'enrollments': 1, 'snapshot': 0, 'discovery': 0, 'expired': 0})

    async def test_concurrent_requests_stay_inside_the_worker_bound(self):
        binding = {'owner': OWNER, 'agent': AGENT, 'generation': 1}
        lock = threading.Lock()

        def counted(conninfo, **kwargs):
            # Logins open at once, counted in the bridge itself: the relay and
            # the server both see a close a moment after the worker moved on.
            conn = connect(conninfo, **kwargs)
            if 'atum_host_bridge' in conninfo:
                close = conn.close
                with lock:
                    open_now.append(conn)
                    peaks.append(len(open_now))

                def closing():
                    close()
                    with lock:
                        if conn in open_now:
                            open_now.remove(conn)
                conn.close = closing
            return conn

        drained = [{'owner': OWNER, 'requestId': REQUEST, 'state': 'timed_out'}]
        cases = (
            ('/v1/runtime/check', binding, ROW, (128, 64), {'snapshot': 64, 'drain': 0, 'notice': 0, 'cursor': 0,
                                                             'wallet': 0}),
            ('/v1/host/drain/poll', {'owner': OWNER}, drained, (128, 64),
             {'snapshot': 64, 'drain': 64, 'notice': 0, 'cursor': 64, 'wallet': 0}),
            ('/v1/host/owner-notice', NOTICE_BODY, {'state': 'none'}, (192, 64),
             {'snapshot': 128, 'drain': 0, 'notice': 64, 'cursor': 0, 'wallet': 64}),
        )
        for path, body, data, counts, writes in cases:
            for shared, logins in zip((False, True), counts):
                with self.subTest(path, shared=shared):
                    self.seed()
                    self.knob('snapshot', seconds=0.03)
                    bridge = self.bridge()
                    open_now, peaks = [], []
                    driver = bridge.rpc._connection_class
                    connect = driver.connect
                    with (nullcontext() if shared else self.plain()), patch.object(driver, 'connect', staticmethod(counted)):
                        replies = await asyncio.gather(*(bridge.handle(path, dict(HEADERS), dict(body))
                                                         for _ in range(64)))
                    self.assertEqual({(status, json.dumps(reply.get('data'), sort_keys=True))
                                      for status, reply in replies}, {(200, json.dumps(data, sort_keys=True))})
                    await until(lambda: self.role_sessions() == 0)
                    self.assertEqual(self.relay.accepted, logins)
                    self.assertEqual((len(peaks), open_now), (logins, []))
                    self.assertLessEqual(max(peaks), 10)  # SQL_MAX_WORKERS: one login per worker
                    self.assertGreater(max(peaks), 1)
                    self.assertEqual(self.started('enrollments'), 64)
                    # Every write committed exactly once per request.
                    self.assertEqual({'snapshot': self.started('snapshot'),
                                      **{key: self.writes()[key] for key in ('drain', 'notice', 'cursor', 'wallet')}},
                                     writes)

    # Drain poll (enrollments + drain poll: 2 logins -> 1) and owner notice
    # (enrollments + snapshot, notice: 3 -> 1).

    def notice_ran(self, **changes):
        """Writes after one owner notice whose snapshot, gates and notice all ran."""
        return {'drain': 0, 'notice': 1, 'cursor': 0, 'timed_out': 0, 'wallet': 1, 'episodes': 0, **changes}

    def drain_ran(self, **changes):
        return {'drain': 1, 'notice': 0, 'cursor': 1, 'timed_out': 1, 'wallet': 0, 'episodes': 0, **changes}

    NOTHING = {'drain': 0, 'notice': 0, 'cursor': 0, 'timed_out': 0, 'wallet': 0, 'episodes': 0}

    def before_notice(self, change, *params):
        """Commit a change on another session after the bridge's snapshot gates, before the notice."""
        original = app_module.rows_for_owner

        def rows_for_owner(*args, **kwargs):
            rows = original(*args, **kwargs)
            with psycopg.connect(self.admin_dsn, autocommit=True) as other:
                other.execute(change, params)
            return rows
        return patch.object(app_module, 'rows_for_owner', rows_for_owner)

    def lose_reply(self, patched):
        """From inside the request, drop the reply to the next COMMIT: the server commits, the bridge never hears."""
        original = getattr(app_module, patched)

        def hooked(*args, **kwargs):
            result = original(*args, **kwargs)
            self.relay.drop_reply_to = b'COMMIT'
            return result
        return patch.object(app_module, patched, hooked)

    async def test_drain_poll_and_owner_notice_login_counts_and_writes(self):
        drained = [{'owner': OWNER, 'requestId': REQUEST, 'state': 'timed_out'}]
        await self.both('/v1/host/drain/poll', {'owner': OWNER}, (200, drained), (2, 1))
        self.assertEqual(self.writes(), self.drain_ran())
        self.assertEqual(self.expired(), 1)  # the drain poll's own snapshot write
        await self.both('/v1/host/owner-notice', NOTICE_BODY, (200, {'state': 'none'}), (3, 1))
        self.assertEqual(self.writes(), self.notice_ran())
        await self.both('/v1/host/owner-notice', {**NOTICE_BODY, 'failure_reason': 'allowance_exhausted'},
                        (200, PENDING), (3, 1))
        self.assertEqual(self.writes(), self.notice_ran(episodes=1))
        existing = lambda: self.admin.execute('insert into atum.notices values (%s, %s, %s)',  # noqa: E731
                                              (OWNER, AGENT, EPISODE))
        await self.both('/v1/host/owner-notice', NOTICE_BODY, (200, PENDING), (3, 1), arrange=existing)
        no_key = lambda: self.admin.execute('delete from atum.usage_keys')  # noqa: E731
        await self.both('/v1/host/owner-notice', NOTICE_BODY, (200, {'state': 'none'}), (3, 1), arrange=no_key)
        self.assertEqual(self.writes(), self.notice_ran(wallet=0))
        # Unchanged: no profile header, and statically configured enrollments.
        headerless = {key: value for key, value in HEADERS.items() if key != 'x-atum-host-profile'}
        await self.both('/v1/host/drain/poll', {'owner': OWNER}, (200, drained), (3, 3), headers=headerless)
        await self.both('/v1/host/owner-notice', NOTICE_BODY, (200, {'state': 'none'}), (4, 4), headers=headerless)
        static = Bridge(self.make(), [Enrollment(COMPUTER, INC, DIGEST, frozenset([OWNER]))], company_s2_enabled=False)
        await self.both('/v1/host/drain/poll', {'owner': OWNER}, (200, drained), (1, 1), bridge=static)
        await self.both('/v1/host/owner-notice', NOTICE_BODY, (200, {'state': 'none'}), (2, 2), bridge=static)

    async def test_drain_poll_and_owner_notice_transactions(self):
        for shared in (False, True):
            with self.subTest('drain poll', shared=shared):
                await self.measure('/v1/host/drain/poll', {'owner': OWNER}, shared=shared)
                calls = self.admin.execute('select fn, pid, xid, isolation from atum.calls order by id').fetchall()
                self.assertEqual([call[0] for call in calls], ['enrollments', 'drain', 'snapshot'])
                self.assertEqual({call[3] for call in calls}, {'read committed'})
                self.assertNotEqual(calls[0][2], calls[1][2])  # two transactions
                self.assertEqual(calls[1][2], calls[2][2])  # the poll's own snapshot is inside it
                self.assertEqual(calls[0][1] == calls[1][1], shared)
            with self.subTest('owner notice', shared=shared):
                await self.measure('/v1/host/owner-notice', NOTICE_BODY, shared=shared)
                calls = self.admin.execute('select fn, pid, xid, isolation from atum.calls order by id').fetchall()
                self.assertEqual([call[0] for call in calls], ['enrollments', 'snapshot', 'notice', 'snapshot'])
                self.assertEqual({call[3] for call in calls}, {'read committed'})
                self.assertEqual(len({calls[0][2], calls[1][2], calls[2][2]}), 3)  # three transactions
                self.assertEqual(calls[2][2], calls[3][2])
                self.assertEqual(calls[0][1] == calls[1][1], shared)
                self.assertEqual(calls[1][1] == calls[2][1], shared)
                self.assertEqual(calls[2][1], calls[3][1])

    async def test_drain_poll_and_owner_notice_refusals_never_send_the_write(self):
        def headers(**changes):
            return {**HEADERS, **changes}

        drain = '/v1/host/drain/poll'
        notice = '/v1/host/owner-notice'
        broken_own = lambda: self.admin.execute("update atum.runtime set row = row - 'image' where agent = %s",  # noqa: E731
                                                (AGENT,))
        broken_foreign = lambda: self.admin.execute(  # noqa: E731
            "update atum.runtime set row = row - 'image' where agent = %s", (FOREIGN,))
        cases = (
            (drain, {'owner': OWNER}, {'headers': headers(authorization='Bearer wrong')},
             (403, refusal('host_denied')), (1, 1)),
            (drain, {'owner': KEY}, {}, (403, refusal('binding_denied')), (1, 1)),
            (drain, {'owner': OWNER}, {'arrange': lambda: self.admin.execute('delete from atum.hosts')},
             (403, refusal('host_denied')), (1, 1)),
            (drain, {'owner': OWNER}, {'arrange': lambda: self.knob('enrollments', fail='boom')}, UNAVAILABLE, (1, 1)),
            (drain, {'owner': OWNER, 'extra': 1}, {}, (400, refusal('invalid_request')), (0, 0)),
            (drain, {'owner': OWNER}, {'headers': headers(**{'x-atum-contract-version': 'other'})},
             (409, refusal('contract_mismatch')), (0, 0)),
            (notice, NOTICE_BODY, {'headers': headers(authorization='Bearer wrong')},
             (403, refusal('host_denied')), (1, 1)),
            (notice, {**NOTICE_BODY, 'owner': KEY}, {}, (403, refusal('binding_denied')), (1, 1)),
            (notice, {**NOTICE_BODY, 'failure_reason': 'other'}, {}, (400, refusal('invalid_request')), (0, 0)),
            (notice, {**NOTICE_BODY, 'agent': FOREIGN}, {}, (403, refusal('binding_denied')), (2, 1)),
            (notice, {**NOTICE_BODY, 'agent': KEY}, {}, (403, refusal('binding_denied')), (2, 1)),
            (notice, NOTICE_BODY, {'arrange': broken_own}, UNAVAILABLE, (2, 1)),
            (notice, NOTICE_BODY, {'arrange': broken_foreign}, UNAVAILABLE, (2, 1)),
            (notice, NOTICE_BODY, {'arrange': lambda: self.knob('snapshot', fail='runtime_host_denied')},
             (403, refusal('host_denied')), (2, 1)),
            (notice, NOTICE_BODY, {'arrange': lambda: self.knob('snapshot', fail='conflict', state='40001')},
             UNAVAILABLE, (2, 1)),
        )
        for path, body, options, expect, logins in cases:
            with self.subTest(path, body=body, options=sorted(options), expect=expect):
                await self.both(path, body, expect, logins, **options)
                self.assertEqual(self.writes(), self.NOTHING)

    async def test_drain_poll_and_owner_notice_failures_keep_their_mapping(self):
        for fail, state, expect in (('runtime_host_denied', None, (403, refusal('host_denied'))),
                                    ('conflict', '40001', UNAVAILABLE),
                                    ('private diagnostic text', None, UNAVAILABLE)):
            with self.subTest(fail):
                arrange = lambda: self.knob('drain', fail=fail, state=state)  # noqa: E731
                await self.both('/v1/host/drain/poll', {'owner': OWNER}, expect, (2, 1), arrange=arrange)
                self.assertEqual(self.writes(), self.drain_ran(cursor=0, timed_out=0))
                arrange = lambda: self.knob('notice', fail=fail, state=state)  # noqa: E731
                await self.both('/v1/host/owner-notice', NOTICE_BODY, expect, (3, 1), arrange=arrange)
                self.assertEqual(self.writes(), self.notice_ran(wallet=0))

    async def test_drain_poll_and_owner_notice_see_changes_committed_between_steps(self):
        drain, notice = '/v1/host/drain/poll', '/v1/host/owner-notice'
        denied = (403, refusal('host_denied'))
        unbind = ('delete from atum.runtime where agent = %s', AGENT)
        revoke = ('delete from atum.hosts',)
        late_drain = ("insert into atum.drains values (%s, %s, clock_timestamp() + interval '1 hour')", AGENT, OWNER)
        cases = (
            # Between the enrollment read and the drain poll.
            ('host revoked', drain, {'owner': OWNER}, self.between_steps(*revoke), denied, (2, 1),
             self.drain_ran(cursor=0, timed_out=0)),
            # The SQL has no owner check, so an owner unbound after the gate is polled, as on two logins.
            ('owner unbound', drain, {'owner': OWNER}, self.between_steps(*unbind),
             (200, [{'owner': OWNER, 'requestId': REQUEST, 'state': 'timed_out'}]), (2, 1), self.drain_ran()),
            ('new drain', drain, {'owner': OWNER}, self.between_steps(*late_drain),
             (200, [{'owner': OWNER, 'requestId': AGENT, 'state': 'pending'},  # ordered by request id
                    {'owner': OWNER, 'requestId': REQUEST, 'state': 'timed_out'}]), (2, 1), self.drain_ran()),
            # Between the enrollment read and the owner notice's snapshot.
            ('binding removed', notice, NOTICE_BODY, self.between_steps(*unbind), (403, refusal('binding_denied')),
             (2, 1), self.NOTHING),
            ('host revoked', notice, NOTICE_BODY, self.between_steps(*revoke), denied, (2, 1), self.NOTHING),
            # Between the bridge's snapshot gates and the notice: SQL refuses on its own snapshot.
            ('binding removed', notice, NOTICE_BODY, self.before_notice(*unbind), (403, refusal('binding_denied')),
             (3, 1), self.notice_ran(wallet=0)),
            ('host revoked', notice, NOTICE_BODY, self.before_notice(*revoke), denied, (3, 1),
             self.notice_ran(wallet=0)),
            ('episode created', notice, NOTICE_BODY,
             self.before_notice('insert into atum.notices values (%s, %s, %s)', OWNER, AGENT, EPISODE),
             (200, PENDING), (3, 1), self.notice_ran(episodes=1)),
        )
        for label, path, body, during, expect, logins, writes in cases:
            with self.subTest(label, path=path):
                await self.both(path, body, expect, logins, during=during)
                self.assertEqual(self.writes(), writes)

    async def test_drain_poll_and_owner_notice_budgets(self):
        drain, notice = '/v1/host/drain/poll', '/v1/host/owner-notice'
        for shared in (False, True):
            with self.subTest('enrollment read over budget', shared=shared):
                for path, body in ((drain, {'owner': OWNER}), (notice, NOTICE_BODY)):
                    bridge = self.bridge(call_timeout_seconds=0.3)
                    with self.assertLogs('atum_cloud_host_bridge', 'WARNING') as logs:
                        reply, _, used = await self.measure(path, body, shared=shared, bridge=bridge,
                                                            arrange=lambda: self.knob('enrollments', seconds=1.0))
                    self.assertEqual(logs.output, ['WARNING:atum_cloud_host_bridge:sql_rpc_timeout name=' + ENROLLMENTS])
                    self.assertEqual((reply, used), (UNAVAILABLE, 1))
                    self.assertEqual(self.writes(), self.NOTHING)
            with self.subTest('drain poll over budget: sent once, aborted before commit', shared=shared):
                bridge = self.bridge(call_timeout_seconds=0.3)
                with self.assertLogs('atum_cloud_host_bridge', 'WARNING') as logs:
                    reply, _, used = await self.measure(drain, {'owner': OWNER}, shared=shared, bridge=bridge,
                                                        arrange=lambda: self.knob('drain', seconds=1.0))
                self.assertEqual(logs.output, ['WARNING:atum_cloud_host_bridge:sql_rpc_timeout name=' + DRAIN])
                self.assertEqual((reply, used), (UNAVAILABLE, 2 - shared))
                self.assertEqual(self.writes(), dict(self.NOTHING, drain=1))
            with self.subTest('shared snapshot over budget: the notice is never sent', shared=shared):
                bridge = self.bridge(call_timeout_seconds=0.3)
                with self.assertLogs('atum_cloud_host_bridge', 'WARNING') as logs:
                    reply, _, used = await self.measure(notice, NOTICE_BODY, shared=shared, bridge=bridge,
                                                        arrange=lambda: self.knob('snapshot', seconds=1.0))
                self.assertEqual(logs.output, ['WARNING:atum_cloud_host_bridge:sql_rpc_timeout name=' + SNAPSHOT])
                self.assertEqual((reply, used), (UNAVAILABLE, 2 - shared))
                self.assertEqual(self.writes(), self.NOTHING)

    async def test_drain_poll_and_owner_notice_cancellation(self):
        drain, notice = '/v1/host/drain/poll', '/v1/host/owner-notice'
        for path, body in ((drain, {'owner': OWNER}), (notice, NOTICE_BODY)):
            with self.subTest('during the enrollment read', path=path):
                self.seed()
                self.knob('enrollments', seconds=0.5)
                await self.cancelled(self.bridge(), path, body, when=lambda: self.started('enrollments') == 1)
                self.assertEqual((self.writes(), self.relay.accepted), (self.NOTHING, 1))
            for moment in ('before', 'after'):
                with self.subTest('as the enrollment rows are reported', path=path, moment=moment):
                    self.seed()
                    sql_rpc = self.make(Hooked)
                    task = asyncio.ensure_future(self.bridge(sql_rpc).handle(path, dict(HEADERS), dict(body)))
                    sql_rpc.cancel_on_report(task, moment)
                    with self.assertRaises(asyncio.CancelledError):
                        await task
                    await until(lambda: self.role_sessions() == 0)
                    self.assertEqual((self.writes(), self.relay.accepted), (self.NOTHING, 1))
        for shared in (False, True):
            with self.subTest('during the notice snapshot: the notice is never sent', shared=shared):
                self.seed()
                self.knob('snapshot', seconds=0.5)
                with nullcontext() if shared else self.plain():
                    await self.cancelled(self.bridge(), notice, NOTICE_BODY, when=lambda: self.started('snapshot') == 1)
                self.assertEqual((self.writes(), self.relay.accepted), (self.NOTHING, 2 - shared))
            with self.subTest('during the drain poll: it commits once', shared=shared):
                self.seed()
                self.knob('drain', seconds=0.5)
                with nullcontext() if shared else self.plain():
                    await self.cancelled(self.bridge(), drain, {'owner': OWNER},
                                         when=lambda: self.started('drain') == 1)
                await until(lambda: self.writes()['cursor'] == 1)
                self.assertEqual((self.writes(), self.relay.accepted), (self.drain_ran(), 2 - shared))
            with self.subTest('during the notice: its wallet write commits once', shared=shared):
                self.seed()
                self.knob('notice', seconds=0.5)
                with nullcontext() if shared else self.plain():
                    await self.cancelled(self.bridge(), notice, NOTICE_BODY, when=lambda: self.started('notice') == 1)
                await until(lambda: self.writes()['wallet'] == 1)
                self.assertEqual((self.writes(), self.relay.accepted), (self.notice_ran(), 3 - 2 * shared))

    async def test_drain_poll_shutdown_between_the_steps_never_sends_it(self):
        for hook in ('before', 'dispatched'):
            with self.subTest(hook=hook):
                self.seed()
                sql_rpc = self.make(Hooked)
                setattr(sql_rpc, hook, sql_rpc.close)
                status, reply = await self.bridge(sql_rpc).handle('/v1/host/drain/poll', dict(HEADERS), {'owner': OWNER})
                self.assertEqual((status, reply['error']), UNAVAILABLE)
                await until(lambda: self.role_sessions() == 0)
                self.assertEqual(self.writes(), self.NOTHING)

    async def test_drain_poll_and_owner_notice_commit_ambiguity(self):
        if gc.isenabled():
            gc.disable()
            self.addCleanup(gc.enable)
        drain, notice = '/v1/host/drain/poll', '/v1/host/owner-notice'
        commit_fails = lambda: self.knob('commit', fail='deferred refusal', state='40001')  # noqa: E731
        cases = (
            # The enrollment commit's reply is lost: nothing after it is sent.
            ('enrollment reply lost', drain, {'owner': OWNER},
             {'arrange': lambda: setattr(self.relay, 'drop_reply_to', b'COMMIT')}, (1, 1), self.NOTHING),
            # The drain poll's commit reply is lost: the server committed once; 503; never resent.
            ('drain reply lost', drain, {'owner': OWNER}, {'during': self.lose_reply('authenticate')},
             (2, 1), self.drain_ran()),
            # The commit itself fails after the statement succeeded: rolled back, 503, never resent.
            ('drain commit fails', drain, {'owner': OWNER}, {'arrange': commit_fails}, (2, 1),
             self.drain_ran(cursor=0, timed_out=0)),
            ('snapshot reply lost', notice, NOTICE_BODY, {'during': self.lose_reply('authenticate')},
             (2, 1), self.NOTHING),
            ('notice reply lost', notice, NOTICE_BODY, {'during': self.lose_reply('rows_for_owner')},
             (3, 1), self.notice_ran()),
            ('notice commit fails', notice, NOTICE_BODY, {'arrange': commit_fails}, (3, 1),
             self.notice_ran(wallet=0)),
        )
        for label, path, body, options, logins, writes in cases:
            with self.subTest(label):
                await self.both(path, body, UNAVAILABLE, logins, **options)
                self.assertEqual(self.writes(), writes)


    # Native Mac list and publish-key: an enrollment read and snapshot, the
    # operation, then a fresh enrollment read and snapshot. Each pair shares a
    # login (5 logins -> 3); the operation always keeps its own.

    def mac(self):
        """Native Mac effects: statements started (survives rollback) and key writes committed."""
        return {'enrollments': self.started('enrollments'), 'snapshot': self.started('snapshot'),
                'list': self.started('list'), 'publish': self.started('publish'),
                'key_writes': self.one('select count(*)::int from atum.key_writes')}

    @staticmethod
    def mac_ran(path, enrollments=2, snapshot=2, op=1, wrote=None):
        """Expected effects. A publish that ran commits one key write unless wrote says otherwise."""
        publish = path.endswith('publish-key')
        wrote = op == 1 if wrote is None else wrote
        return {'enrollments': enrollments, 'snapshot': snapshot, 'list': 0 if publish else op,
                'publish': op if publish else 0, 'key_writes': 1 if publish and wrote else 0}

    async def mac_both(self, path, body, expect, logins, effects, **kwargs):
        """The shared logins must answer exactly as one login per statement does, with the same SQL effects."""
        plain_reply, _, plain_logins = await self.measure(path, body, shared=False, **kwargs)
        plain = self.mac()
        shared_reply, _, shared_logins = await self.measure(path, body, shared=True, **kwargs)
        self.assertEqual(shared_reply, plain_reply)
        self.assertEqual(self.mac(), plain)
        self.assertEqual(shared_reply, expect)
        self.assertEqual(plain, effects)
        self.assertEqual((plain_logins, shared_logins), logins)

    def mac_change(self, target, change, *params, at=1):
        """Commit a change on another session right after the at-th call of target in one request.

        target 'authenticate': after an enrollment read was admitted, before its
        snapshot (both paths authenticate there). 'binding': after a snapshot
        passed the bridge's row check, before the operation or the reply.
        Re-entered once per measured run, each time with a fresh count.
        """
        test = self

        class During:
            def __enter__(self):
                calls = []

                def wrap(original):
                    def hooked(*args, **kwargs):
                        result = original(*args, **kwargs)
                        calls.append(1)
                        if len(calls) == at:
                            with psycopg.connect(test.admin_dsn, autocommit=True) as other:
                                other.execute(change, params)
                        return result
                    return hooked
                self.stack = ExitStack()
                if target == 'binding':
                    self.stack.enter_context(patch.object(native_mac, 'binding', wrap(native_mac.binding)))
                else:
                    hooked = wrap(app_module.authenticate)
                    for module in (app_module, native_mac):
                        self.stack.enter_context(patch.object(module, 'authenticate', hooked))
                return self

            def __exit__(self, *exc):
                return self.stack.__exit__(*exc)
        return During()

    async def test_native_mac_login_counts_and_writes(self):
        for path, body, result in MAC_ROUTES:
            with self.subTest(path):
                await self.mac_both(path, body, (200, result), (5, 2), self.mac_ran(path))
        path, body, result = MAC_ROUTES[1]

        def identical():
            self.admin.execute('insert into atum.mac_keys values (%s, %s, 3, %s, %s, %s, %s)',
                               (AGENT, body['deviceServiceId'], body['publicKey'], COMPUTER, INC, result['updatedAt']))
            self.admin.execute('truncate atum.key_writes')
        with self.subTest('identical republication writes nothing and keeps updatedAt'):
            await self.mac_both(path, body, (200, result), (5, 2), self.mac_ran(path, wrote=False), arrange=identical)
        with self.subTest('an identical re-enrollment after a withdrawal republishes the deleted key once'):
            # A trigger withdrawal deletes the key row; the device row is byte-identical (seed).
            await self.mac_both(path, body, (200, result), (5, 2), self.mac_ran(path))
            self.assertEqual(self.one('select count(*)::int from atum.mac_keys'), 1)

        def changed():
            self.admin.execute('insert into atum.mac_keys values (%s, %s, 3, %s, %s, %s, 1)',
                               (AGENT, body['deviceServiceId'], 'ssh-ed25519 ' + 'A' * 68, COMPUTER, INC))
            self.admin.execute('truncate atum.key_writes')
        with self.subTest('a changed key rotates the row once'):
            await self.mac_both(path, body, (200, result), (5, 2), self.mac_ran(path), arrange=changed)
        # Unchanged paths: no profile header (a floor read after every enrollment
        # read), statically configured enrollments, and dynamic=1.
        headerless = {key: value for key, value in HEADERS.items() if key != 'x-atum-host-profile'}
        static = Enrollment(COMPUTER, INC, DIGEST, frozenset([OWNER]))
        for path, body, result in MAC_ROUTES:
            with self.subTest('headerless', path=path):
                await self.mac_both(path, body, (200, result), (9, 9), self.mac_ran(path, enrollments=3),
                                    headers=headerless)
            with self.subTest('static', path=path):
                bridge = Bridge(self.make(), [static], company_s2_enabled=False)
                await self.mac_both(path, body, (200, result), (3, 3), self.mac_ran(path, enrollments=0),
                                    bridge=bridge)
            with self.subTest('dynamic=1', path=path):
                bridge = Bridge(self.make(), [], dynamic=1, company_s2_enabled=False)
                self.assertTrue(bridge.shares_login(HEADERS))  # truthy, yet not the exact entry-read rule
                await self.mac_both(path, body, (200, result), (6, 6), self.mac_ran(path, enrollments=3),
                                    bridge=bridge)

    async def test_native_mac_session_reuse_uses_host_read_with_zero_extra_logins(self):
        for path, body, result in MAC_ROUTES:
            with self.subTest(path):
                self.seed()
                # An async reset may still be running at the next checkout.
                # Force reuse instead of racing the pool's demand growth.
                with patch.object(session_pool, 'MAX_SESSIONS', 1):
                    pooled = SQLRPC(self.dsn, session_pool=True)
                try:
                    with patch.object(SQLRPC, '_host_read', wraps=pooled._host_read) as hr:
                        status, reply = await self.bridge(pooled).handle(path, dict(HEADERS), dict(body))
                        dials_after_first = self.relay.accepted
                        status2, reply2 = await self.bridge(pooled).handle(path, dict(HEADERS), dict(body))
                    self.assertEqual((status, reply.get('data')), (200, result))
                    self.assertEqual((status2, reply2.get('data')), (200, result))
                    self.assertEqual(hr.call_count, 4)  # 2 host_read pairs per request
                    self.assertEqual(dials_after_first, 1)
                    self.assertEqual(self.relay.accepted, 1)  # 0 extra logins across both full requests!
                finally:
                    pooled.close()
                calls = self.admin.execute('select fn, xid, isolation from atum.calls order by id').fetchall()
                op = 'publish' if path.endswith('publish-key') else 'list'
                self.assertEqual([c[0] for c in calls], ['enrollments', 'snapshot', op, 'enrollments', 'snapshot'] * 2)
                self.assertEqual(len({c[1] for c in calls}), 10)  # 10 separate committed transactions
                self.assertEqual({c[2] for c in calls}, {'read committed'})

    async def test_native_mac_transactions(self):
        for path, body, _ in MAC_ROUTES:
            op = 'publish' if path.endswith('publish-key') else 'list'
            for shared in (False, True):
                with self.subTest(path, shared=shared):
                    await self.measure(path, body, shared=shared)
                    calls = self.admin.execute('select fn, pid, xid, isolation from atum.calls order by id').fetchall()
                    self.assertEqual([call[0] for call in calls], ['enrollments', 'snapshot', op, 'enrollments', 'snapshot'])
                    self.assertEqual({call[3] for call in calls}, {'read committed'})
                    self.assertEqual(len({call[2] for call in calls}), 5)  # five transactions
                    pids = [call[1] for call in calls]
                    self.assertEqual((pids[0] == pids[1], pids[3] == pids[4]), (shared, shared))
                    if shared:
                        self.assertEqual(pids[2], pids[1])  # operation folded into first host_read follow-up
                    else:
                        self.assertNotIn(pids[2], {pids[1], pids[3]})
                    self.assertNotEqual(pids[1], pids[3])  # the post-check is a fresh login

    async def test_native_mac_refusals_before_the_operation_never_send_it(self):
        def headers(**changes):
            return {**HEADERS, **changes}

        for path, body, _ in MAC_ROUTES:
            publish = path.endswith('publish-key')
            malformed = {**body, 'extra': 1}
            cases = (
                ('wrong bearer', body, {'headers': headers(authorization='Bearer wrong')},
                 (403, refusal('host_denied')), (1, 1), 0),
                # Host refusal precedes body validation, even for a malformed body.
                ('wrong bearer, malformed body', malformed, {'headers': headers(authorization='Bearer wrong')},
                 (403, refusal('host_denied')), (1, 1), 0),
                ('no bearer', body, {'headers': headers(authorization='')}, (401, refusal('credential_denied')),
                 (1, 1), 0),
                ('stale incarnation', body, {'headers': headers(**{'x-atum-incarnation': KEY})},
                 (403, refusal('host_denied')), (1, 1), 0),
                ('unknown body key', malformed, {}, (400, refusal('invalid_request')), (1, 1), 0),
                ('generation not an integer', {**body, 'generation': True}, {}, (400, refusal('invalid_request')),
                 (1, 1), 0),
                ('owner not enrolled', {**body, 'owner': KEY}, {}, (403, refusal('binding_denied')), (1, 1), 0),
                ('host revoked before the request', body,
                 {'arrange': lambda: self.admin.execute('delete from atum.hosts')}, (403, refusal('host_denied')),
                 (1, 1), 0),
                ('binding removed before the request', body,
                 {'arrange': lambda: self.admin.execute('delete from atum.runtime where agent = %s', (AGENT,))},
                 (403, refusal('binding_denied')), (1, 1), 0),
                ('stale generation', {**body, 'generation': 2}, {}, (403, refusal('binding_denied')), (2, 1), 1),
                ('another owner\'s agent', {**body, 'agent': FOREIGN}, {}, (403, refusal('binding_denied')), (2, 1), 1),
                ('enrollment read fails', body, {'arrange': lambda: self.knob('enrollments', fail='boom')},
                 UNAVAILABLE, (1, 1), 0),
                ('snapshot refuses', body, {'arrange': lambda: self.knob('snapshot', fail='runtime_fenced')},
                 (403, refusal('runtime_stale')), (2, 1), 1),
                ('snapshot serialization failure', body,
                 {'arrange': lambda: self.knob('snapshot', fail='conflict', state='40001')}, UNAVAILABLE, (2, 1), 1),
                ('contract mismatch', body, {'headers': headers(**{'x-atum-contract-version': 'other'})},
                 (409, refusal('contract_mismatch')), (0, 0), 0),
            )
            if publish:
                cases += (('not an ed25519 key', {**body, 'publicKey': 'ssh-rsa AAAA'}, {},
                           (400, refusal('invalid_request')), (1, 1), 0),)
            for label, payload, options, expect, logins, snapshots in cases:
                with self.subTest(label, path=path):
                    reads = 0 if logins == (0, 0) else 1
                    await self.mac_both(path, payload, expect, logins,
                                        self.mac_ran(path, enrollments=reads, snapshot=snapshots, op=0), **options)

    async def test_native_mac_operation_refusals_and_partial_failures(self):
        for path, body, _ in MAC_ROUTES:
            op = 'publish' if path.endswith('publish-key') else 'list'
            cases = (
                ('operation serialization failure', {'arrange': lambda: self.knob(op, fail='conflict', state='40001')},
                 UNAVAILABLE, (3, 1), self.mac_ran(path, 1, 1, wrote=False)),
                ('operation refuses the host', {'arrange': lambda: self.knob(op, fail='runtime_host_denied')},
                 (403, refusal('host_denied')), (3, 1), self.mac_ran(path, 1, 1, wrote=False)),
                # Committed by the operation, then the fresh post-check fails: the reply is
                # refused or unavailable, and nothing is resent.
                ('post-check enrollment read fails', {'arrange': lambda: self.knob(op, shape='fail_enrollments')},
                 UNAVAILABLE, (4, 2), self.mac_ran(path, 2, 1)),
                ('post-check snapshot refuses', {'arrange': lambda: self.knob(op, shape='fail_snapshot')},
                 (403, refusal('runtime_stale')), (5, 2), self.mac_ran(path)),
            )
            if op == 'list':
                broken = lambda: self.admin.execute("update atum.mac_devices set payload = payload - 'displayName'")  # noqa: E731
                cases += (('malformed list result, checked after the post-check', {'arrange': broken}, UNAVAILABLE,
                           (5, 2), self.mac_ran(path)),)
            else:
                no_ssh = lambda: self.admin.execute("update atum.mac_devices set payload = payload - 'nativeSsh'")  # noqa: E731

                def conflict():
                    self.admin.execute('insert into atum.mac_keys values (%s, %s, 3, %s, %s, %s, 1)',
                                       (FOREIGN, body['deviceServiceId'], body['publicKey'], COMPUTER, INC))
                    self.admin.execute('truncate atum.key_writes')
                cases += (('device lost native SSH', {'arrange': no_ssh}, (403, refusal('matrix_denied')), (3, 1),
                           self.mac_ran(path, 1, 1, wrote=False)),
                          ('key used by another agent', {'arrange': conflict}, (409, refusal('key_conflict')), (3, 1),
                           self.mac_ran(path, 1, 1, wrote=False)))
            for label, options, expect, logins, effects in cases:
                with self.subTest(label, path=path):
                    await self.mac_both(path, body, expect, logins, effects, **options)

    async def test_native_mac_revocation_between_steps(self):
        denied, unbound = (403, refusal('host_denied')), (403, refusal('binding_denied'))
        revoke = ('delete from atum.hosts',)
        unbind = ('delete from atum.runtime where agent = %s', AGENT)
        advance = ("update atum.runtime set row = jsonb_set(row, '{generation}', '2') where agent = %s", AGENT)
        for path, body, _ in MAC_ROUTES:
            op = 'publish' if path.endswith('publish-key') else 'list'
            cases = (
                # After the first enrollment read, before its snapshot: the snapshot sees it.
                ('host revoked', {'during': self.mac_change('authenticate', *revoke)}, denied, (2, 1),
                 self.mac_ran(path, 1, 1, 0)),
                ('binding removed', {'during': self.mac_change('authenticate', *unbind)}, unbound, (2, 1),
                 self.mac_ran(path, 1, 1, 0)),
                ('generation advanced', {'during': self.mac_change('authenticate', *advance)}, unbound, (2, 1),
                 self.mac_ran(path, 1, 1, 0)),
                # After the bridge's row check, before the operation: its own SQL guard refuses.
                ('host revoked before the operation', {'during': self.mac_change('binding', *revoke)}, denied,
                 (3, 1), self.mac_ran(path, 1, 1, wrote=False)),
                ('binding removed before the operation', {'during': self.mac_change('binding', *unbind)}, unbound,
                 (3, 1), self.mac_ran(path, 1, 1, wrote=False)),
                # Committed with the operation: the fresh post-check refuses.
                ('host revoked with the operation', {'arrange': lambda: self.knob(op, shape='revoke')}, denied,
                 (4, 2), self.mac_ran(path, 2, 1)),
                ('binding removed with the operation', {'arrange': lambda: self.knob(op, shape='unbind')}, unbound,
                 (4, 2), self.mac_ran(path, 2, 1)),
                ('generation advanced with the operation', {'arrange': lambda: self.knob(op, shape='advance')},
                 unbound, (5, 2), self.mac_ran(path)),
                # After the post-check enrollment read, before its snapshot.
                ('host revoked before the post-check snapshot', {'during': self.mac_change('authenticate', *revoke, at=2)},
                 denied, (5, 2), self.mac_ran(path)),
                ('binding removed before the post-check snapshot',
                 {'during': self.mac_change('authenticate', *unbind, at=2)}, unbound, (5, 2), self.mac_ran(path)),
            )
            for label, options, expect, logins, effects in cases:
                with self.subTest(label, path=path):
                    await self.mac_both(path, body, expect, logins, effects, **options)

    async def test_native_mac_each_step_keeps_its_own_budget(self):
        for path, body, _ in MAC_ROUTES:
            op = 'publish' if path.endswith('publish-key') else 'list'
            name = 'host_native_mac_publish_key' if op == 'publish' else 'host_native_mac_list'
            for shared in (False, True):
                with self.subTest('snapshot over budget: the operation is never sent', path=path, shared=shared):
                    bridge = self.bridge(call_timeout_seconds=0.3)
                    with self.assertLogs('atum_cloud_host_bridge', 'WARNING') as logs:
                        reply, _, used = await self.measure(path, body, shared=shared, bridge=bridge,
                                                            arrange=lambda: self.knob('snapshot', seconds=1.0))
                    self.assertEqual(logs.output, ['WARNING:atum_cloud_host_bridge:sql_rpc_timeout name=' + SNAPSHOT])
                    self.assertEqual((reply, used, self.mac()), (UNAVAILABLE, 2 - shared, self.mac_ran(path, 1, 1, 0)))
                with self.subTest('operation over budget: sent once, aborted before commit', path=path,
                                  shared=shared):
                    bridge = self.bridge(call_timeout_seconds=0.3)
                    with self.assertLogs('atum_cloud_host_bridge', 'WARNING') as logs:
                        reply, _, used = await self.measure(path, body, shared=shared, bridge=bridge,
                                                            arrange=lambda: self.knob(op, seconds=1.0))
                    self.assertEqual(logs.output, ['WARNING:atum_cloud_host_bridge:sql_rpc_timeout name=' + name])
                    self.assertEqual((reply, used), (UNAVAILABLE, 1 if shared else 3))
                    self.assertEqual(self.mac(), self.mac_ran(path, 1, 1, wrote=False))

    async def test_native_mac_cancellation_at_every_step(self):
        for path, body, _ in MAC_ROUTES:
            op = 'publish' if path.endswith('publish-key') else 'list'
            with self.subTest('during the first enrollment read', path=path):
                self.seed()
                self.knob('enrollments', seconds=0.5)
                await self.cancelled(self.bridge(), path, dict(body), when=lambda: self.started('enrollments') == 1)
                self.assertEqual((self.mac(), self.relay.accepted), (self.mac_ran(path, 1, 0, 0), 1))
            for moment in ('before', 'after'):
                with self.subTest('as the enrollment rows are reported', path=path, moment=moment):
                    self.seed()
                    sql_rpc = self.make(Hooked)
                    task = asyncio.ensure_future(self.bridge(sql_rpc).handle(path, dict(HEADERS), dict(body)))
                    sql_rpc.cancel_on_report(task, moment)
                    with self.assertRaises(asyncio.CancelledError):
                        await task
                    await until(lambda: self.role_sessions() == 0)
                    self.assertEqual((self.mac(), self.relay.accepted), (self.mac_ran(path, 1, 0, 0), 1))
            with self.subTest('shutdown between the steps', path=path):
                self.seed()
                sql_rpc = self.make(Hooked)
                sql_rpc.before = sql_rpc.close
                status, reply = await self.bridge(sql_rpc).handle(path, dict(HEADERS), dict(body))
                self.assertEqual((status, reply['error']), UNAVAILABLE)
                await until(lambda: self.role_sessions() == 0)
                self.assertEqual(self.mac(), self.mac_ran(path, 1, 0, 0))
            # (knob, statement that must have started, logins plain/shared, effects once it settles)
            steps = (
                ('first snapshot', lambda: self.knob('snapshot', seconds=0.5), lambda: self.started('snapshot') == 1,
                 (2, 1), self.mac_ran(path, 1, 1, 0)),
                ('operation', lambda: self.knob(op, seconds=0.5), lambda: self.started(op) == 1,
                 (3, 1), self.mac_ran(path, 1, 1)),
                ('post-check enrollment read', lambda: self.knob(op, shape='slow_enrollments'),
                 lambda: self.started('enrollments') == 2, (4, 2), self.mac_ran(path, 2, 1)),
                ('post-check snapshot', lambda: self.knob(op, shape='slow_snapshot'),
                 lambda: self.started('snapshot') == 2, (5, 2), self.mac_ran(path)),
            )
            for label, arrange, when, logins, effects in steps:
                for shared in (False, True):
                    with self.subTest('during the ' + label, path=path, shared=shared):
                        self.seed()
                        arrange()
                        with nullcontext() if shared else self.plain():
                            await self.cancelled(self.bridge(), path, dict(body), when=when)
                        # A statement already sent runs and commits once; nothing after it is sent.
                        await until(lambda: self.mac() == effects)
                        self.assertEqual(self.relay.accepted, logins[shared])


if __name__ == '__main__':
    unittest.main()
