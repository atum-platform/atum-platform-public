# Claims threat model

## Assets and trust boundaries

Protected assets are Atum membership, app-local history, pairwise mappings,
installation/link state, raw claim tokens, app credentials, lifecycle signing
keys, and audit provenance.

The standalone app, browser, Atum edge/API, Atum identity control plane, and
lifecycle receiver are separate trust zones. App ownership does not change the
wire contract. The browser is hostile transport: URLs leak through history,
logs, referrers, extensions, screenshots, and analytics unless deliberately
contained.

## Threats and mandatory controls

| Threat | Mandatory control | Conformance/operational evidence |
|---|---|---|
| App assertion creates an Atum identity | require ordinary upstream authentication and active membership before redemption | anonymous and inactive-member redemption fail with no side effects |
| Token guessing or enumeration | Atum-generated 256-bit token, hash-only persistence, uniform inspect errors/timing, quotas | entropy/schema vectors; rate-limit tests |
| Token leaks from URL | fragment-only handoff, immediate same-origin POST, clean history, no-referrer, no-store, restrictive CSP, analytics/log redaction | browser test scans requests, history, referrers, logs |
| CSRF, claim-ID substitution, or login swapping | authenticated session, CSRF token, encrypted possession-bound nonce cookie, exact nonce-bound/request claim-ID match, explicit confirmation after login | cross-site POST, mismatched claim ID, stale nonce, account-switch, two-tab tests |
| App impersonation | credential-derived app/version identity, exact scopes, expiry/revocation/rotation | wrong scope/app/version tests |
| Open redirect | exact registered return URI match; no wildcard/subdomain/suffix matching | malicious scheme, userinfo, suffix, query and fragment cases |
| Raw ID/contact correlation | accept only app-generated pseudonymous 32-byte digest; strict schemas reject metadata/PII/global IDs | invalid conformance vectors and log scan |
| Link theft/collision | serialize on claim, app-local account, and user/app link; hard conflict; no automatic merge | concurrent cross-user redemption and two-local-account tests |
| Replay/double effects | request digest + idempotency key, terminal CAS, stable event ID, receipt ledger | create/redeem/revoke/event replay tests |
| App outage during redemption | transactional outbox; never synchronously call app | redeem with receiver unavailable then retry |
| Lifecycle forgery | registered signed lifecycle transport with issuer/audience/purpose/operation/version/expiry/replay validation | altered signature/claim/audience and key-overlap tests |
| Resource exhaustion | request size limits, TTL <= 15m, per-app/account/IP/user quotas, bounded sweeper, kill switch | quota and expiry backlog alarms |
| Operator misuse | least privilege, immutable audit, audited operator revoke, no support override for collision | role/grant tests and support runbook |

## Explicitly excluded from v1

- Contact/email/phone discovery or silent matching.
- Raw app-local identifiers in Atum.
- Eager creation of app accounts from Atum.
- Credential synchronization or shared sessions/JWT secrets.
- App-selected Atum user IDs, pairwise subjects, app IDs, or timestamps.
- Automatic local-account merge, support overwrite, or cross-provider `sub`
  equivalence.
- A public Atum token endpoint or home-grown identity provider.

Any future contact discovery mode is a new privacy-reviewed capability and is
not an additive interpretation of `atum.claims/1`.
