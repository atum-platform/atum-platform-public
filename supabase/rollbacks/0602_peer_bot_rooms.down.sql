-- Rollback for 0602_peer_bot_rooms.sql.
begin;
set local lock_timeout = '5s';

do $$ begin
  if exists(select 1 from pg_roles where rolname = 'atum_gateway_billing') then
    revoke execute on function
      atum.peer_bot_room_classify(uuid, uuid, text),
      atum.peer_bot_turn_admit(uuid, uuid, text, text, text),
      atum.peer_bot_turn_check(uuid, uuid, text, text, bigint),
      atum.peer_bot_turn_complete(uuid, uuid, text, text, bigint, text, text, jsonb, text, boolean)
    from atum_gateway_billing;
  end if;
end $$;

-- Clean mirrored room policies and peer_bot invocations BEFORE dropping tables/constraints
-- so rollback succeeds even after live peer-bot turns have executed.
delete from atum_private.matrix_group_room_policies p
 using atum_private.peer_bot_rooms r
 where p.room = r.room
   and p.owner in (r.initiator_owner, r.peer_owner);

delete from atum.matrix_invocations
 where group_mode = 'peer_bot';

drop function atum.peer_bot_turn_complete(uuid, uuid, text, text, bigint, text, text, jsonb, text, boolean);
drop function atum.peer_bot_turn_check(uuid, uuid, text, text, bigint);
drop function atum.peer_bot_turn_admit(uuid, uuid, text, text, text);
drop function atum.peer_bot_room_classify(uuid, uuid, text);
drop function atum.peer_bot_room_list(uuid, uuid);
drop function atum.peer_bot_room_revoke(uuid, uuid, text);
drop function atum.peer_bot_room_accept(uuid, uuid, text, integer, text);
drop function atum.peer_bot_room_propose(uuid, uuid, text, text, text, integer, smallint, text, text);
drop function atum.peer_bot_accept_context(uuid, uuid, text);
drop function atum.peer_bot_propose_context(uuid, uuid, text, text, text, integer, smallint, text);

-- Restore 0601 definition of matrix_agent_owner_attribution.
create or replace function atum.matrix_agent_owner_attribution(p_caller uuid, p_mxids text[])
returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_caller_mxid text;
begin
  if p_caller is null or p_mxids is null
     or array_ndims(p_mxids) <> 1
     or cardinality(p_mxids) not between 1 and 20
     or exists (
       select 1 from unnest(p_mxids) u
        where u is null or length(u) > 255
           or u !~ '^@agent-[0-9a-f]{20}:[A-Za-z0-9.-]{1,253}(:[0-9]{1,5})?$'
     ) then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  perform 1 from atum.principals where id = p_caller and kind = 'human' and state = 'active';
  if not found then
    raise exception 'matrix_denied';
  end if;

  select h.matrix_user into v_caller_mxid
    from atum_private.human_matrix_users h
   where h.principal = p_caller
     and h.issuer = 'https://auth.atumplatform.com/'
     and h.matrix_user ~ '^@[a-z0-9._=/-]{1,255}:atumplatform[.]com$'
     and h.matrix_user !~ '^@(agent|app)-'
   limit 1;

  return (
    select coalesce(
      jsonb_object_agg(
        a.matrix_user,
        jsonb_build_object(
          'ownerMxid', h.matrix_user,
          'ownerDisplayName', atum_private.guest_owner_display_name(a.owner, h.matrix_user),
          'assistantDisplayName', coalesce(nullif(btrim(s.display_name), ''), 'Atum'),
          'kind', 'assistant'
        )
        order by a.matrix_user
      ),
      '{}'::jsonb
    )
    from atum.matrix_agents a
    join atum_private.human_matrix_users h on h.principal = a.owner and h.issuer = a.issuer
    join atum.principals participant on participant.id = a.principal
    join atum.assistants s on s.principal = a.principal and s.owner_principal = a.owner
    where a.matrix_user = any(p_mxids)
      and a.issuer = 'https://auth.atumplatform.com/'
      and a.matrix_user ~ '^@agent-[0-9a-f]{20}:atumplatform[.]com$'
      and h.matrix_user ~ '^@[a-z0-9._=/-]{1,255}:atumplatform[.]com$'
      and h.matrix_user !~ '^@(agent|app)-'
      and participant.kind = 'agent' and participant.state = 'active'
      and s.status = 'active'
      and not exists (select 1 from atum.assistants sr
        where sr.principal = a.principal and sr.status = 'retired')
      and exists (select 1 from atum.principals p
        where p.id = a.owner and p.kind = 'human' and p.state = 'active')
      and (
        a.owner = p_caller
        or (
          v_caller_mxid is not null
          and exists (
            select 1 from atum_private.guest_contacts gc
             where gc.owner = a.owner
               and gc.agent = a.principal
               and gc.mxid = v_caller_mxid
          )
        )
      )
  );
