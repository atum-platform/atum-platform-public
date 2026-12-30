from contextlib import nullcontext
from pathlib import Path
from unittest.mock import Mock, patch
import unittest
from atum_gateway import usage_billing as billing
from atum_gateway.model_key import Custody


def running_runtime(default):
    # provision() rechecks the active payer and Hermes runtime before any
    # provider HTTP effect (the 0489/D2 deletion fence); answer it as allowed.
    def value(conn, sql, args=None):
        return True if 'hermes_runtime_enrollment_allowed' in sql else default
    return value


class ProvisionTests(unittest.TestCase):
    def setUp(self):
        self.conn=Mock()
        self.conn.transaction.return_value=nullcontext()
        self.conn.execute.return_value.fetchone.return_value=None
        self.provider=Mock()
        self.provider.owner_keys.return_value=[]
        self.provider.create.return_value={'key':'sk-or-'+'x'*32,'data':{'hash':'a'*64}}
        self.custody=Mock()
        self.custody.seal.return_value='v1.sealed'

    def provision(self, models=None):
        with patch.object(billing,'locked',return_value=nullcontext()), \
             patch.object(billing,'value',side_effect=running_runtime(0)), \
             patch.object(billing,'enroll') as enroll, patch.object(billing,'drain') as drain:
            key=billing.provision(self.conn,'owner','agent',self.provider,self.custody,models or ['test/model'])
            return key,enroll,drain

    def test_seals_before_cap_raise_and_enrolls_once(self):
        key,enroll,drain=self.provision()
        self.assertEqual(key,'a'*64)
        enroll.assert_called_once()
        self.custody.seal.assert_called_once_with('sk-or-'+'x'*32,'owner','a'*64)
        drain.assert_called_once()

    def test_new_key_guard_contains_both_managed_media_models(self):
        models = billing.model_allowlist(Path(__file__).resolve().parents[1])
        self.provision(models)
        assigned = self.provider.guard.call_args.args[1]
        self.assertIn('google/gemini-3.1-flash-image', assigned)
        self.assertIn('google/gemini-3.8-flash', assigned)

    def test_crashed_create_orphan_is_disabled_before_replacement(self):
        self.provider.owner_keys.return_value=['b'*64]
        self.provider.read.return_value={'hash':'b'*64,'limit':0,'disabled':True}
        self.provision()
        self.provider.write.assert_called_once_with('b'*64,0,True)

    def test_unconfirmed_orphan_disable_refuses_creation(self):
        self.provider.owner_keys.return_value=['b'*64]
        self.provider.read.return_value={'hash':'b'*64,'limit':0,'disabled':False}
        with self.assertRaises(ValueError): self.provision()
        self.provider.create.assert_not_called()

    def test_sealing_failure_disables_key(self):
        self.custody.seal.side_effect=ValueError('synthetic failure')
        with self.assertRaises(ValueError): self.provision()
        self.provider.write.assert_called_once_with('a'*64,0,True)

    def test_existing_sealed_key_is_idempotent(self):
        self.conn.execute.return_value.fetchone.return_value=('a'*64,'v1.sealed')
        self.assertEqual(self.provision()[0],'a'*64)
        self.provider.create.assert_not_called()

    def test_media_billed_cost_reaches_native_ledger_after_delivery_failure(self):
        from atum_gateway.settlement import State, MICRO, money
        state = State('owner', 'owner', 'owner', 'a'*64, money(10*MICRO),
                      applied_limit=2*MICRO, applied_rev=0)
        charges = []
        def value(conn, sql, args=None):
            if sql.startswith('select ledger.charge'):
                charges.append(args)
                return 'ledger-operation'
            if 'usage_model' in sql: return True
            return 0
        with patch.object(billing, 'locked', return_value=nullcontext()), \
             patch.object(billing, 'db_clock', return_value=100), \
             patch.object(billing, 'load', return_value=state) as load, \
             patch.object(billing, 'save') as save, patch.object(billing, 'value', side_effect=value):
            # Management USD counter is available even when image delivery is 413.
            audit = billing.settlement(self.conn, state.key_hash, '0.075')
            self.assertEqual(audit['debit_micro_protons'], money(75000))
            self.assertEqual(charges[0][0:2], ('owner', money(75000)))
            load.return_value = save.call_args.args[1]
            billing.settlement(self.conn, state.key_hash, '0.075')
            self.assertEqual(len(charges), 1)

    def test_catalog_uses_priced_upstream_routes(self):
        models=billing.model_allowlist(Path(__file__).resolve().parents[1])
        self.assertTrue(models)
        self.assertIn('google/gemini-3.1-flash-image', models)
        self.assertIn('google/gemini-3.8-flash', models)
        self.assertNotIn('minimax/hailuo-3-max', models)
        self.assertTrue(all('/' in model and not model.startswith('openrouter/') for model in models))

    def test_media_policy_matches_gateway_routes_and_sql(self):
        import json
        import yaml
        directory = Path(__file__).resolve().parents[1]
        media = json.loads((directory / 'managed-media-policy.json').read_text())
        routes = yaml.safe_load((directory / 'config.yaml').read_text())['model_list']
        gemini = next(row for row in routes if row['model_name'] == 'gemini')
        models = {row['alias']: row['providerModel'] for row in media['models']}
        self.assertEqual(models['gemini'], gemini['litellm_params']['model'].removeprefix('openrouter/'))
        self.assertEqual(models['image'], 'google/gemini-3.1-flash-image')
        self.assertEqual(models['video-gen'], 'minimax/hailuo-3-max')
        self.assertNotIn(models['video-gen'], billing.model_allowlist(directory))
        # The gateway image copies only services/gateway; the repo-checkout run compares SQL,
        # and apps/shell managed-media-policy.test.ts pins SQL against this JSON in `pnpm test`.
        migration = directory.parents[1] / 'supabase/migrations/0509_s2_protected_media_fallback.sql'
        if not migration.is_file():
            self.skipTest('0509 migration is outside the gateway image')
        import re
        sql_media = json.loads(re.search(r"select '(.*)'::jsonb;", migration.read_text())[1])
        self.assertEqual(media, sql_media)

    def test_sql_comparison_skips_in_gateway_only_image(self):
        with patch.object(Path, 'is_file', return_value=False):
            with self.assertRaises(unittest.SkipTest):
                self.test_media_policy_matches_gateway_routes_and_sql()

    def test_fake_management_transport_creates_zero_cap_and_guard(self):
        provider=billing.OpenRouterManagement('synthetic')
        calls=[]
        def request(method,path,body):
            calls.append((method,path,body))
            if path=='guardrails': return {'data':{'id':'test-id'}}
            if path.endswith('/keys'): return {'assigned_count':1}
            return {'data':{'hash':'a'*64},'key':'sk-or-'+'x'*32}
        provider.request=request
        provider.create('owner')
        self.assertEqual(calls[0][2]['limit'],0)
        self.assertIsNone(calls[0][2]['limit_reset'])
        provider.guard('a'*64,['test/model'],10)
        self.assertEqual(calls[1][2]['reset_interval'],'daily')
        self.assertEqual(calls[1][2]['allowed_models'],['test/model'])
        self.assertFalse(calls[1][2]['enforce_zdr_other'])
        provider.guard('a'*64,['test/model'],None)
        self.assertNotIn('limit_usd',calls[3][2])
        self.assertNotIn('reset_interval',calls[3][2])


