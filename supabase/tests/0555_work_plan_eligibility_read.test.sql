\set ON_ERROR_STOP on
begin;
set local search_path = public, extensions;
select no_plan();

\if :{?reuse_seed}
select set_config('w.owner', owner::text, true), set_config('w.a1', principal::text, true)
from atum.matrix_agents where mas_user = 'wrelay-a1';
select set_config('w.a2', principal::text, true) from atum.matrix_agents where mas_user = 'wrelay-a2';
select set_config('w.other', owner::text, true), set_config('w.b1', principal::text, true)
from atum.matrix_agents where mas_user = 'wrelay-b1';
select set_config('w.dev', 'e1b1d4e3-8f72-4a1b-8d4c-3e5f7a9b1c2d', true);
select set_config('w.dev2', 'e2b1d4e3-8f72-4a1b-8d4c-3e5f7a9b1c2d', true);
\else
\ir fixtures/0536_work_relay.inline-seed.sql
\endif

create function pg_temp.plan_report(p_provider text, p_models jsonb, p_device text) returns jsonb language sql as $$
  select atum.device_service_work_subscription_report(current_setting('w.owner')::uuid, jsonb_build_object(
    'operation', 'work_subscription_report', 'accountId', current_setting('w.owner'),
    'deviceServiceId', p_device, 'routeEpoch', 1, 'provider', p_provider,
    'state', case when p_models is null then 'disconnected' else 'connected' end,
    'observedAt', floor(extract(epoch from clock_timestamp()) * 1000),
    'models', coalesce(p_models, '[]'::jsonb)
  ))
$$;

create function pg_temp.catalogue(p_agent uuid default current_setting('w.a1')::uuid) returns jsonb language sql as $$
  select atum.device_service_work_plan_eligibility_read(
    current_setting('w.owner')::uuid, p_agent, array['codex', 'claude', 'antigravity'])
$$;
create function pg_temp.plan_row(p_plan text, p_agent uuid default current_setting('w.a1')::uuid) returns jsonb language sql as $$
  select p from jsonb_array_elements(pg_temp.catalogue(p_agent)->'plans') p where p->>'plan' = p_plan
$$;
create function pg_temp.publish(p_device text) returns jsonb language sql as $$
  select atum.device_service_work_t3_mcp_set(current_setting('w.owner')::uuid, p_device::uuid,
    'https://mac.work.test/mcp', 'v1.' || repeat('a', 16) || '.' || repeat('b', 22) || '.cc', 1,
    floor(extract(epoch from clock_timestamp()) * 1000)::bigint + 600000)
$$;

-- The shared seed has a connected Codex Mac with an empty legacy catalogue.
select is(pg_temp.plan_row('codex')->>'status', 'unavailable', 'no publication and no displayable Codex model');
select is(pg_temp.plan_row('claude')->>'status', 'connect', 'an unreported plan offers Connect');

select pg_temp.publish(current_setting('w.dev2'));
select pg_temp.plan_report('claude',
  '[{"id":"claude-opus-5-5","displayName":"Unpublished Name"},{"id":"unpublished-only","displayName":"Unpublished Only"}]',
  current_setting('w.dev'));
select is(pg_temp.plan_row('claude'), '{"plan":"claude","status":"unavailable","models":[]}'::jsonb,
  'a connection and a publication on different Macs never combine');

select pg_temp.plan_report('claude', '[{"id":"claude-opus-5-5","displayName":"Claude Opus 5.5"}]',
  current_setting('w.dev2'));
select is(pg_temp.catalogue(), '{
  "plans":[
    {"plan":"codex","status":"unavailable","models":[]},
    {"plan":"claude","status":"selectable","models":[{"id":"claude-opus-5-5","displayName":"Claude Opus 5.5"}]},
    {"plan":"antigravity","status":"connect","models":[]}
  ]
}'::jsonb, 'the HTTP example includes only display fields from the same published Mac');

