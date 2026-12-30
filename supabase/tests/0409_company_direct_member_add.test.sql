-- 0409: company-workspace/1.12 direct add, company-policy/1.3, privacy-paired outcomes.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
create function pg_temp.err(p_sql text) returns text language plpgsql as $$
begin execute p_sql; return 'no error'; exception when others then return sqlstate||'/'||sqlerrm||'/'; end $$;
create function pg_temp.add(p_actor text,p_user text,p_role text default 'member',p_request uuid default gen_random_uuid())
returns jsonb language sql as $$
  select atum.company_member_add_v112(p_actor::uuid,current_setting('s.company')::uuid,
    jsonb_build_object('requestId',p_request,'target',jsonb_build_object('kind','matrixUser','memberMatrixUser',p_user),'role',p_role))
$$;
create function pg_temp.add_email(p_actor text,p_fp text,p_request uuid default gen_random_uuid(),p_role text default 'member')
returns jsonb language sql as $$
  select atum.company_member_add_email_v112(p_actor::uuid,current_setting('s.company')::uuid,p_request,p_role,
    decode(repeat(p_fp,32),'hex'),1,gen_random_uuid(),encode(sha256(gen_random_uuid()::text::bytea),'hex'),
    decode(repeat('ab',40),'hex'),decode(repeat('cd',40),'hex'),'en')
$$;
create function pg_temp.member_of(p_person text) returns text language sql as $$
  select coalesce((select state||'/'||role from atum_private.company_memberships
    where company=current_setting('s.company')::uuid and member=p_person::uuid),'none') $$;
create function pg_temp.person(p_name text) returns text language plpgsql as $$
declare v_id text;
begin
  v_id:=atum.matrix_resolve_principal(current_setting('s.issuer'),p_name)->>'principal';
  perform atum.matrix_human_user_record(v_id::uuid,current_setting('s.issuer'),p_name,'@'||p_name||':add.test');
  return v_id;
end $$;
create function pg_temp.generation() returns bigint language sql as $$
  select generation from atum_private.company_workspaces where principal=current_setting('s.company')::uuid $$;
create function pg_temp.roster() returns bigint language sql as $$
  select count(*) from atum_private.company_memberships
    where company=current_setting('s.company')::uuid and state in ('active','invited','revoking') $$;

select set_config('s.issuer','https://direct-add.test/'||gen_random_uuid(),true);
select set_config('s.owner',pg_temp.person('owner'),true);
select set_config('s.admin',pg_temp.person('adminp'),true);
select set_config('s.member',pg_temp.person('memberp'),true);
select set_config('s.target',pg_temp.person('target'),true);
select set_config('s.other',pg_temp.person('other'),true);
select set_config('s.outsider',pg_temp.person('outsider'),true);
insert into atum_private.aliases(handle,state,principal,generation,policy_version) values
  ('add_admin','assigned',current_setting('s.admin')::uuid,1,1),('add_member','assigned',current_setting('s.member')::uuid,1,1);
