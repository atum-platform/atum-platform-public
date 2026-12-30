"""Owner decision, 2026-11-19: five-percent settlement steps plus a live balance.

Two things the owner asked for: debits that follow the burn instead of one ~$1
drop, and a balance that shows spent-but-not-yet-billed usage. Both are cadence
and display work; no money rule in settlement.py moves. Offline, with the same
pure transitions and fake-provider shapes the other billing suites use.
"""
from dataclasses import replace
from unittest import TestCase
from unittest.mock import Mock, patch

from atum_gateway import usage_billing as billing
from atum_gateway.settlement import (MICRO, State, begin_write, limit, money,
                                     settle, write_result)
from atum_gateway.usage_billing import (BillingConfig, replenish_step,
                                        replenishment_due)


def fresh(wallet_dollars=24):
    return State('owner', 'owner', 'owner', 'a' * 64, money(wallet_dollars * MICRO), gateway=0)


def applied(state, at=20):
    sent, request = begin_write(state, at)
    return write_result(sent, confirmed=True) if request else sent


def poll(state, usage, at, config=BillingConfig()):
    """One tick's money work: settle only when a step of the window is used."""
    if replenishment_due(state, usage, config):
        state, _ = settle(state, usage, at)
    return state


class FivePercentStepTests(TestCase):
    def test_one_step_of_the_owner_window_is_ten_cents_and_4050_protons(self):
        cfg = BillingConfig()
        state = applied(fresh())
        step = replenish_step(state.applied_limit - state.settled, cfg)
        self.assertEqual(step, 100_000)
        self.assertEqual(money(step), 4_050 * MICRO)

    def test_a_pinned_percentage_still_overrides_the_step(self):
        # The shipped default is the owner's decision; an explicit job config wins.
        state = applied(fresh())
        self.assertEqual(replenish_step(state.applied_limit - state.settled,
                                        BillingConfig(replenish_percent=50)), MICRO)

    def test_the_step_is_exact_at_its_boundary(self):
        cfg = BillingConfig()
        state = applied(fresh())
        self.assertFalse(replenishment_due(state, '0.099999', cfg))
        self.assertTrue(replenishment_due(state, '0.1', cfg))

    def test_twenty_steps_consume_the_window_without_exceeding_it(self):
        cfg = BillingConfig()
        state = applied(fresh())
        settlements = 0
        for tenth in range(1, 41):
            at = 20 + tenth * cfg.poll_seconds
            before = state.settled
            state = poll(state, str(tenth / 20), at, cfg)
            if state.settled > before:
                settlements += 1
                # Raising after each settle keeps the same $2 exposure bound.
                state = applied(state, at + 1)
            self.assertLessEqual(limit(state, at) - state.settled, 2 * MICRO)
            self.assertGreater(limit(state, at), state.settled)
            self.assertLessEqual(state.settled - before, 2 * MICRO)
        # $2 of usage in ten-cent steps is twenty settlements, not two.
        self.assertEqual(settlements, 20)
        self.assertEqual(state.settled, 2 * MICRO)

    def test_unbilled_usage_stays_inside_one_step_between_settlements(self):
        cfg = BillingConfig()
        state = applied(fresh())
        state = poll(state, '0.099999', 40, cfg)
        self.assertEqual(state.settled, 0)
        # What the live balance must subtract: the observed usage, not the watermark.
        self.assertEqual(billing.units('0.099999') - state.settled, 99_999)
        self.assertEqual(money(billing.units('0.099999') - state.settled), 4_049_959_500)

    def test_a_thin_wallet_settles_its_whole_window_instead_of_stalling(self):
        cfg = BillingConfig()
        # A $0.20 window cannot fund a ten-cent step twice; the floor keeps the
        # step at half the window instead of one cent.
        self.assertEqual(replenish_step(200_000, cfg), 50_000)
        # Below the floor the step becomes the window itself: no poll is wasted
        # on an amount the provider key can never reach.
        for allowance in (10_000, 1, 0):
            self.assertEqual(replenish_step(allowance, cfg), allowance)
            state = replace_window(applied(fresh()), allowance)
            self.assertTrue(replenishment_due(state, str(allowance / MICRO), cfg))


def replace_window(state, allowance_micro_usd):
    """A key whose applied limit is exactly `allowance` above its watermark."""
    return replace(state, settled=0, applied_limit=allowance_micro_usd)


