import asyncio
import hashlib
import sys
import unittest
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from app import Bridge, VERSION
from auth import Enrollment
from errors import Failure, sql_failure

OWNER='00000000-0000-0000-0000-000000000001'
FOREIGN='00000000-0000-0000-0000-000000000002'
AGENT='00000000-0000-0000-0000-000000000003'
COMPUTER='00000000-0000-0000-0000-000000000004'
INC='00000000-0000-0000-0000-000000000005'
KEY='00000000-0000-0000-0000-000000000006'
TOKEN='random-host-secret-with-at-least-32-bytes'
ROW=dict(owner=OWNER,agent=AGENT,computer=COMPUTER,incarnation=INC,generation=1,
         runtime='hermes',state='active',desired='running',audience='owner',
         credential_binding='opaque',home_root='/home/agent',image='pinned',handover=None,
         moving_deadline=None,target_runtime=None,target_computer=None,manifest=None,updated_at='2026-11-13T00:00:00Z')
class FakeRPC:
    def __init__(self):
        self.calls=[]
        self.rows=[ROW,dict(ROW,owner=FOREIGN,agent=FOREIGN)]
        self.failure=None
    async def call(self,name,params):
        self.calls.append((name,params))
        if self.failure: raise self.failure
        if name=='agent_runtime_host_snapshot': return self.rows
        if name=='host_bridge_upgrade': return dict(ROW,generation=params['p_generation']+1,image=params['p_image'])
        if name=='host_bridge_start': return dict(credential='secret',expires_at='2099-01-01T00:00:00Z',binding=ROW)
        if name=='agent_runtime_credential_check': return ROW
        if name=='agent_runtime_credential_renew': return dict(expires_at='2099-01-01T00:00:00Z',binding=ROW)
        if name=='host_payment_authority_floor': return None
        return ROW
