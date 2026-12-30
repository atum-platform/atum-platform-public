# Trusted cloud host bridge

Platform-side FastAPI service, contract `atum.s2.host-bridge/1.0.0`. Built for
assembly and certification. TLS terminates at the trusted platform ingress.
The host runs W4's client and never receives this service's database credentials.

Launch using the existing pinned gateway runtime image or an existing platform
Python environment with FastAPI, uvicorn and psycopg 3. `python main.py` listens
on port 8080. Mount a read-only trusted configuration file and set
`ATUM_HOST_BRIDGE_CONFIG` to its path. `DATABASE_URL` is a secret for the trusted
platform DB tier. Deployment/secret provisioning remains coordinator-owned.
The deploy kit for the executor host (units, edge, tunnel, database login, Shell variables) is
`deploy/activation`.

The configuration contains `enrollments`, an array of objects with canonical
UUID `computer`, UUID `incarnation`, SHA256 `digest` of a random host credential,
and `owners` containing the explicit permitted owner UUIDs. The operator must
also register the digest/incarnation through G12. Owner authorization is never
accepted from host-controlled configuration or request metadata.

All routes use POST JSON with `X-Atum-Contract-Version`. Responses echo the
version and set `Cache-Control: no-store`. Host routes require a raw host bearer,
`X-Atum-Computer` and `X-Atum-Incarnation`. Digest-as-bearer is refused.

| Route | Body |
| --- | --- |
| `/v1/runtime/snapshot` | owner |
| `/v1/runtime/check` | owner, agent, generation |
| `/v1/runtime/start` | owner, agent, audience=owner, generation, UUID Idempotency-Key header |
| `/v1/runtime/credential/check` | empty object, runtime bearer |
| `/v1/runtime/credential/renew` | empty object, runtime bearer |
| `/v1/runtime/lease/acquire` | owner, agent, generation, lease_id |
| `/v1/runtime/lease/renew` | owner, agent, generation, lease_id |
| `/v1/runtime/lease/release` | owner, agent, generation, lease_id |
| `/v1/runtime/stop` | owner, agent, generation |
| `/v1/runtime/upgrade` | owner, agent, generation, immutable image; stopped active Hermes only (0488), existing host snapshot and lease gate |
| `/v1/host/alert` | owner, agent, code, since (UTC timestamp), resolved (boolean) |

Start secrets have a 60-second G12 lifetime. SQL receipts atomically preserve
lost-response retries across service restarts. A different body conflicts.
Replay checks the original runtime bearer, so a newer process start fences the
old receipt even within its original expiry. No Python fencing implementation.
SQLSTATE 40001 and unknown database/transport failures are retryable unavailable.
Named refusals use the contract's closed sanitized vocabulary.

Leases last 20 seconds. W7 must renew well before expiry, release after the
physical stop and cease guarded work on lease loss. Acquire/renew share the
G12 answering-lock order, while SQL transition triggers block handover. Expired
leases permit recovery. Runtime stop withdraws DB authority for an exact epoch.
W5/W8 own native interruption and the owner-authenticated Stop transport.

Alerts deduplicate on agent/code/since and resolve monotonically. This service
stores bounded machine codes and status only. No suitable existing production
operator sink was identified. Operator delivery remains unconfigured. W7 owns
direct Matrix owner notices and their stable transaction IDs.

Verification uses `tests/certify.sh` through the MINI wrapper. It replays the
complete migration chain, runs seeded pgTAP, independent-session SQL tests and
real ASGI→RPC tests. Existing W2 certification runs separately using its retained
command and captures its known Apple-library typecheck limitation.

## Caller deadlines

Only `/v1/runtime/credential/renew` and `/v1/runtime/payment-authority` watch for
disconnects and accept an optional `X-Atum-Deadline-Ms` remaining budget. Send
one decimal integer from 1 through 15000 without leading zeros. Malformed or
duplicate values on these routes return 400. Other routes ignore this header.

