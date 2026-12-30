-- Rollback of 0314_agent_hire_billing.sql. Run once, in one transaction:
--   psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -1 -f supabase/rollbacks/0314_agent_hire_billing.down.sql
--
-- It refuses while any hire seat exists: the ledger debits already recorded would
-- be orphaned (the ledger itself is append-only), so removing the seats would drop
-- the billing state they point at.  Retire or top-up/let seats lapse before rolling
-- back, or drop the rows by hand after confirming no money is owed.
--
-- It restores 0192's create functions, 0244's roster projection, 0268's
-- cloud_admission_reserve, 0269's matrix_model_hold and 0151's wallet history
-- verbatim, removes ledger.charge, restores the original ledger kind constraint,
-- drops the hire tables/columns and unschedules the renewal job.
begin;

do $$
begin
  if exists (select 1 from atum_private.agent_hire_seats) then
    raise exception '0314 rollback refused: agent_hire_seats is not empty (ledger debits exist)';
  end if;
end $$;

select cron.unschedule(jobid) from cron.job where jobname = 'atum-agent-seat-renewals';

drop trigger if exists agent_seat_cancel_on_retire on atum.assistants;
drop function if exists atum_private.agent_seat_cancel_on_retire();
drop function if exists atum.agent_hire_renew(uuid, uuid, uuid);
drop procedure if exists atum.renew_due_agent_seats(integer);
drop function if exists atum_private.renew_agent_seat(uuid);
drop function if exists atum_private.agent_seat_projection(uuid);
drop function if exists atum_private.agent_seat_paused(atum_private.agent_hire_seats);
drop function if exists atum_private.agent_seat_period_end(timestamptz, integer);
drop function if exists atum_private.agent_hire_required(uuid);
drop function if exists atum_private.agent_hire_founder(uuid);
drop table if exists atum_private.agent_hire_seats;
drop table if exists atum_private.agent_hire_policy;
drop function if exists ledger.charge(uuid, bigint, text, text, text);

alter table ledger.operations drop constraint operations_kind_check;
alter table ledger.operations add constraint operations_kind_check
  check (kind in ('topup', 'grant_promo', 'hold', 'settle_usage', 'settle_purchase', 'release', 'reverse',
    'cloud_trial_grant', 'cloud_admission_settle', 'claw_back'));

alter table atum_private.matrix_agent_create_requests drop column hire_confirmed;
alter table atum.assistants drop column hire_grandfathered;

drop function if exists atum.matrix_agent_create_begin(uuid, uuid, text, boolean);

