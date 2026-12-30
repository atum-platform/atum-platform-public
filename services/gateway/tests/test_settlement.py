"""Offline settlement contracts + seeded property checks."""
from dataclasses import asdict, replace
from decimal import Decimal
import json
import random
import unittest

from atum_gateway.settlement import (
    State, Loss, Hold, MICRO, WINDOW, begin_write, counter_regressed, credit, finish_debit, gateway_finish,
    gateway_hold, limit, money, open_debit, readback, reserve, rotate, settle,
    units, write_result,
)


def initial(dollars=10, **kwargs):
    return State("owner-1", "owner", "owner-1", "a" * 64,
                 money(dollars * MICRO), allowance_micro_usd=1_000_000_000, applied_limit=dollars * MICRO, applied_rev=0, **kwargs)


def apply(state, at=20):
    sent, request = begin_write(state, at)
    return write_result(sent, confirmed=True) if request else sent


class SettlementTests(unittest.TestCase):
    def test_media_provider_cost_survives_oversized_or_lost_response(self):
        # The host's delivery result never feeds the management usage counter.
        # A billed image followed by video increments the same owner watermark.
        state = initial()
        for counter, delta in (("0.075", "0.075"), ("0.2", "0.125")):
            state, audit = settle(state, counter, 100)
            self.assertEqual(audit["debit_micro_protons"], money(units(delta)))
            self.assertEqual(state.wallet, money(10 * MICRO) - money(units(counter)))
        replayed, audit = settle(state, "0.2", 101)
        self.assertEqual(replayed.wallet, state.wallet)
        self.assertEqual(audit["debit_micro_protons"], 0)

    def test_top_up_does_not_recredit_unsettled_spend(self):
        state = credit(initial(), money(MICRO))
        self.assertEqual(limit(state, 0), 11 * MICRO)  # U=8 is deliberately absent
        state, audit = settle(state, "8", 100)
        self.assertEqual(state.wallet, money(3 * MICRO))
        self.assertEqual(limit(state, 100), 11 * MICRO)
        self.assertEqual(audit["replay_identity"], [state.key_hash, 8 * MICRO])
        self.assertEqual((audit["payer"], audit["audience_type"], audit["audience_scope_id"]),
                         ("owner-1", "owner", "owner-1"))

    def test_zero_and_shortfall_no_headroom_no_debt(self):
        state, audit = settle(initial(1), "1.5", 100)
        self.assertEqual(state.wallet, 0)
        self.assertEqual(state.absorbed, money(500000))
        self.assertEqual(limit(state, 100), state.settled)
        self.assertEqual(audit["debit_micro_protons"], money(MICRO))
        state = credit(state, money(MICRO))
        self.assertEqual(limit(state, 100) - state.settled, MICRO)

    def test_both_loss_lines_at_threshold_and_latched(self):
        state, _ = settle(initial(0), "1.999999", 100)
        self.assertIsNone(state.disable_reason)
        state, _ = settle(initial(0), "2", 100)
        self.assertEqual(state.disable_reason, "tick_loss_over_2_usd")
        self.assertIsNotNone(credit(state, money(100 * MICRO)).disable_reason)
        state = initial(0, losses=tuple(Loss(50, money(MICRO)) for _ in range(10)), absorbed=money(10 * MICRO))
        state, _ = settle(state, "0", 100)
        self.assertEqual(state.disable_reason, "owner_loss_over_10_usd_30d")

    def test_applied_limit_loss_line_even_when_wallet_available(self):
        state = credit(initial(1), money(10 * MICRO))  # raise has not reached provider
        state, _ = settle(state, "3.000001", 100)
        self.assertEqual(state.absorbed, 0)
        self.assertEqual(state.disable_reason, "tick_loss_over_2_usd")

    def test_reserve_window_and_clock_skew(self):
        state = initial(10, clock=1000, losses=(Loss(1000, money(1000001)),))
        self.assertEqual(reserve(state, 0), money(MICRO))
        self.assertEqual(limit(state, 0), 9 * MICRO)
        self.assertEqual(reserve(state, 1000 + WINDOW), money(MICRO))
        self.assertEqual(reserve(state, 1001 + WINDOW), 0)
        state, _ = settle(state, "0", 0)
        self.assertEqual(state.clock, 0)

    def test_counter_decrease_never_refunds_or_advances(self):
        state, _ = settle(initial(), "1.0000009", 100)
        decreased, row = settle(state, "1.0000008", 101)
        self.assertEqual((decreased.wallet, decreased.settled), (state.wallet, state.settled))
        self.assertEqual(decreased.disable_reason, "counter_decreased")
        self.assertEqual(row["event"], "counter_decreased")
        reset, _ = settle(decreased, "0", 102)
        self.assertEqual(reset.settled, state.settled)

    def test_final_rounding_once_requires_disabled(self):
        state, _ = settle(initial(), "0.0000001", 100)
        self.assertEqual(state.settled, 0)
        with self.assertRaises(ValueError):
            settle(state, "0.0000001", 101, final=True)
        state, row = settle(replace(state, provider_disabled=True), "0.0000001", 101, final=True)
        self.assertEqual(state.settled, 1)
        self.assertEqual(row["debit_micro_protons"], money(1))
        replay, _ = settle(state, "0.0000001", 102, final=True)
        self.assertEqual(state.wallet, replay.wallet)
        late, audit = settle(state, "0.1", 103)
        self.assertTrue(audit["post_final"])
        self.assertEqual(late.wallet, state.wallet)
        self.assertEqual(audit["debit_micro_protons"], 0)
        self.assertGreater(audit["absorbed_micro_protons"], 0)
        self.assertTrue(late.final)

    def test_repeated_exhaust_raise_exhaust_accumulates_loss(self):
        state = initial(1)
        for cycle in range(3):
            if cycle:
                state = apply(credit(state, money(MICRO)), 100 * cycle)
            observed = Decimal(state.applied_limit + 500000) / MICRO
            state, _ = settle(state, observed, 100 * cycle + 30)
            self.assertEqual(state.wallet, 0)
            self.assertEqual(limit(state, state.clock), state.settled)
            self.assertEqual(state.absorbed, money(500000 * (cycle + 1)))

    def test_baselined_counter_cannot_move_backwards(self):
        state = replace(initial(), settled=5 * MICRO)
        decreased, audit = settle(state, "1", 100)
        self.assertEqual(decreased.settled, state.settled)
        self.assertEqual(decreased.wallet, state.wallet)
        self.assertEqual(audit["event"], "counter_decreased")

    def test_integer_money_only(self):
        for value in (1.5, True):
            with self.assertRaises(ValueError):
                replace(initial(), wallet=value)
            with self.assertRaises(ValueError):
                money(value)

    def test_invalid_usage(self):
        for value in ("NaN", "Infinity", "-1"):
            with self.assertRaises(ValueError):
                settle(initial(), value, 1)

    def test_rounding_poll_frequency_property(self):
        rng = random.Random(1112)
        for _ in range(150):
            state = initial(100)
            total = Decimal(0)
            charged = 0
            for step in range(40):
                total += Decimal(rng.randrange(100000000)) / 1000000000
                state, row = settle(state, total, step)
                charged += row["debit_micro_protons"]
                self.assertEqual(charged, money(units(total)))
            once, _ = settle(initial(100), total, 40)
            self.assertEqual(state.wallet, once.wallet)

    def test_funded_limit_and_conservation_property(self):
        rng = random.Random(1113)
        for _ in range(300):
            wallet = rng.randrange(money(20 * MICRO))
            gateway = rng.randrange(wallet + 1)
            state = replace(initial(0), wallet=wallet, gateway=gateway)
            usage = Decimal(rng.randrange(25 * MICRO)) / MICRO
            result, audit = settle(state, usage, 100)
            self.assertEqual(audit["due_micro_protons"], audit["debit_micro_protons"] + audit["absorbed_micro_protons"])
            self.assertGreaterEqual(result.wallet, gateway)
            self.assertLessEqual(money(limit(result, 100) - result.settled), max(0, result.wallet - gateway - reserve(result, 100)))
            replay, audit2 = settle(result, usage, 100)
            self.assertEqual(result, replay)
            self.assertEqual(audit2["due_micro_protons"], 0)


