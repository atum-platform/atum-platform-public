#!/usr/bin/env bash
set -euo pipefail

# Proves 0195 converges both permissible histories: a held database containing
# 0173 service records, and a fresh reset in which 0173 was never installed.
pg_bin="${PG_BIN:-/opt/homebrew/opt/postgresql@17/bin}"
port="${ATUM_TEAM_SPACE_T1_TEST_PORT:-55440}"
repo_root="$(cd "$(dirname "$0")/.." && pwd)"
data_root="$(mktemp -d "${TMPDIR:-/tmp}/atum-team-space-t1.XXXXXX")"

cleanup() {
  "$pg_bin/pg_ctl" -D "$data_root/data" -m fast stop >/dev/null 2>&1 || true
  rm -rf "$data_root"
}
trap cleanup EXIT INT TERM

if "$pg_bin/pg_isready" -h 127.0.0.1 -p "$port" >/dev/null 2>&1; then
  echo "refusing occupied PostgreSQL port $port" >&2
  exit 1
fi

"$pg_bin/initdb" -D "$data_root/data" -A trust --no-locale -E UTF8 >/dev/null
"$pg_bin/pg_ctl" -D "$data_root/data" -o "-h 127.0.0.1 -p $port -c timezone=UTC" -w start >/dev/null
psql=("$pg_bin/psql" -X -q -h 127.0.0.1 -p "$port" -v ON_ERROR_STOP=1)
"${psql[@]}" -d postgres -f "$repo_root/scripts/cloud-native-bootstrap.sql" >/dev/null

apply_through_0194() {
  local database="$1" skip_0173="$2" migration name filtered
  for migration in "$repo_root"/supabase/migrations/[0-9][0-9][0-9][0-9]_*.sql; do
    name="$(basename "$migration")"
    [[ "${name:0:4}" > 0194 ]] && continue
    [[ "$skip_0173" == true && "$name" == 0173_company_service_custody.sql ]] && continue
    if [[ "$name" == 0013_specialist_turn_dispatch.sql ]]; then
      filtered="$data_root/$database-0013.sql"
      sed '/^create extension if not exists pg_net /d; /^create extension if not exists pg_cron;/d' "$migration" >"$filtered"
      migration="$filtered"
    fi
    "${psql[@]}" -d "$database" -1 -f "$migration" >/dev/null
  done
}

"${psql[@]}" -d postgres -c 'create database team_space_held template postgres' >/dev/null
"${psql[@]}" -d postgres -c 'create database team_space_fresh template postgres' >/dev/null
apply_through_0194 team_space_held false
apply_through_0194 team_space_fresh true

# Seed held 0173 provider state through its own APIs, including two retained
# room-registry rows and a device row that must be archived before authority is
# withdrawn.
"${psql[@]}" -d team_space_held <<'SQL' >/dev/null
select set_config('t1.issuer','https://held-t1.invalid/',false);
select set_config('t1.owner',atum.matrix_resolve_principal(current_setting('t1.issuer'),'held-owner')->>'principal',false);
select set_config('t1.company',(atum.company_workspace_command(current_setting('t1.owner')::uuid,'create',null,
  jsonb_build_object('requestId','11111111-1111-4111-8111-111111111111','displayName','Held T1'))#>>'{company,id}'),false);
select set_config('t1.controller',gen_random_uuid()::text,false);
insert into atum_private.cloud_controllers(id) values(current_setting('t1.controller')::uuid);
insert into atum_private.cloud_controller_credentials(controller,digest)
  values(current_setting('t1.controller')::uuid,repeat('a',64));
select atum.company_room_service_assign(current_setting('t1.company')::uuid,'manager',current_setting('t1.issuer'),
  'HELDMANAGER','@held-manager:matrix.invalid',current_setting('t1.controller')::uuid);
select atum.company_room_service_assign(current_setting('t1.company')::uuid,'cos',current_setting('t1.issuer'),
  'HELDCOS','@held-cos:matrix.invalid',current_setting('t1.controller')::uuid);
select atum.company_service_hosting_set(current_setting('t1.company')::uuid,true);
select atum.company_service_assignments(current_setting('t1.controller')::uuid,repeat('a',64));
SQL

"${psql[@]}" -d team_space_held -1 -f "$repo_root/supabase/migrations/0195_team_space_channel_manager_convergence.sql" >/dev/null
"${psql[@]}" -d team_space_fresh -1 -f "$repo_root/supabase/migrations/0195_team_space_channel_manager_convergence.sql" >/dev/null

held_archive_count="$("${psql[@]}" -d team_space_held -Atc "select count(*) from atum_private.team_space_legacy_service_records where source in ('0173:hosting','0173:device')")"
held_rooms="$("${psql[@]}" -d team_space_held -Atc 'select count(*) from atum_private.company_room_services')"
held_callable="$("${psql[@]}" -d team_space_held -Atc "select count(*) from pg_proc where oid in (to_regprocedure('atum.company_service_hosting_set(uuid,boolean)'),to_regprocedure('atum.company_service_assignments(uuid,text)'))")"
fresh_archive_table="$("${psql[@]}" -d team_space_fresh -Atc "select to_regclass('atum_private.team_space_legacy_service_records') is not null")"
fresh_callable="$("${psql[@]}" -d team_space_fresh -Atc "select count(*) from pg_proc where oid in (to_regprocedure('atum.company_service_hosting_set(uuid,boolean)'),to_regprocedure('atum.company_service_assignments(uuid,text)'))")"

[[ "$held_archive_count" -ge 2 ]] || { echo "held 0173 evidence was not archived: $held_archive_count" >&2; exit 1; }
[[ "$held_rooms" == 2 ]] || { echo "held room registry was not retained: $held_rooms" >&2; exit 1; }
[[ "$held_callable" == 0 && "$fresh_callable" == 0 ]] || { echo 'legacy callable authority survived convergence' >&2; exit 1; }
[[ "$fresh_archive_table" == t ]] || { echo 'fresh lineage did not converge to legacy evidence table' >&2; exit 1; }
echo "TEAM_SPACE_T1_CONVERGENCE_OK held_archive=$held_archive_count held_rooms=$held_rooms fresh_archive_table=$fresh_archive_table"
