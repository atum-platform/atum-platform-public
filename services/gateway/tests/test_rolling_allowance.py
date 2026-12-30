"""R6 regression contracts; offline, no provider traffic."""
from dataclasses import replace
from unittest import TestCase
from atum_gateway.settlement import State, MICRO, money, limit, begin_write, write_result, settle, credit, readback, rotate


def fresh():
    return State('owner','owner','owner','a'*64,money(24*MICRO),gateway=2_000_000_000)


def applied(s, at=20):
    sent, request = begin_write(s, at)
    return write_result(sent, confirmed=True) if request else sent


class RollingAllowance(TestCase):
    def test_24_dollar_wallet_cannot_grant_23_dollars(self):
        s = applied(fresh())
        self.assertEqual(s.applied_limit, 2*MICRO)
        s, audit = settle(replace(s,wallet=0,gateway=0), '2', 40)
        self.assertEqual(audit['absorbed_micro_protons'], money(2*MICRO))
        self.assertIsNotNone(s.disable_reason)

    def test_concurrent_debits_and_several_transfers(self):
        # Native account locks serialize these arbitrary wallet snapshots.
        for amounts in ((12,12), (1,2,3,4,5,9), (24,)):
            s=applied(fresh())
            for amount in amounts:
                s=replace(s,wallet=s.wallet-money(amount*MICRO),gateway=0)
            _, audit=settle(s,'2',40)
            self.assertLessEqual(audit['absorbed_micro_protons'],money(2*MICRO))

    def test_credits_racing_settlement(self):
        for before in (True,False):
            s=applied(fresh())
            if before: s=credit(s,money(10*MICRO))
            s,_=settle(s,'1',40)
            if not before: s=credit(s,money(10*MICRO))
            self.assertEqual(limit(s,40)-s.settled,2*MICRO)

    def test_unknown_old_target_is_bounded_after_watermark_advances(self):
        sent,_=begin_write(fresh(),20)
        s=replace(sent,write_state='unknown')
        s,_=settle(s,'1',30)
        s=readback(s,sent.sent_limit,False)
        self.assertLessEqual(s.applied_limit-s.settled,2*MICRO)
        self.assertLessEqual(limit(s,30)-s.settled,2*MICRO)

    def test_rotation_resets_allowance_after_final_disable(self):
        s=applied(fresh())
        s=replace(s,provider_disabled=True,disable_reason='rotation')
        s,_=settle(s,'1',40,final=True)
        s=rotate(s,'b'*64)
        self.assertEqual(limit(s,40),2*MICRO)

    def test_g_refill_cannot_increase_outstanding_allowance(self):
        for g in (0,2_000_000_000, money(23*MICRO)):
            s=replace(fresh(),gateway=g)
            self.assertLessEqual(limit(s,40)-s.settled,2*MICRO)

    def test_explicit_job_config_controls_cap(self):
        self.assertEqual(limit(replace(fresh(),allowance_micro_usd=MICRO),0),MICRO)

    def test_replenish_threshold_and_cadence_config(self):
        from atum_gateway.usage_billing import BillingConfig, replenishment_due, replenish_step
        cfg=BillingConfig()
        s=applied(fresh())
        # Owner decision 2026-11-19: one step is 5% of the issued allowance.
        self.assertEqual(replenish_step(s.applied_limit-s.settled,cfg),100_000)
        self.assertFalse(replenishment_due(s,'0.099999',cfg))
        self.assertTrue(replenishment_due(s,'0.1',cfg))
        self.assertEqual(cfg.poll_seconds, 15)
        with self.assertRaises(ValueError): BillingConfig(poll_seconds=31)
        with self.assertRaises(ValueError): BillingConfig(replenish_percent=0)
        with self.assertRaises(ValueError): BillingConfig(replenish_percent=101)
        with self.assertRaises(ValueError): BillingConfig(replenish_floor_micro_usd=-1)
        with self.assertRaises(ValueError): BillingConfig(replenish_floor_micro_usd=2_000_001)
        with self.assertRaises(ValueError): BillingConfig(replenish_floor_micro_usd=1.0)

    def test_credit_wakes_current_revision_without_waiting_for_cron(self):
        state = applied(replace(fresh(), wallet=money(MICRO), gateway=0))
        credited = credit(state, money(2 * MICRO))
        self.assertEqual(credited.desired_rev, state.desired_rev + 1)
        sent, request = begin_write(credited, 40)
        self.assertIsNotNone(request)
        self.assertEqual(request['revision'], credited.desired_rev)
        self.assertEqual(request['limit_micro_usd'], 2 * MICRO)
        confirmed = write_result(sent, confirmed=True)
        self.assertEqual(confirmed.applied_rev, credited.desired_rev)
        self.assertEqual(confirmed.applied_limit, limit(credited, 40))

    def test_burst_replenishment_keeps_bound(self):
        from atum_gateway.usage_billing import BillingConfig, replenishment_due
        cfg=BillingConfig()
        s=applied(fresh())
        writes=1
        for at in range(35, 335, cfg.poll_seconds):
            usage=str((s.settled+MICRO)/MICRO)
            self.assertTrue(replenishment_due(s,usage,cfg))
            s,_=settle(s,usage,at)
            s=applied(s,at)
            writes+=1
            self.assertLessEqual(s.applied_limit-s.settled,2*MICRO)
        self.assertLessEqual(writes,1+300//cfg.poll_seconds)

    def test_topup_resumes_only_empty_wallet_stop(self):
        s=replace(fresh(),wallet=0,gateway=0,disable_reason='wallet_empty',provider_disabled=True)
        self.assertIsNone(credit(s,money(MICRO)).disable_reason)
        loss=replace(s,disable_reason='tick_loss_over_2_usd')
        self.assertEqual(credit(loss,money(MICRO)).disable_reason,loss.disable_reason)
