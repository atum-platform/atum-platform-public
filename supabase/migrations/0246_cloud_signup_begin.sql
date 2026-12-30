-- Cloud at sign-up (owner decision 2026-10-19: "everyone gets cloud access, right upon signup, by default").
--
-- 0233 makes the controller create an agent's Matrix room only for a phone-created assistant: the
-- assignments feed (cloud_controller_assignments) raises `conversationBootstrap` while a
-- mobile_agent_lifecycle_requests row for the enrollment has no room_id, and
-- cloud_controller_agent_lifecycle_room binds the room the controller made. The DEFAULT assistant is
-- never created by that path (0233 bind_agent refuses a default), so a cloud-first default would have
-- no room and the controller would never ask for one.
--
-- atum.cloud_signup_begin gives the default assistant the same row. The Shell calls it right after the
-- sign-up enrollment (cloud_enrollment_create) exists. It resolves the owner's active DEFAULT
-- assistant/agent, requires that the owner's own live `cloud` enrollment for it was made under the
-- same request id and disclosure version, inserts the 0233-shaped lifecycle row already bound to that
-- agent, assistant and enrollment, and touches the enrollment so the assignments feed (change_id) shows
-- the controller `conversationBootstrap` on its next poll. Nothing else in 0233 changes: the room
-- binding, snapshot and assignments bodies are used as they are.
--
-- Idempotent on (owner, request): a replay returns the stored record and writes nothing (so it never
-- re-bootstraps a room); different bytes under the same request are a conflict (PT409). service_role only.
-- Depends on 0233; refuses to install without it (apply 0233 then 0246).
-- Rollback: supabase/rollbacks/0246_cloud_signup_begin.down.sql.
begin;

do $$ begin
  if to_regclass('atum_private.mobile_agent_lifecycle_requests') is null then
    raise exception '0246 refused: 0233 (mobile agent lifecycle) must be applied first';
  end if;
end $$;

create function atum.cloud_signup_eligible(p_owner uuid,p_agent uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_assistant atum.assistants; v_mode text;
begin
  if p_owner is null or p_agent is null then raise exception 'matrix_invalid'; end if;
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  select a.* into v_assistant from atum.assistants a
    join atum.matrix_agents m on m.owner=a.owner_principal and m.principal=a.principal and m.app_id is null
    join atum.principals p on p.id=a.principal and p.state='active'
    where a.owner_principal=p_owner and a.is_default and a.status='active'
    order by a.created_at,a.id limit 1;
  if not found or v_assistant.principal<>p_agent
    then return jsonb_build_object('eligible',false,'reason','not_default'); end if;
  select answering_mode into v_mode from atum.matrix_agents where owner=p_owner and principal=p_agent and app_id is null;
  if v_mode<>'local' then return jsonb_build_object('eligible',false,'reason','not_local'); end if;
  -- Any executor, local or cloud, live or revoked, is history: the agent has been used, or the owner has chosen.
  if exists(select 1 from atum.matrix_executors x where x.owner=p_owner and x.agent=p_agent)
    then return jsonb_build_object('eligible',false,'reason','has_history'); end if;
  return jsonb_build_object('eligible',true,'assistantId',v_assistant.id);
end $$;

create function atum.cloud_signup_begin(
  p_owner uuid,p_request uuid,p_disclosure integer,p_agent uuid default null) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_assistant atum.assistants; v_enrollment atum_private.cloud_enrollments;
  v_row atum_private.mobile_agent_lifecycle_requests; v_name text; v_fingerprint text;
begin
  if p_owner is null or p_request is null or p_disclosure is null or p_disclosure<1
    then raise exception 'matrix_invalid'; end if;
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  -- The same lock family as 0233's lifecycle functions, so a concurrent room binding or replay serializes.
  perform pg_advisory_xact_lock(hashtextextended(
    'atum.mobile-agent-lifecycle:'||p_owner::text||':'||p_request::text,232));
  -- Only the owner's active DEFAULT agent: never a created agent, an app proxy, a retired or foreign one.
  select a.* into v_assistant from atum.assistants a
    join atum.matrix_agents m on m.owner=a.owner_principal and m.principal=a.principal and m.app_id is null
    join atum.principals p on p.id=a.principal and p.state='active'
    where a.owner_principal=p_owner and a.is_default and a.status='active'
    order by a.created_at,a.id limit 1;
  if not found or (p_agent is not null and p_agent<>v_assistant.principal)
    then raise exception 'matrix_denied'; end if;
  if not exists(select 1 from atum_private.cloud_disclosures where kind='cloud' and active and version=p_disclosure)
    then raise exception 'matrix_denied' using detail='consent_required'; end if;
  select * into v_enrollment from atum_private.cloud_enrollments
    where owner=p_owner and agent=v_assistant.principal and kind='cloud' and request_id=p_request
      and state not in ('revoking','revoked') for update;
  if not found then raise exception 'matrix_denied' using detail='cloud_enrollment_required'; end if;
  if v_enrollment.disclosure_version<>p_disclosure
    then raise exception 'matrix_denied' using detail='consent_required'; end if;
  v_fingerprint:=encode(extensions.digest(convert_to(jsonb_build_object('agent',v_assistant.principal,
    'default',true,'ownerDevice',v_enrollment.owner_device,'disclosureVersion',p_disclosure)::text,'utf8'),'sha256'),'hex');
  select * into v_row from atum_private.mobile_agent_lifecycle_requests
    where owner=p_owner and request=p_request for update;
  if found then
    if v_row.input_hash<>v_fingerprint or v_row.agent is distinct from v_assistant.principal
      or v_row.enrollment is distinct from v_enrollment.id then raise exception 'matrix_conflict' using errcode='PT409'; end if;
    return atum.mobile_agent_lifecycle_resume(p_owner,p_request);
  end if;
  v_name:=coalesce(nullif(btrim(left(v_assistant.display_name,40)),''),'Atum');
  insert into atum_private.mobile_agent_lifecycle_requests(owner,request,input_hash,display_name,owner_device,
    disclosure_version,agent,assistant,enrollment)
  values(p_owner,p_request,v_fingerprint,v_name,v_enrollment.owner_device,p_disclosure,
    v_assistant.principal,v_assistant.id,v_enrollment.id);
  -- A change to the enrollment row advances its change_id (0159's trigger): the controller, which may
  -- already have read this enrollment without the bootstrap bit, sees it again on its next assignments poll.
  update atum_private.cloud_enrollments set updated_at=clock_timestamp() where id=v_enrollment.id;
  return atum.mobile_agent_lifecycle_resume(p_owner,p_request);
end $$;

revoke all on function atum.cloud_signup_eligible(uuid,uuid),atum.cloud_signup_begin(uuid,uuid,integer,uuid)
  from public,anon,authenticated;
grant execute on function atum.cloud_signup_eligible(uuid,uuid),atum.cloud_signup_begin(uuid,uuid,integer,uuid)
  to service_role;

commit;
