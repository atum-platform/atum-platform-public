# `atum.team-space/1`: the humans-only company workspace

- **Lane:** D-TS, TS-0.
- **Provider:** Atum platform company workspace/room authority and the operated Matrix room manager.
- **Consumers:** the cloud services controller and the Atum desktop company workspace.
- **Status:** pin-ready candidate. It becomes frozen only when this pack merges. It adds no SQL,
  route, runtime, flag, deployment, or production state.
- **Checked by:** both independent data-pack checkers:
  `python3 spec/_tools/contract_pack.py spec/team-space/v1` and
  `node spec/_tools/contract_pack.mjs spec/team-space/v1`.

This pack is the TS-0 seam between the already merged Company C1 source and the later TS-1 through
TS-4 build. It versions the source contracts without changing their files in place:

| Profile | Frozen outcome |
|---|---|
| `company-workspace/1.1` | Removal finishes at `removed`; old project grants are cleared; readmission needs a fresh invitation; the last active admin remains protected. |
| `company-rooms/2` | The permanent create event is `io.atum.company_project.v2`; the server-held manager alone has power 100; room audience epochs and the reconciled Matrix-user map belong to D-TS. |
| `company-services/2` | Provisioning is idempotent and resumable; status is visible; placement/reassignment is fenced; no CoS engine exists before company AI is enabled. |

The base README bytes are pinned in `contract.json`. They remain historical source contracts; this
pack is the first cross-profile product contract and wins where it explicitly changes them.

## Permanent room authority

TS-0 selects M2: one shared SDK manager. SP-2 rejected M3 on the pinned Synapse 1.162/MAS 1.26
canary: application-service registration, device creation and legacy-user adoption worked, but an
application-service-authenticated `/sync` returned HTTP 500 `M_UNKNOWN`, so the standard
matrix-js-sdk engine could not reach `PREPARED`. The reviewed canary gate stopped the remaining
cells. M1's per-company manager engines are not a public option.

The M2 manager is one stable, dedicated Matrix service user with a server-custodied device,
rotating MAS session and durable crypto store. It runs as one active fenced process on the
always-on cloud services host alongside the company-services controller; it is not a model, human,
app bot, or CoS. It may create project rooms and send only the membership/power/state events needed
to reconcile them. It cannot masquerade as a human, remains subject to operated rate limits and
never receives a personal or company wallet. Its session and crypto custody never enter the
desktop, a model runtime, a sandbox, or a room event. The stable Matrix user is permanent room
metadata; host placement, process lease, session and device rotation are not.

M2 is a cross-company trust boundary. It exposes no transcript, timeline, model, tool, or generic
send interface; logs exclude room content, credentials and crypto material. Its work queue is
bounded and fair per company so one company's MAS/reconcile failure cannot block another. TS-2 must
prove that isolation and recovery of the dedicated encrypted store before activation.

Every room is Matrix room version 11 with Megolm encryption, joined history, invite-only joins and
guests forbidden. `m.room.create` carries immutable `io.atum.company_project.v2` metadata naming
the company, project, manager Matrix user, and the reserved CoS principal/user. The manager alone
has power 100. Humans and the CoS have power 0. The CoS is not joined while the team space is
humans-only; company AI is a later release.

No Matrix Space, client-created room, cached roster, payment, or room membership is company content
authority. SQL company/project membership plus the current authority generation remains canonical.

## Provisioning and member-visible state

Creating a company creates one immutable, resumable provisioning attempt. Members see
`provisioning`, `ready`, or `failed`; failure is never rendered as an empty or ready team space.
Retry resumes the same attempt and cannot create a second manager binding, CoS reservation, or room.
Project-room reads distinguish `not_provisioned`, `provisioning`, `reconciling`, `failed`, and
`ready`. Only `ready` carries a room ID.

These are three related but distinct views. The durable job uses
`queued|provisioning|failed|ready`; the member status renders `queued` as `provisioning` and otherwise
uses the same terminal names. A project-room projection is per project: it is `not_provisioned`
before work starts, `provisioning` before create/bind settles, `reconciling` after a room exists but
before its audience witness is current, `failed` on explicit failure, and `ready` only with a room
ID. A ready company may still have a newly created project that is not provisioned. Provisioning
`generation` fences the attempt; company `authorityGeneration` and room `audienceEpoch` fence
authorization and encrypted audience respectively.

The TS-1 provider must keep the existing audited lost-create remedy: an unknown room create is not
retried. An operator may abandon it only after repeated exact-manager absence checks across the
documented grace window. Per-request MAS grants are short-lived and never stored in company state.

## Removal and readmission

`remove-member` first advances company authority and returns `revoking`. The room manager removes or
bans the person's Matrix user from every registered project room, rotates the encrypted audience,
and records the current reconciled user map/epoch. Only after every affected room reports verified
exclusion does the platform set the membership to `removed` and clear every old project grant.
Completion rechecks the current removal generation and every room registered at that generation; a
concurrent authority change returns to reconciliation instead of publishing `removed`.

