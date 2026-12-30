-- Never discard a seed receipt: dropping it would let a routine the owner deleted come back.
-- Repeatable: every drop is conditional so a second run is a no-op.
begin;

do $$ declare receipts bigint; begin
  -- Dynamic so a repeat run (table already gone) does not fail while planning the count.
  if to_regclass('atum_private.agent_routine_seeds') is not null then
    execute 'select count(*) from atum_private.agent_routine_seeds' into receipts;
    if receipts>0 then raise exception '0250 rollback refused: seed receipts exist'; end if;
  end if;
end $$;

drop trigger if exists agent_routine_seed_after_inventory on atum_private.agent_routine_inventory;
drop trigger if exists agent_routine_seed_after_enrollment on atum_private.cloud_enrollments;
drop function if exists atum_private.agent_routine_seed_on_inventory();
drop function if exists atum_private.agent_routine_seed_on_enrollment();
drop function if exists atum.cloud_controller_agent_routine_command(uuid,uuid,text,jsonb);
drop function if exists atum_private.agent_routine_command_refused(text,text,bigint);
drop function if exists atum_private.ensure_default_routines(uuid);
drop table if exists atum_private.agent_routine_seeds;
drop table if exists atum_private.agent_routine_seed_settings;

commit;
