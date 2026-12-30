-- Shared persistent `queue_full` refusal for cloud controller Matrix intake (Step 2).
--
-- Prerequisite (rollout order): Shell PR #1350 (`apps/shell/src/lib/agent-home-authority.ts`)
-- strictly translates the exact four-key enqueue answer
--   {"seq": <bigint>, "state": "dropped", "duplicate": <bool>, "terminalReason": "queue_full"}
-- into HTTP 409 `queue_full` on both fresh and duplicate calls, while leaving ordinary
-- `{seq, state, duplicate}` answers (including stale drops) as HTTP 200.
--
-- Scope:
--   1. md5-guarded single-seam transform of `atum_private.cloud_controller_agent_pre_0316`
--      (the inner enqueue implementation under `atum.cloud_controller_agent` ->
--      `pre_0638` -> `pre_0353` -> `pre_0328` -> `pre_0316`):
--        - Preserves cap error precedence for unregistered device origins without storing them.
--        - When the 100-per-agent or 200-per-owner live cap is hit for `source = 'matrix'`,
--          inserts a terminal `state = 'dropped'`, `terminal_reason = 'queue_full'` row under
--          the existing unique Matrix key `(agent_principal, room_id, event_id)` and returns
--          `{seq, state: 'dropped', duplicate: false, terminalReason: 'queue_full'}`.
--        - When a duplicate `source = 'matrix'` enqueue matches a recorded `dropped`/`queue_full`
--          row (with matching `request_hash`, whether full or after capacity returns), returns
--          `{seq, state: 'dropped', duplicate: true, terminalReason: 'queue_full'}` so a retrier
--          recovers a lost 409 and no fresh host re-admits the refused event.
--        - Non-`queue_full` drops (e.g. `stale`) keep returning `{seq, state, duplicate: true}`.
--        - Non-`matrix` sources (`occurrence`, `followup`) at the cap keep raising `PT409`
--          `matrix_conflict` (`detail = 'queue_full'`) without writing a row.
--   2. F2 bounded retention for recorded `queue_full` refusal rows:
--        - Partial index scoped solely to `(source = 'matrix', state = 'dropped',
--          terminal_reason = 'queue_full')` ordered by `(enqueued_at, agent_principal, seq)`.
--        - Private hourly retention function `atum_private.cloud_agent_queue_refusal_retention`
--          pruning only `queue_full` refusal rows older than 30 days (far beyond the 10-minute
--          cursor overlap, 24-hour notice-retry window, and multi-day failover holds) in bounded
--          `FOR UPDATE SKIP LOCKED` batches, scheduled via `pg_cron` when available.
--
-- Security & client-trust invariant:
--   - Zero client-facing grants or policies; `atum_private.cloud_agent_queue` remains private
--     with RLS enabled and no policies.
--   - `atum_private.cloud_controller_agent_pre_0316` preserves `SECURITY DEFINER`,
--     `SET search_path = pg_catalog, pg_temp`, owner, and owner-only ACL.
--   - `atum_private.cloud_agent_queue_refusal_retention` is `SECURITY DEFINER`,
--     `SET search_path = pg_catalog, pg_temp`, and owner-only (`pg_cron`).

begin;
set local lock_timeout = '5s';

do $replace$
declare
  v_body text;
  v_installed text;
  v_expected text;
  v_dup_old constant text := $dup_old$    if found then
      if q.request_hash is distinct from p_input->>'requestHash' or (q.source='followup' and (q.room_id<>p_input->>'roomId' or q.event_id<>p_input->>'eventId'))
        then raise exception 'matrix_invalid' using detail='invalid'; end if;
      return jsonb_build_object('seq',q.seq,'state',q.state,'duplicate',true);
    end if;
$dup_old$;
  v_dup_new constant text := $dup_new$    if found then
      if q.request_hash is distinct from p_input->>'requestHash' or (q.source='followup' and (q.room_id<>p_input->>'roomId' or q.event_id<>p_input->>'eventId'))
        then raise exception 'matrix_invalid' using detail='invalid'; end if;
      if q.source='matrix' and q.state='dropped' and q.terminal_reason='queue_full' then
        return jsonb_build_object('seq',q.seq,'state',q.state,'duplicate',true,'terminalReason','queue_full');
      end if;
      return jsonb_build_object('seq',q.seq,'state',q.state,'duplicate',true);
    end if;
$dup_new$;
  v_cap_old constant text := $cap_old$    if (select count(*) from atum_private.cloud_agent_queue where agent_principal=e.agent and state in ('queued','waiting_device','taken'))>=100
      or (select count(*) from atum_private.cloud_agent_queue where owner_principal=e.owner and state in ('queued','waiting_device','taken'))>=200
    then raise exception 'matrix_conflict' using errcode='PT409',detail='queue_full'; end if;
    -- A device origin names one of this owner's registered device services (0180).
    if v_origin->>'kind'='device' and not exists(select 1 from atum_private.device_services d
        where d.device_service_id=(v_origin->>'deviceServiceId')::uuid and d.owner_principal=e.owner)
      then raise exception 'matrix_invalid' using detail='invalid'; end if;
