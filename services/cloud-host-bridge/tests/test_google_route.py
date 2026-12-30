import unittest
import test_http as base
from test_http import ROW, FOREIGN
from google_route import GoogleRoute

class GoogleRouteTests(unittest.IsolatedAsyncioTestCase):
    setUp = base.Tests.setUp
    post = base.Tests.post

    async def test_platform_policy_and_binding(self):
        self.bridge.google_route = GoogleRoute(dict(url='http://127.0.0.1:18793/v1',
            revision='s2-test-1', certified_images=['pinned']))
        original = self.rpc.call
        async def rpc(name, params):
            if name == 'host_google_route':
                self.assertEqual(params['p_image'], 'pinned')
                self.assertEqual(params['p_route_digest'], self.bridge.google_route.digest)
                return True
            return await original(name, params)
        self.rpc.call = rpc
        body = {k:ROW[k] for k in ('owner','agent','generation','computer','incarnation')}
        for action in ('publish','check'):
            status, result = await self.post('runtime/google-route/'+action, body)
            self.assertEqual(status,200)
            self.assertEqual(result['data']['model'],'openai/gpt-6-luna')
            self.assertEqual(result['data']['providers'],['atum_nguyet_thuc_zdr'])
        for changed in ({'generation':0},{'owner':FOREIGN},{'computer':FOREIGN},{'model':'client-authority'}):
            self.assertIn((await self.post('runtime/google-route/publish',{**body,**changed}))[0],(400,403))
        self.rpc.rows=[dict(ROW,image='uncertified')]
        self.assertEqual((await self.post('runtime/google-route/check',body))[0],403)

    async def test_missing_certification_refuses(self):
        self.assertEqual((await self.post('runtime/google-route/publish',{}))[0],503)

    async def test_selection_uses_host_authority_and_current_generation(self):
        original = self.rpc.call
        async def rpc(name, params):
            if name == 'host_model_selection':
                self.assertEqual(params['p_computer'],ROW['computer'])
                return {'provider':'openai-codex','model':'saved-model','effort':'high'}
            return await original(name,params)
        self.rpc.call = rpc
        body = {k:ROW[k] for k in ('owner','agent','generation')}
        status, result = await self.post('runtime/model-selection',body)
        self.assertEqual(status,200)
        self.assertEqual(result['data']['model'],'saved-model')
        self.assertEqual((await self.post('runtime/model-selection',{**body,'owner':FOREIGN}))[0],403)

    async def test_selection_preserves_subscription_fallback_marker(self):
        selection = {'provider': 'openrouter', 'model': 'nguyet-thuc', 'effort': 'medium',
                     'subscription_fallback': {'plan': 'opencode_go', 'reason': 'unavailable',
                                               'servedBy': 'nguyet-thuc'}}
        original = self.rpc.call
        async def rpc(name, params):
            if name == 'host_model_selection':
                return selection
            return await original(name, params)
        self.rpc.call = rpc
        body = {k: ROW[k] for k in ('owner', 'agent', 'generation')}
        status, result = await self.post('runtime/model-selection', body)
        self.assertEqual(status, 200)
        self.assertEqual(result['data'], selection)

    async def test_media_intent_and_policy_round_trip(self):
        import json
        from pathlib import Path
        policy = json.loads((Path(__file__).resolve().parents[2] / 'gateway/managed-media-policy.json').read_text())
        policy.pop('protectedRouting', None)
        policy['policyVersion'] = '2026-11-17.1'
        original = self.rpc.call
        async def rpc(name, params):
            if name == 'host_model_selection':
                self.assertEqual(params['p_media'], 'image')
                return {'provider': 'openrouter', 'model': 'image', 'mediaPolicy': policy,
                        'mediaModels': policy['mediaModels'], **{key: policy['models'][0][key]
                            for key in ('providerModel', 'inputModalities', 'outputModalities')}}
            return await original(name, params)
        self.rpc.call = rpc
        body = {k: ROW[k] for k in ('owner', 'agent', 'generation')}
        status, result = await self.post('runtime/model-selection', {**body, 'media': 'image'})
        self.assertEqual(status, 200)
        self.assertEqual(result['data']['mediaPolicy'], policy)
        for media in ('', 'caller/model', 'video-generate', None):
            self.assertEqual((await self.post('runtime/model-selection', {**body, 'media': media}))[0], 400)

    async def test_media_selection_matches_the_app_seam_fixture(self):
        # Byte copy of atum-app b9d045e4c4 packages/cloud-sandbox/host/fixtures/media-model-selection.json.
        # The host requires exactly this 200 shape before it pulls the owner key.
        import json
        from pathlib import Path
        tests = Path(__file__).resolve().parent
        fixture = json.loads((tests / 'fixtures/media-model-selection-app-b9d045e4c4.json').read_text())
        # Retain 0505 wire compatibility independently of the current policy revision.
        policy = fixture['cases'][0]['response']['data']['mediaPolicy']
        self.assertEqual(fixture['path'], '/v1/runtime/model-selection')
        self.assertEqual({case['request']['media'] for case in fixture['cases']}, {'image', 'video'})
        def selection(media):
            # The same object 0505's seven-argument host_model_selection builds from its policy.
            model = next(row for row in policy['models'] if row['alias'] == policy['mediaModels'][media])
            return {'provider': 'openrouter', 'model': model['alias'], 'providerModel': model['providerModel'],
                    'inputModalities': model['inputModalities'], 'outputModalities': model['outputModalities'],
                    'mediaModels': policy['mediaModels'], 'mediaPolicy': policy}
        original = self.rpc.call
        async def rpc(name, params):
            if name == 'host_model_selection':
                return selection(params['p_media'])
            return await original(name, params)
        self.rpc.call = rpc
        for case in fixture['cases']:
            self.assertEqual(set(case['request']), {'owner', 'agent', 'generation', 'media'})
            body = {**{k: ROW[k] for k in ('owner', 'agent', 'generation')}, 'media': case['request']['media']}
            status, result = await self.post('runtime/model-selection', body)
            self.assertEqual(status, 200)
            self.assertEqual(result, case['response'])

    async def test_video_generation_current_policy_fixture(self):
        import copy
        import json
        from pathlib import Path
        tests = Path(__file__).resolve().parent
        fixture = json.loads((tests / 'fixtures/video-consent-0507.json').read_text())
        policy = json.loads((tests.parents[1] / 'gateway/managed-media-policy.json').read_text())
        case = fixture['cases'][0]
        # Retain the pinned video-key fixture bytes across the 0508 renumbering.
        policy = case['response']['data']['mediaPolicy']
        original = self.rpc.call
        model = next(row for row in policy['models'] if row['alias'] == policy['mediaModels']['video_generate'])
        selection = {'provider': 'openrouter', 'model': model['alias'], 'keyPurpose':'video', 'mediaPolicy': policy,
                     'mediaModels': policy['mediaModels'], **{k: model[k] for k in
                     ('providerModel', 'inputModalities', 'outputModalities')}}
        async def rpc(name, params):
            if name == 'host_model_selection':
                self.assertEqual(params['p_media'], 'video_generate')
                return selection
            return await original(name, params)
        self.rpc.call = rpc
        body = {**{k: ROW[k] for k in ('owner', 'agent', 'generation')}, 'media': 'video_generate'}
        status, result = await self.post('runtime/model-selection', body)
        self.assertEqual(status, 200)
        self.assertEqual(result, case['response'])
        for field, value in (('keyPurpose', 'chat'), ('outputModalities', ['text']), ('providerModel', 'caller/model'),
                             ('inputModalities', ['video'])):
            with self.subTest(field=field):
                selection = copy.deepcopy(case['response']['data'])
                selection[field] = value
                selection['mediaPolicy']['models'][-1][field] = value
                self.assertEqual((await self.post('runtime/model-selection', body))[0], 503)
        selection = copy.deepcopy(case['response']['data'])
        del selection['mediaPolicy']['mediaModels']['video_generate']
        self.assertEqual((await self.post('runtime/model-selection', body))[0], 503)

    async def test_0506_fixture_requires_video_key_purpose(self):
        import copy
        import json
        from pathlib import Path
        fixtures = Path(__file__).parent / 'fixtures'
        legacy = json.loads((fixtures / 'media-model-selection-video-generate-0506.json').read_text())
        current = json.loads((fixtures / 'video-consent-0507.json').read_text())
        case = legacy['cases'][0]
        selection = copy.deepcopy(case['response']['data'])
        body = {**{key: ROW[key] for key in ('owner', 'agent', 'generation')},
                'media': case['request']['media']}
        original = self.rpc.call
        async def rpc(name, params):
            if name == 'host_model_selection':
                return selection
            return await original(name, params)
        self.rpc.call = rpc
        self.assertEqual((await self.post('runtime/model-selection', body))[0], 503)
        selection['keyPurpose'] = 'video'
        status, response = await self.post('runtime/model-selection', body)
        self.assertEqual(status, 200)
        self.assertEqual(response, current['cases'][0]['response'])

    async def test_media_admission_states_fail_closed(self):
        from errors import Failure
        body = {k: ROW[k] for k in ('owner', 'agent', 'generation')}
        original = self.rpc.call
        # Loading/error, empty and partial authority must never grant media.
        for failure in (TimeoutError(), Failure('authority_unavailable', 503),
                        Failure('media_protected_refused', 403)):
            async def rpc(name, params):
                if name == 'host_model_selection': raise failure
                return await original(name, params)
            self.rpc.call = rpc
            self.assertIn((await self.post('runtime/model-selection', {**body, 'media': 'image'}))[0], (403, 503))
            self.assertIn((await self.post('runtime/model-selection', {**body, 'media': 'video_generate'}))[0], (403, 503))

        for result in (None, {}, {'provider': 'openrouter', 'model': 'image'}):
            async def rpc(name, params):
                if name == 'host_model_selection': return result
                return await original(name, params)
            self.rpc.call = rpc
            self.assertEqual((await self.post('runtime/model-selection', {**body, 'media': 'image'}))[0], 503)

    async def test_protected_media_fixture_and_exact_routing(self):
        import copy
        import json
        from pathlib import Path
        original = self.rpc.call
        for migration in ('0507', '0509'):
            fixture = json.loads((Path(__file__).parent / f'fixtures/media-model-selection-protected-{migration}.json').read_text())
            selection = None
            async def rpc(name, params):
                if name == 'host_model_selection':
                    if selection is None:
                        from errors import sql_failure
                        raise sql_failure('42501', case['response']['error']['code'], media_selection=True)
                    return selection
                return await original(name, params)
            self.rpc.call = rpc
            for case in fixture['cases']:
                selection = case['response'].get('data')
                body = {**{k: ROW[k] for k in ('owner', 'agent', 'generation')}, 'media': case['request']['media']}
                status, result = await self.post('runtime/model-selection', body)
                self.assertEqual(status, case['status'])
                self.assertEqual(result, case['response'])
                if status == 200:
                    valid = copy.deepcopy(selection)
                    for field, value in [('zdr', False), ('data_collection', 'allow'),
                                         ('allow_fallbacks', not valid['providerRouting']['allow_fallbacks']), ('only', ['google-ai-studio']),
                                         ('only', []), ('only', ['google-vertex']), ('only', ['google-vertex/global/flex']),
                                         ('only', ['google-vertex/us']), ('only', ['google-vertex/global', 'google-vertex/us', 'google-ai-studio']),
                                         ('allow_fallbacks', 1), ('extra', True), ('zdr', 1)]:
                        selection = copy.deepcopy(valid)
                        selection['providerRouting'][field] = value
                        self.assertEqual((await self.post('runtime/model-selection', body))[0], 503)
                    for field in ('providerRouting', 'protected', 'google_latched'):
                        selection = copy.deepcopy(valid)
                        del selection[field]
                        self.assertEqual((await self.post('runtime/model-selection', body))[0], 503)
                    selection = copy.deepcopy(valid)
                    for field in ('providerRouting', 'protected', 'google_latched'):
                        del selection[field]
                    self.assertEqual((await self.post('runtime/model-selection', body))[0], 503)
                    selection = copy.deepcopy(valid)
                    selection['mediaPolicy']['protectedRouting']['image'] = ['caller/provider']
                    selection['providerRouting']['only'] = ['caller/provider']
                    self.assertEqual((await self.post('runtime/model-selection', body))[0], 503)
                    for version in ('2026-11-17.999', '2026-11-17.2' if valid['mediaPolicy']['policyVersion'] == '2026-11-17.3' else '2026-11-17.3'):
                        selection = copy.deepcopy(valid)
                        selection['mediaPolicy']['policyVersion'] = version
                        self.assertEqual((await self.post('runtime/model-selection', body))[0], 503)
        from errors import sql_failure
        self.assertEqual(sql_failure('42501', 'google_route_unavailable', media_selection=True).code, 'google_route_unavailable')

    async def test_native_protected_media_shape_is_accepted_and_tamper_refused(self):
        """0511 native selections carry native_protected + ZDR routing without a provider pin."""
        import copy
        import json
        from pathlib import Path
        original = self.rpc.call
        fixture = json.loads((Path(__file__).parent / 'fixtures/media-model-selection-protected-0509.json').read_text())
        selection = None
        async def rpc(name, params):
            if name == 'host_model_selection':
                return selection
            return await original(name, params)
        self.rpc.call = rpc
        checked = 0
        for case in fixture['cases']:
            if case['status'] != 200 or case['request']['media'] not in ('image', 'video'):
                continue
            native = copy.deepcopy(case['response']['data'])
            native.pop('protected', None)
            native['native_protected'] = True
            native['google_latched'] = True
            native['providerRouting'] = {'zdr': True, 'data_collection': 'deny'}
            body = {**{k: ROW[k] for k in ('owner', 'agent', 'generation')}, 'media': case['request']['media']}
            selection = native
            status, result = await self.post('runtime/model-selection', body)
            self.assertEqual(status, 200)
            self.assertEqual(result['data'], native)
            checked += 1
            tampered = []
            for key, value in (('providerRouting', {'zdr': True, 'data_collection': 'allow'}),
                               ('providerRouting', {'zdr': False, 'data_collection': 'deny'}),
                               ('providerRouting', {'zdr': 1, 'data_collection': 'deny'}),
                               ('protected', True), ('google_latched', False)):
                bad = copy.deepcopy(native)
                bad[key] = value
                tampered.append(bad)
            bad = copy.deepcopy(native)
            del bad['google_latched']
            tampered.append(bad)
            bad = copy.deepcopy(native)
            bad['providerModel'] = 'caller/model'
            for row in bad['mediaPolicy']['models']:
                if row['alias'] == bad['model']:
                    row['providerModel'] = 'caller/model'
            tampered.append(bad)
            for bad in tampered:
                selection = bad
                self.assertEqual((await self.post('runtime/model-selection', body))[0], 503)
        self.assertGreaterEqual(checked, 1)

    async def test_chat_google_route_failure_preserves_wire_behavior(self):
        from errors import sql_failure
        original = self.rpc.call
        async def rpc(name, params):
            if name == 'host_model_selection':
                raise sql_failure('42501', 'google_route_unavailable',
                                  media_selection='p_media' in params)
            return await original(name, params)
        self.rpc.call = rpc
        body = {k: ROW[k] for k in ('owner', 'agent', 'generation')}
        status, result = await self.post('runtime/model-selection', body)
        self.assertEqual(status, 503)
        self.assertEqual(result['error'], {'kind': 'unavailable',
            'code': 'authority_unavailable', 'retryable': True})
        status, result = await self.post('runtime/model-selection', {**body, 'media': 'image'})
        self.assertEqual(status, 403)
        self.assertEqual(result['error'], {'kind': 'refused',
            'code': 'google_route_unavailable', 'retryable': False})

    async def test_authoritative_native_chat_refuses_mixed_authority(self):
        selection = {'provider': 'openrouter', 'model': 'sonnet', 'native_protected': True,
                     'google_latched': True, 'providerRouting': {'zdr': True, 'data_collection': 'deny'}}
        original = self.rpc.call
        current = selection
        async def rpc(name, params):
            if name == 'host_model_selection':
                return current
            if name == 'host_google_route':
                self.fail('native selection must not publish a witness')
            return await original(name, params)
        self.rpc.call = rpc
        body = {k: ROW[k] for k in ('owner', 'agent', 'generation')}
        status, result = await self.post('runtime/model-selection', body)
        self.assertEqual(status, 200)
        self.assertEqual(result['data'], selection)
        for patch in ({'provider': 'openai-codex'}, {'google_latched': False},
                      {'providerRouting': {'zdr': 1, 'data_collection': 'deny'}},
                      {'google_witness_refresh': False}, {'chatgpt_relay': {}},
                      {'subscription_fallback': {}}, {'protected': True}):
            current = {**selection, **patch}
            self.assertEqual((await self.post('runtime/model-selection', body))[0], 503)
        current = selection
        self.assertEqual((await self.post('runtime/model-selection', {**body, 'owner': FOREIGN}))[0], 403)
