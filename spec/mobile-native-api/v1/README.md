# `atum.mobile-native-api/1`: the iPhone's sign-in and its admission to the native domain API (contract a)

- **Contract:** a of the iPhone plan's contract track (atum-app
  `docs/plans/2026-10-05-atum-iphone-app.md` §9.1, at
  `c9da67e157095f5037736dfb35587512908bf690`). It answers the consumer kickoff atum-mobile
  `docs/contracts/a-native-identity-api-v1.md` at `c81c99cb4e17e1abc18a8629c1e4eb66d279d388`.
  CO wrote it on 2026-10-05.
- **Status:** provider contract v1. It is written but not deployed. No iOS MAS client is
  registered, no association file is served, and the shell admits no phone token. The probes
  are in `docs/evidence/2026-10-05-mobile-provider-probes.md`. `contract.json` uses the
  checker's `frozen` enum for a pin-ready pack. Once merged, the pack is immutable, and any
  change is `atum.mobile-native-api/2`.
- **Named owner:** the Claude coordinator on the MacBook, session
  `21aea054-600f-49a6-9580-f389a3cd54a0`. It holds CO (atum-app
  `docs/PUBLIC-LAUNCH-CHECKLIST.md` line 126 at `43ffc0fe3e810604d02b136de445ceb8bdce4d43`)
  and HO (line 1690 there), and wrote this pack. The build workstreams are ID (§3, §4) and DA
  (§6). Both read "Held by: open" in the tracker, so until the owner names holders they run as
  lanes under the coordinator. Codex integrates the consumer side in atum-platform/atum-mobile.
- **Consumer:** the Atum iOS app (atum-platform/atum-mobile).
- **Owner decisions, decided 2026-10-05:** O1, dedicated iOS MAS clients (§3); O2, the
  callback and association host is `api.atumplatform.com` (§4). The owner also decided to build
  a native iPhone app (§0).
- **Builds on**, at atum-platform main `2ee67773e1181f8b407fa166bcf373117f257bb7`:
  - `apps/shell/src/lib/matrix-authority.ts` and `apps/shell/src/middleware.ts`;
  - `docs/operations/matrix-domain-authority.md`;
  - `deploy/chat/prepare.py`, `deploy/chat/templates.py` and `deploy/chat/drive_clients.py`;
  - the frozen packs `atum.cloud-first-use/1`, `atum.cloud-execution/1` and
    `atum.drive-identity/1`.
- **Agreement:** pending. ID and DA review this pack on its PR. Codex reviews it as the
  consumer.

## 0. What this supersedes

On 2026-10-05 the owner decided to build a native iPhone app. The decision is recorded in the
atum-app iPhone plan at `c9da67e157095f5037736dfb35587512908bf690`: its Context (the route),
D11 (the separate private repository `atum-platform/atum-mobile`), the release matrix (§5) and
the contract track (§9.1).

**For the native iPhone app only,** that decision supersedes the launch plan's owner decision
A3 as `atum.cloud-first-use/1` records it: "no native phone runtime in this launch". The frozen
packs are not edited. This table is the record.

| Frozen text | Where | Now, for the native iPhone app |
|---|---|---|
| "the phone entry is the responsive browser client, A3; no native phone runtime in this launch" | `cloud-first-use/1`, header, Consumers line | A native iOS client exists: this pack. The browser client stays the phone entry until the app ships, and for anyone who uses a browser |
| "A phone or web account reaches it through the browser adapter (§5)" | `cloud-first-use/1` §2 rule 2 | The iPhone app reaches the same operations on the native routes, `/api/matrix/v1`, with its own clients (§3, §6). Rule 1 (idempotent first sign-in) applies unchanged |
| "The web and phone entry (A3) calls the same operations at `/api/matrix/web/v1`" | `cloud-first-use/1` §5 | The browser keeps `/api/matrix/web/v1`; the iPhone app calls `/api/matrix/v1`. Native routes still refuse any `Origin` and every browser-client token, and the browser adapter refuses iOS tokens |
| "Browser and phone clients call the same operations through the browser adapter" | `cloud-execution/1` §3 | As above |
| "a phone or web account reaches it through the browser adapter" | `cloud-execution/1` §1, the first sign-in row | As above |
| The phone's first sign-in and wallet "through the browser adapter" | `launch-p0/1` §3 rows | As above |

**Nothing else in those packs changes.** Every body, response, error, state and rule they
define applies to the iPhone app as it does to the Mac. This record needs no
`cloud-first-use/2`: no wire shape changes, and only the set of admitted native clients grows
(§6).

