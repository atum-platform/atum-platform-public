-- Payment Authority Contract v1 — Wave P1 (SQL foundation).
--
-- Adds server-owned managed-selection affirmation (`atum_private.agent_managed_selections`),
-- host profile commitment (`atum_private.agent_runtime_hosts.payment_authority_profile`),
-- fleet cleanup arming policy (`atum_private.payment_authority_policy`),
-- single-snapshot (`REPEATABLE READ`) decision & key-release RPCs (`atum.host_payment_authority`,
-- `atum.host_key_release`), host commitment/floor/arming RPCs, fenced explicit withdrawal
-- (`atum.agent_managed_selection_withdraw`), Work-safe clearing trigger `WHEN` clauses,
-- withdraw-only triggers on route/choice changes, and guarded marker-replace patches on
-- `atum.matrix_model_destination_write_pre_0336` and `atum.agent_home_owner_model_choice_write`
-- (including Binding Amendment A: `cloud_owner_serial(p_owner)` before the exclusive
-- `atum.model-choice` lock to serialize with 0604/0384 occurrence dispatch).
--
-- Rollback: supabase/rollbacks/0637_payment_authority_v1.down.sql.
begin;
set local lock_timeout = '5s';

-- Refuse to run if any predecessor body has drifted from the verified PG 17 baseline.
do $guard$
declare
  predecessor record;
  actual_md5 text;
begin
  for predecessor in select * from (values
    ('atum.matrix_model_destination_write_pre_0336(uuid,uuid,jsonb)', 'c3e0743f2475b10f0bb2dbcaeb6f8d0e'),
    ('atum.agent_home_owner_model_choice_write(uuid,uuid,jsonb)', '7218710c6383a0da0a1abf7057729a7a'),
    ('atum.matrix_model_choice_write(uuid,uuid,jsonb)', '83a2a5b00f0078d38fbcad9e4bfd6276'),
    ('atum.host_model_key_check(uuid,uuid,text,uuid,uuid,bigint)', '45ab0b9e75766de5d0acb21e0a4ca5b3'),
    ('atum.host_model_selection(uuid,uuid,text,uuid,uuid,bigint)', '6dfa6690e00ff6b608ed66b6f101a3a6'),
    ('atum.host_model_selection(uuid,uuid,text,uuid,uuid,bigint,text)', '6391527ffab8711296e075354a7b9eb9')
  ) expected(signature, body_hash) loop
    select md5(prosrc) into actual_md5
    from pg_catalog.pg_proc
    where oid = to_regprocedure(predecessor.signature);
    if actual_md5 is distinct from predecessor.body_hash then
      raise exception '0637 predecessor drift: % (expected %, got %)',
        predecessor.signature, predecessor.body_hash, actual_md5;
    end if;
  end loop;
end $guard$;

-- 1. Affirmation record (starts empty; cascades on account deletion via matrix_model_destination_state).
create table atum_private.agent_managed_selections (
  owner uuid not null,
  agent uuid not null,
  state text not null check (state in ('active', 'withdrawn')),
  model text not null,
  effort text not null,
  revision bigint not null check (revision between 1 and 9007199254740991),
  request_id uuid not null,
  source text not null check (source in ('owner_choice', 'home_choice', 'ledger_proof')),
  withdrawn_reason text check (
    withdrawn_reason is null or withdrawn_reason in ('route_changed', 'choice_changed', 'owner_withdrawn')
  ),
  affirmed_at timestamptz not null,
  updated_at timestamptz not null default clock_timestamp(),
  primary key (owner, agent),
  foreign key (owner, agent)
    references atum_private.matrix_model_destination_state(owner, agent)
    on delete cascade,
  check ((state = 'withdrawn') = (withdrawn_reason is not null))
);
create index agent_managed_selections_agent_idx
  on atum_private.agent_managed_selections(agent);
alter table atum_private.agent_managed_selections enable row level security;
revoke all on atum_private.agent_managed_selections
  from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;

-- 2. Fleet cleanup arming policy singleton (starts unarmed).
create table atum_private.payment_authority_policy (
  singleton boolean primary key default true check (singleton),
  cleanup_armed boolean not null default false,
  armed_at timestamptz,
  check (cleanup_armed = (armed_at is not null))
);
insert into atum_private.payment_authority_policy(singleton, cleanup_armed, armed_at)
  values (true, false, null);