class CustodyTests(unittest.TestCase):
    def test_roundtrip_and_binding(self):
        custody=Custody(b'x'*32)
        secret='sk-or-'+'y'*32
        envelope=custody.seal(secret,'owner','a'*64)
        self.assertNotIn(secret,envelope)
        self.assertEqual(custody.open(envelope,'owner','a'*64),secret)
        for owner,key in [('foreign','a'*64),('owner','b'*64)]:
            with self.assertRaises(Exception): custody.open(envelope,owner,key)
        with self.assertRaises(Exception): Custody(b'z'*32).open(envelope,'owner','a'*64)

class CompanyPullTests(unittest.TestCase):
    def test_company_pull_selects_exact_agent_before_and_after_custody(self):
        from atum_gateway.model_key import pull
        conn = Mock()
        conn.transaction.return_value = nullcontext()
        conn.execute.return_value.fetchone.return_value = ('a'*64,'sealed-specialist')
        custody = Mock()
        custody.open.return_value = 'specialist-key'
        binding = dict(owner='05440000-0000-4000-8000-000000000001',agent='05440000-0000-4000-8000-000000000002',
            computer='05440000-0000-4000-8000-000000000003',incarnation='05440000-0000-4000-8000-000000000004',generation=1)
        with patch.object(billing,'value',return_value={'scope':'legacy'}):
            self.assertEqual(pull(conn,custody,{'authorization':'Bearer synthetic-host'},binding)['api_key'],'specialist-key')
        key_reads = [call for call in conn.execute.call_args_list if 'hermes_usage_keys' in call.args[0]]
        self.assertEqual(len(key_reads), 2)
        for call in key_reads:
            sql,args=call.args
            self.assertIn("audience_type='company' and agent=%s",sql)
            self.assertEqual(args,(binding['owner'],'chat',binding['agent']))
        custody.open.assert_called_once_with('sealed-specialist',binding['owner'],'a'*64)

