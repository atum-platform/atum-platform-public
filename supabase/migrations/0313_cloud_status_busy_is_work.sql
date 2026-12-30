-- 0313: cloud readiness says `busy` only while a turn is in flight.
--
-- Evidence (atum-app walkthrough r3, G8).  A fresh cloud assistant showed readiness `busy` from the moment its enrollment was
-- trusted and for the whole idle time after the last reply (checked ten minutes after the first turn, and again after the
-- last).  atum.cloud_execution_status (0159, as 0216 redefines it) called an agent busy whenever its cloud executor held an
-- unexpired lease row, and the controller holds that lease continuously while it serves the agent, so `busy` meant "served",
-- not "working".  The platform already has the right predicate: atum_private.matrix_cloud_holder_busy (0168) is true while an
-- invocation stamped with the holder's live term is claimed, dispatched, or completed and not yet published, and 0243 made the
-- scheduler's inventory use exactly that for its own `working`.  This migration makes the status use it too.
--
-- The rule.  A cloud executor that is active, trusted and unexpired is `busy` when it holds a live lease AND that term has work
-- in flight, otherwise `ready`.  Nothing else changes: `starting`, `recovery_needed`, `offline`, the local-executor arm (an
-- interactive Mac turn is unstamped; it keeps 0216's rule), the response shape and the privileges.  The controllers' own
-- readers accept both `ready` and `busy`, so none of them changes behaviour.
--
-- Guard.  Replaces ONE body, production's exactly: atum.cloud_execution_status(uuid), md5 97fd034f57006f2dd19dc6f6a78840d1
-- (0216's text, read from production on 2026-10-25).  It refuses on any other body, so a second apply refuses too.
-- Rollback: supabase/rollbacks/0313_cloud_status_busy_is_work.down.sql (restores 0216's body).
begin;
set local lock_timeout = '5s';

do $guard$
begin
  if to_regprocedure('atum_private.matrix_cloud_holder_busy(uuid,uuid,uuid)') is null then
    raise exception '0313 refused: 0168 (cloud local preference) must be applied first';
  end if;
  -- A missing function reads as null, which is distinct from every md5, so it refuses too.
  if md5((select prosrc from pg_proc where oid = to_regprocedure('atum.cloud_execution_status(uuid)')))
      is distinct from '97fd034f57006f2dd19dc6f6a78840d1' then
    raise exception '0313 refused: atum.cloud_execution_status is not the reviewed 0216 body';
  end if;
end $guard$;

-- 0216's body; the one edit is the cloud `busy` arm marked 0313.
create or replace function atum.cloud_execution_status(p_owner uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare agents jsonb;
begin
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  select coalesce(jsonb_agg(jsonb_build_object('agentPrincipal',m.principal,
    'readiness',case
      when ce.id is not null and ce.trust='recovery_needed' then 'recovery_needed'
      when ce.id is not null and ce.state in ('provisioning','awaiting_trust') then 'starting'
      when ce.id is not null and ce.state='active' and ce.trust='trusted' and cx.state='active' and cx.expires_at>clock_timestamp()
        then case when cl.agent is not null and cl.expires_at>clock_timestamp()
          and atum_private.matrix_cloud_holder_busy(m.principal,ce.executor,cl.token) then 'busy' else 'ready' end
      when ce.id is null and lx.id is not null and lx.state='active' and lx.expires_at>clock_timestamp()
        then case when ll.agent is not null and ll.expires_at>clock_timestamp() then 'busy' else 'ready' end
      else 'offline' end,
    'executor',case when ce.id is not null then 'cloud' when lx.id is not null and lx.state='active' and lx.expires_at>clock_timestamp() then 'local' else null end,
    'enrollment',case when ce.id is null then null else jsonb_build_object('enrollmentId',ce.id,'state',ce.state,'trust',ce.trust) end)
    order by m.principal),'[]'::jsonb) into agents
  from atum.matrix_agents m join atum.principals p on p.id=m.principal and p.state='active'
    join atum.assistants a on a.principal=m.principal and a.owner_principal=m.owner and a.status='active'
    left join lateral (select * from atum_private.cloud_enrollments e where e.owner=m.owner and e.agent=m.principal and e.kind='cloud'
      and e.state<>'revoked' order by (e.state='active') desc,e.created_at desc,e.id desc limit 1) ce on true
    left join atum.matrix_executors cx on cx.id=ce.executor
    left join atum_private.matrix_executor_leases cl on cl.agent=m.principal and cl.executor=ce.executor
    left join lateral (select x.* from atum.matrix_executors x where x.owner=m.owner and x.agent=m.principal and x.kind='local'
      order by x.updated_at desc limit 1) lx on true
    left join atum_private.matrix_executor_leases ll on ll.agent=m.principal and ll.executor=lx.id
  where m.owner=p_owner and m.app_id is null;
  return jsonb_build_object('agents',agents,'scheduling',jsonb_build_object('available',false,'reason','not_yet_supported'));
end $$;

do $check$
begin
  if md5((select prosrc from pg_proc where oid = to_regprocedure('atum.cloud_execution_status(uuid)'))) is distinct from 'c835069876db2689e1798bd7f84a5f3d' then
    raise exception '0313 failed: the installed body is not the reviewed one';
  end if;
end $check$;

revoke all on function atum.cloud_execution_status(uuid) from public,anon,authenticated;
grant execute on function atum.cloud_execution_status(uuid) to service_role;

commit;
