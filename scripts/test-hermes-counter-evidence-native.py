"""0632 counter evidence, through the real poll, on a replayed native schema.

The unit suites prove the predicate and the statements; pgTAP proves the trigger.
This drives tick → provider read → observation → verdict → settlement against a
disposable PostgreSQL and checks that the verdict always describes the reading it
sits next to, including when settlement fails after the observation commits, and
that 0632 rolls back and reapplies under a running worker with 0522 intact.
Synthetic provider only; no network, credential or real account.
"""
import os
import runpy
import time
import uuid
from pathlib import Path
from unittest.mock import patch

import psycopg

from atum_gateway import usage_billing as billing
from atum_gateway.settlement import MICRO, money
from atum_gateway.usage_billing import drain, enroll, retire, settlement, tick, value

ROOT = Path(__file__).resolve().parents[1]
UP = ROOT / 'supabase/migrations/0632_hermes_counter_evidence.sql'
DOWN = ROOT / 'supabase/rollbacks/0632_hermes_counter_evidence.down.sql'
LEGACY = """update atum_private.hermes_usage_keys
            set observed_micro_usd=%s, observed_at=clock_timestamp() where key_hash=%s"""
RUN = uuid.uuid4().hex[:8]

if os.environ.get('ATUM_CLOUD_TEST_ONLY') != '0632_hermes_counter_evidence' or os.environ.get('PGHOST') != '127.0.0.1':
    raise RuntimeError('Run only through the disposable 0632 native replay')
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


def fixture(label, micro_usd=5 * MICRO, *, config=billing.BillingConfig()):
    label = f'{label}-{RUN}'
    owner = value(admin, "select atum.matrix_resolve_principal('https://evidence.invalid',%s)->>'principal'", (label,))
    agent = value(admin, "select atum.matrix_assign_agent(%s,'https://evidence.invalid',%s,%s)",
                  (owner, label + '-agent', '@' + label + ':evidence.invalid'))
    admin.execute("insert into atum_private.agent_runtime(agent,owner,runtime,computer) values(%s,%s,'hermes',gen_random_uuid())",
                  (agent, owner))
    value(c, "select ledger.topup(%s,%s,%s,%s)", (owner, money(micro_usd), label, label))
    key = uuid.uuid4().hex * 2
    enroll(c, key, owner, agent)
    provider = Provider(key)
    drain(c, key, provider, t, config=config)
    return owner, key, provider


def row(key):
    """(observed micro-USD, counter verdict, settled, stop reason, final) as stored."""
    observed, verdict, settled, reason, final = admin.execute(
        """select observed_micro_usd, counter_state, (state->>'settled')::bigint,
                  state->>'disable_reason', coalesce((state->>'final')::boolean, false)
           from atum_private.hermes_usage_keys where key_hash=%s""", (key,)).fetchone()
    return observed, verdict, settled, reason, final


def wallet(owner):
    return int(value(c, 'select atum_private.hermes_wallet_lock(%s)', (owner,)))


def hashes():
    return admin.execute("""select md5(prosrc) from pg_proc where oid in
        ('atum_private.hermes_unbilled_micro_protons(uuid)'::regprocedure, 'atum.matrix_wallet(uuid)'::regprocedure)
        order by oid""").fetchall()


def evidence_installed():
    return admin.execute("""select
        exists(select 1 from pg_attribute where attrelid='atum_private.hermes_usage_keys'::regclass
               and attname='counter_state' and not attisdropped),
        exists(select 1 from pg_trigger where tgrelid='atum_private.hermes_usage_keys'::regclass
               and tgname='hermes_counter_evidence_clear'),
        to_regprocedure('atum_private.hermes_counter_evidence_clear()') is not null,
        (select count(*) from pg_attribute where attrelid='atum_private.hermes_usage_keys'::regclass
         and attname in ('observed_micro_usd','observed_at') and not attisdropped)""").fetchone()


t = int(time.time()) + 40000
assert evidence_installed() == (True, True, True, 2), evidence_installed()
before_hashes = hashes()

