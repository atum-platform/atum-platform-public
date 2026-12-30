from dataclasses import replace
from unittest import TestCase
from unittest.mock import Mock, patch
from atum_gateway import usage_billing as billing
from atum_gateway.settlement import State, limit, money


class GuestBudget(TestCase):
    def test_monthly_ceiling_bounds_provider_limit_without_owner_credit(self):
        for ceiling in (None,0,100_000,1_000_000):
            for spent in (0,1,500_000,1_000_001):
                with patch.object(billing,'value',return_value=ceiling) as read:
                    allowance=billing.guest_allowance(Mock(),'owner','agent','contact','a'*64,spent,2_000_000)
                state=State('owner','guest','contact','a'*64,money(20_000_000),gateway=0)
                state=replace(state,settled=spent,allowance_micro_usd=allowance)
                self.assertLessEqual(limit(state,20),max(spent,ceiling or 0))
                self.assertEqual(state.gateway,0)
                self.assertEqual(read.call_args.args[-1],('owner','agent','contact','a'*64))
    def test_generic_provision_cannot_reuse_owner_key_for_guest(self):
        with self.assertRaises(ValueError):
            billing.provision(Mock(),'owner','agent',Mock(),Mock(),['atum'],audience_type='guest')
    def test_guest_rotation_does_not_retire_before_refusing(self):
        conn=Mock()
        conn.execute.return_value.fetchone.return_value=('owner','agent','chat','guest')
        with patch.object(billing,'retire') as retire, self.assertRaises(ValueError):
            billing.rotate(conn,'a'*64,'b'*64,Mock())
        retire.assert_not_called()
