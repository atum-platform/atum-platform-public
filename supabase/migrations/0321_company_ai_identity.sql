-- Company AI Release B P3: one company-owned Chief of Staff identity, a
-- separately custodied cloud term, and one combined project-reader/CoS room
-- membership plan.  The public wire is frozen at atum.company-ai/1.
begin;
set local lock_timeout = '10s';

do $guard$
begin
  if to_regclass('atum_private.company_workspaces') is null
    or to_regclass('atum_private.company_channel_manager') is null
    or to_regclass('atum_private.company_project_readers') is null
    or to_regclass('atum_private.agent_home_placements') is null
    or to_regclass('atum_private.cloud_enrollments') is null
    or to_regprocedure('atum_private.cloud_controller_current(uuid,text)') is null
    or to_regprocedure('atum_private.company_project_reader_ready_room(uuid,uuid)') is null
  then
    raise exception '0321 refused: apply company, reader, cloud and agent-home predecessors first';
  end if;
  if to_regclass('atum_private.company_ai_identity_jobs') is not null
    or to_regclass('atum_private.company_ai_agents') is not null
    or to_regprocedure('atum.company_ai_ensure(uuid)') is not null
  then
    raise exception '0321 refused: already applied or partial 0321 state';
  end if;
  if not exists(select 1 from pg_constraint
      where conrelid='atum.matrix_executors'::regclass and conname='matrix_executors_kind_check')
    or not exists(select 1 from pg_constraint
      where conrelid='atum_private.cloud_enrollments'::regclass and conname='cloud_enrollments_kind_check')
    or not exists(select 1 from pg_constraint
      where conrelid='atum_private.cloud_enrollments'::regclass and conname='cloud_enrollments_check')
  then
    raise exception '0321 refused: executor/enrollment constraints differ from the reviewed predecessor';
  end if;
end
$guard$;

alter table atum.matrix_executors
  drop constraint matrix_executors_kind_check,
  add constraint matrix_executors_kind_check
    check(kind in ('local','cloud','owner_reader','company_ai'));
alter table atum_private.cloud_enrollments
  drop constraint cloud_enrollments_kind_check,
  drop constraint cloud_enrollments_check,
  add constraint cloud_enrollments_kind_check
    check(kind in ('cloud','owner_reader','company_ai')),
  add constraint cloud_enrollments_check check(
    (kind in ('cloud','company_ai') and agent is not null)
    or (kind='owner_reader' and agent is null));

-- The reservation exists before the provider user does.  It is the durable
-- recovery key for an interrupted MAS create and preserves agent/executor/home
-- identity across every retry.  The bound row below keeps the frozen compact
-- company_ai_agents shape and can therefore retain real foreign keys.
create table atum_private.company_ai_identity_jobs (
  company uuid primary key references atum_private.company_workspaces(principal),
  agent uuid not null unique references atum.principals(id),
  executor uuid not null unique default gen_random_uuid(),
  enrollment uuid not null unique default gen_random_uuid(),
  home uuid not null unique default gen_random_uuid(),
  request uuid not null unique default gen_random_uuid(),
  username text not null unique check(username ~ '^agent-[a-f0-9]{20}$'),
  device text not null unique default upper('COMPANY_COS_'||gen_random_uuid()::text)
    check(device ~ '^[A-Z0-9_-]{1,128}$'),
  controller uuid references atum_private.cloud_controllers(id),
  state text not null default 'desired' check(state in ('desired','bound','attention')),
  created_at timestamptz not null default clock_timestamp(),
  bound_at timestamptz
);

create table atum_private.company_ai_agents (
  company uuid primary key references atum_private.company_workspaces(principal),
  agent uuid not null unique references atum.matrix_agents(principal),
  executor uuid not null unique references atum.matrix_executors(id),
  enabled boolean not null default true,
  revision bigint not null default 1 check(revision between 1 and 9007199254740991),
  state text not null default 'preparing'
    check(state in ('preparing','ready','paused','attention')),
  assignment_epoch bigint not null default 1
    check(assignment_epoch between 1 and 9007199254740991),
  foreign key(agent,company) references atum.matrix_agents(principal,owner),
  unique(company,agent)
);

create table atum_private.company_ai_leases (
  executor uuid primary key references atum_private.company_ai_agents(executor),
  assignment_epoch bigint not null check(assignment_epoch between 1 and 9007199254740991),
  home_epoch bigint not null check(home_epoch between 1 and 9007199254740991),
  holder uuid not null,
  token text not null unique check(length(token) between 32 and 512 and token ~ '^[A-Za-z0-9_-]+$'),
  generation bigint not null check(generation between 1 and 9007199254740991),
  acquired_at timestamptz not null,
  expires_at timestamptz not null check(expires_at>acquired_at)
);

create table atum_private.company_ai_custody (
  executor uuid not null references atum_private.company_ai_agents(executor),
  assignment_epoch bigint not null check(assignment_epoch between 1 and 9007199254740991),
  home_epoch bigint not null check(home_epoch between 1 and 9007199254740991),
  store_generation bigint not null default 1 check(store_generation between 1 and 9007199254740991),
  generation bigint not null check(generation between 1 and 9007199254740991),
  sealed_ciphertext text not null check(length(sealed_ciphertext) between 1 and 16777216),
  created_at timestamptz not null default clock_timestamp(),
  primary key(executor,assignment_epoch,home_epoch)
);

create table atum_private.company_ai_session_operations (
  operation uuid primary key default gen_random_uuid(),
  executor uuid not null references atum_private.company_ai_agents(executor),
  action text not null check(action in ('create','rotate')),
  assignment_epoch bigint not null check(assignment_epoch between 1 and 9007199254740991),
  home_epoch bigint not null check(home_epoch between 1 and 9007199254740991),
  store_generation bigint not null check(store_generation between 1 and 9007199254740991),
  state text not null default 'pending' check(state in ('pending','committed','uncertain','revoked')),
  session_id text check(session_id is null or session_id ~ '^[A-Za-z0-9]{1,255}$'),
  expires_at timestamptz,
  created_at timestamptz not null default clock_timestamp(),
  updated_at timestamptz not null default clock_timestamp(),
  check(state<>'committed' or session_id is not null and expires_at is not null)
);
create unique index company_ai_one_pending_session
  on atum_private.company_ai_session_operations(executor) where state='pending';

create table atum_private.company_ai_config_requests (
  actor uuid not null references atum.principals(id),
  request uuid not null,
  company uuid not null references atum_private.company_ai_agents(company),
  input jsonb not null,
  result jsonb not null,
  created_at timestamptz not null default clock_timestamp(),
  primary key(actor,request),
  unique(request)
);

create table atum_private.company_ai_channel_memberships (
  company uuid not null,
  channel uuid not null,
  agent uuid not null,
  assignment_epoch bigint not null check(assignment_epoch between 1 and 9007199254740991),
  desired boolean not null,
  reconciled_scope_digest text check(reconciled_scope_digest is null or reconciled_scope_digest ~ '^[a-f0-9]{64}$'),
  room text check(room is null or room ~ '^![!-9;-~]{1,255}:[!-~]{1,255}$'),
  policy_witness text check(policy_witness is null or policy_witness ~ '^[a-f0-9]{64}$'),
  updated_at timestamptz not null default clock_timestamp(),
  primary key(company,channel,agent),
  foreign key(company,channel) references atum_private.company_channels(company,id),
  foreign key(company,agent) references atum_private.company_ai_agents(company,agent),
  check((reconciled_scope_digest is null)=(room is null)),
  check((reconciled_scope_digest is null)=(policy_witness is null))
);
create index company_ai_channel_memberships_work_idx
  on atum_private.company_ai_channel_memberships(company,channel,desired,agent);

