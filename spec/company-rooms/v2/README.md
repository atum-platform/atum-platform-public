# Company project rooms / v2

Status: frozen data contract for the Team Space TS-1 controller boundary. This
pack adds no SQL, route admission, runtime process, feature flag, deployment,
or production state. It replaces the v1 per-company manager/CoS operating
assumption with the TS-0 M2 decision: one shared, fenced SDK room manager and a
reserved-only CoS identity.

The historical v1 README is pinned by `contract.json`. V2 is a new major wire
version because its authority model is intentionally incompatible with v1.
Consumers must not infer v2 from v1 payloads or silently fall back to the v1
room event.

## Route and identity boundary

`POST /api/matrix/v1/cloud/controller/company-rooms` accepts exactly one v2
envelope for `plan`, `begin-create`, `bind`, or `reconciled`. The existing
controller Bearer credential plus `X-Atum-Controller` authenticates the caller.
Cookies, browser Origin, query identity, and `x-atum-company|owner|agent`
headers remain forbidden. The platform derives the current controller and all
service identities. The request may echo server-issued attempt and generation
values only as compare-and-set observations; they never grant authority.

The manager Matrix user, reserved CoS principal/user, controller identity, and
current SQL authority are never client-selected. A mismatch in an echoed
attempt, provisioning generation, authority generation, audience epoch, or
manager-assignment epoch fails closed with `403`. Changed input under an
already-consumed idempotency point is `409`.

## M2 manager and room policy

There is one stable shared SDK manager user, one server-custodied device and
crypto store, and at most one active fenced manager process. The manager is not
a model, human, personal assistant, app bot, or company-owned runtime. It has no
transcript, timeline, generic-send, model, tool, wallet, or sandbox interface.
Its queue is bounded and fair per company, and its logs contain no room content,
credential, session, recovery material, or crypto plaintext.

Every room is Matrix room version 11 with immutable
`io.atum.company_project.v2` create metadata, Megolm encryption, joined history,
invite-only joins, and guests forbidden. The shared manager alone has power
100. Humans and the reserved CoS have power 0. `cosJoined` is always false in
this humans-only release: v2 creates no CoS device, session, custody, trust,
engine, join, or Megolm rotation. Company AI remains Phase E.

SQL company/project membership is authoritative. Matrix membership, a cached
roster, Matrix Spaces, payment, or a room event never grants company content
access.

## Operations

`plan` returns the current immutable attempt, five fences
(`attemptId`, `provisioningGeneration`, `authorityGeneration`, `audienceEpoch`,
and `managerAssignmentEpoch`), exact active project-member bindings, room-create
state, and current reconciliation witnesses. Bindings are capped at 100,
principal-unique, and sorted by principal byte order. A roster or generation
change during bounded MAS resolution (maximum eight in flight) returns `403` so
the controller fetches a fresh plan. Failure remains an explicit `failed`
projection; it is never an empty-success page.

`begin-create` consumes the one create authorization. The first accepted call
may return `createAllowed:true` and moves `new -> unknown`; a same-input replay
returns `false` and the current state. `unknown` never returns to `new`.
Timeout, process restart, or a lost provider reply never authorizes a second
create. Recovery searches by the exact manager and immutable v2 metadata.
Absent or ambiguous recovery remains unresolved. An operator may abandon the
attempt only after repeated exact-manager absence checks across the documented
grace window; that remedy is not exposed by this route.

`begin-create`, `bind`, and `reconciled` are manager mutations. Each request
must carry the current server-issued `holderId` and opaque `leaseToken`, and the
platform proves that held term is still bound to `managerAssignmentEpoch`
before any Matrix or SQL effect. `plan` remains read-only. A stale term or a
caller that is not the current holder fails with the typed `403` response.

`bind` records the single room only after the controller validates the actual
immutable create event and policy and supplies their digest. Same-input replay
returns the current binding. A different room or digest is `409`; binding never
replaces an existing room.

`reconciled` records a manager-only witness after the manager has removed or
banned stale recipients, reconciled the exact current human bindings, rotated
the outbound encrypted audience, re-read the room policy and audience, and
proved future-delivery exclusion. It echoes the five current fences plus exact
bindings and audit digests. CoS join or CoS rotation is not part of v2.
`ready` is possible only when the room is bound and both reconciled generation
witnesses equal the current authority generation and audience epoch.

## State, retries, capacity, and errors

The room create state is `new -> unknown -> bound`; `unknown -> unknown` is the
only begin replay. The audience witness alternates between `stale` and
`reconciled`. The project projection is
`not_provisioned -> provisioning -> reconciling -> ready`, with explicit
`failed` and same-attempt resume. An unbound projection has `roomId:null`; a
bound projection has a concrete room ID. `reconciledAuthorityGeneration` and
`reconciledAudienceEpoch` may never exceed their current values.

Member projections refuse above 100; they never truncate. The overflow fixture
rejects an invalid success payload; the actual transport result is the typed
`503 matrix_unavailable` envelope. Product quota failures are `429` with a
bounded `Retry-After` value; provider/page capacity or unavailability is `503`.
Other wire errors are typed `400`, `403`, `404`, and `409` envelopes. The
`error.response` message freezes the normalized HTTP status, `Cache-Control:
no-store`, optional retry delay, `matrix_<status>` body, and bounded reason.
Successful responses are also `no-store`. Neither path exposes raw exceptions,
MAS subjects, credentials, sessions, recovery material, or tokens.

Principal uniqueness and byte-order sorting are normative SQL/runtime
conformance requirements. The generic contract-pack checker can prove whole
object uniqueness and the bounds above, but cannot express uniqueness by one
nested field or array ordering; later TS-1 acceptance must therefore exercise
those two properties against PostgreSQL and the controller implementation.

## Compatibility, lineage, and release hold

The Company C1 snapshot remains unchanged and continues to expose project
`collaboration:not_provisioned`. The native room projection stays the separate
route frozen by `atum.team-space/1`; this controller pack does not replace it.
The v2 schema version and `io.atum.company_project.v2` event make old consumers
fail closed instead of parsing v2 as v1.

This pack freezes allocation only: 0174 is re-authored for the audience epoch,
reconciled Matrix-user map, and room-controller v2 base; 0195 converges service
authority; 0196 owns removal/readmission; 0197 owns provisioning/projection and
manager assignment. 0175 is deferred, 0176 is retired, parked donor bytes are
not cherry-picked, and 0195 may not require 0173 artifacts. Both the fresh
lineage where 0173 ran and the production-shaped lineage where it did not must
later converge to the same catalog fingerprint.

Rollback disables code, route admission, and flags first. Additive authority
and uncertain external-effect rows are retained until Matrix state is
reconciled; an uncertain create or removal record is never deleted to
manufacture a clean rollback.

SQL, controller/runtime wiring, flags, deployment, customer activation, and
Company AI remain on hold until cloud v1 has a retained operated-controller
receipt and both v2 packs are merged. Later TS-1 through TS-4 acceptance still
owes PostgreSQL contention, pinned Synapse/MAS raw-client permission attacks,
restart and crypto recovery, tenant isolation, removal/Megolm measurement,
five-locale desktop behavior, and an owner walk-through. No removal-duration
promise is made by this pack.
