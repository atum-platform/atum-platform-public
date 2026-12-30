"""B0 native PostgreSQL tests. Only opt in on a disposable Unix socket.

Set ATUM_BRAIN_TEST_SOCKET, PGPORT and PGUSER after native migration replay.
Each test works in its own temporary database cloned from postgres.
"""
import asyncio
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import random
import sys
import time
import unittest
from uuid import uuid4

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
sys.path.insert(0, str(Path(__file__).resolve().parent))
from app import Bridge, VERSION
from company_brain import OPS, MAINTENANCE, RESULTS
from rpc import SQLRPC
from test_company_brain import HEADERS, PATH, request

SOCKET = os.environ.get('ATUM_BRAIN_TEST_SOCKET', '')
TESTS = Path(__file__).resolve().parents[3] / 'supabase/tests'
ENTRY = dict(resource='one', path='a.md', etag='a', size=61440, sha256='a'*64)
ACK = dict(accessRemoved=True, routeAbsent=True, unitStopped=True, clients='revoked_confirmed')


class CountRPC(SQLRPC):
    def __init__(self, dsn):
        super().__init__(dsn)
        self.ops = []

    async def call(self, name, params):
        if name == 'host_company_brain':
            self.ops.append(params['p_op'])
        return await super().call(name, params)

    async def host_read(self, name, admit, *, followup=None):
        def wrapped_admit(rows):
            host, params = admit(rows)
            if name == 'host_company_brain':
                self.ops.append(params['p_op'])
            return host, params
        return await super().host_read(name, wrapped_admit, followup=followup)


def now():
    return datetime.now(timezone.utc).isoformat()


