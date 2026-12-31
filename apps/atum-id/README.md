# Atum ID provider · Phase 0 G1

This private Node 24 service proves the code flow against disposable identity and
claim tables. It contains **no real app registration**. It never writes to MAS,
Supabase, Moon or a hosted issuer during the proof. Do not use the fixture
authority, in-process vault or synthetic consent text for public traffic.

## Reproduce the private proof

From the workspace root with Node 24 and OpenSSL 3 on PATH, run

```sh
pnpm install --frozen-lockfile
pnpm --filter @atum/atum-id typecheck
pnpm --filter @atum/atum-id build
pnpm --filter @atum/atum-id test:g1
ATUM_ID_REQUIRE_LIVE_OP=true pnpm --filter @atum/atum-id test:conformance
pnpm --filter @atum/atum-id test:e2e
node spec/atum-id/v1/verify.mjs
(cd spec/atum-id/v1 && shasum -a 256 -c PINNED-SHA256)
```

The package's `test` runs the G1 harness and the conformance suite.
The separate browser proof requires installed Chrome and confines the two
synthetic callback hosts to a loopback HTTPS sink. See [test notes](test/README.md).

The G1 harness builds the service and runs `src/harness/g1.ts`. It generates
disposable signing keys and a self-signed certificate, starts a real HTTPS OP on
an ephemeral loopback port, and pins that certificate for its HTTP driver. MAS
uses an injected recording transport with signed responses. It checks Basic
authentication, S256 and revocation. No global TLS override, real credentials,
database, DNS, browser or network service is required.

The proof checks discovery and active route denials, redirect and scope checks,
dark clients, independent tabs, signed cookie attributes, callback replay,
consent/CSRF, denial with response issuer, account switching, two RP key pairs,
code exchange and replay races, OP key overlap/removal, typed pairwise claims,
authenticated completion, request swaps, assertion replay across endpoints and
provider instances, status scoping, receipt retries, expiry and disablement. It
injects bad MAS signatures, issuer, audience, nonce, excess refresh credentials
and failed revocation. A revocation request count includes the intentionally
failed request. A failure exits nonzero.

## Assembly interfaces

`src/index.ts` exports `createAtumIdApp(options: AtumIdOptions): RequestListener`.
Pass the listener directly to `node:https.createServer(tls, listener)`. See
`src/harness/g1.ts` for a runnable caller. The package entry is `dist/index.js`
after build. Declarations are emitted with the JS.

* **WS-P5** supplies `issuer?`, `clients: StaticClient[]`, `signingKeys: JWK[]`,
  `cookieKeys: string[]`, `mas: MasConfig`, `authority: AuthorityStore` and
  `vault: Vault`. Optional `views` overrides the hosted consent renderer. The default
  issuer is exactly `https://id.atumplatform.com/`. Overrides are HTTPS
  localhost or 127.0.0.1 with an explicit port and trailing slash. The Host
  must match and the socket must use TLS. Forwarded headers have no authority.
  A recording fake must expose HTTPS issuer metadata. A local
  `MasConfig.fetch` can route back-channel requests to a fixture transport.
  Set its issuer, clientId, secret, alg, authorization_endpoint, token_endpoint,
  jwks_uri, revocation_endpoint and requireIss when advertised. MAS uses one
  static Basic client, exact same-origin endpoints, and `/upstream/callback`.
* `StaticClient` combines `Registration` (client_id, app_id, version,
  redirect_uri, jwks.keys) with `status` and `metadata_sha256`. Exported
  `metadataDigest(registration)` hashes canonical static client metadata with
  recursively sorted keys and JWKs ordered by kid.
  Use independent reviewed authority metadata. A missing row, drift, disabled
  or dark client fails before MAS. Cohort admission is per client and principal.
  Keys are P-256, ES256, sig, unique kid, public only for clients. Prepend
  the new OP private key during overlap, rebuild the listener retaining the
  same vault and authority, then retire the old key after the agreed window.
