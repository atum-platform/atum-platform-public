-- Forged identities and stale sessions (public launch G4-09·DA, stream DA; the audit is
-- docs/session-logs/2026-09-29-matrix-forged-and-stale-sessions.md).
--
-- The audit found that every Matrix route takes its principal only from MAS introspection,
-- and that every function checks the owner, the agent, the assistant, the executor and the
-- app link inside its own transaction, at the moment of action. Two withdrawals were not
-- durable, so a stale session could outlive the event that ended it:
--   * suspending a principal left its executors active. Every call was refused while the
--     principal stayed suspended, but restoring it revived the sessions issued before the
--     suspension, including their re-issue, and the runbook's operator drain was manual.
--   * a withdrawn executor (revoked, compensated, retired or fenced) kept the answering
--     lease it held until the lease lapsed, up to 90 seconds, so the agent's next executor
--     was refused the lease in that time.
--
-- This makes both withdrawals part of the transaction that causes them, as 0139 already does
-- for a withdrawn app link and 0146 for a retired agent:
--   * atum_private.fence_suspended_principal_executors, on atum.principals: when a principal
--     becomes suspended, every executor it owns or serves as agent moves to revoking with no
--     expiry. Only revocation continues for those rows; a restored principal enrolls new
--     executors, as a deliberate new registration always uses a new UUID (0132).
--   * atum_private.release_withdrawn_executor_lease, on atum.matrix_executors: when an
--     executor leaves creating, active or rotating for revoking or revoked, its answering
--     lease is released. It skips a lease row another transaction has locked instead of
--     waiting (such a transaction is about to find the executor withdrawn), so it never
--     waits in the reverse of an invocation's lease-then-executor order and cannot deadlock.
--   * a one-time backfill: executors of principals suspended before this migration, and
--     leases held by executors withdrawn before it.
--
-- What it changes: DA's executors (0132, 0139, 0146) and answering leases (0145, 0148): two
-- new trigger functions and their triggers. No function body, table shape, principal,
-- handle, ledger or app table changes; the principal trigger only reads the new state, and
-- 0136's trigger keeps withdrawing a suspended person's app connections.
-- Rollback: supabase/rollbacks/0153_matrix_withdrawn_sessions.down.sql.
--
-- New functions name pg_temp last: an empty search_path still searches the caller's
-- temporary schema first for type names (0142 explains).

-- ── A withdrawn executor releases its answering lease ───────────────────────────────────
create function atum_private.release_withdrawn_executor_lease() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  -- SKIP LOCKED: a transaction holding this lease row is an invocation or renewal that
  -- will next lock this executor and find it withdrawn. Waiting for it here would invert
  -- that order; skipping leaves the lease to lapse as it did before (at most 90 s).
  delete from atum_private.matrix_executor_leases l
    where l.executor = new.id and l.agent in (select h.agent from atum_private.matrix_executor_leases h
      where h.executor = new.id for update skip locked);
  return new;
end $$;
revoke all on function atum_private.release_withdrawn_executor_lease() from public, anon, authenticated, service_role;
create trigger matrix_executor_withdrawn_lease after update of state on atum.matrix_executors
  for each row when (new.state in ('revoking', 'revoked') and old.state not in ('revoking', 'revoked'))
  execute function atum_private.release_withdrawn_executor_lease();

-- ── Suspending a principal withdraws its executors ──────────────────────────────────────
-- The suspension's own row lock comes first, as in every path that locks a principal and
-- then its executors (enrollment, finish, invocation, lease, identity, retirement).
create function atum_private.fence_suspended_principal_executors() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  update atum.matrix_executors set state = 'revoking', expires_at = null, updated_at = clock_timestamp()
    where (owner = new.id or agent = new.id) and state not in ('revoking', 'revoked');
  return new;
end $$;
revoke all on function atum_private.fence_suspended_principal_executors() from public, anon, authenticated, service_role;
create trigger principals_suspend_matrix_executors after update of state on atum.principals
  for each row when (new.state = 'suspended' and old.state is distinct from new.state)
  execute function atum_private.fence_suspended_principal_executors();

-- ── Rows that predate the triggers ──────────────────────────────────────────────────────
update atum.matrix_executors e set state = 'revoking', expires_at = null, updated_at = clock_timestamp()
  where e.state not in ('revoking', 'revoked') and exists (select 1 from atum.principals p
    where p.state = 'suspended' and (p.id = e.owner or p.id = e.agent));
delete from atum_private.matrix_executor_leases l using atum.matrix_executors e
  where e.id = l.executor and e.state in ('revoking', 'revoked');
