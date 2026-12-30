-- 0193: a person holding a freshly proven, paid hatch credit can draft outside the free
-- per-person and global caps and while the subsidy is disabled, within the credit's
-- lifetime budget.  Free rounds count exactly as before, and rounds_left agrees with
-- reserve.  Nothing here touches a wallet.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(52);

-- Boundary: the gateway reserves, the Shell reads and proves; nobody else.
select ok((select prosecdef and proconfig @> array['search_path=pg_catalog, pg_temp'] from pg_proc
  where oid=f::regprocedure),f||' keeps its definer and pinned search path')
  from unnest(array['atum.matrix_pet_draft_reserve(uuid,uuid,bigint)','atum.matrix_pet_rounds_left(uuid)',
    'atum.matrix_pet_rounds_left(uuid,jsonb)']) f;
select ok(not has_function_privilege(r,f,'EXECUTE'),r||' cannot execute '||f)
  from unnest(array['anon','authenticated']) r,
    unnest(array['atum.matrix_pet_draft_reserve(uuid,uuid,bigint)','atum.matrix_pet_rounds_left(uuid,jsonb)']) f;
select ok(has_function_privilege('service_role','atum.matrix_pet_rounds_left(uuid,jsonb)','EXECUTE')
  and has_function_privilege('service_role','atum.matrix_pet_rounds_left(uuid)','EXECUTE')
  and not has_function_privilege('ledger_service','atum.matrix_pet_rounds_left(uuid,jsonb)','EXECUTE'),
  'only the Shell service records credit proofs and reads rounds');
select ok(has_function_privilege('ledger_service','atum.matrix_pet_draft_reserve(uuid,uuid,bigint)','EXECUTE')
  and has_function_privilege('service_role','atum.matrix_pet_draft_reserve(uuid,uuid,bigint)','EXECUTE'),
  'the gateway keeps its reserve signature');
