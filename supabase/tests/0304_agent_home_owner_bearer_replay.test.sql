-- Agent-home 2.5 durable request-id replay admission for unsigned owner writes.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

select set_config('b.owner',atum.matrix_resolve_principal('https://bearer-replay.test/','OWNER')->>'principal',true);
select set_config('b.agent',atum.matrix_assign_agent(current_setting('b.owner')::uuid,
  'https://bearer-replay.test/','agent','@agent:bearer-replay.test')::text,true);
select atum.matrix_human_user_record(current_setting('b.owner')::uuid,'https://bearer-replay.test/',
  'OWNER','@owner:bearer-replay.test');
select set_config('b.other',atum.matrix_resolve_principal('https://bearer-replay.test/','OTHER')->>'principal',true);
select set_config('b.request','30400000-0000-4000-8000-000000000001',true);
select set_config('b.input',jsonb_build_object(
  'meta',jsonb_build_object('requestId',current_setting('b.request'),'surface','phone','authenticatedChannel','phone'),
  'idempotencyKey','30400000-0000-4000-8000-000000000002',
  'agentPrincipal',current_setting('b.agent'),'expectedHomeEpoch',1)::text,true);

select has_table('atum_private','agent_home_owner_bearer_replays',
  '0304 creates one private bearer request-id replay table');
select has_function('atum','agent_home_owner_bearer_replay_admit',array['uuid','uuid','text','uuid','jsonb'],
  '0304 exposes the narrow service-role admission function');
select ok(has_function_privilege('service_role',
  'atum.agent_home_owner_bearer_replay_admit(uuid,uuid,text,uuid,jsonb)','execute')
  and not has_function_privilege('authenticated',
    'atum.agent_home_owner_bearer_replay_admit(uuid,uuid,text,uuid,jsonb)','execute'),
  'only the service role may admit bearer replay identity');

select is(atum.agent_home_owner_bearer_replay_admit(
  current_setting('b.owner')::uuid,current_setting('b.agent')::uuid,'owner.home.move.preflight-request',
  current_setting('b.request')::uuid,current_setting('b.input')::jsonb),
  'accepted','the first owner/surface/message/requestId tuple is accepted');
select is(atum.agent_home_owner_bearer_replay_admit(
  current_setting('b.owner')::uuid,current_setting('b.agent')::uuid,'owner.home.move.preflight-request',
  current_setting('b.request')::uuid,current_setting('b.input')::jsonb),
  'replay','the exact bearer-only retry replays');
select throws_ok(format($q$select atum.agent_home_owner_bearer_replay_admit(%L::uuid,%L::uuid,
  'owner.home.move.preflight-request',%L::uuid,%L::jsonb)$q$,
  current_setting('b.owner'),current_setting('b.agent'),current_setting('b.request'),
  (current_setting('b.input')::jsonb||jsonb_build_object('idempotencyKey',
    '30400000-0000-4000-8000-000000000003'))::text),
  'PT409','agent_home_idempotency_conflict',
  'the same requestId with changed effect identity conflicts');
select throws_ok(format($q$select atum.agent_home_owner_bearer_replay_admit(%L::uuid,%L::uuid,
  'owner.home.model-choice.write',%L::uuid,%L::jsonb)$q$,
  current_setting('b.owner'),current_setting('b.agent'),current_setting('b.request'),
  current_setting('b.input')),
  'PT409','agent_home_idempotency_conflict',
  'one owner cannot reuse a requestId across write messages');
select throws_ok(format($q$select atum.agent_home_owner_bearer_replay_admit(%L::uuid,%L::uuid,
  'owner.home.move.preflight-request',%L::uuid,%L::jsonb)$q$,
  current_setting('b.other'),current_setting('b.agent'),current_setting('b.request'),
  current_setting('b.input')),
  '42501','agent_home_denied','another bearer owner cannot reserve replay identity for this agent');
select throws_ok(format($q$select atum.agent_home_owner_bearer_replay_admit(%L::uuid,%L::uuid,
  'owner.home.move.preflight-request',%L::uuid,%L::jsonb)$q$,
  current_setting('b.owner'),current_setting('b.agent'),current_setting('b.request'),
  (current_setting('b.input')::jsonb||jsonb_build_object('meta',jsonb_build_object(
    'requestId',current_setting('b.request'),'surface','phone','authenticatedChannel','phone','signature',repeat('B',86))))::text),
  '22023','agent_home_invalid','partial signing material cannot enter the bearer-only replay path');
select is((select count(*)::text from atum_private.agent_home_owner_bearer_replays),'1',
  'refusals create no extra replay rows');

select * from finish();
rollback;