@unittest.skipUnless(SOCKET.startswith('/'), 'requires disposable ATUM_BRAIN_TEST_SOCKET')
class Native(unittest.TestCase):
    def setUp(self):
        import psycopg
        self.psycopg = psycopg
        admin = psycopg.connect(host=SOCKET, dbname='template1', autocommit=True)
        self.addCleanup(admin.close)
        name = 'brain_' + uuid4().hex
        admin.execute(f'create database {name} template postgres')
        self.addCleanup(admin.execute, f'drop database {name}')
        self.dsn = psycopg.conninfo.make_conninfo(host=SOCKET, dbname=name)
        self.db = self.connection()
        self.pool = ThreadPoolExecutor(3)
        self.addCleanup(self.pool.shutdown)
        self.db.execute((TESTS/'fixtures/0467_company_host.seed.sql').read_text())
        fixture = (TESTS/'0659_company_gbrain_u3b_v1.test.sql').read_text()
        self.db.execute(fixture.split('-- BEGIN shared native bridge fixture')[1].split('\n', 1)[1]
                        .split('-- END shared native bridge fixture')[0])
        self.company, self.host, self.inc, self.agent, self.pair, self.member, other, otherinc = (
            self.one('select pg_temp.g(%s)::text', key)
            for key in ('company', 'host', 'inc', 'agent', 'pair', 'member', 'other', 'otherinc'))
        self.headers = {**HEADERS, 'x-atum-computer': self.host, 'x-atum-incarnation': self.inc}
        self.other = {**HEADERS, 'x-atum-computer': other, 'x-atum-incarnation': otherinc}
        self.rpc = CountRPC(self.dsn)
        self.bridge = Bridge(self.rpc, [], dynamic=True, company_s2_enabled=True)

    def connection(self):
        db = self.psycopg.connect(self.dsn, autocommit=True, options='-c statement_timeout=8000 -c deadlock_timeout=30')
        self.addCleanup(db.close)
        return db

    def one(self, sql, *args):
        return self.db.execute(sql, args or None).fetchone()[0]

    def call(self, op, data=None, *, headers=None, expected=200, body=None):
        status, response = asyncio.run(self.bridge.handle(PATH, headers or self.headers,
                                                          body or request(op, data, self.company)))
        self.assertEqual(status, expected, (op, response))
        self.assertEqual(response['contract_version'], VERSION)
        if status != 200:
            return response['error']['code']
        self.assertEqual(response['data'].keys(), RESULTS[op].keys())
        return response['data']

    def start(self, pair=False):
        if pair:
            self.db.execute('update atum_private.agent_runtime set computer=%s,incarnation=%s where agent=%s',
                            (self.host, self.inc, self.pair))
        self.one("select atum.company_brain_provision(%s,%s)", self.company, self.host)
        site = self.call('site')
        agent = self.pair if pair else self.agent
        self.binding = next(a['binding'] for a in site['agents'] if a['agent'] == agent)
        self.call('ready', dict(ports=site['ports'], bindingGeneration=1))

    def scan(self, entries):
        self.claim()
        self.one("select atum.company_brain_manifest_observe(%s,%s,true,%s,'[]',true)",
                 self.company, self.claim_id, json.dumps(entries))

    def claim(self):
        self.claim_id = self.one('select atum.company_brain_scan_claim()')['claim']

    def index(self, pair=False, count=1):
        self.start(pair)
        self.scan([{**ENTRY, 'resource': str(n), 'path': str(n)+'.md'} for n in range(count)])
        self.hits = []
        for item in self.call('plan')['files']:
            data = {k: item[k] for k in ('fileId', 'revision', 'sha256')}
            self.hits.append({**data, **self.call('index_commit', dict(**data, bindingGeneration=1))})
        self.payload = dict(request=str(uuid4()), binding=self.binding, bindingGeneration=1, restrictionEpoch=0,
                            hits=self.hits)

    def record(self, hits=None):
        hits = self.hits if hits is None else hits
        self.assertEqual(self.call('record_retrieval', {**self.payload, 'hits': hits}),
                         {'released': [h['fileId'] for h in hits if h['revision'] == 1]})

    def untied(self):
        for op in OPS.keys() - MAINTENANCE:
            n = len(self.rpc.ops)
            self.assertEqual(self.call(op, headers=self.other, expected=403), 'binding_denied')
            self.assertEqual(len(self.rpc.ops), n)
        for op in MAINTENANCE:
            n = len(self.rpc.ops)
            if op == 'obligations':
                self.assertEqual(self.call(op, headers=self.other), dict(companies=[], next=None))
            else:
                self.assertEqual(self.call(op, headers=self.other, expected=403), 'binding_denied')
            self.assertEqual(len(self.rpc.ops), n+1)

    def test_dispatch(self):
        self.index(count=3)
        self.untied()
        self.call('plan', body={**request('plan'), 'extra': 1}, expected=400)
        self.call('site', body=request('site', company=None), expected=400)
        self.call('obligations', body={**request('obligations'), 'company': self.company}, expected=400)
        self.call('grant', dict(revision=None, fileId=self.hits[0]['fileId']), expected=400)
        n = len(self.rpc.ops)
        self.call('obligations', headers={**self.headers, 'authorization': 'Bearer wrong'}, expected=403)
        self.assertEqual(n, len(self.rpc.ops))
        for hits in (self.hits[:1], [self.hits[0], {**self.hits[1], 'revision': 2}, self.hits[2]], []):
            self.db.execute('delete from atum_private.company_brain_retrievals')
            self.record(hits)
            self.assertEqual(self.one('select array(select file_id::text from atum_private.company_brain_retrievals order by file_id)'),
                             [h['fileId'] for h in hits if h['revision'] == 1])
        self.call('grant', dict(fileId=self.hits[0]['fileId'], revision=1))
        self.call('check', dict(binding=self.binding, fileIds=[self.hits[0]['fileId']]))
        self.record()
        self.one("select atum.company_brain_withdraw(%s,'test')", self.company)
        data = dict(agent=self.agent, generation=1)
        poll = self.call('context_reset_poll', data)
        self.assertTrue(poll['pending'])
        self.assertTrue(self.call('context_reset_report', dict(**data, contextEpoch=poll['contextEpoch'],
                        evidence=dict(container='absent', observedAt=now(), removed=[], kept=[])))['cleared'])

    def test_pages(self):
        self.start()
        # Native replay uses C, where 0614 rejects non-ASCII letters. Exercise
        # 0614 under Unicode collation on this one disposable column.
        self.db.execute('alter table atum_private.company_brain_files alter column path type text collate "und-x-icu"')
        self.scan([{**ENTRY, 'resource': str(n), 'path': chr(0x20000+n)*697+'.md'} for n in range(1000)])
        after, seen = None, set()
        while True:
            page = self.call('plan', dict(after=after))
            for item in page['files']:
                seen.add(item['fileId'])
                self.assertEqual(len(item['path']), 700)
            self.assertLess(len(json.dumps(page)), 1_000_000)
            after = page['next']
            if not after:
                break
        self.assertEqual(len(seen), 1000)

    def withdraw(self):
        self.one("select atum.company_brain_withdraw(%s,'test')", self.company)
        for step in ('inaccessible', 'deletion_pending', 'erased'):
            data = dict(step=step, evidence=ACK)
            self.assertEqual(self.call('withdraw_ack', data, headers=self.other, expected=403), 'binding_denied')
            self.assertEqual(self.call('withdraw_ack', data), dict(state=step))

    def cleanup(self, agent, session=False):
        self.untied()
        reset, = self.call('retired_reset_poll')['resets']
        proof = dict(runtime=dict(host_id=self.host, agent_id=agent, runtime_generation=1),
                     items=[dict(kind='container', state='absent', observed_at=now()),
                            dict(kind='conversation_stores', state='deleted', observed_at=now())], issued_at=now())
        data = dict(**reset, evidence=proof)
        self.assertEqual(self.call('retired_reset_report', {**data, 'contextEpoch': 0})['pending'], True)
        stale = {**proof, 'items': [{**item, 'observed_at': '2001-01-01Z'} for item in proof['items']]}
        self.assertEqual(self.call('retired_reset_report', {**reset, 'evidence': stale}, expected=409), 'brain_reset_mismatch')
        if session:
            self.assertEqual(self.call('retired_reset_report', data)['waiting'], 'sessions')
            self.one("select atum.company_s2_session_revoked(%s,'Session1')", agent)
        self.assertTrue(self.call('retired_reset_report', data)['cleared'])
        self.assertEqual(self.one('select count(*) from atum_private.company_brain_restrictions where finalized_at is null'), 0)
        self.assertEqual(self.one('select count(*) from atum_private.company_brain_retrievals'), 0)

    def test_paused(self):
        self.index()
        self.record()
        self.db.execute('update atum_private.company_ai_agents set enabled=false')
        self.claim()
        self.remove(self.db)
        self.assertEqual(self.call('obligations')['companies'], [dict(company=self.company, resets=True, instance='active')])
        for op in OPS.keys() - MAINTENANCE:
            n = len(self.rpc.ops)
            self.assertEqual(self.call(op, expected=403), 'binding_denied')
            self.assertEqual(len(self.rpc.ops), n)
        self.withdraw()
        self.cleanup(self.agent)

    def offboard(self):
        self.db.execute("update atum_private.company_memberships set state='removed' where member=%s", (self.member,))
        self.assertEqual(self.call('context_reset_report', dict(agent=self.pair, generation=1, contextEpoch=1, evidence={}),
                                   expected=403), 'binding_denied')

    def test_pair_only(self):
        self.index(pair=True)
        self.record()
        self.db.execute('update atum_private.company_s2_policy set shared=false')
        self.db.execute("""insert into atum_private.company_s2_matrix_sessions
          (agent,company,computer,incarnation,generation,device_id,mas_session_id,state)
          values(%s,%s,%s,%s,1,'ATUM_HERMES_'||repeat('a',32),'Session1','live')""",
                        (self.pair,self.company,self.host,self.inc))
        self.offboard()
        self.assertEqual(self.call('obligations')['companies'], [dict(company=self.company, resets=True, instance='active')])
        self.cleanup(self.pair, session=True)

    def test_retired_after_erasure(self):
        self.index(pair=True)
        self.record()
        self.db.execute("update atum_private.agent_runtime set desired='stopped' where agent=%s", (self.pair,))
        self.withdraw()
        self.assertEqual(self.call('obligations')['companies'], [])
        self.offboard()
        self.assertEqual(self.call('obligations')['companies'], [dict(company=self.company, resets=True, instance=None)])
        self.cleanup(self.pair)
        for _ in range(10):
            self.assertFalse(self.call('obligations')['companies'])
        self.assertEqual(self.one("select state from atum_private.company_brain_instances"), 'erased')
        self.assertEqual(self.one('select context_epoch from atum_private.company_runtime_cutovers where agent=%s', self.agent), 0)
        self.assertEqual(self.one("select atum.company_brain_provision(%s,%s)", self.company, self.host)['bindingGeneration'], 3)

    def remove(self, db):
        return db.execute("""select atum.company_brain_manifest_observe(%s,%s,true,'[]',
            '[{"resource":"0","reason":"ineligible"}]',true)""", (self.company, self.claim_id)).fetchone()[0]

    def retrieve(self, db, op='record_retrieval'):
        payload = self.payload if op == 'record_retrieval' else dict(binding=self.binding, fileIds=[])
        return db.execute("""select atum.host_company_brain(%s,%s,encode(sha256('d0-host-secret'::bytea),'hex'),
            %s,%s,%s)""", (self.host, self.inc, self.company, op, json.dumps(payload))).fetchone()[0]

    def wait_lock(self, db):
        deadline = time.monotonic()+4
        while time.monotonic() < deadline:
            if self.one("select wait_event_type='Lock' from pg_stat_activity where pid=%s", db.info.backend_pid):
                return
            time.sleep(.005)
        self.fail('expected actual lock wait')

    def test_observe_first(self):
        self.index()
        self.claim()
        writer, reader = self.connection(), self.connection()
        with writer.transaction():
            self.remove(writer)
            result = self.pool.submit(self.retrieve, reader)
            self.wait_lock(reader)
        with self.assertRaisesRegex(self.psycopg.Error, 'restriction_epoch_mismatch'):
            result.result()
        self.assertEqual(self.one('select count(*) from atum_private.company_brain_retrievals'), 0)

    def turn(self, db, event, phase='reserve', pair=False):
        from hashlib import sha256
        agent = self.pair if pair else self.agent
        room, proof = db.execute("""select c.partition_room,jsonb_build_object(
            'memberPrincipal',coalesce(c.member,w.owner),'readersProved',true,
            'originServerTs',(extract(epoch from clock_timestamp())*1000)::bigint)
            || case when c.kind='member' then '{}'::jsonb else jsonb_build_object(
            'channelId',ch.id,'threadRootEventId','$root','channelGeneration',ch.generation,
            'admissionGeneration',a.generation) end
            from atum_private.company_runtime_cutovers c join atum_private.company_workspaces w on w.principal=c.company
            left join atum_private.company_channels ch on ch.id=c.partition_channel
            left join atum_private.company_channel_admissions a on a.channel=ch.id and a.member=w.owner
            where c.agent=%s""", (agent,)).fetchone()
        data = dict(capabilityDigest=sha256(event.encode()).hexdigest())
        if phase == 'settle':
            data['answered'] = True
        return db.execute("select atum.company_turn(%s,%s,%s,%s,%s,%s)",
                          ('d0-pair-runtime' if pair else 'd0-company-runtime', room, event,
                           json.dumps(proof), phase, json.dumps(data))).fetchone()[0]

    def test_record_first(self):
        self.index()
        self.claim()
        self.assertEqual(self.turn(self.db, '$reply')['state'], 'reserved')
        self.assertEqual(self.turn(self.db, '$reply', 'settle')['publication'], 'reply')
        self.assertEqual(self.turn(self.db, '$open')['state'], 'reserved')
        reader, writer = self.connection(), self.connection()
        with reader.transaction():
            self.retrieve(reader)
            result = self.pool.submit(self.remove, writer)
            self.wait_lock(writer)
        self.assertTrue(result.result()['advanced'])
        self.assertEqual(self.one('select agents::text[] from atum_private.company_brain_restrictions'), [self.agent])
        self.assertEqual(self.one('select context_epoch from atum_private.company_brain_context_resets'), 1)
        self.assertEqual(self.one("select count(*) from atum_private.company_turns where state<>'open' and disposition='cancelled'"), 2)
        self.assertEqual(self.turn(self.db, '$busy')['state'], 'busy')

    def test_consume_and_expiry(self):
        self.index()
        file_id = self.hits[0]['fileId']
        def consume(db):
            return db.execute('select atum.company_brain_read_check(%s,%s,1)', (grant, file_id)).fetchone()[0]
        left, right = self.connection(), self.connection()
        for expire in (False, True):
            grant = self.call('grant', dict(fileId=file_id, revision=1))['grant']
            with left.transaction():
                if expire:
                    self.db.execute("update atum_private.company_brain_grants set expires_at=clock_timestamp()+interval '250 ms'")
                    left.execute('select from atum_private.company_brain_instances for update')
                else:
                    self.assertEqual(consume(left)['resource'], '0')
                future = self.pool.submit(consume, right)
                self.wait_lock(right)
                if expire:
                    time.sleep(.26)
            with self.assertRaisesRegex(self.psycopg.Error, 'brain_read_denied'):
                future.result()

    # B0-18 uses two real reserved turns. Reopen those same test rows between
    # starts so the lock order is stable and funding is never duplicated.
    def two_turns(self):
        self.index(pair=True)
        self.record()
        shared = next(a['binding'] for a in self.call('site')['agents'] if a['agent'] == self.agent)
        self.call('record_retrieval', {**self.payload, 'binding': shared})
        self.db.execute("""update atum_private.agent_runtime_credentials set computer=%s,incarnation=%s
          where agent=%s""", (self.host, self.inc, self.pair))
        self.one("""select atum.company_s2_health_report('d0-pair-runtime',jsonb_build_object('schemaVersion',1,
          'healthy',true,'pluginRevision','brain-test','imageLabel',true,'joinedRooms',jsonb_build_array(partition_room),
          'pendingInvites','[]'::jsonb,'containerStartedAt',clock_timestamp()))
          from atum_private.company_runtime_cutovers where kind='member'""")
        for pair in (True, False):
            self.assertEqual(self.turn(self.db, '$race'+str(pair), pair=pair)['state'], 'reserved')
        self.left, self.right = self.connection(), self.connection()
        self.deadlocks = self.one('select deadlocks from pg_stat_database where datname=current_database()')

    def reset_turns(self):
        self.db.execute("""delete from atum_private.company_brain_context_resets;
            update atum_private.company_runtime_cutovers set restart_pending_at=null;
            update atum_private.company_s2_policy set shared=true,pairs=true;
            update atum_private.company_ai_agents set enabled=true;
            update atum_private.company_turns set state='open',disposition='pending',cancel_reason=null,
                call_deadline=null,close_reason=null where admitted""")

    def fence(self, db):
        db.execute("""select atum_private.company_brain_reset_readers(%s,
          array(select agent from atum_private.company_runtime_cutovers))""", (self.company,))

    def assert_cancelled(self):
        self.assertEqual(self.one("""select count(*) from atum_private.company_turns
            where state='closing' and disposition='cancelled'"""), 2)
        self.assertEqual(self.one('select deadlocks from pg_stat_database where datname=current_database()'), self.deadlocks)

    def random_race(self, a, b):
        def run(db, action):
            time.sleep(random.uniform(0, .001))
            return action(db)
        futures = [self.pool.submit(run, db, action) for db, action in ((self.left, a), (self.right, b))]
        return [f.result() for f in futures]

    def test_pause_and_reserve(self):
        self.two_turns()
        for n in range(200):
            self.reset_turns()
            self.random_race(self.fence, lambda db: db.execute('update atum_private.company_ai_agents set enabled=false'))
            self.assert_cancelled()
            self.assertFalse(self.one('select enabled from atum_private.company_ai_agents'))
            self.reset_turns()
            _, receipt = self.random_race(self.fence, lambda db: self.turn(db, '$concurrent'+str(n)))
            self.assertEqual(receipt['state'], 'busy')
            self.assert_cancelled()

    def test_switch_off(self):
        self.two_turns()
        # The switch-off trigger reads only kind/company/agent. Give both
        # cutovers pair shape to exercise its per-pair walk with two turns.
        self.db.execute("""update atum_private.company_runtime_cutovers set kind='member',member=%s,
            membership_incarnation=gen_random_uuid(),partition_channel=null where kind='company'""", (self.member,))
        def policy(db):
            db.execute('update atum_private.company_s2_policy set pairs=false,shared=%s', (not combined,))
        for combined in (False, True):
            for reverse in (False, True):
                self.db.execute("update atum_private.company_turns set id=gen_random_uuid()")
                self.db.execute("""update atum_private.company_turns set id=case when agent=%s then
                    '00000000-0000-4000-8000-000000000001'::uuid else 'ffffffff-ffff-4fff-8fff-ffffffffffff'::uuid end""",
                    (self.pair if reverse else self.agent,))
                for first, second in ((policy, self.fence), (self.fence, policy)):
                    self.reset_turns()
                    # A third connection parks the leading writer at its second
                    # turn. The follower must now be queued behind the first.
                    with self.db.transaction():
                        self.db.execute('select from atum_private.company_turns order by id desc limit 1 for update')
                        f = self.pool.submit(first, self.left)
                        self.wait_lock(self.left)
                        g = self.pool.submit(second, self.right)
                        self.wait_lock(self.right)
                        self.assertTrue(self.one('select %s=any(pg_blocking_pids(%s))',
                                                 self.left.info.backend_pid, self.right.info.backend_pid))
                    f.result()
                    g.result()
                    self.assert_cancelled()
                for _ in range(100):
                    self.reset_turns()
                    self.random_race(self.fence, policy)
                    self.assert_cancelled()
                    self.assertEqual(self.one("select not pairs and shared=%s from atum_private.company_s2_policy",
                                              not combined), True)

        # Positive control. Without the prelock, the native AFTER walk can
        # take the high turn first. Try both assignments of low/high ids.
        self.db.execute('alter table atum_private.company_s2_policy disable trigger company_brain_policy_prelock')
        combined = False
        detected = False
        for low in (self.agent, self.pair):
            self.reset_turns()
            self.db.execute("update atum_private.company_turns set id=gen_random_uuid()")
            self.db.execute("""update atum_private.company_turns set id=case when agent=%s then
                '00000000-0000-4000-8000-000000000001'::uuid else 'ffffffff-ffff-4fff-8fff-ffffffffffff'::uuid end""", (low,))
            try:
                with self.left.transaction():
                    self.left.execute('select from atum_private.company_turns order by id limit 1 for update')
                    other = self.pool.submit(policy, self.right)
                    self.wait_lock(self.right)
                    self.fence(self.left)
                other.result()
            except self.psycopg.errors.DeadlockDetected:
                detected = True
                break
        self.assertTrue(detected, 'control must detect a deadlock')

    def test_member_removal_precedes_private_brain_reads(self):
        from errors import sql_failure
        self.index(pair=True)
        writer = self.connection()
        reads = [self.connection(), self.connection()]
        args = (self.company, self.member)
        with writer.transaction():
            # Membership writers own this row before their triggers retire the private pair.
            writer.execute("""select 1 from atum_private.company_memberships
                where company=%s and member=%s for update""", args)
            results = [self.pool.submit(self.retrieve, db, op)
                       for db, op in zip(reads, ('check', 'record_retrieval'))]
            for db in reads:
                self.wait_lock(db)
            # Neither blocked read may hold the pair ahead of the membership.
            pair = writer.execute("""select 1 from atum_private.company_private_cos_pairs
                where company=%s and member=%s and state='ready' for update nowait""", args)
            self.assertIsNotNone(pair.fetchone())
            writer.execute("""update atum_private.company_memberships set state='removed'
                where company=%s and member=%s""", args)
        for result in results:
            # The host snapshot and the subsequent read both enforce the live binding.
            with self.assertRaises(self.psycopg.errors.RaiseException) as denied:
                result.result()
            error = denied.exception
            self.assertIn(error.diag.message_primary, ('matrix_denied', 'brain_client_revoked'))
            self.assertEqual(sql_failure(error.sqlstate, error.diag.message_primary).status, 403)
        self.assertEqual(self.one('select count(*) from atum_private.company_brain_retrievals where agent=%s',
                                  self.pair), 0)

    def test_access_contention(self):
        self.two_turns()
        # Roll each offboarding back after inspecting its real trigger effects
        # so every start has the same ready pair and membership incarnation.
        def offboard(db):
            with db.transaction(force_rollback=True):
                db.execute("update atum_private.company_memberships set state='removed' where member=%s", (self.member,))
                self.assertTrue(db.execute('select exists(select from atum_private.company_brain_context_resets where agent=%s)',
                                           (self.pair,)).fetchone()[0])
                self.assertEqual(db.execute('select disposition from atum_private.company_turns where agent=%s',
                                            (self.pair,)).fetchone()[0], 'cancelled')

        def pause(db):
            with db.transaction(force_rollback=True):
                db.execute('update atum_private.company_ai_agents set enabled=false')
                self.assertEqual(db.execute("select count(*) from atum_private.company_turns where disposition='cancelled'").fetchone()[0], 2)

        for _ in range(200):
            self.random_race(offboard, pause)
        self.assertEqual(self.one('select deadlocks from pg_stat_database where datname=current_database()'), self.deadlocks)

        def guard(db, action):
            try:
                action(db)
            except self.psycopg.errors.DeadlockDetected as exc:
                self.assertRegex(exc.diag.context, r'relation "(company_memberships|company_private_cos_pairs)"')
                if action is offboard:
                    offboard(db)
                else:
                    from errors import sql_failure
                    self.assertEqual(sql_failure(exc.sqlstate, exc.diag.message_primary).status, 503)

        for op in ('record_retrieval', 'check'):
            for _ in range(200):
                self.random_race(lambda db: guard(db, offboard), lambda db: guard(db, lambda conn: self.retrieve(conn, op)))

    def test_rejoin_and_reprovision_preserve_reset(self):
        self.index(pair=True)
        self.record()
        self.offboard()
        self.db.execute("""update atum_private.company_memberships set state='active',accepted_at=clock_timestamp(),
            admission_epoch=2 where member=%s""", (self.member,))
        fresh = self.one("""select membership_incarnation::text from atum_private.company_private_cos_pairs
            where member=%s and state='uncreated'""", self.member)
        self.assertNotEqual(fresh, self.binding['membershipIncarnation'])
        self.withdraw()
        self.one("select atum.company_brain_provision(%s,%s)", self.company, self.host)
        self.cleanup(self.pair)
        self.assertEqual(self.one("select state from atum_private.company_brain_instances"), 'provisioning')

    def test_binding_and_manifest_witnesses(self):
        self.index()
        for change in (dict(generation=2), dict(incarnation=str(uuid4())), dict(audienceId=str(uuid4()))):
            payload = {**self.payload, 'binding': {**self.binding, **change}}
            self.assertEqual(self.call('record_retrieval', payload, expected=403), 'brain_client_revoked')
        self.db.execute("update atum_private.agent_runtime set desired='stopped' where agent=%s", (self.agent,))
        self.assertEqual(self.call('record_retrieval', self.payload, expected=403), 'brain_client_revoked')
        self.db.execute("update atum_private.agent_runtime set desired='running' where agent=%s", (self.agent,))
        self.db.execute("update atum_private.company_brain_instances set observed_at=now()-interval '181 seconds'")
        self.assertEqual(self.call('record_retrieval', self.payload, expected=409), 'manifest_stale')
        self.assertEqual(self.one('select count(*) from atum_private.company_brain_retrievals'), 0)
        self.scan([{**ENTRY, 'resource': '0', 'path': 'renamed.md'}])
        self.assertEqual(self.call('record_retrieval', self.payload), {'released': []})
        current, = self.call('plan')['files']
        self.assertEqual(current['revision'], 2)
        self.assertEqual(current['indexedRevision'], 1)
        self.scan([{**ENTRY, 'resource': '0', 'path': 'renamed.md', 'sha256': 'b'*64}])
        self.assertEqual(self.call('plan')['restrictionEpoch'], 1)
        self.assertEqual(self.one("select files->0->>'reason' from atum_private.company_brain_restrictions"), 'replaced')

    def test_switch_on_does_not_lock_turns(self):
        self.two_turns()
        self.db.execute('update atum_private.company_s2_policy set brain=false')
        with self.left.transaction():
            self.left.execute('select from atum_private.company_turns for update')
            with self.right.transaction():
                self.right.execute("set local lock_timeout='100ms'")
                self.right.execute('update atum_private.company_s2_policy set brain=true')
