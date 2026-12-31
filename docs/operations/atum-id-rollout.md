# Atum ID — Staged Rollout, Guardrails & Rollback Runbook

- **Date:** 2026-12-31 (Asia/Ho_Chi_Minh)
- **Audit dossier:** [`docs/operations/atum-id-verification-and-security-audit.md`](atum-id-verification-and-security-audit.md)
- **Host & MAS ops reference:** [`docs/operations/atum-id.md`](atum-id.md)
- **Evidence manifest:** [`evidence/atum-id/manifest.json`](../../evidence/atum-id/manifest.json)

> **Operational invariant:** Keep Atum ID dark (`status = 'dark'`, `ATUM_ID_LOGIN_ENABLED=false`, Cloudflare Tunnel profile stopped) until the prerequisites for the corresponding transition in §2 and §5 are signed off. A percentage-hidden UI button is **never** access control; OP cohort admission and server-side route checks are authoritative.

---

## 1. Pre-Activation Remediation Checklist (Before `R0 → R1`)

R0 requires RES-01 through RES-05, RES-08 and RES-09. Later requirements are marked below. The kit defaults to disabled. Production activation requires explicit opt-in, matching PostgreSQL authority state and the operator sign-offs below.

- [ ] **`RES-01` — Reconcile `deploy/atum-id` runtime contract:** **Code & kit reconciled (`PA-1`):** `deploy/atum-id/{compose.yaml,.env.example,cloudflared.yaml.example,README.md}`, `apps/atum-id/Dockerfile`, and `apps/atum-id/src/{server,config,healthcheck,index}.ts` now align on container HTTPS `8443` (`127.0.0.1:21895:8443`), `node dist/healthcheck.js` with pinned origin CA, `cloudflared` `https://atum-id:8443` with `noTLSVerify: false`, `0700`/`0600` mounted `config`/`keys`/`secrets`/`tls` paths, fail-closed `ATUM_ID_ENABLED` kill switch (`ATUM_ID_ENABLED=false` overrides `config.enabled: true`, `/healthz` returns `200 {"ok":true,"enabled":false}`, active routes return `503`), startup `atum_id_client_states()` status + `metadata_sha256` parity guard, and production issuer active-client guard requiring both `ATUM_ID_ALLOW_PRODUCTION_ISSUER=true` and `PostgresAuthority`. **Remaining operator work before closing:** provision host `$ATUM_ID_RUNTIME` files, generate origin TLS CA/keypair, and verify live host `docker compose up -d --wait` in dark mode.
- [ ] **`RES-02` — Configure edge per-IP rate limiting:** **Origin opt-in implemented (`PA-1`):** fail-closed `trustedProxy` (`ATUM_ID_TRUSTED_PROXY_ENABLED=false` by default; extracts `CF-Connecting-IP` only from allowlisted `trustedPeerIps` with a single valid IPv4/IPv6 literal, otherwise falls back to `socket.remoteAddress`) is implemented and tested, and Cloudflare WAF per-IP (`ip.src`) rules for `/authorize`, `/token`, `/link/complete`, and `/link/status` are documented in `deploy/atum-id/README.md` and `docs/operations/atum-id.md`. **Remaining operator work before closing:** deploy the Cloudflare WAF per-IP rate-limiting rules on `id.atumplatform.com` and verify with live edge tests before enabling `--profile connector`.
- [ ] **`RES-03` — Install retention purge & Moon reconciler jobs:** **Platform purge timer & CLI implemented (`PA-1`):** `PostgresVault` periodic non-overlapping `.unref()` purge loop with clean `stop()` teardown and one-shot `apps/atum-id/src/purge.ts` (`pnpm --filter @atum/atum-id purge` / `node dist/purge.js [--config <path>] [--dry-run]`) are implemented and verified against PG17 with redacted JSON output. **Remaining operator work before closing:** schedule host cron execution, document and test export/retention/per-principal erasure and backup handling for `atum_id` consents, withdrawals, grants, and receipts, and install Moon's expired-lease / lost-ack reconciler and lifecycle dead-letter alerting.
- [ ] **`RES-04` — Verify PostgreSQL host settings before `0682`:** Avoid non-superuser reapply over 0682 because the option-less membership row triggers the unsafe-role guard. On the target production database, confirm `SHOW createrole_self_grant;` is compatible with `0682_atum_id_provider.sql`'s role guard, take a verified pre-migration snapshot, and provision `atum_id_login` password out-of-band (`0600`).
- [ ] **`RES-05` — Verify Moon `auth.*` trigger privileges & install delivery-lag monitor:** Confirm the Moon migration role can create triggers on `auth.sessions`, `auth.refresh_tokens`, and `auth.users`, verify GoTrue preserves `user_agent` on initial insert, and deploy the trusted outbox delivery-lag monitor updating `atum_id.configuration.{observed_at, oldest_undelivered_at}` (note: missing or >5-minute stale observations refuse all ID grants by design).
- [ ] **`RES-06` — Decouple recovery route from new-signup kill switch (required before `R2 → R3`):** Implement and drill a signup-only stop. Preserve returning login and the entire recovery sequence including bootstrap, status, redemption, confirmation and finish. The current global flag closes all five routes.
- [ ] **`RES-07` — Moon P2 pre-scale polish (required before `R2 → R3`):** Add supporting index on `auth.users` for `lookup_atum_id_auth`, map expired verified-login (300s–600s) to expired-restart UX, assert exact negative vector refusal reasons, use forward repair over existing links, and silence flag-off 404 probes on `/login` & `/profile`.
- [ ] **`RES-08` — Green hosted CI across all 3 repos:** Unpause Blacksmith for the `atum-platform` org (`https://app.blacksmith.sh/atum-platform/usage`) and archive green hosted CI runs on exact release SHAs for `atum-platform`, `moon2-app`, and `expert-app-sdk`.
- [ ] **`RES-09` — Tier B pinned real-MAS proof & isolated staging soak:**
  ```bash
  # Tier B pinned real-MAS proof
  SIGNUP_PROOF_MODE=atum-id deploy/chat/signup-proof/run.sh
  ```
  Run `P2-1..4`, `P2-8..13`, `P2-15..16`, plus witnessed `G2`, `G6`, and `A2` against an authorized isolated staging stack with real MAS and real Supabase Auth/PostgREST. Require a separate all-16 integration run with real Shell routes, signing and delivery workers, browser, Moon build, live launch authority, provisioning counters, timed outages and actual worker restarts. Local P2 results alone leave this gate open.
