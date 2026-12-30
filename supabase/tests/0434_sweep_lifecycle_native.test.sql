begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir ../../scripts/cloud-file-test-fixture.sql

create function pg_temp.activity() returns jsonb language sql as $$
  select jsonb_build_object('lastOwnerEvent',jsonb_build_object('eventId','$warmup-owner:test',
      'at',floor(extract(epoch from transaction_timestamp()-interval '12 minutes')*1000)::bigint),
    'lastDialogueAt',floor(extract(epoch from transaction_timestamp()-interval '11 minutes')*1000)::bigint,
    'busy',false,'pendingWork',false,'pendingApproval',false,'typing',false)
$$;
create function pg_temp.sweep(p_input jsonb) returns jsonb language sql as $$
  select atum.cloud_controller_agent_sweep('16100000-0000-4000-8000-000000000001',repeat('c',64),
    current_setting('f.executor')::uuid,p_input)
$$;
create function pg_temp.claim(p_profile text,p_request uuid) returns jsonb language sql as $$
  select pg_temp.sweep(jsonb_build_object('profile',p_profile,'operation','claim','requestId',p_request,
    'leaseToken',(select r->>'leaseToken' from fl),'activity',pg_temp.activity()))
$$;
create function pg_temp.dispatch(p_occurrence uuid) returns jsonb language sql as $$
  select pg_temp.sweep(jsonb_build_object('profile','atum.agent-sweep/1.1','operation','dispatch',
    'occurrenceId',p_occurrence,'leaseToken',(select r->>'leaseToken' from fl),'activity',pg_temp.activity()))
$$;
create function pg_temp.release(p_occurrence uuid,p_usage jsonb default null) returns jsonb language sql as $$
  select pg_temp.sweep(jsonb_build_object('profile','atum.agent-sweep/1.1','operation','release',
    'occurrenceId',p_occurrence,'leaseToken',(select r->>'leaseToken' from fl),
    'reason','invalid_result') || case when p_usage is null then '{}'::jsonb
      else jsonb_build_object('usage',p_usage) end)
$$;
create function pg_temp.release_err(p_occurrence uuid,p_usage jsonb default null) returns text
language plpgsql as $$
declare v_state text; v_msg text; v_detail text;
begin
  perform pg_temp.release(p_occurrence,p_usage); return 'no error';
exception when others then
  get stacked diagnostics v_state=returned_sqlstate,v_msg=message_text,v_detail=pg_exception_detail;
  return v_state||':'||v_msg||coalesce(':'||nullif(v_detail,''),'');
end $$;
create function pg_temp.take_work() returns jsonb language sql as $$
  select atum.cloud_controller_agent('16100000-0000-4000-8000-000000000001',repeat('c',64),
    current_setting('f.executor')::uuid,jsonb_build_object('executorId',current_setting('f.executor'),
      'operation','take','leaseToken',(select r->>'leaseToken' from fl)))
$$;
create function pg_temp.stage_offer(p_occurrence uuid,p_seq bigint,p_outbox uuid,p_body text)
returns jsonb language sql as $$
  select atum.cloud_controller_agent('16100000-0000-4000-8000-000000000001',repeat('c',64),
    current_setting('f.executor')::uuid,jsonb_build_object('executorId',current_setting('f.executor'),
      'operation','commit','seq',p_seq,'leaseToken',(select r->>'leaseToken' from fl),
      'leaseGeneration',(select generation from atum_private.cloud_lease_generations
        where agent=current_setting('f.agent')::uuid),'occurrenceId',p_occurrence,'outcome','answered',
      'usage',jsonb_build_object('computeSeconds',1),'expectedGeneration',coalesce((select generation
        from atum_private.cloud_agent_home where agent_principal=current_setting('f.agent')::uuid),0),
      'outbox',jsonb_build_object('outboxId',p_outbox,'kind','answer','bodySha256',p_body,
        'bodyKey','v1/'||current_setting('f.owner')||'/'||current_setting('f.agent')||'/outbox/'||p_outbox::text)))
