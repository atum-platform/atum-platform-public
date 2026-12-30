begin;
-- Never discard live preparation evidence just to roll back code.
do $$ begin
 if exists(select 1 from atum_private.agent_runtime where ratelimit_override_receipt is not null)
 then raise exception '0466 rollback refused: preparation receipts remain'; end if;
end $$;
drop trigger agent_ratelimit_cutover_gate on atum_private.agent_runtime;
drop function atum_private.agent_ratelimit_cutover_gate();
drop function atum.agent_runtime_host_snapshot(uuid,uuid,text);
alter function atum_private.ratelimit_pre_host_snapshot(uuid,uuid,text) set schema atum;
alter function atum.ratelimit_pre_host_snapshot(uuid,uuid,text) rename to agent_runtime_host_snapshot;
grant execute on function atum.agent_runtime_host_snapshot(uuid,uuid,text) to service_role;
do $$ declare f record; definition text; begin
 for f in select p.oid::regprocedure signature,p.proname name from pg_proc p join pg_namespace n on n.oid=p.pronamespace
 where n.nspname='atum_private' and (p.proname like 'ratelimit_pre_agent_runtime_%' or p.proname='ratelimit_pre_host_bridge_stop') loop
   definition:=replace(pg_get_functiondef(f.signature),'FUNCTION atum_private.'||f.name||'(',
     'FUNCTION atum.'||substr(f.name,length('ratelimit_pre_')+1)||'(');
   execute definition;
   execute format('drop function %s',f.signature);
 end loop;
end $$;
drop function atum.agent_ratelimit_plan(uuid),atum.agent_ratelimit_record(uuid,uuid,bigint,text);
drop function atum_private.agent_ratelimit_verified(uuid);
alter table atum_private.agent_runtime drop column ratelimit_override_receipt;
commit;
