-- 0248: atum.company-workspace/1.1 platform authority. v1 stays byte-identical; the 1.1 wire
-- never carries a principal; memberRef is stored and stable; handle invites are admin-first,
-- budgeted and uniformly refused; one revocation core serves leave, remove and deletion.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

create function pg_temp.err(p_sql text) returns text language plpgsql as $$
begin execute p_sql; return 'no error';
exception when others then return sqlstate||'/'||sqlerrm||'/'; end $$;

-- ── Fixture ───────────────────────────────────────────────────────────────────────────
select set_config('s.issuer','https://company-v11.test/'||gen_random_uuid(),true);
select set_config('s.other_issuer','https://company-v11-other.test/'||gen_random_uuid(),true);
select set_config('s.owner',atum.matrix_resolve_principal(current_setting('s.issuer'),'owner')->>'principal',true);
select set_config('s.admin2',atum.matrix_resolve_principal(current_setting('s.issuer'),'admin2')->>'principal',true);
select set_config('s.admin3',atum.matrix_resolve_principal(current_setting('s.issuer'),'admin3')->>'principal',true);
select set_config('s.lan',atum.matrix_resolve_principal(current_setting('s.issuer'),'lan')->>'principal',true);
select set_config('s.bao',atum.matrix_resolve_principal(current_setting('s.issuer'),'bao')->>'principal',true);
select set_config('s.chi',atum.matrix_resolve_principal(current_setting('s.issuer'),'chi')->>'principal',true);
select set_config('s.member',atum.matrix_resolve_principal(current_setting('s.issuer'),'member')->>'principal',true);
select set_config('s.foreigner',atum.matrix_resolve_principal(current_setting('s.other_issuer'),'foreigner')->>'principal',true);
select set_config('s.other',atum.matrix_resolve_principal(current_setting('s.issuer'),'other')->>'principal',true);
select set_config('s.agent',atum.matrix_assign_agent(current_setting('s.owner')::uuid,
  current_setting('s.issuer'),'MOONAGENT','@moon-agent:company-v11.test')::text,true);
insert into atum_private.aliases(handle,state,principal,generation,policy_version) values
  ('lan_nguyen','assigned',current_setting('s.lan')::uuid,1,1),
  ('bao_tran','assigned',current_setting('s.bao')::uuid,1,1),
  ('chi_nguyen','assigned',current_setting('s.chi')::uuid,1,1),
  ('workspace_helper_bot','assigned',current_setting('s.agent')::uuid,1,1),
  ('foreigner','assigned',current_setting('s.foreigner')::uuid,1,1);
insert into atum_private.company_creation_allowlist(principal,note)
  values(current_setting('s.owner')::uuid,'pilot owner');

-- ── Shape and privileges ─────────────────────────────────────────────────────────────
select has_function('atum','company_workspace_command_v11',array['uuid','text','uuid','jsonb'],'the 1.1 command exists');
select has_function('atum','company_member_revoke',array['text','uuid','uuid','uuid','uuid','jsonb'],'the revocation core exists');
select ok(has_function_privilege('service_role','atum.company_workspace_command_v11(uuid,text,uuid,jsonb)','EXECUTE')
  and has_function_privilege('service_role','atum.company_member_revoke(text,uuid,uuid,uuid,uuid,jsonb)','EXECUTE'),
  'service_role executes both entry points');
select ok(not exists(select 1 from unnest(array['atum.company_workspace_command_v11(uuid,text,uuid,jsonb)',
    'atum.company_member_revoke(text,uuid,uuid,uuid,uuid,jsonb)']) f
  cross join unnest(array['public','anon','authenticated']) r
  where has_function_privilege(r,f::regprocedure,'EXECUTE')),
  'public, anon and authenticated execute neither');
select ok((select bool_and(prosecdef and proconfig='{"search_path=pg_catalog, pg_temp"}')
  from pg_proc where oid in ('atum.company_workspace_command_v11(uuid,text,uuid,jsonb)'::regprocedure,
    'atum.company_member_revoke(text,uuid,uuid,uuid,uuid,jsonb)'::regprocedure)),
  'both are security definer with the pinned search path');
select ok(not has_function_privilege('service_role',
  'atum.company_workspace_command_v2(uuid,text,uuid,jsonb)','EXECUTE'),
  'the 0196 wrapper body is not an independent capability');
select ok((select bool_and(relrowsecurity) from pg_class
  where oid in ('atum_private.company_member_refs'::regclass,'atum_private.company_invite_failures'::regclass,
    'atum_private.company_creation_allowlist'::regclass,'atum_private.company_invite_bindings'::regclass,
    'atum_private.company_revocations'::regclass)),
  'new tables have RLS');
select ok(not exists(select 1 from unnest(array['atum_private.company_member_refs',
  'atum_private.company_invite_failures','atum_private.company_creation_allowlist',
  'atum_private.company_invite_bindings','atum_private.company_revocations']) t
  cross join unnest(array['anon','authenticated','service_role']) r
  where has_table_privilege(r,t,'SELECT') or has_table_privilege(r,t,'INSERT')),
  'no client or service role reads the private tables directly');

-- ── v1 golden: the same key sets, no 1.1 field, and the default channel seeded ────────
select set_config('s.v1_req',gen_random_uuid()::text,true);
select set_config('s.v1create',atum.company_workspace_command(current_setting('s.owner')::uuid,'create',null,
  jsonb_build_object('requestId',current_setting('s.v1_req')::uuid,'displayName','Golden v1'))::text,true);
