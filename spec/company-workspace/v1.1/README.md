# `atum.company-workspace/1.1`: humans-only Team Space wire

- **Row:** B19 slice S1, contract first (DR-3). Authored 2026-10-20 against platform `origin/main` c1838651 and
  desktop `origin/atum-main` c6c0bbfa1b. Owner authority: 2026-10-05 (Team Space is humans-only, built once on the
  finished cloud) and 2026-10-19 (planning started).
- **Provider:** the Atum platform company authority and the Shell native routes. **Consumers:** desktop Team Space,
  the phone (read, send, accept, leave) and the account-deletion lane (the service entry only).
- **Status:** frozen when merged. It adds no SQL, route, flag, deployment or production state.
- **Base:** `atum.company-workspace/1` (`spec/company-workspace/v1`, README only, sha256
  `74aa75d45541f24a9f587e32fb582e476677e53738f1499791411334d146e4e3`). Neither it nor `atum.team-space/1`, which pins it, is edited. This pack is the
  `company-workspace/1.1` that `atum.team-space/1` names as its successor.
- **Checked by:** `pnpm verify:company-workspace-contract` (both independent checkers, the deterministic
  authoring check, a reference interpreter for the invitation traces, and the Shell's real v1 and 1.1
  handlers). The provider replays the same fixtures against the SQL in 0248's pgTAP suite.

The Round 2 review binds this slice (`b19-team-space-plan.md`). Where it differs from the plan's §2 text, this pack
follows Round 2: the plan's "no principal ever reaches a client" is replaced by the projection policy below.

## What changes, in one table

| Need | 1.1 |
|---|---|
| Ask for the new shapes | request header `Atum-Company-Wire: 1.1`; answers carry `schemaVersion: 2` |
| Invite a person | `memberHandle` (`@lan_nguyen`); admin check before any handle lookup; one normalized refusal |
| Name a member | `memberRef` (opaque, company-scoped) plus `handle`, `displayName`, optional `avatarUri` |
| Leave | `POST …/{companyId}/leave`; replayable acknowledgement |
| Remove | `remove-member` by `memberRef`; same revocation core |
| First channel | `create` seeds a default channel in its transaction |
| Who may create | server-side pilot admission, closed refusal `company_creation_closed` |

## Compatibility: v1 stays byte compatible

Old parsers are exact. The desktop (`apps/desktop/electron/matrix/company.ts`, `parseMatrixCompanyResponse`) and
the Shell (`apps/shell/src/lib/matrix-company-workspace.ts`, `member()`, `snapshot()`, `listResult()`) reject any
key they do not know, and the desktop rejects any `schemaVersion` other than 1. So a 1.1 shape must never be sent
to a caller that did not ask for it. The pack makes that checkable instead of promised: the `v1.*` messages restate
the shipped wire, their accepted fixtures are what today's parsers accept, and their rejected fixtures show each
1.1 addition (a `handle` on a member, `canCreate` on the list, `inviter` on an invitation, `defaultChannelId` on a
snapshot, `schemaVersion: 2`) failing the v1 shape. `apps/shell/src/lib/matrix-company-workspace.v1-contract.test.ts`
feeds the same fixtures to the real Shell handler: every v1 fixture is served, every 1.1 body is refused.

Rules a provider must keep:

1. **The entry point chooses the wire, never the data.** Without the header the answer is the v1 answer for every
   input, even for a company that has a default channel, a left member or a retired sibling. 1.1-only fields
   never appear in a v1 answer. The v1 database function's results are byte-identical before and after the 1.1
   migration (S2 proves it with golden results, not by reading code).
2. **A 1.1 database entry point is new.** The v1 function is not widened, because the Shell validates its result
   with exact keys and would answer 503 to a wider one.
3. **State written under 1.1 is valid under v1.** A left member is `revoking`/`removed` exactly like a removed one.
   The default channel is an ordinary channel named `general`. A retired company has no active member and is not
   listed.
4. **Rollout order:** database entry points, then Shell (header-aware routes, `leave` admitted by the middleware and
   `MATRIX_COMPANY_ROUTE_ACTIONS`), then clients. **Rollback:** clients, Shell, database, in the reverse order. A
   rolled-back Shell ignores the header, so a 1.1 client sees `schemaVersion: 1` (below).
