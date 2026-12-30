-- Never discard an import receipt: it is the record of which old jobs became which routines and which were
-- not moved (and why). Repeatable: every drop is conditional so a second run is a no-op.
begin;

do $$ declare receipts bigint; begin
  -- Dynamic so a repeat run (table already gone) does not fail while planning the count.
  if to_regclass('atum_private.agent_routine_imports') is not null then
    execute 'select count(*) from atum_private.agent_routine_imports' into receipts;
    if receipts>0 then raise exception '0252 rollback refused: import receipts exist'; end if;
  end if;
end $$;

drop trigger if exists agent_routine_import_after_inventory on atum_private.agent_routine_inventory;
drop function if exists atum_private.agent_routine_import_enable_on_clear();
drop function if exists atum.cloud_controller_agent_routine_import(uuid,uuid,text,jsonb);
drop function if exists atum_private.agent_routine_import_draft_valid(jsonb);
drop function if exists atum_private.agent_routine_import_result(text,text,text);
drop table if exists atum_private.agent_routine_import_items;
drop table if exists atum_private.agent_routine_imports;

commit;