- [ ] **`RES-10` — Reviewed production `moon-web` metadata digest & eligibility (required before `R1 → R2`):** **Digest CLI implemented (`PA-1`):** `node deploy/atum-id/generate-keys.mjs metadata-digest --file <client-json>|--stdin` computes and validates the frozen `atum.id/1` canonical SHA-256 `client_metadata_digest` (verified byte-for-byte against `spec/atum-id/v1/vectors.json` `D-CM-1`). **Remaining operator work before closing:** compute and review the real production `moon-web` registration digest, replace the zero `metadata_sha256` placeholder seeded by `0682`, and verify Moon's approved active version, non-cohort-gated app eligibility row, and configured launch profile.
- [ ] **`RES-11` — Counsel sign-off `O3` & replace `COUNSEL_PLACEHOLDER`s (required before `R2 → R3`):** Replace all `COUNSEL_PLACEHOLDER` strings in `apps/atum-id/src/copy/version.ts` and Moon `lib/atum/id-copy.ts`, bump copy version, and verify published VI/EN notice URL hashes.
- [ ] **Manifest & contract verification check:**
  ```bash
  PATH="/opt/homebrew/opt/node@24/bin:$PATH" node evidence/atum-id/verify-manifest.mjs
  PATH="/opt/homebrew/opt/node@24/bin:$PATH" node spec/atum-id/v1/verify.mjs
  PATH="/opt/homebrew/opt/node@24/bin:$PATH" pnpm verify:lineage && pnpm verify:i1a-assembly
  ```

