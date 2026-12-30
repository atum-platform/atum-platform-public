-- OPT-IN DISPOSABLE DATABASE PROTOTYPE, not a production migration or wire API.
-- Extend the existing roster, registry, addressed lease and managed ledger.
do $$ begin
 if current_setting('atum.proof_database',true) is distinct from 'disposable' then
  raise exception 'shared_proof_requires_disposable_database'; end if;
end $$;
alter type atum.participant_type add value if not exists 'assistant';
alter table atum.conversations add column shared_proof boolean not null default false;
alter table atum.assistants add column shared_device_id uuid references atum.device_installations(id),
 add column shared_model_alias text references atum.owner_managed_model_aliases(access_alias),
 add column shared_persona text;
alter table atum.conversation_participants add column assistant_id uuid references atum.assistants(id);
alter table atum.conversation_participants drop constraint conversation_participants_check,
 drop constraint conversation_participants_conversation_id_user_id_specialis_key,
 add constraint participant_identity check (
  (participant_type='user' and user_id is not null and specialist is null and assistant_id is null) or
  (participant_type='specialist' and user_id is null and specialist is not null and assistant_id is null) or
  (participant_type='assistant' and user_id is null and specialist is null and assistant_id is not null)),
 add unique nulls not distinct(conversation_id,user_id,specialist,assistant_id);
alter table atum.addressed_turn_jobs drop constraint addressed_turn_jobs_context_policy_check,
 add constraint addressed_turn_jobs_context_policy_check check(context_policy in ('addressed_only','shared_group')),
 add column execution_venue text not null default 'hosted' check(execution_venue in ('hosted','owner_device','shared_app')),
 add column execution_binding jsonb,
 add column shared_context_digest text,
 add column shared_reservation_id uuid references atum.owner_managed_reservations(id),
 add column shared_attempt_id uuid references atum.owner_managed_provider_attempts(id),
 add column shared_credential_id uuid references atum.device_credentials(id);
create unique index addressed_shared_reservation on atum.addressed_turn_jobs(shared_reservation_id) where shared_reservation_id is not null;
-- Keep group origin on the existing financial record after a source/job cascade.
-- Deliberately not a cascading FK: this is retained billing provenance, not a job.
alter table atum.owner_managed_reservations add column shared_job_id uuid;
create unique index reservation_shared_job on atum.owner_managed_reservations(shared_job_id) where shared_job_id is not null;

-- Preserve legacy DM/app upserts with the extended participant identity key.
do $$ declare definition text; begin
 definition:=pg_get_functiondef('atum.ensure_specialist_conversation(uuid,text,text)'::regprocedure);
 definition:=replace(definition,'on conflict (conversation_id, user_id, specialist)',
  'on conflict (conversation_id, user_id, specialist, assistant_id)');
 if definition not like '%specialist, assistant_id) do nothing%' then raise exception 'participant_upsert_anchor_missing'; end if;
 execute definition;
 definition:=pg_get_functiondef('atum.enforce_group_participant_shape()'::regprocedure);
 definition:=replace(definition,'new.user_id, new.specialist)', 'new.user_id, new.specialist, new.assistant_id)');
 definition:=replace(definition,'old.user_id, old.specialist)', 'old.user_id, old.specialist, old.assistant_id)');
 if definition not like '%new.assistant_id%' then raise exception 'participant_identity_anchor_missing'; end if;
 execute definition;
end $$;

-- Fixture service admission uses the existing owner check, lock and event ledger.
-- This is not a public membership API or a user-persona publication workflow.
create function atum_private.proof_add_assistant(actor uuid,room_id uuid,target uuid) returns boolean
language plpgsql security definer set search_path='' as $$
declare a atum.assistants%rowtype; member_id uuid;
begin
 perform atum.lock_group_conversation(room_id);
 if not exists(select 1 from atum.conversations where id=room_id and user_id=actor and shared_proof and retired_at is null)
  or not exists(select 1 from atum.conversation_participants where conversation_id=room_id and user_id=actor and role='owner' and left_at is null)
  then raise exception 'admission_denied' using errcode='42501'; end if;
 select * into a from atum.assistants where id=target and owner_user_id=actor and status='active';
 if a.id is null then raise exception 'agent_not_owned' using errcode='42501'; end if;
 insert into atum.conversation_participants(conversation_id,participant_type,assistant_id,display_name)
 values(room_id,'assistant',a.id,a.display_name)
 on conflict(conversation_id,user_id,specialist,assistant_id) do update set left_at=null
 where atum.conversation_participants.left_at is not null returning id into member_id;
 if member_id is null then return false; end if;
 insert into atum.conversation_membership_events(conversation_id,actor_user_id,kind,identity_snapshot)
 values(room_id,actor,'member_added',jsonb_build_object('kind','assistant','id',a.id,'display_name',a.display_name,'owner_id',actor));
 return true;
