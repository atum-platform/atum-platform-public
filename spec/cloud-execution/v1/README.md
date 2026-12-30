# `atum.cloud-execution/1`: requests and grants between the domain authority and the cloud executor

- **Row:** G8-01 of the public launch plan (atum-app `docs/plans/2026-09-29-public-launch.md`,
  §4.3 CO; checklist `docs/PUBLIC-LAUNCH-CHECKLIST.md`), written by CO on 2026-09-29.
- **Sources:** the cloud plan (atum-app `codex/plan-cloud-agents-and-drive@a8fe72d533`,
  `docs/plans/2026-09-28-cloud-agents-and-atum-drive.md` §3, §4, §7, §12–§14), its trial plan
  (§3, §4, §6) and its source audit; the Matrix domain authority at atum-platform
  `main@b74a1216` (migrations 0132, 0133, 0144–0148; `apps/shell/src/lib/matrix-authority.ts`;
  `docs/operations/matrix-domain-authority.md`).
- **Provider:** DA (G8-25), with CM for entitlements, admission reservations and the
  gateway (G8-27). **Consumers:** CX (G8-02, G8-21, G8-23, G8-24), RT (the desktop's side
  of stop, scheduled occurrences and the identity handoff), AW (the owner reader, G8-30).
- **Status:** unmerged v1 candidate; frozen only when merged. `contract.json` uses the
  checker's `frozen` enum for a pin-ready candidate, not evidence of merge or release.
  It defines wire shapes, states and rules; it builds no
  route, migration, service or host, and changes nothing in production.
- **Agreement (2026-09-30):** DA agreed with ten amendments
  (`docs/reviews/2026-09-29-da-provider-cloud-execution.md`), CX with two (atum-app
  `feat/matrix-parity` `docs/reviews/2026-09-29-cx-consumer-cloud-execution.md`) and RT with
  four for its parts (`docs/reviews/2026-09-29-rt-provider-cloud-execution.md` there); all are
  folded in below. CM's C1–C6 response
  (`docs/reviews/2026-09-30-cm-provider-cloud-contracts.md`) is incorporated in §6.1–§6.3
  and the first-use pack, with the bounded-call clarification in §6.2. AW agrees with
  AW-1–AW-7 (`docs/reviews/2026-09-30-aw-provider-reader-awareness.md`); its reader
  confinement/session clauses are below, and its ingestion/audience clauses are in the
  awareness pack. DA confirms the clarified seam in
  `docs/reviews/2026-09-30-da-cm-bounded-admission-confirmation.md`.
  CX confirms the clarified structured subject, pre-call allocation/check transaction,
  authoritative receipt settlement and fault/publication fence in app
  `b03dbd73917c2aa2ce70cbbc3201997a037eaeeb`,
  `docs/reviews/2026-09-30-cx-launch-provider-response.md`. Its CX-A1 direct-escrow
  field/expiry amendment is incorporated in §8 and the conformance fixtures.
  **ID confirmed** the owner reader's MAS
  human-session policy on the pinned stack (`docs/reviews/2026-09-30-id-provider-owner-reader.md`).
  **DA confirmed** what a stop reaches (§3.5), `hostDevice` on a rotation,
  and `hostDevice`'s exact validation (§5) in
  `docs/reviews/2026-09-30-da-provider-confirmations-g8.md`. These are provider
  commitments for later implementation, not deployed capabilities. Each amendment's disposition is in
  `docs/reviews/2026-09-30-co-contract-reconciliation.md`.

Every rule below extends the existing Matrix authority. None of it is a second login,
lease, queue, wallet or agent registry.

## 1. What this extends

| Existing authority (atum-platform `main@b74a1216`) | Reused as |
|---|---|
| `atum.principals`, `principal_identities` (0132) | The owner and agent of every cloud executor. Nothing is linked by email or display name |
| `atum.matrix_agents`, `atum.assistants` (0132, 0141, 0146) | Cloud enrollment is per active local agent; app proxies are out of scope |
| `atum.matrix_executors` (0132, 0146): creating → active → revoking → revoked, a device, a MAS personal session of at most an hour | Cloud executors and the owner reader are new **kinds** of the same rows, told apart by a `kind` column (§2 rule 4). Their sessions are minted through the same MAS admin path and fences |
| The answering lease, protocol 2 (0145, 0148): 90 s, renewed every 30 s, a term token, the activation boundary | Cloud executors speak protocol 3: protocol 2 plus eligibility facts and a selection block (§5). Protocol 1 is never accepted from a cloud executor |
| The invocation ledger (0132, 0133, 0146, 0148): `(room, event, agent)`, claim → dispatch → complete → published, recovery | Cloud turns use it with capability `cloud-hermes-turn`, entitlement and budget checks at claim and dispatch, and an owner stop (§6, §7) |
| The agent identity initializer (0147) | A cloud executor restores the agent's identity, or is its first initializer for an account with no computer (§8) |
| First sign-in (0144) | Unchanged; a phone or web account reaches it through the browser adapter of `atum.cloud-first-use/1` |
| The gateway (`services/gateway`): a MAS human bearer resolved through `/api/matrix/v1/me`; a hold per request | Cloud model calls use a per-invocation grant presented by the controller (§6.3). The gateway's operator token and `x-atum-principal` header are never used by any cloud component |

The full reconciliation, including the desktop's modules, is in `spec/launch-p0/v1`.

## 2. Executors

