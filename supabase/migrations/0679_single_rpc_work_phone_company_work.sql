-- Platform 10x Hot-Path Speedup Batch 5C (0679):
-- Additive single-transaction Postgres RPCs collapsing serial multi-RPC waterfalls on:
--   1. GET    /api/matrix/v1/work/phone/{phoneId}/hosts     -> atum.work_phone_hosts_admitted(...)       (4 -> 1 RPC)
--   2. POST   /api/matrix/v1/work/phone/{phoneId}/assertion -> atum.work_phone_mint_admitted(...)        (4 -> 1 RPC)
--   3. DELETE /api/matrix/v1/work/phone/registration/{id}   -> atum.work_phone_revoke_admitted(...)      (4 -> 1 RPC)
--   4. /api/matrix/v1/companies/{companyId}/work{,/settings,/host,/host/abandon,/host/erase,/actions}
--                                                           -> atum.company_work_admitted(...)           (4 -> 1 RPC)
--   5. POST   /api/matrix/v1/companies/{companyId}/work/{assertion,tickets}
--                                                           -> atum.company_work_client_identity_admitted(...) (6 -> 2 RPCs)
--   6. GET    /api/matrix/v1/company-capabilities (Atum-Company-Work: 1)
--                                                           -> atum.company_work_capabilities_list(uuid) (2 + N -> 1 RPC)
--
-- Zero-downtime additive migration: never drops, renames, or alters any existing RPC or table.
-- Standing rule 1 (client-trust invariant): every new RPC is SECURITY DEFINER with pinned
-- search_path = pg_catalog, pg_temp and EXECUTE granted exclusively to service_role.
-- Rate-limit durability: every downstream domain read/write after check_rate_limit runs inside a
-- PL/pgSQL subtransaction (begin ... exception) so downstream refusals or errors roll back only
-- the inner call. OTHERS excludes query_canceled and assert_failure, so handle those
-- explicitly after admission too. A transaction abort or lost connection still rolls back.
begin;
set local lock_timeout = '5s';

-- ── 0. Guards ────────────────────────────────────────────────────────────────────────────────
do $guard$
begin
  if to_regprocedure('atum.matrix_resolve_principal(text,text)') is null
    or to_regprocedure('atum_private.roster_audience(uuid)') is null
    or to_regprocedure('atum.check_rate_limit(text,integer,integer)') is null
    or to_regprocedure('atum.company_workspace_command(uuid,text,uuid,jsonb)') is null
    or to_regprocedure('atum.work_phone_registration(uuid,uuid)') is null
    or to_regprocedure('atum.work_phone_device_identity(uuid,uuid)') is null
    or to_regprocedure('atum.work_phone_revoke(uuid,uuid)') is null
    or to_regprocedure('atum.work_phone_hosts(uuid,uuid)') is null
    or to_regprocedure('atum.work_phone_mint_check(uuid,uuid,uuid,text)') is null
    or to_regprocedure('atum.company_work_read(uuid,uuid)') is null
    or to_regprocedure('atum.company_work_configure(uuid,uuid,boolean)') is null
    or to_regprocedure('atum.company_work_set_authority(uuid,uuid,text)') is null
    or to_regprocedure('atum.company_work_host_release(uuid,uuid)') is null
    or to_regprocedure('atum.company_work_host_abandon(uuid,uuid,uuid)') is null
    or to_regprocedure('atum.company_work_host_erase_request(uuid,uuid,uuid)') is null
    or to_regprocedure('atum.company_work_directory(uuid,uuid,text)') is null then
    raise exception '0679 requires 0023, 0132, 0166, 0271, 0277, 0641 and 0646';
  end if;
end $guard$;

-- ── 1. Work Phone admitted single-RPC wrappers (4 -> 1 RPC) ──────────────────────────────────

