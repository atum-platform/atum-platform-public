# Company Workspace C1 v1

Service authority over existing Matrix-domain organization principals. This pack
is additive; personal agent, wallet and cloud v1 contracts remain unchanged.

The existing MAS-native token handler resolves the actor. Clients never supply
actor, owner, payer, timestamps, generations or Matrix room identities.

`company_workspace_command(p_actor, p_operation, p_company, p_input)` is service-only.
Operations: `list`, `read`, `create`, `invite`, `accept`, `remove-member`,
`create-project`, `project-member`. Reads have an empty input. Every mutation
requires a UUID `requestId` whose immutable operation/company/input binding is
checked before replay. Identical replay reads current authority; changed input
is a conflict and never repeats a mutation.

Inputs (in addition to requestId):
- create: displayName (1–120 trimmed characters); p_company is null.
- invite: memberPrincipal (existing active human on the same MAS issuer), role
  (`admin` or `member`); admin only. The invited person must accept.
- accept: invitationId; p_company names the invitation's company; actor must be
  its exact target. A withdrawn invitation cannot reactivate a person.
- remove-member: memberPrincipal; admin only; last active admin cannot leave.
- create-project: displayName; admin only; creator is its initial member.
- project-member: projectId, memberPrincipal, included (boolean); admin only;
  included persons must have active company membership.

List: `{schemaVersion:1, companies:[Company], invitations:[Invitation]}`.
Company: `{id, displayName, role, authorityGeneration}`.
Invitation: `{id, companyId, displayName, role}` (only the current actor's).
Removal returns `{schemaVersion:1,companyId,memberPrincipal,state:'revoking',authorityGeneration}`.
Other operations return a current snapshot:
`{schemaVersion:1, company:Company, members:[Member], projects:[Project]}`.
Member: `{principal, role, state}`. Ordinary members see active members only;
admins additionally see invited/revoking/removed records. Project:
`{id, displayName, memberPrincipals:[uuid], collaboration:'not_provisioned'}`.
Only assigned project members see project rows, including when the actor is an
admin. Management permission alone is not project knowledge permission.

`company_project_authority(p_actor,p_company,p_project,p_generation)` is a
service-only current grant projection. It denies stale generations, removed or
suspended actors/companies and persons outside the project roster. It returns
company, project, generation and exact current active member principals. A
Matrix Space, arbitrary group membership or a cached snapshot grants nothing.

Removal sets `revoking`; there is no C1 public operation to claim Matrix cleanup
complete. Source publication and invocation cannot activate from this pack: room
registration and trusted reconciliation are the next C1 increment. A company
creation grants no allowance, checkout, cloud entitlement or execution credential.

Errors reuse Matrix-domain redacted statuses: invalid 400, denied 403, not found
404, conflicting request 409, unavailable 503. Client limits: JSON <=4096 bytes,
no unknown fields, query strings, cookies or browser-origin access in this native
slice. Request lists are bounded to 100 companies/invitations; company membership
and project counts are bounded to 100 and snapshots must not silently truncate.

C1 source checkpoint lifecycle limitation: `revoking` remains pending until the
next room-reconciliation increment. There is deliberately no re-invitation of an
existing membership row in this checkpoint: accepting an old invitation or
reinviting a person during uncertain Matrix cleanup must not restore old project
grants. The next C1 increment must verify external removal, transition to
`removed`, clear old project memberships, then issue a fresh explicit invitation
before readmission can become a public feature. Do not repair by deleting rows
or reactivating them manually. This limitation gates customer activation.

Suspending the sole remaining human admin may leave a company without an active
administrator. C1 fails closed; recovery requires a separately reviewed identity/
roster recovery path and grants no private CoS access. Membership-cap creation
and invitations serialize on one short quota lock across the platform, including
requests rejected by the later company role check. Measure this global create/invite
throughput before activation; domain grants are still
scoped to their company/project. A no-op project membership request does not
advance the audience generation. The native body boundary is intentionally
stricter than SQL's internal JSON byte bound and trims no client names.
