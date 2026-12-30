-- 0277: Team Space invite links and C1 administration authority.
-- Frozen contracts: atum.company-workspace/1.2 and /1.3.
-- Depends on 0276. Source-only; activation is controlled by Shell capability gates.
begin;
set local lock_timeout = '10s';

do $guard$
begin
  if to_regclass('atum_private.company_invitation_attempts') is not null
    or to_regprocedure('atum.company_admin_command(uuid,text,uuid,uuid,jsonb)') is not null then
    raise exception '0277 apply refused: already applied or partial state';
  end if;
  if to_regprocedure('atum.company_member_revoke_pre_0276(text,uuid,uuid,uuid,uuid,jsonb)') is null
    or to_regprocedure('atum.company_member_revoke(text,uuid,uuid,uuid,uuid,jsonb)') is null
    or to_regprocedure('atum.company_account_deletion(uuid,uuid)') is null
    or to_regprocedure('atum.company_workspace_command_v11(uuid,text,uuid,jsonb)') is null then
    raise exception '0277 refused: apply 0248, 0267 and 0276 first';
  end if;
end $guard$;

alter table atum_private.company_workspaces
  add column owner uuid references atum.principals(id),
  add column channel_creation_policy text not null default 'members'
    check(channel_creation_policy in ('members','admins_only'));
alter table atum_private.company_memberships
  add column admission_epoch bigint not null default 0 check(admission_epoch>=0);
update atum_private.company_memberships set admission_epoch=1 where state='active';
create function atum_private.company_membership_admission_epoch_default() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if new.state='active' and new.admission_epoch<1 then new.admission_epoch:=1; end if;
  return new;
end $$;
create trigger company_membership_admission_epoch_default
before insert or update of state,admission_epoch on atum_private.company_memberships
for each row execute function atum_private.company_membership_admission_epoch_default();

-- The creator is the preferred owner. Historical data that cannot use the creator
-- selects the stable first active human admin. Refuse activation rather than inventing
-- authority when neither exists.
update atum_private.company_workspaces w set owner=coalesce(
  (select m.member from atum_private.company_memberships m join atum.principals h on h.id=m.member
    where m.company=w.principal and m.member=w.created_by and m.role='admin'
      and m.state='active' and h.kind='human' and h.state='active'),
  (select m.member from atum_private.company_memberships m join atum.principals h on h.id=m.member
    where m.company=w.principal and m.role='admin' and m.state='active'
      and h.kind='human' and h.state='active' order by m.member limit 1),
  w.created_by
);
do $owner_backfill$
begin
  if exists(select 1 from atum_private.company_workspaces w
      where w.retired_at is null and exists(select 1 from atum_private.company_memberships m
        where m.company=w.principal and m.state in ('active','invited','revoking'))
      and not exists(select 1 from atum_private.company_memberships m
        join atum.principals h on h.id=m.member
        where m.company=w.principal and m.member=w.owner and m.role='admin'
          and m.state='active' and h.kind='human' and h.state='active')) then
    raise exception '0277 refused: active company requires owner repair';
  end if;
end $owner_backfill$;
alter table atum_private.company_workspaces alter column owner set not null;

create function atum_private.company_workspace_owner_default() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if new.owner is null then new.owner:=new.created_by; end if;
  return new;
end $$;
create trigger company_workspace_owner_before_insert
  before insert on atum_private.company_workspaces
  for each row execute function atum_private.company_workspace_owner_default();

create table atum_private.company_invitation_attempts (
  id uuid primary key default gen_random_uuid(),
  company uuid not null references atum_private.company_workspaces(principal),
  target uuid not null references atum.principals(id),
  target_handle text not null check(target_handle ~ '^[a-z][a-z0-9_]{2,31}$'),
  role text not null check(role in ('admin','member')),
  state text not null check(state in ('pending','accepted','declined','cancelled','expired','superseded')),
  inviter uuid not null references atum.principals(id),
  created_at timestamptz not null default clock_timestamp(),
  expires_at timestamptz not null,
  completed_at timestamptz,
  superseded_by uuid,
  authority_generation bigint not null check(authority_generation>0),
  check(expires_at>created_at),
  check((state='pending')=(completed_at is null)),
  check((state='superseded')=(superseded_by is not null)),
  constraint company_invitation_superseded_by_fkey foreign key(superseded_by)
    references atum_private.company_invitation_attempts(id) deferrable initially deferred,
  unique(company,id)
);
create unique index company_invitation_one_pending_target
  on atum_private.company_invitation_attempts(company,target) where state='pending';