| Kind | What it is | Its Matrix identity | Built by |
|---|---|---|---|
| `local` | A Mac running the agent (today's rows, unchanged) | A device of the agent's Matrix user | RT |
| `cloud` | The stable hosted executor of one agent | A device of the agent's Matrix user, `ATUM_AGENT_<uuid>` | CX, under DA's authority |
| `owner_reader` | The owner's cloud companion that reads for awareness (awareness W1) | A device of the **owner's** Matrix user, `ATUM_COMPANION_<uuid>` | AW's reader, hosted by CX's controller |

Rules:
1. At most one non-terminal `cloud` executor per agent, and one non-terminal `owner_reader`
   per owner.
2. A cloud executor is one logical device for the life of its enrollment. A task's sandbox
   is never a Matrix identity and never receives the device's credentials.
3. An `owner_reader` never claims an invocation, never holds an answering lease, never
   claims an occurrence and never sends a message. DA refuses those calls for it with
   `403 not_eligible`; the controller confines its function to reading, not its MAS scope. Its MAS session is still an owner session, so
   its blast radius is the owner's account: the controller keeps it apart from every agent
   executor's credentials and from every sandbox.
4. **The rows.** `atum.matrix_executors` gains `kind` (`local`, `cloud`, `owner_reader`). Since
   0146 every executor has an agent (`agent` is `not null`, and `(agent, owner)` references
   `matrix_agents`), and every executor function derives the MAS user, device and fences from
   that binding. So `agent` is null exactly when `kind = 'owner_reader'` (a check constraint);
   the reader's MAS user is the owner's own subject from `principal_identities` (the pinned
   issuer), never a request field; and its begin and finish paths are separate functions from
   the agent executors'.

## 3. Owner operations

Native clients call `/api/matrix/v1/…` with the owner's native bearer, exactly as today.
Browser and phone clients call the same operations through the browser adapter
(`/api/matrix/web/v1/…`, `atum.cloud-first-use/1` §5). Bodies are exact JSON objects; the
owner is always the introspected principal and never a field.

Every route in this pack, `/cloud/**` and `/cloud/controller/**` included, goes on the
middleware's exact bearer allowlist (`apps/shell/src/middleware.ts`), or the middleware
redirects the call to `/login` before the route runs. DA's middleware test lists each route,
and its near misses (a trailing slash, a sibling path) among the paths that must not bypass.

### 3.1 Enroll: `POST /cloud/enrollments`

Body `enrollment.create.request`: `requestId`, `kind`, `agentPrincipal` (for `cloud`; absent
for `owner_reader`), `ownerDevice` (this client's own Matrix device ID, used only to route
the identity handoff of §8) and `disclosureVersion`. Response `enrollment.response`.

1. For `cloud`, the agent must be an active local agent of the owner: someone else's agent,
   a retired agent or an app proxy is `404`.
2. The owner needs effective cloud access (`atum.cloud-first-use/1`: an accepted trial,
   `preparing` or `active`, or paid cloud): otherwise `403 entitlement_required`.
   Enrolling never starts the trial's clock.
3. `disclosureVersion` must equal the current cloud disclosure for that kind (hosted
   processing reads the messages and files it is given; for the owner reader, that an
   Atum cloud device reads included conversations while the owner's devices are off).
   Otherwise `400 consent_required`. Its acceptance is recorded as the owner's consent epoch.
4. Idempotent per `(owner, requestId)`: the same body returns the same enrollment; the same
   `requestId` with another body is `409 request_conflict`.
5. While a non-terminal enrollment of that kind exists for that agent (or, for the owner
   reader, that owner), any new request returns it, so two devices enrolling at once
   converge on one.
6. DA creates the executor row, assigns a controller and returns the enrollment in
   `provisioning`. With no controller capacity it records nothing and answers
   `503 capacity_unavailable` with `Retry-After`.
7. Cloud enrollments count against 0150's per-owner creation bounds
   (`atum_private.matrix_owner_bound`), like every executor.

### 3.2 List: `GET /cloud/enrollments`

`enrollment.list.response`: the owner's enrollments, newest first, at most 64.

### 3.3 Revoke cloud: `DELETE /cloud/enrollments/{enrollmentId}` (empty body)

1. The enrollment goes to `revoking`, its executor to `revoking`, and its lease is released,
   in one transaction.
2. From that moment every grant it holds is refused (model grants in §6.3, file grants,
   knowledge grants), no invocation or occurrence is admitted for it, and the controller
   learns it at its next call.
3. DA then revokes the MAS session, best effort, as agent retirement does (0146); the
   enrollment reaches `revoked` when that is confirmed.
4. Idempotent. A revoked enrollment never becomes active again: cloud returns only through
   a new enrollment, a new device and a new identity handoff.

### 3.4 Renew the handoff: `POST /cloud/enrollments/{enrollmentId}/handoff`

Body `{ownerDevice}` (`enrollment.handoff.request`). For an enrollment in `awaiting_trust`,
it records the device and sets `handoffUntil` to ten minutes from now. Otherwise
`403 wrong_state`.

### 3.5 Stop a task: `POST /cloud/stop`

Body `stop.request`: `requestId`, `agentPrincipal`, and a `target`: a turn
(`roomId`, `eventId`) or a scheduled occurrence (`occurrenceId`). Response `stop.response`.

| The task was | Result | Meaning |
|---|---|---|
| not claimed yet, or claimed and not dispatched | `stopped` | No executor, local or cloud, will ever dispatch it. A stop before any claim is recorded, so a later claim is refused |
| dispatched | `stop_requested` | Its grants are refused from now on; the holder stops it, records the outcome, and may publish one notice. Effects already issued may have happened and are never replayed |
| completed | `completed` | Nothing to stop |

The stop applies to every executor kind, so a task stopped on one surface is never
restarted by a fallback. Local executors see it as a refused claim or dispatch
(`403 stopped`). Today's desktop client reports any refusal as "unavailable" and doesn't run
the turn; recognizing `stopped` as final, and sending the desktop's own stops here, is RT's
adoption work (G8-43·RT): it reads the envelope's `details.reason` on every `403`, and a
`stopped` task is shown as stopped, never retried and never run.

**What a stop reaches** (CO's reading of RT's question, **confirmed by DA** on 2026-09-30).
A stop covers work the platform admits: invocations claimed or dispatched through the
ledger, and occurrences. A turn a desktop runs under its **local
records** (0145's lease path) makes no platform claim or dispatch, so a platform stop can't
reach it; it is stopped on the Mac where it runs, and the desktop never asks the platform
before dispatching such a turn (that would remove the local path's point). A stop recorded
before any claim, and every occurrence claim, adds a row per agent and event; both are
bounded with invocation claims (in DA's slice after G1-27). A turn's stop record is keyed
like its invocation, `(room, event, agent)`, so a stop can never collide with another agent's
turn; an occurrence keeps its own key (§9).

## 4. The controller

The controller is CX's trusted headless process: it holds the executors' Matrix devices
and crypto, talks to DA, runs the model broker and the egress proxy, and starts and stops
task sandboxes. It never runs in a sandbox.

### 4.1 Authentication

1. Every controller call carries `Authorization: Bearer <credential>` and
   `X-Atum-Controller: <controllerId>`. The credential is 32 random bytes in unpadded
   base64url (43 characters), provisioned by HO from the secret manager.
2. DA keeps the controller registry: `controllerId` (a lowercase UUID), the SHA-256 digests
   of at most two active credentials, its state and its capacity. DA compares digests in
   constant time. There is no public route to register a controller or rotate its credential.
3. **Rotation**, an operator procedure: HO provisions a new credential and DA adds its digest
   (never a third); HO switches the controller to it and confirms the controller is calling
   with it; DA removes the old digest within 24 hours of the addition. A removed digest is
   refused from that moment. A credential believed exposed is removed at once, without the
   overlap. Retiring a controller removes all its digests and revokes or reassigns its
   executors.
4. Calls with `Origin` or `Cookie` are refused (the native handler refuses only `Origin`
   today; DA adds `Cookie` for the controller routes). A controller acts only on executors
   assigned to it; any other executor ID is `404`.
5. The credential never enters an image, a sandbox, a log or a client.

### 4.2 Routes

All under `/api/matrix/v1/cloud/controller`.

| Route | Body → response | Rules |
|---|---|---|
| `GET /assignments?cursor=` | → `assignments.response` | Only the executors assigned to **the calling controller** (the one its credential authenticates); another controller's assignments are never listed. Without a cursor: every such assignment that is not `revoked`, plus those revoked in the last 24 hours. With one: the changes after it in `changeId` order, at most 100. The cursor is opaque to the controller. `pollAfterMs` is between 1 and 60 seconds |
| `POST /executors/{id}/session` | `session.request` → `session.response` | `create` allocates the MAS personal session on the executor's device; `rotate` regenerates the same session. At most 3,600 s. The same begin/finish fences as `/local-hermes` (0132): an unknown create is never retried blindly. `cloud` acts as the agent's MAS user, `owner_reader` as the owner's. Allowed while the enrollment is `provisioning`, `awaiting_trust` or `active` and the owner has effective cloud access; otherwise `403` (`enrollment_revoked`, `entitlement_required`). After a trial ends the executor stays enrolled and dormant: no session is minted, and nothing forces a new trust ceremony when access returns |
| `POST /executors/{id}/identity` | `{}` → `identity.response` | `cloud` only (`400 unsupported_kind` otherwise). 0147's claim, per **identity generation**: the first active executor of the agent's current generation is its initializer; others restore. The response names the `generation`, and an executor never initializes a generation it wasn't told (so a slow old executor can't overwrite a new identity). The generation moves only when the owner resets an agent's identity after a total loss (DA's identity reset, `atum.recovery/1` in atum-app; the same field is added to `POST /local-hermes/identity`) |
| `POST /executors/{id}/trust` | `trust.request` → `trust.response` | `trusted` needs a cross-signed device that can read the agent's key backup; it moves `awaiting_trust` → `active`. `recovery_needed` moves `active` → `awaiting_trust` |
| `POST /lease` | `lease.request` → `lease.response` | §5 |
| `POST /invocations` | `invocation.request` → `invocation.response` | §6 |
| `POST /occurrences` | `occurrence.request` → `occurrence.response` | §9 |

Access tokens appear only in `session.response`. The controller stores them encrypted at
rest, serializes each device's refresh, and never logs them.

### 4.3 Sessions: the keep-alive, and the owner reader's fences

**The keep-alive.** A MAS personal session has **no refresh token**: MAS's admin API returns
an access token only, on `create` and on `regenerate`. The Matrix engine wires token refresh
only when a refresh token exists, so on its own a cloud executor would go dark when its
token expires, at most an hour in. So:
1. `rotate` is the keep-alive of a running executor. The controller rotates each executor's
   session **before** its `expiresAt`, with room for a retry; the lead is a parameter CX
   measures in S1 (§12).
2. `rotate` regenerates the **same** MAS session on the **same** device: no new device, no
   new identity, no re-trust.
3. The controller hands the new access token to the running engine through the SDK host
   seam's `refresh` (atum-app G8-36), which it drives from `rotate` instead of from OIDC.
   The engine keeps running; no turn is interrupted.
4. If rotation fails until the token expires, the engine stops answering and its lease
   lapses; in-flight work follows §11 (an unknown effect is `uncertain`, never replayed). The
   controller then calls `create` for the same device through the begin/finish fences, and
   the executor resumes from durable state.

**The owner reader's session is a new operator power, so it is fenced.** Today the operator
client mints personal sessions only for accounts DA reserved itself (`agent-<20 hex>`). A
reader's session is a full Matrix client session as the **owner** (MAS scopes can't make it
read-only). DA mints one only:
1. for an enrollment the owner made with their own bearer and the current reader disclosure,
   while the owner is active;
2. on the device `ATUM_COMPANION_<uuid>`, with the MAS `human_name`
   `Atum companion <executorId>`, so it is visible and revocable in the owner's own MAS
   session list;
3. for at most 3,600 s. Its first session is created as any executor's is (§4.2: while the
   enrollment is `provisioning`, `awaiting_trust` or `active`), so its device can be
   cross-signed during the handoff; after that it is re-issued (`rotate`) only while the
   enrollment is `active`, which is stricter than §4.2's rule for agent executors.

**Confirmed by ID:** the pinned MAS 1.24.0 accepts `personal-sessions` for an active
human `actor_user_id` through the existing operator client. The 3,600-second token
regenerates on the same session/device and invalidates the replaced token. Live
introspection refuses OAuth and personal tokens while locked; unlocking intentionally
revives unexpired sessions. Deactivation invalidates both without revival on reactivation.
This is MAS policy proof, not a read-only scope or a claim that the reader is built.
The enrollment/disclosure, isolation, bounds and withdrawal fences above remain required.

**AW's no-send compartment and key custody.** A full owner token is not a read-only
credential. The controller runs the reader in a separate owner-isolated process/credential
compartment with no task sandbox, model broker, publish/send command or generic Matrix
client command exposed to the reader. Allowed Matrix traffic is sync/decryption and the
device-verification/key-recovery protocol required by that enrolled device; no room event
or message may be sent as the owner. Access tokens, device crypto and recovery material
stay inside that compartment, encrypted at rest and absent from knowledge-service
payloads, Hermes sessions, renderer/model tools, task images and logs.

The controller serializes same-session/device rotation through the SDK host refresh seam.
If rotation cannot complete before expiry, the reader stops, reports
`offline`/`device_offline` and retains its durable source checkpoint. It resumes only through
the existing create begin/finish fences, never by blindly retrying an unknown create.
Unlike the answering executor in the general keep-alive rule, the reader has no answering
lease or external task to replay. Receipt retry and restore rewind follow
`atum.awareness/1`, not a second Matrix sync protocol.

These are future AW/CX implementation requirements, not effects proved by the shape pack.
Acceptance must attempt each forbidden owner-reader lease/invocation/occurrence/message
command with no outbound room event, separately permit required verification/key-recovery
traffic, and prove same executor/device rotation, replaced-token refusal, the 3,600-second
bound, failed-rotation coverage gaps and no reader work while inactive or revoked.

**Bounds.** Controller session re-issues and owner-reader sessions count against 0150's
per-owner bounds, like every executor. Those bounds must admit the keep-alive: one rotation
about every hour for each enrolled executor.

## 5. Which executor answers

An agent has one answering lease, as today. Cloud adds eligibility and preference to who
may take it; it never adds a second holder.

**Eligible** means: enrolled to this owner and agent; the enrollment `active` and trusted;
the owner's effective cloud access (for `cloud`); a `runtimeRevision` in DA's supported set
(otherwise the lease answers `upgrade_required`: the controller must move the executor to a
supported image); not revoked; and, for a local executor, having attempted the lease within
the preference window. A heartbeat alone proves none of these.

**Preference** for the agent's next task, from the surface of the owner's latest message
to it (its `senderDevice`):

| Surface | Order |
|---|---|
| The desktop: `senderDevice` is the `hostDevice` of one of the agent's local executors | That computer, then cloud, then the agent's other computers |
| Anything else (phone, web, another client) | Cloud, then the agent's computers, most recently healthy first |
| A scheduled occurrence | Cloud, then the agent's computers eligible for background work |

`hostDevice` is the owner's own Matrix device ID on that Mac (the person's own SDK's device),
declared by the owner's authenticated native client when it enrolls the local executor: an
optional field DA adds to `POST /local-hermes` (`local_enroll.request`), and the native
route's exact-keys rule gains exactly this key. It is a `device_id` (1 to 255 printable ASCII
characters, no spaces or control characters: `^[!-~]{1,255}$`, **confirmed by DA**), stored on the executor row at
creation,
accepted on local enrollments only (never on `/apps/{slug}/proxy`), not secret, and it
authorizes nothing: it only ranks the owner's own executors. The desktop's credential renewal
re-posts the same body every half hour as a rotation; on a rotation of the same executor DA
ignores the field (the stored value stays), and RT sends the same value on both (RT's
question, decided by CO, **confirmed by DA**). A changed or absent field on rotation
never retargets or clears the creation binding. A Mac that
never sends it ranks among "the agent's computers".