-- Observations are distinct from desired authority.  This is the only table an
-- acknowledgement updates directly; desired/excluded sets are always rebuilt
-- from current platform facts.
create table atum_private.company_ai_service_observations (
  company uuid not null,
  channel uuid not null,
  principal uuid not null references atum.principals(id),
  kind text not null check(kind in ('project_reader','company_cos')),
  user_id text not null check(user_id ~ '^@[!-9;-~]{1,255}:[!-~]{1,255}$'),
  membership text not null check(membership in ('join','invite','leave','ban')),
  join_event text check(join_event is null or length(join_event) between 2 and 512 and join_event ~ '^\$[!-~]+$'),
  manager_assignment_epoch bigint not null check(manager_assignment_epoch between 1 and 9007199254740991),
  combined_scope_digest text not null check(combined_scope_digest ~ '^[a-f0-9]{64}$'),
  room text not null check(room ~ '^![!-9;-~]{1,255}:[!-~]{1,255}$'),
  policy_witness text not null check(policy_witness ~ '^[a-f0-9]{64}$'),
  observed_at timestamptz not null default clock_timestamp(),
  primary key(company,channel,principal),
  foreign key(company,channel) references atum_private.company_channels(company,id),
  check((membership='join')=(join_event is not null))
);

alter table atum_private.company_ai_identity_jobs enable row level security;
alter table atum_private.company_ai_agents enable row level security;
alter table atum_private.company_ai_leases enable row level security;
alter table atum_private.company_ai_custody enable row level security;
alter table atum_private.company_ai_session_operations enable row level security;
alter table atum_private.company_ai_config_requests enable row level security;
alter table atum_private.company_ai_channel_memberships enable row level security;
alter table atum_private.company_ai_service_observations enable row level security;
revoke all on atum_private.company_ai_identity_jobs,atum_private.company_ai_agents,
  atum_private.company_ai_leases,atum_private.company_ai_custody,
  atum_private.company_ai_session_operations,atum_private.company_ai_config_requests,
  atum_private.company_ai_channel_memberships,atum_private.company_ai_service_observations
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

create function atum_private.company_ai_current_state(a atum_private.company_ai_agents)
returns text language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select case
    when not a.enabled then 'paused'
    when a.state='attention' then 'attention'
    when x.state in ('revoking','revoked') or e.trust='recovery_needed' then 'attention'
    when x.state='active' and x.expires_at>clock_timestamp() and e.trust='trusted'
      and exists(select 1 from atum_private.company_ai_custody c
        join atum_private.agent_home_placements h on h.agent_principal=a.agent
        where c.executor=a.executor and c.assignment_epoch=a.assignment_epoch
          and c.home_epoch=h.home_epoch and h.state='active') then 'ready'
    else 'preparing' end
  from atum.matrix_executors x
  join atum_private.cloud_enrollments e on e.executor=x.id and e.kind='company_ai'
  where x.id=a.executor and x.owner=a.company and x.agent=a.agent
$$;

create function atum_private.company_ai_view(p_actor uuid,p_company uuid)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum_private.company_ai_agents; m atum.matrix_agents; can_manage boolean;
begin
  perform atum_private.company_role_v13(p_actor,p_company);
  select * into a from atum_private.company_ai_agents where company=p_company;
  select * into m from atum.matrix_agents where owner=p_company and principal=a.agent;
  if a.company is null or m.principal is null then
    raise exception 'matrix_unavailable' using errcode='PT503';
  end if;
  select owner=p_actor into can_manage from atum_private.company_workspaces where principal=p_company;
  return jsonb_build_object('schemaVersion',1,'companyId',p_company,
    'agent',jsonb_build_object('principal',a.agent,'userId',m.matrix_user,'displayName','Chief of Staff'),
    'enabled',a.enabled,'revision',a.revision,'state',atum_private.company_ai_current_state(a),
    'canManage',coalesce(can_manage,false));
end $$;

