-- Agent profile management reuses the canonical assistant row and portable definition.
-- The cloud controller names only its held executor and a closed operation. This function
-- derives the origin/owner/current Main role from the live controller transaction; it never
-- accepts role, owner, credential, model, skills or image bytes from the caller. Canonical
-- avatar writes use the principal-owned assistant photo functions in 0221.
begin;

create function atum_private.cloud_agent_profile(p_snapshot jsonb)
returns jsonb language sql immutable set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object(
    'principal',p_snapshot->'assistant'->'principal',
    'displayName',p_snapshot->'assistant'->'display_name',
    'isMain',p_snapshot->'assistant'->'is_default',
    'definitionRevision',p_snapshot->'definition_revision',
    'identityRevision',p_snapshot->'identity_revision',
    'avatarUrl',coalesce(p_snapshot->'assistant'->'avatar_url','null'::jsonb),
    'soul',coalesce(p_snapshot->'definition'->'soul',to_jsonb(''::text))
  );
$$;

create function atum_private.agent_profiles(p_owner uuid,p_origin uuid,p_input jsonb,
  p_executor uuid default null,p_include_matrix_users boolean default false)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare
  origin atum.assistants;
  target atum.assistants;
  operation text;
  target_principal uuid;
  snapshot jsonb;
  definition jsonb;
  roster jsonb;
  expected_definition bigint;
  expected_identity bigint;
  envelope jsonb;
begin
  select a.* into origin from atum.assistants a
    join atum.principals p on p.id=a.principal and p.kind='agent' and p.state='active'
    where a.owner_principal=p_owner and a.principal=p_origin and a.status='active'
    for share of a;
  if not found then return jsonb_build_object('error','denied'); end if;
  envelope:=jsonb_build_object('originPrincipal',origin.principal,'originIsMain',origin.is_default)
    ||case when p_executor is null then '{}'::jsonb else jsonb_build_object('executorId',p_executor) end;

  if p_input is null or jsonb_typeof(p_input)<>'object' or jsonb_typeof(p_input->'operation')<>'string'
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in
      ('operation','target','expectedDefinitionRevision','expectedIdentityRevision','displayName','soul'))
  then return jsonb_build_object('error','invalid'); end if;
  operation := p_input->>'operation';

  if operation='list' then
    if (select count(*) from jsonb_object_keys(p_input))<>1 then
      return jsonb_build_object('error','invalid');
    end if;
    select coalesce(jsonb_agg(jsonb_build_object(
      'principal',a.principal,'displayName',a.display_name,'isMain',a.is_default,
      'definitionRevision',a.definition_revision,'identityRevision',a.identity_revision,
      'avatarUrl',a.avatar_url
    )||case when p_include_matrix_users and m.matrix_user is not null
      then jsonb_build_object('matrixUser',m.matrix_user) else '{}'::jsonb end
      order by a.is_default desc,a.display_name,a.id),'[]'::jsonb)
      into roster
      from atum.assistants a
      join atum.principals p on p.id=a.principal and p.kind='agent' and p.state='active'
      left join atum.matrix_agents m on m.principal=a.principal and m.owner=a.owner_principal and m.app_id is null
      where a.owner_principal=origin.owner_principal and a.status='active';
    return envelope||jsonb_build_object('agents',roster);
  end if;

  if operation not in ('read','update')
    or p_input ? 'target' and (jsonb_typeof(p_input->'target')<>'string'
      or (p_input->>'target') !~* '^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$')
  then return jsonb_build_object('error','invalid'); end if;
  target_principal := coalesce((p_input->>'target')::uuid,origin.principal);
  select a.* into target from atum.assistants a
    join atum.principals p on p.id=a.principal and p.kind='agent' and p.state='active'
    where a.owner_principal=origin.owner_principal and a.principal=target_principal and a.status='active';
  if not found then return jsonb_build_object('error','missing'); end if;
  if target.principal<>origin.principal and not origin.is_default then
    return jsonb_build_object('error','denied');
  end if;

  if operation='read' then
    if exists(select 1 from jsonb_object_keys(p_input) k where k not in ('operation','target')) then
      return jsonb_build_object('error','invalid');
    end if;
    snapshot := atum.matrix_read_agent_definition(origin.owner_principal,target.id);
    return envelope||jsonb_build_object('profile',atum_private.cloud_agent_profile(snapshot));
  end if;

  if exists(select 1 from jsonb_object_keys(p_input) k where k not in
      ('operation','target','expectedDefinitionRevision','expectedIdentityRevision','displayName','soul'))
    or not (p_input ? 'expectedDefinitionRevision') or jsonb_typeof(p_input->'expectedDefinitionRevision')<>'number'
    or (p_input->>'expectedDefinitionRevision') !~ '^(0|[1-9][0-9]{0,15})$'
    or not (p_input ? 'expectedIdentityRevision') or jsonb_typeof(p_input->'expectedIdentityRevision')<>'number'
    or (p_input->>'expectedIdentityRevision') !~ '^[1-9][0-9]{0,15}$'
    or not (p_input ? 'displayName' or p_input ? 'soul')
    or p_input ? 'displayName' and (jsonb_typeof(p_input->'displayName')<>'string'
      or char_length(p_input->>'displayName')>4096)
    or p_input ? 'soul' and (jsonb_typeof(p_input->'soul')<>'string'
      or octet_length(p_input->>'soul')>65536)
  then return jsonb_build_object('error','invalid'); end if;

  expected_definition := (p_input->>'expectedDefinitionRevision')::bigint;
  expected_identity := (p_input->>'expectedIdentityRevision')::bigint;
  snapshot := atum.matrix_read_agent_definition(origin.owner_principal,target.id);
  definition := coalesce(snapshot->'definition',jsonb_build_object('schema_version',1,'soul','',
    'model_alias','nguyet-thuc','reasoning',null,'skills','[]'::jsonb));
  if p_input ? 'soul' then definition := definition || jsonb_build_object('soul',p_input->>'soul'); end if;

  begin
    snapshot := atum.matrix_write_agent_definition(origin.owner_principal,target.id,
      expected_definition,expected_identity,
      case when p_input ? 'displayName' then p_input->>'displayName' else target.display_name end,
      target.avatar,definition);
  exception
    when sqlstate 'PT409' then
      if sqlerrm='revision_conflict' then return jsonb_build_object('error','conflict'); end if;
      return jsonb_build_object('error','unavailable');
    when unique_violation then
      if sqlerrm='assistant_name_taken' then return jsonb_build_object('error','duplicate'); end if;
      raise;
    when invalid_parameter_value then
      if sqlerrm='assistant_name_reserved' then return jsonb_build_object('error','reserved'); end if;
      if sqlerrm in ('assistant_name_invalid','matrix_invalid') then return jsonb_build_object('error','invalid'); end if;
      raise;
  end;
  return envelope||jsonb_build_object('profile',atum_private.cloud_agent_profile(snapshot));