class WriterDebitTests(unittest.TestCase):
    def test_stale_outbox_recomputes_current_not_old_credit(self):
        credited = credit(initial(), money(MICRO))
        state = open_debit(credited, "purchase", money(5 * MICRO), 1)
        state = apply(state)
        self.assertEqual(state.applied_limit, 6 * MICRO)
        state, outcome = finish_debit(state, "0", 21, hold_id="purchase")
        self.assertEqual(outcome, "charged")
        replay, write = begin_write(state, 100)  # stale credit wakeup
        self.assertIsNone(write)
        self.assertEqual(replay.applied_limit, 6 * MICRO)
        self.assertEqual(finish_debit(state, "0", 200, hold_id="purchase"), (state, "charged"))

    def test_unknown_outcome_blocks_send_and_debit(self):
        state = open_debit(initial(), "p", money(5 * MICRO), 1)
        sent, _ = begin_write(state, 20)
        for recovered in (sent, write_result(sent, confirmed=False)):
            with self.assertRaises(ValueError):
                begin_write(recovered, 40)
            self.assertEqual(finish_debit(recovered, "0", 40)[1], "waiting_readback_or_lower")
            resolved = readback(recovered, 5 * MICRO, False)
            self.assertEqual(finish_debit(resolved, "0", 40)[1], "charged")
            rejected = readback(recovered, 10 * MICRO, False)
            self.assertEqual(finish_debit(rejected, "0", 40)[1], "waiting_readback_or_lower")

    def test_credit_while_unknown_waits_for_readback(self):
        sent, _ = begin_write(credit(initial(), money(MICRO)), 20)
        state = credit(write_result(sent, confirmed=False), money(MICRO))
        state = readback(state, 11 * MICRO, False)
        state, write = begin_write(state, 40)
        self.assertEqual(write["limit_micro_usd"], 12 * MICRO)

    def test_lower_read_usage_has_first_claim(self):
        state = apply(open_debit(initial(), "p", money(5 * MICRO), 1))
        state, outcome = finish_debit(state, "8", 30, hold_id="p")
        self.assertEqual(outcome, "refused_insufficient")
        self.assertEqual(state.wallet, money(2 * MICRO))
        self.assertEqual(state.absorbed, 0)
        self.assertEqual(limit(state, 30), 10 * MICRO)

    def test_settlement_during_pending_debit_refuses_hold(self):
        state = open_debit(initial(), "p", money(5 * MICRO), 1)
        state, _ = settle(state, "8", 10)
        self.assertIsNone(state.hold)
        self.assertEqual(state.absorbed, 0)
        self.assertEqual(state.wallet, money(2 * MICRO))
        self.assertEqual(finish_debit(state, "8", 11, hold_id="p")[1], "refused_usage_priority")

    def test_crashes_before_after_lower_and_read_and_timeout(self):
        held = open_debit(initial(), "p", money(5 * MICRO), 10)
        self.assertEqual(open_debit(held, "p", money(5 * MICRO), 10), held)
        for state in (held, begin_write(held, 20)[0], apply(held)):
            result, outcome = finish_debit(state, "0", 610, hold_id="p")
            self.assertEqual(outcome, "refused_timeout")
            self.assertEqual(result.wallet, initial().wallet)
        confirmed = apply(held)
        one = finish_debit(confirmed, "1", 30, hold_id="p")
        two = finish_debit(confirmed, "1", 30, hold_id="p")
        self.assertEqual(one, two)  # crash after GET before transaction
        self.assertEqual(finish_debit(one[0], "1", 40, hold_id="p"), one)

    def test_gateway_exclusive_allocation_release_charge_refill(self):
        state = replace(initial(), gateway=2000 * MICRO)
        expected = limit(state, 0)
        held = gateway_hold(state, "g", 1600 * MICRO)
        self.assertEqual(limit(held, 0), expected)
        self.assertEqual(gateway_hold(held, "g", 1600 * MICRO), held)
        released = gateway_finish(held, "g", release=True)
        self.assertEqual(released.wallet, state.wallet)
        self.assertEqual(gateway_finish(released, "g", release=True), released)
        charged = gateway_finish(held, "g", release=False)
        self.assertEqual(limit(charged, 0), expected)
        with self.assertRaises(ValueError):
            gateway_hold(charged, "big", 500 * MICRO)
        refilled, outcome = finish_debit(apply(open_debit(charged, "refill", 1600 * MICRO, 1, refill=True)), "0", 21)
        self.assertEqual(outcome, 'refilled')
        self.assertEqual(refilled.gateway, state.gateway)
        self.assertEqual(refilled.wallet, charged.wallet)

    def test_rotation_disable_then_final_then_new_watermark(self):
        with self.assertRaises(ValueError):
            rotate(initial(), "b" * 64)
        state = replace(initial(), disable_reason="rotation")
        state = apply(state)
        state, _ = settle(state, "1.0000001", 30, final=True)
        new = rotate(state, "b" * 64)
        self.assertEqual(new.settled, 0)
        self.assertEqual(new.absorbed, state.absorbed)
        self.assertEqual(new.losses, state.losses)
        self.assertEqual(new.wallet, state.wallet)
        self.assertIsNone(new.disable_reason)  # routine rotation is not a loss-line reset

    def test_readback_reconcile_preserves_confirmed_revision(self):
        held = apply(open_debit(initial(), "p", money(MICRO), 1))
        reconciled = readback(held, held.applied_limit, held.provider_disabled)
        self.assertEqual(finish_debit(reconciled, "0", 30)[1], "charged")
        # Reserve already denies all model headroom: no unnecessary write.
        empty = replace(initial(1), losses=(Loss(0, money(2 * MICRO)),), applied_limit=0)
        held = open_debit(empty, "p", money(MICRO), 1)
        confirmed, write = begin_write(held, 20)
        self.assertIsNone(write)
        self.assertEqual(finish_debit(confirmed, "0", 30)[1], "charged")

    def test_write_budget_throttle_and_disable_priority(self):
        state = credit(initial(), money(MICRO))
        self.assertIsNone(begin_write(state, 20, general_budget=False)[1])
        lower = open_debit(state, "p", money(2 * MICRO), 1)
        self.assertIsNotNone(begin_write(lower, 20, general_budget=False)[1])
        state = apply(state)
        self.assertIsNone(begin_write(credit(state, 1), 21)[1])
        disabled, write = begin_write(replace(state, disable_reason="loss"), 21, general_budget=False)
        self.assertTrue(write["disabled"])
        self.assertTrue(write_result(disabled, confirmed=True).provider_disabled)


