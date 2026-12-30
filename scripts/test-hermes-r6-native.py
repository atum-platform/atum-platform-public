"""R6 native ledger and fake-provider integration, disposable PG only."""
from dataclasses import replace
import json
from decimal import Decimal
import time
import uuid
import psycopg
from atum_gateway.usage_billing import enroll, load, value, drain, settlement, tick
from atum_gateway.settlement import MICRO, money

admin=psycopg.connect(autocommit=True)
c=psycopg.connect(autocommit=True)
c.execute('set role service_role')

def fixture(label, dollars):
    owner=value(admin,"select atum.matrix_resolve_principal('https://r6.invalid',%s)->>'principal'",(label,))
    agent=value(admin,"select atum.matrix_assign_agent(%s,'https://r6.invalid',%s,%s)",(owner,label+'-agent','@'+label+':r6.invalid'))
    admin.execute("insert into atum_private.agent_runtime(agent,owner,runtime,computer) values(%s,%s,'hermes',gen_random_uuid())",(agent,owner))
    value(c,"select ledger.topup(%s,%s,%s,%s)",(owner,money(dollars*MICRO),label,label))
    key=uuid.uuid4().hex*2
    enroll(c,key,owner,agent)
    return owner,key

class Provider:
    def __init__(self,key): self.key,self.limit,self.disabled,self.usage,self.writes=key,0,False,'0',[]
    def read(self,key): return dict(hash=key,limit=str(self.limit/MICRO),disabled=self.disabled,usage=self.usage,limit_reset=None)
    def write(self,key,limit,disabled):
        self.limit,self.disabled=limit,disabled
        self.writes.append((limit,disabled))
        return self.read(key)

t=int(time.time())+10000
owner,key=fixture('r6loss',24)
p=Provider(key)
drain(c,key,p,t)
assert p.limit==2*MICRO
p.usage='2'
company=value(c,"select atum.company_workspace_command_v11(%s,'create',null,jsonb_build_object('requestId',gen_random_uuid(),'displayName','R6 Loss'))#>>'{company,id}'",(owner,))
rev=value(admin,"select (state->>'desired_rev')::bigint from atum_private.hermes_usage_keys where key_hash=%s",(key,))
value(c,'select atum.company_wallet_fund_from_member(%s,%s,%s::jsonb)',(owner,company,json.dumps(dict(schemaVersion=2,requestId=str(uuid.uuid4()),protons=972000))))
assert value(admin,"select (state->>'desired_rev')::bigint from atum_private.hermes_usage_keys where key_hash=%s",(key,))>rev
audit=settlement(c,key,'2',t+15)
assert audit['absorbed_micro_protons']==money(2*MICRO)
drain(c,key,p,t+15)
assert p.disabled
print('G6_R6_24_USD_OK absorbed_usd=2')

owner,key=fixture('r6burst',100)
p=Provider(key)
drain(c,key,p,t)
for i in range(1,11):
    p.usage=str(i)
    tick(c,key,p,t+i*15)
    assert p.limit==(i+2)*MICRO
    assert not p.disabled
assert len(p.writes)==11
print('G6_R6_BURST_OK polls=10 writes=11 poll_seconds=15 regular_writes_per_hour=240')

owner,key=fixture('r6empty',1)
p=Provider(key)
drain(c,key,p,t)
# Spend only the model allocation; transfer the small G remainder as native money.
p.usage=str(p.limit/MICRO)
tick(c,key,p,t+15)
wallet=value(c,'select atum_private.hermes_wallet_lock(%s)',(owner,))
value(c,"select ledger.charge(%s,%s,'usage_storage','r6-empty','r6-empty')",(owner,wallet))
audit=tick(c,key,p,t+30)
assert not p.disabled and audit['wallet_notice']=='add_protons'
value(c,"select ledger.topup(%s,%s,'r6-empty-refill','r6-empty-refill')",(owner,money(MICRO)))
audit=tick(c,key,p,t+45)
assert not p.disabled and audit['wallet_notice'] is None
print('G6_R6_EMPTY_OK limit_only add_protons topup_resume')

owner,key=fixture('r6embedding',10)
value(admin,"select atum_private.brain_memory_control(%s,'create')",(owner,))
cap,payload,item='1'*64,'2'*64,'3'*64
value(admin,"select atum_private.brain_embedding_capability_bind(%s,%s,'r6-query',1,'query','r6-source','1',%s,'account',1000000,clock_timestamp()+interval '4 minutes')",(owner,cap,payload))
def revision():
    return value(admin,"select (state->>'desired_rev')::bigint from atum_private.hermes_usage_keys where key_hash=%s",(key,))