create index company_invitation_target_idx
  on atum_private.company_invitation_attempts(target,state,expires_at);

create table atum_private.company_admin_requests (
  actor uuid not null references atum.principals(id),
  request uuid not null,
  operation text not null,
  company uuid not null references atum_private.company_workspaces(principal),
  subject uuid,
  input jsonb not null,
  result jsonb not null,
  created_at timestamptz not null default clock_timestamp(),
  primary key(actor,request),
  unique(request)
);
create table atum_private.company_admin_audit (
  id bigint generated always as identity primary key,
  company uuid not null references atum_private.company_workspaces(principal),
  actor uuid not null references atum.principals(id),
  event text not null check(event in ('membership','role','ownership','policy','invitation')),
  subject uuid,
  request uuid not null,
  before_state jsonb not null,
  after_state jsonb not null,
  authority_generation bigint not null check(authority_generation>0),
  created_at timestamptz not null default clock_timestamp()
);

create table atum_private.company_invite_links (
  id uuid primary key default gen_random_uuid(),
  company uuid not null references atum_private.company_workspaces(principal),
  token_digest text not null unique check(token_digest ~ '^[0-9a-f]{64}$'),
  role text not null default 'member' check(role='member'),
  created_by uuid not null references atum.principals(id),
  created_at timestamptz not null default clock_timestamp(),
  expires_at timestamptz not null,
  max_uses integer not null check(max_uses between 1 and 100),
  uses integer not null default 0 check(uses between 0 and max_uses),
  revoked_at timestamptz,
  check(expires_at>created_at)
);
create index company_invite_links_live_idx
  on atum_private.company_invite_links(company,expires_at) where revoked_at is null;
create index company_invite_links_creator_idx
  on atum_private.company_invite_links(created_by,created_at desc);
create table atum_private.company_invite_link_requests (
  actor uuid not null references atum.principals(id),
  request uuid not null,
  operation text not null check(operation in ('create','revoke','redeem')),
  company uuid references atum_private.company_workspaces(principal),
  link uuid not null references atum_private.company_invite_links(id),
  input jsonb not null,
  result jsonb not null,
  created_at timestamptz not null default clock_timestamp(),
  primary key(actor,request),
  unique(request)
);

alter table atum_private.company_invitation_attempts enable row level security;
alter table atum_private.company_admin_requests enable row level security;
alter table atum_private.company_admin_audit enable row level security;
alter table atum_private.company_invite_links enable row level security;
alter table atum_private.company_invite_link_requests enable row level security;
revoke all on atum_private.company_invitation_attempts,
  atum_private.company_admin_requests,atum_private.company_admin_audit,
  atum_private.company_invite_links,atum_private.company_invite_link_requests
  from public,anon,authenticated,service_role;

-- Preserve legacy pending invitation IDs as first-class attempts. The frozen 1.3
-- migration rule gives every pre-existing pending row a fresh seven-day window
-- from this migration, because the predecessor did not persist an expiry.
insert into atum_private.company_invitation_attempts
  (id,company,target,target_handle,role,state,inviter,created_at,expires_at,completed_at,authority_generation)
select m.invitation,m.company,m.member,coalesce(atum_private.company_member_handle(m.member),'unknown_'||substr(m.member::text,1,8)),
  m.role,'pending',m.invited_by,m.created_at,statement_timestamp()+interval '7 days',null,w.generation
from atum_private.company_memberships m
join atum_private.company_workspaces w on w.principal=m.company
where m.state='invited';