class Tests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.rpc=FakeRPC()
        self.bridge=Bridge(self.rpc,[Enrollment(COMPUTER,INC,hashlib.sha256(TOKEN.encode()).hexdigest(),frozenset([OWNER]))])
        self.headers={'x-atum-contract-version':VERSION,'authorization':'Bearer '+TOKEN,
                      'x-atum-computer':COMPUTER,'x-atum-incarnation':INC,'idempotency-key':KEY}
    async def post(self,path,body,headers=None):
        return await self.bridge.handle('/v1/'+path,headers or self.headers,body)
    async def test_image_upgrade_is_host_scoped_and_image_only(self):
        body=dict(owner=OWNER,agent=AGENT,generation=1,image='atum/cloud-computer:'+'b'*40)
        self.assertEqual((await self.post('runtime/upgrade',body))[0],200)
        self.assertEqual(self.rpc.calls[-1],('host_bridge_upgrade',dict(p_computer=COMPUTER,p_incarnation=INC,p_digest=hashlib.sha256(TOKEN.encode()).hexdigest(),**{'p_'+k:v for k,v in body.items()})))
        for change in ({'owner':FOREIGN},{'image':'atum/cloud-computer:latest'},{'home_root':'/other'},{'computer':KEY}):
            self.assertIn((await self.post('runtime/upgrade',{**body,**change}))[0],(400,403))

    async def test_upgrade_reply_binding_and_private_receipt_refused(self):
        body=dict(owner=OWNER,agent=AGENT,generation=1,image='atum/cloud-computer@sha256:'+'b'*64)
        call=self.rpc.call
        for change in ({'generation':1},{'owner':FOREIGN},{'computer':KEY},{'image':'wrong'},
                       {'desired':'stopped'},{'ratelimit_override_receipt':{}}):
            async def bad(name,params):
                if name=='host_bridge_upgrade': return {**ROW,'generation':2,'image':body['image'],**change}
                return await call(name,params)
            self.rpc.call=bad
            self.assertIn((await self.post('runtime/upgrade',body))[0],(403,503))

    async def test_private_client_account_mint_contract(self):
        async def mint(headers,binding):
            self.assertEqual(binding,{k:ROW[k] for k in ('owner','agent','computer','incarnation','generation')})
            return {'access_token':'synthetic-only','revision':1}
        self.bridge.token_read=mint
        body={k:ROW[k] for k in ('owner','agent','computer','incarnation','generation')}
        status,result=await self.post('runtime/account/mint',body)
        self.assertEqual(status,200)
        self.assertEqual(result['data']['access_token'],'synthetic-only')
        for changed in ({'owner':FOREIGN},{'agent':FOREIGN},{'generation':2},{'incarnation':KEY}):
            self.assertEqual((await self.post('runtime/account/mint',{**body,**changed}))[0],403)
        async def stale(headers,binding):
            self.rpc.rows=[dict(ROW,generation=2)]
            return {'access_token':'synthetic-only'}
        self.bridge.token_read=stale
        status,result=await self.post('runtime/account/mint',body)
        self.assertEqual(status,403)
        self.assertNotIn('synthetic-only',str(result))
    async def test_opencode_go_mint_is_its_own_route_and_never_a_codex_credential(self):
        body={k:ROW[k] for k in ('owner','agent','computer','incarnation','generation')}
        seen=[]
        async def opencode(headers,binding):
            seen.append(binding)
            return {'state':'disconnected','opencode_go':{'api_key':'synthetic-opencode-key','revision':3}}
        async def codex(headers,binding):
            raise AssertionError('the Codex mint reader must never be called by the OpenCode route')
        self.bridge.token_read=codex
        # No reader configured: fail closed, the app keeps its other services and retries.
        status,result=await self.post('runtime/account/opencode-go/mint',body)
        self.assertEqual(status,503); self.assertEqual(result['error']['code'],'authority_unavailable'); self.assertTrue(result['error']['retryable'])
        self.bridge.opencode_read=opencode
        status,result=await self.post('runtime/account/opencode-go/mint',body)
        self.assertEqual(status,200)
        self.assertEqual(result['data'],{'state':'disconnected','opencode_go':{'api_key':'synthetic-opencode-key','revision':3}})
        self.assertEqual(seen,[{k:ROW[k] for k in ('owner','agent','computer','incarnation','generation')}])
        # The same binding checks as the old route: a foreign owner, agent, generation or incarnation is refused before Shell is read.
        for changed in ({'owner':FOREIGN},{'agent':FOREIGN},{'generation':2},{'incarnation':KEY}):
            self.assertEqual((await self.post('runtime/account/opencode-go/mint',{**body,**changed}))[0],403)
        self.assertEqual((await self.post('runtime/account/opencode-go/mint',{**body,'purpose':'video'}))[0],400)
        self.assertEqual((await self.post('runtime/account/opencode-go/mint',{'owner':OWNER}))[0],400)
        self.assertEqual(len(seen),1)
    async def test_opencode_go_mint_refuses_anything_that_could_be_a_codex_credential(self):
        body={k:ROW[k] for k in ('owner','agent','computer','incarnation','generation')}
        for leaked in ({'access_token':'synthetic-only'},{'state':'disconnected','access_token':'synthetic-only'},{'state':'disconnected','refresh_token':'x'},
                       {'state':'disconnected','connection_id':'x'},{'state':'reconnect'},{'state':'connected'},{'opencode_go':{}},{},[],None,
                       {'state':'disconnected','opencode_go':'synthetic-only'}):
            async def reader(headers,binding,leaked=leaked): return leaked
            self.bridge.opencode_read=reader
            status,result=await self.post('runtime/account/opencode-go/mint',body)
            self.assertEqual(status,503,leaked)
            self.assertNotIn('synthetic-only',str(result))
        async def only_state(headers,binding): return {'state':'disconnected'}
        self.bridge.opencode_read=only_state
        status,result=await self.post('runtime/account/opencode-go/mint',body)
        self.assertEqual((status,result['data']),(200,{'state':'disconnected'}))
        async def stale(headers,binding):
            self.rpc.rows=[dict(ROW,generation=2)]
            return {'state':'disconnected','opencode_go':{'api_key':'synthetic-only'}}
        self.bridge.opencode_read=stale
        status,result=await self.post('runtime/account/opencode-go/mint',body)
        self.assertEqual(status,403); self.assertNotIn('synthetic-only',str(result))
    async def test_free_mint_rechecks_binding_and_excludes_other_credentials(self):
        call = self.rpc.call
        async def rpc(name, params):
            if name == 'host_model_key_check':
                return True
            return await call(name, params)
        self.rpc.call = rpc
        writes = []
        answer = {'api_key': 'fixture-free'}
        async def read(headers, binding):
            writes.append(binding)
            return answer
        self.bridge.openrouter_free_read = read
        body = dict(owner=OWNER, agent=AGENT, computer=COMPUTER, incarnation=INC, generation=1)
        path = 'runtime/account/openrouter-free/mint'
        status, result = await self.post(path, body)
        self.assertEqual((status, result['data']), (200, answer))
        self.assertEqual(writes, [body])
        self.assertEqual((await self.post(path, dict(body, generation=2)))[0], 403)
        self.assertEqual(writes, [body])
        answer = {'api_key': 'fixture-free', 'access_token': 'fixture-foreign'}
        self.assertEqual((await self.post(path, body))[0], 503)

    async def test_alert_accepts_real_supervisor_isoformat(self):
        status,_=await self.post('host/alert',dict(owner=OWNER,agent=AGENT,code='disk_pressure',since='2026-11-13T00:00:00+00:00',resolved=False))
        self.assertEqual(status,200)
        self.assertEqual(self.rpc.calls[-1][0],'host_alert_record')
    async def test_snapshot_filters_authorized_owner_before_admission(self):
        status,data=await self.post('runtime/snapshot',dict(owner=OWNER))
        self.assertEqual(status,200)
        self.assertEqual(data['data'],[ROW])
        self.assertEqual((await self.post('runtime/snapshot',dict(owner=FOREIGN)))[0],403)
    async def test_preparation_flag_only_reaches_bound_owner_and_host(self):
        self.rpc.rows=[dict(ROW,ratelimit_override_applied=True),
                       dict(ROW,owner=FOREIGN,agent=FOREIGN,ratelimit_override_applied=False),
                       dict(ROW,computer=KEY,agent=KEY,ratelimit_override_applied=True)]
        status,data=await self.post('runtime/snapshot',dict(owner=OWNER))
        self.assertEqual(status,200)
        self.assertEqual(data['data'],[dict(ROW,ratelimit_override_applied=True)])
        self.assertEqual((await self.post('runtime/snapshot',dict(owner=FOREIGN)))[0],403)
        self.assertEqual((await self.post('runtime/snapshot',dict(owner=OWNER),dict(self.headers,**{'x-atum-computer':KEY})))[0],403)
        self.rpc.rows=[dict(ROW,ratelimit_override_applied='true')]
        self.assertEqual((await self.post('runtime/snapshot',dict(owner=OWNER)))[0],503)
        self.rpc.rows=[dict(ROW,ratelimit_override_receipt={})]
        self.assertEqual((await self.post('runtime/snapshot',dict(owner=OWNER)))[0],503)
    async def test_host_digest_is_not_a_bearer(self):
        headers=dict(self.headers,authorization='Bearer '+hashlib.sha256(TOKEN.encode()).hexdigest())
        self.assertEqual((await self.post('runtime/snapshot',dict(owner=OWNER),headers))[0],403)
        self.assertEqual(self.rpc.calls,[])
    async def test_host_incarnation_rotation_denies_old_host(self):
        headers=dict(self.headers,**{'x-atum-incarnation':KEY})
        self.assertEqual((await self.post('runtime/snapshot',dict(owner=OWNER),headers))[0],403)
    async def test_version_mismatch_has_no_mutation(self):
        headers=dict(self.headers,**{'x-atum-contract-version':'old'})
        self.assertEqual((await self.post('runtime/start',dict(owner=OWNER,agent=AGENT,generation=1,audience='owner'),headers))[0],409)
        self.assertEqual(self.rpc.calls,[])
    async def test_start_owner_and_generation_response_validation(self):
        status,data=await self.post('runtime/start',dict(owner=OWNER,agent=AGENT,generation=1,audience='owner'))
        self.assertEqual(status,200)
        self.assertEqual(data['data']['binding']['credential_binding'],'opaque')
        self.assertEqual(self.rpc.calls[-1][0],'host_bridge_start')
    async def test_check_positive_absence_and_generation_mismatch(self):
        self.assertEqual((await self.post('runtime/check',dict(owner=OWNER,agent=AGENT,generation=2)))[1]['data'],ROW)
        self.rpc.rows=[]
        self.assertIsNone((await self.post('runtime/check',dict(owner=OWNER,agent=AGENT,generation=1)))[1]['data'])
    async def test_invalid_scalars_and_extra_fields(self):
        for generation in [True,1.2,-1,9007199254740991]:
            self.assertEqual((await self.post('runtime/check',dict(owner=OWNER,agent=AGENT,generation=generation)))[0],400)
        self.assertEqual((await self.post('runtime/snapshot',dict(owner=OWNER,secret='x')))[0],400)
    async def test_runtime_bearer_does_not_require_host_headers(self):
        headers={'authorization':'Bearer runtime','x-atum-contract-version':VERSION}
        self.assertEqual((await self.post('runtime/credential/check',{},headers))[0],200)
        self.assertNotIn('credential',(await self.post('runtime/credential/renew',{},headers))[1]['data'])
    async def test_typed_refusal_is_not_transport_failure(self):
        for message,status in [('runtime_host_denied',403),('runtime_stale',403),('runtime_busy',409),('runtime_credential_denied',403),('matrix_denied',403),('runtime_manifest_invalid: private',409),('unknown secret',503)]:
            self.rpc.failure=sql_failure('P0001',message)
            result=await self.post('runtime/snapshot',dict(owner=OWNER))
            self.assertEqual(result[0],status)
            self.assertNotIn('private',str(result))
        self.assertEqual(sql_failure('40001','runtime_stale').status,503)
    async def test_transport_and_malformed_results_are_unavailable(self):
        self.rpc.failure=TimeoutError('secret')
        self.assertEqual((await self.post('runtime/snapshot',dict(owner=OWNER)))[0],503)
        self.rpc.failure=None
        self.rpc.rows=[{}]
        self.assertEqual((await self.post('runtime/snapshot',dict(owner=OWNER)))[0],503)


    async def test_owner_notice_read_and_ack(self):
        status,_=await self.post('host/owner-notice',dict(owner=OWNER,agent=AGENT,failure_reason='allowance_exhausted'))
        self.assertEqual(status,200)
        self.assertEqual(self.rpc.calls[-1][0],'host_owner_notice')
        status,_=await self.post('host/owner-notice',dict(owner=FOREIGN,agent=AGENT,failure_reason='allowance_exhausted'))
        self.assertEqual(status,403)


    async def test_host_drain_ack_rejects_malformed_agent_generation(self):
        body=dict(owner=OWNER,requestId=KEY,phase='drain',agents=[dict(agent=AGENT,generation='1',state='drained')],overall='drained')
        self.assertEqual((await self.post('host/drain/ack',body))[0],400)