* `new MemoryVault(key: Buffer)` takes a separate 32-byte host key.
  `new FixtureAuthority(states: ClientState[], versions?)`
  provides disposable tables. `registerClaim(client, attempt, claim_id?, claim_token?)`
  simulates the separately authenticated app claim. It has no HTTP equivalent.
  Cohort keys are client ID, a colon and the hex SHA-256 of the JSON array
  containing verified issuer and subject. Seed `cohort` only for test users.
  The harness changes `states` to model shutdown. Retain the same instances
  across listener replacements to preserve replay, grants and pairwise rows.
* **Hosted consent** uses `atumIdViews` and the Vietnamese or English
  `ATUM_ID_COPY` including legal placeholders. An explicit `?lang=vi|en` on
  the interaction or consent GET selects the locale. Changing it rotates CSRF
  and stores the new copy digest. Consent uses same-origin referrers and a
  form policy limited to self, the registered client origin and configured
  MAS origin. Other responses use no-referrer. Only the CSS and mark cache.
  One-click confirmation requires a `linked` account, current terms,
  connection notice version 1 and positive evidence of prior approval for
  this client (`connection_confirmed`). It has no checkbox and submits
  `app_connection_version` as a hidden field, so SQL records the same receipt
  and copy digest. Every other case shows the unticked choices: never linked,
  unlinked, terms due, a later connection notice, or missing evidence.
  The handler rejects a submitted terms version if the screen offered no
  terms checkbox. Otherwise a stale screen could recreate a withdrawn
  acknowledgement without showing terms.
  Secondary notes sit in native `<details>` because the page runs no script.
  Migration 0682 pins both copy digests. Changing any string in `src/copy` or
  the legal placeholders needs a matching database change, or approval fails
  with `consent_stale`.
* **WS-P1** implements the authority contract in `src/authority.ts`. All methods
  are asynchronous. Failures throw. A missing receipt means unknown, never
  proof that redemption did not occur.

| AuthorityStore method | Private `atum_id` RPC and mapped result |
| --- | --- |
| clientStates() | `atum_id_client_states()` → ClientState[] |
| begin(Begin) | `atum_id_begin(client, interaction, verified_issuer, verified_sub, ip_bucket)` → Presentation |
| authorize(Decision) | `atum_id_authorize(interaction, decision, versions, locale, copy_digest)` → Approval or null on deny |
| bindToken(Binding) | `atum_id_bind_token(grant, token_digest, expires_at)` → completion_authority boolean. Epoch seconds convert to timestamptz |
| completeLink(Completion) | `atum_id_complete_link(client, token_digest, claim_id, claim_token_digest, assertion_jti, request_digest)` → Receipt |
| claimStatus(StatusQuery) | `atum_id_claim_status(client, claim_id, attempt_digest)` → ClaimStatus (committed, open, fenced or unknown) |
| revokeGrant(grant) | `atum_id_revoke_grant(grant)` → revoked, idempotent even after cleanup |

`PostgresAuthority(url, ca?)` is a typed direct/session TLS RPC shell.
The locked plan requires LOGIN `atum_id_login` and NOLOGIN `atum_id_provider`.
Startup selects the latter. Every call checks session_user and current_user
respectively inside the same transaction before invoking a fixed function,
including on a replacement backend. No service-role credentials or URL options.
SQL refusals are mapped after transaction commit. Grant revocation precedes adapter deletion and preserves receipts.
Migration 0682 reserves Moon dark with a zero digest that cannot be activated.
Supply a reviewed metadata digest and version before using that registration.
The loopback listener selects both PostgreSQL stores when ATUM_ID_DATABASE_URL
is set. It checks the configured clients against SQL before listening and
does not fall back on connection failure. The hosted issuer requires a PostgresAuthority and explicit
`ATUM_ID_ALLOW_PRODUCTION_ISSUER=true` for active clients. ATUM_ID_DATABASE_SSL_CA_FILE supplies an optional CA bundle
and ATUM_ID_ADAPTER_ENCRYPTION_KEY_FILE can supply the owner-only storage key.
Use `new PostgresVault(url, key, ca)` with the same role and a separate
32-byte key. Adapter cleanup runs every minute. Call close on both stores
at shutdown. With Node 24, PG17, pgTAP and OpenSSL on PATH, run
`pnpm --filter @atum/atum-id build && node apps/atum-id/test/postgres.mjs`
from the repository root. This creates and removes its own TLS cluster.