**Where it applies:**
1. When the lease is free or lapsed, DA grants it to the most preferred eligible executor
   that attempted within the preference window (60 seconds until S1 measures it). A
   protocol 3 caller that is not preferred gets `{held: false, reason: "not_preferred", until}`.
   A local executor keeps calling the existing native route `/local-hermes/lease` with
   0148's protocol 2 shapes, which this pack doesn't change; there it gets
   `{held: false, until}`, which it already handles.
2. A cloud holder that is idle while a more preferred executor is attempting is told
   `selection.yield: true` at its next renewal. It admits no new work and releases the lease
   at its next idle boundary. A running task always stays with its healthy holder.
3. At claim, DA refuses a cloud holder's claim with `403 not_preferred` when the message's
   `senderDevice` is the `hostDevice` of an eligible local executor that is attempting the
   lease, and sets `yield`; that computer then takes the lease and the message.
4. Protocol 2 holders (the desktop today) are never asked to yield, so a desktop that holds
   the lease keeps answering, the owner's phone included. Moving work from a healthy desktop
   to the cloud needs the desktop to speak protocol 3, which is later work of RT.

`selection.generation` increases every time the lease changes holder; `selection.reason`
says why this executor holds it (`only_eligible`, `preferred_surface`, `holder_retained`,
`fallback`). DA records the reason with no prompt content.

