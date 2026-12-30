-- 0215: a cloud admission waits ("busy") instead of failing as unfunded when the only thing in
-- its way is the owner's other work still running; its task bound counts per agent; and a
-- schedule's run that meets busy waits inside its catch-up window instead of being dropped.
--
-- Contract: spec/cloud-execution/v1.4 (A1 to A5), a text amendment to the frozen /1.3.
--
-- The bug.  atum.cloud_admission_reserve counted open reservations across the owner's whole
-- account against atum.cloud_trial_offers.concurrent_tasks (production offer v1: 1), and
-- answered a refusal there with budget_exhausted, the money refusal.  So while one cloud agent
-- was answering, every other cloud agent of the same owner was refused, the controller posted
-- "unfunded" in that chat and dropped the message, though the owner had money.  The same
-- refusal reached a schedule's occurrence as a committed `skipped: unfunded`.
--
-- Why counting per agent is the smallest correct change, rather than raising the offer to its
-- schema maximum (5):
--   * The account-wide count was not money safety.  Every reservation already holds its whole
--     model ceiling and its compute seconds from the trial grant or the wallet (cloud-execution/1
--     §6.2: "concurrency tokens are not either budget"), so N turns at once need N full holds.
--   * It was not host capacity either.  A controller hosts a bounded number of agents
--     (its `capacity`), and each agent's queue worker runs one turn at a time.
--   * Raising the bound would rewrite a disclosed, versioned offer row in place on production
--     data, and the sixth agent would still be refused.  Counting per agent changes one
--     predicate, keeps the operator's number meaningful (turns one agent may run at once,
--     today 1, which is what the worker does), and leaves every offer row as it is.
--
-- What changes, in atum.cloud_admission_reserve (0183's body otherwise byte for byte):
--   1. The bound counts this agent's open reservations, not the owner's.  The owner advisory
--      lock stays: the trial grant, the wallet and the compute credits are still account-wide,
--      and two agents' admissions still serialize against them.
--   2. New denial {state:'denied', reason:'busy'}, returned when the refusal is caused only by
--      other open reservations of this owner:
--        * this agent is at its bound; or
--        * the active trial would fund this admission once the owner's other open trial
--          reservations close.  The trial stays strictly first (0183): the admission waits for
--          it and the wallet is not tried, so no wallet Proton pays for a turn the trial will
--          fund; or
--        * the trial cannot fund it even then (or there is none), and the opted-in wallet would
--          fund it once the owner's other open wallet reservations close.
--      "Once they close" is the best case: what they hold and have not been charged yet
--      (atum.cloud_admission_model_calls) comes back, and all of their held compute seconds.
--      They may still spend some of it, so a wait can end in budget_exhausted, never in a lost
--      message.  budget_exhausted keeps its meaning and now means it strictly: not fundable even
--      in that best case.  Money already charged is never a wait.
--   3. busy is never stored in atum.cloud_admission_denials.  A wait is not an answer, so an
--      identical retry under the same key is evaluated again (stored denials keep replaying).
--      A busy refusal starts no preparing trial and holds nothing.
--
-- In atum.cloud_controller_occurrence's dispatch (0181's body otherwise byte for byte):
--   4. A busy admission raises matrix_denied with DETAIL busy, as a turn's dispatch does, so the
--      dispatch rolls back: the occurrence stays claimed, nothing is reserved or stored, and the
--      Shell answers 429 busy with Retry-After.  Before, it was committed `skipped: unfunded` and
--      the run was dropped for good.
--   5. This lease term's own claim stays dispatchable after its 120 s, for as long as the term
--      still holds the agent's lease (checked just above: no other term can claim it meanwhile)
--      and the occurrence's catch-up window has not ended.  So a run that waited on busy, or
--      that queued behind a turn longer than 120 s, still starts.  Past the window that dispatch
--      records the expired claim `skipped: missed` (§9 rule 2), never replayed.  An unexpired
--      claim dispatches exactly as before.
--
-- Unchanged: atum.cloud_controller_invocation (0168) already raises matrix_denied with the
-- admission's reason as DETAIL, so a busy dispatch reaches the Shell as `busy`, which answers
-- 429 with Retry-After (apps/shell cloud-execution-authority.ts, matrix-cloud-domain.ts).
-- The raise rolls the dispatch back, so the invocation stays `claimed` and nothing is reserved.
--
-- The guard refuses anything but 0183's reserve body and 0181's occurrence body, by md5 of their
-- source.  A later lane that changes either must rebase this migration onto its body.
-- Rollback: supabase/rollbacks/0215_cloud_admission_busy.down.sql.
begin;
set local lock_timeout = '5s';
do $$
begin
  -- A missing function reads as null, which is distinct from either md5, so it refuses too.
  if md5((select prosrc from pg_proc where oid = to_regprocedure('atum.cloud_admission_reserve(uuid,uuid,jsonb,text,bigint,integer)')))
      is distinct from '9cf61a0923f28d6a848093a6d5e5c70f'
    or md5((select prosrc from pg_proc where oid = to_regprocedure('atum.cloud_controller_occurrence(uuid,text,uuid,jsonb)')))
      is distinct from '3125e5d5474e070c92c96127c8dfb158' then
    raise exception '0215 refused: cloud_admission_reserve is not 0183''s body or cloud_controller_occurrence is not 0181''s';
  end if;
  if to_regprocedure('atum_private.cloud_admission_refused(text,text,boolean)') is not null
    or to_regprocedure('atum_private.cloud_admission_releasable(uuid,text,uuid)') is not null
    or to_regprocedure('atum_private.cloud_admission_wallet_waits(uuid,bigint,integer)') is not null then
    raise exception '0215 refused: its helper functions already exist';
  end if;