class DecodeTests(unittest.TestCase):
    def test_decode_roundtrips_state_with_nested_losses_holds_and_tuples(self):
        from atum_gateway.usage_billing import decode

        state = replace(
            initial(),
            losses=(Loss(100, money(500)), Loss(200, money(1000))),
            hold=Hold("h1", money(2 * MICRO), 150, 3, "gateway_refill"),
            completed_debits=(("d1", "charged"), ("d2", "refused_timeout")),
            gateway_holds=(("g1", money(MICRO)),),
            completed_gateway=("g0",),
        )
        serialized = json.loads(json.dumps(asdict(state)))
        self.assertEqual(decode(serialized), state)

    def test_decode_handles_empty_optional_collections_and_null_hold(self):
        from atum_gateway.usage_billing import decode

        state = initial()
        serialized = json.loads(json.dumps(asdict(state)))
        for key in ("losses", "completed_debits", "gateway_holds", "completed_gateway"):
            serialized.pop(key, None)
        self.assertEqual(decode(serialized), state)


class CounterPredicateParityTests(unittest.TestCase):
    """0632 records counter_regressed per observation; it must be settle's own check."""

    def test_the_helper_is_exactly_the_settlement_outcome(self):
        rng = random.Random(632)
        readings = ["0", "0.0000001", "0.0001001", "0.0001009", "0.0002601", "0.0002609",
                    "0.04", "0.05", "0.1", "0.1000001", "0.1000009", "1", "5.0000001"]
        cases = 0
        for highwater in readings:
            for settled in (0, 1, 100, 260, 100_000, 5 * MICRO):
                for final_state in (False, True):
                    state = replace(initial(), raw_highwater=highwater, settled=settled,
                                    final=final_state, provider_disabled=True,
                                    disable_reason=rng.choice((None, "counter_decreased", "wallet_empty")))
                    for usage in readings:
                        for final in (False, True):
                            expected = settle(state, usage, 100, final=final)[1]["event"] == "counter_decreased"
                            self.assertEqual(counter_regressed(state, usage, final=final), expected,
                                             (highwater, settled, final_state, usage, final))
                            cases += 1
        self.assertEqual(cases, len(readings) ** 2 * 6 * 2 * 2)

    def test_the_helper_is_pure(self):
        state = replace(initial(), raw_highwater="0.0002609", settled=260)
        before = asdict(state)
        self.assertTrue(counter_regressed(state, "0.0002601"))
        self.assertFalse(counter_regressed(state, "0.0002609"))
        self.assertEqual(asdict(state), before)


if __name__ == "__main__":
    unittest.main()
