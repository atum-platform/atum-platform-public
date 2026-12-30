-- 0267: the account-deletion hook removes the person from every company through the one
-- revocation core. It is leave semantics: revoking first, removed after the ban witness,
-- the sole-admin-with-members blocker unchanged, an empty company retired, and no
-- transcript or channel history deleted. The deletion request replays per company.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

-- ── Fixture ───────────────────────────────────────────────────────────────────────────
select set_config('s.issuer','https://company-deletion.test/'||gen_random_uuid(),true);
select set_config('s.owner_a',atum.matrix_resolve_principal(current_setting('s.issuer'),'owner_a')->>'principal',true);
select set_config('s.owner_b',atum.matrix_resolve_principal(current_setting('s.issuer'),'owner_b')->>'principal',true);
select set_config('s.owner_c',atum.matrix_resolve_principal(current_setting('s.issuer'),'owner_c')->>'principal',true);
select set_config('s.owner_f',atum.matrix_resolve_principal(current_setting('s.issuer'),'owner_f')->>'principal',true);
select set_config('s.owner_g',atum.matrix_resolve_principal(current_setting('s.issuer'),'owner_g')->>'principal',true);
select set_config('s.delete_me',atum.matrix_resolve_principal(current_setting('s.issuer'),'delete_me')->>'principal',true);
select set_config('s.mate',atum.matrix_resolve_principal(current_setting('s.issuer'),'mate')->>'principal',true);
insert into atum_private.company_creation_allowlist(principal,note)
select p::uuid,'0267 fixture' from unnest(array[
  current_setting('s.owner_a'),current_setting('s.owner_b'),current_setting('s.owner_c'),
  current_setting('s.owner_f'),current_setting('s.owner_g'),current_setting('s.delete_me')]) p
on conflict do nothing;

