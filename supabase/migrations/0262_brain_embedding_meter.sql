-- Managed GBrain embedding meter v1. Migration 0262 is owner-allocated to this
-- slice. It depends on 0259's durable privacy authority and the existing Proton
-- ledger; it creates neither a wallet nor a public/customer RPC.
--
-- Lock order for every write path is:
--   brain_memory_control -> capability -> embedding operation -> ledger hold/accounts.
-- No database lock is held across provider HTTP.
begin;

do $$
begin
  if to_regclass('atum_private.brain_memory_control') is null then
    raise exception '0262 requires 0259 brain memory control';
  end if;
  if to_regprocedure('ledger.hold(uuid,bigint,text,text)') is null
     or to_regprocedure('ledger.settle_usage(uuid,bigint,text)') is null
     or to_regprocedure('ledger.release(uuid,text)') is null then
    raise exception '0262 requires the Proton ledger';
  end if;
end $$;

create table atum_private.brain_embedding_capabilities (
  capability_sha256 text primary key check (capability_sha256 ~ '^[0-9a-f]{64}$'),
  owner uuid not null references atum.principals(id) on delete restrict,
  operation_key text not null check (length(operation_key) between 1 and 120),
  control_revision bigint not null check (control_revision > 0),
  purpose text not null check (purpose in ('index','query')),
  source_identity text not null check (
    length(source_identity) between 1 and 200
    and source_identity ~ '^[A-Za-z0-9][A-Za-z0-9._:@/+\x2D]{0,199}$'),
  source_revision text not null check (
    length(source_revision) between 1 and 160
    and source_revision ~ '^[A-Za-z0-9][A-Za-z0-9._:@/+\x2D]{0,159}$'),
  expected_payload_sha256 text not null check (expected_payload_sha256 ~ '^[0-9a-f]{64}$'),
  payer_class text not null check (payer_class in ('account','atum_repair')),
  approved_ceiling bigint not null check (approved_ceiling between 1 and 500000000),
  expires_at timestamptz not null,
  revoked_at timestamptz,
  revoke_reason text check (revoke_reason is null or length(revoke_reason) between 1 and 80),
  created_at timestamptz not null default clock_timestamp(),
  check ((revoked_at is null) = (revoke_reason is null))
);
create index brain_embedding_capabilities_owner_expiry
  on atum_private.brain_embedding_capabilities(owner,expires_at);

create table atum_private.brain_embedding_operations (
  id uuid primary key default gen_random_uuid(),
  owner uuid not null references atum.principals(id) on delete restrict,
  operation_key text not null check (length(operation_key) between 1 and 120),
  capability_sha256 text not null references atum_private.brain_embedding_capabilities(capability_sha256),
  control_revision bigint not null check (control_revision > 0),
  purpose text not null check (purpose in ('index','query')),
  source_identity text not null,
  source_revision text not null,
  payer_class text not null check (payer_class in ('account','atum_repair')),
  payload_sha256 text not null check (payload_sha256 ~ '^[0-9a-f]{64}$'),
  item_manifest_sha256 text not null check (item_manifest_sha256 ~ '^[0-9a-f]{64}$'),
  input_count integer not null check (input_count between 1 and 32),
  token_bound integer not null check (token_bound between 1 and 32000),
  embedding_space text not null check (length(embedding_space) between 1 and 120),
  model text not null check (length(model) between 1 and 120),
  provider_route text not null check (length(provider_route) between 1 and 120),
  dimensions integer not null check (dimensions between 1 and 8192),
  input_recipe text not null check (length(input_recipe) between 1 and 120),
  rate_usd_per_million numeric(20,12) not null check (rate_usd_per_million > 0),
  rate_version text not null check (length(rate_version) between 1 and 80),
  usd_vnd_rate integer not null check (usd_vnd_rate > 0),
  markup_bps integer not null check (markup_bps between 10000 and 100000),
  approved_ceiling bigint not null check (approved_ceiling between 1 and 500000000),
  hold_amount bigint not null check (hold_amount > 0 and hold_amount <= approved_ceiling),
  hold_id uuid unique references ledger.holds(id) on delete restrict,
  state text not null check (state in (
    'queued','reserved','dispatched','evidence-recorded','settled',
    'reconciliation-pending','released','cancelled')),
  dispatch_fence uuid,
  provider_request_id text check (
    provider_request_id is null or length(provider_request_id) between 1 and 200),
  prompt_tokens integer check (prompt_tokens is null or prompt_tokens >= 0),
  total_tokens integer check (
    total_tokens is null or (total_tokens >= 0 and total_tokens >= coalesce(prompt_tokens,0))),
  provider_cost_usd numeric(20,12) check (provider_cost_usd is null or provider_cost_usd >= 0),
  actual_micro_protons bigint check (actual_micro_protons is null or actual_micro_protons >= 0),
  charged_micro_protons bigint check (charged_micro_protons is null or charged_micro_protons >= 0),
  atum_absorbed_micro_protons bigint check (
    atum_absorbed_micro_protons is null or atum_absorbed_micro_protons >= 0),
  evidence_origin text check (
    evidence_origin is null or evidence_origin in ('openrouter_response','openrouter_activity')),
  response_sha256 text check (response_sha256 is null or response_sha256 ~ '^[0-9a-f]{64}$'),
  cancellation_reason text check (
    cancellation_reason is null or length(cancellation_reason) between 1 and 80),
  reconciliation_reason text check (
    reconciliation_reason is null or length(reconciliation_reason) between 1 and 80),
  cancellation_requested boolean not null default false,
  suppress_result boolean not null default false,
  tariff_mismatch boolean not null default false,
  result_acknowledged_at timestamptz,
  created_at timestamptz not null default clock_timestamp(),
  reserved_at timestamptz,
  dispatched_at timestamptz,
  reconcile_after timestamptz,
  evidence_at timestamptz,
  settled_at timestamptz,
  closed_at timestamptz,
  unique(owner,operation_key),
  unique(id,owner),
  check ((hold_id is null) = (state = 'queued')),
  check ((dispatch_fence is null) = (dispatched_at is null)),
  check (reconcile_after is null or dispatched_at is not null),
  check (charged_micro_protons is null or charged_micro_protons <= hold_amount),
  check (actual_micro_protons is null or
    actual_micro_protons = charged_micro_protons + atum_absorbed_micro_protons)
);
create index brain_embedding_operations_owner_state
  on atum_private.brain_embedding_operations(owner,state,created_at);
