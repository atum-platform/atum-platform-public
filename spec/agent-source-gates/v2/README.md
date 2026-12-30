# Account source gate authority — additive v2 write profile

0427 extends the existing account-keyed `atum_private.agent_source_gates` table and
`atum.agent_source_gates_write(owner,agent,input)`. The frozen v1 pack remains unchanged.
Shell PUT `/api/matrix/v1/agents/{assistantId}/source-gates` accepts both profiles;
GET defaults to v1; `Atum-Source-Gates-Profile: 2` selects the additive v2 read. The route resolves the assistant ID to the authenticated owner's
active agent principal. SQL rechecks that relationship. There is no new consent wall.

V2 input (closed object, 4096-byte limit):

```json
{"profile":"atum.agent-source-gates/2","requestId":"04270000-0000-4000-8000-000000000001","expectedRevision":0,"mode":"narrow","mergeId":"04270000-0000-4000-8000-000000000002","gates":{"google":true,"folders":true,"messages":false,"browser":true,"location":true,"team_spaces":true}}
```

`mode` is `set` or `narrow`. `mergeId` is optional and allowed only with `narrow`.
All six gate keys are required booleans. Unknown keys are rejected. Successful writes
return `{profile:"atum.agent-source-gates/2",revision,gates}`; stale writes return
`{profile:"atum.agent-source-gates/2",error:"revision_conflict",current:{profile,revision,gates}}`
and HTTP 409. Request ID reuse with different bytes conflicts. Revisions are safe
nonnegative integers; exhaustion aborts atomically through the existing table constraint.

Every v1 write and every non-import v2 narrow write applies logical AND with the current map.
This applies to legacy rows too: **only explicit v2 set may enable sources**. V2 writes
mark `authority=account`. Authority initialization advances revision, including an
all-on seed. Previous explicit false values survive a narrow seed; an absent row is
created rather than interpreted as proof that no device opted out. The old reconciler
keeps retrying; each retry remains narrow-only regardless of the authority column.
This is an accepted coordinator deviation from the original legacy-row compatibility
plan: privacy-safe narrowing applies before account takeover too. Old Macs cannot
re-enable cloud-sweep sources until a D1 explicit v2 set. Apply 0427 in the same
window as the D1 desktop release, not earlier.

For the one-time local opt-out import, D1 supplies an installation-stable `mergeId`.
The server records `(owner,mergeId)` only after successful CAS. Retrying a completed
merge returns the current map without merging again, even after later explicit sets
or other writes. A CAS conflict does not consume the receipt. The same installation
merges independently on account B. D1 must keep its marker per account, seed before
remote reads/explicit settings writes, discard outstanding work on sign-out/account
switch, and never send account A's local snapshot as B's opt-outs.

**Q1 coordinator decision (2026-11-09): Settings wins after takeover.** Read v2 first.
Merge behavior depends on the account authority at the time SQL processes the write:

- **Before takeover** (absent/legacy authority), an eligible first import narrows:
  returned gates are the logical AND of the current account map and the submitted
  local map. A verified device already recorded as a legacy narrower skips this
  import even on a legacy row, because its opt-outs were already uploaded.
- **After takeover** (`authority=account`), account Settings win. A v2 `narrow` with
  a **new mergeId** and matching expected revision returns the **current account
  gates with HTTP 200**, unchanged, and consumes the merge receipt. It does not AND
  the local map again. This also applies to a fresh installation. A stale expected
  revision still returns the documented 409 conflict without consuming the receipt.
- **Old-version v1 writes still only narrow**, regardless of authority. Successful
  true→false transitions are recorded as narrowing provenance, as described below.
  Non-import v2 `narrow` (without mergeId) still applies AND; explicit v2 `set` owns
  the account choice and is the only write that can enable sources.

D1 skips local imports when the v2 read reports `authority=account` and never runs
the old reconciler after upgrading. It sends a one-time v2 narrow/merge acknowledgement
with its Matrix proof even when skipping import (it can submit the current account
gates). This clears that verified device's narrowing records, including on a
completed-receipt replay. An explicit v2 `set` clears all narrowing explanations
because Settings now owns the choice, even if Settings intentionally leaves a source off.