end $$;

-- A refusal at a funding check: busy (not stored; the same key is evaluated again on its next
-- attempt) or budget_exhausted (stored and replayed, as before).
create function atum_private.cloud_admission_refused(p_key text, p_fingerprint text, p_busy boolean) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  if p_busy then return jsonb_build_object('state', 'denied', 'reason', 'busy'); end if;
  return atum_private.cloud_admission_denied(p_key, p_fingerprint, 'budget_exhausted');
end $$;

-- What the owner's open reservations of one funding (one trial grant, or the wallet) still hold
-- and have not been charged: what their closing gives back at best.  Charges are recorded in
-- atum.cloud_admission_model_calls during the turn and consumed from the hold at settlement.
create function atum_private.cloud_admission_releasable(p_owner uuid, p_funding text, p_grant uuid) returns bigint
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select coalesce(sum(r.ceiling_micro_protons - coalesce((select sum(c.charged_micro_protons)
      from atum.cloud_admission_model_calls c where c.reservation = r.id), 0)), 0)::bigint
    from atum.cloud_admission_reservations r
    where r.owner = p_owner and r.state = 'open' and r.funding = p_funding and r.trial_grant is not distinct from p_grant
$$;

-- Whether the owner's wallet would fund this admission once the owner's other open wallet
-- reservations close: their uncharged holds go back to the wallet and their held compute
-- seconds to the credits; nothing else changes.  The caller has checked the owner's opt-in.
create function atum_private.cloud_admission_wallet_waits(p_owner uuid, p_ceiling bigint, p_compute_seconds integer) returns boolean
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_credit atum.cloud_wallet_compute_credits;
begin
  if not exists(select 1 from atum.cloud_admission_reservations where owner = p_owner and state = 'open' and funding = 'wallet') then
    return false;
  end if;
  select * into v_credit from atum.cloud_wallet_compute_credits where owner = p_owner;
  if not found or v_credit.available_seconds - v_credit.used_seconds < p_compute_seconds then return false; end if;
  return (ledger._balances(p_owner)->>'available')::bigint
    + atum_private.cloud_admission_releasable(p_owner, 'wallet', null) >= p_ceiling;
