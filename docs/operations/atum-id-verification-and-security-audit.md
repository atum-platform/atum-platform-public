# Atum ID — Verification & Security Audit Dossier (`atum.id/1`)

- **Date:** 2026-12-31 (Asia/Ho_Chi_Minh)
- **Machine-readable manifest:** [`evidence/atum-id/manifest.json`](../../evidence/atum-id/manifest.json)
- **Redacted seam proof:** [`evidence/atum-id/seam-proof.json`](../../evidence/atum-id/seam-proof.json)
- **Manifest validator:** `node evidence/atum-id/verify-manifest.mjs`
- **Rollout runbook:** [`docs/operations/atum-id-rollout.md`](atum-id-rollout.md)

> **Local integration checkpoint only.** The dark provider, flag-off Moon change and unpublished SDK have merged. Hosted platform CI, the full Phase 2 stack, real MAS, live providers, counsel and all owner gates remain open. No production change is authorized.

---

## 1. Executive Summary — Direct Answers to Owner Questions

### What passed locally?

The synthetic Moon flow passed all 16 cases with 501 counted assertions, zero failed and zero skipped. The real OP issued ES256 tokens. Moon used ES256 private_key_jwt assertions and canonical request digests for completion and receipt checks. Signed Ed25519 lifecycle and launch bytes crossed the repository boundary. Returning ID and v1 launch users converged on one Moon account. The v2 bot-panel fixture resolved a separate user.

### What still requires independent evidence?

- Google and Apple console inventories, real sign-ins, WebView handoff, provider revocation, CASA determination and native distribution review remain operator work. The synthetic canaries cover selected Moon tables, cookies, responses and captured console output.
- The matrix maps 42 security requirements to local tests. Edge rate limiting remains open. Local results confer no certification or production assurance.
- Counsel must reconcile the entities, legal bases, notices, transfer and retention obligations in V3–V5. This dossier records technical observations only.
- Historical suite counts below come from the implementation checkpoints. PR-head checks and local suites do not close the R0 requirement for signed, merged-revision release artifacts.

---

## 2. Exact Provenance & Repository Ledger

