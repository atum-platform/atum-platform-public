# Atum agent capabilities / 1 — implementation contract

Owner authority: the approved Atum app plan
`docs/plans/2026-10-11-agent-capabilities.md`. This additive pack does not change
the frozen cloud-execution, Store, Apps, or agent-home packs. Source only; no
production activation or migration application is implied.

## Shared authority

An origin is a stable agent principal, never its display name or a runtime's
claimed role. The active default assistant (`is_default`) is Main. The backend
derives owner and origin from authenticated execution authority and rechecks
current ownership, participant state, and role on every operation. Owner-only
credentials, purchases, Main assignment, and consent are not agent operations.

Canonical profile/definition revisions remain in the existing assistant store.
Runtime files are projections, with pending local edits preserved on conflicts.
Peer tasks execute with the target's own grants; a Main handoff grants no Main
role or source-agent credentials to the target.

## D1: read-only discovery

`GET /api/matrix/v1/cloud/controller/executors/{executorId}/discovery/{store|apps}`
uses the existing controller credential and executor binding. No body or query
is accepted. Browser cookies, Origin and caller-supplied principal headers are
refused. Only a live, active/trusted cloud-agent enrollment is eligible; owner
readers cannot use this route. Both MAS participants must remain active.

The server derives the owner and calls the existing Store catalog or Apps
catalog adapter. It rechecks the execution binding before returning the result.
The response envelope is `{executorId, agentPrincipal, catalog, result}`. Its
Store `result` is the existing `{items}` public projection, including
ownership and current offer/renewal terms. Its capability declaration is a
fixed server constant, not a caller-selected grant. Apps `result` is the existing
`atum.app-catalog/1` projection. Neither path reads private skill bodies,
conversation content, issues launch credentials, installs, buys, hires, renews,
or cancels anything. Source failure is an explicit non-200 response, not `[]`.

Mac discovery uses the same existing owner-authorized catalog adapters through
the trusted host. Model requests are bound to the live session and turn; they
cannot select an owner, origin, credential, or arbitrary URL.

Search is a bounded case-insensitive filter over current public listing copy,
not a new search service. Search results retain exact listing identifiers,
requirements, current offer, ownership/install state and an Atum destination.
Inspect requires an exact identifier from the catalog. A returned destination
is not a receipt that a UI opened. Cloud returns a destination without claiming
to navigate a Mac. Purchase and installation remain explicit owner workflows.

## M1: canonical agent profiles

`POST /api/matrix/v1/cloud/controller/executors/{executorId}/profiles` is a
closed `list | read | update | avatar` contract. The controller credential and
live executor establish the origin. The backend derives its owner and current
`is_default` role; request bodies cannot name an owner, claim Main, promote an
agent, provide credentials, choose a model or skills, or approve spending.

Every active agent may read and update its own name and SOUL. Current Main may
also read and update an active sibling owned by the same person. `update` is
fenced by both canonical revisions and changes only fields present in the
request, preserving model, reasoning, skills and avatar. Avatar mutations use a
dedicated native/controller route and the existing assistant row plus
`atum-avatars-v1` object store. The route derives the owner from MAS or the live
controller credential, accepts no role claim, and rechecks self/current-Main
authority in the same database transaction that reserves or clears the photo.
Principal-owned reservations share the existing upload ledger; a later
reservation/removal makes an earlier completion a revision conflict. Matrix
profile media is not an assistant identity authority.

The desktop crop editor is the owner-facing preparation surface. It re-encodes
only the selected square before upload, so uncropped pixels and source metadata
do not enter the canonical object. Model calls accept a prepared JPEG, PNG or
WebP of at most 2 MiB and remain subject to the same authorization.

The response is either a closed semantic error or one envelope bound to the
executor and authenticated origin. Agent names, avatars and definitions remain
in their existing canonical stores; this slice adds no duplicate profile table,
role history, policy engine or instruction blob. UI stars are a presentation of
the current canonical `is_default` value and confer no authority.

## C1: named-agent tasks

`atum_agent_tasks` is a service-gated tool for `start | list | read | stop |
steer`. It is distinct from temporary Hermes subagents. A task uses one hidden,
plain Matrix room with an immutable owner/origin/target/task/deadline binding and
an owner-signed mutable current-Main coordinator pointer. The current Main can
inspect and control owned tasks; an ordinary agent can inspect participating
tasks and control tasks it originated. The role is rechecked from the canonical
assistant roster on every model operation and at claim/dispatch.

Matrix is transport and recovery log only. The target claims the existing
invocation ledger through its own executor and runs with its own lease, model
grant, billing, tools, permissions and Hermes home. A task deadline is at most 30
minutes and caps the invocation/model grant. Duplicate Matrix delivery reuses the
same owner/task ledger row. Accepted, running and terminal events come from the
target. Stop and steer receipts confirm message delivery, not execution state.

Main reassignment does not change immutable task identity. The authenticated
owner account writes the new coordinator state, invites the replacement and
removes demoted or unexpected live members. New claim/dispatch calls prove that
coordinator against the current default assistant. The durable ledger keeps the
original claim binding for audit, while completion/publication may recover it so
a role change cannot destroy an already executed result.

This adapter does not add a public A2A listener or change existing meeting/group
paths. It keeps A2A-like task lifecycle semantics on Atum's authenticated Matrix
transport and reuses the existing execution authorities.

## Required proof

Exercise authenticated cloud discovery and Mac turn-bound requests with real
catalog bytes. Test revoked/wrong-controller/owner-reader/unknown-provider and
account/turn-change refusals, honest empty versus unavailable states, exact
offer/ownership projection, and absence of acquisition/launch calls. Tool
schemas and cached prompt prefixes do not depend on changing catalog data or
presence. Existing Google-derived-data egress restrictions remain in force.

For M1, exercise ordinary self edits, Main sibling edits, stale-revision
conflicts, demotion between calls, cross-owner/missing targets, participant and
executor revocation, exact result validation, canonical avatar reserve/complete/
clear and superseded-upload conflict, and preservation of model/reasoning/skills.
Mac and cloud turn transport must abort outstanding changes when the originating
turn ends.

For C1, exercise start/claim/dispatch/complete/publication through local and cloud
targets, duplicate delivery, queue pressure, offline recovery, stop, steer,
deadline, current-Main reassignment before claim and after execution, stale-Main
refusal, unexpected-member removal, target-owned billing and Google-derived-data
exclusion. A role change must neither resurrect a demoted coordinator nor discard
an already executed result.
