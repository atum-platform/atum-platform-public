-- T5 P-T5, renumbered from abandoned 0377 so numeric replay applies it after 0394: one company-owned,
-- member-private Chief of Staff per membership incarnation. Private work extends
-- the existing Company AI run, admission, funding, metering and settlement
-- authorities. Runtime lease/session/home/outbox resources remain closed until
-- C-T5 wires them to the existing native Hermes path.
-- Rollback: supabase/rollbacks/0395_company_private_cos.down.sql.
begin;
set local lock_timeout='10s';

do $guard$
begin
  if to_regclass('atum_private.company_private_cos_pairs') is not null
    or to_regprocedure('atum.company_private_cos_read(uuid,uuid)') is not null then
    raise exception '0395 apply refused: already applied or partial state';end if;
  if to_regclass('atum_private.cloud_compute_billing_settings') is null
    or to_regclass('atum_private.company_ai_runs') is null
    or to_regclass('atum_private.company_funding_reservations') is null
    or to_regprocedure('atum.company_funding_reserve_v2(uuid,bigint,integer)') is null
    or to_regprocedure('atum_private.cloud_admission_settle_outcome(uuid,text,jsonb,integer,text)') is null
    or to_regprocedure('atum_private.company_ai_scope_current(uuid)') is null
    or to_regprocedure('atum_private.company_role_v13(uuid,uuid)') is null
    or to_regprocedure('atum_private.cloud_controller_current(uuid,text)') is null
    or to_regprocedure('atum_private.session_retain_input(jsonb)') is null
    or to_regclass('atum_private.company_channel_manager') is null
    or to_regprocedure('atum_private.company_channel_manager_assert_term(uuid,text,uuid,uuid,text,bigint)') is null then
    raise exception '0395 refused: apply Company AI and COST-PT P3/0394 first';end if;
end $guard$;

create table atum_private.company_private_cos_predecessors(
  signature text primary key,function_definition text not null,
  definition_md5 text generated always as (md5(function_definition)) stored
);
insert into atum_private.company_private_cos_predecessors(signature,function_definition)
select signature,pg_get_functiondef(signature::regprocedure) from unnest(array[
  'atum_private.company_ai_scope_current(uuid)',
  'atum_private.company_funding_projection_v2(atum_private.company_funding_reservations,text)',
  'atum_private.company_funding_authority_current(atum_private.company_funding_reservations)',
  'atum.company_funding_reserve_v2(uuid,bigint,integer)',
  'atum.company_funding_settle_v2(uuid,jsonb,integer,text)',
  'atum.cloud_model_grant_check(text,uuid,text)'
]) signature;
alter table atum_private.company_private_cos_predecessors enable row level security;
revoke all on atum_private.company_private_cos_predecessors
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

alter table atum.matrix_executors drop constraint matrix_executors_kind_check,
  add constraint matrix_executors_kind_check
    check(kind in ('local','cloud','owner_reader','company_ai','company_private_cos'));
alter table atum_private.cloud_enrollments
  drop constraint cloud_enrollments_kind_check,drop constraint cloud_enrollments_check,
  add constraint cloud_enrollments_kind_check
    check(kind in ('cloud','owner_reader','company_ai','company_private_cos')),
  add constraint cloud_enrollments_check check(
    (kind in ('cloud','company_ai','company_private_cos') and agent is not null)
    or (kind='owner_reader' and agent is null));

create table atum_private.company_private_cos_pairs(
  company uuid not null,member uuid not null,membership_incarnation uuid not null,
  membership_epoch bigint not null check(membership_epoch between 1 and 9007199254740991),
  authority_epoch bigint not null default 1 check(authority_epoch between 1 and 9007199254740991),
  context_epoch bigint not null default 1 check(context_epoch between 1 and 9007199254740991),
  home_generation bigint not null default 1 check(home_generation between 1 and 9007199254740991),
  locale text not null default 'en' check(locale in ('en','vi','ja','zh','zh-hant')),
  state text not null default 'uncreated' check(state in ('uncreated','preparing','ready','retired','purged')),
  greeting_state text not null default 'pending' check(greeting_state in ('pending','publishing','published','retired')),
  retired_at timestamptz,purge_at timestamptz,purged_at timestamptz,
  created_at timestamptz not null default clock_timestamp(),updated_at timestamptz not null default clock_timestamp(),
  primary key(company,member,membership_incarnation),
  foreign key(company,member) references atum_private.company_memberships(company,member),
  check((state in ('retired','purged'))=(retired_at is not null)),
  check((state in ('retired','purged'))=(purge_at is not null)),
  check(state<>'purged' or purged_at is not null),
  check(purge_at is null or purge_at=retired_at+interval '30 days'));
create unique index company_private_cos_one_current on atum_private.company_private_cos_pairs(company,member)
  where state in ('uncreated','preparing','ready');
create unique index company_private_cos_membership_incarnation
  on atum_private.company_private_cos_pairs(membership_incarnation);
create index company_private_cos_purge_due on atum_private.company_private_cos_pairs(purge_at) where state='retired';

create table atum_private.company_private_cos_identity_jobs(
  membership_incarnation uuid primary key references atum_private.company_private_cos_pairs(membership_incarnation),
  company uuid not null,member uuid not null,agent uuid not null unique references atum.principals(id),
  executor uuid not null unique default gen_random_uuid(),enrollment uuid not null unique default gen_random_uuid(),
  home uuid not null unique default gen_random_uuid(),request uuid not null unique,
  username text not null unique check(username ~ '^agent-[a-f0-9]{20}$'),
  device text not null unique default upper('PRIVATE_COS_'||gen_random_uuid()::text)
    check(device ~ '^[A-Z0-9_-]{1,128}$'),
  controller uuid references atum_private.cloud_controllers(id),
  issuer text,mas_user text,matrix_user text,
  state text not null default 'desired' check(state in ('desired','provisioned','bound','attention','retired')),
  teardown_state text not null default 'not_required'
    check(teardown_state in ('not_required','pending','revoking','complete')),
  created_at timestamptz not null default clock_timestamp(),bound_at timestamptz,teardown_at timestamptz,
  check((issuer is null and mas_user is null and matrix_user is null)
    or (issuer is not null and mas_user is not null and matrix_user is not null)),
  check(state not in ('provisioned','bound') or issuer is not null),
  foreign key(company,member,membership_incarnation) references
    atum_private.company_private_cos_pairs(company,member,membership_incarnation));

create table atum_private.company_private_cos_bindings(
  membership_incarnation uuid primary key references atum_private.company_private_cos_identity_jobs(membership_incarnation),
  company uuid not null,member uuid not null,agent uuid not null unique references atum.matrix_agents(principal),
  executor uuid not null unique references atum.matrix_executors(id),
  home uuid not null unique references atum_private.agent_home_placements(home_id),
  room text not null unique check(room ~ '^![!-9;-~]{1,255}:[!-~]{1,255}$'),
  profile_digest text not null check(profile_digest ~ '^[a-f0-9]{64}$'),
  store_generation bigint not null default 1 check(store_generation between 1 and 9007199254740991),
  created_at timestamptz not null default clock_timestamp(),
  foreign key(company,member,membership_incarnation) references
    atum_private.company_private_cos_pairs(company,member,membership_incarnation),
  unique(company,member,membership_incarnation,agent,executor));

create table atum_private.company_private_cos_greetings(
  company uuid not null,member uuid not null,membership_incarnation uuid not null,
  intent uuid not null unique default gen_random_uuid(),welcome_version integer not null default 1 check(welcome_version=1),
  locale text not null default 'en' check(locale in ('en','vi')),
  outbox_transaction uuid not null unique default gen_random_uuid(),
  state text not null default 'pending' check(state in ('pending','publishing','published','retired')),
  publication_count integer not null default 0 check(publication_count between 0 and 1),
  published_event text check(published_event is null or published_event ~ '^\$[!-~]+$' and length(published_event)<=512),
  created_at timestamptz not null default clock_timestamp(),published_at timestamptz,
  primary key(company,member,membership_incarnation),
  foreign key(company,member,membership_incarnation) references
    atum_private.company_private_cos_pairs(company,member,membership_incarnation),
  check((state='published')=(publication_count=1 and published_event is not null and published_at is not null)));

create table atum_private.company_private_cos_ensure_requests(
  actor uuid not null references atum.principals(id),request uuid not null,company uuid not null,
  membership_incarnation uuid not null,input jsonb not null,result jsonb not null,
  created_at timestamptz not null default clock_timestamp(),primary key(actor,request),unique(request),
  foreign key(company,actor,membership_incarnation) references
    atum_private.company_private_cos_pairs(company,member,membership_incarnation));
create table atum_private.company_private_cos_allowances(
  company uuid not null,member uuid not null,allowance_micro_protons bigint
    check(allowance_micro_protons between 1 and 9007199254740991),
  revision bigint not null default 1 check(revision between 1 and 9007199254740991),
  updated_by uuid not null references atum.principals(id),updated_at timestamptz not null default clock_timestamp(),
  primary key(company,member),foreign key(company,member) references atum_private.company_memberships(company,member));
create table atum_private.company_private_cos_budget_requests(
  actor uuid not null references atum.principals(id),request uuid not null,company uuid not null,member uuid not null,
  input jsonb not null,result jsonb not null,created_at timestamptz not null default clock_timestamp(),
  primary key(actor,request),unique(request));
create table atum_private.company_private_cos_purge_receipts(
  membership_incarnation uuid primary key,company uuid not null,member uuid not null,home uuid not null,
  erase_epoch bigint not null,retired_at timestamptz not null,purge_at timestamptz not null,purged_at timestamptz not null,
  controller uuid not null references atum_private.cloud_controllers(id),
  foreign key(company,member,membership_incarnation) references
    atum_private.company_private_cos_pairs(company,member,membership_incarnation),
  check(purge_at=retired_at+interval '30 days'),check(purged_at>=purge_at));
create table atum_private.company_private_cos_controller_receipts(
  request uuid primary key,executor uuid not null,resource text not null
    check(resource in ('ready','authority','dispatched','commit','outbox','published','stop','receipt','recover',
      'greeting','erase','purge')),
  input_digest text not null check(input_digest ~ '^[a-f0-9]{64}$'),result jsonb not null,
  created_at timestamptz not null default clock_timestamp());

-- Extend the canonical Company AI run and funding ledgers with a disjoint
-- private branch. The same task/reservation/cloud-admission rows now own both.
alter table atum_private.company_ai_runs
  add column scope_kind text not null default 'company_channel'
    check(scope_kind in ('company_channel','company_private_cos')),
  add column membership_incarnation uuid,
  add column private_executor uuid,
  add column private_room text,
  add column private_context_epoch bigint,
  add column private_home_generation bigint,
  add column private_profile_digest text,
  add column private_home_commit uuid,
  add column private_outbox_transaction uuid,
  add column private_published_event text,
  alter column channel drop not null,
  alter column channel_admission_generation drop not null,
  drop constraint if exists company_ai_runs_company_agent_fkey,
  add constraint company_ai_runs_private_binding_0395 foreign key(
    company,requester,membership_incarnation,agent,private_executor)
    references atum_private.company_private_cos_bindings(company,member,membership_incarnation,agent,executor),
  add constraint company_ai_runs_scope_0395 check(
    (scope_kind='company_channel' and membership_incarnation is null and private_executor is null
      and private_room is null and private_context_epoch is null and private_home_generation is null
      and private_profile_digest is null and private_home_commit is null and private_outbox_transaction is null
      and private_published_event is null and channel is not null and channel_admission_generation is not null)
    or (scope_kind='company_private_cos' and membership_incarnation is not null and private_executor is not null
      and private_room ~ '^![!-9;-~]{1,255}:[!-~]{1,255}$' and private_context_epoch>0
      and private_home_generation>0 and private_profile_digest ~ '^[a-f0-9]{64}$'
      and (private_published_event is null or private_published_event ~ '^\$[!-~]+$')
      and channel is null and channel_admission_generation is null and project is null));
create unique index company_private_cos_event_once_0395
  on atum_private.company_ai_runs(agent,trigger_event) where scope_kind='company_private_cos';

alter table atum_private.company_funding_reservations
  add column membership_incarnation uuid,
  drop constraint company_funding_reservations_scope_0323,
  drop constraint company_funding_reservations_shape_0394,
  drop constraint company_funding_reservations_company_agent_0323,
  add constraint company_funding_reservations_scope_0395
    check(scope_kind in ('legacy_project','company_channel','company_private_cos')),
  add constraint company_funding_reservations_private_pair_0395 foreign key(membership_incarnation)
    references atum_private.company_private_cos_pairs(membership_incarnation),
  add constraint company_funding_reservations_shape_0395 check(
    (scope_kind='legacy_project' and project is not null and actor is not null and request is not null
      and audience_generation is not null and requester is null and channel is null and task is null
      and cloud_admission_reservation is null and membership_incarnation is null)
    or (scope_kind='company_channel' and actor is null and request is null and audience_generation is null
      and requester is not null and requester_membership_epoch is not null and channel is not null
      and channel_admission_generation is not null and task is not null and agent is not null
      and authority_generation is not null and channel_generation is not null and source_generation is not null
      and publication_scope_digest is not null and cloud_admission_reservation is not null
      and model_ceiling<=ceiling and membership_incarnation is null)
    or (scope_kind='company_private_cos' and project is null and actor is null and request is null
      and audience_generation is null and requester is not null and requester_membership_epoch is not null
      and channel is null and channel_admission_generation is null and task is not null and agent is not null
      and authority_generation is not null and channel_generation is not null and source_generation=0
      and publication_scope_digest is not null and cloud_admission_reservation is not null
      and model_ceiling<=ceiling and membership_incarnation is not null));

-- Reuse the Company AI lease/session/custody stores. Their executor FK becomes
-- the common executor registry; operation functions below retain scope checks.
alter table atum_private.company_ai_leases drop constraint company_ai_leases_executor_fkey,
  add constraint company_ai_leases_executor_fkey foreign key(executor) references atum.matrix_executors(id);
alter table atum_private.company_ai_custody drop constraint company_ai_custody_executor_fkey,
  add constraint company_ai_custody_executor_fkey foreign key(executor) references atum.matrix_executors(id);
alter table atum_private.company_ai_session_operations drop constraint company_ai_session_operations_executor_fkey,
  add constraint company_ai_session_operations_executor_fkey foreign key(executor) references atum.matrix_executors(id);

alter table atum_private.company_private_cos_pairs enable row level security;
alter table atum_private.company_private_cos_identity_jobs enable row level security;
alter table atum_private.company_private_cos_bindings enable row level security;
alter table atum_private.company_private_cos_greetings enable row level security;
alter table atum_private.company_private_cos_ensure_requests enable row level security;
alter table atum_private.company_private_cos_allowances enable row level security;
alter table atum_private.company_private_cos_budget_requests enable row level security;
alter table atum_private.company_private_cos_purge_receipts enable row level security;
alter table atum_private.company_private_cos_controller_receipts enable row level security;
revoke all on atum_private.company_private_cos_pairs,atum_private.company_private_cos_identity_jobs,
  atum_private.company_private_cos_bindings,atum_private.company_private_cos_greetings,
  atum_private.company_private_cos_ensure_requests,atum_private.company_private_cos_allowances,
  atum_private.company_private_cos_budget_requests,atum_private.company_private_cos_purge_receipts,
  atum_private.company_private_cos_controller_receipts
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

create function atum_private.company_private_cos_pair_json(p atum_private.company_private_cos_pairs)
returns jsonb language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object('companyPrincipal',p.company,'memberPrincipal',p.member,
    'membershipIncarnation',p.membership_incarnation)
$$;
create function atum_private.company_private_cos_view(p_actor uuid,p_company uuid)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare p atum_private.company_private_cos_pairs;b atum_private.company_private_cos_bindings;
  m atum.matrix_agents;g atum_private.company_private_cos_greetings;
begin
  perform 1 from atum_private.company_memberships cm join atum.principals h on h.id=cm.member
    join atum_private.company_workspaces w on w.principal=cm.company
    where cm.company=p_company and cm.member=p_actor and cm.state='active'
      and h.kind='human' and h.state='active' and w.retired_at is null for share of cm,h,w;
  if not found then raise exception 'matrix_denied';end if;
  select * into p from atum_private.company_private_cos_pairs where company=p_company and member=p_actor
    and state in ('uncreated','preparing','ready');
  if not found then raise exception 'matrix_unavailable' using errcode='PT503';end if;
  select * into g from atum_private.company_private_cos_greetings where membership_incarnation=p.membership_incarnation;
  select * into b from atum_private.company_private_cos_bindings where membership_incarnation=p.membership_incarnation;
  if not found then
    if p.state='preparing' then
      return jsonb_build_object('schemaVersion',2,'profile','atum.company-private-cos/1.1',
        'state','preparing','pair',atum_private.company_private_cos_pair_json(p),
        'greetingState','pending','operationId',(select request
          from atum_private.company_private_cos_identity_jobs where membership_incarnation=p.membership_incarnation));
    end if;
    return jsonb_build_object('schemaVersion',1,'state','uncreated',
      'pair',atum_private.company_private_cos_pair_json(p),'greetingState','pending');
  end if;
  select * into m from atum.matrix_agents where principal=b.agent;
  return jsonb_build_object('schemaVersion',1,'state',case when p.state='ready' then 'ready' else 'preparing' end,
    'pair',atum_private.company_private_cos_pair_json(p),
    'greetingState',case when g.state='published' then 'published' when g.state='publishing' then 'publishing' else 'pending' end,
    'binding',jsonb_build_object('scope',jsonb_build_object('pair',atum_private.company_private_cos_pair_json(p),
      'authorityEpoch',p.authority_epoch,'contextEpoch',p.context_epoch,'homeGeneration',p.home_generation),
      'agentPrincipal',b.agent,'agentUserId',m.matrix_user,'executorId',b.executor,'homeId',b.home,
      'roomId',b.room,'storeGeneration',b.store_generation,'profileDigest',b.profile_digest));
end $$;

create function atum_private.company_private_cos_retire_financial(p_incarnation uuid) returns void
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.company_ai_runs;f atum_private.company_funding_reservations;
begin
  for r in select * from atum_private.company_ai_runs where scope_kind='company_private_cos'
      and membership_incarnation=p_incarnation and state in ('queued','claimed','dispatched','settled') for update loop
    update atum_private.cloud_model_grants set stopped_at=coalesce(stopped_at,clock_timestamp())
      where company_task=r.task;
    select * into f from atum_private.company_funding_reservations where task=r.task for update;
    if r.state in ('queued','claimed') then
      if f.id is not null then
        perform atum_private.cloud_admission_settle_outcome(f.cloud_admission_reservation,
          'retire:'||r.task::text,'[]'::jsonb,0,'stopped');
      end if;
      update atum_private.company_ai_runs set state='cancelled',stopped_at=clock_timestamp(),updated_at=clock_timestamp()
        where task=r.task;
      update atum_private.cloud_agent_queue set state='dropped',terminal_reason='stopped'
        where agent_principal=r.agent and seq=r.queue_seq and state in ('queued','taken');
    else
      update atum_private.company_ai_runs set state='stopped',stopped_at=coalesce(stopped_at,clock_timestamp()),
        updated_at=clock_timestamp() where task=r.task;
    end if;
  end loop;
end $$;

