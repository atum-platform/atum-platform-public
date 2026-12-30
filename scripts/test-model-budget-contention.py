"""Real-session reservation races, only in the native harness's disposable clone."""
import concurrent.futures
import json
import os
import subprocess
from pathlib import Path

psql = [os.environ.get('PG_BIN', '/opt/homebrew/opt/postgresql@17/bin')+'/psql',
        '-XqAt', '-h', '127.0.0.1', '-p', os.environ.get('ATUM_CLOUD_TEST_PORT', '55438'),
        '-d', 'model_budget_0447', '-v', 'ON_ERROR_STOP=1']

def sql(body):
    rows = subprocess.check_output(psql, input=body, text=True, stderr=subprocess.PIPE).strip().splitlines()
    return rows[-1] if rows else ''

# Mint a successor through the real dispatch fixture with sufficient funding.
fixture = (Path(__file__).parent/'cloud-file-test-fixture.sql').read_text().replace('values(600,60,', 'values(239329728000,60,')
check = sql("begin; delete from atum_private.cloud_dispatch_policy;\n"+fixture+"""
select bool_and(model_policy_digest=(select policy_digest from atum_private.matrix_model_policy where singleton)
 and model_max_turn_micro_protons=3749611500 and ceiling_micro_protons>=model_max_turn_micro_protons)
from atum_private.cloud_model_grants where model_source='atum';
rollback;
""")
assert check == 't', 'successor dispatch must carry funded policy bounds'

f = json.loads(sql("""
select set_config('c.owner',atum.matrix_resolve_principal('https://budget-race.test/','owner')->>'principal',false);
select set_config('c.agent',atum.matrix_assign_agent(current_setting('c.owner')::uuid,'https://budget-race.test/','agent','@agent:budget-race.test')::text,false);
select ledger.grant_promo(current_setting('c.owner')::uuid,1000000000000,'budget-race','0447-race-fund');
insert into atum.cloud_wallet_funding(owner,wallet_for_cloud) values(current_setting('c.owner')::uuid,true) on conflict(owner) do update set wallet_for_cloud=true;
insert into atum_private.matrix_model_destination_state(owner,agent,revision,daily_protons)
 values(current_setting('c.owner')::uuid,current_setting('c.agent')::uuid,1,0)
 on conflict(owner,agent) do update set daily_protons=0;
with h as (select (ledger.hold(current_setting('c.owner')::uuid,21757248000,'usage','0447-race-hold')->>'hold')::uuid id),
 r as (insert into atum.cloud_admission_reservations(owner,agent,subject,idempotency_key,fingerprint,funding,wallet_hold,ceiling_micro_protons,compute_seconds,expires_at,compute_funding)
 select current_setting('c.owner')::uuid,current_setting('c.agent')::uuid,'{"kind":"turn"}', '0447-race',md5('0447-race'),'wallet',h.id,21757248000,60,clock_timestamp()+interval '1 hour','wallet' from h returning id)
select jsonb_build_object('res',r.id,'agent',current_setting('c.agent')) from r;
"""))
r, agent = f['res'], f['agent']

def reserve(i):
    return json.loads(sql(f"select atum.cloud_admission_model_reserve('{r}','race-{i}','nhat-thuc',21757248000)"))

# Distinct connections compete for the native daily/row locks, not a mocked mutex.
with concurrent.futures.ThreadPoolExecutor(max_workers=12) as pool:
    results = list(pool.map(reserve, range(12)))
assert sum(x['state']=='reserved' for x in results)==12
with concurrent.futures.ThreadPoolExecutor(max_workers=12) as pool:
    replay = list(pool.map(reserve, range(12)))
assert all(x['state']=='reserved' for x in replay)
assert sql(f"select count(*)=12 and sum(ceiling_micro_protons)=261086976000 from atum.cloud_admission_model_calls where reservation='{r}'")=='t'
assert sql(f"select count(*)=1 and sum(amount)=239329728000 from atum_private.model_budget_growth_0447 where reservation='{r}'")=='t'
# Full-power new keys keep growing after a nonzero settlement, with exact replay.
sql(f"select atum.cloud_admission_charge('{r}','race-0',100000000)")
with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
    retry=list(pool.map(reserve,[12,12]))
assert all(x['state']=='reserved' for x in retry)
assert sql(f"select count(*)=13 from atum.cloud_admission_model_calls where reservation='{r}'")=='t'
# Daily lock permits one crossing call, across different request keys.
sql(f"delete from atum.cloud_admission_model_calls where reservation='{r}'; update atum_private.matrix_model_destination_state set daily_protons=1 where agent='{agent}'")
with concurrent.futures.ThreadPoolExecutor(max_workers=12) as pool:
    capped = list(pool.map(reserve,range(20,32)))
assert sum(x['state']=='reserved' for x in capped)==1
assert sum(x['admission']['classification']=='daily_cap_exhausted' for x in capped)==11
assert all(not x['admission']['retryable'] for x in capped)
try:
    sql((Path(__file__).parent.parent/'supabase/rollbacks/0447_model_budget_concurrency.down.sql').read_text())
    raise AssertionError('rollback accepted committed growth evidence')
except subprocess.CalledProcessError as error:
    assert 'growth evidence exists' in error.stderr
print('MODEL_BUDGET_CONTENTION_OK assertions=11 sessions=12 cap_crossing=1 replay_unique=true')
