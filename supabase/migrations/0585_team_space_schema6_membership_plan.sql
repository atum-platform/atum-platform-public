-- Schema 6 needs desired service authority before the human reconciliation receipt.
begin;

-- Read all bindings, human authority and generations from one MVCC snapshot.
-- Legacy callers retain their observation-based digest and CoS sync behavior.
create function atum_private.company_ai_membership_plan_snapshot(
  p_company uuid,p_channel uuid,p_manager_epoch bigint,p_current boolean
) returns jsonb language plpgsql stable security invoker set search_path=pg_catalog,pg_temp as $$
declare w atum_private.company_workspaces; ch atum_private.company_channels;
  room_row atum_private.company_channel_rooms; room_id text; desired jsonb; excluded jsonb;
  human_members jsonb; human_exclusions jsonb; digest_value text; needs boolean;
begin
  select * into w from atum_private.company_workspaces where principal=p_company;
  select * into ch from atum_private.company_channels where company=p_company and id=p_channel;
  if p_current and (w.principal is null or w.retired_at is not null or ch.id is null) then
    raise exception 'matrix_not_found' using errcode='PT404';
  end if;
  select * into room_row from atum_private.company_channel_rooms where company=p_company and channel=p_channel;
  room_id:=room_row.room;
  if w.principal is null or ch.id is null or room_id is null then
    raise exception 'matrix_unavailable' using errcode='PT503';
  end if;
  with reader_users as (
    select distinct r.principal,r.matrix_user,r.executor,r.assignment_epoch,
      bool_or(rm.desired and r.assignment_state='active' and s.state='active') desired
    from atum_private.company_project_reader_memberships rm
    join atum_private.company_project_readers r on r.executor=rm.reader
    join atum_private.company_project_sources s on s.id=rm.source and s.company=rm.company and s.project=rm.project
    where rm.company=p_company and rm.channel=p_channel
    group by r.principal,r.matrix_user,r.executor,r.assignment_epoch
  ), cos_user as (
    select ai.agent principal,m.matrix_user,ai.executor,ai.assignment_epoch,
      case when p_current then ai.enabled and ch.state='active' and w.retired_at is null
        else cm.desired end desired
    from atum_private.company_ai_agents ai join atum.matrix_agents m on m.principal=ai.agent and m.owner=ai.company
    left join atum_private.company_ai_channel_memberships cm
      on cm.company=ai.company and cm.agent=ai.agent and cm.channel=p_channel
    where ai.company=p_company and (p_current or cm.channel is not null)
  ), service_users as (
    select 'project_reader'::text kind,* from reader_users
    union all select 'company_cos'::text kind,* from cos_user
  )
  select coalesce(jsonb_agg(atum_private.company_ai_service_user(
      service.kind,service.principal,service.matrix_user,service.executor,service.assignment_epoch)
      order by case service.kind when 'project_reader' then 0 else 1 end,service.principal)
      filter(where service.desired),'[]'::jsonb),
    coalesce(jsonb_agg(atum_private.company_ai_service_user(
      service.kind,service.principal,service.matrix_user,service.executor,service.assignment_epoch)
      order by case service.kind when 'project_reader' then 0 else 1 end,service.principal)
      filter(where not service.desired),'[]'::jsonb)
    into desired,excluded from service_users service;
  if jsonb_array_length(desired)>100 or jsonb_array_length(excluded)>100
    or jsonb_array_length(desired)+jsonb_array_length(excluded)>100 then
    raise exception 'matrix_unavailable' using errcode='PT503';
  end if;
  -- Match the existing receipt digest once the exact human generation is reconciled.
  human_members:=to_jsonb(case when p_current then
    atum_private.company_channel_expected_members(p_company,p_channel) else room_row.reconciled_members end);
  human_exclusions:=to_jsonb(case when p_current then
    atum_private.company_channel_expected_exclusions(p_company,p_channel) else room_row.reconciled_exclusions end);
  digest_value:=ledger._fingerprint(jsonb_build_object(
    'companyId',p_company,'channelId',p_channel,'roomId',room_id,
    'companyGeneration',w.generation,'channelGeneration',ch.generation,
    'managerAssignmentEpoch',p_manager_epoch,
    'activeHumans',human_members,'excludedHumans',human_exclusions,
    'desiredServiceUsers',desired,'excludedServiceUsers',excluded
  ));
  select exists(
    select 1 from jsonb_array_elements(desired) expected
    left join atum_private.company_ai_service_observations observed
      on observed.company=p_company and observed.channel=p_channel
        and observed.principal=(expected->>'principal')::uuid
    where observed.principal is null or observed.kind<>expected->>'kind'
      or observed.user_id<>expected->>'userId' or observed.membership<>'join'
      or observed.combined_scope_digest<>digest_value
  ) or exists(
    select 1 from jsonb_array_elements(excluded) expected
    left join atum_private.company_ai_service_observations observed
      on observed.company=p_company and observed.channel=p_channel
        and observed.principal=(expected->>'principal')::uuid
    where observed.principal is null or observed.kind<>expected->>'kind'
      or observed.user_id<>expected->>'userId' or observed.membership not in ('leave','ban')
      or observed.combined_scope_digest<>digest_value
  ) or exists(
    select 1 from atum_private.company_ai_service_observations observed
    where observed.company=p_company and observed.channel=p_channel
      and not exists(select 1 from jsonb_array_elements(desired||excluded) expected
        where expected->>'principal'=observed.principal::text)
  ) into needs;
  return jsonb_build_object('schemaVersion',1,'companyId',p_company,'channelId',p_channel,
    'roomId',room_id,'companyGeneration',w.generation,'channelGeneration',ch.generation,
    'managerAssignmentEpoch',p_manager_epoch,'combinedScopeDigest',digest_value,
    'desiredServiceUsers',desired,'excludedServiceUsers',excluded,'needsReconcile',needs);
