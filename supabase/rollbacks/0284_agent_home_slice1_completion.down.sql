-- Roll back 0284 agent-home slice-1 completion.
begin;
set local lock_timeout = '10s';

do $guard$
begin
  if exists(select 1 from atum_private.agent_home_checkpoint_archives) then
    raise exception 'unsafe_0284_rollback: checkpoint archive metadata exists';
  end if;
  if exists(select 1 from atum_private.agent_home_publication_outbox where source_move_id is not null) then
    raise exception 'unsafe_0284_rollback: source-move publication provenance exists';
  end if;
  if exists(
    select 1 from atum_private.agent_home_publication_outbox publication
    join atum_private.agent_home_placements placement using(home_id)
    where placement.active_move_id is not null and publication.home_epoch=placement.home_epoch
      and publication.state in ('queued','admitted','sending')
  ) then
    raise exception 'unsafe_0284_rollback: move publication is in flight';
  end if;
end $guard$;

drop function atum.agent_home_publication_status(uuid,uuid,uuid);
drop function atum.agent_home_publication_claim_one(uuid,text,integer);
drop function atum.agent_home_publication_lease(uuid,text,uuid,integer);
drop function atum.agent_home_publication_claim(text,integer,integer);
drop function atum.agent_home_publication_enqueue(uuid,uuid,jsonb,text,boolean,text,text,integer,integer);
drop function atum.agent_home_publication_enqueue(uuid,uuid,jsonb,text,boolean);
drop function atum.agent_home_checkpoint_commit(uuid,uuid,jsonb);
drop function atum.agent_home_checkpoint_archive_read(uuid,uuid,uuid,bigint);
drop function atum.agent_home_checkpoint_archive_upload_complete(uuid,uuid,uuid,bigint,uuid,uuid,bigint,text);
drop function atum.agent_home_checkpoint_archive_upload_check(uuid,uuid,uuid,bigint,uuid,uuid,bigint);
drop function atum.agent_home_checkpoint_archive_upload_begin(uuid,uuid,uuid,bigint,uuid,bigint);
drop function atum.agent_home_seal_binding(uuid,uuid,jsonb);
drop function atum.agent_home_move_commit(uuid,uuid,jsonb);
drop function atum.matrix_executor_lease(uuid,jsonb);
drop function atum_private.agent_home_publication_move_admitted(uuid,bigint,timestamp with time zone);
drop function atum_private.agent_home_archive_device_allowed(atum_private.agent_home_placements,uuid);
drop function atum_private.agent_home_current_executor(uuid,uuid);

alter function atum_private.matrix_executor_lease_pre_0284(uuid,jsonb)
  rename to matrix_executor_lease;
alter function atum_private.matrix_executor_lease(uuid,jsonb) set schema atum;
alter function atum_private.agent_home_current_executor_pre_0284(uuid,uuid)
  rename to agent_home_current_executor;
alter function atum_private.agent_home_move_commit_pre_0284(uuid,uuid,jsonb)
  rename to agent_home_move_commit;
alter function atum_private.agent_home_move_commit(uuid,uuid,jsonb) set schema atum;
alter function atum_private.agent_home_checkpoint_commit_pre_0284(uuid,uuid,jsonb)
  rename to agent_home_checkpoint_commit;
alter function atum_private.agent_home_checkpoint_commit(uuid,uuid,jsonb) set schema atum;
alter function atum_private.agent_home_publication_enqueue_pre_0284(uuid,uuid,jsonb,text,boolean)
  rename to agent_home_publication_enqueue;
alter function atum_private.agent_home_publication_enqueue(uuid,uuid,jsonb,text,boolean) set schema atum;
alter function atum_private.agent_home_publication_enqueue_payload_pre_0284(uuid,uuid,jsonb,text,boolean,text,text,integer,integer)
  rename to agent_home_publication_enqueue;
alter function atum_private.agent_home_publication_enqueue(uuid,uuid,jsonb,text,boolean,text,text,integer,integer)
  set schema atum;
alter function atum_private.agent_home_publication_claim_pre_0284(text,integer,integer)
  rename to agent_home_publication_claim;
alter function atum_private.agent_home_publication_claim(text,integer,integer) set schema atum;
alter function atum_private.agent_home_publication_lease_pre_0284(uuid,text,uuid,integer)
  rename to agent_home_publication_lease;
alter function atum_private.agent_home_publication_lease(uuid,text,uuid,integer) set schema atum;

-- Moving the pre-0284 definitions out of the public schema preserved their owner but 0284 revoked
-- their EXECUTE ACLs while they were private. Restore the exact public service-role surface.
revoke all on function
  atum.matrix_executor_lease(uuid,jsonb),
  atum.agent_home_move_commit(uuid,uuid,jsonb),
  atum.agent_home_checkpoint_commit(uuid,uuid,jsonb),
  atum.agent_home_publication_enqueue(uuid,uuid,jsonb,text,boolean),
  atum.agent_home_publication_enqueue(uuid,uuid,jsonb,text,boolean,text,text,integer,integer),
  atum.agent_home_publication_claim(text,integer,integer),
  atum.agent_home_publication_lease(uuid,text,uuid,integer)
  from public,anon,authenticated,service_role;
grant execute on function
  atum.matrix_executor_lease(uuid,jsonb),
  atum.agent_home_move_commit(uuid,uuid,jsonb),
  atum.agent_home_checkpoint_commit(uuid,uuid,jsonb),
  atum.agent_home_publication_enqueue(uuid,uuid,jsonb,text,boolean),
  atum.agent_home_publication_enqueue(uuid,uuid,jsonb,text,boolean,text,text,integer,integer),
  atum.agent_home_publication_claim(text,integer,integer),
  atum.agent_home_publication_lease(uuid,text,uuid,integer)
  to service_role;

drop table atum_private.agent_home_checkpoint_archives;
alter table atum_private.agent_home_publication_outbox drop column event_type,drop column source_move_id;

commit;
