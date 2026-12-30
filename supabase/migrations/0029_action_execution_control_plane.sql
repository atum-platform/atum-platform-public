-- P1 durable generic action truth. This extends specialist_turn_jobs through
-- immutable source_job_id bindings; it deliberately creates no second turn or
-- desktop job ledger. Runtime roles mutate state only through fenced definer
-- functions added here and in 0030.

alter table atum.specialist_turn_jobs
  add constraint specialist_turn_jobs_id_app_id_key unique (id, app_id);

-- Reviewed app-version policy is the only executor selector. Action producers
-- describe work; they cannot choose whether Atum dispatches it to the provider
-- or to the owner's paired device.
create table atum.app_version_action_capabilities (
  id uuid primary key default gen_random_uuid(),
  app_version_id uuid not null,
  app_id uuid not null,
  action_kind text not null check (action_kind ~ '^[a-z][a-z0-9]*(\.[a-z][a-z0-9]*)+$' and char_length(action_kind) <= 100),
  action_domain text not null check (action_domain in ('self','platform','outbound','machine')),
  executor_kind text not null check (executor_kind in ('provider','device')),
  policy_expires_at timestamptz not null,
  created_at timestamptz not null default now(),
  unique (app_version_id, action_kind),
  constraint app_version_action_capability_version_fk foreign key (app_version_id, app_id)
    references atum.app_versions (id, app_id) on delete restrict,
  check (policy_expires_at > created_at)
);

create table atum.action_proposals (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users (id) on delete cascade,
  app_id uuid not null references atum.apps (id) on delete restrict,
  app_version_id uuid not null,
  identity_installation_id uuid not null,
  identity_subject_id uuid not null,
  source_job_id uuid not null references atum.specialist_turn_jobs (id) on delete restrict,
  source_message_id uuid not null references atum.messages (id) on delete restrict,
  conversation_id uuid not null references atum.conversations (id) on delete cascade,
  parent_proposal_id uuid references atum.action_proposals (id) on delete restrict,
  retry_generation integer not null default 0 check (retry_generation between 0 and 10),
  action_id text not null check (char_length(trim(action_id)) between 1 and 200),
  kind text not null check (kind ~ '^[a-z][a-z0-9]*(\.[a-z][a-z0-9]*)+$' and char_length(kind) <= 100),
  summary text not null check (char_length(trim(summary)) between 1 and 200),
  details jsonb not null default '[]'::jsonb
    check (jsonb_typeof(details) = 'array' and jsonb_array_length(details) <= 6 and pg_column_size(details) <= 4096),
  params jsonb not null check (jsonb_typeof(params) = 'object' and pg_column_size(params) <= 32768),
  risk_domain text not null check (risk_domain in ('self', 'platform', 'outbound', 'machine')),
  reversible boolean not null,
  cancellable boolean not null,
  request_fingerprint text not null
    check (request_fingerprint = lower(request_fingerprint) and request_fingerprint ~ '^[0-9a-f]{64}$'),
  approved_at timestamptz,
  approved_scope jsonb,
  scope_fingerprint text check (scope_fingerprint is null or scope_fingerprint ~ '^[0-9a-f]{64}$'),
  executor_kind text check (executor_kind is null or executor_kind in ('provider','device')),
  policy_expires_at timestamptz,
  locale text not null default 'vi-VN' check (char_length(locale) between 2 and 35),
  bounded_turn_context jsonb not null default '[]'::jsonb
    check (jsonb_typeof(bounded_turn_context) = 'array' and jsonb_array_length(bounded_turn_context) <= 20 and pg_column_size(bounded_turn_context) <= 32768),
  owner_memory jsonb not null default '[]'::jsonb
    check (jsonb_typeof(owner_memory) = 'array' and jsonb_array_length(owner_memory) <= 50 and pg_column_size(owner_memory) <= 65536),
  state text not null default 'proposed' check (state in ('proposed', 'approved', 'declined', 'expired', 'cancelled', 'policy_denied')),
  expires_at timestamptz not null,
  proposed_at timestamptz not null default now(),
  decided_at timestamptz,
  updated_at timestamptz not null default now(),
  unique (source_job_id, action_id, retry_generation),
  unique (id, user_id),
  unique (id, app_id),
  constraint action_proposals_version_binding_fk foreign key (app_version_id, app_id)
    references atum.app_versions (id, app_id) on delete restrict,
  constraint action_proposals_identity_binding_fk foreign key (identity_installation_id, identity_subject_id, app_id)
    references atum.app_installations (id, subject_id, app_id) on delete restrict,
  constraint action_proposals_source_job_binding_fk foreign key (source_job_id, app_id)
    references atum.specialist_turn_jobs (id, app_id) on delete restrict,
  check (expires_at > proposed_at),
  check (
    (state = 'proposed' and decided_at is null)
    or (state in ('approved', 'declined', 'expired', 'cancelled', 'policy_denied') and decided_at is not null)
  ),
  check (
    (state <> 'approved' and approved_at is null and approved_scope is null and scope_fingerprint is null and executor_kind is null and policy_expires_at is null)
    or (
      state in ('approved','cancelled') and approved_at is not null and approved_scope is not null
      and scope_fingerprint is not null and executor_kind is not null and policy_expires_at is not null
      and jsonb_typeof(approved_scope) = 'object'
      and approved_scope->>'domain' = risk_domain
      and (approved_scope->>'max_executions')::integer = 1
      and (approved_scope->>'expires_at')::timestamptz > approved_at
      and (approved_scope->>'expires_at')::timestamptz <= least(expires_at, policy_expires_at, approved_at + interval '24 hours')
    )
  )
);

