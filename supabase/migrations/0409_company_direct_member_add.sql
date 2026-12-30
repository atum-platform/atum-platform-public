-- 0409: add an existing person to a company directly (company-workspace/1.12, company-policy/1.3).
--
-- The person does not accept. Authority is the adder's role plus a new company setting,
-- company_direct_add_policy ('members' default, 'admins'), and the result is the state an accepted
-- invitation leaves: an active membership, admission_epoch advanced, the authority generation bumped
-- (the channel/room reconcilers key off both), a history row in company_invitation_attempts already in
-- state 'accepted', and a 'membership' admin-audit row. Policy checks, locks, the 10-per-person and
-- 100-per-company caps and request replay reuse the 0277/0389/0406 machinery unchanged.
--
-- Privacy: for a Matrix-ID target every reason the adder is not entitled to know (no such person, hidden,
-- at their own company limit, mid-removal) is one 'unknown_user'. The roster-full answer depends on the
-- company only, so it cannot be used to probe whether a person exists. Email targets never reach this
-- function: the Shell sends them down the 0367/0408 email-invitation path.
begin;
set local lock_timeout='10s';

alter table atum_private.company_workspaces
  add column company_direct_add_policy text not null default 'members'
  check(company_direct_add_policy in ('admins','members'));

-- The default ('members', existing companies included, because ADD COLUMN ... DEFAULT backfills every row)
-- follows Mattermost, where every member holds Add Team Members; a company restricts it to 'admins'.
-- Owners and admins always. A member only when both the add policy and the invitation policy allow
-- members, so direct add is never wider than invitation.
create function atum_private.company_can_direct_add(p_actor uuid,p_company uuid) returns boolean
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select case atum_private.company_role_v13(p_actor,p_company)
    when 'owner' then true
    when 'admin' then true
    else coalesce((select company_direct_add_policy='members' and company_invitation_policy='members'
      from atum_private.company_workspaces where principal=p_company and retired_at is null),false)
  end
$$;
revoke all on function atum_private.company_can_direct_add(uuid,uuid) from public,anon,authenticated,service_role;

