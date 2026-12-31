#!/usr/bin/env bash
# Credential-free disposable native reproduction of CI's generic pgTAP file loop.
# Reuses cloud-native-bootstrap for external Supabase schemas and logical CI user
# fixtures from apps/shell/test/integration/seed.ts. No Docker or remote DB target.
# Outbound cron/HTTP seams are inert; HTTP/browser tests still belong to real CI.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
pg_bin="${PG_BIN:-/opt/homebrew/opt/postgresql@17/bin}"
default_port=55543
# The agent-hiring HTTP seam accepts only designated disposable database ports.
if [[ "${ATUM_NATIVE_PGTAP_HTTP_SEAMS:-0}" == 1 ]]; then default_port=57322; fi
port="${ATUM_NATIVE_PGTAP_PORT:-$default_port}"
work=$(mktemp -d "${TMPDIR:-/tmp}/atum-generic-pgtap.XXXXXX")
data="$work/data"
trap '"$pg_bin/pg_ctl" -D "$data" -m immediate stop >/dev/null 2>&1 || true; python3 -c "import shutil,sys; shutil.rmtree(sys.argv[1])" "$work"' EXIT
check_disk() {
  # Check the volume actually holding the disposable cluster, including a custom TMPDIR.
  local available
  available=$(df -Pk "$work" | awk 'NR==2 {print $4}')
  # ATUM_NATIVE_PGTAP_MIN_KIB lowers the default 8 GiB floor for a focused file run on a tight disk.
  local minimum="${1:-${ATUM_NATIVE_PGTAP_MIN_KIB:-8388608}}"
  (( available >= minimum )) || { echo "DISK_GUARD below $minimum KiB ($available KiB free)" >&2; exit 3; }
}
if [[ "${ATUM_S2_ASSEMBLY_CERTIFY:-0}" == 1 ]]; then
 check_disk 6291456
else
 check_disk
fi
mkdir -p "$work/tap"
# macOS PG17 can fail during startup under LC_ALL=C (multithreaded postmaster).
export LC_ALL="${LC_ALL:-en_US.UTF-8}"
for tool in initdb pg_ctl psql pg_isready; do [ -x "$pg_bin/$tool" ] || { echo "missing native PostgreSQL tool: $tool" >&2; exit 2; }; done
if "$pg_bin/pg_isready" -h 127.0.0.1 -p "$port" >/dev/null 2>&1; then echo "refusing occupied test port $port" >&2; exit 2; fi
"$pg_bin/initdb" -D "$data" -U postgres -A trust --no-locale -E UTF8 >"$work/init.log" 2>&1
# The native GBrain tests require a disposable socket. Keep it inside the private data directory.
"$pg_bin/pg_ctl" -D "$data" -o "-h 127.0.0.1 -p $port -k . -c timezone=UTC" -w start >"$data/start.log" 2>&1
psql=("$pg_bin/psql" -X -q -h 127.0.0.1 -p "$port" -U postgres -d postgres -v ON_ERROR_STOP=1)
"${psql[@]}" -f "$root/scripts/cloud-native-bootstrap.sql" >"$data/bootstrap.log" 2>&1
# A focused public-source replay can use an explicit cutoff without a release lock.
migration_max="${ATUM_NATIVE_PGTAP_MIGRATION_MAX:-}"
if [[ -z "$migration_max" || "${ATUM_S2_ASSEMBLY_CERTIFY:-0}" == 1 ]]; then
  migration_max="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["components"]["atum"]["migration_max"])' "$root/releases/i1a-andy-canary-assembly.lock.json")"