end $$;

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
begin
  if p_subject is null or jsonb_typeof(p_subject) <> 'object' or p_key is null or length(p_key) not between 1 and 200
    or p_ceiling is null or p_ceiling <= 0 or p_compute_seconds is null or p_compute_seconds not between 1 and 86400 then
    perform atum_private.cloud_fail('cloud_invalid');
  end if;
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
      return atum_private.cloud_admission_denied(p_key, v_fp, 'trial_expired');
    end if;
    v_grant := atum_private.cloud_trial_grant(p_owner, v_trial, v_offer);
    select * into v_grant from ledger.cloud_trial_grants where id = v_grant.id for update;
    perform ledger._lock(array[v_grant.available_account, v_grant.held_account]);
    if (select balance from ledger.pgledger_accounts where id = v_grant.available_account) >= p_ceiling
      and v_grant.compute_total - v_grant.compute_held - v_grant.compute_used >= p_compute_seconds then
      perform ledger._move(gen_random_uuid(), 'cloud_admission_hold', p_key,
        array[ledger._tr(v_grant.available_account, v_grant.held_account, p_ceiling)]);
      update ledger.cloud_trial_grants set compute_held = compute_held + p_compute_seconds where id = v_grant.id;
      insert into atum.cloud_admission_reservations(owner, agent, subject, idempotency_key, fingerprint, funding, trial_grant,
        ceiling_micro_protons, compute_seconds, expires_at) values(p_owner, p_agent, p_subject, p_key, v_fp, 'trial', v_grant.id, p_ceiling, p_compute_seconds, v_deadline)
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
  select wallet_for_cloud into v_funding from atum.cloud_wallet_funding where owner = p_owner for share;
  if coalesce(v_funding, false) is not true then
    return atum_private.cloud_admission_denied(p_key, v_fp, 'budget_exhausted');
  end if;
  select * into v_credit from atum.cloud_wallet_compute_credits where owner = p_owner for update;
  if not found or v_credit.available_seconds - v_credit.held_seconds - v_credit.used_seconds < p_compute_seconds then
    return atum_private.cloud_admission_refused(p_key, v_fp,
      atum_private.cloud_admission_wallet_waits(p_owner, p_ceiling, p_compute_seconds));
  end if;
  begin
    v_hold := ledger.hold(p_owner, p_ceiling, 'usage', 'cloud-admission:' || p_key);
  exception when raise_exception then
    if sqlerrm in ('ledger_insufficient_protons', 'ledger_unknown_principal') then
      return atum_private.cloud_admission_refused(p_key, v_fp,
        atum_private.cloud_admission_wallet_waits(p_owner, p_ceiling, p_compute_seconds));
    end if;
    raise;
  end;
  update atum.cloud_wallet_compute_credits set held_seconds = held_seconds + p_compute_seconds, updated_at = clock_timestamp()
    where owner = p_owner;
  if v_trial.owner is not null and v_trial.state = 'preparing' then
    update atum.cloud_trials set state = 'active', starts_at = clock_timestamp(),
      ends_at = clock_timestamp() + interval '7 days', updated_at = clock_timestamp()
      where owner = p_owner and offer_version = v_trial.offer_version returning * into v_trial;
    v_first := true;
    perform atum_private.cloud_trial_grant(p_owner, v_trial, v_offer);
  end if;
  insert into atum.cloud_admission_reservations(owner, agent, subject, idempotency_key, fingerprint, funding, wallet_hold,
    ceiling_micro_protons, compute_seconds, expires_at) values(p_owner, p_agent, p_subject, p_key, v_fp, 'wallet', (v_hold->>'hold')::uuid, p_ceiling, p_compute_seconds, v_deadline)
    returning id into v_id;
  return jsonb_build_object('state', 'reserved', 'reservationId', v_id, 'funding', 'wallet',
    'ceilingMicroProtons', p_ceiling, 'computeSeconds', p_compute_seconds, 'firstAdmission', v_first);
end $$;

