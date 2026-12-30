\set ON_ERROR_STOP on
begin;
set local search_path=public,extensions;
select plan(10);
\if :{?reuse_seed}
\else
\ir fixtures/0536_work_relay.inline-seed.sql
\endif

select set_config('r.owner',(select owner::text from atum.matrix_agents where mas_user='wrelay-a1'),true);
select set_config('r.agent',(select principal::text from atum.matrix_agents where mas_user='wrelay-a1'),true);

create function pg_temp.pick(rev bigint, effort jsonb default null) returns jsonb language sql as $$
  select atum.device_service_work_selection_set(current_setting('r.owner')::uuid,jsonb_build_object(
    'operation','work_selection_set','agentPrincipal',current_setting('r.agent'),'expectedRevision',rev,
    'selection','{"provider":"atum-work","plan":"codex","model":"gpt-6.2-sol"}'::jsonb
      || case when effort is null then '{}'::jsonb else jsonb_build_object('effort',effort) end))
$$;
create function pg_temp.snapshot() returns jsonb language sql as $$
  select atum.device_service_work_selection_read(current_setting('r.owner')::uuid,current_setting('r.agent')::uuid)
$$;

select is(pg_temp.pick(1) - 'revision','{"provider":"atum-work","plan":"codex","model":"gpt-6.2-sol"}'::jsonb,
  'a legacy selection without effort still saves');
select is(pg_temp.pick(2,'"low"')->>'effort','low','accepts low');
select is(pg_temp.pick(3,'"medium"')->>'effort','medium','accepts medium');
select is(pg_temp.pick(4,'"high"')->>'effort','high','accepts high');
select is(pg_temp.snapshot(),'{"revision":5,"selection":{"provider":"atum-work","plan":"codex","model":"gpt-6.2-sol","effort":"high"}}'::jsonb,
  'owner read round-trips the stored effort and revision');
select is(atum.device_service_work_sync_pull_13(current_setting('r.owner')::uuid,jsonb_build_object(
  'operation','work_sync_pull','deviceServiceId','e1b1d4e3-8f72-4a1b-8d4c-3e5f7a9b1c2d',
  'accountId',current_setting('r.owner'),'appliedSeq',0,'routeEpoch',1,'contract','1.3'))#>>'{selections,0,selection,effort}',
  'high','sync carries the stored effort');
select is(pg_temp.pick(5,'"xhigh"')->>'effort','xhigh','accepts a native extended level');
select throws_ok($q$select pg_temp.pick(6,'"invented-effort"')$q$,'P0001','matrix_invalid','the setter refuses an unknown level');
select throws_ok($q$select pg_temp.pick(6,'null')$q$,'P0001','matrix_invalid','the setter refuses JSON null');
select throws_ok($q$update atum_private.matrix_model_choices set work_selection=work_selection||'{"effort":null}'::jsonb
  where agent=current_setting('r.agent')::uuid$q$,'23514',null,'the table constraint also refuses JSON null');
select * from finish();
rollback;
