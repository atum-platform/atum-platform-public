-- 0189: the rounds a person is shown are the smaller of their own 3-per-UTC-day allowance
-- and what is left of the platform-wide daily_limit, matching what
-- atum.matrix_pet_draft_reserve will actually accept.  Nothing here touches a wallet.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(13);

select ok((select prosecdef and proconfig @> array['search_path=pg_catalog, pg_temp'] from pg_proc
  where oid='atum.matrix_pet_rounds_left(uuid)'::regprocedure),'rounds_left keeps its definer and pinned search path');
select ok(not has_function_privilege(r,'atum.matrix_pet_rounds_left(uuid)','EXECUTE'),r||' cannot read rounds left')
  from unnest(array['anon','authenticated']) r;
select ok(has_function_privilege('service_role','atum.matrix_pet_rounds_left(uuid)','EXECUTE'),'the Shell service can read rounds left');

select set_config('t.alice',atum.matrix_resolve_principal('https://pet-rounds-0189.example','alice')->>'principal',true);
select set_config('t.bob',atum.matrix_resolve_principal('https://pet-rounds-0189.example','bob')->>'principal',true);
select set_config('t.carol',atum.matrix_resolve_principal('https://pet-rounds-0189.example','carol')->>'principal',true);

-- Rounds made earlier today by anyone else count against the global cap; size the cap from
-- them so this file holds whatever else the database has seen today.
create function pg_temp.today_rounds() returns integer language sql as $$
  select count(*)::integer from atum_private.matrix_pet_draft_rounds
    where created_at>=date_trunc('day',now() at time zone 'UTC') at time zone 'UTC' $$;
create function pg_temp.round(p_owner text,p_operation text) returns void language sql as $$
  select atum.matrix_pet_draft_reserve(p_owner::uuid,p_operation::uuid,100) $$;

update atum_private.matrix_pet_subsidy_policy set enabled=false where singleton;
select is(atum.matrix_pet_rounds_left(current_setting('t.alice')::uuid),0,'a disabled subsidy leaves no rounds');

update atum_private.matrix_pet_subsidy_policy set enabled=true,daily_limit=pg_temp.today_rounds()+4 where singleton;
select is(atum.matrix_pet_rounds_left(current_setting('t.alice')::uuid),3,'a person starts the day with their own 3 rounds');

select pg_temp.round(current_setting('t.alice'),'01890000-0000-4000-8000-0000000000a1');
select pg_temp.round(current_setting('t.alice'),'01890000-0000-4000-8000-0000000000a2');
select is(atum.matrix_pet_rounds_left(current_setting('t.alice')::uuid),1,'each round counts against the person who made it');
select is(atum.matrix_pet_rounds_left(current_setting('t.bob')::uuid),2,
  'another person sees the global remainder when it is below their own allowance');

select pg_temp.round(current_setting('t.bob'),'01890000-0000-4000-8000-0000000000b1');
select pg_temp.round(current_setting('t.carol'),'01890000-0000-4000-8000-0000000000c1');
select is(atum.matrix_pet_rounds_left(current_setting('t.carol')::uuid),0,
  'once the global cap is spent, everyone is told no rounds are left');
select is(atum.matrix_pet_rounds_left(current_setting('t.alice')::uuid),0,
  'a person with personal rounds left is still told none when the global cap is spent');
select throws_ok($$select pg_temp.round(current_setting('t.alice'),'01890000-0000-4000-8000-0000000000a3')$$,
  'PT429','pet_daily_limit','and the reservation agrees: the next round is refused');

-- Raising the cap restores exactly the personal allowance that is left.
update atum_private.matrix_pet_subsidy_policy set daily_limit=pg_temp.today_rounds()+100 where singleton;
select is(atum.matrix_pet_rounds_left(current_setting('t.alice')::uuid),1,'with room globally, the personal cap governs');
select pg_temp.round(current_setting('t.alice'),'01890000-0000-4000-8000-0000000000a4');
select is(atum.matrix_pet_rounds_left(current_setting('t.alice')::uuid),0,'three rounds a day per person, as before');

select * from finish();
rollback;