create index brain_embedding_operations_capability
  on atum_private.brain_embedding_operations(capability_sha256);
create index brain_embedding_operations_reconcile
  on atum_private.brain_embedding_operations(reconcile_after)
  where state = 'reconciliation-pending';
create unique index brain_embedding_operations_provider_request
  on atum_private.brain_embedding_operations(provider_request_id)
  where provider_request_id is not null;

-- A vector identity is account-local and contains only digests plus the pinned
-- embedding-space recipe. Different request ids and reshaped batches cannot buy it twice.
create table atum_private.brain_embedding_item_claims (
  owner uuid not null references atum.principals(id) on delete restrict,
  vector_identity text not null check (vector_identity ~ '^[0-9a-f]{64}$'),
  operation_id uuid not null,
  item_index integer not null check (item_index between 0 and 31),
  input_sha256 text not null check (input_sha256 ~ '^[0-9a-f]{64}$'),
  created_at timestamptz not null default clock_timestamp(),
  primary key(owner,vector_identity),
  unique(operation_id,item_index),
  foreign key(operation_id,owner)
    references atum_private.brain_embedding_operations(id,owner) on delete restrict
);
create index brain_embedding_item_claims_operation
  on atum_private.brain_embedding_item_claims(operation_id);

-- Attempts contain only dispatch/cost evidence. No input text or vector is stored here.
create table atum_private.brain_embedding_attempts (
  operation_id uuid not null references atum_private.brain_embedding_operations(id) on delete restrict,
  attempt integer not null check (attempt = 1),
  state text not null check (state in (
    'dispatched','clean-rejected','ambiguous','evidence-recorded','settled','released','cancelled')),
  provider_request_id text,
  response_sha256 text check (response_sha256 is null or response_sha256 ~ '^[0-9a-f]{64}$'),
  prompt_tokens integer check (prompt_tokens is null or prompt_tokens >= 0),
  total_tokens integer check (
    total_tokens is null or (total_tokens >= 0 and total_tokens >= coalesce(prompt_tokens,0))),
  provider_cost_usd numeric(20,12) check (provider_cost_usd is null or provider_cost_usd >= 0),
  evidence_origin text check (
    evidence_origin is null or evidence_origin in ('openrouter_response','openrouter_activity')),
  reason text check (reason is null or length(reason) between 1 and 80),
  dispatched_at timestamptz not null,
  evidence_at timestamptz,
  closed_at timestamptz,
  primary key(operation_id,attempt)
);
create unique index brain_embedding_attempts_provider_request
  on atum_private.brain_embedding_attempts(provider_request_id)
  where provider_request_id is not null;

-- The only table allowed to contain vectors. It is private, account-scoped and
-- deleted on acknowledgement or Forget; the financial/audit rows remain body-free.
create table atum_private.brain_embedding_results (
  operation_id uuid primary key,
  owner uuid not null references atum.principals(id) on delete restrict,
  response_sha256 text not null check (response_sha256 ~ '^[0-9a-f]{64}$'),
  response jsonb not null check (jsonb_typeof(response) = 'object'),
  created_at timestamptz not null default clock_timestamp(),
  foreign key(operation_id,owner)
    references atum_private.brain_embedding_operations(id,owner) on delete restrict
);
create index brain_embedding_results_owner on atum_private.brain_embedding_results(owner);

alter table atum_private.brain_embedding_capabilities enable row level security;
alter table atum_private.brain_embedding_operations enable row level security;
alter table atum_private.brain_embedding_item_claims enable row level security;
alter table atum_private.brain_embedding_attempts enable row level security;
alter table atum_private.brain_embedding_results enable row level security;
revoke all on atum_private.brain_embedding_capabilities,
  atum_private.brain_embedding_operations,
  atum_private.brain_embedding_item_claims,
  atum_private.brain_embedding_attempts,
  atum_private.brain_embedding_results
from public,anon,authenticated,service_role,ledger_service;

create function atum_private.brain_embedding_fail(p_code text) returns void
language plpgsql set search_path='' as $$
begin
  raise exception '%', p_code using errcode='P0001';
end $$;

create function atum_private.brain_embedding_sha256(p_value text) returns text
language sql immutable set search_path='' as $$
  select pg_catalog.encode(pg_catalog.sha256(pg_catalog.convert_to(p_value,'UTF8')),'hex')
$$;

create function atum_private.brain_embedding_snapshot(p_operation uuid) returns jsonb
language sql stable set search_path='' as $$
  select pg_catalog.jsonb_strip_nulls(pg_catalog.jsonb_build_object(
    'operation',o.id,
    'state',o.state,
    'hold',o.hold_id,
    'chargedMicroProtons',o.charged_micro_protons,
    'actualMicroProtons',o.actual_micro_protons,
    'atumAbsorbedMicroProtons',o.atum_absorbed_micro_protons,
    'suppressed',o.suppress_result,
    'tariffMismatch',o.tariff_mismatch,
    'resultAcknowledged',o.result_acknowledged_at is not null,
    'result',r.response))
  from atum_private.brain_embedding_operations o
  left join atum_private.brain_embedding_results r on r.operation_id=o.id
  where o.id=p_operation
$$;

-- Called only by the trusted managed-brain runtime after existing MAS/controller
-- authority selected the owner and current work. The raw random capability is
-- never stored; only its SHA-256 is accepted here.
create function atum_private.brain_embedding_capability_bind(
  p_owner uuid,
  p_capability_sha256 text,
  p_operation_key text,
  p_control_revision bigint,
  p_purpose text,
  p_source_identity text,
  p_source_revision text,
  p_expected_payload_sha256 text,
  p_payer_class text,
  p_approved_ceiling bigint,
  p_expires_at timestamptz
) returns jsonb language plpgsql security definer set search_path='' as $$
declare
  c atum_private.brain_embedding_capabilities%rowtype;
  control atum_private.brain_memory_control%rowtype;
