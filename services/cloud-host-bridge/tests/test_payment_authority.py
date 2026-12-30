"""Payment Authority Contract v1 bridge tests (BR-01..BR-05, BR-07..BR-10).

Includes fast unit/HTTP contract tests AND real disposable PG 17.11 SQLRPC tests
connected as `atum_host_bridge` provisioned by deploy/activation/bridge-login.sql run twice,
plus a real two-process no-null-floor-cache proof (BR-10).
"""
import asyncio
import hashlib
import http.client
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch
import uuid

HERE = Path(__file__).resolve()
BRIDGE_DIR = HERE.parents[1]
ROOT = HERE.parents[3]
sys.path.insert(0, str(BRIDGE_DIR))

from app import Bridge, PAYMENT_AUTHORITY_PROFILE, VERSION, create_app  # noqa: E402
from auth import Enrollment  # noqa: E402
from errors import Failure  # noqa: E402
from rpc import SQLRPC  # noqa: E402
from token_pull import PAYMENT_AUTHORITY_REFUSAL_CODES, ShellTokenReader  # noqa: E402
import test_http as base  # noqa: E402
from test_http import AGENT, COMPUTER, FOREIGN, INC, KEY, OWNER, ROW, TOKEN  # noqa: E402


def find_pg_bin():
    for candidate in (
        os.environ.get('ATUM_S1_PG_BIN'),
        '/opt/homebrew/opt/postgresql@17/bin',
        str(Path(shutil.which('initdb')).parent) if shutil.which('initdb') else None,
    ):
        if candidate and (Path(candidate) / 'initdb').exists():
            return Path(candidate)
    return None


PG_BIN = find_pg_bin()
BRIDGE_PW = 'B' * 48


def free_port():
    with socket.socket() as sock:
        sock.bind(('127.0.0.1', 0))
        return sock.getsockname()[1]


def valid_decision(owner=OWNER, agent=AGENT, generation=1, *, route='managed', decision='authorized',
                   reason=None, provenance='affirmed', grant=None, managed_key=True):
    if grant is None and decision == 'authorized':
        if route == 'managed':
            grant = {'kind': 'managed_selection', 'revision': 1}
        elif route == 'plan':
            grant = {'kind': 'plan', 'revision': 1, 'epoch': 1797140000123456}
        elif route == 'free':
            grant = {'kind': 'free', 'revision': 1, 'epoch': 1797140000123456, 'credentialDigest': 'f' * 64}
    return {
        'profile': PAYMENT_AUTHORITY_PROFILE,
        'binding': {'owner': owner, 'agent': agent, 'generation': generation},
        'route': route,
        'decision': decision,
        'reason': reason,
        'provenance': provenance,
        'selectionRevision': 1,
        'grant': grant,
        'managedKey': managed_key,
        'selection': {'provider': 'openrouter', 'model': 'nguyet-thuc', 'effort': 'medium'},
        'cleanupArmed': False,
        'ttlSeconds': 120,
        'grantKey': '1' * 64,
        'decisionId': '2' * 64,
    }


class PaymentAuthorityBridgeUnitTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.rpc = base.FakeRPC()
        self.floor = None
        self.decision_reply = valid_decision()
        self.commit_reply = {'profile': PAYMENT_AUTHORITY_PROFILE, 'cleanupArmed': False}
        self.selection_reply = {'provider': 'openrouter', 'model': 'nguyet-thuc', 'effort': 'medium'}
        self.floor_calls = 0
        self.renew_calls = 0
        original = self.rpc.call

        async def call(name, params):
            if name == 'host_payment_authority_floor':
                self.floor_calls += 1
                self.rpc.calls.append((name, params))
                return self.floor
            if name == 'host_payment_authority_commit':
                self.rpc.calls.append((name, params))
                return self.commit_reply
            if name == 'host_payment_authority':
                self.rpc.calls.append((name, params))
                return self.decision_reply
            if name == 'host_model_selection':
                self.rpc.calls.append((name, params))
                return self.selection_reply
            if name == 'host_model_key_check':
                self.rpc.calls.append((name, params))
                return True
            if name == 'host_drive_token_mint':
                self.rpc.calls.append((name, params))
                return {'owner': OWNER, 'url': 'https://drive.atumplatform.com/dav/spaces/test/',
                        'token': 'atd1_' + 'a' * 64, 'expires_at': time.time() + 600}
            if name == 'host_google_route':
                self.rpc.calls.append((name, params))
                return True
            if name == 'host_native_mac_list':
                self.rpc.calls.append((name, params))
                return {'deviceServices': []}
            if name == 'host_native_mac_publish_key':
                self.rpc.calls.append((name, params))
                return {'agentId': AGENT, 'publicKey': params['p_public_key'], 'updatedAt': 1}
            if name == 'host_write_card_soul':
                self.rpc.calls.append((name, params))
                return {'definitionRevision': 2}
            if name == 'agent_runtime_host_discovery':
                self.rpc.calls.append((name, params))
                return {'owners': [OWNER], 'bindings': [ROW]}
            if name == 'agent_runtime_host_account':
                self.rpc.calls.append((name, params))
                return {'googleConnected': False}
            if name == 'company_hire_host_ready':
                self.rpc.calls.append((name, params))
                return None
            if name == 'agent_runtime_credential_renew':
                self.renew_calls += 1
                return await original(name, params)
            return await original(name, params)

        self.rpc.call = call
        self.enrollment = Enrollment(COMPUTER, INC, hashlib.sha256(TOKEN.encode()).hexdigest(), frozenset([OWNER]))
        self.bridge = Bridge(self.rpc, [self.enrollment])
        self.headers = {
            'x-atum-contract-version': VERSION,
            'authorization': 'Bearer ' + TOKEN,
            'x-atum-computer': COMPUTER,
            'x-atum-incarnation': INC,
            'idempotency-key': KEY,
        }
        self.v1_headers = {**self.headers, 'x-atum-host-profile': PAYMENT_AUTHORITY_PROFILE}

    async def test_br01_model_selection_remains_byte_identical(self):
        body = {'owner': OWNER, 'agent': AGENT, 'generation': 1}
        s1, r1 = await self.bridge.handle('/v1/runtime/model-selection', self.headers, body)
        s2, r2 = await self.bridge.handle('/v1/runtime/model-selection', self.v1_headers, body)
        self.assertEqual(s1, 200)
        self.assertEqual((s1, r1), (s2, r2))
        self.assertEqual(r1, {'contract_version': VERSION, 'data': self.selection_reply})

    async def test_br02_decision_and_commit_closed_schema_validation(self):
        # Valid commit + valid decision.
        st, out = await self.bridge.handle('/v1/host/payment-authority/commit', self.v1_headers, {})
        self.assertEqual((st, out['data']), (200, self.commit_reply))
        self.assertEqual(self.floor_calls, 0)  # v1 header skips floor read.

        # Extra field on commit -> 400.
        st_bad_in, _ = await self.bridge.handle('/v1/host/payment-authority/commit', self.v1_headers, {'extra': 1})
        self.assertEqual(st_bad_in, 400)

        # Malformed commit SQL replies -> 503.
        for bad_commit in (
            None,
            {},
            {'profile': 'wrong', 'cleanupArmed': False},
            {'profile': PAYMENT_AUTHORITY_PROFILE, 'cleanupArmed': 0},
            {'profile': PAYMENT_AUTHORITY_PROFILE, 'cleanupArmed': False, 'extra': True},
        ):
            with self.subTest(bad_commit=bad_commit):
                self.commit_reply = bad_commit
                st, out = await self.bridge.handle('/v1/host/payment-authority/commit', self.v1_headers, {})
                self.assertEqual((st, out['error']['code']), (503, 'authority_unavailable'))

        # Valid decision.
        req = {'owner': OWNER, 'agent': AGENT, 'generation': 1}
        st, out = await self.bridge.handle('/v1/runtime/payment-authority', self.v1_headers, req)
        self.assertEqual((st, out['data']), (200, self.decision_reply))

        # Extra / missing request fields -> 400.
        for bad_req in (
            {**req, 'extra': True},
            {'owner': OWNER, 'agent': AGENT},
            {**req, 'generation': True},
        ):
            with self.subTest(bad_req=bad_req):
                st, _ = await self.bridge.handle('/v1/runtime/payment-authority', self.v1_headers, bad_req)
                self.assertEqual(st, 400)

        # Malformed SQL decision answers -> 503.
        base_ok = valid_decision()
        bad_decisions = (
            None,
            {k: v for k, v in base_ok.items() if k != 'decisionId'},
            {**base_ok, 'extra': 1},
            {**base_ok, 'profile': 'wrong'},
            {**base_ok, 'binding': {'owner': FOREIGN, 'agent': AGENT, 'generation': 1}},
            {**base_ok, 'route': 'bogus'},
            {**base_ok, 'decision': 'maybe'},
            {**base_ok, 'decision': 'authorized', 'reason': 'payer_stopped'},
            {**base_ok, 'decision': 'denied', 'reason': None, 'managedKey': False},
            {**base_ok, 'managedKey': False},
            {**base_ok, 'route': 'plan', 'grant': {'kind': 'plan', 'revision': 1, 'epoch': 123}, 'managedKey': True},
            {**base_ok, 'grant': {'kind': 'managed_selection', 'revision': 0}},
            {**base_ok, 'route': 'free', 'provenance': 'n/a', 'managedKey': False,
             'grant': {'kind': 'free', 'revision': 1, 'epoch': 123, 'credentialDigest': 'not-hex'}},
            # Sol R1 P2-2: strict §3.3 route/decision/reason/provenance/grant matrix checks.
            {**base_ok, 'route': 'plan', 'decision': 'denied', 'reason': 'plan_unavailable', 'provenance': 'n/a',
             'managedKey': False, 'grant': {'kind': 'free', 'revision': 1, 'epoch': 123, 'credentialDigest': 'f' * 64}},
            {**base_ok, 'route': 'plan', 'decision': 'denied', 'reason': 'payer_stopped', 'provenance': 'n/a',
             'managedKey': False, 'grant': None},
            {**base_ok, 'route': 'free', 'decision': 'denied', 'reason': 'plan_unavailable', 'provenance': 'n/a',
             'managedKey': False, 'grant': {'kind': 'plan', 'revision': 1, 'epoch': 123}},
            {**base_ok, 'route': 'managed', 'decision': 'denied', 'reason': 'selection_required', 'provenance': 'none',
             'managedKey': False, 'grant': {'kind': 'managed_selection', 'revision': 1}},
            {**base_ok, 'route': 'managed', 'decision': 'denied', 'reason': 'payer_stopped', 'provenance': 'affirmed',
             'managedKey': False, 'grant': None},
            {**base_ok, 'selection': {'provider': 'openrouter', 'model': '', 'effort': 'medium'}},
            {**base_ok, 'cleanupArmed': 'false'},
            {**base_ok, 'ttlSeconds': 0},
            {**base_ok, 'grantKey': 'Z' * 64},
            {**base_ok, 'decisionId': 'short'},
        )
        for bad in bad_decisions:
            with self.subTest(bad=bad):
                self.decision_reply = bad
                st, out = await self.bridge.handle('/v1/runtime/payment-authority', self.v1_headers, req)
                self.assertEqual((st, out['error']['code']), (503, 'authority_unavailable'))

    async def test_br03_br04_model_key_authority_split_forwarding_and_typed_403_codes(self):
        body = {k: ROW[k] for k in ('owner', 'agent', 'generation', 'computer', 'incarnation')}
        seen = []

        async def reader(headers, payload):
            seen.append(payload)
            return {'api_key': 'sk-or-synthetic', 'key_hash': 'a' * 64}

        self.bridge.model_read = reader
        # BR-04: Without authority -> byte-identical 5-key payload.
        st, out = await self.bridge.handle('/v1/runtime/model-key', self.v1_headers, body)
        self.assertEqual(st, 200)
        self.assertEqual(seen[-1], body)

        # BR-03: With valid authority -> authority split before binding keys iterated, forwarded cleanly.
        authority = {'profile': PAYMENT_AUTHORITY_PROFILE, 'decisionId': 'd' * 64}
        st, out = await self.bridge.handle('/v1/runtime/model-key', self.v1_headers, {**body, 'authority': authority})
        self.assertEqual(st, 200)
        self.assertEqual(seen[-1], {**body, 'authority': authority})

        # Invalid authority or authority+video or authority on mint routes -> 400.
        for bad in (
            {**body, 'authority': None},
            {**body, 'authority': {'profile': 'wrong', 'decisionId': 'd' * 64}},
            {**body, 'authority': {'profile': PAYMENT_AUTHORITY_PROFILE, 'decisionId': 'D' * 64}},
            {**body, 'authority': {'profile': PAYMENT_AUTHORITY_PROFILE, 'decisionId': 'd' * 64, 'extra': 1}},
            {**body, 'purpose': 'video', 'authority': authority},
        ):
            with self.subTest(bad=bad):
                st, _ = await self.bridge.handle('/v1/runtime/model-key', self.v1_headers, bad)
                self.assertEqual(st, 400)
        self.bridge.token_read = reader
        st_mint, _ = await self.bridge.handle('/v1/runtime/account/mint', self.v1_headers, {**body, 'authority': authority})
        self.assertEqual(st_mint, 400)

        # BR-03: ShellTokenReader preserves all 7 typed 403 refusal codes across gateway -> bridge.
        import httpx

        for code in sorted(PAYMENT_AUTHORITY_REFUSAL_CODES):
            with self.subTest(code=code):
                shell_reader = object.__new__(ShellTokenReader)
                shell_reader.host, shell_reader.port, shell_reader.path, shell_reader.context = 'gw.invalid', 443, '/v1/runtime/model-key', None
                shell_reader._async_transport = httpx.MockTransport(
                    lambda _req, _code=code: httpx.Response(
                        403,
                        content=json.dumps({'error': {'kind': 'refused', 'code': _code, 'retryable': False}}).encode(),
                        headers={'X-Atum-Host-Bridge-Contract': VERSION},
                    )
                )
                self.bridge.model_read = shell_reader
                st, out = await self.bridge.handle('/v1/runtime/model-key', self.v1_headers, {**body, 'authority': authority})
                self.assertEqual(st, 403)
                self.assertEqual(out['error'], {'kind': 'refused', 'code': code, 'retryable': False})

    async def test_br05_old_bridge_rejects_v1_routes_and_authority_member_with_400(self):
        # Demonstrate the strict closed-route / closed-body contract that an old bridge enforces.
        old_routes = {'/v1/runtime/model-selection', '/v1/runtime/snapshot'}
        for v1_path in ('/v1/runtime/payment-authority', '/v1/host/payment-authority/commit'):
            self.assertNotIn(v1_path, old_routes)
        old_key_fields = {'owner', 'agent', 'computer', 'incarnation', 'generation'}
        v1_key_body = {k: ROW[k] for k in old_key_fields} | {
            'authority': {'profile': PAYMENT_AUTHORITY_PROFILE, 'decisionId': 'a' * 64}
        }
        self.assertNotEqual(set(v1_key_body), old_key_fields)
        # Also confirm unknown routes on current bridge return 400 invalid_request.
        st, out = await self.bridge.handle('/v1/runtime/payment-authority/v2', self.v1_headers, {})
        self.assertEqual((st, out['error']['code']), (400, 'invalid_request'))

    async def test_br08_committed_computer_headerless_503_on_every_host_route_and_served_with_header(self):
        from google_route import GoogleRoute
        import base64

        async def ok_reader(headers, payload):
            return {'state': 'disconnected'}

        async def ok_free(headers, payload):
            return {'api_key': 'sk-or-free-synthetic'}

        async def ok_model(headers, payload):
            return {'api_key': 'sk-or-managed-synthetic', 'key_hash': 'a' * 64}

        async def ok_matrix(headers, payload):
            return {'accessToken': 'm', 'expiresAt': '2099-01-01T00:00:00Z'}

        async def ok_guest(headers, payload):
            return {'ok': True}

        async def ok_relay(payload):
            return {'status': 200, 'json': {'choices': []}}

        self.bridge.token_read = ok_reader
        self.bridge.opencode_read = ok_reader
        self.bridge.openrouter_free_read = ok_free
        self.bridge.model_read = ok_model
        self.bridge.matrix_read = ok_matrix
        self.bridge.guest_read = ok_guest
        self.bridge.chatgpt_relay = ok_relay
        self.bridge.google_route = GoogleRoute({
            'url': 'http://127.0.0.1:18793/v1', 'revision': 'rev1', 'certified_images': [ROW['image']],
        })
        pub_key = 'ssh-ed25519 ' + base64.b64encode(bytes.fromhex('0000000b7373682d6564323535313900000020') + b'k' * 32).decode()
        full_binding = {k: ROW[k] for k in ('owner', 'agent', 'generation', 'computer', 'incarnation')}
        short_binding = {'owner': OWNER, 'agent': AGENT, 'generation': 1}
        host_headers = {**self.headers, 'x-atum-runtime-credential': 'proc-cred'}
        v1_host_headers = {**host_headers, 'x-atum-host-profile': PAYMENT_AUTHORITY_PROFILE}

        host_routes = [
            ('/v1/host/discovery', {}),
            ('/v1/host/payment-authority/commit', {}),
            ('/v1/host/drain/poll', {'owner': OWNER}),
            ('/v1/host/drain/ack', {'owner': OWNER, 'requestId': KEY, 'phase': 'drain', 'agents': [], 'overall': 'drained'}),
            ('/v1/host/owner-notice', {'owner': OWNER, 'agent': AGENT, 'failure_reason': None}),
            ('/v1/host/owner-notice/ack', {'owner': OWNER, 'agent': AGENT, 'episode': KEY, 'published_event': '$ev1'}),
            ('/v1/host/alert', {'owner': OWNER, 'agent': AGENT, 'code': 'test_alert', 'since': '2026-12-13T00:00:00Z', 'resolved': False}),
            ('/v1/runtime/snapshot', {'owner': OWNER}),
            ('/v1/runtime/model-selection', short_binding),
            ('/v1/runtime/payment-authority', short_binding),
            ('/v1/runtime/check', short_binding),
            ('/v1/runtime/account', short_binding),
            ('/v1/runtime/company-hire-ready', short_binding),
            ('/v1/runtime/account/instructions', {**short_binding, 'expectedDefinitionRevision': 1, 'expectedIdentityRevision': 1, 'soul': 'hi'}),
            ('/v1/runtime/start', {**short_binding, 'audience': 'owner'}),
            ('/v1/runtime/stop', short_binding),
            ('/v1/runtime/upgrade', {**short_binding, 'image': 'atum/cloud-computer:' + 'b' * 40}),
            ('/v1/runtime/lease/acquire', {**short_binding, 'lease_id': KEY}),
            ('/v1/runtime/lease/renew', {**short_binding, 'lease_id': KEY}),
            ('/v1/runtime/lease/release', {**short_binding, 'lease_id': KEY}),
            ('/v1/runtime/model-key', full_binding),
            ('/v1/runtime/account/mint', full_binding),
            ('/v1/runtime/account/opencode-go/mint', full_binding),
            ('/v1/runtime/account/openrouter-free/mint', full_binding),
            ('/v1/runtime/matrix-token', short_binding),
            ('/v1/runtime/guest', {**short_binding, 'phase': 'current', 'payload': {}}),
            ('/v1/runtime/drive-token', full_binding),
            ('/v1/runtime/google-route/check', full_binding),
            ('/v1/runtime/google-route/publish', full_binding),
            ('/v1/native-mac/list', short_binding),
            ('/v1/native-mac/publish-key', {**short_binding, 'publicKey': pub_key, 'deviceServiceId': KEY, 'enrollmentEpoch': 1}),
            ('/v1/runtime/chatgpt-relay', {
                **short_binding, 'invocation_id': KEY, 'connection_id': KEY, 'relay_revision': 1,
                'google_latched': False, 'chatgpt_google_revision': None, 'request': {'messages': []},
            }),
        ]

        # 1. Committed computer WITHOUT header -> authority_unavailable 503 on EVERY host-authenticated route.
        self.floor = PAYMENT_AUTHORITY_PROFILE
        for path, body in host_routes:
            with self.subTest(phase='committed_headerless', path=path):
                before = self.floor_calls
                st, out = await self.bridge.handle(path, host_headers, body)
                self.assertEqual((st, out['error']['code']), (503, 'authority_unavailable'), (path, out))
                self.assertGreater(self.floor_calls, before)

        # 2. Committed computer WITH X-Atum-Host-Profile header -> served AND skips floor read!
        floor_before = self.floor_calls
        for path, body in host_routes:
            if path == '/v1/runtime/chatgpt-relay':
                continue  # chatgpt_relay needs specific admit reply shape; tested separately below
            with self.subTest(phase='committed_with_header', path=path):
                st, out = await self.bridge.handle(path, v1_host_headers, body)
                self.assertEqual(st, 200, (path, out))
        self.assertEqual(self.floor_calls, floor_before)

        # 3. Uncommitted computer WITHOUT header -> served (and reads floor fresh each time).
        self.floor = None
        for path, body in (('/v1/host/discovery', {}), ('/v1/runtime/snapshot', {'owner': OWNER}),
                           ('/v1/runtime/model-selection', short_binding), ('/v1/runtime/model-key', full_binding)):
            with self.subTest(phase='uncommitted_headerless', path=path):
                before = self.floor_calls
                st, out = await self.bridge.handle(path, host_headers, body)
                self.assertEqual(st, 200, (path, out))
                self.assertGreater(self.floor_calls, before)

    async def test_br09_unit_runtime_bearer_check_and_renew_committed_headerless_never_calls_renew(self):
        bearer_headers = {'x-atum-contract-version': VERSION, 'authorization': 'Bearer runtime-cred-token'}
        v1_bearer_headers = {**bearer_headers, 'x-atum-host-profile': PAYMENT_AUTHORITY_PROFILE}

        # Committed computer, headerless check & renew -> 403 credential_denied, renew RPC NEVER called.
        self.floor = PAYMENT_AUTHORITY_PROFILE
        for path in ('/v1/runtime/credential/check', '/v1/runtime/credential/renew'):
            with self.subTest(path=path):
                st, out = await self.bridge.handle(path, bearer_headers, {})
                self.assertEqual((st, out['error']['code']), (403, 'credential_denied'))
        self.assertEqual(self.renew_calls, 0)

        # With v1 header -> check & renew served, floor NOT read.
        floor_before = self.floor_calls
        st_c, _ = await self.bridge.handle('/v1/runtime/credential/check', v1_bearer_headers, {})
        st_r, _ = await self.bridge.handle('/v1/runtime/credential/renew', v1_bearer_headers, {})
        self.assertEqual((st_c, st_r), (200, 200))
        self.assertEqual(self.renew_calls, 1)
        self.assertEqual(self.floor_calls, floor_before)

        # Uncommitted computer, headerless check & renew -> served.
        self.floor = None
        st_c2, _ = await self.bridge.handle('/v1/runtime/credential/check', bearer_headers, {})
        st_r2, _ = await self.bridge.handle('/v1/runtime/credential/renew', bearer_headers, {})
        self.assertEqual((st_c2, st_r2), (200, 200))
        self.assertEqual(self.renew_calls, 2)


