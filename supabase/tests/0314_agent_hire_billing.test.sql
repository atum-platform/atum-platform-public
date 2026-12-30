begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select * from no_plan();

-- Hire from the third agent (0314): 60,000 Protons / 30 days, ledger-backed.
-- The first two agents are free; the third and later need a confirmed hire.
-- Existing (grandfathered) agents are free forever.

select has_function('atum','matrix_agent_create_begin',array['uuid','uuid','text','boolean'],'creation begin takes the hire confirmation');
select has_function('atum','agent_hire_renew',array['uuid','uuid','uuid'],'an explicit renew is exposed');
select has_function('atum','cloud_admission_reserve',array['uuid','uuid','jsonb','text','bigint','integer'],'admission still reserves');
select has_function('ledger','charge',array['uuid','bigint','text','text','text'],'ledger charge is exposed');
select ok(has_function_privilege('service_role','ledger.charge(uuid,bigint,text,text,text)','EXECUTE')
  and not has_function_privilege('public','ledger.charge(uuid,bigint,text,text,text)','EXECUTE'),
  'only the platform may charge a ledger account');
select is((select price_micro_protons from atum_private.agent_hire_policy where singleton),
  60000::bigint * 1000000, 'the fixed price uses the ledger unit: Protons times 1,000,000 micro-Protons');
select is((select count(*) from pg_proc p join pg_namespace n on n.oid=p.pronamespace
  where (n.nspname,p.proname) in (('atum_private','agent_seat_period_end'),('atum_private','agent_seat_paused'),
    ('atum_private','agent_seat_projection'),('atum_private','agent_hire_founder'),
    ('atum_private','agent_hire_required'),('atum_private','renew_agent_seat'),
    ('atum_private','agent_seat_cancel_on_retire'),('atum','agent_hire_renew'))
  and not exists (select 1 from unnest(coalesce(p.proconfig,'{}')) c where c like 'search_path=%pg_temp')), 0::bigint,
  'every function 0314 creates searches pg_temp last');

select set_config('test.issuer','https://hire.example',true);
select set_config('test.owner',(atum.matrix_resolve_principal('https://hire.example','owner')->>'principal'),true);
select set_config('test.poor',(atum.matrix_resolve_principal('https://hire.example','poor')->>'principal'),true);
select set_config('test.grand',(atum.matrix_resolve_principal('https://hire.example','grand')->>'principal'),true);
select set_config('test.finish',(atum.matrix_resolve_principal('https://hire.example','finish')->>'principal'),true);
create function pg_temp.agent_create_error(p_owner uuid,p_request uuid,p_name text,p_confirmed boolean)
returns jsonb language plpgsql as $$
declare v_state text; v_message text; v_detail text;
begin
  perform atum.matrix_agent_create_begin(p_owner,p_request,p_name,p_confirmed);
  return null;
exception when others then
  get stacked diagnostics v_state=returned_sqlstate,v_message=message_text,v_detail=pg_exception_detail;
  return jsonb_build_object('code',v_state,'message',v_message,'detail',v_detail::jsonb);
end $$;
select set_config('test.default',atum.matrix_assign_agent(current_setting('test.owner')::uuid,
  'https://hire.example','mas-owner','@owner:hire.example')::text,true);
select set_config('test.poor_default',atum.matrix_assign_agent(current_setting('test.poor')::uuid,
  'https://hire.example','mas-poor','@poor:hire.example')::text,true);
select set_config('test.grand_default',atum.matrix_assign_agent(current_setting('test.grand')::uuid,
  'https://hire.example','mas-grand','@grand:hire.example')::text,true);
select set_config('test.finish_default',atum.matrix_assign_agent(current_setting('test.finish')::uuid,
  'https://hire.example','mas-finish','@finish:hire.example')::text,true);

-- ── The first two are free ────────────────────────────────────────────────────
select is(atum_private.agent_hire_required(current_setting('test.owner')::uuid), false,
  'the default agent alone never requires a hire');

create temporary table second_begin on commit drop as select atum.matrix_agent_create_begin(
  current_setting('test.owner')::uuid,'31400000-0000-4000-8000-0000000000b2','Second') as r;
