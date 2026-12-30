-- 0427: account-wide source authority. No remote source read is enabled by applying this file.
begin;
set local lock_timeout='10s';
do $$ begin
  if md5((select prosrc from pg_proc where oid=to_regprocedure(
    'atum.agent_source_gates_write(uuid,uuid,jsonb)'))) is distinct from '9943c1d0939cb25f6071edb13daa5658'
  then raise exception '0427 refused: reviewed production gate writer changed'; end if;
  if md5((select prosrc from pg_proc where oid='atum_private.device_service_json(atum_private.device_services)'::regprocedure))
    is distinct from 'c7afa6991ed3695bfc08c54253e138fe' then raise exception '0427 refused: device projection drift'; end if;
end $$;
alter table atum_private.agent_source_gates add column authority text not null default 'legacy'
  check(authority in ('legacy','account'));
create table atum_private.agent_source_gate_merges (
  owner uuid not null references atum.principals(id) on delete cascade,
  merge_id uuid not null,
  primary key(owner,merge_id)
);
create table atum_private.agent_source_remote_control (
  singleton boolean primary key default true check(singleton),
  enabled boolean not null default false,
  authority_active boolean not null default true,
  check(not enabled or authority_active)
);
insert into atum_private.agent_source_remote_control values(true,false,true);
alter table atum_private.agent_source_gate_merges enable row level security;
alter table atum_private.agent_source_remote_control enable row level security;
revoke all on atum_private.agent_source_gate_merges,atum_private.agent_source_remote_control
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

-- No credentials or client-supplied display names are stored. Empty device ID means
-- the old OpenID-only caller could not prove a Matrix device; never guess a Mac.
create table atum_private.agent_source_gate_narrowings (
  owner uuid not null references atum.principals(id) on delete cascade,
  device_id text not null check(device_id='' or device_id ~ '^[!-~]{1,255}$'),
  source text not null check(source in ('google','folders','messages','browser','location','team_spaces')),
  narrowed_at timestamptz not null,
  primary key(owner,device_id,source)
);
alter table atum_private.agent_source_gate_narrowings enable row level security;
revoke all on atum_private.agent_source_gate_narrowings
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

