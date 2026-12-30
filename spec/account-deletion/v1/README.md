# `atum.account-deletion/1`: deleting an Atum account, across every system (contract e)

- **Contract:** e of the iPhone plan's contract track (atum-app
  `docs/plans/2026-10-05-atum-iphone-app.md` §8 and §9.1, at
  `c9da67e157095f5037736dfb35587512908bf690`). It answers atum-mobile
  `docs/contracts/e-deletion-v1.md` at `c81c99cb4e17e1abc18a8629c1e4eb66d279d388`. CO wrote it on
  2026-10-05 under G6-06·ID.
- **Status:** provider contract v1. It is written but not deployed. No deletion route exists:
  `/api/desktop/v1/account` answers `404`, and nothing under `apps/shell/src/app/api` deletes an
  account. Today the desktop's legal copy offers a `mailto:` to privacy@ (atum-app
  `apps/desktop/src/matrix/legal-copy.ts` at `d13af039e30ab75a51e69ee954be4e5fea89d821`), as do
  the Terms (§12) and the Privacy Policy (§8). `contract.json` uses the checker's `frozen` enum
  for a pin-ready pack. Once merged, the pack is immutable, and any amendment is v2.
- **Milestone: M1.** The plan's release matrix (§5) puts "Delete my account" in M1, built in
  P3. App Review Guideline 5.1.1(v) binds at the App Store submission.
- **Named owner:** the Claude coordinator on the MacBook, session
  `21aea054-600f-49a6-9580-f389a3cd54a0`. It holds CO, wrote this contract and assembles it
  under G6-06·ID. The steps' owners (§4) are lanes. Of them only HO has a holder, the same
  coordinator (atum-app `docs/PUBLIC-LAUNCH-CHECKLIST.md` line 1690 at `43ffc0fe…`). ID, DA,
  KS, CM, RL and LG read "Held by: open".
- **Consumers:** iOS (Codex); the desktop, which replaces its `mailto:`; the web.
- **Owner decision, decided 2026-10-05:** OPEN-6, switch off MAS's self-service account
  deactivation in production now (§6). It is done:
  - PR #466 (`fix/mas-no-self-deactivation`) merged at 2026-10-05T13:55:29Z as
    `f680427e5412add5ba192624730bc7164cf00ffd`;
  - HO (this coordinator) applied it in production at about 13:56Z, through
    `deploy/chat/aws/mas-email.sh --apply` from a clean checkout of that commit;
  - MAS answered `accountDeactivationAllowed: true` at 13:38:58Z, before the apply, and `false`
    at 14:36:26Z, after it.

  The receipt and both probes are in `docs/evidence/2026-10-05-mobile-provider-probes.md`.
- **Builds on**, at atum-platform main `2ee67773e1181f8b407fa166bcf373117f257bb7`:
  - `docs/V2-S7-CLOUD-DATA-AUDIT.md` §5.4;
  - migrations 0049, 0132, 0143, 0156 and 0160;
  - `spec/drive-identity/v1` §7, `spec/awareness/v1` and `spec/cloud-execution/v1` §3.3;
  - the live Terms (§8 and §12) and Privacy Policy (§7 and §8), effective 7 October 2026, read
    on 2026-10-05.

  `spec/lifecycle/v2` explicitly rejects `identity.deleted`, so S2 needs a new lifecycle
  version.
- **Agreement:** pending. ID, DA, KS, CM, HO, RL and LG review their steps on this PR, and
  Codex reviews it as the consumer.

## 1. What deletion means

- This contract is the single account-deletion authority for every client.
- **Account deletion** is the orchestrated completion of every step in §4. MAS or Matrix
  deactivation alone is never reported as deletion.
- The subject is one human `atum.principals` row, bound to one MAS user through
  `atum.principal_identities(issuer, subject)`. A legacy `auth.users` account linked to the
  person is included.

## 2. Routes