fi
[[ "$migration_max" =~ ^[0-9]{4}$ ]] || { echo "Expected a four-digit migration cutoff" >&2; exit 2; }
for file in "$root"/supabase/migrations/[0-9][0-9][0-9][0-9]_*.sql; do
 name=$(basename "$file"); [[ ${name:0:4} > "$migration_max" ]] && continue
 if [[ "${ATUM_NATIVE_PGTAP_HISTORY:-full}" == held ]]; then
  # Same production-held history as test-cloud-native.sh; never target a remote DB.
  case "${name:0:4}" in
   0074|0173|0190|0191|0192|0193|0202|0261|0404|0432|0439|0440|0441|0442|0444|0445|0449|0450) continue;;
  esac
 fi
 if [[ "${ATUM_S2_ASSEMBLY_CERTIFY:-0}" == 1 ]]; then check_disk 6291456; else check_disk; fi
 if [[ "$name" == 0441_owner_language.sql ]]; then
  "${psql[@]}" -c "create table public.owner_language_apple_predecessor as
    select prosrc body from pg_proc where oid='atum_private.operator_erase_account_provider_location_state(uuid)'::regprocedure"
 fi
 if [[ "$name" == 0563_a4_device_targeting.sql && "${ATUM_NATIVE_PGTAP_A4_ROLLBACK:-0}" == 1 ]]; then
  # A4 has no production down migration. Rehearse transactional abort before
  # committing the migration below, without reintroducing owner-wide keys.
  sed '/^begin;$/d; /^commit;$/d' "$file" |
    "${psql[@]}" -1 -c 'savepoint a4' -f - -c 'rollback to savepoint a4' >"$data/a4-abort.log" 2>&1 ||
    { cat "$data/a4-abort.log"; exit 1; }
  echo A4_TRANSACTION_ROLLBACK_OK
 fi
 if [[ "$name" == 0567_admin_v2_data.sql && "${ATUM_NATIVE_PGTAP_ADMIN_V2_ROLLBACK:-0}" == 1 ]]; then
  admin_v2_before="$("${psql[@]}" -Atc "select md5(pg_get_functiondef('atum.admin_mc_counts()'::regprocedure))")"
 fi
 if [[ "$name" == 0672_* && "${ATUM_NATIVE_S1_ROOMS:-0}" == 1 ]] ||
    [[ "${ATUM_NATIVE_SCOPED_WORK_ROLLBACK:-0}" == 1 &&
       ( "$name" == 0681_scoped_work_relay.sql || "$name" == 0687_scoped_work_withdrawal.sql ) ]]; then
  # Rehearse the paired down file, then let the normal migration loop reapply it.
  room_catalog() {
    "${psql[@]}" -Atc "select p.oid::regprocedure,md5(pg_get_functiondef(p.oid)),p.proacl from pg_proc p join pg_namespace n on n.oid=p.pronamespace where n.nspname in ('atum','atum_private') and p.prokind='f' order by p.oid::regprocedure::text;
    select indexname,indexdef from pg_indexes where schemaname='atum_private' order by indexname;
    select tgname,pg_get_triggerdef(oid) from pg_trigger where not tgisinternal order by 1,2;
    select conrelid::regclass,pg_get_constraintdef(oid) from pg_constraint
      where conrelid in (to_regclass('atum_private.company_turns'),to_regclass('atum_private.company_base_mac_grants')) order by 1,2;
    select table_name,column_name,data_type,is_nullable from information_schema.columns where table_schema='atum_private'
      and table_name in ('company_turns','company_base_mac_grants') order by 1,2;"
  }
  room_catalog > "$work/before"
  "${psql[@]}" -f "$file" >/dev/null
  "${psql[@]}" -f "$root"/supabase/rollbacks/"${name:0:4}"_* >/dev/null
  room_catalog > "$work/after"
  diff -u "$work/before" "$work/after"
  if [[ "$name" == 0672_* ]]; then echo S1_ROOM_ROLLBACK_OK; else echo SCOPED_WORK_ROLLBACK_OK; fi
 fi
 if [[ "$name" == 0013* ]]; then
  sed '/^create extension if not exists pg_net /d; /^create extension if not exists pg_cron;/d' "$file" | "${psql[@]}" -1 >"$data/replay.log" 2>&1
 else
  "${psql[@]}" -1 -f "$file" >"$data/replay.log" 2>&1 || { cat "$data/replay.log"; exit 1; }
 fi
 if [[ "$name" == 0567_admin_v2_data.sql && "${ATUM_NATIVE_PGTAP_ADMIN_V2_ROLLBACK:-0}" == 1 ]]; then
  "${psql[@]}" -f "$root/supabase/rollbacks/0567_admin_v2_data.down.sql"
  [[ "$("${psql[@]}" -Atc "select md5(pg_get_functiondef('atum.admin_mc_counts()'::regprocedure))")" == "$admin_v2_before" ]]
  [[ "$("${psql[@]}" -Atc "select to_regclass('atum_private.admin_mc_native_activity') is null")" == t ]]
  echo ADMIN_V2_ROLLBACK_OK
  "${psql[@]}" -f "$file"
  echo ADMIN_V2_REAPPLY_OK
 fi
 if [[ "$name" == 0563_a4_device_targeting.sql && "${ATUM_NATIVE_PGTAP_A4_ROLLBACK:-0}" == 1 ]]; then
  echo A4_REAPPLY_OK
 fi
