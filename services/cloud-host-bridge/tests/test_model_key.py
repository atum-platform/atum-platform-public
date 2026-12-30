import asyncio
import json
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch
sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
import test_http as base
from test_http import OWNER, AGENT, COMPUTER, INC, ROW, FOREIGN


class FreeMintConfigTests(unittest.TestCase):
    def test_free_mint_requires_its_own_config(self):
        from main import application

        opencode = {'url': 'https://shell.invalid/api/connections/opencode-go/mint'}
        free = {'url': 'https://free-shell.invalid/api/connections/openrouter-free/mint'}
        with tempfile.TemporaryDirectory() as directory:
            config = Path(directory) / 'bridge.json'
            with patch.dict('os.environ', {'ATUM_HOST_BRIDGE_CONFIG': str(config), 'DATABASE_URL': 'unused'}), \
                 patch('main.create_app', side_effect=lambda bridge: bridge), \
                 patch('main.SQLRPC', side_effect=lambda dsn, **kwargs: (dsn, kwargs)), \
                 patch('token_pull.ShellTokenReader', side_effect=lambda value: value):
                config.write_text(json.dumps({'shell_opencode_mint': opencode}))
                bridge = application()
                self.assertEqual(bridge.opencode_read, opencode)
                self.assertIsNone(bridge.openrouter_free_read)

                config.write_text(json.dumps({'shell_opencode_mint': opencode, 'shell_openrouter_free_mint': free}))
                bridge = application()
                self.assertEqual(bridge.opencode_read, opencode)
                self.assertEqual(bridge.openrouter_free_read, free)


class ModelKeyTests(unittest.IsolatedAsyncioTestCase):
    setUp = base.Tests.setUp
    post = base.Tests.post
    async def test_fenced_pull(self):
        calls=[]
        original=self.rpc.call
        async def rpc(name, params):
            if name == 'host_model_key_check': return True
            return await original(name,params)
        self.rpc.call=rpc
        async def reader(headers,binding):
            calls.append(binding)
            return {'api_key':'synthetic-only','key_hash':'a'*64}
        self.bridge.model_read=reader
        body={k:ROW[k] for k in ('owner','agent','generation','computer','incarnation')}
        status,result=await self.post('runtime/model-key',body)
        self.assertEqual(status,200)
        self.assertEqual(len(calls),1)
        for field,value in [('owner',FOREIGN),('generation',0),('computer',FOREIGN),('incarnation',FOREIGN)]:
            status,result=await self.post('runtime/model-key',{**body,field:value})
            self.assertEqual(status,403)
            self.assertNotIn('synthetic-only',str(result))
        for desired in ('draining','stopped'):
            self.rpc.rows=[dict(ROW,desired=desired)]
            status,_=await self.post('runtime/model-key',body)
            self.assertEqual(status,403)
        self.rpc.rows=[ROW]
        async def stale(headers,binding):
            self.rpc.rows=[dict(ROW,generation=2)]
            return {'api_key':'synthetic-only'}
        self.bridge.model_read=stale
        status,result=await self.post('runtime/model-key',body)
        self.assertEqual(status,403)
        self.assertNotIn('synthetic-only',str(result))

    async def test_video_purpose_and_serialized_refusal_fixture(self):
        import json
        from errors import Failure
        fixture=json.loads((Path(__file__).parent/'fixtures/video-consent-0507.json').read_text())
        original=self.rpc.call
        async def rpc(name,params):
            if name=='host_model_key_check': return True
            return await original(name,params)
        self.rpc.call=rpc
        for case in fixture['cases'][2:]:
            body={**case['request'],**{k:ROW[k] for k in ('owner','agent','computer','incarnation')}}
            self.rpc.rows=[dict(ROW,**{k:v for k,v in body.items() if k!='purpose'})]
            async def reader(headers,binding):
                self.assertEqual(binding,body)
                if case['status']==403: raise Failure('video_consent_required',403)
                return case['response']['data']
            self.bridge.model_read=reader
            status,result=await self.post('runtime/model-key',body)
            self.assertEqual((status,result),(case['status'],case['response']))
        for purpose in ('chat',None,'other'):
            self.assertEqual((await self.post('runtime/model-key',{**body,'purpose':purpose}))[0],400)

    async def test_consent_selection_refusal_fixture(self):
        import json
        from errors import sql_failure
        fixture=json.loads((Path(__file__).parent/'fixtures/video-consent-0507.json').read_text())
        case=fixture['cases'][1]
        original=self.rpc.call
        async def rpc(name,params):
            if name=='host_model_selection': raise sql_failure('42501','video_consent_required')
            return await original(name,params)
        self.rpc.call=rpc
        status,result=await self.post('runtime/model-selection',{**case['request'],**{k:ROW[k] for k in ('owner','agent')}})
        self.assertEqual((status,result),(case['status'],case['response']))


