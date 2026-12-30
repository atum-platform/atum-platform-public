-- Event-driven wake signals for the isolated Fly signing workers
-- (`apps/execution-request-authority`: launch & lifecycle).
--
-- Payloads are strictly empty strings (`''`) — zero user IDs, launch IDs,
-- outbox IDs, tokens, or PII. Workers still rely on Postgres authority RPCs
-- (`prepare_next_app_launch_envelope` / `prepare_next_app_lifecycle_envelope`)
-- for all row selection and retain a 30s fallback poll for dropped-LISTEN
-- resilience. Least-privilege signing roles require no extra grants to LISTEN.

create function atum.notify_app_launch_signing()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  perform pg_catalog.pg_notify('atum_app_launch_signing', '');
  return null;
end;
$$;

revoke all on function atum.notify_app_launch_signing()
  from public, anon, authenticated, service_role,
       atum_launch_signing_authority,
       atum_lifecycle_signing_authority,
       atum_execution_request_authority;

-- Launch rows enter exclusively in `state = 'prepared'` and only transition
-- forward (`signed` / `redeemed` / `expired` / `invalidated`), so INSERT is
-- the sole event that makes a row signable.
create trigger app_launch_codes_notify_signing
  after insert on atum.app_launch_codes
  for each row
  when (new.state = 'prepared')
  execute function atum.notify_app_launch_signing();

create function atum.notify_app_lifecycle_signing()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  perform pg_catalog.pg_notify('atum_app_lifecycle_signing', '');
  return null;
end;
$$;

revoke all on function atum.notify_app_lifecycle_signing()
  from public, anon, authenticated, service_role,
       atum_launch_signing_authority,
       atum_lifecycle_signing_authority,
       atum_execution_request_authority;

-- Lifecycle outbox rows become signable on INSERT (unsigned, non-terminal) and
-- on UPDATE when a delivery retry clears `signature` or an operator requeues a
-- dead-lettered row (`dead_lettered_at` cleared). Separating INSERT and UPDATE
-- avoids referencing `OLD` in an INSERT trigger's WHEN clause and prevents
-- spurious wakes when `prepare_next_app_lifecycle_envelope` populates
-- `payload_utf8` while `signature` is already null.
create trigger app_claim_lifecycle_outbox_notify_insert
  after insert on atum.app_claim_lifecycle_outbox
  for each row
  when (
    new.delivered_at is null
    and new.dead_lettered_at is null
    and new.signature is null
  )
  execute function atum.notify_app_lifecycle_signing();

create trigger app_claim_lifecycle_outbox_notify_requeue
  after update on atum.app_claim_lifecycle_outbox
  for each row
  when (
    new.delivered_at is null
    and new.dead_lettered_at is null
    and new.signature is null
    and (old.signature is not null or old.dead_lettered_at is not null)
  )
  execute function atum.notify_app_lifecycle_signing();