insert into atum_private.company_creation_allowlist(principal,note) values(current_setting('s.owner')::uuid,'0409');
select set_config('s.company',(atum.company_workspace_command_v11(current_setting('s.owner')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Direct add'))#>>'{company,id}'),true);
do $$ declare v_inv text; v_h text; v_who text;
begin
  foreach v_h in array array['add_admin','add_member'] loop
    v_who:=case v_h when 'add_admin' then current_setting('s.admin') else current_setting('s.member') end;
    v_inv:=atum.company_admin_command(current_setting('s.owner')::uuid,'invitation-create',current_setting('s.company')::uuid,null,
      jsonb_build_object('requestId',gen_random_uuid(),'memberHandle',v_h,'role','member'))#>>'{invitation,id}';
    perform atum.company_admin_command(v_who::uuid,'invitation-accept',current_setting('s.company')::uuid,v_inv::uuid,
      jsonb_build_object('requestId',gen_random_uuid(),'action','accept'));
  end loop;
end $$;
update atum_private.company_memberships set role='admin'
  where company=current_setting('s.company')::uuid and member=current_setting('s.admin')::uuid;

-- Default and readiness.
select is((select company_direct_add_policy from atum_private.company_workspaces where principal=current_setting('s.company')::uuid),'members','default: members add directly too (as in Mattermost)');
select is(atum.company_member_add_readiness_v112(current_setting('s.owner')::uuid,current_setting('s.company')::uuid),
  jsonb_build_object('schemaVersion',12,'companyId',current_setting('s.company'),'directAdd','allowed','policy','members',
    'assignableRoles','["member","admin"]'::jsonb,'rosterRemaining',97),'owner may add and assign admin');
select is(atum.company_member_add_readiness_v112(current_setting('s.admin')::uuid,current_setting('s.company')::uuid)->'assignableRoles','["member"]'::jsonb,'admin assigns member only');
select is(atum.company_member_add_readiness_v112(current_setting('s.member')::uuid,current_setting('s.company')::uuid)->>'directAdd','allowed','default member may add directly');
select is(atum.company_member_add_readiness_v112(current_setting('s.member')::uuid,current_setting('s.company')::uuid)->'assignableRoles','["member"]'::jsonb,'a member is never offered the admin role');
select alike(pg_temp.err(format('select atum.company_member_add_readiness_v112(%L,%L)',current_setting('s.outsider'),current_setting('s.company'))),'P0001/matrix_denied/%','non-member reads nothing');

-- Add by Matrix ID.
select set_config('s.gen0',pg_temp.generation()::text,true);
select set_config('s.req',gen_random_uuid()::text,true);
select set_config('s.added',pg_temp.add(current_setting('s.owner'),'@target:add.test','member',current_setting('s.req')::uuid)::text,true);
select is(current_setting('s.added')::jsonb->>'outcome','added','owner adds an existing person directly');
select is(current_setting('s.added')::jsonb->>'memberRef',atum_private.company_member_ref(current_setting('s.company')::uuid,current_setting('s.target')::uuid),'result carries the member reference');
select is((select (state,role,admission_epoch,invited_by)::text from atum_private.company_memberships where company=current_setting('s.company')::uuid and member=current_setting('s.target')::uuid),
  format('(active,member,1,%s)',current_setting('s.owner')),'added person is active without accepting');
select is(pg_temp.generation(),current_setting('s.gen0')::bigint+1,'authority generation advances once');
select is((select (state,inviter,role)::text from atum_private.company_invitation_attempts where id=(current_setting('s.added')::jsonb->>'invitationId')::uuid),
  format('(accepted,%s,member)',current_setting('s.owner')),'history row is an accepted invitation');
select is((select count(*) from atum_private.company_admin_audit where company=current_setting('s.company')::uuid and event='membership' and subject=current_setting('s.target')::uuid and after_state->>'via'='direct_add'),1::bigint,'one membership audit row');
select is(pg_temp.add(current_setting('s.owner'),'@target:add.test','member',current_setting('s.req')::uuid)-'replayed',current_setting('s.added')::jsonb-'replayed','replay returns the stored result');
select is((pg_temp.add(current_setting('s.owner'),'@target:add.test','member',current_setting('s.req')::uuid))->>'replayed','true','replay is marked');
select is((select count(*) from atum_private.company_admin_audit where company=current_setting('s.company')::uuid and subject=current_setting('s.target')::uuid and event='membership'),1::bigint,'replay writes no second audit row');
select alike(pg_temp.err(format('select pg_temp.add(%L,%L,%L,%L)',current_setting('s.owner'),'@other:add.test','member',current_setting('s.req'))),'PT409/invitation_changed_input/%','changed input under the same request is refused');
select alike(pg_temp.err(format('select pg_temp.add(%L,%L,%L,%L)',current_setting('s.admin'),'@target:add.test','member',current_setting('s.req'))),'PT409/invitation_changed_input/%','another actor cannot reuse the request');
select is(pg_temp.add(current_setting('s.owner'),'@target:add.test')->>'outcome','already_member','second add is already_member');
select is(pg_temp.add(current_setting('s.owner'),'@target:add.test')->>'memberRef',current_setting('s.added')::jsonb->>'memberRef','already_member names the member');

-- Default: a member adds directly, but never grants admin.
create function pg_temp.policy(p_actor text,p_invite text,p_add text) returns jsonb language sql as $$
  select atum.company_admin_command_policy_v13(p_actor::uuid,'policy-update',current_setting('s.company')::uuid,null,
    jsonb_build_object('requestId',gen_random_uuid(),'expectedAuthorityGeneration',pg_temp.generation(),
      'policy',jsonb_build_object('channelCreation','members','publicChannelMembership','members','privateChannelMembership','members',
        'companyInvitations',p_invite,'directMemberAdd',p_add))) $$;
select set_config('s.memberadds',pg_temp.person('memberadds'),true);
select is(pg_temp.add(current_setting('s.member'),'@memberadds:add.test')->>'outcome','added','member adds directly under the default');
select is((select invited_by from atum_private.company_memberships where company=current_setting('s.company')::uuid and member=current_setting('s.memberadds')::uuid),current_setting('s.member')::uuid,'the member is recorded as the adder');
select is(pg_temp.add(current_setting('s.member'),'@other:add.test','admin'),'{"schemaVersion":12,"outcome":"not_allowed","reason":"owner_only_role","replayed":false}'::jsonb,'a member cannot add an admin');
select is((select count(*) from atum_private.company_memberships where company=current_setting('s.company')::uuid and member=current_setting('s.other')::uuid),0::bigint,'a refused admin add changes nothing');

-- Explicit admins setting: members are not allowed; the answer is identical whether or not the person exists.
select is(pg_temp.policy(current_setting('s.owner'),'members','admins')#>>'{policy,directMemberAdd}','admins','owner restricts direct add to admins');
select is(atum.company_member_add_readiness_v112(current_setting('s.member')::uuid,current_setting('s.company')::uuid)->>'directAdd','invite_only','under admins a member is invite-only');
select is(atum.company_member_add_readiness_v112(current_setting('s.admin')::uuid,current_setting('s.company')::uuid)->>'directAdd','allowed','an admin still adds under admins');
select is(pg_temp.add(current_setting('s.member'),'@other:add.test'),'{"schemaVersion":12,"outcome":"not_allowed","reason":"admins_only","replayed":false}'::jsonb,'member cannot add under the admins setting');
select is(pg_temp.add(current_setting('s.member'),'@other:add.test'),pg_temp.add(current_setting('s.member'),'@ghost-nobody:add.test'),'privacy pair: not_allowed is identical for a real and an unknown person');
select is((select count(*) from atum_private.company_memberships where company=current_setting('s.company')::uuid and member=current_setting('s.other')::uuid),0::bigint,'a refused add changes nothing');

-- Roles: admins add members, only the owner adds admins.
select is(pg_temp.add(current_setting('s.admin'),'@other:add.test','admin'),'{"schemaVersion":12,"outcome":"not_allowed","reason":"owner_only_role","replayed":false}'::jsonb,'admin cannot add an admin');
select is(pg_temp.add(current_setting('s.admin'),'@other:add.test','member')->>'outcome','added','admin adds a member');
select is(pg_temp.add(current_setting('s.owner'),'@outsider:add.test','admin')->>'role','admin','owner adds an admin');

-- Unknown person, and the indistinguishable reasons.
select is(pg_temp.add(current_setting('s.owner'),'@ghost-nobody:add.test'),'{"schemaVersion":12,"outcome":"unknown_user","replayed":false}'::jsonb,'unknown person');
select set_config('s.rev',pg_temp.person('revoking'),true);
insert into atum_private.company_memberships(company,member,role,state,invited_by,admission_epoch)
  values(current_setting('s.company')::uuid,current_setting('s.rev')::uuid,'member','revoking',current_setting('s.owner')::uuid,1);
select is(pg_temp.add(current_setting('s.owner'),'@revoking:add.test'),pg_temp.add(current_setting('s.owner'),'@ghost-nobody:add.test'),'privacy pair: mid-removal looks like unknown');
select set_config('s.capped',pg_temp.person('capped'),true);
do $$ declare v_i integer; v_owner text; v_company uuid;
begin
  for v_i in 1..10 loop
    v_owner:=pg_temp.person('capowner'||v_i);
    insert into atum_private.company_creation_allowlist(principal,note) values(v_owner::uuid,'0409 cap');
    v_company:=atum.company_workspace_command_v11(v_owner::uuid,'create',null,
      jsonb_build_object('requestId',gen_random_uuid(),'displayName','Cap '||v_i))#>>'{company,id}';
    insert into atum_private.company_memberships(company,member,role,state,invited_by,accepted_at,admission_epoch)
      values(v_company,current_setting('s.capped')::uuid,'member','active',v_owner::uuid,clock_timestamp(),1);
  end loop;
end $$;
select is(pg_temp.add(current_setting('s.owner'),'@capped:add.test'),pg_temp.add(current_setting('s.owner'),'@ghost-nobody:add.test'),'privacy pair: a person at their company limit looks like unknown');

-- A pending invitation converts: the original is kept as history, the add is recorded as what happened.
select set_config('s.convx',pg_temp.person('convx'),true);
select set_config('s.convx_inv',(atum_private.company_invitation_create_matrix_user(current_setting('s.owner')::uuid,current_setting('s.company')::uuid,
  jsonb_build_object('requestId',gen_random_uuid(),'memberMatrixUser','@convx:add.test','role','admin'))#>>'{invitation,id}'),true);
select set_config('s.roster0',pg_temp.roster()::text,true);
select set_config('s.convx_add',pg_temp.add(current_setting('s.admin'),'@convx:add.test','member')::text,true);
select is(current_setting('s.convx_add')::jsonb->>'outcome','added','an admin completes the owner''s pending admin invitation as a member');
select is(pg_temp.member_of(current_setting('s.convx')),'active/member','the membership takes the role of the add, not the invitation');
select is((select (state,inviter,role)::text from atum_private.company_invitation_attempts where id=(current_setting('s.convx_add')::jsonb->>'invitationId')::uuid),
  format('(accepted,%s,member)',current_setting('s.admin')),'history records the actual adder and the admitted role');
select is((select (state,inviter,role,superseded_by)::text from atum_private.company_invitation_attempts where id=current_setting('s.convx_inv')::uuid),
  format('(superseded,%s,admin,%s)',current_setting('s.owner'),current_setting('s.convx_add')::jsonb->>'invitationId'),'the original invitation keeps its inviter and role and names the add');
select is((select invitation from atum_private.company_memberships where company=current_setting('s.company')::uuid and member=current_setting('s.convx')::uuid),(current_setting('s.convx_add')::jsonb->>'invitationId')::uuid,'the membership points at the add');
select is((select after_state->>'supersedes' from atum_private.company_admin_audit where company=current_setting('s.company')::uuid and subject=current_setting('s.convx')::uuid and event='membership'),current_setting('s.convx_inv'),'the audit row names the invitation it superseded');
select is(pg_temp.roster(),current_setting('s.roster0')::bigint,'conversion does not grow the roster');
select is((select count(*) from atum_private.company_invitation_attempts where company=current_setting('s.company')::uuid and target=current_setting('s.convx')::uuid and state='pending'),0::bigint,'no pending invitation is left');
select set_config('s.convy',pg_temp.person('convy'),true);
select set_config('s.convy_inv',(atum_private.company_invitation_create_matrix_user(current_setting('s.owner')::uuid,current_setting('s.company')::uuid,
  jsonb_build_object('requestId',gen_random_uuid(),'memberMatrixUser','@convy:add.test','role','member'))#>>'{invitation,id}'),true);
select set_config('s.convy_add',pg_temp.add(current_setting('s.owner'),'@convy:add.test','admin')::text,true);
select is(pg_temp.member_of(current_setting('s.convy')),'active/admin','an owner converts a member invitation into an admin add');
select is((select (state,inviter,role)::text from atum_private.company_invitation_attempts where id=(current_setting('s.convy_add')::jsonb->>'invitationId')::uuid),
  format('(accepted,%s,admin)',current_setting('s.owner')),'history says admin');
select is((select (state,role)::text from atum_private.company_invitation_attempts where id=current_setting('s.convy_inv')::uuid),'(superseded,member)','the original member invitation is preserved');

-- Re-adding a removed person advances the admission epoch.
update atum_private.company_memberships set state='removed',accepted_at=null
  where company=current_setting('s.company')::uuid and member=current_setting('s.target')::uuid;
select is(pg_temp.add(current_setting('s.owner'),'@target:add.test')->>'outcome','added','a removed person can be added back');
select is((select admission_epoch from atum_private.company_memberships where company=current_setting('s.company')::uuid and member=current_setting('s.target')::uuid),2::bigint,'admission epoch advances on re-add');

-- Every completed outcome reserves its request ID (policy is 'admins' here, invitations 'members').
select set_config('s.refusedone',pg_temp.person('refusedone'),true);
select set_config('s.ra',gen_random_uuid()::text,true);
select is(pg_temp.add(current_setting('s.member'),'@refusedone:add.test','member',current_setting('s.ra')::uuid),'{"schemaVersion":12,"outcome":"not_allowed","reason":"admins_only","replayed":false}'::jsonb,'a refused add reserves its request');
select is(pg_temp.policy(current_setting('s.owner'),'members','members')#>>'{policy,directMemberAdd}','members','policy opens between the attempt and the retry');
select is(pg_temp.add(current_setting('s.member'),'@refusedone:add.test','member',current_setting('s.ra')::uuid),'{"schemaVersion":12,"outcome":"not_allowed","reason":"admins_only","replayed":true}'::jsonb,'the retry replays the refusal instead of mutating');
select is(pg_temp.member_of(current_setting('s.refusedone')),'none','and adds nobody');
select alike(pg_temp.err(format('select pg_temp.add(%L,%L,%L,%L)',current_setting('s.member'),'@latep2:add.test','member',current_setting('s.ra'))),'PT409/invitation_changed_input/%','changed input under a refused request is a conflict');
select alike(pg_temp.err(format('select pg_temp.add(%L,%L,%L,%L)',current_setting('s.admin'),'@refusedone:add.test','member',current_setting('s.ra'))),'PT409/invitation_changed_input/%','another actor cannot take over a refused request');
select is(pg_temp.policy(current_setting('s.owner'),'members','admins')#>>'{policy,directMemberAdd}','admins','policy is restricted again');

select set_config('s.rb',gen_random_uuid()::text,true);
select set_config('s.rb_real',pg_temp.person('rbreal'),true);
select is(pg_temp.add(current_setting('s.owner'),'@ghost-rb:add.test','member',current_setting('s.rb')::uuid)->>'outcome','unknown_user','unknown_user reserves its request');
select is(pg_temp.add(current_setting('s.owner'),'@ghost-rb:add.test','member',current_setting('s.rb')::uuid)->>'replayed','true','and replays');
select alike(pg_temp.err(format('select pg_temp.add(%L,%L,%L,%L)',current_setting('s.owner'),'@rbreal:add.test','member',current_setting('s.rb'))),'PT409/invitation_changed_input/%','the same request cannot then add a real person');
select is(pg_temp.member_of(current_setting('s.rb_real')),'none','nobody was added by the conflicting retry');
select alike(pg_temp.err(format('select pg_temp.add(%L,%L,%L,%L)',current_setting('s.owner'),'@ghost-rb:add.test','admin',current_setting('s.rb'))),'PT409/invitation_changed_input/%','a changed role under a reserved request is a conflict');

select set_config('s.rc',gen_random_uuid()::text,true);
select is(pg_temp.add(current_setting('s.owner'),'@memberadds:add.test','member',current_setting('s.rc')::uuid)->>'outcome','already_member','already_member reserves its request');
update atum_private.company_memberships set state='removed',accepted_at=null where company=current_setting('s.company')::uuid and member=current_setting('s.memberadds')::uuid;
select is(pg_temp.add(current_setting('s.owner'),'@memberadds:add.test','member',current_setting('s.rc')::uuid)->>'replayed','true','the retry after a removal replays and does not re-add');
select is(pg_temp.member_of(current_setting('s.memberadds')),'removed/member','the removed person stays removed');
select is(pg_temp.add(current_setting('s.owner'),'@memberadds:add.test')->>'outcome','added','a new request adds them back');

select set_config('s.refusedtwo',pg_temp.person('refusedtwo'),true);
select set_config('s.rd',gen_random_uuid()::text,true);
select is(pg_temp.add(current_setting('s.admin'),'@refusedtwo:add.test','admin',current_setting('s.rd')::uuid)->>'reason','owner_only_role','the role ceiling refusal reserves its request');
select alike(pg_temp.err(format('select pg_temp.add(%L,%L,%L,%L)',current_setting('s.admin'),'@refusedtwo:add.test','member',current_setting('s.rd'))),'PT409/invitation_changed_input/%','lowering the role under that request is a conflict, not a fresh add');
select is(pg_temp.member_of(current_setting('s.refusedtwo')),'none','and adds nobody');

-- One namespace across target kinds.
select set_config('s.sw1',gen_random_uuid()::text,true);
select is(pg_temp.add(current_setting('s.owner'),'@swone:add.test','member',current_setting('s.sw1')::uuid)->>'outcome','unknown_user','a Matrix target request is reserved (unknown here)');
select alike(pg_temp.err(format('select pg_temp.add_email(%L,%L,%L)',current_setting('s.owner'),'e1',current_setting('s.sw1'))),'PT409/invitation_changed_input/%','an email target cannot reuse a Matrix request');
select is((select count(*) from atum_private.company_email_invitation_requests where request=current_setting('s.sw1')::uuid),0::bigint,'and queued nothing');
select set_config('s.sw2',gen_random_uuid()::text,true);
select set_config('s.mail',pg_temp.add_email(current_setting('s.owner'),'e2',current_setting('s.sw2')::uuid)::text,true);
select is(current_setting('s.mail')::jsonb->>'outcome','invited','an email target is always invited');
select is((select array_agg(k order by k) from jsonb_object_keys(current_setting('s.mail')::jsonb) k),array['expiresAt','invitationId','outcome','replayed','schemaVersion'],'with no account-dependent field');
select alike(pg_temp.err(format('select pg_temp.add(%L,%L,%L,%L)',current_setting('s.owner'),'@target:add.test','member',current_setting('s.sw2'))),'PT409/invitation_changed_input/%','a Matrix target cannot reuse an email request');
select is(pg_temp.add_email(current_setting('s.owner'),'e2',current_setting('s.sw2')::uuid)->>'replayed','true','the same email request replays');
select is(pg_temp.add_email(current_setting('s.owner'),'e2',current_setting('s.sw2')::uuid)->>'invitationId',current_setting('s.mail')::jsonb->>'invitationId','with the same invitation');
select alike(pg_temp.err(format('select pg_temp.add_email(%L,%L,%L)',current_setting('s.owner'),'e3',current_setting('s.sw2'))),'PT409/invitation_changed_input/%','a different address under the same request is a conflict');
select alike(pg_temp.err(format('select pg_temp.add_email(%L,%L,%L)',current_setting('s.admin'),'e2',current_setting('s.sw2'))),'PT409/invitation_changed_input/%','another actor cannot reuse an email request');
select is((select count(*) from atum_private.company_email_invitation_requests where request=current_setting('s.sw2')::uuid),1::bigint,'one email invitation per request');
select set_config('s.mail2',pg_temp.add_email(current_setting('s.owner'),'e4')::text,true);
select is(current_setting('s.mail2')::jsonb-'invitationId'-'expiresAt',current_setting('s.mail')::jsonb-'invitationId'-'expiresAt','privacy pair: every address answers alike (the path never looks an account up)');
select is(pg_temp.policy(current_setting('s.owner'),'admins','admins')#>>'{policy,companyInvitations}','admins','invitations are restricted to admins');
select set_config('s.sw3',gen_random_uuid()::text,true);
select is(pg_temp.add_email(current_setting('s.member'),'e5',current_setting('s.sw3')::uuid),'{"schemaVersion":12,"outcome":"not_allowed","reason":"admins_only","replayed":false}'::jsonb,'an email add by a member under admin-only invitations is refused');
select is(pg_temp.add_email(current_setting('s.member'),'e5',current_setting('s.sw3')::uuid)->>'replayed','true','and that refusal is reserved');
select is(pg_temp.policy(current_setting('s.owner'),'members','admins')#>>'{policy,companyInvitations}','members','invitations are open to members again');
select is(pg_temp.add_email(current_setting('s.member'),'e5',current_setting('s.sw3')::uuid)->>'outcome','not_allowed','the reserved refusal still replays after the policy opens');

-- Policy 1.3.
select is(atum.company_admin_command_policy_v13(current_setting('s.member')::uuid,'read',current_setting('s.company')::uuid,null,'{}')#>>'{company,policy,directMemberAdd}','admins','member reads the 1.3 policy');
select alike(pg_temp.err(format('select pg_temp.policy(%L,%L,%L)',current_setting('s.member'),'members','members')),'P0001/matrix_denied/%','member cannot change the policy');
select alike(pg_temp.err(format('select pg_temp.policy(%L,%L,%L)',current_setting('s.owner'),'members','everyone')),'P0001/matrix_invalid/%','unknown policy value is invalid');
select is(pg_temp.policy(current_setting('s.owner'),'members','members')#>>'{policy,directMemberAdd}','members','owner opens direct add to members');
select is(pg_temp.add(current_setting('s.member'),'@outsider:add.test')->>'outcome','already_member','member now reaches the add path');
select set_config('s.late',pg_temp.person('latep'),true);
select is(pg_temp.add(current_setting('s.member'),'@latep:add.test')->>'outcome','added','member adds directly when both policies allow');
select is(pg_temp.add(current_setting('s.member'),'@ghost-nobody:add.test','admin')->>'reason','owner_only_role','a member still cannot add an admin');
select is(atum.company_member_add_readiness_v112(current_setting('s.member')::uuid,current_setting('s.company')::uuid)->>'directAdd','allowed','readiness follows the policy');
select is(pg_temp.policy(current_setting('s.owner'),'admins','members')#>>'{policy,companyInvitations}','admins','owner restricts invitations');
select is(pg_temp.add(current_setting('s.member'),'@ghost-nobody:add.test')->>'outcome','not_allowed','direct add is never wider than invitation');
select is(atum.company_member_add_readiness_v112(current_setting('s.member')::uuid,current_setting('s.company')::uuid)->>'directAdd','not_allowed','readiness shows nothing allowed');
select lives_ok(format('select atum.company_admin_command_policy_v12(%L,%L,%L,null,%L)',current_setting('s.owner'),'policy-update',current_setting('s.company'),
  jsonb_build_object('requestId',gen_random_uuid(),'expectedAuthorityGeneration',pg_temp.generation(),'policy',jsonb_build_object('channelCreation','members','publicChannelMembership','members','privateChannelMembership','members','companyInvitations','members'))),'policy 1.2 still updates');
select is((select company_direct_add_policy from atum_private.company_workspaces where principal=current_setting('s.company')::uuid),'members','policy 1.2 preserves the direct add setting');
select alike(pg_temp.err(format('select atum.company_admin_command_policy_v13(%L,%L,%L,null,%L)',current_setting('s.owner'),'policy-update',current_setting('s.company'),
  jsonb_build_object('requestId',gen_random_uuid(),'expectedAuthorityGeneration',pg_temp.generation(),'policy',jsonb_build_object('channelCreation','members','publicChannelMembership','members','privateChannelMembership','members','companyInvitations','members')))),'P0001/matrix_invalid/%','policy 1.3 requires directMemberAdd');
select pg_temp.policy(current_setting('s.owner'),'members','admins');

-- Roster capacity: a company-only answer, identical for real and unknown people.
do $$ begin for g in 1..4 loop perform pg_temp.person('filler'||g); end loop; end $$;
do $$ declare v_i integer; v_who text;
begin
  v_i:=0;
  while (select count(*) from atum_private.company_memberships where company=current_setting('s.company')::uuid and state in ('active','invited','revoking'))<100 loop
    v_i:=v_i+1;
    v_who:=atum.matrix_resolve_principal(current_setting('s.issuer'),'bulk'||v_i)->>'principal';
    insert into atum_private.company_memberships(company,member,role,state,invited_by,accepted_at,admission_epoch)
      values(current_setting('s.company')::uuid,v_who::uuid,'member','active',current_setting('s.owner')::uuid,clock_timestamp(),1);
  end loop;
end $$;
select is(atum.company_member_add_readiness_v112(current_setting('s.owner')::uuid,current_setting('s.company')::uuid)->>'rosterRemaining','0','readiness reports a full roster');
select is(pg_temp.add(current_setting('s.owner'),'@filler1:add.test'),'{"schemaVersion":12,"outcome":"roster_full","limit":100,"replayed":false}'::jsonb,'full roster refuses a real person');
select is(pg_temp.add(current_setting('s.owner'),'@filler1:add.test'),pg_temp.add(current_setting('s.owner'),'@ghost-nobody:add.test'),'privacy pair: a full roster answers alike for real and unknown people');
select is(pg_temp.add(current_setting('s.owner'),'@target:add.test')->>'outcome','already_member','a full roster still reports an existing member');
select set_config('s.rf',gen_random_uuid()::text,true);
select is(pg_temp.add(current_setting('s.owner'),'@filler2:add.test','member',current_setting('s.rf')::uuid)->>'outcome','roster_full','roster_full reserves its request');
update atum_private.company_memberships set state='removed' where company=current_setting('s.company')::uuid and member in (select principal from atum.principal_identities where issuer=current_setting('s.issuer') and subject like 'bulk%');
select is(pg_temp.add(current_setting('s.owner'),'@filler2:add.test','member',current_setting('s.rf')::uuid)->>'replayed','true','the retry after room appears replays the refusal');
select is(pg_temp.member_of((select principal::text from atum_private.human_matrix_users where matrix_user='@filler2:add.test')),'none','and adds nobody');

select set_config('s.stranger',pg_temp.person('stranger'),true);
-- Fresh-request budget: 120 new request IDs per actor per hour; replays are free; over budget is a uniform 429.
select set_config('s.bucket','member-add:'||current_setting('s.admin'),true);
insert into atum.rate_limits(bucket,window_start,count)
  values(current_setting('s.bucket'),to_timestamp(floor(extract(epoch from clock_timestamp())/3600)*3600),118)
  on conflict (bucket,window_start) do update set count=118;
select set_config('s.lim1',gen_random_uuid()::text,true);
select is(pg_temp.add(current_setting('s.admin'),'@ghost-lim:add.test','member',current_setting('s.lim1')::uuid)->>'outcome','unknown_user','the 119th fresh request is answered');
select is(pg_temp.add(current_setting('s.admin'),'@ghost-lim2:add.test')->>'outcome','unknown_user','the 120th fresh request is answered');
select is((select count from atum.rate_limits where bucket=current_setting('s.bucket') order by window_start desc limit 1),120,'two fresh requests were counted');
select set_config('s.lim_ghost',pg_temp.err(format('select pg_temp.add(%L,%L)',current_setting('s.admin'),'@ghost-lim3:add.test')),true);
select is(current_setting('s.lim_ghost'),'PT429/member_add_limited/','the 121st fresh request is a 429');
select is(pg_temp.err(format('select pg_temp.add(%L,%L)',current_setting('s.admin'),'@filler1:add.test')),current_setting('s.lim_ghost'),'privacy pair: over budget answers alike for a real and an unknown person');
select is(pg_temp.err(format('select pg_temp.add(%L,%L,%L)',current_setting('s.admin'),'@filler1:add.test','admin')),current_setting('s.lim_ghost'),'and before the role ceiling or the policy is consulted');
select is(pg_temp.err(format('select pg_temp.add_email(%L,%L)',current_setting('s.admin'),'e9')),current_setting('s.lim_ghost'),'the email target shares the budget');
select is((select count(*) from atum_private.company_admin_requests where actor=current_setting('s.admin')::uuid and input->'target'->>'memberMatrixUser' in ('@ghost-lim3:add.test','@filler1:add.test')),0::bigint,'an over-budget attempt writes no receipt');
select is((select count from atum.rate_limits where bucket=current_setting('s.bucket') order by window_start desc limit 1),120,'and is not counted');
select is(pg_temp.add(current_setting('s.admin'),'@ghost-lim:add.test','member',current_setting('s.lim1')::uuid)->>'replayed','true','replaying an existing request is free at the limit');
select alike(pg_temp.err(format('select pg_temp.add(%L,%L,%L,%L)',current_setting('s.admin'),'@filler1:add.test','member',current_setting('s.lim1'))),'PT409/invitation_changed_input/%','changed input under an existing request is still a conflict at the limit');
select alike(pg_temp.err(format('select pg_temp.add(%L,%L,%L,%L)',current_setting('s.owner'),'@ghost-lim:add.test','member',current_setting('s.lim1'))),'PT409/invitation_changed_input/%','as is another actor reusing it');
select is(pg_temp.add(current_setting('s.owner'),'@ghost-lim3:add.test')->>'outcome','unknown_user','the budget is per actor');
select alike(pg_temp.err(format('select pg_temp.add(%L,%L)',current_setting('s.stranger'),'@ghost-lim3:add.test')),'P0001/matrix_denied/%','a non-member is refused before the budget is touched');
delete from atum.rate_limits where bucket=current_setting('s.bucket');

-- Shape, authority and grants.
select alike(pg_temp.err(format('select pg_temp.add(%L,%L,%L)',current_setting('s.owner'),'@filler2:add.test','owner')),'P0001/matrix_invalid/%','role owner is invalid');
select alike(pg_temp.err(format('select pg_temp.add(%L,%L)',current_setting('s.owner'),'not a matrix id')),'P0001/matrix_invalid/%','malformed Matrix ID is invalid');
select alike(pg_temp.err(format('select atum.company_member_add_v112(%L,%L,%L)',current_setting('s.owner'),current_setting('s.company'),
  jsonb_build_object('requestId',gen_random_uuid(),'target',jsonb_build_object('kind','matrixUser','memberMatrixUser','@filler2:add.test'),'role','member','principal',gen_random_uuid()))),'P0001/matrix_invalid/%','a principal is never accepted');
select alike(pg_temp.err(format('select atum.company_member_add_v112(%L,%L,%L)',current_setting('s.owner'),current_setting('s.company'),
  jsonb_build_object('requestId',gen_random_uuid(),'target',jsonb_build_object('kind','email','memberMatrixUser','@filler2:add.test'),'role','member'))),'P0001/matrix_invalid/%','a Matrix function refuses an email-shaped target');
select alike(pg_temp.err(format('select pg_temp.add_email(%L,%L,gen_random_uuid(),%L)',current_setting('s.owner'),'f1','admin')),'P0001/matrix_invalid/%','an email target can only carry the member role');
select alike(pg_temp.err(format('select pg_temp.add(%L,%L)',current_setting('s.stranger'),'@filler2:add.test')),'P0001/matrix_denied/%','a non-member cannot add');
select alike(pg_temp.err(format('select pg_temp.add(%L,%L,%L,%L)',current_setting('s.stranger'),'@filler2:add.test','member',current_setting('s.req'))),'PT409/invitation_changed_input/%','a stranger cannot read or reuse a receipt');
select is(has_function_privilege('anon','atum.company_member_add_v112(uuid,uuid,jsonb)','execute'),false,'anon cannot execute add');
select is(has_function_privilege('authenticated','atum.company_member_add_v112(uuid,uuid,jsonb)','execute'),false,'authenticated cannot execute add');
select is(has_function_privilege('service_role','atum.company_member_add_v112(uuid,uuid,jsonb)','execute'),true,'service role executes add');
select is(has_function_privilege('authenticated','atum.company_member_add_readiness_v112(uuid,uuid)','execute'),false,'authenticated cannot execute readiness');
select is(has_function_privilege('service_role','atum.company_admin_command_policy_v13(uuid,text,uuid,uuid,jsonb)','execute'),true,'service role executes policy 1.3');
select is(has_function_privilege('service_role','atum_private.company_can_direct_add(uuid,uuid)','execute'),false,'the policy helper is private');
select * from finish();
rollback;
