"""0522 live balance and the 5% step, on a replayed native schema.

The unit suites prove the pure transitions and the pgTAP proves the projection.
This drives the real adapter (tick → provider read → settlement → wallet) against a
disposable PostgreSQL, so the observation cache and the debit stay one story.
"""
import json
import time
import uuid
from dataclasses import replace
from unittest import TestCase

import psycopg

from atum_gateway.settlement import MICRO, RATES, State, money
from atum_gateway.usage_billing import (BillingConfig, drain, enroll, replenish_step,
                                        replenishment_due, tick, value)

CONFIG = BillingConfig()
admin = psycopg.connect(autocommit=True)
c = psycopg.connect(autocommit=True)
c.execute('set role service_role')


class Provider:
    def __init__(self, key):
        self.key, self.limit, self.disabled, self.usage, self.writes = key, 0, False, '0', []

    def read(self, key):
        return dict(hash=key, limit=str(self.limit / MICRO), disabled=self.disabled,
                    usage=self.usage, limit_reset=None)

    def write(self, key, limit, disabled):
        self.limit, self.disabled = limit, disabled
        self.writes.append((limit, disabled))
        return self.read(key)


def fixture(label, micro_usd):
    owner = value(admin, "select atum.matrix_resolve_principal('https://live.invalid',%s)->>'principal'", (label,))
    agent = value(admin, "select atum.matrix_assign_agent(%s,'https://live.invalid',%s,%s)",
                  (owner, label + '-agent', '@' + label + ':live.invalid'))
    admin.execute("insert into atum_private.agent_runtime(agent,owner,runtime,computer) values(%s,%s,'hermes',gen_random_uuid())",
                  (agent, owner))
    value(c, "select ledger.topup(%s,%s,%s,%s)", (owner, money(micro_usd), label, label))
    key = uuid.uuid4().hex * 2
    enroll(c, key, owner, agent)
    return owner, key


def wallet(owner):
    return int(value(c, 'select atum_private.hermes_wallet_lock(%s)', (owner,)))


def projected(owner):
    row = admin.execute("""select (w->>'unbilled_micro_protons')::bigint,
        (w->>'spendable_micro_protons')::bigint, (w->'balances'->>'available')::bigint
        from atum.matrix_wallet(%s) w""", (owner,)).fetchone()
    return row


def observed(key):
    observed, settled = admin.execute(
        "select observed_micro_usd,(state->>'settled')::bigint from atum_private.hermes_usage_keys where key_hash=%s",
        (key,)).fetchone()
    return (None if observed is None else int(observed)), int(settled)


# Compare the actual worker Rates with the replayed SQL settings.
rates = admin.execute("""select usd_vnd_rate, ai_markup_bps
    from atum_private.proton_commercial_settings where singleton""").fetchone()
assert rates == (RATES.usd_vnd_rate, RATES.markup_bps), rates
print('G6_LIVE_RATE_PARITY_OK usd_vnd_rate=%s ai_markup_bps=%s' % rates)

t = int(time.time()) + 20000

# One step of the owner window is ten cents; the provider key leads it by the window.
assert replenish_step(2 * MICRO, CONFIG) == 100_000
assert money(100_000) == 4_050 * MICRO

owner, key = fixture('livelow', 5 * MICRO)
p = Provider(key)
drain(c, key, p, t)
assert p.limit == 2 * MICRO and len(p.writes) == 1
available = wallet(owner)

# Below one step: no settlement, no debit, and the balance already shows the burn.
p.usage = '0.05'
audit = tick(c, key, p, t + 15)
assert audit['event'] == 'poll', audit
assert wallet(owner) == available and len(p.writes) == 1
assert observed(key) == (50_000, 0), observed(key)
unbilled, spendable, ledger_available = projected(owner)
assert unbilled == money(50_000) == 2_025 * MICRO
assert (spendable, ledger_available) == (available - unbilled, available)
print('G6_LIVE_BELOW_STEP_OK unbilled_usd=0.05 debit_usd=0.00')

# A stale observation withholds both live fields. The next tick refreshes them.
admin.execute("update atum_private.hermes_usage_keys set observed_at=clock_timestamp()-interval '121 seconds' where key_hash=%s",
              (key,))
assert projected(owner) == (None, None, available)

