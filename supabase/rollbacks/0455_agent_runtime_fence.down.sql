begin;
-- Never discard an epoch or re-enable an outgoing runtime during rollback.
do $$ begin
 if exists(select 1 from atum_private.agent_runtime) then raise exception '0455 rollback refused: runtime records exist'; end if;
end $$;
do $$ declare t text; f regprocedure; begin
 foreach t in array array['atum.matrix_executors','atum_private.matrix_executor_leases','atum.matrix_invocations','atum_private.cloud_agent_queue','atum_private.cloud_agent_outbox','atum_private.cloud_occurrences','atum_private.agent_routines'] loop
 execute format('drop trigger agent_runtime_prelock on %s',t); end loop;
 for f in select p.oid::regprocedure from pg_proc p join pg_namespace n on n.oid=p.pronamespace where n.nspname='atum' and p.proname in ('agent_runtime_configure','agent_runtime_host_register','agent_runtime_host_snapshot','agent_runtime_start','agent_runtime_credential_check','agent_runtime_credential_renew','agent_runtime_drained','agent_runtime_expire_moves') loop execute format('drop function %s',f); end loop;
end $$;
drop function atum_private.agent_runtime_prelock();
drop table atum_private.agent_runtime_credentials;
drop table atum_private.agent_runtime_hosts;
drop trigger agent_runtime_executor on atum.matrix_executors;
drop trigger agent_runtime_lease on atum_private.matrix_executor_leases;
drop trigger agent_runtime_invocation on atum.matrix_invocations;
drop trigger agent_runtime_queue on atum_private.cloud_agent_queue;
drop trigger agent_runtime_outbox on atum_private.cloud_agent_outbox;
drop trigger agent_runtime_occurrence on atum_private.cloud_occurrences;
drop trigger agent_runtime_routine on atum_private.agent_routines;
drop function atum_private.agent_runtime_old_path_gate();
drop function atum.agent_runtime_snapshot(uuid,uuid);
drop function atum.agent_runtime_guard(uuid,uuid,text,bigint,uuid);
drop function atum.agent_runtime_finish(uuid,uuid,bigint,uuid,jsonb,jsonb);
drop function atum.agent_runtime_begin(uuid,uuid,bigint,text,uuid);
drop function atum.agent_runtime_abort(uuid,uuid,bigint,uuid);
drop function atum.agent_runtime_read(uuid,uuid);
drop table atum_private.agent_runtime;
alter table atum_private.cloud_agent_outbox drop constraint cloud_agent_outbox_state_check;
alter table atum_private.cloud_agent_outbox add constraint cloud_agent_outbox_state_check check(state in ('committed','published'));
commit;