Readmission is a new authorization event: a fresh invitation and acceptance advance membership
authority but restore no project grant. The person must be assigned to projects again. Old invites,
old room membership, and old project rows cannot reactivate access. Removing the final active admin
is refused. A company with no active admin because of external suspension stays fail-closed and uses
a separately reviewed recovery path.

The user-facing promise remains a measured `removing` state, not instant revocation. TS-4 measures
the real upper bound across MAS token caching, the reconcile poll, Megolm exclusion, and the lease
margin before any public copy names a duration.

Removal prevents delivery of future encrypted events after the verified audience/key rotation. It
does not erase room history or revoke keys and plaintext already delivered to a former member.

## Routes

The native actor is always derived from the MAS bearer. Native clients may read their company/project
room projection; they never name a manager, CoS, controller, authority generation, audience, payer,
or actor. Controller credentials remain the existing bearer plus `X-Atum-Controller`; cookies,
Origin and query parameters stay forbidden.

The reserved TS-1 route inventory is:

- native `GET /api/matrix/v1/companies/{companyId}/projects/{projectId}/room`;
- controller `POST /api/matrix/v1/cloud/controller/company-rooms`;
- controller `GET /api/matrix/v1/cloud/controller/company-services/projects`;
- controller `GET /api/matrix/v1/cloud/controller/company-services/assignments`;
- controller operations under
  `/api/matrix/v1/cloud/controller/company-services/{executorId}/{lease,session,custody,trust}`.

The existing Company flags remain default-off. Contract conformance is not route admission.
Only the native room projection and the member-visible messages in `contract.json` are frozen by
this pack. Controller `plan|begin-create|bind|reconciled` and
`lease|session|custody|trust` payloads are a mandatory company-rooms/2 and company-services/2
contract prerequisite in TS-1, before their SQL or runtime implementation. The route inventory
above is not sufficient to implement or admit those operations.

## Migration ownership and convergence

- **0174 — its allocation is adopted by D-TS.** It supplies room audience epochs, the reconciled
  Matrix-user map and the v2 room-controller base. TS-1 must re-author it against current 0166/0170
  lineage and verify it with real pgTAP/contention; the parked donor bytes are not cherry-picked.
- **0173 — held and superseded, never applied to production.** It assumes separate per-company
  manager and CoS SDK custody and requires both roles. That conflicts with M2 and lazy CoS.
- **0195 — company-services/2 convergence.** It must work both on a fresh reset where 0173 exists
  earlier in source lineage and on production where 0173 was held. Both paths finish with one
  catalog fingerprint; 0195 cannot require 0173 to have run.
- **0196 — company-workspace/1.1 removal/readmission.** It owns `revoking -> removed`, project-grant
  clearing and fresh-invitation readmission.
- **0197 — team-space provisioning/projection.** It owns the resumable provisioning job, visible
  status, native room projection and fenced manager assignment/reassignment state.
- **0175 stays with later company-funding/cloud-admission work. 0176 is retired** because company AI
  will reuse the single S1 queue/home/outbox rather than a second company invocation engine.

The TS-1 migration rehearsal must cover two applied database states while retaining the canonical
files on disk: a fresh reset where 0173 is applied before its superseder, and a production-shaped
database where 0173 was never applied. 0175 and 0176 do not exist in either input. Apply the
re-authored 0174, then 0195, 0196 and 0197 in isolated fixture databases; 0195 uses guarded
`IF EXISTS`/idempotent convergence and cannot require any 0173 artifact. Compare the authoritative
schema/functions/grants and exercise the same pgTAP/HTTP fixtures; the canonical on-disk lineage
checker still runs unchanged. Rollback is code/route/flag first. Additive authority rows are
retained until every external Matrix effect is reconciled; never delete an uncertain create or
removal record to make rollback look clean.

## Kept invariants and deferred work

- This humans-only pack grants no personal assistant a project-room join. Any later additive
  personal-assistant profile must use a separate power-0 identity, explicit project authority and
  answer only its owner; it may not repurpose a private assistant room.
- Company payment never grants content access.
- There is no personal credential, wallet, device, or executor fallback.
- Admins and ordinary members have power 0 in Matrix; business roles live in platform authority.
- No company brain, CoS turn, private CoS, specialist, Drive ingestion, duty, checkout, or model
  invocation is introduced by this pack. Those remain Phase E.
- TS-1 through TS-4 still require implementation tests, raw-client permission attacks, restart,
  isolation, removal/Megolm timing, failure isolation, and owner walk-through evidence.

The `membership` machine in this pack models the removal/readmission cycle beginning at `active`.
First-time `invited -> active` acceptance remains the frozen Company Workspace C1 path.
