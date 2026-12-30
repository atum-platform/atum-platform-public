"""Two real PostgreSQL sessions: agent capacity, owner funds and charge/expiry serialization.

Run only against the disposable database owned by test-cloud-native.sh.
"""
import json
import os
import subprocess
import time

psql = [os.environ.get("PG_BIN", "/opt/homebrew/opt/postgresql@17/bin") + "/psql",
        "-X", "-qAt", "-h", "127.0.0.1", "-p", os.environ.get("ATUM_CLOUD_TEST_PORT", "55438"),
        "-d", "postgres", "-v", "ON_ERROR_STOP=1"]

def sql(body):
    try:
        return subprocess.check_output(psql, input=body, text=True, stderr=subprocess.PIPE).strip()
    except subprocess.CalledProcessError as exc:
        raise SystemExit("psql failed: " + (exc.stderr or "")) from None

fixture = sql("""
insert into atum.cloud_trial_offers(version,disclosure_version,enabled,model_alias,model_micro_protons,compute_seconds,concurrent_tasks)
values(99001,7,true,'default',5000,300,1);
select set_config('test.owner',atum.matrix_resolve_principal('https://contention.test/','owner')->>'principal',false);
select set_config('test.agent',atum.matrix_assign_agent(current_setting('test.owner')::uuid,'https://contention.test/','agent-one','@agent-one:contention.test')::text,false);
create function pg_temp.agent_create_begin(p_owner uuid,p_request uuid,p_name text) returns jsonb language plpgsql as $$
declare r jsonb; begin
  if to_regprocedure('atum.matrix_agent_create_begin(uuid,uuid,text,boolean)') is null then
    return atum.matrix_agent_create_begin(p_owner,p_request,p_name);
  end if;
  execute 'select atum.matrix_agent_create_begin($1,$2,$3,true)' into r using p_owner,p_request,p_name;
  return r;
end $$;
create temporary table second_agent as select atum.matrix_agent_create_begin(current_setting('test.owner')::uuid,'15800000-0000-4000-8000-000000009902','Second Agent') r;
select set_config('test.agent2',(select atum.matrix_agent_create_finish(current_setting('test.owner')::uuid,'15800000-0000-4000-8000-000000009902','https://contention.test/','agent-two','@'||(r->>'username')||':contention.test')->'agent'->>'principal' from second_agent),false);
do $$ begin
  if to_regprocedure('atum.matrix_agent_create_begin(uuid,uuid,text,boolean)') is not null then
    execute 'update atum.assistants set hire_grandfathered=true where owner_principal=$1'
      using current_setting('test.owner')::uuid;
  end if;
end $$;
create temporary table third_agent as select pg_temp.agent_create_begin(current_setting('test.owner')::uuid,'15800000-0000-4000-8000-000000009904','Third Agent') r;
select set_config('test.agent3',(select atum.matrix_agent_create_finish(current_setting('test.owner')::uuid,'15800000-0000-4000-8000-000000009904','https://contention.test/','agent-three','@'||(r->>'username')||':contention.test')->'agent'->>'principal' from third_agent),false);
select atum.cloud_trial_decide(current_setting('test.owner')::uuid,'15800000-0000-4000-8000-000000009901','accept',99001,7);
select jsonb_build_object('owner',current_setting('test.owner'),'a',current_setting('test.agent'),'b',current_setting('test.agent2'),'c',current_setting('test.agent3'));
""")
f = json.loads(fixture.splitlines()[-1])
assert len({f["a"], f["b"], f["c"]}) == 3

