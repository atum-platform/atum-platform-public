-- B19 S7: account deletion hooks into the company workspace revocation core.
--
-- Spec: spec/account-deletion/v1 §4 step S2 ("hand over or retire ... the company") and
-- spec/company-workspace/v1.1 "One revocation core" (the account-deletion service call).
-- The deletion contract already names the blocker `company_owner_with_members`; this
-- migration supplies the missing member-side hook the contract's S2 step calls.
--
-- New entry point (service_role only, security definer, search_path=pg_catalog,pg_temp):
--   atum.company_account_deletion(member, request)
-- It removes the person from every company through atum.company_member_revoke with
-- entry `account-deletion`, so the semantics are leave's: authority ends at `revoking`,
-- `removed` follows only after the ban witness (0197), the sole-admin-with-members case
-- returns `blocked / company_owner_with_members` and writes nothing, and the last active
-- member retires an empty company. The per-company acknowledgement is the core's own
-- result, which is replayable from atum_private.company_revocations.
--
-- Deletion is finished for a company only when its result is `removed` or `noop`;
-- `revoking` means wait for the witness and `blocked` means the deletion is blocked.
-- The deletion request maps deterministically to one revocation request per company
-- (md5('company-account-deletion:<request>:<company>')), so the whole call and every
-- company replay instead of writing a second revocation.
--
-- 0267 also replaces the 0248 core's single invited-account-deletion guard. The pack
-- says an invited person withdrawn is the same path; 0248 refused it with matrix_denied.
-- Leave and remove-member behavior is unchanged.
--
-- No transcript is deleted: this migration never touches Matrix rooms, events or
-- messages. Messages the person sent remain for the people who received them, as the
-- deletion screen states. Retiring an empty company archives its channels; it never
-- deletes a channel or a room.
--
-- Depends on 0248. Sits below the 0290 reserve, so the I1A lock migration_max stays 0290.
-- Rollback: supabase/rollbacks/0267_company_account_deletion_hook.down.sql.
begin;

-- ── Apply guard ─────────────────────────────────────────────────────────────────────
do $guard$
declare actual text;
begin
  if to_regprocedure('atum.company_account_deletion(uuid,uuid)') is not null
    or to_regprocedure('atum.company_member_revoke_pre_0267(text,uuid,uuid,uuid,uuid,jsonb)') is not null then
    raise exception '0267 apply refused: already applied or partial 0267 state';
  end if;
  if to_regclass('atum_private.company_memberships') is null
    or to_regclass('atum_private.company_revocations') is null
    or to_regprocedure('atum_private.company_open(uuid)') is null then
    raise exception '0267 refused: apply 0248 (company workspace v1.1) first';
  end if;
  select md5(prosrc) into actual from pg_proc
    where oid='atum.company_member_revoke(text,uuid,uuid,uuid,uuid,jsonb)'::regprocedure;
  if actual is distinct from 'bf9e6838a073b6461556f9aee13e0fbd' then
    raise exception '0267 apply refused: unexpected predecessor %',coalesce(actual,'missing');
  end if;
  if not exists(select 1 from pg_proc
      where oid='atum.company_member_revoke(text,uuid,uuid,uuid,uuid,jsonb)'::regprocedure
        and prosecdef and proconfig='{"search_path=pg_catalog, pg_temp"}') then
    raise exception '0267 apply refused: predecessor authority changed';
  end if;
end $guard$;

-- ── The 0248 core, frozen by rename ─────────────────────────────────────────────────
-- Rollback renames this exact object back, so it never hand-copies or guesses the old
-- body, its search path or its owner.
alter function atum.company_member_revoke(text,uuid,uuid,uuid,uuid,jsonb)
  rename to company_member_revoke_pre_0267;
revoke all on function atum.company_member_revoke_pre_0267(text,uuid,uuid,uuid,uuid,jsonb)
  from public,anon,authenticated,service_role;

