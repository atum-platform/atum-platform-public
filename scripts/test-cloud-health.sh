#!/usr/bin/env bash
set -euo pipefail
# Reliability program R7: replay the whole lineage in a throwaway PostgreSQL, apply 0236, run its
# suite and every cloud suite that exercises the wrapped invocation entry point, then prove the
# rollback (restores 0226's wrapper byte for byte, repeats as a no-op, refuses a tampered body)
# and the re-apply. Independent of scripts/test-cloud-native.sh so it holds before and after the
# other lanes' migrations (0233-0235) are in the tree: it replays whatever is below 0236.
pg_bin="${PG_BIN:-/opt/homebrew/opt/postgresql@17/bin}"
port="${ATUM_CLOUD_HEALTH_TEST_PORT:-55439}"
repo_root="$(cd "$(dirname "$0")/.." && pwd)"
data="$(mktemp -d "${TMPDIR:-/tmp}/atum-cloud-health-pg.XXXXXX")"
cleanup() {
  "$pg_bin/pg_ctl" -D "$data/data" -m fast stop >/dev/null 2>&1 || true
  rm -rf "$data"
}
trap cleanup EXIT INT TERM
if "$pg_bin/pg_isready" -h 127.0.0.1 -p "$port" >/dev/null 2>&1; then
  echo "refusing occupied PostgreSQL port $port" >&2; exit 1
fi
export LC_ALL=C
"$pg_bin/initdb" -D "$data/data" -A trust --no-locale -E UTF8 >/dev/null
"$pg_bin/pg_ctl" -D "$data/data" -o "-h 127.0.0.1 -p $port -c timezone=UTC" -w start >"$data/start.log"
psql=("$pg_bin/psql" -X -q -h 127.0.0.1 -p "$port" -d postgres -v ON_ERROR_STOP=1)
"${psql[@]}" -f "$repo_root/scripts/cloud-native-bootstrap.sql" >"$data/bootstrap.log"

count=0
for migration in "$repo_root"/supabase/migrations/[0-9][0-9][0-9][0-9]_*.sql; do
  name="$(basename "$migration")"
  [[ "${name:0:4}" > "0235" ]] && continue
  if [[ "$name" == 0013_specialist_turn_dispatch.sql ]]; then
    sed '/^create extension if not exists pg_net /d; /^create extension if not exists pg_cron;/d' "$migration" >"$data/0013.sql"
    migration="$data/0013.sql"
  fi
  if ! "${psql[@]}" -1 -f "$migration" >"$data/replay.log" 2>&1; then
    echo "Replay failed: $name" >&2; cat "$data/replay.log" >&2; exit 1
  fi
  count=$((count+1))
done
echo "CLOUD_HEALTH_REPLAY_OK migrations=$count (below 0236)"

invocation_md5() {
  "${psql[@]}" -Atc "select md5(prosrc) from pg_proc where oid='atum.cloud_controller_invocation(uuid,jsonb)'::regprocedure"
}
before="$(invocation_md5)"
[[ "$before" == 301e346f0801f991e81d486392b02d95 ]] || { echo "unexpected 0226 wrapper hash: $before" >&2; exit 1; }

run_tests() {
  local label="$1"; shift
  local test_file name
  for test_file in "$@"; do
    [[ -e "$test_file" ]] || continue
    name="$(basename "$test_file")"
    if ! "${psql[@]}" -At -f "$test_file" >"$data/tap.log" 2>&1; then
      echo "FAILED ($label): $name" >&2; cat "$data/tap.log" >&2; exit 1
    fi
    if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' "$data/tap.log"; then
      echo "FAILED ($label): $name" >&2; cat "$data/tap.log" >&2; exit 1
    fi
    if ! awk '/^ok [0-9]+/ { tests++ } END { exit !(tests>0) }' "$data/tap.log"; then
      echo "No executed assertions ($label): $name" >&2; exit 1
    fi
  done
  echo "CLOUD_HEALTH_SUITES_OK ($label) files=$#"
}
suites=("$repo_root"/supabase/tests/0028_memory_consent_context_binding.test.sql "$repo_root"/supabase/tests/0146_matrix_many_local_agents.test.sql
  "$repo_root"/supabase/tests/015[89]_*.test.sql "$repo_root"/supabase/tests/016[0-9]_*.test.sql "$repo_root"/supabase/tests/017[0-9]_*.test.sql
  "$repo_root"/supabase/tests/018[0-9]_*.test.sql "$repo_root"/supabase/tests/019[567]_*.test.sql "$repo_root"/supabase/tests/0209_agent_conversation_readiness.test.sql
  "$repo_root"/supabase/tests/021[0-9]_*.test.sql "$repo_root"/supabase/tests/022[0-9]_*.test.sql "$repo_root"/supabase/tests/023[0-5]_*.test.sql)

