-- 0389: company-workspace/1.10 invitation by Matrix user ID, resolved through 0177.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
create role team_space_0389_public_probe nologin;

create function pg_temp.err(p_sql text) returns text language plpgsql as $$
begin execute p_sql; return 'no error'; exception when others then return sqlstate||'/'||sqlerrm||'/'; end $$;
create function pg_temp.wire(p_actor text,p_wire text,p_op text,p_subject text,p_input jsonb) returns jsonb
language sql as $$ select atum.company_admin_command_wire(p_actor::uuid,p_wire,p_op,current_setting('s.company')::uuid,
  p_subject::uuid,p_input) $$;
create function pg_temp.mx(p_n int) returns text language sql as $$
  select '@user-'||lpad(p_n::text,32,'0')||':atumplatform.com' $$;

-- Seeded people: an owner, an admin, a plain member, a person with a handle, a person
-- with no handle (the case 1.3 cannot express) and a person under another issuer.
select set_config('s.issuer','https://principal-invite.test/'||gen_random_uuid(),true);
select set_config('s.other_issuer','https://other-issuer.test/'||gen_random_uuid(),true);
select set_config('s.owner',atum.matrix_resolve_principal(current_setting('s.issuer'),'01J00000000000000000000001')->>'principal',true);
select set_config('s.admin',atum.matrix_resolve_principal(current_setting('s.issuer'),'01J00000000000000000000002')->>'principal',true);
select set_config('s.member',atum.matrix_resolve_principal(current_setting('s.issuer'),'01J00000000000000000000003')->>'principal',true);
select set_config('s.handled',atum.matrix_resolve_principal(current_setting('s.issuer'),'01J00000000000000000000004')->>'principal',true);
select set_config('s.bare',atum.matrix_resolve_principal(current_setting('s.issuer'),'01J00000000000000000000005')->>'principal',true);
select set_config('s.foreign',atum.matrix_resolve_principal(current_setting('s.other_issuer'),'01J00000000000000000000006')->>'principal',true);
insert into atum_private.aliases(handle,state,principal,generation,policy_version) values
  ('p389_admin','assigned',current_setting('s.admin')::uuid,1,1),
  ('p389_member','assigned',current_setting('s.member')::uuid,1,1),
  ('p389_handled','assigned',current_setting('s.handled')::uuid,1,1);
select atum.matrix_human_user_record(current_setting('s.handled')::uuid,current_setting('s.issuer'),
  '01J00000000000000000000004',pg_temp.mx(4));
select atum.matrix_human_user_record(current_setting('s.bare')::uuid,current_setting('s.issuer'),
  '01J00000000000000000000005',pg_temp.mx(5));
select atum.matrix_human_user_record(current_setting('s.foreign')::uuid,current_setting('s.other_issuer'),
  '01J00000000000000000000006',pg_temp.mx(6));