def pair(first, second, label, waits=True):
    a = subprocess.Popen(psql, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    a.stdin.write("begin;set statement_timeout='8s';set application_name='cloud_contention_first';" + first + ";select pg_sleep(2);commit;\n")
    a.stdin.close()
    # Observe that the first transaction is holding its real reservation locks.
    until = time.monotonic()+4
    while sql("select count(*) from pg_stat_activity where application_name='cloud_contention_first' and wait_event='PgSleep';") != "1":
        if time.monotonic()>until: raise AssertionError("first transaction did not reach held-lock barrier")
        time.sleep(.02)
    b = subprocess.Popen(psql, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    b.stdin.write("set statement_timeout='8s';set application_name='cloud_contention_second';" + second + ";\n")
    b.stdin.close()
    if waits:
        until = time.monotonic()+1
        while sql("select count(*) from pg_stat_activity where application_name='cloud_contention_second' and wait_event_type='Lock';") != "1":
            if time.monotonic()>until: raise AssertionError("second transaction bypassed lock barrier: " + label)
            time.sleep(.02)
    out_a, err_a = a.stdout.read(), a.stderr.read()
    out_b, err_b = b.stdout.read(), b.stderr.read()
    assert a.wait()==0 and b.wait()==0, (err_a,err_b)
    return [json.loads(line) for line in out_a.splitlines() if line.startswith('{')][-1], json.loads(out_b.splitlines()[-1])

def reserve(agent, event, ceiling=1000):
    return ("select atum.cloud_admission_reserve('%s','%s','{\"kind\":\"turn\",\"roomId\":\"!room:contention.test\",\"eventId\":\"$%s\"}', 'contention:%s',%d,30)" % (f['owner'],agent,event,event,ceiling))

# 0314: identical paused-seat admissions serialize on the inherited admission
# lock. The second call must replay the first denial instead of racing the
# denial primary key and surfacing 23505.
if sql("select to_regclass('atum_private.agent_hire_seats') is not null;") == "t":
    sql("""
    insert into atum_private.agent_hire_seats(owner,assistant_id,price_micro_protons,billing_anchor,
      period_start,period_end,renewal_error,next_attempt_at)
    select '%(owner)s',id,60000000000,clock_timestamp()-interval '31 days',
      clock_timestamp()-interval '31 days',clock_timestamp()-interval '1 day',
      'insufficient_protons',clock_timestamp()+interval '15 minutes'
    from atum.assistants where owner_principal='%(owner)s' and principal='%(agent)s';
    """ % {'owner': f['owner'], 'agent': f['c']})
    paused_first, paused_replay = pair(
        reserve(f['c'], 'hire-paused-replay'), reserve(f['c'], 'hire-paused-replay'),
        'paused hire admission replay')
    expected_pause = {'state': 'denied', 'reason': 'hire_renewal_required'}
    assert paused_first == expected_pause and paused_replay == expected_pause, (paused_first, paused_replay)
    assert sql("select count(*) from atum.cloud_admission_denials where idempotency_key='contention:hire-paused-replay';") == '1'
    sql("delete from atum.cloud_admission_denials where idempotency_key='contention:hire-paused-replay';"
        "delete from atum_private.agent_hire_seats where owner='%s' and assistant_id=(select id from atum.assistants where principal='%s');"
        % (f['owner'], f['c']))
    print('CLOUD_AGENT_HIRE_CONTENTION_OK paused_denial_replayed_once')

# 0215: one agent's two admissions at once. The second waits on the owner lock, then sees the
# first's open reservation: busy (the agent's bound), never stored, never budget_exhausted.
held, busy = pair(reserve(f['a'],'one'), reserve(f['a'],'two'), 'agent capacity')
assert held['state']=='reserved' and busy=={'state':'denied','reason':'busy'}, (held,busy)
assert sql("select count(*) from atum.cloud_admission_denials where idempotency_key='contention:two';")=='0'
reservation=held['reservationId']
# Two other agents of the same owner reach for the same trial money at once (4000 left, 3500
# each). The second waits, sees the first's hold, and is busy: never both admitted.
first, second = pair(reserve(f['b'],'three',3500), reserve(f['c'],'four',3500), 'owner funds')
assert first['state']=='reserved' and second=={'state':'denied','reason':'busy'}, (first,second)
assert sql("select sum(ceiling_micro_protons) from atum.cloud_admission_reservations where owner='%s' and state='open';" % f['owner'])=='4500'
sql("select atum.cloud_admission_model_reserve('%s','contention:model','default',100);update atum.cloud_admission_reservations set expires_at=clock_timestamp()-interval '1s' where id='%s';" % (reservation,reservation))
closed, late = pair("select jsonb_build_object('expired',atum.cloud_admission_expire(10))",
                   "select atum.cloud_admission_charge('%s','contention:model',1)" % reservation, 'expiry against receipt')
assert closed['expired']==1 and late['reason']=='reservation_closed', (closed,late)
assert sql("select settled_model_micro_protons from atum.cloud_admission_reservations where id='%s';" % reservation)=='100'

# 0217: normal completion owns the reservation row before it converts an unbilled
# call to its held ceiling. A provider callback that overlaps that commit waits,
# then observes the durable close instead of changing the booked amount.
settlement_race=json.loads(sql(reserve(f['c'],'settlement-race',200)))
assert settlement_race['state']=='reserved',settlement_race
settlement_reservation=settlement_race['reservationId']
sql("select atum.cloud_admission_model_reserve('%s','contention:settlement-model','default',100);" % settlement_reservation)
settled,late=pair(
    "select atum.cloud_admission_settle('%s','complete:contention:settlement','[{\"requestKey\":\"contention:settlement-model\",\"chargedMicroProtons\":null}]',10)" % settlement_reservation,
    "select atum.cloud_admission_charge('%s','contention:settlement-model',1)" % settlement_reservation,
    'settlement against late receipt')
assert settled['state']=='settled' and settled['chargedMicroProtons']==100,settled
assert late=={'state':'denied','reason':'reservation_closed'},late
assert sql("select settled_model_micro_protons from atum.cloud_admission_reservations where id='%s';" % settlement_reservation)=='100'

# A distinct owner cannot overbook the last controller slot while the first
# owner's enrollment is uncommitted. A busy host is refused without waiting in
# the reverse controller-authentication/owner lock order.
other=json.loads(sql("""
select set_config('test.other',atum.matrix_resolve_principal('https://contention.test/','other-owner')->>'principal',false);
select set_config('test.other_agent',atum.matrix_assign_agent(current_setting('test.other')::uuid,'https://contention.test/','other-agent','@other-agent:contention.test')::text,false);
select atum.cloud_trial_decide(current_setting('test.other')::uuid,'15800000-0000-4000-8000-000000009903','accept',99001,7);
insert into atum_private.cloud_disclosures(kind,version,active) values('cloud',7,true);
insert into atum_private.cloud_controllers(id,active,capacity) values('15900000-0000-4000-8000-000000009901',true,1);
create function public.cloud_contention_enroll(p_owner uuid,p_agent uuid,p_request uuid) returns jsonb language plpgsql as $$
begin
 return atum.cloud_enrollment_create(p_owner,jsonb_build_object('requestId',p_request,'kind','cloud','agentPrincipal',p_agent,'ownerDevice','OWNER','disclosureVersion',7));
exception when raise_exception then
 if sqlerrm<>'matrix_capacity' then raise; end if;
 return jsonb_build_object('state','denied','reason','capacity_unavailable');
end $$;
select jsonb_build_object('owner',current_setting('test.other'),'agent',current_setting('test.other_agent'));
""").splitlines()[-1])
first="select public.cloud_contention_enroll('%s','%s','15900000-0000-4000-8000-000000009902')"%(f['owner'],f['a'])
second="select public.cloud_contention_enroll('%s','%s','15900000-0000-4000-8000-000000009903')"%(other['owner'],other['agent'])
enrolled,full=pair(first,second,'controller capacity',waits=False)
assert enrolled['enrollment']['state']=='provisioning' and full['reason']=='capacity_unavailable',(enrolled,full)
assert sql("select count(*) from atum_private.cloud_enrollments where controller='15900000-0000-4000-8000-000000009901';")=='1'
print('CLOUD_CONTENTION_OK agent_capacity owner_funds expiry_late_receipt settlement_late_receipt controller_capacity')

# Two sessions may lock different outbox rows for the same principal; the
# principal advisory lock and persisted live lease must still permit only one
# private Graph actor. The barrier proves real overlapping transactions.
drive=json.loads(sql("""
select set_config('test.drive_owner',atum.matrix_resolve_principal('https://drive-contention.test/','01JDRVCMPNXQ7R8S9T0V2W3X7A')->>'principal',false);
select atum.drive_mapping_provision_begin('https://drive-contention.test/','01JDRVCMPNXQ7R8S9T0V2W3X7A');
insert into atum_private.drive_provision_outbox(principal,action) values(current_setting('test.drive_owner')::uuid,'provision');
select jsonb_build_object('owner',current_setting('test.drive_owner'));
""").splitlines()[-1])
leased, competing=pair("select atum.drive_provision_claim()",
    "select jsonb_build_object('claim',atum.drive_provision_claim())",'Drive principal lease',waits=False)
assert leased['principal']==drive['owner'] and competing['claim'] is None,(leased,competing)
assert sql("select atum.drive_provision_claim() is null;")=='t', 'a committed live lease still excludes another event'
assert sql("select count(*) from atum_private.drive_provision_outbox where principal='%s' and lease_expires_at>clock_timestamp();"%drive['owner'])=='1'
assert sql("select atum.drive_provision_settle('%s','%s','complete');"%(leased['id'],leased['leaseToken']))=='t'
next_lease=json.loads(sql("select atum.drive_provision_claim();"))
assert next_lease['id']!=leased['id'] and next_lease['principal']==leased['principal']
sql("update atum_private.drive_provision_outbox set lease_expires_at=clock_timestamp()+interval '20 seconds' where id='%s';"%next_lease['id'])
assert sql("select atum.drive_provision_guard('%s','%s') is null;"%(next_lease['id'],next_lease['leaseToken']))=='t', 'insufficient operation deadline cannot authorize Graph'
sql("update atum_private.drive_provision_outbox set lease_expires_at=clock_timestamp()-interval '1 second' where id='%s';"%next_lease['id'])
reclaimed=json.loads(sql("select atum.drive_provision_claim();"))
assert reclaimed['id']==next_lease['id'] and reclaimed['leaseToken']!=next_lease['leaseToken']
assert sql("select atum.drive_provision_guard('%s','%s') is null;"%(next_lease['id'],next_lease['leaseToken']))=='t'
assert sql("select atum.drive_provision_settle('%s','%s','complete');"%(next_lease['id'],next_lease['leaseToken']))=='f'
print('CLOUD_DRIVE_CONTENTION_OK concurrent_same_principal single_live_lease expired_guard reclaimed_token')

# Real local/cloud overlap under the same agent lock. A claim accepted before a
# Mac's attempt retains its term; a later preferred claim commits no invocation.
# This dormant 0168 policy needs a Mac and the cloud competing for one agent, which
# no public entry point admits since 0179 (local fences) and 0214 (cloud fence): the
# agent answers in the cloud and the Mac side calls the inner functions 0179 wrapped.
preference=json.loads(sql("""
insert into atum_private.cloud_controller_credentials(controller,digest) values('15900000-0000-4000-8000-000000009901',repeat('d',64));
insert into atum_private.cloud_runtime_revisions(revision,capabilities,definition_revision,active) values('64d4840438','["browser","files","models","shell"]',7,true);
select set_config('c.executor',(select executor::text from atum_private.cloud_enrollments where controller='15900000-0000-4000-8000-000000009901'),false);
create temporary table cbegin as select atum.cloud_controller_session_begin('15900000-0000-4000-8000-000000009901',current_setting('c.executor')::uuid,repeat('d',64),'create') r;
select atum.cloud_controller_session_finish('15900000-0000-4000-8000-000000009901',current_setting('c.executor')::uuid,repeat('d',64),(select (r->>'operationId')::uuid from cbegin),'Contention167',clock_timestamp()+interval '30 minutes');
select atum.cloud_enrollment_handoff((select owner from atum_private.cloud_enrollments where executor=current_setting('c.executor')::uuid),(select id from atum_private.cloud_enrollments where executor=current_setting('c.executor')::uuid),'OWNER');
select atum.cloud_enrollment_trust('15900000-0000-4000-8000-000000009901',current_setting('c.executor')::uuid,'{"report":"trusted","crossSigned":true,"backupReadable":true}');
select atum.matrix_agent_set_answering_mode((select owner from atum.matrix_executors where id=current_setting('c.executor')::uuid),(select agent from atum.matrix_executors where id=current_setting('c.executor')::uuid),'cloud','local');
create temporary table lbegin as select atum_private.matrix_local_executor_begin_inner((select owner from atum.matrix_executors where id=current_setting('c.executor')::uuid),'16700000-0000-4000-8000-000000009901','enroll',null,'CONTENTION-MAC') r;
select atum.matrix_executor_finish((select owner from atum.matrix_executors where id=current_setting('c.executor')::uuid),'16700000-0000-4000-8000-000000009901',(select (r->>'operationId')::uuid from lbegin),'ContentionLocal167',clock_timestamp()+interval '30 minutes');
update atum_private.matrix_lease_selection_policy set enabled=true;
select jsonb_build_object('executor',current_setting('c.executor'),'lease',atum.cloud_controller_lease('15900000-0000-4000-8000-000000009901',jsonb_build_object('operation','acquire','executorId',current_setting('c.executor'),'protocol',3,'readiness',jsonb_build_object('runtimeRevision','64d4840438','capabilities','["browser","files","models","shell"]'::jsonb,'definitionRevision',7))));
""").splitlines()[-1])
term=preference['lease']['leaseToken']

def local_attempt():
    return "select atum_private.matrix_executor_lease_selected('%s','{\"operation\":\"acquire\",\"protocol\":2,\"executorId\":\"16700000-0000-4000-8000-000000009901\"}',false,null)" % f['owner']

def preference_claim(event):
    return "select atum.cloud_controller_invocation('15900000-0000-4000-8000-000000009901',jsonb_build_object('operation','claim','executorId','%s','protocol',3,'admission','automatic','leaseToken','%s','roomId','!preference-contention:test','eventId','%s','requestHash',repeat('f',64),'senderDevice','CONTENTION-MAC'))" % (preference['executor'],term,event)

accepted,attempt=pair(preference_claim('$first'),local_attempt(),'claim before local attempt')
assert accepted['state']=='claimed' and attempt['held'] is False,(accepted,attempt)
renew="select atum.cloud_controller_lease('15900000-0000-4000-8000-000000009901',jsonb_build_object('operation','acquire','executorId','%s','protocol',3,'leaseToken','%s','readiness',jsonb_build_object('runtimeRevision','64d4840438','capabilities','[\"browser\",\"files\",\"models\",\"shell\"]'::jsonb,'definitionRevision',7)))"%(preference['executor'],term)
retained=json.loads(sql(renew))
assert retained['leaseToken']==term and retained['selection']['yield'] is False,retained
sql("update atum.matrix_invocations set expires_at=clock_timestamp()-interval '1 second' where room='!preference-contention:test' and event='$first';")
denial,attempt=pair(preference_claim('$preferred'),local_attempt(),'committed preference denial against local attempt')
assert denial=={'_cloudError':{'status':403,'reason':'not_preferred'}} and attempt['held'] is False,(denial,attempt)
assert sql("select count(*) from atum.matrix_invocations where room='!preference-contention:test' and event='$preferred';")=='0'
yielded=json.loads(sql(renew))
assert yielded['leaseToken']==term and yielded['selection']['yield'] is True,yielded
sql("select atum.cloud_controller_lease('15900000-0000-4000-8000-000000009901',jsonb_build_object('operation','release','executorId','%s','protocol',3,'leaseToken','%s'));"%(preference['executor'],term))
local=json.loads(sql(local_attempt()))
assert local['held'] is True and local['leaseToken']!=term,local
assert sql("select generation from atum_private.cloud_lease_generations where agent='%s';"%f['a'])=='2'
print('CLOUD_LOCAL_PREFERENCE_CONTENTION_OK accepted_claim_retained committed_denial idle_yield local_takeover')

# A trial past its end (0183): two sessions at once each answer trial_expired, and the
# end passing while a session waits on the trial row still answers trial_expired. Each
# trial starts through a real first admission, then its clock is moved.
sql("insert into atum.cloud_trial_offers(version,disclosure_version,enabled,model_alias,model_micro_protons,compute_seconds,concurrent_tasks) values(99183,7,true,'default',5000,300,1);")
expired_access={'effective':'none','reason':'trial_expired'}

def started_trial(name, ends_in=None, wallet=False):
    clock=("starts_at=now()-interval '8 days',ends_at=now()-interval '1 day'" if ends_in is None else
        "starts_at=now()-interval '7 days'+interval '%s seconds',ends_at=now()+interval '%s seconds'"%(ends_in,ends_in))
    funded=("select ledger.grant_promo(current_setting('t.owner')::uuid,5000,'test-wallet','expiry-wallet:%s');"
        "insert into atum.cloud_wallet_compute_credits(owner,available_seconds) values(current_setting('t.owner')::uuid,600);"
        "select atum.cloud_wallet_funding_set(current_setting('t.owner')::uuid,gen_random_uuid(),true);"%name) if wallet else ""
    return json.loads(sql("""
select set_config('t.owner',atum.matrix_resolve_principal('https://expiry-contention.test/','%(n)s')->>'principal',false);
select set_config('t.agent',atum.matrix_assign_agent(current_setting('t.owner')::uuid,'https://expiry-contention.test/','%(n)s-agent','@%(n)s-agent:expiry-contention.test')::text,false);
select atum.cloud_trial_decide(current_setting('t.owner')::uuid,gen_random_uuid(),'accept',99183,7);
create temporary table first_admission as select atum.cloud_admission_reserve(current_setting('t.owner')::uuid,current_setting('t.agent')::uuid,
  jsonb_build_object('kind','turn','roomId','!first:expiry-contention.test','eventId','$%(n)s'),'expiry-first:%(n)s',600,60) r;
select atum.cloud_admission_settle((select (r->>'reservationId')::uuid from first_admission),'expiry-complete:%(n)s','[]',10);
%(funded)s
update atum.cloud_trials set %(clock)s where owner=current_setting('t.owner')::uuid and state='active';
select jsonb_build_object('owner',current_setting('t.owner'),'agent',current_setting('t.agent'));
""" % {'n':name,'funded':funded,'clock':clock}).splitlines()[-1])

def entitlement(owner): return "select atum.cloud_entitlement('%s')"%owner
def status(owner): return "select atum.cloud_status('%s')"%owner
def admission(trial, event):
    return ("select atum.cloud_admission_reserve('%s','%s',jsonb_build_object('kind','turn','roomId','!late:expiry-contention.test','eventId','$%s'),'expiry-late:%s',600,60)"
        %(trial['owner'],trial['agent'],event,event))
def holding_trial(owner, then):
    return "select 1 from atum.cloud_trials where owner='%s' and state='active' for update;select pg_sleep(2);%s"%(owner,then)
def ended_with_clock(owner):
    return sql("select state='expired' and ends_at<=clock_timestamp() and ends_at-starts_at=interval '7 days' from atum.cloud_trials where owner='%s';"%owner)=='t'

one=started_trial('expiry-two-checks')
# 0235: entitlement is a read, so the second check no longer waits behind the first.
first_check,second_check=pair(entitlement(one['owner']),entitlement(one['owner']),'two entitlement checks after the end',waits=False)
assert first_check==expired_access and second_check==expired_access,(first_check,second_check)
# 0235: entitlement is a read. Two checks after the end record nothing; the next status read does.
assert sql("select state from atum.cloud_trials where owner='%s';"%one['owner'])=='active'
sql(status(one['owner']))
assert ended_with_clock(one['owner'])

two=started_trial('expiry-status-admission')
read,refused=pair(status(two['owner']),admission(two,'both'),'status and admission after the end')
assert read['access']==expired_access and read['trial']['status']=='expired',read
assert refused=={'state':'denied','reason':'trial_expired'},refused
assert ended_with_clock(two['owner'])

# The end passes while an admission waits: a wallet-allowed owner's admission must not fall
# through to the wallet once another session records the end it read past.
three=started_trial('expiry-during-admission',ends_in=1,wallet=True)
recorded,waited=pair(holding_trial(three['owner'],entitlement(three['owner'])),admission(three,'waited'),'end recorded during an admission')
assert recorded==expired_access and waited=={'state':'denied','reason':'trial_expired'},(recorded,waited)
assert sql("select count(*) from ledger.holds where principal='%s';"%three['owner'])=='0'
assert sql("select count(*) from atum.cloud_admission_reservations where owner='%s';"%three['owner'])=='1'
assert ended_with_clock(three['owner'])

# The end passes while a status read waits: it records the end and reports access from it.
four=started_trial('expiry-during-status',ends_in=1)
held,waited=pair(holding_trial(four['owner'],"select jsonb_build_object('held',true)"),status(four['owner']),'end passed during a status read')
assert waited['access']==expired_access and waited['trial']['status']=='expired',waited
assert ended_with_clock(four['owner'])
print('CLOUD_TRIAL_EXPIRY_CONTENTION_OK two_checks status_and_admission end_during_admission end_during_status')

# 0234: paid access funds compute. Two real sessions reach for the same funds at once: only one
# ceiling fits the wallet, and only one whole turn fits the trial's compute. The second waits on the
# owner lock, sees the first's hold, and is busy, never both admitted.
import uuid
sql("insert into atum.cloud_trial_offers(version,disclosure_version,enabled,model_alias,model_micro_protons,compute_seconds,concurrent_tasks) values(99234,7,true,'default',100000,3600,1);")

def two_agent_owner(name, extra=""):
    return json.loads(sql("""
select set_config('p.owner',atum.matrix_resolve_principal('https://paid-contention.test/','%(n)s')->>'principal',false);
select set_config('p.a',atum.matrix_assign_agent(current_setting('p.owner')::uuid,'https://paid-contention.test/','%(n)s-a','@%(n)s-a:paid-contention.test')::text,false);
create temporary table pb as select atum.matrix_agent_create_begin(current_setting('p.owner')::uuid,'%(req)s','%(n)s B') r;
select set_config('p.b',(select atum.matrix_agent_create_finish(current_setting('p.owner')::uuid,'%(req)s','https://paid-contention.test/','%(n)s-b','@'||(r->>'username')||':paid-contention.test')->'agent'->>'principal' from pb),false);
%(extra)s
select jsonb_build_object('owner',current_setting('p.owner'),'a',current_setting('p.a'),'b',current_setting('p.b'));
""" % {'n': name, 'req': uuid.uuid4(), 'extra': extra}).splitlines()[-1])

def reserve_for(o, agent, event, ceiling=600, compute=1800):
    return ("select atum.cloud_admission_reserve('%s','%s',jsonb_build_object('kind','turn','roomId','!paid:contention.test','eventId','$%s'),'paid-contention:%s',%d,%d)"
        % (o['owner'], o[agent], event, event, ceiling, compute))

# Paid access with an allowed wallet of 1,000: one 600 ceiling fits, not two.
paid = two_agent_owner('paid-wallet', """
insert into atum.cloud_paid_access(owner,paid_through) values(current_setting('p.owner')::uuid,now()+interval '30 days');
select ledger.grant_promo(current_setting('p.owner')::uuid,1000,'test-wallet','paid-contention:wallet');
select atum.cloud_wallet_funding_set(current_setting('p.owner')::uuid,gen_random_uuid(),true);
""")
held, busy = pair(reserve_for(paid, 'a', 'p1'), reserve_for(paid, 'b', 'p2'), 'paid access wallet funds')
assert held['state'] == 'reserved' and held['funding'] == 'wallet' and held['computeSeconds'] == 1800, held
assert busy == {'state': 'denied', 'reason': 'busy'}, busy
assert sql("select count(*) from atum.cloud_admission_denials where idempotency_key='paid-contention:p2';") == '0'
assert sql("select compute_funding||':'||count(*) from atum.cloud_admission_reservations where owner='%s' and state='open' group by compute_funding;" % paid['owner']) == 'paid:1'
assert sql("select (ledger._balances('%s')->>'held');" % paid['owner']) == '600'
assert sql("select count(*) from atum.cloud_wallet_compute_credits where owner='%s';" % paid['owner']) == '0'

# 0269 adds the Matrix Mac hold and its attribution table on top of 0268. It is peeled first (this
# script creates no attributed Mac hold before this point, so the operational down is safe), then
# 0268 is peeled around the 0234 rollback proof below, and both are reapplied in order: 0268 before
# 0269, because 0269 reads the 0268 helpers.
repo = os.path.join(os.path.dirname(os.path.abspath(__file__)), '..')
agent_hire_up = os.path.join(repo, 'supabase', 'migrations', '0314_agent_hire_billing.sql')
agent_hire_down = os.path.join(repo, 'supabase', 'rollbacks', '0314_agent_hire_billing.down.sql')
agent_hire_applied = sql("select to_regclass('atum_private.agent_hire_seats') is not null") == 't'
if agent_hire_applied:
    subprocess.check_call(psql + ["-1", "-f", agent_hire_down], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
mac_cap_up = os.path.join(repo, 'supabase', 'migrations', '0269_daily_cap_mac.sql')
mac_cap_down = os.path.join(repo, 'supabase', 'rollbacks', '0269_daily_cap_mac.down.sql')
mac_cap_applied = sql("select to_regclass('atum_private.matrix_model_usage_attributions') is not null"
                      " or to_regprocedure('atum.matrix_model_hold(uuid,uuid,bigint,text)') is not null") == 't'
if mac_cap_applied:
    subprocess.check_call(psql + ["-1", "-f", mac_cap_down], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
daily_cap_up = os.path.join(repo, 'supabase', 'migrations', '0268_daily_cap_enforcement.sql')
daily_cap_down = os.path.join(repo, 'supabase', 'rollbacks', '0268_daily_cap_enforcement.down.sql')
daily_cap_peeled = sql("select to_regprocedure('atum_private.matrix_model_daily_cap_refusal(uuid,uuid,date)') is not null") == 't'
if daily_cap_peeled:
    subprocess.check_call(psql + ["-1", "-f", daily_cap_down], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

# The rollback against an admission in flight. Session A has inserted a paid-access reservation and
# not yet committed it; session B runs the rollback. B must not read the table before A's row is
# visible: it takes the table lock, waits for A, then sees the open paid reservation and refuses,
# leaving 0234 in place. (Without the lock it checked first, did not see the row, and dropped the
# column from under it.)
rollback_file = os.path.join(repo, 'supabase', 'rollbacks', '0234_cloud_paid_access_funding.down.sql')
race = two_agent_owner('paid-rollback-race', """
insert into atum.cloud_paid_access(owner,paid_through) values(current_setting('p.owner')::uuid,now()+interval '30 days');
select ledger.grant_promo(current_setting('p.owner')::uuid,1000,'test-wallet','paid-contention:rollback-wallet');
select atum.cloud_wallet_funding_set(current_setting('p.owner')::uuid,gen_random_uuid(),true);
""")
# No other paid-access reservation may be open, or the refusal proves nothing about the race.
sql("select atum.cloud_admission_settle('%s','paid-contention:p1-complete','[]',10);" % held['reservationId'])
assert sql("select count(*) from atum.cloud_admission_reservations where state='open' and compute_funding='paid';") == '0'
first = subprocess.Popen(psql, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
first.stdin.write("begin;set statement_timeout='8s';set application_name='cloud_rollback_first';" + reserve_for(race, 'a', 'rb1') + ";select pg_sleep(2);commit;\n")
first.stdin.close()
until = time.monotonic()+4
while sql("select count(*) from pg_stat_activity where application_name='cloud_rollback_first' and wait_event='PgSleep';") != "1":
    if time.monotonic()>until: raise AssertionError("first transaction did not reach held-lock barrier")
    time.sleep(.02)
second = subprocess.Popen(psql + ["-1", "-c", "set application_name='cloud_rollback_second'", "-f", rollback_file], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
until = time.monotonic()+2
while sql("select count(*) from pg_stat_activity where application_name='cloud_rollback_second' and wait_event_type='Lock';") != "1":
    if time.monotonic()>until: raise AssertionError("the rollback did not wait for the in-flight admission")
    time.sleep(.02)
out_a, err_a = first.stdout.read(), first.stderr.read()
out_b, err_b = second.stdout.read(), second.stderr.read()
assert first.wait() == 0, err_a
assert second.wait() != 0 and 'a paid-access reservation is still open' in err_b, (out_b, err_b)
assert sql("select count(*) from atum.cloud_admission_reservations where owner='%s' and state='open' and compute_funding='paid';" % race['owner']) == '1'
assert sql("select exists(select 1 from information_schema.columns where table_schema='atum' and table_name='cloud_admission_reservations' and column_name='compute_funding');") == 't'
rb = [json.loads(line) for line in out_a.splitlines() if line.startswith('{')][-1]
assert rb['state'] == 'reserved' and rb['funding'] == 'wallet', rb
sql("select atum.cloud_admission_settle('%s','paid-contention:rb1-complete','[]',10);" % rb['reservationId'])
if daily_cap_peeled:
    subprocess.check_call(psql + ["-1", "-f", daily_cap_up], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
if mac_cap_applied:
    subprocess.check_call(psql + ["-1", "-f", mac_cap_up], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
if agent_hire_applied:
    subprocess.check_call(psql + ["-1", "-f", agent_hire_up], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

# A trial with 2,000 s of compute left: one whole 1,800 s turn fits, the other waits (the 200 s left
# cannot fund it, and the first turn's release will).
trial = two_agent_owner('whole-trial', """
select atum.cloud_trial_decide(current_setting('p.owner')::uuid,gen_random_uuid(),'accept',99234,7);
create temporary table first_admission as select atum.cloud_admission_reserve(current_setting('p.owner')::uuid,current_setting('p.a')::uuid,
  jsonb_build_object('kind','turn','roomId','!paid:contention.test','eventId','$first'),'paid-contention:first',600,60) r;
select atum.cloud_admission_settle((select (r->>'reservationId')::uuid from first_admission),'paid-contention:first-complete','[]',10);
update ledger.cloud_trial_grants set compute_used=compute_total-compute_held-2000 where owner=current_setting('p.owner')::uuid;
""")
held, busy = pair(reserve_for(trial, 'a', 't1'), reserve_for(trial, 'b', 't2'), 'trial compute')
assert held['state'] == 'reserved' and held['funding'] == 'trial' and held['computeSeconds'] == 1800, held
assert busy == {'state': 'denied', 'reason': 'busy'}, busy
assert sql("select compute_held||':'||(compute_total-compute_held-compute_used) from ledger.cloud_trial_grants where owner='%s';" % trial['owner']) == '1800:200'
sql("select atum.cloud_admission_settle('%s','paid-contention:t1-complete','[]',60);" % held['reservationId'])
second = json.loads(sql(reserve_for(trial, 'b', 't2')))
assert second['state'] == 'reserved' and second['computeSeconds'] == 1800, second
assert sql("select count(*) from ledger.cloud_trial_grants where owner='%s' and compute_held+compute_used>compute_total;" % trial['owner']) == '0'
print('CLOUD_PAID_ACCESS_CONTENTION_OK one_ceiling_fits rollback_waits_for_inflight_admission whole_trial_turn_then_wait')

# 0267: a real leave transaction holds the company workspace row while account deletion
# arrives. Deletion must wait for the leave to commit, then read the committed revocation
# and acknowledge it without writing a second one. The fixed UUIDs keep the cleanup local.
if sql("select to_regprocedure('atum.company_account_deletion(uuid,uuid)') is not null") == 't':
    company, owner, member = ('26970000-0000-4000-8000-000000000001',
                              '26970000-0000-4000-8000-000000000002',
                              '26970000-0000-4000-8000-000000000003')
    sql("""
      insert into atum.principals(id,kind,state) values
        ('%s','human','active'),('%s','human','active'),('%s','organization','active')
        on conflict (id) do nothing;
      insert into atum_private.company_workspaces(principal,issuer,display_name,created_by)
        values('%s','https://company-deletion-contention.test/','Deletion Race','%s')
        on conflict (principal) do nothing;
      insert into atum_private.company_memberships(company,member,role,state,invited_by,accepted_at)
        values('%s','%s','admin','active','%s',now()),('%s','%s','member','active','%s',now())
        on conflict (company,member) do update set state=excluded.state,accepted_at=excluded.accepted_at;
      """ % (owner, member, company, company, owner, company, owner, owner, company, member, owner))
    leave_request, delete_request = ('26970000-0000-4000-8000-000000000004',
                                     '26970000-0000-4000-8000-000000000005')
    left, deleted = pair(
        "select atum.company_member_revoke('leave','%s','%s','%s','%s','{}'::jsonb)" % (member, company, member, leave_request),
        "select atum.company_account_deletion('%s','%s')" % (member, delete_request),
        'leave against account deletion')
    assert left['outcome'] == 'removed', left
    assert deleted['outcome'] == 'removed', deleted
    assert len(deleted['companies']) == 1 and deleted['companies'][0]['companyId'] == company, deleted
    assert deleted['companies'][0]['outcome'] == 'removed', deleted
    assert sql("select entry||':'||count(*) from atum_private.company_revocations where company='%s' and member='%s' group by entry;" % (company, member)) == 'leave:1'
    assert sql("select count(*) from atum_private.company_requests where actor='%s' and operation='account-deletion';" % member) == '0'
    if sql("select to_regclass('atum_private.company_ai_identity_jobs') is not null") == 't':
        sql("delete from atum_private.company_ai_identity_jobs where company='%s';" % company)
    sql("""
      delete from atum_private.company_requests where actor='%s';
      delete from atum_private.company_revocations where actor='%s';
      delete from atum_private.company_member_removal_channels where member='%s';
      delete from atum_private.company_memberships where company='%s';
      delete from atum_private.company_workspaces where principal='%s';
      delete from atum.principals where id in ('%s','%s','%s');
      """ % (member, member, member, company, company, owner, member, company))
    print('CLOUD_COMPANY_ACCOUNT_DELETION_CONTENTION_OK leave_first deletion_acknowledged no_second_revocation')

# 0268: two real sessions cross one agent-day's cap at the same time. The per-agent/day advisory
# lock serializes the two per-call admissions; the first is allowed (committed was 999 of 1,000),
# its 2-Proton ceiling is held, and the second is refused. Exactly one new admission crosses.
if sql("select to_regprocedure('atum_private.matrix_model_daily_cap_refusal(uuid,uuid,date)') is not null") == 't':
    daily = json.loads(sql("""
      select set_config('dc.owner',atum.matrix_resolve_principal('https://daily-cap-contention.test/','OWNER')->>'principal',false);
      select set_config('dc.agent',atum.matrix_assign_agent(current_setting('dc.owner')::uuid,
        'https://daily-cap-contention.test/','daily-cap-agent','@daily-cap:contention.test')::text,false);
      select atum.cloud_trial_decide(current_setting('dc.owner')::uuid,gen_random_uuid(),'accept',99001,7);
      create temporary table dcfirst as select atum.cloud_admission_reserve(current_setting('dc.owner')::uuid,
        current_setting('dc.agent')::uuid,
        jsonb_build_object('kind','turn','roomId','!daily-cap:contention.test','eventId','$first'),
        'daily-cap:first',600,30) r;
      create temporary table dcres as select gen_random_uuid() id;
      insert into atum.cloud_admission_reservations(id,owner,agent,subject,idempotency_key,fingerprint,funding,
        trial_grant,ceiling_micro_protons,compute_seconds,expires_at,compute_funding)
      select d.id,current_setting('dc.owner')::uuid,current_setting('dc.agent')::uuid,
        jsonb_build_object('kind','turn'), 'daily-cap:res', 'dc-fingerprint', 'trial',
        (select trial_grant from atum.cloud_admission_reservations where id=(select (r->>'reservationId')::uuid from dcfirst)),
        2000000000, 30, clock_timestamp()+interval '1 hour', 'trial' from dcres d;
      insert into atum.cloud_admission_model_calls(reservation,request_key,alias,ceiling_micro_protons,charged_micro_protons)
        select id,'daily-cap:settled','default',999000000,999000000 from dcres;
      insert into atum_private.matrix_model_destination_state(owner,agent,revision,daily_protons)
        values(current_setting('dc.owner')::uuid,current_setting('dc.agent')::uuid,1,1000);
      select jsonb_build_object('owner',current_setting('dc.owner'),'agent',current_setting('dc.agent'),
        'res',(select id::text from dcres));
    """).splitlines()[-1])
    crossed, refused = pair(
        "select atum.cloud_admission_model_reserve('%s','daily-cap:crossing','default',2000000)" % daily['res'],
        "select atum.cloud_admission_model_reserve('%s','daily-cap:next','default',2000000)" % daily['res'],
        'daily cap crossing')
    assert crossed['state'] == 'reserved', crossed
    assert refused['state'] == 'denied' and refused['reason'] == 'daily_cap_exhausted', refused
    assert refused['cap'] == {'dailyProtons': 1000, 'timeZone': 'Asia/Ho_Chi_Minh',
                              'warningPercent': 80, 'counts': 'atum_billed_only'}, refused
    assert refused['spend']['usedProtons'] == 1001, refused
    assert sql("select count(*) from atum.cloud_admission_model_calls where reservation='%s';" % daily['res']) == '2', 'exactly one new admission'
    assert sql("select count(*) from atum.cloud_admission_model_calls where reservation='%s' and charged_micro_protons is null;" % daily['res']) == '1', 'the crossing call is the only hold'
    print('CLOUD_DAILY_CAP_CONTENTION_OK one_crossing_admission serialized_second_refusal')

# 0269: the real Matrix Mac hold against the cloud authority, on one agent-day.  Both take the same
# per-agent/day advisory lock, so exactly one call is admitted over the boundary: the first sees 999 of
# 1,000 and holds its amount, the second sees committed at or above the cap and refuses.  Run both
# directions and two concurrent Mac holds; the crossing call is never killed and its hold is the only
# overshoot.
if sql("select to_regprocedure('atum.matrix_model_hold(uuid,uuid,bigint,text)') is not null") == 't':
    def mac_case(name):
        return json.loads(sql("""
          select set_config('mc.owner',atum.matrix_resolve_principal('https://daily-cap-mac-contention.test/','%(n)s')->>'principal',false);
          select set_config('mc.agent',atum.matrix_assign_agent(current_setting('mc.owner')::uuid,
            'https://daily-cap-mac-contention.test/','%(n)s-agent','@%(n)s:daily-cap-mac.test')::text,false);
          select ledger.grant_promo(current_setting('mc.owner')::uuid,1000000000,'test-wallet','mac-cap:%(n)s-wallet');
          select atum.cloud_trial_decide(current_setting('mc.owner')::uuid,gen_random_uuid(),'accept',99001,7);
          create temporary table mcwarm as select atum.cloud_admission_reserve(current_setting('mc.owner')::uuid,
            current_setting('mc.agent')::uuid,
            jsonb_build_object('kind','turn','roomId','!mac-cap:contention.test','eventId','$warm'),
            'mac-cap:%(n)s-warm',600,30) r;
          create temporary table mcres as select gen_random_uuid() id;
          insert into atum.cloud_admission_reservations(id,owner,agent,subject,idempotency_key,fingerprint,funding,
            trial_grant,ceiling_micro_protons,compute_seconds,expires_at,compute_funding)
          select d.id,current_setting('mc.owner')::uuid,current_setting('mc.agent')::uuid,
            jsonb_build_object('kind','turn'),'mac-cap:%(n)s-res','mc-fp-%(n)s','trial',
            (select trial_grant from atum.cloud_admission_reservations
              where id=(select (mcwarm.r->>'reservationId')::uuid from mcwarm)),
            2000000000,30,clock_timestamp()+interval '1 hour','trial' from mcres d;
          insert into atum.cloud_admission_model_calls(reservation,request_key,alias,ceiling_micro_protons,charged_micro_protons)
            select id,'mac-cap-settled','default',999000000,999000000 from mcres;
          insert into atum_private.matrix_model_destination_state(owner,agent,revision,daily_protons)
            values(current_setting('mc.owner')::uuid,current_setting('mc.agent')::uuid,1,1000);
          select jsonb_build_object('owner',current_setting('mc.owner'),'agent',current_setting('mc.agent'),
            'cloud',(select id from mcres));
        """ % {'n': name}).splitlines()[-1])

    def daily_crossing(first_sql, second_sql, label):
        a = subprocess.Popen(psql, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        a.stdin.write("begin;set statement_timeout='8s';set application_name='daily_cap_first';" + first_sql + ";select pg_sleep(2);commit;\n")
        a.stdin.close()
        until = time.monotonic()+4
        while sql("select count(*) from pg_stat_activity where application_name='daily_cap_first' and wait_event='PgSleep';") != "1":
            if time.monotonic()>until: raise AssertionError("first transaction did not reach the daily-cap barrier: " + label)
            time.sleep(.02)
        b = subprocess.Popen(psql, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        b.stdin.write("set statement_timeout='8s';set application_name='daily_cap_second';" + second_sql + ";\n")
        b.stdin.close()
        until = time.monotonic()+1
        while sql("select count(*) from pg_stat_activity where application_name='daily_cap_second' and wait_event_type='Lock';") != "1":
            if time.monotonic()>until: raise AssertionError("second transaction bypassed the daily-cap lock: " + label)
            time.sleep(.02)
        out_a, err_a = a.stdout.read(), a.stderr.read()
        out_b, err_b = b.stdout.read(), b.stderr.read()
        assert a.wait() == 0, err_a
        assert b.wait() == 0, err_b
        return ([json.loads(line) for line in out_a.splitlines() if line.startswith('{')][-1],
                json.loads(out_b.splitlines()[-1]))

    def mac_error(owner, agent, key, amount=2000000):
        return ("""create function pg_temp.err(p text) returns text language plpgsql as $$
                     begin execute p; return 'no error';
                     exception when others then return sqlstate||':'||sqlerrm; end $$;
                   select jsonb_build_object('outcome',pg_temp.err(format(
                     'select atum.matrix_model_hold(%%L,%%L,%%L,%%L)','%s','%s',%d,'%s')))"""
                % (owner, agent, amount, key))

    cloud_first = mac_case('mac-cloud-first')
    crossed, refused = daily_crossing(
        "select atum.cloud_admission_model_reserve('%s','mac-cap:cloud-cross','default',2000000)" % cloud_first['cloud'],
        mac_error(cloud_first['owner'], cloud_first['agent'], 'mac-cap:mac-after-cloud'),
        'cloud crossing first')
    assert crossed['state'] == 'reserved', crossed
    assert refused['outcome'] == 'P0001:daily_cap_exhausted', refused
    assert sql("select count(*) from atum_private.matrix_model_usage_attributions where agent='%s';" % cloud_first['agent']) == '0', 'the refused Mac call wrote no attribution'
    assert sql("select count(*) from ledger.holds where principal='%s';" % cloud_first['owner']) == '0', 'the refused Mac call held no money'
    assert sql("select count(*) from atum.cloud_admission_model_calls where reservation='%s';" % cloud_first['cloud']) == '2', 'exactly one new cloud admission'
    assert sql("select count(*) from atum.cloud_admission_model_calls where reservation='%s' and charged_micro_protons is null;" % cloud_first['cloud']) == '1', 'the crossing cloud call is the only hold'

    mac_first = mac_case('mac-mac-first')
    attempt, refused = daily_crossing(
        "select atum.matrix_model_hold('%s','%s',2000000,'mac-cap:mac-cross')" % (mac_first['owner'], mac_first['agent']),
        "select atum.cloud_admission_model_reserve('%s','mac-cap:cloud-after','default',2000000)" % mac_first['cloud'],
        'Mac crossing first')
    assert isinstance(attempt.get('hold'), str), attempt
    assert refused == {'state': 'denied', 'reason': 'daily_cap_exhausted',
                       'cap': {'dailyProtons': 1000, 'timeZone': 'Asia/Ho_Chi_Minh',
                               'warningPercent': 80, 'counts': 'atum_billed_only'},
                       'spend': {'day': refused['spend']['day'], 'usedProtons': 1001}}, refused
    assert sql("select count(*) from atum_private.matrix_model_usage_attributions where agent='%s';" % mac_first['agent']) == '1', 'the crossing Mac call is the only attribution'
    assert sql("select count(*) from atum.cloud_admission_model_calls where reservation='%s';" % mac_first['cloud']) == '1', 'the refused cloud call inserted no row'

    mac_mac = mac_case('mac-mac-same-agent')
    held, refused = daily_crossing(
        "select atum.matrix_model_hold('%s','%s',2000000,'mac-cap:mac-a')" % (mac_mac['owner'], mac_mac['agent']),
        mac_error(mac_mac['owner'], mac_mac['agent'], 'mac-cap:mac-b'),
        'two Mac holds')
    assert isinstance(held.get('hold'), str), held
    assert refused['outcome'] == 'P0001:daily_cap_exhausted', refused
    assert sql("select count(*) from atum_private.matrix_model_usage_attributions where agent='%s';" % mac_mac['agent']) == '1', 'exactly one attributed Mac hold'
    assert sql("select count(*) from ledger.holds where principal='%s';" % mac_mac['owner']) == '1', 'the refused second Mac hold held no money'
    print('CLOUD_DAILY_CAP_MAC_CONTENTION_OK cloud_first=one_cloud_admission mac_first=one_mac_hold mac_mac=one_mac_hold second_refused_both_directions')

    def settle_case(name):
        return json.loads(sql("""
          select set_config('sc.owner',atum.matrix_resolve_principal('https://daily-cap-mac-contention.test/','%(n)s')->>'principal',false);
          select set_config('sc.agent',atum.matrix_assign_agent(current_setting('sc.owner')::uuid,
            'https://daily-cap-mac-contention.test/','%(n)s-agent','@%(n)s:daily-cap-mac.test')::text,false);
          select ledger.grant_promo(current_setting('sc.owner')::uuid,1000000000,'test-wallet','mac-cap:%(n)s-wallet');
          select jsonb_build_object('owner',current_setting('sc.owner'),'agent',current_setting('sc.agent'),
            'hold',(atum.matrix_model_hold(current_setting('sc.owner')::uuid,current_setting('sc.agent')::uuid,5000000,'mac-cap:%(n)s-open'))->>'hold');
        """ % {'n': name}).splitlines()[-1])

    # Settlement takes no daily lock, so a new attributed hold and a settlement can overlap
    # without a lock cycle.  The hold transaction keeps the per-agent/day lock and its ledger
    # account locks while the settlement waits; the settlement then commits and the hold proceeds.
    overlap = settle_case('mac-settle-overlap')
    held, settled = daily_crossing(
        "select atum.matrix_model_hold('%s','%s',1000000,'mac-cap:overlap-hold')" % (overlap['owner'], overlap['agent']),
        "select ledger.settle_usage('%s',1000000,'mac-cap:overlap-settle')" % overlap['hold'],
        'hold against settlement')
    assert isinstance(held.get('hold'), str), held
    assert settled.get('charged') == 1000000, settled

    # The reverse overlap: a settlement owns the account locks first, then a new attributed hold
    # waits only on those locks and proceeds; there is no path from settlement back to the daily
    # lock, so the pair cannot deadlock.
    reverse = settle_case('mac-settle-reverse')
    settled, held = daily_crossing(
        "select ledger.settle_usage('%s',1000000,'mac-cap:reverse-settle')" % reverse['hold'],
        "select atum.matrix_model_hold('%s','%s',1000000,'mac-cap:reverse-hold')" % (reverse['owner'], reverse['agent']),
        'settlement against hold')
    assert settled.get('charged') == 1000000, settled
    assert isinstance(held.get('hold'), str), held
    print('CLOUD_DAILY_CAP_MAC_SETTLEMENT_OK both_overlaps_no_deadlock')
