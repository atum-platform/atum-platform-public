"""Unit and HTTP contract tests for Payment Authority v1 gateway pull (GW-01..GW-14)."""
from contextlib import nullcontext
import hashlib
import json
import unittest
from unittest.mock import Mock, patch
import uuid

from atum_gateway import usage_billing as billing
from atum_gateway.model_key import (
    MANAGED_SEALED_KEY,
    ModelKeyRefused,
    NEGOTIATED_REFUSAL_CODES,
    PAYMENT_AUTHORITY_PROFILE,
    RELEASABLE_COMPANY_KEY,
    RELEASABLE_KEY,
    VERSION,
    application,
    pull,
)


def make_pg_error(sqlstate, message_primary):
    class FakeDiag:
        pass

    class FakePgError(Exception):
        pass

    err = FakePgError(message_primary)
    err.sqlstate = sqlstate
    err.diag = FakeDiag()
    err.diag.message_primary = message_primary
    return err


class GatewayAuthorityUnitTests(unittest.TestCase):
    def setUp(self):
        self.owner = str(uuid.uuid4())
        self.agent = str(uuid.uuid4())
        self.computer = str(uuid.uuid4())
        self.incarnation = str(uuid.uuid4())
        self.binding = {
            'owner': self.owner,
            'agent': self.agent,
            'generation': 3,
            'computer': self.computer,
            'incarnation': self.incarnation,
        }
        self.headers = {'authorization': 'Bearer host-secret-token-for-unit-tests'}
        self.decision_id = 'a' * 64
        self.key_hash = 'b' * 64
        self.authority = {'profile': PAYMENT_AUTHORITY_PROFILE, 'decisionId': self.decision_id}

    def make_conn(self, rows):
        conn = Mock()
        conn.transaction.return_value = nullcontext()
        it = iter(rows)
        events = []

        def execute(sql, args=()):
            events.append((sql, args))
            res = Mock()
            if sql != 'set transaction isolation level repeatable read':
                res.fetchone.return_value = next(it)
            return res

        conn.execute.side_effect = execute
        return conn, events

    def test_gw03_negotiated_pull_uses_two_repeatable_read_calls_and_opens_custody_once(self):
        conn, events = self.make_conn([(self.key_hash, 'v1.sealed')])
        custody = Mock()
        custody.open.return_value = 'sk-or-' + 'z' * 32
        release = {'scope': 'managed', 'keyHash': self.key_hash}
        release_calls = []

        def fake_value(c, sql, args):
            release_calls.append((sql, args))
            return dict(release)

        with patch.object(billing, 'value', side_effect=fake_value):
            out = pull(conn, custody, self.headers, {**self.binding, 'authority': self.authority})

        self.assertEqual(out, {'api_key': 'sk-or-' + 'z' * 32, 'key_hash': self.key_hash})
        custody.open.assert_called_once_with('v1.sealed', self.owner, self.key_hash)
        self.assertEqual(len(release_calls), 2)
        self.assertEqual(conn.transaction.call_count, 2)
        iso_calls = [sql for sql, _ in events if sql == 'set transaction isolation level repeatable read']
        self.assertEqual(len(iso_calls), 2)
        key_reads = [(sql, args) for sql, args in events if sql == MANAGED_SEALED_KEY]
        self.assertEqual(key_reads, [(MANAGED_SEALED_KEY, (self.key_hash, self.owner))])
        for sql, args in release_calls:
            self.assertIn('atum.host_key_release', sql)
            self.assertEqual(args[6:], ('chat', self.decision_id))

    def test_gw04_gw06_negotiated_refusals_never_open_custody(self):
        for code in sorted(NEGOTIATED_REFUSAL_CODES):
            with self.subTest(code=code):
                conn, _ = self.make_conn([])
                custody = Mock()
                if code == 'binding_denied':
                    side = make_pg_error('P0001', 'runtime_binding_invalid')
                else:
                    side = lambda c, s, a, code=code: {'code': code}
                with patch.object(billing, 'value', side_effect=side):
                    with self.assertRaises(ModelKeyRefused) as caught:
                        pull(conn, custody, self.headers, {**self.binding, 'authority': self.authority})
                self.assertEqual(caught.exception.code, code)
                custody.open.assert_not_called()

    def test_gw05_change_between_r1_and_r2_refuses_and_never_releases_key(self):
        plaintext = 'sk-or-' + 'm' * 32
        for second in (
            {'code': 'payment_authority_denied'},
            {'code': 'payment_authority_changed'},
            {'code': 'payer_stopped'},
            {'code': 'key_disabled'},
            {'code': 'key_not_provisioned'},
            {'code': 'key_cap_unconfirmed'},
            make_pg_error('P0001', 'runtime_binding_invalid'),
        ):
            with self.subTest(second=second):
                conn, _ = self.make_conn([(self.key_hash, 'v1.sealed')])
                custody = Mock()
                custody.open.return_value = plaintext
                answers = iter([{'scope': 'managed', 'keyHash': self.key_hash}, second])

                def fake_value(c, sql, args):
                    item = next(answers)
                    if isinstance(item, Exception):
                        raise item
                    return item

                with patch.object(billing, 'value', side_effect=fake_value):
                    with self.assertRaises(ModelKeyRefused) as caught:
                        pull(conn, custody, self.headers, {**self.binding, 'authority': self.authority})
                self.assertNotIn(plaintext, repr(caught.exception))

        # Key rotation between r1 and r2 (different keyHash): r2 != r1 refuses with generic ValueError (503).
        conn, _ = self.make_conn([(self.key_hash, 'v1.sealed')])
        custody = Mock()
        custody.open.return_value = plaintext
        answers = iter([
            {'scope': 'managed', 'keyHash': self.key_hash},
            {'scope': 'managed', 'keyHash': 'c' * 64},
        ])
        with patch.object(billing, 'value', side_effect=lambda c, s, a: next(answers)):
            with self.assertRaisesRegex(ValueError, 'model key changed during pull'):
                pull(conn, custody, self.headers, {**self.binding, 'authority': self.authority})

    def test_gw07_malformed_authority_rejected_before_sql(self):
        bad_authorities = (
            None,
            'bad',
            [],
            {},
            {'profile': PAYMENT_AUTHORITY_PROFILE},
            {'decisionId': self.decision_id},
            {'profile': PAYMENT_AUTHORITY_PROFILE, 'decisionId': self.decision_id, 'extra': 1},
            {'profile': 'atum.payment-authority/0', 'decisionId': self.decision_id},
            {'profile': PAYMENT_AUTHORITY_PROFILE, 'decisionId': 'A' * 64},
            {'profile': PAYMENT_AUTHORITY_PROFILE, 'decisionId': 'a' * 63},
            {'profile': PAYMENT_AUTHORITY_PROFILE, 'decisionId': 123},
        )
        for bad in bad_authorities:
            with self.subTest(authority=bad):
                conn, events = self.make_conn([])
                custody = Mock()
                with self.assertRaisesRegex(ValueError, 'invalid authority'):
                    pull(conn, custody, self.headers, {**self.binding, 'authority': bad})
                self.assertEqual(events, [])
                custody.open.assert_not_called()

        # Cannot combine authority with video purpose.
        conn, events = self.make_conn([])
        custody = Mock()
        with self.assertRaisesRegex(ValueError, 'invalid authority'):
            pull(conn, custody, self.headers, {**self.binding, 'purpose': 'video', 'authority': self.authority})
        self.assertEqual(events, [])

    def test_company_turn_scope_never_reads_a_sealed_key(self):
        for binding in (self.binding, {**self.binding, 'authority': self.authority}):
            conn, events = self.make_conn([])
            custody = Mock()
            with patch.object(billing, 'value', return_value={'scope': 'company_turn'}):
                with self.assertRaises(ValueError):
                    pull(conn, custody, self.headers, binding)
            self.assertFalse(any('hermes_usage_keys' in sql for sql, _ in events))
            custody.open.assert_not_called()

        conn, _ = self.make_conn([(self.key_hash, 'v1.company')])
        with patch.object(billing, 'value', side_effect=[{'scope': 'company_only'}, {'scope': 'company_turn'}]):
            with self.assertRaises(ValueError):
                pull(conn, Mock(), self.headers, self.binding)

    def test_gw08_company_only_scope_restricts_unnegotiated_chat_to_company_keys(self):
        conn, events = self.make_conn([(self.key_hash, 'v1.company'), (self.key_hash, 'v1.company')])
        custody = Mock()
        custody.open.return_value = 'sk-or-' + 'c' * 32
        with patch.object(billing, 'value', return_value={'scope': 'company_only'}):
            out = pull(conn, custody, self.headers, self.binding)
        self.assertEqual(out['key_hash'], self.key_hash)
        key_reads = [sql for sql, _ in events if 'hermes_usage_keys' in sql]
        self.assertEqual(key_reads, [RELEASABLE_COMPANY_KEY, RELEASABLE_COMPANY_KEY])
        self.assertNotIn("audience_type='owner'", RELEASABLE_COMPANY_KEY)

        # Scope flipping from legacy to company_only between r1 and r2 refuses.
        conn, _ = self.make_conn([(self.key_hash, 'v1.owner')])
        custody = Mock()
        custody.open.return_value = 'sk-or-' + 'o' * 32
        scopes = iter([{'scope': 'legacy'}, {'scope': 'company_only'}])
        with patch.object(billing, 'value', side_effect=lambda c, s, a: next(scopes)):
            with self.assertRaisesRegex(ValueError, 'model key changed during pull'):
                pull(conn, custody, self.headers, self.binding)

    def test_gw12_and_gw14_privilege_and_serialization_failures_raise_non_refusal(self):
        for sqlstate, msg in (
            ('42501', 'permission denied for function host_key_release'),
            ('40001', 'could not serialize access due to concurrent update'),
        ):
            with self.subTest(sqlstate=sqlstate):
                conn, _ = self.make_conn([])
                custody = Mock()
                with patch.object(billing, 'value', side_effect=make_pg_error(sqlstate, msg)):
                    with self.assertRaises(Exception) as caught:
                        pull(conn, custody, self.headers, {**self.binding, 'authority': self.authority})
                self.assertNotIsInstance(caught.exception, ModelKeyRefused)
                custody.open.assert_not_called()

    def test_http_endpoint_maps_negotiated_refusals_malformed_authority_and_503(self):
        from fastapi.testclient import TestClient

        custody = Mock()
        client = TestClient(application('postgresql://unused', custody))
        req_headers = {
            'x-atum-host-bridge-contract': VERSION,
            'authorization': 'Bearer host-secret',
            'content-type': 'application/json',
        }

        class FakeConnCtx:
            def __enter__(self):
                return Mock()

            def __exit__(self, *a):
                return False

        # Typed 403 refusal on negotiated chat pull.
        for code in sorted(NEGOTIATED_REFUSAL_CODES):
            with self.subTest(code=code):
                with patch('psycopg.connect', return_value=FakeConnCtx()), \
                     patch('atum_gateway.model_key.pull', side_effect=ModelKeyRefused(code)):
                    res = client.post(
                        '/v1/runtime/model-key',
                        headers=req_headers,
                        content=json.dumps({**self.binding, 'authority': self.authority}),
                    )
                self.assertEqual(res.status_code, 403)
                self.assertEqual(res.json(), {'error': {'kind': 'refused', 'code': code, 'retryable': False}})
                self.assertEqual(res.headers['x-atum-host-bridge-contract'], VERSION)
                self.assertEqual(res.headers['cache-control'], 'no-store')

        # GW-07: Malformed authority returns legacy 503 body (including direct video requests with authority,
        # validated BEFORE DB connection so even a failing DB connection yields the exact legacy 503 body).
        for bad_payload in (
            {**self.binding, 'authority': {'profile': 'wrong', 'decisionId': 'bad'}},
            {**self.binding, 'purpose': 'video', 'authority': {'profile': 'wrong', 'decisionId': 'bad'}},
            {**self.binding, 'purpose': 'video', 'authority': self.authority},
        ):
            with self.subTest(bad_payload=bad_payload):
                with patch('psycopg.connect', side_effect=RuntimeError('db down')) as mock_connect:
                    res = client.post(
                        '/v1/runtime/model-key',
                        headers=req_headers,
                        content=json.dumps(bad_payload),
                    )
                self.assertEqual(res.status_code, 503)
                self.assertEqual(res.json(), {'error': 'model_key_unavailable'})
                mock_connect.assert_not_called()

        # GW-14: Serialization failure returns legacy 503 body.
        with patch('psycopg.connect', return_value=FakeConnCtx()), \
             patch('atum_gateway.model_key.pull', side_effect=make_pg_error('40001', 'could not serialize')):
            res = client.post(
                '/v1/runtime/model-key',
                headers=req_headers,
                content=json.dumps({**self.binding, 'authority': self.authority}),
            )
        self.assertEqual(res.status_code, 503)
        self.assertEqual(res.json(), {'error': 'model_key_unavailable'})

        # GW-02: Video 503 keeps authority_unavailable shape.
        with patch('psycopg.connect', return_value=FakeConnCtx()), \
             patch('atum_gateway.model_key.pull', side_effect=ValueError('model key unavailable')):
            res = client.post(
                '/v1/runtime/model-key',
                headers=req_headers,
                content=json.dumps({**self.binding, 'purpose': 'video'}),
            )
        self.assertEqual(res.status_code, 503)
        self.assertEqual(res.json(), {'error': {'kind': 'unavailable', 'code': 'authority_unavailable', 'retryable': True}})


if __name__ == '__main__':
    unittest.main()
