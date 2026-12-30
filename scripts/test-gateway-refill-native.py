"""G6 refill contracts against native ledger, never provider/network accounts."""
import concurrent.futures
import json
from dataclasses import replace
from decimal import Decimal
import os
import threading
import time
import unittest
import uuid

import psycopg

from atum_gateway.settlement import MICRO, money
from atum_gateway.usage_billing import (
    complete_debit, drain, enroll, gateway_complete, gateway_use, load,
    request_gateway_refill, settlement, start_debit, tick, value,
)


class Provider:
    def __init__(self):
        self.limit, self.disabled, self.usage, self.writes, self.lose = 0, False, '0', [], False

    def read(self, key):
        return dict(hash=key, limit=str(Decimal(self.limit)/MICRO), disabled=self.disabled,
                    usage=self.usage, limit_reset=None)

    def write(self, key, limit, disabled):
        self.limit, self.disabled = limit, disabled
        self.writes.append((limit, disabled))
        if self.lose:
            self.lose = False
            raise TimeoutError('synthetic lost response')
        return self.read(key)


class RefillFixture(unittest.TestCase):
    def connect(self, service=True):
        conn = psycopg.connect(autocommit=True)
        self.addCleanup(conn.close)
        if service:
            conn.execute('set role service_role')
        return conn

    def setUp(self):
        self.admin, self.c = self.connect(False), self.connect()
        label = 'refill-' + uuid.uuid4().hex
        self.owner = value(self.admin, "select atum.matrix_resolve_principal('https://refill.invalid',%s)->>'principal'", (label,))
        self.agent = value(self.admin, "select atum.matrix_assign_agent(%s,'https://refill.invalid',%s,%s)", (self.owner, label+'-agent', '@'+label+':refill.invalid'))
        self.admin.execute("insert into atum_private.agent_runtime(agent,owner,runtime,computer) values(%s,%s,'hermes',gen_random_uuid())", (self.agent, self.owner))
        value(self.c, "select ledger.topup(%s,10000000000,%s,%s)", (self.owner, label, label))
        self.key, self.provider, self.at = uuid.uuid4().hex*2, Provider(), int(time.time())
        enroll(self.c, self.key, self.owner, self.agent)
        drain(self.c, self.key, self.provider, self.at)
        h = gateway_use(self.c, self.key, 1800*MICRO, label)
        gateway_complete(self.c, self.key, h)

    def state(self):
        with self.c.transaction():
            return load(self.c, self.key)

    def tearDown(self):
        self.assertTrue(value(self.admin, 'select bool_and(ok) from ledger.check_invariants()'))

    def start(self, identity='refill'):
        return start_debit(self.c, self.key, 1800*MICRO, identity, self.at+1, refill=True)

    def finish(self, hold, usage='0'):
        drain(self.c, self.key, self.provider, self.at+11)
        return complete_debit(self.c, self.key, hold, usage, self.at+12)


