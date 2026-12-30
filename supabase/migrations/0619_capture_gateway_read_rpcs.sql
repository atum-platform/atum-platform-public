-- W5A-VOICE-WIDGETS Platform P2 Fix: Service-role-only Gateway read & lookup RPCs.
--
-- Eliminates direct queries against `atum_private.capture_jobs` from the Gateway
-- capture service (whose DB login is `service_role`, which has zero direct table
-- privileges on `atum_private.*`) and resolves public `capture_id` UUIDs to
-- internal `job_id` / command / occurrence metadata for cloud-controller routes.
--
-- Security & Client-Trust Invariants (AGENTS.md §3):
--   * Strictly additive over `0617_voice_capture.sql` (no schema mutations).
--   * Every RPC is `SECURITY DEFINER` with `set search_path = pg_catalog, pg_temp`,
--     revoked from `public`, `anon`, `authenticated`, `ledger_service`, and
--     `atum_drive_ingress`, and granted `EXECUTE` strictly to `service_role`.
--   * Never returns `sealed_key_material`, `lease_token_digest`,
--     `intake_fingerprint`, or any credential/secret column.
begin;
set local lock_timeout = '5s';

create function atum.capture_job_routing_context(p_job_id uuid) returns jsonb
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_job atum_private.capture_jobs;
begin
  if p_job_id is null then
    raise exception 'capture_invalid_request' using errcode = 'PT400';
  end if;

  select * into v_job
  from atum_private.capture_jobs
  where id = p_job_id;
  if not found then
    return null;
  end if;

  return jsonb_build_object(
    'jobId', v_job.id,
    'owner', v_job.owner,
    'captureId', v_job.capture_id,
    'roomId', v_job.room_id,
    'eventId', v_job.event_id,
    'deviceBound', v_job.device_bound,
    'recordedAt', atum_private.capture_iso_utc(v_job.recorded_at),
    'tz', v_job.tz,
    'source', v_job.source,
    'durationMs', v_job.duration_ms,
    'state', v_job.state,
    'transcript', v_job.transcript,
    'transcriptSha256', v_job.transcript_sha256,
    'transcriptSegments', coalesce(v_job.transcript_segments, '[]'::jsonb),
    'deliveryRoute', v_job.delivery_route,
    'deliveryReceiptCode', v_job.delivery_receipt_code,
    'deliveryAgentUserId', v_job.delivery_agent_user_id,
    'offerAgentUserId', v_job.offer_agent_user_id,
    'deliveryAttempts', v_job.delivery_attempts,
    'deliveryDeadlineAt', case
      when v_job.delivery_deadline_at is not null
        then atum_private.capture_iso_utc(v_job.delivery_deadline_at)
      else null
    end
  );
end $$;

create function atum.capture_due_deliveries(p_limit integer default 20) returns jsonb
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_now timestamptz := clock_timestamp();
  v_jobs jsonb;
begin
  if p_limit is null or p_limit not between 1 and 200 then
    raise exception 'capture_invalid_request' using errcode = 'PT400';
  end if;

  select coalesce(
    jsonb_agg(
      jsonb_build_object(
        'jobId', j.id,
        'owner', j.owner,
        'captureId', j.capture_id,
        'roomId', j.room_id,
        'eventId', j.event_id,
        'deviceBound', j.device_bound,
        'recordedAt', atum_private.capture_iso_utc(j.recorded_at),
        'tz', j.tz,
        'source', j.source,
        'durationMs', j.duration_ms,
        'state', j.state,
        'transcript', j.transcript,
        'transcriptSha256', j.transcript_sha256,
        'transcriptSegments', coalesce(j.transcript_segments, '[]'::jsonb),
        'deliveryRoute', j.delivery_route,
        'deliveryReceiptCode', j.delivery_receipt_code,
        'deliveryAgentUserId', j.delivery_agent_user_id,
        'offerAgentUserId', j.offer_agent_user_id,
        'deliveryAttempts', j.delivery_attempts,
        'deliveryDeadlineAt', case
          when j.delivery_deadline_at is not null
            then atum_private.capture_iso_utc(j.delivery_deadline_at)
          else null
        end
      )
      order by j.delivery_next_attempt_at asc nulls first, j.id asc
    ),
    '[]'::jsonb
  )
  into v_jobs
  from (
    select *
    from atum_private.capture_jobs
    where state = 'delivering'
      and (delivery_next_attempt_at is null or delivery_next_attempt_at <= v_now)
    order by delivery_next_attempt_at asc nulls first, id asc
    limit p_limit
  ) j;

  return jsonb_build_object('jobs', v_jobs);
