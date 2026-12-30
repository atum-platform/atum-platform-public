begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

-- 0256 is exercised through the same service-role entry point the Shell uses.
select set_config('test.owner',(atum.matrix_resolve_principal('https://claim-live.example','owner')->>'principal'),true);
select set_config('test.agent',atum.matrix_assign_agent(current_setting('test.owner')::uuid,
  'https://claim-live.example','agent-owner','@agent:claim-live.example')::text,true);
insert into atum.matrix_executors(id,owner,agent,device,operation_id,state,expires_at,kind) values
  ('25500000-0000-4000-8000-00000000000a',current_setting('test.owner')::uuid,current_setting('test.agent')::uuid,
   'LIVE-A',gen_random_uuid(),'active',clock_timestamp()+interval '1 hour','local'),
  ('25500000-0000-4000-8000-00000000000b',current_setting('test.owner')::uuid,current_setting('test.agent')::uuid,
   'LIVE-B',gen_random_uuid(),'active',clock_timestamp()+interval '1 hour','local');

create function pg_temp.inv(op text,ev text,ex text,fence text default null,extra jsonb default '{}') returns jsonb
language sql as $$
  select atum.matrix_invocation(current_setting('test.owner')::uuid,
    jsonb_strip_nulls(jsonb_build_object('operation',op,'roomId','!claim-live:example','eventId',ev,
      'requestHash',repeat('a',64),'senderDevice','OWNER-PHONE','executorId',ex,'invocationId',fence)||extra));
$$;
create function pg_temp.err(p_sql text) returns text language plpgsql as $$
declare v_state text; v_msg text;
begin execute p_sql; return 'no error';
exception when others then get stacked diagnostics v_state=returned_sqlstate,v_msg=message_text; return v_state||':'||v_msg; end $$;

-- The byte ceiling has one value through the database validator and both durable tables.
select is((select count(*) from pg_constraint where conrelid in
    ('atum_private.cloud_agent_home'::regclass,'atum_private.cloud_agent_home_history'::regclass)
    and contype='c' and pg_get_constraintdef(oid) ~ 'size_bytes.*2147483648'),2::bigint,
  'both durable home tables use the 2 GiB constraint');
create function pg_temp.home_ref(p_size bigint) returns jsonb language sql as $$
  select jsonb_build_object('generation',1,'manifestKey','v1/'||current_setting('test.owner')||'/'||
    current_setting('test.agent')||'/generations/1.manifest','manifestSha256',repeat('1',64),'sizeBytes',p_size,
    'imageDigest','sha256:'||repeat('a',64),'configDigest','sha256:'||repeat('b',64),'quiesced',true);
$$;
select ok(atum_private.cloud_agent_home_ref_valid(pg_temp.home_ref(2147483648),current_setting('test.owner')::uuid,
  current_setting('test.agent')::uuid,1),'the home-reference validator accepts exactly 2 GiB');
select ok(not atum_private.cloud_agent_home_ref_valid(pg_temp.home_ref(2147483649),current_setting('test.owner')::uuid,
  current_setting('test.agent')::uuid,1),'the home-reference validator refuses one byte over');
select lives_ok(format($q$insert into atum_private.cloud_agent_home(agent_principal,owner_principal,generation,manifest_key,
  manifest_sha256,size_bytes,image_digest,config_digest,quiesced,parent_generation,committed_lease_generation)
  values(%L,%L,1,%L,repeat('1',64),2147483648,'sha256:'||repeat('a',64),'sha256:'||repeat('b',64),true,0,1)$q$,
  current_setting('test.agent'),current_setting('test.owner'),
  'v1/'||current_setting('test.owner')||'/'||current_setting('test.agent')||'/generations/1.manifest'),
  'the live home table accepts exactly 2 GiB');
select lives_ok($$insert into atum_private.cloud_agent_home_history select * from atum_private.cloud_agent_home$$,
  'the history table accepts exactly 2 GiB');
select throws_ok($$update atum_private.cloud_agent_home set size_bytes=2147483649$$,'23514',null,
  'the live home table refuses one byte over');
