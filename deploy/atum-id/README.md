# apps/atum-id Deployment Kit

Isolated Docker Compose + Cloudflare Tunnel deployment kit for Atum ID (`https://id.atumplatform.com/`), following `deploy/shell/` conventions.

**Default state: dark.** The `cloudflared` connector is behind Compose profile `connector`, and `ATUM_ID_ENABLED=false` in `.env.example`. Never expose public traffic until Phase 0–2 proofs and operator gates (`docs/operations/atum-id.md`) pass.

## Host Layout

| What | Where | Mode |
| --- | --- | --- |
| Compose project `atum-id` | `/opt/atum/src/atum-id/compose.yaml` | `0755` / `0644` |
| Private runtime root | `/srv/atum-media/atum-services/atum-id` | `0700` |
| Service environment | `$ATUM_ID_RUNTIME/atum-id.env` | `0600` |
| ES256 JWKS key directory | `$ATUM_ID_RUNTIME/keys/` (`jwks.private.json`, `jwks.public.json`) | `0700` / `0600` |
| Host secret files | `$ATUM_ID_RUNTIME/secrets/` (`mas-client-secret`, `cookie-keys.json`, `adapter-encryption-key`, `rds-ca.pem`) | `0700` / `0600` |
| Cloudflare Tunnel files | `$ATUM_ID_RUNTIME/tunnel.json`, `$ATUM_ID_RUNTIME/cloudflared.yaml` | `0600` |
| Loopback origin | `127.0.0.1:21895` -> container `:3010` | localhost only |

## Key Generation & Rotation (ES256)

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
```

## Service Commands (Host, Dark vs Connector)

```bash
cd /opt/atum/src/atum-id
# Dark loopback-only startup (no public Cloudflare tunnel)
docker compose up -d --wait

# Enable public routing ONLY after activation approval
docker compose --profile connector up -d --wait

# Emergency service shutdown (leaves chat, shell, and lifecycle delivery unaffected)
docker compose --profile connector down
```

See [docs/operations/atum-id.md](../../docs/operations/atum-id.md) for full host setup, MAS client registration, consent boundary rationale, Google scope guardrails, key rotation, and MAS rollback procedures.
