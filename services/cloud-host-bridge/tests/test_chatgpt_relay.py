import asyncio
import sys
import unittest
from pathlib import Path
sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
import test_http as base
from test_http import OWNER,AGENT,KEY,ROW,FOREIGN
from errors import Failure
from chatgpt_relay import MAX_RELAY_REQUEST_BYTES, MAX_RELAY_RESPONSE_BYTES

class RelayTests(unittest.IsolatedAsyncioTestCase):
    post=base.Tests.post
    def setUp(self):
        base.Tests.setUp(self)
        self.headers['x-atum-runtime-credential']='process-credential'
        self.body=dict(owner=OWNER,agent=AGENT,generation=1,invocation_id=KEY,connection_id=KEY,
                       relay_revision=7,google_latched=True,chatgpt_google_revision=3,
                       request={'model':'caller-model','messages':[]})
        self.actions=[]
        self.seen=set()
        self.revoked=False
        original=self.rpc.call
        async def rpc(name,params):
            if name!='host_chatgpt_relay': return await original(name,params)
            action=params['p_action'];self.actions.append(action)
            if action=='admit':
                if params['p_invocation'] in self.seen: raise Failure('idempotency_conflict',409)
                self.seen.add(params['p_invocation'])
            if self.revoked and action!='release': raise Failure('subscription_revoked',409)
            return dict(owner=OWNER,agent=AGENT,generation=1,invocation_id=KEY,device_service_id=KEY,
                        connection_id=KEY,relay_revision=7,chatgpt_google_revision=3,
                        model='trusted-model',effort='high',expires_at=1794787260000)
        self.rpc.call=rpc
        self.calls=[]
        async def relay(payload):
            self.calls.append(payload)
            return {'status':200,'json':{'choices':[{'message':{'role':'assistant','content':'answer'}}],
                                        'access_token':'must-be-removed'}}
        self.bridge.chatgpt_relay=relay
    async def test_success_rechecks_and_overwrites_model_without_tokens(self):
        status,result=await self.post('runtime/chatgpt-relay',self.body)
        self.assertEqual(status,200)
        self.assertEqual(self.calls[0]['request']['model'],'trusted-model')
        self.assertFalse(self.calls[0]['request']['stream'])
        self.assertNotIn('must-be-removed',str(result))
        self.assertEqual(self.actions,['admit','check','complete'])
        status, duplicate = await self.post('runtime/chatgpt-relay',self.body)
        self.assertEqual(status,409)
        self.assertEqual(duplicate['error']['code'],'idempotency_conflict')
        self.assertEqual(len(self.calls),1)
    async def test_direct_dispatch_complete_utf8_request_boundary(self):
        import json
        from chatgpt_relay import dispatch
        self.body['request']['messages'] = ['漢' * 300000]
        raw = json.dumps(self.body, ensure_ascii=False, separators=(',', ':')).encode()
        self.body['request']['messages'][0] += 'x' * (MAX_RELAY_REQUEST_BYTES - len(raw))
        self.assertEqual(len(json.dumps(self.body, ensure_ascii=False, separators=(',', ':')).encode()), MAX_RELAY_REQUEST_BYTES)
        await dispatch(self.bridge, self.headers, self.body)
        self.body['request']['messages'][0] += 'x'
        self.assertLess(len(json.dumps(self.body['request'], ensure_ascii=False, separators=(',', ':')).encode()), MAX_RELAY_REQUEST_BYTES)
        self.calls.clear()
        self.actions.clear()
        with self.assertRaises(Failure) as caught:
            await dispatch(self.bridge, self.headers, self.body)
        self.assertEqual(caught.exception.code, 'subscription_request_too_large')
        self.assertEqual(self.actions, [])
        self.assertEqual(self.calls, [])

    async def test_bridge_budget_leaves_room_for_app_http_timeout(self):
        from unittest.mock import patch
        with patch('chatgpt_relay.asyncio.timeout',wraps=asyncio.timeout) as timeout:
            self.assertEqual((await self.post('runtime/chatgpt-relay',self.body))[0],200)
        timeout.assert_called_once_with(58)

    async def test_app_request_response_fixture(self):
        import json
        fixture=json.loads((Path(__file__).parent/'fixtures/chatgpt-relay-app-7d51e0b1f3.json').read_text())
        async def relay(payload):
            self.calls.append(payload)
            return {'status':200,'json':fixture['response']['response']}
        self.bridge.chatgpt_relay=relay
        status,result=await self.post('runtime/chatgpt-relay',fixture['request'])
        self.assertEqual(status,200)
        self.assertEqual(result,{'contract_version':base.VERSION,'data':fixture['response']})
        self.assertEqual(self.calls[0]['request'],dict(fixture['request']['request'],model='trusted-model'))
        # Unlatched calls carry explicit null, never an omitted confirmation revision.
        self.body=dict(fixture['request'],invocation_id=FOREIGN,google_latched=False,chatgpt_google_revision=None)
        rpc=self.rpc.call
        async def unlatched(name,params):
            value=await rpc(name,params)
            if name=='host_chatgpt_relay': value['chatgpt_google_revision']=None
            return value
        self.rpc.call=unlatched
        status,result=await self.post('runtime/chatgpt-relay',self.body)
        self.assertEqual(status,200)
        self.assertIsNone(result['data']['chatgpt_google_revision'])

    async def test_all_host_refusals_from_controller_and_sql(self):
        from errors import sql_failure
        expected={'subscription_revoked':409,'subscription_connection_changed':409,
                  'subscription_request_too_large':413,'subscription_response_too_large':502,
                  'subscription_relay_offline':503,'subscription_relay_unavailable':503,
                  'subscription_relay_expired':503,'subscription_relay_failed':503}
        for code,status in expected.items():
            with self.subTest(code=code):
                self.seen.clear()
                async def relay(payload): return {'status':status,'json':{'error':code,'diagnostic':'hidden'}}
                self.bridge.chatgpt_relay=relay
                actual,result=await self.post('runtime/chatgpt-relay',self.body)
                self.assertEqual(actual,status)
                self.assertEqual(result['error'],{'kind':'refused','code':code,'retryable':False,'phase':'execution'})
                self.assertNotIn('hidden',str(result))
                failure=sql_failure('P0001',code)
                self.assertEqual((failure.code,failure.status),(code,status))
        failure=sql_failure('P0001','idempotency_conflict')
        self.assertEqual((failure.code,failure.status),('idempotency_conflict',409))

    async def test_missing_process_credential_is_refused(self):
        del self.headers['x-atum-runtime-credential']
        status,result=await self.post('runtime/chatgpt-relay',self.body)
        self.assertEqual(status,401)
        self.assertEqual(result['error']['code'],'credential_denied')
        self.assertEqual(result['error']['phase'],'admission')
        self.assertEqual(self.calls,[])

    async def test_binding_and_malformed_denial_before_dispatch(self):
        for change in ({'owner':FOREIGN},{'agent':FOREIGN},{'generation':2},{'google_latched':'yes'},{'extra':True}):
            self.assertIn((await self.post('runtime/chatgpt-relay',{**self.body,**change}))[0],(400,403))
        self.assertEqual(self.calls,[])
    async def test_post_response_revocation_withholds_answer(self):
        async def relay(payload):
            self.revoked=True
            return {'status':200,'json':{'choices':[{'message':{'content':'hidden-answer'}}]}}
        self.bridge.chatgpt_relay=relay
        status,result=await self.post('runtime/chatgpt-relay',self.body)
        self.assertEqual(status,409);self.assertNotIn('hidden-answer',str(result))
    async def test_revocation_cancels_in_flight_transport(self):
        cancelled=asyncio.Event()
        async def relay(payload):
            self.revoked=True
            try: await asyncio.Event().wait()
            finally: cancelled.set()
        self.bridge.chatgpt_relay=relay
        from unittest.mock import patch
        with patch('chatgpt_relay.asyncio.wait',wraps=asyncio.wait) as wait:
            self.assertEqual((await self.post('runtime/chatgpt-relay',self.body))[0],409)
        self.assertEqual(wait.call_args.kwargs['timeout'],1.0)
        self.assertTrue(cancelled.is_set())
    async def test_unauthenticated_probes_get_generic_denial(self):
        self.headers.pop('authorization',None)
        self.bridge.chatgpt_relay=None
        for body in (None,[],{},{**self.body,'request':{'messages':['x'*MAX_RELAY_REQUEST_BYTES]}}):
            status,result=await self.post('runtime/chatgpt-relay',body)
            self.assertIn(status,(401,403))
            self.assertFalse(result['error']['code'].startswith('subscription_'))

    async def test_release_does_not_recheck_stopped_process_credential(self):
        original=self.rpc.call
        async def rpc(name,params):
            if name=='agent_runtime_credential_check' and self.revoked:
                raise Failure('binding_denied')
            return await original(name,params)
        self.rpc.call=rpc
        async def relay(payload):
            self.revoked=True
            return {'status':200,'json':{'choices':[]}}
        self.bridge.chatgpt_relay=relay
        self.assertEqual((await self.post('runtime/chatgpt-relay',self.body))[0],403)
        self.assertEqual(self.actions[-1],'release')

    async def test_size_limits_and_offline(self):
        oversized={**self.body,'request':{'messages':['x'*MAX_RELAY_REQUEST_BYTES]}}
        self.assertEqual((await self.post('runtime/chatgpt-relay',oversized))[0],413)
        async def relay(payload): return {'status':503,'json':{'error':'subscription_relay_offline','token':'hidden'}}
        self.bridge.chatgpt_relay=relay
        status,result=await self.post('runtime/chatgpt-relay',self.body)
        self.assertEqual(status,503);self.assertFalse(result['error']['retryable']);self.assertNotIn('hidden',str(result))

    async def test_progressive_backoff_poll_cadence_and_post_completion_check(self):
        from unittest.mock import patch
        gate=asyncio.Event()
        timeouts=[]
        async def relay(payload):
            self.calls.append(payload)
            await gate.wait()
            return {'status':200,'json':{'choices':[{'message':{'role':'assistant','content':'backed-off'}}]}}
        self.bridge.chatgpt_relay=relay
        real_wait=asyncio.wait
        async def fake_wait(tasks,*,timeout=None):
            timeouts.append(timeout)
            if len(timeouts)>=6:
                gate.set()
                return await real_wait(tasks)
            await asyncio.sleep(0)
            return set(),set(tasks)
        with patch('chatgpt_relay.asyncio.wait',side_effect=fake_wait):
            status,result=await self.post('runtime/chatgpt-relay',self.body)
        self.assertEqual(status,200)
        self.assertEqual(result['data']['response']['choices'][0]['message']['content'],'backed-off')
        self.assertEqual(timeouts,[1.0,2.0,4.0,5.0,5.0,5.0])
        # 5 mid-flight poll checks + 1 mandatory post-completion check; no immediate post-admit check.
        self.assertEqual(self.actions,['admit','check','check','check','check','check','check','complete'])

    async def test_revocation_during_backoff_poll_cancels_in_flight_and_releases(self):
        from unittest.mock import patch
        cancelled=asyncio.Event()
        timeouts=[]
        async def relay(payload):
            try: await asyncio.Event().wait()
            finally: cancelled.set()
        self.bridge.chatgpt_relay=relay
        async def fake_wait(tasks,*,timeout=None):
            timeouts.append(timeout)
            if len(timeouts)==2:
                self.revoked=True
            await asyncio.sleep(0)
            return set(),set(tasks)
        with patch('chatgpt_relay.asyncio.wait',side_effect=fake_wait):
            status,result=await self.post('runtime/chatgpt-relay',self.body)
        self.assertEqual(status,409)
        self.assertEqual(result['error']['code'],'subscription_revoked')
        self.assertEqual(result['error']['phase'],'execution')
        self.assertEqual(timeouts,[1.0,2.0])
        self.assertTrue(cancelled.is_set())
        self.assertEqual(self.actions,['admit','check','check','release'])

    async def test_cancel_transport_error_does_not_mask_revocation_or_skip_release(self):
        async def relay(payload):
            self.revoked = True
            try:
                await asyncio.Event().wait()
            except asyncio.CancelledError:
                raise OSError('socket closed')
        self.bridge.chatgpt_relay = relay
        status, result = await self.post('runtime/chatgpt-relay', self.body)
        self.assertEqual(status, 409)
        self.assertEqual(result['error']['code'], 'subscription_revoked')
        self.assertEqual(self.actions, ['admit', 'check', 'release'])
    async def test_revision_change_post_completion_withholds_response_and_releases(self):
        original=self.rpc.call
        async def rpc(name,params):
            if name=='host_chatgpt_relay' and params['p_action']=='check':
                raise Failure('subscription_connection_changed',409)
            return await original(name,params)
        self.rpc.call=rpc
        async def relay(payload):
            return {'status':200,'json':{'choices':[{'message':{'content':'must-not-leak'}}]}}
        self.bridge.chatgpt_relay=relay
        status,result=await self.post('runtime/chatgpt-relay',self.body)
        self.assertEqual(status,409)
        self.assertEqual(result['error']['code'],'subscription_connection_changed')
        self.assertNotIn('must-not-leak',str(result))
        self.assertNotIn('complete',self.actions)
        self.assertEqual(self.actions[-1],'release')

    async def test_shared_host_read_pools_enrollment_and_credential_check(self):
        import hashlib
        from app import Bridge, PAYMENT_AUTHORITY_PROFILE
        from rpc import ENROLLMENTS
        digest=hashlib.sha256(base.TOKEN.encode()).hexdigest()
        logins=[]
        relay_calls=[]
        class SharedRelayRPC:
            host_reads=True
            async def call(self,name,params):
                logins.append([name])
                if name==ENROLLMENTS:
                    return [dict(computer=base.COMPUTER,incarnation=base.INC,digest=digest,owners=[OWNER])]
                if name=='agent_runtime_credential_check':
                    return ROW
                if name=='host_chatgpt_relay':
                    relay_calls.append(params['p_action'])
                    return dict(owner=OWNER,agent=AGENT,generation=1,invocation_id=KEY,device_service_id=KEY,
                                connection_id=KEY,relay_revision=7,chatgpt_google_revision=3,
                                model='trusted-model',effort='high',expires_at=1794787260000)
                raise AssertionError(f'unexpected rpc {name}')
            async def host_read(self,name,admit):
                login=[ENROLLMENTS]
                logins.append(login)
                host,params=admit([dict(computer=base.COMPUTER,incarnation=base.INC,digest=digest,owners=[OWNER])])
                login.append(name)
                if name=='agent_runtime_credential_check':
                    return host,ROW
                raise AssertionError(f'unexpected host_read {name}')
        rpc=SharedRelayRPC()
        bridge=Bridge(rpc,[],dynamic=True,chatgpt_relay=self.bridge.chatgpt_relay)
        profiled={**self.headers,'x-atum-host-profile':PAYMENT_AUTHORITY_PROFILE}
        status,result=await bridge.handle('/v1/runtime/chatgpt-relay',profiled,self.body)
        self.assertEqual(status,200)
        self.assertEqual(result['data']['connection_id'],KEY)
        self.assertEqual(relay_calls,['admit','check','complete'])
        # Admission combined enrollments + credential check into one shared checkout.
        self.assertEqual(logins[0],[ENROLLMENTS,'agent_runtime_credential_check'])
        self.assertEqual(logins[1],['host_chatgpt_relay'])
        # Missing runtime credential fails 401 before credential check runs.
        logins.clear()
        no_cred={k:v for k,v in profiled.items() if k!='x-atum-runtime-credential'}
        st_no_cred,err_no_cred=await bridge.handle('/v1/runtime/chatgpt-relay',no_cred,self.body)
        self.assertEqual((st_no_cred,err_no_cred['error']['code']),(401,'credential_denied'))
        self.assertEqual(logins,[[ENROLLMENTS]])
        # Unauthenticated probe fails 401/403 before body validation on shared path too.
        logins.clear()
        no_auth={k:v for k,v in profiled.items() if k!='authorization'}
        st_no_auth,err_no_auth=await bridge.handle('/v1/runtime/chatgpt-relay',no_auth,None)
        self.assertIn(st_no_auth,(401,403))
        self.assertFalse(err_no_auth['error']['code'].startswith('subscription_'))
        self.assertEqual(logins,[[ENROLLMENTS]])