create function atum_private.company_private_cos_membership_sync() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare p atum_private.company_private_cos_pairs;
begin
  select * into p from atum_private.company_private_cos_pairs where company=new.company and member=new.member
    and state in ('uncreated','preparing','ready') for update;
  if new.state='active' and new.admission_epoch>0 then
    if p.membership_incarnation is null or p.membership_epoch<>new.admission_epoch then
      if p.membership_incarnation is not null then
        perform atum_private.company_private_cos_retire_financial(p.membership_incarnation);
        update atum_private.company_private_cos_pairs set state='retired',greeting_state='retired',
          retired_at=statement_timestamp(),purge_at=statement_timestamp()+interval '30 days',
          authority_epoch=authority_epoch+1,context_epoch=context_epoch+1,updated_at=clock_timestamp()
          where membership_incarnation=p.membership_incarnation;
        update atum_private.company_private_cos_identity_jobs set state='retired',teardown_state='pending'
          where membership_incarnation=p.membership_incarnation;
      end if;
      insert into atum_private.company_private_cos_pairs(company,member,membership_incarnation,membership_epoch)
        values(new.company,new.member,gen_random_uuid(),new.admission_epoch) returning * into p;
      insert into atum_private.company_private_cos_greetings(company,member,membership_incarnation)
        values(new.company,new.member,p.membership_incarnation);
    end if;
  elsif p.membership_incarnation is not null and new.state<>'active' then
    perform atum_private.company_private_cos_retire_financial(p.membership_incarnation);
    update atum_private.company_private_cos_pairs set state='retired',greeting_state='retired',
      retired_at=statement_timestamp(),purge_at=statement_timestamp()+interval '30 days',
      authority_epoch=authority_epoch+1,context_epoch=context_epoch+1,updated_at=clock_timestamp()
      where membership_incarnation=p.membership_incarnation;
    update atum_private.company_private_cos_identity_jobs set state='retired',teardown_state='pending'
      where membership_incarnation=p.membership_incarnation;
    update atum_private.cloud_enrollments set state='revoking',trust='recovery_needed',updated_at=clock_timestamp()
      where executor=(select executor from atum_private.company_private_cos_identity_jobs
        where membership_incarnation=p.membership_incarnation) and state not in ('revoking','revoked');
    update atum.matrix_executors set state='revoking',expires_at=null
      where id=(select executor from atum_private.company_private_cos_identity_jobs
        where membership_incarnation=p.membership_incarnation) and state not in ('revoking','revoked');
  end if;
  return new;
end $$;
create trigger company_private_cos_membership_sync after insert or update of state,admission_epoch
  on atum_private.company_memberships for each row execute function atum_private.company_private_cos_membership_sync();

create function atum_private.company_private_cos_funding_policy_ensure() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare m atum_private.matrix_model_policy;c atum_private.matrix_model_catalog;
  d atum_private.cloud_dispatch_policy;
begin
  select * into m from atum_private.matrix_model_policy where singleton and active;
  select * into c from atum_private.matrix_model_catalog where alias=m.default_alias and active;
  select * into d from atum_private.cloud_dispatch_policy where singleton and active;
  if m.singleton is null or c.alias is null then return new;end if;
  insert into atum_private.company_funding_policy(
    company,enabled,task_limit,revision,model_policy_digest,compute_seconds)
  values(new.company,true,coalesce(d.model_ceiling_micro_protons,c.max_turn_micro_protons),1,
    m.policy_digest,coalesce(d.compute_seconds,120)) on conflict(company) do nothing;
  return new;
end $$;
create trigger company_private_cos_funding_policy_ensure after insert
  on atum_private.company_private_cos_pairs for each row
  execute function atum_private.company_private_cos_funding_policy_ensure();

-- Cheap backfill only. No identity, room, home, executor or paid work.
insert into atum_private.company_private_cos_pairs(company,member,membership_incarnation,membership_epoch)
select m.company,m.member,gen_random_uuid(),m.admission_epoch from atum_private.company_memberships m
join atum.principals h on h.id=m.member join atum_private.company_workspaces w on w.principal=m.company
where m.state='active' and m.admission_epoch>0 and h.kind='human' and h.state='active' and w.retired_at is null;
insert into atum_private.company_private_cos_greetings(company,member,membership_incarnation)
select company,member,membership_incarnation from atum_private.company_private_cos_pairs;

create function atum.company_private_cos_read(p_actor uuid,p_company uuid) returns jsonb
language sql security definer set search_path=pg_catalog,pg_temp as $$
  select atum_private.company_private_cos_view(p_actor,p_company)
$$;
create function atum.company_private_cos_ensure(p_actor uuid,p_company uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare p atum_private.company_private_cos_pairs;prior atum_private.company_private_cos_ensure_requests;
  request_id uuid;agent_id uuid;username_value text;result_value jsonb;
begin
  if p_input is null or not atum_private.json_keys_exact(p_input,
      array['schemaVersion','requestId','action','trigger'],array['locale'])
    or p_input->>'schemaVersion'<>'1' or not atum_private.json_uuid(p_input->'requestId')
    or p_input->>'action'<>'ensure' or p_input->>'trigger' not in ('dm_open','first_company_visit')
    or p_input ? 'locale' and p_input->>'locale' not in ('en','vi','ja','zh','zh-hant')
    then raise exception 'matrix_invalid';end if;
  perform pg_advisory_xact_lock(hashtextextended('company-private-cos:'||p_company::text||':'||p_actor::text,377));
  perform 1 from atum_private.company_memberships m join atum.principals h on h.id=m.member
    join atum_private.company_workspaces w on w.principal=m.company
    where m.company=p_company and m.member=p_actor and m.state='active' and h.kind='human'
      and h.state='active' and w.retired_at is null for share of m,h,w;
  if not found then raise exception 'matrix_denied';end if;
  select * into p from atum_private.company_private_cos_pairs where company=p_company and member=p_actor
    and state in ('uncreated','preparing','ready') for update;
  if not found then raise exception 'matrix_unavailable' using errcode='PT503';end if;
  request_id:=(p_input->>'requestId')::uuid;
  select * into prior from atum_private.company_private_cos_ensure_requests where actor=p_actor and request=request_id;
  if found then
    if prior.company<>p_company or prior.membership_incarnation<>p.membership_incarnation or prior.input<>p_input
      then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
    return prior.result;
  end if;
  if p.state='uncreated' then
    insert into atum.principals(kind) values('agent') returning id into agent_id;
    username_value:='agent-'||substr(ledger._fingerprint(jsonb_build_array(
      p_company,p_actor,p.membership_incarnation)),1,20);
    insert into atum_private.company_private_cos_identity_jobs(
      membership_incarnation,company,member,agent,request,username)
    values(p.membership_incarnation,p_company,p_actor,agent_id,request_id,username_value);
    update atum_private.company_private_cos_pairs set state='preparing',
      locale=coalesce(p_input->>'locale',locale),updated_at=clock_timestamp()
      where membership_incarnation=p.membership_incarnation;
  elsif p_input ? 'locale' and p.locale<>p_input->>'locale' then
    update atum_private.company_private_cos_pairs set locale=p_input->>'locale',updated_at=clock_timestamp()
      where membership_incarnation=p.membership_incarnation returning * into p;
  end if;
  result_value:=jsonb_build_object('schemaVersion',2,'profile','atum.company-private-cos/1.1',
    'state','preparing','pair',atum_private.company_private_cos_pair_json(p),
    'greetingState','pending','operationId',request_id);
  insert into atum_private.company_private_cos_ensure_requests(actor,request,company,membership_incarnation,input,result)
    values(p_actor,request_id,p_company,p.membership_incarnation,p_input,result_value);
  return result_value;
end $$;

create function atum.company_private_cos_work(p_controller uuid,p_credential_digest text,p_cursor uuid default null)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare items jsonb;teardown_items jsonb;purge_items jsonb;next_cursor uuid;
begin
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest) then raise exception 'matrix_denied';end if;
  update atum_private.company_private_cos_identity_jobs j set controller=p_controller where j.membership_incarnation in (
    select x.membership_incarnation from atum_private.company_private_cos_identity_jobs x
    left join atum_private.cloud_controllers c on c.id=x.controller
    where x.state='desired' and (p_cursor is null or x.membership_incarnation>p_cursor)
      and (x.controller is null or not coalesce(c.active,false) or c.retired_at is not null)
    order by x.membership_incarnation limit 100);
  with page as (select j.* from atum_private.company_private_cos_identity_jobs j
    join atum_private.company_private_cos_pairs pair using(membership_incarnation)
    left join atum_private.company_private_cos_greetings greeting
      on greeting.company=j.company and greeting.member=j.member
        and greeting.membership_incarnation=j.membership_incarnation
    left join atum_private.cloud_enrollments enrollment on enrollment.executor=j.executor
    where j.controller=p_controller and j.state in ('desired','provisioned','bound','attention')
      and pair.state in ('preparing','ready') and (p_cursor is null or j.membership_incarnation>p_cursor)
      and (j.state='bound' and pair.state='ready' or pair.state='preparing'
        or greeting.state in ('pending','publishing')
        or enrollment.state is null or enrollment.state<>'active' or enrollment.trust<>'trusted'
        or exists(select 1 from atum_private.company_ai_runs run
          where run.membership_incarnation=j.membership_incarnation
            and run.state in ('queued','claimed','dispatched','stopped','failed','uncertain')))
    order by j.membership_incarnation limit 100)
  select coalesce(jsonb_agg(jsonb_build_object('companyPrincipal',page.company,'memberPrincipal',page.member,
      'membershipIncarnation',page.membership_incarnation,'agentPrincipal',page.agent,'executorId',page.executor,
      'homeId',page.home,'username',page.username,'displayName','Chief of Staff','authorityEpoch',p.authority_epoch)
      order by page.membership_incarnation),'[]'::jsonb),
    (array_agg(page.membership_incarnation order by page.membership_incarnation desc))[1]
    into items,next_cursor from page join atum_private.company_private_cos_pairs p
      on p.membership_incarnation=page.membership_incarnation;
  select coalesce(jsonb_agg(jsonb_build_object('companyPrincipal',p.company,'memberPrincipal',p.member,
      'membershipIncarnation',p.membership_incarnation,'agentPrincipal',j.agent,'executorId',j.executor,
      'homeId',j.home) order by p.retired_at),'[]'::jsonb) into teardown_items
    from atum_private.company_private_cos_pairs p join atum_private.company_private_cos_identity_jobs j
      on j.membership_incarnation=p.membership_incarnation
    where p.state='retired' and j.controller=p_controller and j.teardown_state in ('pending','revoking');
  select coalesce(jsonb_agg(jsonb_build_object('companyPrincipal',p.company,'memberPrincipal',p.member,
      'membershipIncarnation',p.membership_incarnation,'agentPrincipal',j.agent,'executorId',j.executor,
      'homeId',j.home,'purgeAt',p.purge_at) order by p.purge_at),'[]'::jsonb) into purge_items
    from atum_private.company_private_cos_pairs p join atum_private.company_private_cos_identity_jobs j
      on j.membership_incarnation=p.membership_incarnation
    where p.state='retired' and p.purge_at<=clock_timestamp() and j.controller=p_controller
      and not exists(select 1 from atum_private.company_private_cos_purge_receipts r
        where r.membership_incarnation=p.membership_incarnation);
  return jsonb_build_object('schemaVersion',2,'items',items,'teardown',teardown_items,
    'purge',purge_items,'nextCursor',next_cursor);
end $$;