create function atum_private.company_role_v13(p_actor uuid,p_company uuid) returns text
language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare v_role text; v_owner uuid;
begin
  perform atum_private.company_actor(p_actor);
  select w.owner,m.role into v_owner,v_role
  from atum_private.company_workspaces w
  join atum_private.company_memberships m on m.company=w.principal and m.member=p_actor
  join atum.principals h on h.id=m.member
  where w.principal=p_company and w.retired_at is null and m.state='active'
    and h.kind='human' and h.state='active';
  if not found then raise exception 'matrix_denied'; end if;
  return case when v_owner=p_actor then 'owner' else v_role end;
end $$;

create function atum_private.company_invitation_expire(p_company uuid,p_invitation uuid default null) returns void
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  update atum_private.company_invitation_attempts set state='expired',completed_at=clock_timestamp()
    where company=p_company and state='pending' and expires_at<=clock_timestamp()
      and (p_invitation is null or id=p_invitation);
  update atum_private.company_memberships m set state='removed',accepted_at=null
    where m.company=p_company and m.state='invited' and exists(
      select 1 from atum_private.company_invitation_attempts i
      where i.id=m.invitation and i.company=m.company and i.state='expired');
end $$;

create function atum_private.company_inviter_projection(p_inviter uuid,p_company uuid) returns jsonb
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object(
    'handle',case when exists(select 1 from atum_private.company_memberships m
      where m.company=p_company and m.member=p_inviter and m.state='active')
      then atum_private.company_member_handle(p_inviter) end,
    'displayName',null)
$$;

create function atum_private.company_invitation_projection(p_invitation uuid) returns jsonb
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select jsonb_strip_nulls(jsonb_build_object('id',i.id,'companyId',i.company,
    'targetHandle',i.target_handle,'role',i.role,'state',i.state,
    'createdAt',extract(epoch from i.created_at)::bigint,
    'expiresAt',extract(epoch from i.expires_at)::bigint,
    'inviter',atum_private.company_inviter_projection(i.inviter,i.company),
    'supersededByInvitationId',i.superseded_by))
  from atum_private.company_invitation_attempts i where i.id=p_invitation
$$;

