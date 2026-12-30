begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(20);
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
-- Use the negotiated route for v2 rather than manufacturing a v2 receipt.
create function pg_temp.versioned_sweep(req jsonb) returns jsonb language sql as $$
 select case when req->>'profile'='atum.agent-sweep/2' then
   atum.cloud_controller_agent_sweep_v2('16100000-0000-4000-8000-000000000001',repeat('c',64),
     current_setting('f.executor')::uuid,req,jsonb_build_object('profile','atum.agent-sources/1',
       'snapshotRevision',42,'snapshotDigest',repeat('a',64),'sources','[]'::jsonb),
     (atum.agent_source_gates_read(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid)->>'revision')::bigint)
 else pg_temp.sweep(req) end
$$;
create function pg_temp.boundary(scenario text, version text default 'v11') returns text language plpgsql as $$
declare c jsonb; d jsonb; t jsonb; ob uuid:=gen_random_uuid(); occ uuid; result text; profile text;
begin
 profile:=case when version='v2' then 'atum.agent-sweep/2' else 'atum.agent-sweep/1.1' end;
 update atum_private.agent_sweep_state set active_occurrence=null,
   warmup_anchor_at=clock_timestamp()-interval '47 hours 59 minutes',warmup_next_index=1,
   warmup_release_count=0,warmup_next_due_at=clock_timestamp()-interval '1 second',
   next_due_at=clock_timestamp()+interval '2 hours',checks_used=0,checks_held=0,models_used=0,models_held=0,
   model_micro_protons_used=0,model_micro_protons_held=0
   where agent=current_setting('f.agent')::uuid;
 c:=pg_temp.versioned_sweep(jsonb_build_object('profile',profile,'operation','claim','requestId',gen_random_uuid(),
   'leaseToken',(select r->>'leaseToken' from fl),'activity',pg_temp.activity()));
 if c->>'occurrenceKind' is distinct from 'warmup_nudge' then return 'claim:'||c; end if;
 occ:=(c->>'occurrenceId')::uuid;
 t:=pg_temp.take_work();
 if scenario='dispatch_after' then
   update atum_private.agent_sweep_state set warmup_anchor_at=clock_timestamp()-interval '48 hours 1 second'
     where agent=current_setting('f.agent')::uuid;
 elsif scenario in ('cap','daily_cap') then
   if scenario='cap' then
     update atum_private.agent_sweep_state set models_used=16 where agent=current_setting('f.agent')::uuid;
   else
     insert into atum_private.matrix_model_destination_state(owner,agent,revision,daily_protons)
       values(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,1,1)
       on conflict(owner,agent) do update set daily_protons=1;
     insert into atum.cloud_admission_model_calls(reservation,request_key,alias,ceiling_micro_protons,charged_micro_protons)
       select id,'boundary-cap','nguyet-thuc',1000000,1000000 from atum.cloud_admission_reservations
       where agent=current_setting('f.agent')::uuid limit 1;
   end if;
 end if;
 if scenario<>'claimed_expiry' then
   d:=pg_temp.versioned_sweep(jsonb_build_object('profile',profile,'operation','dispatch','occurrenceId',occ,
     'leaseToken',(select r->>'leaseToken' from fl),'activity',pg_temp.activity()));
   if scenario='dispatch_after' then
     if d->>'decision'='dispatched' then return 'admitted_after_cutoff';end if;
     return (select case when active_occurrence is null and warmup_next_index=5 and warmup_next_due_at is null
       then 'closed' else 'stranded' end from atum_private.agent_sweep_state where agent=current_setting('f.agent')::uuid);
   elsif scenario in ('cap','daily_cap') then
     return d->>'reason'||':'||(select skip_reason as result from atum_private.cloud_occurrences where id=occ);
   end if;
   if d->>'decision'<>'dispatched' then return 'dispatch:'||d;end if;
   if scenario='deadline' then
     return (select case when expires_at<=s.warmup_anchor_at+interval '48 hours' then 'clamped' else 'late' end
       from atum_private.cloud_occurrences o join atum_private.agent_sweep_state s on s.agent=o.agent where o.id=occ);
   end if;
 end if;
 if scenario in ('settle_after','publication_after') then
   perform pg_temp.stage_offer(occ,(t#>>'{item,seq}')::bigint,ob,repeat('a',64));
   if scenario='publication_after' then
     c:=pg_temp.settle_offer(occ,(t#>>'{item,seq}')::bigint,ob,repeat('a',64),'[]'::jsonb,repeat('b',64));
     if c->>'disposition'<>'offer' then return 'settle:'||c;end if;
   end if;
 end if;
 update atum_private.agent_sweep_state set warmup_anchor_at=clock_timestamp()-interval '48 hours 1 second',
   next_due_at=clock_timestamp()-interval '1 second' where agent=current_setting('f.agent')::uuid;
 if scenario not in ('settle_after','publication_after') then
   update atum_private.cloud_occurrences set expires_at=clock_timestamp()-interval '1 second' where id=occ;
 end if;
 if scenario='settle_after' then
   perform pg_temp.settle_offer(occ,(t#>>'{item,seq}')::bigint,ob,repeat('a',64),'[]'::jsonb,repeat('b',64));
   return 'settled_after_cutoff';
 elsif scenario='publication_after' then
   perform atum_private.agent_sweep_expire_pending();
   return (select case when sweep_terminal_disposition='silent' and not exists(
     select 1 from atum_private.cloud_agent_outbox where outbox_id=ob) then 'suppressed' else 'queued' end
     from atum_private.cloud_occurrences where id=occ);
 end if;
 if scenario='setting_expiry' then
   update atum_private.agent_sweep_state set enabled=false where agent=current_setting('f.agent')::uuid;
   update atum_private.agent_sweep_state set enabled=true where agent=current_setting('f.agent')::uuid;
 end if;
 c:=pg_temp.claim('atum.agent-sweep/1.1',gen_random_uuid());
 if c->>'occurrenceKind' is distinct from 'followup_sweep' then return 'normal:'||c;end if;
 return (select case when checks_held=0 and models_held=0 and model_micro_protons_held=0
   and warmup_next_index=5 and warmup_next_due_at is null then 'recovered' else 'holds' end
   from atum_private.agent_sweep_state where agent=current_setting('f.agent')::uuid);
exception when others then return sqlstate||':'||sqlerrm;
end $$;
savepoint boundary;
select pg_temp.boundary('claimed_expiry','v11') as result \gset
rollback to boundary;
select is(:'result'::text,'recovered','0434 v11 claimed_expiry');
savepoint boundary;
select pg_temp.boundary('expiry','v11') as result \gset
rollback to boundary;
select is(:'result'::text,'recovered','0434 v11 expiry');
savepoint boundary;
select pg_temp.boundary('dispatch_after','v11') as result \gset
rollback to boundary;
select is(:'result'::text,'closed','0434 v11 dispatch_after');
savepoint boundary;
select pg_temp.boundary('deadline','v11') as result \gset
rollback to boundary;
select is(:'result'::text,'clamped','0434 v11 deadline');
savepoint boundary;
select pg_temp.boundary('cap','v11') as result \gset
rollback to boundary;
select is(:'result'::text,'cap_exhausted:cap_exhausted','0434 v11 cap');
savepoint boundary;
select pg_temp.boundary('claimed_expiry','v2') as result \gset
rollback to boundary;
select is(:'result'::text,'recovered','0434 v2 claimed_expiry');
savepoint boundary;
select pg_temp.boundary('expiry','v2') as result \gset
rollback to boundary;
select is(:'result'::text,'recovered','0434 v2 expiry');
savepoint boundary;
select pg_temp.boundary('dispatch_after','v2') as result \gset
rollback to boundary;
select is(:'result'::text,'closed','0434 v2 dispatch_after');
savepoint boundary;
select pg_temp.boundary('deadline','v2') as result \gset
rollback to boundary;
select is(:'result'::text,'clamped','0434 v2 deadline');
savepoint boundary;
select pg_temp.boundary('cap','v2') as result \gset
rollback to boundary;
select is(:'result'::text,'cap_exhausted:cap_exhausted','0434 v2 cap');
savepoint boundary;
select pg_temp.boundary('daily_cap','v11') as result \gset
rollback to boundary;
select is(:'result'::text,'cap_exhausted:cap_exhausted','0434 v11 daily_cap');
savepoint boundary;
select pg_temp.boundary('setting_expiry','v11') as result \gset
rollback to boundary;
select is(:'result'::text,'recovered','0434 v11 setting_expiry');
savepoint boundary;
select pg_temp.boundary('daily_cap','v2') as result \gset
rollback to boundary;
select is(:'result'::text,'cap_exhausted:cap_exhausted','0434 v2 daily_cap');
savepoint boundary;
select pg_temp.boundary('setting_expiry','v2') as result \gset
rollback to boundary;
select is(:'result'::text,'recovered','0434 v2 setting_expiry');
savepoint boundary;
select pg_temp.boundary('settle_after','v11') as result \gset
rollback to boundary;
select is(:'result'::text,'P0001:matrix_denied','0434 settle_after');
savepoint boundary;
select pg_temp.boundary('publication_after','v11') as result \gset
rollback to boundary;
select is(:'result'::text,'suppressed','0434 publication_after');
savepoint boundary;
update atum_private.agent_sweep_state set warmup_anchor_at=clock_timestamp()-interval '6 minutes',warmup_next_index=5,
 warmup_next_due_at=null,
 next_due_at=clock_timestamp()-interval '1 second' where agent=current_setting('f.agent')::uuid;
create temporary table refusal as select pg_temp.claim('atum.agent-sweep/1.1',gen_random_uuid()) r;
select atum_private.agent_sweep_cancel_claim_v11((r->>'occurrenceId')::uuid,'cap_exhausted',clock_timestamp()+interval '2 hours') from refusal;
select skip_reason as result from atum_private.cloud_occurrences where id=(select (r->>'occurrenceId')::uuid from refusal) \gset
rollback to boundary;
select is(:'result'::text,'cap_exhausted','0434 followup_sweep cap_exhausted preserves cap cause');
savepoint boundary;
update atum_private.agent_sweep_state set warmup_anchor_at=clock_timestamp()-interval '6 minutes',warmup_next_index=5,
 warmup_next_due_at=null,
 next_due_at=clock_timestamp()-interval '1 second' where agent=current_setting('f.agent')::uuid;
create temporary table refusal as select pg_temp.claim('atum.agent-sweep/1.1',gen_random_uuid()) r;
select atum_private.agent_sweep_cancel_claim_v11((r->>'occurrenceId')::uuid,'daily_cap_exhausted',clock_timestamp()+interval '2 hours') from refusal;
select skip_reason as result from atum_private.cloud_occurrences where id=(select (r->>'occurrenceId')::uuid from refusal) \gset
rollback to boundary;
select is(:'result'::text,'cap_exhausted','0434 followup_sweep daily_cap_exhausted preserves cap cause');
savepoint boundary;
update atum_private.agent_sweep_state set warmup_anchor_at=clock_timestamp()-interval '6 minutes',warmup_next_index=1,
 warmup_next_due_at=clock_timestamp()-interval '1 second',
 next_due_at=clock_timestamp()+interval '2 hours' where agent=current_setting('f.agent')::uuid;
create temporary table refusal as select pg_temp.claim('atum.agent-sweep/1.1',gen_random_uuid()) r;
select atum_private.agent_sweep_cancel_claim_v11((r->>'occurrenceId')::uuid,'cap_exhausted',clock_timestamp()+interval '2 hours') from refusal;
select skip_reason as result from atum_private.cloud_occurrences where id=(select (r->>'occurrenceId')::uuid from refusal) \gset
rollback to boundary;
select is(:'result'::text,'cap_exhausted','0434 warmup_nudge cap_exhausted preserves cap cause');
savepoint boundary;
update atum_private.agent_sweep_state set warmup_anchor_at=clock_timestamp()-interval '6 minutes',warmup_next_index=1,
 warmup_next_due_at=clock_timestamp()-interval '1 second',
 next_due_at=clock_timestamp()+interval '2 hours' where agent=current_setting('f.agent')::uuid;
create temporary table refusal as select pg_temp.claim('atum.agent-sweep/1.1',gen_random_uuid()) r;
select atum_private.agent_sweep_cancel_claim_v11((r->>'occurrenceId')::uuid,'daily_cap_exhausted',clock_timestamp()+interval '2 hours') from refusal;
select skip_reason as result from atum_private.cloud_occurrences where id=(select (r->>'occurrenceId')::uuid from refusal) \gset
rollback to boundary;
select is(:'result'::text,'cap_exhausted','0434 warmup_nudge daily_cap_exhausted preserves cap cause');
select * from finish();
rollback;