class CompanyProvisionTests(ProvisionTests):
    def test_unready_company_bot_never_falls_back_to_personal_custody(self):
        def value(conn, sql, args=None):
            if 'company_bot_key_ready' in sql:
                self.assertEqual(args, ('company', 'unready-bot'))
                return False
            return running_runtime(0)(conn, sql, args)

        with patch.object(billing, 'locked', return_value=nullcontext()), \
             patch.object(billing, 'value', side_effect=value):
            with self.assertRaisesRegex(ValueError, 'company bot not configured'):
                billing.provision(self.conn, 'company', 'unready-bot', self.provider, self.custody,
                                  ['test/model'], daily_cap=None, audience_type='company')
        self.conn.execute.assert_not_called()
        self.provider.owner_keys.assert_not_called()
        self.provider.create.assert_not_called()

    def test_company_provision_keeps_agent_key_and_recovery_name_separate(self):
        def value(conn,sql,args=None):
            if 'company_bot_key_ready' in sql: return True
            if 'company_key_recovery_name' in sql: return 'atum-company-company-specialist'
            return running_runtime(0)(conn, sql, args)
        with patch.object(billing,'locked',return_value=nullcontext()), \
             patch.object(billing,'value',side_effect=value), \
             patch.object(billing,'enroll') as enroll, patch.object(billing,'drain'):
            billing.provision(self.conn,'company','specialist',self.provider,self.custody,['test/model'],daily_cap=None,audience_type='company')
        sql,args=self.conn.execute.call_args_list[0].args
        self.assertIn('agent=%s',sql)
        self.assertEqual(args,('company','chat','company','company','specialist'))
        self.provider.owner_keys.assert_called_once_with('atum-company-company-specialist')
        self.assertEqual(enroll.call_args.kwargs['audience_type'],'company')