select set_config('s.v1company',(current_setting('s.v1create')::jsonb#>>'{company,id}'),true);
select is((select array_agg(k order by k) from jsonb_object_keys(current_setting('s.v1create')::jsonb) k),
  array['company','members','projects','schemaVersion'],'v1 create result has exactly the shipped keys');
select is((select array_agg(k order by k) from jsonb_object_keys(
  current_setting('s.v1create')::jsonb->'company') k),
  array['authorityGeneration','displayName','id','role'],'v1 company projection is unchanged');
select is((select array_agg(k order by k) from jsonb_object_keys(
  current_setting('s.v1create')::jsonb->'members'->0) k),
  array['principal','role','state'],'v1 member projection is unchanged');
select is(current_setting('s.v1create')::jsonb->>'schemaVersion','1','v1 stays schemaVersion 1');
select is(current_setting('s.v1create')::jsonb
  #- '{company,id}' #- '{company,authorityGeneration}' #- '{members,0,principal}',
  jsonb_build_object('schemaVersion',1,
    'company',jsonb_build_object('displayName','Golden v1','role','admin'),
    'members',jsonb_build_array(jsonb_build_object('role','admin','state','active')),
    'projects','[]'::jsonb),
  'v1 create is byte-identical to the recorded golden (only volatile id, generation and principal normalized)');
select is((select count(*)::text from atum_private.company_channels
  where company=current_setting('s.v1company')::uuid and system_key='default' and display_name='general' and state='provisioning'),
  '1','v1 create seeds the ordinary channel named general');
select is(atum.company_workspace_command(current_setting('s.owner')::uuid,'create',null,
  jsonb_build_object('requestId',current_setting('s.v1_req')::uuid,'displayName','Golden v1'))#>>'{company,id}',
  current_setting('s.v1company'),'the v1 create replay answers the same company');
select is((select count(*)::text from atum_private.company_channels
  where company=current_setting('s.v1company')::uuid and system_key='default'),
  '1','a replayed create cannot seed a second default channel');
select is((select array_agg(k order by k) from jsonb_object_keys(atum.company_workspace_command(
  current_setting('s.owner')::uuid,'list',null,'{}')) k),
  array['companies','invitations','schemaVersion'],'v1 list keeps exactly its shipped keys');
select set_config('s.v1_inv',atum.company_workspace_command(current_setting('s.owner')::uuid,'invite',
  current_setting('s.v1company')::uuid,jsonb_build_object('requestId',gen_random_uuid(),
  'memberPrincipal',current_setting('s.chi'),'role','member'))::text,true);
select is((select array_agg(k order by k) from jsonb_object_keys(current_setting('s.v1_inv')::jsonb) k),
  array['company','members','projects','schemaVersion'],'v1 invite keeps the shipped snapshot keys');
select set_config('s.v1_removal',atum.company_workspace_command(current_setting('s.owner')::uuid,'remove-member',
  current_setting('s.v1company')::uuid,jsonb_build_object('requestId',gen_random_uuid(),
  'memberPrincipal',current_setting('s.chi')))::text,true);
select is((select array_agg(k order by k) from jsonb_object_keys(current_setting('s.v1_removal')::jsonb) k),
  array['authorityGeneration','companyId','memberPrincipal','schemaVersion','state'],
  'v1 removal keeps exactly its shipped keys');
select is(current_setting('s.v1_removal')::jsonb->>'state','revoking','v1 removal is still a revoking acknowledgement');

-- ── Pilot admission ───────────────────────────────────────────────────────────────────
-- 0307 opens creation to every active human; this suite runs on both sides of it, so the pilot gate is asserted only
-- while it exists (0307's own suite pins the open gate: marker comment on company_admitted).
select set_config('s.open',(coalesce(obj_description('atum_private.company_admitted(uuid)'::regprocedure,'pg_proc'),'') like '0307:%')::text,true);
select is(case when current_setting('s.open')::boolean then 'open' else pg_temp.err(format(
  'select atum.company_workspace_command_v11(%L,%L,null,%L)',current_setting('s.member'),
  'create',jsonb_build_object('requestId',gen_random_uuid(),'displayName','Closed'))) end,
  case when current_setting('s.open')::boolean then 'open' else '42501/company_creation_closed/' end,
  'a person outside the pilot is refused while the pilot gate exists');
select is(atum_private.company_admitted(current_setting('s.member')::uuid),current_setting('s.open')::boolean,
  'a person outside the allowlist is admitted exactly when creation is open');
select set_config('s.create_req',gen_random_uuid()::text,true);
select set_config('s.company',(atum.company_workspace_command_v11(current_setting('s.owner')::uuid,'create',null,
  jsonb_build_object('requestId',current_setting('s.create_req')::uuid,'displayName','Company v1.1'))#>>'{company,id}'),true);
select is(atum.company_workspace_command_v11(current_setting('s.owner')::uuid,'read',
  current_setting('s.company')::uuid,'{}')->>'schemaVersion','2','1.1 answers schemaVersion 2');
select isnt(atum.company_workspace_command_v11(current_setting('s.owner')::uuid,'read',
  current_setting('s.company')::uuid,'{}')#>>'{defaultChannelId}',null,'create answers its default channel');
delete from atum_private.company_creation_allowlist where principal=current_setting('s.owner')::uuid;
select is((atum.company_workspace_command_v11(current_setting('s.owner')::uuid,'create',null,
  jsonb_build_object('requestId',current_setting('s.create_req')::uuid,'displayName','Company v1.1'))
  #>>'{company,id}'),current_setting('s.company'),
  'a replayed create is answered without re-evaluating admission');
select is(case when current_setting('s.open')::boolean then 'open' else pg_temp.err(format(
  'select atum.company_workspace_command_v11(%L,%L,null,%L)',current_setting('s.owner'),
  'create',jsonb_build_object('requestId',gen_random_uuid(),'displayName','Fresh closed'))) end,
  case when current_setting('s.open')::boolean then 'open' else '42501/company_creation_closed/' end,
  'a fresh create after removal is closed while the pilot gate exists');
select is(atum_private.company_admitted(current_setting('s.owner')::uuid),current_setting('s.open')::boolean,
  'the allowlist row decides admission exactly when creation is not open');
insert into atum_private.company_creation_allowlist(principal,note)
  values(current_setting('s.owner')::uuid,'pilot owner');

-- ── Invite: admin first, one refusal, budget ─────────────────────────────────────────
select lives_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)',current_setting('s.owner'),'invite',
  current_setting('s.company')::uuid,jsonb_build_object('requestId',gen_random_uuid(),
  'memberPrincipal',current_setting('s.admin2'),'role','admin')::text),'owner invites a second admin');
select set_config('s.admin2_inv',(select m.invitation::text from atum_private.company_memberships m
  where m.company=current_setting('s.company')::uuid and m.member=current_setting('s.admin2')::uuid
    and m.state='invited'),true);
select lives_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)',current_setting('s.admin2'),'accept',
  current_setting('s.company')::uuid,jsonb_build_object('requestId',gen_random_uuid(),
  'invitationId',current_setting('s.admin2_inv'))::text),'second admin accepts');
select lives_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)',current_setting('s.owner'),'invite',
  current_setting('s.company')::uuid,jsonb_build_object('requestId',gen_random_uuid(),
  'memberPrincipal',current_setting('s.admin3'),'role','admin')::text),'owner invites a third admin');