-- 0181's occurrence route, with its dispatch's claim check and admission line changed (see the header).
create or replace function atum.cloud_controller_occurrence(p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare op text:=p_input->>'operation'; e atum_private.cloud_enrollments; x atum.matrix_executors; o atum_private.cloud_occurrences;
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
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest) then raise exception 'matrix_denied'; end if;
  if not atum_private.cloud_owner_serial((select owner from atum_private.cloud_enrollments where executor=p_executor and controller=p_controller))
    then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  select * into e from atum_private.cloud_enrollments where executor=p_executor and controller=p_controller for update;
  if not found or e.kind<>'cloud' then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  if op in ('complete','published') then
    if op='complete' then
      return atum_private.cloud_occurrence_complete(e.agent,(p_input->>'occurrenceId')::uuid,p_input->>'outcome',(p_input->'usage'->>'computeSeconds')::integer);
    end if;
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
  if e.state<>'active' or e.trust<>'trusted' then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  select * into x from atum.matrix_executors where id=e.executor for share;
  select * into l from atum_private.matrix_executor_leases where agent=e.agent for share;
  if x.state<>'active' or x.expires_at is null or x.expires_at<=v_now or l.executor is distinct from e.executor
    or l.token::text is distinct from p_input->>'leaseToken' or l.expires_at<=v_now then raise exception 'matrix_denied' using detail='stale_term'; end if;
  if op='claim' then
    if v_at>floor(extract(epoch from v_now)*1000)+60000 then raise exception 'matrix_denied' using detail='wrong_state'; end if;
    select * into o from atum_private.cloud_occurrences where agent=e.agent and schedule_id=p_input->>'scheduleId' and occurrence_at_ms=v_at for update;
    if not found then
      insert into atum_private.cloud_occurrences(owner,agent,executor,schedule_id,occurrence_at_ms,definition_digest,catchup_window_ms,room,state,skip_reason,lease_token,expires_at)
        values(e.owner,e.agent,e.executor,p_input->>'scheduleId',v_at,p_input->>'definitionDigest',v_window,p_input->>'roomId',
          case when floor(extract(epoch from v_now)*1000)>v_at+v_window then 'skipped' else 'claimed' end,
          case when floor(extract(epoch from v_now)*1000)>v_at+v_window then 'missed' end,
          case when floor(extract(epoch from v_now)*1000)>v_at+v_window then null else (p_input->>'leaseToken')::uuid end,
          case when floor(extract(epoch from v_now)*1000)>v_at+v_window then to_timestamp((v_at+v_window)/1000.0)
            else least(x.expires_at,v_now+interval '120 seconds') end)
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
  if o.state<>'claimed' or o.lease_token::text is distinct from p_input->>'leaseToken' then
    raise exception 'matrix_denied' using detail='wrong_state';
  end if;
  -- 0215: this term's own claim outlives its 120 s while the term holds the lease (no other term
  -- can claim it meanwhile), so a run that waited on busy still starts inside its catch-up
  -- window.  Past the window it is missed (§9 rule 2), never replayed.
  if o.expires_at<=v_now and floor(extract(epoch from v_now)*1000)>o.occurrence_at_ms+o.catchup_window_ms then
    update atum_private.cloud_occurrences set state='skipped',skip_reason='missed',updated_at=v_now where id=o.id returning * into o;
    return atum_private.cloud_occurrence_json(o);
  end if;
  access:=atum.cloud_entitlement(e.owner);
  if exists(select 1 from atum_private.cloud_turn_stops s where s.owner=e.owner and s.agent=e.agent and s.room=o.room
      and s.event='$atum-occurrence-'||o.id::text) then v_skip:='stopped';
  elsif access->>'effective'='none' or not atum_private.cloud_consent_current(e.owner,e.kind,e.disclosure_version) then v_skip:='access_ended';
  else
    select * into policy from atum_private.cloud_dispatch_policy where singleton and active for share;
    if not found then v_skip:='capacity_unavailable';
    else
      b:=atum.cloud_admission_reserve(e.owner,e.agent,jsonb_build_object('kind','occurrence','occurrenceId',o.id,'scheduleId',o.schedule_id),
        'occurrence:'||o.id::text,policy.model_ceiling_micro_protons,policy.compute_seconds);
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
end $$;

revoke all on function atum_private.cloud_admission_refused(text, text, boolean),
  atum_private.cloud_admission_releasable(uuid, text, uuid),
  atum_private.cloud_admission_wallet_waits(uuid, bigint, integer)
  from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;
commit;