class AllErrors(unittest.TestCase):
    def test_closed_error_vocabulary(self):
        from errors import REFUSALS
        for name,(code,status) in REFUSALS.items():
            with self.subTest(name=name):
                mapped=sql_failure('P0001',name)
                self.assertEqual((mapped.code,mapped.status),(code,status))
                self.assertEqual(sql_failure('40001',name).status,503)

class WireBoundaries(unittest.IsolatedAsyncioTestCase):
    async def test_foreign_agent_and_malformed_snapshot_refuse(self):
        rpc=FakeRPC()
        bridge=Bridge(rpc,[Enrollment(COMPUTER,INC,hashlib.sha256(TOKEN.encode()).hexdigest(),frozenset([OWNER]))])
        headers={'x-atum-contract-version':VERSION,'authorization':'Bearer '+TOKEN,
                 'x-atum-computer':COMPUTER,'x-atum-incarnation':INC}
        status,result=await bridge.handle('/v1/runtime/check',headers,dict(owner=OWNER,agent=FOREIGN,generation=1))
        self.assertEqual((status,result['error']['code']),(403,'binding_denied'))

    async def test_asgi_middleware_sets_contract_and_no_store_on_all_responses(self):
        import httpx
        from app import create_app

        rpc = FakeRPC()
        bridge = Bridge(rpc, [Enrollment(COMPUTER, INC, hashlib.sha256(TOKEN.encode()).hexdigest(), frozenset([OWNER]))])
        headers = {
            'x-atum-contract-version': VERSION,
            'authorization': 'Bearer ' + TOKEN,
            'x-atum-computer': COMPUTER,
            'x-atum-incarnation': INC,
            'content-type': 'application/json',
        }
        async with httpx.AsyncClient(
            transport=httpx.ASGITransport(app=create_app(bridge), raise_app_exceptions=False),
            base_url='http://bridge',
        ) as client:
            ok = await client.post('/v1/runtime/snapshot', headers=headers, json={'owner': OWNER})
            bad_json = await client.post('/v1/runtime/snapshot', headers=headers, content=b'{')
            denied = await client.post('/v1/runtime/snapshot', headers=headers, json={'owner': FOREIGN})
            mismatch = await client.post(
                '/v1/runtime/snapshot',
                headers={**headers, 'x-atum-contract-version': 'wrong'},
                json={'owner': OWNER},
            )
            rpc.failure = TimeoutError('synthetic')
            unavail = await client.post('/v1/runtime/snapshot', headers=headers, json={'owner': OWNER})
            missing = await client.get('/missing')
            async def broken(*args):
                raise RuntimeError('synthetic')
            bridge.handle = broken
            unexpected = await client.post('/v1/runtime/snapshot', headers=headers, json={'owner': OWNER})
        self.assertEqual((missing.status_code, unexpected.status_code), (404, 500))
        self.assertEqual(
            [r.status_code for r in (ok, bad_json, denied, mismatch, unavail)],
            [200, 400, 403, 409, 503],
        )
        for resp in (ok, bad_json, denied, mismatch, unavail, missing, unexpected):
            self.assertEqual(resp.headers['cache-control'], 'no-store')
            self.assertEqual(resp.headers['x-atum-contract-version'], VERSION)