create or replace function atum.work_phone_hosts_admitted(
  p_issuer text,
  p_subject text,
  p_target_audience text,
  p_phone_id uuid,
  p_limit integer default 600,
  p_window_seconds integer default 3600,
  p_execute boolean default true
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_identity jsonb;
  v_owner uuid;
  v_audience text;
  v_allowed boolean;
  v_retry_after integer;
  v_result jsonb;
  v_detail text;
begin
  if p_target_audience is null or p_target_audience not in ('internal', 'public')
    or p_limit is null or p_limit not between 1 and 10000
    or p_window_seconds is null or p_window_seconds not between 1 and 86400
    or p_execute is null then
    raise exception 'matrix_invalid' using detail = 'invalid';
  end if;

  begin
    v_identity := atum.matrix_resolve_principal(p_issuer, p_subject);
  exception when others then
    if sqlerrm = 'matrix_denied' then
      return jsonb_build_object('status', 'capability_off');
    end if;
    raise;
  end;
  v_owner := (v_identity->>'principal')::uuid;

  v_audience := atum_private.roster_audience(v_owner);
  if (v_audience = 'internal' or (v_audience = 'public' and p_target_audience = 'public')) is not true then
    return jsonb_build_object('status', 'capability_off');
  end if;

  select r.allowed, r.retry_after_seconds
    into v_allowed, v_retry_after
  from atum.check_rate_limit('work-phone:' || v_owner::text || ':hosts', p_limit, p_window_seconds) r;
  if v_allowed is distinct from true then
    return jsonb_build_object(
      'status', 'rate_limited',
      'retryAfterSeconds', greatest(1, coalesce(v_retry_after, p_window_seconds))
    );
  end if;

  -- Malformed phoneId or non-empty body still consumes and commits the hosts bucket.
  if p_phone_id is null then
    return jsonb_build_object('status', 'refusal', 'error', 'phone_unknown');
  end if;
  if p_execute is not true then
    return jsonb_build_object('status', 'refusal', 'error', 'bad_signature');
  end if;

  begin
    v_result := atum.work_phone_hosts(v_owner, p_phone_id);
  exception when query_canceled or assert_failure then
    return jsonb_build_object('status', 'unavailable');
  when others then
    get stacked diagnostics v_detail = pg_exception_detail;
    if sqlerrm = 'matrix_not_found' then
      return jsonb_build_object('status', 'refusal', 'error', 'phone_unknown');
    elsif sqlerrm = 'matrix_denied' then
      if v_detail in ('capability_off', 'phone_revoked', 'host_revoked', 'host_restricted', 'not_paired', 'phone_unknown') then
        return jsonb_build_object('status', 'refusal', 'error', v_detail);
      end if;
      return jsonb_build_object('status', 'refusal', 'error', 'capability_off');
    elsif sqlerrm = 'matrix_invalid' then
      return jsonb_build_object('status', 'refusal', 'error', 'bad_signature');
    end if;
    return jsonb_build_object('status', 'unavailable');
  end;

  return jsonb_build_object(
    'status', 'ok',
    'ownerPrincipal', v_owner,
    'result', v_result
  );
end $$;

create or replace function atum.work_phone_mint_admitted(
  p_issuer text,
  p_subject text,
  p_target_audience text,
  p_phone_id uuid,
  p_device_service uuid,
  p_purpose text,
  p_limit integer default 360,
  p_window_seconds integer default 3600,
  p_execute boolean default true
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_identity jsonb;
  v_owner uuid;
  v_audience text;
  v_allowed boolean;
  v_retry_after integer;
  v_result jsonb;
  v_detail text;
begin
  if p_target_audience is null or p_target_audience not in ('internal', 'public')
    or p_limit is null or p_limit not between 1 and 10000
    or p_window_seconds is null or p_window_seconds not between 1 and 86400
    or p_execute is null then
    raise exception 'matrix_invalid' using detail = 'invalid';
  end if;

  begin
    v_identity := atum.matrix_resolve_principal(p_issuer, p_subject);
  exception when others then
    if sqlerrm = 'matrix_denied' then
      return jsonb_build_object('status', 'capability_off');
    end if;
    raise;
  end;
  v_owner := (v_identity->>'principal')::uuid;

  v_audience := atum_private.roster_audience(v_owner);
  if (v_audience = 'internal' or (v_audience = 'public' and p_target_audience = 'public')) is not true then
    return jsonb_build_object('status', 'capability_off');
  end if;

  select r.allowed, r.retry_after_seconds
    into v_allowed, v_retry_after
  from atum.check_rate_limit('work-phone:' || v_owner::text || ':mint', p_limit, p_window_seconds) r;
  if v_allowed is distinct from true then
    return jsonb_build_object(
      'status', 'rate_limited',
      'retryAfterSeconds', greatest(1, coalesce(v_retry_after, p_window_seconds))
    );
  end if;

  -- Malformed phoneId, body, or iat skew still consumes and commits the mint bucket.
  if p_phone_id is null then
    return jsonb_build_object('status', 'refusal', 'error', 'phone_unknown');
  end if;
  if p_execute is not true or p_device_service is null or p_purpose is null then
    return jsonb_build_object('status', 'refusal', 'error', 'bad_signature');
  end if;

  begin
    v_result := atum.work_phone_mint_check(v_owner, p_phone_id, p_device_service, p_purpose);
  exception when query_canceled or assert_failure then
    return jsonb_build_object('status', 'unavailable');
  when others then
    get stacked diagnostics v_detail = pg_exception_detail;
    if sqlerrm = 'matrix_not_found' then
      return jsonb_build_object('status', 'refusal', 'error', 'phone_unknown');
    elsif sqlerrm = 'matrix_denied' then
      if v_detail in ('capability_off', 'phone_revoked', 'host_revoked', 'host_restricted', 'not_paired', 'phone_unknown') then
        return jsonb_build_object('status', 'refusal', 'error', v_detail);
      end if;
      return jsonb_build_object('status', 'refusal', 'error', 'capability_off');
    elsif sqlerrm = 'matrix_invalid' then
      return jsonb_build_object('status', 'refusal', 'error', 'bad_signature');
    end if;
    return jsonb_build_object('status', 'unavailable');
  end;

  return jsonb_build_object(
    'status', 'ok',
    'ownerPrincipal', v_owner,
    'result', v_result
  );
end $$;

create or replace function atum.work_phone_revoke_admitted(
  p_issuer text,
  p_subject text,
  p_target_audience text,
  p_phone_id uuid,
  p_limit integer default 30,
  p_window_seconds integer default 3600,
  p_execute boolean default true
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_identity jsonb;
  v_owner uuid;
  v_audience text;
  v_allowed boolean;
  v_retry_after integer;
  v_result jsonb;
  v_detail text;
begin
  if p_target_audience is null or p_target_audience not in ('internal', 'public')
    or p_limit is null or p_limit not between 1 and 10000
    or p_window_seconds is null or p_window_seconds not between 1 and 86400
    or p_execute is null then
    raise exception 'matrix_invalid' using detail = 'invalid';
  end if;

  begin
    v_identity := atum.matrix_resolve_principal(p_issuer, p_subject);
  exception when others then
    if sqlerrm = 'matrix_denied' then
      return jsonb_build_object('status', 'capability_off');
    end if;
    raise;
  end;
  v_owner := (v_identity->>'principal')::uuid;

  v_audience := atum_private.roster_audience(v_owner);
  if (v_audience = 'internal' or (v_audience = 'public' and p_target_audience = 'public')) is not true then
    return jsonb_build_object('status', 'capability_off');
  end if;

  select r.allowed, r.retry_after_seconds
    into v_allowed, v_retry_after
  from atum.check_rate_limit('work-phone:' || v_owner::text || ':reg', p_limit, p_window_seconds) r;
  if v_allowed is distinct from true then
    return jsonb_build_object(
      'status', 'rate_limited',
      'retryAfterSeconds', greatest(1, coalesce(v_retry_after, p_window_seconds))
    );
  end if;

  if p_phone_id is null then
    return jsonb_build_object('status', 'refusal', 'error', 'phone_unknown');
  end if;
  if p_execute is not true then
    return jsonb_build_object('status', 'refusal', 'error', 'bad_signature');
  end if;

  begin
    v_result := atum.work_phone_revoke(v_owner, p_phone_id);
  exception when query_canceled or assert_failure then
    return jsonb_build_object('status', 'unavailable');
  when others then
    get stacked diagnostics v_detail = pg_exception_detail;
    if sqlerrm = 'matrix_not_found' then
      return jsonb_build_object('status', 'refusal', 'error', 'phone_unknown');
    elsif sqlerrm = 'matrix_denied' then
      if v_detail in ('capability_off', 'phone_revoked', 'host_revoked', 'host_restricted', 'not_paired', 'phone_unknown') then
        return jsonb_build_object('status', 'refusal', 'error', v_detail);
      end if;
      return jsonb_build_object('status', 'refusal', 'error', 'capability_off');
    elsif sqlerrm = 'matrix_invalid' then
      return jsonb_build_object('status', 'refusal', 'error', 'bad_signature');
    end if;
    return jsonb_build_object('status', 'unavailable');
  end;

  return jsonb_build_object(
    'status', 'ok',
    'ownerPrincipal', v_owner,
    'result', v_result
  );
end $$;

-- ── 2. Company Work admitted single-RPC wrappers (4 -> 1 & 6 -> 2 RPCs) ──────────────────────

create or replace function atum.company_work_admitted(
  p_issuer text,
  p_subject text,
  p_target_audience text,
  p_company uuid,
  p_action text,
  p_params jsonb default '{}'::jsonb,
  p_limit integer default null,
  p_window_seconds integer default 3600,
  p_execute boolean default true
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  c_uuid constant text := '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$';
  v_identity jsonb;
  v_actor uuid;
  v_audience text;
  v_limit_kind text;
  v_limit integer;
  v_allowed boolean;
  v_retry_after integer;
  v_result jsonb;
begin
  if p_target_audience is null or p_target_audience not in ('internal', 'public')
    or p_action is null
    or p_action not in ('summary', 'settings', 'host-authority', 'host-release', 'host-abandon', 'host-erase', 'actions')
    or p_window_seconds is null or p_window_seconds not between 1 and 86400
    or p_execute is null then
    raise exception 'matrix_invalid' using detail = 'invalid';
  end if;

  v_limit_kind := case when p_action in ('summary', 'actions') then 'read' else 'manage' end;
  v_limit := coalesce(p_limit, case when v_limit_kind = 'read' then 600 else 120 end);
  if v_limit not between 1 and 10000 then
    raise exception 'matrix_invalid' using detail = 'invalid';
  end if;

  begin
    v_identity := atum.matrix_resolve_principal(p_issuer, p_subject);
  exception when others then
    if sqlerrm = 'matrix_denied' then
      return jsonb_build_object('status', 'refusal', 'error', 'authority_denied');
    end if;
    raise;
  end;
  v_actor := (v_identity->>'principal')::uuid;

  v_audience := atum_private.roster_audience(v_actor);
  if (v_audience = 'internal' or (v_audience = 'public' and p_target_audience = 'public')) is not true then
    return jsonb_build_object('status', 'capability_off');
  end if;

  -- Legacy precedence: invalid companyId returns not_member before rate-limit consumption.
  if p_company is null then
    return jsonb_build_object('status', 'refusal', 'error', 'not_member');
  end if;

  select r.allowed, r.retry_after_seconds
    into v_allowed, v_retry_after
  from atum.check_rate_limit('company-work:' || v_actor::text || ':' || v_limit_kind, v_limit, p_window_seconds) r;
  if v_allowed is distinct from true then
    return jsonb_build_object(
      'status', 'rate_limited',
      'retryAfterSeconds', greatest(1, coalesce(v_retry_after, p_window_seconds))
    );
  end if;

  -- Invalid body/query framing still consumes and commits the bucket.
  if p_execute is not true then
    return jsonb_build_object('status', 'refusal', 'error', 'bad_signature');
  end if;

  begin
    case p_action
      when 'summary' then
        v_result := atum.company_work_read(v_actor, p_company);
      when 'settings' then
        if p_params is null or jsonb_typeof(p_params) is distinct from 'object'
          or jsonb_typeof(p_params->'enabled') is distinct from 'boolean' then
          return jsonb_build_object('status', 'refusal', 'error', 'bad_signature');
        end if;
        v_result := atum.company_work_configure(v_actor, p_company, (p_params->>'enabled')::boolean);
      when 'host-authority' then
        if p_params is null or jsonb_typeof(p_params) is distinct from 'object'
          or jsonb_typeof(p_params->'memberAuthority') is distinct from 'string' then
          return jsonb_build_object('status', 'refusal', 'error', 'bad_signature');
        end if;
        v_result := atum.company_work_set_authority(v_actor, p_company, p_params->>'memberAuthority');
      when 'host-release' then
        v_result := atum.company_work_host_release(v_actor, p_company);
      when 'host-abandon' then
        if p_params is null or jsonb_typeof(p_params) is distinct from 'object'
          or coalesce(p_params->>'designationId', '') !~ c_uuid then
          return jsonb_build_object('status', 'refusal', 'error', 'bad_signature');
        end if;
        v_result := atum.company_work_host_abandon(v_actor, p_company, (p_params->>'designationId')::uuid);
      when 'host-erase' then
        if p_params is null or jsonb_typeof(p_params) is distinct from 'object'
          or coalesce(p_params->>'designationId', '') !~ c_uuid then
          return jsonb_build_object('status', 'refusal', 'error', 'bad_signature');
        end if;
        v_result := atum.company_work_host_erase_request(v_actor, p_company, (p_params->>'designationId')::uuid);
      when 'actions' then
        if p_params is null or jsonb_typeof(p_params) is distinct from 'object'
          or jsonb_typeof(p_params->'thread') is distinct from 'string' then
          return jsonb_build_object('status', 'refusal', 'error', 'bad_signature');
        end if;
        v_result := atum.company_work_directory(v_actor, p_company, p_params->>'thread');
    end case;
  exception when query_canceled or assert_failure then
    return jsonb_build_object('status', 'unavailable');
  when others then
    if sqlerrm = 'matrix_not_found' then
      return jsonb_build_object('status', 'refusal', 'error', 'host_unknown');
    elsif sqlerrm = 'matrix_denied' then
      return jsonb_build_object('status', 'refusal', 'error', 'authority_denied');
    elsif sqlerrm = 'matrix_invalid' then
      return jsonb_build_object('status', 'refusal', 'error', 'bad_signature');
    elsif sqlstate = 'PT409' or sqlerrm = 'matrix_conflict' then
      return jsonb_build_object('status', 'refusal', 'error', 'stale_binding');
    end if;
    return jsonb_build_object('status', 'unavailable');
  end;

  return jsonb_build_object(
    'status', 'ok',
    'actorPrincipal', v_actor,
    'result', v_result
  );
end $$;

create or replace function atum.company_work_client_identity_admitted(
  p_issuer text,
  p_subject text,
  p_target_audience text,
  p_company uuid,
  p_limit_kind text,
  p_client_id uuid,
  p_client_epoch integer,
  p_limit integer default 360,
  p_window_seconds integer default 3600,
  p_lookup boolean default true
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_identity jsonb;
  v_actor uuid;
  v_audience text;
  v_allowed boolean;
  v_retry_after integer;
  v_device jsonb;
  v_phone jsonb;
  v_client jsonb := null;
begin
  if p_target_audience is null or p_target_audience not in ('internal', 'public')
    or p_limit_kind is null or p_limit_kind not in ('mint', 'ticket')
    or p_limit is null or p_limit not between 1 and 10000
    or p_window_seconds is null or p_window_seconds not between 1 and 86400
    or p_lookup is null then
    raise exception 'matrix_invalid' using detail = 'invalid';
  end if;

  begin
    v_identity := atum.matrix_resolve_principal(p_issuer, p_subject);
  exception when others then
    if sqlerrm = 'matrix_denied' then
      return jsonb_build_object('status', 'refusal', 'error', 'authority_denied');
    end if;
    raise;
  end;
  v_actor := (v_identity->>'principal')::uuid;

  v_audience := atum_private.roster_audience(v_actor);
  if (v_audience = 'internal' or (v_audience = 'public' and p_target_audience = 'public')) is not true then
    return jsonb_build_object('status', 'capability_off');
  end if;

  -- Legacy precedence: invalid companyId returns not_member before rate-limit consumption.
  if p_company is null then
    return jsonb_build_object('status', 'refusal', 'error', 'not_member');
  end if;

  select r.allowed, r.retry_after_seconds
    into v_allowed, v_retry_after
  from atum.check_rate_limit('company-work:' || v_actor::text || ':' || p_limit_kind, p_limit, p_window_seconds) r;
  if v_allowed is distinct from true then
    return jsonb_build_object(
      'status', 'rate_limited',
      'retryAfterSeconds', greatest(1, coalesce(v_retry_after, p_window_seconds))
    );
  end if;

  -- Malformed body or reserved kind (AllowOnce/Answer) still commits the rate-limit charge.
  if p_lookup is not true then
    return jsonb_build_object(
      'status', 'admitted',
      'actorPrincipal', v_actor,
      'client', null
    );
  end if;

  if p_client_id is not null and p_client_epoch is not null and p_client_epoch >= 1 then
    begin
      v_device := atum.work_phone_device_identity(v_actor, p_client_id);
      if v_device is not null then
        -- Parity with lookupCallerClientIdentity: a matching device_services row terminates lookup
        -- (even if revoked or epoch-mismatched) without falling through to work_phone_registration.
        if v_device->>'deviceServiceId' = p_client_id::text
          and v_device->>'state' = 'active'
          and (v_device->>'enrollmentEpoch')::integer = p_client_epoch
          and jsonb_typeof(v_device->'identityKey') = 'string'
          and jsonb_typeof(v_device->'identityKeyId') = 'string' then
          v_client := jsonb_build_object(
            'kind', 'desktop',
            'spkiB64u', v_device->>'identityKey',
            'keyId', v_device->>'identityKeyId'
          );
        end if;
      else
        v_phone := atum.work_phone_registration(v_actor, p_client_id);
        if v_phone is not null
          and v_phone->>'phoneId' = p_client_id::text
          and v_phone->>'state' = 'active'
          and (v_phone->>'epoch')::integer = p_client_epoch
          and jsonb_typeof(v_phone->'identityKey') = 'string'
          and jsonb_typeof(v_phone->'identityKeyId') = 'string' then
          v_client := jsonb_build_object(
            'kind', 'ios',
            'spkiB64u', v_phone->>'identityKey',
            'keyId', v_phone->>'identityKeyId'
          );
        end if;
      end if;
    exception when query_canceled or assert_failure or others then
      return jsonb_build_object('status', 'unavailable');
    end;
  end if;

  return jsonb_build_object(
    'status', 'ok',
    'actorPrincipal', v_actor,
    'client', v_client
  );
end $$;

-- ── 3. Company Work capabilities single-RPC list (2 + N -> 1 RPC) ────────────────────────────

create or replace function atum.company_work_capabilities_list(p_actor uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_audience text;
  v_listed jsonb;
  v_company jsonb;
  v_company_id uuid;
  v_read jsonb;
  v_companies jsonb := '[]'::jsonb;
begin
  if p_actor is null then
    raise exception 'matrix_invalid' using detail = 'invalid';
  end if;
  perform 1 from atum.principals p
    where p.id = p_actor and p.kind = 'human' and p.state = 'active';
  if not found then
    raise exception 'matrix_denied' using detail = 'capability_off';
  end if;

  v_audience := atum_private.roster_audience(p_actor);
  v_listed := atum.company_workspace_command(p_actor, 'list', null, '{}'::jsonb);
  -- Preserve listResult's bounds before starting any per-company reads.
  if jsonb_array_length(v_listed->'companies') > 100
    or jsonb_array_length(v_listed->'invitations') > 100 then
    raise exception 'matrix_invalid';
  end if;

  for v_company in
    select value from jsonb_array_elements(coalesce(v_listed->'companies', '[]'::jsonb))
  loop
    v_company_id := (v_company->>'id')::uuid;
    begin
      v_read := atum.company_work_read(p_actor, v_company_id);
      if v_read is not null
        and (v_read->>'ok')::boolean is true
        and jsonb_typeof(v_read->'workEnabled') = 'boolean' then
        v_companies := v_companies || jsonb_build_array(
          jsonb_build_object(
            'companyId', v_company_id,
            'workEnabled', v_read->'workEnabled'
          )
        );
      else
        v_companies := v_companies || jsonb_build_array(
          jsonb_build_object(
            'companyId', v_company_id,
            'lookupFailed', true
          )
        );
      end if;
    exception when others then
      v_companies := v_companies || jsonb_build_array(
        jsonb_build_object(
          'companyId', v_company_id,
          'lookupFailed', true
        )
      );
    end;
  end loop;

  return jsonb_build_object(
    'audience', v_audience,
    'companies', v_companies
  );
end $$;

-- ── 4. Grants ────────────────────────────────────────────────────────────────────────────────
revoke all on function
  atum.work_phone_hosts_admitted(text, text, text, uuid, integer, integer, boolean),
  atum.work_phone_mint_admitted(text, text, text, uuid, uuid, text, integer, integer, boolean),
  atum.work_phone_revoke_admitted(text, text, text, uuid, integer, integer, boolean),
  atum.company_work_admitted(text, text, text, uuid, text, jsonb, integer, integer, boolean),
  atum.company_work_client_identity_admitted(text, text, text, uuid, text, uuid, integer, integer, integer, boolean),
  atum.company_work_capabilities_list(uuid)
from public, anon, authenticated, ledger_service, atum_drive_ingress, atum_ratelimit_preparer, service_role;

grant execute on function
  atum.work_phone_hosts_admitted(text, text, text, uuid, integer, integer, boolean),
  atum.work_phone_mint_admitted(text, text, text, uuid, uuid, text, integer, integer, boolean),
  atum.work_phone_revoke_admitted(text, text, text, uuid, integer, integer, boolean),
  atum.company_work_admitted(text, text, text, uuid, text, jsonb, integer, integer, boolean),
  atum.company_work_client_identity_admitted(text, text, text, uuid, text, uuid, integer, integer, integer, boolean),
  atum.company_work_capabilities_list(uuid)
to service_role;

notify pgrst, 'reload schema';
commit;