end $$;

drop trigger peer_bot_consent_events_append_only on atum_private.peer_bot_consent_events;
drop function atum_private.peer_bot_consent_events_immutable();
drop table atum_private.peer_bot_consent_events;
drop table atum_private.peer_bot_rooms;

-- Restore 0455 definition of agent_runtime_old_path_gate.
create or replace function atum_private.agent_runtime_old_path_gate() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a uuid; r atum_private.agent_runtime; claim boolean:=false;
begin
 if tg_op='UPDATE' then
 if tg_table_name='cloud_agent_outbox' then
 if old.state='superseded' and new.state<>'superseded' then
 raise exception 'runtime_superseded' using errcode='55000'; end if; end if;
 if tg_table_name='cloud_agent_queue' then
 if old.terminal_reason='runtime_superseded' and (new.state<>'dropped' or new.terminal_reason is distinct from 'runtime_superseded') then
 raise exception 'runtime_superseded' using errcode='55000'; end if; end if;
 end if;
 if tg_table_name in ('cloud_agent_queue','cloud_agent_outbox') then a:=new.agent_principal; else a:=new.agent; end if;
 select * into r from atum_private.agent_runtime where agent=a;
 if not found then return new; end if;
 if tg_table_name='matrix_executor_leases' then
 claim:=tg_op='INSERT' or new.token is distinct from old.token
   or new.executor is distinct from old.executor or new.device is distinct from old.device
   or (new.expires_at>clock_timestamp() and (r.state='active' or old.expires_at<=clock_timestamp()));
 elsif tg_table_name='matrix_executors' then
 claim:=new.state in ('creating','rotating') or (new.state='active' and (tg_op='INSERT' or old.state is distinct from 'active' or new.session_id is distinct from old.session_id or new.device is distinct from old.device));
 elsif tg_table_name='matrix_invocations' then claim:=new.state in ('claimed','dispatched') and (tg_op='INSERT' or old.state is distinct from new.state or new.executor is distinct from old.executor or new.fence is distinct from old.fence);
 elsif tg_table_name='cloud_occurrences' then claim:=new.state in ('claimed','dispatched') and (tg_op='INSERT' or old.state is distinct from new.state or new.executor is distinct from old.executor or new.lease_token is distinct from old.lease_token);
 elsif tg_table_name='agent_routines' then claim:=(new.enabled and (tg_op='INSERT' or not old.enabled)) or (new.manual_run_at is not null and (tg_op='INSERT' or new.manual_run_at is distinct from old.manual_run_at));
 elsif tg_table_name='cloud_agent_queue' then claim:=new.state='taken' and (tg_op='INSERT' or old.state is distinct from 'taken' or new.taken_lease_generation is distinct from old.taken_lease_generation or new.taken_lease_token_hash is distinct from old.taken_lease_token_hash) or (r.runtime='hermes' and r.state='active' and new.state in ('queued','waiting_device'));
 elsif tg_table_name='cloud_agent_outbox' then claim:=(tg_op='INSERT' or new.state is distinct from old.state or new.transaction_id is distinct from old.transaction_id or new.lease_generation is distinct from old.lease_generation) and new.state<>'superseded' and (r.runtime='hermes' or r.state<>'moving');
 end if;
 if claim then
 if not coalesce(current_setting('atum.runtime_prelocked',true),'[]')::jsonb ? a::text then
 raise exception 'runtime_retry' using errcode='40001'; end if;
 if not (r.state='active' and r.runtime='controller' and r.desired='running') then
 raise exception 'runtime_fenced' using errcode='55000'; end if;
 end if;
 return new;
end $$;
revoke all on function atum_private.agent_runtime_old_path_gate() from public, anon, authenticated, service_role;

drop index atum.matrix_invocations_peer_bot_published_idx;

alter table atum.matrix_invocations
  drop constraint matrix_invocations_peer_bot_fields,
  drop column peer_bot_publication,
  drop column peer_bot_result,
  drop column peer_bot_done,
  drop column peer_bot_revision,
  drop constraint matrix_invocations_executor_required,
  alter column executor set not null,
  drop constraint matrix_invocation_group_shape,
  add constraint matrix_invocation_group_shape check (
    (group_mode is null and group_origin is null and group_depth is null and group_parent is null) or
    (group_mode is not null and group_origin is not null and group_depth is not null and
      ((group_depth = 0 and group_parent is null and group_origin = event) or
       (group_mode = 'meeting' and group_depth > 0 and group_parent is not null)))
  ),
  drop constraint matrix_invocations_group_mode_check,
  add constraint matrix_invocations_group_mode_check
    check (group_mode in ('meeting', 'shared'));

notify pgrst, 'reload schema';
commit;
