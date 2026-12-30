-- 0389: invite an existing person by their Matrix user ID (atum.company-workspace/1.10).
--
-- Name and exact-email results in the people directory carry a Matrix user ID, not
-- necessarily a public handle, and a person need not have claimed a handle at all. The
-- platform resolves that ID itself through the 0177 human_matrix_users record (same
-- issuer as the company, active human, matching identity), exactly as the 0367
-- existing-account email path does. The client never names a principal or a handle.
--
-- Frozen 1.3/1.8 messages require `targetHandle`. They therefore never see an
-- invitation whose person has no handle: reads filter it out and the 1.3 mutation
-- route refuses it before mutating. 1.10 carries the same invitation with
-- `targetHandle` nullable. Stored request results stay in their 1.3 internal shape;
-- 1.10 is a stateless projection of them, so replays are identical on either wire.
begin;
set local lock_timeout='10s';

do $guard$ begin
  if to_regprocedure('atum.company_admin_command_pre_0389(uuid,text,uuid,uuid,jsonb)') is not null
    or to_regprocedure('atum.company_admin_command_wire(uuid,text,text,uuid,uuid,jsonb)') is not null
    or to_regprocedure('atum.company_workspace_command_v11_pre_0389(uuid,text,uuid,jsonb)') is not null then
    raise exception '0389 apply refused: already applied or partial state';
  end if;
  if to_regprocedure('atum.company_admin_command(uuid,text,uuid,uuid,jsonb)') is null
    or to_regprocedure('atum.company_workspace_list_v18(uuid,text,uuid,uuid,integer,timestamptz,uuid,integer)') is null
    or to_regprocedure('atum.company_email_invitation_create(uuid,uuid,uuid,bytea,integer,text,uuid,text,bytea,bytea,text)') is null
    or to_regclass('atum_private.human_matrix_users') is null then
    raise exception '0389 refused: apply Team Space migrations through 0367 first';
  end if;
end $guard$;

-- The handle is display text captured at invitation time; the target principal is the
-- authority. The existing check constraint still applies whenever a handle is present.
alter table atum_private.company_invitation_attempts alter column target_handle drop not null;

alter function atum.company_admin_command(uuid,text,uuid,uuid,jsonb) rename to company_admin_command_pre_0389;
alter function atum.company_workspace_list_v18(uuid,text,uuid,uuid,integer,timestamptz,uuid,integer)
  rename to company_workspace_list_v18_pre_0389;

-- 1.3 invitations always name a handle.
create function atum_private.company_invitations_v13(p_items jsonb) returns jsonb
language sql immutable set search_path=pg_catalog,pg_temp as $$
  select coalesce((select jsonb_agg(e order by n) from jsonb_array_elements(p_items) with ordinality t(e,n)
    where e ? 'targetHandle'),'[]'::jsonb)
$$;

-- 1.10 invitation: the 1.3 projection with targetHandle always present, possibly null.
create function atum_private.company_invitation_v110(p_invitation jsonb) returns jsonb
language sql immutable set search_path=pg_catalog,pg_temp as $$
  select case when jsonb_typeof(p_invitation)='object'
    then p_invitation||jsonb_build_object('targetHandle',p_invitation->'targetHandle') else p_invitation end
$$;

create function atum_private.company_admin_result_v110(p_result jsonb) returns jsonb
language sql immutable set search_path=pg_catalog,pg_temp as $$
  select p_result||jsonb_build_object('schemaVersion',11)
    ||case when p_result ? 'invitation' then jsonb_build_object('invitation',
      atum_private.company_invitation_v110(p_result->'invitation')) else '{}'::jsonb end
    ||case when p_result ? 'superseded' then jsonb_build_object('superseded',
      atum_private.company_invitation_v110(p_result->'superseded')) else '{}'::jsonb end
    ||case when p_result ? 'replacement' then jsonb_build_object('replacement',
      atum_private.company_invitation_v110(p_result->'replacement')) else '{}'::jsonb end
    ||case when jsonb_typeof(p_result->'invitations')='array' then jsonb_build_object('invitations',
      coalesce((select jsonb_agg(atum_private.company_invitation_v110(e) order by n)
        from jsonb_array_elements(p_result->'invitations') with ordinality t(e,n)),'[]'::jsonb)) else '{}'::jsonb end
$$;

-- The 0177 record is the only Matrix-ID-to-person resolver: an active human whose
-- recorded identity belongs to the company's issuer.
create function atum_private.company_resolve_matrix_user(p_company uuid,p_matrix_user text) returns uuid
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select h.principal from atum_private.human_matrix_users h
    join atum.principal_identities i on i.principal=h.principal and i.issuer=h.issuer and i.subject=h.mas_user
    join atum.principals p on p.id=h.principal and p.kind='human' and p.state='active'
    where h.matrix_user=p_matrix_user
      and h.issuer=(select issuer from atum_private.company_workspaces where principal=p_company)
$$;

