import json
from pathlib import Path
import unittest
import test_http as base
from test_http import ROW

class NativeMacTests(unittest.IsolatedAsyncioTestCase):
    setUp = base.Tests.setUp
    post = base.Tests.post

    async def test_contract_fixtures(self):
        original = self.rpc.call
        from rpc import RPC_NAMES
        self.assertTrue({'host_native_mac_list','host_native_mac_publish_key'} <= RPC_NAMES)
        for path in sorted((Path(__file__).parent/'fixtures').glob('native-mac-*.json')):
            case = json.loads(path.read_text())
            with self.subTest(path=path.name):
                async def rpc(name, params):
                    if name.startswith('host_native_mac_'):
                        self.assertEqual(params['p_owner'], ROW['owner'])
                        self.assertEqual(params['p_agent'], ROW['agent'])
                        self.assertEqual(params['p_generation'], ROW['generation'])
                        return case['result']
                    return await original(name, params)
                self.rpc.call = rpc
                status, response = await self.post(case['path'][4:],case['body'])
                self.assertEqual(status,case['status'],response)
                if status == 200: self.assertEqual(response['data'],case['result'])

    async def test_recheck_and_fail_closed(self):
        case=json.loads((Path(__file__).parent/'fixtures/native-mac-list-positive.json').read_text())
        original=self.rpc.call
        async def race(name,params):
            if name == 'host_native_mac_list':
                self.rpc.rows=[dict(ROW,generation=2)]
                return case['result']
            return await original(name,params)
        self.rpc.call=race
        self.assertEqual((await self.post('native-mac/list',case['body']))[0],403)
        self.rpc.rows=[ROW]
        for bad in (None,{}, {'deviceServices':[{}]}, {'deviceServices':None}):
            async def malformed(name,params):
                if name == 'host_native_mac_list': return bad
                return await original(name,params)
            self.rpc.call=malformed
            self.assertEqual((await self.post('native-mac/list',case['body']))[0],503)
        for body in ({**case['body'],'agentId':ROW['agent']},{**case['body'],'generation':True}):
            self.assertEqual((await self.post('native-mac/list',body))[0],400)

    def test_ed25519_real_wire_bytes(self):
        import base64
        from native_mac import public_key
        case=json.loads((Path(__file__).parent/'fixtures/native-mac-publish-positive.json').read_text())
        key=case['body']['publicKey']
        self.assertIn(key, (Path(__file__).resolve().parents[3]/'supabase/tests/0514_native_mac_bridge.test.sql').read_text())
        self.assertTrue(public_key(key))
        self.assertEqual(len(base64.b64decode(key[12:])),51)
        for bad in (None,[],key+'\n',key+' comment','ssh-ed25519 '+base64.b64encode(bytes(51)).decode(),
                    '-----BEGIN OPENSSH PRIVATE KEY-----'):
            self.assertFalse(public_key(bad))

    def test_scoped_sql_errors(self):
        from errors import sql_failure
        self.assertEqual(sql_failure('P0001','matrix_invalid',native_mac=True).status,400)
        self.assertEqual(sql_failure('PT409','matrix_conflict',native_mac=True).status,409)
        self.assertEqual(sql_failure('P0001','matrix_invalid').status,503)

    def test_sql_authorized_host_profiles(self):
        from copy import deepcopy
        from errors import Failure
        from native_mac import validate
        case = json.loads((Path(__file__).parent/'fixtures/native-mac-list-positive.json').read_text())
        for host in ('mac-0123456789abcdef0123456789abcdef.atumplatform.com',
                     'desk-0123456789abcdef0123456789abcdef.example.net'):
            result = deepcopy(case['result'])
            result['deviceServices'][0]['nativeSsh']['host'] = host
            self.assertEqual(validate(result, case['body'], False), result)
        for host in ('ssh://mac-label.atumplatform.com', 'mac-label.atumplatform.com.',
                     '-mac-label.example.net', 'mac-label.example.net\n',
                     'a'*64+'.example.net'):
            result = deepcopy(case['result'])
            result['deviceServices'][0]['nativeSsh']['host'] = host
            with self.subTest(host=host), self.assertRaises(Failure):
                validate(result, case['body'], False)

    async def test_relay_purpose_and_invalid_values(self):
        case=json.loads((Path(__file__).parent/'fixtures/native-mac-publish-positive.json').read_text())
        original=self.rpc.call
        calls=[]
        async def publish(name,params):
            if name=='host_native_mac_publish_key':
                calls.append(params)
                return case['result']
            return await original(name,params)
        self.rpc.call=publish
        self.assertEqual((await self.post('native-mac/publish-key',{**case['body'],'purpose':'relay'}))[0],200)
        self.assertEqual(calls[0]['p_purpose'],'relay')
        for purpose in (None,{},True,'other'):
            self.assertEqual((await self.post('native-mac/publish-key',{**case['body'],'purpose':purpose}))[0],400)

    async def test_exact_case_and_malformed_users_over_http(self):
        from copy import deepcopy
        case=json.loads((Path(__file__).parent/'fixtures/native-mac-list-positive.json').read_text())
        original=self.rpc.call
        result=deepcopy(case['result'])
        async def rpc(name,params):
            if name == 'host_native_mac_list': return result
            return await original(name,params)
        self.rpc.call=rpc
        for user in ('NM','Nm_01-test','A','_A','N'*32):
            result['deviceServices'][0]['nativeSsh']['user']=user
            status,response=await self.post('native-mac/list',case['body'])
            self.assertEqual(status,200,response)
            self.assertEqual(response['data'],result)
        for user in ('','1NM','-NM','NM ',' NM','NM\n','NM\r','NM\tX','NM\0','NM;id','NM@host','NM/foo','N.M','NÉ','ＮＭ','N'*33,None,42):
            result['deviceServices'][0]['nativeSsh']['user']=user
            with self.subTest(user=user):
                self.assertEqual((await self.post('native-mac/list',case['body']))[0],503)

    async def test_explicit_device_publication_binding(self):
        case=json.loads((Path(__file__).parent/'fixtures/native-mac-publish-positive.json').read_text())
        original=self.rpc.call
        async def rpc(name, params):
            if name == 'host_native_mac_publish_key':
                self.assertEqual(params['p_device'],case['body']['deviceServiceId'])
                self.assertEqual(params['p_epoch'],case['body']['enrollmentEpoch'])
                return case['result']
            return await original(name,params)
        self.rpc.call=rpc
        self.assertEqual((await self.post('native-mac/publish-key',case['body']))[0],200)
        for changed in ({'deviceServiceId':'foreign'}, {'enrollmentEpoch':True}, {'enrollmentEpoch':0}):
            self.assertEqual((await self.post('native-mac/publish-key',{**case['body'],**changed}))[0],400)
        legacy={k:v for k,v in case['body'].items() if k not in ('deviceServiceId','enrollmentEpoch')}
        self.assertEqual((await self.post('native-mac/publish-key',legacy))[0],400)

    async def test_apple_pim_scope_accepted_and_unknown_scopes_fail_closed(self):
        from copy import deepcopy
        from errors import Failure
        from native_mac import validate

        case = json.loads((Path(__file__).parent/'fixtures/native-mac-list-positive.json').read_text())
        original = self.rpc.call

        # 1. Additive 'apple_pim' alongside existing scopes with nativeSsh -> accepted (200).
        with_pim = deepcopy(case['result'])
        with_pim['deviceServices'][0]['scopes'] = ['terminal', 'files', 'computer', 'send_file', 'apple_pim']
        self.assertEqual(validate(with_pim, case['body'], False), with_pim)

        # 2. 'apple_pim' without nativeSsh (no terminal required when nativeSsh is absent) -> accepted (200).
        pim_only = deepcopy(case['result'])
        pim_only['deviceServices'][0].pop('nativeSsh', None)
        pim_only['deviceServices'][0]['scopes'] = ['apple_pim']
        self.assertEqual(validate(pim_only, case['body'], False), pim_only)

        # 3. 'apple_pim' with nativeSsh still requires 'terminal' in scopes -> 503 authority_unavailable.
        pim_ssh_no_terminal = deepcopy(case['result'])
        pim_ssh_no_terminal['deviceServices'][0]['scopes'] = ['files', 'apple_pim']
        with self.assertRaises(Failure) as ctx:
            validate(pim_ssh_no_terminal, case['body'], False)
        self.assertEqual((ctx.exception.code, ctx.exception.status), ('authority_unavailable', 503))

        # 4. Over HTTP: 'apple_pim' accepted, unknown scopes rejected with 503 authority_unavailable.
        current = [with_pim]
        async def rpc(name, params):
            if name == 'host_native_mac_list':
                return current[0]
            return await original(name, params)
        self.rpc.call = rpc

        for accepted in (with_pim, pim_only):
            current[0] = accepted
            status, response = await self.post('native-mac/list', case['body'])
            self.assertEqual(status, 200, response)
            self.assertEqual(response['data'], accepted)

        for bad_scopes in ([], ['apple_pim', 'apple_pim'], [['apple_pim']], ['terminal', 'unknown_scope'], ['apple_script'], ['osascript'], [''], [123], 'apple_pim'):
            bad = deepcopy(case['result'])
            bad['deviceServices'][0]['scopes'] = bad_scopes
            current[0] = bad
            with self.subTest(scopes=bad_scopes):
                status, response = await self.post('native-mac/list', case['body'])
                self.assertEqual(status, 503, response)
                self.assertEqual(response['error']['code'], 'authority_unavailable')
