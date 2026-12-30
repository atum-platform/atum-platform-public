"""Wave U1 Lane W: Cloud-Host Bridge company S2 allowlists, proxies, real-bytes seam tests (U1-10),
and specialist (company_agent) characterization test (§4.4)."""
import hashlib
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

BRIDGE_DIR = Path(__file__).resolve().parents[1]
REPO_ROOT = BRIDGE_DIR.parents[1]
HOST_DIR = REPO_ROOT / 'client' / 'packages' / 'cloud-sandbox' / 'host'
SPEC_V2_DIR = REPO_ROOT / 'spec' / 'company-turn' / 'v2'

sys.path.insert(0, str(BRIDGE_DIR))
from app import Bridge, VERSION
from auth import Enrollment
from errors import Failure
from filtering import runtime_row, rows_for_owner

COMPANY_ID = '0a000000-0000-4000-8000-00000000c001'
FOREIGN_ID = '0a000000-0000-4000-8000-00000000c999'
AGENT_COS = '0a000000-0000-4000-8000-00000000a001'
AGENT_PAIR = '0a000000-0000-4000-8000-00000000a002'
AGENT_SPEC = '0a000000-0000-4000-8000-00000000a003'
MEMBER_ID = '0a000000-0000-4000-8000-00000000f001'
INCARNATION_MEMBER = '0a000000-0000-4000-8000-00000000e002'
HIRE_ID = '0a000000-0000-4000-8000-00000000a101'
CHANNEL_ID = '0a000000-0000-4000-8000-00000000a102'
COMPUTER = '0a000000-0000-4000-8000-00000000d001'
INC = '0a000000-0000-4000-8000-00000000e001'
KEY = '0a000000-0000-4000-8000-000000000006'
TOKEN = 'random-host-secret-with-at-least-32-bytes'
DIGEST = hashlib.sha256(TOKEN.encode()).hexdigest()


def make_company_row(home_root='/home/agent'):
    binding = {
        'owner': COMPANY_ID,
        'agent': AGENT_COS,
        'computer': COMPUTER,
        'incarnation': INC,
        'generation': 4,
        'companyId': COMPANY_ID,
        'authorityGeneration': 1,
        'bindingRevision': 1,
        'payer': COMPANY_ID,
        'budgetScope': COMPANY_ID,
        'memberPrincipal': MEMBER_ID,
        'membershipIncarnation': None,
        'membershipEpoch': 1,
        'audience': {'kind': 'company', 'id': COMPANY_ID},
    }
    return {
        'owner': COMPANY_ID,
        'agent': AGENT_COS,
        'computer': COMPUTER,
        'incarnation': INC,
        'generation': 4,
        'runtime': 'hermes',
        'state': 'active',
        'desired': 'running',
        'audience': 'company',
        'credential_binding': 'opaque',
        'home_root': home_root,
        'image': 'atum/cloud-computer:' + 'a' * 40,
        'handover': None,
        'moving_deadline': None,
        'target_runtime': None,
        'target_computer': None,
        'manifest': None,
        'updated_at': '2026-12-15T00:00:00Z',
        'company_binding': binding,
    }


def make_member_row(home_root='/home/agent'):
    binding = {
        'owner': COMPANY_ID,
        'agent': AGENT_PAIR,
        'computer': COMPUTER,
        'incarnation': INC,
        'generation': 4,
        'companyId': COMPANY_ID,
        'authorityGeneration': 1,
        'bindingRevision': 1,
        'payer': COMPANY_ID,
        'budgetScope': INCARNATION_MEMBER,
        'memberPrincipal': MEMBER_ID,
        'membershipIncarnation': INCARNATION_MEMBER,
        'membershipEpoch': 2,
        'audience': {'kind': 'member', 'id': MEMBER_ID},
    }
    return {
        'owner': COMPANY_ID,
        'agent': AGENT_PAIR,
        'computer': COMPUTER,
        'incarnation': INC,
        'generation': 4,
        'runtime': 'hermes',
        'state': 'active',
        'desired': 'running',
        'audience': 'member',
        'credential_binding': 'opaque',
        'home_root': home_root,
        'image': 'atum/cloud-computer:' + 'a' * 40,
        'handover': None,
        'moving_deadline': None,
        'target_runtime': None,
        'target_computer': None,
        'manifest': None,
        'updated_at': '2026-12-15T00:00:00Z',
        'company_binding': binding,
    }


