# `atum.company-channel-rooms/1`: shared manager and plain channel rooms

Status: frozen Team Space T1 provider/consumer contract. It adds no SQL, route
implementation, process, feature flag, deployment, customer access, Matrix room
or Company AI runtime state.

This is the replacement for the historical project-plus-manager-plus-CoS shape.
It does not edit frozen `atum.company-rooms/2`, `atum.company-services/2`, or
`atum.company-channels/1`. New work is keyed by the stable `(companyId,
channelId)` pair from `atum.company-channels/1`; a project association, Matrix
Space, client room ID, cached roster, or knowledge of a Matrix event grants no
authority.

## One fenced manager

There is one globally shared SDK manager identity, device and custody store,
and at most one active fenced process. The assignment fixes the executor,
manager principal and Matrix user, device, assignment epoch, store/custody
generations, session/trust state, role and capability profile. There is no CoS
runtime, company-specific manager, model, transcript/timeline, generic send,
tool, wallet or sandbox capability. The manager cannot impersonate a human.

The controller owns assignment, session and custody. Lease acquire has no token;
renew and release require the exact holder/token pair. A held response has all
term fields while a free response has none. A lease is at most 90 seconds;
every mutating room request carries the server-issued assignment epoch,
holder ID and opaque lease token. A stale term or assignment is refused. Session
creation/rotation is one-shot and the only session response is a narrow secret
channel to the manager. It never contains a refresh token, MAS subject,
credential, private/recovery key, or client-visible session identifier. Custody
is sealed ciphertext only, write-once by generation: `empty` means generation
zero and carries no ciphertext, while `published` requires both a positive
generation and the sealed ciphertext. It is likewise never
available to native clients, models or Matrix events.

## Bounded channel work

The work queue returns cursor-paginated, fair per-company batches of no more
than 100 complete channel work items. Each item
names company, channel, immutable attempt, lifecycle state, current company and
channel generations, the active human roster and exactly one action. It is
fair per company. `nextCursor` continues ordinary work beyond 100. A malformed
single response over 100, provider failure or unavailable page is typed `503`;
it is never truncated or represented as an empty successful page.

The current room plan also carries the channel's trimmed Unicode display name
(1–80 code points) for the Matrix room name. It is presentation, never identity
or authority; the immutable channel UUID remains the binding.

The active roster is the current platform company/channel membership. It has at
most 100 unique human `(principal,userId)` bindings. A removal reconciliation
returns the sorted, explicit `excludedHumans` bindings so the manager can ban
the exact Matrix users. A `reconciled` request repeats their principals as
`bannedHumanPrincipals` only after the manager has banned each named human. Its
policy witness is the digest of the
canonical Matrix policy readback: room version, immutable create metadata,
history visibility, join rule, guest rule and manager/member power levels.
The platform cross-checks the company/channel pair in the generic mutation body
against its route lookup and current authority before accepting it. Matrix membership grants no
Company access. Readmission is a new authority observation and does not restore
prior grants by itself.

Immediately before and after each bounded Matrix reconciliation pass, the
manager sends the closed `room-plan.request` for the exact company/channel pair
and revalidates the full plan. Matrix and PostgreSQL cannot share a transaction:
an authority change racing one pass may cause a temporary invite or ban, but the
pass is never acknowledged and the next current-plan pass must heal it. A
work-list observation is scheduling input, never a durable grant or a substitute
for this current plan.

## Immutable rooms and archive policy

Creation is exactly `new -> unknown -> bound -> ready`. Only `begin_create`
from `new` permits the Matrix create. A timeout or restart stays `unknown`; it
is recovered only by searching exact immutable channel metadata and never
returns to `new`. `bind` accepts the one room and immutable event digest; it
cannot replace it. `ready` is reached only by a reconciliation witness for the
current company and channel generations and exact active roster. A generation
change sends `ready -> bound`, not back to create.

Every new room is plain Matrix v11, with `io.atum.company_channel.v1` metadata,
shared history, invite-only joins, no guests, manager power 100 and member power
0. Archive changes the room projection to `archived_read_only`: the manager
sets posting to read-only while preserving the room and evidence. Restore goes
to `bound` and requires fresh reconciliation; it never makes a stale room ready.

An assignment may have `custodyGeneration:0` before initial custody publication;
trust remains pending and no room may become ready in that state. All normal
responses and errors are `Cache-Control: no-store`. Errors have the
closed `matrix_<kind>` envelope and normalized 400/403/404/409/429/503 status.
They never carry raw provider errors, credentials, custody bytes, session
secrets or client-selectable authority.