create function atum_private.agent_source_gates_write_0427(p_owner uuid,p_agent uuid,p_input jsonb,p_device text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare row atum_private.agent_source_gates; v_hash text; v_revision bigint; v_gates jsonb;
  v_profile text:=p_input->>'profile'; v_v2 boolean:=coalesce(v_profile='atum.agent-source-gates/2',false);
  v_merge uuid; v_next jsonb; v_authority text; v_upgrade boolean;
begin
  if p_input is null or not coalesce((
      (not v_v2 and v_profile='atum.agent-source-gates/1' and atum_private.json_keys_exact(p_input,
        array['profile','requestId','expectedRevision','gates'])) or
      (v_v2 and p_input->>'mode' in ('set','narrow') and (
        atum_private.json_keys_exact(p_input,array['profile','requestId','expectedRevision','gates','mode']) or
        (p_input->>'mode'='narrow' and atum_private.json_uuid(p_input->'mergeId') and
          atum_private.json_keys_exact(p_input,array['profile','requestId','expectedRevision','gates','mode','mergeId']))))),false)
    or not atum_private.json_uuid(p_input->'requestId')
    or atum_private.json_int(p_input->'expectedRevision',0,9007199254740991) is null
    or not atum_private.agent_source_gate_map_valid(p_input->'gates')
  then raise exception 'matrix_invalid' using detail='invalid'; end if;
  if p_device is not null and p_device !~ '^[!-~]{1,255}$' then raise exception 'matrix_invalid'; end if;
  if not coalesce((select authority_active from atum_private.agent_source_remote_control where singleton),false)
    then raise exception 'matrix_denied'; end if;
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  perform atum_private.agent_source_gates_snapshot(p_owner,p_agent);
  v_merge:=(p_input->>'mergeId')::uuid;
  v_hash:=encode(extensions.digest(convert_to(p_input::text,'utf8'),'sha256'),'hex');
  select * into row from atum_private.agent_source_gates where owner=p_owner for update;
  v_revision:=coalesce(row.revision,0); v_gates:=coalesce(row.gates,atum_private.agent_source_gate_default());
  if row.last_request=(p_input->>'requestId')::uuid and row.last_request_hash<>v_hash then
    raise exception 'matrix_conflict' using errcode='PT409',detail='request_conflict'; end if;
  -- A durable per-account/client receipt prevents repeated local opt-out seeding after a later explicit set.
  if row.last_request=(p_input->>'requestId')::uuid or (v_merge is not null and exists(
    select 1 from atum_private.agent_source_gate_merges where owner=p_owner and merge_id=v_merge)) then
    if v_v2 and p_device is not null then
      delete from atum_private.agent_source_gate_narrowings where owner=p_owner and device_id=p_device;
    end if;
    return jsonb_build_object('profile',v_profile,'revision',v_revision,'gates',v_gates);
  end if;
  if (p_input->>'expectedRevision')::bigint<>v_revision then
    return jsonb_build_object('profile',v_profile,'error','revision_conflict',
      'current',jsonb_build_object('profile',v_profile,'revision',v_revision,'gates',v_gates));
  end if;
  v_upgrade:=v_v2 and v_merge is not null and (row.authority='account' or
    (p_device is not null and exists(select 1 from atum_private.agent_source_gate_narrowings
      where owner=p_owner and device_id=p_device)));
  -- Settings wins after account takeover. An upgraded tracked device must not
  -- import its old local off map even when the row still has legacy authority.
  if coalesce(v_upgrade,false) then v_next:=v_gates;
  elsif v_v2 and p_input->>'mode'='set' then v_next:=p_input->'gates';
  else
    select jsonb_object_agg(key,value::boolean and (p_input->'gates'->>key)::boolean)
      into v_next from jsonb_each_text(v_gates);
  end if;
  if not v_v2 then
    insert into atum_private.agent_source_gate_narrowings(owner,device_id,source,narrowed_at)
      select p_owner,coalesce(p_device,''),key,clock_timestamp() from jsonb_each_text(v_gates)
      where value::boolean and not (v_next->>key)::boolean
      on conflict(owner,device_id,source) do update set narrowed_at=excluded.narrowed_at;
  elsif p_input->>'mode'='set' then
    -- Every explicit Settings set replaces the legacy explanation with the owner's choice.
    delete from atum_private.agent_source_gate_narrowings where owner=p_owner;
  elsif p_device is not null then
    delete from atum_private.agent_source_gate_narrowings where owner=p_owner and device_id=p_device;
  end if;
  v_authority:=case when v_v2 then 'account' else coalesce(row.authority,'legacy') end;
  -- Authority initialization is itself a revision change (including an all-on seed).
  v_revision:=v_revision+case when v_next<>v_gates or v_authority is distinct from row.authority then 1 else 0 end;
  insert into atum_private.agent_source_gates(owner,revision,gates,last_request,last_request_hash,authority)
    values(p_owner,v_revision,v_next,(p_input->>'requestId')::uuid,v_hash,v_authority)
    on conflict(owner) do update set revision=excluded.revision,gates=excluded.gates,
      last_request=excluded.last_request,last_request_hash=excluded.last_request_hash,
      authority=excluded.authority,updated_at=clock_timestamp();
  if v_merge is not null then insert into atum_private.agent_source_gate_merges values(p_owner,v_merge); end if;
  return jsonb_build_object('profile',v_profile,'revision',v_revision,'gates',v_next);
end $$;

-- Preserve the original v1/v2 write wire reply and signature. Device attribution
-- is a service-only argument supplied by Shell after Matrix-token introspection.
create or replace function atum.agent_source_gates_write(p_owner uuid,p_agent uuid,p_input jsonb) returns jsonb
language sql security definer set search_path=pg_catalog,pg_temp as $$
  select atum_private.agent_source_gates_write_0427(p_owner,p_agent,p_input,null)
$$;
create function atum.agent_source_gates_write_device(p_owner uuid,p_agent uuid,p_input jsonb,p_device text) returns jsonb
language sql security definer set search_path=pg_catalog,pg_temp as $$
  select atum_private.agent_source_gates_write_0427(p_owner,p_agent,p_input,p_device)
$$;

create function atum.agent_source_gates_read_v2(p_owner uuid,p_agent uuid) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare v_snapshot jsonb; v_devices jsonb;
begin
  v_snapshot:=atum_private.agent_source_gates_snapshot(p_owner,p_agent);
  select jsonb_object_agg(gate.key,coalesce((select jsonb_agg(jsonb_build_object(
    'deviceId',nullif(n.device_id,''),'deviceServiceId',d.device_service_id,'deviceName',d.display_name,
    'narrowedAt',floor(extract(epoch from n.narrowed_at)*1000)::bigint) order by n.device_id)
    from atum_private.agent_source_gate_narrowings n
    left join atum_private.device_services d on d.owner_principal=n.owner
      and d.matrix_device_id=n.device_id and d.state='active'
    where n.owner=p_owner and n.source=gate.key),'[]'::jsonb)) into v_devices
    from jsonb_each(v_snapshot->'gates') gate;
  return v_snapshot||jsonb_build_object('profile','atum.agent-source-gates/2',
    'authority',coalesce((select authority from atum_private.agent_source_gates where owner=p_owner),'legacy'),
    'narrowingDevices',v_devices);
end $$;
revoke all on function atum_private.agent_source_gates_write_0427(uuid,uuid,jsonb,text)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function atum.agent_source_gates_write_device(uuid,uuid,jsonb,text),
  atum.agent_source_gates_read_v2(uuid,uuid)
  from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.agent_source_gates_write_device(uuid,uuid,jsonb,text),
  atum.agent_source_gates_read_v2(uuid,uuid) to service_role;

-- Call in a fresh READ COMMITTED RPC before starting AND immediately before releasing a remote result.
-- At release supply the revision captured at start: any intervening change drops the result.
-- A missing RPC, timeout, malformed response, owner/agent mismatch or allowed != true means DROP.
create function atum.agent_source_gate_authority_read(p_owner uuid,p_agent uuid,p_gate text,
  p_expected_revision bigint default null) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog,pg_temp as $$
declare row atum_private.agent_source_gates; v_enabled boolean;
begin
  perform atum_private.agent_source_gates_snapshot(p_owner,p_agent);
  if p_gate is null or not (atum_private.agent_source_gate_default() ? p_gate)
    or p_expected_revision<0 then raise exception 'matrix_invalid'; end if;
  select * into row from atum_private.agent_source_gates where owner=p_owner;
  select enabled into v_enabled from atum_private.agent_source_remote_control where singleton;
  return jsonb_build_object('profile','atum.agent-source-authority/1','ownerPrincipal',p_owner,
    'agentPrincipal',p_agent,'gate',p_gate,'revision',coalesce(row.revision,0),
    'allowed',coalesce(v_enabled and row.authority='account' and (row.gates->>p_gate)::boolean
      and (p_expected_revision is null or p_expected_revision=row.revision),false));
end $$;
revoke all on function atum.agent_source_gate_authority_read(uuid,uuid,text,bigint)
  from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.agent_source_gate_authority_read(uuid,uuid,text,bigint) to service_role;
-- X1 transport and R1 advisory fleet facts extend the existing registry, not gate authority.
alter table atum_private.device_services
  add column fleet_controller uuid references atum_private.cloud_controllers(id) on delete set null,
  add column fleet_executor uuid references atum.matrix_executors(id) on delete set null,
  add column fleet_connection uuid,
  add column fleet_started_at bigint,
  add column fleet_observed_at bigint,
  add column fleet_connected boolean,
  add column fleet_sources jsonb;

create function atum_private.source_controller_enrollment(p_controller uuid,p_digest text,p_executor uuid)
returns atum_private.cloud_enrollments language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments;
begin
  if not atum_private.cloud_controller_current(p_controller,p_digest) then raise exception 'matrix_denied'; end if;
  select * into e from atum_private.cloud_enrollments where controller=p_controller and executor=p_executor;
  if not found or e.kind<>'cloud' or e.state<>'active' or e.trust<>'trusted'
    then raise exception 'matrix_denied'; end if;
  if not atum_private.cloud_owner_serial(e.owner) then raise exception 'matrix_denied'; end if;
  select * into e from atum_private.cloud_enrollments where controller=p_controller and executor=p_executor
    and kind='cloud' and state='active' and trust='trusted' for share;
  if not found or not atum_private.cloud_controller_current(p_controller,p_digest) then raise exception 'matrix_denied'; end if;
  return e;
end $$;

create function atum.cloud_controller_source_key(p_controller uuid,p_credential_digest text,p_executor uuid,p_kid text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  perform atum_private.source_controller_enrollment(p_controller,p_credential_digest,p_executor);
  return (select jsonb_build_object('kid',key_id,'publicKey',atum_private.b64u(public_key))
    from atum_private.cloud_controller_signing_keys where controller=p_controller and key_id=p_kid and state='active');
end $$;

-- Shell proves the Ed25519 signature with the controller's current registered key.
-- Re-derive owner/agent from enrollment here and recheck current turn/lease/device at START and RELEASE.
create function atum.cloud_controller_source_authority(p_controller uuid,p_credential_digest text,p_executor uuid,
  p_kid text,p_grant jsonb,p_gate text,p_expected_revision bigint) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments; d atum_private.device_services;
  v_now bigint:=floor(extract(epoch from clock_timestamp())*1000)::bigint;
begin
  e:=atum_private.source_controller_enrollment(p_controller,p_credential_digest,p_executor);
  if not exists(select 1 from atum_private.cloud_controller_signing_keys where controller=p_controller
      and key_id=p_kid and state='active') or p_grant->>'agentPrincipal' is distinct from e.agent::text
    or coalesce(p_grant->>'issuedAt','') !~ '^[0-9]+$' or coalesce(p_grant->>'expiresAt','') !~ '^[0-9]+$'
    or (p_grant->>'issuedAt')::bigint>v_now+5000 or (p_grant->>'expiresAt')::bigint<=v_now
    or (p_grant->>'expiresAt')::bigint-(p_grant->>'issuedAt')::bigint not between 1 and 1800000
    or not coalesce(p_grant->'scopes' ? 'files',false)
  then raise exception 'matrix_denied'; end if;
  select * into d from atum_private.device_services where device_service_id=(p_grant->>'targetDeviceServiceId')::uuid
    and owner_principal=e.owner and state='active' and 'files'=any(scopes)
    and enrollment_epoch=(p_grant->>'enrollmentEpoch')::integer
    and fleet_controller=p_controller and fleet_connection=(p_grant->>'connectionId')::uuid and fleet_connected
    and fleet_observed_at>v_now-90000;
  if not found then raise exception 'matrix_denied'; end if;
  if not exists(select 1 from atum_private.matrix_executor_leases l
      join atum_private.cloud_lease_generations g on g.agent=l.agent
      where l.owner=e.owner and l.agent=e.agent and l.executor=p_executor and l.expires_at>clock_timestamp()
        and g.generation=(p_grant->'writerEpoch'->>'leaseGeneration')::bigint
        and atum_private.b64u(extensions.digest(l.token::text,'sha256'))=p_grant->'writerEpoch'->>'leaseTokenHash')
    then raise exception 'matrix_denied'; end if;
  if p_grant ? 'occurrenceId' then
    if not exists(select 1 from atum_private.cloud_occurrences where id=(p_grant->>'occurrenceId')::uuid
      and owner=e.owner and agent=e.agent and executor=p_executor and state='dispatched' and expires_at>clock_timestamp())
      then raise exception 'matrix_denied'; end if;
  elsif not exists(select 1 from atum.matrix_invocations where fence=(p_grant->>'invocationId')::uuid
      and owner=e.owner and agent=e.agent and executor=p_executor and state='dispatched' and expires_at>clock_timestamp())
    then raise exception 'matrix_denied';
  end if;
  return atum.agent_source_gate_authority_read(e.owner,e.agent,p_gate,p_expected_revision);
end $$;

create function atum.cloud_controller_device_fleet(p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments; d atum_private.device_services;
  op text:=p_input->>'operation'; started bigint; observed bigint;
  v_now bigint:=floor(extract(epoch from clock_timestamp())*1000)::bigint; v_sources jsonb;
begin
  e:=atum_private.source_controller_enrollment(p_controller,p_credential_digest,p_executor);
  if not coalesce((select authority_active from atum_private.agent_source_remote_control where singleton),false)
    then raise exception 'matrix_denied'; end if;
  if not coalesce(atum_private.json_keys_exact(p_input,array[
      'operation','deviceServiceId','connectionId','connectionStartedAt','presence']) or
    atum_private.json_keys_exact(p_input,array[
      'operation','deviceServiceId','connectionId','connectionStartedAt','presence','sourceProtocol','sources']),false)
    or op is null or op not in ('connect','refresh','close')
    or not atum_private.json_uuid(p_input->'deviceServiceId') or not atum_private.json_uuid(p_input->'connectionId')
    or atum_private.json_int(p_input->'connectionStartedAt',0,9007199254740991) is null
    or not coalesce(atum_private.json_keys_exact(p_input->'presence',array['connected','lastSeenAt']),false)
    or coalesce(jsonb_typeof(p_input->'presence'->'connected'),'')<>'boolean'
    or atum_private.json_int(p_input->'presence'->'lastSeenAt',0,9007199254740991) is null
    then raise exception 'matrix_invalid'; end if;
  started:=(p_input->>'connectionStartedAt')::bigint;
  observed:=(p_input->'presence'->>'lastSeenAt')::bigint;
  if started>observed or observed>v_now+5000 or observed<v_now-90000
    or (p_input->'presence'->>'connected')::boolean is distinct from (op<>'close') then raise exception 'matrix_invalid'; end if;
  if p_input ? 'sources' then
    if p_input->'sourceProtocol'<>'1'::jsonb or not coalesce(atum_private.json_keys_exact(p_input->'sources',
        array['messages','browser','location','folders']),false)
      or exists(select 1 from jsonb_each(p_input->'sources') where jsonb_typeof(value)<>'string'
        or value#>>'{}' not in ('ready','needs_permission','off')) then raise exception 'matrix_invalid'; end if;
    v_sources:=p_input->'sources';
  end if;
  select * into d from atum_private.device_services where device_service_id=(p_input->>'deviceServiceId')::uuid
    and owner_principal=e.owner and state='active' for update;
  if not found then raise exception 'matrix_denied'; end if;
  if op='connect' and d.fleet_connection is distinct from (p_input->>'connectionId')::uuid then
    if started<=coalesce(d.fleet_started_at,-1) or observed<coalesce(d.fleet_observed_at,-1) then return '{"accepted":false}'::jsonb; end if;
  elsif d.fleet_controller is distinct from p_controller or d.fleet_connection is distinct from (p_input->>'connectionId')::uuid
    or d.fleet_started_at is distinct from started or not coalesce(d.fleet_connected,false)
    or observed<=d.fleet_observed_at then return '{"accepted":false}'::jsonb;
  end if;
  update atum_private.device_services set fleet_controller=p_controller,fleet_executor=p_executor,
    fleet_connection=(p_input->>'connectionId')::uuid,fleet_started_at=started,fleet_observed_at=observed,
    fleet_connected=op<>'close',fleet_sources=case when op='close' then null else v_sources end
    where device_service_id=d.device_service_id;
  return '{"accepted":true}'::jsonb;
end $$;

-- Keep the existing public record fields byte-compatible; fleet fields are optional and advisory.
create or replace function atum_private.device_service_json(d atum_private.device_services) returns jsonb
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object('deviceServiceId',d.device_service_id,'displayName',d.display_name,'platform',d.platform,
    'identityKeyId',d.identity_key_id,'approvalKeyId',d.approval_key_id,
    'matrix',jsonb_build_object('deviceId',d.matrix_device_id,'fingerprint',d.matrix_fingerprint),
    'enrollmentEpoch',d.enrollment_epoch,'scopes',to_jsonb(d.scopes),'pinnedControllerKeys',to_jsonb(d.pinned_controller_keys),
    'state',d.state,'revokeSeq',d.revoke_seq,'createdAt',floor(extract(epoch from d.created_at)*1000),
    'rotatedAt',case when d.rotated_at is null then null else floor(extract(epoch from d.rotated_at)*1000) end,
    'revokedAt',case when d.revoked_at is null then null else floor(extract(epoch from d.revoked_at)*1000) end)
    || case when d.fleet_observed_at is null then '{}'::jsonb else
      jsonb_build_object('presence',jsonb_build_object('connected',d.state='active' and d.fleet_connected
        and d.fleet_observed_at>floor(extract(epoch from clock_timestamp())*1000)::bigint-90000
        and exists(select 1 from atum_private.cloud_enrollments e join atum_private.cloud_controllers c on c.id=e.controller
          where e.executor=d.fleet_executor and e.controller=d.fleet_controller and e.owner=d.owner_principal
            and e.state='active' and e.trust='trusted' and c.active and c.retired_at is null),
        'lastSeenAt',least(d.fleet_observed_at,floor(extract(epoch from clock_timestamp())*1000)::bigint)))
      || case when d.fleet_sources is null then '{}'::jsonb else
        jsonb_build_object('sourceProtocol',1,'sources',d.fleet_sources) end end
$$;
revoke all on function atum_private.source_controller_enrollment(uuid,text,uuid)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function atum.cloud_controller_source_key(uuid,text,uuid,text),
  atum.cloud_controller_source_authority(uuid,text,uuid,text,jsonb,text,bigint),
  atum.cloud_controller_device_fleet(uuid,text,uuid,jsonb)
  from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.cloud_controller_source_key(uuid,text,uuid,text),
  atum.cloud_controller_source_authority(uuid,text,uuid,text,jsonb,text,bigint),
  atum.cloud_controller_device_fleet(uuid,text,uuid,jsonb) to service_role;

commit;
