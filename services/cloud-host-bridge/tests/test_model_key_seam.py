"""S1 (2026-12-12) real request-byte seam for the managed model-key pull.

Host JSON bytes -> bridge HTTP app (create_app) -> Bridge.handle -> token_pull.read ->
ShellTokenReader.post over a real loopback socket -> the real gateway FastAPI application under
uvicorn -> model_key.pull -> a disposable scratch Postgres (ATUM_S1_PG_BIN, synthetic schema
from services/gateway/tests/test_model_key_stop_sql.py).

The only substitution is transport security: the reader's mTLS HTTPSConnection is replaced by a
plaintext loopback HTTPConnection, so certificate handling is not exercised here. A concurrent stop
or binding change is injected while gateway custody is open.
"""
import hashlib
import http.client
import importlib.util
import json
import os
import socket
import sys
import threading
import time
import unittest
import uuid
from pathlib import Path
from unittest.mock import patch

HERE = Path(__file__).resolve()
sys.path.insert(0, str(HERE.parents[1]))
sys.path.insert(0, str(HERE.parents[2] / 'gateway'))
PG_BIN = os.environ.get('ATUM_S1_PG_BIN')

try:
    import fastapi, uvicorn, psycopg  # noqa: F401
    from fastapi.testclient import TestClient
    DEPENDENCIES = True
except ImportError:
    DEPENDENCIES = False


def gateway_fixture():
    spec = importlib.util.spec_from_file_location(
        's1_stop_sql', HERE.parents[2] / 'gateway/tests/test_model_key_stop_sql.py')
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