**Sequencing with automatic answering v2.** 0148's lease sets the agent's
`answering_boundary` at the first protocol 2 acquisition by any executor, after which
protocol 1 clients get `upgrade_required`. A protocol 3 cloud executor sets it just the same.
So enrolling cloud for an agent whose owner still runs a protocol 1 desktop would lock that
desktop out of automatic answering: cloud enrollment (G8-25) waits for the owner's Macs to
move to v2 together (G1-27, G1-32). A phone- or web-only account has no protocol 1 holder,
so its first cloud lease setting the boundary is correct.

## 6. Admission, funding and grants

### 6.1 Claim and dispatch

Protocol 3 keeps protocol 2's automatic-admission rules (0148): the lease term token at
claim and dispatch, the durable `dispatched` record that is never replayed, and recovery.
DA adds, atomically at **claim** and again at **dispatch**:
- the owner, the agent and the executor are active; the enrollment is `active` and trusted;
- the owner's consent epoch is current (else `consent_required`);
- the owner has effective cloud access (else `entitlement_required`, or `trial_expired`);
- the task is not stopped (else `stopped`);
- at claim only, the preference of §5 (else `not_preferred`).

At **dispatch**, DA's database transition itself calls CM's admission reservation (§6.2)
inside the same database transaction, never over HTTP/PostgREST after a dispatch write. A
`reserved` result, its model and compute reservations, any first trial grant/clock, and the
durable dispatch commit together, or none commits. Controller/sandbox capacity is checked
by DA/CX/HO before this call; it is not a CM money denial. DA
returns, only in the response to the dispatch that performed the transition, a model grant
(§6.3) and the budget. A replayed dispatch is refused with `already_dispatched` and carries
no grant: a controller that lost the dispatch response treats the task as uncertain and never
runs it again, which is today's rule after dispatch.