select set_config('s.admin3_inv',(select m.invitation::text from atum_private.company_memberships m
  where m.company=current_setting('s.company')::uuid and m.member=current_setting('s.admin3')::uuid
    and m.state='invited'),true);
select lives_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)',current_setting('s.admin3'),'accept',
  current_setting('s.company')::uuid,jsonb_build_object('requestId',gen_random_uuid(),
  'invitationId',current_setting('s.admin3_inv'))::text),'third admin accepts');
select is(pg_temp.err(format('select atum.company_workspace_command_v11(%L,%L,%L,%L)',current_setting('s.lan'),'invite',
  current_setting('s.company')::uuid,jsonb_build_object('requestId',gen_random_uuid(),'memberHandle','lan_nguyen','role','member')::text)),
  'P0001/matrix_denied/','a non-admin cannot probe handles (admin check precedes any alias read)');
select is((select count(*)::text from atum_private.company_invite_failures
  where actor=current_setting('s.lan')::uuid),'0','the refused caller spent no budget');

select set_config('s.invite1',gen_random_uuid()::text,true);
select set_config('s.invite1_result',atum.company_workspace_command_v11(current_setting('s.owner')::uuid,'invite',
  current_setting('s.company')::uuid,jsonb_build_object('requestId',current_setting('s.invite1')::uuid,
  'memberHandle','@Lan_Nguyen','role','member'))::text,true);
select is(current_setting('s.invite1_result')::jsonb->>'schemaVersion','2','invite answers a 1.1 snapshot');
select ok(not (current_setting('s.invite1_result')::text ~* 'principal'),
  'no key in the 1.1 answer contains principal');
select ok(exists(select 1 from jsonb_array_elements(current_setting('s.invite1_result')::jsonb->'members') m
  where m#>>'{memberRef}'=(select member_ref from atum_private.company_member_refs
    where company=current_setting('s.company')::uuid and member=current_setting('s.lan')::uuid)),
  'the invited member projects the stored ref');
select ok((select length(member_ref)=43 from atum_private.company_member_refs
  where company=current_setting('s.company')::uuid and member=current_setting('s.lan')::uuid),
  'memberRef is 43 base64url characters');
select is((select count(*)::text from atum_private.company_invite_failures
  where actor=current_setting('s.owner')::uuid),'0','a successful invite spends no budget');

select is((select m#>>'{state}' from jsonb_array_elements(atum.company_workspace_command_v11(
  current_setting('s.owner')::uuid,'invite',current_setting('s.company')::uuid,
  jsonb_build_object('requestId',current_setting('s.invite1')::uuid,'memberHandle','LAN_NGUYEN','role','member'))->'members') m
  where m#>>'{memberRef}'=(select member_ref from atum_private.company_member_refs
    where company=current_setting('s.company')::uuid and member=current_setting('s.lan')::uuid)),'invited',
  'a replay with the same normalized handle is answered');
select is((select count(*)::text from atum_private.company_memberships
  where company=current_setting('s.company')::uuid and member=current_setting('s.lan')::uuid),'1',
  'a replay does not create a second membership');
