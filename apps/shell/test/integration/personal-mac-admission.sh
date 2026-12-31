#!/usr/bin/env bash
# Focused, socket-only variant of scripts/test-generic-pgtap-native.sh.
set -euo pipefail
cd "$(dirname "$0")/../../../.."
export PATH="${PG_BIN:-/opt/homebrew/opt/postgresql@17/bin}:$PATH" LC_ALL="${LC_ALL:-en_US.UTF-8}"
unset PGSERVICE PGOPTIONS PGPASSWORD PGHOSTADDR
tmp=$(mktemp -d /tmp/atum-personal.XXXXXX)
export PGHOST="$tmp" PGPORT=58439 PGUSER=postgres PGDATABASE=postgres
trap 'pg_ctl -D "$tmp/data" -m immediate stop >/dev/null 2>&1 || true; python3 -c "import shutil,sys; shutil.rmtree(sys.argv[1])" "$tmp"' EXIT
initdb -D "$tmp/data" -U postgres -A trust --no-locale -E UTF8 --wal-segsize=2 >"$tmp/init.log"
pg_ctl -D "$tmp/data" -o "-h '' -k $tmp -p $PGPORT -c timezone=UTC -F -c shared_buffers=24MB -c min_wal_size=4MB -c max_wal_size=32MB" -l "$tmp/pg.log" -w start
psql -Xq -v ON_ERROR_STOP=1 -f scripts/cloud-native-bootstrap.sql
for file in supabase/migrations/[0-9][0-9][0-9][0-9]_*.sql; do
  [[ "$file" < supabase/migrations/0687 ]] || break
  if [[ "$file" == */0013_* ]]; then
    sed '/^create extension if not exists pg_net /d; /^create extension if not exists pg_cron;/d' "$file" > "$tmp/0013.sql"
    file="$tmp/0013.sql"
  fi
  printf 'begin;\n\\i %s\ncommit;\n' "$file"
done >"$tmp/replay.sql"
psql -Xq -v ON_ERROR_STOP=1 -f "$tmp/replay.sql" >"$tmp/replay.log" 2>&1 || { tail -10 "$tmp/replay.log" "$tmp/pg.log"; exit 1; }
personal_tap() {
  local file count
  for file in supabase/tests/{0683,0685,0686}_personal_mac_*.test.sql; do
    case "$file" in */0683_*) count=32 ;; */0685_*) count=25 ;; */0686_*) count=103 ;; esac
    psql -XqAt -v ON_ERROR_STOP=1 -f "$file" >"$tmp/tap"
    if [[ $(grep -c '^ok ' "$tmp/tap") != "$count" ]] || grep -Eq '^not ok|Looks like' "$tmp/tap"; then
      cat "$tmp/tap"; exit 1
    fi
    echo "PGTAP_OK $file $count"
  done
}
personal_tap
psql -Xq -v ON_ERROR_STOP=1 -f supabase/rollbacks/0686_personal_mac_enrollment.down.sql \
  -f supabase/rollbacks/0685_personal_mac_send.down.sql \
  -f supabase/rollbacks/0683_personal_mac_admission*.sql -f supabase/migrations/0683_personal_mac_admission*.sql \
  -f supabase/migrations/0685_personal_mac_send.sql -f supabase/migrations/0686_personal_mac_enrollment.sql
personal_tap
case "$#" in
  0) ATUM_PERSONAL_TEST_SOCKET="$tmp" node --experimental-strip-types --test --test-concurrency=1 \
       apps/shell/test/integration/personal-mac-{admission,enrollment}.test.ts ;;
  1) [[ "$1" == --publication ]] || exit 2
    (cd apps/shell && ATUM_PERSONAL_TEST_SOCKET="$tmp" node node_modules/vitest/vitest.mjs run \
      --pool=threads --maxWorkers=1 src/lib/__tests__/{personal-mac-publication,agent-home-publication-worker}.test.ts) ;;
  *) echo "Usage: $0 [--publication]" >&2; exit 2 ;;
esac
if psql -Xq -v ON_ERROR_STOP=1 -f supabase/rollbacks/0686_personal_mac_enrollment.down.sql >"$tmp/rollback.log" 2>&1; then exit 1; fi
grep -q 'personal_registrations_retained' "$tmp/rollback.log"
if psql -Xq -v ON_ERROR_STOP=1 -f supabase/rollbacks/0685_personal_mac_send.down.sql >"$tmp/rollback.log" 2>&1; then exit 1; fi
grep -q 'personal_receipts_retained' "$tmp/rollback.log"
if psql -Xq -v ON_ERROR_STOP=1 -f supabase/rollbacks/0683_personal_mac_admission*.sql >"$tmp/rollback.log" 2>&1; then exit 1; fi
grep -q 'personal_receipts_retained' "$tmp/rollback.log"
echo PERSONAL_RECEIPTS_RETAINED