`complete` carries the `outcome` (`answered`, `stopped`, `failed`, `uncertain`) and the
measured `usage.computeSeconds`. After `complete`, DA closes the reservation through CM
with its authoritative immutable receipt set; an unresolved model request must first be
reconciled or accounted at its reserved maximum, never treated as zero. Stop/revoke blocks
new model calls, not trusted accounting for costs already incurred.

The dispatched invocation's `expiresAt` is the task's deadline: dispatch plus its budget's
`computeSeconds`, which count the sandbox's wall-clock running time, the time the host bills.
Liveness is still bound by the lease: losing the lease stops every grant (§6.3, §6.4) even
before the deadline.

### 6.2 Funding at admission: the seam between DA and CM

CM owns these functions and everything they touch; DA calls them and never holds a balance.
Names and result shapes (`commerce.entitlement.result`, `commerce.reserve.result`,
`commerce.model_reserve.result`, `commerce.charge.result`, `commerce.settle.result` in
`contract.json`, with fixtures) are proposed here so both can build independently. Admission
and settlement run as the service role inside DA's transactions; model sub-reservation and
charge are gateway-database-role-only. None of these cloud functions exists yet.

| Function (CM) | Returns |
|---|---|
| `atum.cloud_entitlement(p_owner uuid) → jsonb` | `{effective: "trial" \| "paid"}`, or `{effective: "none", reason?}` with `no_offer`, `trial_not_accepted`, `trial_expired` or `paid_lapsed`. Accepted `preparing` and `active` trials are `trial`; `preparing` has no clock or grant. `paid` is hosting access, never a model-funding label |
| `atum.cloud_admission_reserve(p_owner uuid, p_agent uuid, p_subject jsonb, p_key text, p_ceiling bigint, p_compute_seconds integer) → jsonb` | `{state: "reserved", reservationId, funding: "trial" \| "wallet", ceilingMicroProtons, computeSeconds, firstAdmission}` or `{state: "denied", reason: "budget_exhausted" \| "trial_expired" \| "entitlement_required"}`. `p_subject` is the typed turn `(roomId,eventId)` or occurrence ID, derived from DA's durable task. `p_key` is `turn:<roomId>:<eventId>:<agent>` or `occurrence:<occurrenceId>`, but is not a substitute for structured subject binding. `firstAdmission` is true only when this reservation activated the trial atomically with dispatch |
| `atum.cloud_admission_model_reserve(p_reservation uuid, p_request_key text, p_alias text, p_ceiling bigint) → jsonb` | `{state: "reserved", reservationId, requestKey, alias, ceilingMicroProtons, remainingMicroProtons}` or `{state: "denied", reason: "budget_exhausted" \| "reservation_closed"}`. Before upstream, allocates the gateway's conservative maximum call cost **inside** the one task reservation. It opens no financial hold and moves no further wallet money |
| `atum.cloud_admission_charge(p_reservation uuid, p_request_key text, p_amount bigint) → jsonb` | `{state: "charged", reservationId, requestKey, chargedMicroProtons, remainingMicroProtons}`: atomically records one immutable actual-cost receipt, bounded by that request's sub-reservation, and frees its unused slice for later calls. The trusted gateway creates the key and amount, never the sandbox |
| `atum.cloud_admission_settle(p_reservation uuid, p_key text, p_receipts jsonb, p_compute_seconds integer) → jsonb` | `{state: "settled", reservationId, funding, chargedMicroProtons, releasedMicroProtons, computeSeconds}`: closes once, charges the exact sum of authoritative immutable receipts, records measured compute, and releases unused model and compute units. `p_receipts` is a canonical key-sorted set of `(requestKey,chargedMicroProtons)`, checked against CM's stored receipts, not caller-supplied cost authority |

**Immutable replay.** Admission's key binds the complete
`(owner, agent, subject-kind, structured subject-id, ceilingMicroProtons, computeSeconds)`.
An identical request replays the original reserved or denied result; any changed field is
`409 request_conflict`, without another reservation or grant. A model-request key binds
`(reservationId, alias, ceilingMicroProtons)` at sub-reservation, then
`(reservationId, requestKey, amount)` at charge. Settlement binds
`(reservationId, canonical charged receipt set, computeSeconds)`. Changed arguments are
`request_conflict`, not a replay of the first result. An ambiguous upstream outcome is
never re-executed merely because an accounting write can replay.

**Bounded-call clarification of C2.** An after-the-call receipt cannot prevent an
over-ceiling upstream call. The gateway therefore authenticates/checks the grant and
allocates a conservative maximum before upstream, atomically against the remaining task
reservation. Concurrent call allocations plus charged receipts cannot exceed its ceiling.
The gateway caps output, permits one completion, and admits only model/provider paths with
a proved bounded maximum (including tokenization, reasoning, tools and retries). An
unknown or unbounded price path is refused before upstream. Actual cost cannot exceed the
call allocation; a provider discrepancy is an operational fault, never an extra wallet
debit or unbounded subsidy promise. Missing usage retains its allocation until reconciled
or conservatively charged at that maximum. This is a required future gateway extension,
not a claim that the current heuristic generic meter proves the bound.