select is((select r->>'state' from second_begin),'create','the second agent begins without a hire');
select set_config('test.second',(atum.matrix_agent_create_finish(current_setting('test.owner')::uuid,
  '31400000-0000-4000-8000-0000000000b2','https://hire.example','mas-second',
  '@'||(select r->>'username' from second_begin)||':hire.example')->'agent'->>'principal'),true);
select is((select count(*) from atum.assistants where owner_principal=current_setting('test.owner')::uuid and status='active'),2::bigint,
  'the second agent is created free');
select is((select count(*) from atum_private.agent_hire_seats where owner=current_setting('test.owner')::uuid),0::bigint,
  'two agents mean no hire seat');

-- ── The predecessor's refusals win before billing ────────────────────────────
-- Fund the owner so these failures prove both refusal precedence and that a
-- rejected predecessor call cannot consume an otherwise chargeable hire.
select is((ledger.topup(current_setting('test.owner')::uuid, 60000000000, 'hire-topup', 'hire:topup:owner') -> 'balances' ->> 'paid')::bigint,
  60000000000::bigint, 'the owner tops up 60,000 Protons');
select throws_ok($$select atum.matrix_agent_create_begin(current_setting('test.owner')::uuid,
  '31400000-0000-4000-8000-0000000000a1',null,true)$$,'P0001','matrix_invalid',
  'an invalid name is refused before the hire gate past the free allowance');
select is((select count(*) from ledger.operations where kind='agent_hire'
    and principal=current_setting('test.owner')::uuid),0::bigint,
  'the invalid name creates no hire charge');
update atum.principals set state='suspended' where id=current_setting('test.owner')::uuid;
select throws_ok($$select atum.matrix_agent_create_begin(current_setting('test.owner')::uuid,
  '31400000-0000-4000-8000-0000000000a2','SuspendedThird',true)$$,'P0001','matrix_denied',
  'a suspended person is refused before the hire gate past the free allowance');
select is((select count(*) from ledger.operations where kind='agent_hire'
    and principal=current_setting('test.owner')::uuid),0::bigint,
  'the suspended person creates no hire charge');
update atum.principals set state='active' where id=current_setting('test.owner')::uuid;

-- Finish has the same rule. Start two requests while both are eligible as the
-- second agent, bind one, then prove invalid binding on the now-third pending
-- request wins over its unconfirmed-hire refusal.
create temporary table finish_pending on commit drop as select atum.matrix_agent_create_begin(
  current_setting('test.finish')::uuid,'31400000-0000-4000-8000-0000000000f2','FinishPending') as r;
create temporary table finish_second on commit drop as select atum.matrix_agent_create_begin(
  current_setting('test.finish')::uuid,'31400000-0000-4000-8000-0000000000f3','FinishSecond') as r;
select set_config('test.finish_second',(atum.matrix_agent_create_finish(current_setting('test.finish')::uuid,
  '31400000-0000-4000-8000-0000000000f3','https://hire.example','mas-finish-second',
  '@'||(select r->>'username' from finish_second)||':hire.example')->'agent'->>'principal'),true);
select throws_ok(format($$select atum.matrix_agent_create_finish(current_setting('test.finish')::uuid,
  '31400000-0000-4000-8000-0000000000f2','https://hire.example','mas-finish-pending',%L)$$,
  '@wrong:hire.example'),'P0001','matrix_invalid',
  'finish binding validation wins before the hire gate');
select is((select count(*) from ledger.operations where kind='agent_hire'
    and principal=current_setting('test.finish')::uuid),0::bigint,
  'a rejected finish creates no hire charge');

-- ── The third is refused without a confirmation ──────────────────────────────
select throws_ok(format($$select atum.matrix_agent_create_begin(current_setting('test.owner')::uuid,
  '31400000-0000-4000-8000-0000000000b3','Third')$$),'PT409','hire_required',
  'the third agent is refused without a confirmed hire');
