-- Rollback 0615: restore 0219 atum.agent_service_status(uuid,uuid) from hermes_pre_agent_service_status
-- and drop the private delegation helper.
begin;
set local lock_timeout = '5s';

do $$ declare definition text; restored text; begin
  if to_regprocedure('atum_private.hermes_pre_agent_service_status(uuid,uuid)') is null then
    raise exception '0615 rollback refused: atum_private.hermes_pre_agent_service_status(uuid,uuid) is missing';
  end if;
  definition := pg_get_functiondef('atum_private.hermes_pre_agent_service_status(uuid,uuid)'::regprocedure);
  restored := replace(definition,
    'FUNCTION atum_private.hermes_pre_agent_service_status(',
    'FUNCTION atum.agent_service_status(');
  if restored = definition then
    raise exception '0615 rollback refused: unable to restore atum.agent_service_status(uuid,uuid)';
  end if;
  execute restored;
end $$;

revoke all on function atum.agent_service_status(uuid,uuid) from public,anon,authenticated;
grant execute on function atum.agent_service_status(uuid,uuid) to service_role;
drop function atum_private.hermes_pre_agent_service_status(uuid,uuid);

commit;