select pg_temp.publish(current_setting('w.dev'));
select is(pg_temp.plan_row('codex'), '{"plan":"codex","status":"unavailable","models":[]}'::jsonb,
  'a published legacy Codex catalogue supplies no displayable IDs');

select pg_temp.plan_report('codex', '[{"id":"gpt-6.2-sol","displayName":"GPT-6.2 Sol"}]', current_setting('w.dev2'));
select pg_temp.plan_report('antigravity', '[{"id":"gemini-fixture","displayName":"Gemini Fixture"}]', current_setting('w.dev'));
select is(jsonb_array_length(pg_temp.plan_row('claude')->'models'), 2,
  'model IDs are deduplicated across two published Macs');
select is((select count(*) from jsonb_array_elements(pg_temp.catalogue()->'plans') p where p->>'status' = 'selectable'),
  3::bigint, 'fixture exercises selectable rows for all supported plans');

-- Use each advertised ID with the existing write and its actual revision fence.
create function pg_temp.pick(p_plan text, p_model text, p_agent uuid default current_setting('w.a1')::uuid) returns jsonb language sql as $$
  select atum.device_service_work_selection_set(current_setting('w.owner')::uuid, jsonb_build_object(
    'operation', 'work_selection_set',
    'agentPrincipal', p_agent,
    'expectedRevision', atum.device_service_work_selection_read(current_setting('w.owner')::uuid, p_agent)->'revision',
    'selection', jsonb_build_object('provider', 'atum-work', 'plan', p_plan, 'model', p_model)
  ))
$$;
select is(pg_temp.pick(p->>'plan', model->>'id') - 'revision',
  jsonb_build_object('provider', 'atum-work', 'plan', p->>'plan', 'model', model->>'id'),
  format('work_selection_set accepts %s/%s from the eligibility read', p->>'plan', model->>'id'))
from jsonb_array_elements(pg_temp.catalogue()->'plans') p
cross join lateral jsonb_array_elements(p->'models') model
where p->>'status' = 'selectable';

-- The second agent has never saved a choice and must be able to initialize one.
select is(atum.device_service_work_selection_read(current_setting('w.owner')::uuid,
  current_setting('w.a2')::uuid)->>'revision', '0', 'the second agent starts at revision 0');
update atum_private.matrix_model_policy set active = false where singleton;
select is(pg_temp.plan_row('codex', current_setting('w.a2')::uuid),
  '{"plan":"codex","status":"unavailable","models":[]}'::jsonb,
  'a first choice is unavailable when the managed policy is disabled');
select is(pg_temp.plan_row('codex')->>'status', 'selectable',
  'an existing choice can still be updated when the managed policy is disabled');
update atum_private.matrix_model_policy set active = true where singleton;
update atum_private.matrix_model_catalog set active = false where alias = 'nguyet-thuc';
select is(pg_temp.plan_row('codex', current_setting('w.a2')::uuid),
  '{"plan":"codex","status":"unavailable","models":[]}'::jsonb,
  'a first choice is unavailable when the managed default model is disabled');
update atum_private.matrix_model_catalog set active = true where alias = 'nguyet-thuc';
select is(pg_temp.plan_row('codex', current_setting('w.a2')::uuid),
  '{"plan":"codex","status":"selectable","models":[{"id":"gpt-6.2-sol","displayName":"GPT-6.2 Sol"}]}'::jsonb,
  'revision 0 offers the reported model when the managed policy and default are active');
select is(pg_temp.pick('codex', 'gpt-6.2-sol', current_setting('w.a2')::uuid),
  '{"provider":"atum-work","plan":"codex","model":"gpt-6.2-sol","revision":1}'::jsonb,
  'work_selection_set accepts the advertised model at revision 0 and creates revision 1');

select set_config('w.before_stale', pg_temp.catalogue()::text, true);
update atum_private.work_subscription_facts set recorded_at = clock_timestamp() - interval '2 days'
where device_service_id = current_setting('w.dev2')::uuid and provider = 'codex';
select is(atum_private.work_subscription_status(current_setting('w.dev2')::uuid, 'codex'), 'stale',
  'the second Mac report has aged to stale');