create index action_proposals_owner_time_idx on atum.action_proposals (user_id, updated_at desc, id desc);
create index action_proposals_expiry_idx on atum.action_proposals (expires_at, id) where state = 'proposed';

create table atum.action_executions (
  id uuid primary key default gen_random_uuid(),
  proposal_id uuid not null unique,
  user_id uuid not null,
  app_id uuid not null,
  app_version_id uuid not null,
  identity_installation_id uuid not null,
  identity_subject_id uuid not null,
  source_job_id uuid not null references atum.specialist_turn_jobs (id) on delete restrict,
  executor_kind text not null check (executor_kind in ('provider','device')),
  approved_at timestamptz not null,
  approved_scope jsonb not null check (jsonb_typeof(approved_scope)='object'),
  scope_fingerprint text not null check (scope_fingerprint ~ '^[0-9a-f]{64}$'),
  request_fingerprint text not null check (request_fingerprint ~ '^[0-9a-f]{64}$'),
  device_name text check (device_name is null or char_length(trim(device_name)) between 1 and 100),
  reconciliation_deadline timestamptz,
  state text not null default 'queued' check (state in (
    'approved', 'queued', 'waiting', 'claimed', 'running', 'partial', 'uncertain',
    'succeeded', 'failed', 'cancelled', 'interrupted', 'revoked'
  )),
  lease_fence bigint not null default 0 check (lease_fence >= 0),
  last_progress_sequence bigint not null default 0 check (last_progress_sequence >= 0),
  queued_at timestamptz not null default now(),
  claimed_at timestamptz,
  started_at timestamptz,
  completed_at timestamptz,
  updated_at timestamptz not null default now(),
  constraint action_executions_proposal_owner_fk foreign key (proposal_id, user_id)
    references atum.action_proposals (id, user_id) on delete restrict,
  constraint action_executions_proposal_app_fk foreign key (proposal_id, app_id)
    references atum.action_proposals (id, app_id) on delete restrict,
  constraint action_executions_version_binding_fk foreign key (app_version_id, app_id)
    references atum.app_versions (id, app_id) on delete restrict,
  constraint action_executions_identity_binding_fk foreign key (identity_installation_id, identity_subject_id, app_id)
    references atum.app_installations (id, subject_id, app_id) on delete restrict,
  check ((state in ('partial', 'succeeded', 'failed', 'cancelled', 'interrupted', 'revoked')) = (completed_at is not null))
);

create index action_executions_claim_idx on atum.action_executions (queued_at, id) where state in ('queued', 'waiting');
create index action_executions_owner_time_idx on atum.action_executions (user_id, updated_at desc, id desc);

create table atum.action_execution_attempts (
  id uuid primary key default gen_random_uuid(),
  execution_id uuid not null references atum.action_executions (id) on delete restrict,
  lease_fence bigint not null check (lease_fence > 0),
  device_installation_id uuid,
  boot_id text not null check (char_length(boot_id) between 1 and 200),
  lease_token uuid not null unique,
  lease_expires_at timestamptz not null,
  state text not null default 'claimed' check (state in ('claimed', 'running', 'uncertain', 'settled', 'cancelled', 'revoked')),
  claimed_at timestamptz not null default now(),
  settled_at timestamptz,
  unique (execution_id, lease_fence),
  check (lease_expires_at > claimed_at),
  check ((state = 'settled') = (settled_at is not null))
);

create table atum.action_progress_events (
  id uuid primary key default gen_random_uuid(),
  execution_id uuid not null references atum.action_executions (id) on delete restrict,
  attempt_id uuid not null references atum.action_execution_attempts (id) on delete restrict,
  lease_fence bigint not null check (lease_fence > 0),
  sequence bigint not null check (sequence > 0),
  state text not null check (state in ('running', 'partial', 'uncertain')),
  label text not null check (char_length(trim(label)) between 1 and 160),
  detail text check (detail is null or char_length(trim(detail)) between 1 and 500),
  sent_at timestamptz not null,
  accepted_at timestamptz not null default now(),
  unique (execution_id, lease_fence, sequence)
);

