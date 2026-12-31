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
contract vectors. Use Node 24 to check the Work binding and Stop with
`node --experimental-strip-types --test --test-concurrency=1 apps/shell/src/lib/personal-mac-enrollment.test.ts apps/shell/src/lib/personal-mac-stop.test.ts apps/shell/src/lib/personal-work-host.test.ts`.
The Work fixture contains a disposable signed challenge.

Migration 0685 records when publication begins. Stop can cancel an unsent
document. Once sending begins, a worker that loses its lease must defer to
the outbox. It cannot declare a refusal or send another copy. Migration 0686 reserves one new executor and a
different sender for a single encrypted room. Only a trusted operator can make
this reservation. No route, background sweep or account is enabled.

The [coordinator](apps/shell/src/lib/personal-mac-enrollment.ts) needs a verified
owner sign-in, a signed service on the same Mac, a fresh agent already joined to
the approved room, and an independently checked receiving guard. The caller must
supply the signed host and current-connection checks, check other login types
and retain the executor ID before it starts. Revalidate them after waits. A
device name cannot establish ownership. Keep the first successful initializer
in memory for the [bridge](packages/matrix-bridge/README.md#integration-contract).
Before renewal, verify the signed-in owner and a fresh signed report from the
Mac holding the current lease. Rotate the credential for the same session and
device without requesting a second initializer. A document being sent can leave the
registered sender's own short session on the agent account. Renewal ignores
that session and stops on any other device. Stop intake locally before withdrawing.

The publisher reserves its session under its own outbox claim. It must verify
both the session and the actual device before sending. If a session might exist
but creation was never confirmed, leave the reservation in place. Reconcile
against the issuer before any new attempt. Never clear it on a timeout.

With PostgreSQL 17 and pgTAP installed, set `PG_BIN` to the database bin
directory and run `bash apps/shell/test/integration/personal-mac-admission.sh`.
Run it again with `--publication` for the outbox, Stop and lease handoff tests.
Each invocation replays through 0686 on a new socket-only database, checks
unused rollback and reapplication, and confirms that registrations and receipts
prevent rollback. Transport and model responses are simulated.

For optional client checks, set `D` and `M` to Desktop and Mobile checkouts at
`642aa4a282` and `fec513eade` with matching local main branches, then run
`bash packages/protocol/test/personal-admission-clients.sh` on macOS.

Run the historical 0564, 0646, 0668 and 0675 suites on an unused disposable
database with `bash scripts/run-model-policy-pgtap.sh <suite.sql> psql -XqAt -v ON_ERROR_STOP=1`.
The harness unwinds 0686, 0685 and 0683 in that order inside each affected transaction so
0675 keeps its dependency check. Never remove registered devices or receipts to run tests.
For the native test runner on a source checkout, set
`ATUM_NATIVE_PGTAP_MIGRATION_MAX=0688` and pass explicit suite filenames
to `bash scripts/test-generic-pgtap-native.sh`.
Before pushing a migration, run `python3 .github/verify-public-ci.py` with
PyYAML installed. Its reviewed migration limit must match the latest
migration included in the database checks.

Migration 0687 closes paused Teams turns and revokes the matching relay
grants. The historical tests unwind it before 0681. See the
[withdrawal checks and rollout order](docs/operations/scoped-work-withdrawal.md)
before enabling the route.

### Personal Google connections

[Migration 0688](docs/operations/google-consent-upgrade.md#keep-a-replacement-connection-intact)
protects a new Google connection if an earlier disconnect finishes late.
It can run independently of personal consent.

Migration 0684 supports a separate read-only grant for a selected subset of
Gmail, Drive and Calendar. The offer defaults to off. Only a client that
requests `atum.google-connection/3` and sees both a matching status profile
and `readOnlyConnectEnabled: true` can offer the new flow. Keep
`ATUM_MATRIX_GOOGLE_PERSONAL_ENABLED` unset until all readers are ready.
Do not retry a failed request with broader permissions. Existing full
connections use the original profile. Disconnect them before switching.

During a legacy `/1` deployment where personal offers stay off, set
`ATUM_MATRIX_GOOGLE_LEGACY_COMPAT=true` (with a valid enabled core Google
configuration and `ATUM_MATRIX_GOOGLE_PERSONAL_ENABLED` unset or literal
`false`) so `/3` status probes on valid `/1` custody receive the exact `/1`
status without `readOnlyConnectEnabled`. A malformed flag, conflicting flags or a
disabled or invalid core configuration returns `/3` status with
`readOnlyConnectEnabled: false`. For a `/3` connect request, an unavailable
core returns `503`. With a valid core, conflicting or malformed flags
return `403`. Remove
`ATUM_MATRIX_GOOGLE_LEGACY_COMPAT` before activating personal offers and leave
it unset on subsequent personal shutdown. A `/3` disconnect reads owner custody
once first and sends `/1` internally when disconnecting full `/1` custody (or
`/3` for limited custody), echoing the original `/3` wire profile on success.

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

## Verifying exports and scheduled work

Run `pnpm --filter @atum-platform/app-protocol build` before
`pnpm --filter @atum-platform/app-protocol exec vitest run test/export-allowlist.test.ts`.
The name check follows TypeScript module exports without loading ambient libraries.
The package typecheck still uses its normal settings. The tests also check both
compiled formats, the declaration graph and the package entry points.

The integration suite runs `supabase/tests/0328_agent_sweep_warmup.test.sql`.
Synthetic occurrences must have distinct due times at millisecond precision.
The on-time exercise advances simulated slots. The late exercise uses one
26-hour-old anchor and lets settlement advance all four nudges. Both verify
increasing due times as well as the claim, dispatch and settlement order.