end $$;

create function atum_private.proof_room_immutable() returns trigger language plpgsql set search_path='' as $$
begin
 if old.shared_proof is distinct from new.shared_proof and (old.shared_proof or exists(select 1 from atum.messages where conversation_id=new.id)) then
  raise exception 'shared_audience_immutable' using errcode='42501'; end if;
 return new;
end $$;
create trigger shared_proof_immutable before update of shared_proof on atum.conversations
 for each row execute function atum_private.proof_room_immutable();

-- Authority is stamped from registry + room rows during the existing enqueue.
-- Renderer/model supplied venue, persona, account and reservation cannot override it.
create function atum_private.proof_stamp_execution() returns trigger language plpgsql security definer set search_path='' as $$
declare a atum.assistants%rowtype; room atum.conversations%rowtype; member_epoch bigint;
begin
 if tg_op='UPDATE' then
  if (new.execution_binding,new.execution_venue,new.context_policy) is distinct from (old.execution_binding,old.execution_venue,old.context_policy) then
   raise exception 'execution_binding_immutable' using errcode='42501'; end if;
  return new;
 end if;
 select * into room from atum.conversations where id=new.conversation_id;
 new.execution_venue:='hosted'; new.execution_binding:=null;
 if not room.shared_proof then return new; end if;
 new.context_policy:='shared_group';
 if new.target_type='assistant' then
  select * into a from atum.assistants where id=new.assistant_id and owner_user_id=new.user_id and status='active';
  select membership_epoch into member_epoch from atum.conversation_participants where conversation_id=new.conversation_id
   and participant_type='assistant' and assistant_id=a.id and left_at is null;
  if a.id is null or a.identity_id is null or a.shared_device_id is null or a.shared_model_alias is null
   or char_length(coalesce(a.shared_persona,'')) not between 1 and 4000 or member_epoch is null then
   new.execution_venue:='owner_device'; new.status:='dead_lettered'; new.last_error_code:='agent_not_bound'; return new; end if;
  if not exists(select 1 from atum.device_installations where id=a.shared_device_id and user_id=new.user_id and state in ('paired','online')) then
   new.execution_venue:='owner_device'; new.status:='dead_lettered'; new.last_error_code:='agent_not_bound'; return new; end if;
  new.execution_venue:='owner_device';
  new.execution_binding:=jsonb_build_object('owner',new.user_id,'payer',new.user_id,'assistant',a.id,
   'profile_identity',a.identity_id,'device',a.shared_device_id,'model_alias',a.shared_model_alias,
   'persona',a.shared_persona,'revision',a.lifecycle_revision,'membership_epoch',member_epoch,'group_revision',room.group_revision);
  if not exists(select 1 from atum.device_presence where installation_id=a.shared_device_id and expires_at>clock_timestamp() and presence in ('online','running')) then
   new.status:='dead_lettered'; new.last_error_code:='agent_offline'; end if;
 else
  new.execution_venue:='shared_app';
  new.execution_binding:=jsonb_build_object('requester',new.user_id,'app',new.specialist_id,
   'installation',new.invocation_installation_id,'link_epoch',new.invocation_link_epoch,'group_revision',room.group_revision);
 end if;
 return new;
end $$;
create trigger shared_proof_stamp before insert or update on atum.addressed_turn_jobs
 for each row execute function atum_private.proof_stamp_execution();

