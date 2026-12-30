-- Rollback of 0330: restore 0312's atum.cloud_controller_agent_lifecycle_room
-- (md5 f4f534c01101003edda9336912dfc81f).  Canonical rows already recorded stay: they are
-- valid mappings and GET /agents / the sweep claim keep reading them.
begin;
set local lock_timeout = '5s';

do $guard$
begin
  if md5((select prosrc from pg_proc where oid = to_regprocedure('atum.cloud_controller_agent_lifecycle_room(uuid,uuid,text,text)')))
      is distinct from '4cf64343afdb7512c502f97fca911f50' then
    raise exception '0330 rollback refused: atum.cloud_controller_agent_lifecycle_room is not the 0330 body';
  end if;
end $guard$;

create or replace function atum.cloud_controller_agent_lifecycle_room(
  p_controller uuid,p_executor uuid,p_credential_digest text,p_room text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_enrollment atum_private.cloud_enrollments;
  v_row atum_private.mobile_agent_lifecycle_requests;
begin
  if p_room is null or length(p_room) not between 2 and 1024 or p_room !~ '^![!-~]+$'
    then raise exception 'matrix_invalid'; end if;
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest)
    then raise exception 'matrix_denied'; end if;
  perform pg_advisory_xact_lock(hashtextextended(
    'atum.mobile-agent-lifecycle-executor:'||p_executor::text,232));
  select * into v_enrollment from atum_private.cloud_enrollments
    where executor=p_executor and controller=p_controller and kind='cloud'
      and state not in ('revoking','revoked') for share;
  if not found then raise exception 'matrix_denied'; end if;
  select lifecycle.* into v_row from atum_private.mobile_agent_lifecycle_requests lifecycle
    where lifecycle.enrollment=v_enrollment.id and lifecycle.owner=v_enrollment.owner
      and lifecycle.agent=v_enrollment.agent for update;
  if not found then raise exception 'matrix_denied'; end if;
  if v_row.room_id is not null and v_row.room_id<>p_room
    then raise exception 'matrix_conflict' using errcode='PT409'; end if;
  if v_row.room_id is null then
    update atum_private.mobile_agent_lifecycle_requests set room_id=p_room,
      updated_at=clock_timestamp() where owner=v_row.owner and request=v_row.request;
    -- Assignment polling must observe that conversationBootstrap changed to false.
    update atum_private.cloud_enrollments set updated_at=clock_timestamp()
      where id=v_enrollment.id;
  end if;
  -- 0312: the room just bound (or bound earlier and not yet recorded) is the agent's canonical room, for `GET /agents` `roomId`.
  -- An existing mapping is never replaced; a failure here never fails the binding.
  if atum_private.canonical_room_fits(p_room)
    and not exists(select 1 from atum_private.canonical_rooms r where r.owner=v_row.owner and r.agent=v_row.agent) then
    begin
      perform atum_private.canonical_room_record(v_row.owner,null,v_row.agent,p_room);
    exception when others then
      null;
    end;
  end if;
  return jsonb_build_object('profile','atum.controller-agent-lifecycle/1','roomId',p_room);
end $$;

do $check$
begin
  if md5((select prosrc from pg_proc where oid = to_regprocedure('atum.cloud_controller_agent_lifecycle_room(uuid,uuid,text,text)')))
      is distinct from 'f4f534c01101003edda9336912dfc81f' then
    raise exception '0330 rollback failed: the restored body is not 0312''s';
  end if;
end $check$;

commit;
