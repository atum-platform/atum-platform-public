from contextlib import nullcontext
from dataclasses import replace
import json
from pathlib import Path
import unittest
from unittest.mock import Mock, patch
from atum_gateway import chat_key_policy as job, usage_billing as billing
from atum_gateway.chat_key_policy import AssignmentViolation
from atum_gateway.settlement import State, begin_write, limit

IMAGE = 'google/gemini-3.1-flash-image'
VIDEO = 'google/gemini-3.8-flash'
KEY = 'a' * 64


class PolicyTests(unittest.TestCase):
    def setUp(self):
        dedicated = patch.object(job, 'check_dedicated_guard')
        dedicated.start()
        self.addCleanup(dedicated.stop)

    def test_digest_matches_sql_and_fixture(self):
        # The gateway image copies only services/gateway; the SQL comparison runs in a repo checkout.
        gateway = Path(__file__).resolve().parents[1]
        models = billing.model_allowlist(gateway)
        expected = job.digest(job.policy(models))
        migration = gateway.parents[1] / 'supabase/migrations/0607_relax_openrouter_chat_zdr.sql'
        if migration.is_file():
            self.assertIn(expected, migration.read_text())
        fixture = json.loads((gateway / 'tests/fixtures/native-openrouter-key-policy.json').read_text())
        self.assertEqual(migration.name[:4], fixture['releaseContract']['migration'])
        self.assertEqual(expected, fixture['attestation']['digest'])
        self.assertEqual(job.policy(models), fixture['policy'])

    def test_observation_states_and_each_field(self):
        guard = dict(job.FLAGS, allowed_models=[IMAGE, VIDEO + '-20260902'])
        with patch.object(job, 'read_assigned_guard', return_value=('path', guard)), patch.object(job, 'assignments', return_value=[]):
            self.assertEqual(job.observation(None, KEY, [IMAGE, VIDEO])[0], 'ok')
            for field in job.FLAGS:
                broken = dict(guard, **{field: not job.FLAGS[field]})
                with patch.object(job, 'read_assigned_guard', return_value=('path', broken)):
                    expected = 'unknown' if field in job.ZDR_FLAGS else 'violated'
                    self.assertEqual(job.observation(None, KEY, [IMAGE, VIDEO]), (expected, None), field)
            del guard['enforce_zdr']
            self.assertEqual(job.observation(None, KEY, [IMAGE, VIDEO]), ('unknown', None))
        for error, status in [(AssignmentViolation('shared'), 'unknown'), (TimeoutError(), 'unknown'), (ValueError('bad json'), 'unknown')]:
            with patch.object(job, 'read_assigned_guard', side_effect=error):
                self.assertEqual(job.observation(None, KEY, [IMAGE, VIDEO]), (status, None))

    def test_ambiguous_and_future_fields(self):
        base = dict(job.FLAGS, allowed_models=[IMAGE])
        for extra in [dict(allow_future=None), dict(unknown_setting=False),
                      dict(allowed_models=['other/model']), dict(enforce_zdr=None)]:
            with patch.object(job, 'read_assigned_guard', return_value=('path', dict(base, **extra))), patch.object(job, 'assignments', return_value=[]):
                self.assertEqual(job.observation(None, KEY, [IMAGE])[0], 'unknown')
        for field, value in [(name, value) for name in ['enforce_new', 'allow_new', 'enable_new'] for value in [False, True, None]]:
            with patch.object(job, 'read_assigned_guard', return_value=('path', dict(base, **{field:value}))), patch.object(job, 'assignments', return_value=[]):
                self.assertEqual(job.observation(None, KEY, [IMAGE])[0], 'unknown')
        with patch.object(job, 'assignments', return_value=[{'member_id':'m'}]):
            self.assertEqual(job.observation(None, KEY, [IMAGE])[0], 'unknown')

    def test_reviewed_nullable_denials(self):
        base = dict(job.FLAGS, allowed_models=[IMAGE],
                    allow_provisional_providers=None, allow_safety_retention_openai=None)
        for field in ('allow_provisional_providers', 'allow_safety_retention_openai'):
            for value, status in [(None, 'ok'), (False, 'ok'), (True, 'violated'), (0, 'unknown')]:
                guard = dict(base, **{field: value})
                with patch.object(job, 'read_assigned_guard', return_value=('path', guard)):
                    self.assertEqual(job.observation(None, KEY, [IMAGE], members=[])[0], status)

    def test_reviewed_nullable_zdr_flags(self):
        base = dict(job.FLAGS, allowed_models=[IMAGE])
        for field in job.OPTIONAL_ZDR_FLAGS:
            for value, status in [(None, 'ok'), (False, 'ok'), (True, 'unknown'), (0, 'unknown')]:
                guard = dict(base, **{field: value})
                with patch.object(job, 'read_assigned_guard', return_value=('path', guard)):
                    self.assertEqual(job.observation(None, KEY, [IMAGE], members=[])[0], status)

    def test_pinned_violation_precedes_ambiguous_models_members_and_fields(self):
        for field in job.DENIAL_FLAGS:
            for ambiguous in [dict(allowed_models=None), dict(allowed_models=['other/model']),
                              dict(allow_new=True), dict(enforce_zdr_other=True)]:
                guard = dict(job.FLAGS, allowed_models=[IMAGE])
                guard.update(ambiguous)
                guard[field] = not job.FLAGS[field]
                with patch.object(job, 'read_assigned_guard', return_value=('path', guard)):
                    self.assertEqual(job.observation(None, KEY, [IMAGE], members=[{'member_id':'m'}])[0], 'violated')

    def test_real_full_get_precedes_member_checks(self):
        provider = Mock()
        provider.request.return_value = {'data': dict(job.FLAGS, name='manual', allowed_models=None, enable_paid_model_training=True)}
        self.assertEqual(job.observation(provider, KEY, [IMAGE],
            key_assignments=[{'key_hash': KEY, 'guardrail_id': 'guard'}], members=[{'member_id': 'm'}])[0], 'violated')
        provider.request.assert_called_once_with('GET', 'guardrails/guard')

    def test_three_strikes_across_unknown_and_no_resave_when_stopped(self):
        conn = Mock()
        conn.transaction.side_effect = lambda: nullcontext()
        state = State('payer', 'owner', 'payer', KEY, 1000000)
        statuses = ['violated', 'unknown', 'violated', 'violated', 'violated']
        # Exercise record's actual SQL on a disposable PostgreSQL cluster.
        import importlib.util
        harness_path = Path(__file__).resolve().parents[3] / 'deploy/gateway/test_billing_login.py'
        if not harness_path.is_file():
            self.skipTest('disposable PostgreSQL harness is outside the gateway image')
        spec = importlib.util.spec_from_file_location('policy_billing_login', harness_path)
        harness = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(harness)
        db = harness.BillingLoginSQL
        db.setUpClass()
        try:
            db.query('drop table atum_private.chat_key_policy_attestations; create table atum_private.chat_key_policy_attestations(key_hash text primary key, digest text, status text, attested_at timestamptz, consecutive_violations integer);')
            def execute(sql, params):
                for value in params:
                    sql = sql.replace('%s', 'NULL' if value is None else "'" + value + "'", 1)
                return Mock(fetchone=lambda: (int(db.query(sql)),))
            conn.execute.side_effect = execute
            with patch.object(billing, 'locked', side_effect=lambda *a: nullcontext()), patch.object(billing, 'load', side_effect=lambda *a: state), patch.object(billing, 'save') as save, patch.object(job, 'page'), patch.object(billing, 'drain') as drain:
                for status, expected in zip(statuses, [1, 1, 2, 3, 4]):
                    with patch.object(job, 'observation', return_value=(status, None)):
                        job.attest(conn, KEY, Mock(), [IMAGE])
                    self.assertEqual(int(db.query('select consecutive_violations from atum_private.chat_key_policy_attestations')), expected)
                    if save.called:
                        state = save.call_args.args[1]
                save.assert_called_once()
                self.assertTrue(state.policy_violated)
                self.assertEqual(drain.call_count, 2)
                self.assertEqual(job.record(conn, KEY, 'ok', 'a'*64), 0)
        finally:
            db.doClassCleanups()

    def test_policy_stop_survives_limit_drift(self):
        state = State('payer','owner','payer',KEY,1000000, policy_violated=True,
                      disable_reason='chat_key_policy_violated')
        drift = billing.observe(state, None, False)
        self.assertEqual(drift.disable_reason, 'chat_key_policy_violated')
        self.assertTrue(drift.policy_violated)
        self.assertEqual(limit(drift, 0), drift.settled)

    def test_two_violations_do_not_defund(self):
        conn = Mock()
        conn.transaction.side_effect = lambda: nullcontext()
        state = State('payer','owner','payer',KEY,1000000)
        for count in [1,2]:
            with patch.object(billing, 'locked', return_value=nullcontext()), patch.object(billing, 'load', return_value=state), patch.object(job, 'observation', return_value=('violated', None)), patch.object(job, 'record', return_value=count), patch.object(billing, 'save') as save, patch.object(job, 'page'), patch.object(billing, 'drain') as drain:
                job.attest(conn, KEY, Mock(), [IMAGE])
                save.assert_not_called()
                drain.assert_not_called()

    def test_attestation_violation_permanently_defunds_and_alerts_video_skipped(self):
        conn = Mock()
        conn.transaction.side_effect = lambda: nullcontext()
        state = State('payer', 'owner', 'payer', KEY, 100000000000, settled=1000000)
        for status in ['ok', 'unknown', 'violated']:
            with patch.object(billing, 'locked', return_value=nullcontext()), patch.object(billing, 'load', return_value=state), \
                 patch.object(job, 'observation', return_value=(status, None)), patch.object(job, 'record', return_value=3), patch.object(billing, 'save') as save, \
                 patch.object(billing, 'drain') as drain, patch.object(job, 'page') as page:
                output = []
                self.assertEqual(job.attest(conn, KEY, Mock(), [IMAGE], emit=output.append), status)
                if status == 'violated':
                    stopped = save.call_args.args[1]
                    _, request = begin_write(stopped, 100)
                    self.assertEqual(request['limit_micro_usd'], state.settled)
                    self.assertTrue(request['disabled'])
                    self.assertEqual(limit(replace(stopped, allowance_micro_usd=2000000), 100), state.settled)
                    drain.assert_called_once()
                    page.assert_called_once()
                    self.assertNotIn(KEY, ''.join(output))
                else:
                    save.assert_not_called()
                    drain.assert_not_called()
        with patch.object(billing, 'locked', return_value=nullcontext()), patch.object(billing, 'load', return_value=replace(state, purpose='video')), patch.object(job, 'observation') as observe:
            self.assertIsNone(job.attest(conn, KEY, Mock(), [IMAGE]))
            observe.assert_not_called()

    def test_sweep_lists_globally_once_and_error_closes_without_escaping(self):
        conn = Mock()
        conn.transaction.side_effect = lambda: nullcontext()
        conn.execute.return_value.fetchall.return_value = [(KEY,), ('b'*64,)]
        conn.execute.return_value.fetchone.return_value = None
        with patch.object(billing, 'value', return_value=True), patch.object(job, 'assignments', return_value=[]) as listing, patch.object(job, 'attest', side_effect=RuntimeError('private')) as attest, patch.object(job, 'record') as record, patch.object(job, 'page') as page:
            job.sweep(conn, Mock(), [IMAGE])
            self.assertEqual(listing.call_count, 2)
            self.assertEqual(attest.call_count, 2)
            self.assertEqual(record.call_count, 2)
            record.assert_any_call(conn, KEY, 'unknown', None)
            self.assertEqual(page.call_count, 2)

