-- Native pilot: optional daily limits in the existing admin-checked funding RPC.
-- NULL/omitted means retain current daily policy, never silently remove a cap.
begin;
set local lock_timeout='5s';
alter table atum_private.company_funding_changes
 add column company_daily_limit_micro_protons bigint,
 add column requester_daily_limit_micro_protons bigint;
create function atum.company_funding_configure(p_actor uuid,p_company uuid,p_request uuid,p_enabled boolean,p_task_limit bigint,
 p_company_daily_limit_micro_protons bigint,p_requester_daily_limit_micro_protons bigint)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_prior atum_private.company_funding_changes;
begin
  if p_request is null or p_enabled is null or p_task_limit is null or p_task_limit not between 1 and 9007199254740991
    then raise exception 'matrix_invalid'; end if;
  if (p_company_daily_limit_micro_protons is not null and p_company_daily_limit_micro_protons not between 1 and 9007199254740991)
    or (p_requester_daily_limit_micro_protons is not null and p_requester_daily_limit_micro_protons not between 1 and 9007199254740991)
    then raise exception 'matrix_invalid'; end if;
  perform atum_private.company_actor(p_actor);
  perform pg_advisory_xact_lock(hashtextextended('company-funding-actor:'||p_actor::text,167));
  perform 1 from atum_private.company_workspaces where principal=p_company for update;
  if atum_private.company_role(p_actor,p_company)<>'admin' then raise exception 'matrix_denied'; end if;
  select * into v_prior from atum_private.company_funding_changes where actor=p_actor and request=p_request;
  if found then
    if (v_prior.company,v_prior.enabled,v_prior.task_limit,v_prior.company_daily_limit_micro_protons,v_prior.requester_daily_limit_micro_protons) is distinct from (p_company,p_enabled,p_task_limit,p_company_daily_limit_micro_protons,p_requester_daily_limit_micro_protons)
      then raise exception 'matrix_request_conflict' using errcode='PT409'; end if;
  else
    insert into atum_private.company_funding_policy(company,enabled,task_limit,company_daily_limit_micro_protons,requester_daily_limit_micro_protons)
      values(p_company,p_enabled,p_task_limit,p_company_daily_limit_micro_protons,p_requester_daily_limit_micro_protons)
      on conflict(company) do update set enabled=excluded.enabled,task_limit=excluded.task_limit,
        company_daily_limit_micro_protons=coalesce(excluded.company_daily_limit_micro_protons,atum_private.company_funding_policy.company_daily_limit_micro_protons),
        requester_daily_limit_micro_protons=coalesce(excluded.requester_daily_limit_micro_protons,atum_private.company_funding_policy.requester_daily_limit_micro_protons),
        revision=atum_private.company_funding_policy.revision+1;
    insert into atum_private.company_funding_changes(actor,request,company,enabled,task_limit,company_daily_limit_micro_protons,requester_daily_limit_micro_protons)
      values(p_actor,p_request,p_company,p_enabled,p_task_limit,p_company_daily_limit_micro_protons,p_requester_daily_limit_micro_protons);
  end if;
  return atum.company_wallet(p_actor,p_company);
end $$;

-- Preserve the original RPC identity and ACL contract, including regprocedure
-- privilege lookups. No defaults on the extended overload: untyped SQL and
-- PostgREST calls with five arguments must resolve to this wrapper uniquely.
create or replace function atum.company_funding_configure(p_actor uuid,p_company uuid,p_request uuid,p_enabled boolean,p_task_limit bigint)
returns jsonb language sql security definer set search_path=pg_catalog,pg_temp as $$
 select atum.company_funding_configure(p_actor,p_company,p_request,p_enabled,p_task_limit,null::bigint,null::bigint)
$$;
revoke all on function atum.company_funding_configure(uuid,uuid,uuid,boolean,bigint) from public,anon,authenticated;
grant execute on function atum.company_funding_configure(uuid,uuid,uuid,boolean,bigint) to service_role;

revoke all on function atum.company_funding_configure(uuid,uuid,uuid,boolean,bigint,bigint,bigint) from public,anon,authenticated;
grant execute on function atum.company_funding_configure(uuid,uuid,uuid,boolean,bigint,bigint,bigint) to service_role;
-- Enrollment readiness is independent of key custody. Keys use hermes_usage_keys.
create function atum.company_pilot_key_ready(p_company uuid,p_agent uuid) returns boolean
language sql security definer set search_path=pg_catalog,pg_temp as $$
 select atum_private.company_runtime_eligible(p_company,p_agent)
 and exists(select 1 from atum_private.s2_company_turn_tariffs where agent=p_agent)
 and exists(select 1 from atum_private.company_funding_policy where company=p_company and enabled)
$$;
revoke all on function atum.company_pilot_key_ready(uuid,uuid) from public,anon,authenticated;
grant execute on function atum.company_pilot_key_ready(uuid,uuid) to service_role;
-- Service-only identity projection: no personal signup and no company device impersonation.
create function atum.company_pilot_matrix_binding(p_company uuid,p_agent uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare result jsonb;
begin
 if not atum_private.company_runtime_eligible(p_company,p_agent)
 or not exists(select 1 from atum_private.s2_company_turn_tariffs where agent=p_agent)
 then raise exception 'matrix_denied'; end if;
 select jsonb_build_object('masUser',mas_user,'deviceId','ATUM_HERMES_'||replace(p_agent::text,'-',''))
 into result from atum.matrix_agents where principal=p_agent and owner=p_company;
 if result is null then raise exception 'matrix_denied'; end if;
 return result;
end $$;
revoke all on function atum.company_pilot_matrix_binding(uuid,uuid) from public,anon,authenticated;
grant execute on function atum.company_pilot_matrix_binding(uuid,uuid) to service_role;
notify pgrst,'reload schema';
commit;