done

if [[ "${ATUM_NATIVE_PGTAP_MISSION_CONTROL_ROLLBACK:-0}" == 1 ]]; then
  [[ "$migration_max" == 0562 || "$migration_max" == 0564 || "$migration_max" == 0571 ]] ||
    { echo 'Mission Control rollback requires max=0562, max=0564 or max=0571'; exit 2; }
  "${psql[@]}" -f "$root/supabase/rollbacks/0562_cloud_health_controller_mismatch.down.sql"
  "${psql[@]}" -f "$root/supabase/rollbacks/0560_admin_mission_control.down.sql"
  [[ "$("${psql[@]}" -Atc "select
    md5(prosrc) = 'e8f80928ab4d3f170be3efa4076e268b'
    and to_regprocedure('atum.admin_mc_counts()') is null
    and to_regclass('atum_private.admin_incidents') is null
    and to_regclass('atum_private.account_deletion_requests') is not null
    from pg_proc where oid = 'atum.cloud_health()'::regprocedure")" == t ]]
  echo MISSION_CONTROL_ROLLBACK_OK
  "${psql[@]}" -f "$root/supabase/migrations/0560_admin_mission_control.sql"
  "${psql[@]}" -f "$root/supabase/migrations/0562_cloud_health_controller_mismatch.sql"
  echo MISSION_CONTROL_REAPPLY_OK
fi

"${psql[@]}" <<'SQL'
insert into auth.users(id,instance_id,aud,role,email,encrypted_password,email_confirmed_at,raw_app_meta_data,raw_user_meta_data,created_at,updated_at)
select gen_random_uuid(),'00000000-0000-0000-0000-000000000000','authenticated','authenticated',
 'atum-'||name||'@example.test',extensions.crypt('Atum-test-'||name||'-2026!',extensions.gen_salt('bf')),now(),
 '{"provider":"email","providers":["email"]}'::jsonb,jsonb_build_object('display_name','Atum '||initcap(name)),now(),now()
from unnest(array['alice','bob','carol','dave','erin']) name;
insert into atum.handles(user_id,handle,display_name)
select id,split_part(email,'@',1),raw_user_meta_data->>'display_name' from auth.users
on conflict(user_id) do update set handle=excluded.handle,display_name=excluded.display_name;
insert into atum.contacts(owner_user_id,contact_user_id)
select a.id,b.id from (values('alice','bob'),('alice','carol'),('alice','dave'),('bob','alice'),('bob','dave'),('bob','erin'),('carol','alice'),('dave','alice'),('erin','bob')) v(a,b)
join auth.users a on a.email='atum-'||v.a||'@example.test' join auth.users b on b.email='atum-'||v.b||'@example.test';
select atum.ensure_direct_conversation((select id from auth.users where email='atum-alice@example.test'),(select id from auth.users where email='atum-bob@example.test'));
SQL

