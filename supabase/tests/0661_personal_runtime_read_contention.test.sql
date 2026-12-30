\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
create extension if not exists pgrowlocks with schema extensions;
set local search_path = public, extensions;
select plan(10);

select set_config('p661.owner',atum.matrix_resolve_principal('https://roster.invalid','P661')->>'principal',true);
select set_config('p661.agent',atum.matrix_assign_agent(current_setting('p661.owner')::uuid,
  'https://roster.invalid','p661-agent','@p661:roster.invalid')::text,true);

-- Observe the row actually locked by the public RPC, including its private wrappers.
create function pg_temp.assistant_lock() returns text[] language sql as $$
  select l.modes from pgrowlocks('atum.assistants') l
    join atum.assistants a on a.ctid=l.locked_row
    where a.principal=current_setting('p661.agent')::uuid and pg_backend_pid()=any(l.pids)
$$;
select is(atum.matrix_agents_projection(current_setting('p661.owner')::uuid)#>>'{0,agentPrincipal}',
  current_setting('p661.agent'),'roster still projects the owned agent');
select is(pg_temp.assistant_lock(),array['For Share'],'roster locks are compatible with bootstrap and other readers');
select is(atum.matrix_agents_model_bootstrap(current_setting('p661.owner')::uuid,null,false)#>>'{agents,0,agentPrincipal}',
  current_setting('p661.agent'),'bootstrap projects the same agent');
select is(pg_temp.assistant_lock(),array['For Share'],'bootstrap retains a compatible shared lock');
select is((atum_private.matrix_owned_assistant(owner_principal,id)).principal,principal,'writer resolves owned agent')
  from atum.assistants where principal=current_setting('p661.agent')::uuid;
select is(pg_temp.assistant_lock(),array['For Update'],'writer helper still locks for update');
select throws_ok($$select atum.matrix_agents_projection(gen_random_uuid())$$,'P0001','matrix_denied','unknown owner denied');

-- Tripwire inside this rolled-back fixture. A personal projection must not
-- even enter the company authority (which locks before denying a personal row).
create or replace function atum_private.company_runtime_scope(p_agent uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  raise exception 'company_probe';
end $$;
select is(atum_private.company_runtime_eligible(current_setting('p661.owner')::uuid,
  current_setting('p661.agent')::uuid),false,'personal agent skips company locks');
select throws_ok($$select atum_private.company_runtime_eligible(gen_random_uuid(),gen_random_uuid())$$,
  'P0001','company_probe','other lookups still propagate unexpected company errors');
select ok(not has_function_privilege('service_role','atum_private.agent_hire_pre_agents_projection(uuid)','execute')
  and not has_function_privilege('service_role','atum_private.company_runtime_eligible(uuid,uuid)','execute'),
  'private helpers stay private');
select * from finish();
rollback;