select is(pg_temp.err(format('select atum.company_workspace_command_v11(%L,%L,%L,%L)',current_setting('s.owner'),'invite',
  current_setting('s.company')::uuid,jsonb_build_object('requestId',current_setting('s.invite1')::uuid,
  'memberHandle','bao_tran','role','member')::text)),
  'PT409/matrix_request_conflict/','a different handle under the same request is a conflict');
select is(pg_temp.err(format('select atum.company_workspace_command_v11(%L,%L,%L,%L)',current_setting('s.owner'),'invite',
  current_setting('s.company')::uuid,jsonb_build_object('requestId',gen_random_uuid(),'memberHandle','lan-nguyen','role','member')::text)),
  'P0001/matrix_invalid/','hyphen grammar is 400');
select is((select count(*)::text from atum_private.company_invite_failures
  where actor=current_setting('s.owner')::uuid),'0','grammar is not counted');

select is(atum.company_workspace_command_v11(current_setting('s.owner')::uuid,'invite',
  current_setting('s.company')::uuid,jsonb_build_object('requestId',gen_random_uuid(),'memberHandle','nobody_here','role','member')),
  jsonb_build_object('schemaVersion',2,'error','invite_target_unavailable'),'an unassigned handle is one normalized 404');
select is(atum.company_workspace_command_v11(current_setting('s.owner')::uuid,'invite',
  current_setting('s.company')::uuid,jsonb_build_object('requestId',gen_random_uuid(),'memberHandle','workspace_helper_bot','role','member')),
  jsonb_build_object('schemaVersion',2,'error','invite_target_unavailable'),'an agent handle is the same refusal');
select is(atum.company_workspace_command_v11(current_setting('s.owner')::uuid,'invite',
  current_setting('s.company')::uuid,jsonb_build_object('requestId',gen_random_uuid(),'memberHandle','lan_nguyen','role','member')),
  jsonb_build_object('schemaVersion',2,'error','invite_target_unavailable'),'an already invited person is the same refusal');
select is(atum.company_workspace_command_v11(current_setting('s.owner')::uuid,'invite',
  current_setting('s.company')::uuid,jsonb_build_object('requestId',gen_random_uuid(),'memberHandle','foreigner','role','member')),
  jsonb_build_object('schemaVersion',2,'error','invite_target_unavailable'),'a person on another issuer is the same refusal');
select is((select count(*)::text from atum_private.company_invite_failures
  where actor=current_setting('s.owner')::uuid),'4','every resolution or eligibility failure counts');

-- The budget is per admin: ten failures in ten minutes, then every handle is limited.
insert into atum_private.company_invite_failures(actor)
  select current_setting('s.admin3')::uuid from generate_series(1,10);
select is(pg_temp.err(format('select atum.company_workspace_command_v11(%L,%L,%L,%L)',current_setting('s.admin3'),'invite',
  current_setting('s.company')::uuid,jsonb_build_object('requestId',gen_random_uuid(),'memberHandle','lan_nguyen','role','member')::text)),
  'PT429/invite_lookup_limited/','a spent admin is limited even for a valid handle');
select set_config('s.limited',pg_temp.err(format('select atum.company_workspace_command_v11(%L,%L,%L,%L)',current_setting('s.admin3'),'invite',
  current_setting('s.company')::uuid,jsonb_build_object('requestId',gen_random_uuid(),'memberHandle','nobody_2','role','member')::text)),true);
select ok(current_setting('s.limited') like 'PT429/invite_lookup_limited/%',
  'the budget is the same answer for every handle');
select lives_ok(format('select atum.company_workspace_command_v11(%L,%L,%L,%L)',current_setting('s.admin2'),'invite',
  current_setting('s.company')::uuid,jsonb_build_object('requestId',gen_random_uuid(),'memberHandle','bao_tran','role','member')::text),
  'another admin is unaffected by a limited admin');
-- The 24-hour window as well: fifty older failures still limit with a quiet ten-minute window.
insert into atum_private.company_invite_failures(actor,created_at)
  select current_setting('s.admin2')::uuid, clock_timestamp()-interval '30 minutes' from generate_series(1,50);
select is(pg_temp.err(format('select atum.company_workspace_command_v11(%L,%L,%L,%L)',current_setting('s.admin2'),'invite',
  current_setting('s.company')::uuid,jsonb_build_object('requestId',gen_random_uuid(),'memberHandle','lan_nguyen','role','member')::text)),
  'PT429/invite_lookup_limited/','fifty failures in a day limit the admin even with a quiet ten-minute window');

-- ── Replay binds the first resolved person across a rename and reassignment ──────────
select set_config('s.bao_inv',gen_random_uuid()::text,true);
select lives_ok(format('select atum.company_workspace_command_v11(%L,%L,%L,%L)',current_setting('s.owner'),'invite',
  current_setting('s.company')::uuid,jsonb_build_object('requestId',current_setting('s.bao_inv')::uuid,
  'memberHandle','chi_nguyen','role','member')::text),'owner invites chi');
update atum_private.aliases set state='available',principal=null,generation=generation+1
  where handle='chi_nguyen';
insert into atum_private.aliases(handle,state,principal,generation,policy_version)
  values('chi_renamed','assigned',current_setting('s.chi')::uuid,2,1);
update atum_private.aliases set state='assigned',principal=current_setting('s.other')::uuid,generation=2
  where handle='chi_nguyen';
select is((select target from atum_private.company_invite_bindings
  where actor=current_setting('s.owner')::uuid and request=current_setting('s.bao_inv')::uuid),
  current_setting('s.chi')::uuid,'the binding stores the first resolved person');
