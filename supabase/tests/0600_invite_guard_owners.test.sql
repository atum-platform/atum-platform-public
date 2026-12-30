begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(13);

select ok(not has_function_privilege('anon', 'atum.invite_guard_agent_owners()', 'execute'),
  'anonymous clients cannot export owner bindings');
select ok(not has_function_privilege('authenticated', 'atum.invite_guard_agent_owners()', 'execute'),
  'signed-in clients cannot export owner bindings');
select ok(not has_function_privilege('service_role', 'atum.invite_guard_agent_owners()', 'execute'),
  'Shell cannot export owner bindings');
select ok(not has_table_privilege('atum_ratelimit_preparer', 'atum.matrix_agents', 'select')
  and not has_table_privilege('atum_ratelimit_preparer', 'atum_private.human_matrix_users', 'select'),
  'the operator gets no direct table access');

select set_config('t.issuer', 'https://auth.atumplatform.com/', true);
select set_config('t.mxid', '@agent-0600abcdef0123456789:atumplatform.com', true);
select set_config('t.human_mxid', '@invite-guard-owner-0600:atumplatform.com', true);
select set_config('t.owner', atum.matrix_resolve_principal(current_setting('t.issuer'),
  'InviteGuardOwner0600')->>'principal', true);
select set_config('t.agent', atum.matrix_assign_agent(current_setting('t.owner')::uuid,
  current_setting('t.issuer'), 'InviteGuardAgent0600', current_setting('t.mxid'))::text, true);
select is(atum.invite_guard_agent_owners()->>current_setting('t.mxid'), null::text,
  'Matrix binding without a recorded human ID is omitted');
select atum.matrix_human_user_record(current_setting('t.owner')::uuid, current_setting('t.issuer'),
  'InviteGuardOwner0600', current_setting('t.human_mxid'));

grant atum_ratelimit_preparer to current_user;
set local role atum_ratelimit_preparer;
select set_config('t.raw_map', atum.invite_guard_agent_owners()::text, true);
reset role;
select is(current_setting('t.raw_map')::jsonb->>current_setting('t.mxid'),
  current_setting('t.human_mxid'), 'the operator gets the active agent and its recorded human owner');
select is(atum.invite_guard_agent_owners()::text, current_setting('t.raw_map'),
  'the same snapshot exports the same JSON');

update atum.principals set state = 'suspended' where id = current_setting('t.owner')::uuid;
select is(atum.invite_guard_agent_owners()->>current_setting('t.mxid'), null::text, 'suspended owner is omitted');
update atum.principals set state = 'active' where id = current_setting('t.owner')::uuid;
update atum.principals set state = 'suspended' where id = current_setting('t.agent')::uuid;
select is(atum.invite_guard_agent_owners()->>current_setting('t.mxid'), null::text, 'suspended agent is omitted');
update atum.principals set state = 'active' where id = current_setting('t.agent')::uuid;

update atum.matrix_agents set issuer = 'https://remote.example/' where principal = current_setting('t.agent')::uuid;
select is(atum.invite_guard_agent_owners()->>current_setting('t.mxid'), null::text, 'foreign issuer is omitted');
update atum.matrix_agents set issuer = current_setting('t.issuer') where principal = current_setting('t.agent')::uuid;
update atum.matrix_agents set matrix_user = '@agent-0600abcdef0123456789:remote.example'
  where principal = current_setting('t.agent')::uuid;
select is(atum.invite_guard_agent_owners()->>'@agent-0600abcdef0123456789:remote.example', null::text,
  'foreign agent ID is omitted');
update atum.matrix_agents set matrix_user = current_setting('t.mxid') where principal = current_setting('t.agent')::uuid;

update atum_private.human_matrix_users set matrix_user = '@app-invite-guard-0600:atumplatform.com'
  where principal = current_setting('t.owner')::uuid;
select is(atum.invite_guard_agent_owners()->>current_setting('t.mxid'), null::text, 'reserved owner prefix is omitted');
update atum_private.human_matrix_users set matrix_user = current_setting('t.human_mxid')
  where principal = current_setting('t.owner')::uuid;

update atum.assistants set is_default = false, status = 'retired' where principal = current_setting('t.agent')::uuid;
select is(atum.invite_guard_agent_owners()->>current_setting('t.mxid'), null::text,
  'retired assistant is omitted even though its principal is active');

select * from finish();
rollback;
