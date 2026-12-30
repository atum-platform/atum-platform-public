import hashlib
import unittest
from app import Bridge, VERSION
from auth import Enrollment
from errors import Failure
from test_http import ROW, TOKEN, OWNER, FOREIGN, AGENT, COMPUTER, INC, FakeRPC


class DynamicTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.rpc = FakeRPC()
        self.rows = [dict(ROW)]
        self.account = {'googleConnected': False}
        self.digest = hashlib.sha256(TOKEN.encode()).hexdigest()
        original = self.rpc.call
        async def call(name, params):
            if name == 'agent_runtime_host_enrollments':
                return [dict(computer=COMPUTER, incarnation=INC, digest=self.digest,
                             owners=sorted({row['owner'] for row in self.rows}))]
            if name == 'agent_runtime_host_discovery':
                return {'owners': sorted({r['owner'] for r in self.rows}), 'bindings': self.rows}
            if name == 'agent_runtime_host_snapshot': return self.rows
            if name == 'agent_runtime_host_account': return dict(self.account)
            if name == 'agent_runtime_credential_check': return self.rows[0]
            return await original(name, params)
        self.rpc.call = call
        self.bridge = Bridge(self.rpc, [], dynamic=True)
        self.headers = {'x-atum-contract-version': VERSION, 'authorization': 'Bearer ' + TOKEN,
                        'x-atum-computer': COMPUTER, 'x-atum-incarnation': INC,
                        'x-atum-runtime-credential': 'test-process'}

    async def post(self, path, body):
        return await self.bridge.handle(path, self.headers, body)

    async def test_discovery_reloads_two_owners_and_revocation_without_static_config(self):
        self.rows.append(dict(ROW, owner=FOREIGN, agent=FOREIGN))
        status, result = await self.post('/v1/host/discovery', {})
        self.assertEqual(status, 200)
        self.assertEqual(set(result['data']['owners']), {OWNER, FOREIGN})
        self.rows.pop()
        self.assertEqual((await self.post('/v1/host/discovery', {}))[1]['data']['owners'], [OWNER])
        self.headers['authorization'] = 'Bearer wrong'
        self.assertEqual((await self.post('/v1/host/discovery', {}))[0], 403)

    async def test_google_route_authenticates_against_live_enrollments(self):
        from google_route import GoogleRoute
        # Static enrollments are empty here, as on the dynamic S2 host.
        self.bridge.google_route = GoogleRoute(dict(url='http://127.0.0.1:18793/v1',
            revision='s2-test-1', certified_images=[ROW['image']]))
        seen = self.rpc.call
        async def call(name, params):
            if name == 'host_google_route': return True
            return await seen(name, params)
        self.rpc.call = call
        body = {k: ROW[k] for k in ('owner', 'agent', 'generation', 'computer', 'incarnation')}
        for action in ('publish', 'check'):
            status, result = await self.post('/v1/runtime/google-route/' + action, body)
            self.assertEqual(status, 200, result)
            self.assertEqual(result['data']['owner'], OWNER)
        # An owner the live enrollment does not list stays refused.
        self.assertEqual((await self.post('/v1/runtime/google-route/check', {**body, 'owner': FOREIGN}))[0], 403)
        self.headers['authorization'] = 'Bearer wrong'
        self.assertEqual((await self.post('/v1/runtime/google-route/check', body))[0], 403)

    async def test_account_reads_current_google_fact_and_refuses_stale_generation(self):
        body = dict(owner=OWNER, agent=AGENT, generation=1)
        self.assertFalse((await self.post('/v1/runtime/account', body))[1]['data']['googleConnected'])
        self.account['googleConnected'] = True
        self.assertTrue((await self.post('/v1/runtime/account', body))[1]['data']['googleConnected'])
        self.assertEqual((await self.post('/v1/runtime/account', {**body, 'generation': 2}))[0], 403)

    async def test_account_forwards_current_persona_and_revision(self):
        body = dict(owner=OWNER, agent=AGENT, generation=1)
        for revision, persona in ((7, 'Tính cách\nPrivate card'), (8, '')):
            self.account.update(persona=persona, privateInstructions='', definitionRevision=revision)
            status, result = await self.post('/v1/runtime/account', body)
            self.assertEqual(status, 200)
            self.assertEqual(result['data']['definitionRevision'], revision)
            self.assertEqual(result['data']['persona'].encode('utf-8'), persona.encode('utf-8'))
        self.assertEqual((await self.post('/v1/runtime/account', {**body, 'generation': 2}))[0], 403)

    async def test_soul_write_uses_host_scope_and_both_revisions(self):
        requests = []
        original = self.rpc.call
        async def call(name, params):
            if name == 'host_write_card_soul':
                requests.append(params)
                if len(requests) > 1:
                    raise Failure('revision_conflict', 409)
                return dict(definitionRevision=8)
            return await original(name, params)
        self.rpc.call = call
        body = dict(owner=OWNER, agent=AGENT, generation=1, expectedDefinitionRevision=7,
                    expectedIdentityRevision=12, soul='Tính cách mới\n')
        path = '/v1/runtime/account/instructions'
        status, result = await self.post(path, body)
        self.assertEqual((status, result['data']), (200, {'definitionRevision': 8}))
        self.assertEqual(requests, [dict(p_owner=OWNER, p_agent=AGENT, p_generation=1,
            p_computer=COMPUTER, p_incarnation=INC, p_digest=self.digest,
            p_expected_definition_revision=7, p_expected_identity_revision=12, p_soul=body['soul'])])
        status, result = await self.post(path, body)
        self.assertEqual((status, result['error']['code']), (409, 'revision_conflict'))
        for bad in ({'soul': ' \n\t'}, {'soul': '\ud800'}, {'soul': 'á' * 32769},
                    {'expectedIdentityRevision': True}, {'expectedDefinitionRevision': -1},
                    {'privateInstructions': 'must stay local'}):
            self.assertEqual((await self.post(path, {**body, **bad}))[0], 400)
        self.assertEqual((await self.post(path, {**body, 'owner': FOREIGN}))[0], 403)
        self.assertEqual((await self.post(path, {**body, 'generation': 2}))[0], 403)
        self.rows[0]['desired'] = 'draining'
        self.assertEqual((await self.post(path, body))[0], 403)
        self.headers['authorization'] = 'Bearer wrong'
        self.assertEqual((await self.post(path, body))[0], 403)
        self.assertEqual(len(requests), 2)

    async def test_soul_write_accepts_escaped_utf8_at_the_card_limit(self):
        import json
        import httpx
        from app import create_app

        original = self.rpc.call
        soul = 'ệ' * 21845 + 'a'  # 65,536 bytes in UTF-8, more after JSON escaping.
        async def call(name, params):
            if name == 'host_write_card_soul':
                self.assertEqual(params['p_soul'], soul)
                return dict(definitionRevision=8)
            return await original(name, params)
        self.rpc.call = call
        body = dict(owner=OWNER, agent=AGENT, generation=1, expectedDefinitionRevision=7,
                    expectedIdentityRevision=12, soul=soul)
        headers = {**self.headers, 'content-type': 'application/json'}
        async with httpx.AsyncClient(transport=httpx.ASGITransport(app=create_app(self.bridge)),
                                     base_url='http://bridge') as client:
            path = '/v1/runtime/account/instructions'
            result = await client.post(path, headers=headers, content=json.dumps(body))
            self.assertEqual(result.status_code, 200)
            result = await client.post(path, headers=headers, content=json.dumps({**body, 'soul': soul + 'a'}))
            self.assertEqual(result.status_code, 400)

    async def test_missing_matrix_reader_is_retryable_only_for_the_admitted_runtime(self):
        path = '/v1/runtime/matrix-token'
        body = dict(owner=OWNER, agent=AGENT, generation=1)
        status, result = await self.post(path, body)
        self.assertEqual(status, 503)
        self.assertEqual(result['error']['code'], 'authority_unavailable')
        self.assertTrue(result['error']['retryable'])

        self.assertEqual((await self.post(path, {**body, 'extra': True}))[0], 400)
        self.assertEqual((await self.post(path, {**body, 'generation': 2}))[0], 403)
        self.headers.pop('x-atum-runtime-credential')
        self.assertEqual((await self.post(path, body))[0], 401)

    async def test_matrix_rotation_and_revocation_during_io_never_release_old_token(self):
        body = dict(owner=OWNER, agent=AGENT, generation=1)
        async def mint(headers, envelope):
            self.assertEqual(envelope['processCredentialId'], hashlib.sha256(b'test-process').hexdigest())
            return {'accessToken': 'synthetic-rotated', 'expiresAt': '2099-01-01T00:00:00Z'}
        self.bridge.matrix_read = mint
        self.assertEqual((await self.post('/v1/runtime/matrix-token', body))[1]['data']['accessToken'], 'synthetic-rotated')
        async def revoked(headers, envelope):
            self.rows[0]['generation'] = 2
            return {'accessToken': 'must-not-leak'}
        self.bridge.matrix_read = revoked
        status, result = await self.post('/v1/runtime/matrix-token', body)
        self.assertEqual(status, 403)
        self.assertNotIn('must-not-leak', str(result))

    async def test_draining_process_cannot_pull_matrix_token(self):
        async def mint(*args): self.fail('must not mint')
        self.bridge.matrix_read = mint
        self.rows[0]['desired'] = 'draining'
        self.assertEqual((await self.post('/v1/runtime/matrix-token', dict(owner=OWNER, agent=AGENT, generation=1)))[0], 403)

    async def test_host_credential_rotated_during_matrix_io_is_refused(self):
        async def rotated(headers, envelope):
            self.digest = hashlib.sha256(b'replaced').hexdigest()
            return {'accessToken': 'must-not-leak'}
        self.bridge.matrix_read = rotated
        status, result = await self.post('/v1/runtime/matrix-token', dict(owner=OWNER, agent=AGENT, generation=1))
        self.assertEqual(status, 403)
        self.assertNotIn('must-not-leak', str(result))
