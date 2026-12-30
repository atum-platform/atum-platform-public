begin;
do $$ declare f record; begin
 if exists(select 1 from atum_private.agent_runtime_placements) then raise exception '0479 rollback refused: placed agents require explicit retirement'; end if;
 for f in select definition from atum_private.born_hermes_predecessors loop execute f.definition; end loop;
end $$;
drop function atum.agent_runtime_matrix_session(text);
drop function atum.agent_runtime_signup_finish(uuid,uuid,uuid),atum.agent_runtime_signup_store(uuid,uuid,uuid,text,text,text,timestamptz),atum.agent_runtime_signup_claim(uuid,uuid,uuid),atum.agent_runtime_provision(uuid,uuid);
drop function atum_private.born_hermes_pre_projection(uuid);
drop function atum_private.agent_runtime_enrolled(uuid,uuid);
drop table atum_private.agent_runtime_placements,atum_private.agent_runtime_placement_hosts,atum_private.born_hermes_predecessors;
commit;