-- Reuse existing revocation checks, with additional immutable shared authority.
-- This wrapper retains the old implementation as a helper, not another ledger.
alter function atum_private.addressed_job_revocation_reason(atum.addressed_turn_jobs) rename to addressed_job_revocation_reason_legacy;
create function atum_private.addressed_job_revocation_reason(job atum.addressed_turn_jobs)
returns text language plpgsql stable security definer set search_path='' as $$
declare checked atum.addressed_turn_jobs%rowtype:=job; a atum.assistants%rowtype; reason text;
begin
 if job.context_policy='shared_group' then
  if job.shared_credential_id is not null and not exists(select 1 from atum.device_credentials where id=job.shared_credential_id and state='active' and expires_at>clock_timestamp()) then return 'credential_revoked'; end if;
  checked.context_policy:='addressed_only';
  if not exists(select 1 from atum.conversations where id=job.conversation_id and shared_proof
   and group_revision=(job.execution_binding->>'group_revision')::bigint) then return 'audience_changed'; end if;
  if job.target_type='assistant' then
   select * into a from atum.assistants where id=job.assistant_id;
   if a.owner_user_id is distinct from job.user_id or a.identity_id::text is distinct from job.execution_binding->>'profile_identity'
    or a.shared_device_id::text is distinct from job.execution_binding->>'device'
    or a.shared_model_alias is distinct from job.execution_binding->>'model_alias'
    or a.shared_persona is distinct from job.execution_binding->>'persona'
    or a.lifecycle_revision::text is distinct from job.execution_binding->>'revision'
    or a.status is distinct from 'active' then return 'agent_binding_changed'; end if;
   if not exists(select 1 from atum.conversation_participants where conversation_id=job.conversation_id
    and participant_type='assistant' and assistant_id=a.id and left_at is null
    and membership_epoch=(job.execution_binding->>'membership_epoch')::bigint) then return 'agent_removed'; end if;
   if not exists(select 1 from atum.device_installations where id=a.shared_device_id and user_id=job.user_id and state in ('paired','online')) then return 'device_revoked'; end if;
  end if;
 end if;
 reason:=atum_private.addressed_job_revocation_reason_legacy(checked);
 return reason;
end $$;

