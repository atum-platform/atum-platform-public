begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select no_plan();

-- C5 is service-only, and its private policy, request and audience records are
-- never a second client-readable company surface.
select ok((select bool_and(relrowsecurity) from pg_class
  where oid = any(array['atum_private.company_funding_policy'::regclass,
    'atum_private.company_funding_changes'::regclass,
    'atum_private.company_funding_reservations'::regclass])),
  'company funding records keep RLS enabled');
select ok(not has_table_privilege('service_role', 'atum_private.company_funding_policy', 'SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('ledger_service', 'atum_private.company_funding_changes', 'SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('authenticated', 'atum_private.company_funding_reservations', 'SELECT,INSERT,UPDATE,DELETE'),
  'company funding records stay private to their authority');
select ok(has_function_privilege('service_role', 'atum.company_wallet(uuid,uuid)', 'EXECUTE')
  and has_function_privilege('service_role', 'atum.company_funding_configure(uuid,uuid,uuid,boolean,bigint)', 'EXECUTE')
  and has_function_privilege('service_role', 'atum.company_funding_credit(uuid,bigint,text,uuid)', 'EXECUTE')
  and has_function_privilege('service_role', 'atum.company_funding_reserve(uuid,uuid,uuid,bigint,uuid,bigint)', 'EXECUTE')
  and has_function_privilege('service_role', 'atum.company_funding_check(uuid)', 'EXECUTE')
  and has_function_privilege('service_role', 'atum.company_funding_settle(uuid,bigint)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'atum.company_funding_reserve(uuid,uuid,uuid,bigint,uuid,bigint)', 'EXECUTE')
  and not has_function_privilege('ledger_service', 'atum.company_funding_credit(uuid,bigint,text,uuid)', 'EXECUTE')
  and not has_function_privilege('service_role', 'atum_private.company_ledger_accounts(uuid)', 'EXECUTE'),
  'only the platform service may use company funding entry points');
select ok(not has_function_privilege('ledger_service',f,'EXECUTE')
  and not has_function_privilege('anon',f,'EXECUTE') and not has_function_privilege('authenticated',f,'EXECUTE')
  and not has_function_privilege('public',f,'EXECUTE'),f||' has no independent financial service grant') from unnest(array[
  'atum.company_wallet(uuid,uuid)','atum.company_funding_configure(uuid,uuid,uuid,boolean,bigint)',
  'atum.company_funding_credit(uuid,bigint,text,uuid)','atum.company_funding_reserve(uuid,uuid,uuid,bigint,uuid,bigint)',
  'atum.company_funding_check(uuid)','atum.company_funding_settle(uuid,bigint)']) f;

select set_config('cf.admin', atum.matrix_resolve_principal('https://company-funding.test/', 'admin')->>'principal', true);
select set_config('cf.member', atum.matrix_resolve_principal('https://company-funding.test/', 'member')->>'principal', true);
select set_config('cf.other_admin', atum.matrix_resolve_principal('https://company-funding.test/', 'other-admin')->>'principal', true);
select set_config('cf.invited', atum.matrix_resolve_principal('https://company-funding.test/', 'invited')->>'principal', true);
select set_config('cf.outsider', atum.matrix_resolve_principal('https://company-funding.test/', 'outsider')->>'principal', true);

select set_config('cf.company', atum.company_workspace_command(current_setting('cf.admin')::uuid, 'create', null,
  jsonb_build_object('requestId', gen_random_uuid(), 'displayName', 'Funding TAP'))#>>'{company,id}', true);
select atum.company_workspace_command(current_setting('cf.admin')::uuid, 'invite', current_setting('cf.company')::uuid,
  jsonb_build_object('requestId', gen_random_uuid(), 'memberPrincipal', current_setting('cf.member'), 'role', 'member'));
select set_config('cf.member_invitation', atum.company_workspace_command(current_setting('cf.member')::uuid, 'list', null, '{}')#>>'{invitations,0,id}', true);
select lives_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)', current_setting('cf.member'), 'accept', current_setting('cf.company'),
  jsonb_build_object('requestId', gen_random_uuid(), 'invitationId', current_setting('cf.member_invitation'))::text),
  'a member is accepted before roster authority is considered');
select atum.company_workspace_command(current_setting('cf.admin')::uuid, 'invite', current_setting('cf.company')::uuid,
  jsonb_build_object('requestId', gen_random_uuid(), 'memberPrincipal', current_setting('cf.other_admin'), 'role', 'admin'));
select set_config('cf.other_admin_invitation', atum.company_workspace_command(current_setting('cf.other_admin')::uuid, 'list', null, '{}')#>>'{invitations,0,id}', true);
select lives_ok(format('select atum.company_workspace_command(%L,%L,%L,%L)', current_setting('cf.other_admin'), 'accept', current_setting('cf.company'),
  jsonb_build_object('requestId', gen_random_uuid(), 'invitationId', current_setting('cf.other_admin_invitation'))::text),
  'a second administrator is accepted without becoming a project member');
select atum.company_workspace_command(current_setting('cf.admin')::uuid, 'invite', current_setting('cf.company')::uuid,
  jsonb_build_object('requestId', gen_random_uuid(), 'memberPrincipal', current_setting('cf.invited'), 'role', 'member'));
select set_config('cf.project_view', atum.company_workspace_command(current_setting('cf.admin')::uuid, 'create-project', current_setting('cf.company')::uuid,
  jsonb_build_object('requestId', gen_random_uuid(), 'displayName', 'Funding Project'))::text, true);
select set_config('cf.project', current_setting('cf.project_view')::jsonb#>>'{projects,0,id}', true);
select set_config('cf.generation', current_setting('cf.project_view')::jsonb#>>'{company,authorityGeneration}', true);
select throws_ok(format('select atum.company_wallet(null,%L)',current_setting('cf.company')),'matrix_denied','null actor cannot read a company wallet');
select throws_ok(format('select atum.company_funding_configure(%L,%L,null,true,1)',current_setting('cf.admin'),current_setting('cf.company')),
  'matrix_invalid','null policy intent cannot authorize spending');
select throws_ok(format('select atum.company_funding_credit(%L,1,%L,null)',current_setting('cf.company'),'null-credit'),
  'matrix_invalid','null credit intent cannot mint funds');
select throws_ok(format('select atum.company_funding_reserve(%L,%L,%L,%L,null,1)',current_setting('cf.admin'),current_setting('cf.company'),
  current_setting('cf.project'),current_setting('cf.generation')),'matrix_invalid','null reservation intent cannot hold funds');
select throws_ok('select atum.company_funding_check(null)','matrix_denied','null reservation cannot admit execution');
select throws_ok('select atum.company_funding_settle(null,null)','matrix_invalid','null settlement cannot move funds');

select is(atum.company_wallet(current_setting('cf.admin')::uuid, current_setting('cf.company')::uuid)->'balances',
  jsonb_build_object('paid', 0, 'earned', 0, 'promo', 0, 'held', 0, 'available', 0),
  'an untouched company has a real zero balance');
-- 0395: a company's first admitted human member gets a private Chief of Staff,
-- and with it the default funding policy (default automatic; the wallet still
-- starts at zero, so nothing is spent until someone tops it up).
select is(atum.company_wallet(current_setting('cf.admin')::uuid, current_setting('cf.company')::uuid)->'funding',
  case when exists (select 1 from atum_private.company_private_cos_pairs where company = current_setting('cf.company')::uuid)
    and exists (select 1 from atum_private.matrix_model_policy where singleton and active)
  then jsonb_build_object('enabled', true, 'revision', 1, 'taskLimit',
    (select coalesce(d.model_ceiling_micro_protons, c.max_turn_micro_protons)
       from atum_private.matrix_model_policy m
       join atum_private.matrix_model_catalog c on c.alias = m.default_alias and c.active
       left join atum_private.cloud_dispatch_policy d on d.singleton and d.active
      where m.singleton and m.active))
  else jsonb_build_object('enabled', false, 'taskLimit', null, 'revision', 0) end,
  'an untouched company has only the default policy its private Chief of Staff pair creates');
select throws_ok(format('select atum.company_wallet(%L,%L)', current_setting('cf.member'), current_setting('cf.company')),
  'matrix_denied', 'a member cannot read the company wallet');
select throws_ok(format('select atum.company_wallet(%L,%L)', current_setting('cf.invited'), current_setting('cf.company')),
  'matrix_denied', 'an invitation is not wallet authority');
select throws_ok(format('select atum.company_wallet(%L,%L)', current_setting('cf.outsider'), current_setting('cf.company')),
  'matrix_denied', 'an outsider cannot read the company wallet');

-- The personal ledger and cloud admission keep their original human-only gates.
select throws_ok(format('select ledger.topup(%L,1,%L,%L)', current_setting('cf.company'), 'company-as-personal-topup', 'company-as-personal-topup'),
  'P0001', 'ledger_unknown_principal', 'personal topup still rejects an organization');
select throws_ok(format('select ledger.hold(%L,1,%L,%L)', current_setting('cf.company'), 'usage', 'company-as-personal-hold'),
  'P0001', 'ledger_unknown_principal', 'personal hold still rejects an organization');
select throws_ok(format('select ledger.balances(%L)', current_setting('cf.company')),
  'P0001', 'ledger_unknown_principal', 'personal balance reads still reject an organization');
select throws_ok(format('select ledger.grant_promo(%L,1,%L,%L)', current_setting('cf.company'), 'company-promo', gen_random_uuid()),
  'P0001', 'ledger_unknown_principal', 'personal promotional grants still reject an organization');
select throws_ok(format('select atum.matrix_wallet(%L)', current_setting('cf.company')),
  'matrix_denied', 'the personal Matrix wallet still rejects an organization');
select throws_ok(format('select atum_private.cloud_owner(%L)', current_setting('cf.company')),
  'P0001', 'cloud_denied', 'cloud ownership still rejects an organization');

select set_config('cf.config_enabled', gen_random_uuid()::text, true);
select atum.company_funding_configure(current_setting('cf.admin')::uuid, current_setting('cf.company')::uuid,
  current_setting('cf.config_enabled')::uuid, true, 500);
select throws_ok(format('select atum.company_funding_reserve(%L,%L,%L,%L,%L,100)', current_setting('cf.admin'), current_setting('cf.company'),
  current_setting('cf.project'), current_setting('cf.generation'), gen_random_uuid()),
  'P0001', 'ledger_insufficient_protons', 'an enabled company cannot fall through to an employee wallet');
select ok(not exists(select 1 from ledger.principal_accounts
  where principal in (current_setting('cf.admin')::uuid, current_setting('cf.member')::uuid, current_setting('cf.other_admin')::uuid)),
  'company funding never opens employee ledger accounts');

select set_config('cf.credit_request', gen_random_uuid()::text, true);
select set_config('cf.payment_reference', 'company-payment-' || gen_random_uuid()::text, true);
create temporary table company_credit on commit drop as
  select atum.company_funding_credit(current_setting('cf.company')::uuid, 1000, current_setting('cf.payment_reference'), current_setting('cf.credit_request')::uuid) result;
select is(atum.company_funding_credit(current_setting('cf.company')::uuid, 1000, current_setting('cf.payment_reference'), current_setting('cf.credit_request')::uuid),
  (select result from company_credit), 'an exact company credit replay moves money once');
select is(((select result from company_credit)->'balances'->>'paid')::bigint, 1000::bigint,
  'a trusted company credit reaches only the company paid bucket');
select throws_ok(format('select atum.company_funding_credit(%L,1001,%L,%L)', current_setting('cf.company'), current_setting('cf.payment_reference'), current_setting('cf.credit_request')),
  'P0001', 'ledger_idempotency_conflict', 'a changed credit request conflicts before a second transfer');
select throws_ok(format('select atum.company_funding_credit(%L,1,%L,%L)', current_setting('cf.company'), current_setting('cf.payment_reference'), gen_random_uuid()),
  'P0001', 'ledger_duplicate_reference', 'the global verified payment reference cannot credit twice');
select throws_ok(format('select atum.company_funding_credit(%L,1,%L,%L)', current_setting('cf.admin'), 'human-company-credit', gen_random_uuid()),
  'matrix_denied', 'the company credit path accepts only a registered organization');

select throws_ok(format('select atum.company_funding_reserve(%L,%L,%L,%L,%L,501)', current_setting('cf.admin'), current_setting('cf.company'),
  current_setting('cf.project'), current_setting('cf.generation'), gen_random_uuid()),
  'matrix_denied', 'the company task ceiling is enforced');
select throws_ok(format('select atum.company_funding_reserve(%L,%L,%L,%L,%L,100)', current_setting('cf.other_admin'), current_setting('cf.company'),
  current_setting('cf.project'), current_setting('cf.generation'), gen_random_uuid()),
  'matrix_denied', 'an administrator outside the explicit project roster cannot reserve');
select set_config('cf.member_roster_view', atum.company_workspace_command(current_setting('cf.admin')::uuid, 'project-member', current_setting('cf.company')::uuid,
  jsonb_build_object('requestId', gen_random_uuid(), 'projectId', current_setting('cf.project'), 'memberPrincipal', current_setting('cf.member'), 'included', true))::text, true);
select set_config('cf.current_generation', current_setting('cf.member_roster_view')::jsonb#>>'{company,authorityGeneration}', true);
select throws_ok(format('select atum.company_funding_reserve(%L,%L,%L,%L,%L,100)', current_setting('cf.member'), current_setting('cf.company'),
  current_setting('cf.project'), current_setting('cf.current_generation'), gen_random_uuid()),
  'matrix_denied', 'a rostered non-admin cannot reserve company funding');
select throws_ok(format('select atum.company_funding_reserve(%L,%L,%L,%L,%L,100)', current_setting('cf.invited'), current_setting('cf.company'),
  current_setting('cf.project'), current_setting('cf.current_generation'), gen_random_uuid()),
  'matrix_denied', 'an invited person cannot reserve company funding');
select throws_ok(format('select atum.company_funding_reserve(%L,%L,%L,%L,%L,100)', current_setting('cf.outsider'), current_setting('cf.company'),
  current_setting('cf.project'), current_setting('cf.current_generation'), gen_random_uuid()),
  'matrix_denied', 'an outsider cannot reserve company funding');
select throws_ok(format('select atum.company_funding_reserve(%L,%L,%L,%L,%L,100)', current_setting('cf.admin'), current_setting('cf.company'),
  current_setting('cf.project'), current_setting('cf.generation'), gen_random_uuid()),
  'matrix_denied', 'a stale C1 audience generation cannot reserve');

select set_config('cf.reserve_one_request', gen_random_uuid()::text, true);
create temporary table reservation_one on commit drop as
  select atum.company_funding_reserve(current_setting('cf.admin')::uuid, current_setting('cf.company')::uuid,
    current_setting('cf.project')::uuid, current_setting('cf.current_generation')::bigint,
    current_setting('cf.reserve_one_request')::uuid, 200) result;
select is(atum.company_funding_reserve(current_setting('cf.admin')::uuid, current_setting('cf.company')::uuid,
  current_setting('cf.project')::uuid, current_setting('cf.current_generation')::bigint,
  current_setting('cf.reserve_one_request')::uuid, 200), (select result from reservation_one),
  'an exact reserve replay returns its original company hold');
select is((select count(*) from atum_private.company_funding_reservations
  where actor=current_setting('cf.admin')::uuid and request=current_setting('cf.reserve_one_request')::uuid), 1::bigint,
  'an exact reserve replay creates one reservation and hold');
select is((select h.principal from ledger.holds h join atum_private.company_funding_reservations r on r.hold=h.id
  where r.id=((select result from reservation_one)->>'reservationId')::uuid), current_setting('cf.company')::uuid,
  'the reserved hold payer is the company, never its administrator');
select throws_ok(format('select atum.company_funding_reserve(%L,%L,%L,%L,%L,201)', current_setting('cf.admin'), current_setting('cf.company'),
  current_setting('cf.project'), current_setting('cf.current_generation'), current_setting('cf.reserve_one_request')),
  'PT409', 'matrix_request_conflict', 'a changed reserve request cannot alter its payer allocation');
select is(atum.company_funding_check(((select result from reservation_one)->>'reservationId')::uuid)->>'state', 'reserved',
  'a current policy and roster authorize the open company reservation');

select throws_ok(format('select atum.company_funding_settle(%L,201)', (select result from reservation_one)->>'reservationId'),
  'matrix_invalid', 'settlement cannot exceed the stored company ceiling');
select is(atum.company_funding_settle(((select result from reservation_one)->>'reservationId')::uuid, 120)->>'charged', '120',
  'settlement charges no more than the company reservation ceiling');
select is(atum.company_funding_settle(((select result from reservation_one)->>'reservationId')::uuid, 120)->>'state', 'closed',
  'an exact settlement retry is a durable no-op');
select throws_ok(format('select atum.company_funding_settle(%L,121)', (select result from reservation_one)->>'reservationId'),
  'PT409', 'matrix_request_conflict', 'a changed receipt cannot replace a closed company charge');
select is(atum.company_funding_check(((select result from reservation_one)->>'reservationId')::uuid)->>'state', 'closed',
  'a closed hold is never execution admission even while policy and membership remain current');

-- A policy revision and then membership revocation each invalidate admission of an
-- otherwise paid hold. Recovery settlement remains financial, not authority reuse.
select atum.company_funding_configure(current_setting('cf.admin')::uuid, current_setting('cf.company')::uuid, gen_random_uuid(), false, 500);
select throws_ok(format('select atum.company_funding_check(%L)', (select result from reservation_one)->>'reservationId'),
  'matrix_denied', 'a disabled policy keeps even a closed reservation unavailable');
select atum.company_funding_configure(current_setting('cf.admin')::uuid, current_setting('cf.company')::uuid, gen_random_uuid(), true, 500);
select set_config('cf.reserve_two_request', gen_random_uuid()::text, true);
create temporary table reservation_two on commit drop as
  select atum.company_funding_reserve(current_setting('cf.admin')::uuid, current_setting('cf.company')::uuid,
    current_setting('cf.project')::uuid, current_setting('cf.current_generation')::bigint,
    current_setting('cf.reserve_two_request')::uuid, 150) result;
select atum.company_funding_configure(current_setting('cf.admin')::uuid, current_setting('cf.company')::uuid, gen_random_uuid(), false, 500);
select throws_ok(format('select atum.company_funding_check(%L)', (select result from reservation_two)->>'reservationId'),
  'matrix_denied', 'a policy revision revokes an otherwise open paid reservation');
select is(atum.company_funding_reserve(current_setting('cf.admin')::uuid,current_setting('cf.company')::uuid,
  current_setting('cf.project')::uuid,current_setting('cf.current_generation')::bigint,
  current_setting('cf.reserve_two_request')::uuid,150)->>'reservationId',
  (select result from reservation_two)->>'reservationId','an exact retry after policy revocation recovers its immutable reservation');
select is(atum.company_funding_reserve(current_setting('cf.admin')::uuid,current_setting('cf.company')::uuid,
  current_setting('cf.project')::uuid,current_setting('cf.current_generation')::bigint,
  current_setting('cf.reserve_two_request')::uuid,150)->>'state','revoked','policy-revoked replay never re-admits work');
select is(atum.company_funding_settle(((select result from reservation_two)->>'reservationId')::uuid, 0)->>'state', 'closed',
  'trusted settlement can recover a hold after policy revocation');
select atum.company_funding_configure(current_setting('cf.admin')::uuid, current_setting('cf.company')::uuid, gen_random_uuid(), true, 500);
select set_config('cf.reserve_three_request', gen_random_uuid()::text, true);
create temporary table reservation_three on commit drop as
  select atum.company_funding_reserve(current_setting('cf.admin')::uuid, current_setting('cf.company')::uuid,
    current_setting('cf.project')::uuid, current_setting('cf.current_generation')::bigint,
    current_setting('cf.reserve_three_request')::uuid, 150) result;
update ledger.holds set created_at=clock_timestamp()-interval '100 years'
  where id=(select r.hold from atum_private.company_funding_reservations r where r.id=((select result from reservation_three)->>'reservationId')::uuid);
select is(ledger.settle_stale_usage_hold(interval '5 minutes'),
  (select r.hold from atum_private.company_funding_reservations r where r.id=((select result from reservation_three)->>'reservationId')::uuid),
  'the conservative stale ledger recovery closes the stored company hold');
select is(atum.company_funding_check(((select result from reservation_three)->>'reservationId')::uuid)->>'state', 'closed',
  'a stale-settled company hold cannot authorize execution');

select set_config('cf.recovery_request',gen_random_uuid()::text,true);
create temporary table reservation_recovery on commit drop as
  select atum.company_funding_reserve(current_setting('cf.admin')::uuid,current_setting('cf.company')::uuid,
    current_setting('cf.project')::uuid,current_setting('cf.current_generation')::bigint,
    current_setting('cf.recovery_request')::uuid,50) result;
select set_config('cf.changed_view',atum.company_workspace_command(current_setting('cf.admin')::uuid,'create-project',
  current_setting('cf.company')::uuid,jsonb_build_object('requestId',gen_random_uuid(),'displayName','Unrelated project'))::text,true);
select is(atum.company_funding_reserve(current_setting('cf.admin')::uuid,current_setting('cf.company')::uuid,
  current_setting('cf.project')::uuid,current_setting('cf.current_generation')::bigint,
  current_setting('cf.reserve_three_request')::uuid,150)->>'state','closed',
  'recovery preserves an already closed outcome after its audience generation changes');
select is(atum.company_funding_reserve(current_setting('cf.admin')::uuid,current_setting('cf.company')::uuid,
  current_setting('cf.project')::uuid,current_setting('cf.current_generation')::bigint,
  current_setting('cf.recovery_request')::uuid,50)->>'reservationId',(select result from reservation_recovery)->>'reservationId',
  'a lost reservation reply is recoverable after an unrelated C1 generation change');
select is(atum.company_funding_reserve(current_setting('cf.admin')::uuid,current_setting('cf.company')::uuid,
  current_setting('cf.project')::uuid,current_setting('cf.current_generation')::bigint,
  current_setting('cf.recovery_request')::uuid,50)->>'state','revoked','the recovered stale audience cannot authorize work');
select throws_ok(format('select atum.company_funding_check(%L)',(select result from reservation_recovery)->>'reservationId'),
  'matrix_denied','the normal admission check continues to deny the recovered stale audience');
select is(atum.company_funding_settle(((select result from reservation_recovery)->>'reservationId')::uuid,0)->>'charged','0',
  'recovery can release an unused reservation whose reply was lost');
select set_config('cf.current_generation',current_setting('cf.changed_view')::jsonb#>>'{company,authorityGeneration}',true);

create temporary table reservation_released on commit drop as
  select atum.company_funding_reserve(current_setting('cf.admin')::uuid,current_setting('cf.company')::uuid,
    current_setting('cf.project')::uuid,current_setting('cf.current_generation')::bigint,gen_random_uuid(),25) result;
select ledger.release((select hold from atum_private.company_funding_reservations
  where id=((select result from reservation_released)->>'reservationId')::uuid),'released-'||gen_random_uuid()::text);
select is(atum.company_funding_settle(((select result from reservation_released)->>'reservationId')::uuid,0)->>'state','closed',
  'a released hold is a recoverable closed financial outcome');
select throws_ok(format('select atum.company_funding_settle(%L,1)',(select result from reservation_released)->>'reservationId'),
  'PT409','matrix_request_conflict','a receipt cannot charge a released hold');

select set_config('cf.reserve_four_request', gen_random_uuid()::text, true);
create temporary table reservation_four on commit drop as
  select atum.company_funding_reserve(current_setting('cf.admin')::uuid, current_setting('cf.company')::uuid,
    current_setting('cf.project')::uuid, current_setting('cf.current_generation')::bigint,
    current_setting('cf.reserve_four_request')::uuid, 200) result;
-- 0277: the creator is the company's one owner and cannot be removed while others remain, so
-- ownership moves to the other administrator before the original administrator is revoked.
select lives_ok(format('select atum.company_admin_command(%L,%L,%L,null,%L)', current_setting('cf.admin'), 'transfer-owner',
  current_setting('cf.company'), jsonb_build_object('requestId', gen_random_uuid(),
    'targetMemberRef', atum_private.company_member_ref(current_setting('cf.company')::uuid, current_setting('cf.other_admin')::uuid),
    'expectedAuthorityGeneration', (select generation from atum_private.company_workspaces
      where principal = current_setting('cf.company')::uuid))::text),
  'the owner hands the company to the other administrator');
select is(atum.company_workspace_command(current_setting('cf.other_admin')::uuid, 'remove-member', current_setting('cf.company')::uuid,
  jsonb_build_object('requestId', gen_random_uuid(), 'memberPrincipal', current_setting('cf.admin')))->>'state', 'revoking',
  'the original administrator can be revoked while another active admin remains');
select throws_ok(format('select atum.company_funding_check(%L)', (select result from reservation_four)->>'reservationId'),
  'matrix_denied', 'membership revocation invalidates an otherwise open reservation');
update atum.principals set state='suspended' where id in (current_setting('cf.admin')::uuid, current_setting('cf.company')::uuid);
select is(atum.company_funding_credit(current_setting('cf.company')::uuid,1000,current_setting('cf.payment_reference'),
  current_setting('cf.credit_request')::uuid),(select result from company_credit),'verified credit replay remains recoverable after suspension');
select is(atum.company_funding_reserve(current_setting('cf.admin')::uuid,current_setting('cf.company')::uuid,
  current_setting('cf.project')::uuid,current_setting('cf.current_generation')::bigint,
  current_setting('cf.reserve_four_request')::uuid,200)->>'reservationId',(select result from reservation_four)->>'reservationId',
  'revoked and suspended actors retain service-only recovery of their original reservation');
select is(atum.company_funding_reserve(current_setting('cf.admin')::uuid,current_setting('cf.company')::uuid,
  current_setting('cf.project')::uuid,current_setting('cf.current_generation')::bigint,
  current_setting('cf.reserve_four_request')::uuid,200)->>'state','revoked',
  'recovery for suspended actors cannot re-admit company work');
select is(atum.company_funding_settle(((select result from reservation_four)->>'reservationId')::uuid, 50)->>'charged', '50',
  'trusted settlement still closes the stored company hold after actor and payer suspension');
select ok((select bool_and(ok) from ledger.check_invariants() where check_name <> 'holds_resolved_within_1h'),
  'company credit, reservations and recovery preserve ledger invariants');

select * from finish();
rollback;
