begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

select ok(
  (select company_starter_amount from ledger.allowance_policy where singleton)=20000*1000000::bigint,
  'the operator-owned policy starts at 20,000 Protons in micro-Protons');
select ok(
  not has_table_privilege('service_role','ledger.company_starter_claims','SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('authenticated','ledger.allowance_identity_bindings','SELECT,INSERT,UPDATE,DELETE')
  and has_function_privilege('service_role','atum.matrix_allowance_identity_bind(uuid,text,bytea)','EXECUTE')
  and not has_function_privilege('authenticated','atum.matrix_allowance_identity_bind(uuid,text,bytea)','EXECUTE'),
  'identity and grant state stay private behind the trusted binding RPC');

select set_config('g360.issuer','https://company-starter.test/'||gen_random_uuid(),true);
select set_config('g360.owner1',atum.matrix_resolve_principal(current_setting('g360.issuer'),'owner-one')->>'principal',true);
select set_config('g360.owner2',atum.matrix_resolve_principal(current_setting('g360.issuer'),'owner-two')->>'principal',true);
select set_config('g360.key1','\x'||repeat('11',32),true);
select is(atum.matrix_allowance_identity_bind(current_setting('g360.owner1')::uuid,'email',
  current_setting('g360.key1')::bytea),'{"state":"bound","kind":"email"}'::jsonb,
  'the trusted route binds one opaque verified identity key');

select set_config('g360.request1',gen_random_uuid()::text,true);
select set_config('g360.company1',atum.company_workspace_command_v11(
  current_setting('g360.owner1')::uuid,'create',null,
  jsonb_build_object('requestId',current_setting('g360.request1')::uuid,'displayName','Starter One'))#>>'{company,id}',true);
select is((atum.company_wallet_v2(current_setting('g360.owner1')::uuid,
  current_setting('g360.company1')::uuid)#>>'{balances,promo}')::bigint,20000*1000000::bigint,
  'the first company gets 20,000 promotional Protons');
select is((atum.company_wallet_v2(current_setting('g360.owner1')::uuid,
  current_setting('g360.company1')::uuid)#>>'{balances,available}')::bigint,20000*1000000::bigint,
  'the wallet available balance reflects the starter grant');
select is((select reference from ledger.operations where idempotency_key='company-starter:'||repeat('11',32)),
  'company_starter','the ledger records the approved company_starter reason');

select set_config('g360.company2',atum.company_workspace_command_v11(
  current_setting('g360.owner1')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Starter Two'))#>>'{company,id}',true);
select is((atum_private.company_wallet_balances_v2(current_setting('g360.company2')::uuid)->>'available')::bigint,0::bigint,
  'a second company from the same human gets no starter grant');

select is(atum.matrix_allowance_identity_bind(current_setting('g360.owner2')::uuid,'email',
  current_setting('g360.key1')::bytea)->>'state','bound',
  'a second account may resolve to the same verified identity');
select set_config('g360.company3',atum.company_workspace_command_v11(
  current_setting('g360.owner2')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Same Identity'))#>>'{company,id}',true);
select is((atum_private.company_wallet_balances_v2(current_setting('g360.company3')::uuid)->>'available')::bigint,0::bigint,
  'the same identity on a second account gets no starter grant');
select is((select count(*) from ledger.company_starter_claims where identity_key=current_setting('g360.key1')::bytea),1::bigint,
  'one verified identity owns exactly one company starter claim');

select is(atum.company_workspace_command_v11(current_setting('g360.owner1')::uuid,'create',null,
  jsonb_build_object('requestId',current_setting('g360.request1')::uuid,'displayName','Starter One'))#>>'{company,id}',
  current_setting('g360.company1'),'a lost company-creation response replays the same company');
select is((select count(*) from ledger.operations where idempotency_key='company-starter:'||repeat('11',32)),1::bigint,
  'a creation retry cannot grant twice');

-- Simulate a company that existed before 0360 by suppressing only the new
-- capture trigger. The one-time backfill and its repeat use the same path.
select set_config('g360.owner3',atum.matrix_resolve_principal(current_setting('g360.issuer'),'owner-three')->>'principal',true);
select set_config('g360.key3','\x'||repeat('33',32),true);
select atum.matrix_allowance_identity_bind(current_setting('g360.owner3')::uuid,'google',current_setting('g360.key3')::bytea);
-- Finish the usable identity fixture before altering unrelated legacy triggers.
set constraints all immediate;
set constraints all deferred;
alter table atum_private.company_workspaces disable trigger company_starter_capture;
create temporary table g360_backfill_company on commit drop as select gen_random_uuid() id;
insert into atum.principals(id,kind) select id,'organization' from g360_backfill_company;
insert into atum_private.company_workspaces(principal,issuer,display_name,created_by)
select id::uuid,current_setting('g360.issuer'),'Backfill Company',current_setting('g360.owner3')::uuid
from g360_backfill_company;
-- Finish the usable identity fixture before altering unrelated legacy triggers.
set constraints all immediate;
set constraints all deferred;
alter table atum_private.company_workspaces enable trigger company_starter_capture;
select is(atum_private.company_starter_backfill(),1::bigint,'the one-time backfill discovers the existing company');
select is(atum_private.company_starter_backfill(),0::bigint,'the backfill is idempotent on repeat');
select is((atum_private.company_wallet_balances_v2((select id::uuid from g360_backfill_company))->>'available')::bigint,
  20000*1000000::bigint,'the backfilled company receives the same policy amount once');
select is((select count(*) from ledger.operations where idempotency_key='company-starter:'||repeat('33',32)),1::bigint,
  'backfill replay keeps one ledger operation');

-- The amount is mutable in one policy row and is not duplicated in grant code.
update ledger.allowance_policy set company_starter_amount=7 where singleton;
select set_config('g360.owner4',atum.matrix_resolve_principal(current_setting('g360.issuer'),'owner-four')->>'principal',true);
select atum.matrix_allowance_identity_bind(current_setting('g360.owner4')::uuid,'email',decode(repeat('44',32),'hex'));
select set_config('g360.company4',atum.company_workspace_command_v11(
  current_setting('g360.owner4')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Policy Amount'))#>>'{company,id}',true);
select is((atum_private.company_wallet_balances_v2(current_setting('g360.company4')::uuid)->>'available')::bigint,7::bigint,
  'an operator policy change controls the next grant without a code change');

-- Even a direct malformed workspace row cannot turn a bot/app into a grant.
select set_config('g360.app',gen_random_uuid()::text,true);
select set_config('g360.app_company',gen_random_uuid()::text,true);
insert into atum.principals(id,kind) values
  (current_setting('g360.app')::uuid,'app'),(current_setting('g360.app_company')::uuid,'organization');
insert into atum_private.company_workspaces(principal,issuer,display_name,created_by,owner)
values(current_setting('g360.app_company')::uuid,current_setting('g360.issuer'),'App Company',
  current_setting('g360.app')::uuid,current_setting('g360.app')::uuid);
select is((atum_private.company_wallet_balances_v2(current_setting('g360.app_company')::uuid)->>'available')::bigint,0::bigint,
  'bots and apps receive no company starter grant');

select ok((select bool_and(ok) from ledger.check_invariants() where check_name<>'holds_resolved_within_1h'),
  'the Proton ledger remains balanced after creation, replay and backfill');

select * from finish();
rollback;
