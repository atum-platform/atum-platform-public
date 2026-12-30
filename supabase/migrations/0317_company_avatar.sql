-- 0317: durable Team Space company identity avatar plus manager reconciliation.
-- Native contract: atum.company-workspace/1.7. Manager contract:
-- atum.company-channel-rooms/1.3. Source-only; no deployment or activation.
begin;
set local lock_timeout='10s';

do $guard$
begin
  if to_regprocedure('atum.company_set_avatar(uuid,uuid,jsonb)') is not null
    or to_regprocedure('atum.company_room_target_plan_v13(uuid,text,uuid,jsonb,bigint)') is not null
    or to_regprocedure('atum.company_room_target_reconciled_v13(uuid,text,uuid,jsonb,jsonb)') is not null
    or to_regprocedure('atum.company_channel_work_v11_pre_0317(uuid,text,bigint,uuid,uuid)') is not null
    or to_regprocedure('atum_private.company_channel_room_projection_pre_0317(uuid,uuid)') is not null then
    raise exception '0317 apply refused: already applied or partial state';
  end if;
  if to_regprocedure('atum.company_admin_command(uuid,text,uuid,uuid,jsonb)') is null
    or to_regprocedure('atum.company_room_target_plan_v12(uuid,text,uuid,jsonb,bigint)') is null
    or to_regprocedure('atum.company_room_target_reconciled_v12(uuid,text,uuid,jsonb,jsonb)') is null
    or to_regprocedure('atum.company_channel_work_v11(uuid,text,bigint,uuid,uuid)') is null then
    raise exception '0317 refused: apply Team Space administration and room target authority first';
  end if;
end $guard$;

alter table atum_private.company_workspaces
  add column avatar_uri text
    check(avatar_uri is null or avatar_uri~'^mxc://[A-Za-z0-9._-]{1,255}/[A-Za-z0-9_-]{1,255}$'),
  add column avatar_revision bigint not null default 0 check(avatar_revision>=0),
  add constraint company_workspace_avatar_revision_complete
    check((avatar_uri is null and avatar_revision=0) or (avatar_uri is not null and avatar_revision>0));

alter table atum_private.company_channel_rooms
  add column reconciled_avatar_revision bigint not null default 0 check(reconciled_avatar_revision>=0);

alter table atum_private.company_admin_audit drop constraint company_admin_audit_event_check;
alter table atum_private.company_admin_audit add constraint company_admin_audit_event_check
  check(event in ('membership','role','ownership','policy','invitation','avatar'));