-- ── 0192 body (verbatim) ──────────────────────────────────────────────────────
create or replace function atum.matrix_agent_create_begin(p_owner uuid, p_request uuid, p_name text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  r atum_private.matrix_agent_create_requests;
  v_name text;
begin
  if p_request is null or p_name is null then
    raise exception 'matrix_invalid';
  end if;
  v_name := atum_private.assistant_name_accept(p_name, false);
  perform pg_advisory_xact_lock(hashtextextended('matrix-agent-create:' || p_owner::text, 146));
  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  if (atum_private.matrix_local_agent(p_owner, null)).principal is null then raise exception 'matrix_denied'; end if;
  select * into r from atum_private.matrix_agent_create_requests where owner = p_owner and request = p_request;
  if found then
    if r.display_name <> v_name then raise exception 'matrix_conflict'; end if;
    if r.agent is not null then
      return jsonb_build_object('state', 'bound', 'agent', atum_private.matrix_agent_entry(p_owner, r.agent));
    end if;
    return jsonb_build_object('state', 'create', 'username', r.username, 'displayName', r.display_name);
  end if;
  if (select count(*) from atum_private.matrix_agent_create_requests where owner = p_owner) >= 50 then
    raise exception 'matrix_quota' using errcode = 'PT409';
  end if;
  if atum_private.matrix_assistant_name_taken(p_owner, null, v_name) then
    raise exception 'assistant_name_taken' using errcode = '23505';
  end if;
  insert into atum_private.matrix_agent_create_requests (owner, request, username, display_name)
    values (p_owner, p_request, 'agent-' || encode(extensions.gen_random_bytes(10), 'hex'), v_name)
    returning * into r;
  return jsonb_build_object('state', 'create', 'username', r.username, 'displayName', r.display_name);
end $$;

create or replace function atum.matrix_agent_create_finish(p_owner uuid, p_request uuid, p_issuer text, p_mas_user text, p_matrix_user text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  r atum_private.matrix_agent_create_requests;
  v_agent uuid;
begin
  perform pg_advisory_xact_lock(hashtextextended('matrix-agent-create:' || p_owner::text, 146));
  select * into r from atum_private.matrix_agent_create_requests where owner = p_owner and request = p_request for update;
  if not found or p_matrix_user is null or p_matrix_user not like '@' || r.username || ':%'
    or length(p_matrix_user) > 1024 or p_mas_user is null or length(p_mas_user) not between 1 and 255
  then
    raise exception 'matrix_invalid';
  end if;
  if r.agent is not null then
    if not exists (select 1 from atum.matrix_agents where principal = r.agent and issuer = p_issuer
      and mas_user = p_mas_user and matrix_user = p_matrix_user) then raise exception 'matrix_conflict'; end if;
    return jsonb_build_object('state', 'bound', 'agent', atum_private.matrix_agent_entry(p_owner, r.agent));
  end if;
  perform pg_advisory_xact_lock(hashtextextended(jsonb_build_array(p_issuer, p_mas_user)::text, 132));
  if exists (select 1 from atum.principal_identities where issuer = p_issuer and subject = p_mas_user) then
    raise exception 'matrix_denied';
  end if;
  perform 1 from atum.principals p join atum.principal_identities i on i.principal = p.id
    where p.id = p_owner and p.kind = 'human' and p.state = 'active' and i.issuer = p_issuer for share of p;
  if not found then raise exception 'matrix_denied'; end if;
  if (atum_private.matrix_local_agent(p_owner, null)).principal is null then raise exception 'matrix_denied'; end if;
  insert into atum.principals (kind) values ('agent') returning id into v_agent;
  insert into atum.matrix_agents (owner, principal, issuer, mas_user, matrix_user)
    values (p_owner, v_agent, p_issuer, p_mas_user, p_matrix_user);
  insert into atum.assistants (owner_principal, principal, identity_id, display_name, is_default, created_at)
    values (p_owner, v_agent, gen_random_uuid(), r.display_name, false, clock_timestamp());
  update atum_private.matrix_agent_create_requests set agent = v_agent where owner = p_owner and request = p_request;
  return jsonb_build_object('state', 'bound', 'agent', atum_private.matrix_agent_entry(p_owner, v_agent));
end $$;

-- ── 0244 body (verbatim) ──────────────────────────────────────────────────────
create or replace function atum.matrix_agents_projection(p_owner uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare a atum.assistants; result jsonb := '[]'; tombstones jsonb; item jsonb; binding atum.matrix_agents;
begin
  perform 1 from atum.principals p join atum.principal_identities i on i.principal=p.id
    where p.id=p_owner and p.kind='human' and p.state='active' for share of p;
  if not found then raise exception 'matrix_denied'; end if;
  select coalesce(jsonb_agg(atum_private.assistant_owner_projection(s)
      || jsonb_build_object('principal',s.principal,'matrixUser',m.matrix_user)
      order by s.created_at,s.id),'[]'::jsonb)
    into tombstones
    from atum.assistants s join atum.matrix_agents m on m.principal=s.principal
      and m.owner=p_owner and m.app_id is null
    where s.owner_principal=p_owner and s.status='retired' and not s.is_default;
  for a in select s.* from atum.assistants s join atum.principals p on p.id=s.principal and p.state='active'
    where s.owner_principal=p_owner and s.status='active' order by s.is_default desc,s.created_at,s.id loop
    a := atum_private.matrix_owned_assistant(p_owner,a.id);
    select * into binding from atum.matrix_agents where principal=a.principal and owner=p_owner;
    item := atum_private.assistant_owner_projection(a)
      || jsonb_build_object('principal',a.principal,'matrixUser',binding.matrix_user,
        'agentPrincipal',a.principal,'answering',coalesce(binding.answering_mode,'local'),
        'answeringChangedAt',case when binding.answering_mode_changed_at is null then null
          else floor(extract(epoch from binding.answering_mode_changed_at)*1000) end,
        'roomId',(select r.room_id from atum_private.canonical_rooms r where r.owner=p_owner and r.agent=a.principal));
    if a.is_default then item := item || jsonb_build_object('retired_agents',tombstones); end if;
    result := result || jsonb_build_array(item);
  end loop;
  return result;
end $$;

-- ── 0268 body (verbatim) ──────────────────────────────────────────────────────
create or replace function atum.cloud_admission_reserve(p_owner uuid, p_agent uuid, p_subject jsonb, p_key text,
  p_ceiling bigint, p_compute_seconds integer) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$

declare
  v_fp text := ledger._fingerprint(jsonb_build_array(p_owner, p_agent, p_subject, p_ceiling, p_compute_seconds));
  v_existing atum.cloud_admission_reservations;
  v_denied atum.cloud_admission_denials;
  v_entitlement jsonb;
  v_trial atum.cloud_trials;
  v_offer atum.cloud_trial_offers;
  v_grant ledger.cloud_trial_grants;
  v_funding boolean;
  v_credit atum.cloud_wallet_compute_credits;
  v_hold jsonb;
  v_first boolean := false;
  v_id uuid;
  v_open_count integer;
  v_deadline timestamptz;
  -- 0234
  v_paid boolean;
  v_compute text;
  -- 0268
  v_day date;
  v_cap_refusal jsonb;
begin
  if p_subject is null or jsonb_typeof(p_subject) <> 'object' or p_key is null or length(p_key) not between 1 and 200
    or p_ceiling is null or p_ceiling <= 0 or p_compute_seconds is null or p_compute_seconds not between 1 and 86400 then
    perform atum_private.cloud_fail('cloud_invalid');
  end if;
  -- Daily-cap lock order: the per-agent/day advisory lock, then the turn key, then the owner lock,
  -- then the trial/wallet.  Settlement and expiry never take the daily lock, so no path inverts it.
  v_day := (clock_timestamp() at time zone 'Asia/Ho_Chi_Minh')::date;
  perform pg_advisory_xact_lock(hashtextextended('matrix_model_daily_cap:' || p_agent::text || ':' || to_char(v_day, 'YYYY-MM-DD'), 0));
  perform pg_advisory_xact_lock(hashtextextended('cloud_admission:' || p_key, 0));
  select * into v_existing from atum.cloud_admission_reservations where idempotency_key = p_key;
  if found then
    if v_existing.fingerprint <> v_fp then perform atum_private.cloud_fail('cloud_request_conflict'); end if;
    return jsonb_build_object('state', 'reserved', 'reservationId', v_existing.id, 'funding', v_existing.funding,
      'ceilingMicroProtons', v_existing.ceiling_micro_protons, 'computeSeconds', v_existing.compute_seconds, 'firstAdmission', false);
  end if;
  select * into v_denied from atum.cloud_admission_denials where idempotency_key = p_key;
  if found then
    if v_denied.fingerprint <> v_fp then perform atum_private.cloud_fail('cloud_request_conflict'); end if;
    return v_denied.result;
  end if;
  perform atum_private.cloud_owner(p_owner);
  -- The owner's funds (the trial grant, the wallet and its compute credits) are account-wide.
  -- Holding this lock through the checks and inserts below makes two agents' admissions
  -- serialize against them rather than each observing the other's funds as free.
  perform pg_advisory_xact_lock(hashtextextended('cloud_admission_owner:' || p_owner::text, 0));
  perform atum_private.cloud_admission_expire_owner(p_owner, 100);
  perform 1 from atum.matrix_agents where owner = p_owner and principal = p_agent;
  if not found then perform atum_private.cloud_fail('cloud_denied'); end if;
  -- 0183: hold the owner's current trial before reading entitlement.  A concurrent expiry
  -- or decline then waits for this admission instead of landing between that read and the
  -- funding choice below, where an ended trial would fall through to the wallet.
  perform 1 from atum.cloud_trials where owner = p_owner and state in ('preparing', 'active')
    order by offer_version desc limit 1 for update;
  v_entitlement := atum.cloud_entitlement(p_owner);
  if v_entitlement->>'effective' = 'none' then
    return atum_private.cloud_admission_denied(p_key, v_fp, coalesce(v_entitlement->>'reason', 'entitlement_required'));
  end if;
  -- 0268 early turn check.  The refusal is never stored, so a cap raise admits this same turn key
  -- later and a lowered cap refuses it.  It does not count the new turn's ceiling: a turn admitted at
  -- 199,000 is allowed to run its first call; the crossing call finishes and the next call refuses.
  v_cap_refusal := atum_private.matrix_model_daily_cap_refusal(p_owner, p_agent, v_day);
  if v_cap_refusal is not null then return v_cap_refusal; end if;
  -- An active trial is strictly preferred.  A partial grant is never silently mixed
  -- with wallet money; it either funds this reservation whole or the wallet does.
  select * into v_trial from atum.cloud_trials where owner = p_owner and state in ('preparing', 'active')
    order by offer_version desc limit 1 for update;
  if found then
    select * into v_offer from atum.cloud_trial_offers where version = v_trial.offer_version for share;
  else
    -- Paid access still needs an operator-supplied account ceiling.  Reuse the
    -- enabled offer's measured concurrency rather than inventing a paid limit.
    select * into v_offer from atum.cloud_trial_offers where enabled order by version desc limit 1 for share;
  end if;
  if not found then
    return atum_private.cloud_admission_denied(p_key, v_fp, 'budget_exhausted');
  end if;
  -- 0215: the offer's concurrent tasks bound one agent's open reservations, not the owner's.
  -- Money is bounded by the full holds below and host capacity by the controller.
  select count(*) into v_open_count from atum.cloud_admission_reservations
    where owner = p_owner and agent = p_agent and state = 'open' and expires_at > clock_timestamp();
  if v_open_count >= v_offer.concurrent_tasks then
    -- 0215: this agent's own running work is in the way, not money: busy, never stored, so
    -- the same key is evaluated again.  A refused admission starts no preparing trial.
    return atum_private.cloud_admission_refused(p_key, v_fp, true);
  end if;
  -- 0234: active paid access, read once under the owner lock.  It funds compute only; the model
  -- ceiling still comes from the trial grant or the allowed wallet.
  v_paid := exists(select 1 from atum.cloud_paid_access where owner = p_owner and paid_through > clock_timestamp());
  v_deadline := clock_timestamp() + make_interval(secs => p_compute_seconds);
  -- A preparing trial may start only when this dispatch can be admitted.  An
  -- oversized request first tries the explicitly opted-in wallet below; if that
  -- fails, the refusal leaves the trial preparing with no clock or grant.
  if v_trial.owner is not null and (v_trial.state <> 'preparing'
      or (v_offer.model_micro_protons >= p_ceiling and v_offer.compute_seconds >= p_compute_seconds)) then
    if v_trial.state = 'preparing' then
      update atum.cloud_trials set state = 'active', starts_at = clock_timestamp(),
        ends_at = clock_timestamp() + interval '7 days', updated_at = clock_timestamp()
        where owner = p_owner and offer_version = v_trial.offer_version returning * into v_trial;
      v_first := true;
    elsif v_trial.ends_at <= clock_timestamp() then
      update atum.cloud_trials set state = 'expired', updated_at = clock_timestamp()
        where owner = p_owner and offer_version = v_trial.offer_version;
      -- 0234: the trial ended between the entitlement read and now.  Active paid access goes on to
      -- the wallet side below; without it the admission is denied as the trial's end, as before.
      if not v_paid then
        return atum_private.cloud_admission_denied(p_key, v_fp, 'trial_expired');
      end if;
      v_trial := null;
    end if;
    if v_trial.owner is not null then
      v_grant := atum_private.cloud_trial_grant(p_owner, v_trial, v_offer);
      select * into v_grant from ledger.cloud_trial_grants where id = v_grant.id for update;
      perform ledger._lock(array[v_grant.available_account, v_grant.held_account]);
      if (select balance from ledger.pgledger_accounts where id = v_grant.available_account) >= p_ceiling
        and v_grant.compute_total - v_grant.compute_held - v_grant.compute_used >= p_compute_seconds then
        perform ledger._move(gen_random_uuid(), 'cloud_admission_hold', p_key,
          array[ledger._tr(v_grant.available_account, v_grant.held_account, p_ceiling)]);
        update ledger.cloud_trial_grants set compute_held = compute_held + p_compute_seconds where id = v_grant.id;
        insert into atum.cloud_admission_reservations(owner, agent, subject, idempotency_key, fingerprint, funding, trial_grant,
          ceiling_micro_protons, compute_seconds, expires_at, compute_funding)
          values(p_owner, p_agent, p_subject, p_key, v_fp, 'trial', v_grant.id, p_ceiling, p_compute_seconds, v_deadline, 'trial')
          returning id into v_id;
        return jsonb_build_object('state', 'reserved', 'reservationId', v_id, 'funding', 'trial',
          'ceilingMicroProtons', p_ceiling, 'computeSeconds', p_compute_seconds, 'firstAdmission', v_first);
      end if;
      -- 0215: would the trial fund this once the owner's other open trial reservations close?
      -- What they hold uncharged returns to the grant's available account, and their compute to
      -- the grant.  If so, wait for the trial: it stays strictly first, and the wallet is not tried.
      if exists(select 1 from atum.cloud_admission_reservations
          where owner = p_owner and state = 'open' and funding = 'trial' and trial_grant = v_grant.id)
        and (select balance from ledger.pgledger_accounts where id = v_grant.available_account)
          + atum_private.cloud_admission_releasable(p_owner, 'trial', v_grant.id) >= p_ceiling
        and v_grant.compute_total - v_grant.compute_used >= p_compute_seconds then
        return atum_private.cloud_admission_refused(p_key, v_fp, true);
      end if;
    end if;
  end if;
  select wallet_for_cloud into v_funding from atum.cloud_wallet_funding where owner = p_owner for share;
  if coalesce(v_funding, false) is not true then
    return atum_private.cloud_admission_denied(p_key, v_fp, 'budget_exhausted');
  end if;
  -- 0234: the wallet side funds the whole turn or none of it.  An owner with a compute-credits row
  -- is metered by it (0215, unchanged); otherwise active paid access covers the compute.
  select * into v_credit from atum.cloud_wallet_compute_credits where owner = p_owner for update;
  if found then
    if v_credit.available_seconds - v_credit.held_seconds - v_credit.used_seconds < p_compute_seconds then
      return atum_private.cloud_admission_refused(p_key, v_fp,
        atum_private.cloud_admission_wallet_waits(p_owner, p_ceiling, p_compute_seconds));
    end if;
    v_compute := 'credits';
  elsif v_paid then
    v_compute := 'paid';
  else
    -- No credits and no paid access: nothing covers the compute, and no running work of the
    -- owner's could free any (0215's wallet_waits is false without a credits row).
    return atum_private.cloud_admission_refused(p_key, v_fp, false);
  end if;
  begin
    v_hold := ledger.hold(p_owner, p_ceiling, 'usage', 'cloud-admission:' || p_key);
  exception when raise_exception then
    if sqlerrm in ('ledger_insufficient_protons', 'ledger_unknown_principal') then
      -- Busy when the owner's other open wallet reservations are the only thing in the way: the
      -- wallet would hold the ceiling once they close (credits also need their seconds back).
      return atum_private.cloud_admission_refused(p_key, v_fp,
        case when v_compute = 'credits'
          then atum_private.cloud_admission_wallet_waits(p_owner, p_ceiling, p_compute_seconds)
          else exists(select 1 from atum.cloud_admission_reservations where owner = p_owner and state = 'open' and funding = 'wallet')
            and (ledger._balances(p_owner)->>'available')::bigint
              + atum_private.cloud_admission_releasable(p_owner, 'wallet', null) >= p_ceiling
        end);
    end if;
    raise;
  end;
  if v_compute = 'credits' then
    update atum.cloud_wallet_compute_credits set held_seconds = held_seconds + p_compute_seconds, updated_at = clock_timestamp()
      where owner = p_owner;
  end if;
  if v_trial.owner is not null and v_trial.state = 'preparing' then
    update atum.cloud_trials set state = 'active', starts_at = clock_timestamp(),
      ends_at = clock_timestamp() + interval '7 days', updated_at = clock_timestamp()
      where owner = p_owner and offer_version = v_trial.offer_version returning * into v_trial;
    v_first := true;
    perform atum_private.cloud_trial_grant(p_owner, v_trial, v_offer);
  end if;
  insert into atum.cloud_admission_reservations(owner, agent, subject, idempotency_key, fingerprint, funding, wallet_hold,
    ceiling_micro_protons, compute_seconds, expires_at, compute_funding)
    values(p_owner, p_agent, p_subject, p_key, v_fp, 'wallet', (v_hold->>'hold')::uuid, p_ceiling, p_compute_seconds, v_deadline, v_compute)
    returning id into v_id;
  return jsonb_build_object('state', 'reserved', 'reservationId', v_id, 'funding', 'wallet',
    'ceilingMicroProtons', p_ceiling, 'computeSeconds', p_compute_seconds, 'firstAdmission', v_first);
end 
$$;

commit;

-- ── 0269 body (verbatim) ──────────────────────────────────────────────────────
create or replace function atum.matrix_model_hold(p_owner uuid, p_agent uuid, p_amount bigint, p_key text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_day date;
  v_hold uuid;
  v_amount bigint;
  v_agent uuid;
  v_refusal jsonb;
  v_result jsonb;
begin
  if p_owner is null or p_agent is null or p_amount is null or p_amount <= 0
    or p_key is null or length(p_key) not between 1 and 200 then
    raise exception 'matrix_invalid' using errcode = 'P0001';
  end if;
  -- A lost-response replay returns the hold this owner+key already owns.  Bind the replay to the
  -- same agent and amount: a different agent or a different amount is a conflict, not a new hold,
  -- and a replay after the agent reached its cap is still the original hold, so a lost
  -- acknowledgment can always be released.  This branch deliberately precedes the ownership and
  -- cap reads: the attribution is the proof that this exact call created the hold.
  select a.agent, h.amount into v_agent, v_amount
  from atum_private.matrix_model_usage_attributions a
  join ledger.holds h on h.id = a.hold
  where a.owner = p_owner and a.request_key = p_key;
  if v_agent is not null then
    if v_agent <> p_agent or v_amount <> p_amount then
      raise exception 'matrix_hold_conflict' using errcode = 'P0001';
    end if;
    return ledger.hold(p_owner, p_amount, 'usage', p_key);
  end if;
  -- A hold already recorded under this key without an attribution is never adopted: it may be a
  -- pre-0269 hold, a plain ledger hold, or another owner's key.  Nothing is held or written here.
  if exists (select 1 from ledger.operations where kind = 'hold' and idempotency_key = p_key) then
    raise exception 'matrix_hold_conflict' using errcode = 'P0001';
  end if;
  -- The authenticated owner may name only one of its own agents (0234's ownership test).
  perform 1 from atum.matrix_agents where owner = p_owner and principal = p_agent;
  if not found then
    raise exception 'matrix_denied' using errcode = '42501';
  end if;
  -- Same per-agent/day lock, key and day as the cloud authority (0268).
  v_day := (clock_timestamp() at time zone 'Asia/Ho_Chi_Minh')::date;
  perform pg_advisory_xact_lock(hashtextextended('matrix_model_daily_cap:' || p_agent::text
    || ':' || to_char(v_day, 'YYYY-MM-DD'), 0));
  v_refusal := atum_private.matrix_model_daily_cap_refusal(p_owner, p_agent, v_day);
  if v_refusal is not null then
    raise exception 'daily_cap_exhausted' using errcode = 'P0001', detail = v_refusal::text;
  end if;
  -- Unchanged ledger lifecycle: spend order, balances, idempotency and the hold row are all
  -- `ledger.hold`'s.  An insufficient balance rolls this transaction back, attribution included.
  v_result := ledger.hold(p_owner, p_amount, 'usage', p_key);
  v_hold := (v_result->>'hold')::uuid;
  -- Defensive: a concurrent same-key call can replay a just-committed ledger hold before its
  -- attribution is visible to the earlier lookup.  Never attribute a hold that has an attribution
  -- under another agent; the whole transaction aborts, leaving the first call's row intact.
  if exists (select 1 from atum_private.matrix_model_usage_attributions where hold = v_hold) then
    raise exception 'matrix_hold_conflict' using errcode = 'P0001';
  end if;
  insert into atum_private.matrix_model_usage_attributions(hold, owner, agent, request_key)
    values (v_hold, p_owner, p_agent, p_key);
  return v_result;
end $$;

-- ── 0151 body (verbatim) ──────────────────────────────────────────────────────
create or replace function atum.matrix_wallet_history(p_owner uuid, p_limit integer, p_before_at timestamptz, p_before_id uuid)
returns jsonb language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
declare
  a ledger.principal_accounts;
  result jsonb;
begin
  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active';
  if not found then raise exception 'matrix_denied'; end if;
  if p_limit is null or p_limit not between 1 and 101 or (p_before_at is null) <> (p_before_id is null) then
    raise exception 'matrix_invalid';
  end if;
  select * into a from ledger.principal_accounts where principal = p_owner;
  if not found then return '[]'::jsonb; end if;
  with holds as (
    select h.id, h.created_at as at, h.purpose as kind,
      case h.state when 'open' then 'pending' when 'settled' then 'charged' else 'released' end as status,
      case h.state when 'open' then -h.amount when 'settled' then -h.charged else 0 end as amount,
      case when h.purpose = 'purchase' and h.state = 'settled' then c.reference end as reference,
      h.closed_at
    from ledger.holds h
    left join ledger.operations c on c.id = h.closed_by
    where h.principal = p_owner
      and (p_before_at is null or (h.created_at, h.id) < (p_before_at, p_before_id))
  ), moved as (
    -- Only the available buckets: a buyer's settlement leaves from a holding bucket and
    -- is already its hold's row.
    select (t.metadata ->> 'operation')::uuid as id, max(e.created_at) as at,
      case t.metadata ->> 'kind' when 'topup' then 'topup' when 'grant_promo' then 'grant'
        when 'settle_purchase' then 'sale' else 'reversal' end as kind,
      'completed' as status, sum(e.amount)::bigint as amount,
      max(t.metadata ->> 'reference') as reference, null::timestamptz as closed_at
    from ledger.pgledger_entries e
    join ledger.pgledger_transfers t on t.id = e.transfer_id
    where e.account_id in (a.paid, a.earned, a.promo)
      and t.metadata ->> 'kind' in ('topup', 'grant_promo', 'settle_purchase', 'reverse')
    group by t.metadata ->> 'operation', t.metadata ->> 'kind'
  ), activity as (
    select * from holds
    union all
    select * from moved where p_before_at is null or (at, id) < (p_before_at, p_before_id)
  )
  select coalesce(jsonb_agg(jsonb_build_object('id', x.id, 'at', x.at, 'kind', x.kind, 'status', x.status,
      'amount', x.amount, 'reference', x.reference, 'closed_at', x.closed_at) order by x.at desc, x.id desc), '[]'::jsonb)
    into result
  from (select * from activity order by at desc, id desc limit p_limit) x;
  return result;
end $$;

-- The literal bodies above document the full-chain predecessor. The actual
-- rollback target may instead be production's held-0192 variant, so finish by
-- restoring every definition and the ledger check captured at apply time.
do $$
declare entry record; v_constraint text;
begin
  for entry in select object_name,definition from atum_private.agent_hire_predecessors
    where object_name like 'atum.%' order by object_name
  loop
    execute entry.definition;
  end loop;
  select definition into v_constraint from atum_private.agent_hire_predecessors
    where object_name='ledger.operations.operations_kind_check';
  if v_constraint is null then raise exception '0314 rollback refused: predecessor constraint is missing'; end if;
  alter table ledger.operations drop constraint operations_kind_check;
  execute 'alter table ledger.operations add constraint operations_kind_check '||v_constraint;
end $$;

drop function atum_private.agent_hire_pre_create_begin(uuid,uuid,text);
drop function atum_private.agent_hire_pre_create_finish(uuid,uuid,text,text,text);
drop function atum_private.agent_hire_pre_agents_projection(uuid);
drop function atum_private.agent_hire_pre_cloud_admission_reserve(uuid,uuid,jsonb,text,bigint,integer);
drop function atum_private.agent_hire_pre_matrix_model_hold(uuid,uuid,bigint,text);
drop function atum_private.agent_hire_pre_wallet_history(uuid,integer,timestamptz,uuid);
drop table atum_private.agent_hire_predecessors;

commit;