create table atum.action_receipts (
  id uuid primary key default gen_random_uuid(),
  execution_id uuid not null unique references atum.action_executions (id) on delete restrict,
  proposal_id uuid not null references atum.action_proposals (id) on delete restrict,
  app_id uuid not null references atum.apps (id) on delete restrict,
  app_version_id uuid not null,
  identity_subject_id uuid not null references atum.app_subjects (id) on delete restrict,
  request_fingerprint text not null check (request_fingerprint ~ '^[0-9a-f]{64}$'),
  scope_fingerprint text not null check (scope_fingerprint ~ '^[0-9a-f]{64}$'),
  settlement_fingerprint text not null unique check (settlement_fingerprint ~ '^[0-9a-f]{64}$'),
  outcome text not null check (outcome in ('succeeded', 'partial', 'failed', 'cancelled')),
  message text not null check (char_length(trim(message)) between 1 and 500),
  resource_refs jsonb not null default '[]'::jsonb
    check (jsonb_typeof(resource_refs) = 'array' and jsonb_array_length(resource_refs) <= 16 and pg_column_size(resource_refs) <= 32768),
  failure jsonb check (failure is null or (jsonb_typeof(failure) = 'object' and pg_column_size(failure) <= 4096)),
  completed_at timestamptz not null,
  recorded_at timestamptz not null default now(),
  constraint action_receipts_version_binding_fk foreign key (app_version_id, app_id)
    references atum.app_versions (id, app_id) on delete restrict
);

create table atum.action_completion_views (
  execution_id uuid not null references atum.action_executions (id) on delete cascade,
  user_id uuid not null references auth.users (id) on delete cascade,
  viewed_at timestamptz not null default now(),
  primary key (execution_id, user_id)
);

create table atum.action_audit_events (
  id uuid primary key default gen_random_uuid(),
  proposal_id uuid references atum.action_proposals (id) on delete restrict,
  execution_id uuid references atum.action_executions (id) on delete restrict,
  user_id uuid references auth.users (id) on delete set null,
  app_id uuid references atum.apps (id) on delete restrict,
  event_type text not null check (event_type in (
    'proposed', 'approved', 'declined', 'expired', 'cancelled', 'retried',
    'claimed', 'renewed', 'progressed', 'settled', 'replayed', 'revoked', 'viewed',
    'interrupted', 'reconciliation_required', 'provider_dispatched', 'reconciled', 'policy_denied'
  )),
  details jsonb not null default '{}'::jsonb
    check (jsonb_typeof(details) = 'object' and pg_column_size(details) <= 4096),
  occurred_at timestamptz not null default now()
);

create index action_audit_events_proposal_time_idx on atum.action_audit_events (proposal_id, occurred_at, id);
create index action_audit_events_execution_time_idx on atum.action_audit_events (execution_id, occurred_at, id);

alter table atum.action_proposals enable row level security;
alter table atum.app_version_action_capabilities enable row level security;
alter table atum.action_executions enable row level security;
alter table atum.action_execution_attempts enable row level security;
alter table atum.action_progress_events enable row level security;
alter table atum.action_receipts enable row level security;
alter table atum.action_completion_views enable row level security;
alter table atum.action_audit_events enable row level security;

revoke all on atum.app_version_action_capabilities, atum.action_proposals, atum.action_executions, atum.action_execution_attempts,
  atum.action_progress_events, atum.action_receipts, atum.action_completion_views,
  atum.action_audit_events from public, anon, authenticated, service_role;

create function atum.guard_action_append_only()
returns trigger language plpgsql set search_path = '' as $$
begin
  raise exception 'action_evidence_is_append_only' using errcode = '22023';
end;
$$;

create function atum.list_conversation_action_projections(target_user_id uuid,target_conversation_id uuid)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare result jsonb;
begin
  if not exists(select 1 from atum.conversations where id=target_conversation_id and user_id=target_user_id) then return null; end if;
  select jsonb_build_object('conversation_id',target_conversation_id,'entries',coalesce(jsonb_agg(
    jsonb_build_object('source_message_id',entry.source_message_id,'assistant_message_id',entry.assistant_message_id,'actions',entry.actions)
    order by entry.proposed_at,entry.source_message_id
  ),'[]'::jsonb)) into result from (
    select grouped.source_message_id,min(grouped.proposed_at) proposed_at,
      (select message.id from atum.messages message
       where message.conversation_id=target_conversation_id and message.metadata->>'dispatch_job_id'=grouped.source_job_id::text
       order by message.created_at,message.id limit 1) assistant_message_id,
      (select coalesce(jsonb_agg(atum.get_action_proposal_state(target_user_id,limited.id) order by limited.retry_generation,limited.proposed_at,limited.id),'[]'::jsonb)
       from (select proposal.id,proposal.retry_generation,proposal.proposed_at from atum.action_proposals proposal
             where proposal.user_id=target_user_id and proposal.conversation_id=target_conversation_id
               and proposal.source_message_id=grouped.source_message_id
             order by proposal.retry_generation,proposal.proposed_at,proposal.id limit 12) limited) actions
    from (
      select distinct on (proposal.source_message_id) proposal.source_message_id,proposal.source_job_id,proposal.proposed_at
      from atum.action_proposals proposal
      where proposal.user_id=target_user_id and proposal.conversation_id=target_conversation_id
      order by proposal.source_message_id,proposal.proposed_at,proposal.id limit 50
    ) grouped
    group by grouped.source_message_id,grouped.source_job_id
  ) entry;
  return result;
