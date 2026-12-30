#!/usr/bin/env bash
# Disposable real PostgreSQL C1 proof. Requires Node24, pnpm dependencies and a
# cached postgres:17-alpine image; never touches an existing database/volume.
set -euo pipefail
cd "$(dirname "$0")/../.."
if [[ "$(node -p 'process.versions.node.split(".")[0]')" != 24 ]]; then
  echo 'Company C1 proof requires Node 24' >&2
  exit 1
fi
docker image inspect postgres:17-alpine >/dev/null
company_container="atum-company-c1-$(uuidgen | tr '[:upper:]' '[:lower:]')"
cleanup() { docker rm -f "$company_container" >/dev/null 2>&1 || true; }
trap cleanup EXIT
docker run --detach --rm --name "$company_container" \
  --tmpfs /var/lib/postgresql/data:rw,noexec,nosuid,size=128m \
  -p 127.0.0.1::5432 -e POSTGRES_PASSWORD=disposable-company-proof \
  postgres:17-alpine >/dev/null
company_ready=false
for _ in {1..30}; do
  if docker exec "$company_container" pg_isready -U postgres >/dev/null 2>&1; then
    company_ready=true
    break
  fi
  sleep 1
done
if [[ "$company_ready" != true ]]; then echo 'Company proof database did not start' >&2; exit 1; fi
docker exec -i "$company_container" psql -U postgres -v ON_ERROR_STOP=1 >/dev/null <<'SQL'
create role anon;
create role authenticated;
create role service_role bypassrls;
create schema atum;
create schema atum_private;
grant usage on schema atum to service_role;
SQL
for company_migration in supabase/migrations/0132_matrix_domain_authority.sql supabase/migrations/0166_company_workspace_authority.sql; do
  docker exec -i "$company_container" psql -U postgres -v ON_ERROR_STOP=1 < "$company_migration" >/dev/null
done
company_port=$(docker port "$company_container" 5432/tcp | sed -n 's/^127\.0\.0\.1://p')
export ATUM_COMPANY_PROOF_DATABASE_URL="postgresql://postgres:disposable-company-proof@127.0.0.1:${company_port}/postgres"
node --experimental-strip-types scripts/matrix-authority/company-workspace-seam.mjs