---

## 2. Staged Rollout Gates (`R0 → R5`)

Every stage advances **only** after its entry prerequisites, verification commands, and exit checks are recorded in a dated session log.

| Gate | Target Exposure | Mandatory Entry Prerequisites | Execution & Verification Steps | Exit Criteria to Advance |
|---|---|---|---|---|
| **`R0`** | Pre-flight (zero prod changes) | `RES-01..05`, `RES-08`, `RES-09`, `O1`, `O2`, `O6` (migration authorization) | 1. Archive exact merged SHAs, green CI links, Tier A/B, PG17, seam (`evidence/atum-id/seam-proof.json`), and isolated staging artifacts.<br>2. Verify DB backups & tested restore for Platform, MAS, and Moon.<br>3. Verify tested Google-less recovery and 4-level rollback drills in staging. | All artifacts attached and signed off by `O1`, `O2`, `O6`. |
| **`R1` (Dark)** | Production deployed **dark** (0 users) | `R0` complete | 1. Apply `0682_atum_id_provider.sql` (Platform) and `migration-313-atum-id-login.sql` (Moon) with `moon-web` `status='dark'` and `ATUM_ID_LOGIN_ENABLED=false`.<br>2. Register static MAS client `01MGATVM7D4N2P9Q6R8S3V5W7X` (`deploy/chat/aws/ops.sh --apply atum-id-client`).<br>3. Generate ES256 JWKS (`node deploy/atum-id/generate-keys.mjs init --dir /srv/atum-media/atum-services/atum-id/keys`).<br>4. Set `ATUM_ID_ENABLED=false` and configure PostgreSQL. Use `clients: []` while the only DB row is dark with the zero digest. Start `atum-id` dark (`docker compose up -d --wait`) and verify loopback `/healthz`, `/.well-known/openid-configuration`, `/jwks`, clock sync, and `404` on all forbidden endpoints.<br>5. Verify existing MAS clients (Mac, iOS, browser, Drive, admin) and existing Moon sign-in are unaffected. | Zero public traffic reaching OP; discovery/JWKS match frozen `atum.id/1`; dark client returns indistinguishable refusal; delivery-lag monitor reporting healthy lag (<5m). |
| **`R2` (Internal Allowlist)** | Founder / internal allowlisted principals only | `R1` clean + `RES-02`, `RES-10`, `O5` | 1. Require reviewed, tested real-issuer activation support, aligned private client file and DB state and a tested independent recovery path for anyone relying on this method. Enable Cloudflare Tunnel (`docker compose --profile connector up -d --wait`).<br>2. Update `moon-web` registration to `status='cohort'` with reviewed `metadata_sha256` and allowlist only internal test principals.<br>3. Enable server-side restricted Moon entry for internal cohort.<br>4. Execute and witness genuine login (Google + Apple Hide My Email), 5x repeat, `app-launch/1` convergence, disconnect/relink, Google-less recovery in a clean browser, Android/iOS WebView handoff (`G6`), and `G1`/`G2`/`A1`/`A2`/`A3` checks. | Every active upstream method verified on real accounts; zero unresolved P0/P1/P2 blockers; `O3`, `O4`, `RES-06`, `RES-07`, `RES-11` closed before leaving `R2`. |
| **`R3` (10% Sticky Cohort)** | 10% of eligible new account-step visitors (≥7 days) | `R2` clean + `O3`, `O4`, `O6` (exposure decision) + `RES-06`, `RES-07`, `RES-11` | 1. Enable sticky server-side 10% assignment checked on both `/auth/atum/start` and `/auth/atum/callback` (OP cohort remains authoritative).<br>2. Keep all existing Moon login methods (Google, email/OTP, phone, Telegram, Zalo) visible and unchanged.<br>3. Monitor §3 guardrails daily for at least 7 days. | ≥7 full days at 10% with zero guardrail breaches, zero unexpected platform provisioning (`P2-11` counters = 0), and healthy delivery lag (<5m). |
| **`R4` (50% → 100%)** | 50% (with approval), then 100% additive option | `R3` clean + owner approval for 50% + passing §3 A/B decision rule for 100% | 1. Advance to 50% with owner sign-off and continue pre-registered A/B measurement until ≥14 days and ≥300 exposed account-step sessions per arm.<br>2. Advance to 100% additive button only after the §3 decision rule passes.<br>3. Maintain tested rollback and recovery paths continuously. | Pre-registered A/B rule PASS with adequate statistical precision and zero open safety or privacy incidents. |
| **`R5` (PoR Default Change)** | Update Plan of Record new-user default | `R4` complete + `O7` | 1. Present complete R3/R4 cohort report, duplicate-account rate, recovery enrollment rate, and incident summary to owner.<br>2. Update `docs/PLAN-OF-RECORD.md` only after explicit `O7` sign-off.<br>3. Report remaining unenabled external apps separately (never extrapolate Moon results to unenabled RPs). | Signed `O7` decision recorded in `docs/PLAN-OF-RECORD.md`. |

