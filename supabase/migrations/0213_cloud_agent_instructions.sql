-- A cloud agent edits its own instructions (owner, 2026-10-10: "yes, agents edit their own
-- instructions. We want the behavior to be just like Hermes"). The instructions are the
-- `soul` of the agent's one platform definition (atum_private.assistant_definitions,
-- versioned by atum.assistants.definition_revision), which the owner's card also edits.
-- There is one copy: the controller reads it at turn start (S7 projects it into SOUL.md)
-- and writes the agent's own edit back here, so the card shows it.
--
--   * atum.cloud_controller_definition: the controller's read. Revision and definition come
--     from one snapshot (atum.matrix_read_agent_definition, under the assistant row lock).
--   * atum.cloud_controller_definition_soul: the controller's write. Only definition.soul
--     changes, through atum.matrix_write_agent_definition (0141, as 0192 redefines it), so the
--     card's validation, revision fence and same-values replay apply unchanged. A revision
--     conflict is returned as data with the current revision; the card wins a race.
--
-- Authority: the controller credential must hold the executor (cloud_controller_mas_binding,
-- kind cloud). The executor must be live: its enrollment active and trusted (0212 makes every
-- cloud agent with a session trusted), the executor active and unexpired, as
-- cloud_execution_status's ready/busy. A retired or missing assistant is matrix_not_found,
-- checked first, because retiring also stops the executor. Service role only.
begin;

create function atum_private.cloud_controller_assistant(p_controller uuid,p_executor uuid,p_credential_digest text)
returns atum.assistants language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b jsonb; v_owner uuid; v_agent uuid; v_id uuid; a atum.assistants;
begin
  -- Lock order: the owner serial first, as every controller function since 0159 (advisory
  -- lock, then the owner principal FOR SHARE), then the assistant row, and only then the
  -- binding's enrollment and executor share locks. Retire (0146: assistant, then executors)
  -- and owner suspension (0153: principal, then executors) take them in that order, so an
  -- agent reading or writing its instructions can never deadlock either. A controller that
  -- does not hold the executor finds no enrollment and is refused before any row lock.
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest)
    or not atum_private.cloud_owner_serial((select owner from atum_private.cloud_enrollments
      where executor=p_executor and controller=p_controller))
  then raise exception 'matrix_denied'; end if;
  select owner,agent into v_owner,v_agent from atum_private.cloud_enrollments
    where executor=p_executor and controller=p_controller and kind='cloud';
  if v_agent is null then raise exception 'matrix_denied'; end if;
  select id into v_id from atum.assistants where owner_principal=v_owner and principal=v_agent;
  if v_id is null then raise exception 'matrix_not_found'; end if;
  -- matrix_not_found for a retired assistant, checked before the executor retiring stopped.
  a := atum_private.matrix_owned_assistant(v_owner,v_id);
  b := atum.cloud_controller_mas_binding(p_controller,p_executor,p_credential_digest);
  if b->>'kind' is distinct from 'cloud' or (b->>'ownerPrincipal')::uuid is distinct from v_owner
    or (b->>'agentPrincipal')::uuid is distinct from v_agent then raise exception 'matrix_denied'; end if;
  perform 1 from atum_private.cloud_enrollments e join atum.matrix_executors x on x.id=e.executor and x.owner=e.owner
    where e.executor=p_executor and e.controller=p_controller and e.kind='cloud' and e.agent=v_agent
      and e.state='active' and e.trust='trusted' and x.state='active' and x.expires_at>clock_timestamp();
  if not found then raise exception 'matrix_denied'; end if;
  return a;
end $$;

-- The closed controller envelope: exactly these four keys.
create function atum_private.cloud_controller_definition_envelope(p_executor uuid,p_snapshot jsonb)
returns jsonb language sql immutable set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object('executorId',p_executor,'agentPrincipal',p_snapshot->'assistant'->'principal',
    'definitionRevision',p_snapshot->'definition_revision','definition',coalesce(p_snapshot->'definition','null'::jsonb));
$$;

create function atum.cloud_controller_definition(p_controller uuid,p_executor uuid,p_credential_digest text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum.assistants;
begin
  a := atum_private.cloud_controller_assistant(p_controller,p_executor,p_credential_digest);
  return atum_private.cloud_controller_definition_envelope(p_executor,
    atum.matrix_read_agent_definition(a.owner_principal,a.id));
end $$;

create function atum.cloud_controller_definition_soul(p_controller uuid,p_executor uuid,p_credential_digest text,
  p_expected_definition_revision bigint,p_soul text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum.assistants; body jsonb;
begin
  a := atum_private.cloud_controller_assistant(p_controller,p_executor,p_credential_digest);
  -- Never wipe: empty or whitespace-only (JavaScript's trim set) is refused, like oversize text.
  if p_expected_definition_revision is null or p_expected_definition_revision<0 or p_soul is null
    or octet_length(p_soul)>65536
    or p_soul ~ '^[\t\n\v\f\r    -     　﻿]*$'
  then raise exception 'matrix_invalid'; end if;
  select definition into body from atum_private.assistant_definitions where assistant_id=a.id;
  -- No definition yet: the portable defaults the card writes for a new one (desktop
  -- assistant-card.ts: model nguyet-thuc, no reasoning setting, no skills).
  body := coalesce(body,jsonb_build_object('schema_version',1,'model_alias','nguyet-thuc',
    'reasoning',null,'skills','[]'::jsonb)) || jsonb_build_object('soul',p_soul);
  begin
    -- The card's own write: display name, avatar and identity revision as stored, so
    -- only the definition (its soul) and definition_revision can change.
    perform atum.matrix_write_agent_definition(a.owner_principal,a.id,p_expected_definition_revision,
      a.identity_revision,a.display_name,a.avatar,body);
  exception when sqlstate 'PT409' then
    if sqlerrm<>'revision_conflict' then raise; end if;
    return jsonb_build_object('error','revision_conflict',
      'definitionRevision',(select definition_revision from atum.assistants where id=a.id));
  end;
  -- The card's write normalizes the name and trims the avatar. Every stored name already
  -- passes 0192's rules, so this never fires; if one ever did not, roll back (503) rather
  -- than let the agent's instructions edit rename it.
  if exists(select 1 from atum.assistants where id=a.id and (display_name,avatar,identity_revision)
    is distinct from (a.display_name,a.avatar,a.identity_revision)) then
    raise exception 'identity_changed';
  end if;
  return atum_private.cloud_controller_definition_envelope(p_executor,
    atum.matrix_read_agent_definition(a.owner_principal,a.id));
end $$;

revoke all on function atum_private.cloud_controller_assistant(uuid,uuid,text),
  atum_private.cloud_controller_definition_envelope(uuid,jsonb) from public,anon,authenticated,service_role;
revoke all on function atum.cloud_controller_definition(uuid,uuid,text),
  atum.cloud_controller_definition_soul(uuid,uuid,text,bigint,text) from public,anon,authenticated;
grant execute on function atum.cloud_controller_definition(uuid,uuid,text),
  atum.cloud_controller_definition_soul(uuid,uuid,text,bigint,text) to service_role;
commit;
