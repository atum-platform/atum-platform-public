#!/usr/bin/env bash
# Focused credential-free PostgreSQL 17 proof for 0275. It replays source
# lineage into a disposable cluster, proves exact rollback/reapply boundaries,
# then runs the silent-occurrence behavior matrix through the real authorities.
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
pg_bin="${PG_BIN:-/opt/homebrew/opt/postgresql@17/bin}"
port="${ATUM_SILENT_OCCURRENCE_TEST_PORT:-55477}"
min_free_kb=$((700 * 1024))

for tool in initdb pg_ctl pg_isready psql; do
  [ -x "$pg_bin/$tool" ] || { echo "missing PostgreSQL tool: $pg_bin/$tool" >&2; exit 2; }
done
[[ "$port" =~ ^[0-9]{4,5}$ ]] || { echo "invalid ATUM_SILENT_OCCURRENCE_TEST_PORT" >&2; exit 2; }
if "$pg_bin/pg_isready" -h 127.0.0.1 -p "$port" >/dev/null 2>&1; then
  echo "refusing occupied PostgreSQL port $port" >&2; exit 2
fi
available_kb="$(df -Pk / | tail -n 1 | tr -s ' ' | cut -d ' ' -f 4)"
if [ "$available_kb" -lt "$min_free_kb" ]; then
  echo "disk guard: ${available_kb} KiB free on /, need at least ${min_free_kb} KiB" >&2
  exit 70
fi

work="$(mktemp -d "${TMPDIR:-/private/tmp}/atum-silent-occurrence-0275.XXXXXX")"
cleanup() {
  "$pg_bin/pg_ctl" -D "$work/data" -m fast stop >/dev/null 2>&1 || true
  find "$work" -depth -delete
}
trap cleanup EXIT INT TERM

export LC_ALL=C
"$pg_bin/initdb" -D "$work/data" -A trust --no-locale -E UTF8 >"$work/init.log" 2>&1
"$pg_bin/pg_ctl" -D "$work/data" \
  -o "-h 127.0.0.1 -p $port -c timezone=UTC" -w start >"$work/start.log" 2>&1
psql=("$pg_bin/psql" -X -q -h 127.0.0.1 -p "$port" -d postgres -v ON_ERROR_STOP=1)
"${psql[@]}" -f "$repo_root/scripts/cloud-native-bootstrap.sql" >"$work/bootstrap.log" 2>&1

migration_count=0
for migration in "$repo_root"/supabase/migrations/[0-9][0-9][0-9][0-9]_*.sql; do
  name="$(basename "$migration")"
  [[ "${name:0:4}" > 0275 ]] && continue
  if [[ "$name" == 0013_specialist_turn_dispatch.sql ]]; then
    if ! sed '/^create extension if not exists pg_net /d; /^create extension if not exists pg_cron;/d' "$migration" \
      | "${psql[@]}" -1 >"$work/replay.log" 2>&1; then
      echo "replay failed: $name" >&2; tail -n 100 "$work/replay.log" >&2; exit 1
    fi
  elif ! "${psql[@]}" -1 -f "$migration" >"$work/replay.log" 2>&1; then
    echo "replay failed: $name" >&2; tail -n 100 "$work/replay.log" >&2; exit 1
  fi
  migration_count=$((migration_count+1))
done

hashes() {
  "${psql[@]}" -Atc "select md5(prosrc) from pg_proc where oid='atum.cloud_controller_agent(uuid,text,uuid,jsonb)'::regprocedure;
    select md5(prosrc) from pg_proc where oid='atum_private.cloud_occurrence_json(atum_private.cloud_occurrences)'::regprocedure;
    select md5(prosrc) from pg_proc where oid='atum.matrix_agent_routine_runs(uuid,uuid,uuid)'::regprocedure;" | paste -sd ':' -
}
post_hashes="0a8a3deb81552dafbf78d6af1fe576f5:c2a05061bd638a9d484aea9dd805940a:ff9a8f619e72f7ce1c39bde16958056c"
pre_hashes="1f9ef269a0a3c69d9775afe69db7f906:4469cfc2f4c063bbd407e61bae3d0577:b914c307cef432d96bef6643bbc06ce3"
[ "$(hashes)" = "$post_hashes" ] || { echo "0275 installed-body hashes drifted: $(hashes)" >&2; exit 1; }

"${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0275_silent_occurrence_delivery.down.sql" \
  >"$work/down.log" 2>&1
[ "$(hashes)" = "$pre_hashes" ] || { echo "0275 rollback did not restore exact predecessor bodies" >&2; exit 1; }
[ "$("${psql[@]}" -Atc "select count(*) from information_schema.columns where table_schema='atum_private'
    and table_name='cloud_occurrences' and column_name like 'delivery_%'")" = 0 ] \
  || { echo "0275 rollback retained delivery columns" >&2; exit 1; }

"${psql[@]}" -1 -f "$repo_root/supabase/migrations/0275_silent_occurrence_delivery.sql" \
  >"$work/reapply.log" 2>&1
[ "$(hashes)" = "$post_hashes" ] || { echo "0275 reapply hashes drifted" >&2; exit 1; }

# The pgTAP file runs the rollback boundary inside its own transaction, so give it the down script minus begin/commit.
sed '/^begin;$/d; /^commit;$/d' "$repo_root/supabase/rollbacks/0275_silent_occurrence_delivery.down.sql" >"$work/down.txn.sql"
"${psql[@]}" -At -v down_sql="$work/down.txn.sql" -f "$repo_root/supabase/tests/0275_silent_occurrence_delivery.test.sql" \
  >"$work/tap.log" 2>&1 || { cat "$work/tap.log" >&2; exit 1; }
if grep -Eq '^not ok|Looks like you|^ERROR:' "$work/tap.log"; then
  cat "$work/tap.log" >&2
  exit 1
fi
assertions="$(grep -Ec '^ok ' "$work/tap.log")"
[ "$assertions" = 44 ] || { echo "expected 44 pgTAP assertions, saw $assertions" >&2; exit 1; }

printf 'SILENT_OCCURRENCE_0275_SQL_OK migrations=%s assertions=%s\n' "$migration_count" "$assertions"
printf 'SILENT_OCCURRENCE_0275_ROLLBACK_REAPPLY_OK predecessor=exact post=exact\n'