$cap_old$;
  v_cap_new constant text := $cap_new$    if (select count(*) from atum_private.cloud_agent_queue where agent_principal=e.agent and state in ('queued','waiting_device','taken'))>=100
      or (select count(*) from atum_private.cloud_agent_queue where owner_principal=e.owner and state in ('queued','waiting_device','taken'))>=200
    then
      -- Keep the original cap error for non-Matrix requests and unknown devices.
      -- No refusal may persist an unregistered origin_device_service.
      if p_input->>'source'<>'matrix' or (v_origin->>'kind'='device' and not exists(
          select 1 from atum_private.device_services d
          where d.device_service_id=(v_origin->>'deviceServiceId')::uuid and d.owner_principal=e.owner)) then
        raise exception 'matrix_conflict' using errcode='PT409',detail='queue_full'; end if;
      -- 0664: record a terminal refusal so no host can re-admit the refused event after capacity
      -- returns; the Shell (#1350) translates this exact shape (fresh and duplicate) to HTTP 409 queue_full.
      insert into atum_private.cloud_agent_queue(owner_principal,agent_principal,source,room_id,event_id,request_hash,
          origin_kind,origin_device_service,origin_assertion_hash,sender_device,state,terminal_reason)
        values(e.owner,e.agent,'matrix',p_input->>'roomId',p_input->>'eventId',p_input->>'requestHash',
          v_origin->>'kind',(v_origin->>'deviceServiceId')::uuid,v_origin->>'assertionHash',p_input->>'senderDevice',
          'dropped','queue_full')
        returning * into q;
      return jsonb_build_object('seq',q.seq,'state','dropped','duplicate',false,'terminalReason','queue_full');
    end if;
    -- A device origin names one of this owner's registered device services (0180).
    if v_origin->>'kind'='device' and not exists(select 1 from atum_private.device_services d
        where d.device_service_id=(v_origin->>'deviceServiceId')::uuid and d.owner_principal=e.owner)
      then raise exception 'matrix_invalid' using detail='invalid'; end if;
$cap_new$;
begin
  select prosrc into v_body
    from pg_proc
    where oid = to_regprocedure('atum_private.cloud_controller_agent_pre_0316(uuid,text,uuid,jsonb)');
  if v_body is null or md5(v_body) is distinct from '0a8a3deb81552dafbf78d6af1fe576f5' then
    raise exception '0664 refused: atum_private.cloud_controller_agent_pre_0316 changed after review';
  end if;
  if (length(v_body) - length(replace(v_body, v_dup_old, ''))) / length(v_dup_old) <> 1 then
    raise exception '0664 refused: enqueue duplicate anchor not found exactly once';
  end if;
  if (length(v_body) - length(replace(v_body, v_cap_old, ''))) / length(v_cap_old) <> 1 then
    raise exception '0664 refused: queue_full cap anchor not found exactly once';
  end if;

  v_body := replace(v_body, v_dup_old, v_dup_new);
  v_body := replace(v_body, v_cap_old, v_cap_new);
  v_expected := md5(v_body);

  execute format(
    $sql$create or replace function atum_private.cloud_controller_agent_pre_0316(p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb)
      returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as %L$sql$,
    v_body
  );

  select prosrc into v_installed
    from pg_proc
    where oid = to_regprocedure('atum_private.cloud_controller_agent_pre_0316(uuid,text,uuid,jsonb)');
  if v_installed is distinct from v_body or md5(v_installed) is distinct from v_expected then
    raise exception '0664 failed: atum_private.cloud_controller_agent_pre_0316 did not install as transformed';
  end if;
end $replace$;

revoke all on function atum_private.cloud_controller_agent_pre_0316(uuid, text, uuid, jsonb)
  from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;

-- ── F2: Bounded retention for recorded `queue_full` refusal rows ────────────────────
-- Refusal rows never enter the live indexes and are never referenced by outbox or company run
-- rows. Keep them for 30 days (covering overlap, 24h notice retries, and multi-day holds), then
-- prune in bounded skip-locked batches on an hourly schedule so the table cannot grow unboundedly.

create index if not exists cloud_agent_queue_refusal_retention_idx
  on atum_private.cloud_agent_queue (enqueued_at, agent_principal, seq)
  where source = 'matrix' and state = 'dropped' and terminal_reason = 'queue_full';

create function atum_private.cloud_agent_queue_refusal_retention(p_batch integer default 10000) returns integer
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_deleted integer;
begin
  if p_batch is null or p_batch not between 1 and 20000 then
    raise exception 'invalid_request' using errcode = '22023';
  end if;

  with expired as (
    select q.agent_principal, q.seq
      from atum_private.cloud_agent_queue q
      where q.source = 'matrix'
        and q.state = 'dropped'
        and q.terminal_reason = 'queue_full'
        and q.enqueued_at < clock_timestamp() - interval '30 days'
        and not exists (
          select 1 from atum_private.cloud_agent_outbox ob
            where ob.agent_principal = q.agent_principal and ob.queue_seq = q.seq)
        and not exists (
          select 1 from atum_private.company_ai_runs r
            where r.agent = q.agent_principal and r.queue_seq = q.seq)
      order by q.enqueued_at, q.agent_principal, q.seq
      limit p_batch
      for update skip locked
  )
  delete from atum_private.cloud_agent_queue q
    using expired e
    where q.agent_principal = e.agent_principal and q.seq = e.seq;
  get diagnostics v_deleted = row_count;
  return v_deleted;
end $$;

revoke all on function atum_private.cloud_agent_queue_refusal_retention(integer)
  from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;

do $$
declare
  v_job bigint;
begin
  -- Both the scheduler and its job table must exist: a CI step stubs cron.schedule without cron.job.
  if to_regclass('cron.job') is not null and to_regprocedure('cron.schedule(text,text,text)') is not null then
    select jobid into v_job from cron.job where jobname = 'atum-cloud-queue-refusal-retention' limit 1;
    if v_job is not null then perform cron.unschedule(v_job); end if;
    perform cron.schedule(
      'atum-cloud-queue-refusal-retention',
      '55 * * * *',
      'select atum_private.cloud_agent_queue_refusal_retention()'
    );
  end if;
end $$;

commit;