class RaiseBudgetTests(TestCase):
    """The 5% cadence must stay inside the writer budget it has to share."""

    def test_a_poll_cadence_bounds_regular_writes_below_the_hourly_guard(self):
        cfg = BillingConfig()
        per_hour = 3600 // cfg.poll_seconds
        self.assertEqual(per_hour, 240)
        self.assertLess(per_hour, 360)
        # The ten-second writer floor in begin_write is what the 360/h guard
        # exists for; a 15-second poll never reaches it with regular steps.
        state = applied(fresh())
        self.assertIsNone(begin_write(state, state.last_write_at + 5)[1])

    def test_a_heavy_day_stays_far_inside_the_shared_daily_write_budget(self):
        cfg = BillingConfig()
        step = replenish_step(2 * MICRO, cfg)
        # Writes per dollar of managed spend at a full window.
        self.assertEqual(MICRO // step, 10)
        # A very heavy personal day: $50 of inference is 500 settlements.
        self.assertLess(50 * (MICRO // step), 9000)
        # The absolute cadence bound, a spend of the whole window every minute
        # for a day, is still inside the 9000 general raises the writer reserves.
        self.assertLess((3600 // cfg.poll_seconds) * 24, 9000)
        # Reaching the poll bound at 5% takes $24/hour, not $240/hour.
        self.assertEqual((3600 // cfg.poll_seconds) * step, 24 * MICRO)

    def test_a_two_dollar_hour_writes_twenty_times(self):
        cfg = BillingConfig()
        state = applied(fresh())
        writes = 0
        at = 20
        for minute in range(60):
            at += cfg.poll_seconds
            usage = str((minute + 1) / 30)  # $2 per hour, a whole window.
            if replenishment_due(state, usage, cfg):
                state, _ = settle(state, usage, at)
                state = applied(state, at + 1)
                writes += 1
            self.assertLessEqual(writes, 3600 // cfg.poll_seconds)
        self.assertLessEqual(writes, 20)


class ObservationCacheTests(TestCase):
    """The poll records what it read; money keeps using the settled watermark."""

    def test_the_observation_is_cached_only_when_its_column_exists(self):
        for supported, expected in ((True, [(250_000, 'a' * 64)]), (False, [])):
            conn = FakeConn(supported)
            billing.record_observation(conn, 'a' * 64, '0.25')
            self.assertEqual(conn.updates, expected)
            self.assertEqual(conn.checks, 1)

    def test_a_rolled_back_column_stops_the_cache_without_failing_the_tick(self):
        conn = FakeConn(True)
        billing.record_observation(conn, 'a' * 64, '0.25')
        conn.supported = False
        billing.record_observation(conn, 'a' * 64, '0.5')
        self.assertEqual(conn.updates, [(250_000, 'a' * 64)])

    def test_settling_leaves_nothing_for_the_balance_to_subtract(self):
        cfg = BillingConfig()
        state = applied(fresh())
        state, _ = settle(state, '0.1', 40)
        self.assertEqual(billing.units('0.1') - state.settled, 0)
        # And the raise after that settlement keeps the window, not the burn.
        state = applied(state, 41)
        self.assertEqual(state.applied_limit, billing.units('0.1') + 2 * MICRO)
        self.assertEqual(limit(state, 41) - state.settled, 2 * MICRO)


LEGACY_OBSERVATION = """update atum_private.hermes_usage_keys
            set observed_micro_usd=%s, observed_at=clock_timestamp() where key_hash=%s"""
VERDICT = 'update atum_private.hermes_usage_keys set counter_state=%s where key_hash=%s'


def keyed(raw_highwater='0', settled=0, final=False, **fields):
    return replace(fresh(), raw_highwater=raw_highwater, settled=settled, final=final, **fields)


class CounterEvidenceTests(TestCase):
    """0632: the poll records whether this exact reading passes settlement's check."""

    def verdict(self, state, usage):
        conn = FakeConn(True, evidence=True)
        billing.record_observation(conn, 'a' * 64, usage, state)
        self.assertEqual(conn.statements, [LEGACY_OBSERVATION, VERDICT])
        self.assertEqual(conn.updates[0], (billing.units(usage), 'a' * 64))
        return conn.updates[1][0]

    def test_observation_first_then_verdict_in_the_same_call(self):
        conn = FakeConn(True, evidence=True)
        billing.record_observation(conn, 'a' * 64, '0.25', keyed())
        self.assertEqual(conn.statements, [LEGACY_OBSERVATION, VERDICT])
        self.assertEqual(conn.updates, [(250_000, 'a' * 64), ('verified', 'a' * 64)])
        self.assertEqual((conn.checks, conn.evidence_checks), (1, 1))

    def test_without_0632_or_without_state_the_legacy_statement_is_byte_identical(self):
        for evidence, state in ((False, keyed()), (True, None), (False, None)):
            conn = FakeConn(True, evidence=evidence)
            billing.record_observation(conn, 'a' * 64, '0.25', state)
            self.assertEqual(conn.statements, [LEGACY_OBSERVATION])
            self.assertEqual(conn.updates, [(250_000, 'a' * 64)])
            self.assertEqual(conn.evidence_checks, int(state is not None))

    def test_without_0522_nothing_is_written_or_probed_for_evidence(self):
        conn = FakeConn(False, evidence=True)
        billing.record_observation(conn, 'a' * 64, '0.25', keyed())
        self.assertEqual((conn.statements, conn.evidence_checks), ([], 0))

    def test_a_rolled_back_0632_returns_to_the_legacy_write_on_the_next_tick(self):
        conn = FakeConn(True, evidence=True)
        billing.record_observation(conn, 'a' * 64, '0.25', keyed())
        conn.evidence = False
        billing.record_observation(conn, 'a' * 64, '0.5', keyed())
        self.assertEqual(conn.statements, [LEGACY_OBSERVATION, VERDICT, LEGACY_OBSERVATION])

    def test_increase_and_equal_readings_are_verified(self):
        self.assertEqual(self.verdict(keyed('0.1', 100_000), '0.25'), 'verified')
        self.assertEqual(self.verdict(keyed('0.1', 100_000), '0.1'), 'verified')

    def test_a_same_rounded_raw_decrease_is_decreased(self):
        # 0.0002609 and 0.0002601 both floor to 260 micro-USD; the raw arm catches it.
        self.assertEqual(billing.units('0.0002601'), billing.units('0.0002609'))
        self.assertEqual(self.verdict(keyed('0.0002609', 260), '0.0002601'), 'decreased')
        self.assertEqual(self.verdict(keyed('0.0001009', 100), '0.0001001'), 'decreased')

    def test_a_reading_below_the_settled_watermark_is_decreased(self):
        self.assertEqual(self.verdict(keyed('0', 5 * MICRO), '1'), 'decreased')

    def test_a_decrease_between_settlements_is_verified_against_settlement_history(self):
        # Coordinator ruling: verified means consistent with settlement history, not a
        # monotonic series. 0.05 -> 0.04 with nothing settled passes the same check.
        self.assertEqual(self.verdict(keyed('0', 0), '0.05'), 'verified')
        self.assertEqual(self.verdict(keyed('0', 0), '0.04'), 'verified')

    def test_a_stopped_key_is_judged_by_its_reading_not_its_stop(self):
        stopped = keyed('0.0002609', 260, disable_reason='counter_decreased')
        self.assertEqual(self.verdict(stopped, '0.0002601'), 'decreased')
        self.assertEqual(self.verdict(stopped, '0.0003'), 'verified')

    def test_a_retired_key_checks_only_the_raw_high_water_mark(self):
        # Final keys settle with ceiling rounding; settle() skips the watermark arm.
        retired = keyed('0.0000001', 1, final=True)
        self.assertEqual(self.verdict(retired, '0.0000001'), 'verified')
        self.assertEqual(self.verdict(retired, '0.5'), 'verified')
        self.assertEqual(self.verdict(retired, '0'), 'decreased')

    def test_the_verdict_never_changes_the_money_state(self):
        state = keyed('0.0002609', 260)
        before = repr(state)
        self.verdict(state, '0.0002601')
        self.assertEqual(repr(state), before)

    def test_an_invalid_reading_writes_nothing(self):
        conn = FakeConn(True, evidence=True)
        with self.assertRaises(ValueError):
            billing.record_observation(conn, 'a' * 64, '-1', keyed())
        self.assertEqual(conn.statements, [])


class FakeConn:
    def __init__(self, supported, evidence=False):
        self.supported, self.evidence, self.updates, self.checks = supported, evidence, [], 0
        self.statements, self.evidence_checks = [], 0

    def execute(self, sql, args=()):
        response = Mock()
        if 'pg_attribute' in sql and 'counter_state' in sql:
            self.evidence_checks += 1
            response.fetchone.return_value = (self.evidence,)
        elif 'pg_attribute' in sql:
            self.checks += 1
            response.fetchone.return_value = (self.supported,)
        else:
            self.updates.append(args)
            self.statements.append(sql)
            response.fetchone.return_value = (1,)
        return response


class PrefetchReadTests(TestCase):
    """Batch 5B: bounded-concurrency OpenRouter read prefetch before serial DB ticks."""

    def test_prefetch_reads_runs_concurrently_bounded_and_isolates_per_key_errors(self):
        import threading
        import time

        keys = [f'{i:064x}' for i in range(12)]
        failed_key = keys[3]
        lock = threading.Lock()
        active = 0
        peak = 0

        class ConcurrentProvider:
            def read(self, key):
                nonlocal active, peak
                with lock:
                    active += 1
                    peak = max(peak, active)
                try:
                    time.sleep(0.015)
                    if key == failed_key:
                        raise RuntimeError('transient_read_error')
                    return {'hash': key, 'usage': '0.01', 'limit': '2', 'disabled': False}
                finally:
                    with lock:
                        active -= 1

        prefetched = billing._prefetch_reads(keys, ConcurrentProvider())
        self.assertGreaterEqual(peak, 2)
        self.assertLessEqual(peak, 8)
        self.assertEqual(len(prefetched), len(keys) - 1)
        self.assertNotIn(failed_key, prefetched)
        for key in keys:
            if key != failed_key:
                self.assertEqual(prefetched[key]['hash'], key)

    def test_prefetch_skips_threadpool_for_single_key(self):
        provider = Mock()
        self.assertEqual(billing._prefetch_reads(['a' * 64], provider), {})
        provider.read.assert_not_called()

    def test_tick_uses_prefetched_read_once_and_still_reads_live_on_write_readback(self):
        from contextlib import nullcontext
        from dataclasses import asdict
        import json
        import time

        key = 'a' * 64
        # 1. Idle state: tick consumes _prefetched_read without calling provider.read().
        idle_state = replace(applied(fresh()), gateway=2000 * MICRO, clock=100)
        prefetched_data = {'hash': key, 'usage': '0.01', 'limit': '2', 'disabled': False}

        class MinimalConn:
            def __init__(self, state):
                self.doc = asdict(state)
                self.state = state

            def transaction(self):
                return nullcontext()

            def execute(self, sql, params=()):
                res = Mock()
                if 'pg_advisory_lock(' in sql or 'pg_advisory_unlock(' in sql:
                    res.fetchone.return_value = (None,)
                elif 'hermes_wallet_lock' in sql:
                    res.fetchone.return_value = (self.state.payer, 'agent-1', self.state.audience_type, self.state.audience_scope_id, self.state.wallet)
                elif 'for update of k' in sql:
                    res.fetchone.return_value = (self.doc, self.state.purpose, False, None, 100, [], [], None)
                elif 'select xmin::text' in sql:
                    res.fetchone.return_value = ('17',)
                elif 'pg_attribute' in sql:
                    res.fetchone.return_value = (False,)
                elif 'revision>delivered' in sql:
                    res.fetchone.return_value = (False,)
                elif 'hermes_wallet_notice' in sql:
                    res.fetchone.return_value = (None,)
                elif 'update atum_private.hermes_usage_keys set state=' in sql:
                    self.doc = json.loads(params[0])
                    res.fetchone.return_value = None
                else:
                    raise AssertionError(f'unexpected SQL: {sql}')
                return res

        provider = Mock()
        conn = MinimalConn(idle_state)
        reading = ('17', time.monotonic(), prefetched_data)
        audit = billing.tick(conn, key, provider, at=100, _prefetched_read=reading)
        self.assertEqual(audit['event'], 'poll')
        provider.read.assert_not_called()

        # 2. in_flight write_state: _drain MUST perform live provider.read() readback even when _prefetched_read was given.
        inflight_state = replace(idle_state, write_state='in_flight', sent_limit=2 * MICRO, sent_rev=1)
        conn2 = MinimalConn(inflight_state)
        provider2 = Mock()
        provider2.read.return_value = {'hash': key, 'usage': '0.01', 'limit': '2', 'disabled': False}
        audit2 = billing.tick(conn2, key, provider2, at=100, _prefetched_read=reading)
        self.assertEqual(audit2['event'], 'poll')
        provider2.read.assert_called_once_with(key)

        # Even an idle key can have completed a write since the prefetch.
        # A delayed batch must also read live, even without a write.
        for version, age in [('16', 0), ('17', 60)]:
            provider = Mock()
            provider.read.return_value = prefetched_data
            stale = (version, time.monotonic() - age, {**prefetched_data, 'disabled': True})
            billing.tick(MinimalConn(idle_state), key, provider, at=100, _prefetched_read=stale)
            provider.read.assert_called_once_with(key)
