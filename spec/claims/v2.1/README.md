# Provider-bound native app claims (`atum.claims/2.1`)

- **Row:** D13/M06b, in-app Moon/Andy onboarding contract, 2026-10-20.
- **Base:** README-only `atum.claims/2` at `spec/claims/v2/README.md`, raw-file SHA-256
  `b32a3bc0c0eaa4ff949be40b98c76b8667884c15c7c336d9c09bbdcb5be559e8`. It remains unchanged.
- **Status:** frozen when merged. This contract adds no route, migration, runtime, admission, AASA change, deployment,
  provider setting, or production state.

Every provider-create, attempt binding, claim-token, handoff, expiry, redaction, and trust-boundary rule of `/2`
remains. This amendment adds an iOS associated-domain return and a guarded auto-confirm variant. The desktop
loopback grammar and three-key explicit confirmation remain valid.

## Redirect and return grammar

`POST /api/matrix/v1/apps/{slug}/connect` accepts exactly one of these `redirect_uri` values:

```text
# desktop, unchanged
http://127.0.0.1:<port>/atum/app-link/<nonce>

# iOS associated domain
https://api.atumplatform.com/atum/app-link/<nonce>
```

For both forms, `<nonce>` is 32 random bytes encoded as exactly 43 unpadded base64url characters. Desktop port is
1024–65535 with no leading zero and all other `/2` loopback exclusions remain. The HTTPS form has no port,
credentials, query, fragment, percent encoding, trailing slash, host alias, or alternate path. Its association is
the `atum.mobile-native-api/1.3` AASA entry for the Atum app.

The handoff uses only the redirect stored on the initiation. It appends exactly one 43-character return code and
one initiation UUID. The iOS return is canonical:

```text
https://api.atumplatform.com/atum/app-link/<nonce>?code=<return-code>&initiation_id=<lowercase-uuid>
```

The existing desktop return keeps `/2` behavior, including its two-key query parsing. No callback parameter, page,
cookie, polling response, caller-provided host, or HTTP redirect may replace the stored destination. Return codes,
claim tokens, attempts, callback URLs, account names, emails, and provider subjects are never logged or persisted by
the client.

The one-shot listener/authentication session accepts only its exact initiation and nonce. It closes on success,
cancellation, account/profile switch, or timeout. A duplicate/late callback is ignored after the attempt is locally
settled; it never reopens a sheet or changes the active account.

## Confirmation bodies and authority

The `/2` explicit-tap body remains valid for old clients:

```json
{"initiation_id":"<uuid>","return_code":"<43-base64url>","confirmation":true}
```

New desktop and iOS clients may send guarded auto-confirm after the app page has recorded the exact-pair action:

```json
{
  "initiation_id": "<uuid>",
  "return_code": "<43-base64url>",
  "confirmation": true,
  "consent_provenance": {
    "chat": {"state": "accepted", "disclosure_version": 3},
    "exact_pair": {"state": "accepted", "source": "provider_page"}
  }
}
```

`confirmation: true` now transports a decision already made in the two visible places; it does not imply another
Atum tap. The chat version is the exact current app-bot version the person saw. The exact-pair source is the app's
authenticated confirmation page bound to the provider attempt and displayed account. The callback is not that page
and may never be named as the source.

The confirm fields are assertions, not grant authority. In one guarded transaction the platform re-reads and binds:

1. the current MAS-authenticated principal and resolved app;
2. the latest still-live initiation for that exact principal/app and its stored redirect/origin;
3. the unrevoked `atum.app-bots/1.1` consent for the current disclosure version (including server-owned
   `accepted_via` and accepted time);
4. the provider-attested claim attached to that initiation after its exact-account consent page;
5. the one-time return-code hash and unexpired binding; and
6. the current account/link authority under the existing identity lock.

Any mismatch, stale disclosure, revoked consent, older/superseded attempt, different principal, changed selected app
account, missing exact-pair decision, expired proof, or withdrawn connection refuses without a link. Callback arrival
and polling are observations only and satisfy none of points 3–4.

## Cancellation, replay, and account switch

- **Cancel/close:** the client closes its listener/session and discards the code. It returns to the chat consent row
  and sends no bot or user message. No new cancel route is added. The bounded server attempt expires; a later Start
  issues a fresh attempt and supersedes any older live attempt for that principal/app.
- **Atum account/profile switch:** cancel local state immediately. The old initiation is principal-bound and cannot
  be confirmed by the new bearer. Start again after the new account's canonical room/status read.
- **App account switch:** the provider page must display and record the newly selected exact pair. An account name,
  cookie, email, query, or client assertion cannot substitute another claim into an existing attempt.
- **Replay:** the same valid confirm may replay its existing `{status:"confirmed"}` receipt and never mints another
  installation, epoch, link, or lifecycle event. A changed body/proof conflicts or refuses. After withdrawal the
  receipt is historical only; readiness and canonical room are always re-read.
- **Latest attempt:** a return from an older attempt never closes or confirms a newer sheet. Clients bind callbacks,
  polls, cancellation, and confirm to their current initiation id and account generation.

Provider readiness and lifecycle acknowledgement remain separate from confirmation. Until they are current, the
client shows pending connection state and does not launch. `atum.app-launch/1` is unchanged.