select throws_ok($$update atum_private.cloud_agent_home_history set size_bytes=2147483649$$,'23514',null,
  'the history table refuses one byte over');

-- Claim and dispatch through service_role, then prove an expired but otherwise unspent fence is
-- re-armed in place. A wrong fence/executor and any state other than dispatched stay refused.
set local role service_role;
select pg_temp.inv('claim','$live','25500000-0000-4000-8000-00000000000a')->>'invocationId' as live_fence \gset
select pg_temp.inv('dispatch','$live','25500000-0000-4000-8000-00000000000a',:'live_fence')->>'state' as live_state \gset
reset role;
select is((:'live_state')::text,'dispatched'::text,'service_role dispatched the turn');
update atum.matrix_invocations set expires_at=clock_timestamp()-interval '1 second'
  where room='!claim-live:example' and event='$live' and agent=current_setting('test.agent')::uuid;
set local role service_role;
select pg_temp.inv('heartbeat','$live','25500000-0000-4000-8000-00000000000a',:'live_fence')::text as heartbeat_json \gset
reset role;
select is((:'heartbeat_json'::jsonb)->>'state','dispatched','heartbeat keeps the row dispatched');
select is((:'heartbeat_json'::jsonb)->>'invocationId',(:'live_fence')::text,'heartbeat keeps the same fence');
select ok(((:'heartbeat_json'::jsonb)->>'expiresAt')::bigint between
  floor(extract(epoch from clock_timestamp()+interval '119 seconds')*1000) and
  floor(extract(epoch from clock_timestamp()+interval '120 seconds')*1000),
  'heartbeat re-arms the claim for 120 seconds');

set local role service_role;
select pg_temp.err(format($q$select pg_temp.inv('heartbeat','$live','25500000-0000-4000-8000-00000000000a',%L)$q$,
  gen_random_uuid()::text)) as wrong_fence \gset
select pg_temp.err(format($q$select pg_temp.inv('heartbeat','$live','25500000-0000-4000-8000-00000000000b',%L)$q$,
  :'live_fence')) as wrong_executor \gset
select pg_temp.err(format($q$select pg_temp.inv('heartbeat','$live','25500000-0000-4000-8000-00000000000a',%L,
  '{"claimMs":120000}')$q$,:'live_fence')) as extra_key \gset
reset role;
select is((:'wrong_fence')::text,'P0001:matrix_denied'::text,'a heartbeat cannot replace the dispatch fence');
select is((:'wrong_executor')::text,'P0001:matrix_denied'::text,'another executor cannot keep the claim alive');
select is((:'extra_key')::text,'P0001:matrix_invalid'::text,'heartbeat accepts no client-selected lifetime');

set local role service_role;
select pg_temp.inv('complete','$live','25500000-0000-4000-8000-00000000000a',:'live_fence')->>'state' as completed \gset
select pg_temp.err(format($q$select pg_temp.inv('heartbeat','$live','25500000-0000-4000-8000-00000000000a',%L)$q$,
  :'live_fence')) as after_complete \gset
reset role;
select is((:'completed')::text,'completed'::text,'the ordinary completion remains valid');
select is((:'after_complete')::text,'P0001:matrix_denied'::text,'a completed turn cannot be re-armed');

-- No heartbeat means no extension: after the same 120-second bound the dispatched row is stale
-- for the existing recovery/requeue path. This simulates time without sleeping.
set local role service_role;
select pg_temp.inv('claim','$silent','25500000-0000-4000-8000-00000000000a')->>'invocationId' as silent_fence \gset
select pg_temp.inv('dispatch','$silent','25500000-0000-4000-8000-00000000000a',:'silent_fence');
reset role;
update atum.matrix_invocations set expires_at=clock_timestamp()-interval '1 millisecond'
  where room='!claim-live:example' and event='$silent' and agent=current_setting('test.agent')::uuid;
select ok((select state='dispatched' and expires_at<=clock_timestamp() from atum.matrix_invocations
  where room='!claim-live:example' and event='$silent' and agent=current_setting('test.agent')::uuid),
  'a silent holder receives no implicit extension past the bounded claim');

select * from finish();
rollback;
