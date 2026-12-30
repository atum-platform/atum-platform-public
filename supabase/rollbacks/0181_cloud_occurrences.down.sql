-- Rollback of 0181_cloud_occurrences. Drops the occurrence ledger and its route function.
-- A dispatched or completed occurrence's invocation, grant, reservation and outcome rows are
-- ordinary ledger history and are kept. Roll back 0182 (the agent home, whose commit
-- completes occurrences) first.
begin;
do $$ begin
  if to_regclass('atum_private.cloud_agent_queue') is not null then
    raise exception '0181 rollback: roll back 0182_cloud_agent_home first';
  end if;
end $$;
drop function atum.cloud_controller_occurrence(uuid,text,uuid,jsonb);
drop function atum_private.cloud_occurrence_complete(uuid,uuid,text,integer);
drop function atum_private.cloud_occurrence_json(atum_private.cloud_occurrences);
drop table atum_private.cloud_occurrences;
commit;