begin
  if p_owner is null or p_capability_sha256 is null
     or p_capability_sha256 !~ '^[0-9a-f]{64}$'
     or p_operation_key is null or length(p_operation_key) not between 1 and 120
     or p_control_revision is null or p_control_revision <= 0
     or p_purpose is null or p_purpose not in ('index','query')
     or p_source_identity is null or length(p_source_identity) not between 1 and 200
     or p_source_identity !~ '^[A-Za-z0-9][A-Za-z0-9._:@/+\x2D]{0,199}$'
     or p_source_revision is null or length(p_source_revision) not between 1 and 160
     or p_source_revision !~ '^[A-Za-z0-9][A-Za-z0-9._:@/+\x2D]{0,159}$'
     or p_expected_payload_sha256 is null or p_expected_payload_sha256 !~ '^[0-9a-f]{64}$'
     or p_payer_class is null or p_payer_class not in ('account','atum_repair')
     or p_approved_ceiling is null or p_approved_ceiling not between 1 and 500000000
     or p_expires_at is null or p_expires_at <= pg_catalog.clock_timestamp()
     or p_expires_at > pg_catalog.clock_timestamp() + interval '5 minutes' then
    perform atum_private.brain_embedding_fail('brain_embedding_invalid');
  end if;
  -- A repair path needs a separately bounded operator-funded provider budget.
  -- Until that exists, refusing it here proves it cannot touch a customer wallet.
  if p_payer_class = 'atum_repair' then
    perform atum_private.brain_embedding_fail('brain_embedding_repair_unfunded');
  end if;

  select * into control from atum_private.brain_memory_control
    where owner=p_owner for share;
  if not found or control.state <> 'on' or control.revision <> p_control_revision then
    perform atum_private.brain_embedding_fail('brain_embedding_privacy_denied');
  end if;
  if not exists(select 1 from atum.principals
    where id=p_owner and kind='human' and state='active') then
    perform atum_private.brain_embedding_fail('brain_embedding_principal_denied');
  end if;

  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(
    'brain.embedding.capability:' || p_capability_sha256,262));
  select * into c from atum_private.brain_embedding_capabilities
    where capability_sha256=p_capability_sha256;
  if found then
    if c.owner is distinct from p_owner
       or c.operation_key is distinct from p_operation_key
       or c.control_revision is distinct from p_control_revision
       or c.purpose is distinct from p_purpose
       or c.source_identity is distinct from p_source_identity
       or c.source_revision is distinct from p_source_revision
       or c.expected_payload_sha256 is distinct from p_expected_payload_sha256
       or c.payer_class is distinct from p_payer_class
       or c.approved_ceiling is distinct from p_approved_ceiling
       or c.expires_at is distinct from p_expires_at then
      perform atum_private.brain_embedding_fail('brain_embedding_conflict');
    end if;
  else
    insert into atum_private.brain_embedding_capabilities(
      capability_sha256,owner,operation_key,control_revision,purpose,
      source_identity,source_revision,expected_payload_sha256,payer_class,
      approved_ceiling,expires_at)
    values(p_capability_sha256,p_owner,p_operation_key,p_control_revision,p_purpose,
      p_source_identity,p_source_revision,p_expected_payload_sha256,p_payer_class,
      p_approved_ceiling,p_expires_at)
    returning * into c;
  end if;
  return pg_catalog.jsonb_build_object(
    'state','bound','purpose',c.purpose,'operationKey',c.operation_key,
    'controlRevision',c.control_revision,'expiresAt',c.expires_at);
end $$;

create function atum_private.brain_embedding_admit(
  p_capability_sha256 text,
  p_payload_sha256 text,
  p_item_sha256 text[],
  p_input_count integer,
  p_token_bound integer,
  p_hold_amount bigint,
  p_embedding_space text,
  p_model text,
  p_provider_route text,
  p_dimensions integer,
  p_input_recipe text,
  p_rate_usd_per_million numeric,
  p_rate_version text,
  p_usd_vnd_rate integer,
  p_markup_bps integer
) returns jsonb language plpgsql security definer set search_path='' as $$
declare
  c atum_private.brain_embedding_capabilities%rowtype;
  control atum_private.brain_memory_control%rowtype;
  o atum_private.brain_embedding_operations%rowtype;
  hold_result jsonb;
  hold_key text;
  manifest text;
  vector_id text;
  i integer;