class ControllerTransportTests(unittest.IsolatedAsyncioTestCase):
    async def test_real_unix_framing(self):
        import json
        import struct
        import tempfile
        from chatgpt_relay import ControllerRelay
        with tempfile.TemporaryDirectory(prefix='atum-relay-') as directory:
            path=directory+'/relay.sock'
            received=[]
            async def serve(reader,writer):
                size=struct.unpack('!I',await reader.readexactly(4))[0]
                received.append(json.loads(await reader.readexactly(size)))
                data=json.dumps({'status':200,'json':{'choices':[{'message':{'content':'y'*700_000}}]}}).encode()
                writer.write(struct.pack('!I',len(data))+data);await writer.drain()
                writer.close();await writer.wait_closed()
            server=await asyncio.start_unix_server(serve,path)
            async with server:
                fixture=RelayTests()
                fixture.setUp()
                fixture.bridge.chatgpt_relay=ControllerRelay({'socket_path':path})
                fixture.body['request']['messages']=['x'*900_000]
                status,result=await fixture.post('runtime/chatgpt-relay',fixture.body)
            self.assertEqual(status,200)
            self.assertEqual(result['data']['response']['choices'][0]['message']['content'],'y'*700_000)
            self.assertEqual(received[0]['request']['messages'],['x'*900_000])