rev=revision()
args=(cap,payload,[item],1,100,1000000,'r6-space','r6-model','openrouter',3,'r6-input',1,'r6-rate',27000,15000)
admit=lambda:value(admin,'select atum_private.brain_embedding_admit(%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s)',args)
operation=admit()
assert operation['state']=='reserved' and revision()>rev
assert admit()['hold']==operation['hold']
value(admin,'select atum_private.brain_embedding_mark_dispatched(%s,%s)',(operation['operation'],payload))
rev=revision()
released=value(admin,"select atum_private.brain_embedding_clean_rejection(%s,%s,429,'r6-fixture')",(operation['operation'],payload))
assert released['state']=='released' and revision()>rev
print('G6_R6_EMBEDDING_OK native_admit replay clean_rejection revision')

# Actual concurrent native funding locks serialize wallet transfers, not model use.
from concurrent.futures import ThreadPoolExecutor
owner,key=fixture('r6concurrent',24)
p=Provider(key)
drain(c,key,p,t)
company=value(c,"select atum.company_workspace_command_v11(%s,'create',null,jsonb_build_object('requestId',gen_random_uuid(),'displayName','R6 Concurrent'))#>>'{company,id}'",(owner,))
def fund(_):
    with psycopg.connect(autocommit=True) as conn:
        conn.execute('set role service_role')
        return value(conn,'select atum.company_wallet_fund_from_member(%s,%s,%s::jsonb)',(owner,company,json.dumps(dict(schemaVersion=2,requestId=str(uuid.uuid4()),protons=486000))))
with ThreadPoolExecutor(2) as pool:
    list(pool.map(fund,range(2)))
assert value(c,'select atum_private.hermes_wallet_lock(%s)',(owner,))==0
assert settlement(c,key,'2',t+15)['absorbed_micro_protons']==money(2*MICRO)
print('G6_R6_CONCURRENT_OK two_native_transfers absorbed_usd=2')

owner,key=fixture('r6writebound',24)
p=Provider(key)
drain(c,key,p,t)
admin.execute("insert into atum_private.hermes_key_writes(key_hash,payer,audience_type,audience_scope_id,disabled) select %s,%s,'owner',%s,false from generate_series(1,359)",(key,owner,owner))
admin.execute("update atum_private.hermes_usage_keys set state=jsonb_set(state,'{applied_limit}','0') where key_hash=%s",(key,))
before=len(p.writes)
assert drain(c,key,p,t+15) is None and len(p.writes)==before
assert value(c,"select count(*) from atum_private.hermes_key_writes where key_hash=%s and created_at>clock_timestamp()-interval '1 hour'",(key,))==360
print('G6_R6_WRITE_BOUND_OK raise_attempts_per_hour=360')

# Losses arriving on a retired key must stop the active key even below refill.
from dataclasses import asdict
with c.transaction(): state=load(c,key)
old=replace(state,key_hash=uuid.uuid4().hex*2,final=True,provider_disabled=True,settled=10*MICRO)
admin.execute('insert into atum_private.hermes_usage_keys(key_hash,payer,agent,audience_type,audience_scope_id,state) values(%s,%s,%s,\'owner\',%s,%s::jsonb)',(old.key_hash,owner,owner,owner,json.dumps(asdict(old))))
admin.execute("insert into atum_private.hermes_usage_receipts values(%s,%s,%s,'owner',%s,'{}',null,clock_timestamp())",(old.key_hash,10*MICRO,owner,owner))
admin.execute("insert into atum_private.usage_overruns(key_hash,usage_micro_usd,payer,audience_type,audience_scope_id,micro_protons) values(%s,%s,%s,'owner',%s,%s)",(old.key_hash,10*MICRO,owner,owner,money(10*MICRO)))
tick(c,key,p,t+30)
assert p.disabled
assert value(admin,"select state->>'disable_reason' from atum_private.hermes_usage_keys where key_hash=%s",(key,))=='owner_loss_over_10_usd_30d'
print('G6_R6_IDLE_LOSS_OK owner_loss_checked_below_replenishment_threshold')

owner,key=fixture('r6counter',24)
p=Provider(key)
drain(c,key,p,t)
settlement(c,key,'0.0000009',t+1)
p.usage='0.0000008'
tick(c,key,p,t+15)
assert p.disabled
assert value(admin,"select state->>'disable_reason' from atum_private.hermes_usage_keys where key_hash=%s",(key,))=='counter_decreased'
print('G6_R6_COUNTER_OK fractional_decrease_checked_below_replenishment_threshold')

owner,key=fixture('r6creditrace',24)
p=Provider(key)
drain(c,key,p,t)
def credit_or_settle(which):
    with psycopg.connect(autocommit=True) as conn:
        conn.execute('set role service_role')
        if which:
            return value(conn,"select ledger.topup(%s,%s,'r6-credit-race','r6-credit-race')",(owner,money(2*MICRO)))
        return settlement(conn,key,'1',t+15)
with ThreadPoolExecutor(2) as pool:
    list(pool.map(credit_or_settle,(False,True)))
assert value(c,'select atum_private.hermes_wallet_lock(%s)',(owner,))==money(25*MICRO)
drain(c,key,p,t+30)
assert p.limit==3*MICRO
print('G6_R6_CREDIT_RACE_OK wallet_usd=25 outstanding_allowance_usd=2')