begin
  if p_capability_sha256 is null or p_capability_sha256 !~ '^[0-9a-f]{64}$'
     or p_payload_sha256 is null or p_payload_sha256 !~ '^[0-9a-f]{64}$'
     or p_item_sha256 is null or cardinality(p_item_sha256) is distinct from p_input_count
     or p_input_count is null or p_input_count not between 1 and 32
     or p_token_bound is null or p_token_bound not between 1 and 32000
     or p_hold_amount is null or p_hold_amount <= 0
     or exists(select 1 from unnest(p_item_sha256) x where x !~ '^[0-9a-f]{64}$')
     or (select count(*) from unnest(p_item_sha256) x) <>
        (select count(distinct x) from unnest(p_item_sha256) x)
     or p_embedding_space is null or length(p_embedding_space) not between 1 and 120
     or p_model is null or length(p_model) not between 1 and 120
     or p_provider_route is null or length(p_provider_route) not between 1 and 120
     or p_dimensions is null or p_dimensions not between 1 and 8192
     or p_input_recipe is null or length(p_input_recipe) not between 1 and 120
     or p_rate_usd_per_million is null or p_rate_usd_per_million <= 0
     or p_rate_version is null or length(p_rate_version) not between 1 and 80
     or p_usd_vnd_rate is null or p_usd_vnd_rate <= 0
     or p_markup_bps is null or p_markup_bps not between 10000 and 100000 then
    perform atum_private.brain_embedding_fail('brain_embedding_invalid');
  end if;

  -- Resolve the owner without locking, then acquire the documented lock order.
  select * into c from atum_private.brain_embedding_capabilities
    where capability_sha256=p_capability_sha256;
  if not found then perform atum_private.brain_embedding_fail('brain_embedding_capability_denied'); end if;
  select * into control from atum_private.brain_memory_control
    where owner=c.owner for share;
  select * into c from atum_private.brain_embedding_capabilities
    where capability_sha256=p_capability_sha256 for update;
  if control.state is distinct from 'on' or control.revision is distinct from c.control_revision
     or c.revoked_at is not null or c.expires_at <= pg_catalog.clock_timestamp()
     or c.expected_payload_sha256 <> p_payload_sha256
     or c.payer_class <> 'account' then
    perform atum_private.brain_embedding_fail('brain_embedding_capability_denied');
  end if;
  if p_hold_amount > c.approved_ceiling then
    perform atum_private.brain_embedding_fail('brain_embedding_budget_denied');
  end if;

  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(
    'brain.embedding.operation:' || c.owner::text || ':' || c.operation_key,262));
  manifest := atum_private.brain_embedding_sha256(pg_catalog.to_json(p_item_sha256)::text);
  select * into o from atum_private.brain_embedding_operations
    where owner=c.owner and operation_key=c.operation_key for update;
  if found then
    if o.payload_sha256 <> p_payload_sha256
       or o.item_manifest_sha256 <> manifest
       or o.input_count <> p_input_count
       or o.token_bound <> p_token_bound
       or o.hold_amount <> p_hold_amount
       or o.embedding_space <> p_embedding_space
       or o.model <> p_model
       or o.provider_route <> p_provider_route
       or o.dimensions <> p_dimensions
       or o.input_recipe <> p_input_recipe
       or o.rate_usd_per_million <> p_rate_usd_per_million
       or o.rate_version <> p_rate_version
       or o.usd_vnd_rate <> p_usd_vnd_rate
       or o.markup_bps <> p_markup_bps then
      perform atum_private.brain_embedding_fail('brain_embedding_conflict');
    end if;
    return atum_private.brain_embedding_snapshot(o.id);
  end if;

  insert into atum_private.brain_embedding_operations(
    owner,operation_key,capability_sha256,control_revision,purpose,
    source_identity,source_revision,payer_class,payload_sha256,item_manifest_sha256,
    input_count,token_bound,embedding_space,model,provider_route,dimensions,input_recipe,
    rate_usd_per_million,rate_version,usd_vnd_rate,markup_bps,
    approved_ceiling,hold_amount,state)
  values(c.owner,c.operation_key,c.capability_sha256,c.control_revision,c.purpose,
    c.source_identity,c.source_revision,c.payer_class,p_payload_sha256,manifest,
    p_input_count,p_token_bound,p_embedding_space,p_model,p_provider_route,p_dimensions,p_input_recipe,
    p_rate_usd_per_million,p_rate_version,p_usd_vnd_rate,p_markup_bps,
    c.approved_ceiling,p_hold_amount,'queued')
  returning * into o;

  for i in 1..p_input_count loop
    vector_id := atum_private.brain_embedding_sha256(
      c.owner::text || ':' || p_item_sha256[i] || ':' || p_embedding_space || ':' ||
      p_dimensions::text || ':' || c.purpose || ':' || p_input_recipe);
    if exists(select 1 from atum_private.brain_embedding_item_claims
      where owner=c.owner and vector_identity=vector_id) then
      perform atum_private.brain_embedding_fail('brain_embedding_duplicate_item');
    end if;
    insert into atum_private.brain_embedding_item_claims(
      owner,vector_identity,operation_id,item_index,input_sha256)
    values(c.owner,vector_id,o.id,i-1,p_item_sha256[i]);
  end loop;

  hold_key := 'brain-embedding:' || c.owner::text || ':' ||
    atum_private.brain_embedding_sha256(c.operation_key);
  hold_result := ledger.hold(c.owner,p_hold_amount,'usage',hold_key);
  update atum_private.brain_embedding_operations set
    hold_id=(hold_result->>'hold')::uuid,state='reserved',reserved_at=pg_catalog.clock_timestamp()
    where id=o.id returning * into o;
  return atum_private.brain_embedding_snapshot(o.id);
end $$;

create function atum_private.brain_embedding_mark_dispatched(
  p_operation uuid,p_payload_sha256 text
) returns jsonb language plpgsql security definer set search_path='' as $$
declare
  probe atum_private.brain_embedding_operations%rowtype;
  o atum_private.brain_embedding_operations%rowtype;
  c atum_private.brain_embedding_capabilities%rowtype;
  control atum_private.brain_memory_control%rowtype;
  h_state text;
begin
  select * into probe from atum_private.brain_embedding_operations where id=p_operation;
  if not found then perform atum_private.brain_embedding_fail('brain_embedding_not_found'); end if;
  select * into control from atum_private.brain_memory_control where owner=probe.owner for share;
  select * into c from atum_private.brain_embedding_capabilities
    where capability_sha256=probe.capability_sha256 for update;
  select * into o from atum_private.brain_embedding_operations where id=p_operation for update;
  if o.payload_sha256 is distinct from p_payload_sha256 then
    perform atum_private.brain_embedding_fail('brain_embedding_conflict');
  end if;

  if o.state='reserved' and (control.state is distinct from 'on'
      or control.revision is distinct from o.control_revision
      or c.revoked_at is not null or c.expires_at <= pg_catalog.clock_timestamp()) then
    select state into h_state from ledger.holds where id=o.hold_id for update;
    if h_state='open' then
      perform ledger.release(o.hold_id,'brain-embedding:' || o.id::text || ':authority-release');
    end if;
    update atum_private.brain_embedding_operations set
      state='cancelled',cancellation_requested=true,suppress_result=true,
      cancellation_reason='authority_changed',closed_at=pg_catalog.clock_timestamp()
      where id=o.id;
    delete from atum_private.brain_embedding_item_claims where operation_id=o.id;
    update atum_private.brain_embedding_attempts set state='cancelled',closed_at=pg_catalog.clock_timestamp(),
      reason='authority_changed' where operation_id=o.id and attempt=1;
    return atum_private.brain_embedding_snapshot(o.id) || pg_catalog.jsonb_build_object('shouldDispatch',false);
  end if;

  if o.state='reserved' then
    update atum_private.brain_embedding_operations set
      state='dispatched',dispatch_fence=gen_random_uuid(),dispatched_at=pg_catalog.clock_timestamp(),
      reconcile_after=pg_catalog.clock_timestamp()+interval '15 minutes'
      where id=o.id returning * into o;
    insert into atum_private.brain_embedding_attempts(operation_id,attempt,state,dispatched_at)
      values(o.id,1,'dispatched',o.dispatched_at);
    return atum_private.brain_embedding_snapshot(o.id) || pg_catalog.jsonb_build_object('shouldDispatch',true);
  end if;
  return atum_private.brain_embedding_snapshot(o.id) || pg_catalog.jsonb_build_object('shouldDispatch',false);
end $$;

create function atum_private.brain_embedding_record_evidence(
  p_operation uuid,
  p_payload_sha256 text,
  p_response_sha256 text,
  p_provider_request_id text,
  p_prompt_tokens integer,
  p_total_tokens integer,
  p_provider_cost_usd numeric,
  p_evidence_origin text,
  p_result jsonb
) returns jsonb language plpgsql security definer set search_path='' as $$
declare
  probe atum_private.brain_embedding_operations%rowtype;
  o atum_private.brain_embedding_operations%rowtype;
  c atum_private.brain_embedding_capabilities%rowtype;
  control atum_private.brain_memory_control%rowtype;
  micro_usd numeric;
  actual numeric;
  charged bigint;
  absorbed bigint;
  publish boolean;
  h_state text;