# At one step it settles and debits exactly that step, not the whole window.
p.usage = '0.1'
audit = tick(c, key, p, t + 30)
assert audit['event'] == 'settlement', audit
assert audit['debit_micro_protons'] == money(100_000) == 4_050 * MICRO
assert available - wallet(owner) == money(100_000)
assert observed(key) == (100_000, 100_000), observed(key)
assert projected(owner)[0] == 0
assert p.limit == 100_000 + 2 * MICRO and len(p.writes) == 2
print('G6_LIVE_ONE_STEP_OK debit_usd=0.10 protons=4050 window_lead_usd=1.90')

# The next steps are the same size: twenty of them consume the window, not two.
spent = 1
for step in range(2, 21):
    p.usage = str(step / 10)
    audit = tick(c, key, p, t + 15 * (step + 1))
    assert audit['event'] == 'settlement', (step, audit)
    assert audit['debit_micro_protons'] == money(100_000), (step, audit)
    spent += 1
    assert available - wallet(owner) == spent * money(100_000), step
assert projected(owner)[0] == 0 and observed(key) == (2 * MICRO, 2 * MICRO), observed(key)
assert len(p.writes) == 21 and p.limit == 4 * MICRO, (len(p.writes), p.limit)
print('G6_LIVE_TWENTY_STEPS_OK debits=20 debit_usd=2.00 writes=21')

# A wallet thinned to cents settles its own window: the floor cannot stall it.
owner2, key2 = fixture('livethin', 200_000)
p2 = Provider(key2)
drain(c, key2, p2, t)
allowance = p2.limit
assert replenish_step(allowance, CONFIG) == 50_000, allowance
before = wallet(owner2)
p2.usage = '0.02'
tick(c, key2, p2, t + 15)
assert wallet(owner2) == before and projected(owner2)[0] == money(20_000)
p2.usage = '0.05'
tick(c, key2, p2, t + 30)
assert before - wallet(owner2) == money(50_000)
assert projected(owner2)[0] == 0 and observed(key2) == (50_000, 50_000)
print('G6_LIVE_THIN_WALLET_OK step_usd=0.05 allowance_usd=%s' % (allowance / MICRO))

# An explicit 50% config is still honoured: the owner decision moved the default.
state = replace(State('p', 'owner', 'p', 'a' * 64, money(24 * MICRO)), applied_limit=2 * MICRO)
assert replenishment_due(state, '0.1', CONFIG)
assert not replenishment_due(state, '0.5', BillingConfig(replenish_percent=50))
assert replenishment_due(state, '1', BillingConfig(replenish_percent=50))
print('G6_LIVE_DEFAULT_STEP_OK percent=5 floor_usd=0.05')

# Book real write attempts against a seeded shared budget; the hourly cap counts
# only the target key, so seed another key. Remove the seed before the r6 suite.
seeded_ids = []
try:
    for threshold, daily_count in ((50, 4500), (80, 7200)):
        _, threshold_key = fixture(f'write-budget-{threshold}', 5 * MICRO)
        missing = daily_count - 1 - value(admin, """select count(*) from atum_private.hermes_key_writes
            where created_at >= date_trunc('day', clock_timestamp() at time zone 'UTC') at time zone 'UTC'""")
        seeded_ids.extend(row[0] for row in admin.execute("""insert into atum_private.hermes_key_writes
            (key_hash, payer, audience_type, audience_scope_id, disabled)
            select k.key_hash, k.payer, k.audience_type, k.audience_scope_id, false
            from atum_private.hermes_usage_keys k cross join generate_series(1,%s)
            where k.key_hash=%s returning id""", (missing, key)))
        with TestCase().assertLogs('atum_gateway.usage_billing', level='WARNING') as events:
            drain(c, threshold_key, Provider(threshold_key), t)
        assert [json.loads(record.getMessage()) for record in events.records] == [
            dict(event='hermes_raise_budget', threshold_percent=threshold,
                 key_writes_today_utc=daily_count, shared_writes_today_utc=daily_count,
                 daily_raise_budget=9000)
        ], events.output
finally:
    admin.execute("delete from atum_private.hermes_key_writes where id=any(%s)", (seeded_ids,))
print('G6_LIVE_RAISE_BUDGET_LOG_OK thresholds=4500,7200')
