-- Complete the frozen v1 local-first lease policy, disabled until rollout.
-- No prompt text, heartbeat authority, occurrence/reset or reader capability.
begin;
alter table atum.matrix_executors add column host_device text
  check (host_device ~ '^[!-~]{1,255}$');
alter table atum_private.cloud_lease_generations add column selection_reason text not null default 'only_eligible'
  check (selection_reason in ('only_eligible','preferred_surface','holder_retained','fallback'));
create table atum_private.matrix_lease_selection_policy (
  singleton boolean primary key default true check(singleton),
  enabled boolean not null default false
);
insert into atum_private.matrix_lease_selection_policy(enabled) values(false);
create table atum_private.matrix_lease_attempts (
  executor uuid primary key references atum.matrix_executors(id) on delete restrict,
  owner uuid not null references atum.principals(id) on delete restrict,
  agent uuid not null references atum.principals(id) on delete restrict,
  attempted_at timestamptz not null,
  readiness jsonb
);
create index matrix_lease_attempts_agent on atum_private.matrix_lease_attempts(agent,attempted_at);
create table atum_private.matrix_answering_preferences (
  agent uuid primary key references atum.principals(id) on delete restrict,
  owner uuid not null references atum.principals(id) on delete restrict,
  sender_device text not null check(length(sender_device) between 1 and 255),
  room text not null,
  event text not null,
  observed_at timestamptz not null
);
alter table atum_private.matrix_lease_selection_policy enable row level security;
alter table atum_private.matrix_lease_attempts enable row level security;
alter table atum_private.matrix_answering_preferences enable row level security;
revoke all on atum_private.matrix_lease_selection_policy,atum_private.matrix_lease_attempts,
  atum_private.matrix_answering_preferences from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