begin
  if p_response_sha256 is null or p_response_sha256 !~ '^[0-9a-f]{64}$'
     or (p_provider_request_id is not null and length(p_provider_request_id) not between 1 and 200)
     or p_prompt_tokens is null or p_prompt_tokens < 0
     or p_total_tokens is null or p_total_tokens < p_prompt_tokens
     or p_provider_cost_usd is null or p_provider_cost_usd < 0 or p_provider_cost_usd > 1000
     or p_evidence_origin is null or p_evidence_origin not in ('openrouter_response','openrouter_activity')
     or (p_result is not null and pg_catalog.jsonb_typeof(p_result) <> 'object') then
    perform atum_private.brain_embedding_fail('brain_embedding_invalid_evidence');
  end if;
  select * into probe from atum_private.brain_embedding_operations where id=p_operation;
  if not found then perform atum_private.brain_embedding_fail('brain_embedding_not_found'); end if;
  select * into control from atum_private.brain_memory_control where owner=probe.owner for share;
  select * into c from atum_private.brain_embedding_capabilities
    where capability_sha256=probe.capability_sha256 for update;
  select * into o from atum_private.brain_embedding_operations where id=p_operation for update;
  if o.payload_sha256 is distinct from p_payload_sha256 then
    perform atum_private.brain_embedding_fail('brain_embedding_conflict');
  end if;
  if p_provider_request_id is not null and exists(select 1
    from atum_private.brain_embedding_operations x
    where x.provider_request_id=p_provider_request_id and x.id<>o.id) then
    perform atum_private.brain_embedding_fail('brain_embedding_receipt_conflict');
  end if;
  if (o.provider_request_id is not null and o.provider_request_id is distinct from p_provider_request_id)
     or (o.response_sha256 is not null and o.response_sha256 is distinct from p_response_sha256) then
    perform atum_private.brain_embedding_fail('brain_embedding_receipt_conflict');
  end if;

  micro_usd := pg_catalog.ceil(p_provider_cost_usd * 1000000);
  actual := pg_catalog.ceil(micro_usd * o.usd_vnd_rate * o.markup_bps / 10000);
  if actual > 9007199254740991 then
    perform atum_private.brain_embedding_fail('brain_embedding_invalid_evidence');
  end if;

  if o.state='settled' then
    if o.response_sha256 is distinct from p_response_sha256
       or o.provider_request_id is distinct from p_provider_request_id
       or o.prompt_tokens is distinct from p_prompt_tokens
       or o.total_tokens is distinct from p_total_tokens
       or o.provider_cost_usd is distinct from p_provider_cost_usd
       or o.evidence_origin is distinct from p_evidence_origin then
      perform atum_private.brain_embedding_fail('brain_embedding_conflict');
    end if;
    return atum_private.brain_embedding_snapshot(o.id);
  end if;

  -- After the bounded release, evidence is retained for provider-account
  -- reconciliation but can never create a surprise customer debit or result.
  if o.state in ('released','cancelled') then
    update atum_private.brain_embedding_attempts set
      provider_request_id=coalesce(provider_request_id,p_provider_request_id),
      response_sha256=coalesce(response_sha256,p_response_sha256),
      prompt_tokens=coalesce(prompt_tokens,p_prompt_tokens),
      total_tokens=coalesce(total_tokens,p_total_tokens),
      provider_cost_usd=coalesce(provider_cost_usd,p_provider_cost_usd),
      evidence_origin=coalesce(evidence_origin,p_evidence_origin),
      evidence_at=coalesce(evidence_at,pg_catalog.clock_timestamp())
      where operation_id=o.id and attempt=1;
    return atum_private.brain_embedding_snapshot(o.id) ||
      pg_catalog.jsonb_build_object('lateEvidence',true,'chargedMicroProtons',0);
  end if;
  if o.state not in ('dispatched','reconciliation-pending') then
    perform atum_private.brain_embedding_fail('brain_embedding_state_conflict');
  end if;

  charged := least(actual::bigint,o.hold_amount,o.approved_ceiling);
  absorbed := actual::bigint-charged;
  publish := control.state='on' and control.revision=o.control_revision
    and c.revoked_at is null and not o.cancellation_requested and absorbed=0
    and p_result is not null;

  update atum_private.brain_embedding_operations set
    state='evidence-recorded',provider_request_id=p_provider_request_id,
    response_sha256=p_response_sha256,prompt_tokens=p_prompt_tokens,total_tokens=p_total_tokens,
    provider_cost_usd=p_provider_cost_usd,actual_micro_protons=actual::bigint,
    charged_micro_protons=charged,atum_absorbed_micro_protons=absorbed,
    evidence_origin=p_evidence_origin,evidence_at=pg_catalog.clock_timestamp(),
    tariff_mismatch=(absorbed>0),suppress_result=(not publish)
    where id=o.id returning * into o;
  update atum_private.brain_embedding_attempts set
    state='evidence-recorded',provider_request_id=p_provider_request_id,
    response_sha256=p_response_sha256,prompt_tokens=p_prompt_tokens,total_tokens=p_total_tokens,
    provider_cost_usd=p_provider_cost_usd,evidence_origin=p_evidence_origin,
    evidence_at=pg_catalog.clock_timestamp()
    where operation_id=o.id and attempt=1;

  select state into h_state from ledger.holds where id=o.hold_id for update;
  if h_state <> 'open' then
    perform atum_private.brain_embedding_fail('brain_embedding_hold_closed');
  end if;
  perform ledger.settle_usage(o.hold_id,charged,'brain-embedding:' || o.id::text || ':settle');
  if publish then
    insert into atum_private.brain_embedding_results(operation_id,owner,response_sha256,response)
      values(o.id,o.owner,p_response_sha256,p_result)
      on conflict(operation_id) do update set
        response_sha256=excluded.response_sha256,response=excluded.response;
  else
    delete from atum_private.brain_embedding_results where operation_id=o.id;
  end if;
  update atum_private.brain_embedding_operations set
    state='settled',settled_at=pg_catalog.clock_timestamp(),closed_at=pg_catalog.clock_timestamp()
    where id=o.id;
  update atum_private.brain_embedding_attempts set
    state='settled',closed_at=pg_catalog.clock_timestamp()
    where operation_id=o.id and attempt=1;
  return atum_private.brain_embedding_snapshot(o.id);
end $$;