5. **A 1.1-only request sent to a v1 server does nothing.** `leave` is an unknown action there (404 before
   authentication). `invite` with `memberHandle` and `remove-member` with `memberRef` fail v1's exact-key check
   (400) before any effect. The fail-closed behavior is why no extra capability handshake is needed for writes.

## Version selection

`Atum-Company-Wire: 1.1` on a request selects 1.1. Absent selects v1. Any other value is `400 matrix_400` with no
effect. The header applies to the company workspace actions and the channel directory actions listed in
`selection.applies_to`; the files, project source/reader/brief, wallet and funding actions keep their own packs and
ignore it. Answers to header-bearing requests are `no-store` and `Vary: Atum-Company-Wire`.

Why a header: reads have no body, and v1 rejects every query string (400), so neither a body field nor `?wire=` can
carry the choice. A new route would duplicate the middleware admission and the native client's path table. A header
is ignored by a server that predates it, which is the graceful direction for a client that may meet either server
during rollout or rollback.

Why `schemaVersion: 2` as the marker: it is a second fence. The desktop's v1 parser rejects it on its first check, the
Shell's on its exact-key check, and a 1.1 client tells the two servers apart from the body alone. Channel snapshots and directories
use `schemaVersion: 2` under the header for the same reason; their frozen v1 shapes are unchanged.

Client rules:

- Probe with `GET /companies` plus the header at session start. `schemaVersion: 2` means 1.1. `schemaVersion: 1`
  means a v1 server: hide handle invite, members with names, leave and the default-channel label, and use v1.
- Send 1.1-only writes only after a `schemaVersion: 2` answer in this session. After any 404 on `leave`, any 400 on
  a 1.1 write, or any `schemaVersion: 1` answer, probe again before showing an error as the user's mistake.
- Never infer the version from a build or a feature flag. Each answer states it.

## Identity projection

The wire never carried an account secret, and it must not pretend to hide a principal that is public elsewhere:
`GET /api/matrix/v1/aliases/lookup` answers the holder's principal for any assigned handle to any authenticated
person (`spec/public-handles/v1`), and a person's permanent Matrix ID is visible to every member of a room they
share. The v1 wire also shows principals today: `members[].principal`, `memberPrincipals` on channels and projects.
The policy, exactly:

| | v1 wire (no header) | 1.1 wire |
|---|---|---|
| Principal in any answer | as shipped to the audiences that get it today | **never** |
| Principal in any request | `memberPrincipal` on invite, remove-member, project-member | **never**; the direction forbids every key containing `principal` |
| Member identity | `principal`, `role`, `state` | `memberRef`, `role`, `state`, `self`, `handle`, `displayName`, optional `avatarUri` |
| Channel roster | `memberPrincipals` | `memberCount` only (the roster is the company roster) |
| Project roster | `memberPrincipals` | `memberRefs` |

`memberRef` is opaque and company scoped. It is 32 random bytes, base64url encoded (43 characters), created at
the person's first invitation to the company and **stored per (company, principal) in a private table**. It is
reused on readmission, so it is stable for a person in one company for ever, and it is unlinkable to the principal,
the Matrix ID and any other company's ref without database access. There is no key to manage or rotate. A client
never parses or derives one. It is a reference to act on, not a secret: an admin who holds a ref can remove that
member and nothing more.

Per audience, in 1.1:

- **Active member:** active rows only, with `handle`, `displayName`, `avatarUri`, `role` and `self`.
- **Admin:** also `invited` and `revoking` rows with the same fields. A `removed` row keeps `memberRef`, `role` and
  `state` and nothing else; the schema makes `handle` and `displayName` `null` there, so a person's profile stops
  being disclosed to the company when they leave. The server returns at most 100 member rows: every live row
  (`invited`, `active` and `revoking`, which the invitation cap holds at 100) and, only if rows remain, the newest
  `removed` rows. An older `removed` row is omitted; the rule can never hide a live person.
- **Invitee** (not yet a member): only their own invitations, each with the inviter's `handle` and `displayName`
  (both `null` once the inviter is no longer an active member). No `memberRef`, no avatar, nothing about anyone else.
