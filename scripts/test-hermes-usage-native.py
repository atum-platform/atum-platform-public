"""Seeded native money contracts, dedicated throwaway PostgreSQL only."""
import concurrent.futures
import os
import time
import psycopg
from atum_gateway.usage_billing import enroll, settlement, drain, value, start_debit, complete_debit, gateway_use, gateway_complete


def connect():
    c = psycopg.connect(autocommit=True)
    c.execute('set role service_role')
    return c


# Historical full-wallet fixtures isolate the inherited settlement/hold contracts.
# R6 default-cap/native-consumer contracts run separately in test-hermes-r6-native.py.
_native_enroll = enroll
def enroll(conn, key, payer, agent):
    _native_enroll(conn, key, payer, agent)
    conn.execute("update atum_private.hermes_usage_keys set state=jsonb_set(state,'{allowance_micro_usd}','1000000000') where key_hash=%s",(key,))


admin = psycopg.connect(autocommit=True)
owner = value(admin, "select atum.matrix_resolve_principal('https://g6.invalid','G6OWNER')->>'principal'")
agent = value(admin, "select atum.matrix_assign_agent(%s,'https://g6.invalid','g6-agent','@g6:g6.invalid')", (owner,))
key = 'a'*64
c = connect()
try:
    enroll(c,key,owner,agent)
    raise AssertionError('controller accepted')
except ValueError as e:
    assert str(e)=='hermes_runtime_required'
assert value(admin,'select count(*) from atum_private.hermes_usage_keys')==0
admin.execute("insert into atum_private.agent_runtime(agent,owner,runtime,computer) values(%s,%s,'hermes',gen_random_uuid())",(agent,owner))
value(c,"select ledger.grant_promo(%s,405000000000,'fixture','g6-fund')",(owner,))
enroll(c,key,owner,agent)

class Provider:
    def __init__(self):
        self.limit = 0
        self.disabled = False
        self.writes = []
        self.lose = False
        self.reads = 0
    def data(self):
        return dict(hash=key,limit=str(self.limit/1000000),disabled=self.disabled,limit_reset=None,usage='0')
    def read(self,k):
        self.reads += 1
        return self.data()
    def write(self,k,limit,disabled):
        self.limit,self.disabled=limit,disabled
        self.writes.append((limit,disabled))
        if self.lose:
            self.lose=False
            raise TimeoutError('lost response')
        return self.data()
p = Provider()
t = int(time.time())
drain(c,key,p,t)
initial=p.limit
assert initial == (405000000000-2000000000)//40500
# Unknown PATCH must read back before any subsequent PATCH.
admin.execute("update atum_private.hermes_usage_keys set state=jsonb_set(state,'{applied_limit}','0')")
p.lose=True
try:
    drain(c,key,p,t+11)