create function atum.company_private_cos_room_plan(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare j atum_private.company_private_cos_identity_jobs;p atum_private.company_private_cos_pairs;
  w atum_private.company_workspaces;m atum_private.company_channel_manager;
  b atum_private.company_private_cos_bindings;
  member_user text;mapping_count bigint;
begin
  if p_input is null or not atum_private.json_keys_exact(p_input,
      array['schemaVersion','membershipIncarnation']) or p_input->>'schemaVersion'<>'1'
    or not atum_private.json_uuid(p_input->'membershipIncarnation')
    or not atum_private.cloud_controller_current(p_controller,p_credential_digest)
    then raise exception 'matrix_denied';end if;
  select * into j from atum_private.company_private_cos_identity_jobs
    where executor=p_executor and controller=p_controller
      and membership_incarnation=(p_input->>'membershipIncarnation')::uuid for share;
  select * into p from atum_private.company_private_cos_pairs
    where membership_incarnation=j.membership_incarnation for share;
  select * into b from atum_private.company_private_cos_bindings
    where membership_incarnation=j.membership_incarnation for share;
  select * into w from atum_private.company_workspaces where principal=j.company for share;
  select * into m from atum_private.company_channel_manager where singleton
    and controller=p_controller and assignment_state='active' and session_state='active'
    and trust='active' and session_expires>clock_timestamp() for share;
  if j.executor is null or j.state not in ('provisioned','bound') or j.matrix_user is null
    or p.state not in ('preparing','ready') or w.principal is null or m.executor is null
    or p.state='ready' and b.executor is null
    or not exists(select 1 from atum_private.company_memberships membership
      where membership.company=j.company and membership.member=j.member and membership.state='active'
        and membership.admission_epoch=p.membership_epoch)
    then raise exception 'matrix_denied';end if;
  select min(hu.matrix_user),count(*) into member_user,mapping_count
    from atum.principal_identities identity_row
    join atum_private.human_matrix_users hu on hu.principal=identity_row.principal
      and hu.issuer=identity_row.issuer and hu.mas_user=identity_row.subject
    where identity_row.principal=j.member and identity_row.issuer=w.issuer;
  if mapping_count<>1 or member_user is null or member_user=j.matrix_user
    then raise exception 'matrix_denied';end if;
  return jsonb_build_object('schemaVersion',1,'attemptId',j.request,'companyId',j.company,
    'membershipIncarnation',j.membership_incarnation,'executorId',j.executor,
    'state',case when p.state='ready' then 'ready' when b.executor is not null then 'bound' else 'create' end,
    'roomId',b.room,
    'classification','company_private_cos','roomType','io.atum.assistant',
    'roomName','Chief of Staff','roomVersion','11','preset','private_chat','direct',true,
    'encrypted',false,'historyVisibility','joined',
    'joinRule','invite','guestAccess','forbidden','managerPower',100,
    'participantPower',0,'invitePower',100,'managerLeaves',true,
    'powerLevels',jsonb_build_object(
      'users',jsonb_build_object(m.matrix_user,100,member_user,0,j.matrix_user,0),
      'users_default',0,'events_default',0,'state_default',100,
      'invite',100,'kick',100,'ban',100,'redact',100,
      'events',jsonb_build_object(
        'm.room.join_rules',100,'m.room.power_levels',100,
        'm.room.history_visibility',100,'m.room.encryption',100,
        'm.room.guest_access',100,'m.room.name',100,'m.room.avatar',100,
        'm.room.topic',100,'io.atum.company_private_cos',100,
        'm.room.server_acl',100,'m.room.tombstone',100)),
    'participants',jsonb_build_array(
      jsonb_build_object('role','member','userId',member_user),
      jsonb_build_object('role','agent','userId',j.matrix_user)),
    'marker',jsonb_build_object('type','io.atum.company_private_cos','stateKey','',
      'content',jsonb_build_object('v',1,'classification','company_private_cos',
        'companyId',j.company,'membershipIncarnation',j.membership_incarnation,
        'executorId',j.executor,'attemptId',j.request)),
    'manager',jsonb_build_object('executorId',m.executor,'userId',m.matrix_user,
      'assignmentEpoch',m.assignment_epoch));
end $$;

create function atum.company_private_cos_teardown_plan(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare j atum_private.company_private_cos_identity_jobs;p atum_private.company_private_cos_pairs;
  x atum.matrix_executors;
begin
  if p_input is null or not atum_private.json_keys_exact(p_input,
      array['schemaVersion','membershipIncarnation']) or p_input->>'schemaVersion'<>'1'
    or not atum_private.json_uuid(p_input->'membershipIncarnation')
    or not atum_private.cloud_controller_current(p_controller,p_credential_digest)
    then raise exception 'matrix_denied';end if;
  select * into j from atum_private.company_private_cos_identity_jobs where executor=p_executor
    and controller=p_controller and membership_incarnation=(p_input->>'membershipIncarnation')::uuid
    and state='retired' for update;
  select * into p from atum_private.company_private_cos_pairs
    where membership_incarnation=j.membership_incarnation and state='retired' for share;
  select * into x from atum.matrix_executors where id=p_executor for update;
  if j.executor is null or p.membership_incarnation is null or x.id is null then raise exception 'matrix_denied';end if;
  if j.teardown_state='complete' then
    return jsonb_build_object('schemaVersion',1,'membershipIncarnation',j.membership_incarnation,
      'executorId',j.executor,'state','complete','providerAllowed',false,'_sessionId',null);end if;
  if x.session_id is null then
    update atum.matrix_executors set state='revoked',expires_at=null,updated_at=clock_timestamp()
      where id=p_executor;
    update atum_private.cloud_enrollments set state='revoked',trust='recovery_needed',updated_at=clock_timestamp()
      where executor=p_executor;
    update atum_private.company_ai_session_operations set state='revoked',updated_at=clock_timestamp()
      where executor=p_executor and state in ('pending','uncertain','committed');
    delete from atum_private.company_ai_leases where executor=p_executor;
    update atum_private.company_private_cos_identity_jobs set teardown_state='complete',teardown_at=clock_timestamp()
      where executor=p_executor returning * into j;
    return jsonb_build_object('schemaVersion',1,'membershipIncarnation',j.membership_incarnation,
      'executorId',j.executor,'state','complete','providerAllowed',false,'_sessionId',null);end if;
  update atum_private.company_private_cos_identity_jobs set teardown_state='revoking'
    where executor=p_executor returning * into j;
  return jsonb_build_object('schemaVersion',1,'membershipIncarnation',j.membership_incarnation,
    'executorId',j.executor,'state','revoking','providerAllowed',true,'_sessionId',x.session_id);
end $$;

create function atum.company_private_cos_teardown_complete(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare j atum_private.company_private_cos_identity_jobs;x atum.matrix_executors;
begin
  if p_input is null or not atum_private.json_keys_exact(p_input,
      array['schemaVersion','membershipIncarnation','sessionId']) or p_input->>'schemaVersion'<>'1'
    or not atum_private.json_uuid(p_input->'membershipIncarnation')
    or p_input->>'sessionId' !~ '^[A-Za-z0-9]{1,255}$'
    or not atum_private.cloud_controller_current(p_controller,p_credential_digest)
    then raise exception 'matrix_denied';end if;
  select * into j from atum_private.company_private_cos_identity_jobs where executor=p_executor
    and controller=p_controller and membership_incarnation=(p_input->>'membershipIncarnation')::uuid
    and state='retired' for update;
  select * into x from atum.matrix_executors where id=p_executor for update;
  if j.executor is null or j.teardown_state not in ('revoking','complete') or x.id is null
    or j.teardown_state='revoking' and x.session_id is distinct from p_input->>'sessionId'
    then raise exception 'matrix_denied';end if;
  if j.teardown_state<>'complete' then
    update atum.matrix_executors set state='revoked',session_id=null,expires_at=null,updated_at=clock_timestamp()
      where id=p_executor;
    update atum_private.cloud_enrollments set state='revoked',trust='recovery_needed',updated_at=clock_timestamp()
      where executor=p_executor;
    update atum_private.company_ai_session_operations set state='revoked',updated_at=clock_timestamp()
      where executor=p_executor and state in ('pending','uncertain','committed');
    delete from atum_private.company_ai_leases where executor=p_executor;
    update atum_private.company_private_cos_identity_jobs set teardown_state='complete',teardown_at=clock_timestamp()
      where executor=p_executor;
  end if;
  return jsonb_build_object('schemaVersion',1,'membershipIncarnation',j.membership_incarnation,
    'executorId',j.executor,'state','complete');
end $$;

create function atum.company_private_cos_identity_bound(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare j atum_private.company_private_cos_identity_jobs;p atum_private.company_private_cos_pairs;
  b atum_private.company_private_cos_bindings;request_hash text;
begin
  if p_input is null or not atum_private.json_keys_exact(p_input,
      array['schemaVersion','membershipIncarnation','issuer','masUser','matrixUser','roomId','profileDigest'])
    or p_input->>'schemaVersion'<>'1' or not atum_private.json_uuid(p_input->'membershipIncarnation')
    or p_input->>'masUser' !~ '^[A-Za-z0-9]{1,64}$'
    or p_input->>'matrixUser' !~ '^@[!-9;-~]{1,255}:[!-~]{1,255}$'
    or p_input->>'roomId' !~ '^![!-9;-~]{1,255}:[!-~]{1,255}$'
    or p_input->>'profileDigest' !~ '^[a-f0-9]{64}$'
    or not atum_private.cloud_controller_current(p_controller,p_credential_digest)
    then raise exception 'matrix_denied';end if;
  select * into j from atum_private.company_private_cos_identity_jobs
    where executor=p_executor and controller=p_controller for update;
  select * into p from atum_private.company_private_cos_pairs where membership_incarnation=j.membership_incarnation for update;
  if j.executor is null or j.membership_incarnation<>(p_input->>'membershipIncarnation')::uuid or p.state<>'preparing'
    then raise exception 'matrix_denied';end if;
  select * into b from atum_private.company_private_cos_bindings where membership_incarnation=j.membership_incarnation;
  if found then
    if b.executor<>p_executor or b.room<>p_input->>'roomId' then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
    return atum_private.company_private_cos_view(j.member,j.company);
  end if;
  perform pg_advisory_xact_lock(hashtextextended(jsonb_build_array(p_input->>'issuer',p_input->>'masUser')::text,377));
  if exists(select 1 from atum.principal_identities where issuer=p_input->>'issuer' and subject=p_input->>'masUser')
    or exists(select 1 from atum_private.human_matrix_users where matrix_user=p_input->>'matrixUser')
    or exists(select 1 from atum.matrix_agents where matrix_user=p_input->>'matrixUser')
    then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
  insert into atum.matrix_agents(owner,principal,issuer,mas_user,matrix_user)
    values(j.company,j.agent,p_input->>'issuer',p_input->>'masUser',p_input->>'matrixUser');
  delete from atum.assistants where owner_principal=j.company and principal=j.agent;
  update atum.matrix_agents set answering_mode='cloud',answering_mode_changed_at=clock_timestamp()
    where owner=j.company and principal=j.agent;
  insert into atum.matrix_executors(id,owner,device,operation_id,state,agent,kind)
    values(j.executor,j.company,j.device,gen_random_uuid(),'creating',j.agent,'company_private_cos');
  request_hash:=ledger._fingerprint(jsonb_build_array(j.company,j.member,j.membership_incarnation,
    j.agent,j.executor,'company_private_cos'));
  insert into atum_private.cloud_enrollments(
    id,owner,agent,kind,executor,controller,request_id,request_hash,disclosure_version,state)
  values(j.enrollment,j.company,j.agent,'company_private_cos',j.executor,p_controller,j.request,request_hash,1,'provisioning');
  insert into atum_private.cloud_lease_generations(agent,generation,selection_reason) values(j.agent,1,'only_eligible');
  insert into atum_private.agent_home_policies(agent_principal,owner_principal,fallback_order)
    values(j.agent,j.company,jsonb_build_array(jsonb_build_object(
      'destination',atum_private.agent_home_location('cloud',null),'enabled',true)));
  insert into atum_private.agent_home_placements(home_id,owner_principal,agent_principal,location_kind,
    home_epoch,placement_revision,selected_generation,rollback_floor_generation)
  values(j.home,j.company,j.agent,'cloud',1,1,1,1);
  insert into atum_private.agent_home_checkpoints(checkpoint_id,home_id,owner_principal,agent_principal,
    generation,parent_generation,producing_home_epoch,expected_placement_revision,
    manifest_sha256,upload_verified,state,committed_at)
  values(gen_random_uuid(),j.home,j.company,j.agent,1,null,1,1,repeat('0',64),true,'genesis',clock_timestamp());
  insert into atum_private.company_private_cos_bindings(
    membership_incarnation,company,member,agent,executor,home,room,profile_digest)
  values(j.membership_incarnation,j.company,j.member,j.agent,j.executor,j.home,p_input->>'roomId',p_input->>'profileDigest');
  update atum_private.company_private_cos_identity_jobs set state='bound',bound_at=clock_timestamp()
    where membership_incarnation=j.membership_incarnation;
  return atum_private.company_private_cos_view(j.member,j.company);
end $$;

create function atum_private.company_private_cos_binding_private(p_executor uuid) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare j atum_private.company_private_cos_identity_jobs;p atum_private.company_private_cos_pairs;
  b atum_private.company_private_cos_bindings;x atum.matrix_executors;h atum_private.agent_home_placements;
  c atum_private.company_ai_custody;e atum_private.cloud_enrollments;
begin
  select * into j from atum_private.company_private_cos_identity_jobs where executor=p_executor;
  select * into p from atum_private.company_private_cos_pairs where membership_incarnation=j.membership_incarnation;
  select * into b from atum_private.company_private_cos_bindings where membership_incarnation=j.membership_incarnation;
  select * into x from atum.matrix_executors where id=p_executor;
  select * into h from atum_private.agent_home_placements where home_id=j.home;
  select * into c from atum_private.company_ai_custody where executor=p_executor
    and assignment_epoch=p.authority_epoch and home_epoch=h.home_epoch;
  select * into e from atum_private.cloud_enrollments where executor=p_executor;
  if j.executor is null or p.membership_incarnation is null or b.executor is null then raise exception 'matrix_denied';end if;
  return jsonb_build_object('binding',jsonb_build_object('scope',jsonb_build_object(
      'pair',atum_private.company_private_cos_pair_json(p),'authorityEpoch',p.authority_epoch,
      'contextEpoch',p.context_epoch,'homeGeneration',p.home_generation),
    'agentPrincipal',j.agent,'agentUserId',j.matrix_user,'executorId',j.executor,'homeId',j.home,
    'roomId',b.room,'storeGeneration',b.store_generation,'profileDigest',b.profile_digest),
    'deviceId',j.device,'homeEpoch',h.home_epoch,'custodyGeneration',coalesce(c.generation,0),
    'sessionState',x.state,'trustState',e.trust,'_issuer',j.issuer,'_masUser',j.mas_user,
    '_sessionId',x.session_id);
end $$;

create function atum_private.company_private_cos_assert_term(
  p_controller uuid,p_digest text,p_executor uuid,p_assignment_epoch bigint,p_home_epoch bigint,
  p_holder uuid,p_token text) returns atum_private.company_private_cos_pairs
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare p atum_private.company_private_cos_pairs;j atum_private.company_private_cos_identity_jobs;
  l atum_private.company_ai_leases;
begin
  if not atum_private.cloud_controller_current(p_controller,p_digest) then raise exception 'matrix_denied';end if;
  select pair_row.* into p from atum_private.company_private_cos_pairs pair_row
    join atum_private.company_private_cos_identity_jobs job using(membership_incarnation)
    join atum_private.company_private_cos_bindings b using(membership_incarnation)
    join atum_private.cloud_enrollments e on e.executor=job.executor and e.controller=p_controller
      and e.kind='company_private_cos' and e.state not in ('revoking','revoked')
    join atum_private.agent_home_placements h on h.home_id=job.home and h.state='active'
      and h.home_epoch=p_home_epoch and h.active_move_id is null
    where job.executor=p_executor and pair_row.state in ('preparing','ready')
      and pair_row.authority_epoch=p_assignment_epoch for share of pair_row,job,e,h;
  select * into j from atum_private.company_private_cos_identity_jobs where executor=p_executor;
  if not found then raise exception 'matrix_denied';end if;
  select * into l from atum_private.company_ai_leases where executor=p_executor for share;
  if not found or l.assignment_epoch<>p_assignment_epoch or l.home_epoch<>p_home_epoch
    or l.holder<>p_holder or l.token<>p_token or l.expires_at<=clock_timestamp() then raise exception 'matrix_denied';end if;
  return p;
end $$;

create function atum.company_private_cos_lifecycle(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_resource text,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare p atum_private.company_private_cos_pairs;j atum_private.company_private_cos_identity_jobs;
  h atum_private.agent_home_placements;l atum_private.company_ai_leases;c atum_private.company_ai_custody;
  x atum.matrix_executors;e atum_private.cloud_enrollments;op atum_private.company_ai_session_operations;
  holder uuid;token text;assignment bigint;v_home_epoch bigint;store_generation bigint;
  generation_value bigint;now_at timestamptz:=clock_timestamp();
begin
  if p_input is null or jsonb_typeof(p_input)<>'object' or octet_length(p_input::text)>16790000
    or p_resource not in ('lease','session_begin','session_commit','session_abandon','session_revoked','custody')
    or not atum_private.cloud_controller_current(p_controller,p_credential_digest) then raise exception 'matrix_invalid';end if;
  select * into j from atum_private.company_private_cos_identity_jobs where executor=p_executor
    and controller=p_controller and state='bound' for update;
  select * into p from atum_private.company_private_cos_pairs where membership_incarnation=j.membership_incarnation
    and state in ('preparing','ready') for update;
  select * into h from atum_private.agent_home_placements where home_id=j.home and state='active' for share;
  select * into x from atum.matrix_executors where id=p_executor for update;
  select * into e from atum_private.cloud_enrollments where executor=p_executor for update;
  if j.executor is null or p.membership_incarnation is null or h.home_id is null then raise exception 'matrix_denied';end if;
  if p_resource='lease' then
    if p_input->>'schemaVersion'<>'1' or p_input->>'operation' not in ('acquire','renew','release')
      or atum_private.json_int(p_input->'assignmentEpoch',1,9007199254740991) is null
      or atum_private.json_int(p_input->'homeEpoch',1,9007199254740991) is null
      or not atum_private.json_uuid(p_input->'holderId')
      or not atum_private.json_keys_exact(p_input,case when p_input->>'operation'='acquire'
        then array['schemaVersion','operation','assignmentEpoch','homeEpoch','holderId']
        else array['schemaVersion','operation','assignmentEpoch','homeEpoch','holderId','leaseToken'] end)
      then raise exception 'matrix_invalid';end if;
    assignment:=(p_input->>'assignmentEpoch')::bigint;v_home_epoch:=(p_input->>'homeEpoch')::bigint;
    holder:=(p_input->>'holderId')::uuid;
    if p.authority_epoch<>assignment or h.home_epoch<>v_home_epoch then raise exception 'matrix_denied';end if;
    select * into l from atum_private.company_ai_leases where executor=p_executor for update;
    if p_input->>'operation'='acquire' then
      if found and l.expires_at>now_at then
        if l.holder<>holder then return jsonb_build_object('schemaVersion',1,'state','free',
          'assignmentEpoch',assignment,'homeEpoch',v_home_epoch);end if;
      else
        insert into atum_private.cloud_lease_generations(agent,generation,selection_reason)
        values(j.agent,1,'only_eligible') on conflict(agent) do update
          set generation=atum_private.cloud_lease_generations.generation+1 returning generation into generation_value;
        insert into atum_private.company_ai_leases(executor,assignment_epoch,home_epoch,holder,token,generation,acquired_at,expires_at)
        values(p_executor,assignment,v_home_epoch,holder,replace(gen_random_uuid()::text,'-','')||replace(gen_random_uuid()::text,'-',''),
          generation_value,now_at,now_at+interval '90 seconds')
        on conflict(executor) do update set assignment_epoch=excluded.assignment_epoch,home_epoch=excluded.home_epoch,
          holder=excluded.holder,token=excluded.token,generation=excluded.generation,
          acquired_at=excluded.acquired_at,expires_at=excluded.expires_at returning * into l;
      end if;
    else
      token:=p_input->>'leaseToken';
      if not found or l.holder<>holder or l.token<>token or l.assignment_epoch<>assignment
        or l.home_epoch<>v_home_epoch or l.expires_at<=now_at then raise exception 'matrix_denied';end if;
      if p_input->>'operation'='release' then
        delete from atum_private.company_ai_leases where executor=p_executor;
        return jsonb_build_object('schemaVersion',1,'state','free','assignmentEpoch',assignment,'homeEpoch',v_home_epoch);
      end if;
      update atum_private.company_ai_leases set expires_at=now_at+interval '90 seconds'
        where executor=p_executor returning * into l;
    end if;
    return jsonb_build_object('schemaVersion',1,'state','held','executorId',p_executor,'holderId',l.holder,
      'leaseToken',l.token,'leaseGeneration',l.generation,'assignmentEpoch',l.assignment_epoch,
      'homeEpoch',l.home_epoch,'acquiredAtMs',floor(extract(epoch from l.acquired_at)*1000)::bigint,
      'expiresAtMs',floor(extract(epoch from l.expires_at)*1000)::bigint);
  end if;
  if p_resource in ('session_begin','custody') then
    assignment:=atum_private.json_int(p_input->'assignmentEpoch',1,9007199254740991);
    v_home_epoch:=atum_private.json_int(p_input->'homeEpoch',1,9007199254740991);
    store_generation:=atum_private.json_int(p_input->'storeGeneration',1,9007199254740991);
    if assignment is null or v_home_epoch is null or store_generation is null or not atum_private.json_uuid(p_input->'holderId')
      or length(coalesce(p_input->>'leaseToken','')) not between 32 and 512 then raise exception 'matrix_invalid';end if;
    holder:=(p_input->>'holderId')::uuid;token:=p_input->>'leaseToken';
    perform atum_private.company_private_cos_assert_term(p_controller,p_credential_digest,p_executor,
      assignment,v_home_epoch,holder,token);
    if store_generation<>1 then raise exception 'matrix_denied';end if;
  end if;
  if p_resource='session_begin' then
    if p_input->>'schemaVersion'<>'1' or p_input->>'operation' not in ('create','rotate')
      or not atum_private.json_keys_exact(p_input,array['schemaVersion','operation','assignmentEpoch','homeEpoch',
        'holderId','leaseToken','storeGeneration']) then raise exception 'matrix_invalid';end if;
    select * into op from atum_private.company_ai_session_operations where executor=p_executor and state='pending' for update;
    if found then return atum_private.company_private_cos_binding_private(p_executor)||jsonb_build_object(
      'operationId',op.operation,'action',op.action,'providerAllowed',false);end if;
    if p_input->>'operation'='create' and x.state<>'creating'
      or p_input->>'operation'='rotate' and (x.state<>'active' or x.expires_at<=now_at) then raise exception 'matrix_denied';end if;
    insert into atum_private.company_ai_session_operations(executor,action,assignment_epoch,home_epoch,store_generation)
    values(p_executor,p_input->>'operation',assignment,v_home_epoch,store_generation) returning * into op;
    update atum.matrix_executors set state=case when op.action='create' then 'creating' else 'rotating' end,
      operation_id=op.operation,updated_at=now_at where id=p_executor;
    return atum_private.company_private_cos_binding_private(p_executor)||jsonb_build_object(
      'operationId',op.operation,'action',op.action,'providerAllowed',true);
  elsif p_resource='session_commit' then
    if not atum_private.json_uuid(p_input->'operationId') or p_input->>'sessionId' !~ '^[A-Za-z0-9]{1,255}$'
      or jsonb_typeof(p_input->'expiresAt')<>'string' then raise exception 'matrix_invalid';end if;
    select * into op from atum_private.company_ai_session_operations
      where operation=(p_input->>'operationId')::uuid and executor=p_executor for update;
    if not found then raise exception 'matrix_denied';end if;
    if op.state='committed' then return jsonb_build_object('schemaVersion',1,'committed',true);end if;
    if op.state<>'pending' or (p_input->>'expiresAt')::timestamptz<=now_at
      or (p_input->>'expiresAt')::timestamptz>now_at+interval '1 hour 5 seconds' then raise exception 'matrix_denied';end if;
    perform atum_private.company_private_cos_assert_term(p_controller,p_credential_digest,p_executor,
      op.assignment_epoch,op.home_epoch,(p_input->>'holderId')::uuid,p_input->>'leaseToken');
    update atum.matrix_executors set state='active',session_id=p_input->>'sessionId',
      expires_at=(p_input->>'expiresAt')::timestamptz,updated_at=now_at where id=p_executor;
    update atum_private.company_ai_session_operations set state='committed',session_id=p_input->>'sessionId',
      expires_at=(p_input->>'expiresAt')::timestamptz,updated_at=now_at where operation=op.operation;
    update atum_private.cloud_enrollments set state=case when trust='trusted' then 'active' else 'awaiting_trust' end
      where executor=p_executor;
    return jsonb_build_object('schemaVersion',1,'committed',true);
  elsif p_resource='session_abandon' then
    if not atum_private.json_uuid(p_input->'operationId') then raise exception 'matrix_invalid';end if;
    update atum_private.company_ai_session_operations set state='uncertain',updated_at=now_at
      where operation=(p_input->>'operationId')::uuid and executor=p_executor and state='pending';
    update atum.matrix_executors set state='revoking',updated_at=now_at where id=p_executor;
    update atum_private.cloud_enrollments set state='revoking',trust='recovery_needed' where executor=p_executor;
    update atum_private.company_private_cos_identity_jobs set state='attention' where executor=p_executor;
    delete from atum_private.company_ai_leases where executor=p_executor;
    return jsonb_build_object('schemaVersion',1,'abandoned',true);
  elsif p_resource='session_revoked' then
    update atum.matrix_executors set state='revoked',expires_at=null,updated_at=now_at
      where id=p_executor and state='revoking';
    update atum_private.cloud_enrollments set state='revoked',trust='recovery_needed' where executor=p_executor;
    return jsonb_build_object('schemaVersion',1,'revoked',true);
  elsif p_resource='custody' then
    if p_input->>'schemaVersion'<>'1' or p_input->>'operation' not in ('get','put')
      or not atum_private.json_keys_exact(p_input,case when p_input->>'operation'='get'
        then array['schemaVersion','operation','assignmentEpoch','homeEpoch','holderId','leaseToken','storeGeneration']
        else array['schemaVersion','operation','assignmentEpoch','homeEpoch','holderId','leaseToken','storeGeneration',
          'expectedGeneration','sealedCiphertext'] end) then raise exception 'matrix_invalid';end if;
    select * into c from atum_private.company_ai_custody where executor=p_executor
      and assignment_epoch=assignment and home_epoch=v_home_epoch for update;
    if p_input->>'operation'='put' then
      if found and c.sealed_ciphertext<>p_input->>'sealedCiphertext'
        then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
      if not found then
        if atum_private.json_int(p_input->'expectedGeneration',0,9007199254740991)<>0
          then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
        insert into atum_private.company_ai_custody(
          executor,assignment_epoch,home_epoch,store_generation,generation,sealed_ciphertext)
        values(p_executor,assignment,v_home_epoch,store_generation,1,p_input->>'sealedCiphertext') returning * into c;
      end if;
      if x.state='active' and x.expires_at>now_at then
        update atum_private.cloud_enrollments set trust='trusted',state='active' where executor=p_executor;
      end if;
    end if;
    if c.executor is null then return jsonb_build_object('schemaVersion',1,'state','empty','executorId',p_executor,
      'assignmentEpoch',assignment,'homeEpoch',v_home_epoch,'storeGeneration',store_generation,
      'custodyGeneration',0,'sealedCiphertext',null);end if;
    return jsonb_build_object('schemaVersion',1,'state','published','executorId',p_executor,
      'assignmentEpoch',assignment,'homeEpoch',v_home_epoch,'storeGeneration',store_generation,
      'custodyGeneration',c.generation,'sealedCiphertext',c.sealed_ciphertext);
  end if;
  raise exception 'matrix_invalid';
end $$;

create function atum.company_private_cos_session_mode(
  p_controller uuid,p_credential_digest text,p_executor uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare j atum_private.company_private_cos_identity_jobs;p atum_private.company_private_cos_pairs;
  x atum.matrix_executors;
begin
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest)
    then raise exception 'matrix_denied';end if;
  select * into j from atum_private.company_private_cos_identity_jobs where executor=p_executor
    and controller=p_controller and state='bound' for share;
  select * into p from atum_private.company_private_cos_pairs where membership_incarnation=j.membership_incarnation
    and state in ('preparing','ready') for share;
  select * into x from atum.matrix_executors where id=p_executor for share;
  if j.executor is null or p.membership_incarnation is null or x.id is null then raise exception 'matrix_denied';end if;
  if x.state='creating' and x.session_id is null then
    return jsonb_build_object('schemaVersion',1,'operation','create');end if;
  if x.state in ('active','rotating') and x.session_id is not null then
    return jsonb_build_object('schemaVersion',1,'operation','rotate');end if;
  raise exception 'matrix_denied';
end $$;

create function atum.company_private_cos_session_rotate_begin(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare j atum_private.company_private_cos_identity_jobs;p atum_private.company_private_cos_pairs;
  x atum.matrix_executors;op atum_private.company_ai_session_operations;now_at timestamptz:=clock_timestamp();
begin
  if p_input is null or not atum_private.json_keys_exact(p_input,array['schemaVersion','operation',
      'assignmentEpoch','homeEpoch','holderId','leaseToken','storeGeneration'])
    or p_input->>'schemaVersion'<>'1' or p_input->>'operation'<>'rotate'
    or atum_private.json_int(p_input->'assignmentEpoch',1,9007199254740991) is null
    or atum_private.json_int(p_input->'homeEpoch',1,9007199254740991) is null
    or atum_private.json_int(p_input->'storeGeneration',1,9007199254740991)<>1
    or not atum_private.json_uuid(p_input->'holderId')
    or length(coalesce(p_input->>'leaseToken','')) not between 32 and 512
    or not atum_private.cloud_controller_current(p_controller,p_credential_digest)
    then raise exception 'matrix_denied';end if;
  select * into j from atum_private.company_private_cos_identity_jobs where executor=p_executor
    and controller=p_controller and state='bound' for update;
  select * into p from atum_private.company_private_cos_pairs where membership_incarnation=j.membership_incarnation
    and state in ('preparing','ready') for share;
  select * into x from atum.matrix_executors where id=p_executor for update;
  if j.executor is null or p.membership_incarnation is null or x.id is null then raise exception 'matrix_denied';end if;
  perform atum_private.company_private_cos_assert_term(p_controller,p_credential_digest,p_executor,
    (p_input->>'assignmentEpoch')::bigint,(p_input->>'homeEpoch')::bigint,
    (p_input->>'holderId')::uuid,p_input->>'leaseToken');
  select * into op from atum_private.company_ai_session_operations
    where executor=p_executor and state='pending' for update;
  if found then
    if op.action='rotate' and x.state='rotating' and x.operation_id=op.operation and x.session_id is not null
      and op.created_at<=now_at-interval '6 minutes' then
      update atum_private.company_ai_session_operations set state='retained',session_id=x.session_id,
        updated_at=now_at where operation=op.operation;
      update atum.matrix_executors set state='active',updated_at=now_at where id=p_executor returning * into x;
    elsif op.action='rotate' then
      return atum_private.company_private_cos_binding_private(p_executor)||jsonb_build_object(
        'operationId',op.operation,'action','rotate','providerAllowed',false);
    else raise exception 'matrix_request_conflict' using errcode='PT409';end if;
  end if;
  if x.state<>'active' or x.session_id is null then raise exception 'matrix_denied';end if;
  insert into atum_private.company_ai_session_operations(
    executor,action,assignment_epoch,home_epoch,store_generation)
  values(p_executor,'rotate',(p_input->>'assignmentEpoch')::bigint,
    (p_input->>'homeEpoch')::bigint,1) returning * into op;
  update atum.matrix_executors set state='rotating',operation_id=op.operation,updated_at=now_at where id=p_executor;
  return atum_private.company_private_cos_binding_private(p_executor)||jsonb_build_object(
    'operationId',op.operation,'action','rotate','providerAllowed',true);
end $$;

create function atum.company_private_cos_session_retain(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare j atum_private.company_private_cos_identity_jobs;x atum.matrix_executors;
  op atum_private.company_ai_session_operations;now_at timestamptz:=clock_timestamp();
begin
  if not atum_private.session_retain_input(p_input)
    or not atum_private.cloud_controller_current(p_controller,p_credential_digest)
    then raise exception 'matrix_denied';end if;
  select * into j from atum_private.company_private_cos_identity_jobs where executor=p_executor
    and controller=p_controller and state='bound' for share;
  select * into x from atum.matrix_executors where id=p_executor for update;
  select * into op from atum_private.company_ai_session_operations
    where operation=(p_input->>'operationId')::uuid and executor=p_executor for update;
  if j.executor is null or op.operation is null or op.action<>'rotate' then raise exception 'matrix_denied';end if;
  if op.state='retained' and op.session_id=p_input->>'sessionId' then
    return jsonb_build_object('schemaVersion',1,'retained',true);end if;
  if op.state<>'pending' or x.state<>'rotating' or x.operation_id is distinct from op.operation
    or x.session_id is distinct from p_input->>'sessionId' then raise exception 'matrix_denied';end if;
  if (p_input->>'stale')::boolean and op.created_at>now_at-interval '6 minutes' then
    return jsonb_build_object('schemaVersion',1,'retained',false);end if;
  update atum_private.company_ai_session_operations set state='retained',session_id=x.session_id,
    updated_at=now_at where operation=op.operation;
  update atum.matrix_executors set state='active',updated_at=now_at where id=p_executor;
  return jsonb_build_object('schemaVersion',1,'retained',true);
end $$;

alter function atum.company_private_cos_identity_bound(uuid,text,uuid,jsonb)
  rename to company_private_cos_identity_bound_pre_r4;

create function atum.company_private_cos_identity_plan(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare j atum_private.company_private_cos_identity_jobs;
begin
  if p_input is null or not atum_private.json_keys_exact(p_input,array['schemaVersion','membershipIncarnation'])
    or p_input->>'schemaVersion'<>'1' or not atum_private.json_uuid(p_input->'membershipIncarnation')
    or not atum_private.cloud_controller_current(p_controller,p_credential_digest) then raise exception 'matrix_invalid';end if;
  select * into j from atum_private.company_private_cos_identity_jobs where executor=p_executor
    and controller=p_controller and membership_incarnation=(p_input->>'membershipIncarnation')::uuid for update;
  if not found or j.state='retired' then raise exception 'matrix_denied';end if;
  return jsonb_build_object('schemaVersion',1,'membershipIncarnation',j.membership_incarnation,
    'executorId',j.executor,'agentPrincipal',j.agent,'homeId',j.home,'username',j.username,
    'state',case when j.state='desired' then 'provision' when j.state='attention' then 'recover' else 'existing' end,
    '_issuer',j.issuer,'_masUser',j.mas_user,'_matrixUser',j.matrix_user);
end $$;

create function atum.company_private_cos_identity_recover(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare j atum_private.company_private_cos_identity_jobs;p atum_private.company_private_cos_pairs;
  l atum_private.company_ai_leases;
begin
  if p_input is null or not atum_private.json_keys_exact(p_input,array['schemaVersion','membershipIncarnation',
      'issuer','masUser','matrixUser']) or p_input->>'schemaVersion'<>'1'
    or not atum_private.cloud_controller_current(p_controller,p_credential_digest) then raise exception 'matrix_invalid';end if;
  select * into j from atum_private.company_private_cos_identity_jobs where executor=p_executor
    and controller=p_controller and membership_incarnation=(p_input->>'membershipIncarnation')::uuid for update;
  select * into p from atum_private.company_private_cos_pairs where membership_incarnation=j.membership_incarnation for update;
  if not found or j.state<>'attention' or p.state not in ('preparing','ready')
    or (j.issuer,j.mas_user,j.matrix_user) is distinct from
      (p_input->>'issuer',p_input->>'masUser',p_input->>'matrixUser') then raise exception 'matrix_denied';end if;
  select * into l from atum_private.company_ai_leases where executor=p_executor for update;
  if found and l.expires_at>clock_timestamp() then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
  delete from atum_private.company_ai_leases where executor=p_executor;
  if exists(select 1 from atum_private.company_ai_session_operations where executor=p_executor
      and state in ('pending','uncertain')) then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
  update atum_private.company_private_cos_pairs set authority_epoch=authority_epoch+1,
    context_epoch=context_epoch+1,state='preparing',updated_at=clock_timestamp()
    where membership_incarnation=p.membership_incarnation returning * into p;
  update atum.matrix_executors set state='creating',session_id=null,expires_at=null,
    operation_id=gen_random_uuid(),updated_at=clock_timestamp() where id=p_executor;
  update atum_private.cloud_enrollments set state='provisioning',trust='pending',updated_at=clock_timestamp()
    where executor=p_executor and kind='company_private_cos';
  update atum_private.company_private_cos_identity_jobs set state='provisioned'
    where executor=p_executor returning * into j;
  return jsonb_build_object('schemaVersion',1,'membershipIncarnation',j.membership_incarnation,
    'executorId',j.executor,'agentPrincipal',j.agent,'homeId',j.home,'issuer',j.issuer,
    'masUser',j.mas_user,'matrixUser',j.matrix_user,'state','recovered',
    'authorityEpoch',p.authority_epoch,'contextEpoch',p.context_epoch,'homeGeneration',p.home_generation);
end $$;

create function atum.company_private_cos_identity_provisioned(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare j atum_private.company_private_cos_identity_jobs;p atum_private.company_private_cos_pairs;
  request_hash text;
begin
  if p_input is null or not atum_private.json_keys_exact(p_input,
      array['schemaVersion','membershipIncarnation','issuer','masUser','matrixUser'])
    or p_input->>'schemaVersion'<>'1' or not atum_private.json_uuid(p_input->'membershipIncarnation')
    or p_input->>'masUser' !~ '^[A-Za-z0-9]{1,64}$'
    or p_input->>'matrixUser' !~ '^@[!-9;-~]{1,255}:[!-~]{1,255}$'
    or not atum_private.cloud_controller_current(p_controller,p_credential_digest) then raise exception 'matrix_denied';end if;
  perform pg_advisory_xact_lock(hashtextextended(
    'company-private-cos-identity:'||p_executor::text,377));
  select * into j from atum_private.company_private_cos_identity_jobs where executor=p_executor
    and controller=p_controller and membership_incarnation=(p_input->>'membershipIncarnation')::uuid for update;
  select * into p from atum_private.company_private_cos_pairs where membership_incarnation=j.membership_incarnation for share;
  if not found or p.state<>'preparing' or j.state not in ('desired','provisioned','bound') then raise exception 'matrix_denied';end if;
  if j.state in ('provisioned','bound') then
    if (j.issuer,j.mas_user,j.matrix_user) is distinct from
      (p_input->>'issuer',p_input->>'masUser',p_input->>'matrixUser')
      then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
    return jsonb_build_object('schemaVersion',1,'membershipIncarnation',j.membership_incarnation,
      'executorId',j.executor,'agentPrincipal',j.agent,'homeId',j.home,'issuer',j.issuer,
      'masUser',j.mas_user,'matrixUser',j.matrix_user,'state',j.state);
  end if;
  perform pg_advisory_xact_lock(hashtextextended(
    jsonb_build_array(p_input->>'issuer',p_input->>'masUser')::text,377));
  if exists(select 1 from atum.principal_identities where issuer=p_input->>'issuer' and subject=p_input->>'masUser')
    or exists(select 1 from atum_private.human_matrix_users where matrix_user=p_input->>'matrixUser')
    or exists(select 1 from atum.matrix_agents where matrix_user=p_input->>'matrixUser')
    then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
  insert into atum.matrix_agents(owner,principal,issuer,mas_user,matrix_user)
    values(j.company,j.agent,p_input->>'issuer',p_input->>'masUser',p_input->>'matrixUser');
  delete from atum.assistants where owner_principal=j.company and principal=j.agent;
  update atum.matrix_agents set answering_mode='cloud',answering_mode_changed_at=clock_timestamp()
    where owner=j.company and principal=j.agent;
  insert into atum.matrix_executors(id,owner,device,operation_id,state,agent,kind)
    values(j.executor,j.company,j.device,gen_random_uuid(),'creating',j.agent,'company_private_cos');
  request_hash:=ledger._fingerprint(jsonb_build_array(
    j.company,j.member,j.membership_incarnation,j.agent,j.executor,'company_private_cos'));
  insert into atum_private.cloud_enrollments(
    id,owner,agent,kind,executor,controller,request_id,request_hash,disclosure_version,state)
  values(j.enrollment,j.company,j.agent,'company_private_cos',j.executor,p_controller,j.request,request_hash,1,'provisioning');
  insert into atum_private.cloud_lease_generations(agent,generation,selection_reason) values(j.agent,1,'only_eligible');
  insert into atum_private.agent_home_policies(agent_principal,owner_principal,fallback_order)
    values(j.agent,j.company,jsonb_build_array(jsonb_build_object(
      'destination',atum_private.agent_home_location('cloud',null),'enabled',true)));
  insert into atum_private.agent_home_placements(home_id,owner_principal,agent_principal,location_kind,
    home_epoch,placement_revision,selected_generation,rollback_floor_generation)
  values(j.home,j.company,j.agent,'cloud',1,1,1,1);
  insert into atum_private.agent_home_checkpoints(checkpoint_id,home_id,owner_principal,agent_principal,
    generation,parent_generation,producing_home_epoch,expected_placement_revision,
    manifest_sha256,upload_verified,state,committed_at)
  values(gen_random_uuid(),j.home,j.company,j.agent,1,null,1,1,repeat('0',64),true,'genesis',clock_timestamp());
  update atum_private.company_private_cos_identity_jobs set state='provisioned',
    issuer=p_input->>'issuer',mas_user=p_input->>'masUser',matrix_user=p_input->>'matrixUser'
    where membership_incarnation=j.membership_incarnation returning * into j;
  return jsonb_build_object('schemaVersion',1,'membershipIncarnation',j.membership_incarnation,
    'executorId',j.executor,'agentPrincipal',j.agent,'homeId',j.home,'issuer',j.issuer,
    'masUser',j.mas_user,'matrixUser',j.matrix_user,'state',j.state);
end $$;

create function atum.company_private_cos_identity_bound(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare j atum_private.company_private_cos_identity_jobs;p atum_private.company_private_cos_pairs;
  b atum_private.company_private_cos_bindings;
begin
  if p_input is null or not atum_private.json_keys_exact(p_input,
      array['schemaVersion','membershipIncarnation','issuer','masUser','matrixUser','roomId','profileDigest'])
    or p_input->>'schemaVersion'<>'1' or not atum_private.json_uuid(p_input->'membershipIncarnation')
    or p_input->>'roomId' !~ '^![!-9;-~]{1,255}:[!-~]{1,255}$'
    or p_input->>'profileDigest' !~ '^[a-f0-9]{64}$'
    or not atum_private.cloud_controller_current(p_controller,p_credential_digest) then raise exception 'matrix_denied';end if;
  select * into j from atum_private.company_private_cos_identity_jobs where executor=p_executor
    and controller=p_controller and membership_incarnation=(p_input->>'membershipIncarnation')::uuid for update;
  select * into p from atum_private.company_private_cos_pairs where membership_incarnation=j.membership_incarnation for update;
  if not found or p.state not in ('preparing','ready') or j.state not in ('provisioned','bound')
    or (j.issuer,j.mas_user,j.matrix_user) is distinct from
      (p_input->>'issuer',p_input->>'masUser',p_input->>'matrixUser') then raise exception 'matrix_denied';end if;
  select * into b from atum_private.company_private_cos_bindings where membership_incarnation=j.membership_incarnation;
  if found then
    if b.room<>p_input->>'roomId' or b.profile_digest<>p_input->>'profileDigest'
      then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
    update atum_private.company_private_cos_identity_jobs
      set state='bound',bound_at=coalesce(bound_at,clock_timestamp())
      where executor=j.executor and state='provisioned';
    return atum_private.company_private_cos_view(j.member,j.company);
  end if;
  if p.state='ready' then raise exception 'matrix_denied';end if;
  insert into atum_private.company_private_cos_bindings(
    membership_incarnation,company,member,agent,executor,home,room,profile_digest)
  values(j.membership_incarnation,j.company,j.member,j.agent,j.executor,j.home,
    p_input->>'roomId',p_input->>'profileDigest');
  update atum_private.company_private_cos_identity_jobs set state='bound',bound_at=clock_timestamp()
    where membership_incarnation=j.membership_incarnation;
  return atum_private.company_private_cos_view(j.member,j.company);
end $$;

-- Server-side facts consumed by the Shell's Synapse re-fetch. Caller input can
-- select only the executor; every pair, room and identity fact is derived here.
create function atum.company_private_cos_event_facts(
  p_controller uuid,p_credential_digest text,p_executor uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare j atum_private.company_private_cos_identity_jobs;p atum_private.company_private_cos_pairs;
  b atum_private.company_private_cos_bindings;agent_user text;member_user text;manager_user text;
begin
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest) then raise exception 'matrix_denied';end if;
  select * into j from atum_private.company_private_cos_identity_jobs
    where executor=p_executor and controller=p_controller and state='bound';
  select * into p from atum_private.company_private_cos_pairs where membership_incarnation=j.membership_incarnation
    and state='ready';
  select * into b from atum_private.company_private_cos_bindings where membership_incarnation=p.membership_incarnation;
  select matrix_user into agent_user from atum.matrix_agents where principal=b.agent and owner=b.company;
  select min(h.matrix_user) into member_user from atum_private.human_matrix_users h
    join atum_private.company_workspaces w on w.principal=p.company and w.issuer=h.issuer
    where h.principal=p.member;
  select matrix_user into manager_user from atum_private.company_channel_manager
    where singleton and controller=p_controller and assignment_state='active';
  if j.executor is null or p.membership_incarnation is null or b.executor is null
    or agent_user is null or member_user is null or manager_user is null then raise exception 'matrix_denied';end if;
  return jsonb_build_object('schemaVersion',1,'companyId',p.company,'memberPrincipal',p.member,
    'membershipIncarnation',p.membership_incarnation,'executorId',j.executor,'attemptId',j.request,
    'membershipEpoch',p.membership_epoch,
    'authorityEpoch',p.authority_epoch,'contextEpoch',p.context_epoch,'homeGeneration',p.home_generation,
    'agentPrincipal',b.agent,'agentUserId',agent_user,'memberUserId',member_user,
    'managerUserId',manager_user,
    'roomId',b.room,'profileDigest',b.profile_digest);
end $$;

create function atum.company_private_cos_intake(
  p_controller uuid,p_credential_digest text,p_input jsonb,p_verified_event jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare j atum_private.company_private_cos_identity_jobs;p atum_private.company_private_cos_pairs;
  b atum_private.company_private_cos_bindings;prior atum_private.company_ai_runs;
  task_id uuid:=gen_random_uuid();queue_row atum_private.cloud_agent_queue;verified_hash text;
  scope_value jsonb;v_request_id uuid;
begin
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest)
    or p_input is null or not atum_private.json_keys_exact(p_input,
      array['schemaVersion','requestId','executorId','roomId','eventId'])
    or p_input->>'schemaVersion'<>'1' or not atum_private.json_uuid(p_input->'requestId')
    or not atum_private.json_uuid(p_input->'executorId')
    or p_input->>'roomId' !~ '^![!-9;-~]{1,255}:[!-~]{1,255}$'
    or p_input->>'eventId' !~ '^\$[!-~]+$' or length(p_input->>'eventId')>512 then raise exception 'matrix_invalid';end if;
  if p_verified_event is null or not atum_private.json_keys_exact(p_verified_event,array[
      'schemaVersion','companyId','memberPrincipal','membershipIncarnation','membershipEpoch',
      'authorityEpoch','contextEpoch','homeGeneration','roomId','eventId','threadRootEventId',
      'senderPrincipal','senderUserId','agentPrincipal','agentUserId','eventType','messageType',
      'original','mentionedAgent','observedStreamPosition','factsStreamPosition'])
    or p_verified_event->>'schemaVersion'<>'1' or p_verified_event->>'eventType'<>'m.room.message'
    or p_verified_event->>'messageType'<>'m.text' or p_verified_event->'original'<>'true'::jsonb
    or p_verified_event->'mentionedAgent'<>'true'::jsonb
    or p_verified_event->>'roomId'<>p_input->>'roomId' or p_verified_event->>'eventId'<>p_input->>'eventId'
    or p_verified_event->>'threadRootEventId' !~ '^\$[!-~]+$'
    or atum_private.json_int(p_verified_event->'membershipEpoch',1,9007199254740991) is null
    or atum_private.json_int(p_verified_event->'authorityEpoch',1,9007199254740991) is null
    or atum_private.json_int(p_verified_event->'contextEpoch',1,9007199254740991) is null
    or atum_private.json_int(p_verified_event->'homeGeneration',1,9007199254740991) is null
    or atum_private.json_int(p_verified_event->'observedStreamPosition',0,9007199254740991) is null
    or atum_private.json_int(p_verified_event->'factsStreamPosition',0,9007199254740991) is null
    or (p_verified_event->>'factsStreamPosition')::bigint<(p_verified_event->>'observedStreamPosition')::bigint
    then raise exception 'matrix_invalid';end if;
  v_request_id:=(p_input->>'requestId')::uuid;verified_hash:=ledger._fingerprint(p_verified_event);
  perform pg_advisory_xact_lock(hashtextextended('company-private-cos-intake:'||
    (p_input->>'executorId')||':'||(p_input->>'eventId'),377));
  select run_row.* into prior from atum_private.company_ai_runs run_row where run_row.request_id=v_request_id;
  if found then
    if prior.verified_hash<>verified_hash or prior.trigger_event<>p_input->>'eventId'
      then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
    return jsonb_build_object('schemaVersion',1,'state','duplicate','taskId',prior.task,'seq',prior.queue_seq);
  end if;
  select * into j from atum_private.company_private_cos_identity_jobs
    where executor=(p_input->>'executorId')::uuid and controller=p_controller and state='bound';
  select * into p from atum_private.company_private_cos_pairs where membership_incarnation=j.membership_incarnation
    and state='ready' for share;
  select * into b from atum_private.company_private_cos_bindings where membership_incarnation=p.membership_incarnation;
  perform 1 from atum_private.company_memberships where company=p.company and member=p.member
    and state='active' and admission_epoch=p.membership_epoch for share;
  if not found or b.executor is null or b.room<>p_input->>'roomId'
    or p.company<>(p_verified_event->>'companyId')::uuid or p.member<>(p_verified_event->>'memberPrincipal')::uuid
    or p.membership_incarnation<>(p_verified_event->>'membershipIncarnation')::uuid
    or p.membership_epoch<>(p_verified_event->>'membershipEpoch')::bigint
    or p.authority_epoch<>(p_verified_event->>'authorityEpoch')::bigint
    or p.context_epoch<>(p_verified_event->>'contextEpoch')::bigint
    or p.home_generation<>(p_verified_event->>'homeGeneration')::bigint
    or p.member<>(p_verified_event->>'senderPrincipal')::uuid or b.agent<>(p_verified_event->>'agentPrincipal')::uuid
    or (select matrix_user from atum.matrix_agents where principal=b.agent)<>p_verified_event->>'agentUserId'
    or not exists(select 1 from atum_private.human_matrix_users h
      where h.principal=p.member and h.matrix_user=p_verified_event->>'senderUserId')
    then raise exception 'matrix_denied';end if;
  insert into atum_private.cloud_agent_queue(owner_principal,agent_principal,source,room_id,event_id,
    request_hash,origin_kind,sender_device,state)
  values(p.company,b.agent,'matrix',b.room,p_input->>'eventId',verified_hash,'other','COMPANY_PRIVATE_COS','queued')
  returning * into queue_row;
  insert into atum_private.company_ai_runs(task,request_id,verified_hash,company,requester,
    requester_membership_epoch,channel,channel_admission_generation,project,thread_root,trigger_event,
    agent,assignment_epoch,queue_seq,authority_generation,channel_generation,source_generation,
    publication_scope_digest,scope_kind,membership_incarnation,private_executor,private_room,
    private_context_epoch,private_home_generation,private_profile_digest)
  values(task_id,v_request_id,verified_hash,p.company,p.member,p.membership_epoch,null,null,null,
    p_verified_event->>'threadRootEventId',p_input->>'eventId',b.agent,p.authority_epoch,queue_row.seq,
    p.authority_epoch,1,0,repeat('0',64),'company_private_cos',p.membership_incarnation,b.executor,b.room,
    p.context_epoch,p.home_generation,b.profile_digest);
  scope_value:=atum_private.company_ai_scope_current(task_id);
  if scope_value is null then raise exception 'matrix_denied';end if;
  update atum_private.company_ai_runs set publication_scope_digest=scope_value->>'scopeDigest' where task=task_id;
  return jsonb_build_object('schemaVersion',1,'state','queued','taskId',task_id,'seq',queue_row.seq);
end $$;

alter function atum_private.company_ai_scope_current(uuid) rename to company_ai_scope_current_pre_0395;
create function atum_private.company_ai_scope_current(p_task uuid) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.company_ai_runs;p atum_private.company_private_cos_pairs;
  b atum_private.company_private_cos_bindings;digest_value text;
begin
  select * into r from atum_private.company_ai_runs where task=p_task;
  if not found then return null;end if;
  if r.scope_kind='company_channel' then return atum_private.company_ai_scope_current_pre_0395(p_task);end if;
  if r.scope_kind<>'company_private_cos' then return null;end if;
  select * into p from atum_private.company_private_cos_pairs where membership_incarnation=r.membership_incarnation
    and company=r.company and member=r.requester and state='ready'
    and membership_epoch=r.requester_membership_epoch and authority_epoch=r.authority_generation
    and context_epoch=r.private_context_epoch and home_generation=r.private_home_generation;
  select * into b from atum_private.company_private_cos_bindings where membership_incarnation=p.membership_incarnation
    and agent=r.agent and executor=r.private_executor and room=r.private_room
    and profile_digest=r.private_profile_digest;
  if p.membership_incarnation is null or b.executor is null
    or not exists(select 1 from atum_private.company_memberships m
      where m.company=r.company and m.member=r.requester and m.state='active'
        and m.admission_epoch=r.requester_membership_epoch)
    or not exists(select 1 from atum_private.company_workspaces w
      where w.principal=r.company and w.retired_at is null)
    then return null;end if;
  digest_value:=ledger._fingerprint(jsonb_build_object('scope','company_private_cos',
    'companyId',r.company,'memberPrincipal',r.requester,'membershipIncarnation',r.membership_incarnation,
    'roomId',r.private_room,'threadRootEventId',r.thread_root,'authorityEpoch',r.authority_generation,
    'contextEpoch',r.private_context_epoch,'homeGeneration',r.private_home_generation,
    'profileDigest',r.private_profile_digest));
  return jsonb_build_object('scopeKind','company_private_cos','companyId',r.company,
    'memberPrincipal',r.requester,'membershipIncarnation',r.membership_incarnation,
    'roomId',r.private_room,'threadRootEventId',r.thread_root,'authorityEpoch',r.authority_generation,
    'contextEpoch',r.private_context_epoch,'homeGeneration',r.private_home_generation,
    'profileDigest',r.private_profile_digest,'scopeDigest',digest_value);
end $$;

alter function atum_private.company_funding_projection_v2(
  atum_private.company_funding_reservations,text) rename to company_funding_projection_v2_pre_0395;
create function atum_private.company_funding_projection_v2(
  r atum_private.company_funding_reservations,p_state text default null) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare h ledger.holds;state_value text;charge bigint;result_value jsonb;
begin
  select * into h from ledger.holds where id=r.hold;
  state_value:=coalesce(p_state,case when h.state='open' then
    case when r.revoked_at is null then 'reserved' else 'revoked' end else 'closed' end);
  charge:=case when state_value='closed' then coalesce(r.charged,h.charged,0) end;
  result_value:=jsonb_build_object('schemaVersion',2,'reservationId',r.id,'companyId',r.company,
    'payer',jsonb_build_object('kind','company','companyId',r.company),'policyRevision',r.funding_revision,
    'ceilingMicroProtons',r.ceiling,'modelCeilingMicroProtons',r.model_ceiling,
    'computeSeconds',r.compute_seconds,'state',state_value,'chargedMicroProtons',charge,
    'scopeKind',r.scope_kind,'requesterPrincipal',r.requester,
    'requesterMembershipEpoch',r.requester_membership_epoch,'taskId',r.task,'agentPrincipal',r.agent,
    'authorityGeneration',r.authority_generation,'channelGeneration',r.channel_generation,
    'sourceGeneration',r.source_generation,'publicationScopeDigest',r.publication_scope_digest,
    'cloudAdmissionReservationId',r.cloud_admission_reservation);
  if r.scope_kind='company_channel' then
    return result_value||jsonb_build_object('channelId',r.channel,
      'channelAdmissionGeneration',r.channel_admission_generation);
  end if;
  if r.scope_kind='company_private_cos' then
    return result_value||jsonb_build_object('membershipIncarnation',r.membership_incarnation);
  end if;
  return atum_private.company_funding_projection_v2_pre_0395(r,p_state);
end $$;

alter function atum_private.company_funding_authority_current(
  atum_private.company_funding_reservations) rename to company_funding_authority_current_pre_0395;
create function atum_private.company_funding_authority_current(
  r atum_private.company_funding_reservations) returns boolean
language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare scope_value jsonb;p atum_private.company_funding_policy;
begin
  if r.scope_kind not in ('company_channel','company_private_cos') then return false;end if;
  scope_value:=atum_private.company_ai_scope_current(r.task);
  select * into p from atum_private.company_funding_policy where company=r.company;
  return scope_value is not null and scope_value->>'scopeDigest'=r.publication_scope_digest
    and p.company is not null and p.enabled and p.revision=r.funding_revision
    and p.model_policy_digest=(select policy_digest from atum_private.matrix_model_policy where singleton and active)
    and atum_private.company_ai_enabled_for_wallet(r.company);
end $$;

create function atum_private.company_funding_usage_0395(p_company uuid,p_requester uuid)
returns table(company_used bigint,requester_used bigint)
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select coalesce(sum(case when h.state='open' then r.ceiling else coalesce(r.charged,h.charged,0) end),0),
    coalesce(sum(case when r.requester=p_requester then
      case when h.state='open' then r.ceiling else coalesce(r.charged,h.charged,0) end else 0 end),0)
  from atum_private.company_funding_reservations r join ledger.holds h on h.id=r.hold
  where r.scope_kind in ('company_channel','company_private_cos') and r.company=p_company
    and r.created_at>=current_date
$$;

alter function atum.company_funding_reserve_v2(uuid,bigint,integer)
  rename to company_funding_reserve_v2_pre_0395;
create function atum.company_funding_reserve_v2(
  p_task uuid,p_model_ceiling bigint,p_compute_seconds integer) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare run_row atum_private.company_ai_runs;prior atum_private.company_funding_reservations;
  policy atum_private.company_funding_policy;dispatch atum_private.cloud_dispatch_policy;
  model_policy atum_private.matrix_model_policy;model_row atum_private.matrix_model_catalog;
  scope_value jsonb;hold_value jsonb;funding_id uuid:=gen_random_uuid();admission_id uuid:=gen_random_uuid();
  expected_ceiling bigint;company_used bigint;requester_used bigint;v_rate ledger.usage_rates;
  v_compute_ceiling bigint;v_total_ceiling bigint;v_enabled boolean;v_compute_funding text;
  v_member_limit bigint;v_allowance atum_private.company_private_cos_allowances;
begin
  if p_task is null or p_model_ceiling is null or p_model_ceiling not between 1 and 9007199254740991
    or p_compute_seconds is null or p_compute_seconds not between 1 and 86400 then raise exception 'matrix_invalid';end if;
  perform pg_advisory_xact_lock(hashtextextended('company-ai-reserve:'||p_task::text,323));
  select * into run_row from atum_private.company_ai_runs where task=p_task for update;
  if not found or run_row.scope_kind not in ('company_channel','company_private_cos')
    then raise exception 'matrix_not_found';end if;
  select * into prior from atum_private.company_funding_reservations where task=p_task;
  if found then
    if prior.model_ceiling<>p_model_ceiling or prior.compute_seconds<>p_compute_seconds
      then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
    return atum.company_funding_check_v2(prior.id);
  end if;
  if run_row.funding_denied_at is not null then
    return jsonb_build_object('schemaVersion',2,'error',jsonb_build_object('code','budget_exhausted'));end if;
  if run_row.state<>'claimed' then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
  scope_value:=atum_private.company_ai_scope_current(p_task);
  if scope_value is null or scope_value->>'scopeDigest'<>run_row.publication_scope_digest then
    return jsonb_build_object('schemaVersion',2,'error',jsonb_build_object('code','denied'));end if;
  select * into policy from atum_private.company_funding_policy where company=run_row.company for update;
  select * into dispatch from atum_private.cloud_dispatch_policy where singleton and active for share;
  select * into model_policy from atum_private.matrix_model_policy where singleton and active for share;
  select * into model_row from atum_private.matrix_model_catalog where alias=model_policy.default_alias and active for share;
  if policy.company is null or dispatch.singleton is null or model_row.alias is null or not policy.enabled
    or policy.model_policy_digest<>model_policy.policy_digest
    or not atum_private.company_ai_enabled_for_wallet(run_row.company) then
    return jsonb_build_object('schemaVersion',2,'error',jsonb_build_object('code','ai_disabled'));end if;
  expected_ceiling:=least(policy.task_limit,dispatch.model_ceiling_micro_protons);
  if p_model_ceiling<>expected_ceiling or p_compute_seconds<>least(policy.compute_seconds,dispatch.compute_seconds)
    or model_row.max_turn_micro_protons>expected_ceiling then
    raise exception 'matrix_request_conflict' using errcode='PT409';end if;
  perform ledger._usage_rate_lock('cloud_compute',false);
  v_rate:=ledger._usage_rate_at('cloud_compute',clock_timestamp());
  if v_rate.revision is null then perform ledger._fail('usage_rate_missing');end if;
  v_compute_ceiling:=ledger._usage_price(p_compute_seconds,v_rate);
  select enabled into v_enabled from atum_private.cloud_compute_billing_settings where singleton;
  if v_enabled is null then raise exception 'matrix_invalid';end if;
  v_compute_funding:=case when v_enabled then 'wallet' else 'platform' end;
  v_total_ceiling:=p_model_ceiling+case when v_enabled then v_compute_ceiling else 0 end;
  if v_total_ceiling>9007199254740991 then perform ledger._fail('usage_amount_out_of_range');end if;
  perform pg_advisory_xact_lock(hashtextextended(
    'company-ai-daily:'||run_row.company::text||':'||current_date::text,323));
  perform pg_advisory_xact_lock(hashtextextended(
    'company-ai-requester-daily:'||run_row.requester::text||':'||current_date::text,323));
  select u.company_used,u.requester_used into company_used,requester_used
    from atum_private.company_funding_usage_0395(run_row.company,run_row.requester) u;
  if run_row.scope_kind='company_private_cos' then
    select * into v_allowance from atum_private.company_private_cos_allowances
      where company=run_row.company and member=run_row.requester for share;
    v_member_limit:=coalesce(v_allowance.allowance_micro_protons,
      policy.requester_daily_limit_micro_protons,policy.company_daily_limit_micro_protons,
      policy.task_limit+v_compute_ceiling);
  end if;
  if policy.company_daily_limit_micro_protons is not null
      and company_used+v_total_ceiling>policy.company_daily_limit_micro_protons
    or policy.requester_daily_limit_micro_protons is not null
      and requester_used+v_total_ceiling>policy.requester_daily_limit_micro_protons
    or run_row.scope_kind='company_private_cos' and requester_used+v_total_ceiling>v_member_limit then
    update atum_private.company_ai_runs set funding_denied_at=clock_timestamp(),updated_at=clock_timestamp()
      where task=p_task;
    return jsonb_build_object('schemaVersion',2,'error',jsonb_build_object('code','budget_exhausted'));
  end if;
  begin
    hold_value:=ledger._hold(run_row.company,v_total_ceiling,'usage','company-ai:'||p_task::text,
      atum_private.company_ledger_accounts(run_row.company));
  exception when raise_exception then
    if sqlerrm in ('ledger_insufficient_protons','ledger_unknown_principal') then
      update atum_private.company_ai_runs set funding_denied_at=clock_timestamp(),updated_at=clock_timestamp()
        where task=p_task;
      return jsonb_build_object('schemaVersion',2,'error',jsonb_build_object('code','budget_exhausted'));
    end if;raise;
  end;
  insert into atum_private.company_funding_reservations(
    id,company,project,actor,request,audience_generation,funding_revision,ceiling,hold,
    scope_kind,requester,requester_membership_epoch,channel,channel_admission_generation,
    task,agent,authority_generation,channel_generation,source_generation,publication_scope_digest,
    model_ceiling,compute_seconds,cloud_admission_reservation,membership_incarnation)
  values(funding_id,run_row.company,null,null,null,null,policy.revision,v_total_ceiling,
    (hold_value->>'hold')::uuid,run_row.scope_kind,run_row.requester,run_row.requester_membership_epoch,
    run_row.channel,run_row.channel_admission_generation,run_row.task,run_row.agent,
    run_row.authority_generation,run_row.channel_generation,run_row.source_generation,
    run_row.publication_scope_digest,p_model_ceiling,p_compute_seconds,admission_id,run_row.membership_incarnation)
  returning * into prior;
  insert into atum.cloud_admission_reservations(
    id,owner,agent,subject,idempotency_key,fingerprint,funding,wallet_hold,ceiling_micro_protons,
    compute_seconds,expires_at,compute_funding,company_funding_reservation,company_task,
    compute_billing_version,compute_rate_revision,compute_ceiling_micro_protons)
  values(admission_id,run_row.company,run_row.agent,
    jsonb_build_object('kind',run_row.scope_kind,'taskId',p_task),
    'company-ai:'||p_task::text,ledger._fingerprint(jsonb_build_array(
      p_task,p_model_ceiling,p_compute_seconds,run_row.scope_kind)),
    'company_wallet',(hold_value->>'hold')::uuid,p_model_ceiling,p_compute_seconds,
    clock_timestamp()+make_interval(secs=>p_compute_seconds),v_compute_funding,
    funding_id,p_task,1,v_rate.revision,v_compute_ceiling);
  update atum_private.company_ai_runs set reservation=funding_id,updated_at=clock_timestamp() where task=p_task;
  return atum_private.company_funding_projection_v2(prior,'reserved');
end $$;

alter function atum.company_funding_settle_v2(uuid,jsonb,integer,text)
  rename to company_funding_settle_v2_pre_0395;
create function atum.company_funding_settle_v2(
  p_reservation uuid,p_receipts jsonb,p_compute_seconds integer,p_key text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.company_funding_reservations;cloud_row atum.cloud_admission_reservations;
  receipt jsonb;call_row atum.cloud_admission_model_calls;canonical jsonb:='[]'::jsonb;
  settled jsonb;charge bigint;h ledger.holds;fingerprint_value text;
begin
  if p_receipts is null or jsonb_typeof(p_receipts)<>'array' or jsonb_array_length(p_receipts)>32
    or p_compute_seconds is null or p_compute_seconds<0 or p_key is null or length(p_key) not between 1 and 128
    or (select count(distinct value->>'requestKey') from jsonb_array_elements(p_receipts))<>jsonb_array_length(p_receipts)
    then raise exception 'matrix_invalid';end if;
  select * into r from atum_private.company_funding_reservations where id=p_reservation for update;
  if not found or r.scope_kind not in ('company_channel','company_private_cos') then raise exception 'matrix_denied';end if;
  select * into h from ledger.holds where id=r.hold for share;
  if h.state<>'open' then
    if r.settlement_key<>p_key then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
    return jsonb_build_object('schemaVersion',2,'reservationId',r.id,'state','closed',
      'chargedMicroProtons',coalesce(r.charged,h.charged,0),
      'releasedMicroProtons',r.ceiling-coalesce(r.charged,h.charged,0));
  end if;
  select * into cloud_row from atum.cloud_admission_reservations where id=r.cloud_admission_reservation for update;
  for receipt in select value from jsonb_array_elements(p_receipts) loop
    if not atum_private.json_keys_exact(receipt,array['requestKey','alias','state','chargedMicroProtons'])
      or receipt->>'requestKey' !~ '^[A-Za-z0-9._:-]{1,128}$' or receipt->>'alias'<>'default'
      or receipt->>'state' not in ('known','uncertain')
      or atum_private.json_int(receipt->'chargedMicroProtons',0,9007199254740991) is null
      then raise exception 'matrix_invalid';end if;
    select * into call_row from atum.cloud_admission_model_calls where reservation=cloud_row.id
      and request_key=receipt->>'requestKey' for update;
    if not found or call_row.alias<>'default' or (receipt->>'chargedMicroProtons')::bigint>call_row.ceiling_micro_protons
      or receipt->>'state'='uncertain' and (receipt->>'chargedMicroProtons')::bigint<>call_row.ceiling_micro_protons
      then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
    perform atum.cloud_admission_charge(cloud_row.id,call_row.request_key,
      (receipt->>'chargedMicroProtons')::bigint);
    canonical:=canonical||jsonb_build_array(jsonb_build_object('requestKey',call_row.request_key,
      'chargedMicroProtons',(receipt->>'chargedMicroProtons')::bigint));
  end loop;
  if jsonb_array_length(canonical)<>(select count(*) from atum.cloud_admission_model_calls
      where reservation=cloud_row.id) then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
  settled:=atum.cloud_admission_settle(cloud_row.id,p_key,canonical,p_compute_seconds);
  charge:=(settled->>'chargedMicroProtons')::bigint;
  fingerprint_value:=ledger._fingerprint(jsonb_build_array(p_receipts,p_compute_seconds));
  update atum_private.company_funding_reservations set settlement_key=p_key,
    settlement_fingerprint=fingerprint_value,charged=charge where id=r.id;
  return jsonb_build_object('schemaVersion',2,'reservationId',r.id,'state','closed',
    'chargedMicroProtons',charge,'releasedMicroProtons',r.ceiling-charge);
end $$;

alter function atum.cloud_model_grant_check(text,uuid,text)
  rename to cloud_model_grant_check_pre_0395;
create function atum.cloud_model_grant_check(
  p_token_digest text,p_controller uuid,p_credential_digest text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare g atum_private.cloud_model_grants;r atum_private.company_ai_runs;
  f atum_private.company_funding_reservations;j atum_private.company_private_cos_identity_jobs;
  p atum_private.company_private_cos_pairs;b atum_private.company_private_cos_bindings;
  e atum_private.cloud_enrollments;x atum.matrix_executors;l atum_private.company_ai_leases;
  h atum_private.agent_home_placements;scope_value jsonb;checked jsonb;
  mp atum_private.matrix_model_policy;mr atum_private.matrix_model_catalog;
begin
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest)
    then raise exception 'matrix_denied';end if;
  select * into g from atum_private.cloud_model_grants where token_digest=p_token_digest and controller=p_controller;
  if not found or g.funding<>'company_wallet' then
    return atum.cloud_model_grant_check_pre_0395(p_token_digest,p_controller,p_credential_digest);end if;
  select * into r from atum_private.company_ai_runs where task=g.company_task;
  if not found or r.scope_kind<>'company_private_cos' then
    return atum.cloud_model_grant_check_pre_0395(p_token_digest,p_controller,p_credential_digest);end if;
  select * into f from atum_private.company_funding_reservations where id=g.company_funding_reservation for share;
  select * into j from atum_private.company_private_cos_identity_jobs where executor=g.executor
    and controller=p_controller and membership_incarnation=r.membership_incarnation for share;
  select * into p from atum_private.company_private_cos_pairs where membership_incarnation=j.membership_incarnation
    and state='ready' for share;
  select * into b from atum_private.company_private_cos_bindings where membership_incarnation=p.membership_incarnation
    and agent=g.agent and executor=g.executor for share;
  select * into e from atum_private.cloud_enrollments where id=g.enrollment and executor=g.executor
    and controller=p_controller and kind='company_private_cos' and state='active' and trust='trusted' for share;
  select * into x from atum.matrix_executors where id=g.executor and owner=g.owner and agent=g.agent
    and kind='company_private_cos' and state='active' and expires_at>clock_timestamp() for share;
  select * into l from atum_private.company_ai_leases where executor=g.executor
    and token=g.company_lease_token and expires_at>clock_timestamp() for share;
  select * into h from atum_private.agent_home_placements where home_id=b.home and state='active'
    and location_kind='cloud' and active_move_id is null for share;
  checked:=atum.company_funding_check_v2(f.id);scope_value:=atum_private.company_ai_scope_current(r.task);
  select * into mp from atum_private.matrix_model_policy where singleton and active;
  select * into mr from atum_private.matrix_model_catalog where alias=mp.default_alias and active;
  if g.stopped_at is not null or g.expires_at<=clock_timestamp() or r.state<>'dispatched'
    or p.membership_incarnation is null or b.executor is null or e.id is null or x.id is null
    or l.executor is null or h.home_id is null or l.assignment_epoch<>p.authority_epoch
    or checked->>'state'<>'reserved' or scope_value is null
    or scope_value->>'scopeDigest'<>r.publication_scope_digest
    or g.model_policy_digest<>mp.policy_digest or g.model_choice<>mp.default_alias
    or g.model_effort<>mr.default_effort then return jsonb_build_object('state','revoked');end if;
  return jsonb_build_object('state','active','grantProfile','atum.company-private-cos/1',
    'owner',jsonb_build_object('kind','company','companyId',r.company),
    'payer',jsonb_build_object('kind','company_wallet','companyId',r.company),
    'requesterPrincipal',r.requester,'taskId',r.task,'agentPrincipal',r.agent,
    'reservationId',f.id,'funding','company_wallet','scope',scope_value-'roomId',
    'lease',jsonb_build_object('executorId',g.executor,'homeId',h.home_id,'homeEpoch',h.home_epoch,
      'executorTerm',l.generation,'leaseId',g.company_lease_id,
      'leaseExpiresAtMs',floor(extract(epoch from l.expires_at)*1000)::bigint),
    'expiresAt',floor(extract(epoch from g.expires_at)*1000)::bigint,
    'aliases',jsonb_build_array('default'),'alias','default','model',mp.default_alias,
    'effort',mr.default_effort,'policyDigest',mp.policy_digest,'contextBudget',mr.context_tokens,
    'outputBudget',mr.max_output_tokens,'maxTurnMicroProtons',g.model_max_turn_micro_protons,
    'ceilingMicroProtons',g.ceiling_micro_protons,'tools','[]'::jsonb);
end $$;

create function atum_private.company_private_cos_dispatch_0395(
  p_controller uuid,p_digest text,p_executor uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.company_ai_runs;p atum_private.company_private_cos_pairs;
  j atum_private.company_private_cos_identity_jobs;l atum_private.company_ai_leases;
  q atum_private.cloud_agent_queue;x atum.matrix_executors;e atum_private.cloud_enrollments;
  policy atum_private.company_funding_policy;dispatch atum_private.cloud_dispatch_policy;
  mp atum_private.matrix_model_policy;mr atum_private.matrix_model_catalog;
  funding jsonb;f atum_private.company_funding_reservations;admission atum.cloud_admission_reservations;
  scope_value jsonb;invocation_id uuid;raw bytea;token text;token_digest text;
  ceiling bigint;duration integer;
begin
  if not atum_private.json_keys_exact(p_input,array['schemaVersion','requestId','taskId','seq',
      'membershipIncarnation','authorityEpoch','contextEpoch','homeGeneration','profileDigest',
      'holderId','homeEpoch','leaseToken'])
    or p_input->>'schemaVersion'<>'1' or not atum_private.json_uuid(p_input->'taskId')
    or not atum_private.json_uuid(p_input->'membershipIncarnation')
    or atum_private.json_int(p_input->'seq',1,9007199254740991) is null then raise exception 'matrix_invalid';end if;
  select * into r from atum_private.company_ai_runs where task=(p_input->>'taskId')::uuid
    and private_executor=p_executor and membership_incarnation=(p_input->>'membershipIncarnation')::uuid
    and scope_kind='company_private_cos' for update;
  select * into j from atum_private.company_private_cos_identity_jobs where executor=p_executor and controller=p_controller;
  select * into p from atum_private.company_private_cos_pairs where membership_incarnation=j.membership_incarnation and state='ready';
  perform atum_private.company_private_cos_assert_term(p_controller,p_digest,p_executor,
    (p_input->>'authorityEpoch')::bigint,(p_input->>'homeEpoch')::bigint,
    (p_input->>'holderId')::uuid,p_input->>'leaseToken');
  if r.task is null or p.membership_incarnation is null or r.queue_seq<>(p_input->>'seq')::bigint
    or p.context_epoch<>(p_input->>'contextEpoch')::bigint or p.home_generation<>(p_input->>'homeGeneration')::bigint
    or r.private_profile_digest<>p_input->>'profileDigest' then raise exception 'matrix_denied';end if;
  select * into q from atum_private.cloud_agent_queue where agent_principal=r.agent and seq=r.queue_seq for update;
  select * into l from atum_private.company_ai_leases where executor=p_executor for share;
  if q.state not in ('queued','taken') then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
  scope_value:=atum_private.company_ai_scope_current(r.task);
  if scope_value is null or scope_value->>'scopeDigest'<>r.publication_scope_digest then raise exception 'matrix_denied';end if;
  invocation_id:=coalesce(r.invocation_fence,gen_random_uuid());
  if r.invocation_fence is null then
    select * into x from atum.matrix_executors where id=p_executor;
    insert into atum.matrix_invocations(room,event,agent,owner,executor,request_hash,sender_device,
      agent_device,fence,state,expires_at,admission)
    values(q.room_id,q.event_id,r.agent,r.company,p_executor,r.verified_hash,q.sender_device,x.device,
      invocation_id,'claimed',clock_timestamp()+interval '30 minutes','automatic');
    update atum_private.company_ai_runs set state='claimed',invocation_fence=invocation_id where task=r.task;
  end if;
  select * into policy from atum_private.company_funding_policy where company=r.company;
  select * into dispatch from atum_private.cloud_dispatch_policy where singleton and active;
  select * into mp from atum_private.matrix_model_policy where singleton and active;
  select * into mr from atum_private.matrix_model_catalog where alias=mp.default_alias and active;
  ceiling:=least(policy.task_limit,dispatch.model_ceiling_micro_protons);
  duration:=least(policy.compute_seconds,dispatch.compute_seconds);
  funding:=atum.company_funding_reserve_v2(r.task,ceiling,duration);
  if funding ? 'error' then return jsonb_build_object('schemaVersion',1,'requestId',p_input->'requestId',
    'executorId',p_executor,'resource','dispatched','accepted',false,'error',funding->'error');end if;
  select * into f from atum_private.company_funding_reservations where id=(funding->>'reservationId')::uuid;
  select * into admission from atum.cloud_admission_reservations where id=f.cloud_admission_reservation;
  raw:=extensions.gen_random_bytes(32);token:=atum_private.b64u(raw);
  token_digest:=encode(extensions.digest(convert_to(token,'utf8'),'sha256'),'hex');
  select * into e from atum_private.cloud_enrollments where executor=p_executor and controller=p_controller;
  update atum.matrix_invocations set state='dispatched',expires_at=least(expires_at,admission.expires_at)
    where fence=invocation_id;
  insert into atum_private.cloud_model_grants(token_digest,owner,agent,enrollment,executor,controller,
    invocation,reservation,lease_token,aliases,ceiling_micro_protons,funding,expires_at,
    model_alias,model_choice,model_effort,model_policy_digest,model_context_tokens,
    model_output_tokens,model_max_turn_micro_protons,task_kind,company_funding_reservation,
    company_task,company_lease_token,company_lease_id)
  values(token_digest,r.company,r.agent,e.id,p_executor,p_controller,invocation_id,admission.id,null,
    jsonb_build_array('default'),ceiling,'company_wallet',least(admission.expires_at,l.expires_at),
    'default',mp.default_alias,mr.default_effort,mp.policy_digest,mr.context_tokens,mr.max_output_tokens,
    mr.max_turn_micro_protons,'company_ai',f.id,r.task,l.token,gen_random_uuid());
  update atum_private.company_ai_runs set state='dispatched',updated_at=clock_timestamp() where task=r.task;
  return jsonb_build_object('schemaVersion',1,'requestId',p_input->'requestId','executorId',p_executor,
    'resource','dispatched','accepted',true,'taskId',r.task,'runId',r.task,'invocationId',invocation_id,
    'token',token,'expiresAtMs',floor(extract(epoch from least(admission.expires_at,l.expires_at))*1000)::bigint,
    'contextBudget',mr.context_tokens,'outputBudget',mr.max_output_tokens,'effort',mr.default_effort,
    'computeSeconds',duration);
end $$;

create function atum.company_private_cos_budget_configure(
  p_actor uuid,p_company uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare request_id uuid;member_id uuid;expected bigint;allowance bigint;
  current_row atum_private.company_private_cos_allowances;
  prior atum_private.company_private_cos_budget_requests;result_value jsonb;
begin
  if p_input is null or not atum_private.json_keys_exact(p_input,
      array['schemaVersion','requestId','memberPrincipal','expectedRevision','allowanceMicroProtons'])
    or p_input->>'schemaVersion'<>'1' or not atum_private.json_uuid(p_input->'requestId')
    or not atum_private.json_uuid(p_input->'memberPrincipal')
    or atum_private.json_int(p_input->'expectedRevision',1,9007199254740991) is null
    or atum_private.json_int(p_input->'allowanceMicroProtons',1,9007199254740991) is null
    then raise exception 'matrix_invalid';end if;
  if atum_private.company_role_v13(p_actor,p_company) not in ('owner','admin') then raise exception 'matrix_denied';end if;
  request_id:=(p_input->>'requestId')::uuid;member_id:=(p_input->>'memberPrincipal')::uuid;
  expected:=(p_input->>'expectedRevision')::bigint;allowance:=(p_input->>'allowanceMicroProtons')::bigint;
  perform 1 from atum_private.company_memberships where company=p_company and member=member_id for share;
  if not found then raise exception 'matrix_not_found';end if;
  select * into prior from atum_private.company_private_cos_budget_requests where actor=p_actor and request=request_id;
  if found then
    if prior.company<>p_company or prior.member<>member_id or prior.input<>p_input
      then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
    return prior.result;
  end if;
  select * into current_row from atum_private.company_private_cos_allowances
    where company=p_company and member=member_id for update;
  if not found then
    if expected<>1 then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
    insert into atum_private.company_private_cos_allowances(
      company,member,allowance_micro_protons,revision,updated_by)
    values(p_company,member_id,allowance,2,p_actor) returning * into current_row;
  else
    if current_row.revision<>expected then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
    update atum_private.company_private_cos_allowances set allowance_micro_protons=allowance,
      revision=revision+1,updated_by=p_actor,updated_at=clock_timestamp()
      where company=p_company and member=member_id returning * into current_row;
  end if;
  result_value:=jsonb_build_object('schemaVersion',1,'companyPrincipal',p_company,
    'memberPrincipal',member_id,'allowanceMicroProtons',allowance,'revision',current_row.revision);
  insert into atum_private.company_private_cos_budget_requests(actor,request,company,member,input,result)
    values(p_actor,request_id,p_company,member_id,p_input,result_value);
  return result_value;
end $$;

create function atum_private.company_private_cos_complete_0395(
  p_controller uuid,p_executor uuid,p_task uuid,p_outcome text,p_compute_seconds integer) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.company_ai_runs;f atum_private.company_funding_reservations;
  receipts jsonb;settlement jsonb;state_value text;
begin
  if p_outcome not in ('answered','stopped','failed','uncertain') or p_compute_seconds<0
    then raise exception 'matrix_invalid';end if;
  select run_row.* into r from atum_private.company_ai_runs run_row
    join atum_private.company_private_cos_identity_jobs j
      on j.membership_incarnation=run_row.membership_incarnation and j.executor=p_executor
      and j.controller=p_controller
    where run_row.task=p_task and run_row.scope_kind='company_private_cos' for update of run_row;
  if not found or r.reservation is null or r.state not in ('claimed','dispatched','stopped','failed','uncertain')
    then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
  select * into f from atum_private.company_funding_reservations where id=r.reservation for update;
  select coalesce(jsonb_agg(jsonb_build_object('requestKey',c.request_key,
      'chargedMicroProtons',c.charged_micro_protons) order by c.request_key),'[]'::jsonb)
    into receipts from atum.cloud_admission_model_calls c where c.reservation=f.cloud_admission_reservation;
  settlement:=atum_private.cloud_admission_settle_outcome(f.cloud_admission_reservation,
    'complete:'||r.task::text,receipts,p_compute_seconds,p_outcome);
  if settlement->>'state'<>'settled' then raise exception 'matrix_unavailable' using errcode='PT503';end if;
  state_value:=case p_outcome when 'answered' then 'settled' else p_outcome end;
  update atum_private.company_ai_runs set state=case when state='stopped' then 'stopped' else state_value end,
    updated_at=clock_timestamp() where task=r.task;
  return jsonb_build_object('schemaVersion',1,'taskId',r.task,'state',state_value,
    'settlement',settlement);
end $$;

create function atum_private.company_private_cos_stop_0395(
  p_actor uuid,p_company uuid,p_task uuid,p_request uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.company_ai_runs;f atum_private.company_funding_reservations;result_value jsonb;
begin
  select * into r from atum_private.company_ai_runs where task=p_task and company=p_company
    and scope_kind='company_private_cos' for update;
  if not found then raise exception 'matrix_not_found';end if;
  if p_actor<>r.requester then raise exception 'matrix_denied';end if;
  update atum_private.cloud_model_grants set stopped_at=coalesce(stopped_at,clock_timestamp())
    where company_task=r.task;
  select * into f from atum_private.company_funding_reservations where task=r.task for update;
  if r.state in ('queued','claimed') then
    if f.id is not null then perform atum_private.cloud_admission_settle_outcome(
      f.cloud_admission_reservation,'stop:'||p_request::text,'[]'::jsonb,0,'stopped');end if;
    update atum_private.cloud_agent_queue set state='dropped',terminal_reason='stopped'
      where agent_principal=r.agent and seq=r.queue_seq and state in ('queued','taken');
    update atum_private.company_ai_runs set state='cancelled',stopped_at=clock_timestamp(),updated_at=clock_timestamp()
      where task=r.task;
    result_value:=jsonb_build_object('schemaVersion',1,'taskId',r.task,'state','cancelled');
  else
    update atum_private.company_ai_runs set state='stopped',stopped_at=coalesce(stopped_at,clock_timestamp()),
      updated_at=clock_timestamp() where task=r.task;
    result_value:=jsonb_build_object('schemaVersion',1,'taskId',r.task,'state','stopped');
  end if;
  return result_value;
end $$;

create function atum_private.company_private_cos_receipt_json(r atum_private.company_ai_runs) returns jsonb
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object('schemaVersion',1,'runId',r.task,'taskId',r.task,
    'pair',jsonb_build_object('companyPrincipal',r.company,'memberPrincipal',r.requester,
      'membershipIncarnation',r.membership_incarnation),'executorId',r.private_executor,
    'contextEpoch',r.private_context_epoch,'homeGeneration',r.private_home_generation,
    'authorityEpoch',r.authority_generation,'reservationId',r.reservation,
    'reservedMicroProtons',f.ceiling,'settledMicroProtons',coalesce(f.charged,0),
    'state',case when r.state in ('queued','claimed') then 'reserved'
      when r.state='dispatched' then 'running' when r.state in ('cancelled','stopped') then 'stopped'
      when r.state in ('failed','uncertain') then 'uncertain' else 'settled' end,
    'verifiedEventId',r.trigger_event,'homeCommitId',null,'outboxTransactionId',null,
    'publishedEventId',null,'sourceLinks','[]'::jsonb)
  from atum_private.company_funding_reservations f where f.id=r.reservation
$$;
create function atum_private.company_private_cos_unfunded_stop_receipt_json(r atum_private.company_ai_runs)
returns jsonb language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object('schemaVersion',2,'profile','atum.company-private-cos/1.1',
    'runId',r.task,'taskId',r.task,'pair',jsonb_build_object('companyPrincipal',r.company,
      'memberPrincipal',r.requester,'membershipIncarnation',r.membership_incarnation),
    'executorId',r.private_executor,'contextEpoch',r.private_context_epoch,
    'homeGeneration',r.private_home_generation,'authorityEpoch',r.authority_generation,
    'state','stopped','verifiedEventId',r.trigger_event,
    'funding',jsonb_build_object('state','not_reserved','reservationId',null,
      'reservedMicroProtons',0,'settledMicroProtons',0),
    'homeCommitId',r.private_home_commit,'outboxTransactionId',r.private_outbox_transaction,
    'publishedEventId',r.private_published_event,'sourceLinks','[]'::jsonb)
$$;
create function atum.company_private_cos_receipt(p_actor uuid,p_company uuid,p_run uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.company_ai_runs;p atum_private.company_private_cos_pairs;
begin
  select * into r from atum_private.company_ai_runs where task=p_run and company=p_company
    and requester=p_actor and scope_kind='company_private_cos';
  if not found then raise exception 'matrix_not_found';end if;
  select * into p from atum_private.company_private_cos_pairs where company=p_company and member=p_actor
    and membership_incarnation=r.membership_incarnation and state in ('uncreated','preparing','ready');
  if not found or not exists(select 1 from atum_private.company_memberships where company=p_company
      and member=p_actor and state='active' and admission_epoch=p.membership_epoch)
    then raise exception 'matrix_denied';end if;
  return atum_private.company_private_cos_receipt_json(r);
end $$;
create function atum.company_private_cos_stop(p_actor uuid,p_company uuid,p_run uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare request_id uuid;prior atum_private.company_ai_stop_requests;
  r atum_private.company_ai_runs;result_value jsonb;
begin
  if p_input is null or not atum_private.json_keys_exact(p_input,array['schemaVersion','requestId'])
    or p_input->>'schemaVersion'<>'1' or not atum_private.json_uuid(p_input->'requestId')
    then raise exception 'matrix_invalid';end if;
  request_id:=(p_input->>'requestId')::uuid;
  perform pg_advisory_xact_lock(hashtextextended(
    'company-private-cos-stop:'||p_actor::text||':'||request_id::text,377));
  select * into prior from atum_private.company_ai_stop_requests where actor=p_actor and request=request_id;
  if found then
    if prior.company<>p_company or prior.task<>p_run or prior.input<>p_input
      then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
    return prior.result;
  end if;
  select * into r from atum_private.company_ai_runs where task=p_run and company=p_company
    and requester=p_actor and scope_kind='company_private_cos' for update;
  if not found then raise exception 'matrix_not_found';end if;
  perform atum_private.company_private_cos_stop_0395(p_actor,p_company,p_run,request_id);
  select * into r from atum_private.company_ai_runs where task=p_run;
  result_value:=case when r.reservation is null
    then atum_private.company_private_cos_unfunded_stop_receipt_json(r)
    else atum_private.company_private_cos_receipt_json(r) end;
  if result_value is null then raise exception 'matrix_unavailable' using errcode='PT503';end if;
  insert into atum_private.company_ai_stop_requests(actor,request,company,task,input,result)
    values(p_actor,request_id,p_company,p_run,p_input,result_value);
  return result_value;
end $$;

create function atum.company_private_cos_controller(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_resource text,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare j atum_private.company_private_cos_identity_jobs;p atum_private.company_private_cos_pairs;
  b atum_private.company_private_cos_bindings;g atum_private.company_private_cos_greetings;
  prior atum_private.company_private_cos_controller_receipts;request_id uuid;result_value jsonb;
  tomb atum_private.agent_home_tombstones;run_row atum_private.company_ai_runs;
  home_row atum_private.cloud_agent_home;lease_row atum_private.company_ai_leases;
  outbox_row atum_private.cloud_agent_outbox;outbox_meta atum_private.company_ai_outbox_commits;
  outbox_value jsonb;scope_value jsonb;verdict jsonb;transaction_id uuid;home_generation bigint;
  member_user text;greeting_locale text;board_id uuid;card_id uuid;link_value jsonb;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object' or octet_length(p_input::text)>65536
    or p_resource not in ('ready','authority','dispatched','commit','outbox','published','stop',
      'receipt','recover','greeting','erase','purge')
    or not atum_private.cloud_controller_current(p_controller,p_credential_digest)
    or not atum_private.json_uuid(p_input->'requestId') then raise exception 'matrix_invalid';end if;
  request_id:=(p_input->>'requestId')::uuid;
  select * into j from atum_private.company_private_cos_identity_jobs where executor=p_executor and controller=p_controller;
  select * into p from atum_private.company_private_cos_pairs where membership_incarnation=j.membership_incarnation;
  select * into b from atum_private.company_private_cos_bindings where membership_incarnation=j.membership_incarnation;
  if j.executor is null then raise exception 'matrix_denied';end if;
  select * into prior from atum_private.company_private_cos_controller_receipts where request=request_id;
  if found then
    if prior.executor<>p_executor or prior.resource<>p_resource or prior.input_digest<>ledger._fingerprint(p_input)
      then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
    return prior.result;
  end if;
  if p_resource='ready' then
    if not atum_private.json_keys_exact(p_input,array['schemaVersion','requestId','membershipIncarnation',
        'authorityEpoch','contextEpoch','homeGeneration','profileDigest'])
      or p_input->>'schemaVersion'<>'1' or not atum_private.json_uuid(p_input->'membershipIncarnation')
      or atum_private.json_int(p_input->'authorityEpoch',1,9007199254740991) is null
      or atum_private.json_int(p_input->'contextEpoch',1,9007199254740991) is null
      or atum_private.json_int(p_input->'homeGeneration',1,9007199254740991) is null
      or p_input->>'profileDigest' !~ '^[a-f0-9]{64}$' then raise exception 'matrix_invalid';end if;
    if p.membership_incarnation<>(p_input->>'membershipIncarnation')::uuid
      or p.authority_epoch<>(p_input->>'authorityEpoch')::bigint
      or p.context_epoch<>(p_input->>'contextEpoch')::bigint
      or p.home_generation<>(p_input->>'homeGeneration')::bigint
      or b.profile_digest<>p_input->>'profileDigest'
      or not exists(select 1 from atum.matrix_executors x where x.id=p_executor and x.kind='company_private_cos'
        and x.state='active' and x.expires_at>clock_timestamp())
      or not exists(select 1 from atum_private.cloud_enrollments e where e.executor=p_executor
        and e.controller=p_controller and e.kind='company_private_cos' and e.state='active' and e.trust='trusted')
      or not exists(select 1 from atum_private.company_ai_custody c
        join atum_private.agent_home_placements h on h.home_id=j.home
        where c.executor=p_executor and c.assignment_epoch=p.authority_epoch and c.home_epoch=h.home_epoch)
      then raise exception 'matrix_denied';end if;
    update atum_private.company_private_cos_pairs set state='ready',updated_at=clock_timestamp()
      where membership_incarnation=p.membership_incarnation and state='preparing';
    result_value:=jsonb_build_object('schemaVersion',1,'requestId',request_id,'executorId',p_executor,
      'resource','ready','accepted',true,'membershipIncarnation',p.membership_incarnation,
      'authorityEpoch',p.authority_epoch,'contextEpoch',p.context_epoch,'homeGeneration',p.home_generation);
  elsif p_resource='authority' then
    if not atum_private.json_keys_exact(p_input,array['schemaVersion','requestId','taskId','stage',
        'membershipIncarnation','authorityEpoch','contextEpoch','homeGeneration','profileDigest',
        'holderId','homeEpoch','leaseToken']) or p_input->>'schemaVersion'<>'1'
      or p_input->>'stage' not in ('home','model','tools','home_commit','publication')
      or not atum_private.json_uuid(p_input->'taskId') then raise exception 'matrix_invalid';end if;
    select * into run_row from atum_private.company_ai_runs where task=(p_input->>'taskId')::uuid
      and private_executor=p_executor and membership_incarnation=(p_input->>'membershipIncarnation')::uuid
      and scope_kind='company_private_cos';
    perform atum_private.company_private_cos_assert_term(p_controller,p_credential_digest,p_executor,
      (p_input->>'authorityEpoch')::bigint,(p_input->>'homeEpoch')::bigint,
      (p_input->>'holderId')::uuid,p_input->>'leaseToken');
    if run_row.task is null or run_row.private_context_epoch<>(p_input->>'contextEpoch')::bigint
      or run_row.private_home_generation<>(p_input->>'homeGeneration')::bigint
      or run_row.private_profile_digest<>p_input->>'profileDigest'
      or atum_private.company_ai_scope_current(run_row.task) is null then raise exception 'matrix_denied';end if;
    result_value:=jsonb_build_object('schemaVersion',1,'requestId',request_id,'executorId',p_executor,
      'resource','authority','accepted',true,'taskId',run_row.task,'stage',p_input->>'stage',
      'authorityEpoch',p.authority_epoch,'contextEpoch',p.context_epoch,'homeGeneration',p.home_generation);
  elsif p_resource='dispatched' then
    result_value:=atum_private.company_private_cos_dispatch_0395(
      p_controller,p_credential_digest,p_executor,p_input);
  elsif p_resource in ('commit','outbox') then
    if not atum_private.json_keys_exact(p_input,case when p_resource='commit'
        then array['schemaVersion','requestId','taskId','membershipIncarnation','authorityEpoch','contextEpoch',
          'homeGeneration','profileDigest','holderId','homeEpoch','leaseToken','homeCommitId',
          'leaseGeneration','expectedGeneration','home']
        else array['schemaVersion','requestId','taskId','membershipIncarnation','authorityEpoch','contextEpoch',
          'homeGeneration','profileDigest','holderId','homeEpoch','leaseToken','leaseGeneration','outbox'] end)
      or p_input->>'schemaVersion'<>'1' or not atum_private.json_uuid(p_input->'taskId')
      or p_resource='commit' and not atum_private.json_uuid(p_input->'homeCommitId')
      or atum_private.json_int(p_input->'leaseGeneration',1,9007199254740991) is null
      or p_resource='commit' and atum_private.json_int(p_input->'expectedGeneration',0,9007199254740991) is null
      then raise exception 'matrix_invalid';end if;
    select * into run_row from atum_private.company_ai_runs where task=(p_input->>'taskId')::uuid
      and private_executor=p_executor and membership_incarnation=(p_input->>'membershipIncarnation')::uuid
      and scope_kind='company_private_cos' for update;
    perform atum_private.company_private_cos_assert_term(p_controller,p_credential_digest,p_executor,
      (p_input->>'authorityEpoch')::bigint,(p_input->>'homeEpoch')::bigint,
      (p_input->>'holderId')::uuid,p_input->>'leaseToken');
    if run_row.task is null or run_row.state<>'dispatched' or run_row.private_context_epoch<>(p_input->>'contextEpoch')::bigint
      or run_row.private_home_generation<>(p_input->>'homeGeneration')::bigint
      or run_row.private_profile_digest<>p_input->>'profileDigest'
      or atum_private.company_ai_scope_current(run_row.task) is null then raise exception 'matrix_denied';end if;
    select * into lease_row from atum_private.company_ai_leases where executor=p_executor for share;
    if lease_row.generation<>(p_input->>'leaseGeneration')::bigint then raise exception 'matrix_denied';end if;
    scope_value:=atum_private.company_ai_scope_current(run_row.task);
    if scope_value->>'scopeDigest'<>run_row.publication_scope_digest then raise exception 'matrix_denied';end if;
    if p_resource='commit' then
      if run_row.private_home_commit is not null and run_row.private_home_commit<>(p_input->>'homeCommitId')::uuid
        then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
      if not atum_private.cloud_agent_home_ref_valid(p_input->'home',run_row.company,run_row.agent,
          (p_input->>'expectedGeneration')::bigint+1) then raise exception 'matrix_invalid';end if;
      select * into home_row from atum_private.cloud_agent_home where agent_principal=run_row.agent for update;
      if run_row.private_home_commit is not null then
        if home_row.generation<>(p_input#>>'{home,generation}')::bigint
          or home_row.manifest_key<>p_input#>>'{home,manifestKey}'
          or home_row.manifest_sha256<>p_input#>>'{home,manifestSha256}'
          then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
        home_generation:=home_row.generation;
      else
        if coalesce(home_row.generation,0)<>(p_input->>'expectedGeneration')::bigint
          then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
        home_generation:=atum_private.cloud_agent_home_write(run_row.company,run_row.agent,p_input->'home',
          lease_row.generation,run_row.invocation_fence);
        update atum_private.company_ai_runs set private_home_commit=(p_input->>'homeCommitId')::uuid,
          updated_at=clock_timestamp() where task=run_row.task;
      end if;
      result_value:=jsonb_build_object('schemaVersion',1,'requestId',request_id,'executorId',p_executor,
        'resource','commit','accepted',true,'taskId',run_row.task,
        'homeCommitId',p_input->'homeCommitId','homeGeneration',home_generation);
    else
      outbox_value:=p_input->'outbox';
      if run_row.private_home_commit is null or jsonb_typeof(outbox_value)<>'object'
        or outbox_value->>'kind'<>'answer'
        or not atum_private.cloud_agent_outbox_ref_valid(outbox_value,run_row.company,run_row.agent)
        then raise exception 'matrix_invalid';end if;
      select * into outbox_row from atum_private.cloud_agent_outbox
        where outbox_id=(outbox_value->>'outboxId')::uuid for update;
      if found then
        select * into outbox_meta from atum_private.company_ai_outbox_commits
          where outbox=outbox_row.outbox_id for share;
        if outbox_row.owner_principal<>run_row.company or outbox_row.agent_principal<>run_row.agent
          or outbox_row.queue_seq<>run_row.queue_seq or outbox_row.invocation_id<>run_row.invocation_fence
          or outbox_row.kind<>'answer' or outbox_row.body_sha256<>outbox_value->>'bodySha256'
          or outbox_row.body_key<>outbox_value->>'bodyKey' or outbox_meta.task<>run_row.task
          or outbox_meta.scope_digest<>run_row.publication_scope_digest
          then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
        transaction_id:=outbox_row.transaction_id;
      else
        select * into home_row from atum_private.cloud_agent_home
          where agent_principal=run_row.agent for share;
        if home_row.agent_principal is null then raise exception 'matrix_denied';end if;
        transaction_id:=gen_random_uuid();
        insert into atum_private.cloud_agent_outbox(outbox_id,owner_principal,agent_principal,queue_seq,
          invocation_id,kind,status_code,body_sha256,body_key,transaction_id,home_generation,
          lease_generation,room_id,event_id,state,created_at)
        values((outbox_value->>'outboxId')::uuid,run_row.company,run_row.agent,run_row.queue_seq,
          run_row.invocation_fence,'answer',null,outbox_value->>'bodySha256',outbox_value->>'bodyKey',
          transaction_id,home_row.generation,lease_row.generation,run_row.private_room,
          run_row.trigger_event,'committed',clock_timestamp()) returning * into outbox_row;
        insert into atum_private.company_ai_outbox_commits(
          task,outbox,scope_digest,correction_revision,publish_transaction)
        values(run_row.task,outbox_row.outbox_id,run_row.publication_scope_digest,
          run_row.correction_revision,transaction_id);
      end if;
      if run_row.private_outbox_transaction is not null
        and run_row.private_outbox_transaction<>transaction_id
        then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
      update atum_private.company_ai_runs set private_outbox_transaction=transaction_id,
        updated_at=clock_timestamp() where task=run_row.task;
      result_value:=jsonb_build_object('schemaVersion',1,'requestId',request_id,'executorId',p_executor,
        'resource','outbox','accepted',true,'taskId',run_row.task,
        'outboxId',outbox_row.outbox_id,'transactionId',transaction_id);
    end if;
  elsif p_resource='greeting' then
    if not atum_private.json_keys_exact(p_input,array['schemaVersion','requestId','membershipIncarnation'])
      or p_input->>'schemaVersion'<>'1' or not atum_private.json_uuid(p_input->'membershipIncarnation')
      then raise exception 'matrix_invalid';end if;
    select * into g from atum_private.company_private_cos_greetings
      where membership_incarnation=(p_input->>'membershipIncarnation')::uuid for update;
    if not found or g.membership_incarnation<>p.membership_incarnation or p.state<>'ready'
      then raise exception 'matrix_denied';end if;
    if g.state='published' then
      result_value:=jsonb_build_object('schemaVersion',1,'requestId',request_id,'executorId',p_executor,
        'resource','greeting','claimed',false,'membershipIncarnation',g.membership_incarnation);
    else
      greeting_locale:=case when p.locale='vi' then 'vi' else 'en' end;
      update atum_private.company_private_cos_greetings set state='publishing',locale=greeting_locale
        where membership_incarnation=g.membership_incarnation and state in ('pending','publishing') returning * into g;
      select min(h.matrix_user) into member_user from atum_private.human_matrix_users h
        join atum_private.company_workspaces w on w.principal=g.company and w.issuer=h.issuer
        where h.principal=g.member;
      select id into board_id from atum_private.company_boards where company=g.company;
      card_id:=md5('atum.company-board.welcome/2:card:'||g.company::text||':getting_started')::uuid;
      if member_user is null or board_id is null then raise exception 'matrix_denied';end if;
      if exists(select 1 from atum_private.company_board_cards c
          where c.company=g.company and c.id=card_id and not c.archived) then
        link_value:=jsonb_build_object('kind','company_board_card','companyId',g.company,
          'boardId',board_id,'cardId',card_id,
          'title',atum_private.company_board_welcome_copy(g.locale,'getting_started')->>'title',
          'url','https://atumplatform.com/#atum-board/'||g.company::text||'/'||board_id::text||'/card/'||card_id::text);
      else
        link_value:=jsonb_build_object('kind','company_board','companyId',g.company,'boardId',board_id,
          'title',case when g.locale='vi' then 'Mở bảng công ty' else 'Open company board' end,
          'url','https://atumplatform.com/#atum-board/'||g.company::text||'/'||board_id::text);
      end if;
      update atum_private.company_private_cos_pairs set greeting_state='publishing',updated_at=clock_timestamp()
        where membership_incarnation=g.membership_incarnation;
      result_value:=jsonb_build_object('schemaVersion',1,'requestId',request_id,'executorId',p_executor,
        'resource','greeting','claimed',true,'membershipIncarnation',g.membership_incarnation,
        'intentId',g.intent,'transactionId',g.outbox_transaction,'locale',g.locale,
        'text',case when g.locale='vi'
          then 'Chào mừng bạn! Tôi là Chief of Staff riêng của bạn—hãy hỏi @Chief of Staff tại đây hoặc mở bảng công ty.'
          else 'Welcome! I’m your private Chief of Staff—ask @Chief of Staff here, or open your company board.' end,
        'mention',jsonb_build_object('userId',member_user),
        'agentPill',jsonb_build_object('userId',j.matrix_user,'displayName','Chief of Staff',
          'label','@Chief of Staff','href','https://matrix.to/#/'||j.matrix_user),
        'link',link_value);
    end if;
  elsif p_resource='erase' then
    if not atum_private.json_keys_exact(p_input,array['schemaVersion','requestId','membershipIncarnation',
        'homeId','expectedPlacementRevision','locations','homeDeleted']) or p_input->>'schemaVersion'<>'1'
      or p_input->'homeDeleted'<>'true'::jsonb or not atum_private.json_uuid(p_input->'homeId')
      or jsonb_typeof(p_input->'locations')<>'array' then raise exception 'matrix_invalid';end if;
    if p.membership_incarnation<>(p_input->>'membershipIncarnation')::uuid or j.home<>(p_input->>'homeId')::uuid
      or p.state<>'retired' then raise exception 'matrix_denied';end if;
    result_value:=atum.agent_home_erase(j.company,j.agent,jsonb_build_object(
      'erasureId',request_id,'homeId',j.home,'expectedPlacementRevision',p_input->'expectedPlacementRevision',
      'locations',p_input->'locations'));
    if result_value->>'status'='complete' then
      if exists(select 1 from atum_private.company_private_cos_bindings newer
          where newer.membership_incarnation<>p.membership_incarnation
            and (newer.agent=j.agent or newer.home=j.home))
        then raise exception 'matrix_denied';end if;
      delete from atum_private.cloud_agent_home_history
        where owner_principal=j.company and agent_principal=j.agent;
      delete from atum_private.cloud_agent_home
        where owner_principal=j.company and agent_principal=j.agent;
    end if;
    result_value:=jsonb_build_object('schemaVersion',1,'requestId',request_id,'executorId',p_executor,
      'resource','erase','accepted',true,'membershipIncarnation',p.membership_incarnation,
      'homeId',j.home,'eraseEpoch',result_value->'eraseEpoch','status',result_value->'status');
  elsif p_resource='published' then
    if p_input ? 'taskId' then
      if not atum_private.json_keys_exact(p_input,array['schemaVersion','requestId','taskId','membershipIncarnation',
          'authorityEpoch','contextEpoch','homeGeneration','profileDigest','holderId','homeEpoch','leaseToken',
          'outboxId','transactionId','eventId','recovering']) or not atum_private.json_uuid(p_input->'taskId')
        or not atum_private.json_uuid(p_input->'outboxId') or not atum_private.json_uuid(p_input->'transactionId')
        or p_input->>'eventId' !~ '^\$[!-~]+$' or jsonb_typeof(p_input->'recovering')<>'boolean'
        then raise exception 'matrix_invalid';end if;
      select * into run_row from atum_private.company_ai_runs where task=(p_input->>'taskId')::uuid
        and private_executor=p_executor and membership_incarnation=(p_input->>'membershipIncarnation')::uuid
        and scope_kind='company_private_cos' for update;
      perform atum_private.company_private_cos_assert_term(p_controller,p_credential_digest,p_executor,
        (p_input->>'authorityEpoch')::bigint,(p_input->>'homeEpoch')::bigint,
        (p_input->>'holderId')::uuid,p_input->>'leaseToken');
      if run_row.task is null or run_row.private_outbox_transaction<>(p_input->>'transactionId')::uuid
        or run_row.private_profile_digest<>p_input->>'profileDigest'
        or atum_private.company_ai_scope_current(run_row.task) is null then raise exception 'matrix_denied';end if;
      select * into outbox_row from atum_private.cloud_agent_outbox
        where outbox_id=(p_input->>'outboxId')::uuid and owner_principal=run_row.company
          and agent_principal=run_row.agent for update;
      select * into outbox_meta from atum_private.company_ai_outbox_commits
        where task=run_row.task and outbox=(p_input->>'outboxId')::uuid for update;
      verdict:=atum.company_ai_publish_check(run_row.task,outbox_row.outbox_id,
        run_row.publication_scope_digest,run_row.correction_revision);
      if outbox_row.outbox_id is null or outbox_meta.outbox is null
        or outbox_row.transaction_id<>(p_input->>'transactionId')::uuid
        or outbox_meta.publish_transaction<>(p_input->>'transactionId')::uuid
        or verdict->>'verdict'<>'publish' or verdict->>'roomId'<>run_row.private_room
        or (verdict->>'transactionId')::uuid<>(p_input->>'transactionId')::uuid
        then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
      if outbox_row.state='published' and outbox_row.published_event<>p_input->>'eventId'
        or run_row.private_published_event is not null
          and run_row.private_published_event<>p_input->>'eventId'
        then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
      update atum_private.cloud_agent_outbox set state='published',published_event=p_input->>'eventId',
        published_at=coalesce(published_at,clock_timestamp()) where outbox_id=outbox_row.outbox_id;
      update atum_private.company_ai_outbox_commits set state='published',updated_at=clock_timestamp()
        where outbox=outbox_row.outbox_id;
      update atum.matrix_invocations set published_event=p_input->>'eventId'
        where fence=run_row.invocation_fence and state in ('dispatched','completed')
          and published_event is null;
      update atum_private.company_ai_runs set private_published_event=p_input->>'eventId',updated_at=clock_timestamp()
        where task=run_row.task;
      result_value:=jsonb_build_object('schemaVersion',1,'requestId',request_id,'executorId',p_executor,
        'resource','published','accepted',true,'taskId',run_row.task,'outboxId',outbox_row.outbox_id,
        'transactionId',run_row.private_outbox_transaction,'eventId',p_input->>'eventId');
    else
    if not atum_private.json_keys_exact(p_input,array['schemaVersion','requestId','membershipIncarnation',
        'intentId','publishedEventId']) or p_input->>'schemaVersion'<>'1'
      or not atum_private.json_uuid(p_input->'membershipIncarnation') or not atum_private.json_uuid(p_input->'intentId')
      or p_input->>'publishedEventId' !~ '^\$[!-~]+$' then raise exception 'matrix_invalid';end if;
    select * into g from atum_private.company_private_cos_greetings where intent=(p_input->>'intentId')::uuid
      and membership_incarnation=(p_input->>'membershipIncarnation')::uuid for update;
    if not found or g.membership_incarnation<>p.membership_incarnation or p.state<>'ready'
      then raise exception 'matrix_denied';end if;
    if g.state='published' and g.published_event<>p_input->>'publishedEventId'
      then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
    update atum_private.company_private_cos_greetings set state='published',publication_count=1,
      published_event=p_input->>'publishedEventId',published_at=coalesce(published_at,clock_timestamp())
      where intent=g.intent and state in ('pending','publishing');
    update atum_private.company_private_cos_pairs set greeting_state='published',updated_at=clock_timestamp()
      where membership_incarnation=p.membership_incarnation;
    result_value:=jsonb_build_object('schemaVersion',1,'requestId',request_id,'executorId',p_executor,
      'resource','published','accepted',true,'intentId',g.intent,'publishedEventId',p_input->>'publishedEventId');
    end if;
  elsif p_resource='stop' then
    if not atum_private.json_keys_exact(p_input,array['schemaVersion','requestId','taskId'])
      or p_input->>'schemaVersion'<>'1' or not atum_private.json_uuid(p_input->'taskId')
      then raise exception 'matrix_invalid';end if;
    select * into run_row from atum_private.company_ai_runs where task=(p_input->>'taskId')::uuid
      and private_executor=p_executor and scope_kind='company_private_cos';
    if not found then raise exception 'matrix_not_found';end if;
    result_value:=atum_private.company_private_cos_stop_0395(
      run_row.requester,run_row.company,run_row.task,request_id);
    result_value:=jsonb_build_object('schemaVersion',1,'requestId',request_id,
      'executorId',p_executor,'resource','stop','accepted',true,
      'taskId',run_row.task,'state',result_value->>'state');
  elsif p_resource in ('receipt','recover') then
    if p_resource='recover' and p_input ? 'dispatched' then
      if not atum_private.json_keys_exact(p_input,array['schemaVersion','requestId','taskId',
          'membershipIncarnation','authorityEpoch','contextEpoch','homeGeneration','profileDigest',
          'holderId','homeEpoch','leaseToken','dispatched','resultRecorded'])
        or p_input->>'schemaVersion'<>'1' or not atum_private.json_uuid(p_input->'taskId')
        or jsonb_typeof(p_input->'dispatched')<>'boolean' or jsonb_typeof(p_input->'resultRecorded')<>'boolean'
        then raise exception 'matrix_invalid';end if;
      select * into run_row from atum_private.company_ai_runs where task=(p_input->>'taskId')::uuid
        and private_executor=p_executor and membership_incarnation=(p_input->>'membershipIncarnation')::uuid
        and scope_kind='company_private_cos';
      perform atum_private.company_private_cos_assert_term(p_controller,p_credential_digest,p_executor,
        (p_input->>'authorityEpoch')::bigint,(p_input->>'homeEpoch')::bigint,
        (p_input->>'holderId')::uuid,p_input->>'leaseToken');
      if run_row.task is null or run_row.private_context_epoch<>(p_input->>'contextEpoch')::bigint
        or run_row.private_home_generation<>(p_input->>'homeGeneration')::bigint
        or run_row.private_profile_digest<>p_input->>'profileDigest'
        or atum_private.company_ai_scope_current(run_row.task) is null then raise exception 'matrix_denied';end if;
      result_value:=jsonb_build_object('schemaVersion',1,'requestId',request_id,'executorId',p_executor,
        'resource','recover','accepted',true,'taskId',run_row.task,'state',run_row.state,
        'dispatched',run_row.state in ('dispatched','settled','stopped','failed','uncertain'),
        'homeCommitted',run_row.private_home_commit is not null,
        'outboxCommitted',run_row.private_outbox_transaction is not null,
        'published',run_row.private_published_event is not null);
    else
    if not atum_private.json_keys_exact(p_input,array['schemaVersion','requestId','taskId','outcome','computeSeconds'])
      or p_input->>'schemaVersion'<>'1' or not atum_private.json_uuid(p_input->'taskId')
      or p_input->>'outcome' not in ('answered','stopped','failed','uncertain')
      or atum_private.json_int(p_input->'computeSeconds',0,86400) is null then raise exception 'matrix_invalid';end if;
    result_value:=atum_private.company_private_cos_complete_0395(p_controller,p_executor,
      (p_input->>'taskId')::uuid,p_input->>'outcome',(p_input->>'computeSeconds')::integer);
    result_value:=jsonb_build_object('schemaVersion',1,'requestId',request_id,
      'executorId',p_executor,'resource',p_resource,'accepted',true,
      'taskId',(p_input->>'taskId')::uuid,'state',result_value->>'state',
      'settlement',result_value->'settlement');
    end if;
  else
    if not atum_private.json_keys_exact(p_input,array['schemaVersion','requestId','membershipIncarnation',
        'homeId','eraseEpoch','homeDeleted','memoryDeleted']) or p_input->>'schemaVersion'<>'1'
      or not atum_private.json_uuid(p_input->'membershipIncarnation')
      or not atum_private.json_uuid(p_input->'homeId')
      or atum_private.json_int(p_input->'eraseEpoch',1,9007199254740991) is null
      or jsonb_typeof(p_input->'homeDeleted')<>'boolean' or p_input->'homeDeleted'<>'true'::jsonb
      or jsonb_typeof(p_input->'memoryDeleted')<>'boolean' or p_input->'memoryDeleted'<>'true'::jsonb
      then raise exception 'matrix_invalid';end if;
    if p.membership_incarnation<>(p_input->>'membershipIncarnation')::uuid or j.home<>(p_input->>'homeId')::uuid
      or p.state<>'retired' or p.purge_at>clock_timestamp() then raise exception 'matrix_denied';end if;
    select * into tomb from atum_private.agent_home_tombstones where home_id=j.home
      and erase_epoch=(p_input->>'eraseEpoch')::bigint and status='complete';
    if not found or exists(select 1 from atum_private.cloud_agent_home where agent_principal=j.agent)
      or exists(select 1 from atum_private.cloud_agent_home_history where agent_principal=j.agent)
      then raise exception 'matrix_denied';end if;
    update atum_private.company_private_cos_pairs set state='purged',purged_at=clock_timestamp(),updated_at=clock_timestamp()
      where membership_incarnation=p.membership_incarnation;
    insert into atum_private.company_private_cos_purge_receipts(
      membership_incarnation,company,member,home,erase_epoch,retired_at,purge_at,purged_at,controller)
    values(p.membership_incarnation,p.company,p.member,j.home,tomb.erase_epoch,p.retired_at,p.purge_at,
      clock_timestamp(),p_controller);
    result_value:=jsonb_build_object('schemaVersion',1,'requestId',request_id,'executorId',p_executor,
      'resource','purge','accepted',true,'membershipIncarnation',p.membership_incarnation,'homeId',j.home,
      'eraseEpoch',tomb.erase_epoch);
  end if;
  if p_resource<>'dispatched' then
    insert into atum_private.company_private_cos_controller_receipts(request,executor,resource,input_digest,result)
      values(request_id,p_executor,p_resource,ledger._fingerprint(p_input),result_value);
  end if;
  return result_value;
end $$;

create function atum.company_private_cos_spend(p_actor uuid,p_company uuid,p_local_date date) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare totals jsonb;
begin
  if atum_private.company_role_v13(p_actor,p_company) not in ('owner','admin') then raise exception 'matrix_denied';end if;
  if p_local_date is null or p_local_date<current_date-interval '366 days' or p_local_date>current_date
    then raise exception 'matrix_invalid';end if;
  select coalesce(jsonb_agg(jsonb_build_object('memberPrincipal',x.requester,'category','private_cos',
      'reservedMicroProtons',x.reserved,'settledMicroProtons',x.settled,'runCount',x.runs)
      order by x.requester),'[]'::jsonb) into totals
  from (select r.requester,coalesce(sum(f.ceiling),0) reserved,coalesce(sum(f.charged),0) settled,count(*) runs
    from atum_private.company_ai_runs r left join atum_private.company_funding_reservations f on f.task=r.task
    where r.company=p_company and r.scope_kind='company_private_cos'
      and r.created_at>=p_local_date::timestamptz and r.created_at<(p_local_date+1)::timestamptz
    group by r.requester) x;
  return jsonb_build_object('schemaVersion',1,'companyPrincipal',p_company,'localDate',p_local_date,'totals',totals);
end $$;

revoke all on function
  atum_private.company_private_cos_pair_json(atum_private.company_private_cos_pairs),
  atum_private.company_private_cos_view(uuid,uuid),
  atum_private.company_private_cos_retire_financial(uuid),
  atum_private.company_private_cos_membership_sync(),
  atum_private.company_private_cos_funding_policy_ensure(),
  atum_private.company_ai_scope_current(uuid),
  atum_private.company_ai_scope_current_pre_0395(uuid),
  atum_private.company_funding_projection_v2(atum_private.company_funding_reservations,text),
  atum_private.company_funding_projection_v2_pre_0395(atum_private.company_funding_reservations,text),
  atum_private.company_funding_authority_current(atum_private.company_funding_reservations),
  atum_private.company_funding_authority_current_pre_0395(atum_private.company_funding_reservations),
  atum_private.company_funding_usage_0395(uuid,uuid),
  atum.company_funding_reserve_v2(uuid,bigint,integer),
  atum.company_funding_reserve_v2_pre_0395(uuid,bigint,integer),
  atum.company_funding_settle_v2(uuid,jsonb,integer,text),
  atum.company_funding_settle_v2_pre_0395(uuid,jsonb,integer,text),
  atum_private.company_private_cos_complete_0395(uuid,uuid,uuid,text,integer),
  atum_private.company_private_cos_stop_0395(uuid,uuid,uuid,uuid),
  atum_private.company_private_cos_receipt_json(atum_private.company_ai_runs),
  atum_private.company_private_cos_unfunded_stop_receipt_json(atum_private.company_ai_runs),
  atum_private.company_private_cos_binding_private(uuid),
  atum_private.company_private_cos_assert_term(uuid,text,uuid,bigint,bigint,uuid,text),
  atum_private.company_private_cos_dispatch_0395(uuid,text,uuid,jsonb),
  atum.cloud_model_grant_check(text,uuid,text),
  atum.cloud_model_grant_check_pre_0395(text,uuid,text),
  atum.company_private_cos_read(uuid,uuid),
  atum.company_private_cos_ensure(uuid,uuid,jsonb),
  atum.company_private_cos_work(uuid,text,uuid),
  atum.company_private_cos_identity_plan(uuid,text,uuid,jsonb),
  atum.company_private_cos_identity_provisioned(uuid,text,uuid,jsonb),
  atum.company_private_cos_identity_recover(uuid,text,uuid,jsonb),
  atum.company_private_cos_room_plan(uuid,text,uuid,jsonb),
  atum.company_private_cos_teardown_plan(uuid,text,uuid,jsonb),
  atum.company_private_cos_teardown_complete(uuid,text,uuid,jsonb),
  atum.company_private_cos_identity_bound(uuid,text,uuid,jsonb),
  atum.company_private_cos_identity_bound_pre_r4(uuid,text,uuid,jsonb),
  atum.company_private_cos_lifecycle(uuid,text,uuid,text,jsonb),
  atum.company_private_cos_session_mode(uuid,text,uuid),
  atum.company_private_cos_session_rotate_begin(uuid,text,uuid,jsonb),
  atum.company_private_cos_session_retain(uuid,text,uuid,jsonb),
  atum.company_private_cos_event_facts(uuid,text,uuid),
  atum.company_private_cos_intake(uuid,text,jsonb,jsonb),
  atum.company_private_cos_budget_configure(uuid,uuid,jsonb),
  atum.company_private_cos_receipt(uuid,uuid,uuid),
  atum.company_private_cos_stop(uuid,uuid,uuid,jsonb),
  atum.company_private_cos_controller(uuid,text,uuid,text,jsonb),
  atum.company_private_cos_spend(uuid,uuid,date)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function
  atum.company_funding_reserve_v2(uuid,bigint,integer),
  atum.company_funding_settle_v2(uuid,jsonb,integer,text)
  to service_role;
grant execute on function atum.cloud_model_grant_check(text,uuid,text) to ledger_service;
grant execute on function
  atum.company_private_cos_read(uuid,uuid),
  atum.company_private_cos_ensure(uuid,uuid,jsonb),
  atum.company_private_cos_budget_configure(uuid,uuid,jsonb),
  atum.company_private_cos_receipt(uuid,uuid,uuid),
  atum.company_private_cos_stop(uuid,uuid,uuid,jsonb),
  atum.company_private_cos_spend(uuid,uuid,date)
  to service_role;
grant execute on function
  atum.company_private_cos_work(uuid,text,uuid),
  atum.company_private_cos_identity_plan(uuid,text,uuid,jsonb),
  atum.company_private_cos_identity_provisioned(uuid,text,uuid,jsonb),
  atum.company_private_cos_identity_recover(uuid,text,uuid,jsonb),
  atum.company_private_cos_room_plan(uuid,text,uuid,jsonb),
  atum.company_private_cos_teardown_plan(uuid,text,uuid,jsonb),
  atum.company_private_cos_teardown_complete(uuid,text,uuid,jsonb),
  atum.company_private_cos_identity_bound(uuid,text,uuid,jsonb),
  atum.company_private_cos_lifecycle(uuid,text,uuid,text,jsonb),
  atum.company_private_cos_session_mode(uuid,text,uuid),
  atum.company_private_cos_session_rotate_begin(uuid,text,uuid,jsonb),
  atum.company_private_cos_session_retain(uuid,text,uuid,jsonb),
  atum.company_private_cos_event_facts(uuid,text,uuid),
  atum.company_private_cos_intake(uuid,text,jsonb,jsonb),
  atum.company_private_cos_controller(uuid,text,uuid,text,jsonb)
  to service_role;

-- Production holds 0190, which creates ledger_operator; grant to it only where it exists (as 0388 does).
do $grant_operator$
begin
  if exists(select 1 from pg_roles where rolname='ledger_operator') then
    execute 'grant execute on function atum.company_funding_reserve_v2(uuid,bigint,integer), atum.company_funding_settle_v2(uuid,jsonb,integer,text) to ledger_operator';
    execute 'grant execute on function atum.company_private_cos_work(uuid,text,uuid), atum.company_private_cos_identity_plan(uuid,text,uuid,jsonb), atum.company_private_cos_identity_provisioned(uuid,text,uuid,jsonb), atum.company_private_cos_identity_recover(uuid,text,uuid,jsonb), atum.company_private_cos_room_plan(uuid,text,uuid,jsonb), atum.company_private_cos_teardown_plan(uuid,text,uuid,jsonb), atum.company_private_cos_teardown_complete(uuid,text,uuid,jsonb), atum.company_private_cos_identity_bound(uuid,text,uuid,jsonb), atum.company_private_cos_lifecycle(uuid,text,uuid,text,jsonb), atum.company_private_cos_session_mode(uuid,text,uuid), atum.company_private_cos_session_rotate_begin(uuid,text,uuid,jsonb), atum.company_private_cos_session_retain(uuid,text,uuid,jsonb), atum.company_private_cos_event_facts(uuid,text,uuid), atum.company_private_cos_intake(uuid,text,jsonb,jsonb), atum.company_private_cos_controller(uuid,text,uuid,text,jsonb) to ledger_operator';
  end if;
end
$grant_operator$;

commit;
