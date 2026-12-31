#!/usr/bin/env bash
# Focused, socket-only variant of scripts/test-generic-pgtap-native.sh.
set -euo pipefail
cd "$(dirname "$0")/../../../.."
export PATH="${PG_BIN:-/opt/homebrew/opt/postgresql@17/bin}:$PATH" LC_ALL="${LC_ALL:-en_US.UTF-8}"
unset PGSERVICE PGOPTIONS PGPASSWORD PGHOSTADDR
tmp=$(mktemp -d /tmp/atum-personal.XXXXXX)
export PGHOST="$tmp" PGPORT=58439 PGUSER=postgres PGDATABASE=postgres
trap 'pg_ctl -D "$tmp/data" -m immediate stop >/dev/null 2>&1 || true; python3 -c "import shutil,sys; shutil.rmtree(sys.argv[1])" "$tmp"' EXIT
initdb -D "$tmp/data" -U postgres -A trust --no-locale -E UTF8 >"$tmp/init.log"
pg_ctl -D "$tmp/data" -o "-h '' -k $tmp -p $PGPORT -c timezone=UTC -F -c shared_buffers=24MB" -l "$tmp/pg.log" -w start
psql -Xq -v ON_ERROR_STOP=1 -f scripts/cloud-native-bootstrap.sql
for file in supabase/migrations/[0-9][0-9][0-9][0-9]_*.sql; do
  [[ "$file" < supabase/migrations/0684 ]] || break
  if [[ "$file" == */0013_* ]]; then
    sed '/^create extension if not exists pg_net /d; /^create extension if not exists pg_cron;/d' "$file" > "$tmp/0013.sql"
    file="$tmp/0013.sql"
  fi
  printf 'begin;\n\\i %s\ncommit;\n' "$file"
done >"$tmp/replay.sql"
psql -Xq -v ON_ERROR_STOP=1 -f "$tmp/replay.sql" >"$tmp/replay.log" 2>&1 || { tail -20 "$tmp/replay.log"; exit 1; }
psql -Xq -v ON_ERROR_STOP=1 -f supabase/rollbacks/0683_personal_mac_admission*.sql -f supabase/migrations/0683_personal_mac_admission*.sql
psql -XqAt -v ON_ERROR_STOP=1 -f supabase/tests/0683_personal_mac_admission*.test.sql >"$tmp/tap"
if [[ $(grep -c '^ok ' "$tmp/tap") != 32 ]] || grep -Eq '^not ok|Looks like' "$tmp/tap"; then cat "$tmp/tap"; exit 1; fi
echo PERSONAL_PGTAP_OK_32
ATUM_PERSONAL_TEST_SOCKET="$tmp" node --experimental-strip-types --test apps/shell/test/integration/personal-mac-admission.test.ts
if psql -Xq -v ON_ERROR_STOP=1 -f supabase/rollbacks/0683_personal_mac_admission*.sql >"$tmp/rollback.log" 2>&1; then exit 1; fi
grep -q 'personal_receipts_retained' "$tmp/rollback.log"
echo PERSONAL_RECEIPTS_RETAINED
