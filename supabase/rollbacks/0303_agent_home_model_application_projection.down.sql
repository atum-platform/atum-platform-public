-- Roll back 0303 agent-home model-application projection authority.
begin;
set local lock_timeout = '10s';

do $guard$
begin
  if exists(select 1 from atum_private.agent_home_model_applications)
    or exists(select 1 from atum_private.agent_home_model_application_requests) then
    raise exception 'unsafe_0303_rollback: model-application state exists';
  end if;
end $guard$;

drop function atum.agent_home_model_application_report(uuid,uuid,jsonb,boolean);
drop function atum.agent_home_owner_model_application_read(uuid,uuid);
drop function atum_private.agent_home_model_application_projection(uuid,uuid);
drop table atum_private.agent_home_model_application_requests;
drop table atum_private.agent_home_model_applications;

commit;