-- One lease engine. Legacy public RPC signatures keep selecting only hosted
-- rows. The private overload has explicit arity; there is no PostgREST overload.
do $$ declare definition text; begin
 definition:=pg_get_functiondef('atum_private.claim_addressed_jobs(uuid,boolean,integer,integer)'::regprocedure);
 definition:=replace(definition,'lease_seconds integer)','lease_seconds integer, venue text, device uuid)');
 definition:=replace(definition,'where (case when room_specialists',
  'where j.execution_venue=venue and (device is null or j.execution_binding->>''device''=device::text) and (case when room_specialists');
 -- Shared first attempts are immediate. Only retries have an intentional delay;
 -- a backwards clock step after enqueue must not defer the initial claim.
 if definition not like '%if job.next_attempt_at>now() then continue; end if;%'
  or definition not like '%order by j.next_attempt_at,j.created_at,j.id limit 64%' then
  raise exception 'claim_schedule_anchor_missing'; end if;
 definition:=replace(definition,'if job.next_attempt_at>now() then continue; end if;',
  'if job.context_policy=''shared_group'' then
    if job.attempts>0 and job.next_attempt_at>clock_timestamp() then continue; end if;
   elsif job.next_attempt_at>now() then continue; end if;');
 definition:=replace(definition,'order by j.next_attempt_at,j.created_at,j.id limit 64',
  'and (j.context_policy<>''shared_group'' or j.attempts=0 or j.next_attempt_at<=clock_timestamp())
   order by case when j.context_policy=''shared_group'' and j.attempts=0
    then least(j.next_attempt_at,clock_timestamp()) else j.next_attempt_at end,j.created_at,j.id limit 64');
 if definition not like '%j.execution_venue=venue%' then raise exception 'claim_patch_anchor_missing'; end if;
 execute definition;
end $$;
create or replace function atum_private.claim_addressed_jobs(actor uuid,room_specialists boolean,batch_size integer,lease_seconds integer)
returns setof atum.addressed_turn_jobs language sql security definer set search_path='' as $$
 select * from atum_private.claim_addressed_jobs(actor,room_specialists,batch_size,lease_seconds,'hosted',null);
$$;

-- Legacy hosted preflight must never accept a shared job even with a forged lease.
do $$ declare definition text; begin
 definition:=pg_get_functiondef('atum.preflight_addressed_turn_job(uuid,uuid)'::regprocedure);
 definition:=replace(definition,'if job.id is null or job.status', 'if job.execution_venue<>''hosted'' or job.id is null or job.status');
 if definition not like '%job.execution_venue<>''hosted''%' then raise exception 'preflight_patch_anchor_missing'; end if;
 execute definition;
end $$;

-- The legacy publisher cannot bypass the owned job's managed settlement.
do $$ declare definition text; begin
 definition:=pg_get_functiondef('atum.persist_addressed_turn_reply(uuid,uuid,uuid,text)'::regprocedure);
 definition:=replace(definition,'if job.id is null then return null; end if;',
  'if job.id is null then return null; end if;
  if job.context_policy=''shared_group'' and (job.shared_context_digest is null or encode(extensions.digest(atum_private.proof_context(job)::text,''sha256''),''hex'') is distinct from job.shared_context_digest) then return null; end if;
  if job.execution_venue=''owner_device'' and not exists(select 1 from atum.owner_managed_reservations r join atum.owner_managed_provider_attempts a on a.reservation_id=r.id where r.id=job.shared_reservation_id and a.id=job.shared_attempt_id and r.status=''settled'' and a.status=''completed'') then return null; end if;');
 if definition not like '%r.id=job.shared_reservation_id%' then raise exception 'publisher_patch_anchor_missing'; end if;
 execute definition;
end $$;

create function atum_private.proof_device(actor uuid,credential bytea) returns uuid
language plpgsql stable security definer set search_path='' as $$
declare device uuid;
begin
 device:=atum.resolve_device_installation(credential,'shared_group',array[actor]);
 if device is null or not exists(select 1 from atum.device_credentials where credential_digest=credential and state='active' and expires_at>clock_timestamp()) then raise exception 'device_unauthorized' using errcode='42501'; end if;
 if not exists(select 1 from atum.device_presence where installation_id=device and expires_at>clock_timestamp()
  and presence in ('online','running')) then raise exception 'agent_offline' using errcode='55000'; end if;
 return device;
end $$;
create function atum_private.proof_claim(actor uuid,credential bytea) returns setof atum.addressed_turn_jobs
language sql security definer set search_path='' as $$
 select * from atum_private.claim_addressed_jobs(actor,false,1,300,'owner_device',atum_private.proof_device(actor,credential));
$$;

-- Canonical room source only; nothing reads an advisor's private session/store.
\ir shared-history.sql

create function atum_private.proof_context(job atum.addressed_turn_jobs) returns jsonb
language plpgsql stable security definer set search_path='' as $$
declare messages jsonb; n integer; result jsonb; text_value text; source_order bigint;
begin
 select shared_order into source_order from atum.messages
  where id=job.source_message_id and conversation_id=job.conversation_id;
 if source_order is null then return jsonb_build_object('context_error','shared_history_unavailable'); end if;
 select count(*) into n from (select 1 from atum.messages m
  where m.conversation_id=job.conversation_id and m.shared_order<=source_order and m.recalled_at is null limit 13) visible;
 select coalesce(jsonb_agg(jsonb_build_object('id',id,'version',version,'speaker',jsonb_build_object('kind',sender_type,'id',speaker_id,'display_name',left(speaker_name,120)),'text',content) order by shared_order),'[]')
 into messages from (select m.*,
   case when job.execution_venue='shared_app' then 'sp_'||encode(extensions.digest(
    job.app_id::text||':'||coalesce((select p.id::text from atum.conversation_participants p
     where p.conversation_id=job.conversation_id and
      (p.user_id::text=m.sender_id or p.assistant_id::text=m.sender_id or p.specialist=m.sender_id)
     order by p.id limit 1),m.id::text),'sha256'),'hex') else m.sender_id end as speaker_id,
   case m.sender_type::text
   when 'user' then (select display_name from atum.handles where user_id::text=m.sender_id)
   when 'assistant' then (select display_name from atum.assistants where id::text=m.sender_id)
   when 'specialist' then (select display_name from atum.apps where slug=m.sender_id)
   end as speaker_name
  from atum.messages m
  where m.conversation_id=job.conversation_id and m.shared_order<=source_order and m.recalled_at is null
  order by m.shared_order desc limit 12) bounded;
 result:=jsonb_build_object('conversation_id',job.conversation_id,'messages',messages,'watermark',job.source_message_id,'truncated',n>12,'source_clipped',false,'context_mode','shared_group');
 -- Keep the newest usable context; fence checks must never roll settlement
 -- back merely because the latest legal message exceeds the context budget.
 while char_length(result::text)>6000 loop
  result:=jsonb_set(result,'{truncated}','true');
  if jsonb_array_length(result->'messages')>1 then
   result:=jsonb_set(result,'{messages}',(result->'messages')-0);
  else
   result:=jsonb_set(result,'{source_clipped}','true');
   text_value:=result#>>'{messages,0,text}';
   result:=jsonb_set(result,'{messages,0,text}',to_jsonb(left(text_value,
    greatest(0,char_length(text_value)-(char_length(result::text)-6000)-16))));
  end if;
 end loop;
 return result;
end $$;
create function atum_private.proof_preflight(actor uuid,credential bytea,job_id uuid,lease uuid) returns jsonb
language plpgsql security definer set search_path='' as $$
declare job atum.addressed_turn_jobs%rowtype; device uuid; reason text; context jsonb; digest text;
begin
 device:=atum_private.proof_device(actor,credential);
 job:=atum_private.lock_addressed_job(job_id);
 if job.user_id is distinct from actor or job.execution_venue is distinct from 'owner_device'
  or job.execution_binding->>'device' is distinct from device::text then raise exception 'execution_denied' using errcode='42501'; end if;
 reason:=atum_private.addressed_job_revocation_reason(job);
 if reason is not null then return jsonb_build_object('state','denied','error',reason); end if;
 if job.status='completed' then return jsonb_build_object('state','completed','reply_id',job.terminal_reply_id); end if;
 if job.status<>'processing' or job.lease_token is distinct from lease or job.lease_expires_at<=clock_timestamp() then return null; end if;
 reason:=atum_private.addressed_job_revocation_reason(job);
 if reason is not null then return jsonb_build_object('state','denied','error',reason); end if;
 context:=atum_private.proof_context(job);
 if context ? 'context_error' then return jsonb_build_object('state','denied','error',context->>'context_error'); end if;
 if (context->>'source_clipped')::boolean then return jsonb_build_object('state','denied','error','source_too_large','context',context); end if;
 digest:=encode(extensions.digest(context::text,'sha256'),'hex');
 if job.shared_context_digest is not null and job.shared_context_digest<>digest then return jsonb_build_object('state','denied','error','context_changed'); end if;
 update atum.addressed_turn_jobs set shared_context_digest=digest where id=job.id;
 return jsonb_build_object('state','ready','job_id',job.id,'binding',job.execution_binding,'context',context,'context_digest',digest);
end $$;

-- Reservation/attempt binding is persisted on the existing job before any model
-- I/O. A crash with an authorized-but-unresolved attempt requires reconciliation;
-- it may never blindly send the paid call again.
create function atum_private.proof_authorize(actor uuid,credential bytea,job_id uuid,lease uuid,expected_profile uuid,expected_alias text,request_bytes integer)
returns jsonb language plpgsql security definer set search_path='' as $$
declare preflight jsonb; job atum.addressed_turn_jobs%rowtype; reservation jsonb; attempt jsonb; prior_sub text;
begin
 preflight:=atum_private.proof_preflight(actor,credential,job_id,lease);
 if preflight is null or preflight->>'state'<>'ready' then return preflight; end if;
 job:=atum_private.lock_addressed_job(job_id);
 if job.execution_binding->>'profile_identity' is distinct from expected_profile::text or job.execution_binding->>'model_alias' is distinct from expected_alias then
  raise exception 'execution_binding_mismatch' using errcode='42501'; end if;
 if job.shared_attempt_id is not null then return jsonb_build_object('state','reconciliation_pending'); end if;
 if job.shared_reservation_id is null then
  prior_sub:=current_setting('request.jwt.claim.sub',true);
  perform set_config('request.jwt.claim.sub',actor::text,true);
  reservation:=atum.reserve_owner_managed_alias(expected_alias);
  update atum.owner_managed_reservations set shared_job_id=job.id where id=(reservation->>'reservation_id')::uuid;
  perform atum.consume_owner_managed_dispatch_claim((reservation->>'claim_id')::uuid);
  perform set_config('request.jwt.claim.sub',coalesce(prior_sub,''),true);
  update atum.addressed_turn_jobs set shared_reservation_id=(reservation->>'reservation_id')::uuid where id=job.id returning * into job;
 end if;
 attempt:=atum.authorize_owner_managed_provider_call(job.shared_reservation_id,actor,request_bytes);
 update atum.addressed_turn_jobs set shared_attempt_id=(attempt->>'attempt_id')::uuid,
  shared_credential_id=(select id from atum.device_credentials where credential_digest=credential and state='active') where id=job.id returning * into job;
 if job.shared_credential_id is null then raise exception 'device_unauthorized' using errcode='42501'; end if;
 return preflight||jsonb_build_object('state','authorized','reservation_id',job.shared_reservation_id,'attempt',attempt);
end $$;

-- Called only by the trusted provider transport with validated usage, not by a
-- renderer/device. It charges actual usage even after a mid-call revocation, but
-- refuses stale publication. Usage, settlement and publication commit atomically.
create function atum_private.proof_complete(job_id uuid,attempt_id uuid,usage jsonb,reply_id uuid,reply text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare job atum.addressed_turn_jobs%rowtype; orphan atum.owner_managed_reservations%rowtype; reason text; settlement jsonb;
begin
 job:=atum_private.lock_addressed_job(job_id);
 if job.id is null then
  select r.* into orphan from atum.owner_managed_reservations r join atum.owner_managed_provider_attempts a on a.reservation_id=r.id
   where r.shared_job_id=job_id and a.id=attempt_id;
  if orphan.id is null then raise exception 'attempt_mismatch' using errcode='42501'; end if;
  if orphan.status='dispatched' and exists(select 1 from atum.owner_managed_provider_attempts where id=attempt_id and status='authorized') then
   perform atum.record_owner_managed_provider_usage(attempt_id,usage);
  end if;
  settlement:=atum_private.proof_recover_reservation(orphan.subject_id,orphan.id);
  return jsonb_build_object('state','denied','error','source_removed','settlement',settlement);
 end if;
 if job.shared_attempt_id is distinct from attempt_id then raise exception 'attempt_mismatch' using errcode='42501'; end if;
 if job.status='completed' then return jsonb_build_object('state','completed','reply_id',job.terminal_reply_id,'deduplicated',true); end if;
 if not exists(select 1 from atum.owner_managed_provider_attempts where id=attempt_id and status='completed') then
  perform atum.record_owner_managed_provider_usage(attempt_id,usage);
 end if;
 settlement:=atum.settle_owner_managed_provider_run(job.shared_reservation_id);
 if settlement->>'state'<>'settled' then return settlement; end if;
 reason:=atum_private.addressed_job_revocation_reason(job);
 if reason is null and encode(extensions.digest(atum_private.proof_context(job)::text,'sha256'),'hex') is distinct from job.shared_context_digest then reason:='context_changed'; end if;
 if reason is not null or job.status<>'processing' or job.lease_expires_at<=clock_timestamp() then
  update atum.addressed_turn_jobs set status='dead_lettered',last_error_code=coalesce(reason,'lease_expired'),lease_token=null,lease_expires_at=null where id=job.id;
  return jsonb_build_object('state','denied','error',coalesce(reason,'lease_expired'),'settlement',settlement);
 end if;
 return atum.persist_addressed_turn_reply(job.id,job.lease_token,reply_id,reply);
end $$;

create function atum_private.proof_app_claim() returns setof atum.addressed_turn_jobs
language sql security definer set search_path='' as $$
 select * from atum_private.claim_addressed_jobs(null,true,1,300,'shared_app',null);
$$;
create function atum_private.proof_app_preflight(job_id uuid,lease uuid) returns jsonb
language plpgsql security definer set search_path='' as $$
declare job atum.addressed_turn_jobs%rowtype; reason text; context jsonb; digest text;
begin
 job:=atum_private.lock_addressed_job(job_id);
 if job.execution_venue is distinct from 'shared_app' then return null; end if;
 reason:=atum_private.addressed_job_revocation_reason(job);
 if reason is not null then return jsonb_build_object('state','denied','error',reason); end if;
 if job.status<>'processing' or job.lease_token is distinct from lease or job.lease_expires_at<=clock_timestamp() then return null; end if;
 context:=atum_private.proof_context(job);
 if context ? 'context_error' then return jsonb_build_object('state','denied','error',context->>'context_error'); end if;
 if (context->>'source_clipped')::boolean then return jsonb_build_object('state','denied','error','source_too_large','context',context); end if;
 digest:=encode(extensions.digest(context::text,'sha256'),'hex');
 if job.shared_context_digest is not null and job.shared_context_digest<>digest then return jsonb_build_object('state','denied','error','context_changed'); end if;
 update atum.addressed_turn_jobs set shared_context_digest=digest where id=job.id;
 return jsonb_build_object('state','ready','target',job.specialist_id,'subject',atum_private.app_link_state(job.user_id,job.app_id),'context',context);
end $$;

\ir shared-recovery.sql

-- All prototype routines remain in the private schema, service-only. Fixture
-- setup is trusted; real public endpoints and negotiation are a separate outcome.
do $$ declare item record; begin
 for item in select oid::regprocedure as signature from pg_proc where pronamespace='atum_private'::regnamespace
  and (proname like 'proof_%' or proname like 'claim_addressed_jobs%' or proname='addressed_job_revocation_reason_legacy') loop
  execute format('revoke all on function %s from public,anon,authenticated',item.signature);
  execute format('grant execute on function %s to service_role',item.signature);
 end loop;
end $$;