In both login modes, disconnecting from a droppable route interrupts a pending
login or database wait. Closing the socket rolls back any open transaction.
A commit already sent cannot be recalled. Other routes ignore disconnects and
the caller header, retaining the bridge's own timeout. A tighter budget uses
`SET LOCAL statement_timeout` so that the payment decision itself takes the
repeatable-read snapshot. The worker checks again after setting the timeout,
before sending the query. Run
`python -m unittest discover -s services/cloud-host-bridge/tests -p test_droppable_cancel.py`
with `ATUM_S1_PG_BIN` pointing to PostgreSQL 17 for the disposable database tests.

## Database sessions

One bridge process uses up to 10 SQL workers by default, leaving five slots
in a 15-slot Supavisor session pool. The cap applies to one dispatcher. Count
all processes, including any rollout overlap, when sizing the deployment.

On 2026-12-20 an established TCP peer acknowledged bytes but stopped answering
PostgreSQL requests. Keepalives and TCP user timeout cannot detect this case.
Each RPC now has one monotonic budget (15 seconds including queue time) shared
by login, statements, commit and rollback. A shorter caller deadline applies
only on the two droppable routes above. Expiry returns retryable 503
`authority_unavailable`. A disconnected droppable caller gets 499.

`sql_wire.py` extends the pinned psycopg 3.3.10 synchronous connection. The
driver owns address selection and nonblocking polling. Its `wait_conn` closes
the login generator on interruption, and `Connection.wait` bounds later I/O.
The worker polls for disconnect every 25 ms during idle wire waits
and closes its own connection on interruption. No other thread
touches the file descriptor. On driver upgrades verify the private
`_connect_attempt` hook and rerun the loopback tests in
`tests/test_sql_session_pool.py` and `tests/test_host_read_login.py`.
The socket budget does not interrupt OS name resolution before dialing.

The 5-second connect timeout, keepalives, 10-second TCP user timeout, UTC
and 4500 ms statement timeout remain in place. This revision also sets
`lock_timeout=4000` and `idle_in_transaction_session_timeout=5000` (ms).

By default every SQL RPC opens its own database login and closes it when the
call ends. That is the behaviour this service has always had and it remains the
default, with one exception (fewer logins for profiled host routes)
described at the end of this section. On 2026-12-19
it produced 19,016 host bridge logins in 28 minutes.

The trusted configuration may set the JSON boolean `sql_session_pool` to `true`
to reuse logins instead. **Leave it off until the deployment topology and a real
Supavisor session-mode pooler have been validated** (see the limits below). Any
value other than a JSON boolean refuses startup. The mode is read once at
startup. To go back, remove the key or set it to `false` and restart. Nothing
switches mode at runtime, and no failed call is replayed or retried in the other
mode.

With `sql_session_pool: true`:

- **At most three sessions per process** (`MAX_SESSIONS = 3`), counting sessions
  being dialed, used, reset or closed. None exists before the first call. With a
  role connection limit of 10 (`deploy/activation/bridge-login.sql`), normal
  operation uses at most 3 slots (7 free) and P = 2 overlapping rollout processes
  need `3 × 2 = 6 ≤ 10`, leaving 4 reserve slots. The bridge does not coordinate
  across processes.
- **The session lifecycle is psycopg's own pool** (`psycopg_pool.ConnectionPool`,
  `min_size=0`, `max_size=3`): one dial at a time, a working check at checkout,
  rollback and `RESET ALL` on return, one unused session closed per 20-second
  sweep (an idle process holds none within 80 seconds), and the pool's one-hour
  maximum session age. `session_pool.py` adds a gate in front of every dial.
  `RESET ALL` (instead of `DISCARD ALL`) resets all session GUCs (`statement_timeout`,
  `lock_timeout`, `idle_in_transaction_session_timeout`, `TimeZone`, `search_path`,
  `default_transaction_isolation`, custom GUCs) while preserving PostgreSQL's
  PL/pgSQL cached plans from migrations `0663` and `0668`. Safe because
  `psycopg_pool` rolls back uncommitted/aborted transactions, `_reset` clears
  `conn.isolation_level = None`, `prepare_threshold=None` disables client-side
  `PREPARE` statements, and `atum_host_bridge` RPCs create no temp tables,
  `LISTEN` channels, or session-level advisory locks (only `pg_advisory_xact_lock`).