except TimeoutError: pass
assert value(admin,"select state->>'write_state' from atum_private.hermes_usage_keys")== 'unknown'
reads=p.reads
drain(c,key,p,t+12)
assert p.reads==reads+1
# Native gateway holds consume the exclusive allocation, leaving model cap fixed.
h = gateway_use(c,key,100000000,'g6-gateway')
drain(c,key,p,t+11)
assert p.limit==initial
gateway_complete(c,key,h,release=True)
assert p.limit==initial
# A purchase waits until the lower has been confirmed. Timeout releases it.
h = start_debit(c,key,4050000000,'g6-purchase',t)
assert complete_debit(c,key,h,'0',t)=='waiting_readback_or_lower'
drain(c,key,p,t+22)
assert p.limit==initial-100000
assert complete_debit(c,key,h,'0',t+23)=='charged'
assert complete_debit(c,key,h,'0',t+23)=='charged'
value(c,"select ledger.grant_promo(%s,4050000000,'restore purchase fixture','g6-purchase-funding')",(owner,))
drain(c,key,p,t+33)
assert p.limit==initial
h = start_debit(c,key,100000000,'g6-timeout',t)
admin.execute("update ledger.holds set created_at=clock_timestamp()-interval '1 hour' where id=%s",(h,))
assert value(c,"select ledger.release_stale_holds(interval '5 minutes',100)")==0
assert value(c,"select ledger.settle_stale_usage_hold(interval '5 minutes')") is None
assert value(admin,"select state from ledger.holds where id=%s",(h,))=='open'
assert complete_debit(c,key,h,'0',t+650)=='refused_timeout'
# R5 native charges remain synchronous and wake the enrolled writer.
rev=value(admin,"select (state->>'desired_rev')::bigint from atum_private.hermes_usage_keys where key_hash=%s",(key,))
value(c,"select ledger.charge(%s,1,'agent_hire','g6-native','g6-native')",(owner,))
assert value(admin,"select (state->>'desired_rev')::bigint from atum_private.hermes_usage_keys where key_hash=%s",(key,))>rev
value(c,"select ledger.grant_promo(%s,1,'restore native fixture','g6-native-restore')",(owner,))
# Restore fixture time after hold timeout without bypassing monotonic core clock.
t += 700
r=settlement(c,key,'8',t)
assert r['debit_micro_protons']==324000000000
before = value(c,"select atum_private.hermes_wallet_lock(%s)",(owner,))
assert settlement(c,key,'8',t)['event']=='replay'
assert value(c,"select atum_private.hermes_wallet_lock(%s)",(owner,))==before
def crash(): raise RuntimeError('crash between debit and outbox')
try:
    settlement(c,key,'8.1',t,fault=crash)
    raise AssertionError('crash did not throw')
except RuntimeError: pass
assert value(c,"select atum_private.hermes_wallet_lock(%s)",(owner,))==before
assert value(admin,"select state->>'settled' from atum_private.hermes_usage_keys")== '8000000'
value(c,"select ledger.grant_promo(%s,40500000000,'topup','g6-topup')",(owner,))
drain(c,key,p,t+11)
assert p.limit == initial+1000000, (p.limit,initial)
# Two settlers, identical cumulative usage. Exactly one native charge/receipt.
def run():
    with connect() as other:
        return settlement(other,key,'9',t+12)['event']
with concurrent.futures.ThreadPoolExecutor(2) as pool:
    assert sorted(pool.map(lambda _:run(),range(2)))==['replay','settlement']
assert value(admin,"select count(*) from ledger.operations where kind='usage_model' and idempotency_key=%s",('hermes:'+key+':9000000',))==1
settlement(c,key,'11',t+13)
assert int(value(c,"select atum_private.hermes_wallet_lock(%s)",(owner,)))==2000000000
assert value(admin,'select sum(micro_protons)>0 from atum_private.usage_overruns')
# No headroom from absorbed usage. A later topup funds only new usage.
drain(c,key,p,t+22)
assert p.limit==11000000
settlement(c,key,'14',t+23)
drain(c,key,p,t+23)
assert p.disabled
value(c,"select ledger.grant_promo(%s,40500000000,'post loss topup','g6-topup2')",(owner,))
drain(c,key,p,t+40)
assert p.disabled
# Explicit operator reset for this independent threshold fixture.
admin.execute('delete from atum_private.hermes_payer_stops where payer=%s',(owner,))
# Accumulate owner loss across several sub-$2 ticks to isolate the $10 line.
admin.execute("update atum_private.hermes_usage_keys set state=jsonb_set(jsonb_set(state,'{disable_reason}','null'),'{applied_limit}', '999999999')")
for i in range(15,26):
    settlement(c,key,str(i),t+41+i)
assert value(admin,"select state->>'disable_reason' from atum_private.hermes_usage_keys")== 'owner_loss_over_10_usd_30d'
for table in ['hermes_usage_keys','hermes_cap_outbox','hermes_usage_receipts','usage_overruns','hermes_key_writes']:
    assert value(admin,f"select bool_and(payer=%s and audience_type='owner' and audience_scope_id=%s) from atum_private.{table}",(owner,owner))
