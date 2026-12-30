-- 0270: the 80% daily-cap notice -- one send reservation per (owner, agent, HCM day).
--
-- Owner-approved Atum program item 23 (D25/S18), Design C slice 3.  0268 made the spend helper
-- and stopped the cloud; 0269 put the same authority on the real Matrix Mac ledger path.  Slice 3
-- is the quiet 80% line, and the parent's rulings fix its shape:
--
--   * one plain first-person line in the agent's MAIN conversation, never a balance, a cap or a
--     remaining figure; the numbers stay inside this platform claim for diagnostics only;
--   * once per owner + agent + Asia/Ho_Chi_Minh day, across the cloud controller and every Mac;
--   * cap 0 never notices; a cap change never re-notifies the same day; a new HCM day is a new key;
--   * the first atomic reservation is the only send authorization.  There is no lease takeover and
--     no crash recovery by another device: a same-token replay, an old claimed row, a rival, or a
--     delivered/superseded row never receives a second send grant.  If the runtime dies before or
--     after posting, or the claim answer is lost, the notice may be missed; that is the accepted
--     at-most-one tradeoff, not an exactly-once guarantee.
--
-- The platform owns the decision and the reservation; a runtime only delivers what it was handed.
-- The unique row keeps at most one authorized sender even when a cloud and a Mac runtime are both
-- active:
--
--   * `atum_private.matrix_model_daily_notices`: the unique (owner, agent, day, kind) reservation
--     with the first runtime's token and, after delivery, the Matrix event.
--   * `atum_private.matrix_model_daily_notice_claim(owner, agent, claimToken)`: computes the same
--     committed spend 0268/0269 use and atomically inserts the one reservation.  Only the insert
--     that creates the row returns `claim`; an existing row returns `held` (another token owns the
--     live reservation) or `none`, always without a send grant.  It never returns spend figures.
--   * `atum_private.matrix_model_daily_notice_published(...)`: acknowledgement after the runtime
--     has the Matrix event id.  Only the original reservation token may acknowledge; a repeat of
--     the same event is idempotent, a different event for one notice key is a conflict.
--   * `atum.matrix_model_daily_notice(owner, agent, input)`: the MAS owner route wrapper.  It
--     verifies the agent belongs to the authenticated owner, so a claim for another owner's agent
--     is `matrix_denied`.
--   * `atum.cloud_controller_daily_cap_notice(controller, credential, executor, input)`: the same
--     claim for the cloud controller, with owner and agent derived from the trusted enrollment and
--     never from the request.
--
-- Transport is the runtime's existing Matrix outbox, not a new channel: both runtimes post a quiet
-- `m.notice` (`publishCron` with `notify:false`) into the agent's main room under a deterministic
-- run id derived from the notice key, then `findTurn(marker=cron)` on a retry.  The deterministic
-- transaction id protects one SDK invocation's own retry; it is device-scoped by Matrix and is not
-- a cross-device exactly-once proof.  A found event can be acknowledged without a send; an unknown
-- read-back, a lost claim answer, or a crash defers or misses the notice, which is accepted.
--
-- This migration also adds the two status codes `daily_cap_warning` and `daily_cap` (atum.agent-home
-- 1.7) to the cloud outbox's closed list and validator, so the controller's existing status dispatch
-- can carry them.  It adds no routine skip (slice 4) and changes no frozen spend or ledger row.
--
-- Depends on 0269 (the helper and attributed Mac holds), 0240 (the outbox status shape) and 0132
-- (matrix_agents).  Sits below the 0290 reserve, so the I1A lock migration_max stays 0290.
-- Rollback: supabase/rollbacks/0270_daily_cap_warning.down.sql.
begin;
set local lock_timeout = '10s';