owner,key=fixture('r1emptyburst',1)
p=Provider(key);drain(c,key,p,t)
p.usage=str(p.limit/MICRO);tick(c,key,p,t+15)
# Native wallet spends down through G, then a late in-flight $24 burst arrives.
wallet=value(c,'select atum_private.hermes_wallet_lock(%s)',(owner,))
value(c,"select ledger.charge(%s,%s,'usage_storage','r1-empty','r1-empty')",(owner,wallet))
assert tick(c,key,p,t+30)['wallet_notice']=='add_protons' and not p.disabled
p.usage=str(Decimal(p.usage)+24)
audit=tick(c,key,p,t+45)
assert p.disabled and audit['page_required']
from atum_gateway.usage_billing import page_once
assert page_once(c,'routine_empty_notice',key)
assert page_once(c,'hermes_money_page_required',key)
value(c,"select ledger.topup(%s,%s,'r1-topup','r1-topup')",(owner,money(24*MICRO)))
tick(c,key,p,t+60)
assert p.disabled
try:
    enroll(c,uuid.uuid4().hex*2,owner,value(admin,'select agent from atum_private.hermes_usage_keys where key_hash=%s',(key,)))
    raise AssertionError('rotation cleared payer stop')
except ValueError as exc: assert str(exc)=='owner_loss_review_required'
print('G6_R1_EMPTY_BURST_TOPUP_OK burst_usd=24 payer_stop page_not_suppressed rotation_refused')

owner,key=fixture('r1clockjump',1)
p=Provider(key);drain(c,key,p,t)
value(c,"select ledger.charge(%s,%s,'usage_storage','r1-clock','r1-clock')",(owner,value(c,'select atum_private.hermes_wallet_lock(%s)',(owner,))))
for i in range(1,7):
    admin.execute("update atum_private.hermes_usage_keys set state=jsonb_set(jsonb_set(state,'{clock}',to_jsonb((extract(epoch from clock_timestamp())+40*86400)::bigint)),'{applied_limit}','999999999') where key_hash=%s",(key,))
    audit=settlement(c,key,str(i*Decimal('1.99')),int(time.time())+40*86400)
assert value(admin,"select reason from atum_private.hermes_payer_stops where payer=%s",(owner,))=='owner_loss_over_10_usd_30d'
assert abs(value(admin,"select (state->>'clock')::bigint-extract(epoch from clock_timestamp())::bigint from atum_private.hermes_usage_keys where key_hash=%s",(key,)))<5
print('G6_R1_CLOCK_JUMP_OK process_plus_40_days_ignored six_sub_2_losses_latched')

owner,key=fixture('r1drift',24)
p=Provider(key);p.limit=None
original=p.read
p.read=lambda k:dict(hash=k,limit=None,limit_reset='daily',disabled=p.disabled,usage='0') if p.limit is None else original(k)
tick(c,key,p,t+15)
assert p.disabled and p.limit is not None and p.limit<=2*MICRO
assert not value(c,'select exists(select 1 from atum_private.hermes_payer_stops where payer=%s)',(owner,))
tick(c,key,p,t+30)
assert not p.disabled
assert load(c,key).disable_reason is None
# A management timeout cannot persist any stop; next successful read recovers.
p.read=lambda k: (_ for _ in ()).throw(TimeoutError('synthetic'))
try:
    tick(c,key,p,t+45)
    raise AssertionError('read failure swallowed')
except TimeoutError: pass
assert not value(c,'select exists(select 1 from atum_private.hermes_payer_stops where payer=%s)',(owner,))
p.read=original
tick(c,key,p,t+60)
assert not p.disabled
print('G6_F5_GLITCH_RECOVERY_OK null_reset_bounded_disabled read_timeout_no_latch automatic_reenable confirmed_loss_still_latched')
from atum_gateway.usage_billing import due_keys
admin.execute("update atum_private.hermes_cap_outbox set delivered=revision where key_hash=%s",(key,))
admin.execute("update atum_private.hermes_usage_keys set last_usage_at=clock_timestamp()-interval '1 day', last_polled_at=clock_timestamp() where key_hash=%s",(key,))
assert (key,) not in due_keys(c)
admin.execute("update atum_private.hermes_usage_keys set last_polled_at=clock_timestamp()-interval '16 seconds' where key_hash=%s",(key,))
assert (key,) in due_keys(c)
# The key was idle for a day, then spends past its $2 allowance.
p.usage='2.01'
tick(c,key,p,t+75)
assert p.limit==4_010_000 and not p.disabled
assert load(c,key).wallet>0
print('G6_F3_IDLE_BURST_OK idle_days=1 burst_usd=2.01 poll_seconds=15 replenished_within_one_interval')
admin.execute("update atum_private.hermes_usage_keys set retired_at=clock_timestamp()-interval '31 days' where key_hash=%s",(key,))
assert (key,) not in due_keys(c)
print('G6_R1_POLL_LIFECYCLE_OK live_idle_fast retired_finite')
