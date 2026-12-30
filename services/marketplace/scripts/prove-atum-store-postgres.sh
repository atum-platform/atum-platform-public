#!/usr/bin/env bash
set -euo pipefail
port=55463
name="atum-store-proof-$$"
root="$(cd "$(dirname "$0")/../../.." && pwd)"
if [[ "${1:-}" == --local ]]; then
  # Explicit disposable PG17 lane for a developer with native Postgres and no Docker.
  # No existing cluster is contacted or stopped; all state belongs to this temp directory.
  [[ "$(postgres --version)" == *" 17."* ]] || { echo 'PostgreSQL 17 is required' >&2; exit 1; }
  port=55473
  data="$(mktemp -d "${TMPDIR:-/tmp}/atum-store-proof.XXXXXX")"
  trap 'pg_ctl -D "$data" -m fast -w stop >/dev/null 2>&1 || true; rm -rf -- "$data"' EXIT
  initdb -D "$data" -U postgres --auth=trust --no-locale --encoding=UTF8 >/dev/null
  pg_ctl -D "$data" -l "$data/server.log" -o "-h 127.0.0.1 -p $port -k $data" -w start >/dev/null
elif [[ $# == 0 ]]; then
  docker run --rm -d --name "$name" --tmpfs /var/lib/postgresql/data -e POSTGRES_HOST_AUTH_METHOD=trust -p "127.0.0.1:$port:5432" mirror.gcr.io/library/postgres:17-alpine@sha256:eee6c6e1b0894fa4fe0075eb054af9fd1cf39a35321c2d4110626cfe506411fb >/dev/null
  trap 'docker rm -f "$name" >/dev/null 2>&1 || true' EXIT
else
  echo 'usage: prove-atum-store-postgres.sh [--local]' >&2; exit 1
fi
for n in {1..30}; do pg_isready -h 127.0.0.1 -p "$port" >/dev/null 2>&1 && break; sleep 1; done
psql -X -q -h 127.0.0.1 -p "$port" -U postgres -d postgres -v ON_ERROR_STOP=1 <<'SQL'
create extension pgcrypto; create role service_role nologin; create role authenticated nologin; create schema atum; create table atum.principals (id uuid primary key, kind text not null, state text not null);
insert into atum.principals values ('5ea7a6e0-0000-4000-8000-000000000001','human','active'),('5ea7a6e0-0000-4000-8000-000000000002','human','active');
SQL
# 0142 was authored for Supabase's migration search_path, where format_ulid is
# schema-qualified by the harness. The disposable stock Postgres proof makes
# that one qualification explicit without changing production migration source.
psql -X -q -h 127.0.0.1 -p "$port" -U postgres -d postgres -v ON_ERROR_STOP=1 -1 -f "$root/supabase/migrations/0142_proton_ledger_core.sql" >/dev/null
psql -X -q -h 127.0.0.1 -p "$port" -U postgres -d postgres -v ON_ERROR_STOP=1 -f "$root/supabase/migrations/0143_proton_ledger.sql" >/dev/null
ATUM_STORE_TEST_DSN="postgres://postgres@127.0.0.1:$port/postgres" bun "$root/services/marketplace/packages/api/src/modules/atum-store/__tests__/real-ledger-postgres.integration.ts"
ATUM_STORE_TEST_DSN="postgres://postgres@127.0.0.1:$port/postgres" "$root/services/marketplace/scripts/prove-store-cloud-guard.sh"

ATUM_STORE_TEST_DSN="postgres://postgres@127.0.0.1:$port/postgres" bun "$root/services/marketplace/packages/api/src/modules/atum-store/__tests__/grants-postgres.integration.ts"

# A separate empty database keeps the Hub publisher's zero-effects proof independent
# while exercising the same shipped migration list in the normal hosted CI lane.
psql -X -q -h 127.0.0.1 -p "$port" -U postgres -d postgres -v ON_ERROR_STOP=1 -c 'create database hub_publisher'
ATUM_STORE_HUB_TEST_DSN="postgres://postgres@127.0.0.1:$port/hub_publisher" \
  bash "$root/services/marketplace/scripts/run-atum-store-hub-publisher-proof.sh"