# A poll binds a verified verdict to the reading it wrote; an equal re-read rebinds.
owner, key, p = fixture('verified')
p.usage = '0.05'
assert tick(c, key, p, t + 15)['event'] == 'poll'
assert row(key) == (50_000, 'verified', 0, None, False), row(key)
tick(c, key, p, t + 30)
assert row(key)[:2] == (50_000, 'verified'), row(key)
print('G6_EVIDENCE_BOUND_OK observed_usd=0.05 verdict=verified')

# A legacy writer rewriting identical values leaves no verdict; the next poll heals it.
admin.execute(LEGACY, (50_000, key))
assert row(key)[:2] == (50_000, None), row(key)
tick(c, key, p, t + 45)
assert row(key)[:2] == (50_000, 'verified'), row(key)
print('G6_EVIDENCE_LEGACY_WRITER_UNKNOWN_OK')

# Between settlements a lower reading is consistent with settlement history.
p.usage = '0.04'
tick(c, key, p, t + 60)
assert row(key) == (40_000, 'verified', 0, None, False), row(key)
print('G6_EVIDENCE_BETWEEN_SETTLEMENTS_OK 0.05->0.04 verified settled=0')

# Overshoot: settlement on a newer read than the cached one keeps the bound verdict.
p.usage = '0.1'
assert tick(c, key, p, t + 75)['event'] == 'settlement'
p.usage = '0.12'
assert tick(c, key, p, t + 90)['event'] == 'poll'
settlement(c, key, '0.25', t + 91)
assert row(key) == (120_000, 'verified', 250_000, None, False), row(key)
print('G6_EVIDENCE_OVERSHOOT_OK observed=120000 settled=250000 verified')

# A same-rounded raw decrease is decreased from its own commit, then stops as today.
owner2, key2, p2 = fixture('rounded')
p2.usage = '0.1000009'
assert tick(c, key2, p2, t + 15)['event'] == 'settlement'
assert row(key2) == (100_000, 'verified', 100_000, None, False), row(key2)
p2.usage = '0.1000001'
audit = tick(c, key2, p2, t + 30)
assert audit['event'] == 'counter_decreased', audit
assert row(key2) == (100_000, 'decreased', 100_000, 'counter_decreased', False), row(key2)
print('G6_EVIDENCE_ROUNDED_DECREASE_OK raw=0.1000009->0.1000001 verdict=decreased')

# Another payer's key is untouched by all of the above, and by a legacy write here.
admin.execute(LEGACY, (100_000, key2))
assert row(key2)[1] is None and row(key)[1] == 'verified', (row(key), row(key2))
print('G6_EVIDENCE_CROSS_KEY_OK')

# Settlement fails after the observation commits: the decrease is already evident.
owner3, key3, p3 = fixture('failed')
p3.usage = '0.1000009'
tick(c, key3, p3, t + 15)
p3.usage = '0.1000001'
real_settlement = billing.settlement


def failing(*args, **kwargs):
    raise RuntimeError('injected settlement failure')


with patch.object(billing, 'settlement', failing):
    try:
        tick(c, key3, p3, t + 30)
        raise AssertionError('settlement failure was not raised')
    except RuntimeError as exc:
        assert str(exc) == 'injected settlement failure', exc
assert row(key3) == (100_000, 'decreased', 100_000, None, False), row(key3)
tick(c, key3, p3, t + 45)
assert row(key3) == (100_000, 'decreased', 100_000, 'counter_decreased', False), row(key3)
print('G6_EVIDENCE_FAILED_SETTLEMENT_OK decreased_before_stop=1')

# A charge that fails after debit rolls back money; the committed verified reading stays.
owner4, key4, p4 = fixture('charge')
available = wallet(owner4)
p4.usage = '0.1'


def boom():
    raise RuntimeError('injected post-charge failure')