alter table atum_private.payment_authority_policy enable row level security;
revoke all on atum_private.payment_authority_policy
  from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;

-- 3. Host profile commitment column (nullable; preserved by agent_runtime_host_register upserts).
alter table atum_private.agent_runtime_hosts
  add column payment_authority_profile text
  check (payment_authority_profile is null or payment_authority_profile = 'atum.payment-authority/1');

-- 4. Private helper: affirm a managed selection (called only by the two fenced writers).
create function atum_private.agent_managed_selection_affirm(
  p_owner uuid,
  p_agent uuid,
  p_model text,
  p_effort text,
  p_request_id uuid,
  p_source text
) returns void
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_now timestamptz := clock_timestamp();
begin
  if p_owner is null or p_agent is null
    or coalesce(p_model, '') = '' or coalesce(p_effort, '') = ''
    or p_request_id is null
    or coalesce(p_source, '') not in ('owner_choice', 'home_choice', 'ledger_proof') then
    raise exception 'matrix_invalid';
  end if;
  insert into atum_private.agent_managed_selections(
    owner, agent, state, model, effort, revision, request_id, source,
    withdrawn_reason, affirmed_at, updated_at
  ) values (
    p_owner, p_agent, 'active', p_model, p_effort, 1, p_request_id, p_source,
    null, v_now, v_now
  )
  on conflict (owner, agent) do update set
    state = 'active',
    model = excluded.model,
    effort = excluded.effort,
    revision = atum_private.agent_managed_selections.revision + 1,
    request_id = excluded.request_id,
    source = excluded.source,
    withdrawn_reason = null,
    affirmed_at = excluded.affirmed_at,
    updated_at = excluded.updated_at;
end $$;

-- 5. Withdraw-only triggers (R-A5).
create function atum_private.agent_managed_selection_withdraw_route() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  update atum_private.agent_managed_selections
    set state = 'withdrawn',
        withdrawn_reason = 'route_changed',
        revision = revision + 1,
        updated_at = clock_timestamp()
    where owner = new.owner and agent = new.agent and state = 'active';
  return null;
end $$;

create function atum_private.agent_managed_selection_withdraw_choice() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  update atum_private.agent_managed_selections
    set state = 'withdrawn',
        withdrawn_reason = 'choice_changed',
        revision = revision + 1,
        updated_at = clock_timestamp()
    where owner = old.owner and agent = old.agent and state = 'active';
  return null;
end $$;

create trigger agent_managed_selection_withdraw_subscription
  after insert or update on atum_private.matrix_subscription_model_choices
  for each row execute function atum_private.agent_managed_selection_withdraw_route();

create trigger agent_managed_selection_withdraw_chatgpt
  after insert or update on atum_private.matrix_chatgpt_model_choices
  for each row execute function atum_private.agent_managed_selection_withdraw_route();

create trigger agent_managed_selection_withdraw_choice_update
  after update on atum_private.matrix_model_choices
  for each row when (old.model is distinct from new.model or old.effort is distinct from new.effort)
  execute function atum_private.agent_managed_selection_withdraw_choice();

create trigger agent_managed_selection_withdraw_choice_delete
  after delete on atum_private.matrix_model_choices
  for each row execute function atum_private.agent_managed_selection_withdraw_choice();

-- 6. Recreate the two clearing triggers with WHEN (new.work_selection is null) (§3.2).
drop trigger matrix_subscription_choice_clear on atum_private.matrix_model_choices;
create trigger matrix_subscription_choice_clear after insert or update
  on atum_private.matrix_model_choices
  for each row when (new.work_selection is null)
  execute function atum_private.matrix_subscription_choice_clear();

drop trigger matrix_atum_choice_clear_chatgpt on atum_private.matrix_model_choices;
create trigger matrix_atum_choice_clear_chatgpt after insert or update
  on atum_private.matrix_model_choices
  for each row when (new.work_selection is null)
  execute function atum_private.matrix_atum_choice_clear_chatgpt();