| Repository | PR / Branch | Exact 40-char Commit SHA | State | Review Verdict | Automated CI / Verification Summary |
|---|---|---|---|---|---|
| `atum-platform/atum-platform` (Phase 0) | [PR #1479](https://github.com/atum-platform/atum-platform/pull/1479) (`main`) | `e4e3546c9bb3248e3c2fe236f8715de0e83559ce` (reviewed head `7830629131af02e7036c87a92d5ef51f5b31b25d`) | `merged_dark` | Fable: `VERDICT: SHIP 7830629131af02e7036c87a92d5ef51f5b31b25d` | Reported local checks (`LINEAGE_OK 615 max=0682`, `I1A_ASSEMBLY_OK`, `1,714/1,714` `@atum/protocol`, `10/10` typecheck, `5` G1 groups, `41/41` live conformance, `1/1` Chrome 159 E2E, `173` PG17 pgTAP + `561` green siblings). Hosted CI run `52899566701` ran **0 steps** (Blacksmith org paused). |
| `moon-ai-vn/moon2-app` (Phase 1) | [PR #614](https://github.com/moon-ai-vn/moon2-app/pull/614) (`main`) | `cc650d3bc8fcd1a5dff4bfdb27866efe590c584d` (PR head `a73e733f9e05ddad41031e744f4089da236f8223`) | `merged_flag_off` (`ATUM_ID_LOGIN_ENABLED=false`) | Fable: `VERDICT: SHIP c297fa8e` + PG16 CI fix `a73e733f` | Hosted CI run `52901223183` **4 passed, `Proof` skipped** on the PR head; `179/179` Atum ID + PG17.11 `313` + boundary tests; `9/9` Playwright Chrome E2E; `13,273` broader tests passed, `16` skipped; prod build + Bát Tự tracing. |
| `anka-ventures-labs/expert-app-sdk` (Phase 3a) | [PR #20](https://github.com/anka-ventures-labs/expert-app-sdk/pull/20) (`main`) | `0bf0e97d0b9454839098c5139c11a789325360ab` (reviewed head `55c39d8743927a043b2e59a96da243b319d63b00`) | `merged_unpublished` (`@anka-ventures/expert-atum-id@0.1.0`) | Astra: `VERDICT: SHIP 55c39d8743927a043b2e59a96da243b319d63b00` | Hosted CI **4/4 PASS** on the PR head; `239/239` `test:atum-id` (incl. `216` frozen RP vectors, live OP, packed consumer, Rolldown browser-leak guard); `30/30` `test:starter`; `verify:release` 40 archive files. |
| `atum-platform/atum-platform` (Phase 2 WS-X + Phase 3 WS-E) | `feat/atum-id-seam-and-evidence` | WS-X `c4a738576c2363069382ed43a8d18e31cacd4682` (+ WS-E commit) | `pending_pr_x` | Local review checkpoint | Fresh `pnpm test:atum-id-seam` against Moon `cc650d3bc8fcd1a5dff4bfdb27866efe590c584d`: **16/16 PASS, 501 assertions, 0 failed, 0 skipped** (`evidence/atum-id/seam-proof.json`). |

### Frozen Contract Pack Integrity (`spec/atum-id/v1`, `FROZEN_G1` rev 2)

- **`PINNED-SHA256` manifest digest:** `836c3ecacca518e9325c3becaaeed17a208f9c2661a7378d30f6a537ac22b5dd`
- **`README.md`:** `37b5315105000590712bdadbec9d7d37f8e819850d15a6aefafebd92ac104c2f`
- **`contract.json`:** `c41ac79d8cac47143ab8cb7b1a3969a91073f33a710e651341e1de586410c215`
- **`vectors.json`:** `e95c82ca475f3e8753771302cc9a78581ffaae48bb9a077b7dc9481e7f50748c` (`315` vectors: `15` request_digest, `1` client_metadata_digest, `82` id_token, `42` client_assertion, `67` authorization_request, `29` rp_callback, `37` discovery, `10` token_response, `32` scenario)
- **Cross-repo byte parity:** Verified `3/3 OK` in `atum-platform/spec/atum-id/v1`, `moon2-app/tests/fixtures/atum-id`, and `expert-app-sdk/packages/atum-id/test/fixtures/atum-id-v1`.
- **Unchanged prerequisite packs:** `spec/claims/v2`, `spec/claims/v2.1`, `spec/lifecycle/v2`, `spec/app-launch/v1`, `spec/app-launch/v2`, `spec/apple-identity/v1`, `spec/account-deletion/v1` unchanged in this diff. The Atum ID verifier checks its own pack.

---

## 3. Traceability Audit Matrices

### 3.1 Google OAuth & CASA (`G1–G6`)

| ID | Requirement | Status | Owner Gate | Verification Paths & Observed Results |
|---|---|---|---|---|
| `G1` | Dated before/after Google Cloud project, client, origin, domain, callback, audience, branding & Data Access inventory diff (zero federation-induced additions) | `PENDING_OWNER_GATE` | `O4` | Operator console export required before R2→R3; require a normalized inventory diff before sign-off. |
| `G2` | Real-browser outbound Google auth request capture + witnessed test sign-in and branding check | `PENDING_OWNER_GATE` | `O4` | Must be executed in authorized staging/R2 with real MAS and Google test account. |
| `G3` | Exact `openid profile email` scope & MAS overlay guardrails with failing extra-scope fixture | `PASS_AUTOMATED` | — | `(cd deploy/chat && PYTHONDONTWRITEBYTECODE=1 python3 -m unittest test_atum_id_client test_google_config test_signup test_signup_mode)` (`118` `deploy/chat` tests PASS). |
| `G4` | Zero upstream Google identifier, token, fingerprint, or PII leakage across RP boundary | `PASS_AUTOMATED` | — (`O3` for disclosures) | Synthetic canaries verified in `apps/atum-id/test/conformance/upstream-mas.test.ts` and `tests/atum-id-seam/scenarios.mjs` (`P2-1`, 11 assertions). Purpose/transfer disclosures tracked in `V3`/`V5`. |
| `G5` | Google Auth Platform verification status, publishing, project sharing & CASA obligation review | `PENDING_OWNER_GATE` | `O4` | Requires written per-project operator disposition; production status alone does not pass. |
| `G6` | Embedded WebView block (no Google/MAS hits) + real-device Android/iOS system-browser handoff | `PENDING_OWNER_GATE` (`PASS_AUTOMATED` for UA/Playwright) | `O4` | Moon `tests/unit/atum-id/handlers-and-headers.test.ts` & `tests/e2e/atum-id/atum-id-login.spec.ts` PASS for `Zalo`/`FBAN`/`TikTok` WebViews with Email/OTP fallback. Real-device Android & iOS handoff/return witnessing pending `O4`. |

### 3.2 Apple (`A1–A5`)

| ID | Requirement | Status | Owner Gate | Verification Paths & Observed Results |
|---|---|---|---|---|
| `A1` | Before/after Apple Developer App ID, Services ID, public key IDs, verified domains & callbacks (zero incremental web RP registration) | `PENDING_OWNER_GATE` | `O4` | Operator console export required before R2→R3. |
| `A2` | Witnessed real Apple signup & repeat login via MAS (Hide My Email, denial, identical pairwise `sub` + Moon UUID) | `PENDING_OWNER_GATE` | `O4` | Requires real permitted Apple test account on staging/R2. |
| `A3` | Apple private-relay zero-leakage canary & live notification/revocation reconciliation | `PENDING_OWNER_GATE` (`PASS_AUTOMATED` for relay canary) | `O4` | Relay zero-leakage proven in `upstream-mas.test.ts` and `P2-2` (12 assertions). Live Apple notification/revocation delivery reconciliation on real MAS remains open (`O4` / Tier B). |
| `A4` | Native distribution Guideline 4.8 boundary | `PENDING_OWNER_GATE` (`PASS_AUTOMATED` for web-only guard) | `O4` | `atum.id/1` enforces HTTPS confidential web clients only. Native iOS/macOS distribution is out of scope for this web pilot and requires a separate witnessed Guideline 4.8 parity or exception record. |
| `A5` | Apple revocation, Atum deletion and Moon deletion | `PENDING_OWNER_GATE` | `O4` | `P2-9` checks suspension, the deletion request fence and signed unlink. Independent provider revocation, final erasure and Moon deletion still need evidence. |

### 3.3 Protocol, Browser & Database Security (`N-A1..N-A8` through `N-O1`)

`PASS_AUTOMATED` describes the cited local tests. Full release acceptance requires signed artifacts from the intended environment.

| Group | Control IDs | Status | Primary Evidence Paths & Commands |
|---|---|---|---|
| Authorization Request (`N-A1..N-A8`) | `N-A1` missing challenge, `N-A2` plain PKCE, `N-A3` invalid challenge, `N-A4` implicit/hybrid/mode, `N-A5` byte-different redirect, `N-A6` extra scopes, `N-A7` `prompt=none`/request/claims, `N-A8` unknown/dark/disabled/non-cohort | `PASS_AUTOMATED` | `ATUM_ID_REQUIRE_LIVE_OP=true pnpm --filter @atum/atum-id test:conformance` (`apps/atum-id/test/conformance/authorization.test.ts`, `frozen-contract.test.ts` — 67 frozen auth vectors; `supabase/tests/0682_atum_id_provider.test.sql`). |
| Token & Assertions (`N-T1..N-T7`) | `N-T1` bad/missing verifier, `N-T2` wrong client/redirect, `N-T3` code expiry (>60s), `N-T4` sequential + concurrent replay revokes grant/completion, `N-T5` unsupported auth/grants, `N-T6` ES256 `private_key_jwt` & restart `jti` replay, `N-T7` closed 5-field response / no refresh / ≤300s | `PASS_AUTOMATED` | `apps/atum-id/test/conformance/token.test.ts`, `apps/atum-id/test/postgres.mjs`, Moon `tests/unit/atum-id/frozen-vectors.test.ts` (`10` token_response + `42` assertion vectors), SDK `packages/atum-id/test/frozen-vectors.test.ts`. |
| Discovery & Endpoints (`N-E1..N-E2`) | `N-E1` exact closed discovery allowlist (`37` vectors), `N-E2` active probes of forbidden endpoints return `404` with live credentials | `PASS_AUTOMATED` | `apps/atum-id/test/conformance/endpoints-and-claims.test.ts`, `frozen-contract.test.ts`, `node spec/atum-id/v1/verify.mjs`. |
| Claims & Pairwise (`N-C1..N-C5`) | `N-C1` ES256 verify-before-parse / ≤300s / nonce, `N-C2` closed claim allowlist by state, `N-C3` pairwise `ps_…` determinism & 2-app distinctness, `N-C4` concurrent cross-client isolation & zero PII, `N-C5` RP malformed-claim rejections (`82` vectors) | `PASS_AUTOMATED` | `apps/atum-id/test/conformance/endpoints-and-claims.test.ts`, `upstream-mas.test.ts`, Moon `frozen-vectors.test.ts`, SDK `frozen-vectors.test.ts` (`216` RP vectors). |
| Key Lifecycle (`N-K1..N-K2`) | `N-K1` OP/RP/MAS key rotation overlap & emergency compromise removal, `N-K2` reject unknown `kid`, wrong curve/alg (`RS256`/`ES384`/`none`), `jwk`/`jku`/`x5u` headers, stale keys past window | `PASS_AUTOMATED` | `apps/atum-id/test/conformance/endpoints-and-claims.test.ts`, `deploy/atum-id/generate-keys.mjs`, Moon `frozen-vectors.test.ts` (`N-K2.n10..n12`), SDK `client.test.ts`. |
| Upstream MAS Leg (`N-U1..N-U6`) | `N-U1` wrong `iss`/`aud`/key/`nonce`/timestamps, `N-U2` swapped/replayed state, `N-U3` S256 non-downgrade, `N-U4` mix-up `iss` & unexpected `refresh_token`, `N-U5` failed revocation fail-closed & browser MAS session preserved, `N-U6` Fake MAS counters & storage redaction | `PASS_AUTOMATED` | `apps/atum-id/test/conformance/upstream-mas.test.ts`, `apps/atum-id/test/fake-mas.self.test.ts`, `apps/atum-id/test/postgres.mjs`. |
| Authenticated Link Completion (`N-L1..N-L5`) | `N-L1` dual-credential & ID-token substitution refusal, `N-L2` cross-app/attempt/grant swaps & tampered `atum_request_digest`, `N-L3` stale epoch / revoked client / reused `jti`, `N-L4` 20-way concurrent race + exact fresh-assertion receipt replay + post-expiry refusal, `N-L5` native desktop/iOS/v1 trigger isolation | `PASS_AUTOMATED` | `apps/atum-id/test/conformance/link-complete.test.ts`, `apps/atum-id/test/postgres.mjs`, `supabase/tests/0682_atum_id_provider.test.sql` (`97` cases) + `0137` (`41`) + `0258` (`35`), `tests/atum-id-seam/scenarios.mjs` (`P2-4`, `P2-10`, `P2-14`, `P2-15`). |
| Database Isolation (`N-S1..N-S3`) | `N-S1` `atum_id_login`→`atum_id_provider` least privilege & anon/authenticated/service_role denial, `N-S2` consent immutability / empty `search_path` / reconnect role check / Moon `313` RLS, `N-S3` pre- vs post-migration ACL diff & `576` sibling suite parity | `PASS_AUTOMATED` | `node apps/atum-id/test/postgres.mjs`, `supabase/tests/0682_atum_id_provider.test.sql`, `docs/session-logs/2026-12-31-atum-id-phase0.md`, Moon `tests/unit/atum-id-migration-313-postgres.test.ts` (`8/8`). |
| Rate Limiting (`N-R1`) | `N-R1` app + DB rate buckets returning `429` + `Retry-After`, surviving rollback, ignoring spoofed forwarding | `PARTIAL_LOCAL` (see `RES-02` for tunnel-side IP extraction) | `apps/atum-id/test/conformance/browser-and-redirects.test.ts`, `apps/atum-id/test/postgres.mjs`. |
| Browser & Headers (`N-H1..N-H2`) | `N-H1` CSP/`frame-ancestors 'none'`/`no-referrer`/`no-store`, `__Host-` cookies, duplicate cookie & hostile sibling `Domain=` rejection; `N-H2` exact `Origin` + single-use CSRF, two-tab isolation, Back/switch/expired binding, callback URL cleanup | `PASS_AUTOMATED` | `apps/atum-id/test/conformance/browser-and-redirects.test.ts`, `apps/atum-id/test/browser/consent.test.ts` (Chrome 159), Moon `handlers-and-headers.test.ts` & `atum-id-login.spec.ts` (`9/9`). |
| Redirects & Callback (`N-O1`) | `N-O1` redirect fuzzing, prefetch/embed refusal, atomic state spending (`C1..C13`), RFC 9207 `iss` on success & error, zero session on failure | `PASS_AUTOMATED` | `apps/atum-id/test/conformance/browser-and-redirects.test.ts`, Moon `frozen-vectors.test.ts` (`29` `rp_callback` vectors), SDK `frozen-vectors.test.ts`. |

### 3.4 Vietnam Privacy & PDPL (`V1–V5`, Law 91/2025/QH15 & Decree 356/2025/NĐ-CP)

| ID | Requirement | Status | Owner Gate | Evidence & Open Legal Items |
|---|---|---|---|---|
| `V1` | Unbundled, unticked consent choices, VI/EN toggle, refusal → `access_denied`, version-bump re-consent, withdrawal & reconnect | `PASS_AUTOMATED` | — | `apps/atum-id/src/copy/consent.ts` (`defaultChecked: false` on both checkboxes), `apps/atum-id/test/browser/consent.test.ts`, `authorization.test.ts`, `P2-5`, `P2-8`. |
| `V2` | Immutable SQL consent receipt & withdrawal records (account, transaction, purpose, locale, version, SHA-256 copy digest, server timestamp) | `PASS_AUTOMATED` | — | `supabase/migrations/0682_atum_id_provider.sql`, `supabase/tests/0682_atum_id_provider.test.sql`, `apps/atum-id/src/copy/version.ts` (`computeCopyDigest`). |
| `V3` | Counsel-approved rendered VI/EN text, legal entities, controller/processor roles, data-sharing terms & published URL hashes | `PENDING_OWNER_GATE` (`PASS_AUTOMATED` digest infra) | `O3` | `apps/atum-id/src/copy/version.ts` retains explicit `COUNSEL_PLACEHOLDER` constants (`counselApproved: false`) reconciling Anka Ventures Vietnam Co., Ltd. (`0110665173`), CÔNG TY TNHH CÔNG NGHỆ MOON AI (`0111687437`), and historical Anka Investment Holdings policy. |
| `V4` | Per-principal data export, cross-principal denial, disconnect/deletion lifecycle, retention & backup erasure SOP | `PENDING_OWNER_GATE` (`PASS_AUTOMATED` P2-8/P2-9) | `O3` / `O2` | Disconnect, accepted deletion request with `membership_suspended`, `app_retains` protocol semantics, and Google-less recovery proven in `P2-8`/`P2-9`. Scheduled purge jobs (`RES-03`), export audit fixtures, and backup retention SOP pending `O2`/`O3`. |
| `V5` | Subprocessor inventory, jurisdictions, cross-border transfer assessment/filing, and deduplicated distinct-person volume tracking | `PENDING_OWNER_GATE` | `O3` | Counsel assessment required prior to R2→R3; distinct humans must be counted separately from per-app `ps_…` pseudonyms. |

### 3.5 Phase 2 Cross-Repository Seam Proof (`P2-1..P2-16`)

Executed on 2026-12-31 with unchanged platform runtime sources at `e7849ce7cc5558d358913f8d0fcc7d020ec55e0f`, staged harness tree `b9900998ba53b3e316edf911bba04bdecf14de59` and merged Moon `main` `cc650d3bc8fcd1a5dff4bfdb27866efe590c584d` (`Node v24.21.0`, `PostgreSQL 17.11`, `616` Platform migrations, `9` Moon migrations, `53.96s`, artifact [`evidence/atum-id/seam-proof.json`](../../evidence/atum-id/seam-proof.json)):

The local run used the real OP, 0682, 313 and Moon TypeScript modules. It used recording Fake MAS, SQL-backed Shell route adapters, synthetic Auth sessions, in-process browser requests, an in-process delivery pump and a stub for migration 176's external launch check. Migration 0013 omitted pg_net and pg_cron. P2-10 drops acknowledgements or interrupts calls at reservation, Auth, atomic profile/attach, claim creation and pending state, completion, delivery and activation. It retries against durable state. It does not kill a process or run the scheduled reconciler. P2-11 checks ten tables after commit and an onboarding lease poll, then runs the real provisioning RPCs with synthetic MAS data. P2-12/13 check connection refusal, pre-existing sessions and manual lag injection. Full browser, worker, timeout and hosted Auth coverage remains in RES-09.

| Case | Proof Scope | Result | Assertions |
|---|---|---|---:|
| `P2-1` | New Google-style upstream signup → linked Moon session, recovery enrollment, zero upstream leakage | `PASS` | 11 |
| `P2-2` | New Apple-relay upstream signup & `A3` zero-leakage across Moon DB, responses, cookies, logs | `PASS` | 12 |
| `P2-3` | 5x repeat Atum ID login + real signed `atum.app-launch/1` convergence & wrong-issuer refusal | `PASS` | 76 |
| `P2-4` | Reverse convergence (native link first → Atum ID login) + `atum.app-launch/2` bot-panel isolation | `PASS` | 17 |
| `P2-5` | Existing Moon accounts (Google/OTP/phone/Telegram/Zalo) — zero silent link/merge & consent decline | `PASS` | 53 |
| `P2-6` | MAS `prompt=login` account switch, existing-session switch confirmation, conflicting installation & wrong-env refusal | `PASS` | 20 |
| `P2-7` | Legacy `migration-171` shadow identity explicit bridge & unpromoted ID reservation clean resume | `PASS` | 16 |
| `P2-8` | Disconnect & relink same/different user — strictly monotone epochs (`1→2→3→4→5`) & lineage revocation | `PASS` | 29 |
| `P2-9` | Suspension and accepted platform deletion request & Google-less clean-browser recovery | `PASS` | 31 |
| `P2-10` | Interrupted calls, lost acknowledgements, lease recovery and conflict refusal | `PASS` | 57 |
| `P2-11` | Zero-provisioning proof across 10 platform tables + positive-control detector verification | `PASS` | 29 |
| `P2-12` | MAS outage & OP outage — bounded connection failures, standalone & existing local sessions survive | `PASS` | 14 |
| `P2-13` | Moon outage independence, >5m delivery-lag pause & 24h absolute ID session ceiling across refreshes | `PASS` | 18 |
| `P2-14` | 20 creates, native claim and shadow launch fencing, supersession and disconnect during delivery | `PASS` | 59 |
| `P2-15` | Mid-flow client disablement at every boundary (before MAS, consent, `/token`, `/link/complete`, `/link/status`) while recovery stays live | `PASS` | 33 |
| `P2-16` | Lifecycle delivery chaos (invalid Ed25519 signature, stale version, dead-letter replay, duplicates, out-of-order late unlink, higher-epoch relink without prior unlink) | `PASS` | 26 |
| **Total** | **`16/16` scenarios, `0` failed, `0` skipped** | **`PASS`** | **501** |

---

## 4. Pre-Activation Residuals & Known Boundaries

Every P2 item recorded by Fable in PR-P0 and PR-M1 reviews, plus infrastructure/CI/legal boundaries, is tracked explicitly below and in [`evidence/atum-id/manifest.json`](../../evidence/atum-id/manifest.json) (`pre_activation_residuals`):

| ID | Blocking Gate | Source | Residual / Boundary |
|---|---|---|---|
| `RES-01` | `R0→R1` | Fable PR-P0 review | `deploy/atum-id/{compose.yaml,.env.example,cloudflared.yaml.example}` still describe an HTTP listener on `0.0.0.0:3010` with `ATUM_ID_ENABLED` and `ATUM_ID_TRUSTED_PROXY_HEADER`, while `apps/atum-id/src/server.ts` reads `ATUM_ID_CONFIG_FILE`, serves loopback HTTPS with `ATUM_ID_TLS_KEY_FILE`/`ATUM_ID_TLS_CERT_FILE`, ignores forwarded headers, and blocks active clients on the real issuer. The default runtime port is 8443. `ATUM_ID_ENABLED` is ignored. Require PostgreSQL, align the file and DB gates and verify shutdown before deployment. R2 needs reviewed real-issuer activation support. |
| `RES-02` | `R0→R1` | Fable PR-P0 review | Behind one Cloudflare Tunnel, every connection shares a single socket peer IP, turning per-socket request budgets into global buckets. Configure edge Cloudflare WAF per-IP rate limiting + verified client-IP boundary before multi-user cohorts. |
| `RES-03` | `R0→R1` | Master Plan §§2.1, 2.5, V4 | The OP periodically purges its vault. Define and test retention, export, per-principal erasure and backup handling across `atum_id`, including immutable consents, withdrawals, grants and receipts. Install Moon login and orphan cleanup, expired-lease reconciliation and dead-letter alerts. |
| `RES-04` | `R0→R1` | Fable PR-P0 review | `0682_atum_id_provider.sql` fails closed if the host enables `createrole_self_grant`, and non-superuser reapply over itself stops at `0682 unsafe role atum_id_owner` (option-less self-grant row). Confirm host `createrole_self_grant` setting before first hosted apply. |
| `RES-05` | `R0→R1` | Fable PR-M1 review | Moon `migration-313` requires trigger-creation privilege on `auth.sessions`, `auth.refresh_tokens`, and `auth.users`, GoTrue user-agent preservation verification, and a trusted outbox delivery-lag monitor updating `atum_id.configuration.{observed_at, oldest_undelivered_at}` (otherwise all ID grants fail closed). |
| `RES-06` | `R2→R3` | Fable PR-M1 review | `ATUM_ID_LOGIN_ENABLED=false` currently closes all five `/auth/atum/*` handlers including `/auth/atum/recovery`. Decouple standalone recovery redemption from the new-signup kill switch before external users rely on synthetic accounts. |
| `RES-07` | `R2→R3` | Fable PR-M1 review | Moon P2 polish: (a) add supporting index on `auth.users` for `lookup_atum_id_auth` before scale; (b) map expired verified-login window (300s–600s) to expired-restart UX rather than 503 outage; (c) eliminate per-visit 404 probe to `/auth/atum/start` while flag off; (d) use forward-repair SQL once `atum_account_links` rows exist (`rollback-313` refuses by design); (e) assert exact contract refusal reasons in Moon negative vector tests. |
| `RES-08` | `R0→R1` | PR #1479 CI run `52899566701` | `atum-platform` hosted GitHub Actions CI ran 0 steps because Blacksmith org services are paused (`https://app.blacksmith.sh/atum-platform/usage`). Unpause Blacksmith and record a green hosted CI run on the exact release SHA before R0→R1. |
| `RES-09` | `R0→R1` | Master Plan §4 Tier B & Phase 2 | Execute `SIGNUP_PROOF_MODE=atum-id deploy/chat/signup-proof/run.sh` against pinned real MAS and complete an authorized isolated staging soak (P2-1..4, 8–13, 15–16, G2/G6/A2) with real MAS + real Supabase GoTrue/PostgREST. Require full-stack proof for all 16 cases with real Shell endpoints, browser, workers, launch authority, timed outages and provisioning counters. |
| `RES-10` | `R1→R2` | Phase 0 session log | Migration `0682` seeds `moon-web` dark with an unactivatable zero `metadata_sha256`. Supply reviewed production client metadata digest and verify Moon's approved active app version, eligibility row, and configured launch profile before R2. |
| `RES-11` | `R2→R3` | Master Plan §§3.4, 7 (`O3`) | Replace all `COUNSEL_PLACEHOLDER` legal strings in `apps/atum-id/src/copy/version.ts` and Moon `lib/atum/id-copy.ts` after counsel sign-off (`O3`) and record final published URL hashes and Law 91/2025/QH15 + Decree 356/2025/NĐ-CP filings (`V3–V5`). |

### Inherent Architectural Residuals (Awaiting Acceptance at `O6`)
- **Single OP instance:** Restarting `atum-id` causes a brief authorization interruption; existing Moon local sessions and standalone login remain unaffected (`P2-12`).
- **Asynchronous revocation window:** Because Moon relies on signed `atum.app-lifecycle/2` delivery, a missed unlink leaves an existing `atum-id/1` session active until delivery completes or the 24-hour absolute session ceiling expires (mitigated by the 5-minute outbox delivery-lag pause on new grants and commit-time revalidation on platform-mediated actions).
- **Unrelated duplicate identities:** By privacy design, Atum ID never matches accounts by email, phone, or name; users who already have a Moon account and ignore the existing-account option can intentionally create a second account (monitored via the >1% duplicate-account stop guardrail at R3/R4).