create function pg_temp.company_create(p_owner uuid,p_name text) returns uuid
language plpgsql as $$
declare v_company uuid;
begin
  v_company:=(atum.company_workspace_command_v11(p_owner,'create',null,
    jsonb_build_object('requestId',gen_random_uuid(),'displayName',p_name))#>>'{company,id}')::uuid;
  return v_company;
end $$;

create function pg_temp.company_invite(p_owner uuid,p_company uuid,p_member uuid,p_role text) returns void
language plpgsql as $$
begin
  perform atum.company_workspace_command(p_owner,'invite',p_company,
    jsonb_build_object('requestId',gen_random_uuid(),'memberPrincipal',p_member,'role',p_role));
end $$;

create function pg_temp.company_join(p_owner uuid,p_company uuid,p_member uuid,p_role text) returns void
language plpgsql as $$
declare v_invitation uuid;
begin
  perform pg_temp.company_invite(p_owner,p_company,p_member,p_role);
  select m.invitation into v_invitation from atum_private.company_memberships m
    where m.company=p_company and m.member=p_member and m.state='invited';
  if v_invitation is null then raise exception 'invitation missing'; end if;
  perform atum.company_workspace_command_v11(p_member,'accept',p_company,
    jsonb_build_object('requestId',gen_random_uuid(),'invitationId',v_invitation));
end $$;

-- ── Shape and authority ───────────────────────────────────────────────────────────────
select has_function('atum','company_account_deletion',array['uuid','uuid'],
  'the account-deletion hook exists');
select ok(has_function_privilege('service_role','atum.company_account_deletion(uuid,uuid)','EXECUTE')
  and not exists(select 1 from unnest(array['public','anon','authenticated']) r
    where has_function_privilege(r,'atum.company_account_deletion(uuid,uuid)','EXECUTE')),
  'only service_role executes the deletion hook');
select ok((select prosecdef and proconfig='{"search_path=pg_catalog, pg_temp"}'
  from pg_proc where oid='atum.company_account_deletion(uuid,uuid)'::regprocedure),
  'the deletion hook is security definer with the pinned search path');
select ok(has_function_privilege('service_role',
    'atum.company_member_revoke(text,uuid,uuid,uuid,uuid,jsonb)','EXECUTE')
  and not has_function_privilege('service_role',
    'atum.company_member_revoke_pre_0267(text,uuid,uuid,uuid,uuid,jsonb)','EXECUTE'),
  'the live core is service-only and its frozen predecessor is not callable');
select throws_ok('select atum.company_account_deletion(null,gen_random_uuid())',
  'P0001','matrix_invalid','a null member is refused');
select throws_ok(format('select atum.company_account_deletion(%L,gen_random_uuid())',gen_random_uuid()),
  'P0001','matrix_denied','an unknown member is refused');

-- ── Three companies at once: active+room, active, invited ────────────────────────────
select set_config('s.company_a',pg_temp.company_create(current_setting('s.owner_a')::uuid,'Deletion A')::text,true);
select set_config('s.company_b',pg_temp.company_create(current_setting('s.owner_b')::uuid,'Deletion B')::text,true);
select set_config('s.company_c',pg_temp.company_create(current_setting('s.owner_c')::uuid,'Deletion C')::text,true);
select pg_temp.company_join(current_setting('s.owner_a')::uuid,current_setting('s.company_a')::uuid,
  current_setting('s.delete_me')::uuid,'member');
select pg_temp.company_join(current_setting('s.owner_b')::uuid,current_setting('s.company_b')::uuid,
  current_setting('s.delete_me')::uuid,'member');
select pg_temp.company_invite(current_setting('s.owner_c')::uuid,current_setting('s.company_c')::uuid,
  current_setting('s.delete_me')::uuid,'member');
select set_config('s.channel_a',(atum.company_channel_command(current_setting('s.owner_a')::uuid,'create',
  current_setting('s.company_a')::uuid,null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Chung'))#>>'{channel,id}'),true);
insert into atum_private.company_channel_rooms(company,channel,create_attempted,room,room_digest,
  reconciled_authority_generation,reconciled_channel_generation,reconciled_manager_epoch,
  reconciled_channel_state,reconciled_members)
select current_setting('s.company_a')::uuid,current_setting('s.channel_a')::uuid,true,
  '!company-deletion:test',repeat('a',64),w.generation,c.generation,1,'active',
  array[current_setting('s.delete_me')::uuid]
from atum_private.company_workspaces w, atum_private.company_channels c
where w.principal=current_setting('s.company_a')::uuid and c.id=current_setting('s.channel_a')::uuid
on conflict (company,channel) do update set create_attempted=true,room=excluded.room,
  room_digest=excluded.room_digest,reconciled_authority_generation=excluded.reconciled_authority_generation,
  reconciled_channel_generation=excluded.reconciled_channel_generation,reconciled_manager_epoch=1,
  reconciled_channel_state='active',reconciled_members=excluded.reconciled_members;
select set_config('s.gen_b_before',(select generation::text from atum_private.company_workspaces
  where principal=current_setting('s.company_b')::uuid),true);
select set_config('s.delete_request',gen_random_uuid()::text,true);
select set_config('s.first',atum.company_account_deletion(current_setting('s.delete_me')::uuid,
  current_setting('s.delete_request')::uuid)::text,true);
select is(current_setting('s.first')::jsonb->>'outcome','revoking',
  'a bound room keeps the company revoking until the ban is witnessed');
select is(jsonb_array_length((current_setting('s.first')::jsonb)->'companies'),3,
  'the hook answers once for every company the person belonged to');
select is((select e->>'outcome' from jsonb_array_elements((current_setting('s.first')::jsonb)->'companies') e
  where e->>'companyId'=current_setting('s.company_a')),'revoking','company A waits for its witness');
select is((select e->>'outcome' from jsonb_array_elements((current_setting('s.first')::jsonb)->'companies') e
  where e->>'companyId'=current_setting('s.company_b')),'removed','company B is removed in the same operation');
select is((select e->>'outcome' from jsonb_array_elements((current_setting('s.first')::jsonb)->'companies') e
  where e->>'companyId'=current_setting('s.company_c')),'removed','an invited person is withdrawn on the same path');
select is((select state from atum_private.company_memberships
  where company=current_setting('s.company_a')::uuid and member=current_setting('s.delete_me')::uuid),
  'revoking','A membership is revoking');
select is((select state from atum_private.company_memberships
  where company=current_setting('s.company_b')::uuid and member=current_setting('s.delete_me')::uuid),
  'removed','B membership is removed');
select is((select state from atum_private.company_memberships
  where company=current_setting('s.company_c')::uuid and member=current_setting('s.delete_me')::uuid),
  'removed','C invitation is removed, not left pending');
select is((select generation from atum_private.company_workspaces
  where principal=current_setting('s.company_b')::uuid),current_setting('s.gen_b_before')::bigint+1,
  'the revocation advances the company authority generation');
select is((select count(*)::text from atum_private.company_revocations
  where actor=current_setting('s.delete_me')::uuid and entry='account-deletion'),'3',
  'one account-deletion revocation is stored per company');
select is((select count(*)::text from atum_private.company_requests
  where actor=current_setting('s.delete_me')::uuid and operation='account-deletion'),'3',
  'one deletion request row is stored per company');
select is((select request::text from atum_private.company_revocations
  where actor=current_setting('s.delete_me')::uuid and company=current_setting('s.company_b')::uuid),
  md5('company-account-deletion:'||current_setting('s.delete_request')||':'||current_setting('s.company_b'))::uuid::text,
  'the per-company request is derived deterministically from the deletion request');

-- ── History is retained ──────────────────────────────────────────────────────────────
select ok(exists(select 1 from atum_private.company_channels
  where company=current_setting('s.company_a')::uuid and id=current_setting('s.channel_a')::uuid),
  'the shared channel survives the deletion');
select is((select room from atum_private.company_channel_rooms
  where company=current_setting('s.company_a')::uuid and channel=current_setting('s.channel_a')::uuid),
  '!company-deletion:test','the channel room and its history are not deleted');
select ok((select current_setting('s.delete_me')::uuid=any(reconciled_members)
  from atum_private.company_channel_rooms
  where company=current_setting('s.company_a')::uuid and channel=current_setting('s.channel_a')::uuid),
  'the deletion does not rewrite the last reconciled roster');
-- The 1.1 accept leaves its history in company_requests until 0277, which routes it through the
-- invitation lifecycle: the acceptance is then journalled in company_admin_requests and kept as an
-- `accepted` attempt instead. The harness runs this suite on both sides of 0277 (its inherited
-- rollback stack peels Team Space), so the history is read where the accept wrote it.
create function pg_temp.accept_history(p_member uuid,p_company uuid) returns boolean
language plpgsql as $$
begin
  if to_regclass('atum_private.company_admin_requests') is null then
    return exists(select 1 from atum_private.company_requests
      where actor=p_member and operation='accept' and requested_company=p_company);
  end if;
  return exists(select 1 from atum_private.company_admin_requests
      where actor=p_member and operation='invitation-accept' and company=p_company)
    and exists(select 1 from atum_private.company_invitation_attempts
      where target=p_member and company=p_company and state='accepted');
end $$;
select ok(pg_temp.accept_history(current_setting('s.delete_me')::uuid,current_setting('s.company_a')::uuid),
  'the person''s earlier company history rows remain');

-- ── The witness finishes the acknowledgement; replay is stable ───────────────────────
select set_config('s.controller',gen_random_uuid()::text,true);
insert into atum_private.cloud_controllers(id) values(current_setting('s.controller')::uuid);
insert into atum_private.cloud_controller_credentials(controller,digest)
  values(current_setting('s.controller')::uuid,repeat('e',64));
update atum_private.company_member_removal_channels x
  set effect_state='bound',room='!company-deletion:test',
    room_generation=(select c.generation from atum_private.company_channels c
      where c.id=current_setting('s.channel_a')::uuid),
    banned_at=clock_timestamp()
  where x.company=current_setting('s.company_a')::uuid
    and x.member=current_setting('s.delete_me')::uuid;
select lives_ok(format('select atum.company_member_removal_complete(%L,%L,%L,%L)',
  current_setting('s.controller'),repeat('e',64),current_setting('s.company_a'),
  current_setting('s.delete_me')),'the controller records the ban witness');
select is((select state from atum_private.company_memberships
  where company=current_setting('s.company_a')::uuid and member=current_setting('s.delete_me')::uuid),
  'removed','A is removed only after the witness');
select set_config('s.second',atum.company_account_deletion(current_setting('s.delete_me')::uuid,
  current_setting('s.delete_request')::uuid)::text,true);
select is(current_setting('s.second')::jsonb->>'outcome','removed',
  'the same deletion request is acknowledged as removed after the witness');
select set_config('s.third',atum.company_account_deletion(current_setting('s.delete_me')::uuid,
  current_setting('s.delete_request')::uuid)::text,true);
select is(current_setting('s.third')::jsonb,current_setting('s.second')::jsonb,
  'a replay returns the same acknowledgement and writes nothing');
select set_config('s.fresh',atum.company_account_deletion(current_setting('s.delete_me')::uuid,
  gen_random_uuid())::text,true);
select is(current_setting('s.fresh')::jsonb->>'outcome','removed',
  'a new request answers the already-finished companies as removed');
select is((select count(*)::text from atum_private.company_revocations
  where actor=current_setting('s.delete_me')::uuid and entry='account-deletion'),'3',
  'a new request adds no second revocation');

-- ── The sole admin of an empty company follows the leave contract ────────────────────
select set_config('s.company_e',pg_temp.company_create(current_setting('s.delete_me')::uuid,'Deletion E')::text,true);
select set_config('s.e_channel_count',(select count(*)::text from atum_private.company_channels
  where company=current_setting('s.company_e')::uuid),true);
select set_config('s.e_gen',(select generation::text from atum_private.company_workspaces
  where principal=current_setting('s.company_e')::uuid),true);
select set_config('s.e_request',gen_random_uuid()::text,true);
select set_config('s.e_first',atum.company_account_deletion(current_setting('s.delete_me')::uuid,
  current_setting('s.e_request')::uuid)::text,true);
select is(current_setting('s.e_first')::jsonb->>'outcome','removed','the empty company is removed');
select is((select e->>'retired' from jsonb_array_elements(
  (current_setting('s.e_first')::jsonb)->'companies') e
  where e->>'companyId'=current_setting('s.company_e')),'true',
  'the last active member retires the empty company');
select ok((select retired_at is not null from atum_private.company_workspaces
  where principal=current_setting('s.company_e')::uuid),'the company row is retired, not deleted');
select ok(not exists(select 1 from atum_private.company_channels
  where company=current_setting('s.company_e')::uuid and state<>'archived'),
  'every channel is archived, never deleted');
select is((select count(*)::text from atum_private.company_channels
  where company=current_setting('s.company_e')::uuid),current_setting('s.e_channel_count'),
  'the retired company keeps every channel row');
select is((select generation from atum_private.company_workspaces
  where principal=current_setting('s.company_e')::uuid),current_setting('s.e_gen')::bigint+1,
  'retirement advances the authority generation');
select set_config('s.e_replay',atum.company_account_deletion(current_setting('s.delete_me')::uuid,
  current_setting('s.e_request')::uuid)::text,true);
select is(current_setting('s.e_replay')::jsonb,current_setting('s.e_first')::jsonb,
  'the empty-company revocation replays byte for byte');
select is((select e->>'outcome' from jsonb_array_elements(
  (atum.company_account_deletion(current_setting('s.delete_me')::uuid,
    gen_random_uuid())::jsonb)->'companies') e
  where e->>'companyId'=current_setting('s.company_e')),'noop',
  'a new request for the retired company is acknowledged as a noop');

-- ── Concurrent leave and deletion settle on one revocation ───────────────────────────
select set_config('s.company_f',pg_temp.company_create(current_setting('s.owner_f')::uuid,'Deletion F')::text,true);
select pg_temp.company_join(current_setting('s.owner_f')::uuid,current_setting('s.company_f')::uuid,
  current_setting('s.delete_me')::uuid,'member');
select set_config('s.f_leave',atum.company_workspace_command_v11(current_setting('s.delete_me')::uuid,'leave',
  current_setting('s.company_f')::uuid,jsonb_build_object('requestId',gen_random_uuid()))::text,true);
select is(current_setting('s.f_leave')::jsonb->>'state','removed',
  'a leave with no bound room is removed immediately');
select is(atum.company_account_deletion(current_setting('s.delete_me')::uuid,gen_random_uuid())->>'outcome',
  'removed','deletion acknowledges a leave that committed first');
select is((select count(*)::text from atum_private.company_revocations
  where company=current_setting('s.company_f')::uuid and member=current_setting('s.delete_me')::uuid),'1',
  'deletion writes no second revocation after a committed leave');
select is((select entry from atum_private.company_revocations
  where company=current_setting('s.company_f')::uuid and member=current_setting('s.delete_me')::uuid),'leave',
  'the stored leave acknowledgement is the one that remains');

select set_config('s.company_g',pg_temp.company_create(current_setting('s.owner_g')::uuid,'Deletion G')::text,true);
select pg_temp.company_join(current_setting('s.owner_g')::uuid,current_setting('s.company_g')::uuid,
  current_setting('s.delete_me')::uuid,'member');
select is(atum.company_account_deletion(current_setting('s.delete_me')::uuid,gen_random_uuid())->>'outcome',
  'removed','deletion removes the member from G');
select set_config('s.g_leave',atum.company_workspace_command_v11(current_setting('s.delete_me')::uuid,'leave',
  current_setting('s.company_g')::uuid,jsonb_build_object('requestId',gen_random_uuid()))::text,true);
select is(current_setting('s.g_leave')::jsonb->>'state','removed',
  'a leave that lands after deletion sees the revocation, not a second membership');
select is((select count(*)::text from atum_private.company_revocations
  where company=current_setting('s.company_g')::uuid and member=current_setting('s.delete_me')::uuid),'1',
  'the late leave writes no second revocation');

-- ── Sole admin with members is blocked and writes nothing ────────────────────────────
select set_config('s.company_d',pg_temp.company_create(current_setting('s.delete_me')::uuid,'Deletion D')::text,true);
select pg_temp.company_join(current_setting('s.delete_me')::uuid,current_setting('s.company_d')::uuid,
  current_setting('s.mate')::uuid,'member');
select set_config('s.d_gen',(select generation::text from atum_private.company_workspaces
  where principal=current_setting('s.company_d')::uuid),true);
select is(atum.company_account_deletion(current_setting('s.delete_me')::uuid,gen_random_uuid()),
  jsonb_build_object('outcome','blocked','blocker','company_owner_with_members'),
  'the sole admin with members is blocked with the contract name');
select is((select state from atum_private.company_memberships
  where company=current_setting('s.company_d')::uuid and member=current_setting('s.delete_me')::uuid),
  'active','the blocked admin stays active');
select is((select state from atum_private.company_memberships
  where company=current_setting('s.company_d')::uuid and member=current_setting('s.mate')::uuid),
  'active','the other member is untouched');
select is((select generation from atum_private.company_workspaces
  where principal=current_setting('s.company_d')::uuid),current_setting('s.d_gen')::bigint,
  'a blocked deletion writes nothing');
select is((select count(*)::text from atum_private.company_revocations
  where company=current_setting('s.company_d')::uuid and member=current_setting('s.delete_me')::uuid),'0',
  'a blocked deletion stores no revocation');
select is((select count(*)::text from atum_private.company_requests
  where actor=current_setting('s.delete_me')::uuid and operation='account-deletion'
    and requested_company=current_setting('s.company_d')::uuid),'0',
  'a blocked deletion stores no request row');
select is(atum.company_member_revoke('account-deletion',current_setting('s.delete_me')::uuid,
  current_setting('s.company_d')::uuid,current_setting('s.delete_me')::uuid,gen_random_uuid(),'{}'),
  jsonb_build_object('outcome','blocked','blocker','company_owner_with_members'),
  'the core itself still returns the account-deletion blocker');

select * from finish();
rollback;
