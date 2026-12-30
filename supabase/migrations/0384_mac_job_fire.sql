-- N7a checkpoint: one arm ledger, authenticated Mac placement authority.
-- N7a2: shared occurrence and model authority; HTTP transport remains N7a3.
begin;
alter table atum_private.agent_job_arms add column placement_authority jsonb;
alter function atum.cloud_controller_agent_job_fire(uuid,uuid,text,jsonb) rename to cloud_controller_agent_job_fire_pre_0384;
create function atum_private.agent_job_fire(
  p_agent uuid,p_executor uuid,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare a atum.assistants; l atum_private.matrix_executor_leases; arm atum_private.agent_job_arms;
  d atum_private.agent_job_definitions; o atum_private.cloud_occurrences; v_op text:=p_input->>'operation';
  v_occurrence uuid; v_outcome text; authority jsonb;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object' or v_op not in ('claim','complete')
    or p_input->>'profile'<>'atum.controller-job-fire/1'
    or not atum_private.json_uuid(p_input->'leaseToken')
    or (v_op='claim' and not atum_private.json_keys_exact(p_input,array['profile','operation','leaseToken']))
    or (v_op='complete' and (not atum_private.json_keys_exact(p_input,
        array['profile','operation','leaseToken','armId','occurrenceId','outcome'])
      or not atum_private.json_uuid(p_input->'armId')
      or (p_input->'occurrenceId'<>'null'::jsonb and not atum_private.json_uuid(p_input->'occurrenceId'))
      or p_input->>'outcome' not in ('queued','missed','daily_cap','terminal')))
  then raise exception 'matrix_invalid' using errcode='22023',detail='invalid'; end if;
  select * into a from atum.assistants where principal=p_agent and status='active';
  if not found then raise exception 'matrix_denied'; end if;
  -- Lock order owner -> placement -> lease, but the predecessor's lease check answers first:
  -- a term without the lease is `stale_term` (the controller's terminal 'lost'), as in 0380.
  if not atum_private.cloud_owner_serial(a.owner_principal) then raise exception 'matrix_denied'; end if;
  perform 1 from atum_private.agent_home_placements where owner_principal=a.owner_principal
    and agent_principal=a.principal for update;
  select * into l from atum_private.matrix_executor_leases where agent=a.principal
    and executor=p_executor and token=(p_input->>'leaseToken')::uuid
    and expires_at>clock_timestamp() for share;
  if not found then raise exception 'matrix_denied' using detail='stale_term'; end if;
  authority:=atum_private.job_placement(a.owner_principal,a.principal,p_executor);

  if v_op='claim' then
    select candidate.* into arm from atum_private.agent_job_arms candidate
      join atum_private.agent_jobs j on j.job_id=candidate.job_id and j.agent=candidate.agent
        and j.execution_generation=candidate.execution_generation and j.clock_state='external'
      where candidate.agent=a.principal and candidate.occurrence_at_ms<=floor(extract(epoch from clock_timestamp())*1000)
        and (candidate.state='armed' or candidate.state='claimed'
          and (candidate.lease_token=(p_input->>'leaseToken')::uuid
            or candidate.claim_expires_at<=clock_timestamp()))
      order by candidate.occurrence_at_ms,candidate.created_at
      for update of candidate skip locked limit 1;
    if not found then return jsonb_build_object('profile','atum.controller-job-fire/1',
      'operation','claimed','agentPrincipal',a.principal,'fire','null'::jsonb); end if;
    update atum_private.agent_job_arms set state='claimed',executor=p_executor,placement_authority=authority,
      lease_token=(p_input->>'leaseToken')::uuid,
      claim_expires_at=least(l.expires_at,clock_timestamp()+interval '120 seconds'),
      updated_at=clock_timestamp() where id=arm.id returning * into arm;
    select * into d from atum_private.agent_job_definitions where job_id=arm.job_id
      and definition_revision=arm.definition_revision and definition_digest=arm.definition_digest;
    return jsonb_build_object('profile','atum.controller-job-fire/1','operation','claimed',
      'agentPrincipal',a.principal,'fire',atum_private.agent_job_definition_json(d)
        ||jsonb_build_object('arm',atum_private.agent_job_arm_json(arm)));
  end if;

  v_occurrence:=case when p_input->'occurrenceId'='null'::jsonb then null
    else (p_input->>'occurrenceId')::uuid end;
  v_outcome:=p_input->>'outcome';
  select * into arm from atum_private.agent_job_arms where id=(p_input->>'armId')::uuid
    and agent=a.principal for update;
  if not found then raise exception 'matrix_not_found'; end if;
  -- An unbound arm was claimed before 0384 applied (its occurrence ledger fences the effect).
  if arm.placement_authority is null then null;
  elsif arm.placement_authority->>'homeEpoch' is distinct from authority->>'homeEpoch'
    or arm.placement_authority->>'homeId' is distinct from authority->>'homeId' then
    raise exception 'matrix_denied' using detail='stale_home_epoch';
  elsif arm.placement_authority->>'executorTerm' is distinct from authority->>'executorTerm' then
    raise exception 'matrix_denied' using detail='stale_executor_term';
  elsif arm.placement_authority->>'leaseId' is distinct from authority->>'leaseId' then
    raise exception 'matrix_denied' using detail='wrong_lease'; end if;
  if arm.state='fired' and arm.occurrence is not distinct from v_occurrence
    and arm.terminal_outcome=v_outcome then
    return jsonb_build_object('profile','atum.controller-job-fire/1','operation','completed',
      'agentPrincipal',a.principal,'armId',arm.id,'occurrenceId',arm.occurrence,
      'outcome',arm.terminal_outcome);
  end if;
  if arm.state<>'claimed' or arm.executor<>p_executor
    or arm.lease_token<>(p_input->>'leaseToken')::uuid
  then raise exception 'matrix_denied' using detail='wrong_state'; end if;
  if v_occurrence is null then
    if v_outcome<>'daily_cap' then raise exception 'matrix_invalid' using detail='occurrence_required'; end if;
  else
    select * into o from atum_private.cloud_occurrences where id=v_occurrence and agent=arm.agent
      and schedule_id=arm.job_id and occurrence_at_ms=arm.occurrence_at_ms
      and definition_digest=arm.definition_digest;
    if not found then raise exception 'matrix_conflict' using errcode='PT409',detail='occurrence_mismatch'; end if;
    perform atum_private.job_occurrence_fence(o.id);
  end if;
  update atum_private.agent_job_arms set state='fired',occurrence=v_occurrence,
    terminal_outcome=v_outcome,updated_at=clock_timestamp() where id=arm.id returning * into arm;
  return jsonb_build_object('profile','atum.controller-job-fire/1','operation','completed',
    'agentPrincipal',a.principal,'armId',arm.id,'occurrenceId',arm.occurrence,
    'outcome',arm.terminal_outcome);
end $fn$;

create function atum.cloud_controller_agent_job_fire(p_controller uuid,p_executor uuid,p_credential_digest text,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum.assistants; v_detail text;
begin
  a:=atum_private.cloud_controller_assistant(p_controller,p_executor,p_credential_digest);
  return atum_private.agent_job_fire(a.principal,p_executor,p_input);
exception when raise_exception then
  -- The cloud contract has no D1 vocabulary: a fenced cloud term is `stale_term` (terminal 'lost').
  get stacked diagnostics v_detail=pg_exception_detail;
  if v_detail in ('stale_home_epoch','stale_executor_term','wrong_lease','lease_expired','wrong_signer_location','move_in_progress') then raise exception 'matrix_denied' using detail='stale_term'; end if;
  raise;
end $$;

-- Service-only: Shell must verify the owner bearer and P-256 signature before calling.
-- Lock order matches owner authority -> placement -> executor lease -> arm.
create function atum.matrix_agent_job_fire(p_owner uuid,p_assistant uuid,p_input jsonb,
  p_signer_key_id text,p_signature_valid boolean)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum.assistants; p atum_private.agent_home_placements; e record; verdict jsonb; reason text;
begin
  if not atum_private.json_keys_exact(p_input,array['meta','home','request'])
    or p_input#>>'{meta,signer}' is distinct from 'mac_executor'
    or p_input#>>'{meta,signerKeyId}' is distinct from p_signer_key_id
    or not coalesce(p_signature_valid,false)
    or p_input#>>'{request,operation}' not in ('claim','complete')
    or p_input#>>'{request,leaseToken}' is distinct from p_input#>>'{home,leaseId}'
  then raise exception 'matrix_denied' using detail='request_invalid'; end if;
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  select * into a from atum.assistants where id=p_assistant and owner_principal=p_owner and status='active';
  if not found then raise exception 'matrix_denied'; end if;
  select * into p from atum_private.agent_home_placements
    where owner_principal=p_owner and agent_principal=a.principal for update;
  if not found or p.location_kind<>'mac'
    or p.location_device_service_id::text is distinct from p_input#>>'{meta,deviceServiceId}'
  then return jsonb_build_object('profile','atum.mac-job-fire/1','code','lease_lost','detail',jsonb_build_object('kind','placement_authority','reason','wrong_signer_location')); end if;
  -- Use D1's existing operation-free fence predicate; this does not publish anything.
  perform 1 from atum_private.matrix_executor_leases where agent=a.principal for share;
  verdict:=atum.agent_home_authority_admit(p_owner,a.principal,'unledgered_publication',
    p_input->'home',p_signer_key_id,p_signature_valid);
  if verdict->>'outcome' is distinct from 'accepted' then
    return jsonb_build_object('profile','atum.mac-job-fire/1','code',case when verdict->>'reason' in ('stale_home_epoch','stale_executor_term','wrong_lease','lease_expired','wrong_signer_location','move_in_progress') then 'lease_lost' else verdict->>'reason' end,'detail',jsonb_build_object('kind','placement_authority','reason',verdict->>'reason'));
  end if;
  select * into e from atum_private.agent_home_current_executor(p_owner,a.principal);
  return atum_private.agent_job_fire(a.principal,e.executor,p_input->'request');
exception when raise_exception then
 get stacked diagnostics reason=pg_exception_detail;
 if reason in ('stale_home_epoch','stale_executor_term','wrong_lease','lease_expired','wrong_signer_location','move_in_progress') then
   return jsonb_build_object('profile','atum.mac-job-fire/1','code','lease_lost',
     'detail',jsonb_build_object('kind','placement_authority','reason',reason));
 end if;
 raise;
end $$;
revoke all on function atum_private.agent_job_fire(uuid,uuid,jsonb),
 atum.cloud_controller_agent_job_fire_pre_0384(uuid,uuid,text,jsonb),
 atum.cloud_controller_agent_job_fire(uuid,uuid,text,jsonb),
 atum.matrix_agent_job_fire(uuid,uuid,jsonb,text,boolean)
 from public,anon,authenticated,service_role;
grant execute on function atum.cloud_controller_agent_job_fire(uuid,uuid,text,jsonb),
 atum.matrix_agent_job_fire(uuid,uuid,jsonb,text,boolean) to service_role;


-- A Mac grant has no cloud enrollment/controller. Existing cloud rows keep both.
alter table atum_private.cloud_model_grants alter column enrollment drop not null,
  alter column controller drop not null,
  add constraint job_grant_executor_kind check ((enrollment is null)=(controller is null));
alter table atum_private.cloud_occurrences add column placement_authority jsonb;

-- Owner -> placement -> lease is shared by cloud and Mac. Persist identity, not
-- lease expiry: a renewal of the same term must not invalidate an in-flight run.
create function atum_private.job_placement(p_owner uuid,p_agent uuid,p_executor uuid)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare h atum_private.agent_home_placements; e record; l atum_private.matrix_executor_leases;
begin
 if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
 select * into h from atum_private.agent_home_placements where owner_principal=p_owner and agent_principal=p_agent for update;
 select * into l from atum_private.matrix_executor_leases where agent=p_agent for share;
 if l.executor is distinct from p_executor then
   raise exception 'matrix_denied' using detail='stale_executor_term'; end if;
 if l.expires_at<=clock_timestamp() then raise exception 'matrix_denied' using detail='lease_expired'; end if;
 if h.home_id is null then return null; end if; -- pre-D1 cloud compatibility
 select * into e from atum_private.agent_home_current_executor(p_owner,p_agent);
 if h.state<>'active' or e.executor is distinct from p_executor
   or h.location_kind is distinct from e.location_kind
   or (h.location_device_service_id is distinct from e.device_service and h.location_kind='mac') then
   raise exception 'matrix_denied' using detail='wrong_signer_location'; end if;
 if exists(select 1 from atum_private.agent_home_moves where move_id=h.active_move_id and status in ('draining','ready_to_commit')) then
   raise exception 'matrix_denied' using detail='move_in_progress'; end if;
 return jsonb_build_object('homeId',h.home_id,'homeEpoch',h.home_epoch,'executorTerm',e.executor_term,'leaseId',l.token);
end $$;

create function atum_private.job_occurrence_fence(p_occurrence uuid) returns void
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare o atum_private.cloud_occurrences; authority jsonb;
begin
 select * into o from atum_private.cloud_occurrences where id=p_occurrence;
 -- Unbound rows predate 0384 (claimed <=120 s / dispatched <=30 min before it applied): they finish
 -- under the predecessor rules. Every row claimed since is bound (insert/rebind trigger), and a Mac
 -- row always is: its route requires a D1 home.
 if not found or o.placement_authority is null then return; end if;
 authority:=atum_private.job_placement(o.owner,o.agent,o.executor);
 if o.placement_authority->>'homeId' is distinct from authority->>'homeId'
   or o.placement_authority->>'homeEpoch' is distinct from authority->>'homeEpoch' then
   raise exception 'matrix_denied' using detail='stale_home_epoch'; end if;
 if o.placement_authority->>'executorTerm' is distinct from authority->>'executorTerm' then
   raise exception 'matrix_denied' using detail='stale_executor_term'; end if;
 if o.placement_authority->>'leaseId' is distinct from authority->>'leaseId' then
   raise exception 'matrix_denied' using detail='wrong_lease'; end if;
end $$;
create function atum_private.job_occurrence_bind() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare authority jsonb;
begin
 if TG_OP='UPDATE' and new.state in ('dispatched','completed') and new.state<>old.state
   and not (new.state='completed' and new.outcome='uncertain' and old.expires_at<=clock_timestamp()) then
   perform atum_private.job_occurrence_fence(old.id);
 end if;
 -- 0239's requeue moves dispatched -> claimed under the taking term's token; it rebinds too, or
 -- that term (a restarted controller: next generation) could never dispatch the put-back run.
 if TG_OP='INSERT' or (new.state='claimed' and old.lease_token is distinct from new.lease_token) then
   authority:=atum_private.job_placement(new.owner,new.agent,new.executor);
   if TG_OP='UPDATE' and old.placement_authority is not null and (old.placement_authority->>'homeId' is distinct from authority->>'homeId'
       or old.placement_authority->>'homeEpoch' is distinct from authority->>'homeEpoch') then
     raise exception 'matrix_denied' using detail='stale_home_epoch'; end if;
   new.placement_authority:=authority;
 end if;
 return new;
end $$;
create trigger job_occurrence_bind before insert or update on atum_private.cloud_occurrences
for each row execute function atum_private.job_occurrence_bind();
revoke all on function atum_private.job_occurrence_bind() from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

create or replace function atum_private.job_occurrence(p_owner uuid,p_agent uuid,p_executor uuid,p_enrollment uuid,p_controller uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare op text:=p_input->>'operation'; e record; authority jsonb; x atum.matrix_executors; o atum_private.cloud_occurrences;
  l atum_private.matrix_executor_leases; access jsonb; policy atum_private.cloud_dispatch_policy; b jsonb; raw bytea; token text;
  v_now timestamptz:=clock_timestamp(); v_at bigint; v_window integer; v_skip text; v_expiry timestamptz; v_keys text[];
begin
  if p_input is null or jsonb_typeof(p_input) is distinct from 'object' or op is null
    or op not in ('claim','dispatch','complete','published') then raise exception 'matrix_invalid' using detail='invalid'; end if;
  v_keys:=case op when 'claim' then array['operation','executorId','protocol','leaseToken','scheduleId','occurrenceAt','definitionDigest','catchupWindowMs','roomId']
    when 'dispatch' then array['operation','executorId','protocol','leaseToken','occurrenceId']
    when 'complete' then array['operation','executorId','protocol','occurrenceId','outcome','usage']
    else array['operation','executorId','protocol','occurrenceId','publishedEvent'] end;
  if (select array_agg(k order by k) from jsonb_object_keys(p_input) k) is distinct from (select array_agg(k order by k) from unnest(v_keys) k)
    or p_input->'protocol' is distinct from '3'::jsonb or p_input->>'executorId' is distinct from p_executor::text
    or (op in ('claim','dispatch') and coalesce(p_input->>'leaseToken','') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$')
    or (op<>'claim' and coalesce(p_input->>'occurrenceId','') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$')
  then raise exception 'matrix_invalid' using detail='invalid'; end if;
  if op='claim' and (coalesce(p_input->>'scheduleId','') !~ '^[A-Za-z0-9_-]{1,64}$' or coalesce(p_input->>'definitionDigest','') !~ '^[a-f0-9]{64}$'
      or jsonb_typeof(p_input->'occurrenceAt') is distinct from 'number' or coalesce(p_input->>'occurrenceAt','') !~ '^[0-9]{1,16}$'
      or jsonb_typeof(p_input->'catchupWindowMs') is distinct from 'number' or coalesce(p_input->>'catchupWindowMs','') !~ '^[0-9]{6,7}$'
      or coalesce(p_input->>'roomId','') !~ '^![!-~]+$' or length(p_input->>'roomId')>1024) then raise exception 'matrix_invalid' using detail='invalid'; end if;
  if op='claim' then
    v_at:=(p_input->>'occurrenceAt')::bigint; v_window:=(p_input->>'catchupWindowMs')::integer;
    if v_at>9007199254740991 or v_window not between 120000 and 7200000 then raise exception 'matrix_invalid' using detail='invalid'; end if;
  end if;
  if op='complete' and (p_input->>'outcome' is null or p_input->>'outcome' not in ('answered','stopped','failed','uncertain')
      or jsonb_typeof(p_input->'usage') is distinct from 'object' or (select array_agg(k) from jsonb_object_keys(p_input->'usage') k) is distinct from array['computeSeconds']
      or jsonb_typeof(p_input->'usage'->'computeSeconds') is distinct from 'number' or coalesce(p_input->'usage'->>'computeSeconds','') !~ '^[0-9]{1,5}$'
      or (p_input->'usage'->>'computeSeconds')::integer>86400) then raise exception 'matrix_invalid' using detail='invalid'; end if;
  if op='published' and (coalesce(p_input->>'publishedEvent','') !~ '^\$[!-~]+$' or length(p_input->>'publishedEvent')>1024)
    then raise exception 'matrix_invalid' using detail='invalid'; end if;
  -- Native sweeps retain their evidence/budget admission RPC, never the generic
  -- scheduled occurrence route (same boundary as 0316/0381 cloud adapters).
  if op='claim' and (p_input->>'scheduleId' like 'sys\_%' escape '\'
      or p_input->>'scheduleId' like 'as\_%' escape '\')
    or op<>'claim' and exists(select 1 from atum_private.cloud_occurrences
      where id=(p_input->>'occurrenceId')::uuid and kind in ('followup_sweep','warmup_nudge')) then
    raise exception 'matrix_invalid' using detail='invalid'; end if;
  -- Lock order owner -> placement (-> lease below). Placement is validated at the effect, after the
  -- predecessor's revoked skip and stale_term checks, so cloud refusals keep their 0239 order.
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  perform 1 from atum_private.agent_home_placements where owner_principal=p_owner and agent_principal=p_agent for update;
  select p_owner as owner,p_agent as agent,p_executor as executor,p_enrollment as id,p_controller as controller,
    ce.kind,ce.disclosure_version,ce.state,ce.trust into e
    from (select 1) singleton left join atum_private.cloud_enrollments ce on ce.id=p_enrollment;
  if op in ('complete','published') then
    if op='complete' then
      -- 0239: this route carries no lease and an occurrence keeps its ID across a requeue, so a process of an earlier term (or anyone
      -- holding the controller's credential and the executor ID) could complete the NEW run of a put-back occurrence, release its money
      -- (`failed`) and let the current term's answer go out free. The controller completes a put-back occurrence only through the agent
      -- home's `commit`, which the lease generation, the lease token and the queue item fence. Only a replay (already completed) is
      -- answered here.
      if exists(select 1 from atum_private.cloud_occurrences pb where pb.agent=e.agent and pb.id=(p_input->>'occurrenceId')::uuid
          and pb.requeues>0 and pb.state<>'completed') then
        raise exception 'matrix_denied' using detail='wrong_state';
      end if;
      -- The D1 reason first (the Mac adapter's lease_lost); the settlement wrapper fences again.
      perform atum_private.job_occurrence_fence((p_input->>'occurrenceId')::uuid);
      return atum_private.cloud_occurrence_complete(e.agent,(p_input->>'occurrenceId')::uuid,p_input->>'outcome',(p_input->'usage'->>'computeSeconds')::integer);
    end if;
    -- A delivery receipt records a fact about a completed run (0239: no lease, no fence); refusing it
    -- after a term change would only hide a published answer. The Mac adapter proves placement first.
    select * into o from atum_private.cloud_occurrences where agent=e.agent and id=(p_input->>'occurrenceId')::uuid for update;
    if not found then raise exception 'matrix_not_found'; end if;
    if o.state<>'completed' or (o.published_event is not null and o.published_event<>p_input->>'publishedEvent') then
      raise exception 'matrix_denied' using detail='wrong_state';
    end if;
    update atum.matrix_invocations set published_event=p_input->>'publishedEvent' where fence=o.id and agent=o.agent;
    update atum_private.cloud_occurrences set published_event=p_input->>'publishedEvent',updated_at=v_now where id=o.id returning * into o;
    return atum_private.cloud_occurrence_json(o);
  end if;
  if op='dispatch' then
    select * into o from atum_private.cloud_occurrences where agent=e.agent and id=(p_input->>'occurrenceId')::uuid for update;
    if not found then raise exception 'matrix_not_found'; end if;
    -- A revoked enrollment records its claimed occurrence as skipped, never as work.
    if e.state in ('revoking','revoked') and o.state='claimed' then
      update atum_private.cloud_occurrences set state='skipped',skip_reason='revoked',updated_at=v_now where id=o.id returning * into o;
      return atum_private.cloud_occurrence_json(o);
    end if;
  end if;
  if p_enrollment is not null and (e.state<>'active' or e.trust<>'trusted') then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  select * into x from atum.matrix_executors where id=e.executor for share;
  select * into l from atum_private.matrix_executor_leases where agent=e.agent for share;
  if x.state<>'active' or x.expires_at is null or x.expires_at<=v_now or l.executor is distinct from e.executor
    or l.token::text is distinct from p_input->>'leaseToken' or l.expires_at<=v_now then raise exception 'matrix_denied' using detail='stale_term'; end if;
  authority:=atum_private.job_placement(p_owner,p_agent,p_executor);
  if op='dispatch' then perform atum_private.job_occurrence_fence(o.id); end if;
  if op='claim' then
    if v_at>floor(extract(epoch from v_now)*1000)+60000 then raise exception 'matrix_denied' using detail='wrong_state'; end if;
    select * into o from atum_private.cloud_occurrences where agent=e.agent and schedule_id=p_input->>'scheduleId' and occurrence_at_ms=v_at for update;
    if not found then
      insert into atum_private.cloud_occurrences(owner,agent,executor,schedule_id,occurrence_at_ms,definition_digest,catchup_window_ms,room,state,skip_reason,lease_token,expires_at,placement_authority)
        values(e.owner,e.agent,e.executor,p_input->>'scheduleId',v_at,p_input->>'definitionDigest',v_window,p_input->>'roomId',
          case when floor(extract(epoch from v_now)*1000)>v_at+v_window then 'skipped' else 'claimed' end,
          case when floor(extract(epoch from v_now)*1000)>v_at+v_window then 'missed' end,
          case when floor(extract(epoch from v_now)*1000)>v_at+v_window then null else (p_input->>'leaseToken')::uuid end,
          case when floor(extract(epoch from v_now)*1000)>v_at+v_window then to_timestamp((v_at+v_window)/1000.0)
            else least(x.expires_at,v_now+interval '120 seconds') end,authority)
        returning * into o;
      return atum_private.cloud_occurrence_json(o);
    end if;
    if o.definition_digest<>p_input->>'definitionDigest' or o.catchup_window_ms<>v_window or o.room<>p_input->>'roomId' then
      raise exception 'matrix_conflict' using errcode='PT409',detail='request_conflict';
    end if;
    if o.state='claimed' and o.lease_token::text is distinct from p_input->>'leaseToken' then
      if o.expires_at>v_now then raise exception 'matrix_denied' using detail='wrong_state'; end if;
      if floor(extract(epoch from v_now)*1000)<=o.occurrence_at_ms+o.catchup_window_ms then
        update atum_private.cloud_occurrences set executor=e.executor,lease_token=(p_input->>'leaseToken')::uuid,
          expires_at=least(x.expires_at,v_now+interval '120 seconds'),updated_at=v_now where id=o.id returning * into o;
      end if;
    end if;
    return atum_private.cloud_occurrence_json(o);
  end if;
  -- Dispatch.
  if o.state='dispatched' then raise exception 'matrix_denied' using detail='already_dispatched'; end if;
  -- 0239: an occurrence that was put back (requeue) belongs to no term's claim: whichever term holds the agent's lease now (checked
  -- above) and takes the item may dispatch it, so a restart between the requeue and the next dispatch does not strand it.
  if o.state<>'claimed' or (o.lease_token::text is distinct from p_input->>'leaseToken' and o.requeues=0) then
    raise exception 'matrix_denied' using detail='wrong_state';
  end if;
  -- 0215: this term's own claim outlives its 120 s while the term holds the lease (no other term
  -- can claim it meanwhile), so a run that waited on busy still starts inside its catch-up
  -- window.  Past the window it is missed (§9 rule 2), never replayed.
  -- 0239: a put-back occurrence is a run that began inside its window being resumed, not a start that was missed.
  if o.requeues=0 and o.expires_at<=v_now and floor(extract(epoch from v_now)*1000)>o.occurrence_at_ms+o.catchup_window_ms then
    update atum_private.cloud_occurrences set state='skipped',skip_reason='missed',updated_at=v_now where id=o.id returning * into o;
    return atum_private.cloud_occurrence_json(o);
  end if;
  access:=atum.cloud_entitlement(e.owner);
  if exists(select 1 from atum_private.cloud_turn_stops s where s.owner=e.owner and s.agent=e.agent and s.room=o.room
      and s.event='$atum-occurrence-'||o.id::text) then v_skip:='stopped';
  elsif access->>'effective'='none' or p_enrollment is not null and not atum_private.cloud_consent_current(e.owner,e.kind,e.disclosure_version) then v_skip:='access_ended';
  else
    select * into policy from atum_private.cloud_dispatch_policy where singleton and active for share;
    if not found then v_skip:='capacity_unavailable';
    else
      b:=atum.cloud_admission_reserve(e.owner,e.agent,jsonb_build_object('kind','occurrence','occurrenceId',o.id,'scheduleId',o.schedule_id),
        'occurrence:'||o.id::text||case when o.requeues>0 then ':r'||o.requeues else '' end,policy.model_ceiling_micro_protons,policy.compute_seconds);
      -- 0215: a busy admission (the agent's own running work, or funds held by the owner's other
      -- open reservations) is a wait, not a skip: rolled back, the occurrence stays claimed.
      if b->>'reason'='busy' then raise exception 'matrix_denied' using detail='busy'; end if;
      if b->>'state' is distinct from 'reserved' then v_skip:='unfunded'; end if;
    end if;
  end if;
  if v_skip is not null then
    update atum_private.cloud_occurrences set state='skipped',skip_reason=v_skip,updated_at=v_now where id=o.id returning * into o;
    return atum_private.cloud_occurrence_json(o);
  end if;
  v_expiry:=least(x.expires_at,v_now+interval '30 minutes');
  insert into atum.matrix_invocations(room,event,agent,owner,executor,request_hash,sender_device,agent_device,fence,state,expires_at,admission,lease_token)
    values(o.room,'$atum-occurrence-'||o.id::text,e.agent,e.owner,e.executor,o.definition_digest,'ATUM_SCHEDULE',x.device,o.id,'dispatched',v_expiry,'automatic',l.token);
  raw:=extensions.gen_random_bytes(32);
  token:=replace(translate(encode(raw,'base64'),'+/','-_'),'=','');
  insert into atum_private.cloud_model_grants(token_digest,owner,agent,enrollment,executor,controller,invocation,reservation,lease_token,aliases,ceiling_micro_protons,funding,expires_at)
    values(encode(extensions.digest(token,'sha256'),'hex'),e.owner,e.agent,e.id,e.executor,e.controller,o.id,(b->>'reservationId')::uuid,l.token,
      policy.aliases,(b->>'ceilingMicroProtons')::bigint,b->>'funding',v_expiry);
  update atum_private.cloud_occurrences set state='dispatched',reservation=(b->>'reservationId')::uuid,expires_at=v_expiry,updated_at=v_now
    where id=o.id returning * into o;
  return atum_private.cloud_occurrence_json(o) || jsonb_build_object(
    'grants',jsonb_build_object('model',jsonb_build_object('token',token,'expiresAt',floor(extract(epoch from v_expiry)*1000),'aliases',policy.aliases,
      'ceilingMicroProtons',(b->>'ceilingMicroProtons')::bigint,'funding',b->>'funding')),
    'budget',jsonb_build_object('reservationId',b->>'reservationId','funding',b->>'funding','ceilingMicroProtons',(b->>'ceilingMicroProtons')::bigint,
      'computeSeconds',(b->>'computeSeconds')::integer,'firstAdmission',(b->>'firstAdmission')::boolean));
end $fn$;


alter function atum_private.cloud_controller_occurrence_pre_0226(uuid,text,uuid,jsonb) rename to cloud_controller_occurrence_pre_0384;
create function atum_private.cloud_controller_occurrence_pre_0226(p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments; v_detail text;
begin
 -- 0239's authentication, unchanged: a revoking/revoked enrollment still reaches the durable
 -- `revoked` skip and completion/receipt replays; active/trusted is enforced in job_occurrence.
 if not atum_private.cloud_controller_current(p_controller,p_credential_digest) then raise exception 'matrix_denied'; end if;
 if not atum_private.cloud_owner_serial((select owner from atum_private.cloud_enrollments where executor=p_executor and controller=p_controller))
   then raise exception 'matrix_denied' using detail='not_eligible'; end if;
 select * into e from atum_private.cloud_enrollments where executor=p_executor and controller=p_controller for update;
 if not found or e.kind<>'cloud' then raise exception 'matrix_denied' using detail='not_eligible'; end if;
 return atum_private.job_occurrence(e.owner,e.agent,p_executor,e.id,p_controller,p_input);
exception when raise_exception then
 get stacked diagnostics v_detail=pg_exception_detail;
 if v_detail in ('stale_home_epoch','stale_executor_term','wrong_lease','lease_expired','wrong_signer_location','move_in_progress') then raise exception 'matrix_denied' using detail='stale_term'; end if;
 raise;
end $$;

-- Every settlement caller (including queue commit) passes the same fence.
-- The watchdog's server-owned expiry settlement remains untouched.
alter function atum_private.cloud_occurrence_complete(uuid,uuid,text,integer) rename to cloud_occurrence_complete_pre_0384;
create function atum_private.cloud_occurrence_complete(p_agent uuid,p_occurrence uuid,p_outcome text,p_compute integer)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_detail text;
begin
 perform atum_private.job_occurrence_fence(p_occurrence);
 return atum_private.cloud_occurrence_complete_pre_0384(p_agent,p_occurrence,p_outcome,p_compute);
exception when raise_exception then
 get stacked diagnostics v_detail=pg_exception_detail;
 if v_detail in ('stale_home_epoch','stale_executor_term','wrong_lease','lease_expired','wrong_signer_location','move_in_progress') then raise exception 'matrix_denied' using detail='stale_term'; end if;
 raise;
end $$;
create function atum.matrix_agent_job_occurrence(p_owner uuid,p_assistant uuid,p_input jsonb,
  p_signer_key_id text,p_signature_valid boolean)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum.assistants; p atum_private.agent_home_placements; e record; verdict jsonb; result jsonb; reason text;
begin
  if not atum_private.json_keys_exact(p_input,array['meta','home','request'])
    or p_input#>>'{meta,signer}' is distinct from 'mac_executor'
    or p_input#>>'{meta,signerKeyId}' is distinct from p_signer_key_id
    or not coalesce(p_signature_valid,false)
    or p_input#>>'{request,operation}' not in ('claim','dispatch','complete','published')
    or (p_input#>>'{request,operation}' in ('claim','dispatch') and p_input#>>'{request,leaseToken}' is distinct from p_input#>>'{home,leaseId}')
  then raise exception 'matrix_denied' using detail='request_invalid'; end if;
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  select * into a from atum.assistants where id=p_assistant and owner_principal=p_owner and status='active';
  if not found then raise exception 'matrix_denied'; end if;
  select * into p from atum_private.agent_home_placements
    where owner_principal=p_owner and agent_principal=a.principal for update;
  if not found or p.location_kind<>'mac'
    or p.location_device_service_id::text is distinct from p_input#>>'{meta,deviceServiceId}'
  then return jsonb_build_object('profile','atum.mac-job-fire/1','code','lease_lost','detail',jsonb_build_object('kind','placement_authority','reason','wrong_signer_location')); end if;
  -- Use D1's existing operation-free fence predicate; this does not publish anything.
  perform 1 from atum_private.matrix_executor_leases where agent=a.principal for share;
  verdict:=atum.agent_home_authority_admit(p_owner,a.principal,'unledgered_publication',
    p_input->'home',p_signer_key_id,p_signature_valid);
  if verdict->>'outcome' is distinct from 'accepted' then
    return jsonb_build_object('profile','atum.mac-job-fire/1','code',case when verdict->>'reason' in ('stale_home_epoch','stale_executor_term','wrong_lease','lease_expired','wrong_signer_location','move_in_progress') then 'lease_lost' else verdict->>'reason' end,'detail',jsonb_build_object('kind','placement_authority','reason',verdict->>'reason'));
  end if;
  select * into e from atum_private.agent_home_current_executor(p_owner,a.principal);
  result:=atum_private.job_occurrence(p_owner,a.principal,e.executor,null,null,p_input->'request');
  if result#>'{grants,model}' is not null then
    result:=atum_private.matrix_model_apply_grant(result,(result->>'occurrenceId')::uuid);
  end if;
  return result;
exception when raise_exception then
 get stacked diagnostics reason=pg_exception_detail;
 if reason in ('stale_home_epoch','stale_executor_term','wrong_lease','lease_expired','wrong_signer_location','move_in_progress','lease_lost') then
   return jsonb_build_object('profile','atum.mac-job-fire/1','code','lease_lost',
     'detail',jsonb_build_object('kind','placement_authority','reason',reason));
 end if;
 raise;
end $$;
create or replace function atum_private.job_model_grant_check(p_token_digest text,p_controller uuid,p_credential_digest text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare g atum_private.cloud_model_grants; e atum_private.cloud_enrollments; x atum.matrix_executors;
  l atum_private.matrix_executor_leases; i atum.matrix_invocations; c atum_private.cloud_controllers;
  k atum_private.cloud_controller_credentials; owner_row atum.principals; agent_row atum.principals; assistant_row atum.assistants; access jsonb;
begin
  if p_token_digest !~ '^[a-f0-9]{64}$' or p_credential_digest !~ '^[a-f0-9]{64}$' then return jsonb_build_object('state','revoked'); end if;
  -- Read the immutable grant owner only to acquire the per-owner fence. Every authority
  -- mutation takes that fence before a DA row; its shared principal lock also precedes
  -- executor locks, matching 0153 suspension.
  select * into g from atum_private.cloud_model_grants where token_digest=p_token_digest and controller is not distinct from p_controller;
  if not found or not atum_private.cloud_owner_serial(g.owner) then return jsonb_build_object('state','revoked'); end if;
  begin
    perform atum_private.job_occurrence_fence(g.invocation);
  exception when raise_exception then return jsonb_build_object('state','revoked');
  end;
  -- These locks deliberately live until the caller's transaction finishes its CM model
  -- reservation. The owner fence serializes stop/revoke with this check; credential
  -- retirement takes only its own credential row.
  if p_controller is not null then
  select * into c from atum_private.cloud_controllers where id=p_controller and active and retired_at is null for share;
  select * into k from atum_private.cloud_controller_credentials where controller is not distinct from p_controller and retired_at is null
    and atum_private.cloud_digest_equal(digest,p_credential_digest) for share;
  if c.id is null or k.digest is null then return jsonb_build_object('state','revoked'); end if;
  end if;
  select * into g from atum_private.cloud_model_grants where token_digest=p_token_digest and controller is not distinct from p_controller for share;
  if not found or g.stopped_at is not null or g.expires_at<=clock_timestamp() then return jsonb_build_object('state','revoked'); end if;
  select * into e from atum_private.cloud_enrollments where id=g.enrollment and state='active' and trust='trusted' for share;
  select * into x from atum.matrix_executors where id=g.executor and atum_private.matrix_executor_serving(state,session_id,expires_at,updated_at,clock_timestamp()) for share;
  select * into owner_row from atum.principals where id=g.owner and state='active' for share;
  select * into agent_row from atum.principals where id=g.agent and state='active' for share;
  select * into assistant_row from atum.assistants where principal=g.agent and owner_principal=g.owner and status='active' for share;
  access:=atum.cloud_entitlement(g.owner);
  if (p_controller is not null and e.id is null) or x.id is null or owner_row.id is null or agent_row.id is null or assistant_row.principal is null
    or access->>'effective'='none' or (p_controller is not null and not atum_private.cloud_consent_current(e.owner,e.kind,e.disclosure_version))
  then return jsonb_build_object('state','revoked'); end if;
  select * into l from atum_private.matrix_executor_leases where agent=g.agent and executor=g.executor
    and token=g.lease_token and expires_at>clock_timestamp() for share;
  select * into i from atum.matrix_invocations where fence=g.invocation and state='dispatched' and lease_token=g.lease_token for share;
  if l.agent is null or i.fence is null or exists(select 1 from atum_private.cloud_invocation_stops s where s.invocation=g.invocation)
  then return jsonb_build_object('state','revoked'); end if;
  return jsonb_build_object('state','active','owner',g.owner,'agentPrincipal',g.agent,'reservationId',g.reservation,'funding',g.funding,
    'aliases',g.aliases,'ceilingMicroProtons',g.ceiling_micro_protons,'expiresAt',floor(extract(epoch from g.expires_at)*1000));
end $$;


alter function atum_private.cloud_model_grant_check_pre_0226(text,uuid,text) rename to cloud_model_grant_check_pre_0384;
create function atum_private.cloud_model_grant_check_pre_0226(p_token_digest text,p_controller uuid,p_credential_digest text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 if p_controller is null then return jsonb_build_object('state','revoked'); end if;
 return atum_private.job_model_grant_check(p_token_digest,p_controller,p_credential_digest);
end $$;
create or replace function atum_private.job_model_grant_policy(
  p_token_digest text,p_controller uuid,p_result jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare result jsonb; g atum_private.cloud_model_grants; mp atum_private.matrix_model_policy; google_state text;
begin
  result:=p_result;
  if result->>'state'<>'active' then return result; end if;
  select * into g from atum_private.cloud_model_grants
    where token_digest=p_token_digest and controller is not distinct from p_controller for share;
  if g.token_digest is null then return jsonb_build_object('state','revoked'); end if;
  if g.model_source<>'atum' then return jsonb_build_object('state','revoked'); end if;
  google_state:=atum_private.google_route_state(g.owner,g.agent);
  if g.model_alias='google-protected' then
    if google_state='none' or g.aliases<>'["google-protected"]'::jsonb
      or g.model_choice<>'google-protected' or g.model_effort<>'medium'
      or g.model_policy_digest<>'ec29ded74774b309aebda8ab979bb2c77a827965d9be34eec92612f8a9af520c'
      or g.model_context_tokens<>1032192 or g.model_output_tokens<>16384
      or g.model_max_turn_micro_protons<>least(17040015360,g.ceiling_micro_protons)
    then return jsonb_build_object('state','revoked'); end if;
    return (result-'aliases') || jsonb_build_object(
      'aliases',jsonb_build_array('google-protected'),'alias','google-protected',
      'model','google-protected','googlePolicy','limited_use_v1','latchState',google_state,
      'contextBudget',1032192,'outputBudget',16384,
      'maxTurnMicroProtons',g.model_max_turn_micro_protons);
  end if;
  select * into mp from atum_private.matrix_model_policy where singleton and active for share;
  if mp.singleton is null
      or not atum_private.cloud_digest_equal(g.model_policy_digest,mp.policy_digest)
      or g.aliases<>jsonb_build_array(g.model_alias)
      or not exists(select 1 from atum_private.matrix_model_catalog c
        where c.alias=g.model_choice and c.active and c.context_tokens=g.model_context_tokens
          and c.max_output_tokens=g.model_output_tokens and g.model_max_turn_micro_protons<=c.max_turn_micro_protons
          and c.efforts @> jsonb_build_array(g.model_effort)) then
    return jsonb_build_object('state','revoked');
  end if;
  return (result-'aliases') || jsonb_build_object(
    'aliases',jsonb_build_array(g.model_alias),'alias',g.model_alias,'model',g.model_choice,
    'effort',g.model_effort,'policyDigest',g.model_policy_digest,
    'contextBudget',g.model_context_tokens,'outputBudget',g.model_output_tokens,
    'maxTurnMicroProtons',g.model_max_turn_micro_protons);
end $$;

create function atum.matrix_agent_job_model_grant_check(p_owner uuid,p_assistant uuid,p_input jsonb,
  p_signer_key_id text,p_signature_valid boolean)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum.assistants; p atum_private.agent_home_placements; e record; verdict jsonb; result jsonb; reason text;
begin
  if not atum_private.json_keys_exact(p_input,array['meta','home','request'])
    or p_input#>>'{meta,signer}' is distinct from 'mac_executor'
    or p_input#>>'{meta,signerKeyId}' is distinct from p_signer_key_id
    or not coalesce(p_signature_valid,false)
    or not atum_private.json_keys_exact(p_input->'request',array['tokenDigest'])
    or coalesce(p_input#>>'{request,tokenDigest}','') !~ '^[a-f0-9]{64}$'
  then raise exception 'matrix_denied' using detail='request_invalid'; end if;
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  select * into a from atum.assistants where id=p_assistant and owner_principal=p_owner and status='active';
  if not found then raise exception 'matrix_denied'; end if;
  select * into p from atum_private.agent_home_placements
    where owner_principal=p_owner and agent_principal=a.principal for update;
  if not found or p.location_kind<>'mac'
    or p.location_device_service_id::text is distinct from p_input#>>'{meta,deviceServiceId}'
  then return jsonb_build_object('profile','atum.mac-job-fire/1','code','lease_lost','detail',jsonb_build_object('kind','placement_authority','reason','wrong_signer_location')); end if;
  -- Use D1's existing operation-free fence predicate; this does not publish anything.
  perform 1 from atum_private.matrix_executor_leases where agent=a.principal for share;
  verdict:=atum.agent_home_authority_admit(p_owner,a.principal,'unledgered_publication',
    p_input->'home',p_signer_key_id,p_signature_valid);
  if verdict->>'outcome' is distinct from 'accepted' then
    return jsonb_build_object('profile','atum.mac-job-fire/1','code',case when verdict->>'reason' in ('stale_home_epoch','stale_executor_term','wrong_lease','lease_expired','wrong_signer_location','move_in_progress') then 'lease_lost' else verdict->>'reason' end,'detail',jsonb_build_object('kind','placement_authority','reason',verdict->>'reason'));
  end if;
  select * into e from atum_private.agent_home_current_executor(p_owner,a.principal);
  if not exists(select 1 from atum_private.cloud_model_grants where token_digest=p_input#>>'{request,tokenDigest}'
    and owner=p_owner and agent=a.principal and executor=e.executor and controller is null) then
    return jsonb_build_object('state','revoked'); end if;
  -- The Mac answer for an earlier placement's grant is the typed lease_lost (the shared check says revoked).
  perform atum_private.job_occurrence_fence((select invocation from atum_private.cloud_model_grants
    where token_digest=p_input#>>'{request,tokenDigest}'));
  result:=atum_private.job_model_grant_check(p_input#>>'{request,tokenDigest}',null,null);
  result:=atum_private.job_model_grant_policy(p_input#>>'{request,tokenDigest}',null,result);
  return result;
exception when raise_exception then
 get stacked diagnostics reason=pg_exception_detail;
 if reason in ('stale_home_epoch','stale_executor_term','wrong_lease','lease_expired','wrong_signer_location','move_in_progress','lease_lost') then
   return jsonb_build_object('profile','atum.mac-job-fire/1','code','lease_lost',
     'detail',jsonb_build_object('kind','placement_authority','reason',reason));
 end if;
 raise;
end $$;

revoke all on function atum_private.job_placement(uuid,uuid,uuid) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function atum_private.job_occurrence_fence(uuid) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function atum_private.job_occurrence(uuid,uuid,uuid,uuid,uuid,jsonb) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function atum_private.cloud_controller_occurrence_pre_0226(uuid,text,uuid,jsonb) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function atum_private.cloud_occurrence_complete(uuid,uuid,text,integer) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function atum.matrix_agent_job_occurrence(uuid,uuid,jsonb,text,boolean) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.matrix_agent_job_occurrence(uuid,uuid,jsonb,text,boolean) to service_role;
revoke all on function atum_private.job_model_grant_check(text,uuid,text) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function atum_private.cloud_model_grant_check_pre_0226(text,uuid,text) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function atum_private.job_model_grant_policy(text,uuid,jsonb) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function atum.matrix_agent_job_model_grant_check(uuid,uuid,jsonb,text,boolean) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.matrix_agent_job_model_grant_check(uuid,uuid,jsonb,text,boolean) to service_role;
revoke all on function atum_private.cloud_controller_occurrence_pre_0384(uuid,text,uuid,jsonb) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function atum_private.cloud_occurrence_complete_pre_0384(uuid,uuid,text,integer) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function atum_private.cloud_model_grant_check_pre_0384(text,uuid,text) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
alter function atum_private.matrix_model_eligibility(uuid,uuid,text,text) rename to matrix_model_eligibility_pre_0384;
create function atum_private.matrix_model_eligibility(
  p_owner uuid,p_agent uuid,p_model text,p_grant_alias text
) returns text language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare c atum_private.matrix_model_catalog; mp atum_private.matrix_model_policy;
  dispatch atum_private.cloud_dispatch_policy; enrollment atum_private.cloud_enrollments; access jsonb;
begin
  select * into c from atum_private.matrix_model_catalog where alias=p_model;
  select * into mp from atum_private.matrix_model_policy where singleton;
  if c.alias is null then return 'provider_unavailable'; end if;
  if mp.singleton is null or not mp.active then return 'policy_disabled'; end if;
  if not c.active then return 'provider_unavailable'; end if;
  select * into dispatch from atum_private.cloud_dispatch_policy where singleton and active;
  if dispatch.singleton is null then return 'policy_disabled'; end if;
  if not exists(select 1 from jsonb_array_elements_text(dispatch.aliases) value where value=p_grant_alias) then
    return 'model_not_allowed';
  end if;
  select * into enrollment from atum_private.cloud_enrollments
    where owner=p_owner and agent=p_agent and kind='cloud' and state='active' and trust='trusted'
    order by created_at desc limit 1;
  if enrollment.id is null and not exists(
    select 1 from atum_private.cloud_model_grants g
    join atum_private.cloud_occurrences o on o.id=g.invocation and o.state='dispatched'
    join atum_private.agent_home_placements h on h.owner_principal=g.owner and h.agent_principal=g.agent
    where g.owner=p_owner and g.agent=p_agent and g.controller is null and g.enrollment is null
      and g.stopped_at is null and g.expires_at>clock_timestamp()
      and h.location_kind='mac' and h.state='active'
      and o.placement_authority->>'homeId'=h.home_id::text
      and o.placement_authority->>'homeEpoch'=h.home_epoch::text
  ) then return 'cloud_unavailable'; end if;
  access:=atum.cloud_entitlement(p_owner);
  if access->>'effective'='none' then return 'entitlement_required'; end if;
  if enrollment.id is not null and not atum_private.cloud_consent_current(p_owner,'cloud',enrollment.disclosure_version) then return 'consent_required'; end if;
  return null;
end $$;

revoke all on function atum_private.matrix_model_eligibility(uuid,uuid,text,text),atum_private.matrix_model_eligibility_pre_0384(uuid,uuid,text,text) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
-- N7a3: expose the existing D1 replay ledger to the verified Shell transport.
-- Separate admission deliberately burns a nonce on a later RPC/network failure.
-- Retries must re-sign; operation idempotency remains in the original job ledger.
create function atum.matrix_agent_job_replay_admit(p_owner uuid,p_assistant uuid,p_device uuid,
  p_signer_key_id text,p_signature_valid boolean,p_replay jsonb)
returns text language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if not coalesce(p_signature_valid,false)
    or not exists(select 1 from atum.assistants where id=p_assistant and owner_principal=p_owner and status='active')
    or atum.agent_home_mac_executor_key(p_owner,p_device,p_signer_key_id) is null
  then raise exception 'matrix_denied'; end if;
  return atum_private.agent_home_replay_admit(p_device,p_signer_key_id,p_replay);
end $$;
revoke all on function atum.matrix_agent_job_replay_admit(uuid,uuid,uuid,text,boolean,jsonb)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.matrix_agent_job_replay_admit(uuid,uuid,uuid,text,boolean,jsonb) to service_role;

-- N7a4: per-agent service-managed canary on the existing sweep settings row (0316).
-- No owner RPC accepts this field; missing settings means selected=false.
alter table atum_private.agent_sweep_state add column mac_jobs_selected boolean not null default false;
-- Keep table writes private: its existing constraints call private helpers. Operators
-- use this service-only setter; no MAS/owner route exposes it.
create function atum.matrix_agent_job_canary_set(p_owner uuid,p_assistant uuid,p_selected boolean)
returns void language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum.assistants;
begin
 if p_selected is null then raise exception 'matrix_invalid'; end if;
 if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
 select * into a from atum.assistants where id=p_assistant and owner_principal=p_owner and status='active';
 if not found then raise exception 'matrix_denied'; end if;
 perform pg_advisory_xact_lock(hashtextextended('atum.agent-sweep-state:'||a.principal::text,316));
 -- The canary gates activation only. Activation is one-way (N5's external generation, N6's
 -- native sweep): once it ran, the legacy Mac sweep claim needs a native arm and legacy
 -- routine claims are skipped, so turning the canary off would silently stop the agent's jobs.
 -- To stop Mac execution after activation, move the agent home instead.
 if not p_selected and exists(select 1 from atum_private.agent_sweep_state where agent=a.principal and mac_jobs_selected)
   and (exists(select 1 from atum_private.agent_sweep_state where agent=a.principal and native_job_active)
     or exists(select 1 from atum_private.agent_jobs where agent=a.principal and execution_generation>0))
 then raise exception 'matrix_conflict' using errcode='PT409',detail='already_activated'; end if;
 perform atum_private.agent_sweep_ensure_v11(p_owner,p_assistant);
 update atum_private.agent_sweep_state set mac_jobs_selected=p_selected where agent=a.principal and mac_jobs_selected<>p_selected;
end $$;
revoke all on function atum.matrix_agent_job_canary_set(uuid,uuid,boolean) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.matrix_agent_job_canary_set(uuid,uuid,boolean) to service_role;
create function atum_private.agent_job_reconcile(p_agent uuid) returns void
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare j atum_private.agent_jobs;
begin
  if atum_private.agent_routine_legacy_state(p_agent)<>'clear'
  then raise exception 'matrix_denied' using detail='legacy_present'; end if;
  update atum_private.agent_jobs set execution_generation=greatest(execution_generation,1),
    clock_state='external',updated_at=clock_timestamp()
    where agent=p_agent and deleted_at is null and (execution_generation<1 or clock_state<>'external');
  for j in select x.* from atum_private.agent_jobs x where x.agent=p_agent
      and x.deleted_at is null for update loop
    perform atum_private.agent_job_arm_reconcile(j.job_id);
  end loop;
end $$;
create or replace function atum.cloud_controller_agent_job_reconcile_pre_0381(
  p_controller uuid,p_executor uuid,p_credential_digest text,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare a atum.assistants; l atum_private.matrix_executor_leases; j atum_private.agent_jobs;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or not atum_private.json_keys_exact(p_input,array['profile','operation','leaseToken'])
    or p_input->>'profile'<>'atum.controller-job-reconcile/1'
    or p_input->>'operation'<>'reconcile' or not atum_private.json_uuid(p_input->'leaseToken')
  then raise exception 'matrix_invalid' using errcode='22023',detail='invalid'; end if;
  a:=atum_private.cloud_controller_assistant(p_controller,p_executor,p_credential_digest);
  select * into l from atum_private.matrix_executor_leases where agent=a.principal
    and executor=p_executor and token=(p_input->>'leaseToken')::uuid
    and expires_at>clock_timestamp() for share;
  if not found then raise exception 'matrix_denied' using detail='stale_term'; end if;
  perform atum_private.agent_job_reconcile(a.principal);
  return atum.cloud_controller_agent_jobs(p_controller,p_executor,p_credential_digest);
end $fn$;

create function atum.matrix_agent_job_snapshot(p_owner uuid,p_assistant uuid,p_input jsonb,
  p_signer_key_id text,p_signature_valid boolean)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum.assistants; p atum_private.agent_home_placements; e record; verdict jsonb; result jsonb; reason text;
begin
  if not atum_private.json_keys_exact(p_input,array['meta','home','profile'])
    or p_input#>>'{meta,signer}' is distinct from 'mac_executor'
    or p_input#>>'{meta,signerKeyId}' is distinct from p_signer_key_id
    or not coalesce(p_signature_valid,false)
    or p_input->>'profile' is distinct from 'atum.mac-job-snapshot/1'
  then raise exception 'matrix_denied' using detail='request_invalid'; end if;
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  select * into a from atum.assistants where id=p_assistant and owner_principal=p_owner and status='active';
  if not found then raise exception 'matrix_denied'; end if;
  -- The canary gates only first activation. N5/N6 activation is one-way, so an agent
  -- already carrying an external generation or native sweep must stay selected after
  -- it moves to this Mac even when this Mac never selected the canary.
  if not exists(select 1 from atum_private.agent_sweep_state where agent=a.principal
      and (mac_jobs_selected or native_job_active))
    and not exists(select 1 from atum_private.agent_jobs where agent=a.principal
      and deleted_at is null and execution_generation>0)
  then
    return jsonb_build_object('profile','atum.mac-job-snapshot/1','selected',false,'generation',null,'managedJobIds','[]'::jsonb);
  end if;
  select * into p from atum_private.agent_home_placements
    where owner_principal=p_owner and agent_principal=a.principal for update;
  if not found or p.location_kind<>'mac'
    or p.location_device_service_id::text is distinct from p_input#>>'{meta,deviceServiceId}'
  then return jsonb_build_object('profile','atum.mac-job-fire/1','code','lease_lost','detail',jsonb_build_object('kind','placement_authority','reason','wrong_signer_location')); end if;
  -- Use D1's existing operation-free fence predicate; this does not publish anything.
  perform 1 from atum_private.matrix_executor_leases where agent=a.principal for share;
  verdict:=atum.agent_home_authority_admit(p_owner,a.principal,'unledgered_publication',
    p_input->'home',p_signer_key_id,p_signature_valid);
  if verdict->>'outcome' is distinct from 'accepted' then
    return jsonb_build_object('profile','atum.mac-job-fire/1','code',case when verdict->>'reason' in ('stale_home_epoch','stale_executor_term','wrong_lease','lease_expired','wrong_signer_location','move_in_progress') then 'lease_lost' else verdict->>'reason' end,'detail',jsonb_build_object('kind','placement_authority','reason',verdict->>'reason'));
  end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.agent-sweep-state:'||a.principal::text,316));
  perform atum_private.agent_job_reconcile(a.principal);
  perform atum_private.agent_sweep_ensure_v11(a.owner_principal,a.id);
  update atum_private.agent_sweep_state set native_job_active=true where agent=a.principal and not native_job_active;
  select jsonb_build_object('profile','atum.mac-job-snapshot/1','selected',true,
    'generation',encode(extensions.digest(convert_to(coalesce(jsonb_agg(jsonb_build_array(job_id,definition_digest,execution_generation,enabled) order by job_id),'[]'::jsonb)::text,'UTF8'),'sha256'),'hex'),
    'managedJobIds',coalesce(jsonb_agg(job_id order by job_id),'[]'::jsonb)) into result
    from atum_private.agent_jobs where agent=a.principal and deleted_at is null;
  return result;
end $$;
revoke all on function atum_private.agent_job_reconcile(uuid),atum.matrix_agent_job_snapshot(uuid,uuid,jsonb,text,boolean)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.matrix_agent_job_snapshot(uuid,uuid,jsonb,text,boolean) to service_role;

-- Gateway resolves the assistant from the signed agent fence, never a client owner hint.
create function atum.matrix_agent_job_gateway_context(p_owner uuid,p_agent uuid,p_device uuid,p_key text)
returns jsonb language sql security definer set search_path=pg_catalog,pg_temp as $$
 select jsonb_build_object('assistantId',a.id,'key',atum.agent_home_mac_executor_key(p_owner,p_device,p_key))
 from atum.assistants a where a.owner_principal=p_owner and a.principal=p_agent and a.status='active';
$$;
revoke all on function atum.matrix_agent_job_gateway_context(uuid,uuid,uuid,text) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.matrix_agent_job_gateway_context(uuid,uuid,uuid,text),
 atum.matrix_agent_job_replay_admit(uuid,uuid,uuid,text,boolean,jsonb),
 atum.matrix_agent_job_model_grant_check(uuid,uuid,jsonb,text,boolean) to ledger_service;

-- Store's existing protected-prefix path also needs an occurrence binding (not a Matrix invocation).
create function atum.matrix_agent_job_store_binding(p_owner uuid,p_token_digest text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare result jsonb;
begin
 if atum_private.job_model_grant_check(p_token_digest,null,null)->>'state' is distinct from 'active' then
   raise exception 'matrix_denied' using errcode='42501'; end if;
 select jsonb_build_object('owner',g.owner,'assistantId',a.id,'executorId',g.executor,'conversationId',o.room)
 into result from atum_private.cloud_model_grants g
 join atum_private.cloud_occurrences o on o.id=g.invocation
 join atum.assistants a on a.principal=g.agent and a.owner_principal=g.owner and a.status='active'
 where g.owner=p_owner and g.token_digest=p_token_digest and g.controller is null;
 if result is null then raise exception 'matrix_denied' using errcode='42501'; end if;
 return result;
end $$;
revoke all on function atum.matrix_agent_job_store_binding(uuid,text) from public,anon,authenticated,service_role,atum_drive_ingress;
grant execute on function atum.matrix_agent_job_store_binding(uuid,text) to ledger_service;
commit;
