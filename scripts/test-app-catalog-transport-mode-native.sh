#!/usr/bin/env bash
set -euo pipefail
# Disposable PostgreSQL 17 proof for 0340 and its 0350 app-origin webhook amendment. It replays the
# full migration lineage, runs every affected pgTAP suite, restores each exact predecessor, proves
# its behavior, reapplies the migration and reruns the suites. No Docker, remote service, account,
# credential or provider call is used.
pg_bin="${PG_BIN:-/opt/homebrew/opt/postgresql@17/bin}"
port="${ATUM_APP_CATALOG_TEST_PORT:-55496}"
production_port="${ATUM_APP_CATALOG_PRODUCTION_TEST_PORT:-55507}"
repo_root="$(cd "$(dirname "$0")/.." && pwd)"
data="$(mktemp -d "${TMPDIR:-/tmp}/atum-app-catalog-pg.XXXXXX")"
production_started=false
cleanup() {
  if [[ "$production_started" == true ]]; then
    "$pg_bin/pg_ctl" -D "$data/production/data" -m immediate stop >/dev/null 2>&1 || true
  fi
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
for source in "$repo_root"/supabase/migrations/[0-9][0-9][0-9][0-9]_*.sql; do
  name="$(basename "$source")"
  migration="$source"
  if [[ "$name" == 0013_specialist_turn_dispatch.sql ]]; then
    sed '/^create extension if not exists pg_net /d; /^create extension if not exists pg_cron;/d' \
      "$source" >"$data/0013.sql"
    migration="$data/0013.sql"
  fi
  if ! "${psql[@]}" -1 -f "$migration" >"$data/replay.log" 2>&1; then
    echo "Replay failed: $name" >&2
    tail -80 "$data/replay.log" >&2
    exit 1
  fi
  count=$((count+1))
done
echo "APP_CATALOG_NATIVE_REPLAY_OK migrations=$count"

run_suite() {
  local label="$1"
  local total=0
  local spec file expected log ok
  for spec in \
      "0315_bot_api_authority.test.sql:172" \
      "0319_bot_api_send_burst.test.sql:18" \
      "0340_app_catalog_transport_mode.test.sql:16" \
      "0350_bot_api_webhook_app_origins.test.sql:11"; do
    file="${spec%%:*}"
    expected="${spec##*:}"
    log="$data/tap-$label-$file.log"
    if ! "${psql[@]}" -At -f "$repo_root/supabase/tests/$file" >"$log" 2>&1; then
      cat "$log" >&2
      echo "$file failed at $label" >&2
      exit 1
    fi
    if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' "$log"; then
      cat "$log" >&2
      echo "$file failed at $label" >&2
      exit 1
    fi
    ok="$(awk '/^ok [0-9]+/ { n++ } END { print n+0 }' "$log")"
    [[ "$ok" == "$expected" ]] || {
      cat "$log" >&2
      echo "expected $expected assertions from $file at $label, got $ok" >&2
      exit 1
    }
    total=$((total+ok))
    echo "APP_CATALOG_NATIVE_TAP_OK $label file=$file ok=$ok"
  done
  echo "APP_CATALOG_NATIVE_TAP_TOTAL_OK $label ok=$total"
}

run_suite head
"${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0350_bot_api_webhook_app_origins.down.sql" \
  >"$data/webhook-rollback.log" 2>&1
webhook_rollback_result="$("${psql[@]}" -At <<'SQL'
begin;
select atum.bot_api_app_register('00000000-0000-4000-8000-000000000002');
select atum.bot_api_webhook_set('00000000-0000-4000-8000-000000000002',1,
  'https://rollback.example/hook','rollback_secret',array['message'],false,8);
select atum.bot_api_ingress_admit('00000000-0000-4000-8000-000000000002','client_sync',
  'rollback-room','rollback-event','message','rollback-room',
  '{"sender_principal_ref":"person:rollback","timestamp":1792994400,"kind":"text","text":"rollback"}'::jsonb);
select to_regprocedure('atum_private.bot_api_webhook_allowed_hosts(uuid)') is null
  and not ((atum.bot_api_webhook_claim('00000000-0000-4000-8000-000000000002','rollback-host',1)->0)?'allowed_hosts');
rollback;
SQL
)"
[[ "$(printf '%s\n' "$webhook_rollback_result" | grep -c '^t$')" == 1 ]] || {
  printf '%s\n' "$webhook_rollback_result" >&2
  echo "0350 rollback did not restore the unbound webhook predecessor" >&2
  exit 1
}
echo "BOT_API_WEBHOOK_ORIGIN_NATIVE_ROLLBACK_OK"
"${psql[@]}" -1 -f "$repo_root/supabase/migrations/0350_bot_api_webhook_app_origins.sql" \
  >"$data/webhook-reapply.log" 2>&1
echo "BOT_API_WEBHOOK_ORIGIN_NATIVE_REAPPLY_OK"
run_suite webhook-reapply

registered_mode="$("${psql[@]}" -Atc \
  "select atum.bot_api_app_register('00000000-0000-4000-8000-000000000002')->>'mode'")"
[[ "$registered_mode" == "bot_api" ]] || { echo "head registration did not create Bot API mode" >&2; exit 1; }
"${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0340_app_catalog_transport_mode.down.sql" \
  >"$data/rollback.log" 2>&1
