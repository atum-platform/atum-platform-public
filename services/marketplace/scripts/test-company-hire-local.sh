#!/usr/bin/env bash
# Disposable real-ledger PG17 seam; no cloud, Docker, or production connection.
set -euo pipefail
root="$(cd "$(dirname "$0")/../../.." && pwd)"
port="${COMPANY_HIRE_TEST_PORT:-55483}"
data="$(mktemp -d "${TMPDIR:-/tmp}/company-hire-L3.XXXXXX")"
trap 'pg_ctl -D "$data" -m fast -w stop >/dev/null 2>&1 || true; rm -rf -- "$data"' EXIT
initdb -D "$data" -U postgres --auth=trust --no-locale --encoding=UTF8 >/dev/null
pg_ctl -D "$data" -l "$data/server.log" -o "-h 127.0.0.1 -p $port -k $data" -w start >/dev/null
psql -Xq -h 127.0.0.1 -p "$port" -U postgres -v ON_ERROR_STOP=1 <<'SQL'
create extension pgcrypto; create role service_role nologin; create role authenticated nologin;
create schema atum; create table atum.principals(id uuid primary key,kind text not null,state text not null);
SQL
psql -Xq -h 127.0.0.1 -p "$port" -U postgres -v ON_ERROR_STOP=1 -1 -f "$root/supabase/migrations/0142_proton_ledger_core.sql" >/dev/null
psql -Xq -h 127.0.0.1 -p "$port" -U postgres -v ON_ERROR_STOP=1 -f "$root/supabase/migrations/0143_proton_ledger.sql" >/dev/null
cd "$root"
export ATUM_STORE_TEST_DSN="postgres://postgres@127.0.0.1:$port/postgres?sslmode=disable"
node node_modules/vitest/vitest.mjs run --globals --config services/marketplace/vitest.company-hire.config.mts
