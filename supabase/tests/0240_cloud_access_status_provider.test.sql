begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir ../../scripts/cloud-file-test-fixture.sql

create function pg_temp.access_tick(p_digest text default repeat('c',64),p_executor uuid default null)
returns jsonb language sql as $$
  select atum.cloud_controller_access(
    '16100000-0000-4000-8000-000000000001',p_digest,
    coalesce(p_executor,current_setting('f.executor')::uuid),
    jsonb_build_object('profile','atum.agent-access/1','operation','tick',
      'executorId',coalesce(p_executor,current_setting('f.executor')::uuid)))
$$;

select ok((select relrowsecurity from pg_class
    where oid='atum_private.cloud_access_episodes'::regclass),
  'access episodes are private RLS state');
select ok(not has_table_privilege('service_role','atum_private.cloud_access_episodes','SELECT')
    and not has_table_privilege('authenticated','atum_private.cloud_access_episodes','SELECT'),
  'no API role reads access episode rows directly');
select ok(has_function_privilege('service_role','atum.cloud_controller_access(uuid,text,uuid,jsonb)','EXECUTE')
    and not has_function_privilege('authenticated','atum.cloud_controller_access(uuid,text,uuid,jsonb)','EXECUTE')
    and not has_function_privilege('anon','atum.cloud_controller_access(uuid,text,uuid,jsonb)','EXECUTE'),
  'only service composition executes the access tick');

select ok(atum_private.cloud_agent_outbox_ref_valid(jsonb_build_object(
    'outboxId',id::uuid,'kind','status','statusCode',code,
    'bodySha256',repeat('a',64),'bodyKey','v1/'||current_setting('f.owner')||'/'
      ||current_setting('f.agent')||'/outbox/'||id),
    current_setting('f.owner')::uuid,current_setting('f.agent')::uuid),
  code||' is accepted as a status outbox code')
from (values ('turn_limit'),('reminder_missed'),('stuck'),('access_final')) v(code)
cross join lateral (select gen_random_uuid()::text id) generated;
select ok(not atum_private.cloud_agent_outbox_ref_valid(jsonb_build_object(
    'outboxId','23400000-0000-4000-8000-000000000001','kind','answer',
    'statusCode','turn_limit','bodySha256',repeat('a',64),
    'bodyKey','v1/'||current_setting('f.owner')||'/'||current_setting('f.agent')
      ||'/outbox/23400000-0000-4000-8000-000000000001'),
    current_setting('f.owner')::uuid,current_setting('f.agent')::uuid),
  'turn_limit remains a status notice rather than an answer annotation');
select matches((select pg_get_constraintdef(oid) from pg_constraint
    where conrelid='atum_private.cloud_agent_outbox'::regclass
      and conname='cloud_agent_outbox_status_code_check'),
  'turn_limit.*reminder_missed.*stuck.*access_final',
  'the durable outbox constraint carries all four additive codes');

select throws_ok(format('select pg_temp.access_tick(%L)',repeat('0',64)),
  'P0001','matrix_denied','a wrong controller credential cannot observe access state');
select throws_ok(format('select pg_temp.access_tick(%L,%L)',repeat('c',64),
    '23400000-0000-4000-8000-000000000099'),
  'P0001','matrix_denied','an unassigned executor cannot create an access episode');

-- Historical trial expiry cannot strand a wallet-backed executor in access mode.
insert into atum.cloud_trials(owner,offer_version,state,starts_at,ends_at,accepted_at)
 values(current_setting('f.owner')::uuid,161,'expired',clock_timestamp()-interval '8 days',
   clock_timestamp()-interval '1 day',clock_timestamp()-interval '8 days');
create temporary table first_tick on commit drop as select pg_temp.access_tick() r;
select is((select r->>'state' from first_tick),'available','historical expiry retains wallet access');
select is((select r->>'effective' from first_tick),'paid','wallet access uses the compatible effective value');
select ok((select not (r ? 'statusCode') and (r->>'rotationAllowed')::boolean from first_tick),
 'wallet access has no stale notice and permits rotation');
select is((select count(*) from atum_private.cloud_access_episodes where agent=current_setting('f.agent')::uuid),0::bigint,
 'historical expiry creates no access-refusal episode');
-- P2.9 T1: an existing cloud identity can rotate while access is none. The
-- consumer stops asking after access_final; the provider never re-grants work.
create temporary table rotated on commit drop as select atum.cloud_controller_session_begin(
  '16100000-0000-4000-8000-000000000001',current_setting('f.executor')::uuid,
  repeat('c',64),'rotate') r;
select is((select r->>'action' from rotated),'rotate','access mode can begin a cloud session rotation');
select ok(atum.cloud_controller_session_finish(
    '16100000-0000-4000-8000-000000000001',current_setting('f.executor')::uuid,
    repeat('c',64),(select (r->>'operationId')::uuid from rotated),'FileSession',
    clock_timestamp()+interval '30 minutes'),
  'access mode can finish the bounded replacement session');
select is(atum.agent_service_status(current_setting('f.owner')::uuid,
    current_setting('f.agent')::uuid)->>'state','working',
  'owner status retains the running wallet-funded turn');


insert into atum.cloud_paid_access(owner,paid_through)
  values(current_setting('f.owner')::uuid,clock_timestamp()+interval '1 day');
create temporary table restored on commit drop as select pg_temp.access_tick() r;
select is((select r->>'state' from restored),'available','restored paid access leaves access mode');
select is((select r->>'effective' from restored),'paid','the restored entitlement stays server-derived');
select is((select count(*)::integer from atum_private.cloud_access_episodes
    where agent=current_setting('f.agent')::uuid),0,'restored access closes the old episode');
select ok((select (r->>'rotationAllowed')::boolean and not (r ? 'statusCode') from restored),
  'normal access has no stale notice and permits ordinary rotation');

select * from finish();
rollback;