class StopRecheckBeforeReleaseTests(unittest.TestCase):
    """S1 (2026-12-12): the full releasable-key predicate, including payer-stop precedence,
    is applied before custody opens and again as the last read before release."""
    BINDING = dict(owner='05440000-0000-4000-8000-0000000000a1', agent='05440000-0000-4000-8000-0000000000a2',
                   computer='05440000-0000-4000-8000-0000000000a3', incarnation='05440000-0000-4000-8000-0000000000a4',
                   generation=3)
    ROW = ('a'*64, 'sealed-current')

    def run_pull(self, purpose, second, *, first=None, checks=None):
        from atum_gateway.model_key import pull
        events = []
        reads = iter([first or self.ROW, second])
        conn = Mock()
        conn.transaction.return_value = nullcontext()
        def execute(sql, args=()):
            if sql == 'set transaction isolation level repeatable read':
                events.append(('isolation', sql))
                return Mock()
            events.append(('read', sql, args))
            result = Mock()
            result.fetchone.return_value = next(reads)
            return result
        conn.execute.side_effect = execute
        custody = Mock()
        custody.open.side_effect = lambda *a: events.append(('open',) + a) or 'sk-or-synthetic-plaintext'
        default_release = {'scope': 'video'} if purpose == 'video' else {'scope': 'legacy'}
        if checks is None:
            default_checks = [default_release, True, True, default_release, True, True] if purpose == 'video' else [default_release, default_release]
        else:
            default_checks = checks
        answers = iter(default_checks)
        def value(c, sql, args):
            events.append(('check', sql))
            return next(answers)
        binding = dict(self.BINDING, **({'purpose': 'video'} if purpose == 'video' else {}))
        with patch.object(billing, 'value', side_effect=value):
            try:
                return pull(conn, custody, {'authorization': 'Bearer synthetic-host'}, binding), events
            except ValueError as exc:
                return exc, events

    def test_predicate_carries_every_release_condition_and_payer_stop(self):
        from atum_gateway.model_key import RELEASABLE_KEY
        for clause in ("payer=%s", "purpose=%s", "audience_type='owner' or (audience_type='company' and agent=%s)",
                       "(state->>'final')::boolean is not true", "sealed_key is not null",
                       "(state->>'provider_disabled')::boolean is false", "state->>'disable_reason' is null",
                       "(state->>'applied_rev')::bigint>=0",
                       "not exists(select 1 from atum_private.hermes_payer_stops s where s.payer=hermes_usage_keys.payer)"):
            self.assertIn(clause, RELEASABLE_KEY)
        self.assertEqual(RELEASABLE_KEY.count('%s'), 3)

    def test_unchanged_eligible_key_is_released_after_the_same_predicate_twice(self):
        from atum_gateway.model_key import RELEASABLE_KEY
        for purpose in ('chat', 'video'):
            with self.subTest(purpose=purpose):
                result, events = self.run_pull(purpose, self.ROW)
                self.assertEqual(result, {'api_key': 'sk-or-synthetic-plaintext', 'key_hash': 'a'*64})
                reads = [e for e in events if e[0] == 'read']
                self.assertEqual([r[1] for r in reads], [RELEASABLE_KEY, RELEASABLE_KEY])
                self.assertEqual({r[2] for r in reads}, {(self.BINDING['owner'], purpose, self.BINDING['agent'])})
                # Ordering: first read, open, binding re-check, then the release re-read last.
                kinds = [e[0] for e in events]
                self.assertEqual(kinds[-1], 'read')
                self.assertLess(kinds.index('open'), len(kinds) - 1)
                self.assertIn('check', kinds[kinds.index('open'):])

    def test_stop_disable_unconfirmed_final_between_reads_release_nothing(self):
        # A payer stop, provider disable, disable reason, unconfirmed cap (applied_rev=-1) or
        # finalization after custody opens makes the shared predicate match no row.
        for purpose in ('chat', 'video'):
            for change in ('payer_stop', 'provider_disabled', 'disable_reason', 'applied_rev_unconfirmed', 'final'):
                with self.subTest(purpose=purpose, change=change):
                    result, events = self.run_pull(purpose, None)
                    self.assertIsInstance(result, ValueError)
                    self.assertEqual(str(result), 'model key changed during pull')
                    self.assertNotIn('sk-or-synthetic-plaintext', repr(result))

    def test_rotation_between_reads_releases_nothing(self):
        for purpose in ('chat', 'video'):
            for rotated in (('b'*64, 'sealed-new'), ('a'*64, 'sealed-resealed')):
                with self.subTest(purpose=purpose, rotated=rotated):
                    result, _ = self.run_pull(purpose, rotated)
                    self.assertIsInstance(result, ValueError)

    def test_stopped_payer_never_opens_custody(self):
        for purpose in ('chat', 'video'):
            with self.subTest(purpose=purpose):
                from atum_gateway.model_key import pull
                conn, custody = Mock(), Mock()
                conn.transaction.return_value = nullcontext()
                conn.execute.return_value.fetchone.return_value = None
                binding = dict(self.BINDING, **({'purpose': 'video'} if purpose == 'video' else {}))
                def answer(c, sql, args):
                    if 'host_key_release' in sql:
                        return {'scope': 'video'} if purpose == 'video' else {'scope': 'legacy'}
                    return True
                with patch.object(billing, 'value', side_effect=answer):
                    with self.assertRaisesRegex(ValueError, 'model key unavailable'):
                        pull(conn, custody, {'authorization': 'Bearer synthetic-host'}, binding)
                custody.open.assert_not_called()

    def test_binding_denied_after_custody_opens_releases_nothing(self):
        # check_unnegotiated() runs host_key_release (+ video consent and media for video). Deny the
        # post-open host check; the key is never returned and no release read happens.
        for purpose, answers in (
            ('chat', [{'scope': 'legacy'}, None]),
            ('video', [{'scope': 'video'}, True, True, None]),
        ):
            with self.subTest(purpose=purpose):
                result, events = self.run_pull(purpose, self.ROW, checks=answers)
                self.assertIsInstance(result, ValueError)
                self.assertEqual(str(result), 'binding denied')
                self.assertEqual(sum(e[0] == 'read' for e in events), 1)


