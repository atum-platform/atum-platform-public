#!/usr/bin/env bash
set -euo pipefail
parse_postgres_port() {
  local mapping="$1"
  if [[ "$mapping" =~ ^127\.0\.0\.1:([1-9][0-9]{0,4})$ ]] && (( BASH_REMATCH[1] <= 65535 )); then
    printf '%s\n' "${BASH_REMATCH[1]}"
    return 0
  fi
  return 1
}
root="$(cd "$(dirname "$0")/../../.." && pwd)"
name="atum-store-live-proof-$$"
if [[ "${1:-}" == --local ]]; then
  # Disposable native PG17 proof; never contact or stop an existing cluster.
  [[ "$(postgres --version)" == *" 17."* ]] || { echo 'PostgreSQL 17 is required' >&2; exit 1; }
  port=55464
  data="$(mktemp -d "${TMPDIR:-/tmp}/atum-store-proof.XXXXXX")"
  trap 'pg_ctl -D "$data" -m fast -w stop >/dev/null 2>&1 || true; rm -rf -- "$data"' EXIT
  initdb -D "$data" -U postgres --auth=trust --no-locale --encoding=UTF8 >/dev/null
  pg_ctl -D "$data" -l "$data/server.log" -o "-h 127.0.0.1 -p $port -k $data" -w start >/dev/null
elif [[ $# == 0 ]]; then
docker run --rm -d --name "$name" --tmpfs /var/lib/postgresql/data -e POSTGRES_HOST_AUTH_METHOD=trust -p "127.0.0.1::5432" mirror.gcr.io/library/postgres:17-alpine@sha256:eee6c6e1b0894fa4fe0075eb054af9fd1cf39a35321c2d4110626cfe506411fb >/dev/null
trap 'docker rm -f "$name" >/dev/null 2>&1 || true' EXIT
port_mapping="$(docker port "$name" 5432/tcp)"
if ! port="$(parse_postgres_port "$port_mapping")"; then
  echo "could not resolve the PostgreSQL host port for $name: $port_mapping" >&2
  exit 1
fi
else
  echo 'usage: prove-atum-store-live.sh [--local]' >&2; exit 1
fi
for n in {1..30}; do pg_isready -h 127.0.0.1 -p "$port" >/dev/null 2>&1 && break; sleep 1; done
export DATABASE_URL="postgres://postgres@127.0.0.1:$port/postgres"
export NODE_ENV=test STORE_CORS=http://localhost ADMIN_CORS=http://localhost VENDOR_CORS=http://localhost AUTH_CORS=http://localhost
export JWT_SECRET=disposable-store-proof-only COOKIE_SECRET=disposable-store-proof-only
cd "$root/services/marketplace/packages/api"
# Resolve the actual entrypoint: Medusa's child migrations cannot resolve ../lib
# when argv[1] is a .bin symlink instead of the installed CLI directory.
cli="$(node -p 'require.resolve("@medusajs/cli/cli.js")')"
node "$cli" db:migrate
node "$cli" exec ./src/scripts/prove-atum-store-live.ts