with patch.object(billing, 'settlement', lambda *a, **k: real_settlement(*a, fault=boom, **k)):
    try:
        tick(c, key4, p4, t + 15)
        raise AssertionError('post-charge failure was not raised')
    except RuntimeError as exc:
        assert str(exc) == 'injected post-charge failure', exc
assert wallet(owner4) == available and row(key4) == (100_000, 'verified', 0, None, False), row(key4)
assert tick(c, key4, p4, t + 30)['event'] == 'settlement'
assert available - wallet(owner4) == money(100_000) and row(key4) == (100_000, 'verified', 100_000, None, False)
print('G6_EVIDENCE_FAILED_CHARGE_OK debit_rolled_back=1 verdict_kept=verified')

# Retired keys: only the raw arm applies, and a final key stays out of the 1.4 burn.
owner5, key5, p5 = fixture('retired')
p5.usage = '0.1'
tick(c, key5, p5, t + 15)
retire(c, key5, p5, at=t + 20)
assert row(key5)[4] is True, row(key5)
p5.usage = '0.2'
tick(c, key5, p5, t + 3700)
assert row(key5)[:2] == (200_000, 'verified') and row(key5)[4], row(key5)
p5.usage = '0.15'
tick(c, key5, p5, t + 7300)
assert row(key5)[:2] == (150_000, 'decreased') and row(key5)[4], row(key5)
print('G6_EVIDENCE_RETIRED_OK raw_arm_only=1')

# Use the actual billing ACLs. service_role cannot read stranger-pool months.
verifier = runpy.run_path(str(ROOT / 'deploy/activation/bridge-password.py'))['verifier']
template = (ROOT / 'deploy/gateway/billing-login.sql').read_text()
admin.execute(template.replace('__BILLING_VERIFIER__', verifier(os.urandom(32).hex())))
worker = psycopg.connect(autocommit=True)
worker.execute('set role atum_gateway_billing')
# Allocate part of the shared window at enrollment so each meter has headroom.
small = billing.BillingConfig(allowance_micro_usd=500_000)
shared, own_key, own_provider = fixture('shared', 20 * MICRO, config=small)
agent = value(admin, 'select agent from atum_private.hermes_usage_keys where key_hash=%s', (own_key,))
guest = value(admin, """select atum.guest_contact_set(%s,%s,'@guest:evidence.invalid',
              '!guest:evidence.invalid',true,500000)->>'id'""", (shared, agent))
admin.execute("""insert into atum_private.agent_public_access
    (agent,owner,audience_mode,stranger_monthly_micro_usd) values(%s,%s,'anyone_requests',500000)""",
    (agent, shared))
now = int(time.time())
tick(worker, own_key, own_provider, now, config=small)
other_before = row(key), wallet(owner)
scoped = []
for audience, scope, amount, months in (
        ('guest', guest, 11000, 'guest_key_months'),
        ('stranger_pool', agent, 22000, 'stranger_key_months')):
    k = uuid.uuid4().hex * 2
    enroll(worker, k, shared, agent, audience_type=audience, audience_scope_id=scope)
    provider = Provider(k)
    # Seed the previous month's last cached reading. The first tick must use
    # it as baseline before publishing the new amount. SQL uses the UTC month.
    admin.execute("""update atum_private.hermes_usage_keys set observed_micro_usd=%s,
        observed_at=clock_timestamp()-interval '1 month' where key_hash=%s""", (amount, k))
    provider.usage = str(amount / MICRO)
    tick(worker, k, provider, now)
    assert provider.limit > 0 and not provider.disabled, (audience, row(k), provider.limit, own_provider.limit)
    provider.usage = str((amount + 1000) / MICRO)
    tick(worker, k, provider, now + 15)
    assert row(k)[:2] == (amount + 1000, 'verified'), row(k)
    baseline = f"select baseline from atum_private.{months} where key_hash=%s and month=date_trunc('month',clock_timestamp() at time zone 'UTC')::date"
    assert value(worker, baseline, (k,)) == amount
    scoped.append((k, provider, amount, baseline))