class PeerDenialTests(unittest.IsolatedAsyncioTestCase):
    async def test_wrong_peer_uid_sends_no_bytes_and_close_error_preserves_failure(self):
        import os
        import socket
        import struct
        from unittest.mock import AsyncMock, Mock, patch
        from chatgpt_relay import ControllerRelay
        peer=Mock()
        peer.getsockopt.return_value=struct.pack('3i',123,os.getuid()+1,123)
        writer=Mock()
        writer.get_extra_info.return_value=peer
        writer.wait_closed=AsyncMock(side_effect=OSError('close failed'))
        with patch('asyncio.open_unix_connection',AsyncMock(return_value=(Mock(),writer))), \
             patch('os.stat',return_value=Mock(st_mode=0o140600,st_uid=os.getuid())), \
             patch.object(socket,'SO_PEERCRED',17,create=True):
            with self.assertRaises(Failure) as error:
                await ControllerRelay({'socket_path':'/tmp/relay.sock'})({'request':{}})
        self.assertEqual(error.exception.code,'subscription_relay_unavailable')
        writer.write.assert_not_called()

    async def test_pinned_uid_is_independent_of_socket_owner(self):
        import socket
        import struct
        from unittest.mock import Mock, patch
        from chatgpt_relay import ControllerRelay
        writer=Mock()
        writer.get_extra_info.return_value.getsockopt.return_value=struct.pack('3i',123,1234,123)
        relay=ControllerRelay({'socket_path':'/private/relay.sock','expected_uid':1234})
        with patch('os.stat',side_effect=[Mock(st_mode=0o140600,st_uid=9999),Mock(st_mode=0o40700)]), \
             patch.object(socket,'SO_PEERCRED',17,create=True):
            relay.verify_peer(writer)
        relay.expected_uid=9999
        with patch('os.stat',side_effect=[Mock(st_mode=0o140600,st_uid=1234),Mock(st_mode=0o40700)]), \
             patch.object(socket,'SO_PEERCRED',17,create=True):
            with self.assertRaises(Failure): relay.verify_peer(writer)

    async def test_writable_parent_is_refused_before_writing(self):
        from unittest.mock import AsyncMock, Mock, patch
        from chatgpt_relay import ControllerRelay
        for mode in (0o40720,0o40702):
            with self.subTest(mode=mode):
                writer=Mock()
                writer.wait_closed=AsyncMock()
                with patch('asyncio.open_unix_connection',AsyncMock(return_value=(Mock(),writer))), \
                     patch('os.stat',side_effect=[Mock(st_mode=0o140600),Mock(st_mode=mode)]):
                    with self.assertRaises(Failure):
                        await ControllerRelay({'socket_path':'/private/relay.sock'})({'request':{}})
                writer.write.assert_not_called()

