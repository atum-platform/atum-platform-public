# Provider-bound native app claims (`atum.claims/2`)

Status: source contract for dark Matrix app-link integration. This create-only
extension does not replace Matrix/MAS identity or the existing account-claim
engine. Frozen `../v1` is unchanged; v1 remains the legacy browser path.

## Provider create

`POST /api/platform/identity/claims`, authenticated with the existing app credential
and `identity.claim.create` scope. Exact JSON fields:

```json
{
  "profile": "atum.claims/2",
  "external_account_ref_hash": "<existing 43-character opaque account reference>",
  "idempotency_key": "<existing caller idempotency key>",
  "ttl_seconds": 600,
  "return_uri": "https://provider.example/linked",
  "link_attempt": "<43-character base64url attempt from the approved Connect flow>"
}
```

The provider must bind the attempt to its authenticated, CSRF-protected consent
transaction and displayed provider account. Do not accept an attempt substituted
at claim creation, echo an unrelated query parameter after consent, or create a
claim from a GET. Existing provider login-CSRF protection is still required.
The platform trusts the authenticated provider to attest its account/attempt.

Success and idempotent replay use the v1 shape with `profile: atum.claims/2`.
The common error envelope/codes remain `atum.claims/1`, including failures before
the request can be parsed/authenticated; clients branch on HTTP status and error.
Lifecycle events, revoke, provider return receipts and signed launch bytes are
unchanged v1 contracts. This profile changes **create only**, not those protocols.
Only a hash of `link_attempt` is persisted and included in the create request
digest. Reusing a key with another attempt conflicts, including forged equal
digests at the SQL boundary. Replays never recover claim tokens.
With Matrix app linking disabled, v2 create returns `app_claims_disabled` (403).

## Native and browser return

1. The native client opens an IPv4 loopback listener before authenticated Connect.
   Send exactly `{ "redirect_uri": "http://127.0.0.1:<port>/atum/app-link/<random-path>" }`
   to `POST /api/matrix/v1/apps/<slug>/connect`. Port 1024–65535; random path is
   32 random bytes encoded as 43 unpadded base64url characters. No query, fragment,
   credentials, localhost alias, alternate IP spelling or remote host is accepted.
   The response contains `initiation_id` and the existing `authorize_url`.
2. `/link/start` consumes the one-time ticket and forwards its separate attempt
   with `claim_profile=atum.claims/2` to the approved provider consent flow. The
   provider retains the profile together with the attempt through login/consent;
   it must not silently downgrade to v1 on a v2 failure. This is protocol
   selection, not new authority: an altered hint cannot make a v1 claim attach
   to Matrix or make a v2 claim redeem through legacy endpoints.
   The existing Matrix hint cookie selects
   the page mode only; it is not identity, attachment or confirmation authority.
3. Provider sends v2 create after authenticated consent and navigates to the
   returned `/link/claim#<claim-token>`. The page strips the fragment immediately.
4. Same-origin `POST /api/identity/claims/matrix-handoff` accepts exactly
   `{ "claim_token": "..." }`. The provider-attested attempt selects the exact
   initiation and app. Caller IDs/cookies cannot replace it. First attached claim
   wins; retries of the same pending claim rotate a cryptographically random code.
5. The response is `{ "redirect": "<stored-loopback>?code=<random-code>&initiation_id=<uuid>" }`,
   private/no-store; navigate without logging or persisting it. The return code
   expires in 600 seconds (also bounded by initiation expiry), and only its hash
   is stored. This window includes the human consent decision. After expiry,
   restart Connect; never silently authorize or downgrade. Do not put return codes,
   claim tokens or attempts in status endpoints, telemetry or durable client state.
6. The one-shot native listener accepts only its exact unpredictable path and
   pending initiation. It never completes another transaction or follows arbitrary
   callback-supplied destinations. Close on completion, cancellation and timeout.
   Native explicit consent sends exactly `{ "initiation_id": "...", "return_code": "...", "confirmation": true }`
   to the MAS-authenticated `/confirm` endpoint. Keep all secrets out of the renderer
   beyond what the existing scoped consent IPC actually needs.

Attachment creates no grant. Polling shows progress but cannot supply the return
proof. Confirmation settles existing canonical identity/link/outbox atomically;
the same proof can replay its receipt, never create another grant. Provider
acknowledgement remains separate from local consent or browser navigation.
Disconnect/suspension/cancellation/expiry invalidate outstanding attempts.
Receipt replay after withdrawal is historical acknowledgement, not current
connection readiness: always re-read connection status before presenting Open.

## Threat boundary and activation

A forwarded Connect URL returns to loopback on the **victim browser's machine**,
not the attacker's listener. An unrelated injected claim selects its own attempt,
not the honest native client's unpredictable path/ID. An attacker holding only
the start URL, claim ID or polling access cannot confirm. Token/code theft, a
compromised provider or local malware are not solved by loopback redirection.
In particular, an existing local service which reflects or redirects a request
on the selected port could leak the query. The native listener must never log,
reflect, or externally redirect it; two-device acceptance must cover this risk.
Use no-referrer policy and the existing no-store/redaction rules throughout.

This reuses the [native loopback pattern](https://www.rfc-editor.org/rfc/rfc8252.html#section-7.3),
not a second OAuth server. Native MAS login continues to use `openid-client`.
The platform contract alone is not end-to-end activation evidence. Keep
`ATUM_MATRIX_APP_LINKS_ENABLED=false` until provider and native implementations,
real browser return behavior and two-device negative acceptance are verified.
The current browser page selects Matrix presentation using its UI hint cookie;
lost/expired/cross-profile cookies do not authorize anything but may show legacy
login before denial. Resolve that presentation/recovery case in browser/native
assembly, before activation, without adding a second authentication authority.
