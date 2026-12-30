# `atum.apple-identity/1`: Sign in with Apple through MAS, on every surface (contract d2)

- **Contract:** d2 of the iPhone plan's contract track (atum-app
  `docs/plans/2026-10-05-atum-iphone-app.md` §9.1 and §10.1, at
  `c9da67e157095f5037736dfb35587512908bf690`). It answers atum-mobile
  `docs/contracts/d2-apple-identity-v1.md` at `c81c99cb4e17e1abc18a8629c1e4eb66d279d388`. CO wrote
  it on 2026-10-05.
- **Status:** provider contract v1. It is written but not deployed. No Apple provider
  configuration exists on atum-platform main or on any branch. Production MAS has one upstream
  provider, Google `01J00000000000000000000005`. On 2026-10-05 at 13:38Z, `/login` and
  `/register` both answered `303` to it (`docs/evidence/2026-10-05-mobile-provider-probes.md`).
  `contract.json` uses the checker's `frozen` enum for a pin-ready pack. Once merged, the pack is
  immutable.
- **Not an M1 dependency.** It is public v1 (P4). App Review Guideline 4.8 applies when the app
  is submitted, because Google is offered.
- **Named owner:** the Claude coordinator on the MacBook, session
  `21aea054-600f-49a6-9580-f389a3cd54a0`. It holds CO and wrote this contract. The build is ID's:
  the MAS overlay in `deploy/chat`, the disposable proof and the activation runbook. ID reads
  "Held by: open" in the tracker (atum-app `docs/PUBLIC-LAUNCH-CHECKLIST.md` line 2277 at
  `43ffc0fe…`).
  - **Apple's side** is the owner's, as the company Account Holder. Under the owner's direction,
    Codex drives the Services IDs, the key and the relay setup, as it did the App ID.
- **Supporting providers:**
  - DA: the advertised-methods route (§5, shared with `atum.mobile-native-api/1`), the
    receiver of Apple's server notifications (§6) and the deletion-time revocation (§6, with
    `atum.account-deletion/1`);
  - RT: the desktop's chooser (§10);
  - the browser runtime (G8-42·DA).
- **Consumers:** iOS (Codex); the desktop (RT: `apps/desktop/electron/matrix/sign-in-entry.ts`
  and `apps/desktop/shared/matrix.ts`); the web.
- **Builds on**, at atum-platform main `2ee67773e1181f8b407fa166bcf373117f257bb7`:
  `deploy/chat/signup.py`, `google-config.py`, `signup_mode.py` and `compose.yaml` (MAS 1.24.0,
  pinned by digest); `deploy/drive/mas-companion.candidate.yaml`;
  `docs/reviews/2026-09-29-id-provider-sign-in-g2-00a.md`. The MAS settings below are checked
  against MAS v1.24.0's source: `crates/config/src/sections/upstream_oauth2.rs` and
  `docs/setup/sso.md`.
- **Agreement:** pending. ID, DA and RT review this pack on its PR, and Codex reviews it as a
  consumer.

## 1. Purpose

A person reaches the same Atum account with Apple from the Mac, the web and the phone. That
account is one MAS user with one Matrix ID. Accounts are never created, merged or linked by
email.

## 2. Fixed identifiers (chosen once, never reused)