create function atum.company_member_revoke(
  p_entry text,p_caller uuid,p_company uuid,p_member uuid,p_request uuid,p_input jsonb
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare
  v_prior atum_private.company_revocations; v_state text; v_role text; v_generation bigint;
  v_retired boolean:=false; v_other_members boolean:=false; v_other_admin boolean:=false;
begin
  if p_entry is null or p_entry not in ('leave','remove-member','account-deletion')
    or p_caller is null or p_company is null or p_member is null or p_request is null
    or p_input is null or jsonb_typeof(p_input)<>'object' then raise exception 'matrix_invalid'; end if;
  -- A replay and its first call serialize on the same key, so a duplicate cannot
  -- slip past the prior lookup and collide on the request row.
  perform pg_advisory_xact_lock(hashtextextended(
    'company-revoke:'||p_caller::text||':'||p_request::text,248));
  select * into v_prior from atum_private.company_revocations
    where actor=p_caller and request=p_request;
  if found then
    if (v_prior.entry,v_prior.company,v_prior.member) is distinct from (p_entry,p_company,p_member)
      then raise exception 'matrix_request_conflict' using errcode='PT409'; end if;
    if p_entry='remove-member' then
      perform 1 from atum_private.company_memberships m join atum.principals h on h.id=m.member
        where m.company=p_company and m.member=p_caller and m.role='admin' and m.state='active'
          and h.state='active' for share of h;
      if not found then raise exception 'matrix_denied'; end if;
    end if;
    select retired_at is not null,generation into v_retired,v_generation
      from atum_private.company_workspaces where principal=p_company;
    if not found then raise exception 'matrix_denied'; end if;
    select state into v_state from atum_private.company_memberships
      where company=p_company and member=p_member;
    if v_state is null then return jsonb_build_object('outcome','noop'); end if;
    if v_state in ('revoking','removed') then
      return jsonb_build_object('outcome',v_state,'retired',coalesce(v_prior.retired,false),
        'authorityGeneration',v_generation);
    end if;
    -- Re-invited after the stored revocation completed: that request's answer is `removed`.
    return jsonb_build_object('outcome','removed','retired',coalesce(v_prior.retired,false),
      'authorityGeneration',v_generation);
  end if;

  select generation,retired_at is not null into v_generation,v_retired
    from atum_private.company_workspaces where principal=p_company for update;
  if not found then raise exception 'matrix_denied'; end if;
  select state,role into v_state,v_role from atum_private.company_memberships
    where company=p_company and member=p_member for update;
  if v_retired then
    if v_state is null or v_state='removed' then
      if p_entry='account-deletion' then return jsonb_build_object('outcome','noop'); end if;
      return jsonb_build_object('outcome','removed','retired',true,'authorityGeneration',v_generation);
    end if;
    if v_state='revoking' then
      return jsonb_build_object('outcome','revoking','retired',true,'authorityGeneration',v_generation);
    end if;
    raise exception 'matrix_denied';
  end if;
  if p_entry in ('leave','account-deletion') and p_caller<>p_member
    then raise exception 'matrix_denied'; end if;
  if p_entry in ('leave','account-deletion') then
    if v_state is null then
      if p_entry='account-deletion' then return jsonb_build_object('outcome','noop'); end if;
      raise exception 'matrix_denied';
    end if;
    if v_state='removed' or v_state='revoking' then
      return jsonb_build_object('outcome',v_state,'retired',false,'authorityGeneration',v_generation);
    end if;
    -- The pack says an invited person withdrawn is the same path: account deletion
    -- withdraws a pending invitation; leave still requires an accepted membership.
    if v_state<>'active' and not (p_entry='account-deletion' and v_state='invited')
      then raise exception 'matrix_denied'; end if;
  else
    perform 1 from atum_private.company_memberships m join atum.principals h on h.id=m.member
      where m.company=p_company and m.member=p_caller and m.role='admin' and m.state='active'
        and h.state='active' for share of h;
    if not found then raise exception 'matrix_denied'; end if;
    if p_caller=p_member then raise exception 'matrix_invalid'; end if;
    if v_state is null then raise exception 'matrix_not_found'; end if;
    if v_state='removed' then
      return jsonb_build_object('outcome','removed','retired',false,'authorityGeneration',v_generation);
    end if;
    if v_state='revoking' then
      return jsonb_build_object('outcome','revoking','retired',false,'authorityGeneration',v_generation);
    end if;
  end if;

  -- Sole active admin with other members is blocked. A `revoking` row is still a live
  -- member (the pack lists invited, active and revoking as live): its ban witness is
  -- pending, so retirement must not archive the company out from under it. Removing
  -- someone else never retires a company; deletion names the account-deletion blocker.
  if v_state='active' and v_role='admin' then
    select exists(select 1 from atum_private.company_memberships
      where company=p_company and member<>p_member and state in ('active','invited','revoking'))
      into v_other_members;
    select exists(select 1 from atum_private.company_memberships m
      join atum.principals h on h.id=m.member
      where m.company=p_company and m.member<>p_member and m.role='admin'
        and m.state='active' and h.state='active') into v_other_admin;
    if v_other_members and not v_other_admin then
      if p_entry='account-deletion' then
        return jsonb_build_object('outcome','blocked','blocker','company_owner_with_members');
      end if;
      raise exception 'last_admin' using errcode='PT409';
    end if;
  end if;

  if exists(select 1 from atum_private.company_requests
    where actor=p_caller and request=p_request)
    then raise exception 'matrix_request_conflict' using errcode='PT409'; end if;

  update atum_private.company_memberships set state='revoking'
    where company=p_company and member=p_member and state in ('active','invited');
  delete from atum_private.company_project_members
    where company=p_company and member=p_member;
  insert into atum_private.company_member_removal_channels(company,member,channel)
    select p_company,p_member,c.id from atum_private.company_channels c
    where c.company=p_company
    on conflict (company,member,channel) do nothing;

  if not exists(select 1 from atum_private.company_memberships
    where company=p_company and member<>p_member and state='active') then
    v_retired:=true;
    update atum_private.company_workspaces set retired_at=clock_timestamp()
      where principal=p_company;
    update atum_private.company_memberships set state='removed',accepted_at=null
      where company=p_company and member<>p_member and state='invited';
    update atum_private.company_channels set state='archived',archived_at=clock_timestamp()
      where company=p_company and state<>'archived';
  end if;

  -- A person in no channel room is removed in the same operation. "In a room" is the
  -- manager's last reconciled roster, not the existence of a room: an invited person who
  -- never joined, or one absent from the last roster, has nothing to ban. A person the
  -- manager last saw in a bound room waits for 0197's witness
  -- (atum.company_member_removal_complete).
  if not exists(select 1 from atum_private.company_channel_rooms r
    where r.company=p_company and r.room is not null
      and p_member = any(r.reconciled_members)) then
    update atum_private.company_memberships set state='removed',accepted_at=null
      where company=p_company and member=p_member and state='revoking';
  end if;

  update atum_private.company_workspaces set generation=generation+1
    where principal=p_company returning generation into v_generation;
  insert into atum_private.company_revocations(actor,request,entry,company,member,retired)
    values(p_caller,p_request,p_entry,p_company,p_member,v_retired);
  insert into atum_private.company_requests(actor,request,operation,requested_company,input,result_company)
    values(p_caller,p_request,p_entry,p_company,p_input,p_company);
  select state into v_state from atum_private.company_memberships
    where company=p_company and member=p_member;
  return jsonb_build_object('outcome',v_state,'retired',v_retired,'authorityGeneration',v_generation);
end $$;
revoke all on function atum.company_member_revoke(text,uuid,uuid,uuid,uuid,jsonb)
  from public,anon,authenticated,service_role;
grant execute on function atum.company_member_revoke(text,uuid,uuid,uuid,uuid,jsonb)
  to service_role;

-- ── Account-deletion entry point ────────────────────────────────────────────────────
create function atum.company_account_deletion(p_member uuid,p_request uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare
  v_company uuid; v_state text; v_role text; v_retired boolean;
  v_companies jsonb:='[]'::jsonb; v_result jsonb; v_outcome text:='noop';
  v_revoke_request uuid;
begin
  if p_member is null or p_request is null then raise exception 'matrix_invalid'; end if;
  perform 1 from atum.principals where id=p_member for share;
  if not found then raise exception 'matrix_denied'; end if;

  -- Lock every company this person belongs to in one stable order. Invite, accept,
  -- leave, remove-member and removal completion all take the workspace row lock, so
  -- this fixes the blocker snapshot and serializes concurrent deletion/leave calls.
  for v_company in select m.company from atum_private.company_memberships m
      where m.member=p_member order by m.company loop
    perform 1 from atum_private.company_workspaces where principal=v_company for update;
  end loop;

  -- Evaluate every blocker before writing anything: a blocked deletion must leave every
  -- company exactly as it found it. This mirrors the core's sole-admin rule.
  for v_company,v_state,v_role,v_retired in
    select m.company,m.state,m.role,w.retired_at is not null
    from atum_private.company_memberships m
    join atum_private.company_workspaces w on w.principal=m.company
    where m.member=p_member order by m.company loop
    if not v_retired and v_state='active' and v_role='admin'
      and exists(select 1 from atum_private.company_memberships
        where company=v_company and member<>p_member
          and state in ('active','invited','revoking'))
      and not exists(select 1 from atum_private.company_memberships m
        join atum.principals h on h.id=m.member
        where m.company=v_company and m.member<>p_member and m.role='admin'
          and m.state='active' and h.state='active') then
      return jsonb_build_object('outcome','blocked','blocker','company_owner_with_members');
    end if;
  end loop;

  -- Revoke each membership through the one core. The per-company request is derived from
  -- the deletion request, so a retry replays the stored acknowledgement.
  for v_company in select m.company from atum_private.company_memberships m
      where m.member=p_member order by m.company loop
    v_revoke_request:=md5('company-account-deletion:'||p_request::text||':'||v_company::text)::uuid;
    v_result:=atum.company_member_revoke('account-deletion',p_member,v_company,p_member,
      v_revoke_request,'{}'::jsonb);
    if v_result->>'outcome'='blocked' then
      -- The workspace lock makes this unreachable; fail closed rather than commit a
      -- partial deletion if a future path changes that.
      raise exception 'matrix_denied';
    end if;
    v_companies:=v_companies||jsonb_build_array(
      jsonb_build_object('companyId',v_company)||v_result);
    if v_result->>'outcome'='revoking' then
      v_outcome:='revoking';
    elsif v_result->>'outcome'='removed' and v_outcome='noop' then
      v_outcome:='removed';
    end if;
  end loop;

  return jsonb_build_object('outcome',v_outcome,'companies',v_companies);
end $$;
revoke all on function atum.company_account_deletion(uuid,uuid)
  from public,anon,authenticated,service_role;
grant execute on function atum.company_account_deletion(uuid,uuid) to service_role;

commit;
