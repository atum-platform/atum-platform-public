begin;
set local lock_timeout='10s';
alter table atum_private.company_workspaces add column company_invitation_policy text not null default 'members' check(company_invitation_policy in ('members','admins'));
create function atum_private.company_can_invite(p_actor uuid,p_company uuid) returns boolean
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
 select atum_private.company_role_v13(p_actor,p_company) in ('owner','admin') or
   (atum_private.company_role_v13(p_actor,p_company)='member' and
    (select company_invitation_policy='members' from atum_private.company_workspaces where principal=p_company and retired_at is null))
$$;
revoke all on function atum_private.company_can_invite(uuid,uuid) from public,anon,authenticated,service_role;
create or replace function atum.company_admin_command_pre_0389(
  p_actor uuid,p_operation text,p_company uuid,p_subject uuid,p_input jsonb
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_request uuid; v_prior atum_private.company_admin_requests; v_role text; v_generation bigint;
  v_owner uuid; v_target uuid; v_target_role text; v_inv atum_private.company_invitation_attempts;
  v_new_inv uuid; v_handle text; v_result jsonb; v_before jsonb;
begin
  if p_actor is null or p_company is null or p_input is null or jsonb_typeof(p_input)<>'object'
    or octet_length(p_input::text)>8192 then raise exception 'matrix_invalid'; end if;
  if p_operation='read' then
    if p_subject is not null or p_input<>'{}'::jsonb then raise exception 'matrix_invalid'; end if;
    return atum_private.company_admin_snapshot(p_actor,p_company);
  end if;
  if jsonb_typeof(p_input->'requestId')<>'string' or (p_input->>'requestId') !~
      '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$' then raise exception 'matrix_invalid'; end if;
  v_request:=(p_input->>'requestId')::uuid;
  perform pg_advisory_xact_lock(hashtextextended('company-admin-request:'||p_actor::text||':'||v_request::text,277));
  if exists(select 1 from atum_private.company_admin_requests where request=v_request and actor<>p_actor)
    then raise exception 'invitation_changed_input' using errcode='PT409'; end if;
  select * into v_prior from atum_private.company_admin_requests where actor=p_actor and request=v_request;
  if found then
    if (v_prior.operation,v_prior.company,v_prior.input) is distinct from
       (p_operation,p_company,p_input)
      or p_operation in ('invitation-accept','invitation-decline','invitation-cancel','invitation-resend')
        and v_prior.subject is distinct from p_subject
      then raise exception 'invitation_changed_input' using errcode='PT409'; end if;
    perform 1 from atum_private.company_workspaces
      where principal=p_company and retired_at is null for update;
    if not found then raise exception 'matrix_denied'; end if;
    if p_operation='transfer-owner' then
      -- The former owner may read their own completed receipt, but must still be
      -- an active member. This is the only admin-operation privilege exception.
      perform atum_private.company_role_v13(p_actor,p_company);
    elsif p_operation in ('role-change','policy-update','invitation-create','invitation-cancel','invitation-resend') then
      v_role:=atum_private.company_role_v13(p_actor,p_company);
      if p_operation='role-change' and v_role<>'owner' then raise exception 'matrix_denied'; end if;
      if p_operation='invitation-create' and p_input->>'role'='admin' and v_role<>'owner'
        then raise exception 'matrix_denied'; end if;
      if p_operation<>'role-change' and v_role not in ('owner','admin') and not (p_operation='invitation-create' and atum_private.company_can_invite(p_actor,p_company)) then raise exception 'matrix_denied'; end if;
    elsif p_operation in ('invitation-accept','invitation-decline') then
      if p_subject is null or not exists(select 1 from atum_private.company_invitation_attempts i
          join atum_private.company_memberships m on m.company=i.company and m.member=i.target
          where i.company=p_company and i.id=p_subject and i.target=p_actor
            and m.invitation=i.id
            and (p_operation='invitation-accept' and i.state='accepted' and m.state='active'
              or p_operation='invitation-decline' and i.state='declined' and m.state='removed'))
        then raise exception 'invitation_unavailable'; end if;
    end if;
    return jsonb_set(v_prior.result,'{replayed}','true'::jsonb);
  end if;

  -- Validate and resolve before taking mutable locks. Every operation which can
  -- reserve or alter a person's authority follows target-person -> company ->
  -- invitation/link ordering, with the target revalidated under the company lock.
  if p_operation='transfer-owner' then
    if (select count(*) from jsonb_object_keys(p_input))<>3 or not p_input ?&
      array['requestId','targetMemberRef','expectedAuthorityGeneration']
      or jsonb_typeof(p_input->'targetMemberRef')<>'string'
      or jsonb_typeof(p_input->'expectedAuthorityGeneration')<>'number' then raise exception 'matrix_invalid'; end if;
    select member into v_target from atum_private.company_member_refs
      where company=p_company and member_ref=p_input->>'targetMemberRef';
    if v_target is null or v_target=p_actor then raise exception 'owner_target_unavailable'; end if;
    perform pg_advisory_xact_lock(hashtextextended('company-membership-person:'||v_target::text,277));
  elsif p_operation='role-change' then
    if (select count(*) from jsonb_object_keys(p_input))<>4 or not p_input ?&
      array['requestId','memberRef','role','expectedAuthorityGeneration']
      or p_input->>'role' not in ('admin','member')
      or jsonb_typeof(p_input->'expectedAuthorityGeneration')<>'number' then raise exception 'matrix_invalid'; end if;
    select member into v_target from atum_private.company_member_refs
      where company=p_company and member_ref=p_input->>'memberRef';
    if v_target is null then raise exception 'role_change_forbidden' using errcode='PT409'; end if;
    perform pg_advisory_xact_lock(hashtextextended('company-membership-person:'||v_target::text,277));
  elsif p_operation='policy-update' then
    if (select count(*) from jsonb_object_keys(p_input))<>3 or not p_input ?&
      array['requestId','policy','expectedAuthorityGeneration']
      or jsonb_typeof(p_input->'policy')<>'object'
      or (select count(*) from jsonb_object_keys(p_input->'policy'))<>1
      or p_input->'policy'->>'channelCreation' not in ('members','admins_only')
      or jsonb_typeof(p_input->'expectedAuthorityGeneration')<>'number' then raise exception 'matrix_invalid'; end if;
  elsif p_operation='invitation-create' then
    if (select count(*) from jsonb_object_keys(p_input))<>3 or not p_input ?& array['requestId','memberHandle','role']
      or p_input->>'role' not in ('admin','member') then raise exception 'matrix_invalid'; end if;
    v_handle:=lower(regexp_replace(p_input->>'memberHandle','^@',''));
    if v_handle !~ '^[a-z][a-z0-9_]{2,31}$' then raise exception 'matrix_invalid'; end if;
    v_target:=atum_private.company_resolve_handle(p_company,v_handle);
    if v_target is null then raise exception 'invitation_unavailable'; end if;
    perform pg_advisory_xact_lock(hashtextextended('company-membership-person:'||v_target::text,277));
  elsif p_operation in ('invitation-accept','invitation-decline') then
    if p_subject is null or (select count(*) from jsonb_object_keys(p_input))<>2
      or not p_input ?& array['requestId','action']
      or p_input->>'action'<>(case when p_operation='invitation-accept' then 'accept' else 'decline' end)
      then raise exception 'matrix_invalid'; end if;
    if p_subject is null then raise exception 'invitation_unavailable'; end if;
    perform pg_advisory_xact_lock(hashtextextended('company-membership-person:'||p_actor::text,277));
  elsif p_operation in ('invitation-cancel','invitation-resend') then
    if p_subject is null then raise exception 'matrix_invalid'; end if;
    if p_operation='invitation-cancel' and ((select count(*) from jsonb_object_keys(p_input))<>2
      or p_input->>'action'<>'cancel') then raise exception 'matrix_invalid'; end if;
    if p_operation='invitation-resend' and (select count(*) from jsonb_object_keys(p_input))<>1
      then raise exception 'matrix_invalid'; end if;
    if p_operation='invitation-resend' then
      select target into v_target from atum_private.company_invitation_attempts
        where company=p_company and id=p_subject;
      if v_target is null then raise exception 'invitation_unavailable'; end if;
      perform pg_advisory_xact_lock(hashtextextended('company-membership-person:'||v_target::text,277));
    end if;
  else
    raise exception 'matrix_invalid';
  end if;

  select owner,generation into v_owner,v_generation from atum_private.company_workspaces
    where principal=p_company and retired_at is null for update;
  if not found then raise exception 'matrix_denied'; end if;
  if p_operation in ('transfer-owner','role-change','policy-update','invitation-create','invitation-cancel','invitation-resend') then
    v_role:=atum_private.company_role_v13(p_actor,p_company);
    if p_operation in ('transfer-owner','role-change') and v_role<>'owner'
      or p_operation in ('policy-update','invitation-create','invitation-cancel','invitation-resend')
        and v_role not in ('owner','admin') and not (p_operation='invitation-create' and atum_private.company_can_invite(p_actor,p_company))
      or p_operation='invitation-create' and p_input->>'role'='admin' and v_role<>'owner'
      then raise exception 'matrix_denied';
    end if;
  end if;
  perform atum_private.company_invitation_expire(p_company,p_subject);

  if p_operation='transfer-owner' then
    if p_actor<>v_owner then raise exception 'matrix_denied'; end if;
    if (p_input->>'expectedAuthorityGeneration')::bigint<>v_generation
      then raise exception 'owner_generation_conflict' using errcode='PT409'; end if;
    select r.member into v_target from atum_private.company_member_refs r
      join atum_private.company_memberships m on m.company=r.company and m.member=r.member
      join atum.principals h on h.id=m.member
      where r.company=p_company and r.member_ref=p_input->>'targetMemberRef'
        and m.state='active' and h.kind='human' and h.state='active';
    if v_target is null or v_target=v_owner then raise exception 'owner_target_unavailable'; end if;
    v_before:=jsonb_build_object('owner',v_owner);
    update atum_private.company_memberships set role='admin' where company=p_company and member in (v_owner,v_target);
    update atum_private.company_workspaces set owner=v_target,generation=generation+1
      where principal=p_company returning generation into v_generation;
    v_result:=jsonb_build_object('schemaVersion',4,'companyId',p_company,
      'previousOwnerMemberRef',atum_private.company_member_ref(p_company,v_owner),
      'ownerMemberRef',atum_private.company_member_ref(p_company,v_target),
      'previousOwnerRole','admin','authorityGeneration',v_generation,'replayed',false);
    insert into atum_private.company_admin_audit(company,actor,event,subject,request,before_state,after_state,authority_generation)
      values(p_company,p_actor,'ownership',v_target,v_request,v_before,jsonb_build_object('owner',v_target),v_generation);
    return atum_private.company_admin_store(p_actor,v_request,p_operation,p_company,v_target,p_input,v_result);
  elsif p_operation='role-change' then
    if p_actor<>v_owner then raise exception 'matrix_denied'; end if;
    if (p_input->>'expectedAuthorityGeneration')::bigint<>v_generation
      then raise exception 'owner_generation_conflict' using errcode='PT409'; end if;
    select r.member,m.role into v_target,v_target_role from atum_private.company_member_refs r
      join atum_private.company_memberships m on m.company=r.company and m.member=r.member
      where r.company=p_company and r.member_ref=p_input->>'memberRef' and m.state='active';
    if v_target is null or v_target=v_owner then raise exception 'role_change_forbidden' using errcode='PT409'; end if;
    update atum_private.company_memberships set role=p_input->>'role' where company=p_company and member=v_target;
    update atum_private.company_workspaces set generation=generation+1 where principal=p_company returning generation into v_generation;
    v_result:=jsonb_build_object('schemaVersion',4,'companyId',p_company,'memberRef',p_input->>'memberRef',
      'role',p_input->>'role','ownerMemberRef',atum_private.company_member_ref(p_company,v_owner),
      'authorityGeneration',v_generation,'replayed',false);
    insert into atum_private.company_admin_audit(company,actor,event,subject,request,before_state,after_state,authority_generation)
      values(p_company,p_actor,'role',v_target,v_request,jsonb_build_object('role',v_target_role),
        jsonb_build_object('role',p_input->>'role'),v_generation);
    return atum_private.company_admin_store(p_actor,v_request,p_operation,p_company,v_target,p_input,v_result);
  elsif p_operation='policy-update' then
    if (p_input->>'expectedAuthorityGeneration')::bigint<>v_generation
      then raise exception 'owner_generation_conflict' using errcode='PT409'; end if;
    update atum_private.company_workspaces set channel_creation_policy=p_input->'policy'->>'channelCreation',generation=generation+1
      where principal=p_company returning generation into v_generation;
    v_result:=jsonb_build_object('schemaVersion',4,'companyId',p_company,'policy',p_input->'policy',
      'authorityGeneration',v_generation,'replayed',false);
    insert into atum_private.company_admin_audit(company,actor,event,request,before_state,after_state,authority_generation)
      values(p_company,p_actor,'policy',v_request,'{}',v_result->'policy',v_generation);
    return atum_private.company_admin_store(p_actor,v_request,p_operation,p_company,null,p_input,v_result);
  elsif p_operation='invitation-create' then
    -- Re-resolve under the company lock. A pending attempt uses resend, while a
    -- terminal attempt may be followed by this explicit fresh invitation.
    if atum_private.company_resolve_handle(p_company,v_handle) is distinct from v_target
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
    return atum_private.company_admin_store(p_actor,v_request,p_operation,p_company,v_target,p_input,v_result);
  elsif p_operation in ('invitation-accept','invitation-decline','invitation-cancel','invitation-resend') then
    select * into v_inv from atum_private.company_invitation_attempts where company=p_company and id=p_subject for update;
    if not found then raise exception 'invitation_unavailable'; end if;
    if v_inv.state<>'pending' then
      if v_inv.state='expired' then raise exception 'invitation_expired' using errcode='PT409'; end if;
      raise exception 'invitation_terminal' using errcode='PT409';
    end if;
    if p_operation in ('invitation-accept','invitation-decline') then
      if v_inv.target<>p_actor then raise exception 'invitation_unavailable'; end if;
    else
      if p_operation='invitation-resend' and v_inv.target<>v_target then raise exception 'invitation_unavailable'; end if;
    end if;
    if p_operation='invitation-accept' then
      update atum_private.company_invitation_attempts set state='accepted',completed_at=clock_timestamp() where id=v_inv.id;
      update atum_private.company_memberships set state='active',accepted_at=clock_timestamp(),
        admission_epoch=greatest(admission_epoch+1,1) where company=p_company and member=p_actor and invitation=v_inv.id;
      if not found then raise exception 'invitation_unavailable'; end if;
    elsif p_operation='invitation-decline' then
      update atum_private.company_invitation_attempts set state='declined',completed_at=clock_timestamp() where id=v_inv.id;
      update atum_private.company_memberships set state='removed',accepted_at=null
        where company=p_company and member=p_actor and invitation=v_inv.id and state='invited';
    elsif p_operation='invitation-cancel' then
      update atum_private.company_invitation_attempts set state='cancelled',completed_at=clock_timestamp() where id=v_inv.id;
      update atum_private.company_memberships set state='removed',accepted_at=null
        where company=p_company and member=v_inv.target and invitation=v_inv.id and state='invited';
    else
      v_new_inv:=gen_random_uuid();
      update atum_private.company_invitation_attempts set state='superseded',completed_at=clock_timestamp(),superseded_by=v_new_inv
        where id=v_inv.id;
      insert into atum_private.company_invitation_attempts(id,company,target,target_handle,role,state,inviter,
        created_at,expires_at,authority_generation) values(v_new_inv,p_company,v_inv.target,v_inv.target_handle,v_inv.role,'pending',p_actor,
        statement_timestamp(),statement_timestamp()+interval '7 days',v_generation);
      update atum_private.company_memberships set state='invited',role=v_inv.role,invitation=v_new_inv,invited_by=p_actor,accepted_at=null
        where company=p_company and member=v_inv.target;
    end if;
    if p_operation='invitation-accept' then
      update atum_private.company_workspaces set generation=generation+1
        where principal=p_company returning generation into v_generation;
    end if;
    if p_operation='invitation-resend' then
      v_result:=jsonb_build_object('schemaVersion',4,'superseded',atum_private.company_invitation_projection(v_inv.id),
        'replacement',atum_private.company_invitation_projection(v_new_inv),'authorityGeneration',v_generation,'replayed',false);
    else
      v_result:=jsonb_build_object('schemaVersion',4,'invitation',atum_private.company_invitation_projection(v_inv.id),
        'replayed',false);
    end if;
    insert into atum_private.company_admin_audit(company,actor,event,subject,request,before_state,after_state,authority_generation)
      values(p_company,p_actor,'invitation',v_inv.target,v_request,to_jsonb(v_inv),v_result,v_generation);
    return atum_private.company_admin_store(p_actor,v_request,p_operation,p_company,p_subject,p_input,v_result);
  end if;
  raise exception 'matrix_invalid';
end $$;

create or replace function atum_private.company_invitation_create_matrix_user(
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
  if not atum_private.company_can_invite(p_actor,p_company) or p_input->>'role'='admin' and v_role<>'owner'
    then raise exception 'matrix_denied'; end if;
  v_target:=atum_private.company_resolve_matrix_user(p_company,v_user);
  if v_target is null then raise exception 'invitation_unavailable'; end if;
  perform pg_advisory_xact_lock(hashtextextended('company-membership-person:'||v_target::text,277));

  select generation into v_generation from atum_private.company_workspaces
    where principal=p_company and retired_at is null for update;
  if not found then raise exception 'matrix_denied'; end if;
  v_role:=atum_private.company_role_v13(p_actor,p_company);
  if not atum_private.company_can_invite(p_actor,p_company) or p_input->>'role'='admin' and v_role<>'owner'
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

create or replace function atum.company_invite_link_command_pre_0354(
  p_actor uuid,p_operation text,p_company uuid,p_link uuid,p_request uuid,p_input jsonb,p_token_digest text
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_role text; v_row atum_private.company_invite_links; v_prior atum_private.company_invite_link_requests;
  v_retired boolean; v_expires integer; v_max integer; v_result jsonb; v_ref text; v_consumed boolean:=false;
  v_admitted boolean:=false; v_request_input jsonb; v_invitation uuid;
begin
  if p_actor is null or p_input is null or jsonb_typeof(p_input)<>'object' or octet_length(p_input::text)>4096
    then raise exception 'matrix_invalid'; end if;
  if p_operation in ('create','revoke','redeem') and p_request is null then raise exception 'matrix_invalid'; end if;
  if p_request is not null and p_input->>'requestId' is distinct from p_request::text
    then raise exception 'matrix_invalid'; end if;
  if p_operation in ('preview','redeem') and (p_token_digest is null or p_token_digest !~ '^[0-9a-f]{64}$')
    then raise exception 'invite_link_unavailable'; end if;

  if p_operation='create' then
    if p_company is null or p_link is null or p_token_digest is null or p_token_digest !~ '^[0-9a-f]{64}$'
      or p_input->>'role'<>'member'
      or not p_input ?& array['requestId','role']
      or (select count(*) from jsonb_object_keys(p_input)) not between 2 and 4
      or exists(select 1 from jsonb_object_keys(p_input) k
        where k not in ('requestId','role','expiresInSeconds','maxUses'))
      or p_input ? 'expiresInSeconds' and (jsonb_typeof(p_input->'expiresInSeconds')<>'number'
        or p_input->>'expiresInSeconds' !~ '^[0-9]+$')
      or p_input ? 'maxUses' and (jsonb_typeof(p_input->'maxUses')<>'number'
        or p_input->>'maxUses' !~ '^[0-9]+$') then raise exception 'matrix_invalid'; end if;
    v_expires:=coalesce((p_input->>'expiresInSeconds')::integer,604800);
    v_max:=coalesce((p_input->>'maxUses')::integer,10);
    if v_expires not between 3600 and 2592000 or v_max not between 1 and 100 then raise exception 'matrix_invalid'; end if;
    v_request_input:=jsonb_build_object('role','member','expiresInSeconds',v_expires,'maxUses',v_max);
  elsif p_operation='revoke' then
    if p_company is null or p_link is null or (select count(*) from jsonb_object_keys(p_input))<>1
      or not p_input ? 'requestId' then raise exception 'matrix_invalid'; end if;
    v_request_input:='{}'::jsonb;
  elsif p_operation='list' then
    if p_company is null or p_link is not null or p_request is not null or p_token_digest is not null
      or p_input<>'{}'::jsonb then raise exception 'matrix_invalid'; end if;
    v_role:=atum_private.company_role_v13(p_actor,p_company);
    select retired_at is not null into v_retired from atum_private.company_workspaces where principal=p_company;
    return jsonb_build_object('schemaVersion',3,'links',case when v_role in ('owner','admin') then
      coalesce((select jsonb_agg(atum_private.company_invite_link_summary(l,v_retired) order by l.created_at desc)
        from atum_private.company_invite_links l where l.company=p_company),'[]'::jsonb) else '[]'::jsonb end);
  elsif p_operation in ('preview','redeem') then
    if p_operation='preview' and (p_company is not null or p_link is not null or p_request is not null
        or p_input<>'{}'::jsonb)
      or p_operation='redeem' and (p_company is not null or p_link is not null
        or (select count(*) from jsonb_object_keys(p_input))<>1 or not p_input ? 'requestId')
      then raise exception 'matrix_invalid'; end if;
    -- Eligibility precedes receipt lookup. The preliminary link lookup projects
    -- nothing and is repeated under locks for a first redeem.
    perform atum_private.company_actor(p_actor);
    select * into v_row from atum_private.company_invite_links where token_digest=p_token_digest;
    if not found then raise exception 'invite_link_unavailable'; end if;
    perform 1 from atum.principals h join atum.principal_identities i on i.principal=h.id
      where h.id=p_actor and h.kind='human' and h.state='active'
        and i.issuer=(select issuer from atum_private.company_workspaces where principal=v_row.company);
    if not found or exists(select 1 from atum_private.company_memberships
        where company=v_row.company and member=p_actor and state in ('revoking','removed'))
      then raise exception 'invite_link_unavailable'; end if;
    v_request_input:=jsonb_build_object('tokenDigest',p_token_digest);
  else
    raise exception 'matrix_invalid';
  end if;

  if p_operation in ('create','revoke') then
    perform 1 from atum_private.company_workspaces
      where principal=p_company and retired_at is null for update;
    if not found then raise exception 'matrix_denied'; end if;
    v_role:=atum_private.company_role_v13(p_actor,p_company);
    if v_role not in ('owner','admin') and not (p_operation='create' and atum_private.company_can_invite(p_actor,p_company)) then raise exception 'matrix_denied'; end if;
  end if;

  if p_request is not null then
    perform pg_advisory_xact_lock(hashtextextended('company-link-request:'||p_actor::text||':'||p_request::text,277));
    if exists(select 1 from atum_private.company_invite_link_requests where request=p_request and actor<>p_actor)
      then raise exception 'matrix_request_conflict' using errcode='PT409'; end if;
    select * into v_prior from atum_private.company_invite_link_requests where actor=p_actor and request=p_request;
    if found then
      if (v_prior.operation,v_prior.input) is distinct from (p_operation,v_request_input)
        or p_operation in ('create','revoke') and v_prior.company is distinct from p_company
        or p_operation='revoke' and v_prior.link is distinct from p_link
        then raise exception 'matrix_request_conflict' using errcode='PT409'; end if;
      if p_operation='redeem' then
        select * into v_row from atum_private.company_invite_links where id=v_prior.link;
        v_result:=jsonb_set(jsonb_set(v_prior.result,'{link,replayed}','true'::jsonb),'{link,consumedNow}','false'::jsonb);
        return jsonb_set(v_result,'{link,usesRemaining}',to_jsonb(greatest(v_row.max_uses-v_row.uses,0)));
      elsif p_operation='create' then
        select * into v_row from atum_private.company_invite_links where id=v_prior.link;
        select retired_at is not null into v_retired from atum_private.company_workspaces where principal=v_row.company;
        return jsonb_build_object('schemaVersion',3,'replayed',true,'link',
          atum_private.company_invite_link_summary(v_row,v_retired));
      end if;
      return jsonb_set(v_prior.result,'{replayed}','true'::jsonb);
    end if;
  end if;

  if p_operation='create' then
    if (select count(*) from atum_private.company_invite_links l where l.company=p_company and l.revoked_at is null
      and l.expires_at>clock_timestamp() and l.uses<l.max_uses)>=20
      then raise exception 'invite_link_limit_reached' using errcode='PT409'; end if;
    if (select count(*) from atum_private.company_invite_links l where l.created_by=p_actor
      and l.created_at>clock_timestamp()-interval '1 hour')>=10
      then raise exception 'invite_link_rate_limited' using errcode='PT429',detail='3600'; end if;
    insert into atum_private.company_invite_links(id,company,token_digest,created_by,expires_at,max_uses)
      values(p_link,p_company,p_token_digest,p_actor,clock_timestamp()+make_interval(secs=>v_expires),v_max)
      returning * into v_row;
    v_result:=jsonb_build_object('schemaVersion',3,'replayed',false,'link',
      atum_private.company_invite_link_summary(v_row,false)||jsonb_build_object('companyId',p_company));
    insert into atum_private.company_invite_link_requests(actor,request,operation,company,link,input,result)
      values(p_actor,p_request,p_operation,p_company,p_link,v_request_input,v_result);
    return v_result;
  elsif p_operation='revoke' then
    select * into v_row from atum_private.company_invite_links where id=p_link and company=p_company for update;
    if not found then raise exception 'matrix_not_found'; end if;
    update atum_private.company_invite_links set revoked_at=coalesce(revoked_at,clock_timestamp()) where id=v_row.id returning * into v_row;
    v_result:=jsonb_build_object('schemaVersion',3,'linkId',v_row.id,'state','revoked',
      'revokedAt',extract(epoch from v_row.revoked_at)::bigint,'replayed',false);
    insert into atum_private.company_invite_link_requests(actor,request,operation,company,link,input,result)
      values(p_actor,p_request,p_operation,p_company,p_link,v_request_input,v_result);
    return v_result;
  end if;

  if p_operation='redeem' then
    perform pg_advisory_xact_lock(hashtextextended('company-membership-person:'||p_actor::text,277));
    perform 1 from atum_private.company_workspaces where principal=v_row.company and retired_at is null for update;
    if not found then raise exception 'invite_link_unavailable'; end if;
    select * into v_row from atum_private.company_invite_links where id=v_row.id for update;
    perform atum_private.company_invitation_expire(v_row.company,null);
  end if;
  select retired_at is not null into v_retired from atum_private.company_workspaces where principal=v_row.company;
  if atum_private.company_invite_link_state(v_row,v_retired)<>'active' then raise exception 'invite_link_unavailable'; end if;
  if exists(select 1 from atum_private.company_memberships where company=v_row.company and member=p_actor
    and state in ('revoking','removed')) then raise exception 'invite_link_unavailable'; end if;
  perform 1 from atum.principals h join atum.principal_identities i on i.principal=h.id
    where h.id=p_actor and h.kind='human' and h.state='active'
      and i.issuer=(select issuer from atum_private.company_workspaces where principal=v_row.company);
  if not found then raise exception 'invite_link_unavailable'; end if;
  if p_operation='preview' then
    return jsonb_build_object('schemaVersion',3,'company',jsonb_build_object('id',v_row.company,
      'displayName',(select display_name from atum_private.company_workspaces where principal=v_row.company)),
      'role','member','inviter',atum_private.company_inviter_projection(v_row.created_by,v_row.company),
      'expiresAt',extract(epoch from v_row.expires_at)::bigint,'maxUses',v_row.max_uses,
      'usesRemaining',v_row.max_uses-v_row.uses);
  elsif p_operation<>'redeem' then raise exception 'matrix_invalid'; end if;
  if (select count(*) from atum_private.company_memberships where member=p_actor and state in ('active','invited','revoking'))>=10
    and not exists(select 1 from atum_private.company_memberships where company=v_row.company and member=p_actor)
    then raise exception 'invite_link_unavailable'; end if;
  if (select count(*) from atum_private.company_memberships where company=v_row.company and state in ('active','invited','revoking'))>=100
    and not exists(select 1 from atum_private.company_memberships where company=v_row.company and member=p_actor)
    then raise exception 'invite_link_unavailable'; end if;
  if exists(select 1 from atum_private.company_memberships where company=v_row.company and member=p_actor and state='active') then
    v_consumed:=false;
  elsif exists(select 1 from atum_private.company_memberships where company=v_row.company and member=p_actor and state='invited') then
    select invitation into v_invitation from atum_private.company_memberships
      where company=v_row.company and member=p_actor and state='invited' for update;
    update atum_private.company_invitation_attempts set state='accepted',completed_at=clock_timestamp()
      where id=v_invitation and company=v_row.company and target=p_actor and state='pending';
    if not found then raise exception 'invite_link_unavailable'; end if;
    update atum_private.company_memberships set state='active',accepted_at=clock_timestamp(),admission_epoch=greatest(admission_epoch+1,1)
      where company=v_row.company and member=p_actor and state='invited';
    v_admitted:=true;
  else
    insert into atum_private.company_memberships(company,member,role,state,invited_by,accepted_at,admission_epoch)
      values(v_row.company,p_actor,'member','active',v_row.created_by,clock_timestamp(),1);
    perform atum_private.company_member_ref(v_row.company,p_actor);
    update atum_private.company_invite_links set uses=uses+1 where id=v_row.id returning * into v_row;
    v_consumed:=true;
    v_admitted:=true;
  end if;
  if v_admitted then
    update atum_private.company_workspaces set generation=generation+1 where principal=v_row.company;
  end if;
  v_ref:=atum_private.company_member_ref(v_row.company,p_actor);
  v_result:=jsonb_build_object('schemaVersion',3,'companyId',v_row.company,'memberRef',v_ref,'role','member','state','active',
    'link',jsonb_build_object('id',v_row.id,'maxUses',v_row.max_uses,'usesRemaining',v_row.max_uses-v_row.uses,
      'consumedNow',v_consumed,'replayed',false));
  insert into atum_private.company_invite_link_requests(actor,request,operation,company,link,input,result)
    values(p_actor,p_request,p_operation,v_row.company,v_row.id,v_request_input,v_result);
  return v_result;
end $$;

create or replace function atum.company_email_invitation_authorize(p_actor uuid,p_company uuid) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_role text;
begin
  perform 1 from atum_private.company_workspaces where principal=p_company and retired_at is null;
  if not found then raise exception 'matrix_denied'; end if;
  v_role:=atum_private.company_role_v13(p_actor,p_company);
  if not atum_private.company_can_invite(p_actor,p_company) then raise exception 'matrix_denied'; end if;
  return true;
end $$;

create or replace function atum.company_email_invitation_create(
  p_actor uuid,p_company uuid,p_request uuid,p_email_fingerprint bytea,p_fingerprint_key_version integer,
  p_target_matrix_user text,p_link uuid,p_token_digest text,p_recipient_ciphertext bytea,
  p_token_ciphertext bytea,p_locale text
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_prior atum_private.company_email_invitation_requests; v_role text; v_target uuid; v_handle text;
  v_invitation uuid; v_existing atum_private.company_invite_links; v_result jsonb; v_admin jsonb;
  v_has_existing boolean:=false;
begin
  if p_actor is null or p_company is null or p_request is null or p_link is null
    or p_email_fingerprint is null or octet_length(p_email_fingerprint)<>32
    or p_fingerprint_key_version not between 1 and 255 or p_locale not in ('vi','en')
    or p_token_digest !~ '^[0-9a-f]{64}$'
    or p_recipient_ciphertext is null or octet_length(p_recipient_ciphertext) not between 30 and 2048
    or p_token_ciphertext is null or octet_length(p_token_ciphertext) not between 30 and 2048
    or p_target_matrix_user is not null and (length(p_target_matrix_user)>1024
      or p_target_matrix_user !~ '^@[a-z0-9._=/-]{1,255}:[A-Za-z0-9.-]{1,253}(:[0-9]{1,5})?$')
    then raise exception 'matrix_invalid'; end if;

  perform pg_advisory_xact_lock(hashtextextended('company-email-request:'||p_actor::text||':'||p_request::text,367));
  if exists(select 1 from atum_private.company_email_invitation_requests where request=p_request and actor<>p_actor)
    then raise exception 'invitation_changed_input' using errcode='PT409'; end if;
  select * into v_prior from atum_private.company_email_invitation_requests where actor=p_actor and request=p_request;
  if found then
    if (v_prior.company,v_prior.email_fingerprint,v_prior.fingerprint_key_version,v_prior.locale)
      is distinct from (p_company,p_email_fingerprint,p_fingerprint_key_version,p_locale)
      then raise exception 'invitation_changed_input' using errcode='PT409'; end if;
    v_role:=atum_private.company_role_v13(p_actor,p_company);
    if not atum_private.company_can_invite(p_actor,p_company) then raise exception 'matrix_denied'; end if;
    return jsonb_set(v_prior.result,'{replayed}','true'::jsonb);
  end if;

  -- Serialize both inviter windows before counting accepted commands.
  perform pg_advisory_xact_lock(hashtextextended('company-email-inviter:'||p_actor::text,367));
  if (select count(*) from atum_private.company_email_invitation_requests
      where actor=p_actor and created_at>clock_timestamp()-interval '24 hours')>=20
    then raise exception 'email_invite_limited' using errcode='PT429',detail='86400'; end if;
  if (select count(*) from atum_private.company_email_invitation_requests
      where actor=p_actor and created_at>clock_timestamp()-interval '1 hour')>=10
    then raise exception 'email_invite_limited' using errcode='PT429',detail='3600'; end if;
  perform pg_advisory_xact_lock(hashtextextended('company-email-target:'||
    p_fingerprint_key_version::text||':'||encode(p_email_fingerprint,'hex'),367));

  if p_target_matrix_user is not null then
    select h.principal,atum_private.company_member_handle(h.principal) into v_target,v_handle
      from atum_private.human_matrix_users h
      join atum.principal_identities i on i.principal=h.principal and i.issuer=h.issuer and i.subject=h.mas_user
      join atum.principals p on p.id=h.principal and p.kind='human' and p.state='active'
      where h.matrix_user=p_target_matrix_user
        and h.issuer=(select issuer from atum_private.company_workspaces where principal=p_company);
    if v_target is null or v_handle is null then raise exception 'email_invite_identity_unavailable'; end if;
    v_admin:=atum.company_admin_command(p_actor,'invitation-create',p_company,null,
      jsonb_build_object('requestId',p_request,'memberHandle',v_handle,'role','member'));
    v_invitation:=(v_admin#>>'{invitation,id}')::uuid;
    v_result:=jsonb_build_object('schemaVersion',10,'invitationId',v_invitation,'state','accepted',
      'mailStatus','accepted','expiresAt',v_admin#>'{invitation,expiresAt}','replayed',false);
    insert into atum_private.company_email_invitation_requests
      (actor,request,company,email_fingerprint,fingerprint_key_version,locale,target_kind,invitation,result)
      values(p_actor,p_request,p_company,p_email_fingerprint,p_fingerprint_key_version,p_locale,'existing',v_invitation,v_result);
    return v_result;
  end if;

  -- Expiry is made terminal under the target lock; no volatile now() appears in
  -- the uniqueness predicate.
  update atum_private.company_invite_links set terminal_at=clock_timestamp()
    where company=p_company and binding_kind='email' and email_fingerprint=p_email_fingerprint
      and fingerprint_key_version=p_fingerprint_key_version and claimed_at is null
      and revoked_at is null and terminal_at is null and expires_at<=clock_timestamp();
  select * into v_existing from atum_private.company_invite_links
    where company=p_company and binding_kind='email' and email_fingerprint=p_email_fingerprint
      and fingerprint_key_version=p_fingerprint_key_version and claimed_at is null
      and revoked_at is null and terminal_at is null;
  v_has_existing:=found;

  perform 1 from atum_private.company_workspaces where principal=p_company and retired_at is null for update;
  if not found then raise exception 'matrix_denied'; end if;
  v_role:=atum_private.company_role_v13(p_actor,p_company);
  if not atum_private.company_can_invite(p_actor,p_company) then raise exception 'matrix_denied'; end if;

  if v_has_existing then
    v_invitation:=v_existing.id;
    v_result:=jsonb_build_object('schemaVersion',10,'invitationId',v_invitation,'state','accepted',
      'mailStatus','accepted','expiresAt',extract(epoch from v_existing.expires_at)::bigint,'replayed',false);
    insert into atum_private.company_email_invitation_requests
      (actor,request,company,email_fingerprint,fingerprint_key_version,locale,target_kind,invitation,result)
      values(p_actor,p_request,p_company,p_email_fingerprint,p_fingerprint_key_version,p_locale,'pending',v_invitation,v_result);
    return v_result;
  end if;

  if (select count(*) from atum_private.company_invite_links
      where company=p_company and revoked_at is null and terminal_at is null
        and expires_at>clock_timestamp() and uses<max_uses)>=20
    then raise exception 'invite_link_limit_reached' using errcode='PT409'; end if;
  if (select count(*) from atum_private.company_email_invitation_outbox
      where email_fingerprint=p_email_fingerprint and fingerprint_key_version=p_fingerprint_key_version
        and created_at>clock_timestamp()-interval '24 hours')>=3
    then raise exception 'email_invite_limited' using errcode='PT429',detail='86400'; end if;
  if exists(select 1 from atum_private.company_email_invitation_outbox
      where email_fingerprint=p_email_fingerprint and fingerprint_key_version=p_fingerprint_key_version
        and created_at>clock_timestamp()-interval '1 hour')
    then raise exception 'email_invite_limited' using errcode='PT429',detail='3600'; end if;

  insert into atum_private.company_invite_links
    (id,company,token_digest,created_by,expires_at,max_uses,binding_kind,email_fingerprint,fingerprint_key_version)
    values(p_link,p_company,p_token_digest,p_actor,clock_timestamp()+interval '7 days',1,
      'email',p_email_fingerprint,p_fingerprint_key_version)
    returning * into v_existing;
  insert into atum_private.company_email_invitation_outbox
    (id,invitation,email_fingerprint,fingerprint_key_version,recipient_ciphertext,token_ciphertext,locale)
    values(gen_random_uuid(),p_link,p_email_fingerprint,p_fingerprint_key_version,
      p_recipient_ciphertext,p_token_ciphertext,p_locale);
  v_invitation:=p_link;
  v_result:=jsonb_build_object('schemaVersion',10,'invitationId',v_invitation,'state','accepted',
    'mailStatus','accepted','expiresAt',extract(epoch from v_existing.expires_at)::bigint,'replayed',false);
  insert into atum_private.company_email_invitation_requests
    (actor,request,company,email_fingerprint,fingerprint_key_version,locale,target_kind,invitation,result)
    values(p_actor,p_request,p_company,p_email_fingerprint,p_fingerprint_key_version,p_locale,'pending',v_invitation,v_result);
  return v_result;
end $$;

create or replace function atum_private.company_invite_link_admit(
  p_actor uuid,p_request uuid,p_token_digest text,p_email_claim boolean
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_link atum_private.company_invite_links; v_result jsonb; v_role text;
begin
  select * into v_link from atum_private.company_invite_links where token_digest=p_token_digest;
  if not found then raise exception 'invite_link_unavailable'; end if;
  if p_email_claim is true and v_link.binding_kind<>'email'
    or p_email_claim is false and v_link.binding_kind<>'share' then
    raise exception 'email_invite_claim_required' using errcode='PT409';
  end if;
  if p_email_claim and (v_link.claimed_at is not null or v_link.terminal_at is not null) then
    raise exception 'invite_link_unavailable';
  end if;
  if p_email_claim and (
    (select count(*) from atum_private.company_memberships
      where member=p_actor and state in ('active','invited','revoking'))>=10
      and not exists(select 1 from atum_private.company_memberships where company=v_link.company and member=p_actor)
    or (select count(*) from atum_private.company_memberships
      where company=v_link.company and state in ('active','invited','revoking'))>=100
      and not exists(select 1 from atum_private.company_memberships where company=v_link.company and member=p_actor)
  ) then raise exception 'email_invite_capacity' using errcode='PT409'; end if;
  v_result:=atum.company_invite_link_command_pre_0367(
    p_actor,'redeem',null,null,p_request,jsonb_build_object('requestId',p_request),p_token_digest);
  if p_email_claim then
    -- 0277 now holds the company/link locks. Revalidate inviter authority under
    -- that fence; a demotion/revocation causes this whole admission to roll back.
    v_role:=atum_private.company_role_v13(v_link.created_by,v_link.company);
    if not atum_private.company_can_invite(v_link.created_by,v_link.company) then raise exception 'invite_link_unavailable'; end if;
    update atum_private.company_invite_links
      set claimed_by=p_actor,claimed_at=clock_timestamp(),terminal_at=clock_timestamp(),uses=max_uses
      where id=v_link.id and binding_kind='email' and claimed_at is null and terminal_at is null;
    if not found then raise exception 'invite_link_unavailable'; end if;
    update atum_private.company_email_invitation_outbox
      set state='cancelled',recipient_ciphertext=null,token_ciphertext=null,updated_at=clock_timestamp()
      where invitation=v_link.id and state='queued';
  end if;
  return v_result;
end $$;

create or replace function atum.company_channel_read_v14(p_actor uuid,p_operation text,p_company uuid,p_channel uuid)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_channels jsonb;c atum_private.company_channels;
begin
  perform atum_private.company_role_v13(p_actor,p_company);
  if p_operation='browse' then
    select coalesce(jsonb_agg(jsonb_build_object('id',q.id,'companyId',q.company,'displayName',q.display_name,
      'visibility','public','topic',q.topic,'purpose',q.purpose,'state',q.state,
      'memberCount',(select count(*) from atum_private.company_channel_admissions a
        join atum_private.company_memberships m on m.company=a.company and m.member=a.member
          and m.admission_epoch=a.membership_epoch and m.state='active'
        where a.company=q.company and a.channel=q.id and a.state='active'),
      'joined',atum_private.company_channel_audience(p_actor,q.company,q.id))
      ||case when q.system_key is null then '{}'::jsonb else jsonb_build_object('systemKey','default') end
      order by q.rank,q.created_at desc,q.id desc),'[]'::jsonb) into v_channels
      from (select ch.*,case when ch.state='archived' then 1 else 0 end rank
        from atum_private.company_channels ch where ch.company=p_company and ch.visibility='public'
        order by case when ch.state='archived' then 1 else 0 end,ch.created_at desc,ch.id desc limit 100) q;
    return jsonb_build_object('schemaVersion',5,'channels',v_channels);
  elsif p_operation='directory' then
    select coalesce(jsonb_agg(atum_private.company_channel_v14_projection(p_actor,p_company,q.channel)
      order by q.rank,q.created_at desc,q.channel desc),'[]'::jsonb) into v_channels
      from (select a.channel,ch.created_at,case when ch.state='archived' then 1 else 0 end rank
        from atum_private.company_channel_admissions a
        join atum_private.company_memberships m on m.company=a.company and m.member=a.member
          and m.admission_epoch=a.membership_epoch and m.state='active'
        join atum_private.company_channels ch on ch.company=a.company and ch.id=a.channel
        where a.company=p_company and a.member=p_actor and a.state='active'
        order by case when ch.state='archived' then 1 else 0 end,ch.created_at desc,a.channel desc limit 100) q;
    return jsonb_build_object('schemaVersion',5,'channels',v_channels);
  elsif p_operation='read' then
    return atum_private.company_channel_v14_projection(p_actor,p_company,p_channel);
  elsif p_operation='members' then
    if not atum_private.company_channel_audience(p_actor,p_company,p_channel) then raise exception 'channel_unavailable'; end if;
    select * into c from atum_private.company_channels where company=p_company and id=p_channel;
    return jsonb_build_object('schemaVersion',5,'channelId',p_channel,'channelGeneration',c.generation,
      'members',coalesce((select jsonb_agg(jsonb_build_object(
        'memberRef',atum_private.company_member_ref(q.company,q.member),'state',q.state,
        'admissionEpoch',q.membership_epoch,'admissionGeneration',q.generation)
        order by q.rank,q.created_at desc,q.member desc)
        from (select a.*,case when a.state in ('invited','active','revoking') then 0 else 1 end rank
          from atum_private.company_channel_admissions a where a.company=p_company and a.channel=p_channel
          order by case when a.state in ('invited','active','revoking') then 0 else 1 end,
            a.created_at desc,a.member desc limit 100) q),'[]'::jsonb));
  end if;
  raise exception 'matrix_invalid';
end $$;

create or replace function atum.company_workspace_list_v18_pre_0389(
  p_actor uuid,p_collection text,p_company uuid,p_channel uuid,
  p_after_rank integer,p_after_created_at timestamptz,p_after_id uuid,p_limit integer
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_role text;v_items jsonb;v_next jsonb;v_retired boolean;
begin
  if p_actor is null or p_collection not in ('members','invitations','invite_links','public_channels',
      'admitted_channels','channel_members','conversations')
    or p_company is null or p_limit not between 1 and 100
    or ((p_after_rank is null)!=(p_after_created_at is null))
    or ((p_after_rank is null)!=(p_after_id is null))
    or p_after_rank is not null and p_after_rank not between 0 and 1
    or (p_collection='channel_members')<>(p_channel is not null) then raise exception 'matrix_invalid'; end if;
  v_role:=atum_private.company_role_v13(p_actor,p_company);

  if p_collection='members' then
    with eligible as (select m.member id,m.created_at,
        case when m.state in ('active','revoking') then 0 else 1 end rank,
        jsonb_build_object('memberRef',atum_private.company_member_ref(m.company,m.member),
          'role',case when m.member=w.owner then 'owner' else m.role end,'state',m.state,
          'admissionEpoch',m.admission_epoch) item
      from atum_private.company_memberships m join atum_private.company_workspaces w on w.principal=m.company
      where m.company=p_company and m.state<>'invited'
        and (v_role in ('owner','admin') or m.member=p_actor or m.state='active')),
    page as materialized (select *,row_number() over(order by rank,created_at desc,id desc) page_row from eligible
      where p_after_rank is null or rank>p_after_rank or rank=p_after_rank and (created_at,id)<(p_after_created_at,p_after_id)
      order by rank,created_at desc,id desc limit p_limit+1)
    select coalesce(jsonb_agg(item order by page_row) filter(where page_row<=p_limit),'[]'::jsonb),
      case when count(*)>p_limit then (select jsonb_build_object('rank',rank,'createdAt',created_at,'id',id)
        from page where page_row=p_limit) end into v_items,v_next from page;
  elsif p_collection='invitations' then
    perform atum_private.company_invitation_expire(p_company,null);
    with eligible as (select i.id,i.created_at,case when i.state='pending' then 0 else 1 end rank,
        atum_private.company_invitation_projection(i.id) item
      from atum_private.company_invitation_attempts i where i.company=p_company
        and (v_role in ('owner','admin') or i.target=p_actor)),
    page as materialized (select *,row_number() over(order by rank,created_at desc,id desc) page_row from eligible
      where p_after_rank is null or rank>p_after_rank or rank=p_after_rank and (created_at,id)<(p_after_created_at,p_after_id)
      order by rank,created_at desc,id desc limit p_limit+1)
    select coalesce(jsonb_agg(item order by page_row) filter(where page_row<=p_limit),'[]'::jsonb),
      case when count(*)>p_limit then (select jsonb_build_object('rank',rank,'createdAt',created_at,'id',id)
        from page where page_row=p_limit) end into v_items,v_next from page;
  elsif p_collection='invite_links' then
    select retired_at is not null into v_retired from atum_private.company_workspaces where principal=p_company;
    with eligible as (select l.id,l.created_at,
        case when atum_private.company_invite_link_state(l,v_retired)='active' then 0 else 1 end rank,
        atum_private.company_invite_link_summary(l,v_retired) item
      from atum_private.company_invite_links l where l.company=p_company and v_role in ('owner','admin')),
    page as materialized (select *,row_number() over(order by rank,created_at desc,id desc) page_row from eligible
      where p_after_rank is null or rank>p_after_rank or rank=p_after_rank and (created_at,id)<(p_after_created_at,p_after_id)
      order by rank,created_at desc,id desc limit p_limit+1)
    select coalesce(jsonb_agg(item order by page_row) filter(where page_row<=p_limit),'[]'::jsonb),
      case when count(*)>p_limit then (select jsonb_build_object('rank',rank,'createdAt',created_at,'id',id)
        from page where page_row=p_limit) end into v_items,v_next from page;
  elsif p_collection='public_channels' then
    with eligible as (select ch.id,ch.created_at,case when ch.state='archived' then 1 else 0 end rank,
        jsonb_build_object('id',ch.id,'companyId',ch.company,'displayName',ch.display_name,'visibility','public',
          'topic',ch.topic,'purpose',ch.purpose,'state',ch.state,
          'memberCount',(select count(*) from atum_private.company_channel_admissions a
            join atum_private.company_memberships m on m.company=a.company and m.member=a.member
              and m.admission_epoch=a.membership_epoch and m.state='active'
            where a.company=ch.company and a.channel=ch.id and a.state='active'),
          'joined',atum_private.company_channel_audience(p_actor,ch.company,ch.id),'channelGeneration',ch.generation)
          ||case when ch.system_key is null then '{}'::jsonb else jsonb_build_object('systemKey','default') end item
      from atum_private.company_channels ch where ch.company=p_company and ch.visibility='public'),
    page as materialized (select *,row_number() over(order by rank,created_at desc,id desc) page_row from eligible
      where p_after_rank is null or rank>p_after_rank or rank=p_after_rank and (created_at,id)<(p_after_created_at,p_after_id)
      order by rank,created_at desc,id desc limit p_limit+1)
    select coalesce(jsonb_agg(item order by page_row) filter(where page_row<=p_limit),'[]'::jsonb),
      case when count(*)>p_limit then (select jsonb_build_object('rank',rank,'createdAt',created_at,'id',id)
        from page where page_row=p_limit) end into v_items,v_next from page;
  elsif p_collection='admitted_channels' then
    with eligible as (select ch.id,ch.created_at,case when ch.state='archived' then 1 else 0 end rank,
        atum_private.company_channel_v14_projection(p_actor,p_company,ch.id) item
      from atum_private.company_channel_admissions a
      join atum_private.company_memberships m on m.company=a.company and m.member=a.member
        and m.admission_epoch=a.membership_epoch and m.state='active'
      join atum_private.company_channels ch on ch.company=a.company and ch.id=a.channel
      where a.company=p_company and a.member=p_actor and a.state='active'),
    page as materialized (select *,row_number() over(order by rank,created_at desc,id desc) page_row from eligible
      where p_after_rank is null or rank>p_after_rank or rank=p_after_rank and (created_at,id)<(p_after_created_at,p_after_id)
      order by rank,created_at desc,id desc limit p_limit+1)
    select coalesce(jsonb_agg(item order by page_row) filter(where page_row<=p_limit),'[]'::jsonb),
      case when count(*)>p_limit then (select jsonb_build_object('rank',rank,'createdAt',created_at,'id',id)
        from page where page_row=p_limit) end into v_items,v_next from page;
  elsif p_collection='channel_members' then
    if not atum_private.company_channel_audience(p_actor,p_company,p_channel) then raise exception 'channel_unavailable'; end if;
    with eligible as (select a.member id,a.created_at,
        case when a.state in ('invited','active','revoking') then 0 else 1 end rank,
        jsonb_build_object('memberRef',atum_private.company_member_ref(a.company,a.member),'state',a.state,
          'admissionEpoch',a.membership_epoch,'admissionGeneration',a.generation) item
      from atum_private.company_channel_admissions a where a.company=p_company and a.channel=p_channel),
    page as materialized (select *,row_number() over(order by rank,created_at desc,id desc) page_row from eligible
      where p_after_rank is null or rank>p_after_rank or rank=p_after_rank and (created_at,id)<(p_after_created_at,p_after_id)
      order by rank,created_at desc,id desc limit p_limit+1)
    select coalesce(jsonb_agg(item order by page_row) filter(where page_row<=p_limit),'[]'::jsonb),
      case when count(*)>p_limit then (select jsonb_build_object('rank',rank,'createdAt',created_at,'id',id)
        from page where page_row=p_limit) end into v_items,v_next from page;
  else
    with eligible as (select c.id,c.created_at,case when c.state='read_only' then 1 else 0 end rank,
        atum_private.company_conversation_projection(p_actor,p_company,c.id) item
      from atum_private.company_conversation_participants p
      join atum_private.company_memberships m on m.company=p.company and m.member=p.member
      join atum_private.company_conversations c on c.company=p.company and c.id=p.conversation
      where p.company=p_company and p.member=p_actor and m.state='active' and m.admission_epoch=p.admission_epoch),
    page as materialized (select *,row_number() over(order by rank,created_at desc,id desc) page_row from eligible
      where p_after_rank is null or rank>p_after_rank or rank=p_after_rank and (created_at,id)<(p_after_created_at,p_after_id)
      order by rank,created_at desc,id desc limit p_limit+1)
    select coalesce(jsonb_agg(item order by page_row) filter(where page_row<=p_limit),'[]'::jsonb),
      case when count(*)>p_limit then (select jsonb_build_object('rank',rank,'createdAt',created_at,'id',id)
        from page where page_row=p_limit) end into v_items,v_next from page;
  end if;
  return jsonb_build_object('schemaVersion',9,'collection',p_collection,'items',v_items,'nextCursor',v_next);
end $$;
create or replace function atum.company_admin_command_policy_v12(
  p_actor uuid,p_operation text,p_company uuid,p_subject uuid,p_input jsonb
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_result jsonb; v_policy jsonb; v_generation bigint; v_request uuid;
  v_prior atum_private.company_admin_requests;
begin
  if p_actor is null or p_company is null or p_subject is not null or p_input is null
    or jsonb_typeof(p_input)<>'object' then raise exception 'matrix_invalid'; end if;
  if p_operation='read' then
    perform 1 from atum_private.company_workspaces where principal=p_company and retired_at is null for share;
    if not found then raise exception 'matrix_denied'; end if;
    v_result:=atum.company_admin_command(p_actor,'read',p_company,null,p_input);
    select jsonb_build_object('channelCreation',channel_creation_policy,
      'publicChannelMembership',public_channel_membership_policy,
      'companyInvitations',company_invitation_policy,'privateChannelMembership',private_channel_membership_policy) into v_policy
      from atum_private.company_workspaces where principal=p_company;
    return jsonb_set(v_result,'{company,policy}',v_policy);
  end if;
  if p_operation<>'policy-update' or not p_input ?& array['requestId','policy','expectedAuthorityGeneration']
    or p_input - array['requestId','policy','expectedAuthorityGeneration']<>'{}'::jsonb
    or coalesce(p_input->>'requestId','') !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or jsonb_typeof(p_input->'policy') is distinct from 'object'
    or not (p_input->'policy') ?& array['channelCreation','publicChannelMembership','privateChannelMembership','companyInvitations']
    or (p_input->'policy') - array['channelCreation','publicChannelMembership','privateChannelMembership','companyInvitations']<>'{}'::jsonb
    or coalesce(p_input->'policy'->>'companyInvitations','') not in ('members','admins')
    or coalesce(p_input->'policy'->>'channelCreation','') not in ('members','admins_only')
    or coalesce(p_input->'policy'->>'publicChannelMembership','') not in ('members','admins')
    or coalesce(p_input->'policy'->>'privateChannelMembership','') not in ('members','admins')
    or jsonb_typeof(p_input->'expectedAuthorityGeneration') is distinct from 'number'
    or p_input->>'expectedAuthorityGeneration' !~ '^[1-9][0-9]*$'
    then raise exception 'matrix_invalid'; end if;
  v_request:=(p_input->>'requestId')::uuid;
  -- Identical lock identity/order to the predecessor administration command.
  perform pg_advisory_xact_lock(hashtextextended('company-admin-request:'||p_actor::text||':'||v_request::text,277));
  if exists(select 1 from atum_private.company_admin_requests where request=v_request and actor<>p_actor)
    then raise exception 'invitation_changed_input' using errcode='PT409'; end if;
  select generation into v_generation from atum_private.company_workspaces
    where principal=p_company and retired_at is null for update;
  if not found then raise exception 'matrix_denied'; end if;
  if atum_private.company_role_v13(p_actor,p_company) not in ('owner','admin') then raise exception 'matrix_denied'; end if;
  select * into v_prior from atum_private.company_admin_requests where actor=p_actor and request=v_request;
  if found then
    if (v_prior.operation,v_prior.company,v_prior.input) is distinct from (p_operation,p_company,p_input)
      then raise exception 'invitation_changed_input' using errcode='PT409'; end if;
    return jsonb_set(v_prior.result,'{replayed}','true'::jsonb);
  end if;
  if (p_input->>'expectedAuthorityGeneration')::bigint<>v_generation
    then raise exception 'owner_generation_conflict' using errcode='PT409'; end if;
  select jsonb_build_object('channelCreation',channel_creation_policy,
    'publicChannelMembership',public_channel_membership_policy,'companyInvitations',company_invitation_policy,'privateChannelMembership',private_channel_membership_policy)
    into v_policy from atum_private.company_workspaces where principal=p_company;
  update atum_private.company_workspaces set company_invitation_policy=p_input->'policy'->>'companyInvitations',channel_creation_policy=p_input->'policy'->>'channelCreation',
    public_channel_membership_policy=p_input->'policy'->>'publicChannelMembership',
    private_channel_membership_policy=p_input->'policy'->>'privateChannelMembership',generation=generation+1
    where principal=p_company returning generation into v_generation;
  v_result:=jsonb_build_object('schemaVersion',4,'companyId',p_company,'policy',p_input->'policy',
    'authorityGeneration',v_generation,'replayed',false);
  insert into atum_private.company_admin_audit(company,actor,event,request,before_state,after_state,authority_generation)
    values(p_company,p_actor,'policy',v_request,v_policy,p_input->'policy',v_generation);
  return atum_private.company_admin_store(p_actor,v_request,p_operation,p_company,null,p_input,v_result);
end $$;
revoke all on function atum.company_admin_command_policy_v12(uuid,text,uuid,uuid,jsonb) from public,anon,authenticated,service_role;
grant execute on function atum.company_admin_command_policy_v12(uuid,text,uuid,uuid,jsonb) to service_role;
commit;