**A successful merge reply is final, even when it overrides local opt-outs.** D1 must
apply the returned account gates and mark the account's merge complete. Compare them
with the submitted local opt-outs and surface any overridden local opt-outs to the
user so they can review them in Settings. A 200 is not a failed save merely because
returned gates differ from the local map: do not retry to force those opt-outs, send
a compensating narrow/set, or allocate a new mergeId to bypass account Settings.
Never reuse a completed mergeId for a new opt-out. Subsequent deliberate Settings
changes use a fresh requestId and explicit v2 `set`. A transport retry of the same
unfinished request may replay its existing mergeId; once a successful reply arrives,
mark merged and stop. Completed-receipt replay returns the current map without
merging again.

D1/U1 must show per-Mac status when a stale Mac re-narrows a gate after a D1 set,
including “an older Mac keeps this off — update it”, rather than implying the account
choice succeeded and will remain on. Include a D1 vitest case running the actual old
reconciler against a narrow-only server: verify its mismatch/refusal handling,
the existing retry/backoff without a tight loop, idempotent retries, and that stale
on values never widen the account map. The reconciler continues retrying; do not
assert that it stops after a fixed number of attempts. This installed-reconciler coverage is a D1 obligation, not evidence
already supplied by the platform SQL/handler tests.

## V2 owner read and legacy narrowing provenance

Select v2 GET on the existing route with `Atum-Source-Gates-Profile: 2`. Shell invokes
service-only `atum.agent_source_gates_read_v2(owner,agent)`. The response is:

```json
{"profile":"atum.agent-source-gates/2","revision":4,"authority":"account","gates":{"google":true,"folders":true,"messages":false,"browser":true,"location":true,"team_spaces":true},"narrowingDevices":{"google":[],"folders":[],"messages":[{"deviceId":null,"deviceServiceId":null,"deviceName":null,"narrowedAt":1800000000000}],"browser":[],"location":[],"team_spaces":[]}}
```

All six per-source lists are present. Each entry records an actual true→false
transition from a successful v1 write, with server-clock epoch milliseconds.
Already-off writes, CAS conflicts and idempotent retries do not add devices or refresh
the timestamp. Metadata is owner-scoped; it is not a permission or an authorization
revision. Refresh the read to observe metadata changes even when gate revision is unchanged.
The write replies remain their original v1/v2 snapshots/conflicts; they do not include
these read-only fields. V1 GET and PUT bodies/replies retain their existing shapes.

The private record stores the verified Matrix device ID when available. Shell accepts
optional `X-Atum-Matrix-Authorization: Bearer <this device's Matrix access token>` on
PUT and reuses `currentMatrixDevice` to introspect it against the same owner/issuer.
Only that server-derived device ID is passed to the service-only device-write RPC;
body fields and claimed device-ID headers are never attribution. The v2 read resolves
an active, owner-matching device-service row to its service ID and display name when
one exists. Do not render a raw device ID as a Mac name.

**Accepted coordinator limitation:** unchanged v1 clients send only an OpenID bearer;
there is no reliable per-Mac identity across token rotation. Their entry has null
device ID/service ID/name and means **unknown older Mac**. Do not guess a name or
attribute it to the only online Mac. A v2 sync clears its own *verified* record only;
it cannot identify which unknown old writer upgraded. Unknown records remain until
an explicit v2 Settings set clears them. Other verified Macs' records remain until
those Macs sync v2 or Settings replaces the choice. D1/U1 show the generic older-Mac
line for unknown entries and name a Mac only when the platform supplies a verified
registry match. No credentials, bearer hashes or user-supplied names are retained.

## Remote read/release authority (D1 and X1 integration requirement)

Service-role-only RPC:
`atum.agent_source_gate_authority_read(p_owner uuid,p_agent uuid,p_gate text,p_expected_revision bigint default null)`.
Returns the closed object `{profile:"atum.agent-source-authority/1",ownerPrincipal,agentPrincipal,gate,revision,allowed}`.
`gate` must be one of the six map keys. This grants no OS permission or execution grant.
The existing eligible owner/agent check always runs. Owner and agent are derived from
the verified request/grant, never a source-tool payload.

