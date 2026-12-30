begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

-- ── Privileges ───────────────────────────────────────────────────────────────
select ok(
  has_function_privilege('service_role','atum.company_operator_grant_promo(text,uuid,uuid,bigint,text)','EXECUTE')
  and has_function_privilege('service_role','atum.company_operator_retire(text,uuid,uuid,text)','EXECUTE')
  and has_function_privilege('service_role','atum.matrix_allowance_identity_deferred(uuid,text,text)','EXECUTE')
  and not has_function_privilege('authenticated','atum.company_operator_grant_promo(text,uuid,uuid,bigint,text)','EXECUTE')
  and not has_function_privilege('anon','atum.company_operator_funding_plan(uuid)','EXECUTE')
  and not has_function_privilege('authenticated','atum.matrix_allowance_identity_deferred(uuid,text,text)','EXECUTE')
  and not has_function_privilege('service_role','atum_private.company_starter_grant_for_identity(bytea)','EXECUTE'),
  'operator and deferral entry points are service-role only; the grant core stays private');
select ok(
  not has_table_privilege('service_role','ledger.company_operator_grants','SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('service_role','atum_private.company_operator_retirements','SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('service_role','ledger.allowance_identity_deferrals','SELECT,INSERT,UPDATE,DELETE'),
  'receipt and deferral tables are reachable only through their functions');

-- ── Seed: one owner, a test company first, the real company second ─────────
select set_config('g390.issuer','https://company-funding.test/'||gen_random_uuid(),true);
select set_config('g390.owner',atum.matrix_resolve_principal(current_setting('g390.issuer'),'owner-funding')->>'principal',true);
select set_config('g390.other',atum.matrix_resolve_principal(current_setting('g390.issuer'),'other-human')->>'principal',true);
select set_config('g390.test_co',atum.company_workspace_command_v11(current_setting('g390.owner')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','[Test] Company'))#>>'{company,id}',true);
select pg_sleep(0.01);
select set_config('g390.real_co',atum.company_workspace_command_v11(current_setting('g390.owner')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Real Company'))#>>'{company,id}',true);
select set_config('g390.shared_co',atum.company_workspace_command_v11(current_setting('g390.other')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Shared Company'))#>>'{company,id}',true);
insert into atum_private.company_memberships(company,member,role,state,invited_by)
values(current_setting('g390.shared_co')::uuid,current_setting('g390.owner')::uuid,'member','active',
  current_setting('g390.other')::uuid);

-- The test company's Chief of Staff is bound and holds a lease, as in production.
select set_config('g390.controller',gen_random_uuid()::text,true);
insert into atum_private.cloud_controllers(id) values(current_setting('g390.controller')::uuid);
insert into atum_private.cloud_controller_credentials(controller,digest)
  values(current_setting('g390.controller')::uuid,repeat('d',64));
select set_config('g390.work',atum.company_ai_assignment_work(
  current_setting('g390.controller')::uuid,repeat('d',64),null)::text,true);
select set_config('g390.cos_agent',(select w->>'agentPrincipal' from jsonb_array_elements(
  current_setting('g390.work')::jsonb->'_identityWork') w where w->>'companyId'=current_setting('g390.test_co')),true);
select set_config('g390.cos_executor',(select w->>'executorId' from jsonb_array_elements(
  current_setting('g390.work')::jsonb->'_identityWork') w where w->>'companyId'=current_setting('g390.test_co')),true);
select atum.company_ai_identity_bound(current_setting('g390.controller')::uuid,repeat('d',64),
  current_setting('g390.test_co')::uuid,current_setting('g390.cos_agent')::uuid,
  current_setting('g390.cos_executor')::uuid,current_setting('g390.issuer'),'G390COSMAS','@g390-cos:matrix.invalid');
select is(atum.company_ai_controller(current_setting('g390.controller')::uuid,repeat('d',64),
  current_setting('g390.cos_executor')::uuid,'lease',jsonb_build_object('schemaVersion',1,'operation','acquire',
    'assignmentEpoch',1,'homeEpoch',1,'holderId',gen_random_uuid()))->>'state','held',
  'seed: the test company''s Chief of Staff is enabled and holds a lease');
select set_config('g390.lease_generation',(select generation::text from atum_private.cloud_lease_generations
  where agent=current_setting('g390.cos_agent')::uuid),true);

select is((select count(*) from ledger.company_starter_candidates
  where creator=current_setting('g390.owner')::uuid),2::bigint,
  'an unbound owner''s two companies are both starter candidates');
select is((select count(*) from ledger.principal_accounts where principal in
  (current_setting('g390.test_co')::uuid,current_setting('g390.real_co')::uuid)),0::bigint,
  'no wallet account exists before the identity binds (the production state)');
select is((atum.company_operator_funding_plan(current_setting('g390.test_co')::uuid)->'starter')
  -'candidate'-'claimCompany',
  jsonb_build_object('creatorBound',false,'claimed',false,'claimedByThisCompany',false,
    'target',current_setting('g390.test_co'),'targetIsThisCompany',true,'provisional',true),
  'before binding, the plan names the earliest live candidate (the test company) as a provisional target');

-- ── Deferral record ─────────────────────────────────────────────────────────
select is(atum.matrix_allowance_identity_deferred(current_setting('g390.owner')::uuid,'mas_unavailable','admin:http_404'),
  true,'a deferral writes one closed reason and MAS failure');
select is(atum.matrix_allowance_identity_deferred(current_setting('g390.owner')::uuid,'mas_unavailable','admin:http_404'),
  false,'the same deferral within ten minutes is not rewritten');
select is(atum.matrix_allowance_identity_deferred(current_setting('g390.owner')::uuid,'binding_invalid','none'),
  true,'a different reason is recorded at once');
select is((select row(reason,detail,recorded)::text from ledger.allowance_identity_deferrals
  where principal=current_setting('g390.owner')::uuid),'(binding_invalid,none,2)',
  'the row holds the latest reason and the count of recorded deferrals');
select throws_ok(format('select atum.matrix_allowance_identity_deferred(%L,%L,%L)',
  current_setting('g390.owner'),'mas_unavailable','someone@example.com'),'P0001','matrix_invalid',
  'free text never enters the deferral record');
select throws_ok(format('select atum.matrix_allowance_identity_deferred(%L,%L,%L)',
  current_setting('g390.test_co'),'mas_unavailable','none'),'P0001','matrix_denied',
  'only active humans have deferrals');

-- ── Retire refusals ─────────────────────────────────────────────────────────
select throws_ok(format('select atum.company_operator_retire(%L,%L,%L,%L)',
  'migration:x',gen_random_uuid(),current_setting('g390.test_co'),'retire'),'P0001','matrix_invalid',
  'a migration identity cannot act as an operator');
select throws_ok(format('select atum.company_operator_retire(%L,%L,%L,%L)',
  'op:test',gen_random_uuid(),current_setting('g390.shared_co'),'retire'),'P0001','company_has_other_members',
  'a company with another live member is never retired by the operator path');
select throws_ok(format('select atum.company_operator_retire(%L,%L,%L,%L)',
  'op:test',gen_random_uuid(),gen_random_uuid(),'retire'),'P0001','matrix_not_found',
  'an unknown company is refused');

-- ── Retire the test company ─────────────────────────────────────────────────
select set_config('g390.retire_req',gen_random_uuid()::text,true);
select set_config('g390.retire',atum.company_operator_retire('op:test',current_setting('g390.retire_req')::uuid,
  current_setting('g390.test_co')::uuid,'owner D1: retire the test company')::text,true);
select is((current_setting('g390.retire')::jsonb->>'retired')::boolean,true,'the operator retire completes');
select is((current_setting('g390.retire')::jsonb->>'aiFenced')::boolean,true,
  'the enabled Company AI is fenced first');
select ok((select retired_at is not null from atum_private.company_workspaces
  where principal=current_setting('g390.test_co')::uuid),'the workspace is retired, not deleted');
select is((select count(*) from atum_private.company_channels
  where company=current_setting('g390.test_co')::uuid and state<>'archived'),0::bigint,
  'its channels are archived by the existing leave core');
select ok((select not enabled and state='paused' from atum_private.company_ai_agents
  where company=current_setting('g390.test_co')::uuid),
  'its Company AI is off and paused through company_ai_configure');
select ok(not exists(select 1 from atum_private.company_ai_leases where executor=current_setting('g390.cos_executor')::uuid)
  and (select generation from atum_private.cloud_lease_generations where agent=current_setting('g390.cos_agent')::uuid)
    > current_setting('g390.lease_generation')::bigint,
  'the held lease is dropped and its generation fenced, so a running controller loses authority');
select ok(not exists(select 1 from atum_private.company_ai_channel_memberships
  where company=current_setting('g390.test_co')::uuid and desired),
  'no channel membership is desired for the fenced Chief of Staff');
select ok((select state in ('revoking','removed') from atum_private.company_memberships
  where company=current_setting('g390.test_co')::uuid and member=current_setting('g390.owner')::uuid),
  'the owner''s membership ends through the existing leave path');
select is(atum.company_operator_retire('op:test',current_setting('g390.retire_req')::uuid,
  current_setting('g390.test_co')::uuid,'owner D1: retire the test company')->>'replayed','true',
  'rerunning the same retire replays its receipt');
select throws_ok(format('select atum.company_operator_retire(%L,%L,%L,%L)',
  'op:test',current_setting('g390.retire_req'),current_setting('g390.test_co'),'different note'),
  'PT409','matrix_request_conflict','the same request with other input conflicts');
select throws_ok(format('select atum.company_operator_retire(%L,%L,%L,%L)',
  'op:test',gen_random_uuid(),current_setting('g390.test_co'),'again'),
  'PT409','matrix_request_conflict','a second retirement of the same company is refused');

-- ── The starter grant follows to the real company (D1) ──────────────────────
select is(atum.company_operator_funding_plan(current_setting('g390.real_co')::uuid)#>>'{starter,target}',
  current_setting('g390.real_co'),'after retirement the plan names the real company as the starter target');
select is(atum.company_operator_funding_plan(current_setting('g390.test_co')::uuid)#>>'{starter,target}',
  current_setting('g390.real_co'),'every company of the creator reports the same single target');
select set_config('g390.key','\x'||repeat('90',32),true);
select is(atum.matrix_allowance_identity_bind(current_setting('g390.owner')::uuid,'google',
  current_setting('g390.key')::bytea)->>'state','bound','the verified identity binds');
select is((select company from ledger.company_starter_claims where identity_key=current_setting('g390.key')::bytea),
  current_setting('g390.real_co')::uuid,'the one starter claim lands on the earliest live company');
select is((atum_private.company_wallet_balances_v2(current_setting('g390.real_co')::uuid)->>'promo')::bigint,
  20000*1000000::bigint,'the real company holds the 20,000 starter Protons');
select ok(not exists(select 1 from ledger.principal_accounts where principal=current_setting('g390.test_co')::uuid),
  'the retired test company gets no wallet and no Protons');
select is((select reference from ledger.operations where idempotency_key='company-starter:'||repeat('90',32)),
  'company_starter','the starter keeps its own ledger reason');
select is((atum.company_operator_funding_plan(current_setting('g390.real_co')::uuid)->'starter')-'candidate',
  jsonb_build_object('creatorBound',true,'claimed',true,'claimCompany',current_setting('g390.real_co'),
    'claimedByThisCompany',true,'target',null,'targetIsThisCompany',false,'provisional',false),
  'after the bind the plan reports the actual claim and no further target');

-- Cross-account: the claim follows the verified identity, and the plan says so.
select set_config('g390.acct_x',atum.matrix_resolve_principal(current_setting('g390.issuer'),'acct-x')->>'principal',true);
select set_config('g390.acct_y',atum.matrix_resolve_principal(current_setting('g390.issuer'),'acct-y')->>'principal',true);
select set_config('g390.xc',atum.company_workspace_command_v11(current_setting('g390.acct_x')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','X Company'))#>>'{company,id}',true);
select set_config('g390.yc',atum.company_workspace_command_v11(current_setting('g390.acct_y')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Y Company'))#>>'{company,id}',true);
select atum.matrix_allowance_identity_bind(current_setting('g390.acct_y')::uuid,'email',decode(repeat('9a',32),'hex'));
select atum.matrix_allowance_identity_bind(current_setting('g390.acct_x')::uuid,'email',decode(repeat('9a',32),'hex'));
select is((atum.company_operator_funding_plan(current_setting('g390.xc')::uuid)->'starter')-'candidate',
  jsonb_build_object('creatorBound',true,'claimed',true,'claimCompany',current_setting('g390.yc'),
    'claimedByThisCompany',false,'target',null,'targetIsThisCompany',false,'provisional',false),
  'a second account of the same identity sees the claim on the other account''s company');
select is((atum_private.company_wallet_balances_v2(current_setting('g390.xc')::uuid)->>'available')::bigint,0::bigint,
  'and its own company gets nothing');

-- ── Owner-approved grant ────────────────────────────────────────────────────
select set_config('g390.grant_req',gen_random_uuid()::text,true);
select set_config('g390.grant',atum.company_operator_grant_promo('op:test',current_setting('g390.grant_req')::uuid,
  current_setting('g390.real_co')::uuid,80000*1000000::bigint,'owner D1: SKINEXA is a real company')::text,true);
select is((current_setting('g390.grant')::jsonb#>>'{balances,available}')::bigint,100000*1000000::bigint,
  'starter plus owner grant total 100,000 Protons');
select is((select reference from ledger.operations
  where id=(current_setting('g390.grant')::jsonb->>'operation')::uuid),'company_owner_grant',
  'the owner grant has a ledger reason distinct from the starter');
select is((select row(operator,amount,note)::text from ledger.company_operator_grants
  where request=current_setting('g390.grant_req')::uuid),
  '(op:test,80000000000,"owner D1: SKINEXA is a real company")','the receipt records operator, amount and note');
select is(atum.company_operator_grant_promo('op:test',current_setting('g390.grant_req')::uuid,
  current_setting('g390.real_co')::uuid,80000*1000000::bigint,'owner D1: SKINEXA is a real company')->>'operation',
  current_setting('g390.grant')::jsonb->>'operation','a rerun replays the same ledger operation');
select is((atum_private.company_wallet_balances_v2(current_setting('g390.real_co')::uuid)->>'available')::bigint,
  100000*1000000::bigint,'a replay moves no further Protons');
select throws_ok(format('select atum.company_operator_grant_promo(%L,%L,%L,%s,%L)',
  'op:test',current_setting('g390.grant_req'),current_setting('g390.real_co'),70000*1000000::bigint,
  'owner D1: SKINEXA is a real company'),'PT409','matrix_request_conflict',
  'the same request with another amount conflicts');
select throws_ok(format('select atum.company_operator_grant_promo(%L,%L,%L,%s,%L)',
  'op:test',gen_random_uuid(),current_setting('g390.real_co'),100001*1000000::bigint,'too much'),
  'P0001','matrix_invalid','one grant is capped at 100,000 Protons');
select throws_ok(format('select atum.company_operator_grant_promo(%L,%L,%L,%s,%L)',
  'op:test',gen_random_uuid(),current_setting('g390.test_co'),1,'retired'),
  'P0001','matrix_denied','a retired company cannot receive a grant');
select throws_ok(format('select atum.company_operator_grant_promo(%L,%L,%L,%s,%L)',
  'op:test',gen_random_uuid(),current_setting('g390.owner'),1,'a person'),
  'P0001','matrix_denied','a person is not a company wallet');

-- ── Reversal ────────────────────────────────────────────────────────────────
select set_config('g390.small_req',gen_random_uuid()::text,true);
select atum.company_operator_grant_promo('op:test',current_setting('g390.small_req')::uuid,
  current_setting('g390.real_co')::uuid,5*1000000::bigint,'mistaken extra');
select is((atum.company_operator_grant_reverse('op:test',current_setting('g390.small_req')::uuid,'undo mistaken extra')
  #>>'{balances,available}')::bigint,100000*1000000::bigint,'a reversal returns the wallet to its prior total');
select is(atum.company_operator_grant_reverse('op:test',current_setting('g390.small_req')::uuid,'undo mistaken extra')
  ->>'replayed','true','a repeated reversal replays');
select ok((atum.company_operator_funding_plan(current_setting('g390.real_co')::uuid)->'ownerGrants')
  @> jsonb_build_array(jsonb_build_object('request',current_setting('g390.small_req'),'reversed',true)),
  'the plan lists the reversed grant');
-- Spent Protons cannot be reversed, even when later credit refills the wallet.
select set_config('g390.spent_req',gen_random_uuid()::text,true);
select atum.company_operator_grant_promo('op:test',current_setting('g390.spent_req')::uuid,
  current_setting('g390.shared_co')::uuid,10*1000000::bigint,'to be spent');
select ledger._move(gen_random_uuid(),'settle_usage','g390-spend',array[ledger._tr(
  (select promo from ledger.principal_accounts where principal=current_setting('g390.shared_co')::uuid),
  ledger._system('usage'),4*1000000::bigint)]);
select throws_ok(format('select atum.company_operator_grant_reverse(%L,%L,%L)',
  'op:test',current_setting('g390.spent_req'),'too late'),'P0001','company_grant_spent',
  'a grant whose wallet was spent from since cannot be reversed');
select atum.company_operator_grant_promo('op:test',gen_random_uuid(),
  current_setting('g390.shared_co')::uuid,20*1000000::bigint,'later top-up');
select is((atum_private.company_wallet_balances_v2(current_setting('g390.shared_co')::uuid)->>'available')::bigint,
  26*1000000::bigint,'later credit makes the balance cover the first grant again');
select throws_ok(format('select atum.company_operator_grant_reverse(%L,%L,%L)',
  'op:test',current_setting('g390.spent_req'),'too late'),'P0001','company_grant_spent',
  'a refilled balance still cannot reverse a grant that was spent from');
select is((atum_private.company_wallet_balances_v2(current_setting('g390.shared_co')::uuid)->>'available')::bigint,
  26*1000000::bigint,'the refused reversals moved nothing');
-- A hold for a running answer counts as leaving the wallet (a wallet with no earlier outflow).
select set_config('g390.held_req',gen_random_uuid()::text,true);
select atum.company_operator_grant_promo('op:test',current_setting('g390.held_req')::uuid,
  current_setting('g390.xc')::uuid,3*1000000::bigint,'to be held');
-- The same hold a Company AI answer opens (0323: ledger._hold over company_ledger_accounts).
select ledger._hold(current_setting('g390.xc')::uuid,1*1000000::bigint,'usage','g390-hold',
  atum_private.company_ledger_accounts(current_setting('g390.xc')::uuid));
select throws_ok(format('select atum.company_operator_grant_reverse(%L,%L,%L)',
  'op:test',current_setting('g390.held_req'),'held'),'P0001','company_grant_spent',
  'a hold placed after the grant blocks its reversal');
select throws_ok(format('select atum.company_operator_grant_reverse(%L,%L,%L)',
  'op:test',gen_random_uuid(),'unknown'),'P0001','matrix_not_found','an unknown grant request is refused');
select throws_ok(format('select atum.company_operator_retire(%L,%L,%L,%L)',
  'op:test',gen_random_uuid(),current_setting('g390.real_co'),'retire funded'),'P0001','company_wallet_not_empty',
  'a funded company is never retired by the operator path');

-- ── The app's leave cannot strand a funded wallet (through the real v1.1 command) ──
create temporary table g390_before on commit drop as
  select (atum_private.company_wallet_balances_v2(current_setting('g390.real_co')::uuid)->>'available')::bigint available,
    (select generation from atum_private.company_workspaces where principal=current_setting('g390.real_co')::uuid) generation;
select throws_ok(format('select atum.company_workspace_command_v11(%L,%L,%L,%L::jsonb)',
  current_setting('g390.owner'),'leave',current_setting('g390.real_co'),jsonb_build_object('requestId',gen_random_uuid())),
  'PT409','company_wallet_not_empty','the last member cannot leave (and retire) a funded company');
select ok((select w.retired_at is null and w.generation=b.generation
    and (atum_private.company_wallet_balances_v2(w.principal)->>'available')::bigint=b.available
  from atum_private.company_workspaces w, g390_before b where w.principal=current_setting('g390.real_co')::uuid)
  and (select state from atum_private.company_memberships where company=current_setting('g390.real_co')::uuid
    and member=current_setting('g390.owner')::uuid)='active'
  and not exists(select 1 from atum_private.company_channels where company=current_setting('g390.real_co')::uuid
    and state='archived'),
  'the refused leave changed nothing: live, owner active, channels open, balance unchanged');
-- Held only: available 0, a running answer holding the rest.
select set_config('g390.hold_owner',atum.matrix_resolve_principal(current_setting('g390.issuer'),'hold-owner')->>'principal',true);
select set_config('g390.hold_co',atum.company_workspace_command_v11(current_setting('g390.hold_owner')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Held Company'))#>>'{company,id}',true);
select atum.company_operator_grant_promo('op:test',gen_random_uuid(),current_setting('g390.hold_co')::uuid,
  2*1000000::bigint,'to be held');
select ledger._hold(current_setting('g390.hold_co')::uuid,2*1000000::bigint,'usage','g390-hold-all',
  atum_private.company_ledger_accounts(current_setting('g390.hold_co')::uuid));
select is((atum_private.company_wallet_balances_v2(current_setting('g390.hold_co')::uuid)->>'available')::bigint,0::bigint,
  'seed: everything in the wallet is held by a running answer');
select throws_ok(format('select atum.company_workspace_command_v11(%L,%L,%L,%L::jsonb)',
  current_setting('g390.hold_owner'),'leave',current_setting('g390.hold_co'),jsonb_build_object('requestId',gen_random_uuid())),
  'PT409','company_wallet_not_empty','an open hold alone also blocks the retiring leave');
-- A member who is not the last one may still leave a funded company.
select lives_ok(format('select atum.company_workspace_command_v11(%L,%L,%L,%L::jsonb)',
  current_setting('g390.owner'),'leave',current_setting('g390.shared_co'),jsonb_build_object('requestId',gen_random_uuid())),
  'a non-last member''s leave of a funded company is accepted');
select ok((select state in ('revoking','removed') from atum_private.company_memberships
  where company=current_setting('g390.shared_co')::uuid and member=current_setting('g390.owner')::uuid)
  and (select retired_at is null from atum_private.company_workspaces where principal=current_setting('g390.shared_co')::uuid),
  'a non-last member leaves a funded company as before; it stays live');
-- An empty company retires on its last member's leave exactly as before.
select set_config('g390.empty_owner',atum.matrix_resolve_principal(current_setting('g390.issuer'),'empty-owner')->>'principal',true);
select set_config('g390.empty_co',atum.company_workspace_command_v11(current_setting('g390.empty_owner')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Empty Company'))#>>'{company,id}',true);
select lives_ok(format('select atum.company_workspace_command_v11(%L,%L,%L,%L::jsonb)',
  current_setting('g390.empty_owner'),'leave',current_setting('g390.empty_co'),jsonb_build_object('requestId',gen_random_uuid())),
  'the last member leaves an empty company');
select ok((select retired_at is not null from atum_private.company_workspaces where principal=current_setting('g390.empty_co')::uuid)
  and not exists(select 1 from atum_private.company_channels where company=current_setting('g390.empty_co')::uuid
    and state<>'archived'),
  'an empty company still retires and archives its channels on the last leave');

select ok((select bool_and(ok) from ledger.check_invariants() where check_name<>'holds_resolved_within_1h'),
  'the Proton ledger stays balanced through retire, starter, owner grant and reversal');

select * from finish();
rollback;
