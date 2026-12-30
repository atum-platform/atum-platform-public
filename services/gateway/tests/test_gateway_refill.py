"""Gateway allocation transfers use the same lower-first money transitions."""
from dataclasses import replace
import unittest

from atum_gateway.settlement import (
    State, MICRO, begin_write, finish_debit, gateway_finish, gateway_hold,
    limit, money, open_debit, settle, write_result,
)


def exhausted(wallet=10_000 * MICRO):
    return State('payer', 'owner', 'payer', 'a' * 64, wallet,
                 gateway=200 * MICRO, allowance_micro_usd=1_000_000_000)


def confirmed(state):
    state, request = begin_write(state, 20)
    return write_result(state, confirmed=True) if request else state


class GatewayRefillTests(unittest.TestCase):
    def test_refill_transfers_exact_amount_only_after_confirmed_lower(self):
        original = exhausted()
        held = open_debit(original, 'refill', 1800 * MICRO, 1, refill=True)
        self.assertEqual(held.gateway, original.gateway)
        self.assertEqual(finish_debit(held, '0', 2)[1], 'waiting_readback_or_lower')
        ready = confirmed(held)
        refilled, outcome = finish_debit(ready, '0', 21, hold_id='refill')
        self.assertEqual(outcome, 'refilled')
        self.assertEqual(refilled.gateway, 2000 * MICRO)
        self.assertEqual(refilled.wallet, original.wallet)
        self.assertEqual(limit(refilled, 21), limit(held, 21))
        self.assertEqual(open_debit(refilled, 'refill', 1800 * MICRO, 22, refill=True), refilled)
        self.assertEqual(finish_debit(refilled, '0', 22, hold_id='refill'), (refilled, 'refilled'))

    def test_short_wallet_and_invalid_refills_never_allocate(self):
        for state, amount in [(exhausted(1000 * MICRO), 1800 * MICRO),
                              (exhausted(), 1800 * MICRO - 1),
                              (replace(exhausted(), gateway=500 * MICRO), 1500 * MICRO),
                              (replace(exhausted(), final=True), 1800 * MICRO),
                              (replace(exhausted(), disable_reason='counter_decreased'), 1800 * MICRO)]:
            with self.subTest(state=state, amount=amount), self.assertRaises(ValueError):
                open_debit(state, 'refill', amount, 1, refill=True)

    def test_pending_refill_serializes_different_keys_and_replays_same_key(self):
        held = open_debit(exhausted(), 'one', 1800 * MICRO, 1, refill=True)
        self.assertEqual(open_debit(held, 'one', 1800 * MICRO, 2, refill=True), held)
        with self.assertRaises(ValueError):
            open_debit(held, 'two', 1800 * MICRO, 2, refill=True)
        with self.assertRaises(ValueError):
            open_debit(held, 'one', 1799 * MICRO, 2, refill=True)

    def test_model_usage_has_first_claim_and_refill_timeout_releases(self):
        held = open_debit(exhausted(3000 * MICRO), 'refill', 1800 * MICRO, 1, refill=True)
        ready = confirmed(held)
        result, outcome = finish_debit(ready, '0.05', 21, hold_id='refill')
        self.assertEqual(outcome, 'refused_insufficient')
        self.assertEqual(result.gateway, 200 * MICRO)
        self.assertEqual(result.absorbed, 0)
        self.assertEqual(result.wallet, 3000 * MICRO - money(50_000))
        timed, outcome = finish_debit(held, '0', 601, hold_id='refill')
        self.assertEqual(outcome, 'refused_timeout')
        self.assertEqual((timed.wallet, timed.gateway), (3000 * MICRO, 200 * MICRO))

    def test_exhaustion_after_refill_preserves_whole_micro_usd_equality(self):
        state = exhausted()
        state, _ = finish_debit(confirmed(open_debit(state, 'r', 1800 * MICRO, 1, refill=True)), '0', 21)
        state = gateway_finish(gateway_hold(state, 'g', 2000 * MICRO), 'g', release=False)
        self.assertEqual(state.gateway, 0)
        with self.assertRaises(ValueError):
            gateway_hold(state, 'exhausted', 1)
        state, audit = settle(state, '0.2000019', 30)
        self.assertEqual(audit['due_micro_protons'], money(200001))
        self.assertEqual(audit['debit_micro_protons'] + audit['absorbed_micro_protons'], money(state.settled))
        self.assertEqual(state.wallet, 0)
        self.assertEqual(state.absorbed, money(200001) - 8000 * MICRO)


if __name__ == '__main__':
    unittest.main()