Use a fresh READ COMMITTED RPC before a remote read (expected revision null). Require
an exact response matching the verified owner, agent and requested gate, and `allowed===true`.
Capture its revision. **Immediately before releasing any tool result**, issue another
fresh RPC with that captured revision and the same owner/agent/gate. Release only if
allowed is still true; otherwise abort/drop buffered data. Any intervening gate change,
including off then on, invalidates the captured revision. No 60-second cache exception
is adopted. Do not run the check in a retained/repeatable-read transaction. Missing RPC,
malformed response, timeout, transport failure, sign-out or account switch means drop;
never fall back to the v1 default-on projection or a cached success.

Reads are denied unless the row has account authority, the requested gate is true,
and `atum_private.agent_source_remote_control.enabled` is true. That private singleton
defaults false and is inaccessible to API roles. The coordinator may enable it only
when D1 and X1 implement both checks and U1's disclosure has shipped **before any new
data movement**. Applying 0427 itself enables no remote read. D1/X1 remain later slices;
0427 supplies the contract, not their runtime enforcement.

For a temporary remote-read switch off→on cycle, set `enabled=false` and commit,
stop dispatch, drain/cancel **all** in-flight reads and buffered results, then re-enable
and resume fresh reads. The global switch does not advance the returned gate revision:
an old read spanning off→on could otherwise pass its release check. Fresh authority
checks alone do not replace this drain requirement. Keep the switch off if draining
cannot be confirmed; do not reuse pre-disable results after re-enabling.

## Authenticated HTTP transport and fleet integration

The native authority route is POST `/api/matrix/v1/agents/{agentPrincipal}/source-authority`
with native account bearer plus same-account `X-Atum-Matrix-Authorization` proof;
body exactly `{gate,expectedRevision}`. The controller equivalent is POST
`/api/matrix/v1/cloud/controller/executors/{executorId}/source-authority` under the
existing controller credential, with `{gate,expectedRevision,grant}` where grant is
the original signed TurnGrant envelope. Both derive owner principal from authenticated
state, never a client user ID, and return the exact authority reply above. No service
credential goes to a Mac/model. The controller START must occur after target selection
and grant issuance, before Execute; RELEASE uses the captured revision and same grant.

Optional fleet facts extend the existing owner device registry/list. The pinned
canonical contract, ownership/freshness and controller writer are in
`spec/device-fleet/v1`; full X1 wiring and remaining activation gates are recorded in
`docs/session-logs/2026-11-09-cloud-only-0427-x1-handoff.md`. Neither fleet availability
nor an HTTP 200 bypasses the global disabled gate or `allowed:false`.

## Rollback

Disable remote reads first: set the private control `enabled=false` and commit;
stop/drain X1 remote source dispatch and ensure final release checks remain fail-closed.
Then run `supabase/rollbacks/0427_agent_source_gate_authority.down.sql`. It locks the
control table and refuses if enabled, or if the writer differs from the reviewed 0427
body. It marks authority inactive and restores the exact production v1 writer. Gate
rows, opt-outs, revisions and merge receipts remain. The control constraint prevents
remote reads being re-enabled after rollback. Legacy v1 writes can re-enable gates
again; the remote authority RPC remains denied. That denial does not cover all cloud reads:
`agent_source_authority_snapshot` reads gates directly for cloud sweeps, including
Google/Folders/Team Spaces, without the new remote-read switch. After rollback an
old Mac can therefore re-enable those sweep sources despite a prior account opt-out.
**Rollback after D1 ships requires coordinator/owner sign-off** accepting that exposure;
disabling X1 remote reads alone does not remove it. A possible later reviewed rollback
target could keep account-authority rows narrow-only while restoring legacy-row v1
semantics; that target is not implemented by this down file.

Reinstalling 0427 after rollback requires a reviewed forward migration (the original up intentionally refuses duplicate columns).

Apply migrations in number order **0424 → 0425 → 0426 → 0427**, with 0425/0426
flag off under their own gates. Apply 0427 in the **same window as the D1 desktop
release, not earlier**; deploy the additive Shell handler after 0427, and release
D1 + U1 disclosure in that window before X1 activation. P2's Shell resolver and 0428
follow X1. No function overlaps with
0425/0426: 0427 replaces only `atum.agent_source_gates_write(uuid,uuid,jsonb)` from 0342.
The common I1A lock ceiling must resolve to the maximum assembled migration number.