- **Dials are demand-driven and cooled down.** A dial starts only while a call
  is waiting for a session. After a failed dial, a failed reset, or a session
  lost under a call, no dial starts for 2 seconds. During a cooldown with no
  session left, calls get the retryable 503 at once. There is no background
  reconnect and no health query.
- **One FIFO queue with bounded admission.** Three SQL worker threads serve calls
  in arrival order. Up to 256 calls may be running or queued; the next one gets
  the retryable 503 immediately (`sql_rpc_overloaded`).
- **One absolute deadline per call** (15 seconds from arrival, queueing
  included). Cancelled and expired work still occupies admission until a worker
  dequeues and skips it or shutdown drains the queue. No new statement or
  commit starts after the deadline. A pool dial borrows a waiting call's
  budget. Expiring that budget alone does not trigger dial cooldown.
- **Each psycopg wait is bounded at 10 seconds**, including the checkout check,
  statements, commit, rollback and reset. If a peer accepts bytes but sends no
  reply, the owning thread closes the session and starts the dial cooldown.
  A shorter remaining RPC budget takes precedence, including during reset.
  When that shorter budget expires during reset, the pool discards the session
  and leaves new dials available to other callers.
- **Every call is still its own transaction** with the same statements, the
  same isolation (`REPEATABLE READ` for the payment decision, the server default
  otherwise), the same libpq liveness settings and the same error mapping.
  Enrollment, floor, credential, binding and decision reads are never cached.
- **Shutdown** closes idle sessions and fences running calls at the next
  statement boundary. A final statement already sent may finish and commit.

Known limits of session reuse:

- A statement already sent cannot be retracted. A lost commit reply is reported
  as retryable unavailable although the commit may be durable. The bridge never
  resends it. The server can continue executing a statement until it notices
  the hangup or its own timeout fires.
- No priority: stop, renewal and payment calls share the queue with reads.
- A session authenticates once. Rotating the database password does not end
  live sessions; restart the bridge to pick up a new `DATABASE_URL`.
- The image pins psycopg and its binary extension to 3.3.10 and psycopg-pool
  to 3.3.4. The build checks `Connection.wait(timeout=...)` and the internal
  `errors._WaitTimeout` exception. The driver upgrade affects both modes.
  Verify ordinary one-login calls in the new image before enabling reuse.
- Not validated: a real Supavisor pooler (`RESET ALL`, session retention and
  its own limits), the deployed image build, production process counts and
  other users of the same role, and representative production load.

Log events carry names only: `sql_rpc_timeout name=…`, `sql_rpc_closed name=…`,
`sql_rpc_overloaded name=…`, `sql_session_dial_failed`, `sql_session_lost`, `sql_session_io_timeout` and
`sql_session_reset_failed`. The `psycopg.pool` logger is limited to errors
because its messages include host, user and database names.

Tests: `tests/test_sql_session_pool.py`. The queue rules run anywhere. The
PostgreSQL cases need psycopg, psycopg_pool and PostgreSQL binaries, and skip
without them.

### Fewer logins for profiled dynamic hosts (direct and pooled modes)

A dynamic host sending `X-Atum-Host-Profile: atum.payment-authority/1` can run
the enrollment read, the next host call and verified follow-ups on one
login/checked-out session (`SQLRPC.host_read`, `SHARED_LOGIN_CALLS`,
`SNAPSHOT_FOLLOWUPS`). In direct mode this cuts logins as shown below; in pooled
mode (`sql_session_pool: true`) it runs the same separate committed transactions
on a single checked-out pooled session (zero new logins and one `RESET ALL`).

