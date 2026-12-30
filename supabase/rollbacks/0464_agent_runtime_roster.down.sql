begin;
do $$ begin
 execute replace(pg_get_functiondef('atum_private.agent_runtime_pre_answering_mode(uuid,uuid,text,text)'::regprocedure),
   'FUNCTION atum_private.agent_runtime_pre_answering_mode(', 'FUNCTION atum.matrix_agent_set_answering_mode(');
end $$;
drop function atum_private.agent_runtime_pre_answering_mode(uuid,uuid,text,text);
drop trigger agent_runtime_answering_guard on atum.matrix_agents;
drop function atum_private.agent_runtime_answering_guard();
drop trigger agent_runtime_cloud_answering on atum_private.agent_runtime;
drop function atum_private.agent_runtime_cloud_answering();
-- Stored cloud intent is retained, not fabricated into local on rollback.
do $$
begin
 execute replace(pg_get_functiondef('atum_private.agent_runtime_pre_agents_projection(uuid)'::regprocedure),
   'FUNCTION atum_private.agent_runtime_pre_agents_projection(', 'FUNCTION atum.matrix_agents_projection(');
end $$;
drop function atum_private.agent_roster_runtime(uuid,uuid);
drop function atum_private.agent_runtime_pre_agents_projection(uuid);
commit;