-- 7. Marker-replace patches for the two affirming writers (exact single-occurrence assertions).
do $patch$
declare
  v_def text;
  v_target text;
  v_replacement text;
  v_hits integer;
  v_patched text;
begin
  -- 7a. Patch atum.matrix_model_destination_write_pre_0336(uuid,uuid,jsonb).
  select pg_catalog.pg_get_functiondef(
    'atum.matrix_model_destination_write_pre_0336(uuid,uuid,jsonb)'::regprocedure
  ) into v_def;
  v_target := $m$    insert into atum_private.matrix_model_choices(owner,agent,revision,model,effort,policy_digest)
      values(p_owner,p_agent,1,candidate.alias,v_effort,mp.policy_digest)
      on conflict(owner,agent) do update set revision=atum_private.matrix_model_choices.revision+1,
        model=excluded.model,effort=excluded.effort,policy_digest=excluded.policy_digest,updated_at=clock_timestamp();$m$;
  v_replacement := v_target || E'\n' ||
    $m$    perform atum_private.agent_managed_selection_affirm(p_owner,p_agent,candidate.alias,v_effort,v_request,'owner_choice');$m$;
  v_hits := (length(v_def) - length(replace(v_def, v_target, ''))) / length(v_target);
  if v_hits <> 1 then
    raise exception '0637 patch failed: destination writer target count %', v_hits;
  end if;
  v_patched := replace(v_def, v_target, v_replacement);
  execute v_patched;

  -- 7b. Patch atum.agent_home_owner_model_choice_write(uuid,uuid,jsonb):
  --     (i) Binding Amendment A: cloud_owner_serial(p_owner) then exclusive model-choice lock
  --         before placement lock & revision read.
  --     (ii) Affirm after agent_home_apply_choice when home is cloud and source is atum.
  select pg_catalog.pg_get_functiondef(
    'atum.agent_home_owner_model_choice_write(uuid,uuid,jsonb)'::regprocedure
  ) into v_def;

  v_target := $m$  select * into p from atum_private.agent_home_placements where owner_principal=p_owner and agent_principal=p_agent for update;$m$;
  v_replacement := $m$  if not atum_private.cloud_owner_serial(p_owner) then
    raise exception 'agent_home_denied' using errcode='42501'; end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.model-choice:'||p_agent::text,0));$m$
    || E'\n' || v_target;
  v_hits := (length(v_def) - length(replace(v_def, v_target, ''))) / length(v_target);
  if v_hits <> 1 then
    raise exception '0637 patch failed: direct home lock target count %', v_hits;
  end if;
  v_patched := replace(v_def, v_target, v_replacement);

  v_target := $m$    v_revision:=atum_private.agent_home_apply_choice(p_owner,p_agent,v_choice);$m$;
  v_replacement := v_target || E'\n' ||
    $m$    if p.location_kind='cloud' and v_choice->>'source'='atum' then
      perform atum_private.agent_managed_selection_affirm(p_owner,p_agent,v_choice->>'model',v_choice->>'effort',v_request,'home_choice');
    end if;$m$;
  v_hits := (length(v_patched) - length(replace(v_patched, v_target, ''))) / length(v_target);
  if v_hits <> 1 then
    raise exception '0637 patch failed: direct home affirm target count %', v_hits;
  end if;
  v_patched := replace(v_patched, v_target, v_replacement);
  execute v_patched;
end $patch$;

