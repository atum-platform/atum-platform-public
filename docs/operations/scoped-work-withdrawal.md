# Withdrawing Work from a Teams turn

An account pause applies to that owner's Work across companies. A plan pause
applies to the selected plan. Clearing a Base Mac retires that assignment.
Migration 0687 cancels the affected relay grants and closes their turns in
the same transaction. It preserves prior notices, completed replies and
recorded chunks. Ordinary Base Mac grants and company wallet turns keep
their existing paths.

The consent trigger follows the subscription contract. It runs as the
function owner with the fixed search path `pg_catalog, pg_temp` and names
the schema for application objects. Only its triggers may invoke it from
application code. The other five private helpers keep an empty search path.

After commit, Shell asks for stop targets at that revision or cleared epoch.
The broker rechecks each group after connecting and sends an interrupt only
for the original launch, thread and run. A later run on the same thread must
survive. Delivery has a five-second budget across up to 32 pages of 100,
with four connections at a time. The cleanup counts distinguish interrupted,
unconfirmed and unreachable targets. An incomplete scan also logs a warning.
A successful pause confirms withdrawal. It cannot prove provider shutdown.

A signed Work installation advertises `x-atum-work-original: v1` during
initialization. A reachable peer without support receives no launch. On
a scoped reply, SQL identifies the original run, Work confirms its current
local permission without receiving content, and Shell checks the route
again. A missing, changed or unconfirmed binding withholds the reply. A lost
launch acknowledgement never starts a second run on the company wallet.

## Rollout

Keep Base Mac routing off while upgrading. Require the scoped relay schema,
0687, compatible Work and Shell together before enabling it. Exercise a
signed launch, owner pause, cleared assignment and a later run on the same
thread. Check that the paused run cannot publish. For rollback, stop new
admissions, withdraw and reconcile active runs, then retire the new callers
before applying `0687_scoped_work_withdrawal.down.sql`. Roll back 0687
before 0681. Cancelled turns stay closed.

## Local verification

On a disposable PostgreSQL 17 cluster with pgTAP, the following command
checks both rollbacks, runs nine suites and races two connections in each
of 13 orderings. Set `PG_BIN` to the PostgreSQL binary directory if needed.

```bash
ATUM_NATIVE_PGTAP_MIGRATION_MAX=0687 ATUM_NATIVE_SCOPED_WORK_ROLLBACK=1 \
  bash scripts/test-generic-pgtap-native.sh \
    0529_work_subscriptions.test.sql \
    $(cd supabase/tests && printf '%s ' {0605,0616,0655,0672,0676,0683,0684}_*.test.sql)
```

For the broker and route checks, use Node 24 in `apps/shell`. Set
`ATUM_STAGED_HERMES_ROOT` to the staged Hermes tree to include the
Python boundary. Check the runner output for skipped cases.

```bash
node --experimental-strip-types --test --test-concurrency=1 \
  src/lib/{company-host,company-host-erasure,company-turn-v2,device-services,scoped-work-relay,source-authority-transport,work-relay-priority,work-route}.test.ts
node_modules/.bin/vitest run --maxWorkers=1 --no-file-parallelism \
  'src/app/api/matrix/v1/companies/[companyId]/base-mac/route.test.ts'
```
