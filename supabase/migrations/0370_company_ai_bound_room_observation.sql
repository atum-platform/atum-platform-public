-- 0370: let Company AI observe service membership in a controller-bound room
-- before the first human reconciliation marks that room ready.
--
-- The controller intentionally reads live service users before reconciling the
-- human roster. Requiring post-reconcile readiness here creates a cycle. The
-- existing current-controller, active-manager session and lease fences remain;
-- only the room source moves from the ready projection to the already-bound
-- company_channel_rooms row. Provisioning keeps the CoS undesired until the
-- existing company_ai_channel_sync trigger observes the active transition.
begin;
set local lock_timeout='10s';

do $guard$
declare v_oid regprocedure;v_body_md5 text;
begin
  if to_regclass('atum_private.company_channel_rooms') is null
    or to_regclass('atum_private.company_channel_manager') is null
    or to_regclass('atum_private.company_ai_channel_memberships') is null
    or to_regprocedure('atum_private.company_ai_membership_plan(uuid,text,uuid,uuid)') is null
    or to_regprocedure('atum.company_ai_channel_members(uuid,text,uuid,uuid)') is null
    or to_regprocedure('atum.company_ai_membership_work(uuid,text,text)') is null
    or to_regprocedure('atum_private.company_ai_channel_sync()') is null then
    raise exception '0370 refused: Company AI channel prerequisites are absent';
  end if;
  v_oid:='atum_private.company_ai_membership_plan(uuid,text,uuid,uuid)'::regprocedure;
  select md5(p.prosrc) into v_body_md5 from pg_proc p where p.oid=v_oid;
  if v_body_md5 is distinct from '0534fd4a94843301115fc15a7b740972' then
    raise exception '0370 refused: predecessor company_ai_membership_plan changed';
  end if;
end
$guard$;

create or replace function atum_private.company_ai_membership_plan(
  p_controller uuid,p_credential_digest text,p_company uuid,p_channel uuid
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare w atum_private.company_workspaces; ch atum_private.company_channels;
  manager atum_private.company_channel_manager; room_row atum_private.company_channel_rooms;
  a atum_private.company_ai_agents; room_id text; desired jsonb; excluded jsonb;
  human_members jsonb; human_exclusions jsonb; digest_value text; needs boolean;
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
  with reader_users as (
    select distinct r.principal,r.matrix_user,r.executor,r.assignment_epoch,
      bool_or(rm.desired and r.assignment_state='active' and s.state='active') desired
    from atum_private.company_project_reader_memberships rm
    join atum_private.company_project_readers r on r.executor=rm.reader
    join atum_private.company_project_sources s on s.id=rm.source and s.company=rm.company and s.project=rm.project
    where rm.company=p_company and rm.channel=p_channel
    group by r.principal,r.matrix_user,r.executor,r.assignment_epoch
  ), cos_user as (
    select ai.agent principal,m.matrix_user,ai.executor,ai.assignment_epoch,cm.desired
    from atum_private.company_ai_agents ai join atum.matrix_agents m on m.principal=ai.agent and m.owner=ai.company
    join atum_private.company_ai_channel_memberships cm on cm.company=ai.company and cm.agent=ai.agent
    where ai.company=p_company and cm.channel=p_channel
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
  human_members:=to_jsonb(room_row.reconciled_members);
  human_exclusions:=to_jsonb(room_row.reconciled_exclusions);
  digest_value:=ledger._fingerprint(jsonb_build_object(
    'companyId',p_company,'channelId',p_channel,'roomId',room_id,
    'companyGeneration',w.generation,'channelGeneration',ch.generation,
    'managerAssignmentEpoch',manager.assignment_epoch,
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
    'managerAssignmentEpoch',manager.assignment_epoch,'combinedScopeDigest',digest_value,
    'desiredServiceUsers',desired,'excludedServiceUsers',excluded,'needsReconcile',needs);
end $$;

do $post_guard$
declare v_body_md5 text;
begin
  select md5(p.prosrc) into v_body_md5 from pg_proc p
    where p.oid='atum_private.company_ai_membership_plan(uuid,text,uuid,uuid)'::regprocedure;
  if v_body_md5 is distinct from 'c8d7ceab082db9690eeb4c7d077a87b0' then
    raise exception '0370 apply refused: company_ai_membership_plan was not changed exactly';
  end if;
end
$post_guard$;

commit;
