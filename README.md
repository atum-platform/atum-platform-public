# Atum Platform

Source-visible development and CI snapshot. See LICENSE and NOTICE for rights and exceptions.
External contributions are closed. Please do not submit patches.
Use Node 24 and pnpm 10.28.2. Run node scripts/prepare-apple-root.mjs to obtain the pinned public
trust anchor from Apple. Then run pnpm install --frozen-lockfile, pnpm --filter @atum/protocol... build,
pnpm typecheck, pnpm test and pnpm build in that order.

Use only disposable local databases. This tree contains synthetic project identifiers, synthetic
review holds, empty legacy production approvals and digest references to private promotion records.
Four external roster logos use neutral test pixels.
The free Hub listings in `catalog/store` are inputs to the Store publisher test.
After installing the Marketplace dependencies, run
`services/marketplace/scripts/prove-atum-store-postgres.sh --local` from the
repository root with Bun and PostgreSQL 17. It creates and removes a disposable
database and checks that publishing free listings creates no purchases or grants.
The OpenRouter fixtures contain only selected model facts. The fixture hash is sha256 and the
original response hash is sourceSha256. Full response verification stays in the private release checks.
The deployment scripts under deploy and the planner under ops are test dependencies, including a
pin-only host-ops fixture.
Never apply this snapshot to an existing database or use it as a release artifact.
Release verification, deployment and complete frozen pack checks remain private.

## Personal Mac admission

The optional [personal admission profile](spec/personal-admission/v1/README.md) binds one
approved document action to its owner, device and online lease. The migration grants no client
write access and enables no placement. No route invokes this profile yet. A missing or stale
grant must stop the action before content is sent. The rollback refuses to discard receipts.

After the normal workspace install, build with `pnpm --filter @atum/protocol build`.
Run `pnpm --filter @atum/protocol exec vitest run test/personal-admission.test.ts` for the
contract vectors. With PostgreSQL 17 and pgTAP installed, set `PG_BIN` to the database bin
directory and run `bash apps/shell/test/integration/personal-mac-admission.sh`. It creates
a disposable socket-only cluster for concurrent admission, retries, expiry and rollback.
For optional client checks, set `D` and `M` to Desktop and Mobile checkouts at
`642aa4a282` and `fec513eade` with matching local main branches, then run
`bash packages/protocol/test/personal-admission-clients.sh` on macOS.

With PostgreSQL 17 and pgTAP, use `bash scripts/run-model-policy-pgtap.sh <suite.sql> psql -XqAt -v ON_ERROR_STOP=1` against a disposable, unused database. Run 0564, 0646, 0668 and 0675 before and after applying 0683. The harness first rolls back an unused 0683 inside the test transaction so 0675 retains its dependency check. A used installation must retain its receipts. The four suites passed 20, 525, 81 and 320 assertions respectively in each schema. The test transaction left the installed migrations intact.

### Personal Google connections

Migration 0684 supports a separate read-only grant for a selected subset of
Gmail, Drive and Calendar. The offer defaults to off. Only a client that
requests `atum.google-connection/3` and sees both a matching status profile
and `readOnlyConnectEnabled: true` can offer the new flow. Keep
`ATUM_MATRIX_GOOGLE_PERSONAL_ENABLED` unset until all readers are ready.
Do not retry a failed request with broader permissions. Existing full
connections use the original profile. Disconnect them before switching.

Run `pnpm --filter @atum/protocol exec vitest run test/google-personal.test.ts`.
For the end-to-end check, apply through 0684 to an empty disposable PostgreSQL
17 cluster with the test roles. Set `PGPORT` and `ATUM_GOOGLE_TEST_SOCKET` to
its port and Unix socket directory. Run
`node scripts/matrix-authority/google-personal-seam.mjs` from the repository
root. The check uses simulated OAuth, writes inside a transaction and rolls
it back. Run the pgTAP suite for 0684 separately. Disable new offers before
a rollback. The down migration refuses to drop active limited grants.

### SQLite backup checks

On Linux or macOS with Python 3.11 or later, run
`python3 -I -B -m unittest discover -s client/packages/cloud-computer/backup -p test_held_wal.py`.
The tests use disposable databases and a simulated pause in message intake.
They check that the backup reflects the instant intake paused, even when
writers resume before the copy finishes. No live agent or storage account is required.

### Incremental Gmail collection

Run `python3 -I -B -m unittest discover -s client/packages/cloud-computer -p test_attention_mail.py`
for the standalone reader with synthetic pages. It reads the oldest outstanding window
first and limits each pass to eight calls. Only a verified complete segment moves
the cursor. An incomplete history must stay marked as such until the reader reaches
the present. This test needs no account, account data or network access.

## Headless Matrix bridge

See [the build and verification guide](packages/matrix-bridge/README.md) for the
owner device. The build uses the pinned public Desktop SDK. The bridge adds
no service, delivery permission or tenant enrollment.

### Incremental Drive reads

A Drive search with only `modifiedAfter` can read up to five pages of 20
files. An incomplete or unconfirmed search returns `truncated: true`. For
a busy interval older than an hour, the last request can return an
oldest-first prefix in `oldestFiles`. The main `files` list stays newest
first. Readers can process the prefix with overlap while keeping the
interval partial. Never advance past a tie or treat a missing coverage
flag as proof of completion. The server keeps page tokens private.

Run `pnpm --filter shell exec vitest run src/lib/__tests__/google-api-executor.test.ts src/lib/__tests__/google-mcp.test.ts`
with synthetic responses. These tests need no Google account.