| Route | Who calls it | Authentication |
|---|---|---|
| `GET /api/matrix/v1/account/deletion` | iOS and the desktop | The domain bearer. Native rules: no `Origin` |
| `POST /api/matrix/v1/account/deletion` | iOS and the desktop | The same |
| `GET /api/public/v1/account-deletion/{requestId}` | every client, after the account's sessions are gone | Header `Atum-Deletion-Status: <status token>`. No session |
| Web: `GET` and `POST /api/matrix/web/v1/account/deletion` | the web | **Not part of this pack's surface.** They need an amendment to the browser adapter (below) |

**Placement rules:**
- **Native routes introspect the MAS token on every call** (the 0153 invariant,
  `docs/operations/matrix-domain-authority.md`, "Forged identities and stale sessions"). The
  progress read must work after every session has ended, so it can't live under
  `/api/matrix/`. It goes under `/api/public/v1/`, a new base for credential-free routes that
  this pack and `atum.apple-identity/1` §5 propose. **That base is not built:** no
  `/api/public` route exists in the shell, and the middleware bypasses no such prefix. Building
  it is part of this contract's provider work (DA), with exactly the routes the two packs
  name.
- **The web's two operations are an amendment, and this pack doesn't make it.** The browser
  adapter's operations are a closed list (`cloud-first-use/1` §5: "and nothing else"). Adding
  the two deletion operations would widen that frozen list, and the repository's rule makes an
  amendment a new version directory (`spec/_tools/README.md`: "a merged pack is never edited;
  an amendment is a new version directory"). So web deletion needs `atum.cloud-first-use/2`,
  or a successor adapter pack, that lists them with this pack's bodies and the adapter's rules
  1–6. That amendment is CO's. It waits with the rest of the web path: the adapter is off in
  production today (`/api/matrix/web/v1/me` answers `503`), and the web's reauthentication is
  open (O-1b). `atum.mobile-native-api/1` §0 records the same boundary.
- **Middleware.** Every route above goes on the middleware's exact allowlist when it is built:
  the bearer list for the native routes, the public bypass for the progress read. Otherwise the
  middleware answers `307` to `/login` before the route runs.

## 3. The flow

**3.1 What the person sees** (`GET …/account/deletion`, `deletion.status.response`):

```
{ state: "none"|"blocked"|"in_progress"|"completed",
  disclosure: { deleted: [category ids], retained: [{category, basis, maxRetention}],
                timelineDays: 30, cannotRecall: "copies_others_received",
                localOnMac: ["assistant_memory", "google_credentials"],
                protons: { availableMicroProtons, refundEligible } },
  blockers: [{ code, actionUrl? }],
  reauthNonce, reauthNonceExpiresAt, appleRevocationState? }
```

- **Protons.** The disclosure states the Proton balance, and whether a refund under the Terms'
  §8 can be asked for first (`refundEligible`). The Terms' §12 already decides what happens:
  the balance is disclosed; a refund may be requested first; the remaining Protons end when
  the account is deleted. That settles the former OPEN-3. The app links to the refund request
  (support@atumplatform.com) before the person confirms.
- **`reauthNonce`** is single-use, valid for ten minutes, and bound to the principal. Each status
  read issues a new one. The server stores it with the principal's subject, its expiry and a
  consumed flag (`deletion.reauth_facts`: `issuedNonceSubject`, `issuedNonceExpiresAt`,
  `issuedNonceConsumed`).
- **`appleRevocationState`** is present only when the account has Apple linked. The Mac uses it
  for Apple's revocation flow (`atum.apple-identity/1` §6). It is single-use, valid for ten
  minutes and bound to the principal, like the nonce. iOS ignores it.

**3.2 Reauthentication.** MAS 1.24 can't force a new sign-in inside a browser that already has a
MAS session. Its source at v1.24.0 shows three things:
- with a session, an authorization request goes straight to consent, so `prompt=login` is
  ignored (`crates/handlers/src/oauth2/authorization/mod.rs`);
- `max_age` is not implemented. That answers the former OPEN-1: no;
- `auth_time` is the browser session's last authentication (`crates/handlers/src/oauth2/mod.rs`).

**So:**
- **The client authorizes with no MAS cookie.**
  - iOS: an ephemeral `ASWebAuthenticationSession` (`prefersEphemeralWebBrowserSession`).
  - The desktop: an app window with a fresh, in-memory browser partition.

  It uses its own domain client, `prompt=login` and `nonce = reauthNonce`.
- **MAS has no session there,** so the person signs in again.
- **Forwarding `prompt=login`.** ID adds, to each upstream provider's
  `additional_authorization_parameters`, a template that forwards `prompt=login` when the
  client's request carried it. Then Google, or Apple, asks again too, instead of reusing its own
  session silently. ID proves that template on the disposable stack, whose mock Google records
  the parameter.
- **The resulting ID token proves a fresh sign-in.** It is checked in
  `deletion.reauth_facts`:
  - `iss` is the issuer;
  - `aud` is the calling client;
  - `sub` equals the bearer's subject;
  - `nonce` equals the issued `reauthNonce`, which was issued to the bearer's subject, hasn't
    expired and hasn't been consumed;
  - `auth_time` is at most 300 seconds old;
  - the signature verifies against MAS's JWKS.

  An ID token from the person's Matrix client fails the `aud` check, because the bearer is the
  domain client.
- **The nonce is consumed** by the first request whose ID token passes these checks, whatever
  that request's outcome, except `503 deletion_unavailable`, which changes nothing. Any later
  use of the nonce, or of an ID token carrying it, answers `401 reauth_required`, so a replayed
  ID token can't be used for a second attempt.
- **The extra grant is thrown away.** The client keeps only the ID token. It revokes that
  grant's access and refresh tokens once the request has been sent.
- **The web** can't open a cookie-free context in the same browser. Its reauthentication path is
  O-1b, and web deletion waits for it, for the adapter and for the amendment (§2).

**3.3 The request** (`POST …/account/deletion`, `deletion.request`):

```
{ confirmation: "delete_account", reauthIdToken, idempotencyKey, appleAuthorizationCode? }
```

- `confirmation` is sent only after the app's explicit confirmation step.
- `appleAuthorizationCode` comes from iOS's native Apple authorization when the account has
  Apple linked (`atum.apple-identity/1` §6). The desktop sends none; it runs the web revocation
  flow before it confirms.
- **Idempotency** is scoped to `(principal, idempotencyKey)`; one person's key never meets
  another's. The server checks, in this order:
  1. the key. The same key with the same body replays the answer (§3.4), without checking the
     nonce again and without exchanging an Apple code again. The same key with a different body
     answers `409 request_conflict`;
  2. an existing request. A new key after an accepted request answers `409 already_requested`,
     carrying the caller's own `requestId`. No answer ever names another principal's request;
  3. the reauthentication (§3.2), then the blockers, then the fence (§4).
- **The Apple code is exchanged at most once,** right after the fence commits (§4), because it
  expires within minutes. The exchange's outcome is kept for S7. A failed exchange never fails
  the request.

**3.4 The answer** (`202`, `deletion.accepted.response`):

```
{ requestId, state: "in_progress", completesBy, statusToken }
```

- `completesBy` is at most 30 days away. The target is 24 hours.
- `statusToken` is a random 256-bit value, stored only as a hash. The client keeps it in the
  Keychain (or the desktop's secure storage), because it outlives every session.
- **A replay** of the same key returns the same `requestId` and `completesBy` with a new
  `statusToken`, whose hash replaces the old one. So a client that lost the `202` recovers it by
  resending, while it can still reach the route (§4).

**3.5 Progress** (`GET /api/public/v1/account-deletion/{requestId}`,
`deletion.progress.response`):

```
{ state: "in_progress"|"completed", completesBy, steps: [{ system, state }] }
```

- No content and no contact value.
- A wrong token and an unknown ID both answer `404`. The token is compared in constant time
  against the stored hash.
- `Cache-Control: no-store` and `Referrer-Policy: no-referrer`. No CORS: no browser origin is
  allowed until the web's amendment (§2) says otherwise.
- The `Atum-Deletion-Status` header is never logged. The read is rate-limited per request ID
  and per source address.
- A status token lost after the person's tokens have ended (§4) can't be recovered. The
  deletion continues, and the person can ask support to confirm it.

## 4. The order of effects

**The fence** is one database transaction, committed before the `202`:
1. The principal's state becomes `deleting`, a new state from a new migration.
2. The deletion request and its outbox rows are written.

From that commit, `matrix_resolve_principal` refuses a principal whose state is `deleting` or
`deleted` (DA, in the same migration). So every domain route answers as it does for an identity
with no principal, whatever MAS still says about the token. DA's route tests prove this for
every domain route. **The one exception** is this pack's two native routes, which still admit a
`deleting` principal so that a lost `202` can be replayed: `GET` answers `state: "in_progress"`
and `POST` answers only a replay or `409 already_requested`. That lasts while the bearer is
still accepted; S8's deactivation ends every token.

**After the commit:**
- The shell exchanges the Apple code, when one was sent (§3.3).
- It locks the MAS user through the admin API. The `202` doesn't wait for the lock: the
  request is fenced either way. The lock is retried until MAS confirms it, and **no step below
  starts before the lock is confirmed.**
- The lock stops new sign-ins. Until S8, the person's Matrix tokens may still reach the
  homeserver; domain routes already refuse them, apart from the replay exception above, and S8
  ends them.

**The steps.** Each step is idempotent and retried with backoff. A step's state is `pending`,
`running`, `done`, `failed` or `blocked` (the `deletion_step` machine). The request completes
only when every step is `done`. S1 to S9 may run in any order. **S10 runs last,** after S1 to S9
are `done`, because S7 and S8 read the identities and the Apple link that S10 removes.

| # | System | What happens | Step owner |
|---|---|---|---|
| S1 | Turns and cloud | Stop correlated turns; `DELETE /cloud/enrollments/*`; withdraw executors and leases; revoke device trust | DA |
| S2 | Apps and agents | Revoke app links, which needs a lifecycle v3 with `identity.deleted`; retire owned agents; hand over or retire groups and the company | DA |
| S3 | Atum Drive | `drive_mapping` to `deleting`; delete the OpenCloud user and files; then `deleted` (`drive-identity/1` §7) | DA |
| S4 | Knowledge | The `account_deleted` withdrawal, then the managed brain's purge. Physical erasure is disclosed as pending until it is proven | KS |
| S5 | Storage | Delete the user's prefix through the Storage API: skill bundles with their prior versions, and personal pet content. Verify it is empty | ID |
| S6 | Commerce | Keep the ledger under the principal's tombstone; anonymise the Medusa customer; cancel pending orders; end the remaining Protons (Terms §12); tombstone the Apple account token (`atum.mobile-purchases/1` §4) | CM |
| S7 | Apple and Google | Apple's `auth/revoke`, with the token from the request-time code exchange (iOS) or the Mac's revocation flow (`atum.apple-identity/1` §6). It is `done` when the token is revoked, when the account has no Apple link, or when no usable token was obtained (no code, or one that expired or was refused); the step audit records which. Google's upstream token, if one is held | ID |
| S8 | Matrix | MAS admin deactivation with `skip_erase: false`, for the person and for every agent they own; Synapse's media purge for the user; check that no pushers or devices remain (`atum.mobile-push/1` §6) | ID and HO |
| S9 | Telemetry | Delete the PostHog person; in Sentry, delete by user ID, or let the 90-day expiry run where deletion isn't possible | ID and RL |
| S10 | The principal | Remove the identities; erase the profile and the handle; state `deleted`; remove the legacy auth user, after fixing the foreign keys that block it | ID |

- MAS's admin user mutations (lock, deactivate) are denied through today's tunnel:
  `deploy/chat/cloudflared.yaml` admits user reads and personal-session operations, and no
  user mutation. The orchestrator calls them from the trusted host, or HO adds exact,
  Access-protected rules for those two paths.
- **Backups** expire within 30 days. A restore replays the deletion tombstones before it
  serves anything.

## 5. What is kept after deletion

This list follows every row of the Privacy Policy's §7 that outlasts the account, and its §8.
Everything else held on Atum's servers is deleted. Two §7 rows live only on the person's Mac,
and the paragraph after the table covers them.

| Kept | For how long | Why |
|---|---|---|
| Proton ledger entries, orders, refunds, payment records and App Store transaction IDs, linked only to the principal's opaque tombstone | As accounting and tax law requires, up to 10 years | Law (Privacy §7) |
| AI usage records (Protons, time) | As long as the Proton history above | Privacy §7 |
| App message records (which app was asked, when and by whom; no text) | 90 days, or until reconciled and then 90 days | Privacy §7 |
| Error reports and feedback | 90 days, where they can't be deleted by user | Privacy §7 |
| Server and gateway logs | Short-term, rotated, aiming for no more than 30 days | Privacy §7 |
| System backups | Up to 30 days. A restore never brings deleted data back | Privacy §7 |
| Messages and channel comments others already received | Kept by them. Synapse's erasure hides them from anyone who joins later | Privacy §8: "It can't erase what other people already received" |
| Encrypted messages and decryption keys an app keeps as a chat member, sealed | While the app is in the chat. An app is a member of the chat, so these are copies another member received | Privacy §7 |
| The person's comments under Atum updates posts | While the channel exists, unless removed. Like any channel message, S8's erasure hides them from anyone who joins later | Privacy §7 ("Atum updates posts and comments") |
| Website waitlist and contact messages | Until no longer needed for that purpose, or until the person asks for their removal | Privacy §7. They come from the website's forms, not the account, so the person asks for them separately |
| Content-free deletion receipts, and the step audit | As long as the ledger records | Proof of deletion |
| Abuse reports | Per migration 0018 (`set null`) | Safety |

**Usage data linked to the person** is deleted (S9), as the Privacy Policy's §8 says. Its
12-month retention applies only while the account exists.

**On the person's Mac.** Two §7 rows are stored only on the Mac: the assistant's memory there
("until you delete it or ask the assistant to forget") and Google credentials ("until you
disconnect or remove Atum's data"). A server-side deletion can't reach them. The disclosure
says so (`localOnMac`), and the person removes them on the Mac: by asking the assistant to
forget, disconnecting Google, or removing Atum's data. Synced assistant content is on the
server, and is deleted (`synced_assistant_content`).

`disclosure.retained` lists the server-side rows above by category, and `cannotRecall` covers
the copies others received.

## 6. Security and privacy

- **MAS's self-service deactivation is switched off in production**, by the owner's decision on
  2026-10-05 (OPEN-6), applied the same day (the header). It is a never-defer safety control,
  not a feature switched off. The reasons:
  - MAS 1.24's `deactivateUser` checks a password only when the account has one
    (`verify_password_if_needed`, called from `deactivate_user` in
    `crates/handlers/src/graphql/mutations/user.rs`, as PR #466's session log records). Every
    Google-only account has none, so it asked for nothing beyond the browser session;
  - it lets the person choose `hs_erase`;
  - it deletes nothing outside MAS and Matrix, and leaves Atum's data under an account that
    looks deleted.

  It is an irreversible action that misleads. PR #466 sets `account_deactivation_allowed:
  false` in MAS's production overlay and in fresh runtimes (`deploy/chat/prepare.py`), and the
  apply reads `siteConfig.accountDeactivationAllowed` back. This contract never depends on the
  setting either way: S8 deactivates through the admin API.
- Admin credentials stay on the server, in Infisical.
- Logs and the audit hold no content and no contact value.
- Status tokens are random 256-bit values, stored hashed.

## 7. Errors

| Status | Code | Notes |
|---|---|---|
| 400 | `invalid` | A malformed body, or a wrong `confirmation` |
| 401 | `reauth_required` | No ID token, an invalid one, one older than 300 seconds, or a nonce that is expired, consumed or another principal's |
| 403 | `reauth_subject_mismatch` | The ID token's subject isn't the bearer's |
| 409 | `deletion_blocked` | `blockers` lists `company_owner_with_members`, `seller_payout_pending`, `purchase_reconciliation_pending` |
| 409 | `already_requested` | A new key after an accepted request. Carries the caller's own request |
| 409 | `request_conflict` | The same `idempotencyKey` with a different body |
| 429 | | With `Retry-After` |
| 503 | `deletion_unavailable` | No state changed |

The envelope is `{"error": "matrix_<status>", "details": {"reason": <code>}}`
(`deletion.error.response`). `deletion_blocked` adds `details.blockers`, and
`already_requested` adds `details.requestId`.

## 8. Legal text (LG)

- The Terms' §12 tells a person to email privacy@ to have their account deleted. The Privacy
  Policy's §8 "How to ask" says the same. LG replaces both with the in-app path, and keeps
  email as an alternative, before this route ships.
- The disclosure's categories and retention periods come from §5, in the same words as the
  Privacy Policy.

## 9. Environments

- First the disposable stack (`deploy/chat/signup-proof`).
- Then production, with **disposable test accounts only**. No personal account is ever deleted
  as evidence.

## 10. Acceptance and proof (the phase's exit)

**Setup:** a disposable account with Drive files, a knowledge item, a cloud enrolment, an
agent, a Storage object, a purchase and a pusher.

**Run:**
1. Start deletion in the iOS app, through the ephemeral reauthentication.
2. The fence refuses the account: a domain call with the person's still-valid bearer is refused
   before the MAS lock lands. Before the lock, resending the same key returns the same
   `requestId` with a new status token, and a new key answers `409 already_requested`. A request
   that was refused after its nonce was consumed (for example `409 deletion_blocked`) can't
   reuse that ID token: it answers `401 reauth_required`.
3. Kill the orchestrator in the middle of a step, then resume it.
4. Every step reaches `done`.

**Then probe:**
- the MAS user is deactivated, and its tokens are inactive;
- the Synapse user is erased, its media is gone, and no pusher remains;
- the Drive mapping is `deleted`;
- knowledge refuses re-ingestion;
- the Storage prefix is empty;
- the cloud enrolment is revoked;
- the ledger rows are present under the tombstone;
- the PostHog person is absent;
- the progress read shows `completed`.

## 11. Decided and open

**Decided:**
- **By the live Privacy Policy and Terms** (effective 7 October 2026): a 30-day bound; billing
  records kept up to 10 years; backups kept up to 30 days; the Proton balance handled as the
  Terms' §12 says (formerly OPEN-3).
- **By the owner on 2026-10-05:** OPEN-6, MAS self-deactivation off now. Applied in production
  the same day (PR #466, `f680427e…`).
- **By MAS 1.24's behaviour:** no `max_age` (formerly OPEN-1). Reauthentication is §3.2's.

**Open:**
- **O-1b (ID):** the web's reauthentication without a cookie-free context.
- **OPEN-2 (owner):** a grace period. The recommendation is none.
- **OPEN-4 (owner):** how long before a deleted handle can be reused.
- **OPEN-5 (owner):** whether a seller with pending payouts is blocked or deferred.
- **Named holders** for ID, DA, KS, CM, RL and LG (owner).

## 12. Conformance

`contract.json` holds:
- the status, request, accepted-response and progress shapes;
- the reauthentication facts and their invariants;
- the errors;
- the `deletion_request`, `deletion_step` and `principal_state` machines;
- accept and reject fixtures.

`pnpm verify:g8-p0-contracts` checks the pack. The steps' owners prove their parts against
these machines. The app parses every response fixture and never sends a forbidden field.
