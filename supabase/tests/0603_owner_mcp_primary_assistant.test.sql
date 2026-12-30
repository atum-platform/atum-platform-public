\set ON_ERROR_STOP on
begin;
set local search_path=public,extensions;
create extension if not exists pgtap with schema extensions;
select no_plan();
\ir fixtures/0465_hermes_chats.seed.sql

-- 1. Active default cloud Hermes assistant resolves with exact fields.
set local role service_role;
select is(
  atum.owner_mcp_primary_assistant(current_setting('ch.owner')::uuid),
  jsonb_build_object(
    'owner', current_setting('ch.owner')::uuid,
    'agent', current_setting('ch.agent')::uuid,
    'runtime', 'hermes',
    'audience', 'owner',
    'state', 'active',
    'desired', 'running',
    'computer', '46500000-0000-4000-8000-000000000003'::uuid,
    'incarnation', '46500000-0000-4000-8000-000000000004'::uuid,
    'generation', 1
  ),
  'active default cloud Hermes assistant resolves with expected JSON payload'
);
select is(
  atum.owner_mcp_primary_assistant(gen_random_uuid()),
  null::jsonb,
  'unknown owner returns null'
);
reset role;

-- 2. Non-human principal (organization) returns null.
select set_config('al.org', gen_random_uuid()::text, true);
insert into atum.principals(id, kind) values (current_setting('al.org')::uuid, 'organization');
set local role service_role;
select is(
  atum.owner_mcp_primary_assistant(current_setting('al.org')::uuid),
  null::jsonb,
  'organization principal returns null'
);
reset role;

-- 3. Non-default assistant only returns null.
savepoint sp_non_default;
update atum.assistants
  set is_default = false
  where owner_principal = current_setting('ch.owner')::uuid
    and principal = current_setting('ch.agent')::uuid;
set local role service_role;
select is(
  atum.owner_mcp_primary_assistant(current_setting('ch.owner')::uuid),
  null::jsonb,
  'non-default assistant returns null'
);
reset role;
rollback to savepoint sp_non_default;

-- 4. Retired assistant returns null (non-default retired per assistants_default_is_never_retired).
savepoint sp_retired;
update atum.assistants
  set is_default = false, status = 'retired'
  where owner_principal = current_setting('ch.owner')::uuid
    and principal = current_setting('ch.agent')::uuid;
set local role service_role;
select is(
  atum.owner_mcp_primary_assistant(current_setting('ch.owner')::uuid),
  null::jsonb,
  'retired assistant returns null'
);
reset role;
rollback to savepoint sp_retired;

-- 5. Suspended owner returns null.
savepoint sp_suspended_owner;
update atum.principals set state = 'suspended' where id = current_setting('ch.owner')::uuid;
set local role service_role;
select is(
  atum.owner_mcp_primary_assistant(current_setting('ch.owner')::uuid),
  null::jsonb,
  'suspended owner returns null'
);
reset role;
rollback to savepoint sp_suspended_owner;

-- 6. Suspended agent principal returns null.
savepoint sp_suspended_agent;
update atum.principals set state = 'suspended' where id = current_setting('ch.agent')::uuid;
set local role service_role;
select is(
  atum.owner_mcp_primary_assistant(current_setting('ch.owner')::uuid),
  null::jsonb,
  'suspended agent returns null'
);
reset role;
rollback to savepoint sp_suspended_agent;

-- 7. Controller-only runtime returns null.
savepoint sp_controller;
update atum_private.agent_runtime
  set runtime = 'controller'
  where owner = current_setting('ch.owner')::uuid
    and agent = current_setting('ch.agent')::uuid;
set local role service_role;
select is(
  atum.owner_mcp_primary_assistant(current_setting('ch.owner')::uuid),
  null::jsonb,
  'controller-only runtime returns null'
);
reset role;
rollback to savepoint sp_controller;

-- 8. Untrusted or revoked cloud enrollment returns null.
savepoint sp_untrusted;
update atum_private.cloud_enrollments
  set trust = 'pending'
  where owner = current_setting('ch.owner')::uuid
    and agent = current_setting('ch.agent')::uuid;
set local role service_role;
select is(
  atum.owner_mcp_primary_assistant(current_setting('ch.owner')::uuid),
  null::jsonb,
  'untrusted cloud enrollment returns null'
);
reset role;
update atum_private.cloud_enrollments
  set trust = 'trusted', state = 'revoked'
  where owner = current_setting('ch.owner')::uuid
    and agent = current_setting('ch.agent')::uuid;
set local role service_role;
select is(
  atum.owner_mcp_primary_assistant(current_setting('ch.owner')::uuid),
  null::jsonb,
  'revoked cloud enrollment returns null'
);
reset role;
rollback to savepoint sp_untrusted;

-- 9. Missing incarnation returns null.
savepoint sp_no_incarnation;
update atum_private.agent_runtime
  set incarnation = null
  where owner = current_setting('ch.owner')::uuid
    and agent = current_setting('ch.agent')::uuid;
set local role service_role;
select is(
  atum.owner_mcp_primary_assistant(current_setting('ch.owner')::uuid),
  null::jsonb,
  'missing incarnation returns null'
);
reset role;
rollback to savepoint sp_no_incarnation;

-- 10. Non-cloud (owner without cloud enrollment) returns null.
savepoint sp_no_cloud;
delete from atum_private.cloud_enrollments
  where owner = current_setting('ch.owner')::uuid
    and agent = current_setting('ch.agent')::uuid;
set local role service_role;
select is(
  atum.owner_mcp_primary_assistant(current_setting('ch.owner')::uuid),
  null::jsonb,
  'non-cloud assistant without enrollment returns null'
);
reset role;
rollback to savepoint sp_no_cloud;

-- 11. Privilege check: service_role only.
select ok(
  has_function_privilege('service_role', 'atum.owner_mcp_primary_assistant(uuid)', 'execute')
  and not has_function_privilege('public', 'atum.owner_mcp_primary_assistant(uuid)', 'execute')
  and not has_function_privilege('anon', 'atum.owner_mcp_primary_assistant(uuid)', 'execute')
  and not has_function_privilege('authenticated', 'atum.owner_mcp_primary_assistant(uuid)', 'execute')
  and not has_function_privilege('ledger_service', 'atum.owner_mcp_primary_assistant(uuid)', 'execute')
  and not has_function_privilege('atum_drive_ingress', 'atum.owner_mcp_primary_assistant(uuid)', 'execute'),
  'only service_role is granted execute on atum.owner_mcp_primary_assistant(uuid)'
);

select * from finish();
rollback;