### Withdrawal and the single-client limit

Migration 0682 records withdrawals **per interaction**. Withdrawing an approval
revokes every outstanding grant for that principal and client. It leaves the
link intact. An earlier unwithdrawn terms approval still satisfies
`needs_terms`. With Moon as the only registration and connection version 1
unchanged, that approval necessarily covered Moon too. To withdraw consent
in full, withdraw **all** applicable approvals, including the original terms
receipt. SQL then rejects a pending one-click approval as `consent_stale`
and the next screen shows both unticked choices.

The PostgreSQL adapter checks the entire registration list, including dark
and disabled rows. It requires the app checkbox once another registration
exists. The fixture tracks app approvals separately. Before enabling a
second client, extend SQL to report an unwithdrawn approval scoped to
principal, client, app and current notice version and recheck it under the
identity lock at authorization. Global terms and a native link cannot prove
that approval. Keep the original Moon registration and notice versions
stable until then.

## Request and state contract

Only GET discovery, `/jwks`, `/healthz`, `/authorize`, the internal interaction/resume
routes and the MAS callback, plus POST consent, `/token`, `/link/complete` and
`/link/status` are admitted. Client auth is ES256 private_key_jwt. Require an
exact HTTPS redirect, code/query, state, nonce, S256 and openid alone. The
pinned provider implements S256 as its sole method. Supplying a custom
issueRefreshToken hook would add refresh_token to discovery, so use the
library's default and omit offline_access and refresh grants everywhere.

Every authorization ignores previous OP session cookies. The service maps
signed interaction and resume cookies to per-interaction names under
`__Host-` with Path=/, Secure, HttpOnly and SameSite=Lax on set and clear.
No Domain. Duplicate security names fail. Server-side state is spent before
exchange. Upstream credentials stay in the exchange closure, including during
signature failure. Revocation must succeed before begin. Switch rotates the
upstream transaction with prompt=login and requires another explicit decision.

| State | Behavior |
| --- | --- |
| Waiting for MAS | No subject or consent until verified callback and revocation |
| Empty, partial or unavailable authority | No authorization. Reject malformed results and surface failures without account detail |
| Consent pending | GET `/interaction/{uid}/consent`. POST `/interaction/{uid}/decision` with exact Origin, csrf, locale, copy_digest and decision (approve or deny). POST `/interaction/{uid}/switch` with exact Origin and csrf to restart MAS |
| Approved | Require app_connection_version and, when needed, account_terms_version. Each checkbox submits its exact version. The one-click returning screen submits the connection version as a hidden field. Spend one screen bound to this principal and versions. Bind OP grant and account reference to this approval |
| Declined | OAuth access_denied with original state and issuer. No code |
| Never linked | Epoch zero, new random attempt, completion only for the matching bound claim |
| Linked or unlinked | Positive epoch. No attempt or completion capability |
| Expired, replayed, revoked or disabled | Refuse mutation. A fresh authenticated status query may reconcile a committed claim |

The code lasts 60 seconds, access and ID tokens 300 seconds, interaction, grant
and session at most 600 seconds. The signed ID token is verified against the OP
public keys and the selected grant before release. Its sub is read from the
approved pair, with a scalar aud, iss, iat, exp, nonce, atum_installation_id,
atum_link_state, atum_link_epoch and only the applicable atum_link_attempt.
No upstream sub, profile, session ID, UserInfo or refresh authority.

