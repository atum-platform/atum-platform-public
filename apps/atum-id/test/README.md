# Atum ID — Independent Protocol & Security Conformance Suite (WS-P5)

Node 24 (`node:test`, `node:assert`, `node:crypto`, `node:http`, `node:https`) conformance test suite and recording **Fake MAS** server for `apps/atum-id`, built per Master Plan §§2.1–2.3 and §3.3.

## Layout

| Path | Responsibility |
|---|---|
| `helpers/crypto.ts` | Pure `node:crypto` ES256 (P-256) JWK/JWS signing & verification (IEEE P1363), PKCE S256, OIDC `at_hash`, canonical `POST /link/complete` SHA-256 request digest, and hostile key/alg generators (`RS256`, `ES384`, `alg:none`). |
| `helpers/fake-mas.ts` | Self-contained recording HTTP mock of MAS (`https://auth.atumplatform.com/`): discovery, JWKS with ES256 key rotation & compromise removal, `/authorize`, `/oauth2/token`, `/oauth2/revoke` (preserving browser MAS session), forbidden endpoints (`/oauth2/registration`, `/oauth2/device`, `/userinfo`, `/oauth2/introspect`), full `N-U1..U6` & G4/A3 fault injection, and strict compliance counters. |
| `helpers/synthetic-rp.ts` | Synthetic confidential RP client (`SyntheticRpClient`), ES256 RFC 7523 `private_key_jwt` builders for `/token` and `/link/complete`, PKCE S256 + state + nonce helpers, non-redirecting raw HTTP client, and `TestCookieJar` (`__Host-` attribute validation, hostile sibling `Domain=` injection, duplicate cookie header crafting). |
| `helpers/op-target.ts` | Decoupled `OpTarget` + `OpTargetControl` launcher contract, read-only WS-0 spec loader (`spec/atum-id/v1/{contract.json,vectors.json}`), step-by-step browser flow driver (`driveAuthorizationFlow`), frozen ID token profile verifier (`assertFrozenIdTokenProfile`), security header & cookie assertions, and secret-leakage / zero-mutation guards. |
| `fake-mas.self.test.ts` | Standalone self-test proving Fake MAS, key rotation, fault injection, synthetic RP assertions, canonical request digests, `TestCookieJar`, and frozen ID token validation work 100% independently of WS-P2. |
| `conformance/authorization.test.ts` | `N-A1..N-A8` (+ D8 MAS re-entry, decline `access_denied`, non-cohort denial). |
| `conformance/token.test.ts` | `N-T1..N-T7` (PKCE, client/redirect mismatch, expiry, sequential + concurrent code replay revoking grant/completion authority, auth/grant refusal, client assertion validation & listener restart `jti` replay, no refresh token, TTL `<= 300s`). |
| `conformance/endpoints-and-claims.test.ts` | `N-E1..N-E2`, `N-C1..N-C5`, `N-K1..N-K2` (frozen discovery, forbidden endpoints actively probed with live credentials, claim allowlist by state, pairwise determinism & 2-app distinctness, concurrent cross-client isolation, OP/RP/MAS key rotation & attacker key header rejection). |
| `conformance/upstream-mas.test.ts` | `N-U1..N-U6`, G4/A3 canaries (wrong `iss`/`aud`/key/`nonce`/timestamps, swapped/replayed `state`, `plain` PKCE non-downgrade, mix-up `iss`, unexpected `refresh_token`, failed `/oauth2/revoke` fail-closed, switch-account same-`sub` refusal, zero PII/token leakage across RP boundary & storage). |
| `conformance/link-complete.test.ts` | `N-L1..N-L4` (missing bearer/assertion, ID-token substitution, wrong `aud` / swapped token assertion, tampered canonical digest, cross-app/attempt/grant swaps, unbound/expired/superseded claim, stale epoch, disabled client, concurrent duplicate completion race, fresh-assertion exact receipt replay, reused `jti` rejection, post-expiry refusal). |
| `consent-view.test.ts` | Hosted consent renderer in both locales: which unticked choices each `link_state` shows, fail-safe cases, visible and folded disclosures, and copy digests against migration 0682. |
| `conformance/returning-consent.test.ts` | First-time, one-click returning, cancel, language switch and reconnect consent against the live OP, including the recorded receipt. |
| `conformance/browser-and-redirects.test.ts` | `N-H1..H2`, `N-O1`, `N-R1` (CSP/`frame-ancestors 'none'`/`same-origin` on consent, `no-referrer` elsewhere and `no-store`, `__Host-` cookies, duplicate cookie rejection, spoofed `X-Forwarded-Host` ignored, cross-origin POST & CSRF rejection, two-tab isolation, expired interaction, prefetch/embed fetch headers, redirect fuzzing, rate-limit `429` + `Retry-After` + recovery). |

---

## Running the proof

Run `pnpm --filter @atum/atum-id test:conformance` from the workspace root.
The suite always builds the app, typechecks the tests and runs the live target.
Missing wiring is fatal even without `ATUM_ID_REQUIRE_LIVE_OP=true`.
The standalone tests exercise the fake, the RP helpers and the consent view.
The conformance tests boot the real OP and the recording MAS on ephemeral HTTPS ports.

Each test worker temporarily trusts its own generated certificate, then
restores its CA list. The launcher regenerates keys and registrations and
uses the frozen fixture IDs and redirects. A listener restart retains the
same encrypted MemoryVault and FixtureAuthority. Only the disposable
authority models receipts and outbox identities. A process restart, SQL
rollback, multi-process replay and real outbox delivery require G2.

`conformance/frozen-contract.test.ts` replays the authorization matrix
against the real OP, checks the canonical link digests, closed token shape,
endpoint denials and localized forms. The separate pack verifier covers
deterministic offline signatures and the scenario descriptions.

Run `pnpm --filter @atum/atum-id test:e2e` for the Chrome proof. It covers two
tabs, first-time and one-click returning consent, and the 390x844 layout.
Chrome uses the machine's installed browser (override the Playwright
channel with `ATUM_ID_BROWSER`) in a disposable context. Its resolver
maps synthetic RP HTTPS callbacks to a private sink and blocks other DNS.
Only this browser context accepts the disposable HTTPS certificates.
