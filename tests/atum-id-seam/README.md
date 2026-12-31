# Atum ID Cross-Repository Seam Proof Harness (Phase 2 — WS-X)

Reproducible cross-repository seam local harness exercising `P2-1` through `P2-16` of the Atum ID Master Plan across real `atum-platform` and `moon2-app` checkouts, using real dual PostgreSQL 17 clusters, the real Atum ID OP (`apps/atum-id/dist/index.js`), real `PostgresAuthority` + `PostgresVault`, the recording `FakeMasServer`, real Ed25519 lifecycle and launch signing, and Moon's real TypeScript handlers (`lib/atum/id/**`, `lib/atum/lifecycle.ts`, `lib/atum/launch.ts`, `lib/atum/launch-v2.ts`).

This is a synthetic integration run. It uses in-process Next requests, a local GoTrue-compatible session fixture with synthetic access tokens, a minimal Supabase schema, SQL-backed Shell claim and launch adapters, and a local signing and delivery pump. Migration 176's outbound launch check is stubbed, and platform 0013 omits pg_net and pg_cron. The tests load migration 313 and OP authority 0682 unchanged. Real browser, Moon build, hosted GoTrue/PostgREST, Shell routes, live launch checking, production workers and real MAS remain separate acceptance gates.

## Command

```bash
PATH="/opt/homebrew/opt/node@24/bin:$PATH" \
  pnpm test:atum-id-seam -- \
    --moon-repo /absolute/path/to/moon2-app \
    --moon-sha <40-char-moon-head-sha> \
    [--json-out /path/to/redacted-summary.json]
```

## Fail-Closed Provenance & Isolation Guarantees

1. **Exact checkout verification:** Requires a clean Moon root including untracked files. Rebuilds the OP and protocol from clean runtime sources. The report binds the platform source HEAD and the exact staged harness Git tree separately. Fails closed if `--moon-repo` is missing or `git -C <moon-repo> rev-parse HEAD` does not equal `--moon-sha` byte-for-byte. The Moon checkout is accessed strictly read-only.
2. **Frozen contract & fixture parity:** Runs `shasum -a 256 -c PINNED-SHA256` (3/3 OK) in both `spec/atum-id/v1/` and `<moon-repo>/tests/fixtures/atum-id/` and asserts byte-for-byte identity across `README.md`, `contract.json`, `vectors.json`, and `PINNED-SHA256`.
3. **Real dual PostgreSQL 17 clusters:** Discovers host PostgreSQL 17 (`initdb`, `pg_ctl`, `psql`), initializes disposable temp clusters, applies all canonical Platform migrations through `0682_atum_id_provider.sql` and Moon migrations `163`, `167`, `168`, `170`, `171`, `176`, `218`, `240`, and `313`, and unconditionally stops and deletes both temporary clusters in `finally` blocks.
4. **Real cryptographic boundaries:** Exchanges real ES256 ID tokens, opaque bearer tokens, RFC 7523 ES256 `private_key_jwt` assertions, SHA-256 `atum_request_digest` values, and Ed25519 signed `atum.app-lifecycle/2`, `atum.app-launch/1`, and `atum.app-launch/2` envelopes. OP, MAS and Shell adapters use loopback TLS. Lifecycle delivery uses in-process requests.
5. **Redacted reporting:** Emits zero raw tokens, cookies, secrets, or PII in stdout or `--json-out`. Fails closed if any of `P2-1..P2-16` is missing, skipped, or executes zero assertions.

## Scenarios (`P2-1..P2-16`)

| Case | Proof Scope |
|---|---|
| `P2-1` | New Google-style upstream signup → linked Moon session, recovery enrollment, zero upstream leakage |
| `P2-2` | New Apple-relay upstream signup & A3 zero-leakage across Moon DB, responses, cookies, and logs |
| `P2-3` | 5x repeat Atum ID login + real signed `atum.app-launch/1` convergence & wrong-issuer refusal |
| `P2-4` | Reverse convergence (native link first → Atum ID login) + `atum.app-launch/2` bot-panel isolation |
| `P2-5` | Existing Moon accounts (Google/OTP/phone/Telegram/Zalo) — zero silent link/merge & consent decline |
| `P2-6` | MAS `prompt=login` account switch, existing-session switch confirmation, conflicting installation & wrong-env refusal |
| `P2-7` | Legacy `migration-171` shadow identity explicit bridge & unpromoted ID reservation clean resume |
| `P2-8` | Disconnect & relink same/different user — strictly monotone epochs (`1→2→3→4→5`) & lineage revocation |
| `P2-9` | Platform suspension and accepted deletion request with synthetic reauthentication & Google-less clean-browser recovery |
| `P2-10` | Reservation, Auth, atomic profile/attach, claim, completion, delivery and activation interruption or lost acknowledgement, conflict refusal |
| `P2-11` | Zero-provisioning proof across 10 platform tables + positive-control detector verification |
| `P2-12` | MAS outage & OP outage — bounded fail-closed connection failures, standalone & existing local sessions survive |
| `P2-13` | Moon outage independence, >5m delivery-lag pause & 24h absolute ID session ceiling across refreshes |
| `P2-14` | 20 concurrent creates, native claim and shadow launch fencing, supersession and disconnect during delivery |
| `P2-15` | Mid-flow client disablement at every boundary (before MAS, consent, `/token`, `/link/complete`, `/link/status`) while recovery stays live |
| `P2-16` | Lifecycle delivery chaos (invalid Ed25519 signature, stale version, dead-letter replay, duplicates, out-of-order late unlink, higher-epoch relink without prior unlink) |