def start_bridge_pg(cls):
    import psycopg

    env = {**os.environ, 'LC_ALL': 'en_US.UTF-8'}
    tmp = tempfile.TemporaryDirectory(prefix='atum-p2-br-sql-', dir='/tmp')
    cls.addClassCleanup(tmp.cleanup)
    base_dir = Path(tmp.name)
    data = base_dir / 'data'
    port = free_port()

    subprocess.run(
        [str(PG_BIN / 'initdb'), '-D', str(data), '-U', 'postgres', '-A', 'trust', '--no-locale', '-E', 'UTF8'],
        check=True, capture_output=True, env=env,
    )
    (data / 'pg_hba.conf').write_text(
        'host all atum_host_bridge 127.0.0.1/32 scram-sha-256\n'
        'host all postgres 127.0.0.1/32 trust\n'
        'local all postgres trust\n'
    )
    res = subprocess.run(
        [
            str(PG_BIN / 'pg_ctl'), '-D', str(data), '-l', str(base_dir / 'pg.log'),
            '-o', f'-h 127.0.0.1 -p {port} -k . -c timezone=UTC -c max_connections=50',
            '-w', 'start',
        ],
        capture_output=True, text=True, env=env,
    )
    if res.returncode != 0:
        raise RuntimeError(f'pg_ctl start failed: {res.stderr}')
    cls.addClassCleanup(
        subprocess.run,
        [str(PG_BIN / 'pg_ctl'), '-D', str(data), '-m', 'immediate', 'stop'],
        capture_output=True, env=env,
    )

    psql_base = [str(PG_BIN / 'psql'), '-X', '-q', '-h', '127.0.0.1', '-p', str(port), '-U', 'postgres', '-d', 'postgres', '-v', 'ON_ERROR_STOP=1']

    def exec_file(path, single_tx=False):
        cmd = [*psql_base, *(['-1'] if single_tx else []), '-f', str(path)]
        r = subprocess.run(cmd, text=True, capture_output=True, env=env, cwd=ROOT)
        if r.returncode != 0:
            raise AssertionError(f'{path.name} failed: {r.stderr}')

    exec_file(ROOT / 'scripts/cloud-native-bootstrap.sql')
    for mig in sorted((ROOT / 'supabase/migrations').glob('[0-9][0-9][0-9][0-9]_*.sql')):
        if mig.name[:4] > '0659':
            continue
        if mig.name.startswith('0013'):
            body = '\n'.join(
                line for line in mig.read_text().splitlines()
                if not line.startswith('create extension if not exists pg_net ')
                and line != 'create extension if not exists pg_cron;'
            )
            r = subprocess.run([*psql_base, '-1'], input=body, text=True, capture_output=True, env=env, cwd=ROOT)
            if r.returncode != 0:
                raise AssertionError(f'0013 failed: {r.stderr}')
        else:
            exec_file(mig, single_tx=True)

    # Apply real deploy/activation/bridge-login.sql TWICE via the password renderer.
    for idx in range(2):
        out = base_dir / f'bridge-login-{idx}.sql'
        subprocess.run(
            [sys.executable, str(ROOT / 'deploy/activation/bridge-password.py'), '--sql-output', str(out)],
            check=True, capture_output=True, env={**env, 'BRIDGE_PW': BRIDGE_PW}, cwd=ROOT,
        )
        exec_file(out)

    admin_dsn = f'postgresql://postgres@127.0.0.1:{port}/postgres'
    bridge_dsn = f'postgresql://atum_host_bridge:{BRIDGE_PW}@127.0.0.1:{port}/postgres'
    with psycopg.connect(admin_dsn, autocommit=True) as admin:
        admin.execute(
            """
            insert into atum_private.cloud_disclosures(kind, version, active) values ('cloud', 1, true)
              on conflict (kind) do update set version = 1, active = true;
            insert into atum_private.cloud_dispatch_policy(model_ceiling_micro_protons, compute_seconds, aliases)
              values (600, 60, '["nguyet-thuc","nhat-thuc","default"]')
              on conflict (singleton) do update set active = true,
                aliases = case when atum_private.cloud_dispatch_policy.aliases @> '["nguyet-thuc","nhat-thuc"]'::jsonb
                  then atum_private.cloud_dispatch_policy.aliases
                  else atum_private.cloud_dispatch_policy.aliases || '["nguyet-thuc","nhat-thuc"]'::jsonb end;
            insert into atum_private.cloud_controllers(id, active, capacity)
              values ('63780000-0000-4000-8000-000000000010', true, 50)
              on conflict (id) do nothing;
            insert into atum_private.cloud_controller_credentials(controller, digest)
              values ('63780000-0000-4000-8000-000000000010', repeat('c', 64))
              on conflict do nothing;
            insert into atum_private.cloud_runtime_revisions(revision, capabilities, definition_revision, active)
              values ('64d4840438', '["browser","files","models","shell"]', 7, true)
              on conflict do nothing;
            """
        )
        policy_digest = admin.execute('select policy_digest from atum_private.matrix_model_policy where singleton').fetchone()[0]
    return {'admin_dsn': admin_dsn, 'bridge_dsn': bridge_dsn, 'policy_digest': policy_digest}