| Item | Value |
|---|---|
| MAS issuer | `https://auth.atumplatform.com/` |
| Apple upstream provider (a MAS ULID) | `01J0000000000000000000000A`, proposed. `…001` to `…009` are taken |
| Apple's issuer | `https://appleid.apple.com` |
| Team | `7D5FC62RXD`, the company team (atum-mobile `docs/evidence/2026-10-05-apple-setup.md`) |
| Primary App ID | `com.atum.mobile`. Sign in with Apple was enabled on it on 2026-10-05. Whether it is the group's primary App ID is O-a |
| MAS's Services ID (MAS `client_id`) | `com.atum.signin`, proposed, grouped under the primary App ID |
| Its registered domain and return URL | `auth.atumplatform.com`; exactly `https://auth.atumplatform.com/upstream/callback/01J0000000000000000000000A` |
| The revocation client on iOS | The native `ASAuthorizationAppleIDProvider` credential, whose code is for `client_id` `com.atum.mobile` (§6) |
| The revocation client on the Mac and the web | Services ID `com.atum.signin.revoke`, proposed, grouped under the same primary App ID, with registered domain `api.atumplatform.com` and return URL exactly `https://api.atumplatform.com/api/public/v1/apple/revoke-callback` (§6) |
| The key | One Sign in with Apple `.p8` key for the group. Its key ID is recorded; it isn't secret |
| Escrow | Infisical, atum-platform `prod:/chat-hosting`, `ATUM_CHAT_APPLE_SIWA_KEY_V1`; the next key is `_V2` (§7). Only names are recorded here. The host file is `/config/apple-siwa-key`, mode 0600, created exclusively |

## 3. MAS configuration (`deploy/chat`, MAS 1.24.0)

**One list, both providers.** One `upstream_oauth2.providers` list holds Google (`…005`,
unchanged) **and** Apple. Config sync disables any provider left out of the list, so an overlay
holding Apple alone is invalid. HO adds the overlay to MAS's Compose command, beside
`google.yaml`.

**The Apple entry** (`mas.apple_provider`):
- `issuer`, `human_name: "Apple"`, `brand_name: "apple"`, `client_id` = the Services ID,
  `scope: "openid name email"`, `response_mode: "form_post"`;
- `token_endpoint_auth_method: "sign_in_with_apple"`, with a **nested** `sign_in_with_apple:`
  block holding `private_key_file: /config/apple-siwa-key`, `team_id` and `key_id`. MAS refuses
  this method without the block. An inline `private_key` is never used.

**`claims_imports`:**
- **`skip_confirmation: true`.** MAS allows it only when `localpart` is `require` and every
  other import is `ignore`, `force` or `require`, which the entries below satisfy.
- **localpart:** `action: require`, with the same opaque nonce-derived template Google uses
  (`signup.py`) and `on_conflict: fail`.
- **displayname:** `action: force`, which imports the value and doesn't fail when it is
  missing. It is taken from the callback's `user` parameter, which Apple sends only on the
  first authorization. The template parses it, as MAS's own documentation does, and renders
  nothing when it is absent:

  ```
  {%- if extra_callback_parameters["user"] -%}{%- set u = extra_callback_parameters["user"] | from_json -%}{{- u.name.firstName }} {{ u.name.lastName -}}{%- endif -%}
  ```

- **email:** `action: require`, with
  `{% if user.email_verified == true or user.email_verified == "true" %}{{ user.email }}{% endif %}`.
  Apple sends `email_verified` as a string, and a plain truthiness test would accept `"false"`.
- **account_name:** `"Apple"`, never the email.

**Registration policy is unchanged.** Only opaque `user-<32 hex>` localparts are created. The
signup mode in force (`signup_mode.py`) governs an Apple newcomer exactly as it governs a Google
one (O-e).

## 4. Flows

**4.1 Sign in or sign up.**
- The client starts its own MAS authorization (`atum.mobile-native-api/1` §5).
- To skip MAS's chooser it may use the G2-00a A2 entry,
  `/upstream/authorize/01J0000000000000000000000A?kind=continue_authorization_grant&id=<grant>`.
- Apple posts to MAS's callback (`form_post`).

**4.2 Returning sign-in.** The existing `(provider, sub)` link finds the user, whatever email
Apple reports now.

**4.3 Connecting Apple to an existing account.** This is the only way to link.
- The person must already be signed in to MAS in that browser. On the phone that means a
  non-ephemeral web authentication session.
- They open `/upstream/authorize/01J0000000000000000000000A`. MAS shows its `suggest_link`
  page, and the person confirms.
- Atum's copy is required on that page.

**4.4 An email already in use.**
- An Apple newcomer whose verified email belongs to an account gets MAS's "email in use" stop.
- Atum's copy on that page points to 4.3.
- No account is created, and nothing is merged.

