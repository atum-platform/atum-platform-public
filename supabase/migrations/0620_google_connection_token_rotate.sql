-- M-T2 (REQ-WHOLE-SYSTEM-LEAN-PASS-01): atomically persist an RFC 6749 §6
-- rotated Google refresh token and guard terminal invalid_grant failures
-- against concurrent stale-credential races using exact ciphertext CAS.
begin;

create function atum.google_connection_token_rotate(
  p_owner uuid,
  p_revision bigint,
  p_expected_refresh_ciphertext text,
  p_refresh_ciphertext text,
  p_key_version integer
) returns boolean
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  if p_owner is null
    or p_revision is null or p_revision < 1
    or p_key_version is null or p_key_version < 1
    or p_expected_refresh_ciphertext is null
    or not coalesce(atum_private.google_ciphertext_valid(p_expected_refresh_ciphertext), false)
    or p_refresh_ciphertext is null
    or not coalesce(atum_private.google_ciphertext_valid(p_refresh_ciphertext), false)
    or not coalesce(atum_private.cloud_owner_serial(p_owner), false)
  then
    raise exception 'matrix_invalid';
  end if;

  update atum_private.google_connections
    set refresh_ciphertext = p_refresh_ciphertext,
        key_version = p_key_version,
        state = 'ready',
        reason = null,
        updated_at = clock_timestamp()
    where owner = p_owner
      and revision = p_revision
      and (
        state = 'ready'
        or (state = 'attention' and reason = 'provider_unavailable' and disconnect_operation is null)
      )
      and refresh_ciphertext = p_expected_refresh_ciphertext;

  return found;
end $$;

create function atum.google_connection_token_failed_if_current(
  p_owner uuid,
  p_revision bigint,
  p_expected_refresh_ciphertext text
) returns boolean
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  if p_owner is null
    or p_revision is null or p_revision < 1
    or p_expected_refresh_ciphertext is null
    or not coalesce(atum_private.google_ciphertext_valid(p_expected_refresh_ciphertext), false)
    or not coalesce(atum_private.cloud_owner_serial(p_owner), false)
  then
    raise exception 'matrix_invalid';
  end if;

  update atum_private.google_connections
    set state = 'attention',
        reason = 'provider_unavailable',
        updated_at = clock_timestamp()
    where owner = p_owner
      and revision = p_revision
      and state = 'ready'
      and refresh_ciphertext = p_expected_refresh_ciphertext;

  return found;
end $$;

revoke all on function atum.google_connection_token_rotate(uuid, bigint, text, text, integer),
  atum.google_connection_token_failed_if_current(uuid, bigint, text)
  from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;
grant execute on function atum.google_connection_token_rotate(uuid, bigint, text, text, integer),
  atum.google_connection_token_failed_if_current(uuid, bigint, text)
  to service_role;

commit;