class FrameBoundTests(unittest.IsolatedAsyncioTestCase):
    async def test_exact_request_bound_and_one_byte_over(self):
        import json, struct
        from unittest.mock import AsyncMock, Mock, patch
        from chatgpt_relay import ControllerRelay
        relay=ControllerRelay({'socket_path':'/private/relay.sock'})
        payload={'x':''}
        payload['x']='x'*(MAX_RELAY_REQUEST_BYTES-len(json.dumps(payload,separators=(',',':')).encode()))
        reader=asyncio.StreamReader()
        reader.feed_data(struct.pack('!I',2)+b'{}')
        writer=Mock(drain=AsyncMock(),wait_closed=AsyncMock())
        with patch('asyncio.open_unix_connection',AsyncMock(return_value=(reader,writer))), patch.object(relay,'verify_peer'):
            self.assertEqual(await relay(payload),{})
            writer.write.reset_mock()
            payload['x']+='x'
            with self.assertRaises(Failure) as caught: await relay(payload)
            self.assertEqual(caught.exception.code,'subscription_request_too_large')
            self.assertEqual(caught.exception.phase,'admission')
            writer.write.assert_not_called()

    async def test_response_one_byte_over_refused_before_buffering(self):
        import struct
        from unittest.mock import AsyncMock, Mock, patch
        from chatgpt_relay import ControllerRelay
        relay=ControllerRelay({'socket_path':'/private/relay.sock'})
        reader=asyncio.StreamReader()
        reader.feed_data(struct.pack('!I',MAX_RELAY_RESPONSE_BYTES+1))
        writer=Mock(drain=AsyncMock(),wait_closed=AsyncMock())
        with patch('asyncio.open_unix_connection',AsyncMock(return_value=(reader,writer))), patch.object(relay,'verify_peer'):
            with self.assertRaises(Failure) as caught: await relay({})
            self.assertEqual(caught.exception.code,'subscription_response_too_large')
            self.assertEqual(caught.exception.phase,'execution')