Funding rules (the trial plan §3; `atum.cloud-first-use/1` §3): trial cloud work spends the
tagged trial grant first (`funding: "trial"`); the rest of the wallet funds cloud work
(`funding: "wallet"`) only when the owner has explicitly allowed it; an absent entitlement is
`none`, never free. A reservation selects one source; it never silently mixes the trial and
wallet or falls through to the wallet. Paid hosting with no trial budget and no durable
`wallet_for_cloud` opt-in is `budget_exhausted`, not free model use. CM extends the existing
ledger with exactly one immutable principal-and-offer-bound `cloud_trial` grant and its
dedicated available/held balance. Only cloud reserve/charge/settle may consume it; generic
`ledger.hold`, local work, purchases and transfers may not. Ordinary promo (including 0151's
starter allowance) is not that tagged balance. Both the model ceiling and compute seconds
are reserved and settled/released; concurrency tokens are not either budget. Numeric ceilings are measured in S1
and published before the trial (A7).

### 6.3 The model grant

1. **Issued** by DA at dispatch: a random 32-byte token (`grants.model.token`), stored only
   as its SHA-256 digest, bound to the owner, the agent, the invocation or occurrence, the
   executor, its controller and the lease term. `aliases` are the model aliases it may use
   (the trial: the Default model only). `ceilingMicroProtons` is at most the budget's ceiling.
   Its `expiresAt` is at most the invocation's.
2. **Handed** by the controller to the task's sandbox as `ATUM_MODEL_KEY`, with
   `ATUM_MODEL_BASE_URL` pointing at the controller's broker.
3. **Presented** by the broker to the gateway with the controller's own credential:
   `Authorization: Bearer <controller credential>`, `X-Atum-Controller: <controllerId>`,
   `X-Atum-Model-Grant: <token>`. The sandbox never reaches the gateway directly.
4. **Authenticated on a separate path**, selected before normal bearer resolution or any
   generic meter hook whenever either cloud header is present. All three headers in rule 3
   must be present and authenticated together. Partial headers, a human bearer with a grant,
   an operator credential with a grant, `x-atum-principal`, and a controller credential that
   is also accepted as the staging operator credential are refused; there is no downgrade
   to the normal path. The gateway then checks live on every request through the DA-owned
   `atum.cloud_model_grant_check(p_token_digest text, p_controller uuid, p_credential_digest text) → jsonb`
   (`model_grant.check.result`), executable only by the gateway's database role. It is
   `active` only while: the digest is known; the controller and its credential match the
   executor's host, checked against the controller's **current** credential digests on every
   call; the invocation or occurrence is `dispatched` with no stop requested; the executor and
   enrollment are active; the owner and agent principals are active and the agent's assistant
   is active (otherwise `revoked`: each admission checks state itself, so a row fenced before
   0153, or a restore in between, never passes); the invocation's lease token is the agent's
   current one and that lease has not expired; and `expiresAt` is in the future. There is no
   cache: a stop, a revoke or a lost lease refuses the next request. In particular the grant
   path never reuses the gateway's 60-second `/me` cache (`services/gateway/atum_gateway/auth.py`).
5. The successful check supplies owner, reservation, allowed aliases, ceiling and funding;
   the alias must be in `aliases`. Authentication, live check, and CM's per-call allocation
   happen before upstream, with the check and allocation in one database transaction.
   **Charged** only through CM's sub-reservation/charge path, then task settlement; no
   `ledger.hold`, no normal `/me` resolution/cache and no sandbox accounting metadata.
   Absence, expiry, stop/revoke, stale lease, wrong controller/credential, wrong alias or
   an exhausted allocation refuses the call before upstream. Already admitted external
   work remains subject to §11's uncertain-effect rule.

The sandbox may misuse its grant only within that scope; the broker and the gateway enforce
the ceiling, the aliases and the expiry.

### 6.4 The sandbox and its egress

1. A task's sandbox receives exactly the environment of `sandbox.environment`, a closed
   list: the broker's URL and the model grant (`ATUM_MODEL_BASE_URL`, `ATUM_MODEL_KEY`), the
   model alias, the workspace, the deadline, `HERMES_HOME`, `HOME` and `PATH`, and optionally
   `TZ`, `LANG` and the egress proxy's address. Any other variable is refused, and never a
   human MAS token, an executor's access token, the controller's credential, a provider key,
   the Drive machine credential, a storage key, a database URL, a knowledge-service
   credential or the agent's recovery key. Hermes's own settings come from the task's
   `HERMES_HOME`, rebuilt from validated agent state, not from the environment. Hermes
   doesn't read its model from `ATUM_MODEL_BASE_URL` and `ATUM_MODEL_KEY` itself: before
   Hermes starts, the controller materializes the broker as Hermes's model endpoint (a custom
   endpoint pointing at `ATUM_MODEL_BASE_URL` with `ATUM_MODEL_KEY`) in the task's
   `HERMES_HOME`. That is CX's controller work; the closed list above is unchanged.
2. The host's static rules deny everything from the sandbox network except the controller's
   egress proxy and broker (HO writes them; the cloud plan §7 lists the denials S1 proves).
3. The proxy admits a sandbox's connections only while its egress grant is live. A grant
   lasts at most **15 seconds** and is renewed only while the executor holds the lease with
   the task's term and the task is dispatched with no stop requested. On a lost lease, a
   stop or a revoke, the controller revokes the grant, resets the connections and kills the
   runtime. S1 measures that timing.

### 6.5 Files and artifacts (fixed after S2)

A file grant names the invocation, the resources (a stable resource ID with its version or
ETag, read or staged write) and an expiry no later than the invocation's. A written file is
an **artifact effect** with a stable `artifactId` and the states of the `artifact_effect`
machine: `staged` → `admitted` (DA checks the term, the revocation epoch, the owner, the
resource grant, the base ETag and the remaining deadline, and consumes one commit
authorization) → `committed` (a conditional write verified by ID, version and hash) →
`published` (the reply records it). A lost response or a stop after admission is `unknown`,
which only a proved reconciliation turns into `committed`; it is never retried blindly and
the staged output is kept. A staged artifact of a finished task is `abandoned`.

