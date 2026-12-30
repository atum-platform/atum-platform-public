"""Offline provider/DB boundaries used by account deletion."""
from contextlib import nullcontext
from dataclasses import replace
from unittest import TestCase
from unittest.mock import Mock, patch
from urllib.error import HTTPError

from atum_gateway import usage_billing as billing
from atum_gateway.settlement import State


class AccountDeletionBillingTests(TestCase):
    def setUp(self):
        self.conn = Mock()
        self.provider = Mock()
        self.custody = Mock()
        self.key = 'a' * 64
        self.state = replace(
            State('owner', 'owner', 'owner', self.key, 0),
            final=True,
            provider_disabled=True,
        )

    @patch.object(billing, 'locked', return_value=nullcontext())
    @patch.object(billing, 'value', return_value=False)
    def test_stale_provision_selection_cannot_call_provider(self, value, _lock):
        with self.assertRaisesRegex(ValueError, 'hermes_runtime_required'):
            billing.provision(self.conn, 'owner', 'agent', self.provider, self.custody, ['test/model'])
        value.assert_called_once_with(
            self.conn, 'select atum_private.hermes_runtime_enrollment_allowed(%s,%s,%s)',
            ('owner', 'agent', 'chat'),
        )
        self.assertEqual(self.provider.mock_calls, [])
        self.assertEqual(self.custody.mock_calls, [])

    @patch.object(billing, 'locked', return_value=nullcontext())
    def test_previously_retired_key_requires_fresh_absence_readback(self, _lock):
        self.conn.transaction.return_value = nullcontext()
        self.provider.read.side_effect = HTTPError('https://provider.test/', 404, 'absent', {}, None)
        with patch.object(billing, 'load', return_value=self.state):
            billing.retire(self.conn, self.key, self.provider, reason='account_deleted')
        self.provider.read.assert_called_once_with(self.key)
        self.provider.write.assert_not_called()
        self.assertIn('account_deletion_verified_at', self.conn.execute.call_args.args[0])

    @patch.object(billing, 'locked', return_value=nullcontext())
    def test_unknown_readback_cannot_record_erasure(self, _lock):
        self.conn.transaction.return_value = nullcontext()
        self.provider.read.side_effect = HTTPError('https://provider.test/', 503, 'unavailable', {}, None)
        with patch.object(billing, 'load', return_value=self.state):
            with self.assertRaises(HTTPError):
                billing.retire(self.conn, self.key, self.provider, reason='account_deleted')
        self.conn.execute.assert_not_called()
        self.provider.write.assert_not_called()
