-- Company AI Release B P4 checkpoint 1: verified event intake, company-funded
-- execution, scoped context, sealed outbox publication, and exactly-once close.
--
-- Amendment A1 owns this migration's company_ai_runs authority and the explicit
-- company_wallet branches on the existing admission/model-grant ledgers. It
-- adds no compute tariff: the one hold is the current Default model ceiling and
-- settlement charges only metered model usage.
begin;
set local lock_timeout='10s';

do $preflight$
begin
  if to_regclass('atum_private.company_ai_runs') is not null
    or to_regprocedure('atum.company_ai_intake(uuid,text,jsonb,jsonb)') is not null
    or to_regprocedure('atum.company_funding_reserve_v2(uuid,bigint,integer)') is not null then
    raise exception '0323 apply refused: already applied or partial state';
  end if;
  if to_regclass('atum_private.company_ai_agents') is null
    or to_regclass('atum_private.company_funding_policy') is null
    or to_regclass('atum_private.company_funding_reservations') is null
    or to_regclass('atum.cloud_admission_reservations') is null
    or to_regclass('atum_private.cloud_model_grants') is null
    or to_regclass('atum_private.cloud_agent_queue') is null
    or to_regclass('atum_private.cloud_agent_outbox') is null
    or to_regprocedure('atum_private.company_ai_assert_term(uuid,text,uuid,bigint,bigint,uuid,text)') is null
    or to_regprocedure('atum_private.company_channel_room_projection(uuid,uuid)') is null
    or to_regprocedure('atum_private.cloud_agent_home_write(uuid,uuid,jsonb,bigint,uuid)') is null
    or to_regprocedure('atum.cloud_model_grant_check(text,uuid,text)') is null
    or to_regprocedure('atum.cloud_admission_model_reserve(uuid,text,text,bigint)') is null
    or to_regprocedure('atum.cloud_admission_settle(uuid,text,jsonb,integer)') is null
    or to_regprocedure('atum_private.cloud_admission_close(atum.cloud_admission_reservations,text,text,bigint,integer)') is null then
    raise exception '0323 refused: apply Company AI identity, wallet, admission, queue and model predecessors first';
  end if;
end
$preflight$;

-- Copy the current operated Default model policy into the company policy row.
-- Existing legacy policy choices stay intact; an absent optional daily limit
-- means no extra product cap, never infinite funds.
alter table atum_private.company_funding_policy
  add column model_policy_digest text,
  add column compute_seconds integer,
  add column company_daily_limit_micro_protons bigint,
  add column requester_daily_limit_micro_protons bigint;
update atum_private.company_funding_policy p set
  model_policy_digest=m.policy_digest,
  compute_seconds=coalesce((select d.compute_seconds from atum_private.cloud_dispatch_policy d where d.singleton and d.active),120)
from atum_private.matrix_model_policy m where m.singleton and m.active;
alter table atum_private.company_funding_policy
  alter column model_policy_digest set not null,
  alter column compute_seconds set not null,
  add constraint company_funding_policy_model_digest_0323 check(model_policy_digest ~ '^[a-f0-9]{64}$'),
  add constraint company_funding_policy_compute_0323 check(compute_seconds between 1 and 86400),
  add constraint company_funding_policy_company_daily_0323 check(company_daily_limit_micro_protons is null
    or company_daily_limit_micro_protons between 1 and 9007199254740991),
  add constraint company_funding_policy_requester_daily_0323 check(requester_daily_limit_micro_protons is null
    or requester_daily_limit_micro_protons between 1 and 9007199254740991);
create function atum_private.company_funding_policy_defaults_0323() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if new.model_policy_digest is null then
    select policy_digest into new.model_policy_digest from atum_private.matrix_model_policy where singleton and active;
  end if;
  if new.compute_seconds is null then
    select coalesce((select compute_seconds from atum_private.cloud_dispatch_policy where singleton and active),120)
      into new.compute_seconds;
  end if;
  return new;
end $$;
create trigger company_funding_policy_defaults_0323
before insert on atum_private.company_funding_policy for each row
execute function atum_private.company_funding_policy_defaults_0323();
insert into atum_private.company_funding_policy(
  company,enabled,task_limit,revision,model_policy_digest,compute_seconds,
  company_daily_limit_micro_protons,requester_daily_limit_micro_protons)
select a.company,true,coalesce(d.model_ceiling_micro_protons,c.max_turn_micro_protons),1,
  m.policy_digest,coalesce(d.compute_seconds,120),null,null
from atum_private.company_ai_agents a
join atum_private.matrix_model_policy m on m.singleton and m.active
join atum_private.matrix_model_catalog c on c.alias=m.default_alias and c.active
left join atum_private.cloud_dispatch_policy d on d.singleton and d.active
on conflict(company) do nothing;

create function atum_private.company_ai_funding_policy_ensure() returns trigger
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
create trigger company_ai_funding_policy_ensure
after insert on atum_private.company_ai_agents for each row
execute function atum_private.company_ai_funding_policy_ensure();

-- Authority metadata is attached to, rather than replacing, the canonical
-- cloud queue and Matrix invocation ledgers.
create table atum_private.company_ai_runs(
  task uuid primary key default gen_random_uuid(),
  request_id uuid not null unique,
  verified_hash text not null check(verified_hash ~ '^[a-f0-9]{64}$'),
  company uuid not null,
  requester uuid not null references atum.principals(id),
  requester_membership_epoch bigint not null check(requester_membership_epoch between 1 and 9007199254740991),
  channel uuid not null,
  channel_admission_generation bigint not null check(channel_admission_generation between 1 and 9007199254740991),
  project uuid,
  thread_root text not null check(thread_root ~ '^\$[!-~]+$' and length(thread_root)<=512),
  trigger_event text not null check(trigger_event ~ '^\$[!-~]+$' and length(trigger_event)<=512),
  agent uuid not null,
  assignment_epoch bigint not null check(assignment_epoch between 1 and 9007199254740991),
  queue_seq bigint not null,
  invocation_fence uuid unique,
  authority_generation bigint not null check(authority_generation between 1 and 9007199254740991),
  channel_generation bigint not null check(channel_generation between 1 and 9007199254740991),
  source_generation bigint not null check(source_generation between 0 and 9007199254740991),
  publication_scope_digest text not null check(publication_scope_digest ~ '^[a-f0-9]{64}$'),
  correction_revision bigint not null default 0 check(correction_revision between 0 and 9007199254740991),
  reservation uuid unique,
  funding_denied_at timestamptz,
  stopped_at timestamptz,
  state text not null default 'queued' check(state in (
    'queued','claimed','dispatched','settled','published','cancelled','stopped','failed','uncertain')),
  created_at timestamptz not null default clock_timestamp(),
  updated_at timestamptz not null default clock_timestamp(),
  foreign key(company,channel) references atum_private.company_channels(company,id),
  foreign key(company,project) references atum_private.company_projects(company,id),
  foreign key(company,requester) references atum_private.company_memberships(company,member),
  foreign key(company,agent) references atum_private.company_ai_agents(company,agent),
  foreign key(agent,queue_seq) references atum_private.cloud_agent_queue(agent_principal,seq),
  foreign key(invocation_fence) references atum.matrix_invocations(fence),
  unique(agent,trigger_event),
  unique(agent,queue_seq)
);
create index company_ai_runs_company_state_0323 on atum_private.company_ai_runs(company,state,created_at);
create index company_ai_runs_requester_0323 on atum_private.company_ai_runs(requester,created_at desc);

create table atum_private.company_ai_run_corrections(
  task uuid not null references atum_private.company_ai_runs(task),
  request_id uuid not null unique,
  revision bigint not null check(revision between 1 and 9007199254740991),
  event text not null unique check(event ~ '^\$[!-~]+$' and length(event)<=512),
  requester uuid not null references atum.principals(id),
  verified_hash text not null check(verified_hash ~ '^[a-f0-9]{64}$'),
  created_at timestamptz not null default clock_timestamp(),
  primary key(task,revision)
);
alter table atum_private.company_ai_runs add constraint company_ai_runs_company_task_0323 unique(company,task);
create table atum_private.company_ai_stop_requests(
  actor uuid not null references atum.principals(id),request uuid not null,
  company uuid not null,task uuid not null,input jsonb not null,result jsonb not null,
  created_at timestamptz not null default clock_timestamp(),
  primary key(actor,request),unique(request),
  foreign key(task) references atum_private.company_ai_runs(task),
  foreign key(company,task) references atum_private.company_ai_runs(company,task)
);

create table atum_private.company_ai_task_source_grants(
  task uuid not null references atum_private.company_ai_runs(task),
  company uuid not null,project uuid not null,source uuid not null,
  channel uuid not null,source_epoch bigint not null check(source_epoch between 1 and 9007199254740991),
  revision_digest text not null check(revision_digest ~ '^[a-f0-9]{64}$'),
  publication_generation bigint not null check(publication_generation between 1 and 9007199254740991),
  expires_at timestamptz not null,revoked_at timestamptz,
  created_at timestamptz not null default clock_timestamp(),
  primary key(task,source,source_epoch),
  foreign key(company,project,source) references atum_private.company_project_sources(company,project,id),
  foreign key(company,channel) references atum_private.company_channels(company,id),
  check(revoked_at is null or revoked_at>=created_at)
);
create index company_ai_task_source_grants_current_0323
  on atum_private.company_ai_task_source_grants(task,expires_at) where revoked_at is null;

create table atum_private.company_ai_outbox_commits(
  task uuid not null references atum_private.company_ai_runs(task),
  outbox uuid primary key references atum_private.cloud_agent_outbox(outbox_id),
  scope_digest text not null check(scope_digest ~ '^[a-f0-9]{64}$'),
  correction_revision bigint not null check(correction_revision between 0 and 9007199254740991),
  publish_transaction uuid not null unique default gen_random_uuid(),
  state text not null default 'committed' check(state in ('committed','withheld','published')),
  withhold_reason text check(withhold_reason is null or withhold_reason in (
    'stopped','authority_changed','source_stale','scope_mismatch','correction_changed')),
  created_at timestamptz not null default clock_timestamp(),
  updated_at timestamptz not null default clock_timestamp(),
  check((state='withheld')=(withhold_reason is not null))
);

alter table atum_private.company_ai_runs enable row level security;
alter table atum_private.company_ai_run_corrections enable row level security;
alter table atum_private.company_ai_stop_requests enable row level security;
alter table atum_private.company_ai_task_source_grants enable row level security;
alter table atum_private.company_ai_outbox_commits enable row level security;
revoke all on atum_private.company_ai_runs,atum_private.company_ai_run_corrections,
  atum_private.company_ai_stop_requests,atum_private.company_ai_task_source_grants,
  atum_private.company_ai_outbox_commits
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

-- Extend the legacy company reservation table with a disjoint company-channel
-- branch. Legacy project RPCs retain their old columns and behavior.
alter table atum_private.company_funding_reservations
  drop constraint company_funding_reservations_actor_request_key,
  alter column project drop not null,
  alter column actor drop not null,
  alter column request drop not null,
  alter column audience_generation drop not null,
  add column scope_kind text not null default 'legacy_project',
  add column requester uuid references atum.principals(id),
  add column requester_membership_epoch bigint,
  add column channel uuid,
  add column channel_admission_generation bigint,
  add column task uuid,
  add column agent uuid references atum.principals(id),
  add column authority_generation bigint,
  add column channel_generation bigint,
  add column source_generation bigint,
  add column publication_scope_digest text,
  add column model_ceiling bigint,
  add column compute_seconds integer,
  add column cloud_admission_reservation uuid unique,
  add column revoked_at timestamptz,
  add column charged bigint,
  add column settlement_key text,
  add column settlement_fingerprint text,
  add column created_at timestamptz not null default clock_timestamp();
update atum_private.company_funding_reservations r set
  model_ceiling=r.ceiling,compute_seconds=1,
  charged=(select h.charged from ledger.holds h where h.id=r.hold);
alter table atum_private.company_funding_reservations
  alter column model_ceiling set not null,
  alter column compute_seconds set not null,
  add constraint company_funding_reservations_scope_0323 check(scope_kind in ('legacy_project','company_channel')),
  add constraint company_funding_reservations_model_0323 check(model_ceiling between 1 and 9007199254740991 and model_ceiling<=ceiling),
  add constraint company_funding_reservations_compute_0323 check(compute_seconds between 1 and 86400),
  add constraint company_funding_reservations_charge_0323 check(charged is null or charged between 0 and ceiling),
  add constraint company_funding_reservations_digest_0323 check(publication_scope_digest is null or publication_scope_digest ~ '^[a-f0-9]{64}$'),
  add constraint company_funding_reservations_shape_0323 check(
    (scope_kind='legacy_project' and project is not null and actor is not null and request is not null
      and audience_generation is not null and requester is null and channel is null and task is null
      and cloud_admission_reservation is null)
    or
    (scope_kind='company_channel' and actor is null and request is null and audience_generation is null
      and requester is not null and requester_membership_epoch is not null and channel is not null
      and channel_admission_generation is not null and task is not null and agent is not null
      and authority_generation is not null and channel_generation is not null and source_generation is not null
      and publication_scope_digest is not null and cloud_admission_reservation is not null
      and model_ceiling=ceiling)),
  add constraint company_funding_reservations_task_0323 unique(task) deferrable initially deferred,
  add constraint company_funding_reservations_legacy_request_0323 unique(actor,request) deferrable initially deferred,
  add constraint company_funding_reservations_company_channel_0323 foreign key(company,channel)
    references atum_private.company_channels(company,id),
  add constraint company_funding_reservations_company_task_0323 foreign key(company,task)
    references atum_private.company_ai_runs(company,task) deferrable initially deferred,
  add constraint company_funding_reservations_company_agent_0323 foreign key(company,agent)
    references atum_private.company_ai_agents(company,agent);