**4.5 Disconnecting Apple.**
- It is an operator action through the MAS admin API. A route for the person is O-c.
- An operator never removes a person's last way in.

## 5. Advertised methods (shared with contract a)

`GET https://api.atumplatform.com/api/public/v1/sign-in` (`signin.methods.response`):

```json
{ "version": 1, "issuer": "https://auth.atumplatform.com/", "signup": "open",
  "methods": [ { "id": "google", "provider": "01J00000000000000000000005" },
               { "id": "apple",  "provider": "01J0000000000000000000000A" },
               { "id": "email" } ] }
```

- No authentication. It is cacheable for 60 seconds.
- `/api/public/v1/` is a new base for credential-free routes that this pack and
  `atum.account-deletion/1` §2 propose. **It is not built:** no `/api/public` route exists in
  the shell, and the middleware bypasses no such prefix. When it is built, the middleware
  bypasses exactly the routes the two packs name, never the prefix. A browser origin in
  `ATUM_MATRIX_BROWSER_ORIGINS` gets CORS, without credentials, by the rules of
  `cloud-first-use/1` §5.
- `signup` is `open` when the signup mode (`signup_mode.py`) is `google` or `public`, and `paused`
  when it is `restricted`.
- Clients show only the listed methods, in the listed order, and ignore an `id` they don't
  know.
- It is not built (G2-00a A3). Until it exists, clients show only what MAS's own pages offer.

## 6. Apple's notifications, and revocation

**The receiver:** `POST https://api.atumplatform.com/api/public/v1/apple/sign-in-notifications`
(`apple.server_notification.facts`).
- It verifies the JWS against Apple's JWKS and is idempotent on the event.
- It logs no email.

| Event | Effect |
|---|---|
| `consent-revoked` | End the person's MAS sessions |
| `account-delete` | Remove the Apple link and end the person's sessions |
| `email-disabled` | Mark relay delivery off |
| `email-enabled` | Mark relay delivery on |

**At deletion** (`atum.account-deletion/1` S7). MAS 1.24 hands Atum none of the Apple tokens it
gets at its callback, so Atum's own Apple client gets a token to revoke. That authorization is
only for revocation. It never replaces the MAS reauthentication that `atum.account-deletion/1`
§3 requires.

**On the phone:**
- Before confirming, the app runs `ASAuthorizationAppleIDProvider` and sends the credential's
  `authorizationCode` as `appleAuthorizationCode` in the deletion request.
- Right after the fence commits, the shell exchanges it once at
  `https://appleid.apple.com/auth/token`: `grant_type=authorization_code`, `code`,
  `client_id=com.atum.mobile` and a client secret it signs with the group's key. A native code
  has no `redirect_uri`, so none is sent.
- A replay of the deletion request never exchanges the code again
  (`atum.account-deletion/1` §3.3).

**On the Mac (and the web, once its path exists):**
- The deletion status read carries `appleRevocationState` when the account has Apple linked. It
  is single-use, valid for ten minutes and bound to the principal.
- Before confirming, the desktop opens
  `https://appleid.apple.com/auth/authorize?client_id=com.atum.signin.revoke&redirect_uri=https://api.atumplatform.com/api/public/v1/apple/revoke-callback&response_type=code&state=<appleRevocationState>`,
  with no scope, so Apple may return the code in the query.
- `GET /api/public/v1/apple/revoke-callback?code=&state=` looks the state up, refuses it unless
  it is unexpired and unconsumed, and consumes it. It exchanges the code once with
  `client_id=com.atum.signin.revoke`, the exact `redirect_uri` above and a signed client secret.
  It answers a static "Return to Atum" page with `Cache-Control: no-store` and
  `Referrer-Policy: no-referrer`, whatever happened, and logs neither the code nor the state.

**Either way** (`apple.revocation.facts`):
- The returned ID token's `aud` is the client that exchanged the code, and its `sub` must equal
  the Apple `sub` linked to the principal (read before S10 removes the link). Otherwise the
  shell revokes the new token at once and keeps nothing, so one person can't attach another's
  Apple grant to a deletion.