class GuardrailHelperTests(unittest.TestCase):
    def test_canonical_strips_short_and_full_dated_slugs(self):
        self.assertEqual(job.canonical('deepseek/deepseek-v4.1-flash-1017'), job.canonical('deepseek/deepseek-v4.1-flash-20261017'))
        self.assertEqual(job.canonical('google/gemini-3.8-flash-20260902'), 'google/gemini-3.8-flash')
        self.assertEqual(job.canonical('google/gemini-3.8-flash'), 'google/gemini-3.8-flash')
        self.assertEqual(job.canonical('qwen/qwen3.8-2.4t-a95b'), 'qwen/qwen3.8-2.4t-a95b')

    def test_assignment_pagination(self):
        provider = Mock()
        provider.request.side_effect = [dict(data=[1], total_count=2), dict(data=[2], total_count=2)]
        self.assertEqual(job.assignments(provider, 'rows'), [1, 2])
        self.assertIn('offset=1', provider.request.call_args.args[1])

        bad = Mock()
        bad.request.return_value = dict(data=[], total_count=1)
        with self.assertRaises(ValueError):
            job.assignments(bad, 'rows')

    def test_read_assigned_guard_enforces_unique_assignment(self):
        provider = Mock()
        provider.request.return_value = {'data': {'id': 'g/1', 'name': 'Atum ' + KEY}}
        path, guard = job.read_assigned_guard(provider, KEY, key_assignments=[{'key_hash': KEY, 'guardrail_id': 'g/1'}])
        self.assertEqual(path, 'guardrails/g%2F1')
        self.assertEqual(guard['id'], 'g/1')
        provider.request.assert_called_once_with('GET', 'guardrails/g%2F1')

        for rows in ([], [{'key_hash': KEY, 'guardrail_id': 'g1'}, {'key_hash': KEY, 'guardrail_id': 'g2'}]):
            with self.assertRaises(AssignmentViolation):
                job.read_assigned_guard(provider, KEY, key_assignments=rows)

    def test_check_dedicated_guard_rejects_wrong_name_shared_keys_and_members(self):
        def make_provider(keys, members):
            def request(method, path):
                if '/assignments/keys?' in path:
                    return dict(data=keys, total_count=len(keys))
                if '/assignments/members?' in path:
                    return dict(data=members, total_count=len(members))
                raise AssertionError(path)
            return Mock(request=Mock(side_effect=request))

        guard = {'name': 'Atum ' + KEY}
        self.assertEqual(
            job.check_dedicated_guard(make_provider([{'key_hash': KEY}], []), KEY, 'guardrails/g1', guard),
            ('guardrails/g1', guard),
        )
        with self.assertRaises(AssignmentViolation):
            job.check_dedicated_guard(make_provider([{'key_hash': KEY}], []), KEY, 'guardrails/g1', {'name': 'manual'})
        with self.assertRaises(AssignmentViolation):
            job.check_dedicated_guard(make_provider([{'key_hash': KEY}, {'key_hash': 'b' * 64}], []), KEY, 'guardrails/g1', guard)
        with self.assertRaises(AssignmentViolation):
            job.check_dedicated_guard(make_provider([{'key_hash': KEY}], [{'member_id': 'm1'}]), KEY, 'guardrails/g1', guard)

    def test_check_dedicated_guard_uses_prefetched_assignments_with_zero_http_calls(self):
        provider = Mock()
        guard = {'id': 'g1', 'name': 'Atum ' + KEY}
        listing = [{'key_hash': KEY, 'guardrail_id': 'g1'}, {'key_hash': 'b' * 64, 'guardrail_id': 'g2'}]
        self.assertEqual(
            job.check_dedicated_guard(provider, KEY, 'guardrails/g1', guard, key_assignments=listing, members=[]),
            ('guardrails/g1', guard),
        )
        provider.request.assert_not_called()
        with self.assertRaises(AssignmentViolation):
            job.check_dedicated_guard(
                provider, KEY, 'guardrails/g1', guard,
                key_assignments=listing + [{'key_hash': 'c' * 64, 'guardrail_id': 'g1'}], members=[],
            )
        with self.assertRaises(AssignmentViolation):
            job.check_dedicated_guard(
                provider, KEY, 'guardrails/g1', guard,
                key_assignments=listing, members=[{'member_id': 'm1', 'guardrail_id': 'g1'}],
            )
        provider.request.assert_not_called()