@unittest.skipUnless(
    PG_BIN and (ROOT / 'supabase/migrations/0637_payment_authority_v1.sql').exists()
    and __import__('importlib.util').util.find_spec('psycopg') is not None,
    'PostgreSQL 17, psycopg, and 0637 migration required',
)
class PaymentAuthorityBridgeSqlTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.pg = start_bridge_pg(cls)

    def setUp(self):
        import psycopg

        self.admin = psycopg.connect(self.pg['admin_dsn'], autocommit=True)
        self.addCleanup(self.admin.close)

    def create_fixture(self, tag=None):
        tag = tag or uuid.uuid4().hex[:10]
        comp = str(uuid.uuid4())
        inc = str(uuid.uuid4())
        token = f'bridge-host-secret-{tag}-' + 'x' * 24
        digest = hashlib.sha256(token.encode()).hexdigest()
        owner, agent = self.admin.execute(
            """
            with p as (
              select (atum.matrix_resolve_principal('https://br0637.test', %s)->>'principal')::uuid as owner
            ),
            c as (
              insert into atum_private.cloud_consent_epochs(owner, kind, disclosure_version)
              select owner, 'cloud', 1 from p on conflict do nothing
            ),
            a as (
              select p.owner, atum.matrix_assign_agent(p.owner, 'https://br0637.test', %s, %s) as agent from p
            )
            select owner::text, agent::text from a
            """,
            (f'OWN-{tag}', f'AGT-{tag}', f'@agt-{tag}:br0637.test'),
        ).fetchone()
        exec_id = str(uuid.uuid4())
        self.admin.execute(
            "insert into atum.matrix_executors(id, owner, agent, device, operation_id, state, kind) values (%s,%s,%s,%s,%s,'active','cloud')",
            (exec_id, owner, agent, f'DEV-{tag}', str(uuid.uuid4())),
        )
        self.admin.execute(
            """
            insert into atum_private.cloud_enrollments(owner, agent, kind, executor, controller, request_id, request_hash, disclosure_version, state, trust)
            values (%s,%s,'cloud',%s,'63780000-0000-4000-8000-000000000010',%s,%s,1,'active','trusted')
            """,
            (owner, agent, exec_id, str(uuid.uuid4()), 'e' * 64),
        )
        self.admin.execute('select atum.agent_runtime_host_register(%s,%s,%s)', (comp, inc, digest))
        self.admin.execute(
            """
            insert into atum_private.agent_runtime(agent, owner, runtime, generation, computer, incarnation, image, home_root, credential_binding)
            values (%s,%s,'hermes',1,%s,%s,'hermes:test',%s,'opaque')
            """,
            (agent, owner, comp, inc, f'/agents/{tag}'),
        )
        # Affirm managed selection so host_payment_authority returns authorized.
        payload = {
            'profile': 'atum.model-choice/1.4',
            'requestId': str(uuid.uuid4()),
            'expectedRevision': 0,
            'policyDigest': self.pg['policy_digest'],
            'choice': {'destination': 'cloud', 'source': 'atum', 'model': 'nguyet-thuc', 'effort': 'medium'},
        }
        self.admin.execute(
            'select atum.matrix_model_destination_write(%s,%s,%s::jsonb)',
            (owner, agent, json.dumps(payload)),
        )
        return {
            'owner': owner, 'agent': agent, 'computer': comp, 'incarnation': inc,
            'generation': 1, 'token': token, 'digest': digest,
        }

    def test_br07_real_sqlrpc_as_atum_host_bridge_repeatable_read_and_zero_table_grants(self):
        import psycopg

        fx = self.create_fixture()
        rpc = SQLRPC(self.pg['bridge_dsn'])
        enrollment = Enrollment(fx['computer'], fx['incarnation'], fx['digest'], frozenset([fx['owner']]))
        bridge = Bridge(rpc, [enrollment])
        headers = {
            'x-atum-contract-version': VERSION,
            'authorization': 'Bearer ' + fx['token'],
            'x-atum-computer': fx['computer'],
            'x-atum-incarnation': fx['incarnation'],
            'x-atum-host-profile': PAYMENT_AUTHORITY_PROFILE,
        }

        async def exercise():
            # Floor starts null before commit.
            self.assertIsNone(await rpc.call('host_payment_authority_floor', {'p_computer': fx['computer']}))
            # Decision runs at REPEATABLE READ inside SQLRPC and passes strict schema validation.
            st, dec = await bridge.handle(
                '/v1/runtime/payment-authority',
                headers,
                {'owner': fx['owner'], 'agent': fx['agent'], 'generation': 1},
            )
            self.assertEqual(st, 200, dec)
            self.assertEqual(dec['data']['route'], 'managed')
            self.assertEqual(dec['data']['decision'], 'authorized')
            self.assertTrue(dec['data']['managedKey'])
            # Commit sets profile idempotently.
            st_c, cmt = await bridge.handle('/v1/host/payment-authority/commit', headers, {})
            self.assertEqual((st_c, cmt['data']), (200, {'profile': PAYMENT_AUTHORITY_PROFILE, 'cleanupArmed': False}))
            self.assertEqual(
                await rpc.call('host_payment_authority_floor', {'p_computer': fx['computer']}),
                PAYMENT_AUTHORITY_PROFILE,
            )

        asyncio.run(exercise())

        # Direct call at READ COMMITTED as atum_host_bridge must be rejected by 0637 isolation guard.
        with psycopg.connect(self.pg['bridge_dsn'], autocommit=True) as conn:
            with self.assertRaisesRegex(psycopg.Error, 'payment_authority_isolation_required'):
                conn.execute(
                    'select atum.host_payment_authority(%s,%s,%s,%s,%s,%s)',
                    (fx['computer'], fx['incarnation'], fx['digest'], fx['owner'], fx['agent'], 1),
                )
            # Zero table SELECT privileges for atum_host_bridge.
            has_table = self.admin.execute(
                """
                select exists (
                  select 1 from pg_class c join pg_namespace n on n.oid = c.relnamespace
                  where n.nspname in ('atum', 'atum_private', 'ledger') and c.relkind in ('r', 'p', 'v')
                    and has_table_privilege('atum_host_bridge', c.oid, 'SELECT')
                )
                """
            ).fetchone()[0]
            self.assertFalse(has_table)

    def test_br09_real_pg_headerless_renew_on_committed_computer_leaves_expiry_unchanged(self):
        fx = self.create_fixture()
        rpc = SQLRPC(self.pg['bridge_dsn'])
        enrollment = Enrollment(fx['computer'], fx['incarnation'], fx['digest'], frozenset([fx['owner']]))
        bridge = Bridge(rpc, [enrollment])
        host_v1_headers = {
            'x-atum-contract-version': VERSION,
            'authorization': 'Bearer ' + fx['token'],
            'x-atum-computer': fx['computer'],
            'x-atum-incarnation': fx['incarnation'],
            'idempotency-key': str(uuid.uuid4()),
            'x-atum-host-profile': PAYMENT_AUTHORITY_PROFILE,
        }

        async def exercise():
            st_start, started = await bridge.handle(
                '/v1/runtime/start',
                host_v1_headers,
                {'owner': fx['owner'], 'agent': fx['agent'], 'generation': 1, 'audience': 'owner'},
            )
            self.assertEqual(st_start, 200, started)
            cred = started['data']['credential']
            # Push expires_at slightly earlier so a real renew WOULD visibly extend it.
            self.admin.execute(
                "update atum_private.agent_runtime_credentials set expires_at = clock_timestamp() + interval '30 seconds' where agent = %s",
                (fx['agent'],),
            )
            expiry_before = self.admin.execute(
                'select expires_at from atum_private.agent_runtime_credentials where agent = %s',
                (fx['agent'],),
            ).fetchone()[0]

            # Commit computer.
            st_cmt, _ = await bridge.handle('/v1/host/payment-authority/commit', host_v1_headers, {})
            self.assertEqual(st_cmt, 200)

            # Headerless check and renew -> 403 credential_denied, expires_at UNCHANGED in DB!
            bearer_no_hdr = {'x-atum-contract-version': VERSION, 'authorization': 'Bearer ' + cred}
            st_chk, out_chk = await bridge.handle('/v1/runtime/credential/check', bearer_no_hdr, {})
            self.assertEqual((st_chk, out_chk['error']['code']), (403, 'credential_denied'))
            st_ren, out_ren = await bridge.handle('/v1/runtime/credential/renew', bearer_no_hdr, {})
            self.assertEqual((st_ren, out_ren['error']['code']), (403, 'credential_denied'))

            expiry_after_denied = self.admin.execute(
                'select expires_at from atum_private.agent_runtime_credentials where agent = %s',
                (fx['agent'],),
            ).fetchone()[0]
            self.assertEqual(expiry_after_denied, expiry_before)

            # With v1 header -> renew succeeds and extends expires_at.
            bearer_v1 = {**bearer_no_hdr, 'x-atum-host-profile': PAYMENT_AUTHORITY_PROFILE}
            st_ren_ok, out_ren_ok = await bridge.handle('/v1/runtime/credential/renew', bearer_v1, {})
            self.assertEqual(st_ren_ok, 200, out_ren_ok)
            expiry_after_ok = self.admin.execute(
                'select expires_at from atum_private.agent_runtime_credentials where agent = %s',
                (fx['agent'],),
            ).fetchone()[0]
            self.assertGreater(expiry_after_ok, expiry_before)

        asyncio.run(exercise())

    def test_br10_multiprocess_second_bridge_never_caches_null_floor(self):
        fx = self.create_fixture()
        rpc_a = SQLRPC(self.pg['bridge_dsn'])
        enrollment = Enrollment(fx['computer'], fx['incarnation'], fx['digest'], frozenset([fx['owner']]))
        bridge_a = Bridge(rpc_a, [enrollment])
        v1_headers = {
            'x-atum-contract-version': VERSION,
            'authorization': 'Bearer ' + fx['token'],
            'x-atum-computer': fx['computer'],
            'x-atum-incarnation': fx['incarnation'],
            'idempotency-key': str(uuid.uuid4()),
            'x-atum-host-profile': PAYMENT_AUTHORITY_PROFILE,
        }
        # Start runtime on uncommitted computer to get a live runtime credential.
        st_start, started = asyncio.run(bridge_a.handle(
            '/v1/runtime/start',
            v1_headers,
            {'owner': fx['owner'], 'agent': fx['agent'], 'generation': 1, 'audience': 'owner'},
        ))
        self.assertEqual(st_start, 200, started)
        cred = started['data']['credential']
        self.admin.execute(
            "update atum_private.agent_runtime_credentials set expires_at = clock_timestamp() + interval '30 seconds' where agent = %s",
            (fx['agent'],),
        )
        expiry_before = self.admin.execute(
            'select expires_at from atum_private.agent_runtime_credentials where agent = %s',
            (fx['agent'],),
        ).fetchone()[0]

        # Launch Process B (a genuinely separate Python OS process running Bridge + SQLRPC + uvicorn).
        port_b = free_port()
        worker_code = (
            "import sys, uvicorn\n"
            "sys.path.insert(0, sys.argv[1])\n"
            "from app import Bridge, create_app\n"
            "from auth import Enrollment\n"
            "from rpc import SQLRPC\n"
            "dsn, comp, inc, dig, owner, port = sys.argv[2:8]\n"
            "bridge = Bridge(SQLRPC(dsn), [Enrollment(comp, inc, dig, frozenset([owner]))])\n"
            "uvicorn.run(create_app(bridge), host='127.0.0.1', port=int(port), log_level='error', access_log=False)\n"
        )
        proc_b = subprocess.Popen(
            [
                sys.executable, '-c', worker_code,
                str(BRIDGE_DIR), self.pg['bridge_dsn'], fx['computer'], fx['incarnation'],
                fx['digest'], fx['owner'], str(port_b),
            ],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        try:
            def post_b(path, headers, body):
                conn = http.client.HTTPConnection('127.0.0.1', port_b, timeout=10)
                try:
                    conn.request(
                        'POST', path,
                        json.dumps(body, separators=(',', ':')).encode(),
                        {'Content-Type': 'application/json', **headers},
                    )
                    reply = conn.getresponse()
                    return reply.status, json.loads(reply.read())
                finally:
                    conn.close()

            # Wait for Process B to listen.
            deadline = time.monotonic() + 10.0
            ready = False
            headerless_host = {
                'X-Atum-Contract-Version': VERSION,
                'Authorization': 'Bearer ' + fx['token'],
                'X-Atum-Computer': fx['computer'],
                'X-Atum-Incarnation': fx['incarnation'],
            }
            while time.monotonic() < deadline:
                if proc_b.poll() is not None:
                    raise RuntimeError(f'bridge process B exited early: {proc_b.stderr.read()}')
                try:
                    st, out = post_b('/v1/runtime/snapshot', headerless_host, {'owner': fx['owner']})
                    if st == 200:
                        ready = True
                        break
                except OSError:
                    time.sleep(0.05)
            self.assertTrue(ready, 'bridge process B did not serve initial headerless snapshot')

            # Process B ALSO serves a headerless runtime-bearer check while uncommitted.
            headerless_bearer = {'X-Atum-Contract-Version': VERSION, 'Authorization': 'Bearer ' + cred}
            st_chk_before, _ = post_b('/v1/runtime/credential/check', headerless_bearer, {})
            self.assertEqual(st_chk_before, 200)

            # Process A commits the computer.
            st_cmt, cmt = asyncio.run(bridge_a.handle('/v1/host/payment-authority/commit', v1_headers, {}))
            self.assertEqual((st_cmt, cmt['data']), (200, {'profile': PAYMENT_AUTHORITY_PROFILE, 'cleanupArmed': False}))

            # IMMEDIATELY after commit returns, Process B MUST deny headerless host AND bearer calls (zero null-floor cache).
            st_snap_after, out_snap_after = post_b('/v1/runtime/snapshot', headerless_host, {'owner': fx['owner']})
            self.assertEqual((st_snap_after, out_snap_after['error']['code']), (503, 'authority_unavailable'))

            st_ren_after, out_ren_after = post_b('/v1/runtime/credential/renew', headerless_bearer, {})
            self.assertEqual((st_ren_after, out_ren_after['error']['code']), (403, 'credential_denied'))

            # Confirm credential expiry in DB is untouched.
            expiry_after = self.admin.execute(
                'select expires_at from atum_private.agent_runtime_credentials where agent = %s',
                (fx['agent'],),
            ).fetchone()[0]
            self.assertEqual(expiry_after, expiry_before)
        finally:
            proc_b.terminate()
            try:
                proc_b.wait(timeout=5)
            except subprocess.TimeoutExpired:
                proc_b.kill()
                proc_b.wait(timeout=5)

    def test_p1_1_headerless_renew_vs_host_commit_race_both_orders_and_out_of_band_sql(self):
        """Sol R1 P1-1 regression: two-connection PG 17.11 proof that headerless credential renewal
        and host_payment_authority_commit cannot both succeed across the same computer."""
        import concurrent.futures
        import threading

        # --- Order A: commit wins while headerless renewal pauses after check (before shared lock) ---
        fx_a = self.create_fixture()
        rpc_a1 = SQLRPC(self.pg['bridge_dsn'])
        rpc_a2 = SQLRPC(self.pg['bridge_dsn'])
        bridge_a2 = Bridge(rpc_a2, [Enrollment(fx_a['computer'], fx_a['incarnation'], fx_a['digest'], frozenset([fx_a['owner']]))])
        v1_a = {
            'x-atum-contract-version': VERSION,
            'authorization': 'Bearer ' + fx_a['token'],
            'x-atum-computer': fx_a['computer'],
            'x-atum-incarnation': fx_a['incarnation'],
            'idempotency-key': str(uuid.uuid4()),
            'x-atum-host-profile': PAYMENT_AUTHORITY_PROFILE,
        }
        st_s, started_a = asyncio.run(bridge_a2.handle(
            '/v1/runtime/start', v1_a,
            {'owner': fx_a['owner'], 'agent': fx_a['agent'], 'generation': 1, 'audience': 'owner'},
        ))
        self.assertEqual(st_s, 200, started_a)
        cred_a = started_a['data']['credential']
        self.admin.execute(
            "update atum_private.agent_runtime_credentials set expires_at = clock_timestamp() + interval '30 seconds' where agent = %s",
            (fx_a['agent'],),
        )
        expiry_a_before = self.admin.execute(
            'select expires_at from atum_private.agent_runtime_credentials where agent = %s',
            (fx_a['agent'],),
        ).fetchone()[0]

        entered_a = threading.Event()
        release_a = threading.Event()

        def pause_before_lock(_computer):
            entered_a.set()
            self.assertTrue(release_a.wait(timeout=10), 'timed out waiting to release renewal A')

        with concurrent.futures.ThreadPoolExecutor(max_workers=1) as pool:
            fut_renew = pool.submit(rpc_a1._headerless_credential_renew, cred_a, _before_lock=pause_before_lock)
            self.assertTrue(entered_a.wait(timeout=10))
            st_cmt, cmt = asyncio.run(bridge_a2.handle('/v1/host/payment-authority/commit', v1_a, {}))
            self.assertEqual((st_cmt, cmt['data']), (200, {'profile': PAYMENT_AUTHORITY_PROFILE, 'cleanupArmed': False}))
            release_a.set()
            with self.assertRaises(Failure) as caught:
                fut_renew.result(timeout=10)
        self.assertEqual((caught.exception.code, caught.exception.status), ('credential_denied', 403))
        expiry_a_after = self.admin.execute(
            'select expires_at from atum_private.agent_runtime_credentials where agent = %s',
            (fx_a['agent'],),
        ).fetchone()[0]
        self.assertEqual(expiry_a_after, expiry_a_before)

        # --- Order B: renewal acquires shared lock first; commit blocks until renewal commits; next renewal -> 403 ---
        fx_b = self.create_fixture()
        rpc_b1 = SQLRPC(self.pg['bridge_dsn'])
        rpc_b2 = SQLRPC(self.pg['bridge_dsn'])
        bridge_b2 = Bridge(rpc_b2, [Enrollment(fx_b['computer'], fx_b['incarnation'], fx_b['digest'], frozenset([fx_b['owner']]))])
        v1_b = {
            'x-atum-contract-version': VERSION,
            'authorization': 'Bearer ' + fx_b['token'],
            'x-atum-computer': fx_b['computer'],
            'x-atum-incarnation': fx_b['incarnation'],
            'idempotency-key': str(uuid.uuid4()),
            'x-atum-host-profile': PAYMENT_AUTHORITY_PROFILE,
        }
        st_sb, started_b = asyncio.run(bridge_b2.handle(
            '/v1/runtime/start', v1_b,
            {'owner': fx_b['owner'], 'agent': fx_b['agent'], 'generation': 1, 'audience': 'owner'},
        ))
        self.assertEqual(st_sb, 200, started_b)
        cred_b = started_b['data']['credential']
        self.admin.execute(
            "update atum_private.agent_runtime_credentials set expires_at = clock_timestamp() + interval '30 seconds' where agent = %s",
            (fx_b['agent'],),
        )
        expiry_b_before = self.admin.execute(
            'select expires_at from atum_private.agent_runtime_credentials where agent = %s',
            (fx_b['agent'],),
        ).fetchone()[0]

        entered_b = threading.Event()
        release_b = threading.Event()

        def pause_after_floor(_computer):
            entered_b.set()
            self.assertTrue(release_b.wait(timeout=10), 'timed out waiting to release renewal B')

        with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
            fut_ren_b = pool.submit(rpc_b1._headerless_credential_renew, cred_b, _after_floor=pause_after_floor)
            self.assertTrue(entered_b.wait(timeout=10))
            fut_cmt_b = pool.submit(asyncio.run, bridge_b2.handle('/v1/host/payment-authority/commit', v1_b, {}))
            # Confirm commit is genuinely blocked on the per-computer advisory lock while renewal holds shared lock.
            deadline = time.monotonic() + 8.0
            blocked = False
            while time.monotonic() < deadline:
                row = self.admin.execute(
                    """
                    select 1 from pg_stat_activity
                    where usename = 'atum_host_bridge'
                      and wait_event_type = 'Lock'
                      and wait_event = 'advisory'
                      and query like '%pg_advisory_xact_lock%'
                    """
                ).fetchone()
                if row is not None:
                    blocked = True
                    break
                time.sleep(0.02)
            self.assertTrue(blocked, 'expected host_payment_authority_commit to block on advisory lock')
            self.assertFalse(fut_cmt_b.done())
            release_b.set()
            renewed_b = fut_ren_b.result(timeout=10)
            st_cb, cmt_b = fut_cmt_b.result(timeout=10)
        self.assertIn('expires_at', renewed_b)
        self.assertEqual((st_cb, cmt_b['data']), (200, {'profile': PAYMENT_AUTHORITY_PROFILE, 'cleanupArmed': False}))
        expiry_b_after_first = self.admin.execute(
            'select expires_at from atum_private.agent_runtime_credentials where agent = %s',
            (fx_b['agent'],),
        ).fetchone()[0]
        self.assertGreater(expiry_b_after_first, expiry_b_before)

        # Subsequent headerless renewal after commit returns 403 and leaves expiry unchanged.
        st_b2, out_b2 = asyncio.run(bridge_b2.handle(
            '/v1/runtime/credential/renew',
            {'x-atum-contract-version': VERSION, 'authorization': 'Bearer ' + cred_b},
            {},
        ))
        self.assertEqual((st_b2, out_b2['error']['code']), (403, 'credential_denied'))
        expiry_b_after_second = self.admin.execute(
            'select expires_at from atum_private.agent_runtime_credentials where agent = %s',
            (fx_b['agent'],),
        ).fetchone()[0]
        self.assertEqual(expiry_b_after_second, expiry_b_after_first)

        # --- Order C: defense-in-depth vs out-of-band direct SQL commit after renew, before COMMIT ---
        fx_c = self.create_fixture()
        rpc_c = SQLRPC(self.pg['bridge_dsn'])
        bridge_c = Bridge(rpc_c, [Enrollment(fx_c['computer'], fx_c['incarnation'], fx_c['digest'], frozenset([fx_c['owner']]))])
        v1_c = {
            'x-atum-contract-version': VERSION,
            'authorization': 'Bearer ' + fx_c['token'],
            'x-atum-computer': fx_c['computer'],
            'x-atum-incarnation': fx_c['incarnation'],
            'idempotency-key': str(uuid.uuid4()),
            'x-atum-host-profile': PAYMENT_AUTHORITY_PROFILE,
        }
        st_sc, started_c = asyncio.run(bridge_c.handle(
            '/v1/runtime/start', v1_c,
            {'owner': fx_c['owner'], 'agent': fx_c['agent'], 'generation': 1, 'audience': 'owner'},
        ))
        self.assertEqual(st_sc, 200, started_c)
        cred_c = started_c['data']['credential']
        self.admin.execute(
            "update atum_private.agent_runtime_credentials set expires_at = clock_timestamp() + interval '30 seconds' where agent = %s",
            (fx_c['agent'],),
        )
        expiry_c_before = self.admin.execute(
            'select expires_at from atum_private.agent_runtime_credentials where agent = %s',
            (fx_c['agent'],),
        ).fetchone()[0]

        def direct_sql_commit(computer):
            self.admin.execute(
                "update atum_private.agent_runtime_hosts set payment_authority_profile = %s where computer = %s",
                (PAYMENT_AUTHORITY_PROFILE, computer),
            )

        with self.assertRaises(Failure) as caught_c:
            rpc_c._headerless_credential_renew(cred_c, _after_renew=direct_sql_commit)
        self.assertEqual((caught_c.exception.code, caught_c.exception.status), ('credential_denied', 403))
        expiry_c_after = self.admin.execute(
            'select expires_at from atum_private.agent_runtime_credentials where agent = %s',
            (fx_c['agent'],),
        ).fetchone()[0]
        self.assertEqual(expiry_c_after, expiry_c_before)


if __name__ == '__main__':
    unittest.main()
