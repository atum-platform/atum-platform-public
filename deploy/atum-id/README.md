# apps/atum-id Deployment Kit

Isolated Docker Compose + Cloudflare Tunnel deployment kit for Atum ID (`https://id.atumplatform.com/`), following `deploy/shell/` conventions.

**Default state: dark.** The `cloudflared` connector is behind Compose profile `connector`, `ATUM_ID_ENABLED=false` and `ATUM_ID_ALLOW_PRODUCTION_ISSUER=false` in `.env.example`, and `ATUM_ID_TRUSTED_PROXY_ENABLED=false` by default. Never expose public traffic until Phase 0–2 proofs and operator gates (`docs/operations/atum-id.md`, `docs/operations/atum-id-rollout.md`) pass.

## Host Layout

All private runtime directories are `0700` and files are `0600`, owned by the `atum-id` service UID (`1000:1000`, matching container `USER node`):

| What | Where | Mode |
| --- | --- | --- |
| Compose project `atum-id` | `/opt/atum/src/atum-id/compose.yaml` | `0755` / `0644` |
| Private runtime root | `/srv/atum-media/atum-services/atum-id` | `0700` |
| Service environment | `$ATUM_ID_RUNTIME/atum-id.env` | `0600` |
| Runtime static config | `$ATUM_ID_RUNTIME/config/atum-id.json` (`ATUM_ID_CONFIG_FILE`) | `0700` / `0600` |
| Origin TLS material | `$ATUM_ID_RUNTIME/tls/` (`server.key`, `server.crt`, `ca.pem`) | `0700` / `0600` |
| ES256 JWKS key directory | `$ATUM_ID_RUNTIME/keys/` (`jwks.private.json`, `jwks.public.json`) | `0700` / `0600` |
| Host secret files | `$ATUM_ID_RUNTIME/secrets/` (`mas-client-secret`, `cookie-keys.json`, `adapter-encryption-key`, `rds-ca.pem`) | `0700` / `0600` |
| Cloudflare Tunnel files | `$ATUM_ID_RUNTIME/tunnel.json`, `$ATUM_ID_RUNTIME/cloudflared.yaml` | `0600` |
| Loopback HTTPS origin | `127.0.0.1:21895` -> container HTTPS `:8443` (`TLSv1.2+`) | localhost only |
| Container healthcheck | `node dist/healthcheck.js` -> `https://127.0.0.1:8443/healthz` | pinned local CA |

## Key Generation, Rotation & Client Metadata Digest (ES256)

`generate-keys.mjs` uses Node's built-in `node:crypto` only, enforces `0700`/`0600` modes, refuses symlinks, and never prints private key material to stdout or stderr:

```bash
# Initial key generation (fails if keys already exist)
node deploy/atum-id/generate-keys.mjs init --dir /srv/atum-media/atum-services/atum-id/keys

# Zero-downtime rotation (prepends a new active key, keeps previous key during overlap)
node deploy/atum-id/generate-keys.mjs rotate --dir /srv/atum-media/atum-services/atum-id/keys

# Post-overlap cleanup or emergency compromise removal (refuses to delete the last key)
node deploy/atum-id/generate-keys.mjs retire --dir /srv/atum-media/atum-services/atum-id/keys --kid <old-kid>

# Verify permissions, ES256 P-256 curve, and private/public JWKS parity
node deploy/atum-id/generate-keys.mjs verify --dir /srv/atum-media/atum-services/atum-id/keys

# Compute frozen atum.id/1 canonical SHA-256 client_metadata_digest (RES-10)
node deploy/atum-id/generate-keys.mjs metadata-digest --file /path/to/client-metadata.json
# Or via stdin:
node deploy/atum-id/generate-keys.mjs metadata-digest --stdin < /path/to/client-metadata.json
```

## Trusted Proxy & Cloudflare WAF Per-IP Rate-Limit Rules (`RES-02`)

By default `ATUM_ID_TRUSTED_PROXY_ENABLED=false`: `atum-id` strictly ignores `CF-Connecting-IP`, `X-Forwarded-For`, and `Forwarded` and buckets by `socket.remoteAddress`.

To extract verified client IPs behind the dedicated `cloudflared` tunnel without allowing spoofed headers:
1. Pin `ATUM_ID_TRUSTED_PROXY_ENABLED=true`, `ATUM_ID_TRUSTED_PROXY_HEADER=cf-connecting-ip`, and `ATUM_ID_TRUSTED_PROXY_PEER_IPS=<cloudflared-container-ip>` (exact IPv4/IPv6 peer literal on the isolated `atum_id` Docker network). Any request from a non-allowlisted peer or with a missing, duplicate, or non-IP `CF-Connecting-IP` value falls back to `socket.remoteAddress`.
2. Enforce Cloudflare WAF per-IP (`ip.src`) rate-limiting rules at the edge for `id.atumplatform.com` before enabling `--profile connector`:

| Endpoint | Expression (`http.host eq "id.atumplatform.com" and ...`) | Recommended Edge Per-IP Budget | Action |
| --- | --- | --- | --- |
| `/authorize` | `http.request.uri.path eq "/authorize"` | 30 requests / 1 min per `ip.src` | Block (`429`) for 60s |
| `/token` | `http.request.uri.path eq "/token" and http.request.method eq "POST"` | 30 requests / 1 min per `ip.src` | Block (`429`) for 60s |
| `/link/complete` | `http.request.uri.path eq "/link/complete" and http.request.method eq "POST"` | 30 requests / 1 min per `ip.src` | Block (`429`) for 60s |
| `/link/status` | `http.request.uri.path eq "/link/status" and http.request.method eq "POST"` | 60 requests / 1 min per `ip.src` | Block (`429`) for 60s |

## Retention Purge (`RES-03`)

`atum-id` runs a periodic non-overlapping `.unref()` expired-row purge loop (`ATUM_ID_PURGE_INTERVAL_MS`, default `60000` ms) that stops cleanly on `SIGTERM`/`SIGINT`. Operators can also run the one-shot purge CLI via host cron or `docker compose exec`:

```bash
# Dry-run count of expired vault and ingress rows (zero mutations, redacted JSON)
docker compose -f /opt/atum/src/atum-id/compose.yaml exec -T atum-id node dist/purge.js --dry-run

# Live one-shot purge (redacted JSON: { ok, dryRun, deletedVaultRows, deletedIngressRows, executedAt })
docker compose -f /opt/atum/src/atum-id/compose.yaml exec -T atum-id node dist/purge.js
```

## Service Commands (Host, Dark vs Connector)

```bash
cd /opt/atum/src/atum-id
# Dark loopback-only startup (no public Cloudflare tunnel; ATUM_ID_ENABLED=false)
docker compose up -d --wait

# Verify loopback HTTPS healthcheck (returns {"ok":true,"enabled":false} while dark)
curl --cacert "$ATUM_ID_RUNTIME/tls/ca.pem" \
  --connect-to id.atumplatform.com:443:127.0.0.1:21895 \
  https://id.atumplatform.com/healthz

# Enable public routing ONLY after activation approval
docker compose --profile connector up -d --wait

# Emergency service shutdown (leaves chat, shell, and lifecycle delivery unaffected)
docker compose --profile connector down
```

See [docs/operations/atum-id.md](../../docs/operations/atum-id.md) for full host setup, MAS client registration, consent boundary rationale, Google scope guardrails, key rotation, and MAS rollback procedures.