-- The settlement transaction decides money and stores a candidate result. This
-- separate final read rechecks the durable privacy revision immediately before
-- the gateway releases vector bytes to GBrain.
create function atum_private.brain_embedding_result_for_publish(
  p_operation uuid,p_payload_sha256 text
) returns jsonb language plpgsql security definer set search_path='' as $$
declare
  probe atum_private.brain_embedding_operations%rowtype;
  control atum_private.brain_memory_control%rowtype;
  o atum_private.brain_embedding_operations%rowtype;
  result jsonb;
begin
  select * into probe from atum_private.brain_embedding_operations where id=p_operation;
  if not found then perform atum_private.brain_embedding_fail('brain_embedding_not_found'); end if;
  select * into control from atum_private.brain_memory_control where owner=probe.owner for share;
  select * into o from atum_private.brain_embedding_operations where id=p_operation for update;
  if o.payload_sha256 is distinct from p_payload_sha256 then
    perform atum_private.brain_embedding_fail('brain_embedding_conflict');
  end if;
  if control.state is distinct from 'on' or control.revision is distinct from o.control_revision
     or o.state<>'settled' or o.suppress_result or o.tariff_mismatch
     or o.result_acknowledged_at is not null then
    if o.state='settled' and (control.state is distinct from 'on'
       or control.revision is distinct from o.control_revision) then
      update atum_private.brain_embedding_operations set
        cancellation_requested=true,suppress_result=true,
        cancellation_reason=coalesce(cancellation_reason,'privacy_revision_changed')
        where id=o.id;
      delete from atum_private.brain_embedding_results where operation_id=o.id;
    end if;
    return atum_private.brain_embedding_snapshot(o.id) || pg_catalog.jsonb_build_object('publish',false);
  end if;
  select response into result from atum_private.brain_embedding_results where operation_id=o.id;
  if result is null then
    return atum_private.brain_embedding_snapshot(o.id) || pg_catalog.jsonb_build_object('publish',false);
  end if;
  return atum_private.brain_embedding_snapshot(o.id) || pg_catalog.jsonb_build_object('publish',true);
end $$;

create function atum_private.brain_embedding_clean_rejection(
  p_operation uuid,p_payload_sha256 text,p_status integer,p_reason text
) returns jsonb language plpgsql security definer set search_path='' as $$
declare
  probe atum_private.brain_embedding_operations%rowtype;
  o atum_private.brain_embedding_operations%rowtype;
  control atum_private.brain_memory_control%rowtype;
  c atum_private.brain_embedding_capabilities%rowtype;
  h_state text;
begin
  if p_status not in (400,401,403,404,422,429)
     or p_reason is null or length(p_reason) not between 1 and 80 then
    perform atum_private.brain_embedding_fail('brain_embedding_invalid');
  end if;
  select * into probe from atum_private.brain_embedding_operations where id=p_operation;
  if not found then perform atum_private.brain_embedding_fail('brain_embedding_not_found'); end if;
  select * into control from atum_private.brain_memory_control where owner=probe.owner for share;
  select * into c from atum_private.brain_embedding_capabilities
    where capability_sha256=probe.capability_sha256 for update;
  select * into o from atum_private.brain_embedding_operations where id=p_operation for update;
  if o.payload_sha256 is distinct from p_payload_sha256 then
    perform atum_private.brain_embedding_fail('brain_embedding_conflict');
  end if;
  if o.state='released' then return atum_private.brain_embedding_snapshot(o.id); end if;
  if o.state<>'dispatched' then perform atum_private.brain_embedding_fail('brain_embedding_state_conflict'); end if;
  select state into h_state from ledger.holds where id=o.hold_id for update;
  if h_state='open' then
    perform ledger.release(o.hold_id,'brain-embedding:' || o.id::text || ':clean-release');
  end if;
  update atum_private.brain_embedding_operations set
    state='released',suppress_result=true,reconciliation_reason=p_reason,
    closed_at=pg_catalog.clock_timestamp() where id=o.id;
  delete from atum_private.brain_embedding_item_claims where operation_id=o.id;
  update atum_private.brain_embedding_attempts set
    state='clean-rejected',reason=p_reason,closed_at=pg_catalog.clock_timestamp()
    where operation_id=o.id and attempt=1;
  return atum_private.brain_embedding_snapshot(o.id);
end $$;

create function atum_private.brain_embedding_mark_ambiguous(
  p_operation uuid,p_payload_sha256 text,p_reason text,
  p_provider_request_id text,p_response_sha256 text
) returns jsonb language plpgsql security definer set search_path='' as $$
declare
  probe atum_private.brain_embedding_operations%rowtype;
  o atum_private.brain_embedding_operations%rowtype;
  control atum_private.brain_memory_control%rowtype;
  c atum_private.brain_embedding_capabilities%rowtype;
begin
  if p_reason is null or length(p_reason) not between 1 and 80
     or (p_provider_request_id is not null and length(p_provider_request_id) not between 1 and 200)
     or (p_response_sha256 is not null and p_response_sha256 !~ '^[0-9a-f]{64}$') then
    perform atum_private.brain_embedding_fail('brain_embedding_invalid');
  end if;
  select * into probe from atum_private.brain_embedding_operations where id=p_operation;
  if not found then perform atum_private.brain_embedding_fail('brain_embedding_not_found'); end if;
  select * into control from atum_private.brain_memory_control where owner=probe.owner for share;
  select * into c from atum_private.brain_embedding_capabilities
    where capability_sha256=probe.capability_sha256 for update;
  select * into o from atum_private.brain_embedding_operations where id=p_operation for update;
  if o.payload_sha256 is distinct from p_payload_sha256 then
    perform atum_private.brain_embedding_fail('brain_embedding_conflict');
  end if;
  if p_provider_request_id is not null and exists(select 1
    from atum_private.brain_embedding_operations x
    where x.provider_request_id=p_provider_request_id and x.id<>o.id) then
    perform atum_private.brain_embedding_fail('brain_embedding_receipt_conflict');
  end if;
  if (o.provider_request_id is not null and o.provider_request_id is distinct from p_provider_request_id)
     or (o.response_sha256 is not null and o.response_sha256 is distinct from p_response_sha256) then
    perform atum_private.brain_embedding_fail('brain_embedding_receipt_conflict');
  end if;
  if o.state='dispatched' then
    update atum_private.brain_embedding_operations set
      state='reconciliation-pending',reconciliation_reason=p_reason,
      provider_request_id=p_provider_request_id,response_sha256=p_response_sha256
      where id=o.id;
    update atum_private.brain_embedding_attempts set
      state='ambiguous',reason=p_reason,provider_request_id=p_provider_request_id,
      response_sha256=p_response_sha256
      where operation_id=o.id and attempt=1;
  elsif o.state<>'reconciliation-pending' then
    return atum_private.brain_embedding_snapshot(o.id);
  end if;
  return atum_private.brain_embedding_snapshot(o.id);