def make_specialist_row(home_root='/home/agent'):
    binding = {
        'owner': COMPANY_ID,
        'agent': AGENT_SPEC,
        'computer': COMPUTER,
        'incarnation': INC,
        'generation': 4,
        'companyId': COMPANY_ID,
        'authorityGeneration': 1,
        'bindingRevision': 1,
        'payer': COMPANY_ID,
        'budgetScope': COMPANY_ID,
        'audience': {'kind': 'company_agent', 'id': AGENT_SPEC},
        'companyRole': 'company-agent',
        'hireId': HIRE_ID,
        'offerId': 'researcher',
        'offerVersion': '1',
        'definitionRevision': 'pinned',
        'admissionRevision': 1,
        'channelId': CHANNEL_ID,
    }
    return {
        'owner': COMPANY_ID,
        'agent': AGENT_SPEC,
        'computer': COMPUTER,
        'incarnation': INC,
        'generation': 4,
        'runtime': 'hermes',
        'state': 'active',
        'desired': 'running',
        'audience': 'company_agent',
        'credential_binding': 'opaque',
        'home_root': home_root,
        'image': 'atum/cloud-computer:' + 'a' * 40,
        'handover': None,
        'moving_deadline': None,
        'target_runtime': None,
        'target_computer': None,
        'manifest': None,
        'updated_at': '2026-12-15T00:00:00Z',
        'company_binding': binding,
    }


class FakeS2RPC:
    def __init__(self, rows):
        self.rows = list(rows)
        self.by_cred = {}
        self.calls = []

    async def call(self, name, params):
        self.calls.append((name, params))
        if name == 'agent_runtime_host_enrollments':
            return [dict(computer=COMPUTER, incarnation=INC, digest=DIGEST, owners=[COMPANY_ID])]
        if name == 'host_payment_authority_floor':
            return None
        if name == 'agent_runtime_host_snapshot':
            return self.rows
        if name == 'agent_runtime_credential_check':
            cred = params['p_credential']
            if cred not in self.by_cred:
                raise Failure('credential_denied', 403)
            return self.by_cred[cred]
        if name == 'host_bridge_start':
            row = next(r for r in self.rows if r['agent'] == params['p_agent'])
            return {'credential': 'proc-secret', 'expires_at': '2099-01-01T00:00:00Z', 'binding': row}
        raise AssertionError(f'unexpected rpc {name}')