rollback_result="$("${psql[@]}" -At <<'SQL'
begin;
insert into atum.principals(id,kind,state) values('33900000-0000-4000-8000-000000000002','human','active');
select
  not (select item?'transport_mode' from jsonb_array_elements(
    atum.app_bot_catalog('33900000-0000-4000-8000-000000000002')) item where item->>'slug'='moon')
  and (select transport_mode from atum_private.bot_api_apps
    where app_id='00000000-0000-4000-8000-000000000002')='bot_api'
  and atum.bot_api_app_register('00000000-0000-4000-8000-000000000003')->>'mode'='legacy_turn'
  and not has_function_privilege('public','atum.app_bot_catalog(uuid)','execute')
  and not has_function_privilege('public','atum.bot_api_app_register(uuid)','execute');
rollback;
SQL
)"
[[ "$(printf '%s\n' "$rollback_result" | grep -c '^t$')" == 1 ]] || {
  printf '%s\n' "$rollback_result" >&2
  echo "rollback did not restore the guarded predecessor behavior" >&2
  exit 1
}
echo "APP_CATALOG_NATIVE_ROLLBACK_OK"
"${psql[@]}" -c "delete from atum_private.bot_api_apps
  where app_id='00000000-0000-4000-8000-000000000002'" >/dev/null

# The corrected 0315 suite intentionally asserts 0340's new registration contract. Against the
# exact pre-0340 body, only its two registration-default assertions must fail; all legacy fixtures
# are then installed through the audited operator path and the remaining authority proof stays green.
pre0340_log="$data/tap-pre0340-0315.log"
"${psql[@]}" -At -f "$repo_root/supabase/tests/0315_bot_api_authority.test.sql" \
  >"$pre0340_log" 2>&1
pre0340_ok="$(awk '/^ok [0-9]+/ { n++ } END { print n+0 }' "$pre0340_log")"
pre0340_not_ok="$(awk '/^not ok [0-9]+/ { n++ } END { print n+0 }' "$pre0340_log")"
[[ "$pre0340_ok" == 170 && "$pre0340_not_ok" == 2 ]] || {
  cat "$pre0340_log" >&2
  echo "0315 pre-0340 compatibility result was not the expected 170 ok / 2 default failures" >&2
  exit 1
}
echo "APP_CATALOG_NATIVE_PRE0340_EXPECTED_DEFAULT_MISMATCH file=0315_bot_api_authority.test.sql ok=$pre0340_ok not_ok=$pre0340_not_ok"

"${psql[@]}" -1 -f "$repo_root/supabase/migrations/0340_app_catalog_transport_mode.sql" \
  >"$data/reapply.log" 2>&1
echo "APP_CATALOG_NATIVE_REAPPLY_OK"
run_suite reapply

# Replay the exact branch head on the production-shaped lineage where known
# held migrations are absent, then execute 0350's own pgTAP. This uses a second
# cluster so the full-head rollback proof above remains independent.
if "$pg_bin/pg_isready" -h 127.0.0.1 -p "$production_port" >/dev/null 2>&1; then
  echo "refusing occupied PostgreSQL port $production_port" >&2
  exit 1
fi
mkdir -p "$data/production"
"$pg_bin/initdb" -D "$data/production/data" -A trust --no-locale -E UTF8 >/dev/null
"$pg_bin/pg_ctl" -D "$data/production/data" -l "$data/production/start.log" \
  -o "-h 127.0.0.1 -p $production_port -c timezone=UTC" -w start >/dev/null
production_started=true
production_psql=("$pg_bin/psql" -X -q -h 127.0.0.1 -p "$production_port" -d postgres -v ON_ERROR_STOP=1)
"${production_psql[@]}" -f "$repo_root/scripts/cloud-native-bootstrap.sql" >"$data/production/bootstrap.log"
production_count=0
for source in "$repo_root"/supabase/migrations/[0-9][0-9][0-9][0-9]_*.sql; do
  name="$(basename "$source")"
  version="${name:0:4}"
  [[ "$version" > 0350 ]] && continue
  case " 0190 0191 0192 0193 0202 0254 0261 0272 " in *" $version "*) continue ;; esac
  migration="$source"
  if [[ "$name" == 0013_specialist_turn_dispatch.sql ]]; then
    sed '/^create extension if not exists pg_net /d; /^create extension if not exists pg_cron;/d' \
      "$source" >"$data/production/0013.sql"
    migration="$data/production/0013.sql"
  fi
  if ! "${production_psql[@]}" -1 -f "$migration" >"$data/production/replay.log" 2>&1; then
    echo "Production-shaped replay failed: $name" >&2
    tail -80 "$data/production/replay.log" >&2
    exit 1
  fi
  production_count=$((production_count+1))
done
production_tap="$data/production/0350-tap.log"
"${production_psql[@]}" -At -f "$repo_root/supabase/tests/0350_bot_api_webhook_app_origins.test.sql" \
  >"$production_tap" 2>&1
if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' "$production_tap"; then
  cat "$production_tap" >&2
  exit 1
fi
production_assertions="$(awk '/^ok [0-9]+/ { n++ } END { print n+0 }' "$production_tap")"
[[ "$production_assertions" == 11 ]] || {
  cat "$production_tap" >&2
  echo "expected 11 production-shaped 0350 assertions, got $production_assertions" >&2
  exit 1
}
echo "BOT_API_WEBHOOK_ORIGIN_PRODUCTION_SHAPE_OK migrations=$production_count max=0350 held=0190,0191,0192,0193,0202,0254,0261,0272 pgTAP=$production_assertions"
"$pg_bin/pg_ctl" -D "$data/production/data" -m immediate stop >/dev/null
production_started=false
echo "APP_CATALOG_NATIVE_OK"