| Route | SQL (unchanged, in order) | Logins before | Logins now |
|---|---|---|---|
| `/v1/host/discovery`, `/v1/host/payment-authority/commit`, `/v1/host/company-brain` | enrollments, discovery or commit or company brain | 2 | 1 |
| `/v1/runtime/snapshot`, `/v1/runtime/check` | enrollments, snapshot | 2 | 1 |
| `/v1/host/drain/poll`, `/v1/host/drain/ack` | enrollments, drain poll or ack | 2 | 1 |
| `/v1/host/owner-notice`, `/v1/host/owner-notice/ack`, `/v1/host/alert` | enrollments, snapshot, notice or ack or alert | 3 | 1 |
| `/v1/host/owner-notice/batch` | enrollments, snapshot, k eligible polls | 2 + k | 1 |
| `/v1/runtime/account`, `/v1/runtime/model-selection`, `/v1/runtime/payment-authority` | enrollments, snapshot, requested decision or account | 3 | 1 |
| `/v1/runtime/lease/{acquire,renew,release}` | enrollments, snapshot, lease | 3 | 1 |
| `/v1/runtime/start`, `/v1/runtime/stop`, `/v1/runtime/upgrade`, `/v1/runtime/company-hire-ready`, `/v1/runtime/account/instructions` | enrollments, snapshot, lifecycle or soul write | 3 | 1 |
| `/v1/native-mac/list`, `/v1/native-mac/publish-key`, `/v1/runtime/drive-token` | enrollments, snapshot, list/publish/mint; post-check enrollments, snapshot | 5 | 2 |
| `/v1/runtime/model-key`, `/v1/runtime/account/*mint` | entry/post enrollments + snapshot (+ key check for model/free) shared; DB session returned before outbound HTTP I/O | 4 (6) | 2 |
| `/v1/runtime/google-route/*` | enrollments, snapshot, route check/publish | 3 | 1 |
| `/v1/runtime/matrix-token`, `/v1/runtime/company-turn`, `/v1/runtime/company-health` | entry enrollments + credential check shared; DB session returned before outbound HTTP I/O; post-check enrollments + credential check shared | 4 | 2 |
| `/v1/runtime/guest` | entry enrollments + credential check shared; DB session returned before outbound HTTP I/O; post-check (skipped for `delivery_claim`) shared | 3 (2) | 2 (1) |

`POST /v1/host/owner-notice/batch` takes only `owner` and `agents` (1–64 distinct
canonical UUIDs). Use the single route for `allowance_exhausted`. Each eligible
poll passes a null failure reason and commits separately. In request order,
`data.results[agent]` contains `{ok: true, data}` or `{ok: false, error}`.
Absent bindings return `binding_denied` per agent. A refused poll rolls back
before the next poll. A cross-owner match rejects the batch before any poll.
Host revocation or an outage stops further polls without undoing earlier commits.

- **None of these calls is read-only.** The snapshot (also run by discovery and
  by the drain poll) expires overdue moves. The drain poll also takes the
  owner's transaction-scoped drain lock, may time out drains and may move its
  rotation cursor. The safety property is the dispatch rule below, not
  read-only-ness.
- **Separate transactions.** Each RPC commits before the request checks its
  result and dispatches the next one. Enrollment and snapshot use the server
  default (`READ COMMITTED`). Only the payment decision uses `REPEATABLE READ`,
  with any tighter `SET LOCAL statement_timeout` before the decision query.
- **Same checks.** The request authenticates the host and checks owner access
  before dispatching the snapshot. The follow-up waits for snapshot validation,
  cross-owner and row checks, including the account generation check. A
  request-level refusal releases the login without sending the next RPC.
- **Native Mac shares both of its pairs, never the operation.** The entry pair
  and the fresh post-check pair each run on their own login, through
  `Bridge.host_read`; its `check` hook keeps native Mac's order (host refusal,
  then body validation, then the owner gate) before the snapshot is sent.
  `host_native_mac_list` and `host_native_mac_publish_key` always keep their own
  login, and the post-check comparison after them is unchanged. Only a
  `dynamic is True` bridge takes this path, exactly as the entry-read rule.
- **One deadline for all transactions** when a snapshot has follow-ups,
  including queue time and both checks. Payment also honors a shorter caller
  deadline and disconnect. Two-transaction routes retain per-step budgets.
  A lost commit reply returns a retryable 503. The bridge never resends it.