class CompanyS2BridgeTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.company_row = make_company_row()
        self.member_row = make_member_row()
        self.rpc = FakeS2RPC([self.company_row, self.member_row])
        self.rpc.by_cred['cred-company'] = self.company_row
        self.rpc.by_cred['cred-member'] = self.member_row
        self.enrollment = Enrollment(COMPUTER, INC, DIGEST, frozenset([COMPANY_ID]))
        self.headers = {
            'x-atum-contract-version': VERSION,
            'authorization': 'Bearer ' + TOKEN,
            'x-atum-computer': COMPUTER,
            'x-atum-incarnation': INC,
            'idempotency-key': KEY,
        }

    async def test_no_independent_company_inference_route(self):
        bridge = Bridge(self.rpc, [self.enrollment], company_s2_enabled=True)
        headers = {**self.headers, 'x-atum-runtime-credential': 'cred-company'}
        payload = {'owner': COMPANY_ID, 'agent': AGENT_COS, 'generation': 4}
        unknown = await bridge.handle('/v1/runtime/unknown', headers, payload)
        self.assertGreaterEqual(unknown[0], 400)
        with patch.dict(os.environ, {'ATUM_COMPANY_BASE_MAC_ENABLED': 'true'}):
            self.assertEqual(
                await bridge.handle('/v1/runtime/company-base-inference', headers, payload),
                unknown,
            )

    async def test_default_off_flag_blocks_member_and_company_s2_routes_with_zero_side_effects(self):
        with patch.dict(os.environ, {}, clear=False):
            os.environ.pop('ATUM_COMPANY_S2_RUNTIME_ENABLED', None)
            called = []
            async def should_not_call(*args):
                called.append(args)
                return {}
            bridge = Bridge(
                self.rpc,
                [self.enrollment],
                matrix_read=should_not_call,
                company_turn_read=should_not_call,
                company_health_read=should_not_call,
            )
            self.assertFalse(bridge.company_s2_enabled)

            # /v1/runtime/start rejects 'member' when flag is OFF.
            status, _ = await bridge.handle(
                '/v1/runtime/start',
                self.headers,
                {'owner': COMPANY_ID, 'agent': AGENT_PAIR, 'generation': 4, 'audience': 'member'},
            )
            self.assertEqual(status, 400)

            # filtering rejects 'member' row when flag is OFF.
            with self.assertRaises(Failure) as ctx:
                runtime_row(self.member_row)
            self.assertEqual(ctx.exception.status, 503)

            # /v1/runtime/matrix-token refuses company and member when flag is OFF.
            for cred, agent in (('cred-company', AGENT_COS), ('cred-member', AGENT_PAIR)):
                hdrs = {**self.headers, 'x-atum-runtime-credential': cred}
                status, _ = await bridge.handle(
                    '/v1/runtime/matrix-token',
                    hdrs,
                    {'owner': COMPANY_ID, 'agent': agent, 'generation': 4},
                )
                self.assertIn(status, (403, 503))

            # /v1/runtime/company-turn and /v1/runtime/company-health fail closed 503 with zero calls.
            turn_fixture = json.loads((SPEC_V2_DIR / 'fixtures/turn/reserve.request.company.json').read_text())
            status, _ = await bridge.handle(
                '/v1/runtime/company-turn',
                {**self.headers, 'x-atum-runtime-credential': 'cred-company'},
                {'owner': COMPANY_ID, 'agent': AGENT_COS, 'generation': 4, **turn_fixture},
            )
            self.assertEqual(status, 503)

            status, _ = await bridge.handle(
                '/v1/runtime/company-health',
                {**self.headers, 'x-atum-runtime-credential': 'cred-company'},
                {
                    'owner': COMPANY_ID,
                    'agent': AGENT_COS,
                    'generation': 4,
                    'pluginRevision': '2026.12.15-u1',
                    'joinedRooms': ['!default:example.invalid'],
                    'pendingInvites': [],
                    'containerStartedAt': '2026-12-15T00:00:00Z',
                },
            )
            self.assertEqual(status, 503)
            self.assertEqual(called, [])

    async def test_flag_on_allows_company_and_member_with_before_and_after_io_rechecks(self):
        seen_matrix = []
        async def matrix_reader(headers, envelope):
            seen_matrix.append(envelope)
            return {'accessToken': 'synthetic-matrix-tok', 'expiresAt': '2099-01-01T00:00:00Z'}

        seen_health = []
        async def health_reader(headers, payload):
            seen_health.append(payload)
            return {'profile': 'atum.company-host/1', 'health': {
                'schemaVersion': 1, 'recorded': True, 'restartPending': False, 'outsidePartition': False}}

        bridge = Bridge(
            self.rpc,
            [self.enrollment],
            matrix_read=matrix_reader,
            company_health_read=health_reader,
            company_s2_enabled=True,
        )

        # Start accepts both company and member.
        for agent, audience in ((AGENT_COS, 'company'), (AGENT_PAIR, 'member')):
            status, res = await bridge.handle(
                '/v1/runtime/start',
                self.headers,
                {'owner': COMPANY_ID, 'agent': agent, 'generation': 4, 'audience': audience},
            )
            self.assertEqual(status, 200, res)
            self.assertEqual(res['data']['binding']['audience'], audience)

        # Matrix token pull succeeds for both company and member.
        for cred, agent in (('cred-company', AGENT_COS), ('cred-member', AGENT_PAIR)):
            hdrs = {**self.headers, 'x-atum-runtime-credential': cred}
            status, res = await bridge.handle(
                '/v1/runtime/matrix-token',
                hdrs,
                {'owner': COMPANY_ID, 'agent': agent, 'generation': 4},
            )
            self.assertEqual(status, 200, res)
            self.assertEqual(res['data']['accessToken'], 'synthetic-matrix-tok')
        self.assertEqual(len(seen_matrix), 2)

        # Revocation/generation change during matrix I/O discards token (403).
        async def revoking_matrix(headers, envelope):
            self.rpc.by_cred['cred-member'] = {**self.member_row, 'desired': 'stopped'}
            return {'accessToken': 'must-not-leak', 'expiresAt': '2099-01-01T00:00:00Z'}
        bridge.matrix_read = revoking_matrix
        status, res = await bridge.handle(
            '/v1/runtime/matrix-token',
            {**self.headers, 'x-atum-runtime-credential': 'cred-member'},
            {'owner': COMPANY_ID, 'agent': AGENT_PAIR, 'generation': 4},
        )
        self.assertEqual(status, 403)
        self.assertNotIn('must-not-leak', str(res))
        self.rpc.by_cred['cred-member'] = self.member_row

        # Health report proxies cleanly for both company and member and rejects invalid payloads.
        # Exactly 0655's company_s2_health_report p_report (§3.5) beside the process envelope.
        health_body = {
            'owner': COMPANY_ID,
            'agent': AGENT_COS,
            'generation': 4,
            'schemaVersion': 1,
            'healthy': True,
            'pluginRevision': '2026.12.15-u1',
            'imageLabel': True,
            'joinedRooms': ['!default:example.invalid'],
            'pendingInvites': [],
            'containerStartedAt': '2026-12-15T00:00:00Z',
        }
        status, res = await bridge.handle(
            '/v1/runtime/company-health',
            {**self.headers, 'x-atum-runtime-credential': 'cred-company'},
            health_body,
        )
        self.assertEqual(status, 200, res)
        self.assertEqual(seen_health[-1]['pluginRevision'], '2026.12.15-u1')
        self.assertEqual(seen_health[-1]['joinedRooms'], ['!default:example.invalid'])
        self.assertEqual(seen_health[-1]['pendingInvites'], [])
        self.assertEqual(seen_health[-1]['containerStartedAt'], '2026-12-15T00:00:00Z')
        self.assertEqual(seen_health[-1], {k: v for k, v in health_body.items()
                                           if k not in ('owner', 'agent', 'generation')})

        # Duplicate joinedRooms or extra key or non-UTC timestamp -> 400.
        for bad in (
            {**health_body, 'joinedRooms': ['!r:a', '!r:a']},
            {**health_body, 'extra': 1},
            {k: v for k, v in health_body.items() if k != 'imageLabel'},
            {**health_body, 'turnLabel': True},
            {**health_body, 'schemaVersion': 2},
            {**health_body, 'healthy': 'yes'},
            {**health_body, 'containerStartedAt': '2026-12-15T00:00:00+07:00'},
        ):
            status, _ = await bridge.handle(
                '/v1/runtime/company-health',
                {**self.headers, 'x-atum-runtime-credential': 'cred-company'},
                bad,
            )
            self.assertEqual(status, 400, bad)

        # A Shell answer that is not exactly 0655's receipt is unavailable, never relayed.
        for receipt in ({'state': 'ready'}, {'schemaVersion': 1, 'recorded': False, 'restartPending': False,
                        'outsidePartition': False}, {'schemaVersion': 1, 'recorded': True, 'restartPending': False}):
            async def odd_receipt(headers, payload, receipt=receipt):
                return {'profile': 'atum.company-host/1', 'health': receipt}
            bridge.company_health_read = odd_receipt
            status, _ = await bridge.handle(
                '/v1/runtime/company-health',
                {**self.headers, 'x-atum-runtime-credential': 'cred-company'},
                health_body,
            )
            self.assertEqual(status, 503, receipt)

    def test_factory_requires_boolean_and_both_readers_for_company_s2(self):
        from main import application

        with patch.dict(os.environ, {'ATUM_HOST_BRIDGE_CONFIG': 'synthetic-config', 'DATABASE_URL': 'unused'}), \
             patch('main.Path.read_text') as config, patch('main.SQLRPC', return_value=self.rpc), \
             patch('main.create_app', side_effect=lambda bridge: bridge), patch('token_pull.ShellTokenReader'):
            os.environ.pop('ATUM_COMPANY_S2_RUNTIME_ENABLED', None)
            config.return_value = '{}'
            self.assertFalse(application().company_s2_enabled)
            for flag in ('true', 1, None):
                config.return_value = json.dumps({'company_s2_enabled': flag})
                with self.assertRaisesRegex(ValueError, 'must be a boolean'):
                    application()
            for name in ('shell_company_turn', 'shell_company_health'):
                config.return_value = json.dumps({'company_s2_enabled': True, name: {}})
                with self.assertRaisesRegex(ValueError, 'requires shell_company_turn and shell_company_health'):
                    application()
            readers = {'shell_company_turn': {}, 'shell_company_health': {}}
            config.return_value = json.dumps(dict(readers, company_s2_enabled=True))
            self.assertTrue(application().company_s2_enabled)
            os.environ['ATUM_COMPANY_S2_RUNTIME_ENABLED'] = 'true'
            config.return_value = json.dumps(dict(readers, company_s2_enabled=False))
            self.assertFalse(application().company_s2_enabled)
            config.return_value = json.dumps(readers)
            self.assertTrue(application().company_s2_enabled)

    async def test_factory_forwards_company_requests_with_shell_headers_and_exact_bytes(self):
        from main import application
        from unittest.mock import Mock

        base = '/api/matrix/v1/cloud/host/company/'
        readers = {'shell_company_' + mode: dict(url='https://shell.invalid' + base + mode,
                   ca_file='ca', cert_file='cert', key_file='key') for mode in ('turn', 'health')}
        binding = dict(owner=COMPANY_ID, agent=AGENT_COS, generation=4)
        turn = json.loads((SPEC_V2_DIR / 'fixtures/turn/reserve.request.company.json').read_text())
        health = dict(schemaVersion=1, healthy=True, pluginRevision='rev1', imageLabel=True,
                      joinedRooms=[turn['room']], pendingInvites=[], containerStartedAt='2026-12-15T00:00:00Z')
        import httpx

        recorded = []

        def handler(request):
            recorded.append(request)
            mode = 'turn' if request.url.path.endswith('/turn') else 'health'
            body = (b'{"profile":"atum.company-host/1"}' if mode == 'turn' else
                b'{"profile":"atum.company-host/1","health":{"schemaVersion":1,"recorded":true,'
                b'"restartPending":false,"outsidePartition":false}}')
            return httpx.Response(200, content=body, headers={'X-Atum-Host-Bridge-Contract': VERSION})

        with patch.dict(os.environ, {'ATUM_HOST_BRIDGE_CONFIG': 'synthetic-config', 'DATABASE_URL': 'unused',
                                     'ATUM_COMPANY_S2_RUNTIME_ENABLED': 'false'}), \
             patch('main.Path.read_text', return_value=json.dumps(dict(readers, company_s2_enabled=True))), \
             patch('main.SQLRPC', return_value=self.rpc), patch('main.create_app', side_effect=lambda b: b), \
             patch('token_pull.ssl.create_default_context'):
            bridge = application()
            bridge.company_turn_read._async_transport = httpx.MockTransport(handler)
            bridge.company_health_read._async_transport = httpx.MockTransport(handler)
            for mode, payload in (('turn', turn), ('health', health)):
                status, result = await bridge.handle('/v1/runtime/company-' + mode,
                    {**self.headers, 'x-atum-runtime-credential': 'cred-company'}, {**binding, **payload})
                self.assertEqual(status, 200, result)
                req = recorded[-1]
                self.assertEqual((req.method, req.url.path), ('POST', base + mode))
                self.assertEqual(req.content, json.dumps(payload, ensure_ascii=False, separators=(',', ':')).encode())
                self.assertEqual(req.headers['x-atum-company-host'], '1')
                self.assertEqual(req.headers['X-Atum-Host-Bridge-Contract'], VERSION)
            self.assertEqual(len(recorded), 2)

    async def test_pair_change_during_io_and_headerless_renewal(self):
        from unittest.mock import AsyncMock

        async def change_pair(headers, payload):
            self.member_row['company_binding']['membershipEpoch'] += 1
            return {'accessToken': 'synthetic'}

        bridge = Bridge(self.rpc, [self.enrollment], company_s2_enabled=True, matrix_read=change_pair)
        status, result = await bridge.handle('/v1/runtime/matrix-token',
            {**self.headers, 'x-atum-runtime-credential': 'cred-member'},
            dict(owner=COMPANY_ID, agent=AGENT_PAIR, generation=4))
        self.assertEqual((status, result['error']['code']), (403, 'binding_denied'))
        self.rpc.headerless_credential_renew = AsyncMock(return_value={'binding': self.member_row})
        status, _ = await bridge.handle('/v1/runtime/credential/renew',
                                        {**self.headers, 'authorization': 'Bearer cred-member'}, {})
        self.assertEqual(status, 200)
        self.rpc.headerless_credential_renew.assert_awaited_once_with('cred-member', allow_member=True)

    async def test_filtering_rejects_tampered_company_and_member_bindings(self):
        # The requested owner has no rows on this host. Another company's pair is not its data.
        self.assertEqual(rows_for_owner([self.member_row], self.enrollment, FOREIGN_ID), [])
        # Cross-company payer mismatch / budgetScope mismatch / wrong membershipIncarnation must fail closed 503.
        bad_rows = [
            {**self.member_row, 'company_binding': {**self.member_row['company_binding'], 'membershipEpoch': 0}},
            {**self.company_row, 'company_binding': {**self.company_row['company_binding'], 'bindingRevision': True}},
            {**self.company_row, 'company_binding': {**self.company_row['company_binding'], 'payer': FOREIGN_ID}},
            {**self.company_row, 'company_binding': {**self.company_row['company_binding'], 'budgetScope': FOREIGN_ID}},
            {**self.company_row, 'company_binding': {**self.company_row['company_binding'], 'membershipIncarnation': INCARNATION_MEMBER}},
            {**self.member_row, 'company_binding': {**self.member_row['company_binding'], 'membershipIncarnation': None}},
            {**self.member_row, 'company_binding': {**self.member_row['company_binding'], 'budgetScope': COMPANY_ID}},
            {**self.member_row, 'company_binding': {**self.member_row['company_binding'], 'audience': {'kind': 'member', 'id': FOREIGN_ID}}},
        ]
        for row in bad_rows:
            with self.assertRaises(Failure) as ctx:
                runtime_row(row, allow_member=True)
            self.assertEqual(ctx.exception.status, 503)

    # ── U1-10 Seam Test 1: binding -> bridge filtering -> real host hermes_authority.py parse ──

    async def test_real_bytes_seam_binding_bridge_filtering_to_host_parse_for_company_and_member(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp).resolve()
            control_dir = base / 'control'
            home_dir = base / 'homes'
            control_dir.mkdir()
            home_dir.mkdir()
            home_root = str(home_dir)
            company_row = make_company_row(home_root=home_root)
            member_row = make_member_row(home_root=home_root)
            rpc = FakeS2RPC([company_row, member_row])
            bridge = Bridge(rpc, [self.enrollment], company_s2_enabled=True)

            # 1. Real bridge HTTP envelope bytes for /v1/runtime/snapshot.
            status, envelope = await bridge.handle('/v1/runtime/snapshot', self.headers, {'owner': COMPANY_ID})
            self.assertEqual(status, 200)
            wire_bytes = json.dumps(envelope, separators=(',', ':')).encode('utf-8')
            decoded = json.loads(wire_bytes.decode('utf-8'))
            self.assertEqual(len(decoded['data']), 2)

            # 2. Parse those exact wire bytes using the REAL host hermes_authority.py HttpBridge.binding()!
            sys.path.insert(0, str(HOST_DIR))
            try:
                import hermes_authority
                host_bridge = hermes_authority.HttpBridge(
                    'https://bridge.invalid',
                    TOKEN,
                    COMPUTER,
                    INC,
                    str(control_dir),
                    {'opaque': [home_root]},
                )
                parsed = [host_bridge.binding(row, COMPANY_ID) for row in decoded['data']]
            finally:
                if str(HOST_DIR) in sys.path:
                    sys.path.remove(str(HOST_DIR))

            by_audience = {b.scope.audience_type: b for b in parsed}
            self.assertEqual(set(by_audience), {'company', 'member'})

            comp = by_audience['company']
            self.assertEqual(comp.owner, COMPANY_ID)
            self.assertEqual(comp.scope.agent, AGENT_COS)
            self.assertEqual(comp.scope.audience_id, COMPANY_ID)
            self.assertEqual(json.loads(comp.company_binding)['audience'], {'kind': 'company', 'id': COMPANY_ID})
            self.assertTrue(comp.credentials)

            mem = by_audience['member']
            self.assertEqual(mem.owner, COMPANY_ID)
            self.assertEqual(mem.scope.agent, AGENT_PAIR)
            self.assertEqual(mem.scope.audience_id, MEMBER_ID)
            self.assertEqual(json.loads(mem.company_binding)['membershipIncarnation'], INCARNATION_MEMBER)
            self.assertNotEqual(comp.credentials, mem.credentials)

    # ── U1-10 Seam Test 2: Full turn lifecycle through spec/company-turn/v2 frozen fixtures ──

    async def test_real_bytes_seam_full_turn_through_frozen_v2_fixtures(self):
        turn_dir = SPEC_V2_DIR / 'fixtures' / 'turn'
        forwarded = []

        async def shell_turn_stub(headers, payload):
            forwarded.append(payload)
            phase = payload['phase']
            is_member = payload['room'] == '!u0PairRoom:example.invalid'
            if phase == 'reserve':
                name = 'reserve.receipt.reserved.member.json' if is_member else 'reserve.receipt.reserved.company.json'
            elif phase == 'check':
                name = 'check.receipt.checked.member.json' if is_member else 'check.receipt.checked.company.json'
            else:
                name = 'settle.receipt.reply.json' if payload['request']['answered'] else 'settle.receipt.notice-interrupted.json'
            return {
                'profile': 'atum.company-host/1',
                'wire': 'atum.company-turn/2',
                'receipt': json.loads((turn_dir / name).read_text()),
            }

        bridge = Bridge(
            self.rpc,
            [self.enrollment],
            company_turn_read=shell_turn_stub,
            company_s2_enabled=True,
        )

        # Full reserve -> settle -> check (3 chunks + notice) for BOTH company and member using exact frozen bytes!
        for audience, agent, cred in (('company', AGENT_COS, 'cred-company'), ('member', AGENT_PAIR, 'cred-member')):
            hdrs = {**self.headers, 'x-atum-runtime-credential': cred}
            sequence = [
                f'reserve.request.{audience}.json',
                f'settle.request.{audience}.answered.json',
                f'check.request.{audience}.reply-chunk-0.json',
                f'check.request.{audience}.reply-chunk-1.json',
                f'check.request.{audience}.reply-chunk-2.json',
                f'check.request.{audience}.notice-busy.json',
                f'settle.request.{audience}.no-answer.json',
            ]
            for fname in sequence:
                fixture = json.loads((turn_dir / fname).read_text())
                status, res = await bridge.handle(
                    '/v1/runtime/company-turn',
                    hdrs,
                    {'owner': COMPANY_ID, 'agent': agent, 'generation': 4, **fixture},
                )
                self.assertEqual(status, 200, (fname, res))
                self.assertEqual(forwarded[-1], fixture)

        # Every frozen *.reject.json turn request fixture MUST be rejected 400 before calling Shell!
        before_count = len(forwarded)
        hdrs = {**self.headers, 'x-atum-runtime-credential': 'cred-company'}
        for path in sorted(turn_dir.glob('*.request.*.reject.json')):
            fixture = json.loads(path.read_text())
            status, _ = await bridge.handle(
                '/v1/runtime/company-turn',
                hdrs,
                {'owner': COMPANY_ID, 'agent': AGENT_COS, 'generation': 4, **fixture},
            )
            self.assertEqual(status, 400, path.name)
        self.assertEqual(len(forwarded), before_count)

        # A Shell response leaking a raw capability or operationId must fail closed 503!
        async def leaky_shell(headers, payload):
            return {'receipt': {'state': 'settled', 'publication': 'reply', 'capability': 'raw-secret'}}
        bridge.company_turn_read = leaky_shell
        settle_fixture = json.loads((turn_dir / 'settle.request.company.answered.json').read_text())
        status, res = await bridge.handle(
            '/v1/runtime/company-turn',
            hdrs,
            {'owner': COMPANY_ID, 'agent': AGENT_COS, 'generation': 4, **settle_fixture},
        )
        self.assertEqual(status, 503)
        self.assertNotIn('raw-secret', str(res))

    # ── §4.4 Specialist (company_agent) Characterization Test ──

    async def test_specialist_company_agent_characterization_records_preexisting_bridge_gap(self):
        """Plan Rev 4 §4.4: run a valid specialist (company_agent) through the same seam.
        Host hermes_authority.py parses company_agent directly, while B:filtering.py:32
        (pre-existing gap) refuses audience='company_agent' with 503 authority_unavailable
        and B:app.py:309 refuses audience='company_agent' on /v1/runtime/start with 400."""
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp).resolve()
            control_dir = base / 'control'
            home_dir = base / 'homes'
            control_dir.mkdir()
            home_dir.mkdir()
            home_root = str(home_dir)
            spec_row = make_specialist_row(home_root=home_root)

            # 1. Host parser accepts the exact specialist row directly.
            sys.path.insert(0, str(HOST_DIR))
            try:
                import hermes_authority
                host_bridge = hermes_authority.HttpBridge(
                    'https://bridge.invalid',
                    TOKEN,
                    COMPUTER,
                    INC,
                    str(control_dir),
                    {'opaque': [home_root]},
                )
                parsed = host_bridge.binding(spec_row, COMPANY_ID)
                self.assertEqual(parsed.scope.audience_type, 'company_agent')
                self.assertEqual(parsed.scope.audience_id, AGENT_SPEC)
            finally:
                if str(HOST_DIR) in sys.path:
                    sys.path.remove(str(HOST_DIR))

            # 2. Bridge filtering.py refuses company_agent with 503 (both flag-off and flag-on).
            for allow_member in (False, True):
                with self.assertRaises(Failure) as ctx:
                    rows_for_owner([spec_row], self.enrollment, COMPANY_ID, allow_member=allow_member)
                self.assertEqual((ctx.exception.code, ctx.exception.status), ('authority_unavailable', 503))

            # 3. Bridge /v1/runtime/start refuses audience='company_agent' with 400 (both flag-off and flag-on).
            for flag in (False, True):
                bridge = Bridge(FakeS2RPC([spec_row]), [self.enrollment], company_s2_enabled=flag)
                status, res = await bridge.handle(
                    '/v1/runtime/start',
                    self.headers,
                    {'owner': COMPANY_ID, 'agent': AGENT_SPEC, 'generation': 4, 'audience': 'company_agent'},
                )
                self.assertEqual((status, res['error']['code']), (400, 'invalid_request'))

    # ── S1-B / 0672 Bridge v2 Health Acceptance & Overflow Refusal ──

    async def test_health_v2_complete_accepts_multi_room_and_rejects_overflow_and_overlap(self):
        seen_health = []

        async def health_reader(headers, payload):
            seen_health.append(payload)
            return {'profile': 'atum.company-host/1', 'health': {
                'schemaVersion': 1, 'recorded': True, 'restartPending': False, 'outsidePartition': False}}

        bridge = Bridge(
            self.rpc,
            [self.enrollment],
            company_health_read=health_reader,
            company_s2_enabled=True,
        )
        hdrs = {**self.headers, 'x-atum-runtime-credential': 'cred-company'}

        # v1 accepts up to 255 rooms and explicitly rejects 256 (no silent truncation).
        rooms_255 = [f'!r{i:04d}:example.invalid' for i in range(255)]
        rooms_256 = [f'!r{i:04d}:example.invalid' for i in range(256)]
        v1_base = {
            'owner': COMPANY_ID,
            'agent': AGENT_COS,
            'generation': 4,
            'schemaVersion': 1,
            'healthy': True,
            'pluginRevision': '2026.12.22-s1b',
            'imageLabel': True,
            'joinedRooms': rooms_255,
            'pendingInvites': [],
            'containerStartedAt': '2026-12-22T00:00:00Z',
        }
        status, res = await bridge.handle('/v1/runtime/company-health', hdrs, v1_base)
        self.assertEqual(status, 200, res)
        self.assertEqual(len(seen_health[-1]['joinedRooms']), 255)
        self.assertEqual(list(seen_health[-1].keys()), [
            'schemaVersion', 'healthy', 'pluginRevision', 'imageLabel',
            'joinedRooms', 'pendingInvites', 'containerStartedAt',
        ])

        status, res = await bridge.handle(
            '/v1/runtime/company-health', hdrs, {**v1_base, 'joinedRooms': rooms_256}
        )
        self.assertEqual(status, 400)
        self.assertEqual(res['error']['code'], 'health_room_overflow')

        status, res = await bridge.handle(
            '/v1/runtime/company-health', hdrs, {**v1_base, 'joinedRooms': [], 'pendingInvites': rooms_256}
        )
        self.assertEqual(status, 400)
        self.assertEqual(res['error']['code'], 'health_room_overflow')

        # v1 rejects `complete` key and rejects overlapping joined/invited rooms.
        for bad_v1 in (
            {**v1_base, 'complete': True},
            {**v1_base, 'joinedRooms': ['!dup:example.invalid'], 'pendingInvites': ['!dup:example.invalid']},
        ):
            status, res = await bridge.handle('/v1/runtime/company-health', hdrs, bad_v1)
            self.assertEqual(status, 400, bad_v1)
            self.assertEqual(res['error']['code'], 'invalid_request')

        # v2 complete accepts >256 rooms (up to 4096) with exact 8-key payload.
        rooms_300 = [f'!dm{i:04d}:example.invalid' for i in range(300)]
        invites_12 = [f'!inv{i:04d}:example.invalid' for i in range(12)]
        v2_base = {
            'owner': COMPANY_ID,
            'agent': AGENT_COS,
            'generation': 4,
            'schemaVersion': 2,
            'complete': True,
            'healthy': True,
            'pluginRevision': '2026.12.22-s1b',
            'imageLabel': True,
            'joinedRooms': rooms_300,
            'pendingInvites': invites_12,
            'containerStartedAt': '2026-12-22T00:00:00Z',
        }
        status, res = await bridge.handle('/v1/runtime/company-health', hdrs, v2_base)
        self.assertEqual(status, 200, res)
        self.assertEqual(list(seen_health[-1].keys()), [
            'schemaVersion', 'complete', 'healthy', 'pluginRevision', 'imageLabel',
            'joinedRooms', 'pendingInvites', 'containerStartedAt',
        ])
        self.assertEqual(seen_health[-1]['complete'], True)
        self.assertEqual(len(seen_health[-1]['joinedRooms']), 300)
        self.assertEqual(len(seen_health[-1]['pendingInvites']), 12)

        # v2 explicit overflow rejection: complete=False or >4096 rooms -> 400 health_room_overflow.
        status, res = await bridge.handle(
            '/v1/runtime/company-health', hdrs, {**v2_base, 'complete': False}
        )
        self.assertEqual(status, 400)
        self.assertEqual(res['error']['code'], 'health_room_overflow')

        rooms_4097 = [f'!big{i:05d}:example.invalid' for i in range(4097)]
        status, res = await bridge.handle(
            '/v1/runtime/company-health', hdrs, {**v2_base, 'joinedRooms': rooms_4097, 'pendingInvites': []}
        )
        self.assertEqual(status, 400)
        self.assertEqual(res['error']['code'], 'health_room_overflow')

        # v2 rejects non-bool complete, missing complete, extra keys, overlap, and schemaVersion=3.
        for bad_v2 in (
            {**v2_base, 'complete': 'true'},
            {k: v for k, v in v2_base.items() if k != 'complete'},
            {**v2_base, 'extra': 1},
            {**v2_base, 'schemaVersion': 3},
            {**v2_base, 'joinedRooms': ['!same:example.invalid'], 'pendingInvites': ['!same:example.invalid']},
        ):
            status, res = await bridge.handle('/v1/runtime/company-health', hdrs, bad_v2)
            self.assertEqual(status, 400, bad_v2)
            self.assertEqual(res['error']['code'], 'invalid_request')

    async def test_route_body_limit_and_bridge_accept_large_v2_health_payload_above_16kib(self):
        import importlib.util
        from app import ROUTE_BODY_LIMITS, create_app

        seen = []

        async def health_reader(headers, payload):
            seen.append(payload)
            return {'profile': 'atum.company-host/1', 'health': {
                'schemaVersion': 1, 'recorded': True, 'restartPending': False, 'outsidePartition': False}}

        bridge = Bridge(
            self.rpc,
            [self.enrollment],
            company_health_read=health_reader,
            company_s2_enabled=True,
        )
        # Both lists are independently bounded. Long, valid IDs exceed the old 512 KiB cap.
        rooms = [f'!room-{i:04d}-{"x" * 160}:example.invalid' for i in range(4096)]
        payload = {
            'owner': COMPANY_ID,
            'agent': AGENT_COS,
            'generation': 4,
            'schemaVersion': 2,
            'complete': True,
            'healthy': True,
            'pluginRevision': '2026.12.22-s1b',
            'imageLabel': True,
            'joinedRooms': rooms,
            'pendingInvites': [r.replace('!room', '!invite') for r in rooms],
            'containerStartedAt': '2026-12-22T00:00:00Z',
        }
        encoded_size = len(json.dumps(payload).encode('utf-8'))
        self.assertGreater(encoded_size, 524288)
        self.assertGreaterEqual(ROUTE_BODY_LIMITS['runtime/company-health'], encoded_size)

        status, res = await bridge.handle(
            '/v1/runtime/company-health',
            {**self.headers, 'x-atum-runtime-credential': 'cred-company'},
            payload,
        )
        self.assertEqual(status, 200, res)
        self.assertEqual(len(seen), 1)
        self.assertEqual(seen[0]['joinedRooms'], rooms)
        self.assertEqual(seen[0]['pendingInvites'], payload['pendingInvites'])

        if importlib.util.find_spec('fastapi') is not None:
            from fastapi.testclient import TestClient
            client = TestClient(create_app(bridge))
            resp = client.post(
                '/v1/runtime/company-health',
                headers={**self.headers, 'x-atum-runtime-credential': 'cred-company'},
                json=payload,
            )
            self.assertEqual(resp.status_code, 200, resp.text)
            self.assertEqual(len(seen), 2)
            self.assertEqual(seen[1], seen[0])


if __name__ == '__main__':
    unittest.main()
