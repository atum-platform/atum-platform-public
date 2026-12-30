-- Platform 10x Hot-Path Speedup Batch 5A (0678):
-- Additive single-transaction Postgres RPCs collapsing serial multi-RPC waterfalls on:
--   1. GET /api/matrix/v1/me                 -> atum.matrix_me_read(text, text)
--   2. Owner coarse location telemetry       -> atum.owner_location_report_status(...)
--   3. GET/POST /api/matrix/v1/work/mobile-sync/{hosts,assertion}
--                                            -> atum.work_mobile_sync_{hosts,mint}_admitted(...)
--   4. /api/matrix/v1/drive-shares/*         -> atum.drive_share_{list,read,prepare,confirm,revoke,open}_for_subject(...)
--
-- Zero-downtime additive migration: never drops, renames, or alters any existing RPC or table.
-- Standing rule 1 (client-trust invariant): every new RPC is SECURITY DEFINER with pinned
-- search_path = pg_catalog, pg_temp and EXECUTE granted exclusively to service_role.
begin;
set local lock_timeout = '5s';

-- ── 0. Guards ────────────────────────────────────────────────────────────────────────────────
do $guard$
begin
  if to_regprocedure('atum.matrix_resolve_principal(text,text)') is null
    or to_regprocedure('atum.matrix_identity_handle(text,text)') is null
    or to_regprocedure('atum.matrix_human_user_recorded(uuid)') is null
    or to_regprocedure('atum_private.roster_audience(uuid)') is null
    or to_regprocedure('atum.owner_location_report(uuid,text,text,text,text,text)') is null
    or to_regprocedure('atum.check_rate_limit(text,integer,integer)') is null
    or to_regprocedure('atum.work_mobile_sync_hosts(uuid,uuid)') is null
    or to_regprocedure('atum.work_mobile_sync_mint(uuid,uuid,uuid,uuid,jsonb)') is null
    or to_regprocedure('atum.drive_share_list(uuid,text,integer,uuid)') is null
    or to_regprocedure('atum.drive_share_read(uuid,uuid)') is null
    or to_regprocedure('atum.drive_share_prepare(uuid,jsonb,jsonb)') is null
    or to_regprocedure('atum.drive_share_confirm(uuid,uuid,jsonb,jsonb)') is null
    or to_regprocedure('atum.drive_share_revoke(uuid,uuid,uuid)') is null
    or to_regprocedure('atum.drive_share_open(uuid,uuid,text,text,jsonb)') is null then
    raise exception '0678 requires 0023, 0132, 0177, 0271, 0333, 0424, 0588, 0669 and 0675';
  end if;
end $guard$;

-- ── 1. Single-RPC /api/matrix/v1/me read ─────────────────────────────────────────────────────
-- Combines matrix_identity_handle + roster_policy_effective audience lookup into 1 read-only
-- DB round-trip. Returns NULL when the subject is unseen or has no assigned alias yet so the
-- caller runs the existing first-sign-in / profile-named alias path; raises matrix_denied
-- immediately for suspended, deleted, non-human, or agent subjects.
create or replace function atum.matrix_me_read(p_issuer text, p_subject text) returns jsonb
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_identity jsonb;
begin
  if p_issuer is null or length(p_issuer) not between 1 and 2048
    or p_subject is null or length(p_subject) not between 1 and 1024 then
    raise exception 'matrix_invalid';
  end if;
  if exists (select 1 from atum.matrix_agents where issuer = p_issuer and mas_user = p_subject) then
    raise exception 'matrix_denied';
  end if;
  v_identity := atum.matrix_identity_handle(p_issuer, p_subject);
  if v_identity is null then
    if exists (
      select 1 from atum.principal_identities i join atum.principals p on p.id = i.principal
      where i.issuer = p_issuer and i.subject = p_subject and (p.kind <> 'human' or p.state <> 'active')
    ) then
      raise exception 'matrix_denied';
    end if;
    return null;
  end if;
  begin
    return v_identity || jsonb_build_object(
      'audience', atum_private.roster_audience((v_identity->>'principal')::uuid)
    );
  exception when others then
    -- An optional audience outage disables beta capabilities without losing a verified identity.
    return v_identity || jsonb_build_object('audience', null);
  end;
end $$;

-- ── 2. Single-RPC coarse owner location report with explicit status ──────────────────────────
-- Preserves exact 0333 normalization, privacy (disabled never writes), and no-op change_id
-- preservation, while directly returning 'accepted' | 'disabled' | 'invalid' so callers never
-- need a second serial owner_location_read RPC.
create or replace function atum.owner_location_report_status(
  p_owner uuid,
  p_city text,
  p_region text,
  p_country text,
  p_zone text,
  p_source text default 'edge'
) returns text
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_accepted boolean;
begin
  v_accepted := atum.owner_location_report(p_owner, p_city, p_region, p_country, p_zone, p_source);
  if v_accepted then return 'accepted'; end if;
  if exists (select 1 from atum_private.owner_locations where owner = p_owner and not enabled) then
    return 'disabled';
  end if;
  return 'invalid';
end $$;

-- ── 3. Single-RPC Work Mobile Sync hosts & mint admission ────────────────────────────────────
-- Resolve identity, audience and the shared fixed-window bucket in one transaction.
-- Hosts can also read the directory here. Mint admission must COMMIT before the
-- external MAS session lookup and the separate 0675 mint, even when either fails.
create or replace function atum.work_mobile_sync_hosts_admitted(
  p_issuer text,
  p_subject text,
  p_target_audience text,
  p_limit integer default 60,
  p_window_seconds integer default 60,
  p_read_hosts boolean default true
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_identity jsonb;
  v_owner uuid;
  v_audience text;
  v_allowed boolean;
  v_retry_after integer;
  v_snapshot jsonb;
begin
  if p_target_audience is null or p_target_audience not in ('internal', 'public')
    or p_limit is null or p_limit not between 1 and 10000
    or p_window_seconds is null or p_window_seconds not between 1 and 86400 then
    raise exception 'matrix_invalid';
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
  from atum.check_rate_limit('work-mobile-sync:' || v_owner::text || ':hosts', p_limit, p_window_seconds) r;
  if v_allowed is distinct from true then
    return jsonb_build_object(
      'status', 'rate_limited',
      'retryAfterSeconds', greatest(1, coalesce(v_retry_after, p_window_seconds))
    );
  end if;

  -- Malformed GET framing still consumes the original bucket, without a directory read.
  if p_read_hosts is not true then return jsonb_build_object('status', 'invalid'); end if;

  begin
    v_snapshot := atum.work_mobile_sync_hosts(v_owner, null);
  exception when others then
    -- A directory failure must not undo the admission charge.
    return jsonb_build_object('status', 'unavailable');
  end;
  if v_snapshot->>'error' = 'caller_denied' then
    return jsonb_build_object('status', 'caller_denied');
  end if;

  return jsonb_build_object(
    'status', 'ok',
    'ownerPrincipal', v_owner,
    'snapshot', v_snapshot
  );
end $$;

create or replace function atum.work_mobile_sync_mint_admitted(
  p_issuer text,
  p_subject text,
  p_target_audience text,
  p_limit integer,
  p_window_seconds integer
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_identity jsonb;
  v_owner uuid;
  v_audience text;
  v_allowed boolean;
  v_retry_after integer;
begin
  if p_target_audience is null or p_target_audience not in ('internal', 'public')
    or p_limit is null or p_limit not between 1 and 10000
    or p_window_seconds is null or p_window_seconds not between 1 and 86400 then
    raise exception 'matrix_invalid';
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
  from atum.check_rate_limit('work-mobile-sync:' || v_owner::text || ':mint', p_limit, p_window_seconds) r;
  if v_allowed is distinct from true then
    return jsonb_build_object(
      'status', 'rate_limited',
      'retryAfterSeconds', greatest(1, coalesce(v_retry_after, p_window_seconds))
    );
  end if;

  return jsonb_build_object('status', 'admitted', 'ownerPrincipal', v_owner);
end $$;

-- ── 4. Single-RPC Drive Shares subject wrappers ──────────────────────────────────────────────
-- Collapses matrix_resolve_principal + drive_share_{list,read,prepare,confirm,revoke,open}
-- into 1 DB round-trip per call with zero schema changes.
create or replace function atum.drive_share_list_for_subject(
  p_issuer text,
  p_subject text,
  p_role text,
  p_limit integer,
  p_cursor uuid
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_actor uuid;
begin
  v_actor := (atum.matrix_resolve_principal(p_issuer, p_subject)->>'principal')::uuid;
  return atum.drive_share_list(v_actor, p_role, p_limit, p_cursor);
end $$;

create or replace function atum.drive_share_read_for_subject(
  p_issuer text,
  p_subject text,
  p_grant uuid
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_actor uuid;
begin
  v_actor := (atum.matrix_resolve_principal(p_issuer, p_subject)->>'principal')::uuid;
  return atum.drive_share_read(v_actor, p_grant);
end $$;

create or replace function atum.drive_share_prepare_for_subject(
  p_issuer text,
  p_subject text,
  p_input jsonb,
  p_evidence jsonb
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_actor uuid;
begin
  v_actor := (atum.matrix_resolve_principal(p_issuer, p_subject)->>'principal')::uuid;
  if p_evidence is null and not atum.matrix_human_user_recorded(v_actor) then
    return jsonb_build_object('needsHumanRecord', true, 'actorPrincipal', v_actor);
  end if;
  return atum.drive_share_prepare(v_actor, p_input, p_evidence);
end $$;

create or replace function atum.drive_share_confirm_for_subject(
  p_issuer text,
  p_subject text,
  p_grant uuid,
  p_input jsonb,
  p_evidence jsonb
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_actor uuid;
begin
  v_actor := (atum.matrix_resolve_principal(p_issuer, p_subject)->>'principal')::uuid;
  return atum.drive_share_confirm(v_actor, p_grant, p_input, p_evidence);
end $$;

create or replace function atum.drive_share_revoke_for_subject(
  p_issuer text,
  p_subject text,
  p_grant uuid,
  p_request uuid
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_actor uuid;
begin
  v_actor := (atum.matrix_resolve_principal(p_issuer, p_subject)->>'principal')::uuid;
  return atum.drive_share_revoke(v_actor, p_grant, p_request);
end $$;

create or replace function atum.drive_share_open_for_subject(
  p_issuer text,
  p_subject text,
  p_grant uuid,
  p_token_digest text,
  p_session_digest text,
  p_item jsonb
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_actor uuid;
begin
  v_actor := (atum.matrix_resolve_principal(p_issuer, p_subject)->>'principal')::uuid;
  return atum.drive_share_open(v_actor, p_grant, p_token_digest, p_session_digest, p_item);
end $$;

-- ── 5. Grants ────────────────────────────────────────────────────────────────────────────────
revoke all on function
  atum.matrix_me_read(text, text),
  atum.owner_location_report_status(uuid, text, text, text, text, text),
  atum.work_mobile_sync_hosts_admitted(text, text, text, integer, integer, boolean),
  atum.work_mobile_sync_mint_admitted(text, text, text, integer, integer),
  atum.drive_share_list_for_subject(text, text, text, integer, uuid),
  atum.drive_share_read_for_subject(text, text, uuid),
  atum.drive_share_prepare_for_subject(text, text, jsonb, jsonb),
  atum.drive_share_confirm_for_subject(text, text, uuid, jsonb, jsonb),
  atum.drive_share_revoke_for_subject(text, text, uuid, uuid),
  atum.drive_share_open_for_subject(text, text, uuid, text, text, jsonb)
from public, anon, authenticated, ledger_service, atum_drive_ingress, service_role;

grant execute on function
  atum.matrix_me_read(text, text),
  atum.owner_location_report_status(uuid, text, text, text, text, text),
  atum.work_mobile_sync_hosts_admitted(text, text, text, integer, integer, boolean),
  atum.work_mobile_sync_mint_admitted(text, text, text, integer, integer),
  atum.drive_share_list_for_subject(text, text, text, integer, uuid),
  atum.drive_share_read_for_subject(text, text, uuid),
  atum.drive_share_prepare_for_subject(text, text, jsonb, jsonb),
  atum.drive_share_confirm_for_subject(text, text, uuid, jsonb, jsonb),
  atum.drive_share_revoke_for_subject(text, text, uuid, uuid),
  atum.drive_share_open_for_subject(text, text, uuid, text, text, jsonb)
to service_role;

notify pgrst, 'reload schema';
commit;