The file adapter's API is fixed by `atum.cloud-execution/2` after S2 (G8-03), because it
depends on OpenCloud's machine authentication proved there. File-free work (S1, P1, J1–J3)
needs none of it.

### 6.6 Knowledge

A sandbox's recall uses a grant the controller binds to the task's audience:
`atum.awareness/1` §3.4. The controller, never the model, sets the owner and the audience.

## 7. Stop, revoke, sign-out, retirement and expiry

| Action | What stops | What remains |
|---|---|---|
| Stop a task (§3.5) | That task, on every executor | Everything else |
| Revoke cloud for an agent (§3.3) | That agent's cloud executor and all its grants | The agent, its history, its computers |
| Sign out of a phone or browser | That device's session | Cloud work the owner already authorized |
| Sign out of a computer | That computer's executors (today's rule) | Cloud work |
| Retire an agent (0146) | Every executor of the agent, cloud included, in the same transaction | The owner's other agents |
| Suspend the owner (0132, 0153) | Every domain operation and every grant; every executor the owner owns or serves as agent, cloud and owner reader included, in every non-terminal state, is withdrawn in the same transaction, and its lease released | Nothing new runs. Restoring the owner revives no executor: cloud returns only through a new enrollment (§3.3 rule 4) |
| Suspend an agent (0153) | That agent's executors, cloud included, in the same transaction | The owner's other agents |
| Trial ends with no paid access | New admissions; sessions are not minted; the executor stays enrolled, dormant | History, state and published files, under the retention policy |

A fallback never reverses a stop or a revoke, and standby logic never re-enables them.

## 8. The agent's identity in the cloud

The desktop escrows each agent's recovery key in the **owner's** Matrix secret storage under
`io.atum.agent-recovery.<base64url(agentUserId), unpadded>` (atum-app
`apps/desktop/src/matrix/secret-storage.ts`), and the platform stores no keys (0147). The
cloud executor joins that scheme through Olm-encrypted to-device events between exactly two
devices: the enrollment's `ownerDevice` and the executor's `deviceId`.

**Restore** (the agent already has an initializer, such as a desktop):
1. The controller sends `io.atum.agent_identity.request` (`purpose: "restore"`) to the
   owner's `ownerDevice`, with a fresh nonce and `expiresAt` no later than `handoffUntil`.
2. The owner device checks, before sending anything (`agent_identity.owner_check_facts`
   writes every check down, with fixtures): **this device itself** created or renewed this
   enrollment (it keeps the `enrollmentId` its own `POST` returned) within the handoff
   window; the enrollment still appears in its `GET /cloud/enrollments` with this
   `enrollmentId`, `executorId`, `deviceId` and agent, in `awaiting_trust`, with `ownerDevice`
   equal to itself and `handoffUntil` in the future; the agent's Matrix user is the one **its
   own roster** (`GET /agents`) lists for that agent; and the event came Olm-encrypted from
   that user and that device, naming the same enrollment, executor and agent user. The
   platform's record alone is never enough, so a platform that invents an enrollment gets
   nothing. Then it reads the slot it derives from that agent user and answers
   `io.atum.agent_identity.grant` with the recovery key, to that device only; otherwise
   `io.atum.agent_identity.refused` with a reason. A device that passes every check but holds
   no owner recovery key (the person never unlocked secret storage on it) refuses with
   `recovery_unavailable`, and the controller waits for the owner to renew the handoff from
   another device (§3.4).
3. The controller restores the agent's cross-signing and key backup, signs its device and
   reports `trusted` (§4.2).

**Initialize and escrow** (a phone or web account with no computer; the identity claim
returns `initializer: true`):
1. The controller creates the agent's cross-signing and recovery key and sends
   `io.atum.agent_identity.escrow` with this `enrollmentId`, `executorId`, `agentUserId`,
   a fresh `nonce`, `expiresAt <= handoffUntil`, the slot name and the key to `ownerDevice`.
2. The owner device makes the same checks, and also derives the slot itself from the agent
   user its roster lists: an escrow naming any other slot is refused (`wrong_state`) and
   nothing is stored, so a faulty or hostile controller can't plant a key for another agent.
   It then reads that slot authoritatively from the server (as the desktop does,
   `currentSecretStorage`), and only if it is **empty** stores the key there and answers
   `io.atum.agent_identity.escrowed`. It never overwrites an escrowed key: a filled slot means
   the agent already has an identity, and it answers `refused` (`wrong_state`), so the
   controller restores instead.
3. Only then does the controller publish the cross-signing keys: escrow before publishing,
   as on the desktop.

For both restore and direct escrow, `now < expiresAt` and `now < handoffUntil` are
required: the expiry belongs to the original authenticated event, never to a
substituted/renewed enrollment window. Renewing the window cannot revive an expired
event. The owner takes sender user/device from authenticated Olm metadata, event
bindings/expiry from the actual decrypted payload, and purpose from the event type.
Missing or mismatched fields are refused, not filled from the enrollment record.
The controller accepts `escrowed` only from the enrolled owner device with the
outstanding enrollment/nonce/slot before expiry; no matching acknowledgement means
no cross-signing publication. Existing `expired`, `device_mismatch` and `wrong_state`
reasons apply; this adds no credential or identity authority (CX-A1).

**The owner reader** uses no custom events: `ownerDevice`, after the same record checks,
cross-signs the reader's device with the owner's own keys, and the reader then receives the
key backup key through standard secret sharing (`m.megolm_backup.v1`) from a verified device
of its own user.

The recovery key lives only in the owner's secret storage and in the controller's crypto
store, encrypted at rest under a dedicated workload key. It never reaches DA, a sandbox or a
log. Losing every trusted device is recovered through the SDK's recovery flow, never by an
operator.

## 9. Scheduled occurrences (J4)

1. An occurrence is keyed by `(agent, scheduleId, occurrenceAt)`: the Hermes job's ID and
   the scheduled instant it computed from its own definition, timezone and rules.
   `definitionDigest` names the definition revision; `catchupWindowMs` (120 s to 2 h, Hermes's
   rule) bounds a late start. The first claim fixes both.