end $$;

create function atum_private.brain_embedding_reconcile_release(
  p_operation uuid,p_reason text
) returns jsonb language plpgsql security definer set search_path='' as $$
declare
  probe atum_private.brain_embedding_operations%rowtype;
  o atum_private.brain_embedding_operations%rowtype;
  control atum_private.brain_memory_control%rowtype;
  c atum_private.brain_embedding_capabilities%rowtype;
  h_state text;
begin
  if p_reason is null or length(p_reason) not between 1 and 80 then
    perform atum_private.brain_embedding_fail('brain_embedding_invalid');
  end if;
  select * into probe from atum_private.brain_embedding_operations where id=p_operation;
  if not found then perform atum_private.brain_embedding_fail('brain_embedding_not_found'); end if;
  select * into control from atum_private.brain_memory_control where owner=probe.owner for share;
  select * into c from atum_private.brain_embedding_capabilities
    where capability_sha256=probe.capability_sha256 for update;
  select * into o from atum_private.brain_embedding_operations where id=p_operation for update;
  if o.state='released' then return atum_private.brain_embedding_snapshot(o.id); end if;
  if o.state<>'reconciliation-pending' or o.reconcile_after>pg_catalog.clock_timestamp() then
    perform atum_private.brain_embedding_fail('brain_embedding_reconcile_not_due');
  end if;
  select state into h_state from ledger.holds where id=o.hold_id for update;
  if h_state='open' then
    perform ledger.release(o.hold_id,'brain-embedding:' || o.id::text || ':uncertain-release');
  end if;
  delete from atum_private.brain_embedding_results where operation_id=o.id;
  update atum_private.brain_embedding_operations set
    state='released',suppress_result=true,reconciliation_reason=p_reason,
    charged_micro_protons=0,actual_micro_protons=null,atum_absorbed_micro_protons=null,
    closed_at=pg_catalog.clock_timestamp() where id=o.id;
  update atum_private.brain_embedding_attempts set
    state='released',reason=p_reason,closed_at=pg_catalog.clock_timestamp()
    where operation_id=o.id and attempt=1;
  return atum_private.brain_embedding_snapshot(o.id);
end $$;

create function atum_private.brain_embedding_result_ack(
  p_owner uuid,p_operation_key text,p_payload_sha256 text
) returns jsonb language plpgsql security definer set search_path='' as $$
declare
  control atum_private.brain_memory_control%rowtype;
  o atum_private.brain_embedding_operations%rowtype;
begin
  select * into control from atum_private.brain_memory_control where owner=p_owner for share;
  select * into o from atum_private.brain_embedding_operations
    where owner=p_owner and operation_key=p_operation_key for update;
  if not found or o.payload_sha256 is distinct from p_payload_sha256 then
    perform atum_private.brain_embedding_fail('brain_embedding_not_found');
  end if;
  if o.state<>'settled' or o.suppress_result then
    perform atum_private.brain_embedding_fail('brain_embedding_state_conflict');
  end if;
  if o.result_acknowledged_at is null then
    if not exists(select 1 from atum_private.brain_embedding_results where operation_id=o.id) then
      perform atum_private.brain_embedding_fail('brain_embedding_result_missing');
    end if;
    delete from atum_private.brain_embedding_results where operation_id=o.id;
    if o.purpose='query' then
      -- Query embeddings are paid fresh work after their transport/result replay
      -- window. Index claims remain permanent so stored document vectors cannot
      -- be purchased twice under a reshaped batch.
      delete from atum_private.brain_embedding_item_claims where operation_id=o.id;
    end if;
    update atum_private.brain_embedding_operations set
      result_acknowledged_at=pg_catalog.clock_timestamp() where id=o.id;
  end if;
  return atum_private.brain_embedding_snapshot(o.id);
end $$;

-- Revocation is a trusted-runtime operation. Undispatched work releases exactly
-- once; a dispatched operation retains its hold for evidence/bounded reconciliation.
create function atum_private.brain_embedding_capability_revoke(
  p_capability_sha256 text,p_reason text
) returns jsonb language plpgsql security definer set search_path='' as $$
declare
  probe atum_private.brain_embedding_capabilities%rowtype;
  c atum_private.brain_embedding_capabilities%rowtype;
  control atum_private.brain_memory_control%rowtype;
  o atum_private.brain_embedding_operations%rowtype;
  h_state text;
begin
  if p_reason is null or length(p_reason) not between 1 and 80 then
    perform atum_private.brain_embedding_fail('brain_embedding_invalid');
  end if;
  select * into probe from atum_private.brain_embedding_capabilities
    where capability_sha256=p_capability_sha256;
  if not found then perform atum_private.brain_embedding_fail('brain_embedding_not_found'); end if;
  select * into control from atum_private.brain_memory_control where owner=probe.owner for share;
  select * into c from atum_private.brain_embedding_capabilities
    where capability_sha256=p_capability_sha256 for update;
  if c.revoked_at is null then
    update atum_private.brain_embedding_capabilities set
      revoked_at=pg_catalog.clock_timestamp(),revoke_reason=p_reason
      where capability_sha256=p_capability_sha256 returning * into c;
  elsif c.revoke_reason<>p_reason then
    perform atum_private.brain_embedding_fail('brain_embedding_conflict');
  end if;
  select * into o from atum_private.brain_embedding_operations
    where capability_sha256=p_capability_sha256 for update;
  if found and o.state in ('queued','reserved') then
    if o.hold_id is not null then
      select state into h_state from ledger.holds where id=o.hold_id for update;
      if h_state='open' then
        perform ledger.release(o.hold_id,'brain-embedding:' || o.id::text || ':capability-release');
      end if;
    end if;
    update atum_private.brain_embedding_operations set
      state='cancelled',cancellation_requested=true,suppress_result=true,
      cancellation_reason=p_reason,closed_at=pg_catalog.clock_timestamp() where id=o.id;
    delete from atum_private.brain_embedding_item_claims where operation_id=o.id;
  elsif found and o.state in ('dispatched','reconciliation-pending','evidence-recorded') then
    update atum_private.brain_embedding_operations set
      cancellation_requested=true,suppress_result=true,cancellation_reason=p_reason where id=o.id;
  end if;
  return pg_catalog.jsonb_build_object('state','revoked','operation',o.id);
