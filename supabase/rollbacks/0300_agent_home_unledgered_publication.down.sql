-- Roll back 0300 agent-home unledgered publication authority.
begin;
set local lock_timeout = '10s';

do $guard$
begin
  if exists(select 1 from atum_private.agent_home_publication_outbox where operation_kind='unledgered') then
    raise exception 'unsafe_0300_rollback: unledgered publication state exists';
  end if;
end $guard$;

drop function atum.agent_home_unledgered_publication_enqueue(uuid,uuid,jsonb,text,boolean,text,text);
drop function atum.agent_home_authority_admit(uuid,uuid,text,jsonb,text,boolean);
alter function atum_private.agent_home_authority_admit_pre_0300(uuid,uuid,text,jsonb,text,boolean)
  rename to agent_home_authority_admit;
alter function atum_private.agent_home_authority_admit(uuid,uuid,text,jsonb,text,boolean) set schema atum;

drop index atum_private.agent_home_unledgered_publication_once;
alter table atum_private.agent_home_publication_outbox
  drop constraint agent_home_publication_identity_shape,
  drop constraint agent_home_publication_superseded_shape,
  drop constraint agent_home_publication_outbox_operation_kind_check,
  alter column operation_id set not null,
  add constraint agent_home_publication_outbox_operation_kind_check
    check (operation_kind in ('invocation','job')),
  drop column idempotency_superseded_at,
  drop column executor_lease_expires_at_platform,
  drop column payload_bytes,
  drop column client_key,
  drop column publication_kind;

revoke all on function atum.agent_home_authority_admit(uuid,uuid,text,jsonb,text,boolean)
  from public,anon,authenticated,service_role;
grant execute on function atum.agent_home_authority_admit(uuid,uuid,text,jsonb,text,boolean)
  to service_role;

commit;