---

## 3. Pre-Registered A/B Decision Rule & Automatic Stop Guardrails

Before entering `R3`, pre-register the exact denominator, session deduplication key, bot/internal exclusions, and analysis date in the experiment log:

- **Comparison:** Control **A** (existing Moon account-step flow) vs Treatment **B** (existing flow + additive `"Tiếp tục với Atum"` button), evaluated from sticky server-side assignment at the account step through completed onboarding.
- **Minimum sample & duration:** **≥14 calendar days** AND **≥300 exposed account-step sessions per arm** (A and B).
- **Primary decision criterion:** One-sided **90% lower confidence bound (LCB)** for `(CompletionRate_B − CompletionRate_A)` must be **strictly greater than −3 percentage points (`> -3.0 pp`)**. Insufficient precision leaves the gate **OPEN** (never round up or declare parity on an underpowered sample).

### Automatic Pause Guardrails (Pause Expansion & Investigate)

| Metric | Threshold | Action |
|---|---|---|
| Duplicate-account reports | **> 1.0%** of Treatment B signups | Pause rollout; audit existing-vs-new choice UX and phone/bridge funnel. |
| Atum-path errors | **> 2.0%** of `/auth/atum/start` attempts | Pause rollout; inspect OP/MAS/Moon logs and delivery lag. |
| Added median latency to first reading | **> +10 seconds** vs Control A | Pause rollout; profile upstream MAS / completion / lifecycle latency. |
| Standalone recovery-code enrollment | **< 40%** at 7 days post-signup | Pause rollout (note: aggregate recovery % never proves individual recoverability; every synthetic user must still complete saved-code confirmation before durable session release). |
| Unexpected Atum platform provisioning | **> 0** agent/executor/cloud/allowance/onboarding rows created by Atum ID | Pause rollout immediately; investigate trigger or background worker regression (`P2-11`). |
| Lifecycle revocation lag | **> 5 minutes** undelivered outbox lag | Automatic fail-closed pause on new ID grants; page operator to restore outbox delivery. |
| Any P0 or P1 defect | **≥ 1** open P0/P1 | Pause rollout immediately. |

### Immediate Emergency Stop (Zero Tolerance — Trigger Rollback Regardless of Aggregate Rates)
- Any confirmed account takeover, silent account merge, or wrong-account session release.
- Any secret, bearer token, private key, or upstream PII/relay leakage into logs, client bundles, or relying-party tables.
- Any cross-client pairwise subject collision or native initiation/confirm bypass.