2. Only the agent's current lease holder claims or dispatches, with its term token. The first
   claim wins; a claim after `occurrenceAt + catchupWindowMs` records the occurrence
   `skipped: missed`, so a missed run is never replayed.
3. Dispatch reserves funding as a turn does (key `occurrence:<occurrenceId>`) and returns the
   same grants. A denial records the occurrence `skipped` with its `skipReason` (`unfunded`,
   `capacity_unavailable`, `access_ended`); a stop records `skipped` with `skipReason: stopped`,
   and a revoke `skipped` with `skipReason: revoked`.
4. The result is posted with the existing `io.atum.cron` marker keyed by the occurrence ID and
   transaction `atum-c-<occurrenceId>`, so a repeated delivery posts once.
5. Local executors use the same operations at `/api/matrix/v1/local-hermes/occurrences`.
   On the desktop the claim goes through main: the Hermes cron ticker runs inside the
   agent's Hermes process, which holds no platform credential, so before a scheduled job runs
   Hermes asks main (through its gateway connection) to claim `(agent, scheduleId,
   occurrenceAt)` with the lease term token, and runs it only on `claimed`; a refused or missed
   claim records the skip. Only the lease holder claims, which keeps today's rule that the Mac
   holding the lease runs the jobs, and the result keeps the `io.atum.cron` marker and
   transaction of rule 4. Until RT adopts it (G8-43·RT), the imported schedules stay paused,
   as today.
6. v1 has no schedules bound to one computer; J4 needs only unbound ones.
7. Until this authority is live and J4 accepted, the cloud executor builds conversations
   without the scheduling toolset and with its ticker off, and `atum.cloud-first-use/1`
   reports scheduling unavailable.

## 10. Errors

Every refusal is the existing envelope: `{"error": "matrix_<status>", "details": {"reason": …}}`.
`details` is optional and additive; clients that ignore it keep working, and **a client treats
a missing `details.reason` as `unavailable`** (an older platform sends none). Lease refusals
stay `200` with `held: false`, as today.

Where the reason comes from: the SQL raises it in the exception's `DETAIL` (as 0150's
`PT429` carries its seconds there), and the composition passes through only the reasons the
table below lists for that status; anything else stays a bare status, so no SQL text ever
reaches a client.

Lease refusals use their own `reason` list (`lease.response`): `upgrade_required` (an
unsupported `runtimeRevision`), `stale_term`, `not_preferred`, `not_eligible`,
`enrollment_revoked`, `entitlement_required` and `trust_required`.

| Status | Reasons |
|---|---|
| 400 | `consent_required`, `unsupported_kind`, `invalid` |
| 403 | `entitlement_required`, `trial_expired`, `trust_required`, `enrollment_revoked`, `agent_inactive`, `stopped`, `stale_term`, `not_preferred`, `not_eligible`, `budget_exhausted`, `already_dispatched`, `wrong_state`, `handoff_expired` |
| 404 | none: an unknown or foreign resource, which reveals nothing |
| 409 | `request_conflict` |
| 503 | `capacity_unavailable` (with `Retry-After`), or none for an outage |

## 11. Failure semantics (unchanged from the cloud plan §4)

- Before dispatch, an expired claim can be taken again under a valid lease; after dispatch,
  never. A timeout is never read as "nothing happened".
- An unknown side effect pauses with a clear status and is never re-executed elsewhere.
- A lease or control-plane outage stops admissions, expires egress and cancels the runtime;
  platform commits refuse stale terms.
- Sleep or restart resumes from durable history, state and files, not a live process.
- Nothing here is "exactly once" for external effects; each is recorded, reconciled or
  reported as unknown.

## 12. Parameters measured, not frozen

The preference window (60 s until S1 measures it); per-task model ceilings and compute
seconds (S1, A7); the lease-loss-to-kill time (S1); the assignment poll interval (1–60 s);
the session rotation lead (§4.3, S1). Frozen bounds:
the lease (90 s, renewed every 30 s), the claim (120 s), a session (at most 3,600 s), an
egress grant (at most 15 s), the handoff window (10 minutes) and the catch-up window
(120 s to 2 h).

## 13. Conformance and agreement

`contract.json` holds every shape (the commerce results, the sandbox environment and the
owner device's handoff checks included), the four state machines, the invariants and the
fixtures;
`pnpm verify:g8-p0-contracts` checks the pack. Before this pack merges, DA and CM (providers)
and CX (consumer) agree to it on the PR; RT and AW agree to §3.5, §5's `hostDevice`, §8 and
§9, which they consume. **Status on 2026-09-30:** DA, CX and RT have agreed, with their
amendments folded in; CM agrees with C1–C6 incorporated and C2's bounded-call clarification
confirmed by DA and CX; AW's owner-reader agreement is incorporated. CX-A1 is
resolved by explicit escrow fields and original-event expiry checks, not a new
handshake/identity service. Actual RT→CX same-session token delivery while busy,
DA/CM live admission/accounting and encrypted browser handoff remain implementation
gates. Afterwards:
- DA's route tests accept every `accept` request fixture and refuse every `reject` one with
  the named reason, and its responses parse as the response fixtures do;
- CX's controller parses every response fixture and never sends a forbidden field;
- CM's SQL/gateway tests exercise atomicity, changed-key conflicts, concurrent model and
  compute reservations, tagged-trial isolation, and live grant revocation, and refuse every
  grant state other than `active` without a normal auth/cache/hold path.

The new `commerce.*_facts` and `gateway.cloud_request_facts` fixtures are typed conformance
evidence vectors, not public payloads or proof of implementation. The validators check
their shapes, constants and arithmetic only. Real acceptance still requires DA/CM
transaction rollback/replay/concurrency tests and a gateway seam with no upstream on
denial. `commerce.concurrent_budget_facts` has two independent axes: two model calls share
one task's financial reservation, while two separate tasks reserve from an owner's compute
quota; compute is not charged per model call. Shared validators and candidate pins are
refreshed once after assembly.

After merge/release, changing anything here is `atum.cloud-execution/2`; this amendment
retains v1 because the candidate has not been released.