create function atum_private.company_admin_snapshot(p_actor uuid,p_company uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_role text; v_owner_ref text; v_generation bigint;
begin
  perform atum_private.company_invitation_expire(p_company,null);
  v_role:=atum_private.company_role_v13(p_actor,p_company);
  select atum_private.company_member_ref(w.principal,w.owner),w.generation into v_owner_ref,v_generation
    from atum_private.company_workspaces w where w.principal=p_company;
  return jsonb_build_object('schemaVersion',4,'company',jsonb_build_object(
      'id',p_company,'displayName',(select display_name from atum_private.company_workspaces where principal=p_company),
      'role',v_role,'ownerMemberRef',v_owner_ref,'authorityGeneration',v_generation,
      'policy',jsonb_build_object('channelCreation',(select channel_creation_policy from atum_private.company_workspaces where principal=p_company))),
    'members',coalesce((select jsonb_agg(jsonb_build_object(
      'memberRef',atum_private.company_member_ref(m.company,m.member),
      'role',case when m.member=(select owner from atum_private.company_workspaces where principal=p_company)
        then 'owner' else m.role end,'state',m.state,'admissionEpoch',m.admission_epoch) order by m.member)
      from atum_private.company_memberships m where m.company=p_company and m.state<>'invited'
        and (v_role in ('owner','admin') or m.member=p_actor or m.state='active')),'[]'::jsonb),
    'invitations',case when v_role in ('owner','admin') then coalesce((select jsonb_agg(
      atum_private.company_invitation_projection(i.id) order by i.created_at desc)
      from atum_private.company_invitation_attempts i where i.company=p_company),'[]'::jsonb)
      else coalesce((select jsonb_agg(atum_private.company_invitation_projection(i.id) order by i.created_at desc)
      from atum_private.company_invitation_attempts i where i.company=p_company and i.target=p_actor),'[]'::jsonb) end);
end $$;

create function atum_private.company_admin_store(
  p_actor uuid,p_request uuid,p_operation text,p_company uuid,p_subject uuid,p_input jsonb,p_result jsonb
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  insert into atum_private.company_admin_requests(actor,request,operation,company,subject,input,result)
    values(p_actor,p_request,p_operation,p_company,p_subject,p_input,p_result);
  return p_result;
end $$;

create function atum.company_admin_command(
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
      if p_operation<>'role-change' and v_role not in ('owner','admin') then raise exception 'matrix_denied'; end if;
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
        and v_role not in ('owner','admin')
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

create function atum_private.company_invite_link_state(p_link atum_private.company_invite_links,p_retired boolean)
returns text language sql stable set search_path=pg_catalog,pg_temp as $$
  select case when p_retired or p_link.revoked_at is not null then 'revoked'
    when clock_timestamp()>=p_link.expires_at then 'expired'
    when p_link.uses>=p_link.max_uses then 'exhausted' else 'active' end
$$;
create function atum_private.company_invite_link_summary(p_link atum_private.company_invite_links,p_retired boolean)
returns jsonb language sql stable set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object('id',p_link.id,'role','member','state',atum_private.company_invite_link_state(p_link,p_retired),
    'createdAt',extract(epoch from p_link.created_at)::bigint,'expiresAt',extract(epoch from p_link.expires_at)::bigint,
    'maxUses',p_link.max_uses,'uses',p_link.uses)
$$;

create function atum.company_invite_link_command(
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
    if v_role not in ('owner','admin') then raise exception 'matrix_denied'; end if;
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

-- Shared owner protections sit in front of the already-reviewed 0276 offboarding core.
alter function atum.company_member_revoke(text,uuid,uuid,uuid,uuid,jsonb)
  rename to company_member_revoke_pre_0277;
create function atum.company_member_revoke(
  p_entry text,p_caller uuid,p_company uuid,p_member uuid,p_request uuid,p_input jsonb
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_owner uuid; v_role text; v_invitation uuid; v_result jsonb;
begin
  select owner into v_owner from atum_private.company_workspaces where principal=p_company for update;
  select invitation into v_invitation from atum_private.company_memberships
    where company=p_company and member=p_member for update;
  if p_member=v_owner and exists(select 1 from atum_private.company_memberships
      where company=p_company and member<>p_member and state in ('active','revoking')) then
    if p_entry='account-deletion' then return jsonb_build_object('outcome','blocked','blocker','company_owner_with_members'); end if;
    raise exception 'owner_transfer_required' using errcode='PT409';
  end if;
  if p_entry='remove-member' then
    select atum_private.company_role_v13(p_caller,p_company) into v_role;
    if p_member=v_owner or exists(select 1 from atum_private.company_memberships
        where company=p_company and member=p_member and role='admin' and state='active') and v_role<>'owner'
      then raise exception 'role_change_forbidden' using errcode='PT409'; end if;
  end if;
  v_result:=atum.company_member_revoke_pre_0277(p_entry,p_caller,p_company,p_member,p_request,p_input);
  if v_result->>'outcome' in ('revoking','removed') and v_invitation is not null then
    update atum_private.company_invitation_attempts
      set state='cancelled',completed_at=clock_timestamp()
      where id=v_invitation and company=p_company and target=p_member and state='pending';
  end if;
  return v_result;
end $$;

alter function atum.company_account_deletion(uuid,uuid) rename to company_account_deletion_pre_0277;
create function atum.company_account_deletion(p_member uuid,p_request uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  perform 1 from atum_private.company_workspaces w
    where w.owner=p_member and w.retired_at is null and exists(select 1 from atum_private.company_memberships m
      where m.company=w.principal and m.member<>p_member and m.state in ('active','revoking')) for update;
  if found then return jsonb_build_object('outcome','blocked','blocker','company_owner_with_members'); end if;
  return atum.company_account_deletion_pre_0277(p_member,p_request);
end $$;

-- Legacy accept is redirected through the attempt lifecycle. Legacy invite still uses
-- its historical lookup/projection but the resulting membership is mirrored into an
-- expiring attempt before it can be accepted.
alter function atum.company_workspace_command_v11(uuid,text,uuid,jsonb)
  rename to company_workspace_command_v11_pre_0277;
create function atum.company_workspace_command_v11(p_actor uuid,p_operation text,p_company uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_result jsonb; v_inv uuid; v_target uuid; v_generation bigint; v_handle text;
begin
  if p_operation='invite' and p_input->>'role'='admin'
    and (select owner from atum_private.company_workspaces where principal=p_company)<>p_actor
    then raise exception 'role_change_forbidden' using errcode='PT409'; end if;
  if p_operation='accept' then
    v_inv:=(p_input->>'invitationId')::uuid;
    perform atum.company_admin_command(p_actor,'invitation-accept',p_company,v_inv,
      jsonb_build_object('requestId',p_input->>'requestId','action','accept'));
    return atum_private.company_snapshot_v11(p_actor,p_company);
  end if;
  if p_operation in ('leave','remove-member') then
    v_target:=case when p_operation='leave' then p_actor
      else (select member from atum_private.company_member_refs
        where company=p_company and member_ref=p_input->>'memberRef') end;
    if p_operation='remove-member' and v_target=p_actor then raise exception 'matrix_invalid'; end if;
    if v_target=(select owner from atum_private.company_workspaces where principal=p_company)
      and exists(select 1 from atum_private.company_memberships
        where company=p_company and member<>v_target and state in ('active','revoking'))
      then raise exception 'last_admin' using errcode='PT409'; end if;
  end if;
  v_result:=atum.company_workspace_command_v11_pre_0277(p_actor,p_operation,p_company,p_input);
  if p_operation='invite' then
    select member,invitation into v_target,v_inv from atum_private.company_memberships
      where company=p_company and state='invited' and invitation not in(select id from atum_private.company_invitation_attempts)
      order by created_at desc limit 1;
    if v_target is not null then
      v_handle:=coalesce(atum_private.company_member_handle(v_target),lower(regexp_replace(p_input->>'memberHandle','^@','')));
      select generation into v_generation from atum_private.company_workspaces where principal=p_company;
      insert into atum_private.company_invitation_attempts(id,company,target,target_handle,role,state,inviter,
        created_at,expires_at,authority_generation) values(v_inv,p_company,v_target,v_handle,p_input->>'role','pending',p_actor,
        statement_timestamp(),statement_timestamp()+interval '7 days',v_generation);
    end if;
  end if;
  return v_result;
end $$;

alter function atum.company_workspace_command(uuid,text,uuid,jsonb)
  rename to company_workspace_command_pre_0277;
create function atum.company_workspace_command(p_actor uuid,p_operation text,p_company uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_result jsonb; v_inv uuid; v_target uuid; v_generation bigint; v_handle text; v_role text;
begin
  -- Owner-only refinements apply to admins. Plain members and outsiders fall through to the
  -- pre-0277 authority check, which refuses them with matrix_denied.
  if p_operation in ('invite','remove-member') then
    select case when w.owner=p_actor then 'owner' else m.role end into v_role
    from atum_private.company_workspaces w
    join atum_private.company_memberships m on m.company=w.principal and m.member=p_actor and m.state='active'
    where w.principal=p_company and w.retired_at is null;
  end if;
  if p_operation='invite' and p_input->>'role'='admin' and v_role='admin'
    then raise exception 'role_change_forbidden' using errcode='PT409'; end if;
  if p_operation='remove-member' and v_role in ('owner','admin') then
    v_target:=(p_input->>'memberPrincipal')::uuid;
    if v_target=(select owner from atum_private.company_workspaces where principal=p_company) then
      if v_role='admin' then raise exception 'role_change_forbidden' using errcode='PT409'; end if;
      if exists(select 1 from atum_private.company_memberships where company=p_company
          and member<>v_target and state in ('active','revoking'))
        then raise exception 'owner_transfer_required' using errcode='PT409'; end if;
    end if;
    if exists(select 1 from atum_private.company_memberships where company=p_company
        and member=v_target and role='admin' and state='active')
      and v_role='admin'
      then raise exception 'role_change_forbidden' using errcode='PT409'; end if;
  elsif p_operation='accept' then
    v_inv:=(p_input->>'invitationId')::uuid;
    perform atum_private.company_invitation_expire(p_company,v_inv);
    perform 1 from atum_private.company_invitation_attempts
      where company=p_company and id=v_inv and target=p_actor and state='pending' for update;
    if not found then raise exception 'matrix_denied'; end if;
  end if;
  v_result:=atum.company_workspace_command_pre_0277(p_actor,p_operation,p_company,p_input);
  if p_operation='invite' then
    v_target:=(p_input->>'memberPrincipal')::uuid;
    select invitation into v_inv from atum_private.company_memberships
      where company=p_company and member=v_target and state='invited';
    if v_inv is not null and not exists(select 1 from atum_private.company_invitation_attempts where id=v_inv) then
      v_handle:=coalesce(atum_private.company_member_handle(v_target),'unknown_'||substr(v_target::text,1,8));
      select generation into v_generation from atum_private.company_workspaces where principal=p_company;
      insert into atum_private.company_invitation_attempts(id,company,target,target_handle,role,state,inviter,
        created_at,expires_at,authority_generation) values(v_inv,p_company,v_target,v_handle,p_input->>'role','pending',p_actor,
        statement_timestamp(),statement_timestamp()+interval '7 days',v_generation);
    end if;
  elsif p_operation='accept' then
    update atum_private.company_invitation_attempts set state='accepted',completed_at=clock_timestamp()
      where id=v_inv and state='pending';
    update atum_private.company_memberships set admission_epoch=greatest(admission_epoch+1,1)
      where company=p_company and member=p_actor;
  end if;
  return v_result;
end $$;

revoke all on function atum_private.company_role_v13(uuid,uuid),
  atum_private.company_workspace_owner_default(),atum_private.company_membership_admission_epoch_default(),
  atum_private.company_invitation_expire(uuid,uuid),atum_private.company_inviter_projection(uuid,uuid),
  atum_private.company_invitation_projection(uuid),atum_private.company_admin_snapshot(uuid,uuid),
  atum_private.company_admin_store(uuid,uuid,text,uuid,uuid,jsonb,jsonb),
  atum_private.company_invite_link_state(atum_private.company_invite_links,boolean),
  atum_private.company_invite_link_summary(atum_private.company_invite_links,boolean),
  atum.company_member_revoke_pre_0277(text,uuid,uuid,uuid,uuid,jsonb),
  atum.company_account_deletion_pre_0277(uuid,uuid),
  atum.company_workspace_command_v11_pre_0277(uuid,text,uuid,jsonb),
  atum.company_workspace_command_pre_0277(uuid,text,uuid,jsonb)
  from public,anon,authenticated,service_role;
revoke all on function atum.company_admin_command(uuid,text,uuid,uuid,jsonb),
  atum.company_invite_link_command(uuid,text,uuid,uuid,uuid,jsonb,text),
  atum.company_member_revoke(text,uuid,uuid,uuid,uuid,jsonb),
  atum.company_account_deletion(uuid,uuid),atum.company_workspace_command_v11(uuid,text,uuid,jsonb),
  atum.company_workspace_command(uuid,text,uuid,jsonb)
  from public,anon,authenticated,service_role;
grant execute on function atum.company_admin_command(uuid,text,uuid,uuid,jsonb),
  atum.company_invite_link_command(uuid,text,uuid,uuid,uuid,jsonb,text),
  atum.company_member_revoke(text,uuid,uuid,uuid,uuid,jsonb),
  atum.company_account_deletion(uuid,uuid),atum.company_workspace_command_v11(uuid,text,uuid,jsonb),
  atum.company_workspace_command(uuid,text,uuid,jsonb)
  to service_role;

commit;
