# Company services / v2

Status: frozen data contract for the Team Space TS-1 shared-manager controller
boundary. This pack adds no SQL, route admission, process, flag, deployment, or
production state. It is a new major version over the pinned v1 README because
v1 assumed separate per-company manager and CoS devices. V2 implements the
TS-0 M2 authority model instead: one global shared SDK room manager, with no CoS
runtime in the humans-only release.

## Singleton assignment and bounded work

`GET /api/matrix/v1/cloud/controller/company-services/assignments` returns one
required manager binding on success, not a per-company service list. Absence of
the operated manager is an error rather than an empty-success response. The
binding fixes one executor, manager principal, Matrix user, device, assignment
epoch, session/store/trust state, and provider observation. Its role is exactly
`manager`, model is exactly `shared_sdk_manager`, and capability profile is
exactly `team_space_rooms_only`. `cos`, company-specific manager devices, and
any CoS session/custody/trust/engine are rejected.

`GET /api/matrix/v1/cloud/controller/company-services/projects` is the separate
bounded work projection. It returns at most 100 ordered, unique project work
items for the current manager-assignment epoch. Every item carries the company,
project, immutable attempt, provisioning generation, authority generation,
audience epoch, and current action. Work is scheduled fairly per company so one
tenant's MAS or reconcile failure cannot block another. Overflow is `503`; the
controller never truncates and never interprets provider or transport failure
as an empty page. A `200` response with `projects:[]` means a fresh successful
observation with no current work; provider, transport, and page failures use the
typed `503` response instead.

Project uniqueness and deterministic ordering are normative SQL/runtime
conformance requirements. The generic contract-pack checker proves whole-object
uniqueness, bounds, and assignment-epoch agreement, but cannot express
uniqueness by `(companyId, projectId)` or array ordering. Later TS-1 acceptance
must exercise those two properties against PostgreSQL and the controller.

The existing controller Bearer credential and `X-Atum-Controller` authenticate
all routes. Cookies, browser Origin, query identity, and
`x-atum-company|owner|agent` headers remain forbidden. Controller identity and
the singleton manager binding are server-derived. Echoed epochs, holder IDs,
lease tokens, store generations, and custody generations are compare-and-set
observations only; they cannot grant authority.

## Lease and reassignment fencing

`POST .../{executorId}/lease` acquires, renews, or releases the single active
manager term. A held response binds exact executor, holder, opaque lease token,
lease generation, assignment epoch, acquisition time, and expiry. Terms are at
most 90 seconds. Replaying acquire never replaces a live term. Renew/release
require the exact holder and token; stale assignment epochs or lease terms are
`403`. No engine starts or mutates Matrix without a current held term.
Room `begin-create`, `bind`, and `reconciled` requests in
`atum.company-rooms/2` carry that same holder and token, and the platform must
prove the term is current for their manager-assignment epoch before either a
Matrix or SQL effect.

Manager reassignment is `active -> draining -> released`. The old assignment
epoch is fenced before release, and an old process exit cannot stop its
replacement. There is at most one active fenced process and one stable shared
manager identity.

## Session, custody, and trust

`POST .../{executorId}/session` begins `create` or `rotate` for the current held
term and store generation. Create is one-shot. Rotate requires a known active
session. A pending operation refuses changed replay; provider timeout or process
restart never authorizes another create. The successful response is a narrow,
`no-store` secret channel containing a one-time access token only after the
server has committed the session. It contains no refresh token, MAS subject,
operator credential, or recovery material. Expiry must be after issue and no
later than one hour plus five seconds. The token is never stored in company
state, logged, returned by ordinary projections, or exposed to desktop, models,
sandboxes, or room events.

`POST .../{executorId}/custody` reads or publishes only a sealed base64url
ciphertext envelope under the current lease, assignment epoch, and store
generation. Initial publication is generation-CAS and write-once. Exact known
ciphertext replay is idempotent; a changed envelope is `409` and never
overwrites the recovery identity. Plaintext recovery keys are never stored or
returned. A missing or corrupt store after trust becomes
`recovery_needed`, not a fresh identity.

`POST .../{executorId}/trust` reports `active` or `recovery_needed` for the
current held term. Active trust requires an active committed session, the exact
store generation, and custody generation at least one. `recovery_needed`
immediately prevents readiness. `providerState` appears only on the assignments
projection; it is deliberately absent from lease, session, custody, and trust
responses so a stale lifecycle response cannot refresh provider observation.

Session state is
`creating -> active -> rotating -> active`, with explicit
`creating|rotating|active -> revoking -> revoked` and operator-reviewed
replacement. Trust is `pending -> active`, can fall to `recovery_needed`, and
returns to pending only through replacement. Custody is `empty -> published`;
published accepts only exact replay. Store and custody generations fence every
recovery transition. Explicit self-loops freeze same-input acquire, session,
trust, and custody replay as state-preserving transport idempotence; they do not
permit changed replay or grant a new term.

## Secret directions, retries, and errors

Normal assignment/project/trust projections contain no token, session ID, MAS
subject, sealed ciphertext, recovery key, credential, or private key. Lease
responses may contain only the opaque lease token. Session success may contain
only its one-time access token. Custody responses may contain only sealed
ciphertext. These are distinct directions in `contract.json`; widening one does
not widen another.

Same-input replay returns current state. Changed replay at a consumed create,
binding, session, or custody point is `409`. Stale assignment/lease/store fences
are `403`. Product quota is `429` with `Retry-After`; projection overflow or
provider unavailability is `503`. Other statuses are `400 invalid`, `404
not_found`, and `409 conflict`. The `error.response` message freezes the
normalized HTTP status, `Cache-Control: no-store`, optional bounded retry delay,
`matrix_<status>` body, and bounded reason for `400|403|404|409|429|503`.
Successful responses are also `no-store`. Neither path exposes a raw exception.
`unavailable` cannot refresh the last successful provider observation;
`withdrawn` stops immediately without hiding other work.

## Compatibility, lineage, and release hold

The Company C1 snapshot and native room projection remain unchanged. V2 is a
controller-only prerequisite and does not create a second desktop chat surface
or a Company AI surface. The shared manager has no content/timeline/generic-send
API and cannot impersonate a human.

This pack freezes allocation only: 0174 is re-authored for room audience state;
0195 converges service/manager authority without requiring 0173 artifacts;
0196 owns removal/readmission; 0197 owns provisioning/projection and manager
assignment. 0175 is deferred, 0176 is retired, and parked donor bytes are not
cherry-picked. The later migration rehearsal must converge a fresh lineage
where 0173 ran and a production-shaped lineage where it did not to the same
catalog fingerprint.

Rollback disables code, route admission, and flags first. Additive authority,
custody, and uncertain external-effect rows remain until reconciliation; an
unknown create, session, or removal is never deleted to manufacture a clean
rollback.

SQL, controller/runtime wiring, manager process activation, flags, deployment,
customer access, and Company AI remain on hold until cloud v1 has a retained
operated-controller receipt and both v2 packs are merged. Later acceptance still
owes real PostgreSQL contention, pinned MAS/Synapse lifecycle and raw-client
tests, restart after more than one hour, crypto recovery, tenant isolation and
load, removal/Megolm timing, five-locale desktop behavior, and an owner
walk-through. This pack makes no removal-duration promise.