-- 8. Explicit fenced withdrawal (R-A6; service_role only).
create function atum.agent_managed_selection_withdraw(
  p_owner uuid,
  p_agent uuid,
  p_input jsonb
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_request uuid;
  v_expected bigint;
  v_hash text;
  v_gate jsonb;
  v_mc atum_private.matrix_model_choices;
  v_now timestamptz := clock_timestamp();
  v_result jsonb;
begin
  if p_input is null or jsonb_typeof(p_input) <> 'object'
    or (select array_agg(k order by k) from jsonb_object_keys(p_input) k)
       is distinct from array['expectedRevision', 'profile', 'requestId']
    or p_input->>'profile' is distinct from 'atum.payment-authority/1'
    or coalesce(p_input->>'requestId', '') !~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
    or jsonb_typeof(p_input->'expectedRevision') <> 'number'
    or coalesce(p_input->>'expectedRevision', '') !~ '^(0|[1-9][0-9]{0,15})$'
    or (p_input->>'expectedRevision')::numeric > 9007199254740991 then
    raise exception 'matrix_invalid';
  end if;

  v_request := (p_input->>'requestId')::uuid;
  v_expected := (p_input->>'expectedRevision')::bigint;
  v_hash := encode(extensions.digest(convert_to(p_input::text, 'utf8'), 'sha256'), 'hex');

  v_gate := atum_private.matrix_model_destination_gate(p_owner, p_agent, v_request, v_hash, v_expected);
  if v_gate is not null then
    return coalesce(v_gate->'_replay', v_gate);
  end if;

  -- Preserve row order: touch/lock managed row first, then affirmation row.
  select * into v_mc from atum_private.matrix_model_choices
    where owner = p_owner and agent = p_agent for share;

  insert into atum_private.matrix_model_destination_state(owner, agent, revision)
    values (p_owner, p_agent, 1)
    on conflict (owner, agent) do update
      set revision = atum_private.matrix_model_destination_state.revision + 1,
          updated_at = v_now;

  update atum_private.agent_managed_selections
    set state = 'withdrawn',
        withdrawn_reason = 'owner_withdrawn',
        revision = revision + 1,
        request_id = v_request,
        updated_at = v_now
    where owner = p_owner and agent = p_agent;

  if not found and v_mc.owner is not null then
    insert into atum_private.agent_managed_selections(
      owner, agent, state, model, effort, revision, request_id, source,
      withdrawn_reason, affirmed_at, updated_at
    ) values (
      p_owner, p_agent, 'withdrawn', v_mc.model, v_mc.effort, 1, v_request, 'owner_choice',
      'owner_withdrawn', v_now, v_now
    );
  end if;

  v_result := atum_private.matrix_model_destination_snapshot(p_owner, p_agent);
  insert into atum_private.matrix_model_destination_requests(
    owner, request_id, agent, request_hash, result
  ) values (
    p_owner, v_request, p_agent, v_hash, v_result
  );
  return v_result;
end $$;

-- 9. Shared single-snapshot decision core (§3.3, §14.3).
create function atum_private.host_payment_authority_core(
  p_computer uuid,
  p_incarnation uuid,
  p_digest text,
  p_owner uuid,
  p_agent uuid,
  p_generation bigint
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_sel jsonb;
  v_provider text;
  v_resolved jsonb;
  v_sub atum_private.matrix_subscription_model_choices;
  v_pc atum_private.provider_connections;
  v_mc atum_private.matrix_model_choices;
  v_aff atum_private.agent_managed_selections;
  v_cat atum_private.matrix_model_catalog;
  v_denial text;
  v_selection_revision bigint;
  v_cleanup_armed boolean;
  v_stop_created_at timestamptz;
  v_epoch bigint;
  v_route text;
  v_decision text;
  v_reason text;
  v_provenance text;
  v_grant jsonb := null;
  v_managed_key boolean := false;
  v_grant_fields text[];
  v_grant_key text;
  v_decision_fields text[];
  v_decision_id text;
begin
  if current_setting('transaction_isolation') is distinct from 'repeatable read' then
    raise exception 'payment_authority_isolation_required' using errcode = '25001';
  end if;
  if p_computer is null or p_incarnation is null or p_digest is null
    or p_owner is null or p_agent is null or p_generation is null then
    raise exception 'runtime_binding_invalid';
  end if;

  -- Lock order (§3.3): (1) shared model-choice, (2) shared answering, (3) selection/resolver
  -- rows in share mode, (4) managed row then affirmation row.
  perform pg_advisory_xact_lock_shared(hashtextextended('atum.model-choice:' || p_agent::text, 0));
  perform pg_advisory_xact_lock_shared(hashtextextended('atum.answering:' || p_agent::text, 0));

  v_sel := atum.host_model_selection(
    p_computer, p_incarnation, p_digest, p_owner, p_agent, p_generation
  );
  v_provider := v_sel->>'provider';

  select revision into v_selection_revision
    from atum_private.matrix_model_destination_state
    where owner = p_owner and agent = p_agent for share;
  v_selection_revision := coalesce(v_selection_revision, 0);

  select cleanup_armed into v_cleanup_armed
    from atum_private.payment_authority_policy
    where singleton for share;
  v_cleanup_armed := coalesce(v_cleanup_armed, false);

  select created_at into v_stop_created_at
    from atum_private.hermes_payer_stops
    where payer = p_owner for share;

  if v_provider = 'opencode-go' then
    select * into v_sub from atum_private.matrix_subscription_model_choices
      where owner = p_owner and agent = p_agent and provider = 'opencode_go' for share;
    select * into v_pc from atum_private.provider_connections
      where owner = p_owner and provider = 'opencode_go' for share;
    v_resolved := atum_private.matrix_model_grant_resolve(p_owner, p_agent);
    v_route := 'plan';
    v_provenance := 'n/a';
    if v_resolved->>'source' = 'opencode_go'
      and v_resolved->>'state' = 'active'
      and v_sub.owner is not null
      and v_pc.state = 'connected'
      and v_pc.connected_at is not null
      and v_sub.connection_revision = v_pc.revision then
      v_epoch := round(extract(epoch from v_pc.connected_at) * 1000000)::bigint;
      v_decision := 'authorized';
      v_reason := null;
      v_grant := jsonb_build_object(
        'kind', 'plan',
        'revision', v_pc.revision,
        'epoch', v_epoch
      );
      v_managed_key := false;
    else
      v_decision := 'denied';
      v_reason := 'plan_unavailable';
      v_grant := null;
      v_managed_key := false;
    end if;

  elsif v_provider = 'openrouter' and (v_sel ? 'subscription_fallback') then
    v_route := 'plan';
    v_decision := 'denied';
    v_reason := 'plan_unavailable';
    v_provenance := 'n/a';
    v_grant := null;
    v_managed_key := false;

  elsif v_provider = 'openrouter_free' then
    select * into v_sub from atum_private.matrix_subscription_model_choices
      where owner = p_owner and agent = p_agent and provider = 'openrouter_free' for share;
    select * into v_pc from atum_private.provider_connections
      where owner = p_owner and provider = 'openrouter_free' for share;
    v_resolved := atum_private.matrix_model_grant_resolve(p_owner, p_agent);
    v_route := 'free';
    v_provenance := 'n/a';
    if v_resolved->>'source' = 'openrouter_free'
      and v_resolved->>'state' = 'active'
      and v_sub.owner is not null
      and v_pc.state = 'connected'
      and v_pc.connected_at is not null
      and v_pc.key_hash is not null
      and v_sub.connection_revision = v_pc.revision then
      v_epoch := round(extract(epoch from v_pc.connected_at) * 1000000)::bigint;
      v_decision := 'authorized';
      v_reason := null;
      v_grant := jsonb_build_object(
        'kind', 'free',
        'revision', v_pc.revision,
        'epoch', v_epoch,
        'credentialDigest', v_pc.key_hash
      );
      v_managed_key := false;
    else
      v_decision := 'denied';
      v_reason := 'plan_unavailable';
      v_grant := null;
      v_managed_key := false;
    end if;

  elsif v_provider = 'openrouter' then
    perform 1 from atum_private.matrix_subscription_model_choices
      where owner = p_owner and agent = p_agent for share;
    if found then
      v_route := 'unsupported';
      v_decision := 'denied';
      v_reason := 'route_unsupported';
      v_provenance := 'n/a';
      v_grant := null;
      v_managed_key := false;
    else
      perform 1 from atum_private.matrix_chatgpt_model_choices
        where owner = p_owner and agent = p_agent for share;
      if found then
        v_route := 'unsupported';
        v_decision := 'denied';
        v_reason := 'route_unsupported';
        v_provenance := 'n/a';
        v_grant := null;
        v_managed_key := false;
      else
        -- Row order: managed row first, affirmation row second.
        select * into v_mc from atum_private.matrix_model_choices
          where owner = p_owner and agent = p_agent for share;
        select * into v_aff from atum_private.agent_managed_selections
          where owner = p_owner and agent = p_agent for share;

        v_route := 'managed';
        if v_mc.owner is null then
          if v_aff.state = 'withdrawn' then
            v_decision := 'denied';
            v_reason := 'selection_withdrawn';
            v_provenance := 'withdrawn';
          else
            v_decision := 'denied';
            v_reason := 'selection_required';
            v_provenance := 'none';
          end if;
          v_grant := null;
          v_managed_key := false;
        elsif v_aff.owner is null then
          v_decision := 'denied';
          v_reason := 'provenance_unknown';
          v_provenance := 'unknown';
          v_grant := null;
          v_managed_key := false;
        elsif v_aff.state = 'withdrawn' then
          v_decision := 'denied';
          v_reason := 'selection_withdrawn';
          v_provenance := 'withdrawn';
          v_grant := null;
          v_managed_key := false;
        elsif v_mc.model is distinct from v_aff.model
          or v_mc.effort is distinct from v_aff.effort
          or v_sel->>'model' is distinct from v_aff.model
          or v_sel->>'effort' is distinct from v_aff.effort then
          v_decision := 'denied';
          v_reason := 'provenance_unknown';
          v_provenance := 'unknown';
          v_grant := null;
          v_managed_key := false;
        else
          v_provenance := 'affirmed';
          v_grant := jsonb_build_object(
            'kind', 'managed_selection',
            'revision', v_aff.revision
          );
          if v_stop_created_at is not null then
            v_decision := 'denied';
            v_reason := 'payer_stopped';
            v_managed_key := false;
          else
            v_denial := atum_private.matrix_model_eligibility(
              p_owner, p_agent, v_mc.model, v_mc.model
            );
            select * into v_cat from atum_private.matrix_model_catalog
              where alias = v_mc.model and active for share;
            if v_denial is not null
              or v_cat.alias is null
              or not (v_cat.efforts @> jsonb_build_array(v_mc.effort)) then
              v_decision := 'denied';
              v_reason := 'managed_ineligible';
              v_managed_key := false;
            else
              v_decision := 'authorized';
              v_reason := null;
              v_managed_key := true;
            end if;
          end if;
        end if;
      end if;
    end if;

  else
    v_route := 'unsupported';
    v_decision := 'denied';
    v_reason := 'route_unsupported';
    v_provenance := 'n/a';
    v_grant := null;
    v_managed_key := false;
  end if;

  -- Fingerprints computed in SQL only (§3.3 + §14.3 Free credentialDigest included).
  v_grant_fields := array[
    'atum.payment-authority/1',
    lower(p_computer::text),
    lower(p_incarnation::text),
    lower(p_owner::text),
    lower(p_agent::text),
    p_generation::text,
    v_route,
    coalesce(v_grant->>'kind', ''),
    coalesce(v_grant->>'revision', ''),
    coalesce(v_grant->>'epoch', ''),
    coalesce(v_grant->>'credentialDigest', ''),
    coalesce(v_sel->>'provider', ''),
    coalesce(v_sel->>'model', ''),
    coalesce(v_sel->>'effort', '')
  ];
  v_grant_key := encode(
    sha256(convert_to(array_to_string(v_grant_fields, E'\x1f', ''), 'utf8')),
    'hex'
  );

  v_decision_fields := v_grant_fields || array[
    v_decision,
    coalesce(v_reason, ''),
    v_provenance,
    v_selection_revision::text,
    coalesce(round(extract(epoch from v_stop_created_at) * 1000000)::bigint::text, '')
  ];
  v_decision_id := encode(
    sha256(convert_to(array_to_string(v_decision_fields, E'\x1f', ''), 'utf8')),
    'hex'
  );

  return jsonb_build_object(
    'profile', 'atum.payment-authority/1',
    'binding', jsonb_build_object(
      'owner', lower(p_owner::text),
      'agent', lower(p_agent::text),
      'generation', p_generation
    ),
    'route', v_route,
    'decision', v_decision,
    'reason', v_reason,
    'provenance', v_provenance,
    'selectionRevision', v_selection_revision,
    'grant', v_grant,
    'managedKey', v_managed_key,
    'selection', v_sel,
    'cleanupArmed', v_cleanup_armed,
    'ttlSeconds', 120,
    'grantKey', v_grant_key,
    'decisionId', v_decision_id
  );
end $$;

-- 10. Public decision RPC (bridge + service_role).
create function atum.host_payment_authority(
  p_computer uuid,
  p_incarnation uuid,
  p_digest text,
  p_owner uuid,
  p_agent uuid,
  p_generation bigint
) returns jsonb
language sql security definer set search_path = pg_catalog, pg_temp as $$
  select atum_private.host_payment_authority_core(
    p_computer, p_incarnation, p_digest, p_owner, p_agent, p_generation
  )
$$;

-- 11. Public key-release RPC (§3.4; billing login + service_role).
create function atum.host_key_release(
  p_computer uuid,
  p_incarnation uuid,
  p_digest text,
  p_owner uuid,
  p_agent uuid,
  p_generation bigint,
  p_purpose text,
  p_decision text
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_profile text;
  v_armed boolean;
  v_auth jsonb;
  v_stopped boolean;
  v_key atum_private.hermes_usage_keys;
begin
  if current_setting('transaction_isolation') is distinct from 'repeatable read' then
    raise exception 'payment_authority_isolation_required' using errcode = '25001';
  end if;
  if p_purpose is null or p_purpose not in ('chat', 'video') then
    raise exception 'runtime_invalid';
  end if;

  if p_purpose = 'video' then
    if p_decision is not null then
      raise exception 'runtime_invalid';
    end if;
    perform atum.host_model_key_check(
      p_computer, p_incarnation, p_digest, p_owner, p_agent, p_generation
    );
    return jsonb_build_object('scope', 'video');
  end if;

  -- Un-negotiated (legacy) chat pull.
  if p_decision is null then
    perform atum.host_model_key_check(
      p_computer, p_incarnation, p_digest, p_owner, p_agent, p_generation
    );
    select h.payment_authority_profile into v_profile
      from atum_private.agent_runtime_hosts h
      where h.computer = p_computer for share;
    select p.cleanup_armed into v_armed
      from atum_private.payment_authority_policy p
      where p.singleton for share;
    if v_profile is not null or coalesce(v_armed, false) then
      return jsonb_build_object('scope', 'company_only');
    end if;
    return jsonb_build_object('scope', 'legacy');
  end if;

  -- Negotiated chat pull.
  if p_decision !~ '^[a-f0-9]{64}$' then
    raise exception 'runtime_invalid';
  end if;

  -- Shared decision core validates binding (raising runtime_binding_invalid on failure)
  -- and evaluates payment authority in the same REPEATABLE READ snapshot.
  v_auth := atum_private.host_payment_authority_core(
    p_computer, p_incarnation, p_digest, p_owner, p_agent, p_generation
  );

  -- Typed codes in strict §3.4 precedence order:
  -- binding_denied (exception above), payer_stopped, payment_authority_denied,
  -- payment_authority_changed, key_not_provisioned, key_disabled, key_cap_unconfirmed.
  perform 1 from atum_private.hermes_payer_stops s
    where s.payer = p_owner for share;
  v_stopped := found;
  if v_stopped or v_auth->>'reason' = 'payer_stopped' then
    return jsonb_build_object('code', 'payer_stopped');
  end if;

  if v_auth->>'decision' is distinct from 'authorized'
    or coalesce((v_auth->>'managedKey')::boolean, false) is not true then
    return jsonb_build_object('code', 'payment_authority_denied');
  end if;

  if v_auth->>'decisionId' is distinct from p_decision then
    return jsonb_build_object('code', 'payment_authority_changed');
  end if;

  select * into v_key
    from atum_private.hermes_usage_keys k
    where k.payer = p_owner
      and k.purpose = 'chat'
      and k.audience_type = 'owner'
      and (k.state->>'final')::boolean is not true
    for share;

  if not found or v_key.sealed_key is null then
    return jsonb_build_object('code', 'key_not_provisioned');
  end if;

  if (v_key.state->>'provider_disabled')::boolean is distinct from false
    or v_key.state->>'disable_reason' is not null then
    return jsonb_build_object('code', 'key_disabled');
  end if;

  if v_key.state->>'applied_rev' is null
    or v_key.state->>'applied_rev' !~ '^[0-9]+$' then
    return jsonb_build_object('code', 'key_cap_unconfirmed');
  end if;

  return jsonb_build_object(
    'scope', 'managed',
    'keyHash', v_key.key_hash
  );
end $$;

-- 12. Host profile commit, floor read, and operator fleet arming (§3.5).
create function atum.host_payment_authority_commit(
  p_computer uuid,
  p_incarnation uuid,
  p_digest text
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_host atum_private.agent_runtime_hosts;
  v_armed boolean;
begin
  if p_computer is null or p_incarnation is null
    or coalesce(p_digest, '') !~ '^[a-f0-9]{64}$' then
    raise exception 'runtime_host_denied';
  end if;
  select * into v_host
    from atum_private.agent_runtime_hosts
    where computer = p_computer and incarnation = p_incarnation and digest = p_digest
    for update;
  if not found then
    raise exception 'runtime_host_denied';
  end if;
  if v_host.payment_authority_profile is distinct from 'atum.payment-authority/1' then
    update atum_private.agent_runtime_hosts
      set payment_authority_profile = 'atum.payment-authority/1'
      where computer = p_computer;
  end if;
  select cleanup_armed into v_armed
    from atum_private.payment_authority_policy
    where singleton;
  return jsonb_build_object(
    'profile', 'atum.payment-authority/1',
    'cleanupArmed', coalesce(v_armed, false)
  );
end $$;

create function atum.host_payment_authority_floor(p_computer uuid) returns text
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select h.payment_authority_profile
  from atum_private.agent_runtime_hosts h
  where h.computer = p_computer
$$;

create function atum.payment_authority_arm() returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_uncommitted bigint;
  v_armed_at timestamptz;
begin
  -- Exclusive lock on hosts prevents a host from dropping below committed during check.
  lock table atum_private.agent_runtime_hosts in exclusive mode;

  select count(distinct h.computer) into v_uncommitted
    from atum_private.agent_runtime_hosts h
    where h.payment_authority_profile is distinct from 'atum.payment-authority/1'
      and exists (
        select 1 from atum_private.agent_runtime r
        where r.computer = h.computer
          and r.incarnation = h.incarnation
          and r.runtime = 'hermes'
          and atum_private.agent_runtime_enrolled(r.owner, r.agent)
          and exists (
            select 1 from atum.principals p
            where p.id = r.owner and p.state = 'active' and p.kind = 'human'
          )
      );

  if v_uncommitted > 0 then
    raise exception 'payment_authority_uncommitted_hosts: % active Hermes host(s) not committed',
      v_uncommitted;
  end if;

  update atum_private.payment_authority_policy
    set cleanup_armed = true,
        armed_at = coalesce(armed_at, clock_timestamp())
    where singleton
    returning armed_at into v_armed_at;

  return jsonb_build_object(
    'cleanupArmed', true,
    'armedAt', v_armed_at
  );
end $$;

-- 13. Strict function privileges: revoke PUBLIC/client roles, grant named callers only.
revoke all on function
  atum_private.agent_managed_selection_affirm(uuid, uuid, text, text, uuid, text),
  atum_private.agent_managed_selection_withdraw_route(),
  atum_private.agent_managed_selection_withdraw_choice(),
  atum_private.host_payment_authority_core(uuid, uuid, text, uuid, uuid, bigint),
  atum.agent_managed_selection_withdraw(uuid, uuid, jsonb),
  atum.host_payment_authority(uuid, uuid, text, uuid, uuid, bigint),
  atum.host_key_release(uuid, uuid, text, uuid, uuid, bigint, text, text),
  atum.host_payment_authority_commit(uuid, uuid, text),
  atum.host_payment_authority_floor(uuid),
  atum.payment_authority_arm()
  from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;

grant execute on function
  atum.agent_managed_selection_withdraw(uuid, uuid, jsonb),
  atum.host_payment_authority(uuid, uuid, text, uuid, uuid, bigint),
  atum.host_key_release(uuid, uuid, text, uuid, uuid, bigint, text, text),
  atum.host_payment_authority_commit(uuid, uuid, text),
  atum.host_payment_authority_floor(uuid),
  atum.payment_authority_arm()
  to service_role;

commit;
