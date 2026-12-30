#!/usr/bin/env bash
set -euo pipefail
root=$(git -C "$(dirname "$0")" rev-parse --show-toplevel)
pg_bin=${PG_BIN:-/opt/homebrew/opt/postgresql@17/bin}
work=$(mktemp -d /tmp/company-publication-pg.XXXXXX)
trap '"$pg_bin/pg_ctl" -D "$work/data" -m immediate stop >/dev/null 2>&1 || true; rm -rf "$work"' EXIT
if "$pg_bin/pg_isready" -h 127.0.0.1 -p 55674 >/dev/null 2>&1; then echo 'refusing occupied port'; exit 2; fi
"$pg_bin/initdb" -D "$work/data" -U postgres -A trust --no-locale -E UTF8 >/dev/null
"$pg_bin/pg_ctl" -D "$work/data" -l "$work/server.log" -o "-h 127.0.0.1 -p 55674 -k $work" -w start >/dev/null
cd "$root"
ATUM_STORE_TEST_DSN=postgres://postgres@127.0.0.1:55674/postgres bun services/marketplace/tests/company-publication.integration.ts