print('G6_NATIVE_OK replay crash_atomicity topup zero both_loss_lines two_settlers payer_audience controller_inert unknown_readback')
# Separate funded owner exercises model-first completion without resetting S.
owner2 = value(admin,"select atum.matrix_resolve_principal('https://g6.invalid','G6PRIORITY')->>'principal'")
agent2 = value(admin,"select atum.matrix_assign_agent(%s,'https://g6.invalid','g6-priority','@g6p:g6.invalid')",(owner2,))
admin.execute("insert into atum_private.agent_runtime(agent,owner,runtime,computer) values(%s,%s,'hermes',gen_random_uuid())",(agent2,owner2))
value(c,"select ledger.grant_promo(%s,405000000000,'fixture','g6-priority-fund')",(owner2,))
key='b'*64
enroll(c,key,owner2,agent2)
p2=Provider()
drain(c,key,p2,t)
h=start_debit(c,key,324000000000,'g6-priority-purchase',t+11)
drain(c,key,p2,t+22)
assert complete_debit(c,key,h,'3',t+23)=='refused_insufficient'
assert int(value(c,'select atum_private.hermes_wallet_lock(%s)',(owner2,)))==283500000000
assert value(admin,"select state from ledger.holds where id=%s",(h,))=='released'
assert value(admin,"select state->>'settled' from atum_private.hermes_usage_keys where key_hash=%s",(key,))=='3000000'
# Gateway charge and a lower-first allocation refill preserve native wallet truth.
h=gateway_use(c,key,1800000000,'g6-gateway-spend')
gateway_complete(c,key,h)
assert value(admin,"select state->>'gateway' from atum_private.hermes_usage_keys where key_hash=%s",(key,))=='200000000'
assert int(value(c,'select atum_private.hermes_wallet_lock(%s)',(owner2,)))==281700000000
print('G6_PRIORITY_GATEWAY_OK model_first_refusal gateway_charge no_dead_refill')

# Review regressions use a fresh funded owner and real native destinations.
from atum_gateway.usage_billing import tick as _tick, retire, rotate, load
from types import SimpleNamespace
def tick(conn,key,provider,at=None):
    return _tick(conn,key,provider,at,config=SimpleNamespace(allowance_micro_usd=1_000_000_000,poll_seconds=15,
                                                             replenish_percent=50,replenish_floor_micro_usd=0))
import json
owner3 = value(admin,"select atum.matrix_resolve_principal('https://g6.invalid','G6REVIEW')->>'principal'")
agent3 = value(admin,"select atum.matrix_assign_agent(%s,'https://g6.invalid','g6-review','@g6r:g6.invalid')",(owner3,))
admin.execute("insert into atum_private.agent_runtime(agent,owner,runtime,computer) values(%s,%s,'hermes',gen_random_uuid())",(agent3,owner3))
topup = value(c,"select ledger.topup(%s,900000000000,'g6-review','g6-review')",(owner3,))
key='c'*64
enroll(c,key,owner3,agent3)
p3=Provider()
drain(c,key,p3,t)
# Operator reversal must debit an enrolled payer and wake the cap writer.
rev_before=value(admin,'select revision from atum_private.hermes_cap_outbox where key_hash=%s',(key,))
value(c,"select ledger.reverse(%s,'review refund','test','g6-refund')",(topup['operation'],))
assert value(admin,'select revision from atum_private.hermes_cap_outbox where key_hash=%s',(key,))>rev_before
drain(c,key,p3,t+11)
assert p3.limit==0
value(c,"select ledger.topup(%s,900000000000,'g6-review-restore','g6-review-restore')",(owner3,))
# A real Apple clawback can cross zero while the key remains enrolled.
admin.execute("insert into atum_private.apple_products(environment,product_id,pack_id,paid_micro_protons,bonus_micro_protons,enabled,catalog_version,enabled_from) values('sandbox','com.atum.mobile.protons.g6_test','g6_test',80,20,true,1,'epoch')")
value(admin,"select atum_private.operator_apple_sandbox_allowlist(%s,'test','g6')",(owner3,))
admin.execute("insert into atum_private.apple_account_tokens(environment,owner,app_account_token) values('sandbox',%s,%s)",(owner3,owner3))
facts=dict(transactionId='457001',originalTransactionId='457001',environment='Sandbox',type='Consumable',quantity=1,appAccountToken=owner3,productId='com.atum.mobile.protons.g6_test',purchaseDate=1800000000000,storefront='USA')
value(c,"select atum.apple_record_transaction_v12('production','sandbox',%s,%s::jsonb)",(owner3,json.dumps(facts)))
value(c,"select atum.apple_record_transaction_v12('production','sandbox',null,%s::jsonb)",(json.dumps(dict(facts,revocationDate=1800000100000)),))
assert value(admin,"select state from atum_private.apple_transactions where transaction_id='457001'")=='revoked'
# Both completion paths retain the requested native kind.
for i,kind in enumerate(['agent_hire','agent_hire_renewal','usage_pet','usage_embedding']):
    moment=t+30+i*30
    h=start_debit(c,key,1000000,'review-'+kind,moment,operation=dict(kind=kind))
    drain(c,key,p3,moment+11)
    assert complete_debit(c,key,h,'0',moment+12)=='charged'
    assert value(admin,"select count(*) from ledger.operations where kind=%s and idempotency_key=%s",(kind,'hermes-consumer:'+h))==1