assert row(own_key)[:2] == (0, 'verified')
assert (row(key), wallet(owner)) == other_before
# The shared payer's 1.4 projection must include each outstanding amount once.
pending = sum(max(0, row(k)[0] - row(k)[2]) for k, *_ in scoped)
assert pending > 0
assert value(admin, 'select atum_private.hermes_unbilled_micro_protons(%s)', (shared,)) == money(pending)
print('G6_EVIDENCE_SCOPED_OK billing_role=1 owner_guest_stranger=1 rollover=1')

# Rollback refuses while any reader still names the column.
admin.execute("""create function public.g6_counter_reader() returns text language sql
    as 'select counter_state from atum_private.hermes_usage_keys limit 1'""")
try:
    admin.execute(DOWN.read_text())
    raise AssertionError('0632 rollback ignored a remaining reader')
except psycopg.errors.RaiseException as exc:
    assert '0632 rollback refused: counter evidence readers remain (g6_counter_reader())' in str(exc), exc
admin.execute('rollback')  # the file's own begin left the session in an aborted transaction
admin.execute('drop function public.g6_counter_reader()')
assert evidence_installed() == (True, True, True, 2)
print('G6_EVIDENCE_ROLLBACK_READER_REFUSED_OK')

# Order: 0522 cannot roll back underneath 0632; its whole transaction aborts intact.
DOWN_0522 = ROOT / 'supabase/rollbacks/0522_hermes_live_balance.down.sql'
try:
    admin.execute(DOWN_0522.read_text())
    raise AssertionError('0522 rollback ran underneath 0632')
except psycopg.errors.DependentObjectsStillExist as exc:
    assert 'hermes_counter_evidence_clear' in str(exc), exc
admin.execute('rollback')
assert evidence_installed() == (True, True, True, 2) and hashes() == before_hashes
print('G6_EVIDENCE_0522_ROLLBACK_ORDER_OK refused_while_0632_installed=1')

# Down: 0632 is gone, 0522 and both 1.4 bodies are intact, and the running worker
# still polls (owner tick also runs the guest month reconciliation over 0522 columns).
admin.execute(DOWN.read_text())
assert evidence_installed() == (False, False, False, 2), evidence_installed()
assert hashes() == before_hashes
p.usage = '0.26'  # above the 0.25 overshoot settlement
tick(c, key, p, t + 120)
observed = admin.execute('select observed_micro_usd from atum_private.hermes_usage_keys where key_hash=%s', (key,)).fetchone()
assert observed == (260_000,), observed
print('G6_EVIDENCE_ROLLBACK_TICK_OK 0522_intact=1')
for k, provider, amount, baseline in scoped:
    provider.usage = str((amount + 2000) / MICRO)
    tick(worker, k, provider, now + 30)
    assert value(worker, 'select observed_micro_usd from atum_private.hermes_usage_keys where key_hash=%s', (k,)) == amount + 2000
    assert value(worker, baseline, (k,)) == amount

# Up again: no backfill, then the next poll binds evidence.
admin.execute(UP.read_text())
assert evidence_installed() == (True, True, True, 2)
assert value(admin, 'select count(*) from atum_private.hermes_usage_keys where counter_state is not null') == 0
assert hashes() == before_hashes
p.usage = '0.27'
tick(c, key, p, t + 135)
assert row(key)[:2] == (270_000, 'verified') and row(key)[3] is None, row(key)
print('G6_EVIDENCE_REAPPLY_OK backfill=0 next_poll=verified')
for k, provider, amount, baseline in scoped:
    tick(worker, k, provider, now + 45)
    assert row(k)[:2] == (amount + 2000, 'verified'), row(k)
    assert value(worker, baseline, (k,)) == amount
assert row(own_key)[1] is None and row(key)[1] == 'verified'
print('G6_EVIDENCE_SCOPED_REAPPLY_OK guest_and_stranger=1 baseline_unchanged=1')
print('G6_EVIDENCE_HASHES ' + ' '.join(h for (h,) in before_hashes))
