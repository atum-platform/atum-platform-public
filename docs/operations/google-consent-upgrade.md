# Google sign-in during upgrade 0684

Run the 0684 upgrade only on a database that has never applied it. Keep personal scope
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

## Keep a replacement connection intact

Apply 0688 on PostgreSQL 17 in a quiet window. Confirm that earlier
disconnect calls have finished before relying on it. A call already in
progress can finish under the previous definition. Check the migration
record and function together if an attempt times out. This change grants
no new access and can ship while personal consent stays off.

A late disconnect result for a replaced connection returns HTTP 409
(`matrix_409`, reason `request_conflict`). Read the current status and
wait for a new choice. Never repeat the revoke on the new connection.
The existing Desktop and iPhone flows handle the status code without
depending on a new reason in the frozen error schemas.

* If 0684 already ran, keep its original history and apply 0688 forward.
* If 0688 runs first, use the amended 0684 only for a still unused
  migration number. Its upgrade and rollback preserve the stricter
  disconnect function. The normal numeric installation order also works.
* Keep 0688 during application rollback. On a disposable database, roll
  back in reverse installation order. Removing 0688 before personal
  consent is installed restores the defect.

The amendment supersedes the original 0684 upgrade
(`1f5be18af39c66b51eef75ee8bf2d9d5683cd1dfccbfa986e625eeaa4960d195`)
and rollback
(`967201c0f4be2422980a8d4030f7904a1034abc62f145f7117b94c15aaf00cb6`)
for new installations. The test is unchanged. Verify these release files
from the repository root with `shasum -a 256 -c` and the following input.

```text
271f5536b91bce3eb7748792b88f90f992a211a18a59005921ec045a223d85e5  supabase/migrations/0684_personal_google_consent.sql
7489c68e09e71f869cc1ca1bad560645b21af13b7cc7f80f7601ab5454881cf2  supabase/rollbacks/0684_personal_google_consent.down.sql
e969e5f8a8b1e9b7a5d72f026e1fc271b868500429039a5063ff4ed69b45f82b  supabase/tests/0684_personal_google_consent.test.sql
6ca42d390aecae013d8e64af15491fe1db329484ce354078fedd16febc594b40  supabase/migrations/0688_google_disconnect_guard.sql
4660375a0ef8c379ebb1a3571dd547effe8f7e4daeb1cf1cb4bd51d23c936000  supabase/rollbacks/0688_google_disconnect_guard.down.sql
8926e928d5b4a7008c25cb695ae574a936f262bad939199d49a603db3fc47035  supabase/tests/0688_google_disconnect_guard.test.sql
```

## Reproduce on a disposable database

From the repository root with PostgreSQL 17 and pgTAP installed, run

```sh
ATUM_NATIVE_PGTAP_MIGRATION_MAX=0688 ATUM_NATIVE_PGTAP_PORT=58470 ATUM_NATIVE_PGTAP_MIN_KIB=2097152 \
  bash scripts/test-generic-pgtap-native.sh $(cd supabase/tests && ls *google*.test.sql)
```

All 420 assertions in 14 files passed, including the legacy insert,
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