- **Anyone else:** nothing.

`handle` is the current alias at read time (a rename shows at once) or `null`. `displayName` is the person's Matrix
profile name or `null`; clients render it as text, never markup, and fall back to `@handle`. `avatarUri` is the
person's Matrix profile avatar `mxc://` URI and is present only if one is set; it is never an HTTP URL.

## Invite by handle

`POST …/{companyId}/invite` under the header takes `{requestId, memberHandle, role}`. The order is part of the
contract, because the order is what removes the account oracle:

1. Authenticate; the caller must be an **active admin of that company** (else the same 403 as v1). No alias read
   has happened yet.
2. Replay lookup by actor and `requestId` (below).
3. The admin's failed-resolution budget: **10 in 10 minutes and 50 in 24 hours**. Spent means `429
   invite_lookup_limited` with `Retry-After`, for *every* handle, valid or not, so the answer carries nothing.
4. Handle grammar (`^@?[A-Za-z][A-Za-z0-9_]{2,31}$`, at most 33 bytes). A violation is `400`: it depends only on
   the client's own text. It is not counted.
5. Resolve the handle's *current* assignment.
6. Eligibility: an active human on the company's issuer, not invited/active/revoking here, under their own
   membership cap. A removed person is eligible (readmission).
7. Bind and insert.

Every failure at 5 or 6 is the **same** `404 {"error":"matrix_404","details":{"reason":"invite_target_unavailable"}}`:
an unassigned handle, an agent, app or company handle, a suspended or non-person principal, someone already invited
or active or revoking, someone at their own cap. Same status, body and headers, and the reasons are not available
to the client in another form. Providers do the same work on each path; this contract promises no timing
equality, so the budget in step 3 is what bounds enumeration. Each such failure counts against the admin. The
traces `invite-normalized-errors` and `invite-failed-budget` replay it.

**Replay.** A successful request stores operation, company, role, the normalized handle (a leading `@` dropped,
letters folded) and the **first resolved person**. The same `requestId` with the same handle and role is answered
from that person and a fresh snapshot, never re-resolved: if the person has since renamed and someone else holds the
old handle, the replay still answers for the first person. A different handle or role under the same `requestId` is
`409` (changed input), even if the new handle names the same person. A request that failed resolution stores
nothing, so retrying it after the target registers is a fresh attempt. Replay re-authorizes the caller as an admin
and is not counted against the budget. The trace `invite-replay-after-rename` replays the rename case.

`memberPrincipal` is not accepted on the 1.1 wire. Principal invites remain on v1 for internal tooling; they pass the
same humans-only eligibility (an agent principal is refused on both wires; S6 also tests the raw-Matrix path).

## One revocation core

`leave`, `remove-member` and an account-deletion service call are three entry points to **one** internal operation
(`revoke.input`, `revoke.result`; a database function, never a route). It decides, in one transaction:

- **Authority ends at once.** The member row becomes `revoking` and the authority generation advances in that
  transaction, so the person is no longer an active member for list, read, project authority or new channel work.
  Only Matrix cleanup is pending.
- **`revoking` becomes `removed` only after the ban is witnessed** in every channel room registered for the person
  (`atum.company-channel-rooms/1`, `bannedHumanPrincipals`; migration 0196's removal completion), clearing old project grants.
  A person in no room is removed in the same operation. An invited person withdrawn is the same path.
- **Blockers.** If the person is the sole active admin and other members remain: `leave` and `remove-member`
  answer `409 last_admin`; the deletion entry returns `blocked / company_owner_with_members`, the name the
  account-deletion contract already uses. Removing someone else never retires a company.
- **Empty company.** The last active member leaving retires the company (`retired: true` on the acknowledgement):
  invitations withdrawn, channels archived, caps released, never reactivated.
- **Self.** `remove-member` naming the caller's own `memberRef` is `400`; `leave` is the only self path.
- **Admin removing an admin** is allowed while another active admin remains (v1's rule).

`leave` takes `{requestId}` and answers `{companyId, state, retired, authorityGeneration}` with `state` `revoking`
or `removed`. Its replay is answered from the stored request of the same actor and `requestId` **even after the
actor has stopped being a member**, with the current state, so a lost answer can be retried to `removed`. This is
the one place a replay is answered without a membership check, and it reveals nothing the same actor did not
already ask. `remove-member` returns `{companyId, memberRef, state, authorityGeneration}` and its replay re-authorizes
the admin. The deletion lane treats a company as finished only when its result is `removed` or `noop`; `revoking`
means wait, `blocked` means the deletion is blocked. A deletion call is idempotent on person and company.

**Readmission and history, said honestly.** A removed person can be invited again; it is the same membership row
and the same `memberRef`, a fresh invitation they must accept (the state machine requires `removed → invited →
active`), into the **same channel rooms**. Channel rooms are plain, shared-history rooms (`atum.company-channel-rooms/1`):
once readmitted, the person reads the room's whole history again, including messages sent while they were removed.
Nothing a person already received is taken back when they leave. **Project grants are fresh:** none of the old ones
is restored (`atum.team-space/1`). A person who is `revoking` cannot be re-invited yet (the normalized refusal).

## Default channel

`create` inserts the company and its default channel in one transaction, for both wires. The channel has a stable
UUID, `systemKey: "default"` and the stored name `general`; a v1 client simply sees a channel called `general`, and
1.1 clients show their own localized label (`#chung` in Vietnamese) when `systemKey` is `default`. A replayed `create`
returns the same company and the same `defaultChannelId`; at most one default channel exists per company. The
company's room is provisioned later by the manager, so `create` succeeds with the channel `provisioning` and the
room `not_provisioned` when channel rooms are off. In every other respect it is an ordinary channel: `archive`
applies to it like any other channel (the earlier archive refusal was cut at S2).
A company created before the migration has none (`defaultChannelId: null`); production has no company today.