---

## 4. 4-Level Rollback Playbook & Forward-Repair Policy

Execute rollback at the narrowest level that contains the incident. Never disrupt Atum chat, Matrix clients, or existing standalone Moon logins unless explicitly authorized at Level 4.

### Level 1 — Stop New Moon Signups

- Before admitting dependent users, drill the independent signup control required by RES-06. Block direct signup starts, callbacks and pending creation while preserving returning login. Verify existing linked launch, standalone login and complete clean-browser recovery through session issuance.
- The current `ATUM_ID_LOGIN_ENABLED=false` is a full shutdown. It disables all five handlers, including recovery. Use it only after proving alternative access for affected users or as part of emergency containment. Verify the disabled GET start returns 404 and other login methods still work.

### Level 2 — Disable Downstream Client on Atum ID & Revoke Lineage
- **Action:** Set `moon-web` client status to `disabled` in the `atum_id` authority DB and align the private runtime configuration before restart (fences all unspent grants, authorization codes, and `/link/complete` retries immediately).
- **Compromise response (if credentials or sessions are suspected compromised):**
  1. Explicitly revoke affected local `atum-id/1` session lineage in Moon (preserving standalone and `atum-recovery/1` sessions).
  2. Rotate ES256 OP signing key (`node deploy/atum-id/generate-keys.mjs rotate --dir "$ATUM_ID_RUNTIME/keys"` and immediate `retire --dir "$ATUM_ID_RUNTIME/keys" --kid "$COMPROMISED_KID"`). Update private runtime configuration, restart and remove compromised keys from pinned RP trust stores immediately (see [`docs/operations/atum-id.md`](atum-id.md) §6).
- **Verification:** Confirm Atum ID refuses `/authorize`, `/token`, and `/link/complete` for `moon-web` with `invalid_client`, while unrelated clients and Moon standalone recovery stay operational.

### Level 3 — Stop Isolated OP Service / Cloudflare Tunnel
- **Action:**
  ```bash
  docker compose -f deploy/atum-id/compose.yaml --profile connector down
  ```
- **Effect:** Halts `id.atumplatform.com` ingress and OP container completely. `atum-chat`, `atum-shell`, signed `atum.app-lifecycle/2` outbox delivery, and Moon standalone login must remain available. Keep reconciliation running, retain ambiguous claims until authenticated status returns, and check independent recovery.
- **Verification:** Confirm `atum-chat` and `atum-shell` healthchecks remain green and lifecycle delivery continues draining.

### Level 4 — Remove Upstream MAS Client & Revoke MAS Grants
- **Important:** MAS's `config_sync` uses `prune=false`; removing a client from `config.yaml` alone leaves its `oauth2_clients` row and grants active. Verify backups of configuration and templates, restore any changed templates from the matching reviewed backup, then use the host operation appropriate to subsequent changes.
  ```bash
  # Option A: Restore the exact pre-apply backup
  deploy/chat/aws/ops.sh atum-id-client-restore config.yaml.<UTC>.before-atum-id-client

  # Option B: Surgically prune ONLY ATUM_ID_CLIENT_ID (safe if other clients changed later)
  deploy/chat/aws/ops.sh --apply atum-id-client-disable
  ```
- **Verification:** Confirm `ATUM_ID_CLIENT_PRUNED 1` and `PUBLIC_OK`, verify zero remaining grants for `01MGATVM7D4N2P9Q6R8S3V5W7X`, and verify Mac, iOS, browser, Drive, and admin MAS clients still work.
- **Note:** Global MAS signup closure (`signup_mode.py`) is a separate, owner-authorized emergency action with platform-wide impact.