end $$;

create or replace function atum_private.company_ai_membership_plan(
  p_controller uuid,p_credential_digest text,p_company uuid,p_channel uuid
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare w atum_private.company_workspaces; ch atum_private.company_channels;
  manager atum_private.company_channel_manager; room_row atum_private.company_channel_rooms;
  a atum_private.company_ai_agents; room_id text;
begin
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest) then raise exception 'matrix_denied'; end if;
  select * into manager from atum_private.company_channel_manager
    where singleton and controller=p_controller and assignment_state='active'
      and trust='active' and session_state='active' and session_expires>clock_timestamp()
      and lease_expires>clock_timestamp();
  if not found then raise exception 'matrix_denied'; end if;
  select * into w from atum_private.company_workspaces where principal=p_company;
  select * into ch from atum_private.company_channels where company=p_company and id=p_channel;
  select * into room_row from atum_private.company_channel_rooms where company=p_company and channel=p_channel;
  room_id:=room_row.room;
  if w.principal is null or ch.id is null or room_row.channel is null or room_id is null then
    raise exception 'matrix_unavailable' using errcode='PT503';
  end if;
  select * into a from atum_private.company_ai_agents where company=p_company;
  if found then
    insert into atum_private.company_ai_channel_memberships(company,channel,agent,assignment_epoch,desired)
      values(p_company,p_channel,a.agent,a.assignment_epoch,
        a.enabled and ch.state='active' and w.retired_at is null)
    on conflict(company,channel,agent) do update set assignment_epoch=excluded.assignment_epoch,
      desired=excluded.desired,updated_at=clock_timestamp();
  end if;
  return atum_private.company_ai_membership_plan_snapshot(p_company,p_channel,manager.assignment_epoch,false);
end $$;

create function atum.company_ai_membership_plan(
  p_controller uuid,p_credential_digest text,p_company uuid,p_channel uuid,
  p_holder uuid,p_lease_token text,p_assignment_epoch bigint
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare manager atum_private.company_channel_manager;
begin
  if p_holder is null or p_lease_token is null or p_assignment_epoch is null then
    raise exception 'matrix_denied';
  end if;
  manager:=atum_private.company_channel_manager_assert_term(p_controller,p_credential_digest,
    (select executor from atum_private.company_channel_manager where singleton),
    p_holder,p_lease_token,p_assignment_epoch);
  if manager.trust<>'active' or manager.session_state<>'active'
    or manager.session_expires is null or manager.session_expires<=clock_timestamp() then
    raise exception 'matrix_denied';
  end if;
  return atum_private.company_ai_membership_plan_snapshot(p_company,p_channel,manager.assignment_epoch,true);
end $$;

revoke all on function atum_private.company_ai_membership_plan_snapshot(uuid,uuid,bigint,boolean),
  atum.company_ai_membership_plan(uuid,text,uuid,uuid,uuid,text,bigint) from public,anon,authenticated,service_role;
grant execute on function atum.company_ai_membership_plan(uuid,text,uuid,uuid,uuid,text,bigint) to service_role;
commit;