$$;
create function pg_temp.settle_offer(p_occurrence uuid,p_seq bigint,p_outbox uuid,p_body text,
  p_finding jsonb,p_fingerprint text) returns jsonb language sql as $$
  select pg_temp.sweep(jsonb_build_object('profile','atum.agent-sweep/1.1','operation','settle',
    'occurrenceId',p_occurrence,'leaseToken',(select r->>'leaseToken' from fl),
    'resultFingerprint',p_fingerprint,
    'usage',jsonb_build_object('computeSeconds',case when exists(select 1 from atum_private.cloud_occurrences
      where id=p_occurrence and kind='warmup_nudge') then 121 else 7 end,
      'modelAttempts',1,'inputTokens',2000,
      'outputTokens',100,'modelMicroProtons',100),
    'scan',jsonb_build_object('digest',repeat('d',64),'watermarks',jsonb_build_object(
      'googleMail',null,'googleCalendar',null,'atumChats',null,'conversation','warmup-event','memory',null),
      'sources',jsonb_build_array(jsonb_build_object('source','conversation','status','ok'))),
    'ownerEventWatermark',pg_temp.activity()->'lastOwnerEvent',
    'commit',jsonb_build_object('kind','cloud','queueSeq',p_seq,'expectedHomeGeneration',coalesce((
      select generation from atum_private.cloud_agent_home
      where agent_principal=current_setting('f.agent')::uuid),0)),
    'outcome','answered','disposition','offer','urgency','normal','findingHashes',p_finding,
    'outbox',jsonb_build_object('outboxId',p_outbox,'bodySha256',p_body)))
$$;

-- Finish the foreground fixture. Warm-up work never displaces an owner turn.
select atum.cloud_controller_invocation('16100000-0000-4000-8000-000000000001',jsonb_build_object(
  'operation','complete','executorId',current_setting('f.executor'),'protocol',3,'admission','automatic',
  'leaseToken',(select r->>'leaseToken' from fl),'roomId','!files:test','eventId','$files',
  'requestHash',repeat('a',64),'senderDevice','OWNER','invocationId',current_setting('f.invocation'),
  'outcome','answered','usage',jsonb_build_object('computeSeconds',1)));
select set_config('w.assistant',(select id::text from atum.assistants
  where owner_principal=current_setting('f.owner')::uuid and principal=current_setting('f.agent')::uuid),true);
select atum_private.canonical_room_record(current_setting('f.owner')::uuid,null,
  current_setting('f.agent')::uuid,'!warmup:test');
select set_config('w.owner_zone',(select name from pg_timezone_names
  where extract(hour from clock_timestamp() at time zone name)::integer between 10 and 18
  order by (name like 'Etc/%') desc,name limit 1),true);
select atum.owner_time_zone_report(current_setting('f.owner')::uuid,current_setting('w.owner_zone'));
update atum_private.agent_sweep_policy set mode='off',managed_call_ceiling_micro_protons=100,
  google_call_ceiling_micro_protons=200;
update atum.cloud_trial_offers set compute_seconds=1800 where version=161;
update ledger.cloud_trial_grants set compute_total=20000 where owner=current_setting('f.owner')::uuid;


select atum_private.agent_sweep_ensure_v11(current_setting('f.owner')::uuid,current_setting('w.assistant')::uuid);
update atum_private.agent_sweep_policy set mode='all';
select set_config('s.new_agent',gen_random_uuid()::text,true);
insert into atum.principals(id,kind) values(current_setting('s.new_agent')::uuid,'agent');
insert into atum.matrix_agents(owner,principal,issuer,mas_user,matrix_user,app_id)
  values(current_setting('f.owner')::uuid,current_setting('s.new_agent')::uuid,'https://sweep-new.test/',
    'sweep-new','@sweep-new:authority.test',null);
insert into atum.assistants(owner_principal,principal,identity_id,display_name,is_default)
  values(current_setting('f.owner')::uuid,current_setting('s.new_agent')::uuid,gen_random_uuid(),'Sweep New',false);
select ok((select enabled and settings_revision=1 from atum_private.agent_sweep_state
  where agent=current_setting('s.new_agent')::uuid),'new personal agents default enabled');
