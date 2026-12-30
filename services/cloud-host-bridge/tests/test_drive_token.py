from unittest import mock
import hashlib
import time
import unittest
import test_http as base
from test_http import OWNER, ROW, FOREIGN, COMPUTER, INC, TOKEN

class DriveTokenTests(unittest.IsolatedAsyncioTestCase):
    setUp = base.Tests.setUp
    post = base.Tests.post

    async def test_bound_dynamic_pull_and_wire_shape(self):
        from rpc import RPC_NAMES
        self.assertIn('host_drive_token_mint', RPC_NAMES)
        original = self.rpc.call
        self.bridge.dynamic = True
        secret = 'atd1_' + 'a' * 64
        result = dict(owner=OWNER, url='https://drive.atumplatform.com/dav/spaces/storage$personal/',
                      token=secret, expires_at=int(time.time()) + 3599)
        async def rpc(name, params):
            if name == 'agent_runtime_host_enrollments':
                return [dict(computer=COMPUTER, incarnation=INC, digest=hashlib.sha256(TOKEN.encode()).hexdigest(), owners=[OWNER])]
            if name == 'host_drive_token_mint': return result
            return await original(name, params)
        self.rpc.call = rpc
        body = {k: ROW[k] for k in ('owner', 'agent', 'generation', 'computer', 'incarnation')}
        status, data = await self.post('runtime/drive-token', body)
        self.assertEqual(status, 200)
        self.assertEqual(data['data'], result)
        self.assertLessEqual(result['expires_at'] - time.time(), 3600)
        for field, value in [('owner', FOREIGN), ('agent', FOREIGN), ('generation', 0), ('computer', FOREIGN), ('incarnation', FOREIGN)]:
            status, data = await self.post('runtime/drive-token', {**body, field: value})
            self.assertEqual(status, 403)
            self.assertNotIn(secret, str(data))
        with mock.patch('drive_token.time.time', return_value=result['expires_at']-3620):
            self.assertEqual((await self.post('runtime/drive-token', body))[0], 200)
        with mock.patch.dict('os.environ', {'ATUM_DRIVE_ORIGIN': 'https://drive.staging.invalid'}):
            prior_url = result['url']
            result['url'] = 'https://drive.staging.invalid/dav/spaces/storage$personal/'
            self.assertEqual((await self.post('runtime/drive-token', body))[0], 200)
            result['url'] = prior_url
        for changes in [dict(expires_at=time.time()+3631), dict(url='https://foreign.test/dav/spaces/a/'),
                        dict(url='https://drive.atumplatform.com/dav/spaces/a/?q=1'), dict(extra=True)]:
            prior = result.copy()
            result.update(changes)
            self.assertEqual((await self.post('runtime/drive-token', body))[0], 503)
            result.clear(); result.update(prior)
        for changes in [dict(generation=2), dict(desired='stopped')]:
            self.rpc.rows = [dict(ROW, **changes)]
            self.assertEqual((await self.post('runtime/drive-token', body))[0], 403)
        self.rpc.rows = [ROW]
        async def racing_mint(name, params):
            if name == 'host_drive_token_mint':
                self.rpc.rows = [dict(ROW, generation=2)]
                return result
            return await rpc(name, params)
        self.rpc.call = racing_mint
        status, data = await self.post('runtime/drive-token', body)
        self.assertEqual(status, 403)
        self.assertNotIn(secret, str(data))
        self.rpc.rows = [ROW]
        async def failure(name, params):
            if name == 'host_drive_token_mint': raise RuntimeError(secret)
            return await rpc(name, params)
        self.rpc.call = failure
        with self.assertLogs('atum_cloud_host_bridge', level='WARNING') as logs:
            status, data = await self.post('runtime/drive-token', body)
        self.assertEqual(status, 503)
        self.assertNotIn(secret, str(logs.output) + str(data))

    async def test_auth_before_body(self):
        from drive_token import read
        from errors import Failure
        for body in (None, [], {}, 'invalid'):
            with self.assertRaises(Failure) as denied:
                await read(self.bridge, {}, body)
            self.assertIn(denied.exception.code, ('credential_denied', 'host_denied'))
        from auth import Enrollment
        host = Enrollment(COMPUTER, INC, hashlib.sha256(TOKEN.encode()).hexdigest(), frozenset([OWNER]))
        with mock.patch('drive_token.authenticate', return_value=host):
            for body in (None, [], 'invalid'):
                with self.assertRaises(Failure) as denied:
                    await read(self.bridge, {}, body)
                self.assertEqual(denied.exception.code, 'invalid_request')