@unittest.skipUnless(PG_BIN and DEPENDENCIES, 'needs ATUM_S1_PG_BIN for local Postgres plus fastapi/uvicorn/psycopg')
class ModelKeyRequestByteSeam(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        from atum_gateway.model_key import Custody, application
        cls.fixture = gateway_fixture()
        cls.dsn = cls.fixture.start_postgres(cls)
        cls.hooks = []
        hooks = cls.hooks
        class Racing(Custody):
            def open(self, *args):
                plaintext = super().open(*args)
                while hooks:
                    hooks.pop(0)()
                return plaintext
        cls.custody = Racing(b's' * 32)
        sock = socket.socket()
        sock.bind(('127.0.0.1', 0))
        cls.port = sock.getsockname()[1]
        config = uvicorn.Config(application(cls.dsn, cls.custody), log_level='error', access_log=False)
        cls.server = uvicorn.Server(config)
        cls.thread = threading.Thread(target=cls.server.run, kwargs={'sockets': [sock]}, daemon=True)
        cls.thread.start()
        deadline = time.monotonic() + 10
        while not cls.server.started:
            if time.monotonic() > deadline:
                raise RuntimeError('gateway did not start')
            time.sleep(0.02)

    @classmethod
    def tearDownClass(cls):
        cls.server.should_exit = True
        cls.thread.join(5)

    def setUp(self):
        import test_http as base
        from app import Bridge, create_app
        from auth import Enrollment
        from token_pull import ShellTokenReader
        self.db = psycopg.connect(self.dsn, autocommit=True)
        self.addCleanup(self.db.close)
        self.fixture.reset_fixture(self.db)
        self.base = base
        self.row = dict(base.ROW, owner=str(uuid.uuid4()), agent=str(uuid.uuid4()),
                        computer=str(uuid.uuid4()), incarnation=str(uuid.uuid4()))
        self.rpc = base.FakeRPC()
        self.rpc.rows = [self.row]
        original = self.rpc.call
        async def rpc(name, params):
            if name == 'host_model_key_check':
                return True
            return await original(name, params)
        self.rpc.call = rpc
        self.bridge = Bridge(self.rpc, [Enrollment(self.row['computer'], self.row['incarnation'],
                             hashlib.sha256(base.TOKEN.encode()).hexdigest(), frozenset([self.row['owner']]))])
        reader = object.__new__(ShellTokenReader)
        reader.scheme, reader.host, reader.port, reader.path, reader.context = 'http', '127.0.0.1', self.port, '/v1/runtime/model-key', None
        self.bridge.model_read = reader
        self.client = TestClient(create_app(self.bridge))
        self.plain = {'chat': 'sk-or-' + 'h' * 32, 'video': 'sk-or-' + 'w' * 32}
        for purpose, char in (('chat', '1'), ('video', '2')):
            key = char * 64
            self.db.execute('insert into atum_private.hermes_usage_keys values (%s,%s,%s,%s,%s,%s,%s::jsonb)',
                            (key, self.row['owner'], self.row['agent'], 'owner', purpose,
                             self.custody.seal(self.plain[purpose], self.row['owner'], key), self.fixture.HEALTHY))
        self.hooks.clear()

    def tearDown(self):
        self.hooks.clear()

    def post(self, purpose):
        body = {k: self.row[k] for k in ('owner', 'agent', 'generation', 'computer', 'incarnation')}
        if purpose == 'video':
            body['purpose'] = 'video'
        raw = json.dumps(body, separators=(',', ':')).encode()
        headers = {'content-type': 'application/json', 'x-atum-contract-version': self.base.VERSION,
                   'authorization': 'Bearer ' + self.base.TOKEN, 'x-atum-computer': self.row['computer'],
                   'x-atum-incarnation': self.row['incarnation'], 'idempotency-key': str(uuid.uuid4())}
        reply = self.client.post('/v1/runtime/model-key', content=raw, headers=headers)
        return reply.status_code, reply.json(), reply.content

    def stop_payer(self):
        with psycopg.connect(self.dsn, autocommit=True) as operator:
            operator.execute("insert into atum_private.hermes_payer_stops values (%s,'synthetic_stop')", (self.row['owner'],))

    def test_healthy_pull_releases_each_purpose_over_real_bytes(self):
        for purpose, char in (('chat', '1'), ('video', '2')):
            status, body, _ = self.post(purpose)
            self.assertEqual(status, 200)
            self.assertEqual(body['data'], {'api_key': self.plain[purpose], 'key_hash': char * 64})

    def test_stop_during_custody_with_unchanged_binding_is_unavailable_and_releases_nothing(self):
        for purpose in ('chat', 'video'):
            with self.subTest(purpose=purpose):
                self.db.execute('truncate atum_private.hermes_payer_stops')
                self.hooks.append(self.stop_payer)
                status, body, raw = self.post(purpose)
                self.assertEqual((status, body['error']['code'], body['error']['kind']),
                                 (503, 'authority_unavailable', 'unavailable'))
                self.assertNotIn(self.plain[purpose].encode(), raw)
                # A stopped payer stays refused on the next pull, before custody opens.
                status, body, raw = self.post(purpose)
                self.assertEqual(status, 503)
                self.assertNotIn(self.plain[purpose].encode(), raw)

    def test_stop_with_binding_change_during_custody_is_denied_and_releases_nothing(self):
        for purpose in ('chat', 'video'):
            with self.subTest(purpose=purpose):
                self.db.execute('truncate atum_private.hermes_payer_stops')
                self.rpc.rows = [self.row]
                def race():
                    self.stop_payer()
                    self.rpc.rows = [dict(self.row, desired='stopped')]
                self.hooks.append(race)
                status, body, raw = self.post(purpose)
                self.assertEqual((status, body['error']),
                                 (403, {'kind': 'refused', 'code': 'binding_denied', 'retryable': False}))
                self.assertNotIn(self.plain[purpose].encode(), raw)


def _find_pg17_bin():
    import shutil
    for candidate in (
        os.environ.get('ATUM_S1_PG_BIN'),
        '/opt/homebrew/opt/postgresql@17/bin',
        str(Path(shutil.which('initdb')).parent) if shutil.which('initdb') else None,
    ):
        if candidate and (Path(candidate) / 'initdb').exists():
            return Path(candidate)
    return None


@unittest.skipUnless(_find_pg17_bin() and DEPENDENCIES and (HERE.parents[3] / 'supabase/migrations/0637_payment_authority_v1.sql').exists(),
                     'needs PostgreSQL 17, 0637 migration, and fastapi/uvicorn/psycopg')
class PaymentAuthorityRealByteSeam(unittest.TestCase):
    """BR-06: Real-bytes seam across real gateway (atum_gateway_billing), real bridge (atum_host_bridge),
    real ShellTokenReader over loopback socket, and real PG 17.11 (0001..0659 + both login scripts 2x)."""

    @classmethod
    def setUpClass(cls):
        import subprocess
        import tempfile
        from atum_gateway.model_key import Custody, application

        root = HERE.parents[3]
        pg_bin = _find_pg17_bin()
        env = {**os.environ, 'LC_ALL': 'en_US.UTF-8'}
        tmp = tempfile.TemporaryDirectory(prefix='atum-p2-seam-', dir='/tmp')
        cls.addClassCleanup(tmp.cleanup)
        base_dir = Path(tmp.name)
        data = base_dir / 'data'
        with socket.socket() as s:
            s.bind(('127.0.0.1', 0))
            pg_port = s.getsockname()[1]

        subprocess.run(
            [str(pg_bin / 'initdb'), '-D', str(data), '-U', 'postgres', '-A', 'trust', '--no-locale', '-E', 'UTF8'],
            check=True, capture_output=True, env=env,
        )
        (data / 'pg_hba.conf').write_text(
            'host all atum_host_bridge 127.0.0.1/32 scram-sha-256\n'
            'host all atum_gateway_billing 127.0.0.1/32 scram-sha-256\n'
            'host all postgres 127.0.0.1/32 trust\n'
            'local all postgres trust\n'
        )
        subprocess.run(
            [
                str(pg_bin / 'pg_ctl'), '-D', str(data), '-l', str(base_dir / 'pg.log'),
                '-o', f'-h 127.0.0.1 -p {pg_port} -k . -c timezone=UTC -c max_connections=50',
                '-w', 'start',
            ],
            check=True, capture_output=True, env=env,
        )
        cls.addClassCleanup(
            subprocess.run,
            [str(pg_bin / 'pg_ctl'), '-D', str(data), '-m', 'immediate', 'stop'],
            capture_output=True, env=env,
        )
        psql_base = [str(pg_bin / 'psql'), '-X', '-q', '-h', '127.0.0.1', '-p', str(pg_port), '-U', 'postgres', '-d', 'postgres', '-v', 'ON_ERROR_STOP=1']

        def exec_file(path, single_tx=False):
            cmd = [*psql_base, *(['-1'] if single_tx else []), '-f', str(path)]
            r = subprocess.run(cmd, text=True, capture_output=True, env=env, cwd=root)
            if r.returncode != 0:
                raise AssertionError(f'{path.name} failed: {r.stderr}')

        exec_file(root / 'scripts/cloud-native-bootstrap.sql')
        for mig in sorted((root / 'supabase/migrations').glob('[0-9][0-9][0-9][0-9]_*.sql')):
            if mig.name[:4] > '0659':
                continue
            if mig.name.startswith('0013'):
                body = '\n'.join(
                    line for line in mig.read_text().splitlines()
                    if not line.startswith('create extension if not exists pg_net ')
                    and line != 'create extension if not exists pg_cron;'
                )
                r = subprocess.run([*psql_base, '-1'], input=body, text=True, capture_output=True, env=env, cwd=root)
                if r.returncode != 0:
                    raise AssertionError(f'0013 failed: {r.stderr}')
            else:
                exec_file(mig, single_tx=True)

        bridge_pw = 'B' * 48
        billing_pw = 'G' * 48
        for idx in range(2):
            b_out = base_dir / f'bridge-{idx}.sql'
            subprocess.run(
                [sys.executable, str(root / 'deploy/activation/bridge-password.py'), '--sql-output', str(b_out)],
                check=True, capture_output=True, env={**env, 'BRIDGE_PW': bridge_pw}, cwd=root,
            )
            exec_file(b_out)
            g_out = base_dir / f'billing-{idx}.sql'
            subprocess.run(
                [sys.executable, str(root / 'deploy/activation/bridge-password.py'), '--login', 'billing', '--sql-output', str(g_out)],
                check=True, capture_output=True, env={**env, 'BILLING_PW': billing_pw}, cwd=root,
            )
            exec_file(g_out)

        cls.admin_dsn = f'postgresql://postgres@127.0.0.1:{pg_port}/postgres'
        cls.bridge_dsn = f'postgresql://atum_host_bridge:{bridge_pw}@127.0.0.1:{pg_port}/postgres'
        cls.billing_dsn = f'postgresql://atum_gateway_billing:{billing_pw}@127.0.0.1:{pg_port}/postgres'

        with psycopg.connect(cls.admin_dsn, autocommit=True) as admin:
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
                  values ('63770000-0000-4000-8000-000000000010', true, 50)
                  on conflict (id) do nothing;
                insert into atum_private.cloud_controller_credentials(controller, digest)
                  values ('63770000-0000-4000-8000-000000000010', repeat('c', 64))
                  on conflict do nothing;
                insert into atum_private.cloud_runtime_revisions(revision, capabilities, definition_revision, active)
                  values ('64d4840438', '["browser","files","models","shell"]', 7, true)
                  on conflict do nothing;
                """
            )
            cls.policy_digest = admin.execute('select policy_digest from atum_private.matrix_model_policy where singleton').fetchone()[0]

        cls.custody = Custody(b's' * 32)
        gw_sock = socket.socket()
        gw_sock.bind(('127.0.0.1', 0))
        cls.gw_port = gw_sock.getsockname()[1]
        config = uvicorn.Config(application(cls.billing_dsn, cls.custody), log_level='error', access_log=False)
        cls.server = uvicorn.Server(config)
        cls.thread = threading.Thread(target=cls.server.run, kwargs={'sockets': [gw_sock]}, daemon=True)
        cls.thread.start()
        deadline = time.monotonic() + 10
        while not cls.server.started:
            if time.monotonic() > deadline:
                raise RuntimeError('gateway did not start')
            time.sleep(0.02)

    @classmethod
    def tearDownClass(cls):
        cls.server.should_exit = True
        cls.thread.join(5)

    def test_br06_real_bytes_commit_decision_negotiated_pull_and_typed_refusals(self):
        from app import Bridge, PAYMENT_AUTHORITY_PROFILE, VERSION, create_app
        from auth import Enrollment
        from rpc import SQLRPC
        from token_pull import ShellTokenReader

        with psycopg.connect(self.admin_dsn, autocommit=True) as admin:
            tag = uuid.uuid4().hex[:8]
            comp = str(uuid.uuid4())
            inc = str(uuid.uuid4())
            token = f'seam-host-secret-{tag}-' + 'x' * 24
            digest = hashlib.sha256(token.encode()).hexdigest()
            owner, agent = admin.execute(
                """
                with p as (
                  select (atum.matrix_resolve_principal('https://seam0637.test', %s)->>'principal')::uuid as owner
                ),
                c as (
                  insert into atum_private.cloud_consent_epochs(owner, kind, disclosure_version)
                  select owner, 'cloud', 1 from p on conflict do nothing
                ),
                a as (
                  select p.owner, atum.matrix_assign_agent(p.owner, 'https://seam0637.test', %s, %s) as agent from p
                )
                select owner::text, agent::text from a
                """,
                (f'OWN-{tag}', f'AGT-{tag}', f'@agt-{tag}:seam0637.test'),
            ).fetchone()
            exec_id = str(uuid.uuid4())
            admin.execute(
                "insert into atum.matrix_executors(id, owner, agent, device, operation_id, state, kind) values (%s,%s,%s,%s,%s,'active','cloud')",
                (exec_id, owner, agent, f'DEV-{tag}', str(uuid.uuid4())),
            )
            admin.execute(
                """
                insert into atum_private.cloud_enrollments(owner, agent, kind, executor, controller, request_id, request_hash, disclosure_version, state, trust)
                values (%s,%s,'cloud',%s,'63770000-0000-4000-8000-000000000010',%s,%s,1,'active','trusted')
                """,
                (owner, agent, exec_id, str(uuid.uuid4()), 'e' * 64),
            )
            admin.execute('select atum.agent_runtime_host_register(%s,%s,%s)', (comp, inc, digest))
            admin.execute(
                """
                insert into atum_private.agent_runtime(agent, owner, runtime, generation, computer, incarnation, image, home_root, credential_binding)
                values (%s,%s,'hermes',1,%s,%s,'hermes:test',%s,'opaque')
                """,
                (agent, owner, comp, inc, f'/agents/{tag}'),
            )
            admin.execute(
                """
                insert into atum_private.video_generation_consents(owner, wording_version, locale, checkbox_sha256, disclosure_sha256, revision, confirmed_at, revoked_at)
                values (%s, 'minimax-video-v1', 'en', repeat('a', 64), repeat('b', 64), 1, clock_timestamp(), null)
                """,
                (owner,),
            )
            # Affirm managed choice via 1.4.
            admin.execute(
                'select atum.matrix_model_destination_write(%s,%s,%s::jsonb)',
                (owner, agent, json.dumps({
                    'profile': 'atum.model-choice/1.4',
                    'requestId': str(uuid.uuid4()),
                    'expectedRevision': 0,
                    'policyDigest': self.policy_digest,
                    'choice': {'destination': 'cloud', 'source': 'atum', 'model': 'nguyet-thuc', 'effort': 'medium'},
                })),
            )
            chat_kh = hashlib.sha256(uuid.uuid4().bytes).hexdigest()
            chat_plain = 'sk-or-' + 'p' * 32
            vid_kh = hashlib.sha256(uuid.uuid4().bytes).hexdigest()
            vid_plain = 'sk-or-' + 'v' * 32
            healthy = '{"final":false,"provider_disabled":false,"disable_reason":null,"applied_rev":4}'
            for kh, plain, purpose in ((chat_kh, chat_plain, 'chat'), (vid_kh, vid_plain, 'video')):
                admin.execute(
                    'insert into atum_private.hermes_usage_keys(key_hash, payer, agent, audience_type, audience_scope_id, purpose, sealed_key, state) values (%s,%s,%s,%s,%s,%s,%s,%s::jsonb)',
                    (kh, owner, agent, 'owner', owner, purpose, self.custody.seal(plain, owner, kh), healthy),
                )

            bridge = Bridge(SQLRPC(self.bridge_dsn), [Enrollment(comp, inc, digest, frozenset([owner]))])
            reader = object.__new__(ShellTokenReader)
            reader.scheme, reader.host, reader.port, reader.path, reader.context = 'http', '127.0.0.1', self.gw_port, '/v1/runtime/model-key', None
            bridge.model_read = reader
            client = TestClient(create_app(bridge))
            headers = {
                'content-type': 'application/json',
                'x-atum-contract-version': VERSION,
                'authorization': 'Bearer ' + token,
                'x-atum-computer': comp,
                'x-atum-incarnation': inc,
                'x-atum-host-profile': PAYMENT_AUTHORITY_PROFILE,
                'idempotency-key': str(uuid.uuid4()),
            }

            if True:
                # 1. Commit host profile via real bridge + SQLRPC.
                r_cmt = client.post('/v1/host/payment-authority/commit', headers=headers, content=b'{}')
                self.assertEqual(r_cmt.status_code, 200, r_cmt.text)
                self.assertEqual(r_cmt.json()['data'], {'profile': PAYMENT_AUTHORITY_PROFILE, 'cleanupArmed': False})

                # 2. Fetch real payment-authority decision via real bridge + REPEATABLE READ SQLRPC.
                r_dec = client.post(
                    '/v1/runtime/payment-authority',
                    headers=headers,
                    content=json.dumps({'owner': owner, 'agent': agent, 'generation': 1}, separators=(',', ':')).encode(),
                )
                self.assertEqual(r_dec.status_code, 200, r_dec.text)
                dec = r_dec.json()['data']
                self.assertEqual((dec['route'], dec['decision'], dec['managedKey']), ('managed', 'authorized', True))

                # 3. Pull chat key over real loopback bytes with authority -> 200 with exact plaintext & key_hash.
                key_body = {'owner': owner, 'agent': agent, 'generation': 1, 'computer': comp, 'incarnation': inc}
                r_key = client.post(
                    '/v1/runtime/model-key',
                    headers=headers,
                    content=json.dumps({**key_body, 'authority': {'profile': PAYMENT_AUTHORITY_PROFILE, 'decisionId': dec['decisionId']}}, separators=(',', ':')).encode(),
                )
                self.assertEqual(r_key.status_code, 200, r_key.text)
                self.assertEqual(r_key.json()['data'], {'api_key': chat_plain, 'key_hash': chat_kh})

                # 4. Legacy owner chat pull on committed computer -> gateway company_only -> 503 authority_unavailable, zero plaintext.
                r_leg = client.post('/v1/runtime/model-key', headers=headers, content=json.dumps(key_body, separators=(',', ':')).encode())
                self.assertEqual(r_leg.status_code, 503)
                self.assertEqual(r_leg.json()['error']['code'], 'authority_unavailable')
                self.assertNotIn(chat_plain.encode(), r_leg.content)

                # 5. Legacy video pull on committed computer -> 200 byte-identical!
                r_vid = client.post('/v1/runtime/model-key', headers=headers, content=json.dumps({**key_body, 'purpose': 'video'}, separators=(',', ':')).encode())
                self.assertEqual(r_vid.status_code, 200, r_vid.text)
                self.assertEqual(r_vid.json()['data'], {'api_key': vid_plain, 'key_hash': vid_kh})

                # 6. Typed 403 codes cross gateway -> bridge -> host bytes intact!
                # Stale decisionId -> payment_authority_changed 403.
                r_chg = client.post(
                    '/v1/runtime/model-key',
                    headers=headers,
                    content=json.dumps({**key_body, 'authority': {'profile': PAYMENT_AUTHORITY_PROFILE, 'decisionId': '0' * 64}}, separators=(',', ':')).encode(),
                )
                self.assertEqual((r_chg.status_code, r_chg.json()['error']),
                                 (403, {'kind': 'refused', 'code': 'payment_authority_changed', 'retryable': False}))
                self.assertNotIn(chat_plain.encode(), r_chg.content)

                # Withdraw managed selection -> payment_authority_denied 403.
                admin.execute(
                    'select atum.agent_managed_selection_withdraw(%s,%s,%s::jsonb)',
                    (owner, agent, json.dumps({'profile': PAYMENT_AUTHORITY_PROFILE, 'requestId': str(uuid.uuid4()), 'expectedRevision': 1})),
                )
                r_den = client.post(
                    '/v1/runtime/model-key',
                    headers=headers,
                    content=json.dumps({**key_body, 'authority': {'profile': PAYMENT_AUTHORITY_PROFILE, 'decisionId': dec['decisionId']}}, separators=(',', ':')).encode(),
                )
                self.assertEqual((r_den.status_code, r_den.json()['error']),
                                 (403, {'kind': 'refused', 'code': 'payment_authority_denied', 'retryable': False}))
                self.assertNotIn(chat_plain.encode(), r_den.content)

                # Add payer stop -> payer_stopped 403 (higher precedence than payment_authority_denied).
                admin.execute("insert into atum_private.hermes_payer_stops(payer, reason) values (%s, 'seam_stop')", (owner,))
                r_stp = client.post(
                    '/v1/runtime/model-key',
                    headers=headers,
                    content=json.dumps({**key_body, 'authority': {'profile': PAYMENT_AUTHORITY_PROFILE, 'decisionId': dec['decisionId']}}, separators=(',', ':')).encode(),
                )
                self.assertEqual((r_stp.status_code, r_stp.json()['error']),
                                 (403, {'kind': 'refused', 'code': 'payer_stopped', 'retryable': False}))
                self.assertNotIn(chat_plain.encode(), r_stp.content)


if __name__ == '__main__':
    unittest.main()
