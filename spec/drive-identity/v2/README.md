# `atum.drive-identity/2`: Drive identity and configuration between the domain authority and the Drive companion

**Version 2 (2026-10-05, atum-platform PR #468, Drive open to every signed-in person).** It
amends `/1` where opening Drive changed it, as DR-3 asks (the contract first); every other rule
is `/1`'s, unchanged. What changed:

- **§2.5** A person's first connect also creates their mapping: the ingress calls
  `atum.drive_ingress_provision_begin` (migration 0184) for an active human with none, and holds
  the request while the private provisioner creates the account. The shell's
  `POST /api/matrix/v1/drive/account` still exists and records the same mapping.
- **§6.2** The ingress's refusals, completed: 400 `invalid_path`; 403 `not_allowed`,
  `route_not_allowed`, `not_owner`, `invalid_destination`, `depth_not_allowed`,
  `public_links_disabled`; 404 `upload_not_found`; 429 `too_many_uploads` and 503 `provisioning`,
  both with `Retry-After` (`ingress.denial`).
- **§6.3** One more unauthenticated route: `GET /atum/open` (`unauthenticated.allowlist`).
- **§6.7** The ingress's database role executes exactly two functions.
- **§6.8–§6.10** (new) the route policy, the per-person upload ledger, and the refusal log line.
- **`drive.open.response`** (new): what `GET /atum/open` answers.

- **Row:** G8-01 of the public launch plan (the identity and configuration contract between
  DA and DC), written by CO on 2026-09-29.
- **Sources:** the cloud plan §6 and §11 (atum-app
  `codex/plan-cloud-agents-and-drive@a8fe72d533`), its source audit §A–§C, and a recheck of
  the audited settings at the pinned releases below (2026-09-29, through the GitHub API).
- **Provider:** DA (Drive authority: provisioning, the mapping and the ingress; G8-26, and the
  S2 proof G8-03). **Consumer:** DC (the companion, G8-32). **Also bound:** ID registers the
  companion's MAS client; HO deploys OpenCloud with the configuration of §4 and keeps its
  origin private.
- **Status:** unmerged v1 candidate; frozen only when merged. `contract.json` uses
  the checker's `frozen` enum for pin-ready consistency, not merge/release evidence.
  Runtime behavior must be **proved by S2**: if S2 shows a rule here cannot hold,
  S2 stops and this contract gets a new version; the rule is never quietly relaxed.
- **Agreement (2026-09-30):** DA agreed with six amendments
  (`docs/reviews/2026-09-29-da-provider-drive-identity.md`) and ID to §3 with one correction
  and three facts (`docs/reviews/2026-09-29-id-provider-drive-identity.md` on
  `feat/id-opaque-ids-alias-directory`); both are folded in below. DC agrees to the
  boundary with DC-1–DC-7 obligations in app
  `b03dbd73917c2aa2ce70cbbc3201997a037eaeeb`,
  `docs/reviews/2026-09-30-dc-launch-provider-response.md`; the clarifications below
  retain S2 and lifecycle/package acceptance, not an implemented companion. Each amendment's disposition is in
  `docs/reviews/2026-09-30-co-contract-reconciliation.md`.

This covers the **human** Drive identity only. Agents and cloud tasks never receive a Drive
identity: they reach files through DA's trusted file adapter and per-task grants, fixed by
`atum.cloud-execution/2` after S2.

## 1. Pinned releases

| Component | Release | Commit | Licence |
|---|---|---|---|
| OpenCloud server | `v7.2.4`, the current **production** release (2026-08-21). The newer `v8.0.1` is a rolling release and is not used for the launch | `1770793f2657e153836c32d32dd6d256b8531d3d` | Apache-2.0 |
| OpenCloud desktop (the companion's base) | `v4.0.0` (2026-09-03) | `9f701e6db2e101cb3247d3331647a60266e83b0f` | GPL-2.0-or-later |
| MAS | `1.24.0`, as deployed (`deploy/chat/compose.yaml`, pinned by digest) | `c7c13a2137f03abcff2e7619f4a10611c0cd5f9a` | AGPL-3.0-only |

At `v7.2.4` the server still has every setting §4 relies on (`none` verification,
`GRAPH_USERNAME_MATCH`, the service-specific WebFinger client, the claim mappings,
autoprovisioning off, basic auth off). At `v4.0.0` the desktop still requests
`openid offline_access email profile` by default and still takes its client ID and scopes
from WebFinger. HO records the server image's digest at the first pull; S2 runs against it.

## 2. Who gets a Drive identity

1. Only an **active human principal** whose identity is from the pinned MAS issuer.
   Agent, app and organization principals never do.
2. DA provisions it, idempotently, through OpenCloud's Graph administration API from the
   trusted zone. OpenCloud's own autoprovisioning is off, and no public route can create or
   change a directory user.
3. The OpenCloud **username is the exact MAS subject** of that principal (its
   `principal_identities.subject`, a ULID). It is a machine key: never shown, never a handle
   or an email, and never changed. Because MAS subjects can start with a digit, this
   deployment sets `GRAPH_USERNAME_MATCH=none`. `principal_identities.subject` itself accepts
   1 to 1,024 characters (0132), because resolution stores whatever MAS returns, so DA's
   provisioner checks the subject **before any Graph call**: only a canonical ULID
   (`[0-9A-HJKMNP-TV-Z]{26}`, the `mas_subject` type) from the pinned issuer; anything else is
   refused with `403`, unprovisioned. It never normalizes case: the username must be
   byte-identical to the subject.
4. DA keeps the permanent **mapping** (`mapping.record`): the principal, the issuer, the
   subject, the username, OpenCloud's internal user ID and the personal space ID, and its
   state (the `drive_mapping` machine). A mapping is never repaired by deleting and
   recreating a user.
5. Provisioning happens when the owner turns Drive on, before the companion's first sign-in:
   `POST /api/matrix/v1/drive/account` (and `/api/matrix/web/v1/drive/account`) with exactly
   `{}` (`drive.account.request`: any key is refused) returns `drive.account.response`. It resolves the owner from the token, is a native
   route like the others (on the middleware's exact bearer allowlist, as the browser adapter's
   is), and is idempotent per principal; it needs no bound beyond that, since there is one
   mapping per person. The storage quota is CM's entitlement.
   **(v2)** The companion's first authenticated request does the same for a person who has no
   mapping yet: the ingress (§6) introspects the token, then calls
   `atum.drive_ingress_provision_begin(issuer, subject)`, which records the canonical pending
   mapping only for an active human (never an agent's account, a suspended or a deleted one; it
   answers just the mapping's state), and holds the request up to 45 s, polling the SQL facts,
   while the private provisioner creates the OpenCloud account and personal space; then the
   request goes through, or the ingress answers 503 `provisioning` with `Retry-After: 10`.
6. **Suspension** moves the mapping to `suspended` in the suspension's own transaction, as
   0153 withdraws a suspended principal's executors. Disabling the OpenCloud user is an
   external Graph call, which can't run inside that transaction, so it is delivered through an
   outbox with retries, like the app lifecycle outbox; the ingress checks the principal and
   the mapping on every request (§6), so a lagging disable authorizes nothing. Restoring the
   principal restores the mapping the same way: a mapping is an account, not a session, so
   unlike an executor it does come back. A mapping still `provisioning` when its principal is
   suspended stays `provisioning`: the provisioner checks the principal before each Graph call
   and rechecks the active human principal inside the final publication transaction,
   and the ingress refuses a suspended principal whatever the mapping says (§6).
   Restoring an incomplete mapping does not make it active; idempotent provisioning must
   finish first. This is CO's reading of C2, **confirmed by DA** on 2026-09-30 in
   `docs/reviews/2026-09-30-da-provider-confirmations-g8.md`. The OpenCloud transition
   proof remains G8-26/S2, not a claim of implementation here.
7. **Deletion keeps a tombstone.** Deleting the account moves the mapping to `deleting`; DA
   deletes the OpenCloud user and its files under the retention policy (G6-06·DA) and keeps
   the mapping row as `deleted`, which is final, so a subject is never provisioned again into
   an old space or ID (§2.4's rule, applied to deletion).

## 3. The companion's MAS client (ID)

- A native, public MAS client (`client_auth_method: none`, no secret) used only by the Drive
  companion, distinct from the Matrix app's native clients, the browser clients, and the
  platform's introspection and operator clients. ID adds it in its own MAS overlay file:
  MAS concatenates client lists across its configuration files, so the overlay leaves the
  other clients, keys and secrets alone (the Mac's clients kept working in ID's proof).
- Authorization code with PKCE, through the system browser, with loopback redirect URIs. MAS
  matches a registered loopback redirect ignoring **only the port**: a registered
  `http://127.0.0.1/` matches `http://127.0.0.1:53682/`, but not
  `http://127.0.0.1:53682/callback`, nor `http://localhost:53682/`. So S2 records the exact
  redirect the upstream desktop at `v4.0.0` sends (its host and path), and ID registers
  exactly that for each IP literal the desktop may use (`127.0.0.1`, `[::1]`), and
  `localhost` only if the desktop insists on it (RFC 8252 prefers the IP literals).
- The only scope is `openid`. MAS's stock policy rejects `offline_access` and `profile` (and
  would grant `email`); **the ingress refuses any scope but `openid`** (§6), and WebFinger's
  override (§4) keeps the companion asking for `openid` alone. The policy can't narrow scopes
  per client, and no MAS change is needed. A wrong WebFinger scope would meet MAS 1.24's
  refusal page, which can't render a scope violation ("could not render template
  pages/policy_violation.html"), so S2 checks the scopes the desktop actually asks for.
- **Refresh tokens without `offline_access`** (checked in MAS's source and on the pinned
  stack by ID): every authorization-code grant returns a refresh token, whatever the scope;
  refreshing consumes it and issues a new pair; a consumed token is accepted once more only
  while its successor is unused (a retry tolerance), and refused after. S2 repeats this with
  the real companion; if it didn't hold, S2 would stop and the choice would go back to the
  owner, and MAS's general policy would not be relaxed.
- **Consent:** the companion is Atum's own, with a loopback redirect, PKCE and `state`, the
  same case as the Mac's native clients, so ID adds it to the consent template's first-party
  list: one browser trip, no consent click.
- **UserInfo** returns `sub` (the MAS user's ULID) and `username` (the Matrix localpart). With
  `PROXY_USER_OIDC_CLAIM=sub` and `PROXY_USER_CS3_CLAIM=username`, OpenCloud looks up the user
  whose username is the ULID (§2.3). A new person's localpart is opaque (`user-<32 hex>`,
  G4-18g), so the extra claim reveals nothing; handles live only in the platform's alias
  directory (0154), and renaming one never touches MAS, the subject or Drive.
- **Revocation:** a revoked token is inactive at MAS's introspection from the next call. The
  locked and deactivated user cases are G4-09·ID's proof on the pinned MAS.

## 4. OpenCloud's identity configuration (DA's values, HO's deployment)

`opencloud.identity_env` lists every identity-relevant setting and its required value:

| Setting | Value | Why |
|---|---|---|
| `OC_OIDC_ISSUER` | The pinned MAS issuer | One issuer |
| `PROXY_OIDC_ACCESS_TOKEN_VERIFY_METHOD` | `none` | MAS access tokens are opaque; OpenCloud still authenticates each token at MAS's UserInfo |
| `PROXY_AUTOPROVISION_ACCOUNTS` | `false` | Only DA provisions |
| `PROXY_USER_OIDC_CLAIM` | `sub` | Users are found by subject |
| `PROXY_USER_CS3_CLAIM` | `username` | …which is the OpenCloud username (§2.3) |
| `GRAPH_USERNAME_MATCH` | `none` | Digit-leading ULIDs |
| `WEBFINGER_DESKTOP_OIDC_CLIENT_ID` | The companion's client ID (§3) | The service-specific setting |
| `WEBFINGER_DESKTOP_OIDC_CLIENT_SCOPES` | `openid` | Overrides the desktop's defaults |
| `PROXY_ENABLE_BASIC_AUTH` | `false` | No password path around the ingress |
| `PROXY_INSECURE_BACKENDS`, `OC_INSECURE` | `false` | TLS validation stays on |

The shared `OC_OIDC_CLIENT_ID` and `OC_OIDC_CLIENT_SCOPES` are **not set**: they change the
defaults of every OpenCloud client, not just the desktop's. OpenCloud's machine-auth key
belongs to the trusted zone only and never appears in this document or on a worker host.
HO also turns off services the launch doesn't use, so that OpenCloud's web bundle never
becomes part of Atum's interface (the cloud plan §11); which ones is S2's inventory.

## 5. The companion's configuration (DC)

`companion.config` is what the Atum build of the companion ships with: the Drive origin, the
issuer, the client ID, the scopes (`openid` only), a loopback redirect, the personal space,
virtual files off, and debug HTTP logging off. What WebFinger advertises must equal it.
The config's `loopback.hosts` is a permitted IP registration set, not proof the
pinned binary listens on both families. v4.0.0 source uses IPv4 `127.0.0.1` and
the root callback, not `/callback` or `localhost`; S2 records the actual normalized
URI and ID registers only proved listeners. Missing/mismatched issuer, client,
subject or wider discovery scopes stop login before a grant; dynamic registration
never substitutes another client (DC-1).

The companion also:
1. Keeps its refresh token only in the operating system's credential store; never in
   command-line arguments, environment variables, files or logs. Enrollment/rotation
   is not durably ready until the secure-store write succeeds. Serialize rotation;
   a failed/lost write pauses new sync with edits/journal retained, no plaintext
   fallback or resurrection of consumed tokens. Recovery uses proved MAS tolerance
   or a fresh browser sign-in, not unlimited replay (DC-2).
2. Owns each sync journal with exactly one process, including separate configuration
   directories, canonical-path aliases and update overlap. Acquire ownership before
   opening/mutating the journal and hold it through shutdown. Reuse upstream exclusion
   if sufficient; add a narrow guard only if the two-process proof exposes a gap (DC-3).
3. Syncs only a folder the person explicitly enrolled. It never renames `~/Atum`, never
   uploads a home directory, never creates a duplicate workspace, and never infers a delete
   from a folder that is temporarily unavailable. Adoption requires exact canonical
   account/space/root/journal binding and approved safe inventory; a matching binding
   resumes, a foreign/ambiguous one refuses without remapping or suffix folders.
   Preserve both sides of collisions and exclude credentials, journals, managed
   databases/runtime and paid-source material. Upstream detach destroys the journal
   and is not resume/account-switch cleanup (DC-4).
4. On sign-out or an account switch, removes that account's tokens and stops its sync; the
   local files stay. Stop new sync immediately; acknowledge secure-store deletion
   before claiming token removal. Failure stays visible/pending, cannot authorize
   another account to reuse that binding, and leaves files/dirty journal recoverable.
   An issued write may finish: reconcile it, never assume logout undid it (DC-2/DC-4).
5. Handles pause, quit, sleep and wake, and keeps syncing after the Atum window closes when
   the person chose so.
6. Contains no Atum proprietary code. Its complete source, for every version distributed,
   is published under the GPL with build instructions (G6-12·LG, G8-32).

How Atum starts, stops, updates and reads the status of the companion on the Mac is a
separate interface between RT and DC (G8-39·RT), proposed by RT.
DC-5/6 require account/root/dirty/conflict/auth/cleanup status, exclusive update
handoff and recovery without token transfer or renderer journal writes. 401 uses
bounded same-client refresh/re-auth; 403 pauses on refusal/provisioning/suspension;
503 preserves enrollment/files while unavailable. No password/token-paste bypass.
The independently packaged GPL-2.0-or-later fork already exists publicly as
`atum-platform/atum-drive-companion` (owner row G8-32·OW); repository creation is
not a remaining decision, nor proof of S2, implementation, notices or signed release.

## 6. The ingress (DA)

One public Drive origin, in front of OpenCloud, whose own origin is not reachable from the
internet (HO).
1. **Every protected request is introspected at MAS**, with no positive cache. It is allowed
   only when the facts of `ingress.allow_facts` hold: the token is active, an
   `access_token`, issued to the companion's client, with scope exactly `openid`, unexpired,
   `nbf` at most five seconds ahead, and `iss` (when present) the issuer; its subject maps to
   an active principal whose kind is `human`, whose subject is not an agent's or an app
   proxy's MAS account (`boundAsAgent: false`; resolution already refuses those subjects, and
   the ingress states it so that S2 tests it with an agent's own `openid` token), with an
   `active` mapping.
2. A refused request gets `ingress.denial`: `401` with `WWW-Authenticate: Bearer` (the
   companion signs in again) for a missing, inactive, expired, wrong-client, wrong-scope or
   wrong-issuer token; `403` for a principal that isn't provisioned, is suspended or isn't
   human; `503` when MAS or the database can't answer, so it fails closed. **(v2)** Also: `403
   not_allowed` (outside the allowlist), `route_not_allowed`, `not_owner`,
   `invalid_destination`, `depth_not_allowed` (§6.8), `public_links_disabled`; `400
   invalid_path` (§6.8); `404 upload_not_found` and `429 too_many_uploads` with `Retry-After`
   (§6.9); `503 provisioning` with `Retry-After` (§2.5).
3. Without a token, only `GET /status.php` and `GET /.well-known/webfinger` pass
   (`unauthenticated.allowlist`), and **(v2)** `GET /atum/open`, which the ingress answers itself
   without reading any credential: `{"open": true}` exactly when its allowlist is everyone
   (`drive.open.response`), nothing about any account. The companion's host app sets Drive up on
   its own only while it says `true`. OpenCloud's own default list of unprotected routes at
   `v7.2.4` is longer (its web interface at `/`, OpenID and OCM discovery, the built-in
   identity provider, sign-in pages, federation discovery); none of them passes the ingress.
   S2 confirms the list; adding a path is a new version.
4. The only credential the ingress accepts is a MAS bearer. Basic authentication, OpenCloud
   app tokens (`/auth-app/tokens` included) and cookies are refused, so nothing reaches
   OpenCloud around the introspection.
5. The allowed request goes on to OpenCloud with its bearer, where OpenCloud's own UserInfo
   check runs too. Revocation takes effect at the ingress on the next request; OpenCloud's
   ten-second UserInfo cache sits behind the ingress and authorizes nothing by itself.
6. The ingress logs identifiers, timings and reasons, never tokens or file contents.
7. **Where it runs:** the ingress is DA's code on HO's host, in front of OpenCloud's private
   origin: a small service under `services/drive-ingress/` (as the gateway is), not the Next
   shell, so Drive traffic never goes through the shell. It calls one DA-owned SQL check (an
   active human principal and an active mapping for a subject) through a database role that
   can execute only that function. **(v2)** Two functions: that check
   (`atum.drive_ingress_subject_check`) and the first connect's
   `atum.drive_ingress_provision_begin` (§2.5); nothing else.
8. **(v2) Route policy.** Default deny: after identity, a request must be one of the route
   families Drive's engine uses (WebDAV `spaces/<id>`, `spaces/trash-bin/<id>`,
   `files|trash-bin|avatars/<user>`, `meta/<file id>`, the `webdav` home, `/data` transfers,
   read-only Graph `/me…` and `drives/<id>…`, OCS capabilities, user, config, reading shares,
   notifications) and may name only the caller's own published personal space, their own MAS
   subject, or a file ID that is exactly `<their space>!<node UUID>` (`not_owner` otherwise;
   anything else `route_not_allowed`). Encoded slashes, empty and dot segments are `invalid_path`;
   a COPY/MOVE `Destination` gets the same check (`invalid_destination`); `PROPFIND Depth:
   infinity` is `depth_not_allowed`. Every route that resolves or mints a public link is
   `public_links_disabled`, before any credential is read.
9. **(v2) Uploads in flight.** OpenCloud checks the quota once, when an upload starts, against
   committed files only. The ingress keeps each person's uploads in flight within one quota's
   worth of bytes (the configured per-person quota): a `PUT` holds its `Content-Length` while it
   runs, a TUS upload its `Upload-Length` from its creation until OpenCloud reports it finished,
   and one `COPY` runs at a time; past that, `429 too_many_uploads` with `Retry-After`. One upload
   is admitted alone whatever its size (OpenCloud's own check judges it). A TUS transfer the
   ingress did not see created, or one idle for an hour, is `404 upload_not_found`, and the
   companion starts that file again.
10. **(v2) Refusal log.** One line per refused request: status, reason, method and route family
    (`drive_ingress_refused status=403 reason=route_not_allowed method=PROPFIND route=dav`), never
    an ID, a path or a token (§6.6).

## 7. What S2 proves against this contract (G8-03)

Two synthetic human principals stay distinct; a token of another MAS client, an agent's
token (its own `openid` token included) and an unprovisioned subject are refused; the
desktop's exact loopback redirect is recorded (§3); expiry, logout, suspension and revocation
work through the ingress; refresh rotates without `offline_access`; renaming a Matrix handle
changes nothing in Drive; the upstream desktop at `v4.0.0` signs in without pasting a token
and survives sleep, wake and account switch; no worker host can reach OpenCloud's internal
APIs or its machine key. It also measures introspection and UserInfo load on MAS and the
real revocation latency.

## 8. Conformance and agreement

`contract.json` holds the shapes, the `drive_mapping` machine and the fixtures;
`pnpm verify:g8-p0-contracts` checks them. **(v2)** The provider's conformance: the ingress's
seam tests (`services/drive-ingress/test/*.seam.test.ts`) and CI's `verify / drive-isolation`
(`deploy/drive/ci`), against the real OpenCloud 7.2.4, the real MAS and every migration. Fixtures use placeholder configuration: issuer
`https://auth.atum.test/`, Drive origin `https://drive.atum.test`, client ID
`01JDRVCMPNXQ7R8S9T0V2W3X4Y`. Before merge DA (provider), DC (consumer) and ID (§3) agree on
the PR. **Status on 2026-09-30:** DA/ID agreement is incorporated, and DC's
DC-1–DC-7 response is retained with its acceptance obligations above. The 15
proposed S2/release cases in that response are not runs performed here. The exact
root/binary secure store, conditional-write/unknown-effect and lifecycle/package
gates remain open. After merge/release a change requires `atum.drive-identity/2`;
this unmerged clarification retains v1 (DC-7).
