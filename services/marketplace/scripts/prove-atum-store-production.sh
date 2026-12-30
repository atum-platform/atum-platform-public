#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "$0")/../../.." && pwd)"
name="atum-store-production-proof-$$"
port=55465
if [[ "${1:-}" == --local ]]; then
  # Disposable native PG17 proof; never contact or stop an existing cluster.
  [[ "$(postgres --version)" == *" 17."* ]] || { echo 'PostgreSQL 17 is required' >&2; exit 1; }
  port=55465
  data="$(mktemp -d "${TMPDIR:-/tmp}/atum-store-proof.XXXXXX")"
  trap 'pg_ctl -D "$data" -m fast -w stop >/dev/null 2>&1 || true; rm -rf -- "$data"' EXIT
  initdb -D "$data" -U postgres --auth=trust --no-locale --encoding=UTF8 >/dev/null
  pg_ctl -D "$data" -l "$data/server.log" -o "-h 127.0.0.1 -p $port -k $data" -w start >/dev/null
elif [[ $# == 0 ]]; then
docker run --rm -d --name "$name" --tmpfs /var/lib/postgresql/data -e POSTGRES_HOST_AUTH_METHOD=trust -p "127.0.0.1:$port:5432" mirror.gcr.io/library/postgres:17-alpine@sha256:eee6c6e1b0894fa4fe0075eb054af9fd1cf39a35321c2d4110626cfe506411fb >/dev/null
trap 'docker rm -f "$name" >/dev/null 2>&1 || true' EXIT
else
  echo 'usage: prove-atum-store-production.sh [--local]' >&2; exit 1
fi
for n in {1..30}; do pg_isready -h 127.0.0.1 -p "$port" >/dev/null 2>&1 && break; sleep 1; done
export DATABASE_URL="postgres://postgres@127.0.0.1:$port/postgres"
export NODE_ENV=test STORE_CORS=http://localhost ADMIN_CORS=http://localhost VENDOR_CORS=http://localhost AUTH_CORS=http://localhost
export JWT_SECRET=disposable-store-proof-only COOKIE_SECRET=disposable-store-proof-only
export ATUM_PROOF_REPOSITORY_ROOT="$root"
cd "$root/services/marketplace/packages/api"
cli="$(node -p 'require.resolve("@medusajs/cli/cli.js")')"
node "$cli" db:migrate
# Execute the compiled production caller with its real Medusa container.
mkdir -p .medusa/server/src/modules/atum-store/migrations
cp src/modules/atum-store/migrations/*.sql .medusa/server/src/modules/atum-store/migrations/
cd .medusa/server
node "$cli" exec ./src/scripts/prove-atum-store-production.js
