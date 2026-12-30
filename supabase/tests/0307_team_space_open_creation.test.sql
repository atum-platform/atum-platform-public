-- 0307: any active human may create a Team Space company; agents, apps, organizations and suspended people may not,
-- and every per-person limit still holds. The pilot allowlist is no longer read.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

create function pg_temp.err(p_sql text) returns text language plpgsql as $$
begin execute p_sql; return 'no error';
exception when others then return sqlstate||'/'||sqlerrm||'/'; end $$;
create function pg_temp.create_as(p_actor text,p_name text) returns text language sql as $$
  select pg_temp.err(format('select atum.company_workspace_command_v11(%L,%L,null,%L)',p_actor,'create',
    jsonb_build_object('requestId',gen_random_uuid(),'displayName',p_name)))
$$;

-- ── Fixture: nobody is on the allowlist ───────────────────────────────────────────────
select set_config('s.issuer','https://open-creation.test/'||gen_random_uuid(),true);
select set_config('s.fresh',atum.matrix_resolve_principal(current_setting('s.issuer'),'fresh')->>'principal',true);
select set_config('s.heavy',atum.matrix_resolve_principal(current_setting('s.issuer'),'heavy')->>'principal',true);
select set_config('s.sleeper',atum.matrix_resolve_principal(current_setting('s.issuer'),'sleeper')->>'principal',true);
select set_config('s.agent',atum.matrix_assign_agent(current_setting('s.fresh')::uuid,
  current_setting('s.issuer'),'OPENAGENT','@open-agent:open-creation.test')::text,true);
do $$ begin
  perform set_config('s.app',(with i as (select gen_random_uuid() id) select id::text from i),true);
  insert into atum.principals(id,kind) values(current_setting('s.app')::uuid,'app');
  perform set_config('s.org',(with i as (select gen_random_uuid() id) select id::text from i),true);
  insert into atum.principals(id,kind) values(current_setting('s.org')::uuid,'organization');
end $$;
select is((select count(*) from atum_private.company_creation_allowlist where principal in
  (current_setting('s.fresh')::uuid,current_setting('s.heavy')::uuid)),0::bigint,'the people under test are not on the allowlist');

-- ── Who is admitted ───────────────────────────────────────────────────────────────────
select ok(atum_private.company_admitted(current_setting('s.fresh')::uuid),'a fresh active human is admitted');
select ok(not atum_private.company_admitted(current_setting('s.agent')::uuid),'an agent principal is not admitted');
select ok(not atum_private.company_admitted(current_setting('s.app')::uuid),'an app principal is not admitted');
select ok(not atum_private.company_admitted(current_setting('s.org')::uuid),'an organization principal is not admitted');
select ok(not atum_private.company_admitted(gen_random_uuid()),'an unknown principal is not admitted');
select ok(not atum_private.company_admitted(null),'null is not admitted');
update atum.principals set state='suspended' where id=current_setting('s.sleeper')::uuid;
select ok(not atum_private.company_admitted(current_setting('s.sleeper')::uuid),'a suspended human is not admitted');
select ok(not exists(select 1 from atum.principals p where p.kind='human' and p.state='active'
    and not exists(select 1 from atum.principal_identities i where i.principal=p.id)
    and atum_private.company_admitted(p.id)),'a human without a sign-in identity is never admitted');
select is(obj_description('atum_private.company_admitted(uuid)'::regprocedure,'pg_proc'),
  '0307: any active human with a sign-in identity; the pilot allowlist (0248) is no longer read','the marker the older suites read');

-- ── The command, as production calls it ───────────────────────────────────────────────
select is(pg_temp.create_as(current_setting('s.fresh'),'Open company'),'no error','a fresh human creates a company');
select is((select count(*) from atum_private.company_workspaces where created_by=current_setting('s.fresh')::uuid),1::bigint,
  'the company exists');
select is(atum.company_workspace_command_v11(current_setting('s.fresh')::uuid,'list',null,'{}')#>>'{canCreate}','true',
  'canCreate reads the same open gate');
select isnt(pg_temp.create_as(current_setting('s.agent'),'Agent company'),'no error','an agent cannot create a company');
select isnt(pg_temp.create_as(current_setting('s.app'),'App company'),'no error','an app cannot create a company');
select isnt(pg_temp.create_as(current_setting('s.sleeper'),'Suspended company'),'no error','a suspended human cannot create a company');
select is((select count(*) from atum_private.company_workspaces w where w.created_by in
  (current_setting('s.agent')::uuid,current_setting('s.app')::uuid,current_setting('s.sleeper')::uuid)),0::bigint,
  'none of those left a company behind');

-- ── The allowlist table is kept but no longer decides ────────────────────────────────
insert into atum_private.company_creation_allowlist(principal,note) values(current_setting('s.agent')::uuid,'0307: must not matter');
select ok(not atum_private.company_admitted(current_setting('s.agent')::uuid),'an allowlist row does not admit an agent');
delete from atum_private.company_creation_allowlist where principal=current_setting('s.agent')::uuid;
insert into atum_private.company_creation_allowlist(principal,note) values(current_setting('s.fresh')::uuid,'0307: must not matter');
delete from atum_private.company_creation_allowlist where principal=current_setting('s.fresh')::uuid;
select ok(atum_private.company_admitted(current_setting('s.fresh')::uuid),'removing a row does not close creation');

-- ── The per-person limits still hold ──────────────────────────────────────────────────
select is(pg_temp.create_as(current_setting('s.heavy'),'Company '||g),'no error','company '||g||' of ten') from generate_series(1,10) g;
select is(pg_temp.create_as(current_setting('s.heavy'),'Company eleven'),'PT429/matrix_company_limit/','the eleventh company is refused');
select is((select count(*) from atum_private.company_workspaces where created_by=current_setting('s.heavy')::uuid),10::bigint,
  'exactly ten exist');

-- ── Privileges unchanged: private, not callable by a client role ──────────────────────
select ok(not exists(select 1 from unnest(array['public','anon','authenticated','service_role']) r
  where has_function_privilege(r,'atum_private.company_admitted(uuid)','EXECUTE')),'no client role executes company_admitted');
select ok((select prosecdef and proconfig='{"search_path=pg_catalog, pg_temp"}' from pg_proc
  where oid='atum_private.company_admitted(uuid)'::regprocedure),'it is still security definer with the pinned search path');

select * from finish();
rollback;