end $$;

create function atum.capture_job_for_capture(
  p_capture_id uuid,
  p_controller uuid default null,
  p_executor uuid default null
) returns jsonb
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_owner uuid;
  v_agent uuid;
  v_match_count integer;
  v_job atum_private.capture_jobs;
  v_cmd atum_private.capture_commands;
  v_cmd_found boolean := false;
  v_occ_id uuid;
begin
  if p_capture_id is null
     or (p_controller is null) <> (p_executor is null) then
    raise exception 'capture_invalid_request' using errcode = 'PT400';
  end if;

  if p_controller is not null then
    select e.owner, e.agent
    into v_owner, v_agent
    from atum_private.cloud_enrollments e
    where e.controller = p_controller
      and e.executor = p_executor
      and e.kind = 'cloud';
    if not found then
      return null;
    end if;

    select * into v_job
    from atum_private.capture_jobs
    where owner = v_owner
      and capture_id = p_capture_id;
    if not found then
      return null;
    end if;
  else
    select count(*)::int into v_match_count
    from atum_private.capture_jobs
    where capture_id = p_capture_id;
    if v_match_count = 0 then
      return null;
    end if;
    if v_match_count > 1 then
      raise exception 'capture_conflict' using errcode = 'PT409';
    end if;

    select * into v_job
    from atum_private.capture_jobs
    where capture_id = p_capture_id;
  end if;

  select * into v_cmd
  from atum_private.capture_commands
  where job_id = v_job.id
    and (v_agent is null or agent = v_agent);
  v_cmd_found := found;

  if v_cmd_found then
    v_occ_id := v_cmd.occurrence_id;
    if v_occ_id is null then
      select o.id into v_occ_id
      from atum_private.cloud_occurrences o
      where o.agent = v_cmd.agent
        and o.schedule_id = v_cmd.schedule_id
        and o.occurrence_at_ms = v_cmd.occurrence_at_ms
      limit 1;
    end if;
  end if;

  return jsonb_build_object(
    'jobId', v_job.id,
    'owner', v_job.owner,
    'captureId', v_job.capture_id,
    'state', v_job.state,
    'command', case
      when v_cmd_found then jsonb_build_object(
        'agentPrincipal', v_cmd.agent,
        'agentUserId', v_cmd.agent_user_id,
        'scheduleId', v_cmd.schedule_id,
        'occurrenceAt', v_cmd.occurrence_at_ms,
        'roomId', v_cmd.room,
        'state', v_cmd.state,
        'occurrenceId', v_occ_id,
        'stopRequestedAt', case
          when v_cmd.stop_requested_at is not null
            then atum_private.capture_iso_utc(v_cmd.stop_requested_at)
          else null
        end
      )
      else null
    end
  );
end $$;

revoke all on function
  atum.capture_job_routing_context(uuid),
  atum.capture_due_deliveries(integer),
  atum.capture_job_for_capture(uuid, uuid, uuid)
  from public, anon, authenticated, ledger_service, atum_drive_ingress;

grant execute on function
  atum.capture_job_routing_context(uuid),
  atum.capture_due_deliveries(integer),
  atum.capture_job_for_capture(uuid, uuid, uuid)
  to service_role;

commit;
