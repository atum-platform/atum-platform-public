-- atum.claims/1 credential scopes. 0053 shipped the claim state machine and its
-- two app-facing routes, whose bearer must carry `identity.claim.create` or
-- `identity.claim.revoke` (apps/shell/src/lib/claims/server.ts). The
-- `app_to_platform` scope allowlist inside `atum.guard_app_service_credential`
-- has been fixed at the 0025 messaging vocabulary since it was written, so
-- storing a claims-scoped credential raised `invalid_app_credential_scopes` and
-- the Moon registry could not be provisioned at all. Proven live before this
-- migration was written.
--
-- This is a vocabulary extension and nothing else. The guard is replaced
-- verbatim from 0025 with exactly two additional inbound scope names; every
-- other invariant it enforces — subset containment, duplicate rejection,
-- future-dated revocation and usage, binding immutability, revoked-credential
-- immutability, and monotonic last-used — keeps its original text, ordering,
-- and error codes. `create or replace` preserves the existing
-- `app_service_credentials_guard` trigger binding and the function's ACL; the
-- revoke below re-asserts that ACL rather than changing it.
--
-- Widening an allowlist can only turn previously rejected rows into accepted
-- ones, so no stored credential changes meaning and no scope is granted to any
-- existing credential: authority still comes from the scopes a credential was
-- minted with, checked per call by `atum.authenticate_app_credential`.

create or replace function atum.guard_app_service_credential()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  allowed_scopes text[];
begin
  allowed_scopes := case new.direction
    when 'app_to_platform' then
      array[
        'messages.write', 'memory.write', 'conversations.write',
        'identity.claim.create', 'identity.claim.revoke'
      ]::text[]
    when 'platform_to_app' then array['invoke']::text[]
    else '{}'::text[]
  end;

  if not (new.scopes <@ allowed_scopes)
     or cardinality(new.scopes) <> (
       select count(distinct scope_value) from unnest(new.scopes) scope_value
     ) then
    raise exception 'invalid_app_credential_scopes' using errcode = '22023';
  end if;

  if new.revoked_at is not null and new.revoked_at > now() then
    raise exception 'app_credential_revocation_cannot_be_future' using errcode = '22023';
  end if;
  if new.last_used_at is not null and new.last_used_at > now() + interval '5 minutes' then
    raise exception 'app_credential_usage_cannot_be_future' using errcode = '22023';
  end if;

  if tg_op = 'UPDATE' then
    if row(new.app_id, new.direction, new.secret_hash, new.scopes, new.not_before, new.expires_at)
       is distinct from
       row(old.app_id, old.direction, old.secret_hash, old.scopes, old.not_before, old.expires_at) then
      raise exception 'app_credential_binding_is_immutable' using errcode = '22023';
    end if;
    if old.revoked_at is not null and new.revoked_at is distinct from old.revoked_at then
      raise exception 'revoked_app_credential_is_immutable' using errcode = '22023';
    end if;
    if old.last_used_at is not null
       and (new.last_used_at is null or new.last_used_at < old.last_used_at) then
      raise exception 'app_credential_usage_cannot_move_backward' using errcode = '22023';
    end if;
  end if;
  return new;
end;
$$;

revoke all on function atum.guard_app_service_credential()
  from public, anon, authenticated, service_role;

-- Same invariant 0025 asserted after installing the guard, re-run against the
-- widened vocabulary: every stored credential must still be a duplicate-free
-- subset of its direction's allowlist. A widening cannot break it, so a failure
-- here means the table drifted outside the guard, not that this change did it.
do $$
begin
  if exists (
    select 1
    from atum.app_service_credentials credential
    where not (
      (credential.direction = 'app_to_platform'
        and credential.scopes <@ array[
          'messages.write', 'memory.write', 'conversations.write',
          'identity.claim.create', 'identity.claim.revoke'
        ]::text[])
      or
      (credential.direction = 'platform_to_app'
        and credential.scopes <@ array['invoke']::text[])
    )
    or cardinality(credential.scopes) <> (
      select count(distinct scope_value) from unnest(credential.scopes) scope_value
    )
  ) then
    raise exception 'r1_invalid_existing_credential_scope';
  end if;
end;
$$;

-- This migration mints no credential and grants no scope to an existing one.
do $$
begin
  if exists (
    select 1 from atum.app_service_credentials credential
    where credential.scopes && array[
      'identity.claim.create', 'identity.claim.revoke'
    ]::text[]
  ) then
    raise exception 'claims_credential_scopes_must_start_unused';
  end if;
end;
$$;