# A marketplace transfer reaches the seller's earned account and commission.
seller=value(admin,"select atum.matrix_resolve_principal('https://g6.invalid','G6SELLER')->>'principal'")
h=start_debit(c,key,10000000,'review-purchase',t+180,operation=dict(kind='purchase',destination=seller))
drain(c,key,p3,t+191)
assert complete_debit(c,key,h,'0',t+192)=='charged'
assert value(admin,"select (ledger._balances(%s)->>'earned')::bigint",(seller,))==7000000
# Company funding invokes the native authority and destination receipt.
company = value(c, "select atum.company_workspace_command_v11(%s,'create',null,jsonb_build_object('requestId',gen_random_uuid(),'displayName','G6 Company'))#>>'{company,id}'", (owner3,))
h=start_debit(c,key,2000000,'review-company',t+210,operation=dict(kind='company_member_transfer',destination=company))
drain(c,key,p3,t+221)
assert complete_debit(c,key,h,'0',t+222)=='charged'
assert value(admin,"select (ledger._balances(%s)->>'available')::bigint",(company,))>=2000000
assert value(admin,"select count(*) from ledger.operations where kind='company_member_transfer' and principal=%s",(owner3,))==1
# Real renewal updates the period alongside the native charge.
assistant=value(admin, 'select id from atum.assistants where principal=%s',(agent3,))
admin.execute("insert into atum_private.agent_hire_seats(owner,assistant_id,price_micro_protons,billing_anchor,period_number,period_start,period_end,next_attempt_at) values(%s,%s,60000000000,clock_timestamp()-interval '31 days',1,clock_timestamp()-interval '31 days',clock_timestamp()-interval '1 day',clock_timestamp()-interval '1 day')",(owner3,assistant))
h=start_debit(c,key,60000000000,'review-native-renewal',t+240,operation=dict(kind='agent_hire_renewal',assistant=str(assistant)))
drain(c,key,p3,t+251)
assert complete_debit(c,key,h,'0',t+252)=='charged'
assert value(admin,'select period_number from atum_private.agent_hire_seats where assistant_id=%s',(assistant,))==2
# Test-only allocation snapshot for the legacy gateway recovery adapter.
admin.execute("update atum_private.hermes_usage_keys set state=jsonb_set(state,'{gateway}','2000000000') where key_hash=%s",(key,))
drain(c,key,p3,t+281)  # confirm the test-only allocation's lower before handover
# Gateway crash recovery survives a new connection and precedes provider I/O.
h=gateway_use(c,key,1000000,'review-crash',operation=dict(kind='usage_pet'))
admin.execute("update atum_private.hermes_consumer_holds set created_at=clock_timestamp()-interval '1 hour' where hold=%s",(h,))
class Offline(Provider):
    def read(self,k): raise TimeoutError('offline')
with connect() as restarted:
    try: tick(restarted,key,Offline(),t+800)
    except TimeoutError: pass