class ModelKeyPoolApplicationTests(unittest.TestCase):
    BINDING = dict(
        owner='05440000-0000-4000-8000-0000000000b1',
        agent='05440000-0000-4000-8000-0000000000b2',
        computer='05440000-0000-4000-8000-0000000000b3',
        incarnation='05440000-0000-4000-8000-0000000000b4',
        generation=1,
    )

    def test_pool_reuse_keepalives_and_clean_shutdown(self):
        from fastapi.testclient import TestClient
        import psycopg_pool
        from atum_gateway import model_key

        created = []
        shared_conn = object()

        class FakePool:
            def __init__(self, dsn, *, min_size, max_size, open, timeout, kwargs):
                self.dsn = dsn
                self.min_size = min_size
                self.max_size = max_size
                self.open_arg = open
                self.timeout = timeout
                self.kwargs = kwargs
                self.opened = 0
                self.closed = 0
                self.checkouts = 0
                created.append(self)

            def open(self):
                self.opened += 1

            def close(self):
                self.closed += 1

            def connection(self):
                if self.closed:
                    raise psycopg_pool.PoolClosed('pool is closed')
                self.checkouts += 1
                return nullcontext(shared_conn)

        seen_conns = []

        def fake_pull(conn, custody, headers, binding):
            seen_conns.append(conn)
            return {'api_key': 'sk-or-synthetic', 'key_hash': 'a' * 64}

        async def fake_guest_dispatch(connect, custody, headers, body):
            with connect() as c1:
                seen_conns.append(c1)
            with connect() as c2:
                seen_conns.append(c2)
            return {'peer_bot': True}

        headers = {
            'authorization': 'Bearer synthetic-host',
            'x-atum-host-bridge-contract': model_key.VERSION,
        }
        with patch.object(psycopg_pool, 'ConnectionPool', FakePool), \
             patch.object(model_key, 'pull', side_effect=fake_pull), \
             patch('atum_gateway.guest_dispatch.dispatch', side_effect=fake_guest_dispatch):
            app = model_key.application('postgresql://pooled-fixture', Mock())
            with TestClient(app) as client:
                self.assertEqual(len(created), 1)
                pool = created[0]
                self.assertEqual((pool.min_size, pool.max_size, pool.open_arg), (0, 4, False))
                self.assertEqual(pool.kwargs, {
                    'autocommit': True,
                    'prepare_threshold': None,
                    'connect_timeout': 5,
                    'keepalives': 1,
                    'keepalives_idle': 30,
                    'keepalives_interval': 10,
                    'keepalives_count': 3,
                    'options': '-c statement_timeout=4500',
                })
                self.assertEqual((pool.opened, pool.closed), (1, 0))

                r1 = client.post('/v1/runtime/model-key', headers=headers, json=self.BINDING)
                r2 = client.post('/v1/runtime/model-key', headers=headers, json=self.BINDING)
                rg = client.post('/v1/runtime/guest', headers=headers, json={
                    **self.BINDING, 'phase': 'classify', 'payload': {'room': '!r:test', 'assistant': '@a:test'},
                })
                self.assertEqual((r1.status_code, r2.status_code, rg.status_code), (200, 200, 200))
                self.assertEqual(pool.checkouts, 4)
                self.assertEqual(len(created), 1)
                self.assertTrue(all(c is shared_conn for c in seen_conns))

            # Clean shutdown closes the bounded pool exactly once.
            self.assertEqual(created[0].closed, 1)
            self.assertIsNone(app.state.pool)
            with TestClient(app):
                self.assertEqual(len(created), 2)
                self.assertIs(app.state.pool, created[1])
            self.assertEqual(created[1].closed, 1)

    def test_without_lifespan_closes_the_connection_without_pool_workers(self):
        from fastapi.testclient import TestClient
        from atum_gateway import model_key
        from unittest.mock import MagicMock

        app = model_key.application('postgresql://fixture', Mock())
        connection = MagicMock()
        with patch('psycopg.connect', return_value=connection) as dial, \
             patch.object(model_key, 'pull', side_effect=ValueError('denied')):
            response = TestClient(app).post('/v1/runtime/model-key', json=self.BINDING,
                headers={'x-atum-host-bridge-contract': model_key.VERSION})
        self.assertEqual(response.status_code, 503)
        dial.assert_called_once_with('postgresql://fixture', **model_key.CONNECTION)
        connection.__exit__.assert_called_once()
        self.assertIsNone(app.state.pool)

    def test_guest_wait_does_not_block_model_key_on_the_same_event_loop(self):
        from concurrent.futures import ThreadPoolExecutor
        from threading import Event
        from fastapi.testclient import TestClient
        from atum_gateway import model_key

        waiting, released = Event(), Event()
        async def guest_wait(*args):
            waiting.set()
            if not released.wait(3):
                raise TimeoutError()
            return {}

        def release(*args):
            released.set()
            return {}

        headers = {'x-atum-host-bridge-contract': model_key.VERSION}
        app = model_key.application('unused', Mock(), connect=nullcontext)
        with patch('atum_gateway.guest_dispatch.dispatch', side_effect=guest_wait), \
             patch.object(model_key, 'pull', side_effect=release), \
             TestClient(app) as client, ThreadPoolExecutor(max_workers=1) as executor:
            pending = executor.submit(client.post, '/v1/runtime/guest', headers=headers, json={})
            self.assertTrue(waiting.wait(3))
            reply = client.post('/v1/runtime/model-key', headers=headers, json=self.BINDING)
            self.assertEqual((reply.status_code, pending.result().status_code), (200, 200))

    def test_custom_connect_injection_bypasses_pool(self):
        from fastapi.testclient import TestClient
        import psycopg_pool
        from atum_gateway import model_key

        injected_conn = object()
        calls = []

        def custom_connect():
            calls.append(1)
            return nullcontext(injected_conn)

        headers = {
            'authorization': 'Bearer synthetic-host',
            'x-atum-host-bridge-contract': model_key.VERSION,
        }
        with patch.object(psycopg_pool, 'ConnectionPool', side_effect=AssertionError('pool must not be constructed')), \
             patch.object(model_key, 'pull', side_effect=lambda conn, *_: {'ok': conn is injected_conn}):
            with TestClient(model_key.application('postgresql://unused', Mock(), connect=custom_connect)) as client:
                res = client.post('/v1/runtime/model-key', headers=headers, json=self.BINDING)
        self.assertEqual(res.status_code, 200)
        self.assertEqual(res.json(), {'ok': True})
        self.assertEqual(len(calls), 1)

    def test_pool_timeout_and_errors_fail_closed(self):
        from fastapi.testclient import TestClient
        import psycopg_pool
        from atum_gateway import model_key

        class FailingPool:
            def __init__(self, *args, **kwargs):
                self.closed = 0

            def open(self):
                pass

            def close(self):
                self.closed += 1

            def connection(self):
                raise psycopg_pool.PoolTimeout('pool exhausted')

        headers = {
            'authorization': 'Bearer synthetic-host',
            'x-atum-host-bridge-contract': model_key.VERSION,
        }
        with patch.object(psycopg_pool, 'ConnectionPool', FailingPool):
            with TestClient(model_key.application('postgresql://timeout-fixture', Mock())) as client:
                chat = client.post('/v1/runtime/model-key', headers=headers, json=self.BINDING)
                video = client.post('/v1/runtime/model-key', headers=headers, json={**self.BINDING, 'purpose': 'video'})
                guest = client.post('/v1/runtime/guest', headers=headers, json={
                    **self.BINDING, 'phase': 'classify', 'payload': {'room': '!r:test', 'assistant': '@a:test'},
                })
        self.assertEqual((chat.status_code, chat.json()), (503, {'error': 'model_key_unavailable'}))
        self.assertEqual(
            (video.status_code, video.json()),
            (503, {'error': {'kind': 'unavailable', 'code': 'authority_unavailable', 'retryable': True}}),
        )
        self.assertEqual((guest.status_code, guest.json()), (503, {'error': 'guest_unavailable'}))