select is(pg_temp.catalogue(), current_setting('w.before_stale')::jsonb,
  'an aged report remains usable while the Mac publication is valid');

insert into atum.app_subjects(id, app_id, principal, subject_token) values (
  '55400000-0000-4000-8000-000000000001', '00000000-0000-4000-8000-000000000001',
  current_setting('w.owner')::uuid, atum.new_pairwise_subject_token());
with installation as (
  insert into atum.app_installations(app_id, principal, subject_id) values (
    '00000000-0000-4000-8000-000000000001', current_setting('w.owner')::uuid, '55400000-0000-4000-8000-000000000001')
  returning id, app_id
)
update atum.matrix_agents a set app_id = installation.app_id, installation_id = installation.id
from installation where a.principal = current_setting('w.a2')::uuid;
select is(atum.device_service_work_plan_eligibility_read(current_setting('w.owner')::uuid,
  current_setting('w.a2')::uuid, array['codex', 'claude', 'antigravity']),
  '{"plans":[{"plan":"codex","status":"unavailable","models":[]},{"plan":"claude","status":"unavailable","models":[]},{"plan":"antigravity","status":"unavailable","models":[]}]}'::jsonb,
  'an owned app agent has no eligible plans even with published models');

update atum_private.device_service_work_t3_mcp set expires_at_ms = 1
where device_service_id = current_setting('w.dev')::uuid;
select is(pg_temp.plan_row('antigravity'), '{"plan":"antigravity","status":"unavailable","models":[]}'::jsonb,
  'expiry removes the only published model for the plan');
select is(pg_temp.plan_row('claude')->'models', '[{"id":"claude-opus-5-5","displayName":"Claude Opus 5.5"}]'::jsonb,
  'expiry removes only the expired Mac models when another Mac is published');
select is(pg_temp.pick('antigravity', 'gemini-fixture')->>'model', 'gemini-fixture',
  'the selection write still accepts a listed connected model after publication expiry');

select pg_temp.plan_report('claude', null, current_setting('w.dev2'));
select is(pg_temp.plan_row('claude')->>'status', 'unavailable',
  'a disconnected published Mac cannot supply models for the other Mac');
select atum.device_service_revoke(current_setting('w.owner')::uuid, current_setting('w.dev')::uuid);
select is(pg_temp.plan_row('claude')->>'status', 'connect', 'revoked and disconnected Macs do not count as connected');
update atum_private.device_services set enrollment_epoch = enrollment_epoch + 1
where device_service_id = current_setting('w.dev2')::uuid;
select is(pg_temp.plan_row('codex')->>'status', 'connect', 'facts from a previous enrollment epoch do not count');

select throws_ok($q$select atum.device_service_work_plan_eligibility_read(current_setting('w.other')::uuid,
  current_setting('w.a1')::uuid, array['codex'])$q$, 'P0001', 'matrix_not_found', 'another owner cannot read this agent');
select is(atum.device_service_work_plan_eligibility_read(current_setting('w.other')::uuid,
  current_setting('w.b1')::uuid, array['claude', 'codex']),
  '{"plans":[{"plan":"claude","status":"connect","models":[]},{"plan":"codex","status":"connect","models":[]}]}'::jsonb,
  'the server list determines the plan rows and another owner sees none of the fixture Macs');

select ok(has_function_privilege('service_role', 'atum.device_service_work_plan_eligibility_read(uuid,uuid,text[])', 'execute')
  and not has_function_privilege('authenticated', 'atum.device_service_work_plan_eligibility_read(uuid,uuid,text[])', 'execute')
  and not has_function_privilege('anon', 'atum.device_service_work_plan_eligibility_read(uuid,uuid,text[])', 'execute'),
  'only the Shell service role has Data API execute access');

select * from finish();
rollback;