assert value(admin,'select state from ledger.holds where id=%s',(h,))=='released'
# Handover keeps settling and lowering, and fences move-back until final.
admin.execute("update atum_private.agent_runtime set state='moving',handover=gen_random_uuid(),target_runtime='controller' where agent=%s",(agent3,))
settlement(c,key,'1',t+801)
value(c,"select ledger.topup(%s,1000000,'moving-credit','moving-credit')",(owner3,))
before_writes=len(p3.writes)
drain(c,key,p3,t+802)
assert len(p3.writes)==before_writes
try:
    admin.execute("update atum_private.agent_runtime set state='active',runtime='controller',handover=null,target_runtime=null where agent=%s",(agent3,))
    raise AssertionError('move-back accepted a spendable key')
except psycopg.errors.RaiseException as exc:
    assert 'hermes_final_settlement_required' in str(exc)
# Raises are refused while moving. Lower/disable remains permitted.
p3.data = lambda: dict(hash=key,limit=str(p3.limit/1000000),disabled=p3.disabled,limit_reset=None,usage='1')
retire(c,key,p3,at=t+820)
assert p3.disabled
assert value(admin,"select (state->>'final')::boolean from atum_private.hermes_usage_keys where key_hash=%s",(key,))
admin.execute("update atum_private.agent_runtime set state='active',runtime='controller',handover=null,target_runtime=null where agent=%s",(agent3,))
late=settlement(c,key,'1.5',t+821)
assert late['post_final'] and late['debit_micro_protons']==0
assert settlement(c,key,'1.5',t+821)['event']=='replay'
assert value(admin,"select count(*) from atum_private.usage_overruns where key_hash=%s and usage_micro_usd=1500000",(key,))==1
admin.execute("update atum_private.agent_runtime set runtime='hermes' where agent=%s",(agent3,))
key='d'*64
enroll(c,key,owner3,agent3)
p4=Provider()
rotate(c,key,'e'*64,p4,t+900)
assert value(admin,"select count(*) from atum_private.hermes_usage_keys where payer=%s and (state->>'final')::boolean is not true",(owner3,))==1
print('G6_REVIEW_OK refund apple_clawback consumer_kinds seller_destination crash_recovery handover move_back retire rotate post_final reenroll')
# Lower capacity remains available after the general daily write budget is used.
key='e'*64
admin.execute("update atum_private.hermes_usage_keys set state=jsonb_set(state,'{allowance_micro_usd}','1000000000') where key_hash=%s",(key,))
p5=Provider()
drain(c,key,p5,t+1000)
admin.execute("insert into atum_private.hermes_key_writes(key_hash,payer,audience_type,audience_scope_id,disabled) select %s,%s,'owner',%s,false from generate_series(1,9000)",(key,owner3,owner3))
h=start_debit(c,key,1000000,'review-budget-lower',t+1001,operation=dict(kind='usage_pet'))
before_limit=p5.limit
drain(c,key,p5,t+1011)
assert p5.limit < before_limit
assert complete_debit(c,key,h,'0',t+1012)=='charged'
print('G6_LOWER_BUDGET_OK lowers_use_reserved_capacity')

from atum_gateway.usage_billing import page_once
assert page_once(c, 'review-page', key)
assert not page_once(c, 'review-page', key)
print('G6_PAGE_DEDUP_OK durable_key_day')

