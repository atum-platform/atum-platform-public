"""MINI real SQL plus real ASGI entrypoint. Uses only disposable native PG."""
import asyncio
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
from pathlib import Path
import sys
import unittest
from unittest.mock import patch
import uuid
try:
    import psycopg
    from psycopg import sql
except ImportError:
    psycopg = None
    sql = None
sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from app import Bridge, PAYMENT_AUTHORITY_PROFILE, VERSION, create_app
from auth import Enrollment
from rpc import SQLRPC

COMPUTER='45800000-0000-4000-8000-000000000001'
INC='45800000-0000-4000-8000-000000000002'
TOKEN='test-host-random-secret-not-a-service-role'
DIGEST=hashlib.sha256(TOKEN.encode()).hexdigest()


@unittest.skipUnless(psycopg is not None and bool(os.environ.get('PGHOST')), 'requires disposable PGHOST and psycopg')
class DatabaseTests(unittest.TestCase):
    def setUp(self):
        if psycopg is None or not os.environ.get('PGHOST'):
            self.skipTest('requires disposable PGHOST and psycopg')
        self.db='w3_'+uuid.uuid4().hex
        with psycopg.connect(autocommit=True) as admin:
            admin.execute(sql.SQL('create database {} template postgres').format(sql.Identifier(self.db)))
        self.conn=psycopg.connect(dbname=self.db,autocommit=True)
        fixture=Path('supabase/tests/host_bridge_rpc.sql').read_text()
        fixture=fixture[fixture.index('select set_config'):fixture.index('create function pg_temp.start_attempt')]
        with self.conn.transaction():
            self.conn.execute(fixture)
            self.owner,self.agent=self.conn.execute("select current_setting('w.owner'),current_setting('w.agent')").fetchone()
        self.conn.execute('select atum.agent_runtime_host_register(%s,%s,%s)',(COMPUTER,INC,DIGEST))
        self.key=str(uuid.uuid4())
    def tearDown(self):
        self.conn.close()
        with psycopg.connect(autocommit=True) as admin:
            admin.execute(sql.SQL('drop database {} with (force)').format(sql.Identifier(self.db)))
    def start(self,key=None,generation=1,connection=None):
        return (connection or self.conn).execute('select atum.host_bridge_start(%s,%s,%s,%s,%s,%s,%s,%s)',
            (COMPUTER,INC,DIGEST,self.owner,self.agent,'owner',generation,key or self.key)).fetchone()[0]
    def test_start_idempotency_concurrent_retry_and_lost_reply(self):
        def start_one(_):
            with psycopg.connect(dbname=self.db) as conn:
                return self.start(connection=conn)
        with ThreadPoolExecutor(max_workers=4) as workers:
            replies=list(workers.map(start_one,range(4)))
        self.assertTrue(all(reply==replies[0] for reply in replies))
        self.assertEqual(self.conn.execute('select count(*) from atum_private.agent_runtime_credentials').fetchone()[0],1)
        self.assertEqual(self.start(),replies[0])
        with self.assertRaisesRegex(psycopg.Error,'idempotency_conflict'):
            self.start(generation=2)
    def test_answering_lock_claim_transition_race(self):
        with psycopg.connect(dbname=self.db) as other:
            other.execute("select pg_advisory_xact_lock(hashtextextended('atum.answering:'||%s,0))",(self.agent,))
            with self.conn.transaction():
                self.conn.execute("set local lock_timeout='100ms'")
                with self.assertRaises(psycopg.errors.LockNotAvailable):
                    self.conn.execute('select atum.host_bridge_lease(%s,%s,%s,%s,%s,1,%s,\'acquire\')',
                        (COMPUTER,INC,DIGEST,self.owner,self.agent,self.key))
        self.conn.execute('select atum.host_bridge_lease(%s,%s,%s,%s,%s,1,%s,\'acquire\')',
            (COMPUTER,INC,DIGEST,self.owner,self.agent,self.key))
        with self.assertRaisesRegex(psycopg.Error,'runtime_busy'):
            self.conn.execute('select atum.agent_runtime_begin(%s,%s,1,\'controller\',null)',(self.owner,self.agent))
        self.conn.execute("update atum_private.host_runtime_leases set expires_at=clock_timestamp()-interval '1 second'")
        self.conn.execute('select atum.agent_runtime_begin(%s,%s,1,\'controller\',null)',(self.owner,self.agent))
    def test_drain_renew_uses_deadline_and_denies_restart(self):
        start=self.start()
        move=self.conn.execute('select atum.agent_runtime_begin(%s,%s,1,\'controller\',null)',(self.owner,self.agent)).fetchone()[0]
        renewed=self.conn.execute('select atum.agent_runtime_credential_renew(%s)',(start['credential'],)).fetchone()[0]
        self.assertEqual(renewed['expires_at'],move['moving_deadline'])
        self.assertNotIn('credential',renewed)
        with self.assertRaisesRegex(psycopg.Error,'runtime_stale'):
            self.start(str(uuid.uuid4()))
        self.conn.execute("update atum_private.agent_runtime set moving_deadline=clock_timestamp()-interval '1 second'")
        self.conn.execute('select atum.agent_runtime_expire_moves()')
        with self.assertRaisesRegex(psycopg.Error,'runtime_stale'):
            self.conn.execute('select atum.agent_runtime_credential_check(%s)',(start['credential'],))
    def test_returning_host_and_stale_generation_cannot_mint(self):
        start=self.start()
        self.conn.execute('select atum.host_bridge_lease(%s,%s,%s,%s,%s,1,%s,\'acquire\')',
            (COMPUTER,INC,DIGEST,self.owner,self.agent,self.key))
        self.conn.execute('select atum.agent_runtime_host_register(%s,%s,%s)',(COMPUTER,str(uuid.uuid4()),DIGEST))
        with self.assertRaisesRegex(psycopg.Error,'runtime_stale'):
            self.conn.execute('select atum.agent_runtime_credential_check(%s)',(start['credential'],))
        with self.assertRaisesRegex(psycopg.Error,'runtime_host_denied'):
            self.start(str(uuid.uuid4()))
        # Rotating physical incarnation removes the old lease's exclusion.
        self.conn.execute('select atum.agent_runtime_begin(%s,%s,1,\'controller\',null)',(self.owner,self.agent))

    def test_owner_notice_batch_matches_five_single_polls_on_one_login(self):
        import httpx
        agents = [self.agent]
        for i in range(2, 6):
            agent = self.conn.execute("insert into atum.principals(kind) values('agent') returning id::text").fetchone()[0]
            self.conn.execute("""
                insert into atum.matrix_agents(owner,principal,issuer,mas_user,matrix_user)
                values(%s,%s,'https://w3.invalid',%s,%s)
                """, (self.owner, agent, f'w3-agent-{i}', f'@w3-{i}:w3.invalid'))
            executor = self.conn.execute("""
                insert into atum.matrix_executors(id,owner,agent,device,operation_id,state)
                values(gen_random_uuid(),%s,%s,%s,gen_random_uuid(),'active') returning id
                """, (self.owner, agent, f'W3-{i}')).fetchone()[0]
            self.conn.execute("""
                insert into atum_private.cloud_enrollments
                  (owner,agent,kind,executor,controller,request_id,request_hash,disclosure_version,state,trust)
                select owner,%s,kind,%s,controller,gen_random_uuid(),request_hash,disclosure_version,state,trust
                from atum_private.cloud_enrollments where agent=%s
                """, (agent, executor, self.agent))
            self.conn.execute("""
                insert into atum_private.agent_runtime
                  (agent,owner,runtime,generation,computer,incarnation,image,home_root,credential_binding)
                select %s,owner,runtime,generation,computer,incarnation,image,%s,credential_binding
                from atum_private.agent_runtime where agent=%s
                """, (agent, f'/agents/w3-{i}', self.agent))
            agents.append(agent)
        agents.reverse()
        sys.path.insert(0, str(Path('services/gateway').resolve()))
        from atum_gateway.usage_billing import enroll
        enroll(self.conn, 'b' * 64, self.owner, self.agent)
        headers = {'X-Atum-Contract-Version': VERSION, 'Authorization': 'Bearer ' + TOKEN,
                   'X-Atum-Computer': COMPUTER, 'X-Atum-Incarnation': INC,
                   'X-Atum-Host-Profile': PAYMENT_AUTHORITY_PROFILE}
        path = '/v1/host/owner-notice'
        dsn = psycopg.conninfo.make_conninfo(dbname=self.db)
        enrollment = Enrollment(COMPUTER, INC, DIGEST, frozenset([self.owner]))

        async def exercise():
            for mode in ('direct', 'static', 'headerless', 'pooled'):
                rpc = SQLRPC(dsn, session_pool=mode == 'pooled')
                bridge = Bridge(rpc, [enrollment], dynamic=mode != 'static')
                transport = httpx.ASGITransport(app=create_app(bridge))
                request_headers = dict(headers)
                if mode == 'headerless':
                    del request_headers['X-Atum-Host-Profile']
                try:
                    async with httpx.AsyncClient(transport=transport, base_url='https://bridge.invalid',
                                                 headers=request_headers) as client:
                        if mode == 'direct':
                            results = {}
                            for agent in agents:
                                single = await client.post(path, json=dict(owner=self.owner, agent=agent, failure_reason=None))
                                self.assertEqual(single.status_code, 200, single.text)
                                results[agent] = {'ok': True, 'data': single.json()['data']}
                            self.assertEqual(results[self.agent]['data']['state'], 'pending')
                            expected = json.dumps({'contract_version': VERSION, 'data': {'results': results}},
                                                  separators=(',', ':')).encode()
                        driver = rpc._connection_class
                        with patch.object(driver, 'connect', wraps=driver.connect) as login, \
                                patch.object(rpc, '_execute', wraps=rpc._execute) as execute:
                            response = await client.post(path + '/batch', json=dict(owner=self.owner, agents=agents))
                        self.assertEqual(response.status_code, 200, (mode, response.text))
                        self.assertEqual(response.content, expected, mode)
                        if mode == 'direct':
                            self.assertEqual(login.call_count, 1)
                            self.assertEqual([call.args[1] for call in execute.call_args_list],
                                             ['agent_runtime_host_enrollments', 'agent_runtime_host_snapshot']
                                             + ['host_owner_notice'] * 5)
                finally:
                    rpc.close()
        asyncio.run(exercise())

    def test_http_real_sql_auth_and_idempotent_replay(self):
        import httpx
        bridge=Bridge(SQLRPC(psycopg.conninfo.make_conninfo(dbname=self.db)),[
            Enrollment(COMPUTER,INC,DIGEST,frozenset([self.owner]))])
        async def exercise():
            async with httpx.AsyncClient(transport=httpx.ASGITransport(app=create_app(bridge)),base_url='https://bridge.invalid') as client:
                headers={'X-Atum-Contract-Version':VERSION,'Authorization':'Bearer '+TOKEN,
                         'X-Atum-Computer':COMPUTER,'X-Atum-Incarnation':INC,'Idempotency-Key':self.key}
                body={'owner':self.owner,'agent':self.agent,'generation':1,'audience':'owner'}
                response=await client.post('/v1/runtime/start',headers=headers,json=body)
                self.assertEqual(response.status_code,200,response.text)
                self.assertEqual(response.headers['cache-control'],'no-store')
                replay=await client.post('/v1/runtime/start',headers=headers,json=body)
                self.assertEqual(response.json(),replay.json())
                bad=await client.post('/v1/runtime/start',headers=headers,json=dict(body,generation=2))
                # Binding is checked before the start RPC (SQL idempotency conflicts are tested separately).
                self.assertEqual(bad.status_code,403,bad.text)
                self.assertEqual(bad.json()["error"]["code"],"binding_denied")
                foreign=await client.post('/v1/runtime/snapshot',headers=headers,json={'owner':str(uuid.uuid4())})
                self.assertEqual(foreign.status_code,403)
                trailing=await client.post('/v1/runtime/start/',headers=headers,json=body)
                self.assertNotIn(trailing.status_code,(301,302,307,308))
                self.assertEqual(trailing.headers['cache-control'],'no-store')
                duplicated=await client.post('/v1/runtime/snapshot',headers={**headers,'Content-Type':'application/json'},content='{"owner":"'+self.owner+'","owner":"'+self.owner+'"}')
                self.assertEqual(duplicated.status_code,400)
                token=response.json()['data']['credential']
                renewed=await client.post('/v1/runtime/credential/renew',headers={'X-Atum-Contract-Version':VERSION,'Authorization':'Bearer '+token},json={})
                self.assertEqual(renewed.status_code,200,renewed.text)
                self.assertNotIn('credential',renewed.json()['data'])
        asyncio.run(exercise())

    def test_private_host_pull_body_with_real_generation_authority(self):
        import httpx
        calls=[]
        async def mint(headers,binding):
            calls.append(binding)
            return {'state':'disconnected'}
        bridge=Bridge(SQLRPC(psycopg.conninfo.make_conninfo(dbname=self.db)),[
            Enrollment(COMPUTER,INC,DIGEST,frozenset([self.owner]))],token_read=mint)
        body=dict(owner=self.owner,agent=self.agent,computer=COMPUTER,incarnation=INC,generation=1)
        async def exercise():
            async with httpx.AsyncClient(transport=httpx.ASGITransport(app=create_app(bridge)),base_url='https://bridge.invalid') as client:
                headers={'X-Atum-Contract-Version':VERSION,'Authorization':'Bearer '+TOKEN,
                         'X-Atum-Computer':COMPUTER,'X-Atum-Incarnation':INC}
                result=await client.post('/v1/runtime/account/mint',headers=headers,json=body)
                self.assertEqual(result.status_code,200,result.text)
                self.assertEqual(result.json()['data'],{'state':'disconnected'})
                for changed in ({'generation':2},{'owner':str(uuid.uuid4())}):
                    result=await client.post('/v1/runtime/account/mint',headers=headers,json={**body,**changed})
                    self.assertEqual(result.status_code,403,result.text)
        asyncio.run(exercise());self.assertEqual(calls,[body])

    def test_supervisor_alert_isoformat_reaches_real_database(self):
        from datetime import datetime, timezone
        import httpx
        bridge=Bridge(SQLRPC(psycopg.conninfo.make_conninfo(dbname=self.db)),[
            Enrollment(COMPUTER,INC,DIGEST,frozenset([self.owner]))])
        since=datetime.now(timezone.utc).isoformat()
        async def exercise():
            async with httpx.AsyncClient(transport=httpx.ASGITransport(app=create_app(bridge)),base_url='https://bridge.invalid') as client:
                headers={'X-Atum-Contract-Version':VERSION,'Authorization':'Bearer '+TOKEN,
                         'X-Atum-Computer':COMPUTER,'X-Atum-Incarnation':INC}
                result=await client.post('/v1/host/alert',headers=headers,json={
                    'owner':self.owner,'agent':self.agent,'code':'disk_pressure','since':since,'resolved':False})
                self.assertEqual(result.status_code,200,result.text)
        asyncio.run(exercise())
        self.assertEqual(self.conn.execute("select count(*) from atum_private.host_alerts where agent=%s and code='disk_pressure' and since=%s::timestamptz",(self.agent,since)).fetchone()[0],1)

    def test_async_drain_slow_partial_ack_resume_and_generation_binding(self):
        import httpx
        secret='synthetic-shell-credential-for-database-test'
        bridge=Bridge(SQLRPC(psycopg.conninfo.make_conninfo(dbname=self.db)),[Enrollment(COMPUTER,INC,DIGEST,frozenset([self.owner]))],shell_digest=hashlib.sha256(secret.encode()).hexdigest())
        async def exercise():
            async with httpx.AsyncClient(transport=httpx.ASGITransport(app=create_app(bridge)),base_url='https://bridge.invalid') as client:
                shell={'X-Atum-Contract-Version':VERSION,'Authorization':'Bearer '+secret}
                host={**shell,'Authorization':'Bearer '+TOKEN,'X-Atum-Computer':COMPUTER,'X-Atum-Incarnation':INC}
                body={'owner':self.owner,'requestId':str(uuid.uuid4())}
                async def post(route,body,headers=shell):
                    response=await client.post(route,headers=headers,json=body)
                    self.assertEqual(response.status_code,200,response.text)
                    return response.json()['data']
                first=await post('/v1/shell/drain',body)
                self.assertEqual(first['state'],'pending')
                self.assertEqual((await post('/v1/shell/drain',body))['requestId'],first['requestId'])
                self.assertEqual(first['targets'][0]['bindings'][0]['desired'],'running')
                self.assertEqual((await post('/v1/shell/drain/status',body))['state'],'pending')
                work=await post('/v1/host/drain/poll',{'owner':self.owner},host)
                self.assertEqual(work[0]['requestId'],body['requestId'])
                ack={**body,'phase':'drain','agents':[],'overall':'pending'}
                self.assertEqual((await post('/v1/host/drain/ack',ack,host))['state'],'pending')
                bad={**ack,'agents':[{'agent':self.agent,'generation':2,'state':'drained'}],'overall':'drained'}
                self.assertEqual((await client.post('/v1/host/drain/ack',headers=host,json=bad)).status_code,403)
                ack.update(agents=[{'agent':self.agent,'generation':1,'state':'drained'}],overall='drained')
                for _ in range(2): self.assertEqual((await post('/v1/host/drain/ack',ack,host))['state'],'drained')
                # Deadline recovery still releases a completed drain if Shell dies
                # before its finally path can run.
                self.conn.execute("update atum_private.owner_drains set deadline_at=clock_timestamp()-interval '1 second' where request=%s",(body['requestId'],))
                self.assertTrue((await post('/v1/host/drain/poll',{'owner':self.owner},host))[0]['resume_requested'])
                # A hire/move cannot gate the durable release or overwrite desired.
                self.conn.execute('update atum_private.agent_runtime set generation=2 where agent=%s',(self.agent,))
                self.conn.execute("select ledger.topup(%s,1000000000000,'hire-during-drain','hire-during-drain')",(self.owner,))
                hire_request=str(uuid.uuid4())
                created=self.conn.execute("select atum.matrix_agent_create_begin(%s,%s,'Hired during drain',true)",(self.owner,hire_request)).fetchone()[0]
                hired=self.conn.execute("select atum.matrix_agent_create_finish(%s,%s,'https://w3.invalid',%s,%s)",(self.owner,hire_request,created['username'],'@'+created['username']+':w3.invalid')).fetchone()[0]['agent']['principal']
                self.conn.execute("insert into atum_private.agent_runtime(agent,owner,runtime,generation,computer,incarnation,image,home_root,credential_binding) select %s,owner,runtime,1,computer,incarnation,image,'/agents/hired',credential_binding from atum_private.agent_runtime where agent=%s",(hired,self.agent))
                for _ in range(2): self.assertTrue((await post('/v1/supervisor/resume',body))['resume_requested'])
                ack.update(phase='resume',agents=[{'agent':self.agent,'generation':1,'state':'stale'}],overall='resumed')
                for _ in range(2): await post('/v1/host/drain/ack',ack,host)
                self.assertEqual(await post('/v1/host/drain/poll',{'owner':self.owner},host),[])
                self.assertEqual(self.conn.execute('select desired from atum_private.agent_runtime where agent=%s',(self.agent,)).fetchone()[0],'running')
        asyncio.run(exercise())
        self.assertEqual(self.conn.execute('select count(*) from atum_private.owner_drains').fetchone()[0],1)

    def test_async_drain_silent_timeout_partial_failure_and_cancel_overtaking_create(self):
        import httpx
        secret='synthetic-shell-drain-test'
        bridge=Bridge(SQLRPC(psycopg.conninfo.make_conninfo(dbname=self.db)),[Enrollment(COMPUTER,INC,DIGEST,frozenset([self.owner]))],shell_digest=hashlib.sha256(secret.encode()).hexdigest())
        async def exercise():
            async with httpx.AsyncClient(transport=httpx.ASGITransport(app=create_app(bridge)),base_url='https://bridge.invalid') as client:
                shell={'X-Atum-Contract-Version':VERSION,'Authorization':'Bearer '+secret}
                host={**shell,'Authorization':'Bearer '+TOKEN,'X-Atum-Computer':COMPUTER,'X-Atum-Incarnation':INC}
                async def post(route,body,headers=shell):
                    response=await client.post(route,headers=headers,json=body)
                    self.assertEqual(response.status_code,200,response.text)
                    return response.json()['data']
                body={'owner':self.owner,'requestId':str(uuid.uuid4())}
                await post('/v1/shell/drain',body)
                self.conn.execute("update atum_private.owner_drains set deadline_at=clock_timestamp()-interval '1 second' where request=%s",(body['requestId'],))
                timed=await post('/v1/shell/drain/status',body)
                self.assertEqual(timed['state'],'timed_out');self.assertTrue(timed['resume_requested'])
                late={**body,'phase':'drain','agents':[{'agent':self.agent,'generation':1,'state':'drained'}],'overall':'drained'}
                self.assertEqual((await post('/v1/host/drain/ack',late,host))['state'],'timed_out')
                # A fresh request observes a moved generation, fails cleanly and requests release.
                body={'owner':self.owner,'requestId':str(uuid.uuid4())}
                await post('/v1/shell/drain',body)
                self.conn.execute('update atum_private.agent_runtime set generation=2 where agent=%s',(self.agent,))
                failed=await post('/v1/host/drain/ack',{**late,**body},host)
                self.assertEqual(failed['state'],'failed');self.assertTrue(failed['resume_requested'])
                # A resume arriving before creation makes a durable cancellation tombstone.
                body={'owner':self.owner,'requestId':str(uuid.uuid4())}
                self.assertEqual((await post('/v1/supervisor/resume',body))['state'],'cancelled')
                self.assertEqual((await post('/v1/shell/drain',body))['state'],'cancelled')
                self.assertEqual(self.conn.execute('select count(*) from atum_private.owner_drain_hosts where request=%s',(body['requestId'],)).fetchone()[0],0)
        asyncio.run(exercise())

    def test_wallet_notice_episode_through_real_asgi_and_database(self):
        import httpx
        sys.path.insert(0,str(Path('services/gateway').resolve()))
        from atum_gateway.usage_billing import enroll, tick, value
        from atum_gateway.settlement import MICRO, money
        key='b'*64
        enroll(self.conn,key,self.owner,self.agent)
        class Provider:
            def read(self,k): return dict(hash=k,limit='0',disabled=False,usage='0',limit_reset=None)
            def write(self,k,limit,disabled): return dict(hash=k,limit=str(limit/MICRO),disabled=disabled,usage='0',limit_reset=None)
        tick(self.conn,key,Provider())
        row=self.conn.execute('select episode,code,copy_key from atum_private.hermes_owner_notices where owner=%s',(self.owner,)).fetchone()
        self.assertEqual(row[1:],('wallet_empty','cloudAgentStatusText.unfunded'))
        bridge=Bridge(SQLRPC(psycopg.conninfo.make_conninfo(dbname=self.db)),[Enrollment(COMPUTER,INC,DIGEST,frozenset([self.owner]))])
        async def exercise():
            async with httpx.AsyncClient(transport=httpx.ASGITransport(app=create_app(bridge)),base_url='https://bridge.invalid') as client:
                headers={'X-Atum-Contract-Version':VERSION,'Authorization':'Bearer '+TOKEN,'X-Atum-Computer':COMPUTER,'X-Atum-Incarnation':INC}
                body=dict(owner=self.owner,agent=self.agent,failure_reason=None)
                async def read(reason=None):
                    response=await client.post('/v1/host/owner-notice',headers=headers,json={**body,'failure_reason':reason})
                    self.assertEqual(response.status_code,200,response.text)
                    return response.json()['data']
                first=await read()
                self.assertIsNot(first.get('wallet_funded'), True)
                self.assertEqual(first['notice']['episode'],str(row[0]))
                self.assertEqual(await read('allowance_exhausted'),first)
                ack={k:body[k] for k in ('owner','agent')}
                ack.update(episode=first['notice']['episode'],published_event='$wallet-notice')
                for _ in range(2):
                    self.assertEqual((await client.post('/v1/host/owner-notice/ack',headers=headers,json=ack)).status_code,200)
                self.assertEqual((await read('allowance_exhausted'))['state'],'none')
                value(self.conn,"select ledger.topup(%s,%s,'notice-refill','notice-refill')",(self.owner,money(24*MICRO)))
                self.conn.execute("update atum_private.hermes_usage_keys set state=jsonb_set(state,'{write_state}','\"in_flight\"') where key_hash=%s",(key,))
                topping=await read('allowance_exhausted')
                self.assertEqual(topping['state'],'still_topping_up')
                self.assertIsNot(topping.get('wallet_funded'),True)
                self.conn.execute("update atum_private.hermes_usage_keys set state=jsonb_set(state,'{write_state}','\"idle\"') where key_hash=%s",(key,))
                tick(self.conn,key,Provider())
                self.assertTrue((await read()).get('wallet_funded'))
                self.assertTrue((await read()).get('wallet_funded'), 'restart/repeated poll retains positive proof')
                value(self.conn,"select ledger.charge(%s,%s,'usage_storage','notice-empty-again','notice-empty-again')",(self.owner,value(self.conn,'select atum_private.hermes_wallet_lock(%s)',(self.owner,))))
                tick(self.conn,key,Provider())
                again=await read()
                self.assertNotEqual(again['notice']['episode'],first['notice']['episode'])
                self.assertNotIn('wallet_at_notice',str(again))
                foreign=await client.post('/v1/host/owner-notice',headers=headers,json={**body,'owner':str(uuid.uuid4())})
                self.assertEqual(foreign.status_code,403)
        asyncio.run(exercise())
        self.assertEqual(self.conn.execute('select count(*) from atum_private.hermes_owner_notices where owner=%s',(self.owner,)).fetchone()[0],1)

if __name__=='__main__': unittest.main(verbosity=2)