- **Same bounds.** One request holds one of the 10 SQL workers and one login
  from the enrollment read to the end of the shared call. If the event loop
  gives no answer for a whole budget, the worker closes the login by itself.
- **Other paths.** Headerless requests keep the intervening floor read.
  Static enrollments and routes outside the table keep their existing dispatch.
  Token pulls (`token_pull.py`) always release any pooled DB session before
  outbound HTTP I/O and recheck authority after. `ShellTokenReader` checks
  idle mTLS sockets before sending. Only the read-only `/v1/runtime/model-key`
  request can retry once on a stale reused socket before a response, with the
  same payload and idempotency key. The guest gateway does not deduplicate
  one-shot claims by that header. A lost reply must never replay a claim.

To go back, revert the change: there is no switch. Not validated: a real
Supavisor session-mode pooler, and the deployed image.

Tests: `tests/test_host_read_login.py` (native Mac: `test_native_mac_*`) and
`tests/test_entry_enrollment_read.py` (`SharedLoginEntryTests`). The PostgreSQL cases need psycopg and
PostgreSQL binaries and skip without them. They compare every case with the
plain path and count logins at a loopback relay and in the server log.

## Native Mac and Drive token reads

`/v1/native-mac/list`, `/v1/native-mac/publish-key` and `/v1/runtime/drive-token`
check the host and runtime binding before and after their SQL call. A dynamic
bridge request that sends exactly `X-Atum-Host-Profile: atum.payment-authority/1`
runs no I/O between its entry enrollment read and the first binding check, so
that check uses the host the entry read already authenticated. The request
reads enrollments twice in all: at entry and in the fresh check after the SQL
call. Every snapshot, the SQL call's own host and binding guards, the fresh
postcheck and the error codes are unchanged.

Any other request reads enrollments three times, as before. That covers a
missing or inexact profile header, which adds a floor read and needs a fresh
enrollment read after it, and also static enrollments and bridges without the
profile check. Nothing is reused across requests.

On the default one-login-per-call mode the two native Mac enrollment
read + snapshot pairs also share a login each (5 logins to 3; see the table
above). The statements, their order and parameters do not change. The Drive
token read keeps one login per statement.

Tests: `tests/test_entry_enrollment_read.py`.

## W8 Shell composition

Shell controls are disabled unless the trusted W3 configuration supplies both
`shell_digest` (SHA256 of a separate random Shell credential) and
`supervisor_control` with `ca_file`, `cert_file`, `key_file`, and `peers`.
Each peer is `{computer,incarnation,url}` and must match one configured enrollment.
Every configured host must have exactly one HTTPS peer. These are trusted
operator endpoints; neither request JSON nor a host may choose an endpoint.

Ingress MUST require the dedicated Shell client certificate for `/v1/shell/*`,
without accepting the host/process certificate identity as Shell. The backend
additionally verifies the separate Shell bearer. Keep backend port 8080 private
to that ingress, as for the existing W3 service. This worker has not provisioned
or certified production ingress. Missing config leaves controls at 503.

- `POST /v1/shell/drain` persists a durable asynchronous receipt; it never
  withdraws G12 desired or waits for a physical container stop.
- `/v1/shell/drain/status` and `/timeout` expose bounded progress/terminal expiry.
- `/v1/supervisor/resume` persists an idempotent release command using the same
  owner/request, independent of current runtime snapshots.
- Host-authenticated `/v1/host/drain/poll` and `/ack` carry per-agent generation-
  bound progress and overall completion. Restore prior desired/physical state
  from durable records; re-check fresh authority before any restart.
- `/v1/shell/write` is removed/refused: borrowed tokens remain pull-only.

The exact routes, states, JSON bodies, timeout configuration and supervisor
obligations are in the §13 Q2/Q3 amendments linked below. They supersede the
historical synchronous peer and token-push designs. No production ingress or
private physical worker activation is claimed here.

