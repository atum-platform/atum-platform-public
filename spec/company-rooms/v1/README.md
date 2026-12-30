# Company project rooms / v1

Additive C1/C2 controller boundary. Company Workspace C1/v1 remains frozen and
membership-only. This source does not admit company model/brain/Drive work and
does not widen personal assistant, invocation, wallet or cloud contracts.

`POST /api/matrix/v1/cloud/controller/company-rooms` uses the existing controller
Bearer credential and `X-Atum-Controller`, credential digest/currentness checked
inside every service-only SQL transaction. It accepts exactly
`{companyId,projectId,input}`; never cookies, Origin, query parameters, actor,
payer, employee consent or client-authored roster/Matrix identities. It requires
both Company Workspace and Company Rooms flags, off by default.

## Provisioning and lifecycle

Trusted operators first verify exact server-custodied MAS accounts and bind
separate `manager`/`cos` service principals with `company_room_service_assign`.
The binding is immutable, assigned to one controller and issuer, and independent
of employees. Separate SDK accounts/devices hold manager and CoS credentials.
The manager credential never enters a model runtime or sandbox. No client route
exposes service assignment or the MAS operator credential. Account provisioning,
custody/session rotation and operated controller composition remain activation
dependencies; this contract does not invent employee-owned company credentials.

Operations in `input`:

- `plan`: operation only. Derives current C1 company/project, generation and
  active human project roster. Resolves each Matrix ID with existing fresh MAS
  `userStatus`/`userMatrixId`. A locked or deactivated human is omitted from
  the manager's Matrix audience so it can be banned along with separately
  removed people, and the adapter withdraws any old readiness witness. The
  SQL roster remains authoritative: the filtered audience cannot acknowledge
  readiness until that roster is fixed or MAS is restored. A changed
  roster/generation during the read is denied. Output contains public
  service/manager/principal IDs, members with Matrix IDs, server attempt ID,
  room binding and lifecycle state; no MAS subjects.
- `begin-create`: attemptId + authorityGeneration. Only the first observed
  `createAllowed:true` authorizes a Matrix create POST. Replay returns false.
  Lost begin or create replies are recovery-only. Find the existing immutable
  room with the manager SDK; absent/ambiguous recovery stays unresolved and never
  creates a second room automatically.
  An audited operator abandon-attempt remedy (repeated exact-manager absence
  checks over a grace window) is required before activation; no such reset or
  automatic retry is exposed by this source.
- `bind`: attemptId + roomId, trusted after validating the actual immutable room
  and policy. Replays can never replace that binding. Binding grants no execution.
- `reconciled`: attemptId + roomId + authorityGeneration + sorted exact
  memberPrincipals. The trusted consumer has reconciled/banned stale invite/join
  recipients, joined the separate CoS device, forced CoS outbound Megolm rotation,
  re-read both SDK views, verified the SDK encryption audience excludes removed recipients, and rechecked the same domain roster. SQL refuses a
  changed generation/audience and records its current roster witness.

The Matrix room is version11, `io.atum.company_project.v1`, with immutable
company/project/CoS identity metadata in `m.room.create`. Verify the event sender
as manager (v11 removes the content creator field), Megolm, joined history,
invite-only joins, forbidden guests and exclusive manager power100; humans and
CoS remain power0. Unknown active/invited/knocking outsiders prevent publication;
former leave/ban state is retained without extending their audience. No private
assistant room is repurposed. References: [Matrix room11](https://spec.matrix.org/latest/rooms/v11/)
and [room12](https://spec.matrix.org/latest/rooms/v12/). Room12's implicit creator
powers require a separate proof and are not silently accepted.

`company_project_room(actor,company,project)` is service-only human projection for
future native composition. It requires current accepted membership and explicit
project roster. It exposes the room only at `ready`; otherwise not_provisioned or
reconciling with roomId:null. A company generation change, service suspension or
different current human roster invalidates readiness. Human suspension is checked
even when generation did not change. Controller operations always check current
credential; a readiness projection itself is not a task grant or permission to
publish. C2/C3 must recheck task, funding and registered project authority later.

## Proof and remaining acceptance

Focused HTTP, SDK and controller-consumer tests cover actual transport and Matrix
client request behavior. Full-chain PostgreSQL/pgTAP, actual pinned Synapse/MAS
raw-client power/invite enforcement, encrypted removal/rotation, missed/late reply
and process-restart receipts remain required before activation. DB/Matrix removal
is not atomic; measure its raw-delivery window. C1 offboarding stays `revoking`
until trusted reconciliation across all registered rooms and supported key
exclusion are proved. Readmission, service retirement/replacement and automatic
operated room-manager admission are deferred and are not completed by this slice.
Human MAS reads are bounded to eight in flight. Per-request sharing of the
operator grant/site configuration and a representative large-roster latency
receipt remain activation dependencies; a small-room interoperability proof
does not establish service capacity.

The invited CoS verifies the exact manager-sent stripped invite binding before
joining, then reads full server state. Joined history does not provide full state
to an unjoined invitee. Session rotation also checks the SDK encryption recipient
list: fresh server removal is insufficient while sync still carries the old
audience. See [Matrix join](https://spec.matrix.org/latest/client-server-api/#post_matrixclientv3joinroomidoralias).