do $guard$
declare actual text;
begin
  if to_regprocedure('atum_private.matrix_model_daily_spend(uuid,date)') is null
    or to_regclass('atum_private.matrix_model_usage_attributions') is null
    or to_regprocedure('atum_private.cloud_agent_outbox_ref_valid(jsonb,uuid,uuid)') is null then
    raise exception '0270 refused: apply 0269 (Matrix Mac daily cap) first';
  end if;
  if to_regclass('atum_private.matrix_model_daily_notices') is not null
    or to_regprocedure('atum.matrix_model_daily_notice(uuid,uuid,jsonb)') is not null
    or to_regprocedure('atum.cloud_controller_daily_cap_notice(uuid,text,uuid,jsonb)') is not null then
    raise exception '0270 apply refused: already applied or partial 0270 state';
  end if;
  select md5(prosrc) into actual from pg_proc
    where oid = 'atum_private.matrix_model_daily_spend(uuid,date)'::regprocedure;
  if actual is distinct from '964b9a963de0be0e5dbc4561dfa36282' then
    raise exception '0270 apply refused: spend helper is not 0269''s body (%)', coalesce(actual, 'missing');
  end if;
  select md5(prosrc) into actual from pg_proc
    where oid = 'atum_private.cloud_agent_outbox_ref_valid(jsonb,uuid,uuid)'::regprocedure;
  if actual is distinct from '0424bc06d01b03b467f33f9438cc5de3' then
    raise exception '0270 apply refused: outbox validator is not 0240''s body (%)', coalesce(actual, 'missing');
  end if;
end
$guard$;

-- The reservation row.  The unique key is the whole product rule: one send authorization of one
-- kind for one owner's agent on one Ho Chi Minh day.  `notice_key` is the transport key: it is
-- fixed before the first send and reused by a retry, so a read-back can find the event.  There is
-- no lease column: the first insert is the only grant, and no later claim reopens the day.
create table atum_private.matrix_model_daily_notices (
  owner uuid not null references atum.principals(id) on delete restrict,
  agent uuid not null references atum.principals(id) on delete restrict,
  day date not null,
  kind text not null check (kind in ('eighty_percent')),
  notice_key text not null check (length(notice_key) between 1 and 200),
  state text not null check (state in ('claimed','delivered','superseded')),
  claim_token uuid,
  claimed_at timestamptz not null,
  delivered_event text check (delivered_event is null or (delivered_event ~ '^\$[!-~]+$' and length(delivered_event) <= 1024)),
  delivered_at timestamptz,
  primary key (owner, agent, day, kind),
  unique (notice_key),
  check (claim_token is not null or state = 'superseded'),
  check ((state = 'delivered') = (delivered_event is not null and delivered_at is not null))
);
create index matrix_model_daily_notices_agent_time
  on atum_private.matrix_model_daily_notices(agent, day);
alter table atum_private.matrix_model_daily_notices enable row level security;
revoke all on atum_private.matrix_model_daily_notices
  from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;