"${psql[@]}" -1 -f "$repo_root/supabase/migrations/0236_cloud_health.sql" >"$data/up.log" 2>&1 \
  || { cat "$data/up.log" >&2; exit 1; }
# The up migration refuses to run over itself.
if "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0236_cloud_health.sql" >"$data/twice.log" 2>&1; then
  echo "0236 applied over itself" >&2; exit 1
fi
grep -q "0236 refused" "$data/twice.log" || { cat "$data/twice.log" >&2; exit 1; }
run_tests "0236 applied" "$repo_root/supabase/tests/0236_cloud_health.test.sql" "${suites[@]}"

# A tampered wrapper is never overwritten by the rollback (proved on a copy).
"${psql[@]}" -c 'create database health_tamper template postgres'
"${psql[@]}" -d health_tamper -c "create or replace function atum.cloud_controller_invocation(p_controller uuid,p_input jsonb) returns jsonb language sql as \$\$ select null::jsonb \$\$"
if "${psql[@]}" -d health_tamper -1 -f "$repo_root/supabase/rollbacks/0236_cloud_health.down.sql" >"$data/tamper.log" 2>&1; then
  echo "0236 rollback overwrote a tampered wrapper" >&2; exit 1
fi
grep -q "unsafe_0236_rollback" "$data/tamper.log" || { cat "$data/tamper.log" >&2; exit 1; }
"${psql[@]}" -c 'drop database health_tamper'

"${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0236_cloud_health.down.sql" >"$data/down.log" 2>&1 \
  || { cat "$data/down.log" >&2; exit 1; }
[[ "$(invocation_md5)" == "$before" ]] || { echo "rollback did not restore 0226's wrapper" >&2; exit 1; }
[[ "$("${psql[@]}" -Atc "select to_regprocedure('atum.cloud_health()') is null and to_regclass('atum_private.matrix_lease_term_log') is null and to_regclass('atum_private.cloud_admission_denial_log') is null and to_regprocedure('atum_private.cloud_controller_invocation_pre_0236(uuid,jsonb)') is null and not has_schema_privilege('ledger_monitor','atum','USAGE')")" == t ]] \
  || { echo "rollback left 0236 objects installed" >&2; exit 1; }
[[ "$("${psql[@]}" -Atc "select count(*) from pg_trigger where tgname like 'matrix_lease_term_%'")" == 0 ]] \
  || { echo "rollback left the term triggers" >&2; exit 1; }
# The retention is a scheduled routine: the rollback unschedules it and drops its function.
[[ "$("${psql[@]}" -Atc "select to_regprocedure('atum_private.cloud_health_retention(integer)') is null and not exists(select 1 from cron.job where jobname='atum-cloud-health-retention')")" == t ]] \
  || { echo "rollback left the retention function or its cron job" >&2; exit 1; }
"${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0236_cloud_health.down.sql" >"$data/down-again.log" 2>&1 \
  || { cat "$data/down-again.log" >&2; exit 1; }
[[ "$(invocation_md5)" == "$before" ]] || { echo "a repeated rollback changed the wrapper" >&2; exit 1; }
echo "CLOUD_HEALTH_ROLLBACK_OK migration=0236"
run_tests "0236 rolled back" "$repo_root"/supabase/tests/0222_agent_tasks.test.sql "$repo_root"/supabase/tests/0226_managed_model_authority_provider.test.sql

"${psql[@]}" -1 -f "$repo_root/supabase/migrations/0236_cloud_health.sql" >"$data/up-again.log" 2>&1 \
  || { cat "$data/up-again.log" >&2; exit 1; }
run_tests "0236 re-applied" "$repo_root/supabase/tests/0236_cloud_health.test.sql" "$repo_root"/supabase/tests/0183_cloud_trial_expiry.test.sql "$repo_root"/supabase/tests/0215_cloud_admission_busy.test.sql
[[ "$("${psql[@]}" -Atc "select count(*) from cron.job where jobname='atum-cloud-health-retention'")" == 1 ]] \
  || { echo "re-apply did not leave exactly one retention cron job" >&2; exit 1; }
echo "CLOUD_HEALTH_REAPPLY_OK migration=0236"
# The reviewed hygiene scripts (check, apply, verify, rollback) on a world shaped like production.
"$repo_root/deploy/platform-db/r7/test-hygiene.sh" "$pg_bin/psql" 127.0.0.1 "$port" r7_hygiene