-- Same name and signature as before, so every 1.3-shaped caller (the Shell's 1.3
-- routes on either side of a deploy, the 0367 existing-account path, any future
-- caller) gets 1.3 semantics: a handle-less invitation is refused before any change,
-- and reads omit it.
create function atum.company_admin_command(
  p_actor uuid,p_operation text,p_company uuid,p_subject uuid,p_input jsonb
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_result jsonb;
begin
  if p_operation in ('invitation-accept','invitation-decline','invitation-cancel','invitation-resend')
    and exists(select 1 from atum_private.company_invitation_attempts
      where company=p_company and id=p_subject and target_handle is null)
    then raise exception 'invitation_unavailable'; end if;
  v_result:=atum.company_admin_command_pre_0389(p_actor,p_operation,p_company,p_subject,p_input);
  if p_operation='read' and jsonb_typeof(v_result->'invitations')='array' then
    v_result:=jsonb_set(v_result,'{invitations}',atum_private.company_invitations_v13(v_result->'invitations'));
  end if;
  return v_result;
end $$;

create function atum.company_workspace_list_v18(
  p_actor uuid,p_collection text,p_company uuid,p_channel uuid,
  p_after_rank integer,p_after_created_at timestamptz,p_after_id uuid,p_limit integer
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_result jsonb;
begin
  v_result:=atum.company_workspace_list_v18_pre_0389(p_actor,p_collection,p_company,p_channel,
    p_after_rank,p_after_created_at,p_after_id,p_limit);
  -- A short page keeps the predecessor's cursor; 1.8 allows fewer items than the limit.
  if p_collection='invitations' and jsonb_typeof(v_result->'items')='array' then
    v_result:=jsonb_set(v_result,'{items}',atum_private.company_invitations_v13(v_result->'items'));
  end if;
  return v_result;
end $$;

-- 1.10 invitation-create by Matrix user ID. Lock order and checks follow the 0277
-- handle path: target person -> company -> invitation rows, revalidated under the
-- company lock. Unlike that path the admin check comes before any identity lookup,
-- so a plain member cannot probe which Matrix IDs are people.
create function atum_private.company_invitation_create_matrix_user(
  p_actor uuid,p_company uuid,p_input jsonb
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_request uuid; v_role text; v_target uuid; v_handle text; v_generation bigint; v_new_inv uuid;
  v_result jsonb; v_user text:=p_input->>'memberMatrixUser';
begin
  v_request:=(p_input->>'requestId')::uuid;
  if (select count(*) from jsonb_object_keys(p_input))<>3
    or not p_input ?& array['requestId','memberMatrixUser','role']
    or jsonb_typeof(p_input->'memberMatrixUser')<>'string' or p_input->>'role' not in ('admin','member')
    or octet_length(v_user)>520
    or v_user !~ '^@[a-z0-9._=/-]{1,255}:[A-Za-z0-9.-]{1,253}(:[0-9]{1,5})?$' then raise exception 'matrix_invalid'; end if;

  v_role:=atum_private.company_role_v13(p_actor,p_company);
  if v_role not in ('owner','admin') or p_input->>'role'='admin' and v_role<>'owner'
    then raise exception 'matrix_denied'; end if;
  v_target:=atum_private.company_resolve_matrix_user(p_company,v_user);
  if v_target is null then raise exception 'invitation_unavailable'; end if;
  perform pg_advisory_xact_lock(hashtextextended('company-membership-person:'||v_target::text,277));

  select generation into v_generation from atum_private.company_workspaces
    where principal=p_company and retired_at is null for update;
  if not found then raise exception 'matrix_denied'; end if;
  v_role:=atum_private.company_role_v13(p_actor,p_company);
  if v_role not in ('owner','admin') or p_input->>'role'='admin' and v_role<>'owner'
    then raise exception 'matrix_denied'; end if;
  perform atum_private.company_invitation_expire(p_company,null);
  if atum_private.company_resolve_matrix_user(p_company,v_user) is distinct from v_target
    then raise exception 'invitation_unavailable'; end if;
  if exists(select 1 from atum_private.company_memberships where company=p_company and member=v_target
    and state in ('active','invited','revoking'))
    or exists(select 1 from atum_private.company_invitation_attempts
      where company=p_company and target=v_target and state='pending')
    then raise exception 'invitation_unavailable'; end if;
  if (select count(*) from atum_private.company_memberships
      where member=v_target and state in ('active','invited','revoking'))>=10
    or (select count(*) from atum_private.company_memberships
      where company=p_company and state in ('active','invited','revoking'))>=100
    then raise exception 'invitation_unavailable'; end if;

  v_handle:=atum_private.company_member_handle(v_target);
  insert into atum_private.company_invitation_attempts(company,target,target_handle,role,state,inviter,
    created_at,expires_at,authority_generation) values(p_company,v_target,v_handle,p_input->>'role','pending',p_actor,
    statement_timestamp(),statement_timestamp()+interval '7 days',v_generation) returning id into v_new_inv;
  insert into atum_private.company_memberships(company,member,role,state,invitation,invited_by,admission_epoch)
    values(p_company,v_target,p_input->>'role','invited',v_new_inv,p_actor,0)
    on conflict(company,member) do update set role=excluded.role,state='invited',invitation=excluded.invitation,
      invited_by=excluded.invited_by,accepted_at=null;
  perform atum_private.company_member_ref(p_company,v_target);
  delete from atum_private.company_member_removal_channels where company=p_company and member=v_target;
  v_result:=jsonb_build_object('schemaVersion',4,'invitation',atum_private.company_invitation_projection(v_new_inv),
    'authorityGeneration',v_generation,'replayed',false);
  insert into atum_private.company_admin_audit(company,actor,event,subject,request,before_state,after_state,authority_generation)
    values(p_company,p_actor,'invitation',v_target,v_request,'{}',v_result->'invitation',v_generation);
  return atum_private.company_admin_store(p_actor,v_request,'invitation-create',p_company,v_target,p_input,v_result);
end $$;

-- The 1.1 accept answers with the 1.1 snapshot, which names no target handle, so it
-- admits a handle-less invitee (older desktops accept this way). It therefore calls
-- the predecessor directly; 0277's accept branch is otherwise reproduced unchanged.
alter function atum.company_workspace_command_v11(uuid,text,uuid,jsonb) rename to company_workspace_command_v11_pre_0389;
create function atum.company_workspace_command_v11(p_actor uuid,p_operation text,p_company uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if p_operation='accept' then
    perform atum.company_admin_command_pre_0389(p_actor,'invitation-accept',p_company,(p_input->>'invitationId')::uuid,
      jsonb_build_object('requestId',p_input->>'requestId','action','accept'));
    return atum_private.company_snapshot_v11(p_actor,p_company);
  end if;
  return atum.company_workspace_command_v11_pre_0389(p_actor,p_operation,p_company,p_input);
end $$;

-- One Shell entry for the invitation family, keyed by the selected wire.
create function atum.company_admin_command_wire(
  p_actor uuid,p_wire text,p_operation text,p_company uuid,p_subject uuid,p_input jsonb
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_request uuid;
begin
  if p_wire='1.3' then
    return atum.company_admin_command(p_actor,p_operation,p_company,p_subject,p_input);
  end if;
  if p_wire<>'1.10' or p_operation not in ('read','invitation-create','invitation-accept','invitation-decline',
      'invitation-cancel','invitation-resend') then raise exception 'matrix_invalid'; end if;
  if p_operation='invitation-create' then
    if p_actor is null or p_company is null or jsonb_typeof(p_input)<>'object' or octet_length(p_input::text)>8192
      or jsonb_typeof(p_input->'requestId')<>'string'
      or (p_input->>'requestId') !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$' then raise exception 'matrix_invalid'; end if;
    v_request:=(p_input->>'requestId')::uuid;
    perform pg_advisory_xact_lock(hashtextextended('company-admin-request:'||p_actor::text||':'||v_request::text,277));
    -- Replays and changed-input conflicts stay with the predecessor's request ledger.
    if exists(select 1 from atum_private.company_admin_requests where request=v_request) then
      return atum_private.company_admin_result_v110(
        atum.company_admin_command_pre_0389(p_actor,p_operation,p_company,p_subject,p_input));
    end if;
    return atum_private.company_admin_result_v110(
      atum_private.company_invitation_create_matrix_user(p_actor,p_company,p_input));
  end if;
  return atum_private.company_admin_result_v110(
    atum.company_admin_command_pre_0389(p_actor,p_operation,p_company,p_subject,p_input));
end $$;

revoke all on function atum.company_admin_command_pre_0389(uuid,text,uuid,uuid,jsonb),
  atum.company_workspace_command_v11_pre_0389(uuid,text,uuid,jsonb),
  atum.company_workspace_list_v18_pre_0389(uuid,text,uuid,uuid,integer,timestamptz,uuid,integer),
  atum_private.company_invitations_v13(jsonb),atum_private.company_invitation_v110(jsonb),
  atum_private.company_admin_result_v110(jsonb),atum_private.company_resolve_matrix_user(uuid,text),
  atum_private.company_invitation_create_matrix_user(uuid,uuid,jsonb)
  from public,anon,authenticated,service_role;
revoke all on function atum.company_admin_command(uuid,text,uuid,uuid,jsonb),
  atum.company_workspace_command_v11(uuid,text,uuid,jsonb),
  atum.company_workspace_list_v18(uuid,text,uuid,uuid,integer,timestamptz,uuid,integer),
  atum.company_admin_command_wire(uuid,text,text,uuid,uuid,jsonb)
  from public,anon,authenticated,service_role;
grant execute on function atum.company_admin_command(uuid,text,uuid,uuid,jsonb),
  atum.company_workspace_command_v11(uuid,text,uuid,jsonb),
  atum.company_workspace_list_v18(uuid,text,uuid,uuid,integer,timestamptz,uuid,integer),
  atum.company_admin_command_wire(uuid,text,text,uuid,uuid,jsonb)
  to service_role;

commit;
