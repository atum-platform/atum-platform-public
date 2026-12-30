# `atum.agent-routines/1.1`: interval and executor command amendment

This frozen additive pack carries every `atum.agent-routines/1` fixture byte-for-byte. It adds elapsed-time interval schedules and one controller-authenticated executor command route; it does not allocate a migration, alter a runtime, or create a scheduler.

## Base and verification

The exact `/1` digest is pinned in `contract.json.base.sha256`. Every base fixture is copied unchanged. Rebuild or compare this pack with `node spec/agent-routines/author-pack.mjs --check`; the contract verifier runs both independent standard-library validators.

## Interval schedules

The new schedule variant is exactly `{kind: "interval", everyHours: <integer>}`. `everyHours` is in the implementation-safety range 1 through 8,760 (one elapsed year), bounding recurring timestamp arithmetic and keeping the cadence operationally inspectable; use `once` or `monthly` for longer periods. An interval denotes elapsed UTC hours, never civil or DST hours. Its timezone remains display data and does not change interval length. Accepted create anchors the first run. Resume from disabled to enabled, or an update that changes schedule or timezone, reanchors at acceptance; every other update preserves the stored `nextRunAt`. The stored `nextRunAt` is the phase carrier. Later runs advance from that prior scheduled instant, never from completion. When execution latency or downtime has elapsed one or more slots, the scheduler skips them and chooses the earliest strictly future scheduled instant, preserving the interval phase.

The owner create route accepts the new interval shape contract-first, but runtime emission waits for LA9 plus LB8 and LC7 consumer compatibility. A pre-1.1 consumer that encounters an unknown schedule kind must retain and show that routine as read-only/unsupported instead of rejecting the entire snapshot.

## Controller executor command route

`POST /cloud/controller/executors/{executorId}/routines/commands` accepts only the closed `atum.agent-routine-command/1` command variants: list (without a request ID), create, full-replacement update, run, and delete. Mutations have a stable `requestId`; update/run/delete additionally have `routineId` and `expectedRevision`. Pause/resume are full-replacement updates using `enabled: false`/`true`.

The response is the closed `atum.agent-routine-command-result/1` form: list has `serverTime`, `legacyState`, and routines but no identities; create, update, and run have a routine; delete has outcome, routine ID, and the pre-delete revision. Refused results cover request/revision conflicts, legacy schedules, quota, missing routines, and denial; revision conflict includes the current revision. Error results cover invalid input and temporary unavailability. The server derives owner, assistant, and agent from the authenticated executor binding. The path `executorId` must equal that authenticated `controllerCloudBinding`; the body cannot override it. Command bodies cannot carry identities, executor/provider data, raw cron, secret/credential/password/auth/token/API-key/endpoint fields, billing/funding/grant or reservation data, or occurrence/definition state.

An exact mutation replay returns its original result; the same request ID with different bytes conflicts. `legacyState` is still visible; create, run, and an enabled update are denied unless it is clear. The sandbox consumer may refuse scheduling while the current run was cron-spawned, but this existing Hermes behavior is not an authority fence and the command contract does not make it one.