select is((pg_temp.agent_create_error(current_setting('test.owner')::uuid,
  '31400000-0000-4000-8000-0000000000b3','Third',false)->'detail'),
  '{"price_protons":60000,"price_micro_protons":60000000000}'::jsonb,
  'the hire-required server detail quotes 60,000 Protons in both units');
select ok((select count(*) from atum_private.matrix_agent_create_requests where owner=current_setting('test.owner')::uuid
  and request='31400000-0000-4000-8000-0000000000b3')=0,'a refused creation is not stored, so a confirm resumes cleanly');

-- A confirmed hire with a short balance refuses at finish and creates nothing (atomic).
create temporary table poor_second_begin on commit drop as select atum.matrix_agent_create_begin(
  current_setting('test.poor')::uuid,'31400000-0000-4000-8000-0000000000c2','PoorSecond') as r;
select set_config('test.poor_second',(atum.matrix_agent_create_finish(current_setting('test.poor')::uuid,
  '31400000-0000-4000-8000-0000000000c2','https://hire.example','mas-poor-second',
  '@'||(select r->>'username' from poor_second_begin)||':hire.example')->'agent'->>'principal'),true);
select is(atum_private.agent_hire_required(current_setting('test.poor')::uuid), true,'two active agents put the poor owner over the threshold');
select throws_ok(format($$select atum.matrix_agent_create_begin(current_setting('test.poor')::uuid,
  '31400000-0000-4000-8000-0000000000c3','PoorThird',true)$$),'P0001','ledger_insufficient_protons',
  'a confirmed hire with a short balance refuses before MAS provisioning');
select is((pg_temp.agent_create_error(current_setting('test.poor')::uuid,
  '31400000-0000-4000-8000-0000000000c3','PoorThird',true)->'detail'),
  '{"price_protons":60000,"price_micro_protons":60000000000}'::jsonb,
  'the insufficient-balance server detail quotes the same fixed Proton price');
select is((select count(*) from atum.assistants where owner_principal=current_setting('test.poor')::uuid and status='active'),2::bigint,
  'the short-balance refusal left no assistant behind');

-- ── A confirmed hire debits and creates atomically ───────────────────────────
select is((ledger.balances(current_setting('test.owner')::uuid) ->> 'available')::bigint,
  60000000000::bigint, 'predecessor refusals preserve the funded hire balance');

create temporary table third_begin on commit drop as select atum.matrix_agent_create_begin(
  current_setting('test.owner')::uuid,'31400000-0000-4000-8000-0000000000b3','Third', true) as r;
select is((select r->>'state' from third_begin),'create','a confirmed third agent begins');
select set_config('test.third',(atum.matrix_agent_create_finish(current_setting('test.owner')::uuid,
  '31400000-0000-4000-8000-0000000000b3','https://hire.example','mas-third',
  '@'||(select r->>'username' from third_begin)||':hire.example')->'agent'->>'principal'),true);
select is((select count(*) from atum_private.agent_hire_seats where owner=current_setting('test.owner')::uuid),1::bigint,
  'the third agent has one hire seat');
select is((select price_micro_protons from atum_private.agent_hire_seats where owner=current_setting('test.owner')::uuid),60000000000::bigint,
  'the hire price is 60,000 Protons in micro-Protons');
select is((select count(*) from ledger.operations where kind='agent_hire' and principal=current_setting('test.owner')::uuid),1::bigint,
  'one agent_hire debit is recorded');
select is((ledger.balances(current_setting('test.owner')::uuid) ->> 'available')::bigint, 0::bigint,
  'the full price left the available balance');

-- Bound begin/finish replays bypass the gate and charge nothing more.
select is((atum.matrix_agent_create_begin(current_setting('test.owner')::uuid,
  '31400000-0000-4000-8000-0000000000b3','Third')->>'state'),'bound',
  'a bound begin replay bypasses the hire gate without renewed confirmation');
select is((atum.matrix_agent_create_finish(current_setting('test.owner')::uuid,
  '31400000-0000-4000-8000-0000000000b3','https://hire.example','mas-third',
  '@'||(select r->>'username' from third_begin)||':hire.example')->>'state'),'bound',
  'a replayed finish returns the bound agent');
