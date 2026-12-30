# Execution-request, agent-grant, and app-lifecycle authority

This is a separately deployed signing worker for approved local-device actions,
agent grants, and app-lifecycle envelopes.
It is deliberately not a Next.js route and must not share an environment with
the shell claim service. It polls through a dedicated database role; request JSON
is reconstructed from immutable database authority before signing.

The process requires:

- `ATUM_EXECUTION_AUTHORITY_DATABASE_URL`: a direct Postgres connection for a
  dedicated login that is a member of the migration-created, NOLOGIN
  `atum_execution_request_authority` role.
- `ATUM_EXECUTION_REQUEST_SIGNING_KEY_ID`: 1–128 printable non-whitespace ASCII
  bytes.
- `ATUM_EXECUTION_REQUEST_SIGNING_PRIVATE_KEY`: canonical unpadded base64url of
  a raw 32-byte Ed25519 seed. This secret belongs only in this process.
- `ATUM_EXECUTION_AUTHORITY_POLL_MS`: optional integer from 50 to 10000,
  default `250`.

The combined execution worker starts the lifecycle queue only when all three
independent settings are present. Public app integration uses the narrower
`start:lifecycle` entrypoint, which cannot start an execution or grant queue and
requires only:

- `ATUM_LIFECYCLE_AUTHORITY_DATABASE_URL`: a login that is a member of
  `atum_lifecycle_signing_authority`, not the execution authority role.
- `ATUM_LIFECYCLE_SIGNING_KEY_ID` and
  `ATUM_LIFECYCLE_SIGNING_PRIVATE_KEY`: a lifecycle-only Ed25519 identity.
- `ATUM_LIFECYCLE_AUTHORITY_POLL_MS`: optional integer from 50 to 60000,
  default `30000` (fallback poll interval; Postgres `LISTEN atum_app_lifecycle_signing`
  wakes the worker immediately on enqueue or requeue).

The lifecycle-only worker asks PostgreSQL to assume
`atum_lifecycle_signing_authority` in every backend's connection-startup
options, then asserts `current_user` before declaring readiness. This survives
postgres.js connection recycling. Provision its login with `INHERIT FALSE`; do
not grant the login direct function or table privileges. Use a direct Supabase
database URL or the session pooler, never the transaction pooler on port 6543.

Lifecycle worker state matrix:

| State | Result |
|---|---|
| Missing/partial lifecycle configuration | Process exits before opening PostgreSQL. |
| Brief serialization, deadlock, or network failure | Retries three consecutive failures with the poll delay. A connection that keeps flapping beyond the bounded recovery window also exits non-zero so Fly exposes and restarts it. |
| Database unavailable or role cannot be assumed | Process exits non-zero; Fly restarts it. |
| Key absent, retired, or mismatched | Startup assertion fails; no envelope is signed. |
| Queue empty | Process remains ready and sleeps between bounded polls. |
| Envelope rejected by the signer's Zod check | The signer moves it to the durable dead-letter ledger, emits only `envelope_quarantined`, and continues with the next item. |
| Other invalid envelope or signing-store error | An allowlisted safe error code is logged and the process exits; Fly restarts it visibly. |
| `SIGTERM`/`SIGINT` | Idle wait is cancelled and the database session closes. |

The authority signs the exact canonical text returned by PostgreSQL. It parses
those bytes only as a reject-only schema check and never reserializes them. No
Python runtime or secondary canonicalizer is involved. Execution requests use
the `atum.execution-request.v1\0` domain; agent grants use the distinct
`atum.agent-grant.v1\0` domain. Lifecycle envelopes use
`atum.app-lifecycle.v1\0` or `atum.app-lifecycle.v2\0`, a separate database
role, and a separate key. One
queue cannot therefore supply a valid signature for another.

The combined worker handles at most one item from each configured queue per hot
poll and isolates failures by queue. The lifecycle-only production entrypoint
dead-letters schema-invalid envelopes and continues, retries only allowlisted
transient database failures inside bounded consecutive and flapping windows,
and exits on every other signing/store failure so its process supervisor can
expose and restart a failed authority boundary. When the combined queues are
empty, the combined worker sleeps for `ATUM_EXECUTION_AUTHORITY_POLL_MS` (250
ms by default). The lifecycle-only worker instead wakes on PostgreSQL
`LISTEN atum_app_lifecycle_signing` with a fallback poll of
`ATUM_LIFECYCLE_AUTHORITY_POLL_MS` (30000 ms by default).

Provision the login and its secret out of band; never put a real password in a
migration or committed environment file. The required membership shape is:

```sql
create role <dedicated_login> login password '<secret-manager-value>';
grant atum_execution_request_authority to <dedicated_login>;
```

Provision lifecycle membership separately:

```sql
create role <dedicated_lifecycle_login> login password '<secret-manager-value>';
grant atum_lifecycle_signing_authority to <dedicated_lifecycle_login>
  with set true, inherit false;
```

Before starting the lifecycle worker, an operator registers its public key with
`atum.register_app_lifecycle_signing_key(...)`. Runtime startup only asserts
that the exact key is already active; it cannot register, rotate, or resurrect
a key. Run one lifecycle signer key at a time. Rotate explicitly by registering
the successor, deploy the matching signer, retain the predecessor through the
verification overlap, then retire it.

Run `pnpm --filter @atum/execution-request-authority build` and then
`pnpm --filter @atum/execution-request-authority start:lifecycle` for the
lifecycle-only boundary. Fly deployment manifests live under `deploy/fly/` and
intentionally expose no HTTP service. Staging is stopped outside rehearsals;
the production deploy command creates exactly one 256 MB shared-CPU worker in
Singapore. Run the Fly command from a clean checkout or a `git archive` of the
reviewed commit; do not deploy a populated developer checkout. Use `--ha=false`
because Fly otherwise defaults to a spare Machine,
and `--no-public-ips` because this worker has no inbound surface:

```bash
flyctl deploy . -c deploy/fly/lifecycle-authority-staging.toml \
  --ha=false --no-public-ips
flyctl deploy . -c deploy/fly/lifecycle-authority-prod.toml \
  --ha=false --no-public-ips
```

Both manifests set the `app` process to restart `always`; a crash-only worker
therefore re-establishes its connection role instead of remaining alive but
wedged. The shell receives no
authority credential, invocation token, signing URL, or private-key material.

The lifecycle signer never receives a delivery URL or bearer. The keyless shell
cron leases only fully signed, unexpired wires; it re-resolves DNS, rejects
private destinations and redirects, binds the configured directional bearer to
the leased credential digest, and accepts only an exact event-bound receipt. No
key, endpoint, credential, or traffic is enabled by the migration itself.

Changing the authority key retires the prior public key for new approvals. A
companion continues to trust its pairing-pinned key and therefore must complete
an authenticated re-pair before it can claim work signed by the replacement.
