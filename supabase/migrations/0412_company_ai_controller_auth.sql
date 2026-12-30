-- 0412: Shell controller identity must be current and bound to the task before any effect.
-- Legacy arities are owner/internal-only (plus existing trusted ledger_operator grants).
-- Ship Shell first then apply 0412 immediately (no general gate closure); see session log.
begin;
set local lock_timeout='10s';
create function atum_private.company_ai_controller_run_assert_0412(
  p_controller uuid,p_credential_digest text,p_task uuid
) returns void language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if not coalesce(atum_private.cloud_controller_current(p_controller,p_credential_digest),false) then
    raise exception 'matrix_denied';
  end if;
  -- Match the run binding used by company_ai_invocation. Do not require an active
  -- lease/run here: settlement of a stopped run must still release its hold.
  perform 1 from atum_private.company_ai_runs r
    join atum_private.company_ai_agents ai on ai.company=r.company and ai.agent=r.agent
    join atum_private.cloud_enrollments ce on ce.executor=ai.executor
      and ce.controller=p_controller and ce.kind='company_ai'
    where r.task=p_task for update of r;
  if not found then raise exception 'matrix_denied';end if;
end $$;
revoke all on function atum_private.company_ai_controller_run_assert_0412(uuid,text,uuid)
  from public,anon,authenticated,service_role,ledger_service;

revoke all on function atum.company_funding_reserve_v2(uuid,bigint,integer) from public,anon,authenticated,service_role;
create function atum.company_funding_reserve_v2(p_task uuid,p_model_ceiling bigint,p_compute_seconds integer,p_controller uuid,p_credential_digest text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  perform atum_private.company_ai_controller_run_assert_0412(p_controller,p_credential_digest,p_task);
  -- Only creation needs a live, trusted enrollment; settlement must still release holds.
  perform 1 from atum_private.company_ai_runs r
    join atum_private.company_ai_agents ai on ai.company=r.company and ai.agent=r.agent
    join atum_private.cloud_enrollments ce on ce.executor=ai.executor
    where r.task=p_task and ce.controller=p_controller and ce.kind='company_ai'
      and ce.state='active' and ce.trust='trusted' for share of ce;
  if not found then raise exception 'matrix_denied'; end if;
  return atum.company_funding_reserve_v2(p_task,p_model_ceiling,p_compute_seconds);
end $$;
revoke all on function atum.company_funding_reserve_v2(uuid,bigint,integer,uuid,text) from public,anon,authenticated,service_role,ledger_service;
grant execute on function atum.company_funding_reserve_v2(uuid,bigint,integer,uuid,text) to service_role;

revoke all on function atum.company_funding_check_v2(uuid) from public,anon,authenticated,service_role;
create function atum.company_funding_check_v2(p_reservation uuid,p_controller uuid,p_credential_digest text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  -- Preserve the unknown-reservation contract, but only for a current credential.
  if not coalesce(atum_private.cloud_controller_current(p_controller,p_credential_digest),false) then
    raise exception 'matrix_denied';
  end if;
  if not exists(select 1 from atum_private.company_funding_reservations where id=p_reservation) then
    return atum.company_funding_check_v2(p_reservation);
  end if;
  perform atum_private.company_ai_controller_run_assert_0412(p_controller,p_credential_digest,(select task from atum_private.company_funding_reservations where id=p_reservation));
  return atum.company_funding_check_v2(p_reservation);
end $$;
revoke all on function atum.company_funding_check_v2(uuid,uuid,text) from public,anon,authenticated,service_role,ledger_service;
grant execute on function atum.company_funding_check_v2(uuid,uuid,text) to service_role;

revoke all on function atum.company_funding_settle_v2(uuid,jsonb,integer,text) from public,anon,authenticated,service_role;
create function atum.company_funding_settle_v2(p_reservation uuid,p_receipts jsonb,p_compute_seconds integer,p_key text,p_controller uuid,p_credential_digest text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  perform atum_private.company_ai_controller_run_assert_0412(p_controller,p_credential_digest,(select task from atum_private.company_funding_reservations where id=p_reservation));
  return atum.company_funding_settle_v2(p_reservation,p_receipts,p_compute_seconds,p_key);
end $$;
revoke all on function atum.company_funding_settle_v2(uuid,jsonb,integer,text,uuid,text) from public,anon,authenticated,service_role,ledger_service;
grant execute on function atum.company_funding_settle_v2(uuid,jsonb,integer,text,uuid,text) to service_role;

revoke all on function atum.company_ai_publish_check(uuid,uuid,text,bigint) from public,anon,authenticated,service_role;
create function atum.company_ai_publish_check(p_task uuid,p_outbox uuid,p_scope_digest text,p_correction_revision bigint,p_controller uuid,p_credential_digest text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  perform atum_private.company_ai_controller_run_assert_0412(p_controller,p_credential_digest,p_task);
  return atum.company_ai_publish_check(p_task,p_outbox,p_scope_digest,p_correction_revision);
end $$;
revoke all on function atum.company_ai_publish_check(uuid,uuid,text,bigint,uuid,text) from public,anon,authenticated,service_role,ledger_service;
grant execute on function atum.company_ai_publish_check(uuid,uuid,text,bigint,uuid,text) to service_role;
notify pgrst,'reload schema';
commit;
