-- Never erase suppression as a routine rollback. Disable the runtime instead.
begin;
do $$ begin
  if exists(select 1 from atum_private.brain_memory_control) then
    raise exception '0259 rollback refused: durable privacy state exists';
  end if;
end $$;
drop function atum_private.brain_memory_control(uuid,text);
drop table atum_private.brain_memory_control;
commit;
