#!/usr/bin/env bash
set -euo pipefail
# Disposable PostgreSQL 17 seam for packages/app-protocol/vectors/app-launch-v2-exchange.json:
# replays the full migration lineage, issues and signs real v2 launches through
# createLaunchSigningAuthority with the published fixture key, and captures/verifies
# raw HTTP request and response bytes through the real Shell handleBotMethod handler.
# Set UPDATE_APP_LAUNCH_V2_EXCHANGE=1 to refresh the pinned vector file.
pg_bin="${PG_BIN:-/opt/homebrew/opt/postgresql@17/bin}"
port="${ATUM_V2_EXCHANGE_TEST_PORT:-55519}"
repo_root="$(cd "$(dirname "$0")/.." && pwd)"
data="$(mktemp -d "${TMPDIR:-/tmp}/atum-v2-exchange-pg.XXXXXX")"
cleanup() {
  "$pg_bin/pg_ctl" -D "$data/data" -m immediate stop >/dev/null 2>&1 || true
  rm -rf "$data"
}
trap cleanup EXIT INT TERM
if "$pg_bin/pg_isready" -h 127.0.0.1 -p "$port" >/dev/null 2>&1; then
  echo "refusing occupied PostgreSQL port $port" >&2
  exit 1
fi
export LC_ALL=C
"$pg_bin/initdb" -D "$data/data" -A trust --no-locale -E UTF8 >/dev/null
"$pg_bin/pg_ctl" -D "$data/data" -l "$data/start.log" \
  -o "-h 127.0.0.1 -p $port -c timezone=UTC" -w start >/dev/null
psql=("$pg_bin/psql" -X -q -h 127.0.0.1 -p "$port" -d postgres -v ON_ERROR_STOP=1)
"${psql[@]}" -f "$repo_root/scripts/cloud-native-bootstrap.sql" >"$data/bootstrap.log"

count=0
for migration in "$repo_root"/supabase/migrations/[0-9][0-9][0-9][0-9]_*.sql; do
  name="$(basename "$migration")"
  if [[ "$name" == 0013_specialist_turn_dispatch.sql ]]; then
    sed '/^create extension if not exists pg_net /d; /^create extension if not exists pg_cron;/d' \
      "$migration" >"$data/0013.sql"
    migration="$data/0013.sql"
  fi
  if ! "${psql[@]}" -1 -f "$migration" >"$data/replay.log" 2>&1; then
    echo "Replay failed: $name" >&2
    tail -40 "$data/replay.log" >&2
    exit 1
  fi
  count=$((count+1))
done
echo "V2_EXCHANGE_NATIVE_REPLAY_OK migrations=$count"

cd "$repo_root/apps/shell"
BOT_PANEL_EXCHANGE_PG_URL="postgresql://$(whoami)@127.0.0.1:$port/postgres" \
  node_modules/.bin/vitest run src/lib/bot-api/app-launch-v2-exchange-native.test.ts
