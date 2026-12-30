-- 0342: private agent-source discovery and the negotiated open-cursor sweep profile.
--
-- Contract: @atum/protocol 0.7.56, spec/agent-sources/v1 pin
-- 6fcebff02104a4da6ddb4ad356aa05369a8260c09e65d54d5ca55d89d4258af9 and
-- spec/agent-sweep/v2 pin d4056becd0a7a5acd98533853dfa654a06f392c72d9d4092b8c3376dbcb0257d.
-- The five legacy watermarks remain a frozen projection; Drive and unknown IDs live only in the
-- open cursor map. Rollback: supabase/rollbacks/0342_agent_source_registry.down.sql.
begin;
set local lock_timeout='10s';

do $guard$
begin
  if to_regclass('atum_private.agent_sweep_state') is null
    or to_regprocedure('atum_private.agent_sweep_claim(uuid,uuid,uuid,uuid,text,uuid,timestamptz,jsonb,jsonb,boolean)') is null
    or to_regprocedure('atum_private.agent_sweep_settle(uuid,uuid,text,jsonb)') is null
    or to_regprocedure('atum_private.agent_sweep_settle_v11(uuid,uuid,text,jsonb)') is null
    or to_regprocedure('atum.cloud_controller_agent_sweep(uuid,text,uuid,jsonb)') is null
    or to_regprocedure('atum.matrix_agent_sweep_executor(uuid,uuid,jsonb,text,boolean)') is null
    or to_regprocedure('atum_private.google_main_agent(uuid,uuid)') is null
    or to_regclass('atum_private.agent_home_placements') is null
    or to_regclass('atum_private.canonical_rooms') is null
    or to_regclass('atum_private.app_bots') is null
  then raise exception '0342 refused: apply 0316, 0328, 0330, 0339, 0340 and 0341 first'; end if;
  if exists(select 1 from information_schema.columns where table_schema='atum_private'
      and table_name='agent_sweep_state' and column_name='source_cursors')
    and to_regclass('atum_private.agent_source_rollback_0342') is null
  then raise exception '0342 refused: already applied or partial source-registry state'; end if;
  if to_regclass('atum_private.agent_source_gates') is not null
    and to_regclass('atum_private.agent_source_gate_rollback_0342') is null
  then raise exception '0342 refused: already applied or partial source-gate state'; end if;
  if md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum_private.agent_sweep_claim(uuid,uuid,uuid,uuid,text,uuid,timestamptz,jsonb,jsonb,boolean)')))
      is distinct from 'e5ea8ed7abb776ad21ea61292e6908f5'
    or md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum_private.agent_sweep_settle(uuid,uuid,text,jsonb)')))
      is distinct from '9b6ba95da83dab46c1c0c35fbe0cb2ef'
    or md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum_private.agent_sweep_settle_v11(uuid,uuid,text,jsonb)')))
      is distinct from '8256909274abe5794925bfb32e99de18'
    or md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum_private.agent_sweep_cloud_dispatch_v11(uuid,text,uuid,jsonb)')))
      is distinct from 'c2291970a49dccb2177ece96f5935b4c'
    or md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum_private.agent_sweep_native_dispatch_v11(uuid,uuid,jsonb,text,boolean)')))
      is distinct from '6bb488944222f7be96f81d74af90060b'
    or md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum_private.agent_sweep_release_v11(uuid,uuid,text,uuid,jsonb)')))
      is distinct from '1b817466c61294417c0018650134ff31'
    or md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum_private.agent_sweep_cloud_release_v11(uuid,text,uuid,jsonb)')))
      is distinct from '522138651ea16891c9e1957862615193'
  then raise exception '0342 refused: reviewed sweep predecessor bodies changed'; end if;
end
$guard$;

create function atum_private.agent_source_id_valid(p_value text) returns boolean
language sql immutable set search_path=pg_catalog,pg_temp as $$
  select p_value is not null and length(p_value) between 1 and 160
    and p_value ~ '^[a-z0-9][a-z0-9._:-]*$'
    and p_value not in ('__proto__','constructor','prototype')
$$;

create function atum_private.agent_source_json_bytes(p_value jsonb) returns bigint
language plpgsql immutable set search_path=pg_catalog,pg_temp as $$
declare kind text:=jsonb_typeof(p_value); result bigint; items bigint;
begin
  if kind='object' then
    select count(*),coalesce(sum(octet_length(to_jsonb(key)::text)+1+
      atum_private.agent_source_json_bytes(value)),0) into items,result from jsonb_each(p_value);
    return 2+result+greatest(items-1,0);
  elsif kind='array' then
    select count(*),coalesce(sum(atum_private.agent_source_json_bytes(value)),0)
      into items,result from jsonb_array_elements(p_value);
    return 2+result+greatest(items-1,0);
  end if;
  return octet_length(p_value::text);
end $$;