class ReaderFailureRecheckTests(unittest.IsolatedAsyncioTestCase):
    """S1 (2026-12-12): a reader failure still re-reads the live binding. A changed or
    affirmatively denied binding answers binding_denied; an unchanged binding, or an
    unavailable recheck authority, answers exactly as before (503 authority_unavailable)."""
    setUp = base.Tests.setUp
    post = base.Tests.post
    BODY = {k: ROW[k] for k in ('owner', 'agent', 'generation', 'computer', 'incarnation')}
    UNAVAILABLE = {'kind': 'unavailable', 'code': 'authority_unavailable', 'retryable': True}
    DENIED = {'kind': 'refused', 'code': 'binding_denied', 'retryable': False}
    ROUTES = (('runtime/model-key', 'model_read', {}), ('runtime/model-key', 'model_read', {'purpose': 'video'}),
              ('runtime/account/mint', 'token_read', {}), ('runtime/account/opencode-go/mint', 'opencode_read', {}),
              ('runtime/account/openrouter-free/mint', 'openrouter_free_read', {}))

    def allow_key_check(self, verdict=lambda: True):
        original = self.rpc.call
        async def rpc(name, params):
            if name == 'host_model_key_check':
                return verdict()
            return await original(name, params)
        self.rpc.call = rpc

    async def attempt(self, route, attr, extra, during):
        from errors import Failure
        calls = []
        async def reader(headers, binding):
            calls.append(binding)
            during()
            raise Failure('authority_unavailable', 503)
        setattr(self.bridge, attr, reader)
        status, result = await self.post(route, {**self.BODY, **extra})
        self.assertEqual(len(calls), 1)
        return status, result['error']

    async def test_unchanged_binding_keeps_todays_unavailable_shape(self):
        for route, attr, extra in self.ROUTES:
            with self.subTest(route=route, extra=extra):
                self.setUp(); self.allow_key_check()
                self.assertEqual(await self.attempt(route, attr, extra, lambda: None), (503, self.UNAVAILABLE))

    async def test_changed_binding_on_reader_failure_is_denied(self):
        changes = ({'generation': 2}, {'desired': 'stopped'}, {'incarnation': FOREIGN})
        for route, attr, extra in self.ROUTES:
            for change in changes:
                with self.subTest(route=route, extra=extra, change=change):
                    self.setUp(); self.allow_key_check()
                    def during(change=change): self.rpc.rows = [dict(ROW, **change)]
                    self.assertEqual(await self.attempt(route, attr, extra, during), (403, self.DENIED))

    async def test_model_routes_deny_draining_or_inactive_binding_on_reader_failure(self):
        for route, attr, extra in self.ROUTES:
            if attr not in ('model_read', 'openrouter_free_read'):
                continue
            for change in ({'desired': 'draining'}, {'state': 'moving'}):
                with self.subTest(route=route, extra=extra, change=change):
                    self.setUp(); self.allow_key_check()
                    def during(change=change): self.rpc.rows = [dict(ROW, **change)]
                    self.assertEqual(await self.attempt(route, attr, extra, during), (403, self.DENIED))

    async def test_affirmative_key_check_denial_on_reader_failure_is_denied(self):
        for route, attr, extra in self.ROUTES:
            if attr not in ('model_read', 'openrouter_free_read'):
                continue
            with self.subTest(route=route, extra=extra):
                self.setUp()
                verdicts = iter([True, False])
                self.allow_key_check(lambda: next(verdicts))
                self.assertEqual(await self.attempt(route, attr, extra, lambda: None), (403, self.DENIED))

    async def test_host_revoked_during_failed_read_remains_host_denied(self):
        from errors import sql_failure
        expected = {'kind': 'refused', 'code': 'host_denied', 'retryable': False}
        for route, attr, extra in self.ROUTES:
            with self.subTest(route=route, extra=extra):
                self.setUp()
                self.allow_key_check()
                def revoke():
                    self.rpc.failure = sql_failure('P0001', 'runtime_host_denied')
                self.assertEqual(await self.attempt(route, attr, extra, revoke), (403, expected))

    async def test_unavailable_recheck_authority_is_not_reported_as_denial(self):
        from errors import Failure
        for failure in (Failure('authority_unavailable', 503), RuntimeError('synthetic snapshot outage'), None):
            for route, attr, extra in self.ROUTES:
                with self.subTest(route=route, extra=extra, failure=failure):
                    self.setUp(); self.allow_key_check()
                    def during(failure=failure):
                        if failure is None:
                            self.rpc.rows = None  # malformed snapshot: not an affirmative answer
                        else:
                            self.rpc.failure = failure
                    self.assertEqual(await self.attempt(route, attr, extra, during), (503, self.UNAVAILABLE))

    async def test_malformed_model_recheck_is_not_an_affirmative_denial(self):
        for route, attr, extra in self.ROUTES:
            if attr not in ('model_read', 'openrouter_free_read'):
                continue
            for unknown in (None, 0, 'false', {}):
                with self.subTest(route=route, extra=extra, unknown=unknown):
                    self.setUp()
                    verdicts = iter([True, unknown])
                    self.allow_key_check(lambda: next(verdicts))
                    self.assertEqual(await self.attempt(route, attr, extra, lambda: None), (503, self.UNAVAILABLE))

    async def test_reader_refusal_shape_preserved_when_binding_unchanged(self):
        from errors import Failure
        self.allow_key_check()
        async def reader(headers, binding):
            raise Failure('video_consent_required', 403)
        self.bridge.model_read = reader
        status, result = await self.post('runtime/model-key', {**self.BODY, 'purpose': 'video'})
        self.assertEqual((status, result['error']),
                         (403, {'kind': 'refused', 'code': 'video_consent_required', 'retryable': False}))
        async def changing(headers, binding):
            self.rpc.rows = [dict(ROW, generation=2)]
            raise Failure('video_consent_required', 403)
        self.bridge.model_read = changing
        status, result = await self.post('runtime/model-key', {**self.BODY, 'purpose': 'video'})
        self.assertEqual((status, result['error']), (403, self.DENIED))
