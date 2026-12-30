"""Real PG 17.11 + real billing-login.sql (2x) tests for Payment Authority v1 gateway pull (GW-01..GW-14).

Starts a disposable native PostgreSQL 17.11 cluster, replays 0001..0637, runs
deploy/gateway/billing-login.sql twice, and exercises atum_gateway.model_key.application
and pull() connected as the real least-privilege `atum_gateway_billing` role.
"""
import concurrent.futures
import hashlib
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import uuid

ROOT = Path(__file__).resolve().parents[3]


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
BILLING_PW = 'G' * 48
HEALTHY_STATE = '{"final":false,"provider_disabled":false,"disable_reason":null,"applied_rev":4}'


def free_port():
    with socket.socket() as sock:
        sock.bind(('127.0.0.1', 0))
        return sock.getsockname()[1]


def start_migrated_pg(cls):
    import psycopg

    env = {**os.environ, 'LC_ALL': 'en_US.UTF-8'}
    tmp = tempfile.TemporaryDirectory(prefix='atum-p2-gw-sql-', dir='/tmp')
    cls.addClassCleanup(tmp.cleanup)
    base = Path(tmp.name)
    data = base / 'data'
    port = free_port()

    subprocess.run(
        [str(PG_BIN / 'initdb'), '-D', str(data), '-U', 'postgres', '-A', 'trust', '--no-locale', '-E', 'UTF8'],
        check=True, capture_output=True, env=env,
    )
    hba = data / 'pg_hba.conf'
    hba.write_text(
        'host all atum_gateway_billing 127.0.0.1/32 scram-sha-256\n'
        'host all postgres 127.0.0.1/32 trust\n'
        'local all postgres trust\n'
    )
    res = subprocess.run(
        [
            str(PG_BIN / 'pg_ctl'), '-D', str(data), '-l', str(base / 'pg.log'),
            '-o', f'-h 127.0.0.1 -p {port} -c timezone=UTC -c deadlock_timeout=100ms -c max_connections=50',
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
        if mig.name[:4] > '0637':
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

    # Apply real deploy/gateway/billing-login.sql TWICE via the real password renderer.
    for idx in range(2):
        out = base / f'billing-login-{idx}.sql'
        subprocess.run(
            [sys.executable, str(ROOT / 'deploy/activation/bridge-password.py'), '--login', 'billing', '--sql-output', str(out)],
            check=True, capture_output=True, env={**env, 'BILLING_PW': BILLING_PW}, cwd=ROOT,
        )
        exec_file(out)

    admin_dsn = f'postgresql://postgres@127.0.0.1:{port}/postgres'
    billing_dsn = f'postgresql://atum_gateway_billing:{BILLING_PW}@127.0.0.1:{port}/postgres'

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
              values ('63790000-0000-4000-8000-000000000010', true, 50)
              on conflict (id) do nothing;
            insert into atum_private.cloud_controller_credentials(controller, digest)
              values ('63790000-0000-4000-8000-000000000010', repeat('c', 64))
              on conflict do nothing;
            insert into atum_private.cloud_runtime_revisions(revision, capabilities, definition_revision, active)
              values ('64d4840438', '["browser","files","models","shell"]', 7, true)
              on conflict do nothing;
            """
        )
        policy_digest = admin.execute('select policy_digest from atum_private.matrix_model_policy where singleton').fetchone()[0]
        og_model, og_effort = admin.execute(
            """
            select model, case when efforts = '[]'::jsonb then 'medium' else efforts->>0 end
            from atum_private.provider_connection_models
            where provider = 'opencode_go' and active order by sort_order, model limit 1
            """
        ).fetchone()
        free_model, free_effort = admin.execute(
            """
            select model, case when efforts = '[]'::jsonb then 'medium' else efforts->>0 end
            from atum_private.provider_connection_models
            where provider = 'openrouter_free' and active order by sort_order, model limit 1
            """
        ).fetchone()
    return {
        'admin_dsn': admin_dsn,
        'billing_dsn': billing_dsn,
        'policy_digest': policy_digest,
        'og_model': og_model,
        'og_effort': og_effort,
        'free_model': free_model,
        'free_effort': free_effort,
        'psql_base': psql_base,
        'base': base,
        'env': env,
    }


@unittest.skipUnless(PG_BIN and (ROOT / 'supabase/migrations/0637_payment_authority_v1.sql').exists(), 'PostgreSQL 17 and 0637 migration required')
class GatewayPaymentAuthoritySqlTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.pg = start_migrated_pg(cls)

    def setUp(self):
        import psycopg
        from fastapi.testclient import TestClient
        from atum_gateway.model_key import Custody, application

        self.admin = psycopg.connect(self.pg['admin_dsn'], autocommit=True)
        self.addCleanup(self.admin.close)
        # Ensure policy starts unarmed for every test.
        self.admin.execute('update atum_private.payment_authority_policy set cleanup_armed = false, armed_at = null where singleton')
        self.open_count = 0
        self.open_hooks = []
        self.after_r2_hooks = []
        test = self
        real_custody = Custody(b'k' * 32)
        self.real_custody = real_custody

        class TrackingCustody:
            def open(inner, envelope, owner, key_hash):
                test.open_count += 1
                plaintext = real_custody.open(envelope, owner, key_hash)
                while test.open_hooks:
                    test.open_hooks.pop(0)()
                return plaintext

        self.custody = TrackingCustody()
        self.client = self.enterContext(TestClient(application(self.pg['billing_dsn'], self.custody)))

    def create_owner_agent(self, tag=None, *, committed=False, video_consent=False):
        tag = tag or uuid.uuid4().hex[:10]
        comp = str(uuid.uuid4())
        inc = str(uuid.uuid4())
        token = f'host-secret-{tag}-' + 'x' * 24
        digest = hashlib.sha256(token.encode()).hexdigest()
        owner, agent = self.admin.execute(
            """
            with p as (
              select (atum.matrix_resolve_principal('https://gw0637.test', %s)->>'principal')::uuid as owner
            ),
            c as (
              insert into atum_private.cloud_consent_epochs(owner, kind, disclosure_version)
              select owner, 'cloud', 1 from p on conflict do nothing
            ),
            a as (
              select p.owner, atum.matrix_assign_agent(p.owner, 'https://gw0637.test', %s, %s) as agent from p
            )
            select owner::text, agent::text from a
            """,
            (f'OWN-{tag}', f'AGT-{tag}', f'@agt-{tag}:gw0637.test'),
        ).fetchone()
        exec_id = str(uuid.uuid4())
        self.admin.execute(
            "insert into atum.matrix_executors(id, owner, agent, device, operation_id, state, kind) values (%s,%s,%s,%s,%s,'active','cloud')",
            (exec_id, owner, agent, f'DEV-{tag}', str(uuid.uuid4())),
        )
        self.admin.execute(
            """
            insert into atum_private.cloud_enrollments(owner, agent, kind, executor, controller, request_id, request_hash, disclosure_version, state, trust)
            values (%s,%s,'cloud',%s,'63790000-0000-4000-8000-000000000010',%s,%s,1,'active','trusted')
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
        if committed:
            self.admin.execute('select atum.host_payment_authority_commit(%s,%s,%s)', (comp, inc, digest))
        if video_consent:
            self.admin.execute(
                """
                insert into atum_private.video_generation_consents(owner, wording_version, locale, checkbox_sha256, disclosure_sha256, revision, confirmed_at, revoked_at)
                values (%s, 'minimax-video-v1', 'en', repeat('a', 64), repeat('b', 64), 1, clock_timestamp(), null)
                on conflict (owner) do update set wording_version = 'minimax-video-v1', confirmed_at = clock_timestamp(), revoked_at = null
                """,
                (owner,),
            )
        return {
            'owner': owner,
            'agent': agent,
            'computer': comp,
            'incarnation': inc,
            'generation': 1,
            'token': token,
            'digest': digest,
        }

    def insert_key(self, payer, agent, *, audience='owner', purpose='chat', state=HEALTHY_STATE, key_hash=None, plain=None):
        key_hash = key_hash or hashlib.sha256(uuid.uuid4().bytes).hexdigest()
        plain = plain or ('sk-or-' + uuid.uuid4().hex)
        sealed = self.real_custody.seal(plain, payer, key_hash)
        scope_id = payer
        self.admin.execute(
            'insert into atum_private.hermes_usage_keys(key_hash, payer, agent, audience_type, audience_scope_id, purpose, sealed_key, state) values (%s,%s,%s,%s,%s,%s,%s,%s::jsonb)',
            (key_hash, payer, agent, audience, scope_id, purpose, sealed, state),
        )
        return key_hash, plain

    def affirm_managed(self, fx, expected_rev=0, model='nguyet-thuc', effort='medium'):
        payload = {
            'profile': 'atum.model-choice/1.4',
            'requestId': str(uuid.uuid4()),
            'expectedRevision': expected_rev,
            'policyDigest': self.pg['policy_digest'],
            'choice': {'destination': 'cloud', 'source': 'atum', 'model': model, 'effort': effort},
        }
        res = self.admin.execute(
            'select atum.matrix_model_destination_write(%s,%s,%s::jsonb)',
            (fx['owner'], fx['agent'], json.dumps(payload)),
        ).fetchone()[0]
        self.assertNotIn('_modelChoiceError', res, res)
        return res

    def withdraw_managed(self, fx, expected_rev):
        payload = {
            'profile': 'atum.payment-authority/1',
            'requestId': str(uuid.uuid4()),
            'expectedRevision': expected_rev,
        }
        res = self.admin.execute(
            'select atum.agent_managed_selection_withdraw(%s,%s,%s::jsonb)',
            (fx['owner'], fx['agent'], json.dumps(payload)),
        ).fetchone()[0]
        self.assertNotIn('_modelChoiceError', res, res)
        return res

    def decision(self, fx):
        with self.admin.transaction():
            self.admin.execute('set transaction isolation level repeatable read')
            return self.admin.execute(
                'select atum.host_payment_authority(%s,%s,%s,%s,%s,%s)',
                (fx['computer'], fx['incarnation'], fx['digest'], fx['owner'], fx['agent'], fx['generation']),
            ).fetchone()[0]

    def post_key(self, fx, *, purpose=None, authority=None):
        from atum_gateway.model_key import VERSION

        body = {k: fx[k] for k in ('owner', 'agent', 'generation', 'computer', 'incarnation')}
        if purpose is not None:
            body['purpose'] = purpose
        if authority is not None:
            body['authority'] = authority
        headers = {
            'x-atum-host-bridge-contract': VERSION,
            'authorization': 'Bearer ' + fx['token'],
            'content-type': 'application/json',
        }
        return self.client.post('/v1/runtime/model-key', headers=headers, content=json.dumps(body))

    def test_gw01_gw02_legacy_chat_and_video_byte_identical(self):
        fx_uncommitted = self.create_owner_agent(committed=False, video_consent=True)
        chat_kh, chat_plain = self.insert_key(fx_uncommitted['owner'], fx_uncommitted['agent'], purpose='chat')
        vid_kh, vid_plain = self.insert_key(fx_uncommitted['owner'], fx_uncommitted['agent'], purpose='video')

        # GW-01: Legacy chat pull on uncommitted computer, real billing login.
        r = self.post_key(fx_uncommitted)
        self.assertEqual(r.status_code, 200, r.text)
        self.assertEqual(r.json(), {'api_key': chat_plain, 'key_hash': chat_kh})

        # GW-02: Legacy video pull on uncommitted and committed computer.
        r_vid_u = self.post_key(fx_uncommitted, purpose='video')
        self.assertEqual(r_vid_u.status_code, 200, r_vid_u.text)
        self.assertEqual(r_vid_u.json(), {'api_key': vid_plain, 'key_hash': vid_kh})

        self.admin.execute(
            'select atum.host_payment_authority_commit(%s,%s,%s)',
            (fx_uncommitted['computer'], fx_uncommitted['incarnation'], fx_uncommitted['digest']),
        )
        r_vid_c = self.post_key(fx_uncommitted, purpose='video')
        self.assertEqual(r_vid_c.status_code, 200, r_vid_c.text)
        self.assertEqual(r_vid_c.json(), {'api_key': vid_plain, 'key_hash': vid_kh})

    def test_gw03_gw04_gw09_gw13_negotiated_authorized_denied_cross_agent_and_ineligible(self):
        fx = self.create_owner_agent(committed=True)
        kh, plain = self.insert_key(fx['owner'], fx['agent'], purpose='chat')

        # GW-04 (selection_required): no managed row yet -> 403, custody never opened.
        d_req = self.decision(fx)
        self.assertEqual((d_req['decision'], d_req['reason']), ('denied', 'selection_required'))
        r = self.post_key(fx, authority={'profile': 'atum.payment-authority/1', 'decisionId': d_req['decisionId']})
        self.assertEqual(r.status_code, 403)
        self.assertEqual(r.json(), {'error': {'kind': 'refused', 'code': 'payment_authority_denied', 'retryable': False}})
        self.assertEqual(self.open_count, 0)

        # GW-04 (provenance_unknown): legacy 1.1 managed choice row with no affirmation.
        self.admin.execute(
            "insert into atum_private.matrix_model_choices(owner,agent,revision,model,effort,policy_digest) values (%s,%s,1,'nguyet-thuc','medium',%s)",
            (fx['owner'], fx['agent'], self.pg['policy_digest']),
        )
        d_unk = self.decision(fx)
        self.assertEqual((d_unk['decision'], d_unk['reason']), ('denied', 'provenance_unknown'))
        r = self.post_key(fx, authority={'profile': 'atum.payment-authority/1', 'decisionId': d_unk['decisionId']})
        self.assertEqual((r.status_code, r.json()['error']['code']), (403, 'payment_authority_denied'))
        self.assertEqual(self.open_count, 0)

        # GW-03: Affirm managed choice -> negotiated pull succeeds, custody opened ONCE.
        self.affirm_managed(fx, expected_rev=1)
        d_ok = self.decision(fx)
        self.assertEqual((d_ok['decision'], d_ok['managedKey']), ('authorized', True))
        r = self.post_key(fx, authority={'profile': 'atum.payment-authority/1', 'decisionId': d_ok['decisionId']})
        self.assertEqual(r.status_code, 200, r.text)
        self.assertEqual(r.json(), {'api_key': plain, 'key_hash': kh})
        self.assertEqual(self.open_count, 1)

        # GW-09: Another agent presents the first agent's decisionId -> 403.
        fx_b = self.create_owner_agent(committed=True)
        self.insert_key(fx_b['owner'], fx_b['agent'], purpose='chat')
        self.affirm_managed(fx_b, expected_rev=0)
        r_cross = self.post_key(fx_b, authority={'profile': 'atum.payment-authority/1', 'decisionId': d_ok['decisionId']})
        self.assertEqual(r_cross.status_code, 403)
        self.assertEqual(r_cross.json()['error']['code'], 'payment_authority_changed')
        self.assertEqual(self.open_count, 1)

        # GW-04 (plan authorized -> managedKey=false -> payment_authority_denied).
        self.admin.execute(
            """
            select atum.provider_connection_connect(%s, jsonb_build_object(
              'profile','atum.provider-connections/1','provider','opencode_go',
              'requestId',gen_random_uuid(),'secretCiphertext','v1.'||repeat('A',16)||'.'||repeat('B',22)||'.'||repeat('C',32),'keyVersion',1))
            """,
            (fx['owner'],),
        )
        plan_payload = {
            'profile': 'atum.model-choice/1.4',
            'requestId': str(uuid.uuid4()),
            'expectedRevision': 2,
            'policyDigest': self.pg['policy_digest'],
            'choice': {'destination': 'cloud', 'source': 'opencode_go', 'model': self.pg['og_model'], 'effort': self.pg['og_effort']},
        }
        res_plan = self.admin.execute(
            'select atum.matrix_model_destination_write(%s,%s,%s::jsonb)',
            (fx['owner'], fx['agent'], json.dumps(plan_payload)),
        ).fetchone()[0]
        self.assertNotIn('_modelChoiceError', res_plan, res_plan)
        d_plan = self.decision(fx)
        self.assertEqual((d_plan['route'], d_plan['decision'], d_plan['managedKey']), ('plan', 'authorized', False))
        r_plan = self.post_key(fx, authority={'profile': 'atum.payment-authority/1', 'decisionId': d_plan['decisionId']})
        self.assertEqual((r_plan.status_code, r_plan.json()['error']['code']), (403, 'payment_authority_denied'))
        self.assertEqual(self.open_count, 1)

        # GW-04 (free authorized -> managedKey=false -> payment_authority_denied).
        self.admin.execute(
            'select atum.provider_connection_connect(%s, %s::jsonb)',
            (fx['owner'], json.dumps({
                'profile': 'atum.provider-connections/1',
                'provider': 'openrouter_free',
                'requestId': str(uuid.uuid4()),
                'secretCiphertext': 'v1.' + 'A' * 16 + '.' + 'B' * 22 + '.' + 'C' * 32,
                'keyVersion': 1,
                'keyHash': 'f' * 64,
            })),
        )
        free_payload = {
            'profile': 'atum.model-choice/1.4',
            'requestId': str(uuid.uuid4()),
            'expectedRevision': 3,
            'policyDigest': self.pg['policy_digest'],
            'choice': {'destination': 'cloud', 'source': 'openrouter_free', 'model': self.pg['free_model'], 'effort': self.pg['free_effort']},
        }
        res_free = self.admin.execute(
            'select atum.matrix_model_destination_write(%s,%s,%s::jsonb)',
            (fx['owner'], fx['agent'], json.dumps(free_payload)),
        ).fetchone()[0]
        self.assertNotIn('_modelChoiceError', res_free, res_free)
        d_free = self.decision(fx)
        self.assertEqual((d_free['route'], d_free['decision'], d_free['managedKey']), ('free', 'authorized', False))
        r_free = self.post_key(fx, authority={'profile': 'atum.payment-authority/1', 'decisionId': d_free['decisionId']})
        self.assertEqual((r_free.status_code, r_free.json()['error']['code']), (403, 'payment_authority_denied'))
        self.assertEqual(self.open_count, 1)

        # Re-affirm managed choice, then test GW-04 (selection_withdrawn) and GW-13 (managed_ineligible).
        self.affirm_managed(fx, expected_rev=4)
        d_aff2 = self.decision(fx)
        self.assertEqual(d_aff2['decision'], 'authorized')

        # GW-13: Eligibility lost (cloud consent revoked) while key is still funded -> 403, custody not opened.
        self.admin.execute("delete from atum_private.cloud_consent_epochs where owner = %s and kind = 'cloud'", (fx['owner'],))
        d_inelig = self.decision(fx)
        self.assertEqual((d_inelig['decision'], d_inelig['reason']), ('denied', 'managed_ineligible'))
        r_inelig = self.post_key(fx, authority={'profile': 'atum.payment-authority/1', 'decisionId': d_aff2['decisionId']})
        self.assertEqual((r_inelig.status_code, r_inelig.json()['error']['code']), (403, 'payment_authority_denied'))
        self.assertEqual(self.open_count, 1)

        # Restore consent, withdraw explicitly -> selection_withdrawn -> 403.
        self.admin.execute("insert into atum_private.cloud_consent_epochs(owner, kind, disclosure_version) values (%s, 'cloud', 1)", (fx['owner'],))
        self.withdraw_managed(fx, expected_rev=d_aff2['selectionRevision'])
        d_wd = self.decision(fx)
        self.assertEqual((d_wd['decision'], d_wd['reason']), ('denied', 'selection_withdrawn'))
        r_wd = self.post_key(fx, authority={'profile': 'atum.payment-authority/1', 'decisionId': d_wd['decisionId']})
        self.assertEqual((r_wd.status_code, r_wd.json()['error']['code']), (403, 'payment_authority_denied'))
        self.assertEqual(self.open_count, 1)

    def test_gw05_concurrent_commit_between_r1_and_r2_returns_403_no_key(self):
        fx = self.create_owner_agent(committed=True)
        _, plain = self.insert_key(fx['owner'], fx['agent'], purpose='chat')
        self.affirm_managed(fx, expected_rev=0)
        d_ok = self.decision(fx)

        # Inject a real withdrawal commit from the admin connection while custody.open runs (between r1 and r2).
        self.open_hooks.append(lambda: self.withdraw_managed(fx, expected_rev=1))
        r = self.post_key(fx, authority={'profile': 'atum.payment-authority/1', 'decisionId': d_ok['decisionId']})
        self.assertEqual(r.status_code, 403, r.text)
        self.assertEqual(r.json(), {'error': {'kind': 'refused', 'code': 'payment_authority_denied', 'retryable': False}})
        self.assertNotIn(plain, r.text)

    def test_gw06_typed_key_states_and_strict_precedence(self):
        fx = self.create_owner_agent(committed=True)
        self.affirm_managed(fx, expected_rev=0)
        d_ok = self.decision(fx)
        auth = {'profile': 'atum.payment-authority/1', 'decisionId': d_ok['decisionId']}

        # 1. key_not_provisioned (no key row)
        r = self.post_key(fx, authority=auth)
        self.assertEqual((r.status_code, r.json()['error']['code']), (403, 'key_not_provisioned'))

        # 2. key_cap_unconfirmed (applied_rev = -1)
        kh, _ = self.insert_key(
            fx['owner'], fx['agent'],
            state='{"final":false,"provider_disabled":false,"disable_reason":null,"applied_rev":-1}',
        )
        r = self.post_key(fx, authority=auth)
        self.assertEqual((r.status_code, r.json()['error']['code']), (403, 'key_cap_unconfirmed'))

        # 3. key_disabled beats key_cap_unconfirmed
        self.admin.execute(
            "update atum_private.hermes_usage_keys set state = state || '{\"provider_disabled\":true}' where key_hash = %s",
            (kh,),
        )
        r = self.post_key(fx, authority=auth)
        self.assertEqual((r.status_code, r.json()['error']['code']), (403, 'key_disabled'))

        # 4. payment_authority_changed beats key_disabled / key_not_provisioned
        r = self.post_key(fx, authority={'profile': 'atum.payment-authority/1', 'decisionId': '0' * 64})
        self.assertEqual((r.status_code, r.json()['error']['code']), (403, 'payment_authority_changed'))

        # 5. payment_authority_denied beats payment_authority_changed
        self.withdraw_managed(fx, expected_rev=1)
        r = self.post_key(fx, authority={'profile': 'atum.payment-authority/1', 'decisionId': '0' * 64})
        self.assertEqual((r.status_code, r.json()['error']['code']), (403, 'payment_authority_denied'))

        # 6. payer_stopped beats payment_authority_denied
        self.admin.execute("insert into atum_private.hermes_payer_stops(payer, reason) values (%s, 'synthetic_stop')", (fx['owner'],))
        r = self.post_key(fx, authority={'profile': 'atum.payment-authority/1', 'decisionId': '0' * 64})
        self.assertEqual((r.status_code, r.json()['error']['code']), (403, 'payer_stopped'))

        # 7. binding_denied beats payer_stopped
        r = self.post_key({**fx, 'generation': 999}, authority={'profile': 'atum.payment-authority/1', 'decisionId': '0' * 64})
        self.assertEqual((r.status_code, r.json()['error']['code']), (403, 'binding_denied'))

    def test_gw07_malformed_authority_returns_legacy_503(self):
        fx = self.create_owner_agent(committed=True)
        self.insert_key(fx['owner'], fx['agent'], purpose='chat')
        r = self.post_key(fx, authority={'profile': 'atum.payment-authority/1', 'decisionId': 'not-hex'})
        self.assertEqual(r.status_code, 503)
        self.assertEqual(r.json(), {'error': 'model_key_unavailable'})

    def test_gw08_legacy_owner_refused_and_company_released_when_committed_or_armed(self):
        # 1. Committed computer (unarmed): legacy owner chat pull refused (legacy 503), company pull released (200).
        fx_owner = self.create_owner_agent(committed=True)
        _, owner_plain = self.insert_key(fx_owner['owner'], fx_owner['agent'], audience='owner', purpose='chat')

        fx_company = self.create_owner_agent(committed=True)
        co_kh, co_plain = self.insert_key(fx_company['owner'], fx_company['agent'], audience='company', purpose='chat')

        r_own = self.post_key(fx_owner)
        self.assertEqual(r_own.status_code, 503)
        self.assertEqual(r_own.json(), {'error': 'model_key_unavailable'})
        self.assertNotIn(owner_plain, r_own.text)

        r_co = self.post_key(fx_company)
        self.assertEqual(r_co.status_code, 200, r_co.text)
        self.assertEqual(r_co.json(), {'api_key': co_plain, 'key_hash': co_kh})

        # 2. Uncommitted computer + armed policy: legacy owner refused (legacy 503), company released (200).
        fx_uncommitted = self.create_owner_agent(committed=False)
        self.insert_key(fx_uncommitted['owner'], fx_uncommitted['agent'], audience='owner', purpose='chat')
        fx_company_uncommitted = self.create_owner_agent(committed=False)
        co2_kh, co2_plain = self.insert_key(fx_company_uncommitted['owner'], fx_company_uncommitted['agent'], audience='company', purpose='chat')
        self.admin.execute('update atum_private.payment_authority_policy set cleanup_armed = true, armed_at = clock_timestamp() where singleton')

        r_own2 = self.post_key(fx_uncommitted)
        self.assertEqual((r_own2.status_code, r_own2.json()), (503, {'error': 'model_key_unavailable'}))
        r_co2 = self.post_key(fx_company_uncommitted)
        self.assertEqual(r_co2.status_code, 200, r_co2.text)
        self.assertEqual(r_co2.json(), {'api_key': co2_plain, 'key_hash': co2_kh})

    def test_gw10_guest_and_company_pilot_sql_paths_unchanged_for_billing_login(self):
        import psycopg

        fx = self.create_owner_agent(committed=True)
        with psycopg.connect(self.pg['billing_dsn'], autocommit=True) as billing_conn:
            # host_model_key_check (used by guest_dispatch.py:30) still callable by atum_gateway_billing.
            ok = billing_conn.execute(
                'select atum.host_model_key_check(%s,%s,%s,%s,%s,%s)',
                (fx['computer'], fx['incarnation'], fx['digest'], fx['owner'], fx['agent'], fx['generation']),
            ).fetchone()[0]
            self.assertTrue(ok)
            # company_pilot_key_ready (retained in billing-login.sql for pre-0613 fallback) still callable by atum_gateway_billing.
            ready = billing_conn.execute(
                'select atum.company_pilot_key_ready(%s,%s)',
                (fx['owner'], fx['agent']),
            ).fetchone()[0]
            self.assertIsInstance(ready, bool)

    def test_gw11_commit_immediately_after_r2_is_last_check_boundary(self):
        fx = self.create_owner_agent(committed=True)
        kh, plain = self.insert_key(fx['owner'], fx['agent'], purpose='chat')
        self.affirm_managed(fx, expected_rev=0)
        d_ok = self.decision(fx)
        auth = {'profile': 'atum.payment-authority/1', 'decisionId': d_ok['decisionId']}

        r1 = self.post_key(fx, authority=auth)
        self.assertEqual(r1.status_code, 200, r1.text)
        self.assertEqual(r1.json(), {'api_key': plain, 'key_hash': kh})
        # Commit right after release completes; next pull refuses with 403.
        self.withdraw_managed(fx, expected_rev=1)
        r2 = self.post_key(fx, authority=auth)
        self.assertEqual((r2.status_code, r2.json()['error']['code']), (403, 'payment_authority_denied'))

    def test_gw12_billing_login_before_reprovisioning_returns_generic_503(self):
        fx = self.create_owner_agent(committed=True)
        self.insert_key(fx['owner'], fx['agent'], purpose='chat')
        self.affirm_managed(fx, expected_rev=0)
        d_ok = self.decision(fx)

        # Simulate pre-P2 billing login without EXECUTE on atum.host_key_release.
        self.admin.execute('revoke execute on function atum.host_key_release(uuid,uuid,text,uuid,uuid,bigint,text,text) from atum_gateway_billing')
        try:
            r_neg = self.post_key(fx, authority={'profile': 'atum.payment-authority/1', 'decisionId': d_ok['decisionId']})
            self.assertEqual(r_neg.status_code, 503)
            self.assertEqual(r_neg.json(), {'error': 'model_key_unavailable'})
            r_leg = self.post_key(fx)
            self.assertEqual(r_leg.status_code, 503)
            self.assertEqual(r_leg.json(), {'error': 'model_key_unavailable'})
        finally:
            self.admin.execute('grant execute on function atum.host_key_release(uuid,uuid,text,uuid,uuid,bigint,text,text) to atum_gateway_billing')

    def test_gw14_commit_during_release_call_yields_503_or_r2_403_and_zero_key_release(self):
        import psycopg

        fx = self.create_owner_agent(committed=True)
        kh, plain = self.insert_key(fx['owner'], fx['agent'], purpose='chat')
        self.affirm_managed(fx, expected_rev=0)
        d_ok = self.decision(fx)
        auth = {'profile': 'atum.payment-authority/1', 'decisionId': d_ok['decisionId']}

        # Hold exclusive atum.answering:<agent> lock so r1 takes its REPEATABLE READ snapshot
        # and then waits on the advisory lock while a second session disables the key and commits.
        blocker = psycopg.connect(self.pg['admin_dsn'], autocommit=False)
        try:
            blocker.execute("select pg_advisory_xact_lock(hashtextextended('atum.answering:' || %s, 0))", (fx['agent'],))
            with concurrent.futures.ThreadPoolExecutor(max_workers=1) as pool:
                fut = pool.submit(self.post_key, fx, authority=auth)
                # Wait until the billing backend is blocked on the advisory lock inside host_key_release.
                deadline = time.monotonic() + 8.0
                blocked = False
                while time.monotonic() < deadline:
                    row = self.admin.execute(
                        """
                        select 1 from pg_stat_activity
                        where usename = 'atum_gateway_billing'
                          and wait_event_type = 'Lock'
                          and query like '%host_key_release%'
                        """
                    ).fetchone()
                    if row is not None:
                        blocked = True
                        break
                    time.sleep(0.02)
                self.assertTrue(blocked, 'expected host_key_release to block on answering lock after REPEATABLE READ snapshot')
                # Commit a key disable AFTER r1's snapshot began, then release the advisory lock.
                self.admin.execute(
                    "update atum_private.hermes_usage_keys set state = state || '{\"provider_disabled\":true}' where key_hash = %s",
                    (kh,),
                )
                blocker.commit()
                reply = fut.result(timeout=15)
        finally:
            blocker.close()

        # Must be either generic 503 (SQLSTATE 40001 serialization failure) or 403 from r2; NEVER 200 or plaintext.
        self.assertIn(reply.status_code, (403, 503), reply.text)
        self.assertNotIn(plain, reply.text)
        if reply.status_code == 503:
            self.assertEqual(reply.json(), {'error': 'model_key_unavailable'})
        else:
            self.assertEqual(reply.json(), {'error': {'kind': 'refused', 'code': 'key_disabled', 'retryable': False}})


if __name__ == '__main__':
    unittest.main()