# Production cron regression: call the actual SQL scheduler, then the same
# worker functions used by main(). No provider network, no adapter-only renewal.
from atum_gateway.usage_billing import renew_due_seats
# Remove only synthetic budget attempts before testing a fresh consumer.
admin.execute("delete from atum_private.hermes_key_writes where id in (select id from atum_private.hermes_key_writes order by id desc limit 9001)")
owner4=value(admin,"select atum.matrix_resolve_principal('https://g6.invalid','G6CRON')->>'principal'")
agent4=value(admin,"select atum.matrix_assign_agent(%s,'https://g6.invalid','g6-cron','@g6cron:g6.invalid')",(owner4,))
assistant4=value(admin,'select id from atum.assistants where principal=%s',(agent4,))
seat4=value(admin,"insert into atum_private.agent_hire_seats(owner,assistant_id,price_micro_protons,billing_anchor,period_number,period_start,period_end,next_attempt_at) values(%s,%s,60000000000,clock_timestamp()-interval '31 days',1,clock_timestamp()-interval '31 days',clock_timestamp()-interval '1 day',clock_timestamp()-interval '1 day') returning id",(owner4,assistant4))
# Non-enrolled cron preserves native insufficient-funds status and 15m retry.
assert value(admin,'select atum_private.renew_agent_seat(%s)',(seat4,))=='insufficient_protons'
value(c,"select ledger.topup(%s,180000000000,'cron-fund','cron-fund')",(owner4,))
admin.execute("update atum_private.agent_hire_seats set next_attempt_at=clock_timestamp()-interval '1 day' where id=%s",(seat4,))
assert value(admin,'select atum_private.renew_agent_seat(%s)',(seat4,))=='renewed'
assert value(admin,'select atum_private.renew_agent_seat(%s)',(seat4,))=='not_due'
admin.execute("insert into atum_private.agent_runtime(agent,owner,runtime,computer) values(%s,%s,'hermes',gen_random_uuid())",(agent4,owner4))
key='f'*64
enroll(c,key,owner4,agent4)
p4=Provider()
t=int(time.time())+5000
drain(c,key,p4,t)
admin.execute("update atum_private.agent_hire_seats set period_start=clock_timestamp()-interval '31 days',period_end=clock_timestamp()-interval '1 day',next_attempt_at=clock_timestamp()-interval '1 day' where id=%s",(seat4,))
admin.execute('call atum.renew_due_agent_seats(100)')
assert value(admin,'select period_number from atum_private.agent_hire_seats where id=%s',(seat4,))==3
assert value(admin,'select atum_private.renew_agent_seat(%s)',(seat4,))=='not_due'
assert value(admin,"select count(*) from ledger.operations where idempotency_key=%s",('seat-renewal:'+str(seat4)+':3',))==1
op=value(admin,"select id from ledger.operations where idempotency_key=%s",('seat-renewal:'+str(seat4)+':3',))
# Hire fees are intentionally non-reversible in the native ledger. Preserve
# that error, including on a retry; do not invent a new refund entitlement.
for _ in range(2):
    try:
        value(c,"select ledger.reverse(%s,'cron refund','test','cron-refund')",(op,))
        raise AssertionError('native non-refundable hire fee reversed')
    except psycopg.errors.RaiseException as exc:
        assert exc.diag.message_primary=='ledger_not_reversible'
assert value(admin,"select count(*) from ledger.operations where kind='reverse' and idempotency_key='cron-refund'")==0
# A fee consuming the entire wallet must reclaim the exclusive G allocation
# inside the same lower-first reservation, rather than report false shortfall.
wallet=value(c,'select atum_private.hermes_wallet_lock(%s)',(owner4,))
admin.execute("update atum_private.agent_hire_seats set price_micro_protons=%s,period_start=clock_timestamp()-interval '31 days',period_end=clock_timestamp()-interval '1 day',next_attempt_at=clock_timestamp()-interval '1 day' where id=%s",(wallet,seat4))
assert value(admin,'select atum_private.renew_agent_seat(%s)',(seat4,))=='renewed'
assert value(admin,'select period_number from atum_private.agent_hire_seats where id=%s',(seat4,))==4
assert value(c,'select atum_private.hermes_wallet_lock(%s)',(owner4,))==0
# Enrolled insufficient-funds retry remains visible to the native seat model.
admin.execute("update atum_private.agent_hire_seats set price_micro_protons=60000000000,period_start=clock_timestamp()-interval '31 days',period_end=clock_timestamp()-interval '1 day',next_attempt_at=clock_timestamp()-interval '1 day' where id=%s",(seat4,))
assert value(admin,'select atum_private.renew_agent_seat(%s)',(seat4,))=='insufficient_protons'
assert value(admin,'select renewal_error from atum_private.agent_hire_seats where id=%s',(seat4,))=='insufficient_protons'
assert value(admin,"select next_attempt_at>clock_timestamp()+interval '14 minutes' from atum_private.agent_hire_seats where id=%s",(seat4,))
print('G6_CRON_CONSUMER_OK enrolled legacy success insufficient refund replay')