-- One native mutation. The actor is server-derived; the native client supplies
-- neither room authority nor a manager identity. Exact request replay is stored
-- in the existing company administration journal.
create function atum.company_set_avatar(p_actor uuid,p_company uuid,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare
  v_request uuid; v_prior atum_private.company_admin_requests;
  v_workspace atum_private.company_workspaces; v_role text; v_uri text;
  v_before jsonb; v_after jsonb; v_result jsonb;
begin
  if p_actor is null or p_company is null or p_input is null or jsonb_typeof(p_input)<>'object'
    or octet_length(p_input::text)>2048
    or (select count(*) from jsonb_object_keys(p_input))<>3
    or not p_input ?& array['requestId','operation','avatarUri']
    or jsonb_typeof(p_input->'requestId')<>'string'
    or coalesce(p_input->>'requestId','')!~'^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or p_input->>'operation'<>'set_avatar'
    or jsonb_typeof(p_input->'avatarUri')<>'string'
    or coalesce(p_input->>'avatarUri','')!~'^mxc://[A-Za-z0-9._-]{1,255}/[A-Za-z0-9_-]{1,255}$'
    then raise exception 'matrix_invalid'; end if;
  v_request:=(p_input->>'requestId')::uuid;
  v_uri:=p_input->>'avatarUri';

  perform pg_advisory_xact_lock(hashtextextended(
    'company-avatar-request:'||p_actor::text||':'||v_request::text,315));
  if exists(select 1 from atum_private.company_admin_requests where request=v_request and actor<>p_actor)
    then raise exception 'matrix_request_conflict' using errcode='PT409'; end if;

  select * into v_workspace from atum_private.company_workspaces
    where principal=p_company and retired_at is null for update;
  if not found then raise exception 'matrix_denied'; end if;
  v_role:=atum_private.company_role_v13(p_actor,p_company);
  if v_role not in ('owner','admin') then raise exception 'matrix_denied'; end if;

  select * into v_prior from atum_private.company_admin_requests
    where actor=p_actor and request=v_request;
  if found then
    if (v_prior.operation,v_prior.company,v_prior.subject,v_prior.input) is distinct from
      ('set_avatar',p_company,null,p_input)
      then raise exception 'matrix_request_conflict' using errcode='PT409'; end if;
    return jsonb_set(v_prior.result,'{replayed}','true'::jsonb);
  end if;

  v_before:=jsonb_build_object('avatarUri',v_workspace.avatar_uri,
    'avatarRevision',v_workspace.avatar_revision);
  if v_workspace.avatar_uri is distinct from v_uri then
    update atum_private.company_workspaces set avatar_uri=v_uri,avatar_revision=avatar_revision+1
      where principal=p_company returning * into v_workspace;
  end if;
  v_after:=jsonb_build_object('avatarUri',v_workspace.avatar_uri,
    'avatarRevision',v_workspace.avatar_revision);
  v_result:=jsonb_build_object('schemaVersion',8,'operation','set_avatar','companyId',p_company,
    'avatarUri',v_workspace.avatar_uri,'avatarRevision',v_workspace.avatar_revision,'replayed',false);
  insert into atum_private.company_admin_requests(actor,request,operation,company,subject,input,result)
    values(p_actor,v_request,'set_avatar',p_company,null,p_input,v_result);
  insert into atum_private.company_admin_audit(
    company,actor,event,subject,request,before_state,after_state,authority_generation)
    values(p_company,p_actor,'avatar',null,v_request,v_before,v_after,v_workspace.generation);
  return v_result;
end $$;

-- Preserve the exact pre-0317 functions for a guarded rollback. Their grants
-- are removed so only the successor bodies remain callable.
alter function atum_private.company_channel_room_projection(uuid,uuid)
  rename to company_channel_room_projection_pre_0317;
alter function atum.company_channel_work_v11(uuid,text,bigint,uuid,uuid)
  rename to company_channel_work_v11_pre_0317;

create function atum_private.company_channel_room_projection(p_company uuid,p_channel uuid) returns jsonb
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select case when r.room is not null and r.policy_witness is not null and m.singleton
      and c.state in ('active','archived') and r.reconciled_authority_generation=w.generation
      and r.reconciled_channel_generation=c.generation and r.reconciled_manager_epoch=m.assignment_epoch
      and r.reconciled_channel_state=c.state and r.reconciled_avatar_revision=w.avatar_revision
      and ((r.reconciled_members=atum_private.company_channel_expected_members(p_company,p_channel)
          and r.reconciled_exclusions=atum_private.company_channel_expected_exclusions(p_company,p_channel))
        or (r.reconciled_members=coalesce((select array_agg(cm.member order by cm.member)
              from atum_private.company_memberships cm join atum.principals h on h.id=cm.member
              where cm.company=p_company and cm.state='active' and h.kind='human' and h.state='active'),'{}'::uuid[])
          and r.reconciled_exclusions=coalesce((select array_agg(x.member order by x.member)
              from atum_private.company_member_removal_channels x join atum_private.company_memberships cm
                on cm.company=x.company and cm.member=x.member
              where x.company=p_company and x.channel=p_channel and cm.state in ('revoking','removed')),'{}'::uuid[])))
    then jsonb_build_object('state','ready','roomId',r.room)
    else jsonb_build_object('state',case when r.failure_reason is not null then 'failed'
      when r.room is not null then 'reconciling' when r.create_attempted then 'provisioning'
      else 'not_provisioned' end,'roomId',null) end
  from atum_private.company_channel_rooms r
  join atum_private.company_channels c on c.company=r.company and c.id=r.channel
  join atum_private.company_workspaces w on w.principal=r.company
  left join atum_private.company_channel_manager m on m.singleton and m.assignment_state='active'
  where r.company=p_company and r.channel=p_channel
$$;

create function atum.company_channel_work_v11(
  p_controller uuid,p_credential_digest text,p_after_rank bigint default null,
  p_after_company uuid default null,p_after_channel uuid default null
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare m atum_private.company_channel_manager; items jsonb; next_cursor jsonb;
begin
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest)
    or ((p_after_rank is null)!=(p_after_company is null))
    or ((p_after_rank is null)!=(p_after_channel is null))
    or p_after_rank is not null and p_after_rank<1 then raise exception 'matrix_denied'; end if;
  select * into m from atum_private.company_channel_manager where singleton and controller=p_controller
    and assignment_state='active' for share;
  if not found then raise exception 'matrix_unavailable' using errcode='PT503'; end if;
  with candidates as (
    select r.company,r.channel,r.attempt,ch.state channel_state,r.room,r.create_attempted,r.failure_reason,
      r.reconciled_authority_generation,r.reconciled_channel_generation,r.reconciled_manager_epoch,
      r.reconciled_channel_state,r.reconciled_members,r.reconciled_exclusions,r.reconciled_avatar_revision,
      row_number() over(partition by r.company order by r.channel) company_rank,
      w.generation authority_generation,w.avatar_revision,ch.generation channel_generation,
      atum_private.company_channel_expected_members(r.company,r.channel) members,
      atum_private.company_channel_expected_exclusions(r.company,r.channel) exclusions
    from atum_private.company_channel_rooms r
    join atum_private.company_channels ch on ch.company=r.company and ch.id=r.channel
    join atum_private.company_workspaces w on w.principal=r.company
    join atum.principals p on p.id=r.company and p.kind='organization' and p.state='active'
  ), due as (
    select * from candidates c where c.room is null
      or c.reconciled_authority_generation<>c.authority_generation
      or c.reconciled_channel_generation<>c.channel_generation
      or c.reconciled_manager_epoch<>m.assignment_epoch
      or c.reconciled_channel_state is distinct from c.channel_state
      or c.reconciled_members<>c.members or c.reconciled_exclusions<>c.exclusions
      or c.reconciled_avatar_revision<>c.avatar_revision
  ), paged as materialized (
    select *,row_number() over(order by company_rank,company,channel) page_row from due
    where p_after_rank is null or (company_rank,company,channel)>(p_after_rank,p_after_company,p_after_channel)
    order by company_rank,company,channel limit 101
  )
  select coalesce((select jsonb_agg(jsonb_build_object('companyId',company,'channelId',channel,
      'attemptId',attempt,'managerAssignmentEpoch',m.assignment_epoch,'roomState',case
        when failure_reason is not null then 'failed' when room is null and not create_attempted then 'not_provisioned'
        when room is null then 'provisioning' else 'reconciling' end,'action',case
        when room is null and not create_attempted then 'create' when room is null then 'recover' else 'reconcile' end)
      order by company_rank,company,channel) from paged where page_row<=100),'[]'::jsonb),
    case when (select count(*) from paged)>100 then (select jsonb_build_object('rank',company_rank,
      'companyId',company,'channelId',channel) from paged where page_row=100) else null end
    into items,next_cursor;
  return jsonb_build_object('schemaVersion',1,'managerAssignmentEpoch',m.assignment_epoch,
    'channels',items,'nextCursor',next_cursor);
end $$;

-- 1.3 is an additive manager plan. Old managers continue negotiating 1.2 and
-- therefore never receive an unknown field. New managers apply avatarUri only
-- for channel targets; company conversations keep their participant identity.
create function atum.company_room_target_plan_v13(
  p_controller uuid,p_digest text,p_company uuid,p_target jsonb,p_epoch bigint
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_plan jsonb; v_uri text; v_revision bigint;
begin
  v_plan:=atum.company_room_target_plan_v12(p_controller,p_digest,p_company,p_target,p_epoch);
  if p_target->>'kind'='channel' then
    select avatar_uri,avatar_revision into v_uri,v_revision
      from atum_private.company_workspaces where principal=p_company;
    if not found then raise exception 'matrix_denied'; end if;
  else
    v_uri:=null;v_revision:=0;
  end if;
  return jsonb_set(jsonb_set(jsonb_set(v_plan,'{schemaVersion}','4'::jsonb),
    '{metadata,avatarUri}',coalesce(to_jsonb(v_uri),'null'::jsonb)),
    '{metadata,avatarRevision}',to_jsonb(v_revision));
end $$;

create function atum.company_room_target_reconciled_v13(
  p_controller uuid,p_digest text,p_company uuid,p_target jsonb,p_input jsonb
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_plan jsonb; v_base jsonb; v_result jsonb; v_revision bigint;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or (select count(*) from jsonb_object_keys(p_input))<>11
    or not p_input ?& array['schemaVersion','companyId','target','planGeneration','invitedMemberRefs',
      'bannedMemberRefs','witnessedPossibleGrantUserIds','metadataRevision','avatarRevision','policyWitness','fence']
    or p_input->>'schemaVersion'<>'4' or jsonb_typeof(p_input->'avatarRevision')<>'number'
    or (p_input->>'avatarRevision')::bigint<0
    then raise exception 'stale_plan' using errcode='PT409'; end if;
  perform 1 from atum_private.company_workspaces where principal=p_company for update;
  if not found then raise exception 'matrix_denied'; end if;
  v_plan:=atum.company_room_target_plan_v13(p_controller,p_digest,p_company,p_target,
    (p_input#>>'{fence,assignmentEpoch}')::bigint);
  v_revision:=(v_plan#>>'{metadata,avatarRevision}')::bigint;
  if (p_input->>'avatarRevision')::bigint is distinct from v_revision
    then raise exception 'stale_plan' using errcode='PT409'; end if;
  v_base:=jsonb_set(p_input-'avatarRevision','{schemaVersion}','3'::jsonb);
  v_result:=atum.company_room_target_reconciled_v12(p_controller,p_digest,p_company,p_target,v_base);
  if p_target->>'kind'='channel' then
    update atum_private.company_channel_rooms set reconciled_avatar_revision=v_revision,
      updated_at=clock_timestamp()
      where company=p_company and channel=(p_target->>'channelId')::uuid;
    if not found then raise exception 'target_mismatch' using errcode='PT409'; end if;
  end if;
  return jsonb_set(v_result,'{schemaVersion}','4'::jsonb);
end $$;

revoke all on function atum.company_set_avatar(uuid,uuid,jsonb),
  atum.company_room_target_plan_v13(uuid,text,uuid,jsonb,bigint),
  atum.company_room_target_reconciled_v13(uuid,text,uuid,jsonb,jsonb),
  atum.company_channel_work_v11(uuid,text,bigint,uuid,uuid),
  atum.company_channel_work_v11_pre_0317(uuid,text,bigint,uuid,uuid)
  from public,anon,authenticated,service_role;
revoke all on function atum_private.company_channel_room_projection(uuid,uuid),
  atum_private.company_channel_room_projection_pre_0317(uuid,uuid)
  from public,anon,authenticated,service_role;
grant execute on function atum.company_set_avatar(uuid,uuid,jsonb),
  atum.company_room_target_plan_v13(uuid,text,uuid,jsonb,bigint),
  atum.company_room_target_reconciled_v13(uuid,text,uuid,jsonb,jsonb),
  atum.company_channel_work_v11(uuid,text,bigint,uuid,uuid) to service_role;

comment on function atum.company_set_avatar(uuid,uuid,jsonb) is
  '0317 atum.company-workspace/1.7 owner/admin idempotent MXC avatar mutation';
comment on function atum.company_room_target_plan_v13(uuid,text,uuid,jsonb,bigint) is
  '0317 company-channel-rooms/1.3 channel avatar desired state; conversations remain participant-identified';

commit;