**One later need is not covered here.** Web account deletion (`atum.account-deletion/1` §2)
needs two more browser-adapter operations, `GET` and `POST /api/matrix/web/v1/account/deletion`.
`cloud-first-use/1` §5 closes the adapter's list ("and nothing else"), so adding them widens a
frozen list. That is an amendment, which the repository makes a new version directory
(`spec/_tools/README.md`). Neither this pack nor `atum.account-deletion/1` makes it. It is
`atum.cloud-first-use/2`'s, or a successor adapter pack's, when the web's deletion path is
ready. The native deletion routes are under `/api/matrix/v1` and need no amendment.

## 1. Purpose

A person with an existing Atum account signs in on an iPhone with the same MAS identity as on
their Mac. Accounts are never merged or linked by email. The phone holds two independent
grants:
- the **Matrix grant**, for the homeserver and encrypted chat;
- the **domain grant**, `openid` only, for the native domain API.

M1 is an existing-account TestFlight (plan §1). Phone-first sign-up and Sign in with Apple are
public v1 (`atum.apple-identity/1`).

## 2. Environments

| Environment | MAS issuer | Homeserver | Domain API | Notes |
|---|---|---|---|---|
| Disposable | The `deploy/chat/signup-proof` stack (MAS 1.24.0 and Synapse v1.161.0 at the production digests, with a mock Google) | The stack's | The shell under test | Protocol proof by a scripted driver, in the manner of `signup-proof/drive.mjs`. The stack is local, so the on-device `ASWebAuthenticationSession` proof runs in production (§9) |
| Production | `https://auth.atumplatform.com/` | `https://chat.atumplatform.com`, discovered from `https://atumplatform.com/.well-known/matrix/client` | `https://api.atumplatform.com/api/matrix/v1` | Shell: Vercel `atum-shell-prod`, deployment `dpl_FGvZhbAKptQHpuMhRd5K4DLsQqVG` (production, aliased to `api.` and `account.`), built from `33163f2e4534d763ffc33ad8a5ed7a168b207214` according to the deploying session's record |

There is no staging identity environment, and none is promised. MAS 1.24.0 and Synapse v1.161.0
are source pins (`deploy/chat/compose.yaml` lines 44 and 67). Their running versions on AWS
are recorded by the cutover log (`docs/session-logs/2026-10-04-aws-production-cutover.md`,
"Result" and step 5). They can't be observed from outside.

## 3. The clients (ID)

O1 is decided: two new **static public clients**, separate from the Mac's.

| Client | Scope it requests | Its tokens are used for |
|---|---|---|
| iOS Matrix client | `openid urn:matrix:org.matrix.msc2967.client:api:* urn:matrix:org.matrix.msc2967.client:device:<deviceId>` | The homeserver only. The domain API refuses them (§6) |
| iOS domain client | Exactly `openid` | The domain API only. These are the only phone tokens it accepts |

The stable `urn:matrix:client:*` scope form is used only if it is first proven on the
disposable stack with the pinned SDK.

**Both clients:**
- are `client_auth_method: none`, with no secret;
- have exactly one redirect URI, `https://api.atumplatform.com/oauth/ios/callback`. Both
  clients share it, and the app tells the two flows apart by `state`;
