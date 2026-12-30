-- Roll back 0281 agent-home publication worker authority.
begin;
set local lock_timeout = '10s';

do $guard$
begin
  if exists(select 1 from atum_private.agent_home_publication_payloads)
    or exists(select 1 from atum_private.agent_home_publication_publishers)
    or exists(select 1 from atum_private.agent_home_publication_outbox
      where lease_token is not null or state in ('admitted','sending','published','uncertain','partial')) then
    raise exception 'unsafe_0281_rollback: publication worker state exists';
  end if;
end $guard$;

drop function if exists atum.agent_home_publication_fail(uuid,text,uuid,text);
drop function if exists atum.agent_home_publication_receipts_sweep(integer);
drop function if exists atum.agent_home_publication_complete(uuid,text,uuid,text);
drop function if exists atum.agent_home_publication_lease(uuid,text,uuid,integer);
drop function if exists atum.agent_home_publication_claim(text,integer,integer);
drop function if exists atum.agent_home_publication_publisher_session_clear(uuid,uuid,uuid,text);
drop function if exists atum.agent_home_publication_publisher_session(uuid,uuid,uuid,text);
drop function if exists atum.agent_home_publication_publisher_binding(uuid,uuid,uuid);
drop function if exists atum.agent_home_publication_enqueue(uuid,uuid,jsonb,text,boolean,text,text,integer,integer);
drop function if exists atum_private.agent_home_publication_apply_receipt(uuid,uuid,text,uuid);

drop function atum.agent_home_move_commit(uuid,uuid,jsonb);
drop function atum.agent_home_erase(uuid,uuid,jsonb);
alter function atum_private.agent_home_move_commit_pre_0281(uuid,uuid,jsonb)
  rename to agent_home_move_commit;
alter function atum_private.agent_home_move_commit(uuid,uuid,jsonb) set schema atum;
alter function atum_private.agent_home_erase_pre_0281(uuid,uuid,jsonb)
  rename to agent_home_erase;
alter function atum_private.agent_home_erase(uuid,uuid,jsonb) set schema atum;
grant execute on function atum.agent_home_move_commit(uuid,uuid,jsonb),atum.agent_home_erase(uuid,uuid,jsonb)
  to service_role;

drop index if exists atum_private.agent_home_publication_claimable;
drop index if exists atum_private.agent_home_publication_part_once;
drop table if exists atum_private.agent_home_publication_publishers;
drop table if exists atum_private.agent_home_publication_payloads;

alter table atum_private.agent_home_publication_outbox
  drop constraint if exists agent_home_publication_outbox_state_check,
  add constraint agent_home_publication_outbox_state_check
    check (state in ('queued','admitted','sending','published','refused','uncertain')),
  drop constraint if exists agent_home_publication_published_at_shape,
  drop constraint if exists agent_home_publication_lease_shape,
  drop constraint if exists agent_home_publication_part_shape,
  drop column if exists signer_key_id,
  drop column if exists part_count,
  drop column if exists part_index,
  drop column if exists last_failure,
  drop column if exists published_at,
  drop column if exists next_attempt_at,
  drop column if exists attempt_count,
  drop column if exists lease_expires_at,
  drop column if exists lease_owner,
  drop column if exists lease_token;

commit;
