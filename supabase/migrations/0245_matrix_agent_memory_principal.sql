-- 0245: principal-aware Matrix agent memory (LB3 memory sync).
--
-- GET/PUT /api/matrix/v1/agents/{assistantId}/memory passed the MAS owner
-- *principal* to 0118/0119's desktop_*_assistant_memory, which filter
-- atum.assistants by owner_user_id. Matrix agents are principal-owned
-- (0141 assistants_one_owner: owner_user_id is NULL), so every Matrix agent
-- read as assistant_not_found and the desktop's memory sync stayed
-- "unavailable". These two functions resolve the agent through the same
-- principal ownership gate as the definition, presentation and pet routes
-- (atum_private.matrix_owned_assistant) and reuse atum_private.assistant_memory
-- (keyed by assistant_id) unchanged. The legacy desktop_* functions stay for
-- user-owned callers. Result shape and CAS semantics are exactly 0119's.
begin;

create function atum.matrix_read_agent_memory(p_owner uuid,p_assistant uuid)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum.assistants; m atum_private.assistant_memory%rowtype;
begin
  a:=atum_private.matrix_owned_assistant(p_owner,p_assistant);
  select * into m from atum_private.assistant_memory where assistant_id=a.id;
  return pg_catalog.jsonb_build_object('assistant_id',a.id,'revision',coalesce(m.revision,0),
    'enabled',coalesce(m.enabled,false),
    'snapshot',coalesce(m.snapshot,'{"memory":[],"user":[]}'::pg_catalog.jsonb));
end $$;

create function atum.matrix_write_agent_memory(
  p_owner uuid,p_assistant uuid,p_expected_revision bigint,
  p_sync_enabled boolean,p_snapshot jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum.assistants; current_revision bigint;
begin
  a:=atum_private.matrix_owned_assistant(p_owner,p_assistant);
  if p_expected_revision is null or p_expected_revision<0 or p_sync_enabled is null
    or not atum_private.valid_assistant_memory(p_snapshot) then
    raise exception 'invalid_memory' using errcode='22023'; end if;
  select revision into current_revision from atum_private.assistant_memory where assistant_id=a.id;
  if coalesce(current_revision,0)<>p_expected_revision then
    raise exception 'revision_conflict' using errcode='PT409'; end if;
  insert into atum_private.assistant_memory(assistant_id,revision,enabled,snapshot)
    values(a.id,p_expected_revision+1,p_sync_enabled,p_snapshot)
    on conflict(assistant_id) do update set revision=excluded.revision,enabled=excluded.enabled,
      snapshot=excluded.snapshot,updated_at=pg_catalog.now();
  return atum.matrix_read_agent_memory(p_owner,p_assistant);
end $$;

revoke all on function atum.matrix_read_agent_memory(uuid,uuid),
  atum.matrix_write_agent_memory(uuid,uuid,bigint,boolean,jsonb)
  from public,anon,authenticated;
grant execute on function atum.matrix_read_agent_memory(uuid,uuid),
  atum.matrix_write_agent_memory(uuid,uuid,bigint,boolean,jsonb)
  to service_role;

commit;