### Forward-Repair Database Policy (No Destructive Rollbacks Over Durable Links)
- **Never** run `supabase/rollbacks/0682_atum_id_provider.down.sql` or Moon `database/rollback-313-atum-id-login.sql` on a database containing durable consent receipts, reservations, protected claims, `atum_account_links`, recovery codes, or tagged sessions. Both down migrations **refuse by design** over durable facts.
- Once real users or links exist, retain the applied schema, lineage guards, lifecycle delivery, and recovery tables, disable entry via Levels 1–4, and ship an audited forward-repair migration.

---

## 5. Owner-Gate Sign-Off Matrix (`O1–O7`)

All seven gates are currently **`OPEN`**. Record named owner, date, disposition, and artifact links below before advancing past the corresponding rollout gate.

| Gate | Status | Blocks | Owner Role | Concrete Prerequisites & Required Evidence | Sign-Off (Name / Date / Artifact) |
|---|---|---|---|---|---|
| **`O1`** | `OPEN` | `R0 → R1` | Infrastructure & Platform Operator | `RES-01`, `RES-02`: Capacity, DNS, TLS certs, dedicated `id.atumplatform.com` Cloudflare Tunnel, reconciled `deploy/atum-id` kit, edge WAF per-IP rate limits, and redacted access log proof. | _Pending_ |
| **`O2`** | `OPEN` | `R0 → R1` | Database & Secrets Operator | `RES-03`, `RES-04`, `RES-05`: `atum_id_login`→`atum_id_provider` `verify-full` TLS credentials, `createrole_self_grant` check, Moon `auth.*` trigger permissions & delivery-lag monitor, ES256 key rotation drill, backups/tested restore, and scheduled retention/orphan cleanup. | _Pending_ |
| **`O3`** | `OPEN` | `R2 → R3` | Legal & Privacy Counsel | `RES-11`: Written approval of legal entities & controller/processor roles (Anka Ventures Vietnam Co., Ltd. `0110665173` vs CÔNG TY TNHH CÔNG NGHỆ MOON AI `0111687437`), zero `COUNSEL_PLACEHOLDER`s in published VI/EN notices + verified hashes (`V3`), export/retention/backup erasure SOP (`V4`), and Law 91/2025/QH15 + Decree 356/2025/NĐ-CP subprocessor/transfer assessments & distinct-person thresholds (`V5`). | _Pending_ |
| **`O4`** | `OPEN` | `R2 → R3` | Google & Apple Account Operators | `RES-09`: Dated before/after Google Cloud (`G1`) & Apple Developer (`A1`) inventories proving zero incremental clients/callbacks/domains; written Google Auth Platform verification/CASA disposition (`G5`); witnessed real-browser Google (`G2`), Apple Hide My Email (`A2`), Android/iOS WebView handoff (`G6`), and Apple revocation reconciliation (`A3`) and separate revocation and deletion evidence (`A5`). | _Pending_ |
| **`O5`** | `OPEN` | `R1 → R2` | Product & Platform Owner | `RES-10`: Approved MAS `signup_mode` provider admission, reviewed production `moon-web` `metadata_sha256` digest, verified active Moon app version, non-cohort-gated eligibility row, and confirmed Moon v1/v2 launch configuration. | _Pending_ |
| **`O6`** | `OPEN` | `R0 → R1` & `R2 → R3` | Product & Platform Owner | `RES-06`, `RES-08`, `RES-09`, `O1`, `O2`, `O5`: Green hosted CI on exact release SHAs + Tier B real-MAS proof + isolated staging soak; explicit authorization for production migrations & exposure steps; written acceptance of 24h ID session ceiling, 5m outbox lag pause, verified MAS cookie isolation, and Google-less recovery surviving Level 1 shutdown. | _Pending_ |
| **`O7`** | `OPEN` | `R4 → R5` | Product & Platform Owner | `O3`, `O4`, `O6`: Passing pre-registered A/B cohort report (≥14d, ≥300/arm, 90% LCB > −3 pp, zero stop-guardrail triggers) authorizing Plan of Record default change and documenting unenabled external apps separately. | _Pending_ |