end;
$$;

create trigger action_progress_events_append_only before update or delete on atum.action_progress_events
  for each row execute function atum.guard_action_append_only();
create trigger action_receipts_append_only before update or delete on atum.action_receipts
  for each row execute function atum.guard_action_append_only();
create trigger action_audit_events_append_only before update or delete on atum.action_audit_events
  for each row execute function atum.guard_action_append_only();
revoke all on function atum.guard_action_append_only() from public,anon,authenticated,service_role;

create function atum.action_canonical_json(target jsonb)
returns text language plpgsql immutable set search_path='' as $$
declare result text;
begin
  case jsonb_typeof(target)
    when 'object' then
      select '{'||coalesce(string_agg(to_jsonb(entry.key)::text||':'||atum.action_canonical_json(entry.value),',' order by entry.key),'')||'}'
        into result from jsonb_each(target) entry;
    when 'array' then
      select '['||coalesce(string_agg(atum.action_canonical_json(entry.value),',' order by entry.ordinality),'')||']'
        into result from jsonb_array_elements(target) with ordinality entry(value, ordinality);
    else result := target::text;
  end case;
  return result;
end;
$$;

create function atum.guard_action_authority_immutable()
returns trigger language plpgsql set search_path='' as $$
begin
  if old.approved_at is not null and row(
    new.approved_at,new.approved_scope,new.scope_fingerprint,new.request_fingerprint,new.executor_kind,new.app_version_id
  ) is distinct from row(
    old.approved_at,old.approved_scope,old.scope_fingerprint,old.request_fingerprint,old.executor_kind,old.app_version_id
  ) then raise exception 'action_authority_is_immutable' using errcode='22023'; end if;
  return new;
end;
$$;
create trigger action_proposals_authority_immutable before update on atum.action_proposals
  for each row execute function atum.guard_action_authority_immutable();
create trigger action_executions_authority_immutable before update on atum.action_executions
  for each row execute function atum.guard_action_authority_immutable();
revoke all on function atum.action_canonical_json(jsonb) from public,anon,authenticated,service_role;
revoke all on function atum.guard_action_authority_immutable() from public,anon,authenticated,service_role;

create function atum.create_action_proposal(
  target_source_job_id uuid,
  action_payload jsonb,
  target_request_fingerprint text,
  target_locale text,
  target_bounded_context jsonb,
  target_owner_memory jsonb
)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  job atum.specialist_turn_jobs%rowtype;
  version_id uuid;
  identity_row record;
  existing atum.action_proposals%rowtype;
  created atum.action_proposals%rowtype;