- use PKCE with `S256`. MAS also advertises `plain`, but the client never sends it;
- always send `state` and `nonce`. Each flow (the Matrix grant, the domain grant, and
  `atum.account-deletion/1`'s reauthentication) has its own random `state` and `nonce` of at
  least 128 bits and its own PKCE verifier, kept only in memory for that flow. The app routes the
  shared callback by `state`, and refuses a callback whose `state` it didn't issue or already
  used;
- get ULIDs generated at registration, in the Crockford alphabet. Their values are recorded in
  the delivery record and in the app's build configuration, not in this pack. The fixtures use
  placeholders.

**How they are registered.** An append-only script modelled on `deploy/chat/drive_clients.py`
adds them: a dry run; `--apply` with a 0600 backup of the previous `config.yaml`; `--restore`;
and `--absent-uuids` for rollback. MAS's startup sync never prunes, so a rollback also deletes
the client rows. The script checks the YAML round-trip byte for byte, as the Drive script does.

**Consent.** Both clients join the consent template's first-party list,
`FIRST_PARTY` in `deploy/chat/templates.py` (line 34 on main), as the Mac's `…001` and `…003`
did. This follows the rule `cloud-first-use/1` §5 set for the browser clients: Atum's own
clients, exact HTTPS redirects, PKCE and `state`. PR #446, which replaces the consent page, is
open and conflicting. If it merges first, its list gets the same two entries. It is a matter
of sequencing, not a blocker.

The phone never uses MAS dynamic client registration for either grant. The domain API refuses
dynamically registered clients, because it admits only the client IDs configured in §6.

## 4. The callback host and the association file (ID with HO)

O2 is decided: `api.atumplatform.com`. The shell serves both paths:

| Path | Answer |
|---|---|
| `GET /.well-known/apple-app-site-association` | `200`, `Content-Type: application/json`, no redirect, the document below |
| `GET /oauth/ios/callback` | `200`, a static page reading "Quay lại Atum" / "Return to Atum". It sets no cookie, its query string never reaches an application log, and it carries `Cache-Control: no-store` and `Referrer-Policy: no-referrer` |

```json
{"applinks":{"details":[{"appIDs":["7D5FC62RXD.com.atum.mobile"],"components":[{"/":"/oauth/ios/callback"}]}]},
 "webcredentials":{"apps":["7D5FC62RXD.com.atum.mobile"]}}
```

- `7D5FC62RXD` is the company team ID. `com.atum.mobile` is the App ID. Both are in atum-mobile
  `docs/evidence/2026-10-05-apple-setup.md` at `c81c99cb4e17e1abc18a8629c1e4eb66d279d388`.
- `webcredentials` is what `ASWebAuthenticationSession`'s HTTPS callback requires. `applinks`
  covers exactly the callback path and nothing else.
- **Middleware.** Both paths go into `bypassesBrowserSession` in `apps/shell/src/middleware.ts`.
  Today the association path answers `307` to `/login` on `api.`. The middleware test lists
  both paths and their near misses (a trailing slash, a sibling path).
- **Other hosts.** `auth.` answers `404` for the association path. The apex and `www` answer
  `200` with the website's HTML fallback. They are never used as the association host: Apple
  would read HTML.

## 5. Sign-in (what the client does; the provider's tests check it)

1. **Discover.** Read the homeserver's authentication metadata. Show only the sign-in methods
   MAS's pages offer. In production today that is Google alone: `/login` and `/register`
   answer `303` to the Google upstream `01J00000000000000000000005`. Passwords arrive only
   with PR #446's switch, and Apple with `atum.apple-identity/1`. M1 never sends
   `prompt=create`.
2. **Matrix grant.** Use `ASWebAuthenticationSession` with the `.https` callback (§4) and a
   shared, non-ephemeral session. After the grant, `whoami` must return the device ID the
   scope requested.
3. **Domain grant.** Run a second `ASWebAuthenticationSession`. MAS completes it from the same
   browser session, with no second sign-in.
4. **Subject binding.** Before any domain call is trusted, three subjects must be equal:
   - the `sub` of the Matrix grant's ID token;
   - the `sub` of the domain grant's ID token;
   - `/me.subject`. `GET /me` returns `{issuer, subject, principal}` (`cloud-first-use/1`
     `me.response`). The route is deployed (it answers `401` without a bearer); the shape is the
     frozen pack's and the source's, not yet observed with a token.

   The issuer must be equal too. Both ID tokens are verified against MAS's JWKS, with `aud` =
   their own client and the `nonce` the client sent. On any mismatch the client revokes the
   domain grant, discards it and never links the two. This needs no server change.
   `binding.facts` writes the rule down.
5. **A domain failure** never signs the person out of Matrix and never touches encrypted chat.
   Domain features show "cần đăng nhập lại" / "sign in again", and the client retries when the
   person asks (`domain_grant` machine).
6. **Refresh.**
   - Each grant refreshes on its own, single-flight.
   - MAS rotates refresh tokens on each use. The client stores the new refresh token
     (Keychain, this device only) before it uses the new access token, and never spends one
     refresh token twice.
   - Lifetimes come from `expires_in` in each token response. They are never hard-coded. No
     override exists in source at `2ee67773`, so MAS's stock defaults apply.
   - A `401` from the domain API triggers one refresh and one retry. Another `401` means
     re-authentication of the domain grant only.
7. **Sign-out and revocation.**
   - The client revokes with RFC 7009 `/oauth2/revoke` as a public client, sending
     `client_id`. It revokes the domain grant's tokens first, then the Matrix grant's.
   - Queued revocations survive a relaunch.
   - A revocation from elsewhere (the MAS account page, the Mac's device list, an operator)
     shows up as a domain `401` or Matrix `M_UNKNOWN_TOKEN`. It is never answered with a silent
     sign-in.

## 6. Admission to the domain API (DA)

`/api/matrix/v1/*` accepts a bearer whose MAS introspection is:
- `active: true`, with `token_type` `access_token`;
- scope exactly `openid`;
- unexpired, with `nbf` at most five seconds ahead;
- `iss` either absent or the issuer (MAS leaves `iss` out of access-token introspection);
- `client_id` one of the Mac's domain client `01J00000000000000000000003`
  (`ATUM_MATRIX_NATIVE_CLIENT_ID`) and the iOS domain client.

Identity is only issuer and subject, resolved through `matrix_resolve_principal`, as today.

**The shell change:**
- `introspectedIdentity` accepts a set of client IDs instead of one.
- Two new public settings in Vercel production: `ATUM_MATRIX_IOS_DOMAIN_CLIENT_ID` and
  `ATUM_MATRIX_IOS_MATRIX_CLIENT_ID`. The second exists only so the configuration check can
  prove the two iOS clients differ.
- Every configured client ID must differ from every other: the native, introspection,
  operator, browser domain, browser Matrix, Drive companion and both iOS clients. Otherwise the
  routes answer `503`, as `matrixAuthorityConfig` does today.
- With `ATUM_MATRIX_IOS_DOMAIN_CLIENT_ID` unset, every phone token is refused. That is the
  phone's own kill switch, and the Mac is unaffected.

**Refused:**
- tokens of the iOS Matrix client, of either browser client and of any dynamically
  registered client (`401`);
- any request carrying `Origin` (`403`, as today);
- a `Cookie` header on the routes that check it today (company and alias routes, `403`). The
  phone never sends a cookie, `Origin` or `x-atum-principal` on any route;
- on `/api/matrix/web/v1`, every iOS token. That adapter admits only the browser domain
  client.

Every new or changed route goes on the middleware's exact bearer allowlist, or it answers
`307` to `/login` before it runs.

`native.request_facts` writes these rules as a schema, with placeholder client IDs.

## 7. Resources

The phone calls the native routes with the domain grant's bearer. Bodies are exact JSON
objects with `Content-Type: application/json` exactly. UUIDs are lowercase. The owner is always
the introspected principal and never a field.

"Production today" says where each cell comes from:
- **Probed** cells are the observed answer of shell `dpl_FGvZhbAKptQHpuMhRd5K4DLsQqVG` to an
  anonymous GET (the probes file, with the time). A `401` shows that the path is on the
  middleware's bearer allowlist and reaches the route.
- **Source** cells are read from `33163f2e`, the commit the deploying session's record names for
  that deployment (a prebuilt deployment carries no Git metadata, so this is a record, not an
  observation). They were not observed: a write method, or an answer that needs a valid token.

Neither shows that a route works for a phone token: no phone token is admitted until §6
ships.

| Resource | Method | Request | Response | Idempotency | Production today | Milestone |
|---|---|---|---|---|---|---|
| `/me` | GET | none | `cloud-first-use/1` `me.response` | read | Probed: `401` (13:38:54Z) | M1 |
| `/assistant` | POST | `{}` | `cloud-first-use/1` `bootstrap.response` | One assistant and one starter allocation per account, under any retry (0144) | Source: `POST` handler | M1 |
| `/agents` | GET | none | `agents.response` (this pack) | read | Probed: `401` (14:36:24Z) | M1 |
| `/agents` | POST | `{requestId, displayName}`, name 1–40 characters after trimming | the created agent (0146) | `requestId` | Source: `POST` handler | later |
| `/agents/{assistantId}` | DELETE | none | `{id, status: "retired", sessionCleanup}` | retiring twice never resurrects | Source: `DELETE` handler | later |
| `/agents/{assistantId}/definition` | GET, PUT | PUT: `{expected_definition_revision, expected_identity_revision, display_name, avatar, definition}` | the portable definition (0105) | compare-and-set on both revisions | Source: `GET` and `PUT` handlers | later |
| `/wallet` | GET | none, and no query | `wallet.response` | read | Probed: `401` (13:38:54Z) | M1 (balance only; no purchase call to action) |
| `/wallet/history` | GET | query `limit` (1–100, default 50) and `before` (the previous page's `next`), each at most once | `wallet.history.response` | read | Probed: `401` (14:36:24Z) | M1 |
| `/aliases/lookup` | GET | query `handle` | `alias.lookup.response` | Read, counted against the owner's lookup budget: 30 in ten minutes and 200 a day (0177) | Probed: `401` (14:36:24Z) | M1 (Add friend) |
| `/aliases/current` | GET | optional query `assistantId` | `alias.current.response`, or `null` | read | Probed: `401` (14:36:25Z) | M1 |
| `/aliases/check` | GET | query `handle`, optional `assistantId` | `alias.check.response` | Read, counted against the check budget, the same numbers | Probed: `401` (14:36:25Z) | later |
| `/aliases/claim` | POST | `{handle, requestId}`, optional `assistantId` | `alias.claim.response` | `requestId`; a replay carries `replayed: true` | Source: `POST` handler | later |
| `/cloud/status` | GET | none | `cloud-first-use/1` `status.response` | read | Probed: `401` without a token (13:38:55Z). The cloud flag is off: the controller, which checks the flag before any credential, was probed at `503` `unavailable` (13:38:56Z). Source: with the flag off, a valid token gets `503` `unavailable` (`matrix-cloud-domain.ts` line 53) | public v1 |
| `/cloud/disclosure` | GET | none | `{kind: "cloud", version}` (0159) | read | Source: the same flag and `503` as `/cloud/status`. Not probed | public v1 |
| `/cloud/trial` | POST | `cloud-first-use/1` `trial.request` | `trial.response` | `requestId` | Source: the same flag and `503` as `/cloud/status`. Not probed | public v1 |
| `/cloud/funding` | POST | `funding.request` | `funding.response` | `requestId` | Source: the same flag and `503` as `/cloud/status`. Not probed | public v1 |
| `/cloud/enrollments` | GET | none | `cloud-execution/1` `enrollment.list.response` | read | Source: the same flag and `503` as `/cloud/status`. Not probed | public v1 |
| `/cloud/enrollments` | POST | `enrollment.create.request`, with `ownerDevice` = this phone's Matrix device ID | `enrollment.response` | `requestId`, and convergence on one non-terminal enrollment | Source: the same flag and `503` as `/cloud/status`. Not probed | public v1 |
| `/cloud/enrollments/{id}` | DELETE | none | `enrollment.response` | Idempotent; a revoked enrollment never returns | Source: the same flag and `503` as `/cloud/status`. Not probed | public v1 |
| `/cloud/enrollments/{id}/handoff` | POST | `enrollment.handoff.request` | `enrollment.response` | Guarded by state (`403 wrong_state`) | Source: the same flag and `503` as `/cloud/status`. Not probed | public v1 |
| `/cloud/stop` | POST | `stop.request`; the deployed route accepts `kind: "turn"` only | `stop.response` | `requestId` | Source: the same flag and `503` as `/cloud/status`. Not probed. Reachability is `atum.agent-turns/1` §5 | Not M1 today. M1 only if the owner decides O4, DA builds it and RT honours it (`atum.agent-turns/1` §5); otherwise public v1 |
| `/drive/account` | POST | `{}` | `drive-identity/1` `drive.account.response` | Idempotent provisioning | Source: in the cloud domain, behind the same flag, so `503` `unavailable` while it is off. Not probed | v1.x (plan §5) |
| Account deletion | | | `atum.account-deletion/1` | | Not built (source). Probed: `GET /api/desktop/v1/account` `404` (13:38:58Z) | M1 (plan §5) |
| Apple purchases | | | `atum.mobile-purchases/1` | | Not built (source). Probed: `GET /store/apple/products` `307` to `/login` (13:38:59Z) | public v1 |
| `/store/*` | | Never on iOS. D1 is in-app purchase only, with no PayOS or VietQR (plan §8) | | | Probed: `GET /store/catalog` `401` (14:36:25Z) | never |
| `/apps/*` | | | app-launch v1 | | Probed: `GET /apps` `401` (14:36:25Z) | v1.x |
| Official accounts | | | `spec/official-accounts/v1` exists only on PR #449, unmerged | | Not built (source) | later |

**Errors**, for every route (`error.response`):

| Answer | What the client does |
|---|---|
| `400 matrix_400` | A client bug. Fix it; never retry the same request |
| `401 matrix_401` | Refresh the domain grant once (single-flight) and retry once. Then ask for the domain sign-in again. Matrix is untouched |
| `403 matrix_403` | Denied. Show it and don't retry. Cloud routes name the reason in `details.reason`; see `cloud-first-use/1` §7 and `cloud-execution/1` §10 |
| `404 matrix_404` | Not found, or not the owner's. Never "empty" |
| `409 matrix_409` | `request_conflict`: the same `requestId` with another body, which is a client bug. Compare-and-set: read again, then decide |
| `429 matrix_429` | Wait at least `Retry-After` seconds, then retry |
| `503 matrix_503` | Retry with capped exponential backoff, reusing the same `requestId` on writes. `details.reason: "unavailable"` from a cloud route means not available yet: say so, and poll no more than once a minute. A missing `reason` means `unavailable` |
| No answer (offline) | Reads show the last good value, marked offline. A failed read is never shown as zero or empty (platform AGENTS.md rule 4). Writes that carry a `requestId`, and `POST /assistant`, are retried with the same body when the phone is back online. Nothing else is retried |

## 8. Custody across the app and its extensions (with the plan's §9.2)

The plan's custody contract (§9.2) is the consumer's. The provider needs these outcomes from
it:
- Every token sits in the Keychain as this-device-only (never synced to iCloud), in an access
  group shared only by the app and the extensions that need it. The notification extension
  needs the Matrix session. No extension ever needs the domain grant.
- A refresh token is never spent twice. The app and the notification extension refresh the
  Matrix grant only under matrix-rust-sdk's cross-process lock, and persist the rotated token
  before using the access token. The main app owns the domain grant, sign-out and revocation.
- The SDK's cross-process store lock guards every concurrent use of the crypto store by the app
  and the extension (`atum.mobile-push/1` §10 tests it).
- A fresh install whose Keychain survived never silently reuses or replaces a Matrix identity
  (plan §9.2).

## 9. Proof (deployed proof precedes the phase's exit)

**Disposable stack, with a scripted driver:**
- register both clients;
- sign in, refresh and revoke with disposable accounts;
- denied consent, and an expired or revoked grant;
- subject mismatch: account A's Matrix grant with account B's domain grant is refused and never
  linked;
- an iOS token on `/api/matrix/web/v1` is refused, and a Mac token is unaffected;
- a domain failure leaves Matrix chat decrypting.

**Production:**
- the client script: a dry run, then `--apply`, with the backup kept;
- a shell deploy with the new settings and the middleware change;
- the association file answers `200` at the origin and through Apple's CDN;
- the same matrix on a TestFlight build with a test account.

Both production changes run through HO's production procedure. The owner's decisions here
choose the design; they are not production approvals.

**Record:** the MAS image digest, the shell deployment and its commit, the client IDs and the
app build. Never record tokens, emails or a person's Matrix ID.

## 10. Decided and open

**Decided:**
- **By the owner on 2026-10-05:** the native iPhone app (§0); O1, dedicated iOS clients (§3);
  O2, `api.atumplatform.com` as the callback and association host (§4).
- **Deployed for the Mac and reused here:** two grants with an `openid`-only domain scope; the
  introspection rules; no email linking (`on_conflict: fail`); the error envelope and the
  refusal of `Origin`; per-owner database limits (0150).
- **By this contract** (ID's technical choices, with precedent):
  - O3, subject binding by both ID tokens and `/me.subject`, with no new field (§5 step 4);
  - O4, the iOS clients are first-party for consent, as the Mac's and the browser's are (§3).

**Open:**
- **O5 (DA):** a per-token rate limit beyond the per-owner database limits. Not needed for M1.

## 11. Conformance

`contract.json` holds:
- the iOS client registrations (`ios.client_registration`);
- the association document (`aasa.document`);
- the admission facts (`native.request_facts`) and the subject binding (`binding.facts`);
- the response shapes this pack defines;
- the error envelope;
- the `domain_grant` machine;
- accept and reject fixtures for each.

`pnpm verify:g8-p0-contracts` checks the pack.

**After this pack merges:**
- DA's route tests accept every `accept` admission fixture and refuse every `reject` one.
- ID's client script produces registrations that parse as `ios.client_registration`.
- The app parses every response fixture.

The placeholders `01JPHNMXPQ7R8S9T0V2W3X4Y5Z` (iOS Matrix) and `01JPHNDXPQ7R8S9T0V2W3X4Y5Z`
(iOS domain) stand for the client IDs generated at registration.

Shapes that other packs own, such as `me.response`, `bootstrap.response` and the cloud
messages, are not repeated here. The table in §7 names them.