insert into atum_private.company_creation_allowlist(principal,note) values(current_setting('s.owner')::uuid,'0389 pgTAP');
select set_config('s.company',(atum.company_workspace_command_v11(current_setting('s.owner')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Principal Team'))#>>'{company,id}'),true);
-- Admin and plain member join through the unchanged 1.3 handle path.
select set_config('s.inv_admin',(atum.company_admin_command(current_setting('s.owner')::uuid,'invitation-create',
  current_setting('s.company')::uuid,null,jsonb_build_object('requestId',gen_random_uuid(),
  'memberHandle','p389_admin','role','admin'))#>>'{invitation,id}'),true);
select atum.company_admin_command(current_setting('s.admin')::uuid,'invitation-accept',current_setting('s.company')::uuid,
  current_setting('s.inv_admin')::uuid,jsonb_build_object('requestId',gen_random_uuid(),'action','accept'));
select set_config('s.inv_member',(pg_temp.wire(current_setting('s.owner'),'1.3','invitation-create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'memberHandle','@P389_Member','role','member'))#>>'{invitation,id}'),true);
select atum.company_admin_command(current_setting('s.member')::uuid,'invitation-accept',current_setting('s.company')::uuid,
  current_setting('s.inv_member')::uuid,jsonb_build_object('requestId',gen_random_uuid(),'action','accept'));

-- Surface and privileges.
with expected(signature,service_execute) as (values
  ('atum.company_admin_command_wire(uuid,text,text,uuid,uuid,jsonb)',true),
  ('atum.company_admin_command(uuid,text,uuid,uuid,jsonb)',true),
  ('atum.company_workspace_list_v18(uuid,text,uuid,uuid,integer,timestamptz,uuid,integer)',true),
  ('atum.company_admin_command_pre_0389(uuid,text,uuid,uuid,jsonb)',false),
  ('atum.company_workspace_list_v18_pre_0389(uuid,text,uuid,uuid,integer,timestamptz,uuid,integer)',false),
  ('atum_private.company_resolve_matrix_user(uuid,text)',false),
  ('atum_private.company_invitation_create_matrix_user(uuid,uuid,jsonb)',false),
  ('atum_private.company_admin_result_v110(jsonb)',false),
  ('atum.company_workspace_command_v11(uuid,text,uuid,jsonb)',true),
  ('atum.company_workspace_command_v11_pre_0389(uuid,text,uuid,jsonb)',false)
), roles(role_name,role_label) as (values
  ('anon','anon'),('authenticated','authenticated'),('team_space_0389_public_probe','PUBLIC'),('service_role','service_role'))
select is(has_function_privilege(role_name,signature,'EXECUTE'),
  case when role_name='service_role' then service_execute else false end,
  signature||' EXECUTE for '||role_label) from expected cross join roles;
select is(pg_temp.err(format('select atum.company_admin_command_wire(%L,%L,%L,%L,null,%L)',current_setting('s.owner'),
  '1.10','read',current_setting('s.company'),'{}')),'no error','owner reads the 1.10 snapshot');
select is((select count(*) from atum_private.company_memberships where company=current_setting('s.company')::uuid
  and state='active')::int,3,'seed: owner, admin and member are active');

-- Default members policy permits invitations through the existing Matrix resolver.
savepoint member_invitation_probe;
select is(pg_temp.err(format('select pg_temp.wire(%L,%L,%L,null,%L)',current_setting('s.member'),'1.10','invitation-create',
  jsonb_build_object('requestId',gen_random_uuid(),'memberMatrixUser',pg_temp.mx(5),'role','member'))),
  'no error','plain member invites a real person under members policy');
select is(pg_temp.err(format('select pg_temp.wire(%L,%L,%L,null,%L)',current_setting('s.member'),'1.10','invitation-create',
  jsonb_build_object('requestId',gen_random_uuid(),'memberMatrixUser',pg_temp.mx(99),'role','member'))),
  'P0001/invitation_unavailable/','member invitation uses the existing unknown-identity refusal');
rollback to savepoint member_invitation_probe;
update atum_private.company_workspaces set company_invitation_policy='admins'
  where principal=current_setting('s.company')::uuid;
-- Admin restriction refuses before identity lookup.
select is(pg_temp.err(format('select pg_temp.wire(%L,%L,%L,null,%L)',current_setting('s.member'),'1.10','invitation-create',
  jsonb_build_object('requestId',gen_random_uuid(),'memberMatrixUser',pg_temp.mx(5),'role','member'))),
  'P0001/matrix_denied/','admin-restricted member cannot invite a real person');
select is(pg_temp.err(format('select pg_temp.wire(%L,%L,%L,null,%L)',current_setting('s.member'),'1.10','invitation-create',
  jsonb_build_object('requestId',gen_random_uuid(),'memberMatrixUser',pg_temp.mx(99),'role','member'))),
  'P0001/matrix_denied/','admin-restricted member gets the same refusal for an unknown Matrix ID');
update atum_private.company_workspaces set company_invitation_policy='members'
  where principal=current_setting('s.company')::uuid;
select is(pg_temp.err(format('select pg_temp.wire(%L,%L,%L,null,%L)',current_setting('s.admin'),'1.10','invitation-create',
  jsonb_build_object('requestId',gen_random_uuid(),'memberMatrixUser',pg_temp.mx(5),'role','admin'))),
  'P0001/matrix_denied/','only the owner may invite an admin');

-- Input closure.
select is(pg_temp.err(format('select pg_temp.wire(%L,%L,%L,null,%L)',current_setting('s.owner'),'1.10','invitation-create',v)),
  'P0001/matrix_invalid/',label) from (values
  (jsonb_build_object('requestId',gen_random_uuid(),'memberMatrixUser','not-a-matrix-id','role','member'),'malformed Matrix ID'),
  (jsonb_build_object('requestId',gen_random_uuid(),'memberMatrixUser',upper(pg_temp.mx(5)),'role','member'),'uppercase localpart'),
  (jsonb_build_object('requestId',gen_random_uuid(),'memberMatrixUser',pg_temp.mx(5),'role','owner'),'owner role'),
  (jsonb_build_object('requestId',gen_random_uuid(),'memberMatrixUser',pg_temp.mx(5),'role','member','memberHandle','x'),'extra key'),
  (jsonb_build_object('requestId',gen_random_uuid(),'memberHandle','p389_handled','role','member'),'1.10 create takes a Matrix ID'),
  (jsonb_build_object('requestId',gen_random_uuid(),'memberMatrixUser',pg_temp.mx(5),'role','member','principal',
    current_setting('s.bare')),'a principal is never input'),
  (jsonb_build_object('requestId','nope','memberMatrixUser',pg_temp.mx(5),'role','member'),'request id')) t(v,label);
select is(pg_temp.err(format('select pg_temp.wire(%L,%L,%L,null,%L)',current_setting('s.owner'),'1.3','invitation-create',
  jsonb_build_object('requestId',gen_random_uuid(),'memberMatrixUser',pg_temp.mx(5),'role','member'))),
  'P0001/matrix_invalid/','1.3 never accepts a Matrix ID');
select is(pg_temp.err(format('select pg_temp.wire(%L,%L,%L,null,%L)',current_setting('s.owner'),'1.10','role-change','{}')),
  'P0001/matrix_invalid/','1.10 reselects only the invitation family');

-- Server-side resolution: unknown, foreign-issuer and unrecorded people refuse alike.
select is(pg_temp.err(format('select pg_temp.wire(%L,%L,%L,null,%L)',current_setting('s.owner'),'1.10','invitation-create',
  jsonb_build_object('requestId',gen_random_uuid(),'memberMatrixUser',m,'role','member'))),
  'P0001/invitation_unavailable/',label) from (values
  (pg_temp.mx(99),'unrecorded Matrix ID'),(pg_temp.mx(6),'person under another issuer')) t(m,label);

-- Only an active human resolves: an agent and a suspended person with recorded Matrix IDs refuse alike.
select set_config('s.bot',atum.matrix_resolve_principal(current_setting('s.issuer'),'01J00000000000000000000008')->>'principal',true);
select set_config('s.suspended',atum.matrix_resolve_principal(current_setting('s.issuer'),'01J00000000000000000000009')->>'principal',true);
select atum.matrix_human_user_record(current_setting('s.bot')::uuid,current_setting('s.issuer'),
  '01J00000000000000000000008',pg_temp.mx(8));
select atum.matrix_human_user_record(current_setting('s.suspended')::uuid,current_setting('s.issuer'),
  '01J00000000000000000000009',pg_temp.mx(9));
update atum.principals set kind='agent' where id=current_setting('s.bot')::uuid;
update atum.principals set state='suspended' where id=current_setting('s.suspended')::uuid;
select ok((select count(*) from atum_private.human_matrix_users where principal in
  (current_setting('s.bot')::uuid,current_setting('s.suspended')::uuid))=2,
  'seed: the agent and the suspended person both carry a recorded Matrix ID');
select is(atum_private.company_resolve_matrix_user(current_setting('s.company')::uuid,pg_temp.mx(n)),null,label)
  from (values (8,'an agent principal never resolves'),(9,'a suspended person never resolves'),
    (6,'a foreign-issuer person never resolves')) t(n,label);
select is(pg_temp.err(format('select pg_temp.wire(%L,%L,%L,null,%L)',current_setting('s.owner'),'1.10','invitation-create',
  jsonb_build_object('requestId',gen_random_uuid(),'memberMatrixUser',pg_temp.mx(n),'role','member'))),
  'P0001/invitation_unavailable/',label) from (values (8,'an agent cannot be invited by Matrix ID'),
    (9,'a suspended person cannot be invited by Matrix ID')) t(n,label);
select is((select count(*) from atum_private.company_invitation_attempts where company=current_setting('s.company')::uuid
  and target in (current_setting('s.bot')::uuid,current_setting('s.suspended')::uuid))::int,0,
  'no attempt exists for the agent or the suspended person');

-- The handle-less person is invited by Matrix ID alone.
select set_config('s.g0',(select generation::text from atum_private.company_workspaces
  where principal=current_setting('s.company')::uuid),true);
select set_config('s.bare_req',gen_random_uuid()::text,true);
select set_config('s.bare_result',pg_temp.wire(current_setting('s.owner'),'1.10','invitation-create',null,
  jsonb_build_object('requestId',current_setting('s.bare_req')::uuid,'memberMatrixUser',pg_temp.mx(5),'role','member'))::text,true);
select set_config('s.bare_inv',current_setting('s.bare_result')::jsonb#>>'{invitation,id}',true);
select is(current_setting('s.bare_result')::jsonb->>'schemaVersion','11','1.10 create answers schemaVersion 11');
select ok(current_setting('s.bare_result')::jsonb->'invitation' ? 'targetHandle','1.10 always carries targetHandle');
select is(current_setting('s.bare_result')::jsonb#>'{invitation,targetHandle}','null'::jsonb,'a handle-less person projects null');
select is(current_setting('s.bare_result')::jsonb#>>'{invitation,state}','pending','the invitation is pending');
select is(current_setting('s.bare_result')::jsonb->>'replayed','false','first create is not a replay');
select is((select target::text from atum_private.company_invitation_attempts where id=current_setting('s.bare_inv')::uuid),
  current_setting('s.bare'),'the server resolved the Matrix ID to the 0177 person');
select is((select state from atum_private.company_memberships where company=current_setting('s.company')::uuid
  and member=current_setting('s.bare')::uuid),'invited','the person holds an invited membership');
select is((select generation::text from atum_private.company_workspaces where principal=current_setting('s.company')::uuid),
  current_setting('s.g0'),'create does not advance authority generation');
select is((select count(*) from atum_private.company_admin_audit where company=current_setting('s.company')::uuid
  and request=current_setting('s.bare_req')::uuid and event='invitation')::int,1,'create is audited once');
select ok(not (current_setting('s.bare_result')::jsonb::text ~ 'matrixUser|memberMatrixUser|principal|@user-'),
  'the response names no Matrix ID or principal');

select is(pg_temp.wire(current_setting('s.owner'),'1.10','invitation-create',null,
  jsonb_build_object('requestId',current_setting('s.bare_req')::uuid,'memberMatrixUser',pg_temp.mx(5),'role','member'))-'replayed',
  current_setting('s.bare_result')::jsonb-'replayed','exact replay returns the stored invitation');
select is(pg_temp.wire(current_setting('s.owner'),'1.10','invitation-create',null,
  jsonb_build_object('requestId',current_setting('s.bare_req')::uuid,'memberMatrixUser',pg_temp.mx(5),'role','member'))->>'replayed',
  'true','replay is marked');
select is(pg_temp.err(format('select pg_temp.wire(%L,%L,%L,null,%L)',current_setting('s.owner'),'1.10','invitation-create',
  jsonb_build_object('requestId',current_setting('s.bare_req')::uuid,'memberMatrixUser',pg_temp.mx(4),'role','member'))),
  'PT409/invitation_changed_input/','a reused request id with another person conflicts');
select is(pg_temp.err(format('select pg_temp.wire(%L,%L,%L,null,%L)',current_setting('s.admin'),'1.10','invitation-create',
  jsonb_build_object('requestId',current_setting('s.bare_req')::uuid,'memberMatrixUser',pg_temp.mx(5),'role','member'))),
  'PT409/invitation_changed_input/','another actor cannot reuse the request id');
select is(pg_temp.err(format('select pg_temp.wire(%L,%L,%L,null,%L)',current_setting('s.admin'),'1.10','invitation-create',
  jsonb_build_object('requestId',gen_random_uuid(),'memberMatrixUser',pg_temp.mx(5),'role','member'))),
  'P0001/invitation_unavailable/','a pending person cannot be invited twice');
select is((select count(*) from atum_private.company_invitation_attempts where company=current_setting('s.company')::uuid
  and target=current_setting('s.bare')::uuid)::int,1,'still exactly one attempt for the person');

-- A person with a handle, invited by Matrix ID by an admin, keeps the handle as display text.
select set_config('s.handled_result',pg_temp.wire(current_setting('s.admin'),'1.10','invitation-create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'memberMatrixUser',pg_temp.mx(4),'role','member'))::text,true);
select is(current_setting('s.handled_result')::jsonb#>>'{invitation,targetHandle}','p389_handled',
  'a handled person projects their handle');

-- Frozen readers never see the handle-less invitation; 1.10 sees both.
select ok(not exists(select 1 from jsonb_array_elements(atum.company_admin_command(current_setting('s.owner')::uuid,'read',
  current_setting('s.company')::uuid,null,'{}')->'invitations') i where i->>'id'=current_setting('s.bare_inv')),
  '1.3 snapshot omits the handle-less invitation');
select ok((select bool_and(i ? 'targetHandle') from jsonb_array_elements(atum.company_admin_command(current_setting('s.owner')::uuid,
  'read',current_setting('s.company')::uuid,null,'{}')->'invitations') i),'every 1.3 invitation names a handle');
select ok(exists(select 1 from jsonb_array_elements(atum.company_admin_command(current_setting('s.owner')::uuid,'read',
  current_setting('s.company')::uuid,null,'{}')->'invitations') i where i->>'targetHandle'='p389_handled'),
  '1.3 snapshot still lists the handled invitation');
select is((select count(*) from jsonb_array_elements(atum.company_workspace_list_v18(current_setting('s.owner')::uuid,
  'invitations',current_setting('s.company')::uuid,null,null,null,null,100)->'items') i
  where i->>'id'=current_setting('s.bare_inv'))::int,0,'1.8 invitation page omits the handle-less invitation');
select ok((select bool_and(i ? 'targetHandle') from jsonb_array_elements(atum.company_workspace_list_v18(
  current_setting('s.owner')::uuid,'invitations',current_setting('s.company')::uuid,null,null,null,null,100)->'items') i),
  'every 1.8 invitation names a handle');
select is(atum.company_workspace_list_v18(current_setting('s.owner')::uuid,'members',current_setting('s.company')::uuid,
  null,null,null,null,100),atum.company_workspace_list_v18_pre_0389(current_setting('s.owner')::uuid,'members',
  current_setting('s.company')::uuid,null,null,null,null,100),'other 1.8 collections are unchanged');
select set_config('s.read110',pg_temp.wire(current_setting('s.owner'),'1.10','read',null,'{}')::text,true);
select is(current_setting('s.read110')::jsonb->>'schemaVersion','11','1.10 snapshot is schemaVersion 11');
select is((select i->'targetHandle' from jsonb_array_elements(current_setting('s.read110')::jsonb->'invitations') i
  where i->>'id'=current_setting('s.bare_inv')),'null'::jsonb,'1.10 snapshot lists the handle-less invitation');
select ok((select bool_and(i ? 'targetHandle') from jsonb_array_elements(current_setting('s.read110')::jsonb->'invitations') i),
  'every 1.10 invitation carries the targetHandle key');
select is(current_setting('s.read110')::jsonb->'members',atum.company_admin_command(current_setting('s.owner')::uuid,'read',
  current_setting('s.company')::uuid,null,'{}')->'members','1.10 members equal 1.3 members');

-- 1.3 refuses to mutate what it cannot answer; nothing changes.
select is(pg_temp.err(format('select pg_temp.wire(%L,%L,%L,%L,%L)',current_setting('s.owner'),'1.3','invitation-cancel',
  current_setting('s.bare_inv'),jsonb_build_object('requestId',gen_random_uuid(),'action','cancel'))),
  'P0001/invitation_unavailable/','1.3 cancel refuses a handle-less invitation');
select is(pg_temp.err(format('select pg_temp.wire(%L,%L,%L,%L,%L)',current_setting('s.bare'),'1.3','invitation-accept',
  current_setting('s.bare_inv'),jsonb_build_object('requestId',gen_random_uuid(),'action','accept'))),
  'P0001/invitation_unavailable/','1.3 accept refuses a handle-less invitation');
-- The refusal lives in the 1.3 command itself, so any 1.3-shaped caller (an old Shell
-- during deploy skew, a future caller) is refused before any change.
select is(pg_temp.err(format('select atum.company_admin_command(%L,%L,%L,%L,%L)',current_setting(r.actor),r.op,
  current_setting('s.company'),current_setting('s.bare_inv'),r.input)),'P0001/invitation_unavailable/',r.label)
  from (values
    ('s.owner','invitation-cancel',jsonb_build_object('requestId',gen_random_uuid(),'action','cancel'),'direct 1.3 cancel refuses'),
    ('s.owner','invitation-resend',jsonb_build_object('requestId',gen_random_uuid()),'direct 1.3 resend refuses'),
    ('s.bare','invitation-accept',jsonb_build_object('requestId',gen_random_uuid(),'action','accept'),'direct 1.3 accept refuses'),
    ('s.bare','invitation-decline',jsonb_build_object('requestId',gen_random_uuid(),'action','decline'),'direct 1.3 decline refuses')
  ) r(actor,op,input,label);
select is((select state from atum_private.company_invitation_attempts where id=current_setting('s.bare_inv')::uuid),
  'pending','refused 1.3 mutations leave the invitation pending');
select is((select state from atum_private.company_memberships where company=current_setting('s.company')::uuid
  and member=current_setting('s.bare')::uuid),'invited','refused 1.3 mutations leave the membership invited');
select is((select count(*) from atum_private.company_admin_requests where subject=current_setting('s.bare_inv')::uuid)::int,0,
  'refused 1.3 mutations store no request receipt');
select is((select count(*) from atum_private.company_admin_audit where company=current_setting('s.company')::uuid
  and subject=current_setting('s.bare')::uuid and event='invitation')::int,1,'refused 1.3 mutations write no audit row');

-- 1.10 resend and accept work end to end for the handle-less person.
select set_config('s.resend',pg_temp.wire(current_setting('s.owner'),'1.10','invitation-resend',current_setting('s.bare_inv'),
  jsonb_build_object('requestId',gen_random_uuid()))::text,true);
select is(current_setting('s.resend')::jsonb->>'schemaVersion','11','1.10 resend is schemaVersion 11');
select is(current_setting('s.resend')::jsonb#>>'{superseded,state}','superseded','resend supersedes the attempt');
select is(current_setting('s.resend')::jsonb#>'{replacement,targetHandle}','null'::jsonb,'the replacement stays handle-less');
select set_config('s.bare_inv2',current_setting('s.resend')::jsonb#>>'{replacement,id}',true);
select is(pg_temp.err(format('select pg_temp.wire(%L,%L,%L,%L,%L)',current_setting('s.member'),'1.10','invitation-accept',
  current_setting('s.bare_inv2'),jsonb_build_object('requestId',gen_random_uuid(),'action','accept'))),
  'P0001/invitation_unavailable/','only the invited person can accept');
select set_config('s.accept',pg_temp.wire(current_setting('s.bare'),'1.10','invitation-accept',current_setting('s.bare_inv2'),
  jsonb_build_object('requestId',gen_random_uuid(),'action','accept'))::text,true);
select is(current_setting('s.accept')::jsonb#>>'{invitation,state}','accepted','the person accepts on 1.10');
select is(current_setting('s.accept')::jsonb->>'schemaVersion','11','1.10 accept is schemaVersion 11');
select is((select state from atum_private.company_memberships where company=current_setting('s.company')::uuid
  and member=current_setting('s.bare')::uuid),'active','the handle-less person is now an active member');
select is((select count(*) from jsonb_array_elements(atum.company_admin_command(current_setting('s.owner')::uuid,'read',
  current_setting('s.company')::uuid,null,'{}')->'members') m where m->>'state'='active')::int,4,
  'the 1.3 member list counts the new member');

-- The 1.1 accept path (old desktops) still admits a handle-less person.
select set_config('s.bare2',atum.matrix_resolve_principal(current_setting('s.issuer'),'01J00000000000000000000007')->>'principal',true);
select atum.matrix_human_user_record(current_setting('s.bare2')::uuid,current_setting('s.issuer'),
  '01J00000000000000000000007',pg_temp.mx(7));
select set_config('s.bare2_inv',pg_temp.wire(current_setting('s.owner'),'1.10','invitation-create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'memberMatrixUser',pg_temp.mx(7),'role','member'))#>>'{invitation,id}',true);
select is(pg_temp.err(format('select atum.company_workspace_command_v11(%L,%L,%L,%L)',current_setting('s.bare2'),'accept',
  current_setting('s.company'),jsonb_build_object('requestId',gen_random_uuid(),'invitationId',current_setting('s.bare2_inv')))),
  'no error','1.1 accept admits a handle-less invitee');
select is((select state from atum_private.company_memberships where company=current_setting('s.company')::uuid
  and member=current_setting('s.bare2')::uuid),'active','1.1 accept activates the membership');

-- The predecessor handle path is unchanged through both entries.
select is(pg_temp.wire(current_setting('s.owner'),'1.3','read',null,'{}'),atum.company_admin_command(
  current_setting('s.owner')::uuid,'read',current_setting('s.company')::uuid,null,'{}'),'1.3 wire read equals the 1.3 command');
select is(atum.company_admin_command(current_setting('s.owner')::uuid,'read',current_setting('s.company')::uuid,null,'{}')
  ->>'schemaVersion','4','1.3 read stays schemaVersion 4');

select * from finish();
rollback;