create function atum.matrix_local_executor_capabilities(p_owner uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  return '{"protocol":2,"hostDevice":true}'::jsonb;
end $$;

-- Reuse the bounded begin/finish state machine. Creation alone binds the host.
create function atum.matrix_local_executor_begin(p_owner uuid,p_executor uuid,p_action text,p_agent uuid,p_host_device text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r jsonb;
begin
  if p_action<>'enroll' or p_action is null or p_host_device is null or p_host_device !~ '^[!-~]{1,255}$'
    then raise exception 'matrix_invalid'; end if;
  if exists(select 1 from atum.matrix_executors where id=p_executor and kind<>'local') then raise exception 'matrix_denied'; end if;
  r:=atum_private.matrix_executor_begin(p_owner,p_executor,p_action,null,null,p_agent);
  if r->>'action'='create' then
    update atum.matrix_executors set host_device=p_host_device where id=p_executor and owner=p_owner and kind='local';
  end if;
  return r;
end $$;

-- Read-only eligibility: never call CM's mutating entitlement status while holding
-- an agent lock. Cloud acquire itself still checks the authoritative CM function.
create function atum_private.matrix_preferred_executor(p_owner uuid,p_agent uuid,p_sender text)
returns table(executor uuid,until_at timestamptz,eligible_count bigint)
language sql security definer set search_path=pg_catalog,pg_temp as $$
  with eligible as (
    select x.id,x.kind,x.host_device,t.attempted_at,least(x.expires_at,t.attempted_at+interval '60 seconds') until_at
    from atum_private.matrix_lease_attempts t join atum.matrix_executors x on x.id=t.executor
    where t.owner=p_owner and t.agent=p_agent and x.owner=p_owner and x.agent=p_agent
      and x.state='active' and x.expires_at>clock_timestamp() and t.attempted_at>clock_timestamp()-interval '60 seconds'
      and (x.kind='local' or (x.kind='cloud' and exists(
        select 1 from atum_private.cloud_enrollments e
          join atum_private.cloud_controllers c on c.id=e.controller and c.active
          join atum_private.cloud_runtime_revisions v on v.active and v.revision=t.readiness->>'runtimeRevision'
            and v.capabilities=t.readiness->'capabilities' and v.definition_revision=(t.readiness->>'definitionRevision')::integer
        where e.executor=x.id and e.owner=p_owner and e.agent=p_agent and e.kind='cloud' and e.state='active' and e.trust='trusted'
          and atum_private.cloud_consent_current(e.owner,e.kind,e.disclosure_version)
          and (exists(select 1 from atum.cloud_trials ct where ct.owner=p_owner and
                (ct.state='preparing' or ct.state='active' and ct.ends_at>clock_timestamp()))
            or exists(select 1 from atum.cloud_paid_access cp where cp.owner=p_owner and cp.paid_through>clock_timestamp()))
      )))
  ) select id,until_at,count(*) over() from eligible
    order by case when kind='local' and host_device=p_sender then 0 when kind='cloud' then 1 else 2 end,
      attempted_at desc,id limit 1;
$$;
create function atum_private.matrix_cloud_holder_busy(p_agent uuid,p_executor uuid,p_term uuid) returns boolean
language sql security definer set search_path=pg_catalog,pg_temp as $$
  select exists(select 1 from atum.matrix_invocations where agent=p_agent and executor=p_executor and lease_token=p_term
    and expires_at>clock_timestamp() and (state in ('claimed','dispatched') or state='completed' and published_event is null and not exists(select 1 from atum_private.cloud_invocation_outcomes o where o.invocation=fence and o.outcome<>'answered')));
$$;

create or replace function atum_private.matrix_executor_lease_selected(p_owner uuid,p_input jsonb,p_cloud boolean,p_readiness jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum.matrix_executors; a atum.matrix_agents; l atum_private.matrix_executor_leases;
  op text:=p_input->>'operation'; ex uuid; v_now timestamptz; v2 boolean:=p_input->'protocol'='2'::jsonb;
  enabled boolean; preferred record; sender text; old_token uuid; v_generation bigint; yielding boolean:=false; reason text;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object' or op is null or op not in ('acquire','release')
    or coalesce(p_input->>'executorId','') !~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
    or (p_input ? 'protocol' and not coalesce(v2,false))
    or (p_input ? 'leaseToken' and (not coalesce(v2,false) or coalesce(p_input->>'leaseToken','') !~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'))
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('operation','executorId','protocol','leaseToken'))
    then raise exception 'matrix_invalid'; end if;
  ex:=(p_input->>'executorId')::uuid;
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  -- Serialize first activation with all acquisition and invocation admission.
  select m.* into a from atum.matrix_executors x join atum.matrix_agents m on m.principal=x.agent and m.owner=x.owner
    join atum.assistants s on s.principal=m.principal and s.owner_principal=m.owner and s.status='active'
    where x.id=ex and x.owner=p_owner and m.app_id is null for update of m;
  if not found then raise exception 'matrix_denied'; end if;
  perform 1 from atum.principals where id=a.principal and kind='agent' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  select * into e from atum.matrix_executors where id=ex and owner=p_owner for share;
  v_now:=clock_timestamp();
  if not found or e.state<>'active' or e.expires_at is null or e.expires_at<=v_now or e.agent<>a.principal or (p_cloud and e.kind<>'cloud') or (op='acquire' and not p_cloud and e.kind<>'local'
      and exists(select 1 from atum_private.matrix_lease_selection_policy s where s.enabled))
    then raise exception 'matrix_denied'; end if;
  select * into l from atum_private.matrix_executor_leases where agent=a.principal for update;

  if not coalesce(v2,false) and a.answering_boundary is not null then
    return jsonb_build_object('held',false,'reason','upgrade_required');
  end if;
  if op='release' then
    delete from atum_private.matrix_executor_leases where agent=a.principal and executor=ex
      and (not coalesce(v2,false) or token::text=p_input->>'leaseToken');
    return jsonb_build_object('held',false);
  end if;
  if v2 and a.answering_boundary is null then
    -- Old local-only dispatches cannot be recovered. Do not scan before their
    -- final lease has expired, and do not allow an old client to renew it.
    a.answering_boundary:=greatest(v_now,l.expires_at);
    update atum.matrix_agents set answering_boundary=a.answering_boundary where principal=a.principal;
  end if;
  if v2 and a.answering_boundary>v_now then
    return jsonb_build_object('held',false,'until',floor(extract(epoch from a.answering_boundary)*1000));
  end if;
  if v2 and p_input ? 'leaseToken' and (l.token is null or l.token::text<>p_input->>'leaseToken' or l.executor<>ex or l.expires_at<=v_now) then
    return jsonb_build_object('held',false,'reason','stale_term');
  end if;
  select null::uuid as executor,null::timestamptz as until_at,1::bigint as eligible_count into preferred;
  select s.enabled into enabled from atum_private.matrix_lease_selection_policy s where singleton;
  if coalesce(v2,false) and (p_cloud or e.kind='local') then
    insert into atum_private.matrix_lease_attempts(executor,owner,agent,attempted_at,readiness)
      values(ex,p_owner,a.principal,v_now,p_readiness)
      on conflict(executor) do update set attempted_at=excluded.attempted_at,readiness=excluded.readiness;
  end if;
  if enabled and v2 then
    select sender_device into sender from atum_private.matrix_answering_preferences where agent=a.principal and owner=p_owner;
    select * into preferred from atum_private.matrix_preferred_executor(p_owner,a.principal,sender);
    if (l.executor is null or l.expires_at<=v_now) and preferred.executor is distinct from ex then
      return jsonb_build_object('held',false,'until',floor(extract(epoch from coalesce(preferred.until_at,v_now+interval '60 seconds'))*1000))
        || case when p_cloud then jsonb_build_object('reason','not_preferred') else '{}'::jsonb end;
    end if;
    yielding:=p_cloud and l.executor=ex and l.expires_at>v_now and preferred.executor is distinct from ex
      and not atum_private.matrix_cloud_holder_busy(a.principal,ex,l.token);
  end if;
  old_token:=l.token;
  if l.executor is not null and l.executor<>ex and l.expires_at>v_now then
    return jsonb_build_object('held',false,'until',floor(extract(epoch from l.expires_at)*1000));
  end if;
  insert into atum_private.matrix_executor_leases as current_lease(agent,owner,executor,device,acquired_at,expires_at)
    values(a.principal,p_owner,ex,e.device,v_now,least(e.expires_at,v_now+interval '90 seconds'))
    on conflict(agent) do update set owner=excluded.owner,executor=excluded.executor,device=excluded.device,
      acquired_at=case when current_lease.executor=ex and current_lease.expires_at>v_now then current_lease.acquired_at else v_now end,
      token=case when current_lease.executor=ex and current_lease.expires_at>v_now then current_lease.token else gen_random_uuid() end,
      expires_at=excluded.expires_at returning * into l;
  reason:=case when old_token=l.token then 'holder_retained'
    when coalesce(preferred.eligible_count,1)=1 then 'only_eligible'
    when e.host_device=sender or (p_cloud and not exists(select 1 from atum.matrix_executors sx
      where sx.owner=p_owner and sx.agent=a.principal and sx.kind='local' and sx.host_device=sender))
      then 'preferred_surface' else 'fallback' end;
  if old_token is distinct from l.token then
    insert into atum_private.cloud_lease_generations(agent,generation,selection_reason) values(a.principal,1,reason)
      on conflict(agent) do update set generation=atum_private.cloud_lease_generations.generation+1,selection_reason=excluded.selection_reason
      returning generation into v_generation;
  else
    select generation into v_generation from atum_private.cloud_lease_generations where agent=a.principal;
  end if;
  return jsonb_build_object('held',true,'executorId',ex,'acquiredAt',floor(extract(epoch from l.acquired_at)*1000),
    'expiresAt',floor(extract(epoch from l.expires_at)*1000)) || case when v2 then
    jsonb_build_object('leaseToken',l.token,'boundary',ceil(extract(epoch from a.answering_boundary)*1000)) else '{}'::jsonb end || case when p_cloud then jsonb_build_object('selection',jsonb_build_object(
      'generation',coalesce(v_generation,1),'reason',reason,'yield',coalesce(yielding,false))) else '{}'::jsonb end;
end $$;

create or replace function atum.matrix_executor_lease(p_owner uuid,p_input jsonb) returns jsonb
language sql security definer set search_path=pg_catalog,pg_temp as $$
  select atum_private.matrix_executor_lease_selected(p_owner,p_input,false,null);
$$;

create or replace function atum.cloud_controller_lease(p_controller uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments; x atum.matrix_executors; r jsonb; access jsonb; old_token uuid; new_token uuid;
  v_generation bigint; readiness jsonb:=p_input->'readiness';
begin
  if p_input is null or jsonb_typeof(p_input)<>'object' or p_input->'protocol'<>'3'::jsonb
    or p_input->>'operation' not in ('acquire','release')
    or coalesce(p_input->>'executorId','') !~ '^[0-9a-fA-F-]{36}$'
    or (p_input->>'operation'='acquire' and (readiness is null or jsonb_typeof(readiness)<>'object'
      or coalesce(readiness->>'runtimeRevision','') !~ '^[a-f0-9]{10,64}$'
      or jsonb_typeof(readiness->'capabilities')<>'array' or coalesce((readiness->>'definitionRevision')::integer,0)<1
      or exists(select 1 from jsonb_object_keys(readiness) k where k not in ('runtimeRevision','capabilities','definitionRevision'))))
    or (p_input->>'operation'='release' and coalesce(p_input->>'leaseToken','') !~ '^[0-9a-fA-F-]{36}$')
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('operation','executorId','protocol','readiness','leaseToken'))
  then raise exception 'matrix_invalid'; end if;
  if not atum_private.cloud_owner_serial((select owner from atum_private.cloud_enrollments where executor=(p_input->>'executorId')::uuid and controller=p_controller)) then return jsonb_build_object('held',false,'reason','not_eligible'); end if;
  select * into e from atum_private.cloud_enrollments where executor=(p_input->>'executorId')::uuid and controller=p_controller for update;
  if not found or e.kind<>'cloud' or e.state<>'active' or e.trust<>'trusted' then return jsonb_build_object('held',false,'reason','not_eligible'); end if;
  access:=atum.cloud_entitlement(e.owner);
  if access->>'effective'='none' then return jsonb_build_object('held',false,'reason',coalesce(access->>'reason','entitlement_required')); end if;
  if not atum_private.cloud_consent_current(e.owner,e.kind,e.disclosure_version) then return jsonb_build_object('held',false,'reason','consent_required'); end if;
  if p_input->>'operation'='acquire' and not exists(select 1 from atum_private.cloud_runtime_revisions v
      where v.active and v.revision=readiness->>'runtimeRevision' and v.capabilities=readiness->'capabilities'
        and v.definition_revision=(readiness->>'definitionRevision')::integer)
  then return jsonb_build_object('held',false,'reason','upgrade_required'); end if;
  select * into x from atum.matrix_executors where id=e.executor for share;
  if x.state<>'active' or x.expires_at<=clock_timestamp() then return jsonb_build_object('held',false,'reason','not_eligible'); end if;
  select token into old_token from atum_private.matrix_executor_leases where agent=e.agent for share;
  r:=atum_private.matrix_executor_lease_selected(e.owner,jsonb_strip_nulls(jsonb_build_object('operation',p_input->>'operation','executorId',e.executor,'protocol',2,'leaseToken',p_input->>'leaseToken')),true,readiness);
  if p_input->>'operation'='release' then
    if not exists(select 1 from atum_private.matrix_executor_leases l where l.agent=e.agent and l.executor=e.executor
        and l.token=(p_input->>'leaseToken')::uuid) then
      delete from atum_private.cloud_file_lease_attestations a where a.agent=e.agent and a.executor=e.executor
        and a.lease_token=(p_input->>'leaseToken')::uuid;
    end if;
    return r;
  end if;
  if r->>'held'<>'true' then return r; end if;
  new_token:=(r->>'leaseToken')::uuid;
  insert into atum_private.cloud_file_lease_attestations(agent,executor,lease_token,runtime_revision,definition_revision,capabilities)
    values(e.agent,e.executor,new_token,readiness->>'runtimeRevision',(readiness->>'definitionRevision')::integer,readiness->'capabilities')
    on conflict(agent) do update set executor=excluded.executor,lease_token=excluded.lease_token,runtime_revision=excluded.runtime_revision,
      definition_revision=excluded.definition_revision,capabilities=excluded.capabilities,attested_at=clock_timestamp();
  return r;
end $$;
create or replace function atum_private.matrix_invocation_selected(p_owner uuid,p_input jsonb,p_cloud boolean) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum.matrix_agents; l atum_private.matrix_executor_leases; i atum.matrix_invocations;
  op text:=p_input->>'operation'; mode text:=p_input->>'admission'; ex uuid; result jsonb;
  mutation boolean:=op in ('claim','dispatch'); automatic boolean:=mode='automatic';
  v_executor atum.matrix_executors; preferred record; enabled boolean;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or (p_input ? 'protocol' and p_input->'protocol' is distinct from '2'::jsonb)
    or (p_input ? 'admission' and (mode is null or mode not in ('automatic','interactive') or p_input->'protocol' is distinct from '2'::jsonb))
    or (p_input ? 'protocol' and not p_input ? 'admission')
    or (p_input ? 'leaseToken' and (not coalesce(automatic,false) or coalesce(p_input->>'leaseToken','') !~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'))
    then raise exception 'matrix_invalid'; end if;
  ex:=(p_input->>'executorId')::uuid;
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  select m.* into a from atum.matrix_executors x join atum.matrix_agents m on m.principal=x.agent and m.owner=x.owner
    where x.id=ex and x.owner=p_owner and m.app_id is null for update of m;
  if not found then raise exception 'matrix_denied'; end if;
  if mutation and a.answering_boundary is not null and p_input->'protocol' is distinct from '2'::jsonb
    then raise exception 'matrix_denied'; end if;
  if automatic and mutation then
    select * into l from atum_private.matrix_executor_leases where agent=a.principal for update;
    if a.answering_boundary is null or a.answering_boundary>clock_timestamp() or l.executor is distinct from ex
      or l.token::text is distinct from p_input->>'leaseToken' or l.expires_at<=clock_timestamp()
      then raise exception 'matrix_denied'; end if;
  end if;
  -- Locking the existing row also prevents a claimed automatic event being
  -- switched to interactive authority, or vice versa, during takeover.
  select * into i from atum.matrix_invocations where agent=a.principal and room=p_input->>'roomId' and event=p_input->>'eventId' for update;
  if found and mutation and i.admission is not null and i.admission is distinct from mode then
    raise exception 'matrix_denied';
  end if;
  if op='claim' and automatic then
    -- The claim's owner event is attested by the authenticated SDK/controller.
    -- Validate the same mature claim boundary before committing a denial fact.
    select * into v_executor from atum.matrix_executors where id=ex and owner=p_owner and agent=a.principal
      and state='active' and expires_at>clock_timestamp() for share;
    if not found or v_executor.kind<>(case when p_cloud then 'cloud' else 'local' end) or not exists(select 1 from atum.assistants where principal=a.principal and owner_principal=p_owner and status='active')
      or not exists(select 1 from atum.principals where id=a.principal and kind='agent' and state='active') then raise exception 'matrix_denied'; end if;
    if coalesce(p_input->>'roomId','') !~ '^!.+' or length(p_input->>'roomId')>1024
      or coalesce(p_input->>'eventId','') !~ '^\$.+' or length(p_input->>'eventId')>1024
      or coalesce(p_input->>'requestHash','') !~ '^[a-f0-9]{64}$' or coalesce(length(p_input->>'senderDevice'),0) not between 1 and 255
      then raise exception 'matrix_invalid'; end if;
    if i.agent is not null and (i.owner<>p_owner or i.request_hash<>p_input->>'requestHash'
      or i.sender_device<>p_input->>'senderDevice' or i.app_version is distinct from v_executor.app_version or i.link_epoch is distinct from v_executor.link_epoch)
      then raise exception 'matrix_denied'; end if;
    insert into atum_private.matrix_answering_preferences(agent,owner,sender_device,room,event,observed_at)
      values(a.principal,p_owner,p_input->>'senderDevice',p_input->>'roomId',p_input->>'eventId',clock_timestamp())
      on conflict(agent) do update set sender_device=excluded.sender_device,room=excluded.room,event=excluded.event,observed_at=excluded.observed_at;
    select s.enabled into enabled from atum_private.matrix_lease_selection_policy s where singleton;
    if enabled and p_cloud and v_executor.kind='cloud' and (i.agent is null or i.state='claimed' and i.expires_at<=clock_timestamp()) then
      select * into preferred from atum_private.matrix_preferred_executor(p_owner,a.principal,p_input->>'senderDevice');
      if preferred.executor is distinct from ex and exists(select 1 from atum.matrix_executors
        where id=preferred.executor and kind='local' and host_device=p_input->>'senderDevice') then
        -- HTTP translates only this closed private envelope AFTER commit.
        -- An exception here would roll back the surface fact and prevent yield.
        return '{"_cloudError":{"status":403,"reason":"not_preferred"}}'::jsonb;
      end if;
    end if;
  end if;
  result:=atum.matrix_participant_invocation(p_owner,p_input-'protocol'-'admission'-'leaseToken',null,null);
  if automatic and mutation and l.expires_at<=clock_timestamp() then raise exception 'matrix_denied'; end if;
  if op='claim' and result->>'state'='claimed' and mode is not null then
    update atum.matrix_invocations set admission=mode,lease_token=case when automatic then l.token else null end
      where agent=a.principal and room=p_input->>'roomId' and event=p_input->>'eventId';
  elsif op='dispatch' and automatic and i.lease_token is distinct from l.token then
    raise exception 'matrix_denied';
  end if;
  if op='dispatch' and automatic then
    -- The lease's loss signal bounds liveness; the durable dispatched record
    -- prevents replay forever. Do not regress long Hermes turns to a 90s cap.
    update atum.matrix_invocations set expires_at=least(
      (select expires_at from atum.matrix_executors where id=ex),clock_timestamp()+interval '30 minutes')
      where agent=a.principal and room=p_input->>'roomId' and event=p_input->>'eventId'
      returning * into i;
    result:=result||jsonb_build_object('expiresAt',floor(extract(epoch from i.expires_at)*1000));
  end if;
  return result;
end $$;
create or replace function atum.matrix_invocation(p_owner uuid,p_input jsonb) returns jsonb
language sql security definer set search_path=pg_catalog,pg_temp as $$
  select atum_private.matrix_invocation_selected(p_owner,p_input,false);
$$;

create or replace function atum.cloud_controller_invocation(p_controller uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments; r jsonb; b jsonb; raw bytea; token text; token_digest text; key text; subject jsonb;
  grant_expiry timestamptz; access jsonb; policy atum_private.cloud_dispatch_policy; receipts jsonb; v_reservation uuid; v_invocation uuid;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object' or p_input->'protocol'<>'3'::jsonb
    or p_input->>'operation' not in ('claim','dispatch','complete','published')
    or coalesce(p_input->>'executorId','') !~ '^[0-9a-fA-F-]{36}$'
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in
      ('operation','executorId','roomId','eventId','requestHash','senderDevice','protocol','admission','leaseToken','invocationId','publishedEvent','outcome','usage'))
  then raise exception 'matrix_invalid'; end if;
  if p_input->>'operation'='complete' and (p_input->>'outcome' not in ('answered','stopped','failed','uncertain')
      or jsonb_typeof(p_input->'usage')<>'object' or coalesce((p_input->'usage'->>'computeSeconds')::integer,-1)<0
      or exists(select 1 from jsonb_object_keys(p_input->'usage') k where k<>'computeSeconds')) then raise exception 'matrix_invalid'; end if;
  if not atum_private.cloud_owner_serial((select owner from atum_private.cloud_enrollments where executor=(p_input->>'executorId')::uuid and controller=p_controller)) then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  select * into e from atum_private.cloud_enrollments where executor=(p_input->>'executorId')::uuid and controller=p_controller for update;
  if not found or e.kind<>'cloud' or e.state<>'active' or e.trust<>'trusted' then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  access:=atum.cloud_entitlement(e.owner);
  if access->>'effective'='none' then raise exception 'matrix_denied' using detail=coalesce(access->>'reason','entitlement_required'); end if;
  if not atum_private.cloud_consent_current(e.owner,e.kind,e.disclosure_version) then raise exception 'matrix_denied' using detail='consent_required'; end if;
  if p_input->>'operation' in ('claim','dispatch') and exists(select 1 from atum_private.cloud_turn_stops s
    where s.owner=e.owner and s.agent=e.agent and s.room=p_input->>'roomId' and s.event=p_input->>'eventId') then
    raise exception 'matrix_denied' using detail='stopped'; end if;
  if p_input->>'operation'='dispatch' then
    select * into policy from atum_private.cloud_dispatch_policy where singleton and active for share;
    if not found then raise exception 'matrix_denied' using detail='capacity_unavailable'; end if;
  end if;
  r:=atum_private.matrix_invocation_selected(e.owner,(p_input-'protocol'-'outcome'-'usage')||jsonb_build_object('protocol',2),true);
  if r ? '_cloudError' then return r; end if;
  if p_input->>'operation'='complete' then
    v_invocation:=(r->>'invocationId')::uuid;
    select g.reservation into v_reservation from atum_private.cloud_model_grants g where g.invocation=v_invocation for update;
    if v_reservation is null then raise exception 'matrix_denied' using detail='reservation_missing'; end if;
    select coalesce(jsonb_agg(jsonb_build_object('requestKey',request_key,'chargedMicroProtons',charged_micro_protons) order by request_key),'[]'::jsonb)
      into receipts from atum.cloud_admission_model_calls where reservation=v_reservation;
    perform atum.cloud_admission_settle(v_reservation,'complete:'||v_invocation::text,receipts,(p_input->'usage'->>'computeSeconds')::integer);
    insert into atum_private.cloud_invocation_outcomes(invocation,outcome,compute_seconds)
      values(v_invocation,p_input->>'outcome',(p_input->'usage'->>'computeSeconds')::integer)
      on conflict(invocation) do nothing;
    return (r-'capability') || jsonb_build_object('capability','cloud-hermes-turn','outcome',p_input->>'outcome');
  end if;
  if p_input->>'operation'<>'dispatch' then return (r-'capability') || jsonb_build_object('capability','cloud-hermes-turn'); end if;
  subject:=jsonb_build_object('kind','turn','roomId',p_input->>'roomId','eventId',p_input->>'eventId');
  key:='turn:'||(p_input->>'roomId')||':'||(p_input->>'eventId')||':'||e.agent::text;
  b:=atum.cloud_admission_reserve(e.owner,e.agent,subject,key,policy.model_ceiling_micro_protons,policy.compute_seconds);
  if b->>'state'<>'reserved' then raise exception 'matrix_denied' using detail=coalesce(b->>'reason','budget_exhausted'); end if;
  raw:=extensions.gen_random_bytes(32);
  token:=replace(translate(encode(raw,'base64'),'+/','-_'),'=','');
  token_digest:=encode(extensions.digest(token,'sha256'),'hex');
  grant_expiry:=to_timestamp((r->>'expiresAt')::bigint/1000.0);
  insert into atum_private.cloud_model_grants(token_digest,owner,agent,enrollment,executor,controller,invocation,reservation,lease_token,aliases,ceiling_micro_protons,funding,expires_at)
    values(token_digest,e.owner,e.agent,e.id,e.executor,e.controller,(r->>'invocationId')::uuid,(b->>'reservationId')::uuid,(p_input->>'leaseToken')::uuid,
      policy.aliases,(b->>'ceilingMicroProtons')::bigint,b->>'funding',grant_expiry);
  return (r-'capability') || jsonb_build_object('capability','cloud-hermes-turn',
    'grants',jsonb_build_object('model',jsonb_build_object('token',token,'expiresAt',(r->>'expiresAt')::bigint,'aliases',policy.aliases,
      'ceilingMicroProtons',(b->>'ceilingMicroProtons')::bigint,'funding',b->>'funding')),
    'budget',jsonb_build_object('reservationId',b->>'reservationId','funding',b->>'funding','ceilingMicroProtons',(b->>'ceilingMicroProtons')::bigint,
      'computeSeconds',(b->>'computeSeconds')::integer,'firstAdmission',(b->>'firstAdmission')::boolean));
end $$;

revoke all on function atum_private.matrix_invocation_selected(uuid,jsonb,boolean),atum_private.matrix_executor_lease_selected(uuid,jsonb,boolean,jsonb),
  atum_private.matrix_preferred_executor(uuid,uuid,text),atum_private.matrix_cloud_holder_busy(uuid,uuid,uuid)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function atum.matrix_local_executor_capabilities(uuid),atum.matrix_local_executor_begin(uuid,uuid,text,uuid,text)
  from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.matrix_local_executor_capabilities(uuid),atum.matrix_local_executor_begin(uuid,uuid,text,uuid,text) to service_role;
commit;
