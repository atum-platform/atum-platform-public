-- Rehearse locally before release. Retain cap_exhausted evidence and its wider check vocabulary.
begin;
set local lock_timeout='10s';
do $rollback$
declare saved record;
begin
 for saved in select * from atum_private.sweep_lifecycle_rollback_0434 order by signature loop
   if md5((select prosrc from pg_proc where oid=to_regprocedure(saved.signature))) is distinct from saved.applied_md5 then
     raise exception '0434 rollback refused: function drift %',saved.signature;
   end if;
 end loop;
 for saved in select * from atum_private.sweep_lifecycle_rollback_0434 order by signature loop
   execute saved.definition;
 end loop;
end $rollback$;
drop view atum_private.agent_sweep_health;
drop table atum_private.sweep_lifecycle_rollback_0434;
-- Deliberately retain the superset constraint: narrowing would destroy truthful cap evidence.
commit;