0459 stores public acknowledgement receipts under the service-only
`stop-target:<owner>:w3-<action>:<requestId>` namespace. These receipts contain no
tokens. Claims commit before host delivery; process crashes cannot cause writer
replay. Old receipts never approve changed host sets or generations.

W3 public receipt encoding is `v1.w3ack.<base64url JSON>`, a typed public record,
not encryption. It satisfies 0459's versioned-envelope storage guard without
storing secrets. Shell's device tickets and secret-bearing results continue to
use their existing AES-GCM custody. Only W3 reads its reserved receipt suffixes.


0461 delivery repair: supervisors POST /v1/runtime/account/mint with the existing host
Authorization, computer/incarnation and contract headers, with exact body
{owner,agent,computer,incarnation,generation}. W3 checks the exact enrollment and runtime
generation before and after reading Shell. The bridge repeats the check even if
the reader fails. A changed runtime binding returns `403 binding_denied`. A
revoked host enrollment returns `403 host_denied`. All five read paths preserve
the original reader failure (normally `503 authority_unavailable`) if the binding
is unchanged or the recheck is inconclusive. The gateway model-key pull
applies one releasable-key predicate, including no `hermes_payer_stops` row, both before
custody opens and as its last read before release. Optional shell_token configuration
contains url (the fixed Shell mint route), ca_file, cert_file and key_file;
absence fails closed. Shell retains sealed custody and returns access-only bytes.
No token push is performed: /v1/shell/write refuses400. The supervisor owns its
local write after its own generation check. Keep G13 unconfigured until N2/N5
private drain/erase integration is certified; this change alone does not enable it.
Self-work slice B (ChatGPT un-carry): `POST /v1/runtime/account/opencode-go/mint` takes the same exact body and the same host,
runtime-generation and binding checks as `/v1/runtime/account/mint`, reads a separate Shell route (optional config `shell_opencode_mint`
with the same url, ca_file, cert_file and key_file; absent fails closed 503 `authority_unavailable`, so the app keeps its other services
and retries) and answers exactly `{state:'disconnected', opencode_go?: <the G13 OpenCode result>}`. A Shell answer with any other key, or a
state other than `disconnected`, is refused whole (503): that route can never carry a Codex or ChatGPT credential across the bridge.
The old `/v1/runtime/account/mint` stays, fenced by the platform per account (a retired account's mint returns no token).
For the Atum Free pilot, configure `shell_openrouter_free_mint` with the same
`url`, `ca_file`, `cert_file` and `key_file` fields. Set its URL explicitly to the
Shell `/api/connections/openrouter-free/mint` route. If the config is absent,
the Free mint returns 503 `authority_unavailable`.
Alerts accept UTC RFC3339 Z and +00:00. Ops monitoring/monitor.py consumes
0460 host_alert_monitor_pending and commits token-free delivery receipts.


The authoritative §13 alignment is retained in
`docs/operations/s2-host-bridge-contract-13-alignment.md` and the shared contract.
Shell drain and resume use the same owner/requestId. 0463 persists the owner
latch lifecycle and per-host/agent acknowledgements; actual physical supervision
is the private lane's responsibility. No G12 desired write occurs. Resume reads
the durable receipt, without requiring a snapshot or matching current epochs.
The retained private encoder (e09adb9c4c) and control (b0c53fc2fc) fixture bytes
exercise request encoding and native durable latch release. Actual asynchronous
poll/ack and bounded physical-stop composition still require private acceptance.

Company specialist readiness uses POST `/v1/runtime/company-hire-ready` with
`{owner,agent,generation}` and the normal authenticated host headers. The bridge
supplies the host digest/computer/incarnation from authentication, checks the
current active/running binding, and invokes `company_hire_host_ready`; success
is the normal versioned envelope with `data:null`. No caller digest is accepted.
Existing Matrix and model-key pulls retain their wire contracts; company model
keys are selected by payer **and agent**. The dark activation tuple and complete
L2 request/response examples are in
[the L1 handoff](../../docs/session-logs/2026-11-24-company-hire-L1-lean.md).
