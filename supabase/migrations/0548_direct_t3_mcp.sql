-- Direct Mac Connect MCP credentials. Shell holds the envelope key and supplies only ciphertext to SQL.
begin;
set local lock_timeout = '5s';

create table atum_private.device_service_work_t3_mcp (
  device_service_id uuid primary key references atum_private.device_services(device_service_id) on delete cascade,
  connect_url text not null check (connect_url ~ '^https://[^/@?#[:space:]]+(/[^?#[:space:]]*)?/mcp$'),
  sealed_credential text not null check (length(sealed_credential) <= 10966 and sealed_credential ~ '^v1[.][A-Za-z0-9_-]{16}[.][A-Za-z0-9_-]{22}[.][A-Za-z0-9_-]{2}[A-Za-z0-9_-]*$'),
  key_version integer not null check (key_version > 0),
  expires_at_ms bigint not null check (expires_at_ms between 1 and 9007199254740991)
);
alter table atum_private.device_service_work_t3_mcp enable row level security;
revoke all on atum_private.device_service_work_t3_mcp from public, anon, authenticated, ledger_service, atum_drive_ingress, service_role;

-- Lock each device before mutating its credential, serializing these writes with device revocation.
create function atum_private.work_t3_mcp_lock_device(p_owner uuid, p_device_service uuid) returns text
language plpgsql security invoker set search_path = pg_catalog, pg_temp as $$
declare device_state text;
begin
  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active' for share;
  if not found then raise exception 'matrix_denied'; end if;

  select state into device_state from atum_private.device_services
  where device_service_id = p_device_service and owner_principal = p_owner for update;
  if not found then raise exception 'matrix_not_found'; end if;
  return device_state;
end $$;
revoke all on function atum_private.work_t3_mcp_lock_device(uuid, uuid)
  from public, anon, authenticated, ledger_service, atum_drive_ingress, service_role;

create function atum.device_service_work_t3_mcp_set(
  p_owner uuid, p_device_service uuid, p_connect_url text, p_sealed text, p_key_version integer, p_expires_at_ms bigint
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  if p_expires_at_ms is null or p_expires_at_ms <= floor(extract(epoch from clock_timestamp()) * 1000) then
    raise exception 'matrix_invalid' using detail = 'invalid';
  end if;
  if atum_private.work_t3_mcp_lock_device(p_owner, p_device_service) <> 'active' then
    raise exception 'matrix_denied' using detail = 'revoked';
  end if;

  insert into atum_private.device_service_work_t3_mcp (device_service_id, connect_url, sealed_credential, key_version, expires_at_ms)
  values (p_device_service, p_connect_url, p_sealed, p_key_version, p_expires_at_ms)
  on conflict (device_service_id) do update set
    connect_url = excluded.connect_url, sealed_credential = excluded.sealed_credential,
    key_version = excluded.key_version, expires_at_ms = excluded.expires_at_ms;
  return jsonb_build_object('deviceServiceId', p_device_service, 'expiresAt', p_expires_at_ms);
end $$;

create function atum.device_service_work_t3_mcp_clear(p_owner uuid, p_device_service uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  if atum_private.work_t3_mcp_lock_device(p_owner, p_device_service) = 'active' then
    delete from atum_private.device_service_work_t3_mcp where device_service_id = p_device_service;
  end if;
  return jsonb_build_object('deviceServiceId', p_device_service);
end $$;

create function atum_private.work_t3_mcp_device_revoked() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  delete from atum_private.device_service_work_t3_mcp where device_service_id = new.device_service_id;
  return null;
end $$;
revoke all on function atum_private.work_t3_mcp_device_revoked()
  from public, anon, authenticated, ledger_service, atum_drive_ingress, service_role;
create trigger work_t3_mcp_device_revoked after update of state on atum_private.device_services
  for each row when (new.state = 'revoked' and old.state is distinct from new.state)
  execute function atum_private.work_t3_mcp_device_revoked();

create function atum.agent_runtime_t3_mcp_servers(p_credential text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare binding jsonb;
begin
  binding := atum.agent_runtime_credential_check(p_credential);
  if binding->>'audience' is distinct from 'owner' then raise exception 'runtime_ineligible'; end if;
  if binding->>'desired' is distinct from 'running' or binding->>'state' is distinct from 'active' then
    raise exception 'runtime_stale';
  end if;

  return jsonb_build_object('owner', binding->>'owner', 'servers', coalesce((
    select jsonb_agg(jsonb_build_object(
      'deviceServiceId', s.device_service_id, 'url', s.connect_url, 'expiresAt', s.expires_at_ms,
      'sealedCredential', s.sealed_credential, 'keyVersion', s.key_version
    ) order by s.device_service_id)
    from (
      select m.*
      from atum_private.device_services d
      join atum_private.device_service_work_t3_mcp m using (device_service_id)
      where d.owner_principal = (binding->>'owner')::uuid and d.state = 'active'
        and m.expires_at_ms > floor(extract(epoch from statement_timestamp()) * 1000)
      order by d.device_service_id
      limit 16
    ) s
  ), '[]'::jsonb));
end $$;

revoke all on function atum.device_service_work_t3_mcp_set(uuid, uuid, text, text, integer, bigint),
  atum.device_service_work_t3_mcp_clear(uuid, uuid), atum.agent_runtime_t3_mcp_servers(text)
  from public, anon, authenticated, ledger_service, atum_drive_ingress;
grant execute on function atum.device_service_work_t3_mcp_set(uuid, uuid, text, text, integer, bigint),
  atum.device_service_work_t3_mcp_clear(uuid, uuid), atum.agent_runtime_t3_mcp_servers(text) to service_role;

drop function atum.agent_runtime_native_work_enrollments(text);
drop function atum.host_native_t3_session_put(text, jsonb), atum.host_native_t3_session_take(text);
drop table atum_private.host_native_t3_sessions;

commit;