select ok((select relrowsecurity from pg_class where oid='atum_private.matrix_pet_hatch_credits'::regclass)
  and not has_table_privilege('service_role','atum_private.matrix_pet_hatch_credits','SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('ledger_service','atum_private.matrix_pet_hatch_credits','SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('authenticated','atum_private.matrix_pet_hatch_credits','SELECT,INSERT,UPDATE,DELETE'),
  'credit proofs are private with RLS');
select ok(not has_function_privilege('service_role',f,'EXECUTE') and not has_function_privilege('ledger_service',f,'EXECUTE'),
  f||' is private')
  from unnest(array['atum_private.matrix_pet_free_rounds_left(uuid)','atum_private.matrix_pet_open_credit(uuid)',
    'atum_private.matrix_pet_credit_rounds_left(uuid)']) f;

select set_config('t.alice',atum.matrix_resolve_principal('https://pet-credit-0193.example','alice')->>'principal',true);
select set_config('t.bob',atum.matrix_resolve_principal('https://pet-credit-0193.example','bob')->>'principal',true);
select set_config('t.carol',atum.matrix_resolve_principal('https://pet-credit-0193.example','carol')->>'principal',true);
select set_config('t.e1','01930000-0000-4000-8000-0000000000e1',true);
select set_config('t.e2','01930000-0000-4000-8000-0000000000e2',true);
create function pg_temp.round(p_owner text,p_operation text) returns void language sql as $$
  select atum.matrix_pet_draft_reserve(current_setting('t.'||p_owner)::uuid,p_operation::uuid,100) $$;
create function pg_temp.left_now(p_owner text) returns jsonb language sql as $$
  select atum.matrix_pet_rounds_left(current_setting('t.'||p_owner)::uuid,null) $$;
create function pg_temp.prove(p_owner text,p_credit text) returns jsonb language sql as $$
  select atum.matrix_pet_rounds_left(current_setting('t.'||p_owner)::uuid,
    jsonb_build_object('credit',jsonb_build_object('entitlementId',current_setting('t.'||p_credit),'itemId','pet/hatch'))) $$;
create function pg_temp.free_today() returns integer language sql as $$
  select count(*)::integer from atum_private.matrix_pet_draft_rounds
    where created_at>=date_trunc('day',now() at time zone 'UTC') at time zone 'UTC' and credit_entitlement_id is null $$;

-- Subsidy disabled.
update atum_private.matrix_pet_subsidy_policy set enabled=false where singleton;
select throws_ok($$select pg_temp.round('bob','01930000-0000-4000-8000-0000000000b1')$$,'42501','pet_unavailable',
  'without a credit, a disabled subsidy refuses as before');
select throws_ok($$select pg_temp.round('alice','01930000-0000-4000-8000-0000000000a0')$$,'42501','pet_unavailable',
  'a credit that was never proven funds nothing');
select is(pg_temp.prove('alice','e1'),jsonb_build_object('free',0,'credit',10,'creditEntitlementId',current_setting('t.e1')),
  'a fresh Store projection records the credit and reports its rounds separately');
select lives_ok($$select pg_temp.round('alice','01930000-0000-4000-8000-0000000000a1')$$,
  'a proven credit drafts while the subsidy is disabled');
select lives_ok($$select pg_temp.round('alice','01930000-0000-4000-8000-0000000000a1')$$,'its round keeps a second call');
select throws_ok($$select pg_temp.round('alice','01930000-0000-4000-8000-0000000000a1')$$,'42501','pet_draft_denied',
  'a credit round still cannot make a third provider call');
select is((select credit_entitlement_id::text from atum_private.matrix_pet_draft_rounds
  where operation='01930000-0000-4000-8000-0000000000a1'),current_setting('t.e1'),'the round names the credit that funded it');
select throws_ok($$select pg_temp.round('bob','01930000-0000-4000-8000-0000000000b1')$$,'42501','pet_unavailable',
  'the credit is not a back door for anyone else');
select ok(atum.matrix_pet_rounds_left(current_setting('t.alice')::uuid)=0 and (pg_temp.left_now('alice')->>'credit')::int=9,
  'the integer form stays free-only; the credit has 9 rounds left');
select throws_ok($$select atum.matrix_pet_draft_reserve(current_setting('t.alice')::uuid,'01930000-0000-4000-8000-0000000000a9',10000000001)$$,
  'P0001','matrix_invalid','the per-call ceiling bound applies to credit holders');

-- Global cap spent.
select set_config('t.free_today',pg_temp.free_today()::text,true);
update atum_private.matrix_pet_subsidy_policy set enabled=true,daily_limit=current_setting('t.free_today')::int where singleton;
select throws_ok($$select pg_temp.round('bob','01930000-0000-4000-8000-0000000000b2')$$,'PT429','pet_daily_limit',
  'the global cap still refuses free rounds');
select lives_ok($$select pg_temp.round('alice','01930000-0000-4000-8000-0000000000a2')$$,
  'a proven credit drafts outside the spent global cap');
select ok(pg_temp.free_today()=current_setting('t.free_today')::int and atum.matrix_pet_rounds_left(current_setting('t.bob')::uuid)=0,
  'credit rounds never move the free count');

-- Free room: the free subsidy is used first and the credit is kept.
update atum_private.matrix_pet_subsidy_policy set daily_limit=current_setting('t.free_today')::int+100 where singleton;
select lives_ok($$select pg_temp.round('alice','01930000-0000-4000-8000-0000000000a3')$$,'with free room a credit holder drafts free');
select is(pg_temp.left_now('alice'),jsonb_build_object('free',2,'credit',8,'creditEntitlementId',current_setting('t.e1')),
  'the free round came first and the credit kept its rounds');
select pg_temp.round('bob',o) from unnest(array['01930000-0000-4000-8000-0000000000b3',
  '01930000-0000-4000-8000-0000000000b4','01930000-0000-4000-8000-0000000000b5']) o;
select throws_ok($$select pg_temp.round('bob','01930000-0000-4000-8000-0000000000b6')$$,'PT429','pet_daily_limit',
  'three free rounds a day per person, as before');

-- Disabled again: a free round stops, a credit round finishes.
update atum_private.matrix_pet_subsidy_policy set enabled=false where singleton;
select throws_ok($$select pg_temp.round('alice','01930000-0000-4000-8000-0000000000a3')$$,'42501','pet_unavailable',
  'a free round stops with the subsidy');
select lives_ok($$select pg_temp.round('alice','01930000-0000-4000-8000-0000000000a2')$$,'a credit round does not');

-- The budget is per credit and lifetime.
update atum_private.matrix_pet_draft_rounds set created_at=created_at-interval '2 days'
  where credit_entitlement_id is not null and owner=current_setting('t.alice')::uuid;
select is((pg_temp.prove('alice','e1')->>'credit')::int,8,'rounds from earlier days still count against the credit');
create function pg_temp.spend_and_agree() returns boolean language plpgsql as $$
declare i integer;
begin
  for i in 1..8 loop
    if (pg_temp.left_now('alice')->>'credit')::int<>9-i then return false; end if;
    perform pg_temp.round('alice','01930000-0000-4000-8000-0000000001'||lpad(i::text,2,'0'));
  end loop;
  return true;
end $$;
select ok(pg_temp.spend_and_agree(),'rounds_left agrees with reserve down to the last credit round');
select is(pg_temp.prove('alice','e1'),jsonb_build_object('free',0,'credit',0,'creditEntitlementId',current_setting('t.e1')),
  'a spent credit reports no rounds');
select throws_ok($$select pg_temp.round('alice','01930000-0000-4000-8000-0000000001ff')$$,'42501','pet_unavailable',
  'and reserve agrees while the subsidy is disabled');
update atum_private.matrix_pet_subsidy_policy set enabled=true,daily_limit=current_setting('t.free_today')::int where singleton;
select throws_ok($$select pg_temp.round('alice','01930000-0000-4000-8000-0000000001ff')$$,'PT429','pet_daily_limit',
  'and while the free cap is spent');

-- A new credit replaces the proof; withdrawal and staleness fund nothing.
select is(pg_temp.prove('alice','e2'),jsonb_build_object('free',0,'credit',10,'creditEntitlementId',current_setting('t.e2')),
  'a newly bought credit has its own budget');
select ok((select proven_at is null from atum_private.matrix_pet_hatch_credits where credit_entitlement_id=current_setting('t.e1')::uuid),
  'the projection without the old credit withdrew it');
select lives_ok($$select pg_temp.round('alice','01930000-0000-4000-8000-0000000002a1')$$,'the new credit drafts');
select is(atum.matrix_pet_rounds_left(current_setting('t.alice')::uuid,'{"credit":null}'::jsonb),
  jsonb_build_object('free',0,'credit',0,'creditEntitlementId',null),'a projection with no credit (published or refunded) withdraws it');
select throws_ok($$select pg_temp.round('alice','01930000-0000-4000-8000-0000000002a2')$$,'PT429','pet_daily_limit',
  'a withdrawn credit funds nothing');
select pg_temp.prove('alice','e2');
update atum_private.matrix_pet_hatch_credits set proven_at=now()-interval '31 minutes'
  where credit_entitlement_id=current_setting('t.e2')::uuid;
select is((pg_temp.left_now('alice')->>'credit')::int,0,'a proof older than 30 minutes is not counted');
select throws_ok($$select pg_temp.round('alice','01930000-0000-4000-8000-0000000002a2')$$,'PT429','pet_daily_limit',
  'and funds nothing');

-- A credit id stays bound to its first owner.
select is(pg_temp.prove('carol','e2'),jsonb_build_object('free',0,'credit',0,'creditEntitlementId',null),
  'another person cannot borrow a credit id');
select is((select owner from atum_private.matrix_pet_hatch_credits where credit_entitlement_id=current_setting('t.e2')::uuid),
  current_setting('t.alice')::uuid,'the credit stays with its owner');

-- Malformed projections are refused and recorded nowhere.
select throws_ok(format('select atum.matrix_pet_rounds_left(%L,%L::jsonb)',current_setting('t.alice'),j),'P0001','matrix_invalid',
  'malformed projection '||j||' is refused')
  from unnest(array['[]','{"credit":1}','{"credit":null,"x":1}',
    '{"credit":{"entitlementId":"not-a-uuid","itemId":"pet/hatch"}}',
    '{"credit":{"entitlementId":"01930000-0000-4000-8000-0000000000e3","itemId":"pet/gigi"}}',
    '{"credit":{"entitlementId":"01930000-0000-4000-8000-0000000000e3","itemId":"pet/hatch","x":1}}']) j;
select ok(not exists(select 1 from atum_private.matrix_pet_hatch_credits
  where credit_entitlement_id='01930000-0000-4000-8000-0000000000e3'),'nothing malformed was recorded');

select * from finish();
rollback;