select ok(exists(select 1 from jsonb_array_elements(atum.company_workspace_command_v11(
  current_setting('s.owner')::uuid,'invite',current_setting('s.company')::uuid,
  jsonb_build_object('requestId',current_setting('s.bao_inv')::uuid,'memberHandle','chi_nguyen','role','member'))->'members') m
  where m#>>'{memberRef}'=(select member_ref from atum_private.company_member_refs
    where company=current_setting('s.company')::uuid and member=current_setting('s.chi')::uuid)),
  'a replay after a rename and reassignment still answers the first person');
select is(pg_temp.err(format('select atum.company_workspace_command_v11(%L,%L,%L,%L)',current_setting('s.owner'),'invite',
  current_setting('s.company')::uuid,jsonb_build_object('requestId',current_setting('s.bao_inv')::uuid,
  'memberHandle','chi_renamed','role','member')::text)),
  'PT409/matrix_request_conflict/','the new handle under the old request is a conflict');

-- ── Projection and memberRef stability across readmission ───────────────────────────
select set_config('s.chi_ref',(select member_ref from atum_private.company_member_refs
  where company=current_setting('s.company')::uuid and member=current_setting('s.chi')::uuid),true);
select lives_ok(format('select atum.company_workspace_command_v11(%L,%L,%L,%L)',current_setting('s.owner'),'remove-member',
  current_setting('s.company')::uuid,jsonb_build_object('requestId',gen_random_uuid(),
  'memberRef',current_setting('s.chi_ref'))::text),'an admin removes chi by ref');
select ok((select m#>>'{state}' from jsonb_array_elements(atum.company_workspace_command_v11(
  current_setting('s.owner')::uuid,'read',current_setting('s.company')::uuid,'{}')->'members') m
  where m#>>'{memberRef}'=current_setting('s.chi_ref')) in ('removed','revoking'),
  'chi loses authority at once');
select ok((select m#>>'{handle}' from jsonb_array_elements(atum.company_workspace_command_v11(
  current_setting('s.owner')::uuid,'read',current_setting('s.company')::uuid,'{}')->'members') m
  where m#>>'{memberRef}'=current_setting('s.chi_ref')) is null,
  'a removed member keeps the ref and no handle');
select lives_ok(format('select atum.company_workspace_command_v11(%L,%L,%L,%L)',current_setting('s.owner'),'invite',
  current_setting('s.company')::uuid,jsonb_build_object('requestId',gen_random_uuid(),
  'memberHandle','chi_renamed','role','member')::text),'chi is readmitted by the new handle');
select is((select member_ref from atum_private.company_member_refs
  where company=current_setting('s.company')::uuid and member=current_setting('s.chi')::uuid),
  current_setting('s.chi_ref'),'memberRef survives readmission');
select is((select count(*)::text from atum_private.company_project_members
  where company=current_setting('s.company')::uuid and member=current_setting('s.chi')::uuid),
  '0','readmission restores no project grant');

-- Member audience: active rows only; admin audience includes invited/removed.
select lives_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)',current_setting('s.owner'),'invite',
  current_setting('s.company')::uuid,jsonb_build_object('requestId',gen_random_uuid(),
  'memberPrincipal',current_setting('s.member'),'role','member')::text),'owner invites a plain member');
select set_config('s.member_inv',(select m.invitation::text from atum_private.company_memberships m
  where m.company=current_setting('s.company')::uuid and m.member=current_setting('s.member')::uuid
    and m.state='invited'),true);
select lives_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)',current_setting('s.member'),'accept',
  current_setting('s.company')::uuid,jsonb_build_object('requestId',gen_random_uuid(),
  'invitationId',current_setting('s.member_inv'))::text),'plain member accepts');
select ok((select bool_and(m#>>'{state}'='active') from jsonb_array_elements(
  atum.company_workspace_command_v11(current_setting('s.member')::uuid,'read',current_setting('s.company')::uuid,'{}')->'members') m),
  'a member sees active rows only');
select is((select count(*)::text from jsonb_array_elements(
  atum.company_workspace_command_v11(current_setting('s.owner')::uuid,'read',current_setting('s.company')::uuid,'{}')->'members') m
  where m#>>'{state}' in ('invited','active','revoking','removed')),'7',
  'an admin sees the whole state set');
select is(atum.company_workspace_command_v11(current_setting('s.member')::uuid,'read',
  current_setting('s.company')::uuid,'{}')->'projects','[]'::jsonb,'a member cannot enumerate inaccessible projects');
select is(atum.company_workspace_command_v11(current_setting('s.owner')::uuid,'list',null,'{}')#>>'{canCreate}','true',
  'canCreate is an advisory hint');

-- ── One revocation core: leave, blockers, self, admin-on-admin ──────────────────────
select set_config('s.company_c',(atum.company_workspace_command_v11(current_setting('s.owner')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Company C'))#>>'{company,id}'),true);
select lives_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)',current_setting('s.owner'),'invite',
  current_setting('s.company_c')::uuid,jsonb_build_object('requestId',gen_random_uuid(),
  'memberPrincipal',current_setting('s.member'),'role','member')::text),'invite member to C');
select set_config('s.member_c_inv',(select m.invitation::text from atum_private.company_memberships m
  where m.company=current_setting('s.company_c')::uuid and m.member=current_setting('s.member')::uuid
    and m.state='invited'),true);
select lives_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)',current_setting('s.member'),'accept',
  current_setting('s.company_c')::uuid,jsonb_build_object('requestId',gen_random_uuid(),
  'invitationId',current_setting('s.member_c_inv'))::text),'member accepts C');