exception
  when raise_exception then
    if sqlerrm='matrix_denied' then return jsonb_build_object('error','denied'); end if;
    if sqlerrm='matrix_not_found' then return jsonb_build_object('error','missing'); end if;
    if sqlerrm='matrix_invalid' then return jsonb_build_object('error','invalid'); end if;
    raise;
end $$;

-- Native agent turns name their authenticated principal explicitly. The human domain token
-- supplies p_owner; this transaction, not a cached desktop roster, supplies current Main.
create function atum.matrix_agent_profiles(p_owner uuid,p_origin uuid,p_input jsonb)
returns jsonb language sql security definer set search_path=pg_catalog,pg_temp as $$
  select atum_private.agent_profiles(p_owner,p_origin,p_input,null,false);
$$;

create function atum.cloud_controller_agent_profiles(p_controller uuid,p_executor uuid,
  p_credential_digest text,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare origin atum.assistants;
begin
  -- Re-authenticate the live controller/executor binding before the shared transaction checks
  -- the origin and target. Matrix identities stay controller-only task transport metadata.
  origin:=atum_private.cloud_controller_assistant(p_controller,p_executor,p_credential_digest);
  return atum_private.agent_profiles(origin.owner_principal,origin.principal,p_input,p_executor,true);
end $$;

revoke all on function atum_private.cloud_agent_profile(jsonb) from public,anon,authenticated,service_role;
revoke all on function atum_private.agent_profiles(uuid,uuid,jsonb,uuid,boolean)
  from public,anon,authenticated,service_role;
revoke all on function atum.matrix_agent_profiles(uuid,uuid,jsonb) from public,anon,authenticated;
revoke all on function atum.cloud_controller_agent_profiles(uuid,uuid,text,jsonb) from public,anon,authenticated;
grant execute on function atum.matrix_agent_profiles(uuid,uuid,jsonb),
  atum.cloud_controller_agent_profiles(uuid,uuid,text,jsonb) to service_role;

commit;