create function atum.company_ai_ensure(p_company uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare j atum_private.company_ai_identity_jobs; a atum_private.company_ai_agents; agent_id uuid;
  username_value text;
begin
  if p_company is null then raise exception 'matrix_invalid'; end if;
  perform pg_advisory_xact_lock(hashtextextended('company-ai:'||p_company::text,321));
  perform 1 from atum_private.company_workspaces w join atum.principals p on p.id=w.principal
    where w.principal=p_company and w.retired_at is null and p.kind='organization' and p.state='active' for share of w,p;
  if not found then raise exception 'matrix_denied'; end if;
  select * into a from atum_private.company_ai_agents where company=p_company;
  if found then
    return jsonb_build_object('schemaVersion',1,'state','bound','companyId',a.company,
      'agentPrincipal',a.agent,'executorId',a.executor);
  end if;
  select * into j from atum_private.company_ai_identity_jobs where company=p_company;
  if not found then
    insert into atum.principals(kind) values('agent') returning id into agent_id;
    username_value:='agent-'||substr(ledger._fingerprint(
      jsonb_build_array(p_company,gen_random_uuid())),1,20);
    insert into atum_private.company_ai_identity_jobs(company,agent,username)
      values(p_company,agent_id,username_value) returning * into j;
  end if;
  return jsonb_build_object('schemaVersion',1,'state',j.state,'companyId',j.company,
    'agentPrincipal',j.agent,'executorId',j.executor);
end $$;

create function atum_private.company_ai_workspace_enqueue() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  perform atum.company_ai_ensure(new.principal);
  return new;
end $$;
create trigger company_ai_workspace_enqueue
after insert on atum_private.company_workspaces
for each row execute function atum_private.company_ai_workspace_enqueue();

create function atum_private.company_ai_channel_sync() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum_private.company_ai_agents;
begin
  select * into a from atum_private.company_ai_agents where company=new.company;
  if found then
    insert into atum_private.company_ai_channel_memberships(
      company,channel,agent,assignment_epoch,desired
    ) values(new.company,new.id,a.agent,a.assignment_epoch,a.enabled and new.state='active')
    on conflict(company,channel,agent) do update set
      assignment_epoch=excluded.assignment_epoch,desired=excluded.desired,updated_at=clock_timestamp();
  end if;
  return new;
end $$;
create trigger company_ai_channel_sync
after insert or update of state on atum_private.company_channels
for each row execute function atum_private.company_ai_channel_sync();

create function atum_private.company_ai_binding_private(a atum_private.company_ai_agents)
returns jsonb language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare m atum.matrix_agents; x atum.matrix_executors; e atum_private.cloud_enrollments;
  h atum_private.agent_home_placements; j atum_private.company_ai_identity_jobs;
  custody_generation bigint; executor_term bigint;
begin
  select * into m from atum.matrix_agents where owner=a.company and principal=a.agent;
  select * into x from atum.matrix_executors where id=a.executor and owner=a.company and agent=a.agent;
  select * into e from atum_private.cloud_enrollments where executor=a.executor and kind='company_ai';
  select * into h from atum_private.agent_home_placements where owner_principal=a.company and agent_principal=a.agent;
  select * into j from atum_private.company_ai_identity_jobs where company=a.company;
  select coalesce(max(generation),0) into custody_generation from atum_private.company_ai_custody
    where executor=a.executor and assignment_epoch=a.assignment_epoch and home_epoch=h.home_epoch;
  select generation into executor_term from atum_private.cloud_lease_generations where agent=a.agent;
  if m.principal is null or x.id is null or e.id is null or h.home_id is null or j.company is null or executor_term is null then
    raise exception 'matrix_unavailable' using errcode='PT503';
  end if;
  return jsonb_build_object('binding',jsonb_build_object(
      'schemaVersion',1,'owner',jsonb_build_object('kind','company','companyId',a.company),
      'agentPrincipal',a.agent,'agentUserId',m.matrix_user,'executorId',a.executor,'deviceId',x.device,
      'assignmentEpoch',a.assignment_epoch,'assignmentState',case when a.enabled then 'active' else 'draining' end,
      'homeId',h.home_id,'homeEpoch',h.home_epoch,'executorTerm',executor_term,
      'storeGeneration',1,'custodyGeneration',custody_generation,'sessionState',x.state,
      'trustState',case e.trust when 'trusted' then 'active' else e.trust end,
      'capabilityProfile','company_cited_answer'),
    '_issuer',m.issuer,'_masUser',m.mas_user,'_sessionId',x.session_id);
end $$;

-- This work RPC has one private `_identityWork` field consumed and removed by
-- the Shell.  Its HTTP response is parsed against the frozen strict work-page
-- schema and never contains provider identifiers or usernames.
create function atum.company_ai_assignment_work(
  p_controller uuid,p_credential_digest text,p_cursor text default null
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare after_company uuid; work jsonb; items jsonb; next_cursor text;
begin
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest)
    or p_cursor is not null and p_cursor !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$' then
    raise exception 'matrix_denied';
  end if;
  after_company:=p_cursor::uuid;
  update atum_private.company_ai_identity_jobs j set controller=p_controller
    where j.company in (
      select candidate.company from atum_private.company_ai_identity_jobs candidate
      left join atum_private.cloud_controllers current_controller on current_controller.id=candidate.controller
      where candidate.state='desired' and (after_company is null or candidate.company>after_company)
        and (candidate.controller is null or not coalesce(current_controller.active,false)
          or current_controller.retired_at is not null)
      order by candidate.company limit 100
    );
  with page as (
    select j.*,row_number() over(order by j.company) position
    from atum_private.company_ai_identity_jobs j
    where j.controller=p_controller and (after_company is null or j.company>after_company)
    order by j.company limit 101
  )
  select coalesce(jsonb_agg(jsonb_build_object(
      'companyId',p.company,'agentPrincipal',p.agent,'executorId',p.executor,
      'username',p.username,'displayName','Chief of Staff','assignmentEpoch',1
    ) order by p.company) filter(where p.position<=100 and p.state='desired'),'[]'::jsonb),
    case when count(*)>100 then (jsonb_agg(p.company::text order by p.company)
      filter(where p.position=100))->>0 else null end into work,next_cursor from page p;
  with page as (
    select j.company,row_number() over(order by j.company) position
    from atum_private.company_ai_identity_jobs j
    where j.controller=p_controller and (after_company is null or j.company>after_company)
    order by j.company limit 100
  )
  select coalesce(jsonb_agg(atum_private.company_ai_binding_private(a) order by a.company),'[]'::jsonb)
    into items from page p join atum_private.company_ai_agents a on a.company=p.company;
  return jsonb_build_object('schemaVersion',1,'items',items,'nextCursor',next_cursor,'_identityWork',work);
end $$;

create function atum.company_ai_identity_bound(
  p_controller uuid,p_credential_digest text,p_company uuid,p_agent uuid,p_executor uuid,
  p_issuer text,p_mas_user text,p_matrix_user text
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare j atum_private.company_ai_identity_jobs; a atum_private.company_ai_agents;
  w atum_private.company_workspaces; request_hash text;
begin
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest)
    or p_mas_user !~ '^[A-Za-z0-9]{1,64}$'
    or p_matrix_user !~ '^@[!-9;-~]{1,255}:[!-~]{1,255}$' then raise exception 'matrix_denied'; end if;
  perform pg_advisory_xact_lock(hashtextextended('company-ai:'||p_company::text,321));
  select * into w from atum_private.company_workspaces where principal=p_company and retired_at is null for share;
  select * into j from atum_private.company_ai_identity_jobs where company=p_company for update;
  if w.principal is null or j.company is null or j.controller<>p_controller
    or (j.agent,j.executor) is distinct from (p_agent,p_executor) or w.issuer<>p_issuer then
    raise exception 'matrix_denied';
  end if;
  select * into a from atum_private.company_ai_agents where company=p_company;
  if found then
    if (a.agent,a.executor) is distinct from (p_agent,p_executor)
      or not exists(select 1 from atum.matrix_agents m where m.owner=p_company and m.principal=p_agent
        and (m.issuer,m.mas_user,m.matrix_user)=(p_issuer,p_mas_user,p_matrix_user)) then
      raise exception 'matrix_request_conflict' using errcode='PT409';
    end if;
    return atum_private.company_ai_binding_private(a);
  end if;
  perform pg_advisory_xact_lock(hashtextextended(jsonb_build_array(p_issuer,p_mas_user)::text,132));
  perform pg_advisory_xact_lock(hashtextextended('human-matrix-user:'||p_matrix_user,177));
  if exists(select 1 from atum.principal_identities where issuer=p_issuer and subject=p_mas_user)
    or exists(select 1 from atum_private.human_matrix_users
      where matrix_user=p_matrix_user or (issuer=p_issuer and mas_user=p_mas_user))
    or exists(select 1 from atum.matrix_agents
      where matrix_user=p_matrix_user or (issuer=p_issuer and mas_user=p_mas_user))
    or exists(select 1 from atum_private.company_channel_manager
      where matrix_user=p_matrix_user or (issuer=p_issuer and mas_user=p_mas_user))
    or exists(select 1 from atum_private.company_project_readers
      where matrix_user=p_matrix_user or (issuer=p_issuer and mas_user=p_mas_user)) then
    raise exception 'matrix_request_conflict' using errcode='PT409';
  end if;
  insert into atum.matrix_agents(owner,principal,issuer,mas_user,matrix_user)
    values(p_company,p_agent,p_issuer,p_mas_user,p_matrix_user);
  -- matrix_agents' historical personal-assistant trigger is intentionally not
  -- the company-role registry.  Remove its same-transaction default row so the
  -- system CoS consumes no human assistant seat.
  delete from atum.assistants where owner_principal=p_company and principal=p_agent;
  update atum.matrix_agents set answering_mode='cloud',answering_mode_changed_at=clock_timestamp()
    where owner=p_company and principal=p_agent;
  insert into atum.matrix_executors(id,owner,device,operation_id,state,agent,kind)
    values(p_executor,p_company,j.device,gen_random_uuid(),'creating',p_agent,'company_ai');
  request_hash:=ledger._fingerprint(jsonb_build_array(
    p_company,p_agent,p_executor,'company_ai'));
  insert into atum_private.cloud_enrollments(
    id,owner,agent,kind,executor,controller,request_id,request_hash,disclosure_version,state
  ) values(j.enrollment,p_company,p_agent,'company_ai',p_executor,p_controller,j.request,request_hash,1,'provisioning');
  insert into atum_private.cloud_lease_generations(agent,generation,selection_reason)
    values(p_agent,1,'only_eligible');
  insert into atum_private.agent_home_policies(agent_principal,owner_principal,fallback_order)
    values(p_agent,p_company,jsonb_build_array(jsonb_build_object(
      'destination',atum_private.agent_home_location('cloud',null),'enabled',true)));
  insert into atum_private.agent_home_placements(
    home_id,owner_principal,agent_principal,location_kind,home_epoch,placement_revision,
    selected_generation,rollback_floor_generation
  ) values(j.home,p_company,p_agent,'cloud',1,1,1,1);
  insert into atum_private.agent_home_checkpoints(
    checkpoint_id,home_id,owner_principal,agent_principal,generation,parent_generation,
    producing_home_epoch,expected_placement_revision,manifest_sha256,upload_verified,state,committed_at
  ) values(gen_random_uuid(),j.home,p_company,p_agent,1,null,1,1,repeat('0',64),true,'genesis',clock_timestamp());
  insert into atum_private.company_ai_agents(company,agent,executor)
    values(p_company,p_agent,p_executor) returning * into a;
  insert into atum_private.company_ai_channel_memberships(company,channel,agent,assignment_epoch,desired)
    select p_company,c.id,p_agent,a.assignment_epoch,c.state='active'
    from atum_private.company_channels c where c.company=p_company
    on conflict(company,channel,agent) do nothing;
  update atum_private.company_ai_identity_jobs set state='bound',bound_at=clock_timestamp()
    where company=p_company;
  return atum_private.company_ai_binding_private(a);
end $$;

create function atum.company_ai_read(p_actor uuid,p_company uuid) returns jsonb
language sql security definer set search_path=pg_catalog,pg_temp as $$
  select atum_private.company_ai_view(p_actor,p_company)
$$;

create function atum.company_ai_configure(p_actor uuid,p_company uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum_private.company_ai_agents; prior atum_private.company_ai_config_requests;
  request_id uuid; expected_revision bigint; enabled_value boolean; result_value jsonb;
begin
  if p_input is null or not atum_private.json_keys_exact(
      p_input,array['schemaVersion','requestId','expectedRevision','enabled'])
    or p_input->>'schemaVersion'<>'1' or not atum_private.json_uuid(p_input->'requestId')
    or atum_private.json_int(p_input->'expectedRevision',1,9007199254740991) is null
    or jsonb_typeof(p_input->'enabled')<>'boolean' then raise exception 'matrix_invalid'; end if;
  perform atum_private.company_role_v13(p_actor,p_company);
  perform 1 from atum_private.company_workspaces where principal=p_company and owner=p_actor for update;
  if not found then raise exception 'matrix_denied'; end if;
  request_id:=(p_input->>'requestId')::uuid;
  expected_revision:=(p_input->>'expectedRevision')::bigint;
  enabled_value:=(p_input->>'enabled')::boolean;
  perform pg_advisory_xact_lock(hashtextextended(
    'company-ai-config:'||p_actor::text||':'||request_id::text,321));
  select * into prior from atum_private.company_ai_config_requests
    where actor=p_actor and request=request_id;
  if found then
    if prior.company<>p_company or prior.input<>p_input then
      raise exception 'matrix_request_conflict' using errcode='PT409';
    end if;
    return prior.result;
  end if;
  select * into a from atum_private.company_ai_agents where company=p_company for update;
  if not found then raise exception 'matrix_unavailable' using errcode='PT503'; end if;
  if a.revision<>expected_revision then raise exception 'matrix_request_conflict' using errcode='PT409'; end if;
  if a.enabled is distinct from enabled_value then
    update atum_private.company_ai_agents set enabled=enabled_value,revision=revision+1,
      assignment_epoch=assignment_epoch+1,
      state=case when not enabled_value then 'paused'
        when state='attention' then 'attention' else 'preparing' end
      where company=p_company returning * into a;
    delete from atum_private.company_ai_leases where executor=a.executor;
    update atum_private.cloud_lease_generations set generation=generation+1 where agent=a.agent;
    update atum_private.cloud_enrollments set state='provisioning',trust='pending'
      where executor=a.executor and kind='company_ai';
    update atum_private.company_ai_channel_memberships membership set
      assignment_epoch=a.assignment_epoch,
      desired=enabled_value and exists(select 1 from atum_private.company_channels c
        where c.company=membership.company and c.id=membership.channel and c.state='active'),
      updated_at=clock_timestamp() where membership.company=p_company;
  end if;
  result_value:=atum_private.company_ai_view(p_actor,p_company);
  insert into atum_private.company_ai_config_requests(actor,request,company,input,result)
    values(p_actor,request_id,p_company,p_input,result_value);
  return result_value;
end $$;

create function atum_private.company_ai_assert_term(
  p_controller uuid,p_digest text,p_executor uuid,p_assignment_epoch bigint,p_home_epoch bigint,
  p_holder uuid,p_token text
) returns atum_private.company_ai_agents
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum_private.company_ai_agents; l atum_private.company_ai_leases;
begin
  if not atum_private.cloud_controller_current(p_controller,p_digest) then raise exception 'matrix_denied'; end if;
  select agent_row.* into a from atum_private.company_ai_agents agent_row
    join atum_private.cloud_enrollments e on e.executor=agent_row.executor and e.controller=p_controller
      and e.kind='company_ai' and e.state not in ('revoking','revoked')
    join atum_private.agent_home_placements h on h.owner_principal=agent_row.company
      and h.agent_principal=agent_row.agent and h.home_epoch=p_home_epoch and h.state='active'
    where agent_row.executor=p_executor and agent_row.enabled
      and agent_row.assignment_epoch=p_assignment_epoch for share of agent_row,e,h;
  if not found then raise exception 'matrix_denied'; end if;
  select * into l from atum_private.company_ai_leases where executor=p_executor for share;
  if not found or l.assignment_epoch<>p_assignment_epoch or l.home_epoch<>p_home_epoch
    or l.holder<>p_holder or l.token<>p_token or l.expires_at<=clock_timestamp() then
    raise exception 'matrix_denied';
  end if;
  return a;
end $$;

create function atum.company_ai_controller(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_resource text,p_input jsonb
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum_private.company_ai_agents; h atum_private.agent_home_placements;
  l atum_private.company_ai_leases; c atum_private.company_ai_custody;
  x atum.matrix_executors; enrollment atum_private.cloud_enrollments;
  session_op atum_private.company_ai_session_operations;
  holder uuid; token text; v_assignment_epoch bigint; v_home_epoch bigint; v_store_generation bigint;
  now_at timestamptz:=clock_timestamp(); generation_value bigint;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or octet_length(p_input::text)>16790000
    or not atum_private.cloud_controller_current(p_controller,p_credential_digest) then
    raise exception 'matrix_denied';
  end if;
  select agent_row.* into a from atum_private.company_ai_agents agent_row
    join atum_private.cloud_enrollments e on e.executor=agent_row.executor
      and e.controller=p_controller and e.kind='company_ai'
    where agent_row.executor=p_executor for update of agent_row;
  if not found then raise exception 'matrix_denied'; end if;
  select * into h from atum_private.agent_home_placements
    where owner_principal=a.company and agent_principal=a.agent and state='active' for share;
  select * into x from atum.matrix_executors where id=p_executor for update;
  select * into enrollment from atum_private.cloud_enrollments where executor=p_executor for update;
  if p_resource='plan' then
    if p_input<>'{}'::jsonb then raise exception 'matrix_invalid'; end if;
    return atum_private.company_ai_binding_private(a);
  end if;
  if p_resource='lease' then
    if p_input->>'schemaVersion'<>'1' or p_input->>'operation' not in ('acquire','renew','release')
      or atum_private.json_int(p_input->'assignmentEpoch',1,9007199254740991) is null
      or atum_private.json_int(p_input->'homeEpoch',1,9007199254740991) is null
      or not atum_private.json_uuid(p_input->'holderId')
      or not atum_private.json_keys_exact(p_input,
        case when p_input->>'operation'='acquire'
          then array['schemaVersion','operation','assignmentEpoch','homeEpoch','holderId']
          else array['schemaVersion','operation','assignmentEpoch','homeEpoch','holderId','leaseToken'] end)
      or p_input->>'operation'<>'acquire' and (length(p_input->>'leaseToken') not between 32 and 512
        or p_input->>'leaseToken' !~ '^[A-Za-z0-9_-]+$') then raise exception 'matrix_invalid'; end if;
    v_assignment_epoch:=(p_input->>'assignmentEpoch')::bigint;
    v_home_epoch:=(p_input->>'homeEpoch')::bigint;holder:=(p_input->>'holderId')::uuid;
    if not a.enabled or a.assignment_epoch<>v_assignment_epoch or h.home_epoch<>v_home_epoch then raise exception 'matrix_denied'; end if;
    select * into l from atum_private.company_ai_leases where executor=p_executor for update;
    if p_input->>'operation'='acquire' then
      if found and l.expires_at>now_at then
        if l.holder=holder then
          return jsonb_build_object('schemaVersion',1,'state','held','executorId',p_executor,
            'holderId',l.holder,'leaseToken',l.token,'leaseGeneration',l.generation,
            'assignmentEpoch',l.assignment_epoch,'homeEpoch',l.home_epoch,
            'acquiredAtMs',floor(extract(epoch from l.acquired_at)*1000),
            'expiresAtMs',floor(extract(epoch from l.expires_at)*1000));
        end if;
        return jsonb_build_object('schemaVersion',1,'state','free',
          'assignmentEpoch',a.assignment_epoch,'homeEpoch',h.home_epoch);
      end if;
      insert into atum_private.cloud_lease_generations(agent,generation,selection_reason)
        values(a.agent,1,'only_eligible') on conflict(agent) do update
          set generation=atum_private.cloud_lease_generations.generation+1,
            selection_reason='only_eligible' returning generation into generation_value;
      insert into atum_private.company_ai_leases(
        executor,assignment_epoch,home_epoch,holder,token,generation,acquired_at,expires_at
      ) values(p_executor,v_assignment_epoch,v_home_epoch,holder,
        replace(gen_random_uuid()::text,'-','')||replace(gen_random_uuid()::text,'-',''),
        generation_value,now_at,now_at+interval '90 seconds')
      on conflict(executor) do update set assignment_epoch=excluded.assignment_epoch,
        home_epoch=excluded.home_epoch,holder=excluded.holder,token=excluded.token,
        generation=excluded.generation,acquired_at=excluded.acquired_at,expires_at=excluded.expires_at
      returning * into l;
    else
      token:=p_input->>'leaseToken';
      if not found or l.assignment_epoch<>v_assignment_epoch or l.home_epoch<>v_home_epoch
        or l.holder<>holder or l.token<>token or l.expires_at<=now_at then raise exception 'matrix_denied'; end if;
      if p_input->>'operation'='release' then
        delete from atum_private.company_ai_leases where executor=p_executor;
        return jsonb_build_object('schemaVersion',1,'state','free',
          'assignmentEpoch',a.assignment_epoch,'homeEpoch',h.home_epoch);
      end if;
      update atum_private.company_ai_leases set expires_at=now_at+interval '90 seconds'
        where executor=p_executor returning * into l;
    end if;
    return jsonb_build_object('schemaVersion',1,'state','held','executorId',p_executor,
      'holderId',l.holder,'leaseToken',l.token,'leaseGeneration',l.generation,
      'assignmentEpoch',l.assignment_epoch,'homeEpoch',l.home_epoch,
      'acquiredAtMs',floor(extract(epoch from l.acquired_at)*1000),
      'expiresAtMs',floor(extract(epoch from l.expires_at)*1000));
  end if;
  if p_resource in ('session_begin','custody') then
    if atum_private.json_int(p_input->'assignmentEpoch',1,9007199254740991) is null
      or atum_private.json_int(p_input->'homeEpoch',1,9007199254740991) is null
      or atum_private.json_int(p_input->'storeGeneration',1,9007199254740991) is null
      or not atum_private.json_uuid(p_input->'holderId')
      or length(p_input->>'leaseToken') not between 32 and 512
      or p_input->>'leaseToken' !~ '^[A-Za-z0-9_-]+$' then raise exception 'matrix_invalid'; end if;
    v_assignment_epoch:=(p_input->>'assignmentEpoch')::bigint;v_home_epoch:=(p_input->>'homeEpoch')::bigint;
    v_store_generation:=(p_input->>'storeGeneration')::bigint;holder:=(p_input->>'holderId')::uuid;token:=p_input->>'leaseToken';
    perform atum_private.company_ai_assert_term(p_controller,p_credential_digest,p_executor,
      v_assignment_epoch,v_home_epoch,holder,token);
    if v_store_generation<>1 then raise exception 'matrix_denied'; end if;
  end if;
  if p_resource='session_begin' then
    if p_input->>'schemaVersion'<>'1' or p_input->>'operation' not in ('create','rotate')
      or not atum_private.json_keys_exact(p_input,array['schemaVersion','operation','assignmentEpoch',
        'homeEpoch','holderId','leaseToken','storeGeneration']) then raise exception 'matrix_invalid'; end if;
    select * into session_op from atum_private.company_ai_session_operations
      where executor=p_executor and state='pending' for update;
    if found then
      if (session_op.action,session_op.assignment_epoch,session_op.home_epoch,session_op.store_generation)
        is distinct from ((p_input->>'operation'),v_assignment_epoch,v_home_epoch,v_store_generation) then
        raise exception 'matrix_request_conflict' using errcode='PT409';
      end if;
      return atum_private.company_ai_binding_private(a)||jsonb_build_object(
        'operationId',session_op.operation,'action',session_op.action,'providerAllowed',false);
    end if;
    if p_input->>'operation'='create' and x.state<>'creating'
      or p_input->>'operation'='rotate' and (x.state<>'active' or x.expires_at<=now_at) then
      raise exception 'matrix_denied';
    end if;
    insert into atum_private.company_ai_session_operations(
      executor,action,assignment_epoch,home_epoch,store_generation
    ) values(p_executor,p_input->>'operation',v_assignment_epoch,v_home_epoch,v_store_generation)
    returning * into session_op;
    update atum.matrix_executors set state=case when session_op.action='create' then 'creating' else 'rotating' end,
      operation_id=session_op.operation,updated_at=now_at where id=p_executor;
    return atum_private.company_ai_binding_private(a)||jsonb_build_object(
      'operationId',session_op.operation,'action',session_op.action,'providerAllowed',true);
  elsif p_resource='session_commit' then
    if not atum_private.json_uuid(p_input->'operationId')
      or p_input->>'sessionId' !~ '^[A-Za-z0-9]{1,255}$'
      or jsonb_typeof(p_input->'expiresAt')<>'string'
      or atum_private.json_int(p_input->'assignmentEpoch',1,9007199254740991) is null
      or atum_private.json_int(p_input->'homeEpoch',1,9007199254740991) is null
      or atum_private.json_int(p_input->'storeGeneration',1,9007199254740991) is null
      or not atum_private.json_uuid(p_input->'holderId')
      or length(p_input->>'leaseToken') not between 32 and 512
      or p_input->>'leaseToken' !~ '^[A-Za-z0-9_-]+$' then raise exception 'matrix_invalid'; end if;
    v_assignment_epoch:=(p_input->>'assignmentEpoch')::bigint;v_home_epoch:=(p_input->>'homeEpoch')::bigint;
    v_store_generation:=(p_input->>'storeGeneration')::bigint;holder:=(p_input->>'holderId')::uuid;token:=p_input->>'leaseToken';
    perform atum_private.company_ai_assert_term(p_controller,p_credential_digest,p_executor,
      v_assignment_epoch,v_home_epoch,holder,token);
    select * into session_op from atum_private.company_ai_session_operations
      where operation=(p_input->>'operationId')::uuid and executor=p_executor for update;
    if not found then raise exception 'matrix_denied'; end if;
    if (session_op.assignment_epoch,session_op.home_epoch,session_op.store_generation)
      is distinct from (v_assignment_epoch,v_home_epoch,v_store_generation) then raise exception 'matrix_denied'; end if;
    if session_op.state='committed' then
      if session_op.session_id=p_input->>'sessionId'
        and session_op.expires_at=(p_input->>'expiresAt')::timestamptz then
        return jsonb_build_object('schemaVersion',1,'committed',true);
      end if;
      raise exception 'matrix_request_conflict' using errcode='PT409';
    end if;
    if session_op.state<>'pending' or (p_input->>'expiresAt')::timestamptz<=now_at
      or (p_input->>'expiresAt')::timestamptz>now_at+interval '1 hour 5 seconds' then raise exception 'matrix_denied'; end if;
    update atum.matrix_executors set state='active',session_id=p_input->>'sessionId',
      expires_at=(p_input->>'expiresAt')::timestamptz,updated_at=now_at where id=p_executor;
    update atum_private.company_ai_session_operations set state='committed',session_id=p_input->>'sessionId',
      expires_at=(p_input->>'expiresAt')::timestamptz,updated_at=now_at where operation=session_op.operation;
    update atum_private.cloud_enrollments set state=case when trust='trusted' then 'active' else 'awaiting_trust' end
      where executor=p_executor;
    update atum_private.company_ai_agents set state=case when state='attention' then state else 'preparing' end
      where executor=p_executor;
    return jsonb_build_object('schemaVersion',1,'committed',true);
  elsif p_resource='session_abandon' then
    if not atum_private.json_uuid(p_input->'operationId') or not p_input ?& array['sessionId','expiresAt'] then
      raise exception 'matrix_invalid'; end if;
    select * into session_op from atum_private.company_ai_session_operations
      where operation=(p_input->>'operationId')::uuid and executor=p_executor for update;
    if not found or session_op.state not in ('pending','uncertain') then raise exception 'matrix_denied'; end if;
    update atum_private.company_ai_session_operations set state='uncertain',
      session_id=case when p_input->'sessionId'='null'::jsonb then null else p_input->>'sessionId' end,
      expires_at=case when p_input->'expiresAt'='null'::jsonb then null else (p_input->>'expiresAt')::timestamptz end,
      updated_at=now_at where operation=session_op.operation;
    update atum.matrix_executors set state='revoking',session_id=coalesce(p_input->>'sessionId',session_id),
      expires_at=case when p_input->'expiresAt'='null'::jsonb then expires_at else (p_input->>'expiresAt')::timestamptz end,
      updated_at=now_at where id=p_executor;
    update atum_private.cloud_enrollments set state='revoking',trust='recovery_needed' where executor=p_executor;
    update atum_private.company_ai_agents set state='attention' where executor=p_executor;
    delete from atum_private.company_ai_leases where executor=p_executor;
    return jsonb_build_object('schemaVersion',1,'abandoned',true);
  elsif p_resource='session_revoked' then
    if p_input->>'sessionId' !~ '^[A-Za-z0-9]{1,255}$' then raise exception 'matrix_invalid'; end if;
    update atum.matrix_executors set state='revoked',expires_at=null,updated_at=now_at
      where id=p_executor and state='revoking' and session_id=p_input->>'sessionId';
    if not found then raise exception 'matrix_denied'; end if;
    update atum_private.company_ai_session_operations set state='revoked',updated_at=now_at
      where executor=p_executor and state='uncertain' and session_id=p_input->>'sessionId';
    update atum_private.cloud_enrollments set state='revoked',trust='recovery_needed' where executor=p_executor;
    return jsonb_build_object('schemaVersion',1,'revoked',true);
  elsif p_resource='custody' then
    if p_input->>'schemaVersion'<>'1' or p_input->>'operation' not in ('get','put')
      or not atum_private.json_keys_exact(p_input,
        case when p_input->>'operation'='get' then array['schemaVersion','operation','assignmentEpoch','homeEpoch',
          'holderId','leaseToken','storeGeneration'] else array['schemaVersion','operation','assignmentEpoch','homeEpoch',
          'holderId','leaseToken','storeGeneration','expectedGeneration','sealedCiphertext'] end)
      or p_input->>'operation'='put' and (atum_private.json_int(p_input->'expectedGeneration',0,9007199254740991) is null
        or jsonb_typeof(p_input->'sealedCiphertext')<>'string'
        or length(p_input->>'sealedCiphertext') not between 1 and 16777216) then raise exception 'matrix_invalid'; end if;
    select * into c from atum_private.company_ai_custody where executor=p_executor
      and assignment_epoch=v_assignment_epoch and home_epoch=v_home_epoch for update;
    if p_input->>'operation'='put' then
      if found and c.sealed_ciphertext<>p_input->>'sealedCiphertext' then
        raise exception 'matrix_request_conflict' using errcode='PT409';
      end if;
      if not found and (p_input->>'expectedGeneration')::bigint<>0 then
        raise exception 'matrix_request_conflict' using errcode='PT409';
      end if;
      if not found then
        insert into atum_private.company_ai_custody(
          executor,assignment_epoch,home_epoch,store_generation,generation,sealed_ciphertext
        ) values(p_executor,v_assignment_epoch,v_home_epoch,v_store_generation,1,p_input->>'sealedCiphertext')
        returning * into c;
      end if;
      if x.state='active' and x.expires_at>now_at then
        update atum_private.cloud_enrollments set trust='trusted',state='active' where executor=p_executor;
        update atum_private.company_ai_agents set state='ready'
          where executor=p_executor and state<>'attention';
      end if;
    end if;
    if c.executor is null then
      return jsonb_build_object('schemaVersion',1,'state','empty','executorId',p_executor,
        'assignmentEpoch',v_assignment_epoch,'homeEpoch',v_home_epoch,'storeGeneration',v_store_generation,
        'custodyGeneration',0,'sealedCiphertext',null);
    end if;
    return jsonb_build_object('schemaVersion',1,'state','published','executorId',p_executor,
      'assignmentEpoch',v_assignment_epoch,'homeEpoch',v_home_epoch,'storeGeneration',v_store_generation,
      'custodyGeneration',c.generation,'sealedCiphertext',c.sealed_ciphertext);
  end if;
  raise exception 'matrix_invalid';
end $$;

create function atum_private.company_ai_service_user(
  p_kind text,p_principal uuid,p_user text,p_executor uuid,p_epoch bigint
) returns jsonb language sql immutable set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object('kind',p_kind,'principal',p_principal,'userId',p_user,
    'executorId',p_executor,'assignmentEpoch',p_epoch)
$$;

create function atum_private.company_ai_membership_plan(
  p_controller uuid,p_credential_digest text,p_company uuid,p_channel uuid
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare w atum_private.company_workspaces; ch atum_private.company_channels;
  manager atum_private.company_channel_manager; room_row atum_private.company_channel_rooms;
  a atum_private.company_ai_agents; room_id text; desired jsonb; excluded jsonb;
  human_members jsonb; human_exclusions jsonb; digest_value text; needs boolean;
begin
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest) then raise exception 'matrix_denied'; end if;
  select * into manager from atum_private.company_channel_manager
    where singleton and controller=p_controller and assignment_state='active'
      and trust='active' and session_state='active' and session_expires>clock_timestamp()
      and lease_expires>clock_timestamp();
  if not found then raise exception 'matrix_denied'; end if;
  select * into w from atum_private.company_workspaces where principal=p_company;
  select * into ch from atum_private.company_channels where company=p_company and id=p_channel;
  select * into room_row from atum_private.company_channel_rooms where company=p_company and channel=p_channel;
  room_id:=atum_private.company_project_reader_ready_room(p_company,p_channel);
  if w.principal is null or ch.id is null or room_id is null or room_row.room is distinct from room_id then
    raise exception 'matrix_unavailable' using errcode='PT503';
  end if;
  select * into a from atum_private.company_ai_agents where company=p_company;
  if found then
    insert into atum_private.company_ai_channel_memberships(company,channel,agent,assignment_epoch,desired)
      values(p_company,p_channel,a.agent,a.assignment_epoch,
        a.enabled and ch.state='active' and w.retired_at is null)
    on conflict(company,channel,agent) do update set assignment_epoch=excluded.assignment_epoch,
      desired=excluded.desired,updated_at=clock_timestamp();
  end if;
  with reader_users as (
    select distinct r.principal,r.matrix_user,r.executor,r.assignment_epoch,
      bool_or(rm.desired and r.assignment_state='active' and s.state='active') desired
    from atum_private.company_project_reader_memberships rm
    join atum_private.company_project_readers r on r.executor=rm.reader
    join atum_private.company_project_sources s on s.id=rm.source and s.company=rm.company and s.project=rm.project
    where rm.company=p_company and rm.channel=p_channel
    group by r.principal,r.matrix_user,r.executor,r.assignment_epoch
  ), cos_user as (
    select ai.agent principal,m.matrix_user,ai.executor,ai.assignment_epoch,cm.desired
    from atum_private.company_ai_agents ai join atum.matrix_agents m on m.principal=ai.agent and m.owner=ai.company
    join atum_private.company_ai_channel_memberships cm on cm.company=ai.company and cm.agent=ai.agent
    where ai.company=p_company and cm.channel=p_channel
  ), service_users as (
    select 'project_reader'::text kind,* from reader_users
    union all select 'company_cos'::text kind,* from cos_user
  )
  select coalesce(jsonb_agg(atum_private.company_ai_service_user(
      service.kind,service.principal,service.matrix_user,service.executor,service.assignment_epoch)
      order by case service.kind when 'project_reader' then 0 else 1 end,service.principal)
      filter(where service.desired),'[]'::jsonb),
    coalesce(jsonb_agg(atum_private.company_ai_service_user(
      service.kind,service.principal,service.matrix_user,service.executor,service.assignment_epoch)
      order by case service.kind when 'project_reader' then 0 else 1 end,service.principal)
      filter(where not service.desired),'[]'::jsonb)
    into desired,excluded from service_users service;
  if jsonb_array_length(desired)>100 or jsonb_array_length(excluded)>100
    or jsonb_array_length(desired)+jsonb_array_length(excluded)>100 then
    raise exception 'matrix_unavailable' using errcode='PT503';
  end if;
  human_members:=to_jsonb(room_row.reconciled_members);
  human_exclusions:=to_jsonb(room_row.reconciled_exclusions);
  digest_value:=ledger._fingerprint(jsonb_build_object(
    'companyId',p_company,'channelId',p_channel,'roomId',room_id,
    'companyGeneration',w.generation,'channelGeneration',ch.generation,
    'managerAssignmentEpoch',manager.assignment_epoch,
    'activeHumans',human_members,'excludedHumans',human_exclusions,
    'desiredServiceUsers',desired,'excludedServiceUsers',excluded
  ));
  select exists(
    select 1 from jsonb_array_elements(desired) expected
    left join atum_private.company_ai_service_observations observed
      on observed.company=p_company and observed.channel=p_channel
        and observed.principal=(expected->>'principal')::uuid
    where observed.principal is null or observed.kind<>expected->>'kind'
      or observed.user_id<>expected->>'userId' or observed.membership<>'join'
      or observed.combined_scope_digest<>digest_value
  ) or exists(
    select 1 from jsonb_array_elements(excluded) expected
    left join atum_private.company_ai_service_observations observed
      on observed.company=p_company and observed.channel=p_channel
        and observed.principal=(expected->>'principal')::uuid
    where observed.principal is null or observed.kind<>expected->>'kind'
      or observed.user_id<>expected->>'userId' or observed.membership not in ('leave','ban')
      or observed.combined_scope_digest<>digest_value
  ) or exists(
    select 1 from atum_private.company_ai_service_observations observed
    where observed.company=p_company and observed.channel=p_channel
      and not exists(select 1 from jsonb_array_elements(desired||excluded) expected
        where expected->>'principal'=observed.principal::text)
  ) into needs;
  return jsonb_build_object('schemaVersion',1,'companyId',p_company,'channelId',p_channel,
    'roomId',room_id,'companyGeneration',w.generation,'channelGeneration',ch.generation,
    'managerAssignmentEpoch',manager.assignment_epoch,'combinedScopeDigest',digest_value,
    'desiredServiceUsers',desired,'excludedServiceUsers',excluded,'needsReconcile',needs);
end $$;

create function atum.company_ai_membership_work(
  p_controller uuid,p_credential_digest text,p_cursor text default null
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare after_company uuid; after_channel uuid; values_json jsonb; next_cursor text;
begin
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest)
    or p_cursor is not null and p_cursor !~ '^[a-f0-9-]{36}_[a-f0-9-]{36}$' then raise exception 'matrix_denied'; end if;
  if p_cursor is not null then
    after_company:=split_part(p_cursor,'_',1)::uuid;after_channel:=split_part(p_cursor,'_',2)::uuid;
  end if;
  with channels as (
    select company,channel from atum_private.company_ai_channel_memberships
    union select company,channel from atum_private.company_project_reader_memberships
  ), plans as (
    select c.company,c.channel,atum_private.company_ai_membership_plan(
      p_controller,p_credential_digest,c.company,c.channel) value from channels c
    where after_company is null or (c.company,c.channel)>(after_company,after_channel)
  ), due as (
    select *,row_number() over(order by company,channel) position from plans
    where (value->>'needsReconcile')::boolean order by company,channel limit 101
  )
  select coalesce(jsonb_agg(value order by company,channel) filter(where position<=100),'[]'::jsonb),
    case when count(*)>100 then (jsonb_agg(company::text||'_'||channel::text order by company,channel)
      filter(where position=100))->>0 else null end into values_json,next_cursor from due;
  return jsonb_build_object('schemaVersion',1,'items',values_json,'nextCursor',next_cursor);
end $$;

create function atum.company_ai_channel_members(
  p_controller uuid,p_credential_digest text,p_company uuid,p_channel uuid
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare plan jsonb; users jsonb;
begin
  plan:=atum_private.company_ai_membership_plan(p_controller,p_credential_digest,p_company,p_channel);
  select coalesce(jsonb_agg(jsonb_build_object('kind',o.kind,'principal',o.principal,
    'userId',o.user_id,'membership',o.membership,'joinEventId',o.join_event)
    order by case o.kind when 'project_reader' then 0 else 1 end,o.principal),'[]'::jsonb)
    into users from atum_private.company_ai_service_observations o
    where o.company=p_company and o.channel=p_channel
      and exists(select 1 from jsonb_array_elements(
        (plan->'desiredServiceUsers')||(plan->'excludedServiceUsers')) expected
        where expected->>'principal'=o.principal::text);
  return jsonb_build_object('schemaVersion',1,'companyId',p_company,'channelId',p_channel,
    'roomId',plan->>'roomId','managerAssignmentEpoch',(plan->>'managerAssignmentEpoch')::bigint,
    'combinedScopeDigest',plan->>'combinedScopeDigest','serviceUsers',users);
end $$;

create function atum.company_ai_membership_reconciled(
  p_controller uuid,p_credential_digest text,p_input jsonb
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare plan jsonb; expected jsonb; observed jsonb; item jsonb; company_id uuid; channel_id uuid;
  witness text; digest_value text; room_id text; manager_epoch bigint;
begin
  if p_input is null or not atum_private.json_keys_exact(p_input,array['schemaVersion','operation','companyId',
      'channelId','roomId','managerAssignmentEpoch','combinedScopeDigest','policyWitness','observedServiceUsers'])
    or p_input->>'schemaVersion'<>'1' or p_input->>'operation'<>'reconciled'
    or not atum_private.json_uuid(p_input->'companyId') or not atum_private.json_uuid(p_input->'channelId')
    or p_input->>'roomId' !~ '^![!-9;-~]{1,255}:[!-~]{1,255}$'
    or atum_private.json_int(p_input->'managerAssignmentEpoch',1,9007199254740991) is null
    or p_input->>'combinedScopeDigest' !~ '^[a-f0-9]{64}$'
    or p_input->>'policyWitness' !~ '^[a-f0-9]{64}$'
    or jsonb_typeof(p_input->'observedServiceUsers')<>'array'
    or jsonb_array_length(p_input->'observedServiceUsers')>100 then raise exception 'matrix_invalid'; end if;
  company_id:=(p_input->>'companyId')::uuid;channel_id:=(p_input->>'channelId')::uuid;
  room_id:=p_input->>'roomId';manager_epoch:=(p_input->>'managerAssignmentEpoch')::bigint;
  digest_value:=p_input->>'combinedScopeDigest';witness:=p_input->>'policyWitness';observed:=p_input->'observedServiceUsers';
  plan:=atum_private.company_ai_membership_plan(p_controller,p_credential_digest,company_id,channel_id);
  if plan->>'roomId'<>room_id or (plan->>'managerAssignmentEpoch')::bigint<>manager_epoch
    or plan->>'combinedScopeDigest'<>digest_value then return jsonb_build_object('_error','update_required'); end if;
  expected:=(plan->'desiredServiceUsers')||(plan->'excludedServiceUsers');
  if jsonb_array_length(observed)<>jsonb_array_length(expected)
    or (select count(distinct value->>'principal') from jsonb_array_elements(observed))<>jsonb_array_length(observed) then
    return jsonb_build_object('_error','update_required');
  end if;
  for item in select value from jsonb_array_elements(observed) loop
    if not atum_private.json_keys_exact(item,array['kind','principal','userId','membership','joinEventId'])
      or item->>'kind' not in ('project_reader','company_cos')
      or not atum_private.json_uuid(item->'principal')
      or item->>'userId' !~ '^@[!-9;-~]{1,255}:[!-~]{1,255}$'
      or item->>'membership' not in ('join','invite','leave','ban')
      or (item->>'membership'='join')<>(item->'joinEventId'<>'null'::jsonb)
      or item->'joinEventId'<>'null'::jsonb and (item->>'joinEventId' !~ '^\$[!-~]+$'
        or length(item->>'joinEventId')>512)
      or not exists(select 1 from jsonb_array_elements(expected) e where e->>'principal'=item->>'principal'
        and e->>'kind'=item->>'kind' and e->>'userId'=item->>'userId') then
      return jsonb_build_object('_error','update_required');
    end if;
    if exists(select 1 from jsonb_array_elements(plan->'desiredServiceUsers') e
        where e->>'principal'=item->>'principal') and item->>'membership' in ('leave','ban') then
      return jsonb_build_object('_error','update_required');
    end if;
  end loop;
  insert into atum_private.company_ai_service_observations(
    company,channel,principal,kind,user_id,membership,join_event,manager_assignment_epoch,
    combined_scope_digest,room,policy_witness
  ) select company_id,channel_id,(value->>'principal')::uuid,value->>'kind',value->>'userId',
      value->>'membership',case when value->'joinEventId'='null'::jsonb then null else value->>'joinEventId' end,
      manager_epoch,digest_value,room_id,witness from jsonb_array_elements(observed)
  on conflict(company,channel,principal) do update set kind=excluded.kind,user_id=excluded.user_id,
    membership=excluded.membership,join_event=excluded.join_event,
    manager_assignment_epoch=excluded.manager_assignment_epoch,
    combined_scope_digest=excluded.combined_scope_digest,room=excluded.room,
    policy_witness=excluded.policy_witness,observed_at=clock_timestamp();
  update atum_private.company_ai_channel_memberships cm set
    reconciled_scope_digest=digest_value,room=room_id,policy_witness=witness,updated_at=clock_timestamp()
    where cm.company=company_id and cm.channel=channel_id;
  update atum_private.company_project_reader_memberships rm set
    reconciled_desired=true,reconciled_authority_generation=(plan->>'companyGeneration')::bigint,
    reconciled_channel_generation=(plan->>'channelGeneration')::bigint,
    reconciled_source_generation=ss.generation,reconciled_assignment_epoch=r.assignment_epoch,
    reconciled_room=room_id,policy_witness=witness,updated_at=clock_timestamp()
    from atum_private.company_project_readers r,atum_private.company_project_source_sets ss,
      atum_private.company_project_sources s,atum_private.company_ai_service_observations o
    where rm.reader=r.executor and rm.source=s.id and ss.company=rm.company and ss.project=rm.project
      and o.company=company_id and o.channel=channel_id and o.principal=r.principal
      and o.kind='project_reader' and o.membership='join'
      and rm.company=company_id and rm.channel=channel_id and rm.desired
      and r.assignment_state='active' and s.state='active';
  update atum_private.company_project_reader_memberships rm set
    reconciled_desired=false,reconciled_authority_generation=(plan->>'companyGeneration')::bigint,
    reconciled_channel_generation=(plan->>'channelGeneration')::bigint,
    reconciled_source_generation=ss.generation,reconciled_assignment_epoch=r.assignment_epoch,
    reconciled_room=room_id,policy_witness=witness,updated_at=clock_timestamp()
    from atum_private.company_project_readers r,atum_private.company_project_source_sets ss,
      atum_private.company_project_sources s,atum_private.company_ai_service_observations o
    where rm.reader=r.executor and rm.source=s.id and ss.company=rm.company and ss.project=rm.project
      and o.company=company_id and o.channel=channel_id and o.principal=r.principal
      and o.kind='project_reader' and o.membership in ('leave','ban')
      and rm.company=company_id and rm.channel=channel_id
      and (not rm.desired or r.assignment_state<>'active' or s.state<>'active');
  return jsonb_build_object('schemaVersion',1,'recorded',true,'companyId',company_id,
    'channelId',channel_id,'combinedScopeDigest',digest_value);
end $$;

do $backfill$
declare company_id uuid;
begin
  for company_id in select w.principal from atum_private.company_workspaces w
    join atum.principals p on p.id=w.principal
    where w.retired_at is null and p.kind='organization' and p.state='active'
    order by w.principal loop
    perform atum.company_ai_ensure(company_id);
  end loop;
end
$backfill$;

revoke all on function atum_private.company_ai_current_state(atum_private.company_ai_agents),
  atum_private.company_ai_view(uuid,uuid),atum_private.company_ai_workspace_enqueue(),
  atum_private.company_ai_channel_sync(),
  atum_private.company_ai_binding_private(atum_private.company_ai_agents),
  atum_private.company_ai_assert_term(uuid,text,uuid,bigint,bigint,uuid,text),
  atum_private.company_ai_service_user(text,uuid,text,uuid,bigint),
  atum_private.company_ai_membership_plan(uuid,text,uuid,uuid),
  atum.company_ai_ensure(uuid),atum.company_ai_identity_bound(uuid,text,uuid,uuid,uuid,text,text,text),
  atum.company_ai_read(uuid,uuid),atum.company_ai_configure(uuid,uuid,jsonb),
  atum.company_ai_assignment_work(uuid,text,text),
  atum.company_ai_controller(uuid,text,uuid,text,jsonb),
  atum.company_ai_membership_work(uuid,text,text),
  atum.company_ai_channel_members(uuid,text,uuid,uuid),
  atum.company_ai_membership_reconciled(uuid,text,jsonb)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.company_ai_ensure(uuid),
  atum.company_ai_identity_bound(uuid,text,uuid,uuid,uuid,text,text,text),
  atum.company_ai_read(uuid,uuid),atum.company_ai_configure(uuid,uuid,jsonb),
  atum.company_ai_assignment_work(uuid,text,text),
  atum.company_ai_controller(uuid,text,uuid,text,jsonb),
  atum.company_ai_membership_work(uuid,text,text),
  atum.company_ai_channel_members(uuid,text,uuid,uuid),
  atum.company_ai_membership_reconciled(uuid,text,jsonb)
  to service_role;

commit;