For all assertions require a registered kid, ES256, iss=sub=client_id, exact
scalar endpoint audience, fresh iat, exp no later than iat+60 and unique jti.
Use the exported ASSERTION_TYPE form value. The token form includes client_id,
client_assertion, client_assertion_type, grant_type, code, code_verifier and
redirect_uri. Link POSTs require TLS, no cookies, no Origin and no query.
Include client_id, client_assertion, client_assertion_type and claim_id.

* Completion also requires Authorization Bearer with the opaque access token,
  claim_token and assertion typ `atum-id-link-complete+jwt`. The signed
  atum_request_digest is `completionDigest(url, token, id, secret)`. Hash the
  LF-joined sequence `atum.id/1 link.complete`, POST, exact URL, token hash,
  claim ID, claim-token hash. All hashes are SHA-256 UTF-8 lowercase hex.
* Status takes link_attempt instead of a bearer or claim_token. Use
  `atum-id-link-status+jwt` and `statusDigest(url, id, attempt)` over the LF-joined
  sequence `atum.id/1 link.status`, POST, exact URL, claim ID, attempt hash.
  Append one final LF to both sequences before hashing.
* Completion spends the grant's one mutation and retains the receipt by claim.
  An exact repeat with a fresh signed assertion returns only claim_id,
  installation_id and link_epoch while authorization is current. A receipt grants
  no login session. Status does not mutate the claim.

The provider adapter encrypts model payloads with AES-256-GCM and authenticates
the model lookup digest and expiry. Lookup, grant and UID indexes use SHA-256.
A shared vault must implement atomic unique put, take, consume-if-unused and
grant revocation. acquireCode serializes authenticated exchanges by digest
through signing so a simultaneous loser revokes only after the winner finishes.
The G1 implementation is atomic within one process and purges on write and on
the server timer. The PostgreSQL adapter uses a separate transaction-lock pool for concurrent exchanges.

## Private runtime and remaining gates

`npm start` runs the loopback HTTPS listener after build. Environment names are
`ATUM_ID_CONFIG_FILE`, `ATUM_ID_TLS_KEY_FILE`, `ATUM_ID_TLS_CERT_FILE` and
optional `ATUM_ID_PORT`. Mount owner-only files. The private JSON has the
AtumIdOptions issuer, clients, signingKeys, cookieKeys and mas data plus
storageKey (32 random bytes encoded as base64url). Do not enable DEBUG or
request-body logging. The listener requires a loopback MAS for synthetic issuance.
The listener and exported handler default to disabled unless explicitly enabled.
`ATUM_ID_ENABLED=false` overrides the configuration. See the [operations runbook](../../docs/operations/atum-id.md) for the mounted secret files, production gates and shutdown drill.

**Client assertions.** Use `PrivateKeyJwt` from openid-client 6.8.8 with
`modifyAssertion` setting `payload.aud` to the pinned token endpoint. Its
default issuer audience is refused. See `rpCredentials` in the G1 harness.
The two link endpoints have distinct assertion types, audiences and digests.

**Failure limits.** A listener returns 429 and Retry-After after 30 token
failures per socket address within 60 seconds. The in-memory map is capped
at 4096 addresses. This local control cannot identify callers behind an ingress
proxy. PostgreSQL adds independently committed ingress limits and principal and client buckets. Edge controls remain an ingress responsibility.

The Dockerfile uses the assembled workspace lock, Node 24 slim, non-root node
and a TLS health probe. Build from repository root after the lock update.
Align mounted files, listener address and TLS health checks with WS-P4 before
container use. The G1 binary deliberately accepts no forwarded TLS assertion.

**G1 checkpoint, 2026-12-31.** The frozen pack records the private proof and
the seven SQL signatures. No deployment, hosted client activation, database
migration or production authentication took place. The UI still uses
`LEGAL_PLACEHOLDERS`. G2 requires durable PG17 replay, revocation, locks,
role and privilege tests and signed lifecycle integration. Real MAS and
production ingress still need separate verification.