if (($#)); then
 files=()
 for label in "$@"; do
  [[ "$label" == *.sql ]] || label="${label}.test.sql"
  file="$root/supabase/tests/$label"
  [[ -f "$file" ]] || { echo "unknown pgTAP file: $label" >&2; exit 2; }
  files+=("$file")
 done
else
 files=("$root"/supabase/tests/*.sql)
fi

sql_errors=0
for file in "${files[@]}"; do
  if [[ "${ATUM_S2_ASSEMBLY_CERTIFY:-0}" == 1 ]]; then check_disk 6291456; else check_disk; fi
 label=$(basename "$file");out="$work/tap/$label.log"
 if ! bash "$root/scripts/run-model-policy-pgtap.sh" "$file" "${psql[@]}" -X -t -A -v ON_ERROR_STOP=1 >"$out" 2>&1; then echo "SQL_ERROR $label"; tail -40 "$out"; sql_errors=$((sql_errors+1)); continue; fi
 if grep -Eq '^not ok |Looks like you failed' "$out"; then echo "TAP_FAILURE $label"; fi
 echo "TAP_FILE $label passed=$(grep -c '^ok ' "$out" || true)"
done
tap_output="$work/all.tap"
cat "$work"/tap/*.sql.log >"$tap_output"
plans=$(grep -Ec '^1\.\.[0-9]+$' "$tap_output" || true)
planned=$(awk '/^1\.\.[0-9]+$/ { split($0, parts, /\.\./); total += parts[2] } END { print total + 0 }' "$tap_output")
passed=$(grep -c '^ok ' "$tap_output" || true)
failed=$(grep -c '^not ok ' "$tap_output" || true)
zero_plans=$(grep -c '^1\.\.0$' "$tap_output" || true)
echo "NATIVE_GENERIC_OBSERVED files=${#files[@]} plans=$plans planned=$planned passed=$passed failed=$failed zero_plans=$zero_plans sql_errors=$sql_errors"
if (( sql_errors != 0 || plans != ${#files[@]} || failed != 0 || zero_plans != 0 || passed != planned )); then
  grep -n -A5 -E '^not ok |ERROR:' "$tap_output" || true
  exit 1
fi
echo NATIVE_GENERIC_PGTAP_OK

if [[ "${ATUM_NATIVE_SCOPED_WORK_ROLLBACK:-0}" == 1 && "$migration_max" > 0686 ]]; then
  PGHOST="$data" PGPORT="$port" PGUSER=postgres PGDATABASE=postgres PSQL="$pg_bin/psql" \
    python3 "$root/scripts/scoped-work-withdrawal-race-check.py"
fi

if [[ "${ATUM_NATIVE_S1_ROOMS:-0}" == 1 ]]; then
  grep '^S1_WIRE ' "$work/tap/0672_company_agent_rooms_s1.test.sql.log" | cut -c9- > "$work/wire.json"
  (cd "$root/apps/shell" && node --experimental-strip-types --input-type=module -e "
import {readFileSync} from 'node:fs';
import {strict as assert} from 'node:assert';
import {CompanyPrivateCosViewSchema,CompanyPrivateCosEnsureAcceptedSchema} from '@atum/protocol/company-private-cos';
import {parseCompanyAgentRoomManifest,parseCompanyTurnReaders} from './src/lib/company-turn-v2.ts';
const w=JSON.parse(readFileSync(process.argv[1]));
for (const key of ['uncreated','bound','ready']) CompanyPrivateCosViewSchema.parse(w[key]);
CompanyPrivateCosEnsureAcceptedSchema.parse(w.accepted);
const manifest=parseCompanyAgentRoomManifest(w.manifest);
assert.ok(manifest);
const readers=parseCompanyTurnReaders(w.readers);
assert.equal(readers.pairState.membershipIncarnation,w.ready.pair.membershipIncarnation);
assert.equal(manifest.rooms.find(r=>r.roomKey===readers.roomKey).storageId,w.ready.binding.homeId);
console.log('PG17_SHELL_WIRE_OK');
" "$work/wire.json")
fi

if [[ -n "${ATUM_NATIVE_COMPANY_APP_CHECKOUT:-}" ]]; then
  (cd "$ATUM_NATIVE_COMPANY_APP_CHECKOUT/packages/cloud-controller"
   TEAMSPACE_NATIVE_PG_PORT="$port" TEAMSPACE_NATIVE_PSQL="$pg_bin/psql" \
     TEAMSPACE_NATIVE_PLATFORM_MODULE="$root/scripts/matrix-authority/native-company-turn-proof.mjs" \
     node node_modules/vitest/vitest.mjs run src/host-authority/company-wire.test.ts)
fi


if [[ "${ATUM_NATIVE_PGTAP_SOUL_BRIDGE:-0}" == 1 ]]; then
  (cd "$root"
   PGHOST=127.0.0.1 PGPORT="$port" PGUSER=postgres PGDATABASE=postgres ATUM_SOUL_BRIDGE_TEST_PORT="$port" ATUM_BRAIN_TEST_SOCKET="$data" \
     PYTHONPATH="$root/services/cloud-host-bridge${PYTHONPATH:+:$PYTHONPATH}" \
     "${ATUM_NATIVE_PGTAP_PYTHON:-python3}" -m pytest -q services/cloud-host-bridge/tests)
fi

if [[ "${ATUM_NATIVE_PGTAP_HTTP_SEAMS:-0}" == 1 ]]; then
  native_url="postgresql://postgres@127.0.0.1:$port/postgres"
  for seam in company-workspace company-funding company-channel-room; do
    ATUM_COMPANY_PROOF_DATABASE_URL="$native_url" node --experimental-strip-types "$root/scripts/matrix-authority/$seam-seam.mjs"
  done
  ATUM_HUMAN_USERS_PROOF_DATABASE_URL="$native_url" node --experimental-strip-types "$root/scripts/matrix-authority/human-matrix-users-seam.mjs"
  CI_DATABASE_URL="$native_url" node "$root/scripts/agent-hiring-race-check.mjs"
  ATUM_TEST_DATABASE_URL="$native_url" python3 "$root/scripts/verify-addressed-delivery-races.py"
fi
# Opt-in, two-connection locale regression against this disposable replay only.
if [[ "${ATUM_NATIVE_PGTAP_OWNER_LANGUAGE_RACE:-0}" == 1 ]]; then
  ATUM_OWNER_LANGUAGE_TEST_URL="postgresql://postgres@127.0.0.1:$port/postgres" node "$root/scripts/owner-language-race-check.mjs"
fi
# Two-session app registration races share only this disposable cluster.
if [[ "${ATUM_NATIVE_PGTAP_APP_INTAKE_RACE:-0}" == 1 ]]; then
  node "$root/scripts/app-intake-race-check.mjs" "$port"
fi
printf 'NATIVE_GENERIC_CLUSTER_KIB=%s\n' "$(du -sk "$data" | cut -f1)"

if [[ "${ATUM_NATIVE_PGTAP_OWNER_LANGUAGE_ROLLBACK:-0}" == 1 ]]; then
  [[ "$migration_max" == 0441 ]] || { echo 'locale rollback requires max=0441'; exit 2; }
  "${psql[@]}" -f "$root/supabase/rollbacks/0441_owner_language.down.sql"
  [[ "$("${psql[@]}" -Atc "select p.prosrc=b.body from pg_proc p cross join public.owner_language_apple_predecessor b
    where p.oid='atum_private.operator_erase_account_provider_location_state(uuid)'::regprocedure")" == t ]] || exit 1
  echo OWNER_LANGUAGE_APPLE_ROLLBACK_BODY_OK
  "${psql[@]}" -f "$root/supabase/migrations/0441_owner_language.sql"
  echo OWNER_LANGUAGE_APPLE_REAPPLY_OK
fi

if [[ "${ATUM_NATIVE_COMPANY_USAGE_PROOF:-0}" == 1 ]]; then
 (cd "$root"; PGHOST=127.0.0.1 PGPORT="$port" PGUSER=postgres PGDATABASE=postgres PYTHONPATH="$root/services/gateway" "${ATUM_NATIVE_PGTAP_PYTHON:-python3}" scripts/test-company-usage-single-charge-native.py)
fi

# L4 cross-system test shares only this disposable, fully replayed cluster.
if [[ "${ATUM_NATIVE_COMPANY_HIRE_ASSEMBLY:-0}" == 1 ]]; then
 (cd "$root"
  ATUM_STORE_TEST_DSN="postgres://postgres@127.0.0.1:$port/postgres?sslmode=disable" \
   node node_modules/vitest/vitest.mjs run --config services/marketplace/vitest.company-hire-assembly.config.mts)
fi

# Two-session hire race uses only this harness's disposable cluster.
if [[ "${ATUM_NATIVE_COMPANY_HIRE_RACE:-0}" == 1 ]]; then
 ATUM_NATIVE_PGTAP_PORT="$port" PSQL="$pg_bin/psql" python3 "$root/scripts/company-hire-race-check.py"
fi

# Optional S1 check against the same fully migrated, disposable cluster.
if [[ "${ATUM_NATIVE_MODEL_KEY_STOP:-0}" == 1 ]]; then
 (cd "$root"
  PYTHONPATH="$root/services/gateway" "${G6_PYTHON:-python3}" -B scripts/test-model-key-stop-native.py "$data" "$port")
fi