select is((select count(*) from ledger.operations where kind='agent_hire' and principal=current_setting('test.owner')::uuid),1::bigint,
  'the replay did not double-charge');

-- ── Grandfathering: an existing agent never counts ───────────────────────────
create temporary table grand_second_begin on commit drop as select atum.matrix_agent_create_begin(
  current_setting('test.grand')::uuid,'31400000-0000-4000-8000-0000000000d2','GrandSecond') as r;
select set_config('test.grand_second',(atum.matrix_agent_create_finish(current_setting('test.grand')::uuid,
  '31400000-0000-4000-8000-0000000000d2','https://hire.example','mas-grand-2',
  '@'||(select r->>'username' from grand_second_begin)||':hire.example')->'agent'->>'principal'),true);
select is(atum_private.agent_hire_required(current_setting('test.grand')::uuid), true,'two active agents require a hire');
update atum.assistants set hire_grandfathered = true where owner_principal = current_setting('test.grand')::uuid;
select is(atum_private.agent_hire_required(current_setting('test.grand')::uuid), false,
  'grandfathered agents do not count toward the threshold');

-- ── Roster projection ────────────────────────────────────────────────────────
select is((select (atum.matrix_agents_projection(current_setting('test.owner')::uuid))::jsonb #>> '{0,hire,state}'),null,
  'the default agent has no hire row');
select is((select count(*) from jsonb_array_elements(atum.matrix_agents_projection(current_setting('test.owner')::uuid)) r
  where r->'hire'->>'state'='active'),1::bigint,'the hired agent shows an active seat in the roster');

-- ── Renewal: one debit per period, pause on short, resume on top-up ───────────
select is(atum_private.renew_agent_seat((select id from atum_private.agent_hire_seats where owner=current_setting('test.owner')::uuid)),'not_due',
  'a seat whose period has not ended does not renew');
update atum_private.agent_hire_seats set period_start = clock_timestamp() - interval '31 days', period_end = clock_timestamp() - interval '1 day',
  next_attempt_at = clock_timestamp() - interval '1 day' where owner = current_setting('test.owner')::uuid;
select is((ledger.topup(current_setting('test.owner')::uuid, 60000000000, 'hire-renew-topup', 'hire:topup:owner:renew') -> 'balances' ->> 'paid')::bigint,
  60000000000::bigint, 'the owner tops up for the renewal');
select is(atum_private.renew_agent_seat((select id from atum_private.agent_hire_seats where owner=current_setting('test.owner')::uuid)),'renewed',
  'an overdue seat renews once funded');
select is((select count(*) from ledger.operations where kind='agent_hire_renewal' and principal=current_setting('test.owner')::uuid),1::bigint,
  'the renewal recorded one agent_hire_renewal debit');
select is(atum_private.renew_agent_seat((select id from atum_private.agent_hire_seats where owner=current_setting('test.owner')::uuid)),'not_due',
  'the renewed seat is not due again in the same period');
select is((select count(*) from ledger.operations where kind='agent_hire_renewal' and principal=current_setting('test.owner')::uuid),1::bigint,
  'the second renewal attempt did not double-charge');

-- Short renewal pauses (never deletes) the agent.
select is((ledger.topup(current_setting('test.poor')::uuid, 60000000000, 'poor-topup', 'hire:topup:poor') -> 'balances' ->> 'paid')::bigint,
  60000000000::bigint, 'the poor owner funds one hire');
create temporary table poor_third_begin on commit drop as select atum.matrix_agent_create_begin(
  current_setting('test.poor')::uuid,'31400000-0000-4000-8000-0000000000c3','PoorThird', true) as r;
select set_config('test.poor_third',(atum.matrix_agent_create_finish(current_setting('test.poor')::uuid,
  '31400000-0000-4000-8000-0000000000c3','https://hire.example','mas-poor-third',
  '@'||(select r->>'username' from poor_third_begin)||':hire.example')->'agent'->>'principal'),true);
update atum_private.agent_hire_seats set period_start = clock_timestamp() - interval '31 days', period_end = clock_timestamp() - interval '1 day',
  next_attempt_at = clock_timestamp() - interval '1 day' where owner = current_setting('test.poor')::uuid;
select is(atum_private.renew_agent_seat((select id from atum_private.agent_hire_seats where owner=current_setting('test.poor')::uuid)),'insufficient_protons',
  'an overdue seat with no balance pauses');
select is((select renewal_error from atum_private.agent_hire_seats where owner=current_setting('test.poor')::uuid),'insufficient_protons',
  'the paused seat records the short balance');
select is((select renewal_enabled from atum_private.agent_hire_seats where owner=current_setting('test.poor')::uuid),true,
  'a paused seat stays enabled for the auto-retry');

-- A paused agent's cloud turn is refused with the renew code.
select set_config('test.poor_agent',(select a.principal::text from atum.assistants a
  join atum_private.agent_hire_seats h on h.assistant_id = a.id
  where a.owner_principal=current_setting('test.poor')::uuid limit 1),true);
select is((atum.cloud_admission_reserve(current_setting('test.poor')::uuid, current_setting('test.poor_agent')::uuid,
  '{}'::jsonb, 'hire-pause-admission', 1000000, 60)->>'state'),'denied',
  'a paused agent refuses a cloud turn');
select is((select result->>'reason' from atum.cloud_admission_denials where idempotency_key='hire-pause-admission'),'hire_renewal_required',
  'the refusal names the renew code');
select is((atum.cloud_admission_reserve(current_setting('test.poor')::uuid, current_setting('test.poor_agent')::uuid,
  '{}'::jsonb, 'hire-pause-admission', 1000000, 60)->>'reason'),'hire_renewal_required',
  'a paused admission replay preserves the predecessor idempotent result');
select throws_ok(format($$select atum.cloud_admission_reserve(current_setting('test.poor')::uuid,
  current_setting('test.poor_agent')::uuid,'{}'::jsonb,'hire-pause-admission',1000001,60)$$),
  'P0001','cloud_request_conflict','a paused admission replay still rejects changed bytes');
select throws_ok(format($$select atum.cloud_admission_reserve(current_setting('test.poor')::uuid,
  current_setting('test.poor_agent')::uuid,'[]'::jsonb,'hire-pause-malformed',1000000,60)$$),
  'P0001','cloud_invalid','a paused admission still rejects malformed input');
select throws_ok(format($$select atum.matrix_model_hold(current_setting('test.poor')::uuid,
  current_setting('test.poor_agent')::uuid,-1,'hire-pause-malformed')$$),
  'P0001','matrix_invalid','a paused Mac hold still rejects malformed input');

-- Top-up then auto-retry resumes (the 15-minute retry window elapses).
update atum_private.agent_hire_seats set billing_anchor = clock_timestamp() - interval '100 days',
  period_start = clock_timestamp() - interval '100 days', period_end = clock_timestamp() - interval '70 days',
  next_attempt_at = clock_timestamp() - interval '1 second'
  where owner = current_setting('test.poor')::uuid;
select is((ledger.topup(current_setting('test.poor')::uuid, 60000000000, 'poor-resume-topup', 'hire:topup:poor:resume') -> 'balances' ->> 'paid')::bigint,
  60000000000::bigint, 'the owner tops up to resume');
select is(atum_private.renew_agent_seat((select id from atum_private.agent_hire_seats where owner=current_setting('test.poor')::uuid)),'renewed',
  'a later successful debit resumes the seat');
select is((select renewal_error from atum_private.agent_hire_seats where owner=current_setting('test.poor')::uuid),null,
  'the resumed seat has no error');
select ok((select period_end between clock_timestamp() + interval '29 days 23 hours'
    and clock_timestamp() + interval '30 days 1 hour' from atum_private.agent_hire_seats
    where owner=current_setting('test.poor')::uuid),
  'a 70-day-late renewal re-anchors one paid period instead of billing catch-up periods');
select is((select count(*) from ledger.operations where kind='agent_hire_renewal'
    and principal=current_setting('test.poor')::uuid),1::bigint,
  'the 70-day-late paused seat charges exactly once after top-up');
select is((select period_end - period_start from atum_private.agent_hire_seats
    where owner=current_setting('test.poor')::uuid),interval '30 days',
  'the re-anchored paid period is exactly 30 days');

-- The explicit renew is a no-op while active (idempotent).
select is((atum.agent_hire_renew(current_setting('test.poor')::uuid,
  (select assistant_id from atum_private.agent_hire_seats where owner=current_setting('test.poor')::uuid),
  '31400000-0000-4000-8000-0000000000e1')->>'state'),'active',
  'an explicit renew while active returns active without charging');

-- Two paused seats may use the same client request id: ledger idempotency is per
-- seat and period, not per untrusted client UUID. Reusing that old UUID in a
-- later due period must charge that later period instead of replaying the old one.
update atum_private.agent_hire_seats set period_start=clock_timestamp()-interval '70 days',
  period_end=clock_timestamp()-interval '40 days',renewal_error='insufficient_protons',
  next_attempt_at=clock_timestamp()-interval '1 second'
  where owner in (current_setting('test.owner')::uuid,current_setting('test.poor')::uuid);
select ledger.topup(current_setting('test.owner')::uuid,120000000000,'shared-renew-owner','hire:topup:shared:owner');
select ledger.topup(current_setting('test.poor')::uuid,120000000000,'shared-renew-poor','hire:topup:shared:poor');
select is((atum.agent_hire_renew(current_setting('test.owner')::uuid,
  (select assistant_id from atum_private.agent_hire_seats where owner=current_setting('test.owner')::uuid),
  '31400000-0000-4000-8000-0000000000e2')->>'state'),'active',
  'the first paused seat renews with the shared client id');
select is((atum.agent_hire_renew(current_setting('test.poor')::uuid,
  (select assistant_id from atum_private.agent_hire_seats where owner=current_setting('test.poor')::uuid),
  '31400000-0000-4000-8000-0000000000e2')->>'state'),'active',
  'the second paused seat renews with the same client id');
select is((select count(*) from ledger.operations where kind='agent_hire_renewal'
    and principal in (current_setting('test.owner')::uuid,current_setting('test.poor')::uuid)),4::bigint,
  'the shared client id produced one independent charge for each seat');
select is((select period_end-period_start from atum_private.agent_hire_seats
    where owner=current_setting('test.owner')::uuid),interval '30 days',
  'a 70-day-late explicit renewal re-anchors to exactly 30 days');
update atum_private.agent_hire_seats set period_start=clock_timestamp()-interval '30 days',
  period_end=clock_timestamp()-interval '1 second',next_attempt_at=clock_timestamp()-interval '1 second'
  where owner=current_setting('test.owner')::uuid;
select is((atum.agent_hire_renew(current_setting('test.owner')::uuid,
  (select assistant_id from atum_private.agent_hire_seats where owner=current_setting('test.owner')::uuid),
  '31400000-0000-4000-8000-0000000000e2')->>'state'),'active',
  'reusing the old client id at the next due renewal charges the new period');
select is((select count(*) from ledger.operations where kind='agent_hire_renewal'
    and principal=current_setting('test.owner')::uuid),3::bigint,
  'the later period has its own charge instead of replaying the old one');
select is((select period_end-period_start from atum_private.agent_hire_seats
    where owner=current_setting('test.owner')::uuid),interval '30 days',
  'the next due paid period is exactly 30 days too');

-- ── Retiring an agent stops its renewals, with no refund ─────────────────────
select ok(atum.matrix_agent_retire(current_setting('test.poor')::uuid,
  (select assistant_id from atum_private.agent_hire_seats where owner=current_setting('test.poor')::uuid)) is not null,
  'the hired agent retires');
select is((select renewal_enabled from atum_private.agent_hire_seats where owner=current_setting('test.poor')::uuid),false,
  'retiring an agent stops its renewals');
select is((select count(*) from ledger.operations where kind='reverse'),0::bigint,
  'retirement never refunds a hire');

select * from finish();