class NativeRefillTests(RefillFixture):
    def test_failed_refill_rolls_back_but_tick_still_writes_current_lower(self):
        value(self.c, "select ledger.charge(%s,1000000000,'usage_storage','lower required',%s)", (self.owner,self.key))
        self.admin.execute("create function public.g6_refill_insert_crash() returns trigger language plpgsql as $$begin raise exception 'synthetic_private_refill_failure'; end $$")
        self.admin.execute('create trigger g6_refill_insert_crash before insert on atum_private.hermes_gateway_refills for each row execute function public.g6_refill_insert_crash()')
        previous=self.provider.limit
        try:
            audit=tick(self.c,self.key,self.provider,self.at+11)
        finally:
            self.admin.execute('drop trigger g6_refill_insert_crash on atum_private.hermes_gateway_refills')
            self.admin.execute('drop function public.g6_refill_insert_crash()')
        self.assertLess(self.provider.limit,previous)
        self.assertEqual(self.provider.limit,7000*MICRO//40500)
        self.assertEqual(audit['gateway_refill_error'],'RaiseException')
        self.assertNotIn('synthetic_private_refill_failure',repr(audit))
        self.assertEqual((self.state().wallet,self.state().gateway),(7200*MICRO,200*MICRO))
        self.assertIsNone(self.state().hold)
        self.assertEqual(value(self.admin,"select count(*) from ledger.holds where principal=%s and state='open'",(self.owner,)),0)

    def test_near_empty_topups_coalesce_to_one_write_without_second_lower(self):
        for cycle in range(3):
            moment=self.at+100+cycle*100
            wallet=self.state().wallet
            value(self.c,"select ledger.charge(%s,%s,'usage_storage','native exhaustion',%s)",(self.owner,wallet,self.key+':empty:'+str(cycle)))
            tick(self.c,self.key,self.provider,moment)
            self.assertEqual((self.state().wallet,self.state().gateway),(0,0))
            self.provider.writes.clear()
            identity=self.key+':topup:'+str(cycle)
            value(self.c,"select ledger.topup(%s,5000000000,%s,%s)",(self.owner,identity,identity))
            tick(self.c,self.key,self.provider,moment+11)
            self.assertEqual(len(self.provider.writes),1)
            self.assertEqual(self.provider.limit,3000*MICRO//40500)
            tick(self.c,self.key,self.provider,moment+42)
            tick(self.c,self.key,self.provider,moment+53)
            self.assertEqual((self.state().wallet,self.state().gateway),(5000*MICRO,2000*MICRO))
            self.assertEqual(len(self.provider.writes),1)

    def test_exact_allocation_lower_first_and_no_wallet_charge(self):
        before = self.state()
        h = self.start()
        self.assertEqual(complete_debit(self.c, self.key, h, '0', self.at+2), 'waiting_readback_or_lower')
        self.assertEqual(self.state().gateway, before.gateway)
        with self.assertRaises(ValueError):
            gateway_use(self.c, self.key, 201*MICRO, 'not-available-yet')
        self.assertEqual(self.finish(h), 'refilled')
        after = self.state()
        self.assertEqual(after.gateway-before.gateway, 1800*MICRO)
        self.assertEqual(after.wallet, before.wallet)
        self.assertEqual(value(self.admin, 'select state from ledger.holds where id=%s', (h,)), 'released')
        self.assertEqual(value(self.admin, 'select outcome from atum_private.hermes_gateway_refills where hold=%s', (h,)), 'refilled')
        self.assertTrue(value(self.admin, "select payer=%s and audience_type='owner' and audience_scope_id=%s from atum_private.hermes_gateway_refills where hold=%s", (self.owner,self.owner,h)))
        self.assertEqual(value(self.admin, 'select count(*) from ledger.operations where principal=%s and kind not in (\'topup\',\'hold\',\'release\',\'usage_embedding\')', (self.owner,)), 0)

    def test_wallet_short_is_clean_and_auto_waits(self):
        value(self.c, "select ledger.charge(%s,7000000000,'usage_storage','short',%s)", (self.owner, self.key))
        before = self.state()
        with self.assertRaises(ValueError):
            self.start()
        self.assertIsNone(request_gateway_refill(self.c, self.key))
        self.assertEqual(self.state().gateway, before.gateway)
        self.assertEqual(value(self.admin, 'select count(*) from atum_private.hermes_gateway_refills where key_hash=%s', (self.key,)), 0)
        self.assertEqual(value(self.admin, "select count(*) from ledger.holds where principal=%s and state='open'", (self.owner,)), 0)

    def test_concurrent_same_key_admission_and_completion_exactly_once(self):
        barrier = threading.Barrier(2)
        def start(_):
            with psycopg.connect(autocommit=True) as conn:
                conn.execute('set role service_role')
                barrier.wait(timeout=10)
                return start_debit(conn, self.key, 1800*MICRO, 'race', self.at+1, refill=True)
        with concurrent.futures.ThreadPoolExecutor(2) as pool:
            holds = list(pool.map(start, range(2)))
        self.assertEqual(holds[0], holds[1])
        drain(self.c, self.key, self.provider, self.at+11)
        def finish(_):
            with psycopg.connect(autocommit=True) as conn:
                conn.execute('set role service_role')
                return complete_debit(conn, self.key, holds[0], '0', self.at+12)
        with concurrent.futures.ThreadPoolExecutor(2) as pool:
            self.assertEqual(list(pool.map(finish, range(2))), ['refilled', 'refilled'])
        self.assertEqual(self.state().gateway, 2000*MICRO)
        self.assertEqual(value(self.admin, 'select count(*) from atum_private.hermes_gateway_refills where key_hash=%s', (self.key,)), 1)
        self.assertEqual(value(self.admin, 'select count(*) from ledger.operations where kind=\'release\' and reference=%s', (holds[0],)), 1)

    def test_concurrent_distinct_keys_cannot_double_allocate(self):
        barrier = threading.Barrier(2)
        def start(identity):
            with psycopg.connect(autocommit=True) as conn:
                conn.execute('set role service_role')
                barrier.wait(timeout=10)
                try:
                    return start_debit(conn, self.key, 1800*MICRO, identity, self.at+1, refill=True)
                except ValueError:
                    return None
        with concurrent.futures.ThreadPoolExecutor(2) as pool:
            results = list(pool.map(start, ['one', 'two']))
        self.assertEqual(sum(h is not None for h in results), 1)
        self.assertEqual(self.finish(next(h for h in results if h)), 'refilled')
        self.assertEqual(self.state().gateway, 2000*MICRO)

    def test_replay_is_zero_effect_and_changed_amount_conflicts(self):
        h = self.start()
        self.assertEqual(self.finish(h), 'refilled')
        before = self.state()
        count = value(self.admin, 'select count(*) from ledger.operations')
        self.assertEqual(self.start(), h)
        self.assertEqual(complete_debit(self.c, self.key, h, '0', self.at+50), 'refilled')
        self.assertEqual(replace(self.state(),clock=before.clock), before)
        self.assertEqual(value(self.admin, 'select count(*) from ledger.operations'), count)
        with self.assertRaisesRegex(ValueError, 'replay conflict'):
            start_debit(self.c, self.key, 1700*MICRO, 'refill', refill=True)

    def test_old_completed_key_replay_does_not_touch_a_new_pending_refill(self):
        first = self.start()
        self.assertEqual(self.finish(first), 'refilled')
        h = gateway_use(self.c, self.key, 1800*MICRO, 'another-use')
        gateway_complete(self.c, self.key, h)
        second = self.start('second')
        before = self.state()
        self.assertEqual(self.start(), first)
        self.assertEqual(complete_debit(self.c, self.key, first, '0', self.at+13), 'refilled')
        self.assertEqual(replace(self.state(),clock=before.clock), before)
        drain(self.c,self.key,self.provider,self.at+22)
        self.assertEqual(complete_debit(self.c,self.key,second,'0',self.at+23),'refilled')

    def test_exhaustion_after_refill_and_exact_ledger_absorption_equality(self):
        self.assertEqual(self.finish(self.start()), 'refilled')
        h = gateway_use(self.c, self.key, 2000*MICRO, 'exhaust')
        gateway_complete(self.c, self.key, h)
        with self.assertRaises(ValueError):
            gateway_use(self.c, self.key, 1, 'over')
        audit = settlement(self.c, self.key, '0.2000019')
        state = self.state()
        self.assertEqual(state.wallet, 0)
        self.assertEqual(state.gateway, 0)
        self.assertEqual(audit['debit_micro_protons'], 6200*MICRO)
        self.assertEqual(audit['absorbed_micro_protons'], money(200001)-6200*MICRO)
        self.assertEqual(audit['due_micro_protons'], audit['debit_micro_protons']+audit['absorbed_micro_protons'])
        self.assertEqual(value(self.admin, 'select sum(micro_protons) from atum_private.usage_overruns where key_hash=%s', (self.key,)), state.absorbed)
        self.assertEqual(value(self.admin, "select sum((result->>'amount')::bigint) from ledger.operations where kind='usage_model' and principal=%s", (self.owner,))+state.absorbed, money(state.settled))
        self.assertEqual(settlement(self.c, self.key, '0.2000019')['event'], 'replay')

    def test_usage_priority_refuses_refill_and_records_native_settlement(self):
        h = self.start()
        self.assertEqual(self.finish(h, '0.17'), 'refused_insufficient')
        state = self.state()
        self.assertEqual((state.gateway, state.settled, state.absorbed), (200*MICRO, 170000, 0))
        self.assertEqual(value(self.admin, 'select outcome from atum_private.hermes_gateway_refills where hold=%s', (h,)), 'refused_insufficient')
        self.assertEqual(state.wallet, 8200*MICRO-money(170000))

    def test_lost_lower_and_restart_require_readback_before_refill(self):
        h = self.start()
        self.provider.lose = True
        with self.assertRaises(TimeoutError):
            drain(self.c, self.key, self.provider, self.at+11)
        self.assertEqual(complete_debit(self.c, self.key, h, '0', self.at+12), 'waiting_readback_or_lower')
        restarted = self.connect()
        drain(restarted, self.key, self.provider, self.at+13)
        self.assertEqual(complete_debit(restarted, self.key, h, '0', self.at+14), 'refilled')

    def test_crash_after_native_release_rolls_back_allocation_and_receipt(self):
        h = self.start()
        drain(self.c,self.key,self.provider,self.at+11)
        before = self.state()
        self.admin.execute("create function public.g6_refill_crash() returns trigger language plpgsql as $$begin raise exception 'synthetic_refill_crash'; end $$")
        self.admin.execute("create trigger g6_refill_crash before update on atum_private.hermes_gateway_refills for each row execute function public.g6_refill_crash()")
        try:
            with self.assertRaises(psycopg.errors.RaiseException):
                complete_debit(self.c,self.key,h,'0',self.at+12)
            self.assertEqual(replace(self.state(),clock=before.clock),before)
            self.assertEqual(value(self.admin,'select state from ledger.holds where id=%s',(h,)),'open')
            self.assertIsNone(value(self.admin,'select outcome from atum_private.hermes_gateway_refills where hold=%s',(h,)))
        finally:
            self.admin.execute('drop trigger g6_refill_crash on atum_private.hermes_gateway_refills')
            self.admin.execute('drop function public.g6_refill_crash()')
        self.assertEqual(complete_debit(self.c,self.key,h,'0',self.at+13),'refilled')

    def test_timeout_and_stop_release_without_allocation(self):
        h = self.start()
        self.assertEqual(complete_debit(self.c, self.key, h, '0', self.at+601), 'refused_timeout')
        self.assertEqual(self.state().gateway, 200*MICRO)
        h = self.start('second')
        self.admin.execute("insert into atum_private.hermes_payer_stops(payer,reason) values(%s,'counter_decreased')", (self.owner,))
        self.assertEqual(complete_debit(self.c, self.key, h, '0', self.at+2), 'refused_stopped')
        self.assertEqual(self.state().gateway, 200*MICRO)

    def test_pending_settlement_refuses_refill_not_absorbing_held_funds(self):
        h = self.start()
        audit = settlement(self.c, self.key, '0.17')
        self.assertEqual(audit['absorbed_micro_protons'], 0)
        self.assertEqual(complete_debit(self.c, self.key, h, '0.17'), 'refused_usage_priority')
        self.assertEqual(value(self.admin, 'select outcome from atum_private.hermes_gateway_refills where hold=%s', (h,)), 'refused_usage_priority')

    def test_tick_automatically_queues_and_confirms_refill(self):
        tick(self.c, self.key, self.provider, self.at+11)
        state = self.state()
        self.assertEqual(state.hold.kind, 'gateway_refill')
        self.assertEqual(state.gateway, 200*MICRO)
        tick(self.c, self.key, self.provider, self.at+42)
        self.assertEqual(self.state().gateway, 2000*MICRO)
        self.assertIsNone(self.state().hold)

    def test_runtime_move_refuses_admission_and_pending_allocation(self):
        h = self.start()
        self.admin.execute("update atum_private.agent_runtime set state='moving',handover=gen_random_uuid(),target_runtime='controller' where agent=%s", (self.agent,))
        self.assertEqual(complete_debit(self.c, self.key, h, '0'), 'refused_retired')
        with self.assertRaisesRegex(ValueError, 'hermes_runtime_required'):
            self.start('moving')

    def test_payer_audience_binding_fails_closed(self):
        self.admin.execute("update atum_private.hermes_usage_keys set state=jsonb_set(state,'{audience_scope_id}',to_jsonb(gen_random_uuid()::text)) where key_hash=%s", (self.key,))
        with self.assertRaisesRegex(ValueError, 'binding mismatch'):
            self.start()

    def test_real_apple_clawback_debt_cannot_fund_a_refill(self):
        pack = 'refill_' + uuid.uuid4().hex
        product = 'com.atum.mobile.protons.' + pack
        transaction = str(uuid.uuid4().int % 10**18)
        self.admin.execute("insert into atum_private.apple_products(environment,product_id,pack_id,paid_micro_protons,bonus_micro_protons,enabled,catalog_version,enabled_from) values('sandbox',%s,%s,10000000000,0,true,1,'epoch')", (product, pack))
        value(self.admin, "select atum_private.operator_apple_sandbox_allowlist(%s,'test','G6 refill')", (self.owner,))
        self.admin.execute("insert into atum_private.apple_account_tokens(environment,owner,app_account_token) values('sandbox',%s,%s)", (self.owner,self.owner))
        facts = dict(transactionId=transaction, originalTransactionId=transaction, environment='Sandbox',
                     type='Consumable', quantity=1, appAccountToken=self.owner, productId=product,
                     purchaseDate=1800000000000, storefront='USA')
        value(self.c, "select atum.apple_record_transaction_v12('production','sandbox',%s,%s::jsonb)", (self.owner,json.dumps(facts)))
        h = self.start()
        value(self.c, "select ledger.charge(%s,16000000000,'usage_storage','spent',%s)", (self.owner,product))
        facts['revocationDate'] = 1800000100000
        value(self.c, "select atum.apple_record_transaction_v12('production','sandbox',null,%s::jsonb)", (json.dumps(facts),))
        self.assertEqual(self.finish(h), 'refused_insufficient')
        self.assertEqual((self.state().wallet,self.state().gateway), (0,0))
        self.assertIsNone(request_gateway_refill(self.c,self.key))


class PreRefillMigrationTests(RefillFixture):
    def setUp(self):
        super().setUp()
        self.assertIsNone(value(self.admin,"select to_regclass('atum_private.hermes_gateway_refills')"))

    def test_worker_before_0468_still_lowers_without_refill_hold(self):
        value(self.c,"select ledger.charge(%s,1000000000,'usage_storage','pre0468 lower',%s)",(self.owner,self.key))
        tick(self.c,self.key,self.provider,self.at+11)
        self.assertEqual(self.provider.limit,7000*MICRO//40500)
        self.assertIsNone(self.state().hold)
        self.assertEqual(self.state().gateway,200*MICRO)

    def test_worker_before_0468_keeps_legacy_debit_completion(self):
        h=start_debit(self.c,self.key,100*MICRO,'pre0468:'+self.key,self.at+1)
        drain(self.c,self.key,self.provider,self.at+11)
        self.assertEqual(complete_debit(self.c,self.key,h,'0',self.at+12),'charged')

    def test_worker_before_0468_keeps_model_priority_settlement(self):
        h=start_debit(self.c,self.key,6500*MICRO,'pre0468:'+self.key,self.at+1)
        audit=settlement(self.c,self.key,'0.1')
        self.assertEqual(audit['debit_micro_protons'],money(100000))
        self.assertEqual(complete_debit(self.c,self.key,h,'0.1'),'refused_usage_priority')

    def test_worker_before_0468_keeps_pending_hold_retirement(self):
        from atum_gateway.usage_billing import retire
        start_debit(self.c,self.key,100*MICRO,'pre0468:'+self.key,self.at+1)
        retire(self.c,self.key,self.provider,at=self.at+11)
        self.assertTrue(self.state().final)
        self.assertTrue(self.provider.disabled)


if __name__ == '__main__':
    if os.environ.get('G6_DISPOSABLE') != 'yes' or os.environ.get('PGHOST') != '127.0.0.1' or os.environ.get('PGPORT') in (None, '5432'):
        raise SystemExit('refusing outside disposable native harness')
    unittest.main(verbosity=2)