- The token is stored encrypted, for S7 only, and deleted when S7 ends. S7 calls
  `https://appleid.apple.com/auth/revoke` with it.
- A missing, expired or refused code, or a skipped Mac flow, never fails the deletion. S7 then
  ends `done`, with the outcome recorded, and the app has already told the person they can also
  remove Atum under Sign in with Apple in their Apple Account settings.

## 7. The key, and rotating it

- One key serves both Services IDs and the App ID's client, because they share a group.
- MAS and the shell sign each client secret themselves, as a short-lived JWT, so switching keys
  takes effect at once.
- **Rotation:**
  1. Create the next key (`_V2`) in the company account, and escrow it before use.
  2. Deploy MAS and the shell with the new key file and `key_id`, through the production
     procedure.
  3. Prove a sign-in and a revoke.
  4. Revoke the old key in Apple's portal no sooner than 24 hours later. The old key stays in
     escrow until then, as the rollback.
- At most one key is configured at a time. Rotation happens yearly, and immediately on any
  suspected exposure.

## 8. Private relay email

- Register `auth@atumplatform.com`, `support@atumplatform.com` and the domain with Apple's
  Private Email Relay.
- SPF and DKIM alignment through SES are proven before activation.

## 9. Security and privacy

- No automatic merge by email, including relay addresses and changed addresses.
- Identity binds to `(provider, sub)` only.
- No key or token appears in a log, evidence or the repository.
- The Matrix ID stays opaque.

## 10. Environments, versioning, errors, and the effect in production

**Environments:**
- First a disposable `signup-proof` stack behind a public tunnel host, if approved (O-b).
- Then production, `auth.atumplatform.com`.
- No public non-production MAS exists today.

**Versioning:** after this pack merges, any change to it is v2. A method added to §5's list at run
time is not a change to the pack: clients already ignore methods they don't know.

**Errors the client shows:** the person cancelled; Apple refused; email in use; signup paused;
provider unavailable.

**The effect in production when Apple is switched on.** With two providers, MAS's `/login` and
`/register` show a chooser instead of jumping to Google. Two things must ship first:
- **RT's desktop change:** an `apple` method, a pinned provider ID, and an email path that no
  longer relies on `matrix_password_unavailable`;
- **Atum's copy** for the chooser, link and email-in-use pages.

## 11. Acceptance and proof

With a disposable Apple tester:
1. A new sign-up gets an opaque localpart, and its relay email is imported.
2. A returning sign-in, after the email changed or was hidden, reaches the same user.
3. An existing account connects Apple, and the same account is then reached from the Mac, the
   web and the phone.
4. An email collision is refused without a merge.
5. A `consent-revoked` notification ends the sessions.
6. Deletion revokes the Apple token, on the phone and on the Mac.
7. Relay mail is delivered.
8. A key rotation keeps sign-in working.

## 12. Decided and open

**Decided:**
- **D2, by the owner on 2026-10-05:** Sign in with Apple, through MAS, on every surface.
- MAS is the only Apple sign-in path. Nothing is merged by email. IDs are opaque.
- The deletion-time revocation clients and the key rotation are this contract's choices (§6,
  §7).

**Open:**
- **O-a:** the Services ID names, and whether `com.atum.mobile` is the primary App ID.
- **O-b:** a public host for the proof, or proof in production only.
- **O-c:** a route for the person to disconnect Apple.
- **O-d:** whether §5's route is built before Apple's activation, or with it.
- **O-e:** whether Apple newcomers may register while signup is restricted.
- **O-f:** whether to adopt MAS 1.26 before activation.
- **The ID holder** (owner).

## 13. Conformance

`contract.json` holds:
- MAS's Apple provider entry;
- the advertised methods;
- the facts of Apple's server notifications;
- the facts of a deletion-time revocation token (`apple.revocation.facts`);
- the `apple_link` machine;
- accept and reject fixtures.

`pnpm verify:g8-p0-contracts` checks the pack. ID's overlay passes as `mas.apple_provider`, and
the shell's route answers as `signin.methods.response` does.