begin
  select * into job from atum.specialist_turn_jobs where id = target_source_job_id for share;
  if job.id is null or job.status <> 'completed' then
    raise exception 'action_source_job_unavailable' using errcode = '55000';
  end if;
  select coalesce(job.invocation_app_version_id, app.active_version_id) into version_id
  from atum.apps app where app.id = job.app_id and app.status = 'active';
  if version_id is null or not exists (
    select 1 from atum.app_versions version_entry
    where version_entry.id = version_id and version_entry.app_id = job.app_id
      and version_entry.status = 'approved' and version_entry.conformance_status = 'passed'
  ) then raise exception 'action_app_version_unavailable' using errcode = '55000'; end if;

  select * into identity_row from atum.resolve_or_create_app_installation(job.app_id, job.user_id);
  if identity_row.installation_id is null then
    raise exception 'action_pairwise_identity_unavailable' using errcode = '55000';
  end if;
  if action_payload is null or jsonb_typeof(action_payload) <> 'object'
     or target_request_fingerprint !~ '^[0-9a-f]{64}$'
     or jsonb_typeof(target_bounded_context) <> 'array'
     or jsonb_typeof(target_owner_memory) <> 'array' then
    raise exception 'invalid_action_proposal' using errcode = '22023';
  end if;

  select * into existing from atum.action_proposals proposal
  where proposal.source_job_id = job.id and proposal.action_id = action_payload->>'action_id'
    and proposal.retry_generation = 0;
  if existing.id is not null then
    if existing.request_fingerprint <> target_request_fingerprint then
      raise exception 'action_proposal_idempotency_conflict' using errcode = '23505';
    end if;
    return jsonb_build_object('proposal_id', existing.id, 'state', existing.state, 'replayed', true);
  end if;

  insert into atum.action_proposals (
    user_id, app_id, app_version_id, identity_installation_id, identity_subject_id,
    source_job_id, source_message_id, conversation_id, action_id, kind, summary,
    details, params, risk_domain, reversible, cancellable, request_fingerprint,
    locale, bounded_turn_context, owner_memory, expires_at
  ) values (
    job.user_id, job.app_id, version_id, identity_row.installation_id, identity_row.app_subject_id,
    job.id, job.source_message_id, job.conversation_id, action_payload->>'action_id',
    action_payload->>'kind', action_payload->>'summary', coalesce(action_payload->'details','[]'::jsonb),
    action_payload->'params', action_payload#>>'{risk,domain}',
    (action_payload#>>'{risk,reversible}')::boolean, (action_payload#>>'{risk,cancellable}')::boolean,
    target_request_fingerprint, target_locale, target_bounded_context, target_owner_memory,
    (action_payload->>'expires_at')::timestamptz
  ) returning * into created;
  insert into atum.action_audit_events (proposal_id,user_id,app_id,event_type)
    values (created.id, created.user_id, created.app_id, 'proposed');
  return jsonb_build_object('proposal_id', created.id, 'state', created.state, 'replayed', false);
end;
$$;

create function atum.get_action_proposal_state(target_user_id uuid, target_proposal_id uuid)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare result jsonb;
begin
  select jsonb_build_object(
    'proposal_id',proposal.id,'execution_id',execution.id,'conversation_id',proposal.conversation_id,
    'source_message_id',proposal.source_message_id,'assistant_message_id',(
      select message.id from atum.messages message
      where message.conversation_id=proposal.conversation_id and message.metadata->>'dispatch_job_id'=proposal.source_job_id::text
      order by message.created_at,message.id limit 1
    ),
    'app_name',app.display_name,'action_id',proposal.action_id,
    'state',case when execution.state='claimed' then 'running' else coalesce(execution.state,proposal.state) end,
    'summary',proposal.summary,'details',proposal.details,
    'risk',case proposal.risk_domain when 'self' then 'low' when 'platform' then 'medium' when 'outbound' then 'high' else 'destructive' end,
    'confirmation_tier',case when proposal.risk_domain='machine' then 'destructive' else 'standard' end,
    'copy_key',case coalesce(execution.state,proposal.state)
      when 'proposed' then 'proposal.proposed' when 'declined' then 'proposal.declined'
      when 'expired' then 'proposal.expired' when 'policy_denied' then 'execution.policy_denied'
      when 'queued' then 'execution.queued' when 'waiting' then 'execution.waiting'
      when 'claimed' then 'execution.running' when 'running' then 'execution.running'
      when 'partial' then 'execution.partial' when 'uncertain' then 'execution.uncertain'
      when 'succeeded' then 'execution.succeeded' when 'failed' then 'execution.failed'
      when 'interrupted' then 'execution.interrupted' when 'revoked' then 'execution.revoked'
      else case when execution.id is null then 'proposal.cancelled' else 'execution.cancelled' end end,
    'workspace_path','/actions/'||proposal.id::text,
    'progress',coalesce((select jsonb_agg(jsonb_build_object(
      'sequence',progress.sequence,'state',progress.state,'label',progress.label,'detail',progress.detail,
      'occurred_at',progress.accepted_at
    ) order by progress.sequence) from (
      select event.* from atum.action_progress_events event where event.execution_id=execution.id
      order by event.sequence desc limit 12
    ) progress),'[]'::jsonb),
    'device_name',execution.device_name,'cancellable',proposal.cancellable and coalesce(execution.state,proposal.state) in ('proposed','queued','waiting','claimed','running','uncertain'),
    'outcome_message',case when receipt.failure is not null then receipt.failure->>'outcome_message' when receipt.id is not null then receipt.message else null end,
    'resource_refs',coalesce(receipt.resource_refs,'[]'::jsonb),
    'failure_message_id',(
      select message.id from atum.messages message where message.metadata->>'execution_id'=execution.id::text
        and message.metadata->>'action_failure'='true' order by message.created_at desc,message.id desc limit 1
    ),
    'updated_at',greatest(proposal.updated_at,coalesce(execution.updated_at,proposal.updated_at)),
    'expires_at',proposal.expires_at,'reconciliation_deadline',execution.reconciliation_deadline
  ) into result
  from atum.action_proposals proposal
  join atum.apps app on app.id=proposal.app_id
  left join atum.action_executions execution on execution.proposal_id = proposal.id
  left join atum.action_receipts receipt on receipt.execution_id = execution.id
  where proposal.id = target_proposal_id and proposal.user_id = target_user_id;
  return result;
end;
$$;

-- The specialist reply and its optional action proposal commit in one database
-- transaction. A failure cannot leave a visible promise without durable action
-- truth, and retry reuses the canonical reply/proposal idempotency fences.
create function atum.persist_specialist_turn_reply_with_action(
  target_job_id uuid,
  target_lease_token uuid,
  target_reply_id uuid,
  reply_text text,
  introduction_offer jsonb,
  resource_refs jsonb,
  action_payload jsonb,
  target_request_fingerprint text,
  target_locale text,
  target_bounded_context jsonb,
  target_owner_memory jsonb
)
returns jsonb language plpgsql security definer set search_path='' as $$
declare reply_result jsonb; proposal_result jsonb;
begin
  reply_result:=atum.persist_specialist_turn_reply(
    target_job_id,target_lease_token,target_reply_id,reply_text,introduction_offer,resource_refs
  );
  if reply_result->>'state'<>'completed' then return reply_result; end if;
  proposal_result:=atum.create_action_proposal(
    target_job_id,action_payload,target_request_fingerprint,target_locale,target_bounded_context,target_owner_memory
  );
  return reply_result||jsonb_build_object('action',proposal_result);
end;
$$;

create function atum.decide_action_proposal(target_user_id uuid, target_proposal_id uuid, target_decision text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare proposal atum.action_proposals%rowtype; execution atum.action_executions%rowtype; retried atum.action_proposals%rowtype;
  capability atum.app_version_action_capabilities%rowtype; capability_count integer;
  capability_id uuid;
  approval_time timestamptz; scope_expiry timestamptz; minted_scope jsonb; minted_scope_fingerprint text;
begin
  select * into proposal from atum.action_proposals candidate
  where candidate.id=target_proposal_id and candidate.user_id=target_user_id for update;
  if proposal.id is null then return null; end if;
  if target_decision = 'retry' then
    select * into execution from atum.action_executions where proposal_id=proposal.id for share;
    if execution.id is null or execution.state not in ('succeeded','partial','failed','cancelled','interrupted','revoked') then
      raise exception 'action_retry_not_terminal' using errcode='55000';
    end if;
    select * into retried from atum.action_proposals candidate
      where candidate.source_job_id=proposal.source_job_id and candidate.action_id=proposal.action_id
        and candidate.retry_generation=proposal.retry_generation+1;
    if retried.id is not null then
      return jsonb_build_object('proposal_id',retried.id,'state',retried.state,'replayed',true);
    end if;
    insert into atum.action_proposals (
      user_id,app_id,app_version_id,identity_installation_id,identity_subject_id,source_job_id,source_message_id,
      conversation_id,parent_proposal_id,retry_generation,action_id,kind,summary,details,params,risk_domain,
      reversible,cancellable,request_fingerprint,locale,bounded_turn_context,owner_memory,expires_at
    ) values (
      proposal.user_id,proposal.app_id,proposal.app_version_id,proposal.identity_installation_id,proposal.identity_subject_id,
      proposal.source_job_id,proposal.source_message_id,proposal.conversation_id,proposal.id,proposal.retry_generation+1,
      proposal.action_id,proposal.kind,proposal.summary,proposal.details,proposal.params,proposal.risk_domain,
      proposal.reversible,proposal.cancellable,proposal.request_fingerprint,proposal.locale,proposal.bounded_turn_context,
      proposal.owner_memory,now()+interval '15 minutes'
    ) returning * into retried;
    insert into atum.action_audit_events(proposal_id,user_id,app_id,event_type,details)
      values(retried.id,retried.user_id,retried.app_id,'retried',jsonb_build_object('parent_proposal_id',proposal.id));
    return jsonb_build_object('proposal_id',retried.id,'state',retried.state,'replayed',false);
  end if;
  if proposal.state='approved' and target_decision='cancel' then
    if not proposal.cancellable then raise exception 'action_cancel_not_allowed' using errcode='55000'; end if;
    select * into execution from atum.action_executions where proposal_id=proposal.id for update;
    if execution.state in ('queued','waiting','claimed','running','uncertain') then
      update atum.action_executions set state='cancelled',completed_at=now(),updated_at=now() where id=execution.id;
      update atum.action_execution_attempts set state='cancelled'
        where execution_id=execution.id and state in ('claimed','running','uncertain');
      insert into atum.action_audit_events(proposal_id,execution_id,user_id,app_id,event_type)
        values(proposal.id,execution.id,proposal.user_id,proposal.app_id,'cancelled');
    end if;
    return atum.get_action_proposal_state(target_user_id,target_proposal_id);
  end if;
  if proposal.state <> 'proposed' then return atum.get_action_proposal_state(target_user_id,target_proposal_id); end if;
  if proposal.expires_at <= now() then
    update atum.action_proposals set state='expired',decided_at=now(),updated_at=now() where id=proposal.id;
    insert into atum.action_audit_events(proposal_id,user_id,app_id,event_type) values(proposal.id,proposal.user_id,proposal.app_id,'expired');
    return atum.get_action_proposal_state(target_user_id,target_proposal_id);
  end if;
  if target_decision not in ('approve','decline','cancel') then raise exception 'invalid_action_decision' using errcode='22023'; end if;
  if target_decision='approve' then
    -- Re-check all mutable trust and policy truth in the same transaction that
    -- mints authority. A caller cannot supply any of these fields.
    select count(*)::integer,(array_agg(policy.id order by policy.id))[1] into capability_count,capability_id
    from atum.app_version_action_capabilities policy
    join atum.app_versions version_entry on version_entry.id=policy.app_version_id and version_entry.app_id=policy.app_id
    join atum.apps app on app.id=policy.app_id
    where policy.app_version_id=proposal.app_version_id and policy.app_id=proposal.app_id
      and policy.action_kind=proposal.kind and policy.action_domain=proposal.risk_domain
      and policy.policy_expires_at>now()
      and app.status='active' and app.active_version_id=proposal.app_version_id
      and version_entry.status='approved' and version_entry.conformance_status='passed'
      and (policy.executor_kind='device' or (version_entry.runtime_kind='remote' and version_entry.runtime_base_url is not null));
    if capability_count<>1 then
      update atum.action_proposals set state='policy_denied',decided_at=now(),updated_at=now()
        where id=proposal.id returning * into proposal;
      insert into atum.action_audit_events(proposal_id,user_id,app_id,event_type,details)
        values(proposal.id,proposal.user_id,proposal.app_id,'policy_denied',jsonb_build_object('reason','authority_unavailable'));
      return atum.get_action_proposal_state(target_user_id,target_proposal_id);
    end if;
    select * into strict capability from atum.app_version_action_capabilities where id=capability_id for share;
    approval_time:=now();
    scope_expiry:=least(proposal.expires_at,capability.policy_expires_at,approval_time+interval '24 hours');
    minted_scope:=jsonb_build_object(
      'domain',capability.action_domain,
      'constraints',case when capability.action_domain='self' then '[]'::jsonb else jsonb_build_array(
        jsonb_build_object('name','action.kind','operator','equals','value',proposal.kind)
      ) end,
      'expires_at',to_char(scope_expiry at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'),
      'max_executions',1
    );
    minted_scope_fingerprint:=encode(sha256(convert_to(atum.action_canonical_json(jsonb_build_object(
      'proposal_id',proposal.id,'scope',minted_scope
    )),'UTF8')),'hex');
    update atum.action_proposals set state='approved',decided_at=approval_time,approved_at=approval_time,
      approved_scope=minted_scope,scope_fingerprint=minted_scope_fingerprint,executor_kind=capability.executor_kind,
      policy_expires_at=capability.policy_expires_at,updated_at=approval_time
      where id=proposal.id returning * into proposal;
    insert into atum.action_executions(
      proposal_id,user_id,app_id,app_version_id,identity_installation_id,identity_subject_id,source_job_id,
      executor_kind,approved_at,approved_scope,scope_fingerprint,request_fingerprint,state
    ) values(
      proposal.id,proposal.user_id,proposal.app_id,proposal.app_version_id,proposal.identity_installation_id,
      proposal.identity_subject_id,proposal.source_job_id,proposal.executor_kind,proposal.approved_at,
      proposal.approved_scope,proposal.scope_fingerprint,proposal.request_fingerprint,'queued'
    ) returning * into execution;
    insert into atum.action_audit_events(proposal_id,execution_id,user_id,app_id,event_type,details)
      values(proposal.id,execution.id,proposal.user_id,proposal.app_id,'approved',jsonb_build_object(
        'executor_kind',proposal.executor_kind,'scope_fingerprint',proposal.scope_fingerprint
      ));
    return atum.get_action_proposal_state(target_user_id,target_proposal_id);
  end if;
  update atum.action_proposals set state=case target_decision when 'approve' then 'approved' when 'decline' then 'declined' else 'cancelled' end,
    decided_at=now(),updated_at=now() where id=proposal.id returning * into proposal;
  insert into atum.action_audit_events(proposal_id,user_id,app_id,event_type)
    values(proposal.id,proposal.user_id,proposal.app_id,case target_decision when 'approve' then 'approved' when 'decline' then 'declined' else 'cancelled' end);
  return atum.get_action_proposal_state(target_user_id,target_proposal_id);
end;
$$;

create function atum.mark_action_completion_viewed(target_user_id uuid, target_execution_id uuid)
returns boolean language plpgsql security definer set search_path = '' as $$
begin
  if not exists(select 1 from atum.action_executions where id=target_execution_id and user_id=target_user_id and completed_at is not null) then return false; end if;
  insert into atum.action_completion_views(execution_id,user_id) values(target_execution_id,target_user_id) on conflict do nothing;
  insert into atum.action_audit_events(execution_id,user_id,event_type) values(target_execution_id,target_user_id,'viewed');
  return true;
end;
$$;

create function atum.list_action_completions(target_user_id uuid, target_limit integer default 20)
returns jsonb language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(jsonb_build_object(
    'execution_id', completion.id,
    'conversation_id', completion.conversation_id,
    'copy_key', 'completion.badge',
    'viewed', completion.viewed,
    'completed_at', completion.completed_at
  ) order by completion.completed_at desc, completion.id desc), '[]'::jsonb)
  from (
    select execution.id, proposal.conversation_id, execution.completed_at,
      view_entry.execution_id is not null as viewed
    from atum.action_executions execution
    join atum.action_proposals proposal on proposal.id = execution.proposal_id
    left join atum.action_completion_views view_entry
      on view_entry.execution_id = execution.id and view_entry.user_id = target_user_id
    where execution.user_id = target_user_id and execution.completed_at is not null
    order by execution.completed_at desc, execution.id desc
    limit least(greatest(coalesce(target_limit, 20), 1), 50)
  ) completion;
$$;

-- Resolves a receipt resource back to the already-minted pairwise authority.
-- The artifact proxy never needs, and must never forward, the platform user id.
create function atum.resolve_action_resource_authority(
  target_user_id uuid,target_app_slug text,target_resource_id text
)
returns jsonb language sql stable security definer set search_path='' as $$
  select jsonb_build_object(
    'app_id',execution.app_id,'app_version_id',execution.app_version_id,
    'subject_id',subject.subject_token,'installation_id',installation.id,
    'resource_id',resource.entry->>'resource_id','resource_type',resource.entry->>'type'
  )
  from atum.action_receipts receipt
  join atum.action_executions execution on execution.id=receipt.execution_id
  join atum.apps app on app.id=execution.app_id and app.status='active' and app.active_version_id=execution.app_version_id
  join atum.app_installations installation on installation.id=execution.identity_installation_id
    and installation.app_id=execution.app_id and installation.subject_id=execution.identity_subject_id and installation.status='active'
  join atum.app_subjects subject on subject.id=execution.identity_subject_id
    and subject.app_id=execution.app_id and subject.user_id=target_user_id and subject.status='active' and subject.is_primary
  cross join lateral jsonb_array_elements(receipt.resource_refs) resource(entry)
  where execution.user_id=target_user_id and receipt.outcome in ('succeeded','partial')
    and app.slug=lower(trim(target_app_slug))
    and char_length(target_resource_id) between 1 and 200
    and resource.entry->>'resource_id'=target_resource_id
  order by receipt.completed_at desc,receipt.id desc
  limit 1;
$$;

revoke all on function atum.create_action_proposal(uuid,jsonb,text,text,jsonb,jsonb) from public,anon,authenticated,service_role;
revoke all on function atum.get_action_proposal_state(uuid,uuid) from public,anon,authenticated,service_role;
revoke all on function atum.list_conversation_action_projections(uuid,uuid) from public,anon,authenticated,service_role;
revoke all on function atum.persist_specialist_turn_reply_with_action(uuid,uuid,uuid,text,jsonb,jsonb,jsonb,text,text,jsonb,jsonb) from public,anon,authenticated,service_role;
revoke all on function atum.decide_action_proposal(uuid,uuid,text) from public,anon,authenticated,service_role;
revoke all on function atum.mark_action_completion_viewed(uuid,uuid) from public,anon,authenticated,service_role;
revoke all on function atum.list_action_completions(uuid,integer) from public,anon,authenticated,service_role;
revoke all on function atum.resolve_action_resource_authority(uuid,text,text) from public,anon,authenticated,service_role;
grant execute on function atum.create_action_proposal(uuid,jsonb,text,text,jsonb,jsonb) to service_role;
grant execute on function atum.get_action_proposal_state(uuid,uuid) to service_role;
grant execute on function atum.list_conversation_action_projections(uuid,uuid) to service_role;
grant execute on function atum.persist_specialist_turn_reply_with_action(uuid,uuid,uuid,text,jsonb,jsonb,jsonb,text,text,jsonb,jsonb) to service_role;
grant execute on function atum.decide_action_proposal(uuid,uuid,text) to service_role;
grant execute on function atum.mark_action_completion_viewed(uuid,uuid) to service_role;
grant execute on function atum.list_action_completions(uuid,integer) to service_role;
grant execute on function atum.resolve_action_resource_authority(uuid,text,text) to service_role;
