-- A dedicated trusted chat-host login may inherit only these operator seams.
-- No grant to Shell/service_role or agent-host roles. Credentials are provisioned by ops.
begin;
do $$ begin
 if not exists(select 1 from pg_roles where rolname='atum_ratelimit_preparer') then
 create role atum_ratelimit_preparer nologin; end if;
end $$;
-- PUBLIC EXECUTE is inherited by every role. Audit the assembled catalogue
-- before opening schema USAGE; a role-local REVOKE cannot override PUBLIC.
do $$ declare exposed text; begin
 select string_agg(p.oid::regprocedure::text,', ' order by p.oid::regprocedure::text) into exposed
 from pg_proc p join pg_namespace n on n.oid=p.pronamespace
 where n.nspname='atum' and exists(select 1 from aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a
 where a.grantee=0 and a.privilege_type='EXECUTE');
 if exposed is not null then raise exception '0496 PUBLIC execute audit requires resolution: %',exposed; end if;
end $$;
grant usage on schema atum to atum_ratelimit_preparer;
grant execute on function atum.agent_ratelimit_plan(uuid),atum.agent_ratelimit_record(uuid,uuid,bigint,text)
 to atum_ratelimit_preparer;
-- Preserve the four-field plan contract while prioritizing fresh generations/agents.
do $$ declare body text; changed text; begin
 select pg_get_functiondef('atum.agent_ratelimit_plan(uuid)'::regprocedure) into body;
 changed:=replace(body,'order by r.agent',
 'order by r.generation desc,(select p.created_at from atum.principals p where p.id=r.agent) desc,r.agent');
 if changed=body then raise exception '0496 ratelimit plan predecessor drift'; end if;
 execute changed;
end $$;
commit;
