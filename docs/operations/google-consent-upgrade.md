# Google sign-in during upgrade 0684

Only use this revision before 0684 has been applied. Keep personal scope
selection off during the change. Legacy sign-in can still be active.

* Both directions take both table locks without waiting. PostgreSQL 17
  limits the transaction to two seconds. Stop on contention or timeout.
  Verify schema and migration history before any later attempt.
* Upgrade stops on unexpired links and on every outstanding exchange.
  An exchange can outlive its link. No pending request is cancelled or
  assigned a later connection revision to make the check pass.
* A begin call already running the previous function can queue behind the
  locks. It still holds the owner lock when it inserts. A narrow insert
  trigger supplies the missing revision and state for that legacy call.
  It refuses a disconnect, limited access or competing personal consent.
  New calls set their own server-side snapshot and skip the trigger.
* Rollback requires drained exchanges and confirmed disconnection of
  limited grants. It clears expired pending verifiers and removes the
  trigger and function. Keep the additive schema for a client-only rollback.

## Reproduce on a disposable database

From the repository root with PostgreSQL 17 and pgTAP installed, run

```sh
ATUM_NATIVE_PGTAP_MIGRATION_MAX=0686 ATUM_NATIVE_PGTAP_PORT=58470 ATUM_NATIVE_PGTAP_MIN_KIB=2097152 \
  bash scripts/test-generic-pgtap-native.sh $(cd supabase/tests && ls *google*.test.sql)
```

All 391 assertions in 13 files passed, including the legacy insert,
denial and grant checks. For the overlap test use two local connections
on the pre-upgrade schema and the synthetic owner from the 0465 fixture.
Use the /1 request and callback bodies from the 0290 test with fresh IDs.

1. Keep a begin, take or finish transaction open. Applying 0684 must
   fail immediately. Commit a pending link or exchange and check the
   upgrade still refuses. Resolve through the original callback.
2. With requests drained, run 0684 through the lock statement. Start /1
   begin from the other connection. Confirm it is waiting with
   `pg_blocking_pids`. Finish the same migration transaction promptly.
   The waiting request must return pending with a non-null revision
   and its callback must connect. Run this sequence programmatically
   to stay within the transaction limit.