class HttpBodyBoundTests(unittest.IsolatedAsyncioTestCase):
    async def test_http_bound_and_size_refusal(self):
        import httpx, json
        from app import create_app
        fixture=RelayTests()
        fixture.setUp()
        async with httpx.AsyncClient(transport=httpx.ASGITransport(app=create_app(fixture.bridge)),base_url='http://bridge') as client:
            fixture.body['request']['messages']=['x'*900_000]
            response=await client.post('/v1/runtime/chatgpt-relay',headers=fixture.headers,json=fixture.body)
            self.assertEqual(response.status_code,200)
            # One byte above the shared body/frame buffering constraint.
            raw=json.dumps(fixture.body,separators=(',',':')).encode()
            fixture.body['request']['messages'][0]+='x'*(MAX_RELAY_REQUEST_BYTES+1-len(raw))
            raw=json.dumps(fixture.body,separators=(',',':')).encode()
            self.assertEqual(len(raw),MAX_RELAY_REQUEST_BYTES+1)
            response=await client.post('/v1/runtime/chatgpt-relay',headers={**fixture.headers,'content-type':'application/json'},content=raw)
            self.assertEqual(response.status_code,413)
            self.assertEqual(response.json()['error'],{'kind':'refused','code':'subscription_request_too_large','retryable':False,'phase':'admission'})
        self.assertEqual(len(fixture.calls),1)

if __name__=='__main__': unittest.main()