create function atum_private.company_funding_reservation_defaults_0323() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if new.scope_kind='legacy_project' then
    new.model_ceiling:=coalesce(new.model_ceiling,new.ceiling);
    new.compute_seconds:=coalesce(new.compute_seconds,1);
  end if;
  return new;
end $$;
create trigger company_funding_reservation_defaults_0323
before insert on atum_private.company_funding_reservations for each row
execute function atum_private.company_funding_reservation_defaults_0323();

alter table atum.cloud_admission_reservations
  drop constraint cloud_admission_reservations_funding_check,
  drop constraint cloud_admission_reservations_check,
  drop constraint cloud_admission_reservations_check1,
  add column company_funding_reservation uuid unique,
  add column company_task uuid unique,
  add constraint cloud_admission_reservations_funding_0323 check(funding in ('trial','wallet','company_wallet')),
  add constraint cloud_admission_reservations_trial_0323 check((funding='trial')=(trial_grant is not null)),
  add constraint cloud_admission_reservations_wallet_0323 check((funding in ('wallet','company_wallet'))=(wallet_hold is not null)),
  add constraint cloud_admission_reservations_company_0323 check((funding='company_wallet')=
    (company_funding_reservation is not null and company_task is not null)),
  add constraint cloud_admission_company_funding_fk_0323 foreign key(company_funding_reservation)
    references atum_private.company_funding_reservations(id) deferrable initially deferred,
  add constraint cloud_admission_company_task_fk_0323 foreign key(company_task)
    references atum_private.company_ai_runs(task) deferrable initially deferred;
alter table atum_private.company_funding_reservations
  add constraint company_funding_cloud_admission_fk_0323 foreign key(cloud_admission_reservation)
    references atum.cloud_admission_reservations(id) deferrable initially deferred;
alter table atum_private.company_ai_runs
  add constraint company_ai_runs_reservation_fk_0323 foreign key(reservation)
    references atum_private.company_funding_reservations(id) deferrable initially deferred;

alter table atum_private.cloud_model_grants
  drop constraint cloud_model_grants_funding_check,
  drop constraint cloud_model_grants_task_kind_check,
  alter column lease_token drop not null,
  add column company_funding_reservation uuid,
  add column company_task uuid,
  add column company_lease_token text,
  add column company_lease_id uuid,
  add constraint cloud_model_grants_funding_0323 check(funding in ('trial','wallet','company_wallet')),
  add constraint cloud_model_grants_task_kind_0323 check(task_kind in ('chat','followup_sweep','company_ai')),
  add constraint cloud_model_grants_company_0323 check(
    (funding='company_wallet' and task_kind='company_ai' and lease_token is null
      and company_funding_reservation is not null and company_task is not null
      and company_lease_token is not null and company_lease_id is not null)
    or (funding<>'company_wallet' and task_kind<>'company_ai' and lease_token is not null
      and company_funding_reservation is null and company_task is null
      and company_lease_token is null and company_lease_id is null)),
  add constraint cloud_model_grants_company_funding_fk_0323 foreign key(company_funding_reservation)
    references atum_private.company_funding_reservations(id),
  add constraint cloud_model_grants_company_task_fk_0323 foreign key(company_task)
    references atum_private.company_ai_runs(task);

-- Capture the installed shared helpers. New wrappers dispatch only the explicit
-- company_wallet branch and delegate every Personal byte to its predecessor.
alter function atum_private.cloud_admission_close(atum.cloud_admission_reservations,text,text,bigint,integer)
  rename to cloud_admission_close_pre_0323;
alter function atum.cloud_admission_model_reserve(uuid,text,text,bigint) set schema atum_private;
alter function atum_private.cloud_admission_model_reserve(uuid,text,text,bigint)
  rename to cloud_admission_model_reserve_pre_0323;
alter function atum.cloud_admission_settle(uuid,text,jsonb,integer) set schema atum_private;
alter function atum_private.cloud_admission_settle(uuid,text,jsonb,integer)
  rename to cloud_admission_settle_pre_0323;
alter function atum.cloud_model_grant_check(text,uuid,text) set schema atum_private;
alter function atum_private.cloud_model_grant_check(text,uuid,text)
  rename to cloud_model_grant_check_pre_0323;