-- The platform's answer to a claim.  Nothing here is ever rendered: no cap, spend, used or remaining
-- figure leaves this function.  The caller receives only the closed state and the transport key.
create function atum_private.matrix_model_daily_notice_claim(
  p_owner uuid, p_agent uuid, p_claim_token uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_day date := (clock_timestamp() at time zone 'Asia/Ho_Chi_Minh')::date;
  v_now timestamptz := clock_timestamp();
  v_cap bigint;
  v_used bigint;
  v_key text;
  n atum_private.matrix_model_daily_notices;
begin
  if p_owner is null or p_agent is null or p_claim_token is null then
    raise exception 'matrix_invalid';
  end if;
  v_cap := atum_private.matrix_model_daily_cap(p_owner, p_agent);
  v_key := 'daily-cap-notice:' || p_agent::text || ':' || to_char(v_day, 'YYYY-MM-DD') || ':eighty_percent';
  -- Cap 0 means no limit: no row and no notice.
  if v_cap = 0 then
    return jsonb_build_object('state', 'none');
  end if;
  v_used := (atum_private.matrix_model_daily_spend(p_agent, v_day)->>'usedProtons')::bigint;
  -- The threshold decides whether a *new* reservation may be made.  It never mutates an
  -- existing row: the first reservation is the only send authorization for the day.
  if v_used::numeric * 100 < v_cap::numeric * 80 or v_used >= v_cap then
    return jsonb_build_object('state', 'none');
  end if;
  -- The atomic insert is the whole reservation: only the transaction that creates the row
  -- receives a send grant.  A same-token replay (lost answer), a rival, an old claimed row,
  -- and a delivered or superseded row all return without a grant.
  insert into atum_private.matrix_model_daily_notices(
      owner, agent, day, kind, notice_key, state, claim_token, claimed_at)
    values(p_owner, p_agent, v_day, 'eighty_percent', v_key, 'claimed', p_claim_token, v_now)
    on conflict (owner, agent, day, kind) do nothing
    returning * into n;
  if found then
    return jsonb_build_object('state', 'claim', 'noticeKey', n.notice_key,
      'kind', n.kind, 'day', to_char(n.day, 'YYYY-MM-DD'));
  end if;
  select * into n from atum_private.matrix_model_daily_notices
    where owner = p_owner and agent = p_agent and day = v_day and kind = 'eighty_percent';
  if not found then
    return jsonb_build_object('state', 'none');
  end if;
  if n.state = 'claimed' and n.claim_token is distinct from p_claim_token then
    return jsonb_build_object('state', 'held');
  end if;
  return jsonb_build_object('state', 'none');
end
$$;
revoke all on function atum_private.matrix_model_daily_notice_claim(uuid,uuid,uuid)
  from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;

-- Acknowledge the one Matrix event the notice produced.  Only the reservation token may
-- acknowledge; a repeat of the same event is idempotent, a different event is a conflict.
create function atum_private.matrix_model_daily_notice_published(
  p_owner uuid, p_agent uuid, p_notice_key text, p_event text, p_claim_token uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare n atum_private.matrix_model_daily_notices;
begin
  if p_owner is null or p_agent is null or p_claim_token is null
    or p_notice_key is null or length(p_notice_key) not between 1 and 200
    or p_event is null or p_event !~ '^\$[!-~]+$' or length(p_event) > 1024 then
    raise exception 'matrix_invalid';
  end if;
  select * into n from atum_private.matrix_model_daily_notices
    where owner = p_owner and agent = p_agent and notice_key = p_notice_key
    for update;
  if not found then raise exception 'matrix_not_found'; end if;
  -- Only the reservation token that created this row may acknowledge it.  A repeat of the
  -- same event is idempotent; a different event is a conflict, never a second line.
  if n.claim_token is distinct from p_claim_token then
    raise exception 'matrix_conflict' using errcode = 'PT409';
  end if;
  if n.state = 'delivered' then
    if n.delivered_event is distinct from p_event then
      raise exception 'matrix_conflict' using errcode = 'PT409';
    end if;
    return jsonb_build_object('state', 'published');
  end if;
  update atum_private.matrix_model_daily_notices
    set state = 'delivered', delivered_event = p_event, delivered_at = clock_timestamp()
    where owner = p_owner and agent = p_agent and notice_key = p_notice_key;
  return jsonb_build_object('state', 'published');
end
$$;
revoke all on function atum_private.matrix_model_daily_notice_published(uuid,uuid,text,text,uuid)
  from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;

-- The MAS owner route: the path agent must be one of the authenticated owner's own agents.  The
-- owner comes from the bearer; the body never names it.
create function atum.matrix_model_daily_notice(p_owner uuid, p_agent uuid, p_input jsonb)
returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_op text; v_result jsonb;
begin
  if p_owner is null or p_agent is null or p_input is null or jsonb_typeof(p_input) <> 'object' then
    raise exception 'matrix_invalid';
  end if;
  v_op := p_input->>'operation';
  if v_op = 'claim' then
    if not atum_private.json_keys_exact(p_input, array['operation','claimToken'])
      or not atum_private.json_uuid(p_input->'claimToken') then
      raise exception 'matrix_invalid';
    end if;
  elsif v_op = 'published' then
    if not atum_private.json_keys_exact(p_input, array['operation','claimToken','noticeKey','publishedEvent'])
      or not atum_private.json_uuid(p_input->'claimToken')
      or not atum_private.json_text(p_input->'noticeKey', '^daily-cap-notice:[0-9a-fA-F-]{36}:[0-9]{4}-[0-9]{2}-[0-9]{2}:eighty_percent$', 200)
      or not atum_private.json_text(p_input->'publishedEvent', '^\$[!-~]+$', 1024) then
      raise exception 'matrix_invalid';
    end if;
  else
    raise exception 'matrix_invalid';
  end if;
  perform 1 from atum.matrix_agents where owner = p_owner and principal = p_agent;
  if not found then raise exception 'matrix_denied' using errcode = '42501'; end if;
  if v_op = 'claim' then
    v_result := atum_private.matrix_model_daily_notice_claim(p_owner, p_agent, (p_input->>'claimToken')::uuid);
  else
    v_result := atum_private.matrix_model_daily_notice_published(p_owner, p_agent,
      p_input->>'noticeKey', p_input->>'publishedEvent', (p_input->>'claimToken')::uuid);
  end if;
  return jsonb_build_object('profile', 'atum.daily-cap-notice/1') || v_result;
end
$$;
revoke all on function atum.matrix_model_daily_notice(uuid,uuid,jsonb)
  from public, anon, authenticated, ledger_service, atum_drive_ingress;
grant execute on function atum.matrix_model_daily_notice(uuid,uuid,jsonb) to service_role;

-- The cloud controller's same claim.  Owner and agent are the trusted enrollment's, never the
-- request's; the executor names only itself.
create function atum.cloud_controller_daily_cap_notice(
  p_controller uuid, p_credential_digest text, p_executor uuid, p_input jsonb) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  e atum_private.cloud_enrollments;
  x atum.matrix_executors;
  a atum.matrix_agents;
  v_op text;
  v_result jsonb;
begin
  if p_input is null or jsonb_typeof(p_input) <> 'object' then raise exception 'matrix_invalid'; end if;
  v_op := p_input->>'operation';
  if p_input->>'profile' is distinct from 'atum.daily-cap-notice/1'
    or p_input->>'executorId' is distinct from p_executor::text then
    raise exception 'matrix_invalid';
  end if;
  if v_op = 'claim' then
    if not atum_private.json_keys_exact(p_input, array['executorId','operation','profile','claimToken'])
      or not atum_private.json_uuid(p_input->'claimToken') then
      raise exception 'matrix_invalid';
    end if;
  elsif v_op = 'published' then
    if not atum_private.json_keys_exact(p_input, array['executorId','operation','profile','claimToken','noticeKey','publishedEvent'])
      or not atum_private.json_uuid(p_input->'claimToken')
      or not atum_private.json_text(p_input->'noticeKey', '^daily-cap-notice:[0-9a-fA-F-]{36}:[0-9]{4}-[0-9]{2}-[0-9]{2}:eighty_percent$', 200)
      or not atum_private.json_text(p_input->'publishedEvent', '^\$[!-~]+$', 1024) then
      raise exception 'matrix_invalid';
    end if;
  else
    raise exception 'matrix_invalid';
  end if;
  if not atum_private.cloud_controller_current(p_controller, p_credential_digest) then
    raise exception 'matrix_denied';
  end if;
  if not atum_private.cloud_owner_serial((select owner from atum_private.cloud_enrollments
      where executor = p_executor and controller = p_controller)) then
    raise exception 'matrix_denied' using detail = 'not_eligible';
  end if;
  select * into e from atum_private.cloud_enrollments
    where executor = p_executor and controller = p_controller for share;
  select * into x from atum.matrix_executors
    where id = p_executor and owner = e.owner for share;
  if e.id is null or e.kind <> 'cloud' or e.agent is null
    or e.state <> 'active' or e.trust <> 'trusted'
    or x.id is null or x.state <> 'active' or x.expires_at <= clock_timestamp() then
    raise exception 'matrix_denied' using detail = 'not_eligible';
  end if;
  select * into a from atum.matrix_agents
    where principal = e.agent and owner = e.owner and app_id is null;
  if not found then raise exception 'matrix_denied' using detail = 'not_eligible'; end if;
  if v_op = 'claim' then
    v_result := atum_private.matrix_model_daily_notice_claim(e.owner, e.agent, (p_input->>'claimToken')::uuid);
  else
    v_result := atum_private.matrix_model_daily_notice_published(e.owner, e.agent,
      p_input->>'noticeKey', p_input->>'publishedEvent', (p_input->>'claimToken')::uuid);
  end if;
  return jsonb_build_object('profile', 'atum.daily-cap-notice/1') || v_result;
end
$$;
revoke all on function atum.cloud_controller_daily_cap_notice(uuid,text,uuid,jsonb)
  from public, anon, authenticated, ledger_service, atum_drive_ingress;
grant execute on function atum.cloud_controller_daily_cap_notice(uuid,text,uuid,jsonb) to service_role;

-- atum.agent-home/1.7 additive status codes: the quiet warning and the terminal daily-cap refusal.
alter table atum_private.cloud_agent_outbox
  drop constraint cloud_agent_outbox_status_code_check,
  add constraint cloud_agent_outbox_status_code_check check (status_code in (
    'stopped','failed','deadline','couldnt_confirm','unfunded','trial_expired','queue_full',
    'memory_not_saved','couldnt_verify_mac','resuming_on_device','attachment_unsupported',
    'thread_unsupported','saved_to_drive','saved_as_copy','save_unconfirmed','reply_unreadable',
    'turn_limit','reminder_missed','stuck','access_final','daily_cap','daily_cap_warning'));

-- 0240's validator with the same two codes added to the status branch.
create or replace function atum_private.cloud_agent_outbox_ref_valid(
  p jsonb,p_owner uuid,p_agent uuid) returns boolean
language sql immutable set search_path=pg_catalog,pg_temp as $$
  select case p->>'kind'
      when 'answer' then atum_private.json_keys_exact(
          p,array['outboxId','kind','bodySha256','bodyKey'],array['statusCode'])
        and (not p ? 'statusCode' or p->>'statusCode' in
          ('memory_not_saved','saved_to_drive','saved_as_copy','save_unconfirmed'))
      when 'status' then atum_private.json_keys_exact(
          p,array['outboxId','kind','statusCode','bodySha256','bodyKey'])
        and p->>'statusCode' in (
          'stopped','failed','deadline','couldnt_confirm','unfunded','trial_expired','queue_full',
          'memory_not_saved','couldnt_verify_mac','resuming_on_device','attachment_unsupported',
          'thread_unsupported','saved_to_drive','saved_as_copy','save_unconfirmed','reply_unreadable',
          'turn_limit','reminder_missed','stuck','access_final','daily_cap','daily_cap_warning')
      when 'file' then atum_private.json_keys_exact(
          p,array['outboxId','kind','bodySha256','bodyKey'])
      else false end
    and atum_private.json_uuid(p->'outboxId')
    and atum_private.json_text(p->'bodySha256','^[a-f0-9]{64}$',64)
    and p->>'bodyKey'='v1/'||p_owner::text||'/'||p_agent::text
      ||'/outbox/'||(p->>'outboxId')
$$;
revoke all on function atum_private.cloud_agent_outbox_ref_valid(jsonb,uuid,uuid)
  from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;

commit;
