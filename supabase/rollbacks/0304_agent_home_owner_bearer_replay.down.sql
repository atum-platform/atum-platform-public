-- Roll back agent-home 2.5 bearer request-id replay admission.
begin;
set local lock_timeout = '10s';

do $guard$
begin
  if exists(select 1 from atum_private.agent_home_owner_bearer_replays) then
    raise exception 'unsafe_0304_rollback: bearer replay state exists';
  end if;
end $guard$;

drop function atum.agent_home_owner_bearer_replay_admit(uuid,uuid,text,uuid,jsonb);
drop table atum_private.agent_home_owner_bearer_replays;

commit;