select is((select count(*) from atum_private.agent_routines where agent=current_setting('s.new_agent')::uuid),
  0::bigint,'built-in sweep creates no hidden agent routine');
select ok(not exists(select 1 from atum_private.agent_sweep_state s join atum.matrix_agents m
  on m.owner=s.owner and m.principal=s.agent where m.app_id is not null),
  'official/app service principals are excluded from personal sweep state');

-- Native Mac claim/dispatch/silent settlement: signed current-home authority, no cloud reserve.
-- The travel/cap scenario above deliberately switches to America/New_York. Restore
-- the fixture's dynamically selected daytime zone so this normal-offer proof is
-- independent of the UTC hour at which the native harness runs.
select atum.owner_time_zone_report(current_setting('f.owner')::uuid,current_setting('w.owner_zone'));
select atum.matrix_human_user_record(current_setting('f.owner')::uuid,'https://authority.test/',
  '01JDRVCMPNXQ7R8S9T0V2W3X4Y','@owner:authority.test');
select set_config('s.mac_executor','31600000-0000-4000-8000-0000000000a1',true);
select set_config('s.mac_device','31600000-0000-4000-8000-0000000000a2',true);
create temporary table mac_begin on commit drop as select atum.matrix_local_executor_begin(
  current_setting('f.owner')::uuid,current_setting('s.mac_executor')::uuid,'enroll',
  current_setting('s.new_agent')::uuid,'SWEEP-MAC') r;
select atum.matrix_executor_finish(current_setting('f.owner')::uuid,current_setting('s.mac_executor')::uuid,
  (select (r->>'operationId')::uuid from mac_begin),'SweepMac',clock_timestamp()+interval '30 minutes');
insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,
    identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,matrix_user_id,matrix_device_id,
    matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state,created_at)
select current_setting('s.mac_device')::uuid,current_setting('f.owner')::uuid,'Sweep Mac','26.6.2',
  decode(repeat('31',91),'hex'),atum_private.key_id(decode(repeat('31',91),'hex')),
  decode(repeat('32',91),'hex'),atum_private.key_id(decode(repeat('32',91),'hex')),
  '@owner:authority.test',r->>'deviceId','aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho',1,
  array['terminal'],array['test-controller'],'active',clock_timestamp() from mac_begin;
select is(atum.matrix_executor_lease(current_setting('f.owner')::uuid,jsonb_build_object('operation','acquire',
  'executorId',current_setting('s.mac_executor'),'protocol',2))->>'held','true','native Mac holds the answering lease');
select set_config('s.mac_home',atum.matrix_agent_home_read(current_setting('f.owner')::uuid,
  current_setting('s.new_agent')::uuid)->>'homeId',true);
select atum_private.canonical_room_record(current_setting('f.owner')::uuid,null,
  current_setting('s.new_agent')::uuid,'!sweep-mac:authority.test');
update atum_private.agent_sweep_state set next_due_at=clock_timestamp()-interval '1 second'
  where agent=current_setting('s.new_agent')::uuid;

create function pg_temp.native_meta(p_sequence bigint) returns jsonb language sql as $$
  select jsonb_build_object('requestId',gen_random_uuid(),'commandId',gen_random_uuid(),'signer','mac_executor',
    'signerKeyId',(select key_id from atum_private.agent_home_mac_executor_keys
      where device_service_id=current_setting('s.mac_device')::uuid and status='active'),
    'deviceServiceId',current_setting('s.mac_device'),'sequence',p_sequence,
    'issuedAt',floor(extract(epoch from clock_timestamp()-interval '1 second')*1000)::bigint,
    'expiresAt',floor(extract(epoch from clock_timestamp()+interval '1 minute')*1000)::bigint,
    'nonce',lpad(p_sequence::text,43,'N'),'signature',repeat('S',86))