-- What the caller can do here. Any active member may read it.
create function atum.company_member_add_readiness_v112(p_actor uuid,p_company uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_role text; v_policy text; v_count integer; v_state text;
begin
  if p_actor is null or p_company is null then raise exception 'matrix_invalid'; end if;
  v_role:=atum_private.company_role_v13(p_actor,p_company);
  perform atum_private.company_invitation_expire(p_company,null);
  select company_direct_add_policy into v_policy from atum_private.company_workspaces
    where principal=p_company and retired_at is null;
  if not found then raise exception 'matrix_denied'; end if;
  select count(*) into v_count from atum_private.company_memberships
    where company=p_company and state in ('active','invited','revoking');
  v_state:=case when atum_private.company_can_direct_add(p_actor,p_company) then 'allowed'
    when atum_private.company_can_invite(p_actor,p_company) then 'invite_only' else 'not_allowed' end;
  return jsonb_build_object('schemaVersion',12,'companyId',p_company,'directAdd',v_state,'policy',v_policy,
    'assignableRoles',case when v_state='not_allowed' then '[]'::jsonb
      when v_role='owner' then '["member","admin"]'::jsonb else '["member"]'::jsonb end,
    'rosterRemaining',greatest(100-v_count,0));
end $$;

-- Fresh-request budget (PR #801 round 2): every completed answer, refusals included, persists a receipt, so a
-- member could otherwise mint receipts without bound. A fixed hourly window per actor, on the existing
-- atum.check_rate_limit primitive. It runs only for a request ID the actor has not used (a replay is answered
-- by company_member_add_begin first and is free), after the actor is known to be an active member and before
-- the target is looked at, so the answer reveals nothing about the target. Over budget raises PT429 and rolls
-- the whole call back: no receipt is written and the over-limit attempt itself is not counted.
create function atum_private.company_member_add_budget(p_actor uuid) returns void
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_allowed boolean; v_retry integer;
begin
  select allowed,retry_after_seconds into v_allowed,v_retry
    from atum.check_rate_limit('member-add:'||p_actor::text,120,3600);
  if not v_allowed then
    raise exception 'member_add_limited' using errcode='PT429',detail=v_retry::text;
  end if;
end $$;

-- One request namespace for the public member-add operation, whatever the target kind: the receipt lives in
-- company_admin_requests under operation 'member-add' with the full canonical input, so a changed target, a
-- switched target kind, a changed role or another actor under the same request ID is a 409, and every completed
-- outcome (not only 'added') is replayed. Two request locks, always in this order: request-only first (so two
-- actors racing on one ID serialize), then the actor-scoped key every other admin command uses.
create function atum_private.company_member_add_begin(p_actor uuid,p_company uuid,p_request uuid,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_prior atum_private.company_admin_requests;
begin
  perform pg_advisory_xact_lock(hashtextextended('company-member-add-request:'||p_request::text,277));
  perform pg_advisory_xact_lock(hashtextextended('company-admin-request:'||p_actor::text||':'||p_request::text,277));
  if exists(select 1 from atum_private.company_admin_requests where request=p_request and actor<>p_actor)
    then raise exception 'invitation_changed_input' using errcode='PT409'; end if;
  select * into v_prior from atum_private.company_admin_requests where actor=p_actor and request=p_request;
  if found then
    if (v_prior.operation,v_prior.company,v_prior.input) is distinct from ('member-add',p_company,p_input)
      then raise exception 'invitation_changed_input' using errcode='PT409'; end if;
    -- A replayed receipt is readable only while the caller is still an active member.
    perform atum_private.company_role_v13(p_actor,p_company);
    return jsonb_set(v_prior.result,'{replayed}','true'::jsonb);
  end if;
  return null;
end $$;

-- Reserve the request with its outcome. A racing writer under the same ID that got past the locks (another
-- command family) hits the global request uniqueness and is reported as the same 409.
create function atum_private.company_member_add_finish(
  p_actor uuid,p_company uuid,p_request uuid,p_subject uuid,p_input jsonb,p_result jsonb
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  begin
    perform atum_private.company_admin_store(p_actor,p_request,'member-add',p_company,p_subject,p_input,p_result);
  exception when unique_violation then
    raise exception 'invitation_changed_input' using errcode='PT409';
  end;
  return p_result;
end $$;

create function atum.company_member_add_v112(p_actor uuid,p_company uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_request uuid; v_user text; v_role text; v_target uuid; v_generation bigint; v_replay jsonb;
  v_mem atum_private.company_memberships; v_att atum_private.company_invitation_attempts; v_att_id uuid; v_old uuid;
  v_before jsonb; v_result jsonb; v_full boolean; v_ref text;
begin
  if p_actor is null or p_company is null or p_input is null or jsonb_typeof(p_input)<>'object'
    or octet_length(p_input::text)>8192 then raise exception 'matrix_invalid'; end if;
  if (select count(*) from jsonb_object_keys(p_input))<>3
    or not p_input ?& array['requestId','target','role']
    or jsonb_typeof(p_input->'requestId')<>'string'
    or (p_input->>'requestId') !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or jsonb_typeof(p_input->'target')<>'object' or (select count(*) from jsonb_object_keys(p_input->'target'))<>2
    or not (p_input->'target') ?& array['kind','memberMatrixUser'] or p_input->'target'->>'kind'<>'matrixUser'
    or jsonb_typeof(p_input->'target'->'memberMatrixUser')<>'string' or jsonb_typeof(p_input->'role')<>'string'
    or p_input->>'role' not in ('admin','member')
    or octet_length(p_input->'target'->>'memberMatrixUser')>520
    or (p_input->'target'->>'memberMatrixUser') !~ '^@[a-z0-9._=/-]{1,255}:[A-Za-z0-9.-]{1,253}(:[0-9]{1,5})?$'
    then raise exception 'matrix_invalid'; end if;
  v_request:=(p_input->>'requestId')::uuid;
  v_user:=p_input->'target'->>'memberMatrixUser';
  v_replay:=atum_private.company_member_add_begin(p_actor,p_company,v_request,p_input);
  if v_replay is not null then return v_replay; end if;

  -- Authority first, before the target is looked at: a refused caller learns nothing about anyone, and the
  -- refusal takes no target-dependent lock. Every completed outcome below reserves the request.
  v_role:=atum_private.company_role_v13(p_actor,p_company);
  perform atum_private.company_member_add_budget(p_actor);
  if not atum_private.company_can_direct_add(p_actor,p_company)
    then return atum_private.company_member_add_finish(p_actor,p_company,v_request,null,p_input,
      jsonb_build_object('schemaVersion',12,'outcome','not_allowed','reason','admins_only','replayed',false)); end if;
  if p_input->>'role'='admin' and v_role<>'owner'
    then return atum_private.company_member_add_finish(p_actor,p_company,v_request,null,p_input,
      jsonb_build_object('schemaVersion',12,'outcome','not_allowed','reason','owner_only_role','replayed',false)); end if;

  -- From here the lock set and its order are the same whatever the target is: one person-keyed advisory lock
  -- (the person's principal when the ID resolves, a key derived from the requested ID when it does not, so
  -- the same call is made either way), then the company row, then one membership-row statement of identical
  -- shape. Person before company is the existing admission order (0406).
  v_target:=atum_private.company_resolve_matrix_user(p_company,v_user);
  perform pg_advisory_xact_lock(hashtextextended('company-membership-person:'||coalesce(v_target::text,'mx:'||v_user),277));
  select generation into v_generation from atum_private.company_workspaces
    where principal=p_company and retired_at is null for update;
  if not found then raise exception 'matrix_denied'; end if;
  -- Revalidate everything under the company lock.
  v_role:=atum_private.company_role_v13(p_actor,p_company);
  if not atum_private.company_can_direct_add(p_actor,p_company)
    then return atum_private.company_member_add_finish(p_actor,p_company,v_request,null,p_input,
      jsonb_build_object('schemaVersion',12,'outcome','not_allowed','reason','admins_only','replayed',false)); end if;
  if p_input->>'role'='admin' and v_role<>'owner'
    then return atum_private.company_member_add_finish(p_actor,p_company,v_request,null,p_input,
      jsonb_build_object('schemaVersion',12,'outcome','not_allowed','reason','owner_only_role','replayed',false)); end if;
  perform atum_private.company_invitation_expire(p_company,null);
  select * into v_mem from atum_private.company_memberships
    where company=p_company and member=coalesce(v_target,'00000000-0000-0000-0000-000000000000'::uuid) for update;
  if atum_private.company_resolve_matrix_user(p_company,v_user) is distinct from v_target
    then return atum_private.company_member_add_finish(p_actor,p_company,v_request,null,p_input,
      jsonb_build_object('schemaVersion',12,'outcome','unknown_user','replayed',false)); end if;

  if v_mem.company is not null and v_mem.state='active' then
    return atum_private.company_member_add_finish(p_actor,p_company,v_request,v_target,p_input,
      jsonb_build_object('schemaVersion',12,'outcome','already_member','companyId',p_company,
        'memberRef',atum_private.company_member_ref(p_company,v_target),'replayed',false));
  end if;
  -- Company-only fact, decided before anything about the target: it cannot separate a person who
  -- exists from one who does not. A pending invitation converts and does not grow the roster.
  v_full:=(select count(*) from atum_private.company_memberships
    where company=p_company and state in ('active','invited','revoking'))>=100;
  if v_full and not (v_mem.company is not null and v_mem.state='invited')
    then return atum_private.company_member_add_finish(p_actor,p_company,v_request,null,p_input,
      jsonb_build_object('schemaVersion',12,'outcome','roster_full','limit',100,'replayed',false)); end if;
  if v_target is null or (v_mem.company is not null and v_mem.state='revoking')
    or (select count(*) from atum_private.company_memberships
        where member=v_target and state in ('active','invited','revoking'))>=10
       and not (v_mem.company is not null and v_mem.state='invited')
    then return atum_private.company_member_add_finish(p_actor,p_company,v_request,null,p_input,
      jsonb_build_object('schemaVersion',12,'outcome','unknown_user','replayed',false)); end if;

  -- A pending invitation is kept as the person's invitation history: it is superseded by this add (the 0277
  -- resend semantics), and a distinct accepted row records the role actually admitted and the actual adder.
  if v_mem.company is not null and v_mem.state='invited' then
    select * into v_att from atum_private.company_invitation_attempts
      where id=v_mem.invitation and company=p_company and target=v_target and state='pending' for update;
    if found then v_old:=v_att.id; end if;
  end if;
  insert into atum_private.company_invitation_attempts(company,target,target_handle,role,state,inviter,
    created_at,expires_at,completed_at,authority_generation)
    values(p_company,v_target,atum_private.company_member_handle(v_target),p_input->>'role','accepted',p_actor,
      statement_timestamp(),statement_timestamp()+interval '7 days',clock_timestamp(),v_generation)
    returning id into v_att_id;
  if v_old is not null then
    update atum_private.company_invitation_attempts set state='superseded',completed_at=clock_timestamp(),
      superseded_by=v_att_id where id=v_old;
  end if;
  v_before:=jsonb_build_object('state',coalesce(v_mem.state,'none'),'role',v_mem.role,'invitation',v_old);
  insert into atum_private.company_memberships(company,member,role,state,invitation,invited_by,accepted_at,admission_epoch)
    values(p_company,v_target,p_input->>'role','active',v_att_id,p_actor,clock_timestamp(),1)
    on conflict(company,member) do update set role=excluded.role,state='active',invitation=excluded.invitation,
      invited_by=excluded.invited_by,accepted_at=excluded.accepted_at,
      admission_epoch=greatest(atum_private.company_memberships.admission_epoch+1,1);
  delete from atum_private.company_member_removal_channels where company=p_company and member=v_target;
  v_ref:=atum_private.company_member_ref(p_company,v_target);
  update atum_private.company_workspaces set generation=generation+1
    where principal=p_company returning generation into v_generation;
  v_result:=jsonb_build_object('schemaVersion',12,'outcome','added','companyId',p_company,'memberRef',v_ref,
    'role',p_input->>'role','invitationId',v_att_id,'authorityGeneration',v_generation,'replayed',false);
  insert into atum_private.company_admin_audit(company,actor,event,subject,request,before_state,after_state,authority_generation)
    values(p_company,p_actor,'membership',v_target,v_request,v_before,
      jsonb_build_object('state','active','role',p_input->>'role','invitation',v_att_id,'supersedes',v_old,
        'via','direct_add'),v_generation);
  return atum_private.company_member_add_finish(p_actor,p_company,v_request,v_target,p_input,v_result);
end $$;

-- Email target: always an address-bound invitation. The address is never resolved to an account anywhere on
-- this path (no MAS lookup, no account-dependent branch), so the answer cannot depend on whether an account
-- exists; identity is verified at claim, as for any email invitation. The receipt is the same member-add
-- receipt as above, keyed on the address fingerprint, so changing the address, the role or the target kind
-- under one request ID is a 409. The 0408 create runs beneath this claim and keeps its own limits/replay.
create function atum.company_member_add_email_v112(
  p_actor uuid,p_company uuid,p_request uuid,p_role text,p_email_fingerprint bytea,p_fingerprint_key_version integer,
  p_link uuid,p_token_digest text,p_recipient_ciphertext bytea,p_token_ciphertext bytea,p_locale text
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_input jsonb; v_replay jsonb; v_created jsonb;
begin
  if p_actor is null or p_company is null or p_request is null or p_role is distinct from 'member'
    or p_email_fingerprint is null or octet_length(p_email_fingerprint)<>32
    or p_fingerprint_key_version not between 1 and 255 or p_locale not in ('vi','en')
    then raise exception 'matrix_invalid'; end if;
  v_input:=jsonb_build_object('requestId',p_request,'target',jsonb_build_object('kind','email',
    'fingerprint',encode(p_email_fingerprint,'hex'),'keyVersion',p_fingerprint_key_version),
    'role',p_role,'locale',p_locale);
  v_replay:=atum_private.company_member_add_begin(p_actor,p_company,p_request,v_input);
  if v_replay is not null then return v_replay; end if;
  perform atum_private.company_role_v13(p_actor,p_company);
  perform atum_private.company_member_add_budget(p_actor);
  -- An email target is an invitation: the invitation policy decides, not the direct-add policy.
  if not atum_private.company_can_invite(p_actor,p_company)
    then return atum_private.company_member_add_finish(p_actor,p_company,p_request,null,v_input,
      jsonb_build_object('schemaVersion',12,'outcome','not_allowed','reason','admins_only','replayed',false)); end if;
  v_created:=atum.company_email_invitation_create(p_actor,p_company,p_request,p_email_fingerprint,
    p_fingerprint_key_version,null,p_link,p_token_digest,p_recipient_ciphertext,p_token_ciphertext,p_locale);
  return atum_private.company_member_add_finish(p_actor,p_company,p_request,null,v_input,
    jsonb_build_object('schemaVersion',12,'outcome','invited','invitationId',v_created->>'invitationId',
      'expiresAt',(v_created->>'expiresAt')::bigint,'replayed',false));
end $$;

-- Lock order for the legacy verified-target email branch (PR #801 round 2, R2-F3). That branch took the email
-- request lock and then, inside the admin command, the admin request lock; member-add takes admin then email, so
-- two sessions under one actor and request ID could deadlock. A call that carries a Matrix target now takes the
-- two member-add request locks first, in member-add's order (request-only, actor/admin request), and then runs the
-- unchanged 0408 body. Advisory locks are re-entrant, so the admin command beneath finds them already held. A null
-- target (every Shell call now, and member-add's own) is untouched.
alter function atum.company_email_invitation_create(uuid,uuid,uuid,bytea,integer,text,uuid,text,bytea,bytea,text)
  rename to company_email_invitation_create_pre_0409;
revoke all on function atum.company_email_invitation_create_pre_0409(uuid,uuid,uuid,bytea,integer,text,uuid,text,bytea,bytea,text)
  from public,anon,authenticated,service_role;
create function atum.company_email_invitation_create(
  p_actor uuid,p_company uuid,p_request uuid,p_email_fingerprint bytea,p_fingerprint_key_version integer,
  p_target_matrix_user text,p_link uuid,p_token_digest text,p_recipient_ciphertext bytea,
  p_token_ciphertext bytea,p_locale text
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if p_target_matrix_user is not null and p_actor is not null and p_request is not null then
    perform pg_advisory_xact_lock(hashtextextended('company-member-add-request:'||p_request::text,277));
    perform pg_advisory_xact_lock(hashtextextended('company-admin-request:'||p_actor::text||':'||p_request::text,277));
  end if;
  return atum.company_email_invitation_create_pre_0409(p_actor,p_company,p_request,p_email_fingerprint,
    p_fingerprint_key_version,p_target_matrix_user,p_link,p_token_digest,p_recipient_ciphertext,
    p_token_ciphertext,p_locale);
end $$;
revoke all on function atum.company_email_invitation_create(uuid,uuid,uuid,bytea,integer,text,uuid,text,bytea,bytea,text)
  from public,anon,authenticated,service_role;
grant execute on function atum.company_email_invitation_create(uuid,uuid,uuid,bytea,integer,text,uuid,text,bytea,bytea,text)
  to service_role;

-- company-policy/1.3: the 1.2 command plus directMemberAdd. Same lock identity/order and replay rules.
create function atum.company_admin_command_policy_v13(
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
      'companyInvitations',company_invitation_policy,'privateChannelMembership',private_channel_membership_policy,
      'directMemberAdd',company_direct_add_policy) into v_policy
      from atum_private.company_workspaces where principal=p_company;
    return jsonb_set(v_result,'{company,policy}',v_policy);
  end if;
  if p_operation<>'policy-update' or not p_input ?& array['requestId','policy','expectedAuthorityGeneration']
    or p_input - array['requestId','policy','expectedAuthorityGeneration']<>'{}'::jsonb
    or coalesce(p_input->>'requestId','') !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or jsonb_typeof(p_input->'policy') is distinct from 'object'
    or not (p_input->'policy') ?& array['channelCreation','publicChannelMembership','privateChannelMembership','companyInvitations','directMemberAdd']
    or (p_input->'policy') - array['channelCreation','publicChannelMembership','privateChannelMembership','companyInvitations','directMemberAdd']<>'{}'::jsonb
    or coalesce(p_input->'policy'->>'directMemberAdd','') not in ('admins','members')
    or coalesce(p_input->'policy'->>'companyInvitations','') not in ('members','admins')
    or coalesce(p_input->'policy'->>'channelCreation','') not in ('members','admins_only')
    or coalesce(p_input->'policy'->>'publicChannelMembership','') not in ('members','admins')
    or coalesce(p_input->'policy'->>'privateChannelMembership','') not in ('members','admins')
    or jsonb_typeof(p_input->'expectedAuthorityGeneration') is distinct from 'number'
    or p_input->>'expectedAuthorityGeneration' !~ '^[1-9][0-9]*$'
    then raise exception 'matrix_invalid'; end if;
  v_request:=(p_input->>'requestId')::uuid;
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
    'publicChannelMembership',public_channel_membership_policy,'companyInvitations',company_invitation_policy,
    'privateChannelMembership',private_channel_membership_policy,'directMemberAdd',company_direct_add_policy)
    into v_policy from atum_private.company_workspaces where principal=p_company;
  update atum_private.company_workspaces set company_direct_add_policy=p_input->'policy'->>'directMemberAdd',
    company_invitation_policy=p_input->'policy'->>'companyInvitations',channel_creation_policy=p_input->'policy'->>'channelCreation',
    public_channel_membership_policy=p_input->'policy'->>'publicChannelMembership',
    private_channel_membership_policy=p_input->'policy'->>'privateChannelMembership',generation=generation+1
    where principal=p_company returning generation into v_generation;
  v_result:=jsonb_build_object('schemaVersion',4,'companyId',p_company,'policy',p_input->'policy',
    'authorityGeneration',v_generation,'replayed',false);
  insert into atum_private.company_admin_audit(company,actor,event,request,before_state,after_state,authority_generation)
    values(p_company,p_actor,'policy',v_request,v_policy,p_input->'policy',v_generation);
  return atum_private.company_admin_store(p_actor,v_request,p_operation,p_company,null,p_input,v_result);
end $$;

revoke all on function atum_private.company_member_add_budget(uuid),
  atum_private.company_member_add_begin(uuid,uuid,uuid,jsonb),
  atum_private.company_member_add_finish(uuid,uuid,uuid,uuid,jsonb,jsonb) from public,anon,authenticated,service_role;
revoke all on function atum.company_member_add_readiness_v112(uuid,uuid),
  atum.company_member_add_v112(uuid,uuid,jsonb),
  atum.company_member_add_email_v112(uuid,uuid,uuid,text,bytea,integer,uuid,text,bytea,bytea,text),
  atum.company_admin_command_policy_v13(uuid,text,uuid,uuid,jsonb) from public,anon,authenticated,service_role;
grant execute on function atum.company_member_add_readiness_v112(uuid,uuid),
  atum.company_member_add_v112(uuid,uuid,jsonb),
  atum.company_member_add_email_v112(uuid,uuid,uuid,text,bytea,integer,uuid,text,bytea,bytea,text),
  atum.company_admin_command_policy_v13(uuid,text,uuid,uuid,jsonb) to service_role;
commit;