-- Return the exact current destination/authority scope. Null is a fail-closed
-- answer and contains no task/source metadata.
create function atum_private.company_ai_scope_current(p_task uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp stable as $$
declare r atum_private.company_ai_runs;w atum_private.company_workspaces;
  ch atum_private.company_channels;m atum_private.company_memberships;
  admission atum_private.company_channel_admissions;a atum_private.company_ai_agents;
  cm atum_private.company_ai_channel_memberships;o atum_private.company_ai_service_observations;
  room_doc jsonb;room_id text;current_source bigint;source_set jsonb;digest_value text;
begin
  select * into r from atum_private.company_ai_runs where task=p_task;
  if not found then return null;end if;
  select * into w from atum_private.company_workspaces where principal=r.company and retired_at is null;
  select * into ch from atum_private.company_channels where company=r.company and id=r.channel and state='active';
  select * into m from atum_private.company_memberships where company=r.company and member=r.requester
    and state='active' and admission_epoch=r.requester_membership_epoch;
  select * into admission from atum_private.company_channel_admissions where company=r.company
    and channel=r.channel and member=r.requester and state='active'
    and membership_epoch=r.requester_membership_epoch and generation=r.channel_admission_generation;
  select * into a from atum_private.company_ai_agents where company=r.company and agent=r.agent
    and enabled and assignment_epoch=r.assignment_epoch;
  select * into cm from atum_private.company_ai_channel_memberships where company=r.company
    and channel=r.channel and agent=r.agent and desired and assignment_epoch=r.assignment_epoch;
  select * into o from atum_private.company_ai_service_observations where company=r.company
    and channel=r.channel and principal=r.agent and kind='company_cos' and membership='join';
  room_doc:=atum_private.company_channel_room_projection(r.company,r.channel);room_id:=room_doc->>'roomId';
  if w.principal is null or ch.id is null or m.member is null or admission.member is null or a.agent is null
    or cm.agent is null or o.principal is null or room_doc->>'state'<>'ready' or room_id is null
    or cm.room is distinct from room_id or o.room is distinct from room_id
    or cm.reconciled_scope_digest is null or cm.reconciled_scope_digest<>o.combined_scope_digest
    or cm.policy_witness is distinct from o.policy_witness
    or w.generation<>r.authority_generation or ch.generation<>r.channel_generation
    or ch.project is distinct from r.project then return null;end if;
  select coalesce(s.generation,0) into current_source from (select 1) seed
    left join atum_private.company_project_source_sets s on s.company=r.company and s.project=r.project;
  if current_source<>r.source_generation then return null;end if;
  if exists(select 1 from atum_private.company_ai_task_source_grants g
      left join atum_private.company_project_sources s on s.company=g.company and s.project=g.project and s.id=g.source
      where g.task=r.task and (g.company<>r.company or g.channel<>r.channel or g.revoked_at is not null
        or g.expires_at<=clock_timestamp() or s.id is null or s.state<>'active' or s.channel<>r.channel
        or s.generation<>g.source_epoch or ch.generation<>g.publication_generation)) then return null;end if;
  select coalesce(jsonb_agg(jsonb_build_object('sourceId',g.source,'sourceEpoch',g.source_epoch,
      'publicationGeneration',g.publication_generation,'revisionDigest',g.revision_digest)
      order by g.source,g.source_epoch),'[]'::jsonb) into source_set
    from atum_private.company_ai_task_source_grants g where g.task=r.task;
  digest_value:=ledger._fingerprint(jsonb_build_object('companyId',r.company,'channelId',r.channel,
    'threadRootEventId',r.thread_root,'historyScope','channel_shared_history',
    'authorityGeneration',w.generation,'channelGeneration',ch.generation,
    'sourceGeneration',current_source,'requesterMembershipEpoch',m.admission_epoch,
    'channelAdmissionGeneration',admission.generation,'sources',source_set));
  return jsonb_build_object('companyId',r.company,'channelId',r.channel,
    'threadRootEventId',r.thread_root,'historyScope','channel_shared_history','scopeDigest',digest_value,
    'authorityGeneration',w.generation,'channelGeneration',ch.generation,'sourceGeneration',current_source,
    'requesterMembershipEpoch',m.admission_epoch,'channelAdmissionGeneration',admission.generation,
    'correctionRevision',r.correction_revision,'roomId',room_id);
end $$;

create function atum_private.company_ai_executor_term(
  p_controller uuid,p_digest text,p_executor uuid,p_token text
) returns atum_private.company_ai_agents
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum_private.company_ai_agents;l atum_private.company_ai_leases;
begin
  if not atum_private.cloud_controller_current(p_controller,p_digest) then raise exception 'matrix_denied';end if;
  select ai.* into a from atum_private.company_ai_agents ai
    join atum_private.cloud_enrollments e on e.executor=ai.executor and e.controller=p_controller
      and e.kind='company_ai' and e.state='active' and e.trust='trusted'
    join atum.matrix_executors x on x.id=ai.executor and x.owner=ai.company and x.agent=ai.agent
      and x.kind='company_ai' and x.state='active' and x.expires_at>clock_timestamp()
    join atum_private.agent_home_placements h on h.owner_principal=ai.company and h.agent_principal=ai.agent
      and h.state='active' and h.location_kind='cloud' and h.active_move_id is null
    where ai.executor=p_executor and ai.enabled for share of ai,e,x,h;
  if not found then raise exception 'matrix_denied';end if;
  select * into l from atum_private.company_ai_leases where executor=p_executor
    and assignment_epoch=a.assignment_epoch and token=p_token and expires_at>clock_timestamp() for share;
  if not found then raise exception 'matrix_denied';end if;
  return a;
end $$;

create function atum_private.company_funding_projection_v2(
  r atum_private.company_funding_reservations,p_state text default null
) returns jsonb language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare h ledger.holds;state_value text;charge bigint;
begin
  select * into h from ledger.holds where id=r.hold;
  state_value:=coalesce(p_state,case when h.state='open' then case when r.revoked_at is null then 'reserved' else 'revoked' end else 'closed' end);
  charge:=case when state_value='closed' then coalesce(r.charged,h.charged,0) end;
  return jsonb_build_object('schemaVersion',2,'reservationId',r.id,'companyId',r.company,
    'payer',jsonb_build_object('kind','company','companyId',r.company),'policyRevision',r.funding_revision,
    'ceilingMicroProtons',r.ceiling,'modelCeilingMicroProtons',r.model_ceiling,
    'computeSeconds',r.compute_seconds,'state',state_value,'chargedMicroProtons',charge,
    'scopeKind','company_channel','requesterPrincipal',r.requester,
    'requesterMembershipEpoch',r.requester_membership_epoch,'channelId',r.channel,
    'channelAdmissionGeneration',r.channel_admission_generation,'taskId',r.task,
    'agentPrincipal',r.agent,'authorityGeneration',r.authority_generation,
    'channelGeneration',r.channel_generation,'sourceGeneration',r.source_generation,
    'publicationScopeDigest',r.publication_scope_digest,
    'cloudAdmissionReservationId',r.cloud_admission_reservation);
end $$;

create function atum_private.company_funding_authority_current(r atum_private.company_funding_reservations)
returns boolean language plpgsql security definer set search_path=pg_catalog,pg_temp stable as $$
declare scope_value jsonb;p atum_private.company_funding_policy;
begin
  if r.scope_kind<>'company_channel' then return false;end if;
  scope_value:=atum_private.company_ai_scope_current(r.task);
  select * into p from atum_private.company_funding_policy where company=r.company;
  return scope_value is not null and scope_value->>'scopeDigest'=r.publication_scope_digest
    and p.company is not null and p.enabled and p.revision=r.funding_revision
    and p.model_policy_digest=(select policy_digest from atum_private.matrix_model_policy where singleton and active)
    and atum_private.company_ai_enabled_for_wallet(r.company);
end $$;

create function atum.company_funding_check_v2(p_reservation uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.company_funding_reservations;h ledger.holds;
begin
  select * into r from atum_private.company_funding_reservations where id=p_reservation for update;
  if not found or r.scope_kind<>'company_channel' then
    return jsonb_build_object('schemaVersion',2,'error',jsonb_build_object('code','budget_exhausted'));
  end if;
  select * into h from ledger.holds where id=r.hold for share;
  if h.state<>'open' then return atum_private.company_funding_projection_v2(r,'closed');end if;
  if r.revoked_at is not null or not atum_private.company_funding_authority_current(r) then
    update atum_private.company_funding_reservations set revoked_at=coalesce(revoked_at,clock_timestamp()) where id=r.id returning * into r;
    update atum_private.cloud_model_grants set stopped_at=coalesce(stopped_at,clock_timestamp())
      where company_funding_reservation=r.id;
    return atum_private.company_funding_projection_v2(r,'revoked');
  end if;
  return atum_private.company_funding_projection_v2(r,'reserved');
end $$;

create function atum.company_funding_reserve_v2(
  p_task uuid,p_model_ceiling bigint,p_compute_seconds integer
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare run_row atum_private.company_ai_runs;prior atum_private.company_funding_reservations;
  policy atum_private.company_funding_policy;dispatch atum_private.cloud_dispatch_policy;
  model_policy atum_private.matrix_model_policy;model_row atum_private.matrix_model_catalog;
  scope_value jsonb;hold_value jsonb;funding_id uuid:=gen_random_uuid();admission_id uuid:=gen_random_uuid();
  expected_ceiling bigint;company_used bigint;requester_used bigint;
begin
  if p_task is null or p_model_ceiling is null or p_model_ceiling not between 1 and 9007199254740991
    or p_compute_seconds is null or p_compute_seconds not between 1 and 86400 then raise exception 'matrix_invalid';end if;
  perform pg_advisory_xact_lock(hashtextextended('company-ai-reserve:'||p_task::text,323));
  select * into run_row from atum_private.company_ai_runs where task=p_task for update;
  if not found then raise exception 'matrix_not_found';end if;
  select * into prior from atum_private.company_funding_reservations where task=p_task;
  if found then
    if prior.model_ceiling<>p_model_ceiling or prior.compute_seconds<>p_compute_seconds then
      raise exception 'matrix_request_conflict' using errcode='PT409';end if;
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
    or policy.model_policy_digest<>model_policy.policy_digest or not atum_private.company_ai_enabled_for_wallet(run_row.company) then
    return jsonb_build_object('schemaVersion',2,'error',jsonb_build_object('code','ai_disabled'));end if;
  expected_ceiling:=least(policy.task_limit,dispatch.model_ceiling_micro_protons);
  if p_model_ceiling<>expected_ceiling or p_compute_seconds<>least(policy.compute_seconds,dispatch.compute_seconds)
    or model_row.max_turn_micro_protons>expected_ceiling then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
  perform pg_advisory_xact_lock(hashtextextended('company-ai-daily:'||run_row.company::text||':'||current_date::text,323));
  perform pg_advisory_xact_lock(hashtextextended('company-ai-requester-daily:'||run_row.requester::text||':'||current_date::text,323));
  select coalesce(sum(case when h.state='open' then r.ceiling else coalesce(r.charged,h.charged,0) end),0)
    into company_used from atum_private.company_funding_reservations r join ledger.holds h on h.id=r.hold
    where r.scope_kind='company_channel' and r.company=run_row.company and r.created_at>=current_date;
  select coalesce(sum(case when h.state='open' then r.ceiling else coalesce(r.charged,h.charged,0) end),0)
    into requester_used from atum_private.company_funding_reservations r join ledger.holds h on h.id=r.hold
    where r.scope_kind='company_channel' and r.requester=run_row.requester and r.created_at>=current_date;
  if policy.company_daily_limit_micro_protons is not null
      and company_used+p_model_ceiling>policy.company_daily_limit_micro_protons
    or policy.requester_daily_limit_micro_protons is not null
      and requester_used+p_model_ceiling>policy.requester_daily_limit_micro_protons then
    update atum_private.company_ai_runs set funding_denied_at=clock_timestamp(),updated_at=clock_timestamp() where task=p_task;
    return jsonb_build_object('schemaVersion',2,'error',jsonb_build_object('code','budget_exhausted'));
  end if;
  begin
    hold_value:=ledger._hold(run_row.company,p_model_ceiling,'usage','company-ai:'||p_task::text,
      atum_private.company_ledger_accounts(run_row.company));
  exception when raise_exception then
    if sqlerrm in ('ledger_insufficient_protons','ledger_unknown_principal') then
      update atum_private.company_ai_runs set funding_denied_at=clock_timestamp(),updated_at=clock_timestamp() where task=p_task;
      return jsonb_build_object('schemaVersion',2,'error',jsonb_build_object('code','budget_exhausted'));
    end if;raise;
  end;
  insert into atum_private.company_funding_reservations(
    id,company,project,actor,request,audience_generation,funding_revision,ceiling,hold,
    scope_kind,requester,requester_membership_epoch,channel,channel_admission_generation,
    task,agent,authority_generation,channel_generation,source_generation,publication_scope_digest,
    model_ceiling,compute_seconds,cloud_admission_reservation)
  values(funding_id,run_row.company,null,null,null,null,policy.revision,p_model_ceiling,(hold_value->>'hold')::uuid,
    'company_channel',run_row.requester,run_row.requester_membership_epoch,run_row.channel,
    run_row.channel_admission_generation,run_row.task,run_row.agent,run_row.authority_generation,
    run_row.channel_generation,run_row.source_generation,run_row.publication_scope_digest,
    p_model_ceiling,p_compute_seconds,admission_id) returning * into prior;
  insert into atum.cloud_admission_reservations(
    id,owner,agent,subject,idempotency_key,fingerprint,funding,wallet_hold,ceiling_micro_protons,
    compute_seconds,expires_at,compute_funding,company_funding_reservation,company_task)
  values(admission_id,run_row.company,run_row.agent,jsonb_build_object('kind','company_ai','taskId',p_task),
    'company-ai:'||p_task::text,ledger._fingerprint(jsonb_build_array(p_task,p_model_ceiling,p_compute_seconds)),
    'company_wallet',(hold_value->>'hold')::uuid,p_model_ceiling,p_compute_seconds,
    clock_timestamp()+make_interval(secs=>p_compute_seconds),'paid',funding_id,p_task);
  update atum_private.company_ai_runs set reservation=funding_id,updated_at=clock_timestamp() where task=p_task;
  return atum_private.company_funding_projection_v2(prior,'reserved');
end $$;

create function atum_private.company_funding_close_0323(
  p_cloud atum.cloud_admission_reservations,p_key text,p_fingerprint text,p_charge bigint,p_compute_seconds integer
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.company_funding_reservations;h ledger.holds;released bigint;cloud_result jsonb;
begin
  select * into r from atum_private.company_funding_reservations
    where id=p_cloud.company_funding_reservation and cloud_admission_reservation=p_cloud.id for update;
  if not found or p_charge<0 or p_charge>r.ceiling or p_compute_seconds<0 or p_compute_seconds>r.compute_seconds
    then perform atum_private.cloud_fail('cloud_invalid');end if;
  select * into h from ledger.holds where id=r.hold for update;
  if h.state='open' then
    perform ledger.settle_usage(r.hold,p_charge,'company-ai-settle:'||r.id::text||':'||p_key);
  elsif coalesce(h.charged,0)<>p_charge then perform atum_private.cloud_fail('cloud_request_conflict');end if;
  released:=r.ceiling-p_charge;
  update atum_private.company_funding_reservations set charged=p_charge,settlement_key=p_key,
    settlement_fingerprint=p_fingerprint where id=r.id;
  cloud_result:=jsonb_build_object('state','settled','reservationId',p_cloud.id,'funding','company_wallet',
    'chargedMicroProtons',p_charge,'releasedMicroProtons',released,'computeSeconds',p_compute_seconds);
  update atum.cloud_admission_reservations set state='settled',settled_model_micro_protons=p_charge,
    settled_compute_seconds=p_compute_seconds,settled_at=clock_timestamp(),settlement_key=p_key,
    settlement_fingerprint=p_fingerprint,settlement_result=cloud_result where id=p_cloud.id;
  return cloud_result;
end $$;

create function atum_private.cloud_admission_close(
  p_res atum.cloud_admission_reservations,p_key text,p_fingerprint text,p_charge bigint,p_compute_seconds integer
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if p_res.funding='company_wallet' then
    return atum_private.company_funding_close_0323(p_res,p_key,p_fingerprint,p_charge,p_compute_seconds);
  end if;
  return atum_private.cloud_admission_close_pre_0323(p_res,p_key,p_fingerprint,p_charge,p_compute_seconds);
end $$;

create function atum.cloud_admission_settle(
  p_reservation uuid,p_key text,p_receipts jsonb,p_compute_seconds integer
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare funding_value text;
begin
  select funding into funding_value from atum.cloud_admission_reservations where id=p_reservation;
  -- The predecessor's row lock, receipt canonicalization, expiry handling and
  -- conflict checks remain the one settlement implementation. Its close call
  -- resolves to the company wrapper above only for company_wallet.
  return atum_private.cloud_admission_settle_pre_0323(p_reservation,p_key,p_receipts,p_compute_seconds);
end $$;

create function atum.company_funding_settle_v2(
  p_reservation uuid,p_receipts jsonb,p_compute_seconds integer,p_key text
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.company_funding_reservations;cloud_row atum.cloud_admission_reservations;
  receipt jsonb;call_row atum.cloud_admission_model_calls;canonical jsonb:='[]'::jsonb;
  settled jsonb;charge bigint;h ledger.holds;fingerprint_value text;
begin
  if p_receipts is null or jsonb_typeof(p_receipts)<>'array' or jsonb_array_length(p_receipts)>32
    or p_compute_seconds is null or p_compute_seconds<0 or p_key is null or length(p_key) not between 1 and 128
    or (select count(distinct value->>'requestKey') from jsonb_array_elements(p_receipts))<>jsonb_array_length(p_receipts)
    then raise exception 'matrix_invalid';end if;
  select * into r from atum_private.company_funding_reservations where id=p_reservation for update;
  if not found or r.scope_kind<>'company_channel' then raise exception 'matrix_denied';end if;
  select * into h from ledger.holds where id=r.hold for share;
  if h.state<>'open' then
    if r.settlement_key<>p_key then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
    return jsonb_build_object('schemaVersion',2,'reservationId',r.id,'state','closed',
      'chargedMicroProtons',coalesce(r.charged,h.charged,0),'releasedMicroProtons',r.ceiling-coalesce(r.charged,h.charged,0));
  end if;
  select * into cloud_row from atum.cloud_admission_reservations where id=r.cloud_admission_reservation for update;
  for receipt in select value from jsonb_array_elements(p_receipts) loop
    if not atum_private.json_keys_exact(receipt,array['requestKey','alias','state','chargedMicroProtons'])
      or receipt->>'requestKey' !~ '^[A-Za-z0-9._:-]{1,128}$' or receipt->>'alias'<>'default'
      or receipt->>'state' not in ('known','uncertain')
      or atum_private.json_int(receipt->'chargedMicroProtons',0,9007199254740991) is null then raise exception 'matrix_invalid';end if;
    select * into call_row from atum.cloud_admission_model_calls where reservation=cloud_row.id
      and request_key=receipt->>'requestKey' for update;
    if not found or call_row.alias<>'default' or (receipt->>'chargedMicroProtons')::bigint>call_row.ceiling_micro_protons
      or receipt->>'state'='uncertain' and (receipt->>'chargedMicroProtons')::bigint<>call_row.ceiling_micro_protons
      then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
    perform atum.cloud_admission_charge(cloud_row.id,call_row.request_key,(receipt->>'chargedMicroProtons')::bigint);
    canonical:=canonical||jsonb_build_array(jsonb_build_object('requestKey',call_row.request_key,
      'chargedMicroProtons',(receipt->>'chargedMicroProtons')::bigint));
  end loop;
  if jsonb_array_length(canonical)<>(select count(*) from atum.cloud_admission_model_calls where reservation=cloud_row.id)
    then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
  settled:=atum.cloud_admission_settle(cloud_row.id,p_key,canonical,p_compute_seconds);
  charge:=(settled->>'chargedMicroProtons')::bigint;
  fingerprint_value:=ledger._fingerprint(jsonb_build_array(p_receipts,p_compute_seconds));
  update atum_private.company_funding_reservations set settlement_key=p_key,
    settlement_fingerprint=fingerprint_value,charged=charge where id=r.id;
  return jsonb_build_object('schemaVersion',2,'reservationId',r.id,'state','closed',
    'chargedMicroProtons',charge,'releasedMicroProtons',r.ceiling-charge);
end $$;

create function atum.cloud_admission_model_reserve(
  p_reservation uuid,p_request_key text,p_alias text,p_ceiling bigint
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare cloud_row atum.cloud_admission_reservations;r atum_private.company_funding_reservations;
  call_row atum.cloud_admission_model_calls;used bigint;remaining bigint;checked jsonb;
begin
  select * into cloud_row from atum.cloud_admission_reservations where id=p_reservation;
  if cloud_row.funding is distinct from 'company_wallet' then
    return atum_private.cloud_admission_model_reserve_pre_0323(p_reservation,p_request_key,p_alias,p_ceiling);end if;
  if p_request_key is null or length(p_request_key) not between 1 and 200 or p_alias<>'default'
    or p_ceiling is null or p_ceiling<=0 then perform atum_private.cloud_fail('cloud_invalid');end if;
  select * into cloud_row from atum.cloud_admission_reservations where id=p_reservation for update;
  if cloud_row.state<>'open' or cloud_row.expires_at<=clock_timestamp() then
    return jsonb_build_object('state','denied','reason','reservation_closed');end if;
  select * into r from atum_private.company_funding_reservations where id=cloud_row.company_funding_reservation;
  checked:=atum.company_funding_check_v2(r.id);
  if checked->>'state'<>'reserved' then return jsonb_build_object('state','denied','reason','authority_revoked');end if;
  select * into call_row from atum.cloud_admission_model_calls where reservation=p_reservation and request_key=p_request_key;
  if found then
    if call_row.alias<>p_alias or call_row.ceiling_micro_protons<>p_ceiling then perform atum_private.cloud_fail('cloud_request_conflict');end if;
  else
    select coalesce(sum(coalesce(charged_micro_protons,ceiling_micro_protons)),0) into used
      from atum.cloud_admission_model_calls where reservation=p_reservation;
    remaining:=cloud_row.ceiling_micro_protons-used;
    if p_ceiling>remaining then return jsonb_build_object('state','denied','reason','budget_exhausted');end if;
    insert into atum.cloud_admission_model_calls(reservation,request_key,alias,ceiling_micro_protons)
      values(p_reservation,p_request_key,p_alias,p_ceiling);
  end if;
  select cloud_row.ceiling_micro_protons-coalesce(sum(coalesce(charged_micro_protons,ceiling_micro_protons)),0)
    into remaining from atum.cloud_admission_model_calls where reservation=p_reservation;
  return jsonb_build_object('state','reserved','reservationId',p_reservation,'requestKey',p_request_key,
    'alias',p_alias,'ceilingMicroProtons',p_ceiling,'remainingMicroProtons',remaining);
end $$;

create function atum.cloud_model_grant_check(
  p_token_digest text,p_controller uuid,p_credential_digest text
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare g atum_private.cloud_model_grants;r atum_private.company_ai_runs;
  funding_row atum_private.company_funding_reservations;a atum_private.company_ai_agents;
  e atum_private.cloud_enrollments;x atum.matrix_executors;l atum_private.company_ai_leases;
  h atum_private.agent_home_placements;scope_value jsonb;checked jsonb;
  model_policy atum_private.matrix_model_policy;model_row atum_private.matrix_model_catalog;
begin
  select * into g from atum_private.cloud_model_grants
    where token_digest=p_token_digest and controller=p_controller;
  if not found or g.funding<>'company_wallet' then
    return atum_private.cloud_model_grant_check_pre_0323(p_token_digest,p_controller,p_credential_digest);end if;
  if p_token_digest !~ '^[a-f0-9]{64}$' or p_credential_digest !~ '^[a-f0-9]{64}$'
    or not atum_private.cloud_controller_current(p_controller,p_credential_digest) then
    return jsonb_build_object('state','revoked');end if;
  select * into g from atum_private.cloud_model_grants where token_digest=p_token_digest
    and controller=p_controller for share;
  select * into r from atum_private.company_ai_runs where task=g.company_task for share;
  select * into funding_row from atum_private.company_funding_reservations
    where id=g.company_funding_reservation for share;
  select * into a from atum_private.company_ai_agents where company=g.owner and agent=g.agent and enabled for share;
  select * into e from atum_private.cloud_enrollments where id=g.enrollment and executor=g.executor
    and controller=p_controller and kind='company_ai' and state='active' and trust='trusted' for share;
  select * into x from atum.matrix_executors where id=g.executor and owner=g.owner and agent=g.agent
    and kind='company_ai' and state='active' and expires_at>clock_timestamp() for share;
  select * into l from atum_private.company_ai_leases where executor=g.executor
    and token=g.company_lease_token and expires_at>clock_timestamp() for share;
  select * into h from atum_private.agent_home_placements where owner_principal=g.owner
    and agent_principal=g.agent and state='active' and location_kind='cloud' and active_move_id is null for share;
  if g.stopped_at is not null or g.expires_at<=clock_timestamp() or r.task is null
    or r.state<>'dispatched' or r.invocation_fence<>g.invocation or funding_row.id is null
    or a.agent is null or e.id is null or x.id is null or l.executor is null or h.home_id is null
    or l.assignment_epoch<>a.assignment_epoch or g.company_lease_id is null then
    return jsonb_build_object('state','revoked');end if;
  checked:=atum.company_funding_check_v2(funding_row.id);
  scope_value:=atum_private.company_ai_scope_current(r.task);
  select * into model_policy from atum_private.matrix_model_policy where singleton and active for share;
  select * into model_row from atum_private.matrix_model_catalog where alias=model_policy.default_alias and active for share;
  if checked->>'state'<>'reserved' or scope_value is null or scope_value->>'scopeDigest'<>r.publication_scope_digest
    or model_policy.singleton is null or model_row.alias is null or g.aliases<>'["default"]'::jsonb
    or g.model_alias<>'default' or g.model_choice<>model_policy.default_alias
    or g.model_policy_digest<>model_policy.policy_digest or g.model_effort<>model_row.default_effort
    or g.model_context_tokens<>model_row.context_tokens or g.model_output_tokens<>model_row.max_output_tokens
    or g.model_max_turn_micro_protons>model_row.max_turn_micro_protons then
    return jsonb_build_object('state','revoked');end if;
  return jsonb_build_object('state','active','grantProfile','atum.company-ai/1',
    'owner',jsonb_build_object('kind','company','companyId',r.company),
    'payer',jsonb_build_object('kind','company_wallet','companyId',r.company),
    'requesterPrincipal',r.requester,'taskId',r.task,'agentPrincipal',r.agent,
    'reservationId',funding_row.id,'funding','company_wallet','scope',scope_value-'roomId',
    'lease',jsonb_build_object('executorId',g.executor,'homeId',h.home_id,'homeEpoch',h.home_epoch,
      'executorTerm',l.generation,'leaseId',g.company_lease_id,
      'leaseExpiresAtMs',floor(extract(epoch from l.expires_at)*1000)::bigint),
    'expiresAt',floor(extract(epoch from g.expires_at)*1000)::bigint,
    'aliases',jsonb_build_array('default'),'alias','default','model',model_policy.default_alias,
    'effort',model_row.default_effort,'policyDigest',model_policy.policy_digest,
    'contextBudget',model_row.context_tokens,'outputBudget',model_row.max_output_tokens,
    'maxTurnMicroProtons',g.model_max_turn_micro_protons,
    'ceilingMicroProtons',g.ceiling_micro_protons,'tools','[]'::jsonb);
end $$;

create function atum.company_ai_intake(
  p_controller uuid,p_credential_digest text,p_input jsonb,p_verified_event jsonb
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum_private.company_ai_agents;e atum_private.cloud_enrollments;
  ch atum_private.company_channels;w atum_private.company_workspaces;
  membership atum_private.company_memberships;admission atum_private.company_channel_admissions;
  matrix_agent atum.matrix_agents;room_doc jsonb;v_request_id uuid;verified_hash text;
  prior atum_private.company_ai_runs;target atum_private.company_ai_runs;
  task_id uuid:=gen_random_uuid();queue_row atum_private.cloud_agent_queue;v_source_generation bigint:=0;
  current_scope jsonb;revision_value bigint;human_user text;
begin
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest)
    or p_input is null or not atum_private.json_keys_exact(p_input,array['schemaVersion','requestId','executorId','roomId','eventId'])
    or p_input->>'schemaVersion'<>'1' or not atum_private.json_uuid(p_input->'requestId')
    or not atum_private.json_uuid(p_input->'executorId') or p_input->>'roomId' !~ '^![!-9;-~]{1,255}:[!-~]{1,255}$'
    or p_input->>'eventId' !~ '^\$[!-~]+$' or length(p_input->>'eventId')>512 then raise exception 'matrix_invalid';end if;
  if p_verified_event is null or not atum_private.json_keys_exact(p_verified_event,array[
      'schemaVersion','companyId','channelId','roomId','eventId','threadRootEventId','inReplyToEventId',
      'senderPrincipal','senderMemberRef','senderUserId','agentPrincipal','agentUserId','relation','eventType',
      'messageType','original','mentionedAgent','requesterMembershipEpoch','channelAdmissionGeneration',
      'authorityGeneration','channelGeneration','observedStreamPosition','factsStreamPosition'])
    or p_verified_event->>'schemaVersion'<>'1' or p_verified_event->>'eventType'<>'m.room.message'
    or p_verified_event->>'messageType'<>'m.text' or p_verified_event->'original'<>'true'::jsonb
    or p_verified_event->'mentionedAgent'<>'true'::jsonb or p_verified_event->>'relation' not in ('top_level','thread')
    or not atum_private.json_uuid(p_verified_event->'companyId') or not atum_private.json_uuid(p_verified_event->'channelId')
    or not atum_private.json_uuid(p_verified_event->'senderPrincipal') or not atum_private.json_uuid(p_verified_event->'agentPrincipal')
    or p_verified_event->>'roomId'<>p_input->>'roomId' or p_verified_event->>'eventId'<>p_input->>'eventId'
    or atum_private.json_int(p_verified_event->'requesterMembershipEpoch',1,9007199254740991) is null
    or atum_private.json_int(p_verified_event->'channelAdmissionGeneration',1,9007199254740991) is null
    or atum_private.json_int(p_verified_event->'authorityGeneration',1,9007199254740991) is null
    or atum_private.json_int(p_verified_event->'channelGeneration',1,9007199254740991) is null
    or atum_private.json_int(p_verified_event->'observedStreamPosition',0,9007199254740991) is null
    or atum_private.json_int(p_verified_event->'factsStreamPosition',0,9007199254740991) is null
    or (p_verified_event->>'factsStreamPosition')::bigint<(p_verified_event->>'observedStreamPosition')::bigint
    or p_verified_event->>'threadRootEventId' !~ '^\$[!-~]+$'
    or p_verified_event->>'relation'='top_level' and p_verified_event->>'threadRootEventId'<>p_verified_event->>'eventId'
    then raise exception 'matrix_invalid';end if;
  v_request_id:=(p_input->>'requestId')::uuid;verified_hash:=ledger._fingerprint(p_verified_event);
  perform pg_advisory_xact_lock(hashtextextended('company-ai-intake:'||(p_input->>'executorId')||':'||(p_input->>'eventId'),323));
  select run_row.* into prior from atum_private.company_ai_runs run_row where run_row.request_id=v_request_id;
  if found then
    if prior.verified_hash<>verified_hash or prior.trigger_event<>p_input->>'eventId' then
      raise exception 'matrix_request_conflict' using errcode='PT409';end if;
    return jsonb_build_object('schemaVersion',1,'state','duplicate','taskId',prior.task,'seq',prior.queue_seq);
  end if;
  if exists(select 1 from atum_private.company_ai_run_corrections correction where correction.request_id=v_request_id) then
    select r.* into prior from atum_private.company_ai_run_corrections c
      join atum_private.company_ai_runs r on r.task=c.task where c.request_id=v_request_id;
    if not found or prior.trigger_event=p_input->>'eventId' then
      raise exception 'matrix_request_conflict' using errcode='PT409';end if;
    return jsonb_build_object('schemaVersion',1,'state','duplicate','taskId',prior.task,'seq',prior.queue_seq);
  end if;
  select ai.* into a from atum_private.company_ai_agents ai
    join atum_private.cloud_enrollments ce on ce.executor=ai.executor and ce.controller=p_controller
      and ce.kind='company_ai' and ce.state='active' and ce.trust='trusted'
    join atum.matrix_executors x on x.id=ai.executor and x.kind='company_ai' and x.state='active'
      and x.expires_at>clock_timestamp()
    where ai.executor=(p_input->>'executorId')::uuid and ai.enabled for share of ai,ce,x;
  if not found or a.company<>(p_verified_event->>'companyId')::uuid or a.agent<>(p_verified_event->>'agentPrincipal')::uuid
    then raise exception 'matrix_denied';end if;
  select * into e from atum_private.cloud_enrollments where executor=a.executor and controller=p_controller;
  if not exists(select 1 from atum_private.company_ai_leases l where l.executor=a.executor
      and l.assignment_epoch=a.assignment_epoch and l.expires_at>clock_timestamp()) then
    raise exception 'matrix_unavailable' using errcode='PT503';end if;
  select * into w from atum_private.company_workspaces where principal=a.company and retired_at is null for share;
  select * into ch from atum_private.company_channels where company=a.company
    and id=(p_verified_event->>'channelId')::uuid and state='active' for share;
  select * into membership from atum_private.company_memberships where company=a.company
    and member=(p_verified_event->>'senderPrincipal')::uuid and state='active'
    and admission_epoch=(p_verified_event->>'requesterMembershipEpoch')::bigint for share;
  select * into admission from atum_private.company_channel_admissions where company=a.company and channel=ch.id
    and member=membership.member and state='active' and membership_epoch=membership.admission_epoch
    and generation=(p_verified_event->>'channelAdmissionGeneration')::bigint for share;
  select * into matrix_agent from atum.matrix_agents where owner=a.company and principal=a.agent;
  room_doc:=atum_private.company_channel_room_projection(a.company,ch.id);
  select min(hu.matrix_user) into human_user from atum.principal_identities i
    join atum_private.human_matrix_users hu on hu.principal=i.principal and hu.issuer=i.issuer and hu.mas_user=i.subject
    where i.principal=membership.member and i.issuer=w.issuer;
  if w.principal is null or ch.id is null or membership.member is null or admission.member is null
    or w.generation<>(p_verified_event->>'authorityGeneration')::bigint
    or ch.generation<>(p_verified_event->>'channelGeneration')::bigint
    or room_doc->>'state'<>'ready' or room_doc->>'roomId'<>p_input->>'roomId'
    or matrix_agent.matrix_user<>p_verified_event->>'agentUserId'
    or human_user is distinct from p_verified_event->>'senderUserId'
    or atum_private.company_member_ref(a.company,membership.member)<>p_verified_event->>'senderMemberRef'
    or not exists(select 1 from atum_private.company_ai_channel_memberships cm
      join atum_private.company_ai_service_observations o on o.company=cm.company and o.channel=cm.channel
        and o.principal=cm.agent and o.kind='company_cos' and o.membership='join'
      where cm.company=a.company and cm.channel=ch.id and cm.agent=a.agent and cm.desired
        and cm.assignment_epoch=a.assignment_epoch and cm.room=p_input->>'roomId'
        and cm.reconciled_scope_digest=o.combined_scope_digest and cm.policy_witness=o.policy_witness)
    then raise exception 'matrix_denied';end if;
  -- A fresh mentioned reply to the requester's pending trigger corrects that
  -- task. It never creates a second paid queue item.
  if p_verified_event->'inReplyToEventId'<>'null'::jsonb then
    select * into target from atum_private.company_ai_runs where company=a.company
      and requester=membership.member and trigger_event=p_verified_event->>'inReplyToEventId'
      and state in ('queued','claimed','dispatched','settled') for update;
    if found then
      revision_value:=target.correction_revision+1;
      insert into atum_private.company_ai_run_corrections(task,request_id,revision,event,requester,verified_hash)
        values(target.task,v_request_id,revision_value,p_input->>'eventId',membership.member,verified_hash);
      update atum_private.company_ai_runs set correction_revision=revision_value,updated_at=clock_timestamp()
        where task=target.task;
      update atum_private.cloud_model_grants set stopped_at=coalesce(stopped_at,clock_timestamp())
        where company_task=target.task;
      return jsonb_build_object('schemaVersion',1,'state','duplicate','taskId',target.task,'seq',target.queue_seq);
    end if;
  end if;
  select r.* into prior from atum_private.company_ai_runs r where r.agent=a.agent and r.trigger_event=p_input->>'eventId';
  if found then return jsonb_build_object('schemaVersion',1,'state','duplicate','taskId',prior.task,'seq',prior.queue_seq);end if;
  if ch.project is not null then select coalesce(s.generation,0) into v_source_generation
    from atum_private.company_project_source_sets s where s.company=a.company and s.project=ch.project;end if;
  insert into atum_private.cloud_agent_queue(owner_principal,agent_principal,source,room_id,event_id,
    request_hash,origin_kind,sender_device,state)
  values(a.company,a.agent,'matrix',p_input->>'roomId',p_input->>'eventId',verified_hash,'other','COMPANY_AI','queued')
  returning * into queue_row;
  insert into atum_private.company_ai_runs(task,request_id,verified_hash,company,requester,
    requester_membership_epoch,channel,channel_admission_generation,project,thread_root,trigger_event,
    agent,assignment_epoch,queue_seq,authority_generation,channel_generation,source_generation,
    publication_scope_digest)
  values(task_id,v_request_id,verified_hash,a.company,membership.member,membership.admission_epoch,ch.id,
    admission.generation,ch.project,p_verified_event->>'threadRootEventId',p_input->>'eventId',a.agent,
    a.assignment_epoch,queue_row.seq,w.generation,ch.generation,v_source_generation,repeat('0',64));
  if ch.project is not null then
    insert into atum_private.company_ai_task_source_grants(task,company,project,source,channel,
      source_epoch,revision_digest,publication_generation,expires_at)
    select task_id,s.company,s.project,s.id,s.channel,s.generation,
      ledger._fingerprint(jsonb_build_array(s.id,s.generation,receipt.input,receipt.observed_at)),
      ch.generation,least(receipt.observed_at+interval '5 minutes',clock_timestamp()+interval '5 minutes')
    from atum_private.company_project_sources s
    join atum_private.company_project_reader_receipts receipt
      on receipt.company=s.company and receipt.project=s.project and receipt.source=s.id
    where s.company=a.company and s.project=ch.project and s.channel=ch.id and s.state='active'
      and receipt.state='live' and receipt.source_generation=v_source_generation
      and receipt.observed_at>clock_timestamp()-interval '5 minutes';
  end if;
  current_scope:=atum_private.company_ai_scope_current(task_id);
  if current_scope is null then raise exception 'matrix_unavailable' using errcode='PT503';end if;
  update atum_private.company_ai_runs set publication_scope_digest=current_scope->>'scopeDigest' where task=task_id;
  return jsonb_build_object('schemaVersion',1,'state','queued','taskId',task_id,'seq',queue_row.seq);
end $$;

create function atum.company_ai_stop(p_actor uuid,p_company uuid,p_task uuid,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.company_ai_runs;prior atum_private.company_ai_stop_requests;
  request_id uuid;role_value text;result_value jsonb;allowed boolean:=false;
begin
  if p_input is null or not atum_private.json_keys_exact(p_input,array['schemaVersion','requestId'])
    or p_input->>'schemaVersion'<>'1' or not atum_private.json_uuid(p_input->'requestId') then raise exception 'matrix_invalid';end if;
  request_id:=(p_input->>'requestId')::uuid;
  perform atum_private.company_role_v13(p_actor,p_company);
  perform pg_advisory_xact_lock(hashtextextended('company-ai-stop:'||p_actor::text||':'||request_id::text,323));
  select * into prior from atum_private.company_ai_stop_requests where actor=p_actor and request=request_id;
  if found then
    if prior.company<>p_company or prior.task<>p_task or prior.input<>p_input then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
    return prior.result;
  end if;
  select * into r from atum_private.company_ai_runs where task=p_task and company=p_company for update;
  if not found then raise exception 'matrix_not_found';end if;
  select atum_private.company_role_v13(p_actor,p_company) into role_value;
  allowed:=p_actor=r.requester or role_value in ('owner','admin') or exists(
    select 1 from atum_private.company_channels c where c.company=p_company and c.id=r.channel and c.created_by=p_actor);
  if not allowed or not exists(select 1 from atum_private.company_channel_admissions a
      join atum_private.company_memberships m on m.company=a.company and m.member=a.member
      where a.company=p_company and a.channel=r.channel and a.member=p_actor and a.state='active'
        and m.state='active' and a.membership_epoch=m.admission_epoch) then raise exception 'matrix_denied';end if;
  if r.state='published' then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
  update atum_private.cloud_model_grants set stopped_at=coalesce(stopped_at,clock_timestamp()) where company_task=r.task;
  if r.state in ('queued','claimed') then
    update atum_private.company_ai_runs set state='cancelled',stopped_at=clock_timestamp(),updated_at=clock_timestamp() where task=r.task;
    update atum_private.cloud_agent_queue set state='dropped',terminal_reason='stopped'
      where agent_principal=r.agent and seq=r.queue_seq and state in ('queued','taken');
    result_value:=jsonb_build_object('schemaVersion',1,'taskId',r.task,'state','cancelled');
  else
    update atum_private.company_ai_runs set state='stopped',stopped_at=coalesce(stopped_at,clock_timestamp()),updated_at=clock_timestamp() where task=r.task;
    result_value:=jsonb_build_object('schemaVersion',1,'taskId',r.task,'state','stopped');
  end if;
  insert into atum_private.company_ai_stop_requests(actor,request,company,task,input,result)
    values(p_actor,request_id,p_company,p_task,p_input,result_value);
  return result_value;
end $$;

create function atum_private.company_ai_complete_0323(
  p_controller uuid,p_executor uuid,p_task uuid,p_invocation uuid,p_outcome text,p_compute_seconds integer
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.company_ai_runs;i atum.matrix_invocations;
  funding_row atum_private.company_funding_reservations;receipt_rows jsonb;settlement jsonb;
  prior atum_private.cloud_invocation_outcomes;tx uuid;state_value text;
begin
  if p_outcome not in ('answered','stopped','failed','uncertain') or p_compute_seconds<0 then raise exception 'matrix_invalid';end if;
  select run_row.* into r from atum_private.company_ai_runs run_row
    join atum_private.company_ai_agents a on a.company=run_row.company and a.agent=run_row.agent
    join atum_private.cloud_enrollments e on e.executor=a.executor and e.controller=p_controller and e.kind='company_ai'
    where run_row.task=p_task and a.executor=p_executor for update of run_row;
  if not found or r.invocation_fence<>p_invocation or r.reservation is null
    or r.state not in ('dispatched','settled','stopped','failed','uncertain') then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
  select * into i from atum.matrix_invocations where fence=p_invocation and owner=r.company and agent=r.agent for update;
  select * into funding_row from atum_private.company_funding_reservations where id=r.reservation for update;
  select * into prior from atum_private.cloud_invocation_outcomes where invocation=p_invocation;
  if found then
    if prior.outcome<>p_outcome or prior.compute_seconds<>p_compute_seconds then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
    return jsonb_build_object('transactionId',i.transaction_id,'state',case prior.outcome when 'answered' then 'completed' else prior.outcome end);
  end if;
  select coalesce(jsonb_agg(jsonb_build_object('requestKey',c.request_key,'alias','default',
      'state',case when c.charged_micro_protons is null then 'uncertain' else 'known' end,
      'chargedMicroProtons',coalesce(c.charged_micro_protons,c.ceiling_micro_protons)) order by c.request_key),'[]'::jsonb)
    into receipt_rows from atum.cloud_admission_model_calls c
    where c.reservation=funding_row.cloud_admission_reservation;
  settlement:=atum.company_funding_settle_v2(funding_row.id,receipt_rows,p_compute_seconds,'complete:'||p_invocation::text);
  if settlement->>'state'<>'closed' then raise exception 'matrix_unavailable' using errcode='PT503';end if;
  tx:=coalesce(i.transaction_id,gen_random_uuid());
  update atum.matrix_invocations set state='completed',transaction_id=tx where fence=p_invocation;
  insert into atum_private.cloud_invocation_outcomes(invocation,outcome,compute_seconds)
    values(p_invocation,p_outcome,p_compute_seconds);
  state_value:=case p_outcome when 'answered' then 'settled' else p_outcome end;
  update atum_private.company_ai_runs set state=case when state='stopped' then 'stopped' else state_value end,
    updated_at=clock_timestamp() where task=p_task;
  return jsonb_build_object('transactionId',tx,'state',case p_outcome when 'answered' then 'completed' else p_outcome end);
end $$;

create function atum.company_ai_invocation(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare op text:=p_input->>'operation';a atum_private.company_ai_agents;l atum_private.company_ai_leases;
  r atum_private.company_ai_runs;q atum_private.cloud_agent_queue;i atum.matrix_invocations;
  x atum.matrix_executors;e atum_private.cloud_enrollments;policy atum_private.company_funding_policy;
  dispatch atum_private.cloud_dispatch_policy;model_policy atum_private.matrix_model_policy;
  model_row atum_private.matrix_model_catalog;funding jsonb;funding_row atum_private.company_funding_reservations;
  admission atum.cloud_admission_reservations;raw bytea;token text;token_digest text;
  invocation_id uuid;scope_value jsonb;complete_result jsonb;first_admission boolean;ceiling bigint;duration integer;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object' or p_input->>'schemaVersion'<>'1'
    or op not in ('claim','dispatch','complete','result') or not atum_private.json_uuid(p_input->'taskId')
    or (op in ('dispatch','complete','result') and not atum_private.json_uuid(p_input->'invocationId'))
    or (op in ('claim','dispatch') and (p_input->>'leaseToken' is null or length(p_input->>'leaseToken') not between 32 and 512))
    then raise exception 'matrix_invalid';end if;
  if op='claim' and not atum_private.json_keys_exact(p_input,array['schemaVersion','operation','taskId','leaseToken'])
    or op='dispatch' and not atum_private.json_keys_exact(p_input,array['schemaVersion','operation','taskId','leaseToken','invocationId'])
    or op='result' and not atum_private.json_keys_exact(p_input,array['schemaVersion','operation','taskId','invocationId'])
    or op='complete' and (not atum_private.json_keys_exact(p_input,array['schemaVersion','operation','taskId','invocationId','outcome','usage'])
      or p_input->>'outcome' not in ('answered','stopped','failed','uncertain')
      or not atum_private.json_keys_exact(p_input->'usage',array['computeSeconds'])
      or atum_private.json_int(p_input#>'{usage,computeSeconds}',0,86400) is null)
    then raise exception 'matrix_invalid';end if;
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest) then raise exception 'matrix_denied';end if;
  select run_row.* into r from atum_private.company_ai_runs run_row
    join atum_private.company_ai_agents ai on ai.company=run_row.company and ai.agent=run_row.agent
    join atum_private.cloud_enrollments ce on ce.executor=ai.executor and ce.controller=p_controller and ce.kind='company_ai'
    where run_row.task=(p_input->>'taskId')::uuid and ai.executor=p_executor for update of run_row;
  if not found then return jsonb_build_object('schemaVersion',1,'state','unknown');end if;
  if op='complete' then
    complete_result:=atum_private.company_ai_complete_0323(p_controller,p_executor,r.task,
      (p_input->>'invocationId')::uuid,p_input->>'outcome',(p_input#>>'{usage,computeSeconds}')::integer);
    return jsonb_build_object('schemaVersion',1,'state',complete_result->>'state','taskId',r.task,
      'invocationId',(p_input->>'invocationId')::uuid,'transactionId',(complete_result->>'transactionId')::uuid);
  end if;
  if op='result' then
    if r.invocation_fence is distinct from (p_input->>'invocationId')::uuid then return jsonb_build_object('schemaVersion',1,'state','unknown');end if;
    select * into i from atum.matrix_invocations where fence=r.invocation_fence;
    if i.state='completed' then
      select to_jsonb(outcome_row) into complete_result
        from atum_private.cloud_invocation_outcomes outcome_row where invocation=i.fence;
      return jsonb_build_object('schemaVersion',1,'state',case complete_result->>'outcome' when 'answered' then 'completed' else complete_result->>'outcome' end,
        'taskId',r.task,'invocationId',i.fence,'transactionId',i.transaction_id);
    end if;
    if i.state='claimed' then return jsonb_build_object('schemaVersion',1,'state','claimed','taskId',r.task,
      'invocationId',i.fence,'expiresAtMs',floor(extract(epoch from i.expires_at)*1000)::bigint);end if;
    return jsonb_build_object('schemaVersion',1,'state','unknown');
  end if;
  a:=atum_private.company_ai_executor_term(p_controller,p_credential_digest,p_executor,p_input->>'leaseToken');
  select * into l from atum_private.company_ai_leases where executor=p_executor for share;
  select * into q from atum_private.cloud_agent_queue where agent_principal=a.agent and seq=r.queue_seq for update;
  if q.state<>'taken' or q.taken_lease_generation<>l.generation
    or q.taken_lease_token_hash<>atum_private.lease_token_hash(l.token) then raise exception 'matrix_denied';end if;
  scope_value:=atum_private.company_ai_scope_current(r.task);
  if scope_value is null or scope_value->>'scopeDigest'<>r.publication_scope_digest then raise exception 'matrix_denied';end if;
  if op='claim' then
    if r.state='claimed' then
      select * into i from atum.matrix_invocations where fence=r.invocation_fence;
      return jsonb_build_object('schemaVersion',1,'state','claimed','taskId',r.task,'invocationId',i.fence,
        'expiresAtMs',floor(extract(epoch from i.expires_at)*1000)::bigint);
    end if;
    if r.state<>'queued' then return jsonb_build_object('schemaVersion',1,'state','unknown');end if;
    select * into x from atum.matrix_executors where id=p_executor for share;
    invocation_id:=gen_random_uuid();
    insert into atum.matrix_invocations(room,event,agent,owner,executor,request_hash,sender_device,
      agent_device,fence,state,expires_at,admission)
    values(q.room_id,q.event_id,r.agent,r.company,p_executor,r.verified_hash,q.sender_device,x.device,
      invocation_id,'claimed',clock_timestamp()+interval '30 minutes','automatic');
    update atum_private.company_ai_runs set state='claimed',invocation_fence=invocation_id,updated_at=clock_timestamp() where task=r.task;
    return jsonb_build_object('schemaVersion',1,'state','claimed','taskId',r.task,'invocationId',invocation_id,
      'expiresAtMs',floor(extract(epoch from (clock_timestamp()+interval '30 minutes'))*1000)::bigint);
  end if;
  invocation_id:=(p_input->>'invocationId')::uuid;
  if r.state='dispatched' then return jsonb_build_object('schemaVersion',1,'state','unknown');end if;
  if r.state<>'claimed' or r.invocation_fence<>invocation_id then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
  select * into policy from atum_private.company_funding_policy where company=r.company;
  select * into dispatch from atum_private.cloud_dispatch_policy where singleton and active;
  select * into model_policy from atum_private.matrix_model_policy where singleton and active;
  select * into model_row from atum_private.matrix_model_catalog where alias=model_policy.default_alias and active;
  if policy.company is null or dispatch.singleton is null or model_row.alias is null then raise exception 'matrix_unavailable' using errcode='PT503';end if;
  ceiling:=least(policy.task_limit,dispatch.model_ceiling_micro_protons);
  duration:=least(policy.compute_seconds,dispatch.compute_seconds);first_admission:=r.reservation is null;
  funding:=atum.company_funding_reserve_v2(r.task,ceiling,duration);
  if funding ? 'error' then return jsonb_build_object('_error',funding#>>'{error,code}');end if;
  select * into funding_row from atum_private.company_funding_reservations where id=(funding->>'reservationId')::uuid;
  select * into admission from atum.cloud_admission_reservations where id=funding_row.cloud_admission_reservation;
  raw:=extensions.gen_random_bytes(32);token:=atum_private.b64u(raw);
  token_digest:=encode(extensions.digest(convert_to(token,'utf8'),'sha256'),'hex');
  select * into e from atum_private.cloud_enrollments where executor=p_executor and controller=p_controller;
  update atum.matrix_invocations set state='dispatched',expires_at=least(expires_at,admission.expires_at)
    where fence=invocation_id returning * into i;
  insert into atum_private.cloud_model_grants(token_digest,owner,agent,enrollment,executor,controller,
    invocation,reservation,lease_token,aliases,ceiling_micro_protons,funding,expires_at,
    model_alias,model_choice,model_effort,model_policy_digest,model_context_tokens,
    model_output_tokens,model_max_turn_micro_protons,task_kind,company_funding_reservation,
    company_task,company_lease_token,company_lease_id)
  values(token_digest,r.company,r.agent,e.id,p_executor,p_controller,invocation_id,admission.id,null,
    jsonb_build_array('default'),ceiling,'company_wallet',least(i.expires_at,l.expires_at),
    'default',model_policy.default_alias,model_row.default_effort,model_policy.policy_digest,
    model_row.context_tokens,model_row.max_output_tokens,model_row.max_turn_micro_protons,
    'company_ai',funding_row.id,r.task,l.token,gen_random_uuid());
  update atum_private.company_ai_runs set state='dispatched',updated_at=clock_timestamp() where task=r.task;
  return jsonb_build_object('schemaVersion',1,'state','dispatched','taskKind','company_ai','taskId',r.task,
    'invocationId',invocation_id,'expiresAtMs',floor(extract(epoch from least(i.expires_at,l.expires_at))*1000)::bigint,
    'grantProfile','atum.company-ai/1','grant',jsonb_build_object('token',token,
      'expiresAtMs',floor(extract(epoch from least(i.expires_at,l.expires_at))*1000)::bigint,
      'aliases',jsonb_build_array('default'),'alias','default','model',model_policy.default_alias,
      'effort',model_row.default_effort,'policyDigest',model_policy.policy_digest,
      'contextBudget',model_row.context_tokens,'outputBudget',model_row.max_output_tokens,
      'maxTurnMicroProtons',model_row.max_turn_micro_protons,'ceilingMicroProtons',ceiling,
      'funding','company_wallet','tools','[]'::jsonb),
    'budget',jsonb_build_object('reservationId',funding_row.id,'funding','company_wallet',
      'ceilingMicroProtons',ceiling,'computeSeconds',duration,'firstAdmission',first_admission));
end $$;

create function atum.company_ai_context(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum_private.company_ai_agents;r atum_private.company_ai_runs;
  scope_value jsonb;evidence_value jsonb;coverage_state text;as_of_value timestamptz;
  valid_until timestamptz;grant_count integer;evidence_count integer;
begin
  if p_input is null or not atum_private.json_keys_exact(p_input,array['schemaVersion','taskId','leaseToken'])
    or p_input->>'schemaVersion'<>'1' or not atum_private.json_uuid(p_input->'taskId')
    or length(coalesce(p_input->>'leaseToken','')) not between 32 and 512 then raise exception 'matrix_invalid';end if;
  a:=atum_private.company_ai_executor_term(p_controller,p_credential_digest,p_executor,p_input->>'leaseToken');
  select * into r from atum_private.company_ai_runs where task=(p_input->>'taskId')::uuid
    and company=a.company and agent=a.agent for share;
  if not found or r.state<>'dispatched' then raise exception 'matrix_denied';end if;
  if exists(select 1 from atum_private.company_ai_task_source_grants g
      join atum_private.company_project_sources s on s.company=g.company and s.project=g.project and s.id=g.source
      where g.task=r.task and (g.channel<>r.channel or s.channel<>r.channel)) then
    raise exception 'matrix_denied' using detail='sibling_channel';end if;
  scope_value:=atum_private.company_ai_scope_current(r.task);
  if scope_value is null or scope_value->>'scopeDigest'<>r.publication_scope_digest then
    raise exception 'matrix_source_stale' using errcode='PT409';end if;
  select count(*),min(expires_at) into grant_count,valid_until
    from atum_private.company_ai_task_source_grants where task=r.task and revoked_at is null;
  valid_until:=coalesce(valid_until,clock_timestamp()+interval '5 minutes');
  with current_brief as (
    select bs.company,bs.project,bs.current_base_version
    from atum_private.company_project_brief_sets bs
    join atum_private.company_project_brief_versions bv on bv.company=bs.company and bv.project=bs.project
      and bv.version=bs.current_base_version
    where bs.company=r.company and bs.project=r.project and bv.authority_generation=r.authority_generation
      and bv.source_generation=r.source_generation
  ), safe_items as (
    select i.position,i.excerpt,i.citation,g.source_epoch,g.publication_generation,g.revision_digest,
      coalesce(i.cited_at,bv.as_of) observed_at
    from current_brief cb
    join atum_private.company_project_brief_versions bv on bv.company=cb.company and bv.project=cb.project
      and bv.version=cb.current_base_version
    join atum_private.company_project_brief_items i on i.company=cb.company and i.project=cb.project
      and i.base_version=cb.current_base_version
    join atum_private.company_ai_task_source_grants g on g.task=r.task and g.source=i.source
      and g.channel=r.channel and g.revoked_at is null and g.expires_at>clock_timestamp()
    where i.channel=r.channel
    order by i.position limit 40
  )
  select coalesce(jsonb_agg(jsonb_build_object('excerpt',excerpt,'citation',citation,
      'assertion','source','sourceEpoch',source_epoch,'publicationGeneration',publication_generation,
      'revisionDigest',revision_digest) order by position),'[]'::jsonb),min(observed_at),count(*)
    into evidence_value,as_of_value,evidence_count from safe_items;
  coverage_state:=case when evidence_count>0 then case when evidence_count<grant_count then 'partial' else 'live' end
    else 'empty' end;
  return jsonb_build_object('schemaVersion',1,'scope',scope_value-'roomId','evidence',evidence_value,
    'coverage',jsonb_build_object('state',coverage_state,'asOf',case when as_of_value is null then null
      else to_char(as_of_value at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS.MS"Z"') end,'gaps','[]'::jsonb),
    'validUntil',to_char(valid_until at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'));
end $$;

create function atum_private.company_ai_publish_withhold_0323(
  r atum_private.company_ai_runs,m atum_private.company_ai_outbox_commits,p_reason text
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  update atum_private.company_ai_outbox_commits set state='withheld',withhold_reason=p_reason,
    updated_at=clock_timestamp() where outbox=m.outbox and state='committed';
  return jsonb_build_object('schemaVersion',1,'verdict','withhold','taskId',r.task,'outboxId',m.outbox,
    'state','body_free_terminal','reason',p_reason,'retry','none');
end $$;

create function atum.company_ai_publish_check(
  p_task uuid,p_outbox uuid,p_scope_digest text,p_correction_revision bigint
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.company_ai_runs;m atum_private.company_ai_outbox_commits;
  ob atum_private.cloud_agent_outbox;scope_value jsonb;reason_value text;
begin
  if p_task is null or p_outbox is null or p_scope_digest !~ '^[a-f0-9]{64}$'
    or p_correction_revision is null or p_correction_revision not between 0 and 9007199254740991 then raise exception 'matrix_invalid';end if;
  select * into r from atum_private.company_ai_runs where task=p_task for update;
  select * into m from atum_private.company_ai_outbox_commits where task=p_task and outbox=p_outbox for update;
  select * into ob from atum_private.cloud_agent_outbox where outbox_id=p_outbox and agent_principal=r.agent for share;
  if r.task is null or m.outbox is null or ob.outbox_id is null then raise exception 'matrix_not_found';end if;
  if m.state='withheld' then
    return jsonb_build_object('schemaVersion',1,'verdict','withhold','taskId',r.task,'outboxId',m.outbox,
      'state','body_free_terminal','reason',m.withhold_reason,'retry','none');end if;
  if p_correction_revision<>r.correction_revision or p_correction_revision<>m.correction_revision then
    return atum_private.company_ai_publish_withhold_0323(r,m,'correction_changed');end if;
  if p_scope_digest<>r.publication_scope_digest or p_scope_digest<>m.scope_digest then
    return atum_private.company_ai_publish_withhold_0323(r,m,'scope_mismatch');end if;
  if r.stopped_at is not null or r.state='stopped' then
    return atum_private.company_ai_publish_withhold_0323(r,m,'stopped');end if;
  if exists(select 1 from atum_private.company_ai_task_source_grants g
      join atum_private.company_project_sources s on s.company=g.company and s.project=g.project and s.id=g.source
      where g.task=r.task and (g.channel<>r.channel or s.channel<>r.channel)) then
    return atum_private.company_ai_publish_withhold_0323(r,m,'scope_mismatch');end if;
  if exists(select 1 from atum_private.company_ai_task_source_grants g
      left join atum_private.company_project_sources s on s.company=g.company and s.project=g.project and s.id=g.source
      where g.task=r.task and (g.revoked_at is not null or g.expires_at<=clock_timestamp()
        or s.id is null or s.state<>'active' or s.generation<>g.source_epoch)) then
    return atum_private.company_ai_publish_withhold_0323(r,m,'source_stale');end if;
  scope_value:=atum_private.company_ai_scope_current(r.task);
  if scope_value is null then return atum_private.company_ai_publish_withhold_0323(r,m,'authority_changed');end if;
  if scope_value->>'scopeDigest'<>p_scope_digest then
    return atum_private.company_ai_publish_withhold_0323(r,m,'scope_mismatch');end if;
  return jsonb_build_object('schemaVersion',1,'verdict','publish','taskId',r.task,'outboxId',m.outbox,
    'roomId',scope_value->>'roomId','threadRootEventId',r.thread_root,'triggerEventId',r.trigger_event,
    'transactionId',m.publish_transaction);
end $$;

create function atum.company_ai_agent(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare op text:=p_input->>'operation';a atum_private.company_ai_agents;l atum_private.company_ai_leases;
  q atum_private.cloud_agent_queue;r atum_private.company_ai_runs;h atum_private.cloud_agent_home;
  ob atum_private.cloud_agent_outbox;meta atum_private.company_ai_outbox_commits;
  invocation atum.matrix_invocations;lease_hash text;stale_value jsonb;stale_item_value jsonb;
  home_generation bigint;funding_row atum_private.company_funding_reservations;
  hold_row ledger.holds;cloud_row atum.cloud_admission_reservations;
  release_charge bigint;release_released bigint;
  complete_result jsonb;tx uuid;outbox_value jsonb;status_value text;scope_value jsonb;
  verdict jsonb;rows_value jsonb;now_at timestamptz:=clock_timestamp();
begin
  if p_input is null or jsonb_typeof(p_input)<>'object' or p_input->>'schemaVersion'<>'1'
    or op not in ('take','receipt','dispatched','release','commit','abandon','outbox','published','home','learn','recover')
    then raise exception 'matrix_invalid';end if;
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest) then raise exception 'matrix_denied';end if;
  select ai.* into a from atum_private.company_ai_agents ai
    join atum_private.cloud_enrollments e on e.executor=ai.executor and e.controller=p_controller and e.kind='company_ai'
    where ai.executor=p_executor;
  if not found then raise exception 'matrix_denied';end if;
  if op='home' then
    if not atum_private.json_keys_exact(p_input,array['schemaVersion','operation']) then raise exception 'matrix_invalid';end if;
    select * into h from atum_private.cloud_agent_home where owner_principal=a.company and agent_principal=a.agent;
    if not found then return jsonb_build_object('schemaVersion',1,'generation',0,'manifestKey',null,
      'manifestSha256',null,'committedAtMs',null);end if;
    return jsonb_build_object('schemaVersion',1,'generation',h.generation,'manifestKey',h.manifest_key,
      'manifestSha256',h.manifest_sha256,'sizeBytes',h.size_bytes,'imageDigest',h.image_digest,
      'configDigest',h.config_digest,'quiesced',h.quiesced,'parentGeneration',h.parent_generation,
      'committedAtMs',floor(extract(epoch from h.committed_at)*1000)::bigint);
  end if;
  if op='receipt' then
    if not atum_private.json_keys_exact(p_input,array['schemaVersion','operation','seq','originReceiptEvent'])
      or atum_private.json_int(p_input->'seq',1,9007199254740991) is null
      or p_input->>'originReceiptEvent' !~ '^\$[!-~]+$' then raise exception 'matrix_invalid';end if;
    select * into q from atum_private.cloud_agent_queue where agent_principal=a.agent
      and seq=(p_input->>'seq')::bigint for update;
    if not found then raise exception 'matrix_not_found';end if;
    if q.origin_receipt_event is not null and q.origin_receipt_event<>p_input->>'originReceiptEvent' then
      raise exception 'matrix_request_conflict' using errcode='PT409';end if;
    update atum_private.cloud_agent_queue set origin_receipt_event=p_input->>'originReceiptEvent'
      where agent_principal=a.agent and seq=q.seq;
    return jsonb_build_object('schemaVersion',1,'ok',true);
  end if;
  if op='published' then
    if not atum_private.json_keys_exact(p_input,array['schemaVersion','operation','taskId','outboxId','publishedEvent','scopeDigest','correctionRevision'])
      or not atum_private.json_uuid(p_input->'taskId') or not atum_private.json_uuid(p_input->'outboxId')
      or p_input->>'publishedEvent' !~ '^\$[!-~]+$' or p_input->>'scopeDigest' !~ '^[a-f0-9]{64}$'
      or atum_private.json_int(p_input->'correctionRevision',0,9007199254740991) is null then raise exception 'matrix_invalid';end if;
    verdict:=atum.company_ai_publish_check((p_input->>'taskId')::uuid,(p_input->>'outboxId')::uuid,
      p_input->>'scopeDigest',(p_input->>'correctionRevision')::bigint);
    if verdict->>'verdict'<>'publish' then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
    select * into ob from atum_private.cloud_agent_outbox where outbox_id=(p_input->>'outboxId')::uuid
      and agent_principal=a.agent for update;
    if ob.state='published' then
      if ob.published_event<>p_input->>'publishedEvent' then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
      return jsonb_build_object('schemaVersion',1,'ok',true);
    end if;
    update atum_private.cloud_agent_outbox set state='published',published_event=p_input->>'publishedEvent',
      published_at=now_at where outbox_id=ob.outbox_id;
    update atum_private.company_ai_outbox_commits set state='published',updated_at=now_at where outbox=ob.outbox_id;
    update atum.matrix_invocations set published_event=p_input->>'publishedEvent' where fence=ob.invocation_id
      and state='completed' and published_event is null;
    update atum_private.company_ai_runs set state=case when state='settled' then 'published' else state end,
      updated_at=now_at where task=(p_input->>'taskId')::uuid;
    return jsonb_build_object('schemaVersion',1,'ok',true);
  end if;
  if op='take' then
    if not atum_private.json_keys_exact(p_input,array['schemaVersion','operation','leaseToken'])
      or length(coalesce(p_input->>'leaseToken','')) not between 32 and 512 then raise exception 'matrix_invalid';end if;
    a:=atum_private.company_ai_executor_term(p_controller,p_credential_digest,p_executor,p_input->>'leaseToken');
    select * into l from atum_private.company_ai_leases where executor=p_executor for share;
    lease_hash:=atum_private.lease_token_hash(l.token);
    select coalesce(jsonb_agg(q2.seq order by q2.seq),'[]'::jsonb),
      coalesce(jsonb_agg(jsonb_build_object('seq',q2.seq,'taskId',r2.task,'state',r2.state,
        'dispatched',q2.dispatched,'hold',coalesce(lh.state='open',false),
        'invocationId',r2.invocation_fence) order by q2.seq),'[]'::jsonb)
      into stale_value,stale_item_value
      from atum_private.cloud_agent_queue q2 join atum_private.company_ai_runs r2
        on r2.agent=q2.agent_principal and r2.queue_seq=q2.seq
      left join atum_private.company_funding_reservations f2 on f2.task=r2.task
      left join ledger.holds lh on lh.id=f2.hold
      where q2.agent_principal=a.agent and q2.state='taken'
        and (q2.taken_lease_generation<>l.generation or q2.taken_lease_token_hash<>lease_hash);
    select * into q from atum_private.cloud_agent_queue where agent_principal=a.agent and state='taken'
      and taken_lease_generation=l.generation and taken_lease_token_hash=lease_hash order by seq limit 1 for update;
    if not found then
      select q2.* into q from atum_private.cloud_agent_queue q2 join atum_private.company_ai_runs r2
        on r2.agent=q2.agent_principal and r2.queue_seq=q2.seq and r2.state='queued'
        where q2.agent_principal=a.agent and q2.state='queued' order by q2.seq limit 1 for update of q2;
      if found then update atum_private.cloud_agent_queue set state='taken',taken_lease_generation=l.generation,
        taken_lease_token_hash=lease_hash,taken_at=now_at where agent_principal=a.agent and seq=q.seq returning * into q;end if;
    end if;
    if q.seq is null then return jsonb_build_object('schemaVersion',1,'item',null,
      'stale',stale_value,'staleItems',stale_item_value);end if;
    select * into r from atum_private.company_ai_runs where agent=a.agent and queue_seq=q.seq;
    return jsonb_build_object('schemaVersion',1,'item',jsonb_build_object('seq',q.seq,'taskId',r.task,
      'source','matrix','enqueuedAtMs',floor(extract(epoch from q.enqueued_at)*1000)::bigint,
      'takenLeaseGeneration',q.taken_lease_generation,'triggerEventId',r.trigger_event,
      'threadRootEventId',r.thread_root,'requestHash',q.request_hash),'stale',stale_value,
      'staleItems',stale_item_value);
  end if;
  -- A new lease holder recovers an undispatched row left by a crashed holder.
  -- Adopt rebinds the row in place so claim/dispatch replay on the same task.
  -- Release is terminal and refunds an unspent hold exactly once; a dispatched
  -- row keeps the existing uncertain settlement and is refused here.
  if op='recover' then
    if not atum_private.json_keys_exact(p_input,array['schemaVersion','operation','leaseToken','seq','taskId','action'])
      or atum_private.json_int(p_input->'seq',1,9007199254740991) is null
      or not atum_private.json_uuid(p_input->'taskId')
      or p_input->>'action' not in ('adopt','release')
      or length(coalesce(p_input->>'leaseToken','')) not between 32 and 512 then raise exception 'matrix_invalid';end if;
    a:=atum_private.company_ai_executor_term(p_controller,p_credential_digest,p_executor,p_input->>'leaseToken');
    select * into l from atum_private.company_ai_leases where executor=p_executor for share;
    lease_hash:=atum_private.lease_token_hash(l.token);
    select * into q from atum_private.cloud_agent_queue where agent_principal=a.agent
      and seq=(p_input->>'seq')::bigint for update;
    if q.seq is null then raise exception 'matrix_not_found';end if;
    select * into r from atum_private.company_ai_runs where agent=a.agent and queue_seq=q.seq for update;
    if r.task is null or r.task<>(p_input->>'taskId')::uuid then raise exception 'matrix_not_found';end if;
    if p_input->>'action'='adopt' and q.state='taken'
      and q.taken_lease_generation=l.generation and q.taken_lease_token_hash=lease_hash then
      select * into funding_row from atum_private.company_funding_reservations where task=r.task;
      select * into hold_row from ledger.holds where id=funding_row.hold;
      return jsonb_build_object('schemaVersion',1,'ok',true,'action','adopt','seq',q.seq,
        'taskId',r.task,'state',r.state,'dispatched',q.dispatched,
        'hold',coalesce(hold_row.state='open',false),'invocationId',r.invocation_fence);
    end if;
    if p_input->>'action'='release' and q.state='dropped' and q.terminal_reason='released' then
      select * into funding_row from atum_private.company_funding_reservations where task=r.task;
      release_charge:=coalesce(funding_row.charged,0);
      release_released:=case when funding_row.id is null then 0 else funding_row.ceiling-release_charge end;
      return jsonb_build_object('schemaVersion',1,'ok',true,'action','release','seq',q.seq,
        'taskId',r.task,'state','cancelled','chargedMicroProtons',release_charge,
        'releasedMicroProtons',release_released);
    end if;
    if q.state<>'taken'
      or (q.taken_lease_generation=l.generation and q.taken_lease_token_hash=lease_hash) then
      raise exception 'matrix_request_conflict' using errcode='PT409';end if;
    if p_input->>'action'='adopt' then
      if r.state not in ('queued','claimed','dispatched') then
        raise exception 'matrix_request_conflict' using errcode='PT409';end if;
      update atum_private.cloud_agent_queue set taken_lease_generation=l.generation,
        taken_lease_token_hash=lease_hash,taken_at=now_at
        where agent_principal=a.agent and seq=q.seq returning * into q;
      select * into funding_row from atum_private.company_funding_reservations where task=r.task;
      select * into hold_row from ledger.holds where id=funding_row.hold;
      return jsonb_build_object('schemaVersion',1,'ok',true,'action','adopt','seq',q.seq,
        'taskId',r.task,'state',r.state,'dispatched',q.dispatched,
        'hold',coalesce(hold_row.state='open',false),'invocationId',r.invocation_fence);
    end if;
    if q.dispatched or r.state='dispatched'
      or exists(select 1 from atum_private.cloud_model_grants g where g.company_task=r.task) then
      raise exception 'matrix_request_conflict' using errcode='PT409';end if;
    if r.state not in ('queued','claimed') then
      raise exception 'matrix_request_conflict' using errcode='PT409';end if;
    select * into funding_row from atum_private.company_funding_reservations where task=r.task for update;
    release_released:=0;
    if funding_row.id is not null then
      select * into hold_row from ledger.holds where id=funding_row.hold for update;
      if hold_row.id is null or hold_row.state<>'open' or coalesce(funding_row.charged,0)<>0
        or exists(select 1 from atum.cloud_admission_model_calls c
          where c.reservation=funding_row.cloud_admission_reservation) then
        raise exception 'matrix_request_conflict' using errcode='PT409';end if;
      select * into cloud_row from atum.cloud_admission_reservations
        where id=funding_row.cloud_admission_reservation for update;
      if cloud_row.id is null or cloud_row.state<>'open' then
        raise exception 'matrix_request_conflict' using errcode='PT409';end if;
      perform atum_private.company_funding_close_0323(cloud_row,'released:'||r.task::text,
        ledger._fingerprint(jsonb_build_array('company-ai-release',r.task)),0,0);
      release_released:=funding_row.ceiling;
    end if;
    update atum.matrix_invocations set state='completed',
      transaction_id=coalesce(transaction_id,gen_random_uuid())
      where fence=r.invocation_fence and state='claimed';
    update atum_private.company_ai_runs set state='cancelled',updated_at=now_at where task=r.task;
    update atum_private.cloud_agent_queue set state='dropped',terminal_reason='released',
      taken_lease_generation=null,taken_lease_token_hash=null,taken_at=null
      where agent_principal=a.agent and seq=q.seq;
    return jsonb_build_object('schemaVersion',1,'ok',true,'action','release','seq',q.seq,
      'taskId',r.task,'state','cancelled','chargedMicroProtons',0,
      'releasedMicroProtons',release_released);
  end if;
  if op in ('dispatched','release','commit','abandon','outbox','learn') then
    if length(coalesce(p_input->>'leaseToken','')) not between 32 and 512 then raise exception 'matrix_invalid';end if;
    a:=atum_private.company_ai_executor_term(p_controller,p_credential_digest,p_executor,p_input->>'leaseToken');
    select * into l from atum_private.company_ai_leases where executor=p_executor for share;
    lease_hash:=atum_private.lease_token_hash(l.token);
  end if;
  if op='outbox' then
    if not atum_private.json_keys_exact(p_input,array['schemaVersion','operation','leaseToken']) then raise exception 'matrix_invalid';end if;
    select coalesce(jsonb_agg(jsonb_build_object('taskId',m.task,'outboxId',o.outbox_id,'kind',o.kind,
      'bodySha256',o.body_sha256,'bodyKey',o.body_key,'transactionId',o.transaction_id,
      'queueSeq',o.queue_seq,'invocationId',o.invocation_id,
      'createdAtMs',floor(extract(epoch from o.created_at)*1000)::bigint) order by o.created_at,o.outbox_id),'[]'::jsonb)
      into rows_value from atum_private.cloud_agent_outbox o
      join atum_private.company_ai_outbox_commits m on m.outbox=o.outbox_id and m.state='committed'
      where o.agent_principal=a.agent and o.state='committed';
    return jsonb_build_object('schemaVersion',1,'rows',rows_value);
  end if;
  if op='learn' then
    if not atum_private.json_keys_exact(p_input,array['schemaVersion','operation','taskId','leaseToken','leaseGeneration','expectedGeneration','home'])
      or not atum_private.json_uuid(p_input->'taskId') or atum_private.json_int(p_input->'leaseGeneration',1,9007199254740991) is null
      or atum_private.json_int(p_input->'expectedGeneration',0,9007199254740991) is null
      or l.generation<>(p_input->>'leaseGeneration')::bigint
      or not atum_private.cloud_agent_home_ref_valid(p_input->'home',a.company,a.agent,(p_input->>'expectedGeneration')::bigint+1)
      then raise exception 'matrix_invalid';end if;
    select * into h from atum_private.cloud_agent_home where agent_principal=a.agent for update;
    if coalesce(h.generation,0)<>(p_input->>'expectedGeneration')::bigint then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
    home_generation:=atum_private.cloud_agent_home_write(a.company,a.agent,p_input->'home',l.generation,null);
    return jsonb_build_object('schemaVersion',1,'homeGeneration',home_generation);
  end if;
  if atum_private.json_int(p_input->'seq',1,9007199254740991) is null then raise exception 'matrix_invalid';end if;
  select * into q from atum_private.cloud_agent_queue where agent_principal=a.agent and seq=(p_input->>'seq')::bigint for update;
  select * into r from atum_private.company_ai_runs where agent=a.agent and queue_seq=q.seq for update;
  if q.seq is null or r.task is null or q.taken_lease_generation<>l.generation
    or q.taken_lease_token_hash<>lease_hash then raise exception 'matrix_denied';end if;
  if op in ('commit','abandon') then
    outbox_value:=p_input->'outbox';
    if jsonb_typeof(outbox_value)<>'object' or not atum_private.json_uuid(outbox_value->'outboxId')
      or outbox_value->>'bodySha256' !~ '^[a-f0-9]{64}$'
      or outbox_value->>'bodyKey'<>'v1/'||a.company::text||'/'||a.agent::text||'/outbox/'||(outbox_value->>'outboxId')
      then raise exception 'matrix_invalid';end if;
    select * into ob from atum_private.cloud_agent_outbox where outbox_id=(outbox_value->>'outboxId')::uuid for update;
    if found then
      if ob.agent_principal<>a.agent or ob.queue_seq<>q.seq or ob.body_sha256<>outbox_value->>'bodySha256'
        or ob.body_key<>outbox_value->>'bodyKey' then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
      if op='commit' then return jsonb_build_object('schemaVersion',1,'transactionId',ob.transaction_id,
        'homeGeneration',coalesce(ob.home_generation,0),'outboxId',ob.outbox_id);end if;
      return jsonb_build_object('schemaVersion',1,'transactionId',ob.transaction_id,
        'state',case when q.dispatched then 'done' else 'dropped' end,'outcome','uncertain');
    end if;
  end if;
  if q.state<>'taken' then raise exception 'matrix_denied';end if;
  if op='dispatched' then
    if not atum_private.json_keys_exact(p_input,array['schemaVersion','operation','seq','leaseToken','taskId','invocationId'])
      or not atum_private.json_uuid(p_input->'taskId') or not atum_private.json_uuid(p_input->'invocationId')
      or r.task<>(p_input->>'taskId')::uuid or r.invocation_fence<>(p_input->>'invocationId')::uuid
      or r.state<>'dispatched' then raise exception 'matrix_invalid';end if;
    if q.dispatched and q.invocation_id<>(p_input->>'invocationId')::uuid then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
    update atum_private.cloud_agent_queue set dispatched=true,invocation_id=(p_input->>'invocationId')::uuid
      where agent_principal=a.agent and seq=q.seq;
    return jsonb_build_object('schemaVersion',1,'ok',true);
  end if;
  if op='release' then
    if not atum_private.json_keys_exact(p_input,array['schemaVersion','operation','seq','leaseToken','taskId'])
      or not atum_private.json_uuid(p_input->'taskId') or r.task<>(p_input->>'taskId')::uuid or q.dispatched
      then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
    update atum_private.cloud_agent_queue set state='queued',taken_lease_generation=null,
      taken_lease_token_hash=null,taken_at=null where agent_principal=a.agent and seq=q.seq;
    return jsonb_build_object('schemaVersion',1,'ok',true);
  end if;
  if op not in ('commit','abandon') then raise exception 'matrix_invalid';end if;
  if op='commit' then
    if not atum_private.json_keys_exact(p_input,array['schemaVersion','operation','seq','leaseToken','leaseGeneration','taskId','invocationId','outcome','usage','expectedGeneration','outbox'],array['home'])
      or outbox_value->>'kind' is distinct from (case when p_input->>'outcome'='answered' then 'answer' else 'status' end)
      or not atum_private.json_uuid(p_input->'taskId') or not atum_private.json_uuid(p_input->'invocationId')
      or r.task<>(p_input->>'taskId')::uuid or r.invocation_fence<>(p_input->>'invocationId')::uuid
      or p_input->>'outcome' not in ('answered','stopped','failed','uncertain')
      or not atum_private.json_keys_exact(p_input->'usage',array['computeSeconds'])
      or atum_private.json_int(p_input#>'{usage,computeSeconds}',0,86400) is null
      or atum_private.json_int(p_input->'leaseGeneration',1,9007199254740991)<>l.generation
      or atum_private.json_int(p_input->'expectedGeneration',0,9007199254740991) is null
      or not q.dispatched then raise exception 'matrix_invalid';end if;
    if p_input->>'outcome'='answered' then
      scope_value:=atum_private.company_ai_scope_current(r.task);
      if r.stopped_at is not null or scope_value is null or scope_value->>'scopeDigest'<>r.publication_scope_digest
        then raise exception 'matrix_denied';end if;
    end if;
    select * into h from atum_private.cloud_agent_home where agent_principal=a.agent for update;
    if coalesce(h.generation,0)<>(p_input->>'expectedGeneration')::bigint then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
    if p_input ? 'home' and not atum_private.cloud_agent_home_ref_valid(p_input->'home',a.company,a.agent,
        (p_input->>'expectedGeneration')::bigint+1) then raise exception 'matrix_invalid';end if;
    complete_result:=atum_private.company_ai_complete_0323(p_controller,p_executor,r.task,r.invocation_fence,
      p_input->>'outcome',(p_input#>>'{usage,computeSeconds}')::integer);tx:=(complete_result->>'transactionId')::uuid;
    home_generation:=case when p_input ? 'home' then atum_private.cloud_agent_home_write(
      a.company,a.agent,p_input->'home',l.generation,r.invocation_fence) else coalesce(h.generation,0) end;
    status_value:=case p_input->>'outcome' when 'stopped' then 'stopped' when 'failed' then 'failed'
      when 'uncertain' then 'couldnt_confirm' end;
  else
    if not atum_private.json_keys_exact(p_input,array['schemaVersion','operation','seq','leaseToken','leaseGeneration','taskId','reason','outbox'])
      or not atum_private.json_uuid(p_input->'taskId') or r.task<>(p_input->>'taskId')::uuid
      or p_input->>'reason' not in ('stale','unfunded','stopped','unsupported','failed')
      or outbox_value->>'kind'<>'status' or atum_private.json_int(p_input->'leaseGeneration',1,9007199254740991)<>l.generation
      then raise exception 'matrix_invalid';end if;
    if q.dispatched then
      complete_result:=atum_private.company_ai_complete_0323(p_controller,p_executor,r.task,r.invocation_fence,'uncertain',0);
      tx:=(complete_result->>'transactionId')::uuid;home_generation:=coalesce((select generation from atum_private.cloud_agent_home where agent_principal=a.agent),0);
      update atum_private.company_ai_runs set state=case when state='stopped' then state else 'uncertain' end,updated_at=now_at where task=r.task;
    else
      tx:=gen_random_uuid();home_generation:=coalesce((select generation from atum_private.cloud_agent_home where agent_principal=a.agent),0);
      update atum.matrix_invocations set state='completed',transaction_id=coalesce(transaction_id,tx)
        where fence=r.invocation_fence and state='claimed';
      update atum_private.company_ai_runs set state='cancelled',updated_at=now_at where task=r.task;
    end if;
    status_value:=case p_input->>'reason' when 'unfunded' then 'unfunded' when 'stopped' then 'stopped'
      when 'unsupported' then 'attachment_unsupported' when 'stale' then 'couldnt_confirm' else 'failed' end;
  end if;
  insert into atum_private.cloud_agent_outbox(outbox_id,owner_principal,agent_principal,queue_seq,
    invocation_id,kind,status_code,body_sha256,body_key,transaction_id,home_generation,
    lease_generation,room_id,event_id,state,created_at)
  values((outbox_value->>'outboxId')::uuid,a.company,a.agent,q.seq,r.invocation_fence,
    outbox_value->>'kind',status_value,outbox_value->>'bodySha256',outbox_value->>'bodyKey',tx,
    home_generation,l.generation,q.room_id,q.event_id,'committed',now_at) returning * into ob;
  insert into atum_private.company_ai_outbox_commits(task,outbox,scope_digest,correction_revision)
    values(r.task,ob.outbox_id,r.publication_scope_digest,r.correction_revision);
  update atum_private.cloud_agent_queue set state=case when q.dispatched then 'done' else 'dropped' end,
    terminal_reason=case when op='commit' then p_input->>'outcome' else p_input->>'reason' end
    where agent_principal=a.agent and seq=q.seq;
  if op='commit' then return jsonb_build_object('schemaVersion',1,'transactionId',tx,
    'homeGeneration',home_generation,'outboxId',ob.outbox_id);end if;
  return jsonb_build_object('schemaVersion',1,'transactionId',tx,
    'state',case when q.dispatched then 'done' else 'dropped' end,'outcome','uncertain');
end $$;

-- Company AI's single off switch is an immediate execution fence. Unstarted
-- queue items are cancelled, in-flight grants stop before another paid call,
-- and committed but unsent bodies become no-retry terminal metadata.
create function atum_private.company_ai_execution_fence_0323() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if new.enabled and new.assignment_epoch=old.assignment_epoch then return new;end if;
  update atum_private.cloud_model_grants set stopped_at=coalesce(stopped_at,clock_timestamp())
    where company_task in (select task from atum_private.company_ai_runs where company=new.company);
  update atum_private.cloud_agent_queue q set state='dropped',terminal_reason='stopped'
    from atum_private.company_ai_runs r where r.company=new.company and r.agent=q.agent_principal
      and r.queue_seq=q.seq and r.state in ('queued','claimed') and q.state in ('queued','taken');
  update atum_private.company_ai_runs set
    state=case when state in ('queued','claimed') then 'cancelled'
      when state in ('dispatched','settled') then 'stopped' else state end,
    stopped_at=case when state in ('queued','claimed','dispatched','settled') then coalesce(stopped_at,clock_timestamp()) else stopped_at end,
    updated_at=clock_timestamp() where company=new.company and state in ('queued','claimed','dispatched','settled');
  update atum_private.company_ai_outbox_commits m set state='withheld',withhold_reason='authority_changed',updated_at=clock_timestamp()
    from atum_private.company_ai_runs r where r.company=new.company and r.task=m.task and m.state='committed';
  return new;
end $$;
create trigger company_ai_execution_fence_0323
after update of enabled,assignment_epoch on atum_private.company_ai_agents
for each row when (new.enabled is distinct from old.enabled or new.assignment_epoch is distinct from old.assignment_epoch)
execute function atum_private.company_ai_execution_fence_0323();

revoke all on function atum_private.company_ai_funding_policy_ensure(),
  atum_private.company_funding_policy_defaults_0323(),
  atum_private.company_funding_reservation_defaults_0323(),
  atum_private.company_ai_scope_current(uuid),
  atum_private.company_ai_executor_term(uuid,text,uuid,text),
  atum_private.company_funding_projection_v2(atum_private.company_funding_reservations,text),
  atum_private.company_funding_authority_current(atum_private.company_funding_reservations),
  atum_private.company_funding_close_0323(atum.cloud_admission_reservations,text,text,bigint,integer),
  atum_private.cloud_admission_close(atum.cloud_admission_reservations,text,text,bigint,integer),
  atum_private.company_ai_complete_0323(uuid,uuid,uuid,uuid,text,integer),
  atum_private.company_ai_publish_withhold_0323(atum_private.company_ai_runs,atum_private.company_ai_outbox_commits,text),
  atum_private.company_ai_execution_fence_0323(),
  atum_private.cloud_admission_close_pre_0323(atum.cloud_admission_reservations,text,text,bigint,integer),
  atum_private.cloud_admission_model_reserve_pre_0323(uuid,text,text,bigint),
  atum_private.cloud_admission_settle_pre_0323(uuid,text,jsonb,integer),
  atum_private.cloud_model_grant_check_pre_0323(text,uuid,text)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function atum.company_ai_intake(uuid,text,jsonb,jsonb),
  atum.company_ai_stop(uuid,uuid,uuid,jsonb),
  atum.company_ai_agent(uuid,text,uuid,jsonb),
  atum.company_ai_invocation(uuid,text,uuid,jsonb),
  atum.company_ai_context(uuid,text,uuid,jsonb),
  atum.company_ai_publish_check(uuid,uuid,text,bigint),
  atum.company_funding_reserve_v2(uuid,bigint,integer),
  atum.company_funding_check_v2(uuid),
  atum.company_funding_settle_v2(uuid,jsonb,integer,text),
  atum.cloud_admission_model_reserve(uuid,text,text,bigint),
  atum.cloud_admission_settle(uuid,text,jsonb,integer),
  atum.cloud_model_grant_check(text,uuid,text)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.company_ai_intake(uuid,text,jsonb,jsonb),
  atum.company_ai_stop(uuid,uuid,uuid,jsonb),
  atum.company_ai_agent(uuid,text,uuid,jsonb),
  atum.company_ai_invocation(uuid,text,uuid,jsonb),
  atum.company_ai_context(uuid,text,uuid,jsonb),
  atum.company_ai_publish_check(uuid,uuid,text,bigint),
  atum.company_funding_reserve_v2(uuid,bigint,integer),
  atum.company_funding_check_v2(uuid),
  atum.company_funding_settle_v2(uuid,jsonb,integer,text)
  to service_role;
grant execute on function atum.cloud_admission_model_reserve(uuid,text,text,bigint),
  atum.cloud_admission_settle(uuid,text,jsonb,integer) to service_role,ledger_service;
grant execute on function atum.cloud_model_grant_check(text,uuid,text) to ledger_service;

commit;