$$;
create function pg_temp.native_home() returns jsonb language sql as $$
  select jsonb_build_object('ownerUserId','@owner:authority.test','agentPrincipal',current_setting('s.new_agent'),
    'homeId',current_setting('s.mac_home'),'homeEpoch',p.home_epoch,'executorTerm',e.executor_term,
    'leaseId',e.lease_id,'leaseExpiresAtPlatform',floor(extract(epoch from e.lease_expires)*1000)::bigint)
  from atum_private.agent_home_placements p cross join lateral
    atum_private.agent_home_current_executor(current_setting('f.owner')::uuid,current_setting('s.new_agent')::uuid) e
  where p.home_id=current_setting('s.mac_home')::uuid
$$;
create function pg_temp.native_fence(p_occurrence uuid) returns jsonb language sql as $$
  select pg_temp.native_home()||jsonb_build_object('operation',jsonb_build_object('kind','job','id',p_occurrence))
$$;
create function pg_temp.native_call(p_envelope jsonb) returns jsonb language sql as $$
  select atum.matrix_agent_sweep_executor(current_setting('f.owner')::uuid,
    (select id from atum.assistants where principal=current_setting('s.new_agent')::uuid),p_envelope,
    p_envelope->'meta'->>'signerKeyId',true)
$$;
create function pg_temp.native_stage(p_occurrence uuid,p_outbox uuid,p_body text,p_payload text,p_sequence bigint)
returns jsonb language sql as $$
  with meta as (select pg_temp.native_meta(p_sequence) m)
  select atum.agent_home_publication_enqueue(current_setting('f.owner')::uuid,
    current_setting('s.new_agent')::uuid,jsonb_build_object(
      'fence',pg_temp.native_fence(p_occurrence),
      'expectedPlacementRevision',(select placement_revision from atum_private.agent_home_placements
        where home_id=current_setting('s.mac_home')::uuid),
      'moveSerializationRevision',(select placement_revision from atum_private.agent_home_placements
        where home_id=current_setting('s.mac_home')::uuid),
      'outboxId',p_outbox,'roomId','!sweep-mac:authority.test',
      'transactionId','native-sweep-'||p_outbox::text,'payloadSha256',p_body,
      'replay',jsonb_build_object('commandId',m->>'commandId','sequence',(m->>'sequence')::bigint,
        'issuedAt',(m->>'issuedAt')::bigint,'expiresAt',(m->>'expiresAt')::bigint,'nonce',m->>'nonce')),
    m->>'signerKeyId',true,'m.room.message',p_payload,0,1) from meta
$$;


create or replace function pg_temp.native_call(p_envelope jsonb) returns jsonb language plpgsql as $$
begin
 if p_envelope->'request'->>'profile'='atum.agent-sweep/2' then
   return atum.matrix_agent_sweep_executor_v2(current_setting('f.owner')::uuid,
     (select id from atum.assistants where principal=current_setting('s.new_agent')::uuid),p_envelope,
     p_envelope->'meta'->>'signerKeyId',true,jsonb_build_object('profile','atum.agent-sources/1',
       'snapshotRevision',42,'snapshotDigest',repeat('a',64),'sources','[]'::jsonb),
     (atum.agent_source_gates_read(current_setting('f.owner')::uuid,current_setting('s.new_agent')::uuid)->>'revision')::bigint);
 end if;
 return atum.matrix_agent_sweep_executor(current_setting('f.owner')::uuid,
     (select id from atum.assistants where principal=current_setting('s.new_agent')::uuid),p_envelope,
     p_envelope->'meta'->>'signerKeyId',true);
