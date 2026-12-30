begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(23);

-- The two functions keep their 0185 shape, so the 0185 grants and pins stand.
select ok((select prosecdef and proconfig='{"search_path=pg_catalog, pg_temp"}'
  from pg_proc where oid='atum.app_bot_turn_resolve(text,uuid,text)'::regprocedure),
  'resolve is still a search-path-pinned security definer');
select ok((select prosecdef and proconfig='{"search_path=pg_catalog, pg_temp"}'
  from pg_proc where oid='atum.app_bot_turn_attempt_finish(uuid,text,text,uuid,uuid,text,integer,text,text)'::regprocedure),
  'attempt finish is still a search-path-pinned security definer');
select ok(has_function_privilege('service_role','atum.app_bot_turn_resolve(text,uuid,text)','EXECUTE')
  and has_function_privilege('service_role','atum.app_bot_turn_attempt_finish(uuid,text,text,uuid,uuid,text,integer,text,text)','EXECUTE')
  and not has_function_privilege('anon','atum.app_bot_turn_resolve(text,uuid,text)','EXECUTE')
  and not has_function_privilege('authenticated','atum.app_bot_turn_resolve(text,uuid,text)','EXECUTE')
  and not has_function_privilege('public','atum.app_bot_turn_attempt_finish(uuid,text,text,uuid,uuid,text,integer,text,text)','EXECUTE'),
  'replacing the bodies leaves the service-only grants alone');

select set_config('ab.host',gen_random_uuid()::text,true);
select set_config('ab.instance',gen_random_uuid()::text,true);
select ok(atum.app_bot_host_add('tap',current_setting('ab.host')::uuid,repeat('a',64)),'operator adds a host credential');
select is((atum.app_bot_lease(current_setting('ab.host')::uuid,repeat('a',64),'skinexa',current_setting('ab.instance')::uuid,'acquire')->>'holder')::uuid,
  current_setting('ab.instance')::uuid,'the host leases the bot');

insert into atum.principals(id,kind) values ('30900000-0000-4000-8000-000000000001','human');

-- One dispatching turn with one open execution attempt for each failure the Shell can report.
create temporary table pg_temp.vis(label text primary key, turn uuid not null) on commit drop;
insert into pg_temp.vis(label,turn) values
  ('plain-unknown','30900000-0000-4000-8000-0000000000a1'),
  ('suffixed-unknown','30900000-0000-4000-8000-0000000000a2'),
  ('plain-timeout','30900000-0000-4000-8000-0000000000a3'),
  ('suffixed-timeout','30900000-0000-4000-8000-0000000000a4'),
  ('reply','30900000-0000-4000-8000-0000000000a5');
insert into atum_private.app_bot_turns(id,app_id,room_id,event_id,request_hash,event_at,sender_matrix_user,sender_device,sender_principal,payer_principal,room_kind,invocation_kind,profile,dispatch_deadline,envelope_sha256,state)
select v.turn,'337ead93-5add-4977-b4c9-88a6cdc531bc','!vis:atum.test','$'||v.label,repeat('b',64),clock_timestamp(),'@tap309:atum.test','D',
  '30900000-0000-4000-8000-000000000001','30900000-0000-4000-8000-000000000001','direct','direct','atum.turn-memory/1',
  clock_timestamp()+interval '4 minutes',repeat('c',64),'dispatching'
from pg_temp.vis v;
insert into atum_private.app_bot_turn_attempts(turn_id,kind,attempt,deadline)
select turn,'execution',1,clock_timestamp()+interval '4 minutes' from pg_temp.vis;

create function pg_temp.finish(p_label text,p_outcome text,p_class text) returns boolean language sql as $$
  select atum.app_bot_turn_attempt_finish(current_setting('ab.host')::uuid,repeat('a',64),'skinexa',current_setting('ab.instance')::uuid,
    (select turn from pg_temp.vis where label=p_label),'execution',1,p_outcome,p_class) $$;

select ok(pg_temp.finish('plain-unknown','unknown','outcome_unknown'),'a plain unknown class is accepted as before');
select ok(pg_temp.finish('suffixed-unknown','unknown','outcome_unknown:provider_transport_failed'),'a class with the raw code after a colon is accepted');
select ok(pg_temp.finish('plain-timeout','unknown','app_timeout'),'a plain timeout class is accepted as before');
select ok(pg_temp.finish('suffixed-timeout','unknown','app_timeout:deadline'),'a timeout class with a raw code after a colon is accepted');
select ok(pg_temp.finish('reply','result','reply'),'a result is accepted as before');

select is((select result_class from atum_private.app_bot_turn_attempts where turn_id=(select turn from pg_temp.vis where label='suffixed-unknown')),
  'outcome_unknown:provider_transport_failed','the raw code is kept after the mapped class');
select is((select outcome_code from atum_private.app_bot_turns where id=(select turn from pg_temp.vis where label='plain-unknown')),'outcome_unknown','a plain unknown outcome parks the turn as outcome_unknown');
select is((select outcome_code from atum_private.app_bot_turns where id=(select turn from pg_temp.vis where label='suffixed-unknown')),'outcome_unknown','a suffixed unknown outcome parks the turn the same way');
select is((select outcome_code from atum_private.app_bot_turns where id=(select turn from pg_temp.vis where label='plain-timeout')),'app_timeout','a plain timeout still decides app_timeout');
select is((select outcome_code from atum_private.app_bot_turns where id=(select turn from pg_temp.vis where label='suffixed-timeout')),'app_timeout','a suffixed timeout decides app_timeout too (the class before the colon is what counts)');
select is((select state from atum_private.app_bot_turns where id=(select turn from pg_temp.vis where label='suffixed-timeout')),'reconciling','a suffixed unknown still waits for reconciliation');
select is((select state from atum_private.app_bot_turns where id=(select turn from pg_temp.vis where label='reply')),'dispatching','a result does not park the turn');
select throws_ok(format('select atum.app_bot_turn_attempt_finish(%L,%L,%L,%L,%L,%L,1,%L,%L)',current_setting('ab.host'),repeat('a',64),'skinexa',current_setting('ab.instance'),
  (select turn from pg_temp.vis where label='plain-unknown'),'execution','unknown','outcome_unknown'),'22023','attempt_invalid','a finished attempt still cannot be finished twice');

-- not_charged is a valid resolution: the table check and the spec both allow it.
select ok(atum.app_bot_turn_resolve('tap',(select turn from pg_temp.vis where label='suffixed-unknown'),'not_charged'),'an operator can resolve a reconciling turn as not_charged');
select ok((select reconciliation_resolution='not_charged' and reconciliation_resolved_at is not null from atum_private.app_bot_turns
  where id=(select turn from pg_temp.vis where label='suffixed-unknown')),'the resolution and its timestamp are stored together');
select throws_ok(format('select atum.app_bot_turn_resolve(%L,%L,%L)','tap',(select turn from pg_temp.vis where label='suffixed-unknown'),'refunded'),'PT409','turn_not_reconciling','a resolved turn cannot be resolved again');
select throws_ok(format('select atum.app_bot_turn_resolve(%L,%L,%L)','tap',(select turn from pg_temp.vis where label='plain-unknown'),'free_text'),'22023','app_bot_invalid','an unknown resolution is still refused');
select ok(atum.app_bot_turn_resolve('tap',(select turn from pg_temp.vis where label='plain-unknown'),'refunded'),'the existing resolutions still work');

select * from finish();
rollback;