create function atum_private.agent_source_cursor_map_valid(p_value jsonb) returns boolean
language plpgsql immutable set search_path=pg_catalog,pg_temp as $$
declare item record;
begin
  if p_value is null or jsonb_typeof(p_value)<>'object'
    or (select count(*) from jsonb_object_keys(p_value))>64
    or atum_private.agent_source_json_bytes(p_value)>65536 then return false; end if;
  for item in select key,value from jsonb_each(p_value) loop
    if not atum_private.agent_source_id_valid(item.key) or jsonb_typeof(item.value)<>'string'
      or octet_length(item.value#>>'{}') not between 1 and 2048
      or item.value#>>'{}' !~ '^[ -~]+$' then return false; end if;
  end loop;
  return true;
end $$;

create function atum_private.agent_source_binding_valid(p_value jsonb) returns boolean
language sql immutable set search_path=pg_catalog,pg_temp as $$
  select p_value is not null and atum_private.json_keys_exact(p_value,
      array['connectionRef','scopeRef','descriptorRevision','authorityRevision'])
    and p_value->>'connectionRef' ~ '^[A-Za-z0-9][A-Za-z0-9._:/-]{0,255}$'
    and p_value->>'scopeRef' ~ '^[A-Za-z0-9][A-Za-z0-9._:/-]{0,255}$'
    and atum_private.json_int(p_value->'descriptorRevision',1,9007199254740991) is not null
    and atum_private.json_int(p_value->'authorityRevision',1,9007199254740991) is not null
$$;

create function atum_private.agent_source_binding_map_valid(p_value jsonb) returns boolean
language plpgsql immutable set search_path=pg_catalog,pg_temp as $$
declare item record;
begin
  if p_value is null or jsonb_typeof(p_value)<>'object'
    or (select count(*) from jsonb_object_keys(p_value))>64
    or atum_private.agent_source_json_bytes(p_value)>65536 then return false; end if;
  for item in select key,value from jsonb_each(p_value) loop
    if not atum_private.agent_source_id_valid(item.key)
      or not atum_private.agent_source_binding_valid(item.value) then return false; end if;
  end loop;
  return true;
end $$;

create function atum_private.agent_source_map_keys_match(p_left jsonb,p_right jsonb) returns boolean
language sql immutable set search_path=pg_catalog,pg_temp as $$
  select (select coalesce(array_agg(key order by key),'{}'::text[]) from jsonb_object_keys(p_left) key)
    =(select coalesce(array_agg(key order by key),'{}'::text[]) from jsonb_object_keys(p_right) key)
$$;

create function atum_private.agent_source_tags_valid(p_value jsonb) returns boolean
language plpgsql immutable set search_path=pg_catalog,pg_temp as $$
declare prior text; item text;
begin
  if p_value is null or jsonb_typeof(p_value)<>'array' or jsonb_array_length(p_value)>16 then return false; end if;
  for item in select value#>>'{}' from jsonb_array_elements(p_value) loop
    if item is null or octet_length(item) not between 1 and 64 or item !~ '^[a-z0-9][a-z0-9._:-]*$'
      or prior is not null and item<=prior then return false; end if;
    prior:=item;
  end loop;
  return true;
end $$;

create function atum_private.agent_source_descriptor_valid(p_value jsonb) returns boolean
language plpgsql immutable set search_path=pg_catalog,pg_temp as $$
declare capability jsonb; operations text[]:='{}'; scan_operation text;
begin
  if p_value is null or not atum_private.json_keys_exact(p_value,array[
      'id','kind','connectionRef','optOutGate','revision','scopeRef','readCapabilities','scan',
      'provenanceTags','policyTags'])
    or not atum_private.agent_source_id_valid(p_value->>'id')
    or coalesce(p_value->>'kind','') !~ '^[a-z0-9][a-z0-9._:-]{0,159}$'
    or coalesce(p_value->>'connectionRef','') !~ '^[A-Za-z0-9][A-Za-z0-9._:/-]{0,255}$'
    or coalesce(p_value->>'scopeRef','') !~ '^[A-Za-z0-9][A-Za-z0-9._:/-]{0,255}$'
    or atum_private.json_int(p_value->'revision',1,9007199254740991) is null
    or not (p_value->'optOutGate'='null'::jsonb or p_value->>'optOutGate' ~ '^[a-z][a-z0-9_]{0,63}$')
    or jsonb_typeof(p_value->'readCapabilities')<>'array'
    or jsonb_array_length(p_value->'readCapabilities') not between 1 and 32
    or not atum_private.agent_source_tags_valid(p_value->'provenanceTags')
    or not atum_private.agent_source_tags_valid(p_value->'policyTags') then return false; end if;
  for capability in select value from jsonb_array_elements(p_value->'readCapabilities') loop
    if not atum_private.json_keys_exact(capability,array['operationRef','backgroundSafe'])
      or coalesce(capability->>'operationRef','') !~ '^[A-Za-z0-9][A-Za-z0-9._:/-]{0,255}$'
      or jsonb_typeof(capability->'backgroundSafe')<>'boolean'
      or capability->>'operationRef'=any(operations) then return false; end if;
    operations:=array_append(operations,capability->>'operationRef');
  end loop;
  if p_value->'scan'='null'::jsonb then return true; end if;
  if not atum_private.json_keys_exact(p_value->'scan',array['operationRef','cursorSemantics'])
    or p_value->'scan'->>'cursorSemantics'<>'opaque-v1' then return false; end if;
  scan_operation:=p_value->'scan'->>'operationRef';
  return scan_operation=any(operations) and exists(select 1 from jsonb_array_elements(p_value->'readCapabilities') c
    where c->>'operationRef'=scan_operation and (c->>'backgroundSafe')::boolean);
end $$;

create function atum_private.agent_source_admission_snapshot_valid(p_value jsonb) returns boolean
language plpgsql immutable set search_path=pg_catalog,pg_temp as $$
declare source jsonb; descriptor jsonb; binding jsonb; prior text; source_id text; descriptors jsonb;
begin
  if p_value is null or not atum_private.json_keys_exact(p_value,
      array['profile','snapshotRevision','snapshotDigest','sources'])
    or p_value->>'profile'<>'atum.agent-sources/1'
    or atum_private.json_int(p_value->'snapshotRevision',1,9007199254740991) is null
    or coalesce(p_value->>'snapshotDigest','') !~ '^[a-f0-9]{64}$'
    or jsonb_typeof(p_value->'sources')<>'array' or jsonb_array_length(p_value->'sources')>64
  then return false; end if;
  select coalesce(jsonb_agg(value->'descriptor'),'[]'::jsonb) into descriptors
    from jsonb_array_elements(p_value->'sources');
  if atum_private.agent_source_json_bytes(descriptors)>65536 then return false; end if;
  for source in select value from jsonb_array_elements(p_value->'sources') loop
    if not atum_private.json_keys_exact(source,array['descriptor','binding']) then return false; end if;
    descriptor:=source->'descriptor'; binding:=source->'binding'; source_id:=descriptor->>'id';
    if not atum_private.agent_source_descriptor_valid(descriptor)
      or not atum_private.agent_source_binding_valid(binding)
      or descriptor->'scan'='null'::jsonb
      or binding->>'connectionRef' is distinct from descriptor->>'connectionRef'
      or binding->>'scopeRef' is distinct from descriptor->>'scopeRef'
      or (binding->>'descriptorRevision')::bigint is distinct from (descriptor->>'revision')::bigint
      or prior is not null and source_id<=prior then return false; end if;
    prior:=source_id;
  end loop;
  return true;
end $$;

create function atum_private.agent_source_gate_map_valid(p_value jsonb) returns boolean
language sql immutable set search_path=pg_catalog,pg_temp as $$
  select p_value is not null and atum_private.json_keys_exact(p_value,
      array['google','folders','messages','browser','location','team_spaces'])
    and not exists(select 1 from jsonb_each(p_value) item where jsonb_typeof(item.value)<>'boolean')
$$;

create function atum_private.agent_source_gate_default() returns jsonb
language sql immutable set search_path=pg_catalog,pg_temp as $$
  select '{"google":true,"folders":true,"messages":true,"browser":true,"location":true,"team_spaces":true}'::jsonb
$$;

create function atum_private.agent_source_gate_bound_revision(p_authority bigint,p_gate bigint) returns bigint
language sql immutable set search_path=pg_catalog,pg_temp as $$
  select 1+mod((p_authority::numeric*1000003)+p_gate::numeric,9007199254740990)::bigint
$$;

create table atum_private.agent_source_gates (
  owner uuid primary key references atum.principals(id) on delete cascade,
  revision bigint not null check(revision between 0 and 9007199254740991),
  gates jsonb not null check(atum_private.agent_source_gate_map_valid(gates)),
  last_request uuid not null,
  last_request_hash text not null check(last_request_hash ~ '^[a-f0-9]{64}$'),
  updated_at timestamptz not null default clock_timestamp()
);
alter table atum_private.agent_source_gates enable row level security;
revoke all on atum_private.agent_source_gates
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

do $restore_gate_rollback$
begin
  if to_regclass('atum_private.agent_source_gate_rollback_0342') is null then return; end if;
  insert into atum_private.agent_source_gates(owner,revision,gates,last_request,last_request_hash,updated_at)
    select owner,revision,gates,last_request,last_request_hash,updated_at
    from atum_private.agent_source_gate_rollback_0342;
  drop table atum_private.agent_source_gate_rollback_0342;
end
$restore_gate_rollback$;

create function atum_private.agent_source_gates_snapshot(p_owner uuid,p_agent uuid) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare row atum_private.agent_source_gates;
begin
  perform 1 from atum.assistants a join atum.principals owner_row on owner_row.id=a.owner_principal
    join atum.principals agent_row on agent_row.id=a.principal
    join atum.matrix_agents m on m.owner=a.owner_principal and m.principal=a.principal and m.app_id is null
    where a.owner_principal=p_owner and a.principal=p_agent and a.status='active'
      and owner_row.kind='human' and owner_row.state='active'
      and agent_row.kind='agent' and agent_row.state='active';
  if not found then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  select * into row from atum_private.agent_source_gates where owner=p_owner;
  return jsonb_build_object('profile','atum.agent-source-gates/1','revision',coalesce(row.revision,0),
    'gates',coalesce(row.gates,atum_private.agent_source_gate_default()));
end $$;

create function atum.agent_source_gates_read(p_owner uuid,p_agent uuid) returns jsonb
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select atum_private.agent_source_gates_snapshot(p_owner,p_agent)
$$;

create function atum.agent_source_gates_write(p_owner uuid,p_agent uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare row atum_private.agent_source_gates; v_hash text; v_revision bigint; v_gates jsonb;
begin
  if p_input is null or not atum_private.json_keys_exact(p_input,
      array['profile','requestId','expectedRevision','gates'])
    or p_input->>'profile'<>'atum.agent-source-gates/1'
    or not atum_private.json_uuid(p_input->'requestId')
    or atum_private.json_int(p_input->'expectedRevision',0,9007199254740991) is null
    or not atum_private.agent_source_gate_map_valid(p_input->'gates')
  then raise exception 'matrix_invalid' using detail='invalid'; end if;
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  perform atum_private.agent_source_gates_snapshot(p_owner,p_agent);
  v_hash:=encode(extensions.digest(convert_to(p_input::text,'utf8'),'sha256'),'hex');
  select * into row from atum_private.agent_source_gates where owner=p_owner for update;
  if found and row.last_request=(p_input->>'requestId')::uuid then
    if row.last_request_hash<>v_hash then
      raise exception 'matrix_conflict' using errcode='PT409',detail='request_conflict'; end if;
    return jsonb_build_object('profile','atum.agent-source-gates/1','revision',row.revision,'gates',row.gates);
  end if;
  v_revision:=coalesce(row.revision,0); v_gates:=coalesce(row.gates,atum_private.agent_source_gate_default());
  if (p_input->>'expectedRevision')::bigint<>v_revision then
    return jsonb_build_object('profile','atum.agent-source-gates/1','error','revision_conflict',
      'current',jsonb_build_object('profile','atum.agent-source-gates/1','revision',v_revision,'gates',v_gates));
  end if;
  if not found then
    insert into atum_private.agent_source_gates(owner,revision,gates,last_request,last_request_hash)
      values(p_owner,case when p_input->'gates'=v_gates then 0 else 1 end,p_input->'gates',
        (p_input->>'requestId')::uuid,v_hash) returning * into row;
  else
    update atum_private.agent_source_gates set
      revision=revision+case when gates=p_input->'gates' then 0 else 1 end,
      gates=p_input->'gates',last_request=(p_input->>'requestId')::uuid,last_request_hash=v_hash,
      updated_at=clock_timestamp() where owner=p_owner returning * into row;
  end if;
  return jsonb_build_object('profile','atum.agent-source-gates/1','revision',row.revision,'gates',row.gates);
end $$;

create function atum_private.agent_sweep_cursor_patch(p_current jsonb,p_deltas jsonb) returns jsonb
language plpgsql immutable set search_path=pg_catalog,pg_temp as $$
declare result jsonb:=coalesce(p_current,'{}'::jsonb)||coalesce(p_deltas,'{}'::jsonb);
begin
  if not atum_private.agent_source_cursor_map_valid(p_current)
    or not atum_private.agent_source_cursor_map_valid(p_deltas)
    or not atum_private.agent_source_cursor_map_valid(result)
  then raise exception 'matrix_invalid' using detail='source_limit'; end if;
  return result;
end $$;

create function atum_private.agent_sweep_binding_patch(p_current jsonb,p_deltas jsonb) returns jsonb
language plpgsql immutable set search_path=pg_catalog,pg_temp as $$
declare result jsonb:=coalesce(p_current,'{}'::jsonb)||coalesce(p_deltas,'{}'::jsonb);
begin
  if not atum_private.agent_source_binding_map_valid(p_current)
    or not atum_private.agent_source_binding_map_valid(p_deltas)
    or not atum_private.agent_source_binding_map_valid(result)
  then raise exception 'matrix_invalid' using detail='source_limit'; end if;
  return result;
end $$;

alter table atum_private.agent_sweep_state
  add column source_cursors jsonb not null default '{}'::jsonb,
  add column source_cursor_bindings jsonb not null default '{}'::jsonb,
  add constraint agent_sweep_state_source_cursors_check check(
    atum_private.agent_source_cursor_map_valid(source_cursors)),
  add constraint agent_sweep_state_source_bindings_check check(
    atum_private.agent_source_binding_map_valid(source_cursor_bindings)),
  add constraint agent_sweep_state_source_binding_keys_check check(
    atum_private.agent_source_map_keys_match(source_cursors,source_cursor_bindings));

alter table atum_private.cloud_occurrences
  add column sweep_admitted_sources jsonb,
  add column sweep_source_snapshot_revision bigint,
  add column sweep_source_snapshot_digest text,
  add column sweep_source_gate_revision bigint;
alter table atum_private.cloud_occurrences drop constraint cloud_occurrences_sweep_protocol_check;
alter table atum_private.cloud_occurrences add constraint cloud_occurrences_sweep_protocol_check check(
  (kind not in ('followup_sweep','warmup_nudge') and sweep_protocol_profile is null)
  or (kind in ('followup_sweep','warmup_nudge')
    and sweep_protocol_profile in ('atum.agent-sweep/1','atum.agent-sweep/1.1','atum.agent-sweep/2')));
alter table atum_private.cloud_occurrences add constraint cloud_occurrences_source_snapshot_check check(
  (sweep_protocol_profile='atum.agent-sweep/2')=(sweep_admitted_sources is not null
    and sweep_source_snapshot_revision between 1 and 9007199254740991
    and sweep_source_snapshot_digest ~ '^[a-f0-9]{64}$'
    and sweep_source_gate_revision between 0 and 9007199254740991)
  and (sweep_admitted_sources is null or atum_private.agent_source_admission_snapshot_valid(sweep_admitted_sources)));

create function atum_private.agent_sweep_legacy_bindings(p_owner uuid,p_agent uuid) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare result jsonb:='{}'::jsonb; c atum_private.google_connections;
  placement atum_private.agent_home_placements; room atum_private.canonical_rooms;
  matrix_binding jsonb; gate_snapshot jsonb; gate_revision bigint;
begin
  if not exists(select 1 from atum.assistants a join atum.principals p on p.id=a.principal and p.state='active'
      where a.owner_principal=p_owner and a.principal=p_agent and a.status='active') then return result; end if;
  gate_snapshot:=atum_private.agent_source_gates_snapshot(p_owner,p_agent);
  gate_revision:=(gate_snapshot->>'revision')::bigint;
  matrix_binding:=jsonb_build_object('connectionRef','matrix:'||p_owner::text,
    'scopeRef','matrix-owner:'||p_owner::text,'descriptorRevision',1,
    'authorityRevision',atum_private.agent_source_gate_bound_revision(1,gate_revision));
  result:=result||jsonb_build_object('atum_chats',matrix_binding);
  select * into room from atum_private.canonical_rooms where owner=p_owner and agent=p_agent;
  if room.room_id is not null then result:=result||jsonb_build_object('conversation',jsonb_build_object(
    'connectionRef','matrix:'||p_owner::text,
    'scopeRef','matrix-room:'||encode(extensions.digest(convert_to(room.room_id,'utf8'),'sha256'),'hex'),
    'descriptorRevision',1,'authorityRevision',greatest(1,floor(extract(epoch from room.updated_at)*1000)::bigint)));
  end if;
  select * into c from atum_private.google_connections where owner=p_owner and state='ready';
  if c.owner is not null and atum_private.google_main_agent(p_owner,p_agent) then
    result:=result||jsonb_build_object('google_mail',jsonb_build_object(
      'connectionRef','google:'||p_owner::text,'scopeRef','google:'||p_owner::text,
      'descriptorRevision',1,'authorityRevision',atum_private.agent_source_gate_bound_revision(c.revision,gate_revision)),
      'google_calendar',jsonb_build_object('connectionRef','google:'||p_owner::text,
      'scopeRef','google:'||p_owner::text,'descriptorRevision',1,
      'authorityRevision',atum_private.agent_source_gate_bound_revision(c.revision,gate_revision)));
  end if;
  select * into placement from atum_private.agent_home_placements
    where owner_principal=p_owner and agent_principal=p_agent and state='active'
      and not exists(select 1 from atum_private.agent_home_tombstones t where t.home_id=placement.home_id);
  if placement.home_id is not null then result:=result||jsonb_build_object('memory',jsonb_build_object(
    'connectionRef','home:'||placement.home_id::text,'scopeRef','home:'||placement.home_id::text,
    'descriptorRevision',1,'authorityRevision',placement.home_epoch)); end if;
  return result;
end $$;

do $backfill$
declare s atum_private.agent_sweep_state; bindings jsonb; cursors jsonb;
begin
  for s in select * from atum_private.agent_sweep_state order by agent loop
    perform pg_advisory_xact_lock(hashtextextended('atum.agent-sweep-state:'||s.agent::text,316));
    select * into s from atum_private.agent_sweep_state where agent=s.agent for update;
    bindings:=atum_private.agent_sweep_legacy_bindings(s.owner,s.agent); cursors:='{}'::jsonb;
    if s.source_watermarks->'googleMail'<>'null'::jsonb and bindings ? 'google_mail' then
      cursors:=cursors||jsonb_build_object('google_mail',s.source_watermarks->'googleMail'); end if;
    if s.source_watermarks->'googleCalendar'<>'null'::jsonb and bindings ? 'google_calendar' then
      cursors:=cursors||jsonb_build_object('google_calendar',s.source_watermarks->'googleCalendar'); end if;
    if s.source_watermarks->'atumChats'<>'null'::jsonb and bindings ? 'atum_chats' then
      cursors:=cursors||jsonb_build_object('atum_chats',s.source_watermarks->'atumChats'); end if;
    if s.source_watermarks->'conversation'<>'null'::jsonb and bindings ? 'conversation' then
      cursors:=cursors||jsonb_build_object('conversation',s.source_watermarks->'conversation'); end if;
    if s.source_watermarks->'memory'<>'null'::jsonb and bindings ? 'memory' then
      cursors:=cursors||jsonb_build_object('memory',s.source_watermarks->'memory'); end if;
    update atum_private.agent_sweep_state set source_cursors=cursors,
      source_cursor_bindings=(select coalesce(jsonb_object_agg(key,bindings->key),'{}'::jsonb)
        from jsonb_object_keys(cursors) key),updated_at=clock_timestamp() where agent=s.agent;
  end loop;
end
$backfill$;

-- A guarded rollback preserves the open maps and completed occurrence snapshots here. Reapply
-- merges them with any newer five-key legacy writes, then removes the temporary recovery table.
do $restore_rollback$
declare saved record; occurrence jsonb;
begin
  if to_regclass('atum_private.agent_source_rollback_0342') is null then return; end if;
  for saved in execute 'select * from atum_private.agent_source_rollback_0342 order by agent' loop
    perform pg_advisory_xact_lock(hashtextextended('atum.agent-sweep-state:'||saved.agent::text,316));
    update atum_private.agent_sweep_state set
      source_cursors=(saved.source_cursors-array['google_mail','google_calendar','atum_chats','conversation','memory'])
        ||source_cursors,
      source_cursor_bindings=(saved.source_cursor_bindings-array[
        'google_mail','google_calendar','atum_chats','conversation','memory'])||source_cursor_bindings,
      updated_at=clock_timestamp() where agent=saved.agent;
    for occurrence in select value from jsonb_array_elements(saved.occurrences) loop
      update atum_private.cloud_occurrences set sweep_protocol_profile='atum.agent-sweep/2',
        sweep_admitted_sources=occurrence->'admittedSources',
        sweep_source_snapshot_revision=(occurrence->>'snapshotRevision')::bigint,
        sweep_source_snapshot_digest=occurrence->>'snapshotDigest',
        sweep_source_gate_revision=(occurrence->>'gateRevision')::bigint
        where id=(occurrence->>'occurrenceId')::uuid and agent=saved.agent;
    end loop;
  end loop;
  drop table atum_private.agent_source_rollback_0342;
end
$restore_rollback$;

-- One private authority projection. It exposes no credential or cursor and contains no provider/source table.
create function atum.agent_source_authority_snapshot(p_owner uuid,p_agent uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare authorities jsonb:='[]'::jsonb; c atum_private.google_connections;
  placement atum_private.agent_home_placements; mac_device atum_private.device_services;
  room atum_private.canonical_rooms; app record; gate_snapshot jsonb; v_mac_revision bigint:=0;
  v_google text:='not_configured'; v_home text:='not_configured'; v_mac text:='not_configured';
  v_conversation text:='not_configured';
begin
  perform 1 from atum.assistants a join atum.principals owner_row on owner_row.id=a.owner_principal
    join atum.principals agent_row on agent_row.id=a.principal
    join atum.matrix_agents m on m.owner=a.owner_principal and m.principal=a.principal and m.app_id is null
    where a.owner_principal=p_owner and a.principal=p_agent and a.status='active'
      and owner_row.kind='human' and owner_row.state='active'
      and agent_row.kind='agent' and agent_row.state='active' for share of a,owner_row,agent_row,m;
  if not found then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  gate_snapshot:=atum_private.agent_source_gates_snapshot(p_owner,p_agent);
  select * into c from atum_private.google_connections where owner=p_owner for share;
  if c.owner is not null and c.state='ready' and atum_private.google_main_agent(p_owner,p_agent) then v_google:='available'; end if;
  authorities:=authorities||jsonb_build_array(jsonb_build_object('resolver','google_owner','availability',v_google,
    'connectionRef','google:'||p_owner::text,'scopeRef','google:'||p_owner::text,
    'authorityRevision',case when v_google='available' then c.revision else 0 end));
  authorities:=authorities||jsonb_build_array(jsonb_build_object('resolver','matrix_owner','availability','available',
    'connectionRef','matrix:'||p_owner::text,'scopeRef','matrix-owner:'||p_owner::text,'authorityRevision',1));
  select * into room from atum_private.canonical_rooms where owner=p_owner and agent=p_agent for share;
  if room.room_id is not null then v_conversation:='available'; end if;
  authorities:=authorities||jsonb_build_array(jsonb_build_object('resolver','conversation','availability',v_conversation,
    'connectionRef','matrix:'||p_owner::text,
    'scopeRef',case when room.room_id is null then 'matrix-agent:'||p_agent::text else
      'matrix-room:'||encode(extensions.digest(convert_to(room.room_id,'utf8'),'sha256'),'hex') end,
    'authorityRevision',case when room.room_id is null then 0 else
      greatest(1,floor(extract(epoch from room.updated_at)*1000)::bigint) end));
  select * into placement from atum_private.agent_home_placements
    where owner_principal=p_owner and agent_principal=p_agent for share;
  if placement.home_id is not null and placement.state='active'
    and not exists(select 1 from atum_private.agent_home_tombstones t where t.home_id=placement.home_id)
  then v_home:='available'; end if;
  authorities:=authorities||jsonb_build_array(jsonb_build_object('resolver','agent_home','availability',v_home,
    'connectionRef',case when placement.home_id is null then 'agent:'||p_agent::text else 'home:'||placement.home_id::text end,
    'scopeRef',case when placement.home_id is null then 'agent:'||p_agent::text else 'home:'||placement.home_id::text end,
    'authorityRevision',case when v_home='available' then placement.home_epoch else 0 end));
  if v_home='available' and placement.location_kind='mac' then
    v_mac:='unavailable';
    select * into mac_device from atum_private.device_services
      where device_service_id=placement.location_device_service_id and owner_principal=p_owner and state='active' for share;
    if mac_device.device_service_id is not null then
      v_mac:='available';
      v_mac_revision:=1+mod(abs(hashtextextended(placement.home_id::text||':'||placement.home_epoch::text||':'||
        mac_device.device_service_id::text||':'||mac_device.enrollment_epoch::text,342)::numeric),
        9007199254740990)::bigint;
    end if;
  end if;
  authorities:=authorities||jsonb_build_array(jsonb_build_object('resolver','mac_home','availability',v_mac,
    'connectionRef',case when placement.location_kind='mac' and placement.location_device_service_id is not null
      then 'device:'||placement.location_device_service_id::text else 'agent:'||p_agent::text end,
    'scopeRef',case when placement.home_id is null then 'agent:'||p_agent::text else 'home:'||placement.home_id::text end,
    'authorityRevision',v_mac_revision,'deviceServiceId',case when v_mac='available'
      then to_jsonb(mac_device.device_service_id) else 'null'::jsonb end));
  for app in select b.slug,b.app_id,b.matrix_user,r.room_id,r.updated_at
    from atum_private.app_bots b join atum.apps a on a.id=b.app_id and a.status='active'
    join atum_private.canonical_rooms r on r.app_id=b.app_id and r.owner=p_owner
    where b.matrix_user is not null order by b.slug loop
    authorities:=authorities||jsonb_build_array(jsonb_build_object('resolver','matrix_owner_room',
      'integrationRef',app.slug,'appId',app.app_id,'roomId',app.room_id,'botUserId',app.matrix_user,
      'availability','available','connectionRef','matrix:'||p_owner::text,
      'scopeRef','matrix-room:'||encode(extensions.digest(convert_to(app.room_id,'utf8'),'sha256'),'hex'),
      'authorityRevision',greatest(1,floor(extract(epoch from app.updated_at)*1000)::bigint)));
  end loop;
  return jsonb_build_object('profile','atum.agent-source-authorities/1','ownerPrincipal',p_owner,
    'agentPrincipal',p_agent,'gateRevision',(gate_snapshot->>'revision')::bigint,
    'gates',gate_snapshot->'gates','authorities',authorities);
end $$;

create function atum_private.agent_sweep_legacy_projection(p_cursors jsonb) returns jsonb
language sql immutable set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object(
    'googleMail',coalesce(p_cursors->'google_mail','null'::jsonb),
    'googleCalendar',coalesce(p_cursors->'google_calendar','null'::jsonb),
    'atumChats',coalesce(p_cursors->'atum_chats','null'::jsonb),
    'conversation',coalesce(p_cursors->'conversation','null'::jsonb),
    'memory',coalesce(p_cursors->'memory','null'::jsonb))
$$;

create function atum_private.agent_sweep_scan_v2_valid(p_scan jsonb,p_admission jsonb) returns boolean
language plpgsql immutable set search_path=pg_catalog,pg_temp as $$
declare outcome jsonb; admitted jsonb; prior text; source_id text; status text; evidence text;
  outcome_ids text[]:='{}'; evidence_ids text[]:='{}'; delta record;
begin
  if not atum_private.agent_source_admission_snapshot_valid(p_admission)
    or p_scan is null or not atum_private.json_keys_exact(p_scan,
      array['digest','sourceSnapshotDigest','cursorDeltas','sources'])
    or coalesce(p_scan->>'digest','') !~ '^[a-f0-9]{64}$'
    or p_scan->>'sourceSnapshotDigest' is distinct from p_admission->>'snapshotDigest'
    or not atum_private.agent_source_cursor_map_valid(p_scan->'cursorDeltas')
    or jsonb_typeof(p_scan->'sources')<>'array' or jsonb_array_length(p_scan->'sources')>64
    or jsonb_array_length(p_scan->'sources')<>jsonb_array_length(p_admission->'sources')
  then return false; end if;
  for outcome in select value from jsonb_array_elements(p_scan->'sources') loop
    source_id:=outcome->>'sourceId'; status:=outcome->>'status';
    if not atum_private.agent_source_id_valid(source_id) or prior is not null and source_id<=prior
      or status not in ('ok','partial','not_configured','not_authorized','unavailable','failed',
        'budget_skipped','policy_unsupported')
      or not atum_private.agent_source_binding_valid(outcome->'binding')
      or not atum_private.agent_source_tags_valid(outcome->'provenanceTags')
      or not atum_private.agent_source_tags_valid(outcome->'policyTags')
      or jsonb_typeof(outcome->'evidenceIds')<>'array' or jsonb_array_length(outcome->'evidenceIds')>64
      or status='policy_unsupported' and not atum_private.json_keys_exact(outcome,array[
        'sourceId','binding','status','evidenceIds','provenanceTags','policyTags','unsupportedPolicyTags'])
      or status<>'policy_unsupported' and not atum_private.json_keys_exact(outcome,array[
        'sourceId','binding','status','evidenceIds','provenanceTags','policyTags'])
      or status='policy_unsupported' and not atum_private.agent_source_tags_valid(outcome->'unsupportedPolicyTags')
      or status='policy_unsupported' and jsonb_array_length(outcome->'unsupportedPolicyTags')=0
      or status='partial' and jsonb_array_length(outcome->'evidenceIds')=0
      or status not in ('ok','partial') and jsonb_array_length(outcome->'evidenceIds')<>0
    then return false; end if;
    select value into admitted from jsonb_array_elements(p_admission->'sources') value
      where value->'descriptor'->>'id'=source_id;
    if admitted is null or admitted->'binding'<>outcome->'binding'
      or admitted->'descriptor'->'provenanceTags'<>outcome->'provenanceTags'
      or admitted->'descriptor'->'policyTags'<>outcome->'policyTags' then return false; end if;
    for evidence in select value#>>'{}' from jsonb_array_elements(outcome->'evidenceIds') loop
      if evidence !~ '^src:[A-Za-z0-9_-]{2,252}$' or evidence=any(evidence_ids) then return false; end if;
      evidence_ids:=array_append(evidence_ids,evidence);
    end loop;
    outcome_ids:=array_append(outcome_ids,source_id); prior:=source_id;
  end loop;
  for delta in select key,value from jsonb_each(p_scan->'cursorDeltas') loop
    select value into outcome from jsonb_array_elements(p_scan->'sources') value
      where value->>'sourceId'=delta.key;
    if outcome is null or outcome->>'status' not in ('ok','partial') then return false; end if;
  end loop;
  return true;
end $$;

create function atum_private.agent_sweep_v2_legacy_scan(p_scan jsonb,p_watermarks jsonb) returns jsonb
language plpgsql immutable set search_path=pg_catalog,pg_temp as $$
declare result_watermarks jsonb:=p_watermarks; result_sources jsonb:='[]'::jsonb;
  mapping record; outcome jsonb; status text;
begin
  for mapping in select * from (values
      ('google_mail','googleMail'),('google_calendar','googleCalendar'),('atum_chats','atumChats'),
      ('conversation','conversation'),('memory','memory')) x(source_id,legacy_key) loop
    select value into outcome from jsonb_array_elements(p_scan->'sources') value
      where value->>'sourceId'=mapping.source_id;
    if outcome is null then continue; end if;
    status:=case outcome->>'status' when 'ok' then 'ok' when 'partial' then 'ok'
      when 'not_configured' then 'not_configured' when 'not_authorized' then 'not_authorized'
      when 'unavailable' then 'unavailable' else 'failed' end;
    if status='ok' and p_scan->'cursorDeltas' ? mapping.source_id then
      result_watermarks:=jsonb_set(result_watermarks,array[mapping.legacy_key],
        p_scan->'cursorDeltas'->mapping.source_id,false);
    end if;
    result_sources:=result_sources||jsonb_build_array(jsonb_build_object('source',mapping.source_id,'status',status));
  end loop;
  return jsonb_build_object('digest',p_scan->>'digest','watermarks',result_watermarks,'sources',result_sources);
end $$;

create function atum_private.agent_sweep_settle_v2_valid(p_input jsonb,p_admission jsonb,p_watermarks jsonb)
returns boolean language plpgsql immutable set search_path=pg_catalog,pg_temp as $$
declare normalized jsonb;
begin
  if p_input is null or p_input->>'profile'<>'atum.agent-sweep/2'
    or atum_private.agent_source_json_bytes(p_input)>262144
    or not atum_private.agent_sweep_scan_v2_valid(p_input->'scan',p_admission) then return false; end if;
  normalized:=jsonb_set(p_input,'{profile}','"atum.agent-sweep/1.1"'::jsonb,false);
  normalized:=jsonb_set(normalized,'{scan}',
    atum_private.agent_sweep_v2_legacy_scan(p_input->'scan',p_watermarks),false);
  return atum_private.agent_sweep_settle_valid(normalized);
end $$;

create function atum_private.agent_sweep_settlement_fixture_valid(p_value jsonb) returns boolean
language sql immutable set search_path=pg_catalog,pg_temp as $$
  select p_value is not null and atum_private.json_keys_exact(p_value,
      array['profile','admittedSources','settlement'])
    and p_value->>'profile'='atum.agent-sweep/2'
    and atum_private.agent_sweep_settle_v2_valid(p_value->'settlement',p_value->'admittedSources',
      '{"googleMail":null,"googleCalendar":null,"atumChats":null,"conversation":null,"memory":null}'::jsonb)
$$;

create function atum_private.agent_sweep_claim_fixture_valid(p_value jsonb) returns boolean
language plpgsql immutable set search_path=pg_catalog,pg_temp as $$
declare source_id text; admitted jsonb;
begin
  if p_value is null or p_value->>'profile'<>'atum.agent-sweep/2' or p_value->>'decision'<>'claimed'
    or not atum_private.agent_source_admission_snapshot_valid(p_value->'admittedSources')
    or not atum_private.agent_source_cursor_map_valid(p_value->'sourceCursors')
    or not atum_private.agent_source_binding_map_valid(p_value->'cursorBindings')
    or not atum_private.agent_source_map_keys_match(p_value->'sourceCursors',p_value->'cursorBindings')
  then return false; end if;
  for source_id in select key from jsonb_object_keys(p_value->'sourceCursors') key loop
    select value into admitted from jsonb_array_elements(p_value->'admittedSources'->'sources') value
      where value->'descriptor'->>'id'=source_id;
    if admitted is null or admitted->'binding'<>p_value->'cursorBindings'->source_id then return false; end if;
  end loop;
  return true;
end $$;

create function atum_private.agent_sweep_legacy_fixture_valid(p_value jsonb) returns boolean
language sql immutable set search_path=pg_catalog,pg_temp as $$
  select p_value is not null and atum_private.json_keys_exact(p_value,
      array['profile','sourceCursors','legacySourceWatermarks'])
    and p_value->>'profile'='atum.agent-sweep/2'
    and atum_private.agent_source_cursor_map_valid(p_value->'sourceCursors')
    and atum_private.json_keys_exact(p_value->'legacySourceWatermarks',
      array['googleMail','googleCalendar','atumChats','conversation','memory'])
    and p_value->'legacySourceWatermarks'=atum_private.agent_sweep_legacy_projection(p_value->'sourceCursors')
$$;

create function atum_private.agent_sweep_admitted_binding_deltas(p_admission jsonb,p_cursors jsonb)
returns jsonb language plpgsql immutable set search_path=pg_catalog,pg_temp as $$
declare result jsonb:='{}'::jsonb; source_id text; source jsonb;
begin
  for source_id in select key from jsonb_object_keys(p_cursors) key loop
    select value into source from jsonb_array_elements(p_admission->'sources') value
      where value->'descriptor'->>'id'=source_id;
    if source is null then raise exception 'matrix_denied' using detail='stale_authority'; end if;
    result:=result||jsonb_build_object(source_id,source->'binding');
  end loop;
  return result;
end $$;

create function atum_private.agent_sweep_claim_projection_v2(
  p_result jsonb,p_admission jsonb,p_owner uuid,p_agent uuid) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare s atum_private.agent_sweep_state; projected_cursors jsonb:='{}'::jsonb;
  projected_bindings jsonb:='{}'::jsonb; source jsonb; source_id text;
begin
  p_result:=jsonb_set(p_result,'{profile}','"atum.agent-sweep/2"'::jsonb,false);
  if p_result->>'decision'<>'claimed' then return p_result; end if;
  select * into s from atum_private.agent_sweep_state where owner=p_owner and agent=p_agent;
  for source in select value from jsonb_array_elements(p_admission->'sources') loop
    source_id:=source->'descriptor'->>'id';
    if s.source_cursors ? source_id and s.source_cursor_bindings->source_id=source->'binding' then
      projected_cursors:=projected_cursors||jsonb_build_object(source_id,s.source_cursors->source_id);
      projected_bindings:=projected_bindings||jsonb_build_object(source_id,source->'binding');
    end if;
  end loop;
  return (p_result-'sourceWatermarks')||jsonb_build_object('admittedSources',p_admission,
    'sourceCursors',projected_cursors,'cursorBindings',projected_bindings);
end $$;

alter function atum_private.agent_sweep_settle(uuid,uuid,text,jsonb)
  rename to agent_sweep_settle_legacy_0342;

-- The common settlement entrypoint. The predecessor keeps only the frozen five-key projection;
-- every cursor mutation, including unknown source IDs, passes through the generic bounded patch.
create function atum_private.agent_sweep_settle(
  p_owner uuid,p_agent uuid,p_execution_home text,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare o atum_private.cloud_occurrences; s atum_private.agent_sweep_state; result jsonb;
  internal_input jsonb:=p_input; v_profile text:=p_input->>'profile'; v_completed boolean;
  v_hash text; v_cursors jsonb; v_bindings jsonb; v_deltas jsonb; v_binding_deltas jsonb;
  current_bindings jsonb; mapping record; watermark jsonb; source_id text;
begin
  if v_profile not in ('atum.agent-sweep/1','atum.agent-sweep/1.1','atum.agent-sweep/2')
    or p_execution_home not in ('cloud','mac') or not atum_private.json_uuid(p_input->'occurrenceId')
  then raise exception 'matrix_invalid' using detail='invalid'; end if;
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.agent-sweep-state:'||p_agent::text,316));
  select * into s from atum_private.agent_sweep_state where agent=p_agent for update;
  select * into o from atum_private.cloud_occurrences where id=(p_input->>'occurrenceId')::uuid
    and owner=p_owner and agent=p_agent and kind in ('followup_sweep','warmup_nudge')
    and execution_home=p_execution_home for update;
  if not found then raise exception 'matrix_not_found'; end if;
  if o.sweep_protocol_profile<>v_profile then raise exception 'matrix_denied' using detail='stale_authority'; end if;
  v_completed:=o.state='completed';
  if v_profile='atum.agent-sweep/2' then
    if not atum_private.agent_sweep_settle_v2_valid(p_input,o.sweep_admitted_sources,s.source_watermarks)
      then raise exception 'matrix_invalid' using detail='invalid'; end if;
    v_hash:=encode(extensions.digest(convert_to((p_input-'resultFingerprint')::text,'utf8'),'sha256'),'hex');
    if v_completed then
      if o.sweep_settlement_request_hash<>v_hash
        or o.sweep_result_fingerprint is distinct from p_input->>'resultFingerprint'
      then raise exception 'matrix_conflict' using errcode='PT409',detail='settlement_conflict'; end if;
      return o.sweep_settlement_result;
    end if;
    internal_input:=jsonb_set(p_input,'{profile}','"atum.agent-sweep/1.1"'::jsonb,false);
    internal_input:=jsonb_set(internal_input,'{scan}',
      atum_private.agent_sweep_v2_legacy_scan(p_input->'scan',s.source_watermarks),false);
  elsif not atum_private.agent_sweep_settle_valid(p_input) then
    raise exception 'matrix_invalid' using detail='invalid';
  end if;
  result:=atum_private.agent_sweep_settle_legacy_0342(p_owner,p_agent,p_execution_home,internal_input);
  if not v_completed then
    select * into s from atum_private.agent_sweep_state where agent=p_agent for update;
    if v_profile='atum.agent-sweep/2' then
      v_deltas:=p_input->'scan'->'cursorDeltas';
      v_binding_deltas:=atum_private.agent_sweep_admitted_binding_deltas(o.sweep_admitted_sources,v_deltas);
      v_cursors:=atum_private.agent_sweep_cursor_patch(s.source_cursors,v_deltas);
      v_bindings:=atum_private.agent_sweep_binding_patch(s.source_cursor_bindings,v_binding_deltas);
      update atum_private.agent_sweep_state set source_cursors=v_cursors,source_cursor_bindings=v_bindings,
        source_watermarks=atum_private.agent_sweep_legacy_projection(v_cursors),updated_at=clock_timestamp()
        where agent=p_agent;
      update atum_private.cloud_occurrences set sweep_settlement_request_hash=v_hash where id=o.id;
    else
      -- A legacy executor cannot prove a new binding. It may advance a migrated cursor only while
      -- the stored binding still equals the platform's current authority; null removes that key.
      current_bindings:=atum_private.agent_sweep_legacy_bindings(p_owner,p_agent);
      v_cursors:=s.source_cursors; v_bindings:=s.source_cursor_bindings;
      for mapping in select * from (values
          ('google_mail','googleMail'),('google_calendar','googleCalendar'),('atum_chats','atumChats'),
          ('conversation','conversation'),('memory','memory')) x(source_id,legacy_key) loop
        source_id:=mapping.source_id; watermark:=s.source_watermarks->mapping.legacy_key;
        if watermark='null'::jsonb or not (current_bindings ? source_id)
          or not (v_bindings ? source_id) or v_bindings->source_id<>current_bindings->source_id then
          v_cursors:=v_cursors-source_id; v_bindings:=v_bindings-source_id;
        else v_cursors:=v_cursors||jsonb_build_object(source_id,watermark); end if;
      end loop;
      update atum_private.agent_sweep_state set source_cursors=v_cursors,
        source_cursor_bindings=v_bindings,updated_at=clock_timestamp() where agent=p_agent;
    end if;
  end if;
  return result;
end $$;

create function atum_private.agent_sweep_response_v2(
  p_result jsonb,p_kind text,p_index integer,p_due timestamptz,p_anchor timestamptz)
returns jsonb language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
begin
  return jsonb_set(atum_private.agent_sweep_response_v11(
    p_result,p_kind,p_index,p_due,p_anchor),'{profile}','"atum.agent-sweep/2"'::jsonb,false);
end $$;

create function atum_private.agent_sweep_release_valid_v2(p_input jsonb) returns boolean
language sql immutable set search_path=pg_catalog,pg_temp as $$
  select p_input is not null and p_input->>'profile'='atum.agent-sweep/2'
    and atum_private.agent_sweep_release_valid_v11(
      jsonb_set(p_input,'{profile}','"atum.agent-sweep/1.1"'::jsonb,false))
$$;

-- The /2 dispatch and release bodies are the reviewed /1.1 bodies with only their pinned profile
-- literal (and the release/settle helper name) changed. This preserves warm-up, funding, owner
-- activity, admission, queue and fairness semantics without a second scheduler implementation.
do $v2_bodies$
declare body text;
begin
  select prosrc into body from pg_proc where oid=to_regprocedure(
    'atum_private.agent_sweep_cloud_dispatch_v11(uuid,text,uuid,jsonb)');
  execute format('create function atum_private.agent_sweep_cloud_dispatch_v2('
    'p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb)'
    ' returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as %L',
    replace(body,'atum.agent-sweep/1.1','atum.agent-sweep/2'));

  select prosrc into body from pg_proc where oid=to_regprocedure(
    'atum_private.agent_sweep_native_dispatch_v11(uuid,uuid,jsonb,text,boolean)');
  execute format('create function atum_private.agent_sweep_native_dispatch_v2('
    'p_owner uuid,p_agent uuid,p_input jsonb,p_signer_key_id text,p_signature_valid boolean)'
    ' returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as %L',
    replace(body,'atum.agent-sweep/1.1','atum.agent-sweep/2'));

  select prosrc into body from pg_proc where oid=to_regprocedure(
    'atum_private.agent_sweep_release_v11(uuid,uuid,text,uuid,jsonb)');
  body:=replace(body,'agent_sweep_release_valid_v11','agent_sweep_release_valid_v2');
  execute format('create function atum_private.agent_sweep_release_v2('
    'p_owner uuid,p_agent uuid,p_execution_home text,p_lease_id uuid,p_input jsonb)'
    ' returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as %L',
    replace(body,'atum.agent-sweep/1.1','atum.agent-sweep/2'));

  select prosrc into body from pg_proc where oid=to_regprocedure(
    'atum_private.agent_sweep_cloud_release_v11(uuid,text,uuid,jsonb)');
  body:=replace(replace(body,'atum.agent-sweep/1.1','atum.agent-sweep/2'),
    'agent_sweep_release_v11','agent_sweep_release_v2');
  body:=replace(body,'agent_sweep_release_valid_v11','agent_sweep_release_valid_v2');
  execute format('create function atum_private.agent_sweep_cloud_release_v2('
    'p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb)'
    ' returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as %L',body);

  select prosrc into body from pg_proc where oid=to_regprocedure(
    'atum_private.agent_sweep_settle_v11(uuid,uuid,text,jsonb)');
  body:=replace(body,'atum.agent-sweep/1.1','atum.agent-sweep/2');
  body:=replace(body,
    'if p_input->>''profile''<>''atum.agent-sweep/2'' or not atum_private.agent_sweep_settle_valid(p_input)',
    'if p_input->>''profile''<>''atum.agent-sweep/2''');
  body:=replace(body,'agent_sweep_response_v11','agent_sweep_response_v2');
  execute format('create function atum_private.agent_sweep_settle_v2('
    'p_owner uuid,p_agent uuid,p_execution_home text,p_input jsonb)'
    ' returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as %L',body);
end
$v2_bodies$;

create function atum_private.agent_sweep_claim_v2(
  p_owner uuid,p_agent uuid,p_assistant uuid,p_executor uuid,p_execution_home text,
  p_lease_token uuid,p_lease_expires timestamptz,p_authority jsonb,p_input jsonb,p_queue boolean,
  p_admitted_sources jsonb,p_gate_revision bigint)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare converted jsonb; result jsonb; prior atum_private.cloud_occurrences; occurrence uuid;
  s atum_private.agent_sweep_state; p atum_private.agent_sweep_policy; v_hash text; v_due timestamptz;
begin
  if p_input is null or not atum_private.json_keys_exact(p_input,
      array['profile','operation','requestId','leaseToken','activity'])
    or p_input->>'profile'<>'atum.agent-sweep/2' or p_input->>'operation'<>'claim'
    or not atum_private.agent_source_admission_snapshot_valid(p_admitted_sources)
    or p_gate_revision is null or p_gate_revision not between 0 and 9007199254740991
  then raise exception 'matrix_invalid' using detail='invalid'; end if;
  converted:=jsonb_set(p_input,'{profile}','"atum.agent-sweep/1.1"'::jsonb,false);
  v_hash:=encode(extensions.digest(convert_to(
    jsonb_set(converted,'{profile}','"atum.agent-sweep/1"'::jsonb,false)::text,'utf8'),'sha256'),'hex');
  perform pg_advisory_xact_lock(hashtextextended('atum.agent-sweep-state:'||p_agent::text,316));
  select * into prior from atum_private.cloud_occurrences where agent=p_agent
    and sweep_claim_request=(p_input->>'requestId')::uuid for update;
  if found and prior.sweep_protocol_profile<>'atum.agent-sweep/2' then
    raise exception 'matrix_conflict' using errcode='PT409',detail='request_conflict'; end if;
  if prior.id is not null then
    if prior.sweep_claim_fingerprint<>v_hash then
      raise exception 'matrix_conflict' using errcode='PT409',detail='request_conflict'; end if;
    if prior.sweep_source_gate_revision is distinct from p_gate_revision then
      raise exception 'matrix_denied' using detail='stale_authority'; end if;
    select * into s from atum_private.agent_sweep_state where agent=p_agent;
    if prior.state not in ('claimed','dispatched') then
      return jsonb_build_object('profile','atum.agent-sweep/2','decision','defer','reason','not_due',
        'notBefore',floor(extract(epoch from s.next_due_at)*1000)::bigint); end if;
    select * into p from atum_private.agent_sweep_policy where singleton;
    v_due:=to_timestamp(prior.occurrence_at_ms/1000.0);
    result:=jsonb_build_object('profile','atum.agent-sweep/1.1','decision','claimed',
      'occurrenceId',prior.id,'occurrenceAt',prior.occurrence_at_ms,
      'effectiveDueAt',prior.occurrence_at_ms,
      'expiresAt',floor(extract(epoch from prior.expires_at)*1000)::bigint,
      'settingsRevision',prior.sweep_settings_revision,
      'ownerTimeZone',(select zone from atum_private.owner_time_zones where owner=p_owner),
      'policy',atum_private.agent_sweep_policy_json_v11(p,s.warmup_anchor_at,clock_timestamp()),
      'sourceWatermarks',s.source_watermarks,'occurrenceKind',prior.kind);
    if prior.kind='warmup_nudge' then
      result:=result||jsonb_build_object('warmupNudgeIndex',prior.sweep_warmup_index); end if;
    return atum_private.agent_sweep_claim_projection_v2(result,p_admitted_sources,p_owner,p_agent);
  end if;
  result:=atum_private.agent_sweep_claim_v11(p_owner,p_agent,p_assistant,p_executor,p_execution_home,
    p_lease_token,p_lease_expires,p_authority,converted,p_queue);
  if result->>'decision'='claimed' then
    occurrence:=(result->>'occurrenceId')::uuid;
    update atum_private.cloud_occurrences set sweep_protocol_profile='atum.agent-sweep/2',
      sweep_admitted_sources=p_admitted_sources,
      sweep_source_snapshot_revision=(p_admitted_sources->>'snapshotRevision')::bigint,
      sweep_source_snapshot_digest=p_admitted_sources->>'snapshotDigest',
      sweep_source_gate_revision=p_gate_revision
      where id=occurrence and owner=p_owner and agent=p_agent
        and sweep_protocol_profile in ('atum.agent-sweep/1.1','atum.agent-sweep/2');
    if not found then raise exception 'matrix_denied' using detail='stale_authority'; end if;
  end if;
  return atum_private.agent_sweep_claim_projection_v2(result,p_admitted_sources,p_owner,p_agent);
end $$;

create function atum_private.agent_sweep_snapshot_matches(
  p_owner uuid,p_agent uuid,p_occurrence uuid,p_admitted_sources jsonb,p_gate_revision bigint) returns boolean
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select atum_private.agent_source_admission_snapshot_valid(p_admitted_sources)
    and p_gate_revision between 0 and 9007199254740991
    and (atum_private.agent_source_gates_snapshot(p_owner,p_agent)->>'revision')::bigint=p_gate_revision
    and exists(
    select 1 from atum_private.cloud_occurrences o where o.id=p_occurrence and o.owner=p_owner
      and o.agent=p_agent and o.sweep_protocol_profile='atum.agent-sweep/2'
      and o.sweep_source_snapshot_revision=(p_admitted_sources->>'snapshotRevision')::bigint
      and o.sweep_source_snapshot_digest=p_admitted_sources->>'snapshotDigest'
      and o.sweep_source_gate_revision=p_gate_revision
      and o.sweep_admitted_sources=p_admitted_sources)
$$;

create function atum.cloud_controller_agent_sweep_v2(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb,p_admitted_sources jsonb,
  p_gate_revision bigint)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments; x atum.matrix_executors; l atum_private.matrix_executor_leases;
  a atum.assistants; placement atum_private.agent_home_placements; generation bigint;
  op text:=p_input->>'operation'; occurrence uuid; result jsonb;
  gate_snapshot jsonb;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object' or p_input->>'profile'<>'atum.agent-sweep/2'
    or op not in ('claim','dispatch','settle','release')
    or not atum_private.agent_source_admission_snapshot_valid(p_admitted_sources)
    or p_gate_revision is null or p_gate_revision not between 0 and 9007199254740991
  then raise exception 'matrix_invalid' using detail='invalid'; end if;
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest) then raise exception 'matrix_denied'; end if;
  select * into e from atum_private.cloud_enrollments where executor=p_executor and controller=p_controller
    and kind='cloud' and state='active' and trust='trusted';
  if not found or not atum_private.cloud_owner_serial(e.owner) then raise exception 'matrix_denied'; end if;
  gate_snapshot:=atum_private.agent_source_gates_snapshot(e.owner,e.agent);
  if (gate_snapshot->>'revision')::bigint<>p_gate_revision then
    raise exception 'matrix_denied' using detail='stale_authority'; end if;
  select * into x from atum.matrix_executors where id=e.executor and state='active' for share;
  select * into l from atum_private.matrix_executor_leases where agent=e.agent and executor=e.executor for share;
  if x.id is null or x.expires_at<=clock_timestamp() or l.expires_at<=clock_timestamp()
    or l.token::text is distinct from p_input->>'leaseToken' then
    raise exception 'matrix_denied' using detail='stale_lease'; end if;
  select * into placement from atum_private.agent_home_placements where owner_principal=e.owner and agent_principal=e.agent;
  if placement.home_id is not null and (placement.state<>'active' or placement.location_kind<>'cloud'
      or placement.active_move_id is not null) then
    return jsonb_build_object('profile','atum.agent-sweep/2','decision','defer','reason','home_unavailable',
      'notBefore',floor(extract(epoch from clock_timestamp()+interval '30 seconds')*1000)::bigint); end if;
  select * into a from atum.assistants where owner_principal=e.owner and principal=e.agent and status='active';
  if not found then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  if op='claim' then
    perform atum_private.agent_sweep_ensure_v11(e.owner,a.id);
    select g.generation into generation from atum_private.cloud_lease_generations g where g.agent=e.agent;
    return atum_private.agent_sweep_claim_v2(e.owner,e.agent,a.id,e.executor,'cloud',l.token,
      least(l.expires_at,x.expires_at),jsonb_build_object('kind','cloud','executorId',e.executor,
        'leaseGeneration',generation),p_input,true,p_admitted_sources,p_gate_revision);
  end if;
  if not atum_private.json_uuid(p_input->'occurrenceId') then raise exception 'matrix_invalid' using detail='invalid'; end if;
  occurrence:=(p_input->>'occurrenceId')::uuid;
  if op<>'release'
    and not atum_private.agent_sweep_snapshot_matches(
      e.owner,e.agent,occurrence,p_admitted_sources,p_gate_revision) then
    if op='dispatch' then
      perform atum_private.agent_sweep_cancel_claim_v11(occurrence,'stale_authority',clock_timestamp()+interval '30 seconds');
      return jsonb_build_object('profile','atum.agent-sweep/2','decision','defer','reason','stale_lease',
        'notBefore',floor(extract(epoch from clock_timestamp()+interval '30 seconds')*1000)::bigint);
    end if;
    raise exception 'matrix_denied' using detail='stale_authority';
  end if;
  if op='dispatch' then
    result:=atum_private.agent_sweep_cloud_dispatch_v2(p_controller,p_credential_digest,p_executor,p_input);
    if result->>'decision'='dispatched' then result:=result||jsonb_build_object(
      'sourceSnapshotRevision',(p_admitted_sources->>'snapshotRevision')::bigint,
      'sourceSnapshotDigest',p_admitted_sources->>'snapshotDigest'); end if;
    return result;
  end if;
  if op='release' then return atum_private.agent_sweep_cloud_release_v2(
    p_controller,p_credential_digest,p_executor,p_input); end if;
  return atum_private.agent_sweep_settle_v2(e.owner,e.agent,'cloud',p_input);
end $$;

create function atum.matrix_agent_sweep_executor_v2(
  p_owner uuid,p_assistant uuid,p_input jsonb,p_signer_key_id text,p_signature_valid boolean,
  p_admitted_sources jsonb,p_gate_revision bigint)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare s atum_private.agent_sweep_state; meta jsonb:=p_input->'meta'; req jsonb:=p_input->'request';
  admitted jsonb; replay text; v_replay jsonb; v_hash text; prior atum_private.agent_sweep_native_requests;
  v_device uuid; v_command uuid; result jsonb; op text; occurrence atum_private.cloud_occurrences;
  gate_snapshot jsonb;
begin
  if p_input is null or not atum_private.json_keys_exact(p_input,
      case when req->>'operation' in ('claim','release') then array['meta','home','request']
        else array['meta','fence','request'] end)
    or req->>'profile'<>'atum.agent-sweep/2'
    or not atum_private.agent_source_admission_snapshot_valid(p_admitted_sources)
    or p_gate_revision is null or p_gate_revision not between 0 and 9007199254740991
    or not atum_private.json_keys_exact(meta,array[
      'requestId','commandId','signer','signerKeyId','deviceServiceId','sequence','issuedAt','expiresAt','nonce','signature'])
    or meta->>'signer'<>'mac_executor' or meta->>'signerKeyId' is distinct from p_signer_key_id
    or not atum_private.json_uuid(meta->'deviceServiceId') or not atum_private.json_uuid(meta->'commandId')
    or not coalesce(p_signature_valid,false) then raise exception 'matrix_invalid' using detail='invalid'; end if;
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  s:=atum_private.agent_sweep_ensure_v11(p_owner,p_assistant); op:=req->>'operation';
  gate_snapshot:=atum_private.agent_source_gates_snapshot(p_owner,s.agent);
  if (gate_snapshot->>'revision')::bigint<>p_gate_revision then
    raise exception 'matrix_denied' using detail='stale_authority'; end if;
  if op not in ('claim','dispatch','settle','release') then raise exception 'matrix_invalid' using detail='invalid'; end if;
  if op in ('dispatch','settle') then
    if not atum_private.json_uuid(req->'occurrenceId') then raise exception 'matrix_invalid' using detail='invalid'; end if;
    select * into occurrence from atum_private.cloud_occurrences where id=(req->>'occurrenceId')::uuid
      and owner=p_owner and agent=s.agent;
    if occurrence.id is null then raise exception 'matrix_not_found'; end if;
    if not (op='settle' and occurrence.state='completed')
      and not atum_private.agent_sweep_snapshot_matches(
        p_owner,s.agent,occurrence.id,p_admitted_sources,p_gate_revision)
    then raise exception 'matrix_denied' using detail='stale_authority'; end if;
  end if;
  v_device:=(meta->>'deviceServiceId')::uuid; v_command:=(meta->>'commandId')::uuid;
  v_hash:=encode(extensions.digest(convert_to(p_input::text,'utf8'),'sha256'),'hex');
  select * into prior from atum_private.agent_sweep_native_requests
    where device_service_id=v_device and command_id=v_command;
  if found then
    if prior.request_hash<>v_hash then raise exception 'matrix_conflict' using errcode='PT409',detail='request_conflict'; end if;
    return prior.result;
  end if;
  v_replay:=jsonb_build_object('commandId',meta->>'commandId','sequence',(meta->>'sequence')::bigint,
    'issuedAt',(meta->>'issuedAt')::bigint,'expiresAt',(meta->>'expiresAt')::bigint,'nonce',meta->>'nonce');
  replay:=atum_private.agent_home_replay_admit(v_device,p_signer_key_id,v_replay);
  if replay<>'accepted' then raise exception 'matrix_denied' using detail='stale_authority'; end if;
  if op='claim' then
    admitted:=atum_private.agent_sweep_native_home_admit(
      p_owner,s.agent,meta,p_input->'home',p_signer_key_id,p_signature_valid);
    if admitted->>'outcome'<>'accepted' then
      result:=jsonb_build_object('profile','atum.agent-sweep/2','decision','defer','reason','stale_lease',
        'notBefore',floor(extract(epoch from clock_timestamp()+interval '30 seconds')*1000)::bigint);
    else
      result:=atum_private.agent_sweep_claim_v2(p_owner,s.agent,p_assistant,(admitted->>'executor')::uuid,'mac',
        (admitted->>'leaseId')::uuid,to_timestamp((admitted->>'leaseExpiresAt')::bigint/1000.0),
        p_input->'home',req,false,p_admitted_sources,p_gate_revision);
    end if;
  elsif op='dispatch' then
    result:=atum_private.agent_sweep_native_dispatch_v2(
      p_owner,s.agent,p_input,p_signer_key_id,p_signature_valid);
    if result->>'decision'='dispatched' then result:=result||jsonb_build_object(
      'sourceSnapshotRevision',(p_admitted_sources->>'snapshotRevision')::bigint,
      'sourceSnapshotDigest',p_admitted_sources->>'snapshotDigest'); end if;
  elsif op='release' then
    admitted:=atum_private.agent_sweep_native_home_admit(
      p_owner,s.agent,meta,p_input->'home',p_signer_key_id,p_signature_valid);
    if admitted->>'outcome'<>'accepted' then raise exception 'matrix_denied' using detail='stale_authority'; end if;
    result:=atum_private.agent_sweep_release_v2(p_owner,s.agent,'mac',
      (admitted->>'leaseId')::uuid,req);
  else
    admitted:=atum.agent_home_authority_admit(p_owner,s.agent,'work_admission',p_input->'fence',
      p_signer_key_id,p_signature_valid);
    if admitted->>'outcome'<>'accepted' then raise exception 'matrix_denied' using detail='stale_authority'; end if;
    result:=atum_private.agent_sweep_settle_v2(p_owner,s.agent,'mac',req);
  end if;
  insert into atum_private.agent_sweep_native_requests(device_service_id,command_id,request_hash,result)
    values(v_device,v_command,v_hash,result);
  return result;
end $$;

revoke all on function
  atum_private.agent_source_id_valid(text),
  atum_private.agent_source_json_bytes(jsonb),
  atum_private.agent_source_cursor_map_valid(jsonb),
  atum_private.agent_source_binding_valid(jsonb),
  atum_private.agent_source_binding_map_valid(jsonb),
  atum_private.agent_source_map_keys_match(jsonb,jsonb),
  atum_private.agent_source_tags_valid(jsonb),
  atum_private.agent_source_descriptor_valid(jsonb),
  atum_private.agent_source_admission_snapshot_valid(jsonb),
  atum_private.agent_source_gate_map_valid(jsonb),
  atum_private.agent_source_gate_default(),
  atum_private.agent_source_gate_bound_revision(bigint,bigint),
  atum_private.agent_source_gates_snapshot(uuid,uuid),
  atum_private.agent_sweep_cursor_patch(jsonb,jsonb),
  atum_private.agent_sweep_binding_patch(jsonb,jsonb),
  atum_private.agent_sweep_legacy_bindings(uuid,uuid),
  atum_private.agent_sweep_legacy_projection(jsonb),
  atum_private.agent_sweep_scan_v2_valid(jsonb,jsonb),
  atum_private.agent_sweep_v2_legacy_scan(jsonb,jsonb),
  atum_private.agent_sweep_settle_v2_valid(jsonb,jsonb,jsonb),
  atum_private.agent_sweep_settlement_fixture_valid(jsonb),
  atum_private.agent_sweep_claim_fixture_valid(jsonb),
  atum_private.agent_sweep_legacy_fixture_valid(jsonb),
  atum_private.agent_sweep_admitted_binding_deltas(jsonb,jsonb),
  atum_private.agent_sweep_claim_projection_v2(jsonb,jsonb,uuid,uuid),
  atum_private.agent_sweep_settle_legacy_0342(uuid,uuid,text,jsonb),
  atum_private.agent_sweep_response_v2(jsonb,text,integer,timestamptz,timestamptz),
  atum_private.agent_sweep_release_valid_v2(jsonb),
  atum_private.agent_sweep_cloud_dispatch_v2(uuid,text,uuid,jsonb),
  atum_private.agent_sweep_native_dispatch_v2(uuid,uuid,jsonb,text,boolean),
  atum_private.agent_sweep_release_v2(uuid,uuid,text,uuid,jsonb),
  atum_private.agent_sweep_cloud_release_v2(uuid,text,uuid,jsonb),
  atum_private.agent_sweep_settle_v2(uuid,uuid,text,jsonb),
  atum_private.agent_sweep_claim_v2(uuid,uuid,uuid,uuid,text,uuid,timestamptz,jsonb,jsonb,boolean,jsonb,bigint),
  atum_private.agent_sweep_snapshot_matches(uuid,uuid,uuid,jsonb,bigint)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

revoke all on function atum.agent_source_authority_snapshot(uuid,uuid),
  atum.agent_source_gates_read(uuid,uuid),atum.agent_source_gates_write(uuid,uuid,jsonb),
  atum.cloud_controller_agent_sweep_v2(uuid,text,uuid,jsonb,jsonb,bigint),
  atum.matrix_agent_sweep_executor_v2(uuid,uuid,jsonb,text,boolean,jsonb,bigint)
  from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.agent_source_authority_snapshot(uuid,uuid),
  atum.agent_source_gates_read(uuid,uuid),atum.agent_source_gates_write(uuid,uuid,jsonb),
  atum.cloud_controller_agent_sweep_v2(uuid,text,uuid,jsonb,jsonb,bigint),
  atum.matrix_agent_sweep_executor_v2(uuid,uuid,jsonb,text,boolean,jsonb,bigint)
  to service_role;

commit;