end $$;

-- Off/Forget runs while the control row is already locked. This trigger takes
-- operation rows in UUID order, then closes ledger holds, preserving the global
-- control -> operation -> ledger ordering.
create function atum_private.brain_embedding_control_cancel() returns trigger
language plpgsql security definer set search_path='' as $$
declare
  o atum_private.brain_embedding_operations%rowtype;
  h_state text;
begin
  if new.state='on' then return new; end if;
  for o in select * from atum_private.brain_embedding_operations
    where owner=new.owner and state in ('queued','reserved','dispatched','reconciliation-pending','evidence-recorded')
    order by id for update
  loop
    if o.state in ('queued','reserved') then
      if o.hold_id is not null then
        select state into h_state from ledger.holds where id=o.hold_id for update;
        if h_state='open' then
          perform ledger.release(o.hold_id,'brain-embedding:' || o.id::text || ':control-release');
        end if;
      end if;
      update atum_private.brain_embedding_operations set
        state='cancelled',cancellation_requested=true,suppress_result=true,
        cancellation_reason='memory_' || new.state,closed_at=pg_catalog.clock_timestamp()
        where id=o.id;
      delete from atum_private.brain_embedding_item_claims where operation_id=o.id;
      update atum_private.brain_embedding_attempts set
        state='cancelled',reason='memory_' || new.state,closed_at=pg_catalog.clock_timestamp()
        where operation_id=o.id and attempt=1;
    else
      update atum_private.brain_embedding_operations set
        cancellation_requested=true,suppress_result=true,
        cancellation_reason='memory_' || new.state where id=o.id;
    end if;
    delete from atum_private.brain_embedding_results where operation_id=o.id;
  end loop;
  -- Off followed by On has a new revision and must not resurrect a result from
  -- the earlier revision. Forget has the same deletion plus its external tombstone.
  update atum_private.brain_embedding_operations set
    cancellation_requested=true,suppress_result=true,
    cancellation_reason=coalesce(cancellation_reason,'memory_' || new.state)
    where owner=new.owner and state='settled';
  delete from atum_private.brain_embedding_results where owner=new.owner;
  return new;
end $$;
create trigger brain_embedding_control_cancel
after insert or update of state,revision on atum_private.brain_memory_control
for each row execute function atum_private.brain_embedding_control_cancel();

-- Mandatory exclusions: old gateway/operator sweep callers keep the same
-- signatures and behavior for every non-embedding hold, but cannot close a hold
-- whose lifecycle belongs to the embedding operation state machine.
create or replace function ledger.release_stale_holds(p_older_than interval,p_limit integer)
returns integer language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare
  h ledger.holds;
  n integer := 0;
begin
  if p_older_than is null or p_older_than < interval '5 minutes' then
    perform ledger._fail('ledger_invalid_argument');
  end if;
  for h in
    select candidate.* from ledger.holds candidate
    where candidate.state='open' and candidate.created_at<now()-p_older_than
      and not exists(select 1 from atum_private.brain_embedding_operations embedding
        where embedding.hold_id=candidate.id)
    order by candidate.created_at
    limit least(greatest(coalesce(p_limit,100),1),1000)
    for update of candidate skip locked
  loop
    perform ledger._release(h,gen_random_uuid(),'stale:' || h.id::text,
      ledger._fingerprint(jsonb_build_array('release',h.id)));
    n := n+1;
  end loop;
  return n;
end $$;

create or replace function ledger.settle_stale_usage_hold(p_older_than interval)
returns uuid language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare
  h ledger.holds;
begin
  if p_older_than is null or p_older_than < interval '5 minutes' then
    perform ledger._fail('ledger_invalid_argument');
  end if;
  for h in
    select candidate.* from ledger.holds candidate
    where candidate.state='open' and candidate.purpose='usage'
      and candidate.created_at<now()-p_older_than
      and not exists(select 1 from atum_private.brain_embedding_operations embedding
        where embedding.hold_id=candidate.id)
    order by candidate.created_at limit 20
    for update of candidate skip locked
  loop
    begin
      perform ledger.settle_usage(h.id,h.amount,'stale-settle:' || h.id::text);
      return h.id;
    exception when others then
      continue;
    end;
  end loop;
  return null;
end $$;

revoke all on function
  atum_private.brain_embedding_fail(text),
  atum_private.brain_embedding_sha256(text),
  atum_private.brain_embedding_snapshot(uuid),
  atum_private.brain_embedding_capability_bind(uuid,text,text,bigint,text,text,text,text,text,bigint,timestamptz),
  atum_private.brain_embedding_admit(text,text,text[],integer,integer,bigint,text,text,text,integer,text,numeric,text,integer,integer),
  atum_private.brain_embedding_mark_dispatched(uuid,text),
  atum_private.brain_embedding_record_evidence(uuid,text,text,text,integer,integer,numeric,text,jsonb),
  atum_private.brain_embedding_result_for_publish(uuid,text),
  atum_private.brain_embedding_clean_rejection(uuid,text,integer,text),
  atum_private.brain_embedding_mark_ambiguous(uuid,text,text,text,text),
  atum_private.brain_embedding_reconcile_release(uuid,text),
  atum_private.brain_embedding_result_ack(uuid,text,text),
  atum_private.brain_embedding_capability_revoke(text,text),
  atum_private.brain_embedding_control_cancel()
from public,anon,authenticated,service_role,ledger_service;
grant execute on function
  atum_private.brain_embedding_capability_bind(uuid,text,text,bigint,text,text,text,text,text,bigint,timestamptz),
  atum_private.brain_embedding_result_ack(uuid,text,text),
  atum_private.brain_embedding_capability_revoke(text,text)
to service_role;
grant execute on function
  atum_private.brain_embedding_admit(text,text,text[],integer,integer,bigint,text,text,text,integer,text,numeric,text,integer,integer),
  atum_private.brain_embedding_mark_dispatched(uuid,text),
  atum_private.brain_embedding_record_evidence(uuid,text,text,text,integer,integer,numeric,text,jsonb),
  atum_private.brain_embedding_result_for_publish(uuid,text),
  atum_private.brain_embedding_clean_rejection(uuid,text,integer,text),
  atum_private.brain_embedding_mark_ambiguous(uuid,text,text,text,text),
  atum_private.brain_embedding_reconcile_release(uuid,text)
to service_role,ledger_service;
grant usage on schema atum_private to service_role,ledger_service;

commit;