select set_config('s.leave',gen_random_uuid()::text,true);
select set_config('s.leave_result',atum.company_workspace_command_v11(current_setting('s.member')::uuid,'leave',
  current_setting('s.company_c')::uuid,jsonb_build_object('requestId',current_setting('s.leave')::uuid))::text,true);
select is(current_setting('s.leave_result')::jsonb->>'state','removed','a person in no room is removed in the same operation');
select is(current_setting('s.leave_result')::jsonb->>'retired','false','removing a member never retires a company');
select is((atum.company_workspace_command_v11(current_setting('s.member')::uuid,'leave',
  current_setting('s.company_c')::uuid,jsonb_build_object('requestId',current_setting('s.leave')::uuid))#>>'{state}'),
  'removed','leave replay answers after the actor stopped being a member');
select ok(not exists(select 1 from jsonb_array_elements(atum.company_workspace_command_v11(
  current_setting('s.member')::uuid,'list',null,'{}')->'companies') c
  where c#>>'{id}'=current_setting('s.company_c')),'a left company is not listed');

select set_config('s.company_d',(atum.company_workspace_command_v11(current_setting('s.owner')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Company D'))#>>'{company,id}'),true);
select lives_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)',current_setting('s.owner'),'invite',
  current_setting('s.company_d')::uuid,jsonb_build_object('requestId',gen_random_uuid(),
  'memberPrincipal',current_setting('s.lan'),'role','member')::text),'invite lan to D');
select set_config('s.lan_d_inv',(select m.invitation::text from atum_private.company_memberships m
  where m.company=current_setting('s.company_d')::uuid and m.member=current_setting('s.lan')::uuid
    and m.state='invited'),true);
select lives_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)',current_setting('s.lan'),'accept',
  current_setting('s.company_d')::uuid,jsonb_build_object('requestId',gen_random_uuid(),
  'invitationId',current_setting('s.lan_d_inv'))::text),'lan accepts D');
select is(pg_temp.err(format('select atum.company_workspace_command_v11(%L,%L,%L,%L)',current_setting('s.owner'),'leave',
  current_setting('s.company_d')::uuid,jsonb_build_object('requestId',gen_random_uuid())::text)),
  'PT409/last_admin/','the sole admin with members cannot leave');
select set_config('s.lan_ref',(select member_ref from atum_private.company_member_refs
  where company=current_setting('s.company_d')::uuid and member=current_setting('s.lan')::uuid),true);
select set_config('s.owner_d_ref',(select member_ref from atum_private.company_member_refs
  where company=current_setting('s.company_d')::uuid and member=current_setting('s.owner')::uuid),true);
select is(pg_temp.err(format('select atum.company_workspace_command_v11(%L,%L,%L,%L)',current_setting('s.owner'),'remove-member',
  current_setting('s.company_d')::uuid,jsonb_build_object('requestId',gen_random_uuid(),'memberRef',current_setting('s.owner_d_ref'))::text)),
  'P0001/matrix_invalid/','remove-member cannot name the caller');
select lives_ok(format('select atum.company_workspace_command_v11(%L,%L,%L,%L)',current_setting('s.owner'),'remove-member',
  current_setting('s.company_d')::uuid,jsonb_build_object('requestId',gen_random_uuid(),'memberRef',current_setting('s.lan_ref'))::text),
  'the admin removes lan');
select set_config('s.owner_leave',atum.company_workspace_command_v11(current_setting('s.owner')::uuid,'leave',
  current_setting('s.company_d')::uuid,jsonb_build_object('requestId',gen_random_uuid()))::text,true);
select is(current_setting('s.owner_leave')::jsonb->>'retired','true','the last active member retiring the company says so');
select is((select count(*)::text from atum_private.company_channels
  where company=current_setting('s.company_d')::uuid and state<>'archived'),'0','retirement archives every channel');
select is(pg_temp.err(format('select atum.company_workspace_command_v11(%L,%L,%L,%L)',current_setting('s.lan'),'accept',
  current_setting('s.company_d')::uuid,jsonb_build_object('requestId',gen_random_uuid(),'invitationId',gen_random_uuid())::text)),
  'P0001/matrix_denied/','a retired company cannot be re-entered');

select set_config('s.company_e',(atum.company_workspace_command_v11(current_setting('s.owner')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Company E'))#>>'{company,id}'),true);
select lives_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)',current_setting('s.owner'),'invite',
  current_setting('s.company_e')::uuid,jsonb_build_object('requestId',gen_random_uuid(),
  'memberPrincipal',current_setting('s.admin2'),'role','admin')::text),'invite admin2 as admin to E');
select set_config('s.admin2_e_inv',(select m.invitation::text from atum_private.company_memberships m
  where m.company=current_setting('s.company_e')::uuid and m.member=current_setting('s.admin2')::uuid
    and m.state='invited'),true);
select lives_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)',current_setting('s.admin2'),'accept',
  current_setting('s.company_e')::uuid,jsonb_build_object('requestId',gen_random_uuid(),
  'invitationId',current_setting('s.admin2_e_inv'))::text),'admin2 accepts E');