## Pilot admission

Who may **create** a company is the server's decision. Now: an owner/pilot allow-list of principals. Later:
public, only after the account-deletion service entry above is live (S7). Hiding a button is not enforcement. A
refused `create` is `403 {"error":"matrix_403","details":{"reason":"company_creation_closed"}}` on 1.1 (plain `403`
on v1). `list.canCreate` is an advisory hint so a client can hide the button; the server still decides at `create`.
Admission gates creation only: invitations, acceptance and every other operation are open to any signed-in person
the company's own rules allow. A replayed `create` that already succeeded is answered and admission is not
re-evaluated. The existing ten-companies-per-person cap and the membership caps are unchanged.

## Out of this pack

Invite links (S5, frozen later after the handle path is proven), Drive, search, projects beyond the identity
projection of their rosters, funding, readers and every Company AI service. A request for any of them under the
header gets the v1 answer from its own pack. The controller keeps `companyProjectReaders` and the Company AI
services off; this pack authorizes no assistant or agent in a company channel.

## Using the fixtures

A provider's tests load `fixtures/`; every `accept` file must be produced or accepted and every `reject` file must be
refused with the status the README names. The `*.trace.json` files are replayed by the reference interpreter in
`spec/_tools/company_workspace_contract.test.mjs`; a provider's pgTAP or integration test should replay the same
traces against the real function. Desktop (S3) and phone (S4) parsers should load the `v1.*` fixtures too, to show
an old build is unchanged, and the 1.1 fixtures to show the new build reads exactly what is specified.

## Open points for the next slices

- **S2 (platform):** (a) migration number from the registry at build time; (c) the pilot allow-list's storage and
  who edits it; (e) the failure budget's storage, given the global quota lock C1 flagged as unmeasured; (f) a
  role-change operation is not in this pack, so a sole admin who wants to leave a company with members must invite
  another admin first. Resolved at S2: (b) `memberRef` is 32 random stored bytes, no key; (d) the default-channel
  archive refusal was cut; (g) the 100-row snapshot rule is kept with live rows first, which can never hide one.
- **S3/S4 (clients):** feature-detect with the probe, keep the v1 parser for `schemaVersion: 1`, add `memberRef`
  based removal, never persist a ref across companies, key the `leave` request and keep it until its acknowledgement is
  `removed`, and show the non-E2EE notice before the first send. The phone reads, sends, accepts and leaves; admin
  actions stay on the desktop.