end $$;
create function pg_temp.native_boundary(scenario text, profile text default 'atum.agent-sweep/1.1') returns text language plpgsql as $$
declare c jsonb; d jsonb; occ uuid;
begin
 update atum_private.agent_sweep_state set warmup_anchor_at=clock_timestamp()-interval '47 hours 59 minutes',
   warmup_next_index=1,warmup_next_due_at=clock_timestamp()-interval '1 second',
   next_due_at=clock_timestamp()+interval '2 hours',checks_used=0,models_used=0
   where agent=current_setting('s.new_agent')::uuid;
 c:=pg_temp.native_call(jsonb_build_object('meta',pg_temp.native_meta(2001),'home',pg_temp.native_home(),
   'request',jsonb_build_object('profile',profile,'operation','claim','requestId',gen_random_uuid(),
     'leaseToken',pg_temp.native_home()->>'leaseId','activity',pg_temp.activity())));
 if c->>'occurrenceKind' is distinct from 'warmup_nudge' then return 'claim:'||c;end if;
 occ:=(c->>'occurrenceId')::uuid;
 if scenario='dispatch_after' then
   update atum_private.agent_sweep_state set warmup_anchor_at=clock_timestamp()-interval '48 hours 1 second'
     where agent=current_setting('s.new_agent')::uuid;
 elsif scenario='cap' then
   update atum_private.agent_sweep_state set models_used=16 where agent=current_setting('s.new_agent')::uuid;
 end if;
 d:=pg_temp.native_call(jsonb_build_object('meta',pg_temp.native_meta(2002),'fence',pg_temp.native_fence(occ),
   'request',jsonb_build_object('profile',profile,'operation','dispatch','occurrenceId',occ,
     'leaseToken',pg_temp.native_home()->>'leaseId','activity',pg_temp.activity())));
 if scenario='dispatch_after' then return d->>'reason';end if;
 if scenario='cap' then return d->>'reason'||':'||(select skip_reason from atum_private.cloud_occurrences where id=occ);end if;
 if d->>'decision' is distinct from 'dispatched' then return 'dispatch:'||d;end if;
 if scenario='deadline' then return (select case when a.expires_at<=s.warmup_anchor_at+interval '48 hours'
   then 'clamped' else 'late' end from atum_private.agent_sweep_native_authorizations a
   join atum_private.agent_sweep_state s on s.agent=a.agent where a.occurrence=occ);end if;
 update atum_private.agent_sweep_state set warmup_anchor_at=clock_timestamp()-interval '48 hours 1 second',
   warmup_next_index=5,warmup_next_due_at=null where agent=current_setting('s.new_agent')::uuid;
 update atum_private.cloud_occurrences set expires_at=clock_timestamp()-interval '1 second' where id=occ;
 perform atum_private.agent_sweep_recover_expired(current_setting('s.new_agent')::uuid);
 return (select case when active_occurrence is null and warmup_next_index=5 and warmup_next_due_at is null
   and checks_held=0 and models_held=0 and model_micro_protons_held=0 and not exists(
     select 1 from atum_private.agent_sweep_native_authorizations where occurrence=occ) then 'recovered' else 'stranded' end
   from atum_private.agent_sweep_state where agent=current_setting('s.new_agent')::uuid);
exception when others then return sqlstate||':'||sqlerrm;
end $$;
savepoint boundary;
select pg_temp.native_boundary('dispatch_after') as result \gset
rollback to boundary;
select is(:'result'::text,'stale_lease','0434 mac dispatch_after');
savepoint boundary;
select pg_temp.native_boundary('deadline') as result \gset
rollback to boundary;
select is(:'result'::text,'clamped','0434 mac deadline');
savepoint boundary;
select pg_temp.native_boundary('expiry') as result \gset
rollback to boundary;
select is(:'result'::text,'recovered','0434 mac expiry');
savepoint boundary;
select pg_temp.native_boundary('cap') as result \gset
rollback to boundary;
select is(:'result'::text,'cap_exhausted:cap_exhausted','0434 mac cap');
savepoint boundary;
select pg_temp.native_boundary('dispatch_after','atum.agent-sweep/2') as result \gset
rollback to boundary;
select is(:'result'::text,'stale_lease','0434 mac v2 dispatch_after');
savepoint boundary;
select pg_temp.native_boundary('deadline','atum.agent-sweep/2') as result \gset
rollback to boundary;
select is(:'result'::text,'clamped','0434 mac v2 deadline');
savepoint boundary;
select pg_temp.native_boundary('expiry','atum.agent-sweep/2') as result \gset
rollback to boundary;
select is(:'result'::text,'recovered','0434 mac v2 expiry');
savepoint boundary;
select pg_temp.native_boundary('cap','atum.agent-sweep/2') as result \gset
rollback to boundary;
select is(:'result'::text,'cap_exhausted:cap_exhausted','0434 mac v2 cap');
select * from finish();
rollback;