select set_config('s.admin2_e_ref',(select member_ref from atum_private.company_member_refs
  where company=current_setting('s.company_e')::uuid and member=current_setting('s.admin2')::uuid),true);
select lives_ok(format('select atum.company_workspace_command_v11(%L,%L,%L,%L)',current_setting('s.owner'),'remove-member',
  current_setting('s.company_e')::uuid,jsonb_build_object('requestId',gen_random_uuid(),'memberRef',current_setting('s.admin2_e_ref'))::text),
  'one admin may remove another while an admin remains');

-- ── Ban witness orders revoking before removed ──────────────────────────────────────
select set_config('s.company_f',(atum.company_workspace_command_v11(current_setting('s.owner')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Company F'))#>>'{company,id}'),true);
select lives_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)',current_setting('s.owner'),'invite',
  current_setting('s.company_f')::uuid,jsonb_build_object('requestId',gen_random_uuid(),
  'memberPrincipal',current_setting('s.member'),'role','member')::text),'invite member to F');
select set_config('s.member_f_inv',(select m.invitation::text from atum_private.company_memberships m
  where m.company=current_setting('s.company_f')::uuid and m.member=current_setting('s.member')::uuid
    and m.state='invited'),true);
select lives_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)',current_setting('s.member'),'accept',
  current_setting('s.company_f')::uuid,jsonb_build_object('requestId',gen_random_uuid(),
  'invitationId',current_setting('s.member_f_inv'))::text),'member accepts F');
select set_config('s.f_channel',(atum.company_channel_command(current_setting('s.owner')::uuid,'create',
  current_setting('s.company_f')::uuid,null,jsonb_build_object('requestId',gen_random_uuid(),'displayName','Room F'))
  #>>'{channel,id}'),true);
insert into atum_private.company_channel_rooms(company,channel,create_attempted,room,room_digest,
  reconciled_authority_generation,reconciled_channel_generation,reconciled_manager_epoch,reconciled_channel_state,
  reconciled_members)
  select current_setting('s.company_f')::uuid,current_setting('s.f_channel')::uuid,true,
    '!companyf:company-v11.test',repeat('a',64),w.generation,c.generation,1,'active',
    array[current_setting('s.member')::uuid]
  from atum_private.company_workspaces w, atum_private.company_channels c
  where w.principal=current_setting('s.company_f')::uuid and c.id=current_setting('s.f_channel')::uuid
  on conflict (company,channel) do update set create_attempted=true,room=excluded.room,
    room_digest=excluded.room_digest,reconciled_authority_generation=excluded.reconciled_authority_generation,
    reconciled_channel_generation=excluded.reconciled_channel_generation,
    reconciled_manager_epoch=1,reconciled_channel_state='active',
    reconciled_members=excluded.reconciled_members;
select set_config('s.f_leave',atum.company_workspace_command_v11(current_setting('s.member')::uuid,'leave',
  current_setting('s.company_f')::uuid,jsonb_build_object('requestId',gen_random_uuid()))::text,true);
select is(current_setting('s.f_leave')::jsonb->>'state','revoking','a person in a bound room stays revoking until the ban is witnessed');
select is((select state from atum_private.company_memberships
  where company=current_setting('s.company_f')::uuid and member=current_setting('s.member')::uuid),
  'revoking','no witness yet means no removed state');

-- The pack's `last_admin` blocker applies while any other member remains. A `revoking`
-- row is a live member (invited/active/revoking are live; only `removed` is not), so the
-- sole admin's leave is refused rather than retiring the company before the ban witness.
-- Refusing keeps an active admin in place: no live person is orphaned in a retired company.
select is(pg_temp.err(format('select atum.company_workspace_command_v11(%L,%L,%L,%L)',current_setting('s.owner'),'leave',
  current_setting('s.company_f')::uuid,jsonb_build_object('requestId',gen_random_uuid())::text)),
  'PT409/last_admin/','a sole admin cannot leave while the only other member is revoking');
select ok((select retired_at is null from atum_private.company_workspaces
  where principal=current_setting('s.company_f')::uuid),'the refused leave does not retire the company');
select is((select state from atum_private.company_memberships
  where company=current_setting('s.company_f')::uuid and member=current_setting('s.owner')::uuid),
  'active','the admin remains active after the refused leave');
select ok(not exists(select 1 from atum_private.company_memberships m
  where m.company=current_setting('s.company_f')::uuid and m.state in ('active','invited','revoking')
    and not exists(select 1 from atum_private.company_memberships a
      join atum.principals h on h.id=a.member
      where a.company=m.company and a.role='admin' and a.state='active' and h.state='active')),
  'every live member still has an active admin');
select set_config('s.controller',gen_random_uuid()::text,true);
insert into atum_private.cloud_controllers(id) values(current_setting('s.controller')::uuid);
insert into atum_private.cloud_controller_credentials(controller,digest)
  values(current_setting('s.controller')::uuid,repeat('c',64));
update atum_private.company_member_removal_channels x
  set effect_state='bound',room='!companyf:company-v11.test',
    room_generation=(select c.generation from atum_private.company_channels c where c.id=current_setting('s.f_channel')::uuid),
    banned_at=clock_timestamp()
  where x.company=current_setting('s.company_f')::uuid and x.member=current_setting('s.member')::uuid;
select lives_ok(format('select atum.company_member_removal_complete(%L,%L,%L,%L)',current_setting('s.controller'),
  repeat('c',64),current_setting('s.company_f')::uuid,current_setting('s.member')),'the controller completion records the witness');
select is((select state from atum_private.company_memberships
  where company=current_setting('s.company_f')::uuid and member=current_setting('s.member')::uuid),
  'removed','removed follows only after the ban witness');

-- ── Account deletion entry ──────────────────────────────────────────────────────────
select set_config('s.company_g',(atum.company_workspace_command_v11(current_setting('s.owner')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Company G'))#>>'{company,id}'),true);
select lives_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)',current_setting('s.owner'),'invite',
  current_setting('s.company_g')::uuid,jsonb_build_object('requestId',gen_random_uuid(),
  'memberPrincipal',current_setting('s.member'),'role','member')::text),'invite member to G');
select set_config('s.member_g_inv',(select m.invitation::text from atum_private.company_memberships m
  where m.company=current_setting('s.company_g')::uuid and m.member=current_setting('s.member')::uuid
    and m.state='invited'),true);
select lives_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)',current_setting('s.member'),'accept',
  current_setting('s.company_g')::uuid,jsonb_build_object('requestId',gen_random_uuid(),
  'invitationId',current_setting('s.member_g_inv'))::text),'member accepts G');
select is(atum.company_member_revoke('account-deletion',current_setting('s.owner')::uuid,
  current_setting('s.company_g')::uuid,current_setting('s.owner')::uuid,gen_random_uuid(),'{}'),
  jsonb_build_object('outcome','blocked','blocker','company_owner_with_members'),
  'deletion of the sole admin with members is blocked with the account-deletion name');
select is(atum.company_member_revoke('account-deletion',current_setting('s.member')::uuid,
  current_setting('s.company_g')::uuid,current_setting('s.member')::uuid,gen_random_uuid(),'{}')#>>'{outcome}',
  'removed','deletion removes an ordinary member');
select is(atum.company_member_revoke('account-deletion',current_setting('s.member')::uuid,
  current_setting('s.company_g')::uuid,current_setting('s.member')::uuid,gen_random_uuid(),'{}')#>>'{outcome}',
  'removed','a repeated deletion call is idempotent on the already removed member');
select is(atum.company_member_revoke('account-deletion',current_setting('s.chi')::uuid,
  current_setting('s.company_g')::uuid,current_setting('s.chi')::uuid,gen_random_uuid(),'{}'),
  jsonb_build_object('outcome','noop'),'a person with no membership is a noop');

-- ── 1.1 channel directory ───────────────────────────────────────────────────────────
select set_config('s.default_channel',(select id::text from atum_private.company_channels
  where company=current_setting('s.company')::uuid and system_key='default'),true);
select is(atum.company_channel_command_v11(current_setting('s.owner')::uuid,'list',
  current_setting('s.company')::uuid,null,'{}')->>'schemaVersion','2','the 1.1 channel directory is versioned');
select ok(not exists(select 1 from jsonb_array_elements(atum.company_channel_command_v11(
  current_setting('s.owner')::uuid,'list',current_setting('s.company')::uuid,null,'{}')->'channels') e
  where e->'channel' ? 'memberPrincipals' or e ? 'memberPrincipals'),
  'the 1.1 channel snapshot carries no principal roster');
select is((select e#>>'{channel,systemKey}' from jsonb_array_elements(atum.company_channel_command_v11(
  current_setting('s.owner')::uuid,'list',current_setting('s.company')::uuid,null,'{}')->'channels') e
  where e#>>'{channel,id}'=current_setting('s.default_channel')),'default','only the default channel carries systemKey');
select ok((select (e->>'memberCount')::integer>=1 from jsonb_array_elements(atum.company_channel_command_v11(
  current_setting('s.owner')::uuid,'list',current_setting('s.company')::uuid,null,'{}')->'channels') e
  where e#>>'{channel,id}'=current_setting('s.default_channel')),'memberCount replaces the roster');
select ok(has_function_privilege('service_role',
  'atum.company_channel_command_v11(uuid,text,uuid,uuid,jsonb)','EXECUTE')
  and not has_function_privilege('authenticated',
  'atum.company_channel_command_v11(uuid,text,uuid,uuid,jsonb)','EXECUTE'),
  'only service_role executes the 1.1 channel directory');

-- ── 0278 supersedes the legacy default-channel archive behavior ─────────────────────
-- Before 0278 the default channel archived like any other; from 0278 it is protected on every wire
-- and the legacy route maps that into its closed conflict. The harness runs this suite on both
-- sides of 0278 (its inherited rollback stack peels Team Space), so the expectation follows it.
select set_config('s.default_channel',(select id::text from atum_private.company_channels
  where company=current_setting('s.company')::uuid and system_key='default'),true);
update atum_private.company_channels set state='active'
  where id=current_setting('s.default_channel')::uuid;
select is(pg_temp.err(format('select atum.company_channel_command(%L,%L,%L,%L,%L)',current_setting('s.owner'),'archive',
  current_setting('s.company')::uuid,current_setting('s.default_channel'),jsonb_build_object('requestId',gen_random_uuid())::text)),
  case when to_regprocedure('atum.company_channel_command_v14(uuid,uuid,uuid,jsonb)') is null then 'no error'
    else 'PT409/matrix_request_conflict/' end,
  'the legacy default archive follows the channel authority in force');

select * from finish();
rollback;
