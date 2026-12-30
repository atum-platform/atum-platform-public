#!/usr/bin/env bash
set -euo pipefail
# Real PostgreSQL replay plus cloud pgTAP, independent of the shared database.
# Supabase auth/storage scaffolding and legacy cron are supplied explicitly;
# no outbound HTTP or scheduled job executes in this native test environment.
pg_bin="${PG_BIN:-/opt/homebrew/opt/postgresql@17/bin}"
cloud_port="${ATUM_CLOUD_TEST_PORT:-55438}"
cloud_db_user="$(id -un)"
repo_root="$(cd "$(dirname "$0")/.." && pwd)"
available_kib=$(df -k /System/Volumes/Data | awk 'NR==2 {print $4}')
# Owner-authorized G12 focused lane uses the explicit 2.5 GiB stop threshold.
minimum_kib=8388608
[[ "${ATUM_CLOUD_TEST_ONLY:-}" != 0488_host_image_upgrade ]] || minimum_kib=2621440
[[ "${ATUM_CLOUD_TEST_ONLY:-}" != 0564_daily_cap_unlimited_default ]] || minimum_kib=5242880
[[ "${ATUM_CLOUD_TEST_ONLY:-}" != prod_held_safe ]] || minimum_kib=7340032
[[ "${ATUM_CLOUD_TEST_ONLY:-}" != s2_postmove_assembly ]] || minimum_kib=5242880
[[ "${ATUM_CLOUD_TEST_ONLY:-}" != 0483_host_selection_fallback_marker ]] || minimum_kib=5242880
[[ "${ATUM_CLOUD_TEST_ONLY:-}" != 0482_host_google_witness ]] || minimum_kib=5242880
[[ "${ATUM_CLOUD_TEST_ONLY:-}" != 0455_agent_runtime_fence && "${ATUM_CLOUD_TEST_ONLY:-}" != 0457_hermes_usage_ledger && "${ATUM_CLOUD_TEST_ONLY:-}" != s2_lineage_assembly ]] || minimum_kib=2621440
[[ "${ATUM_CLOUD_TEST_ONLY:-}" != 0466_agent_ratelimit_receipt ]] || minimum_kib=7340032
# 0632 is one additive column on a focused replay; same 2.5 GiB floor as the G12 lane.
[[ "${ATUM_CLOUD_TEST_ONLY:-}" != 0632_hermes_counter_evidence ]] || minimum_kib=2621440
[[ "${ATUM_CLOUD_TEST_ONLY:-}" != 0474_hermes_model_key ]] || minimum_kib=7340032
[[ "${ATUM_CLOUD_TEST_ONLY:-}" != 0468_hermes_gateway_refill ]] || minimum_kib=7340032
[[ "${ATUM_CLOUD_TEST_ONLY:-}" != billing_login_held ]] || minimum_kib=5242880
# 0487 uses the same disposable billing/held replay and 5 GiB per-suite floor.
if [[ "${ATUM_CLOUD_TEST_ONLY:-}" == prod_held_safe && "${ATUM_CLOUD_TEST_MAX:-}" == 0487 ]]; then minimum_kib=5242880; fi
[[ "${ATUM_CLOUD_TEST_ONLY:-}" != 0588_identity_forward_drive_shares ]] || minimum_kib=4194304
(( available_kib >= minimum_kib )) || { echo "DISK_GUARD below $minimum_kib KiB"; exit 3; }
if [[ "${ATUM_CLOUD_TEST_ONLY:-}" == billing_login_held && "${ATUM_CLOUD_TEST_HISTORY:-}" != held ]]; then
  echo 'billing_login_held requires ATUM_CLOUD_TEST_HISTORY=held' >&2; exit 2
fi
cloud_data="$(mktemp -d "${TMPDIR:-/tmp}/atum-cloud-pg.XXXXXX")"
prod_data=""
cleanup() {
  if [[ -n "$prod_data" && -d "$prod_data" ]]; then
    "$pg_bin/pg_ctl" -D "$prod_data/data" -m fast stop >/dev/null 2>&1 || true
    python3 -c 'import shutil,sys; shutil.rmtree(sys.argv[1])' "$prod_data"
  fi
  if [[ -d "$cloud_data" ]]; then
    "$pg_bin/pg_ctl" -D "$cloud_data/data" -m fast stop >/dev/null 2>&1 || true
    python3 -c 'import shutil,sys; shutil.rmtree(sys.argv[1])' "$cloud_data"
  fi
}
trap cleanup EXIT INT TERM
if "$pg_bin/pg_isready" -h 127.0.0.1 -p "$cloud_port" >/dev/null 2>&1; then
  echo "refusing occupied PostgreSQL port $cloud_port" >&2; exit 1
fi
export LC_ALL=C
"$pg_bin/initdb" -D "$cloud_data/data" -A trust --no-locale -E UTF8 >/dev/null
# UTC as in CI's Supabase database: a test that formats local time with a literal "Z"
# (0173's session expiry) must not depend on this machine's time zone.
"$pg_bin/pg_ctl" -D "$cloud_data/data" -o "-h 127.0.0.1 -p $cloud_port -c timezone=UTC" -w start >"$cloud_data/start.log"
psql=("$pg_bin/psql" -X -q -h 127.0.0.1 -p "$cloud_port" -d postgres -v ON_ERROR_STOP=1)
"${psql[@]}" -f "$repo_root/scripts/cloud-native-bootstrap.sql" >"$cloud_data/bootstrap.log"
cloud_max="${ATUM_CLOUD_TEST_MAX:-0334}"
cloud_test_only="${ATUM_CLOUD_TEST_ONLY:-}"
cloud_test_repeat="${ATUM_CLOUD_TEST_REPEAT:-1}"
terra_late_apply="${ATUM_TERRA_LATE_APPLY:-1}"
[[ "$cloud_test_repeat" =~ ^[1-9][0-9]{0,2}$ ]] && [[ "$cloud_test_repeat" -le 100 ]] \
  || { echo "ATUM_CLOUD_TEST_REPEAT must be an integer from 1 to 100" >&2; exit 1; }
board_welcome_up=""
board_welcome_down=""
board_extensions_up=""
board_extensions_down=""
if [[ "$cloud_max" > 0342 ]]; then
  board_welcome_up=",0343"
  board_welcome_down="0343,"
fi
if [[ "$cloud_max" > 0347 ]]; then
  board_extensions_up=",0348"
  board_extensions_down="0348,"
fi
if [[ "$cloud_max" > 0350 ]]; then
  board_extensions_up="${board_extensions_up},0351"
  board_extensions_down="0351,${board_extensions_down}"
fi
run_brief_proof_sql() {
  local suite="$1"
  "${psql[@]}" -At -f "$repo_root/scripts/sql/$suite.pgtap.sql" >"$cloud_data/$suite.log" 2>&1 || {
    cat "$cloud_data/$suite.log" >&2; exit 1;
  }
  cat "$cloud_data/$suite.log"
  if grep -Eq '^not ok|Looks like you|^ERROR:' "$cloud_data/$suite.log"; then exit 1; fi
  grep -q '^ok ' "$cloud_data/$suite.log" || exit 1
}
cloud_count=0
if [[ "$cloud_test_only" == 0443_owner_model* ]]; then
  "${psql[@]}" -c 'create table public.o0_replayed_migrations(version text primary key)'
fi
migrations=("$repo_root"/supabase/migrations/[0-9][0-9][0-9][0-9]_*.sql)
if [[ "$cloud_test_only" == 0436_nhat_thuc_terra && "$cloud_max" > 0436 && "$terra_late_apply" == 1 ]]; then
  # Production already has 0437/0438. Prove the actual late-apply order.
  ordered=()
  for migration in "${migrations[@]}"; do
    [[ "$(basename "$migration")" == 0436_nhat_thuc_terra.sql ]] || ordered+=("$migration")
  done
  migrations=("${ordered[@]}" "$repo_root/supabase/migrations/0436_nhat_thuc_terra.sql")
fi
# Production's held set comes from a profile, never from a list in this file
# (scripts/held-history/README.md). The four held-history suites below were written against the
# 2026-11-18 capture, so that profile is their default; HELD_PROFILE selects another.
held_set=""
if [[ "${ATUM_CLOUD_TEST_HISTORY:-full}" == held ]]; then
  held_set=" $(python3 "$repo_root/scripts/held-history/profile.py" \
    --profile "${HELD_PROFILE:-$repo_root/scripts/held-history/legacy-0516-held-profile.json}" held | tr '\n' ' ')"
fi
for migration in "${migrations[@]}"; do
  if [[ "$cloud_test_only" == 0466_agent_ratelimit_receipt || "$cloud_test_only" == 0474_hermes_model_key || "$cloud_test_only" == s2_postmove_assembly || "$cloud_test_only" == 0483_host_selection_fallback_marker ]]; then
    (( $(df -k /System/Volumes/Data | awk 'NR==2 {print $4}') >= 5242880 )) || { echo DISK_GUARD; exit 3; }
  fi
  name="$(basename "$migration")"
  if [[ "$name" == 0488_host_image_upgrade.sql && "$cloud_test_only" == 0488_host_image_upgrade ]]; then
    "${psql[@]}" -c 'create role atum_host_bridge nologin noinherit'
  fi
  if [[ "$name" == 0487_private_helper_execute.sql && ( "$cloud_test_only" == prod_held_safe || "$cloud_test_only" == billing_login_held ) ]]; then
    "${psql[@]}" -c "create table public.helper_0487_before as select oid,pg_get_functiondef(oid) definition,proowner,proacl from pg_proc where prokind='f'"
  fi
  if [[ "$cloud_test_only" == prod_held_safe || "$cloud_test_only" == billing_login_held || "$cloud_test_only" == 0488_host_image_upgrade || "$cloud_test_only" == 0564_daily_cap_unlimited_default ]]; then
    replay_floor=5242880
    [[ "$cloud_test_only" != 0488_host_image_upgrade ]] || replay_floor=2621440
    (( $(df -k /System/Volumes/Data | awk 'NR==2 {print $4}') >= replay_floor )) || { echo DISK_GUARD; exit 3; }
    # A held migration is skipped, except the one this suite exists to apply.
    if [[ "$held_set" == *" ${name:0:4} "* && "${cloud_test_only:0:4}" != "${name:0:4}" ]]; then continue; fi
  fi
  [[ "${name:0:4}" > "$cloud_max" ]] && continue
  # O0 isolation rehearses 0443 + its checker successor. Unrelated 0444
  # changes financial writers and requires native homes absent in held history.
  if [[ "$cloud_test_only" == 0443_owner_model* && "${name:0:4}" == 0444 ]]; then continue; fi
  if [[ "$cloud_test_only" == 0443_owner_model_held ]]; then
    case "${name:0:4}" in 0428|0429|0430|0432|0439|0440|0441|0442|0444) continue;; esac
  elif [[ "$cloud_test_only" == 0443_owner_model_apple ]]; then
    case "${name:0:4}" in 0404|0441|0442) continue;; esac
  fi
  if [[ "$cloud_test_only" == 0443_owner_model_read_model && "${name:0:4}" == 0404 ]]; then
    "${psql[@]}" -1 -f "$migration" >"$cloud_data/0404.log" 2>&1 || { cat "$cloud_data/0404.log"; exit 1; }
    "${psql[@]}" -c "insert into public.o0_replayed_migrations values('0404')"
    cloud_count=$((cloud_count+1))
    continue
  fi
  # The profile contract proves production's actual history without held authority.
  if [[ "$cloud_test_only" == 0449_owner_model_company_agents || "$cloud_test_only" == 0443_owner_model* || "$cloud_test_only" == 0432_company_cos_profiles || "$cloud_test_only" == 0442_company_agent_full_power ]]; then
    case "${name:0:4}" in 0074|0173|0190|0191|0192|0193|0202|0254|0261|0272|0404) continue;; esac
  fi
  if [[ "$name" == 0449_owner_model_company_agents.sql && "$cloud_test_only" == 0449_owner_model_company_agents ]]; then
    "${psql[@]}" -c 'create table public.o2_personal_parity(snapshot jsonb,tombstones integer)'
    if [[ "${ATUM_O2_INVENTORY:-0}" == 1 ]]; then
      PGHOST=127.0.0.1 PGPORT="$cloud_port" PGDATABASE=postgres python3 "$repo_root/scripts/owner-model-inventory.py" --psql "$pg_bin/psql" --artifact "${ATUM_O2_INVENTORY_DIR:?set an external inventory directory}/catalog.json" ${ATUM_O2_INVENTORY_WRITE:+--write}
    fi
    "${psql[@]}" -At -f "$repo_root/scripts/sql/owner-model-o2-personal-parity.sql" >"$cloud_data/o2-personal-parity.log" 2>&1 || { cat "$cloud_data/o2-personal-parity.log"; exit 1; }
    cat "$cloud_data/o2-personal-parity.log"
    if grep -Eq '^not ok|Looks like you|^ERROR:' "$cloud_data/o2-personal-parity.log"; then exit 1; fi
    "${psql[@]}" -c "create table public.o2_pre_functions as select p.oid::regprocedure::text signature,p.prosrc from pg_proc p join pg_namespace n on n.oid=p.pronamespace where n.nspname in ('atum','atum_private') and p.prokind in ('f','p')"
  fi
  if [[ "$name" == 0421_morning_brief_open_originals.sql && "$cloud_test_only" == 0421_morning_brief_open_originals ]]; then
    # Capture the actual replayed pre-state, not a historical source copy or hash literal.
    "${psql[@]}" -c "create table public.brief_0421_pre_functions as
      select p.oid::regprocedure::text as signature, p.prosrc as body,
        pg_get_functiondef(p.oid) as definition, md5(p.prosrc) as body_md5,
        md5(pg_get_functiondef(p.oid)) as definition_md5
      from pg_proc p where p.oid in (
        'atum_private.ensure_default_routines(uuid)'::regprocedure,
        'atum_private.morning_brief_zone_reconcile(uuid,text)'::regprocedure,
        'atum_private.morning_brief_v5_write_guard()'::regprocedure)"
    echo 'BRIEF_0421_DEFAULTS phase=pre'
    run_brief_proof_sql 0421_default_routines
  fi
  if [[ "$name" == 0431_openrouter_picker_catalog.sql && "$cloud_test_only" == 0431_openrouter_picker_catalog ]]; then
    "${psql[@]}" -f "$repo_root/scripts/sql/0431-snapshot-visibility-fixture.sql" >"$cloud_data/snapshot-fixture.log" 2>&1 || { cat "$cloud_data/snapshot-fixture.log"; exit 1; }
    "${psql[@]}" -c "create table public.openrouter_pre_0431 as select
      (select jsonb_agg(to_jsonb(p)) from atum_private.matrix_model_policy p) policy,
      (select jsonb_agg(to_jsonb(c) order by alias) from atum_private.matrix_model_catalog c) models,
      (select jsonb_agg(to_jsonb(d)) from atum_private.cloud_dispatch_policy d) dispatch,
      (select jsonb_agg(to_jsonb(c)) from atum_private.company_funding_policy c) company,
      (select jsonb_agg(to_jsonb(g) order by token_digest) from atum_private.cloud_model_grants g) grants"
  fi
  if [[ "$name" == 0432_company_cos_profiles.sql && "$cloud_test_only" == 0432_company_cos_profiles ]]; then
    "${psql[@]}" -f "$repo_root/scripts/sql/company-cos-profile-pre0432.sql" >"$cloud_data/profile-pre.log" 2>&1 || { cat "$cloud_data/profile-pre.log"; exit 1; }
  fi
  if [[ "$name" == 0442_company_agent_full_power.sql && "$cloud_test_only" == 0442_company_agent_* ]]; then
    # A sibling prerequisite can be rehearsed without copying/editing its worktree.
    if [[ -n "${ATUM_COMPANY_AGENT_PRE0441:-}" ]]; then
      if [[ -e "$repo_root/supabase/migrations/0441_owner_language.sql" ]]; then
        echo '0441 exists in assembly; omit ATUM_COMPANY_AGENT_PRE0441'; exit 1
      fi
      "${psql[@]}" -f "$ATUM_COMPANY_AGENT_PRE0441" >"$cloud_data/0441.log" 2>&1 || { cat "$cloud_data/0441.log"; exit 1; }
    fi
    "${psql[@]}" -c "create table public.fp_predecessors_before as
      select p.oid::regprocedure::text signature,p.prosrc body,
        (select jsonb_agg(to_jsonb(a) order by grantee,privilege_type)
          from aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a) acl
      from pg_proc p where p.oid in (
        to_regprocedure('atum.cloud_controller_assignments(uuid,text,bigint)'),
        to_regprocedure('atum.company_private_cos_controller(uuid,text,uuid,text,jsonb)'),
        to_regprocedure('atum_private.company_private_cos_controller_pre_0404(uuid,text,uuid,text,jsonb)'),
        to_regprocedure('atum.company_ai_agent(uuid,text,uuid,jsonb)'),
        to_regprocedure('atum.agent_home_erase(uuid,uuid,jsonb)'),
        to_regprocedure('atum.cloud_model_grant_check(text,uuid,text)'),
        to_regprocedure('atum.matrix_store_cloud_model_binding(text,uuid,text)'))"
    "${psql[@]}" -Atc "select signature||' md5='||md5(body) from public.fp_predecessors_before order by signature"
    # 0432 may be held in production: native activation must refuse that history.
    cat >"$cloud_data/profile-missing.sql" <<SQL
begin;
alter table atum_private.company_ai_agents rename column profile_revision to held_profile_revision;
\i $migration
SQL
    if "${psql[@]}" -f "$cloud_data/profile-missing.sql" >"$cloud_data/profile-missing.log" 2>&1; then
      echo '0442 accepted absent 0432 capability'; exit 1
    fi
    grep -q '0442 predecessor missing: apply 0432' "$cloud_data/profile-missing.log" || { cat "$cloud_data/profile-missing.log"; exit 1; }
    echo COMPANY_AGENT_HELD_0432_REFUSED

  fi
  if [[ "$name" == 0442_company_agent_full_power.sql && "$cloud_test_only" == 0442_company_agent_full_power ]]; then
    "${psql[@]}" -c "create table public.fp_assignments_before as select prosrc body from pg_proc
      where oid='atum.cloud_controller_assignments(uuid,text,bigint)'::regprocedure"
    "${psql[@]}" -f "$repo_root/scripts/sql/company-agent-pre0442.sql"
    cat >"$cloud_data/drift.sql" <<SQL
begin;
create or replace function atum.cloud_model_grant_check(p_token_digest text,p_controller uuid,p_credential_digest text) returns jsonb
language sql as 'select null::jsonb';
\i $migration
SQL
    if "${psql[@]}" -f "$cloud_data/drift.sql" >"$cloud_data/drift.log" 2>&1; then
      echo '0442 accepted predecessor drift'; exit 1
    fi
    grep -q '0442 predecessor drift' "$cloud_data/drift.log" || { cat "$cloud_data/drift.log"; exit 1; }
    echo 'COMPANY_AGENT_PREDECESSOR_DRIFT_REFUSED'
    cat >"$cloud_data/assignments-drift.sql" <<SQL
begin;
create or replace function atum.cloud_controller_assignments(p_controller uuid,p_credential_digest text,p_after bigint default null) returns jsonb
language sql as 'select null::jsonb';
\i $migration
SQL
    if "${psql[@]}" -f "$cloud_data/assignments-drift.sql" >"$cloud_data/assignments-drift.log" 2>&1; then
      echo '0442 accepted assignments predecessor drift'; exit 1
    fi
    grep -q '0442 predecessor drift: cloud_controller_assignments' "$cloud_data/assignments-drift.log" || { cat "$cloud_data/assignments-drift.log"; exit 1; }
    echo 'COMPANY_AGENT_ASSIGNMENTS_DRIFT_REFUSED'
  fi
  if [[ "$name" == 0436_nhat_thuc_terra.sql && "$cloud_test_only" == 0436_nhat_thuc_terra ]]; then
    if [[ "$cloud_max" > 0436 && "$terra_late_apply" == 1 ]]; then
      "${psql[@]}" -c "create view public.terra_late_state as select
        (select jsonb_agg(jsonb_build_array(p.oid,pg_get_functiondef(p.oid)) order by p.oid)
          from pg_proc p join pg_namespace n on n.oid=p.pronamespace
          where n.nspname in ('atum','atum_private') and p.prokind='f') functions,
        (select jsonb_agg(to_jsonb(t)) from atum.cloud_trial_offers t) offers,
        (select jsonb_agg(to_jsonb(t)) from atum.cloud_trials t) trials,
        (select jsonb_agg(to_jsonb(t)) from atum.cloud_wallet_funding t) funding,
        (select jsonb_agg(to_jsonb(t)) from atum_private.cloud_compute_billing_settings t) compute;
        create table public.terra_late_before as select * from public.terra_late_state"
    fi
    # Prove a real predecessor grant is stopped rather than reinterpreted under
    # Terra. Keep the seeded upgrade isolated from the main replay/test fixture.
    terra_guard_db="nhat_thuc_terra_grant_upgrade"
    "${psql[@]}" -c "create database $terra_guard_db template postgres"
    terra_guard_psql=("$pg_bin/psql" -X -q -h 127.0.0.1 -p "$cloud_port" -d "$terra_guard_db" -v ON_ERROR_STOP=1)
    "${terra_guard_psql[@]}" -c 'delete from atum_private.cloud_dispatch_policy'
    "${terra_guard_psql[@]}" -1 -f "$repo_root/scripts/cloud-file-test-fixture.sql" \
      >"$cloud_data/0436-grant-fixture.log" 2>&1 || { cat "$cloud_data/0436-grant-fixture.log" >&2; exit 1; }
    "${terra_guard_psql[@]}" -c "update atum_private.cloud_dispatch_policy set
      aliases='[\"default\",\"nguyet-thuc\",\"nhat-thuc\"]'::jsonb,
      model_ceiling_micro_protons=43514496000"
    [[ "$("${terra_guard_psql[@]}" -Atc "select count(*) from atum_private.cloud_model_grants
      where model_source='atum' and stopped_at is null
        and model_policy_digest='08310d288546bac9e6ef43fcce0481a17ef3cd762791c71e7dfe6a1c3bcc615c'")" -gt 0 ]] || {
      echo "0436 grant fixture created no predecessor grant" >&2; exit 1;
    }
    "${terra_guard_psql[@]}" -1 -f "$migration" >"$cloud_data/0436-grant-upgrade.log" 2>&1 || {
      cat "$cloud_data/0436-grant-upgrade.log" >&2; exit 1;
    }
    [[ "$("${terra_guard_psql[@]}" -Atc "select count(*) from atum_private.cloud_model_grants
      where model_source='atum' and stopped_at is not null
        and model_policy_digest='08310d288546bac9e6ef43fcce0481a17ef3cd762791c71e7dfe6a1c3bcc615c'")" -gt 0 ]] || {
      echo "0436 did not stop the predecessor grant" >&2; exit 1;
    }
    "${psql[@]}" -c "drop database $terra_guard_db"
    echo "CLOUD_NHAT_THUC_TERRA_GRANT_ROTATION_OK predecessor=stopped successor=remint"
  fi
  # pg_net and pg_cron aren't Homebrew extensions. Only their two CREATE
  # EXTENSION statements are omitted; their inert seams above are explicit.
  if [[ "$name" == 0013_specialist_turn_dispatch.sql ]]; then
    sed '/^create extension if not exists pg_net /d; /^create extension if not exists pg_cron;/d' "$migration" >"$cloud_data/0013.sql"
    migration="$cloud_data/0013.sql"
  fi
  if [[ "$name" == 0168_cloud_local_preference.sql ]]; then
    "${psql[@]}" -c 'create database local_preference_upgrade template postgres'
    "${psql[@]}" -d local_preference_upgrade -f "$repo_root/scripts/cloud-local-preference-upgrade.sql" >"$cloud_data/upgrade.log" 2>&1
    "${psql[@]}" -d local_preference_upgrade -1 -f "$migration" >>"$cloud_data/upgrade.log" 2>&1
    if ! "${psql[@]}" -d local_preference_upgrade -At -f "$repo_root/scripts/cloud-local-preference-upgrade-check.sql" >>"$cloud_data/upgrade.log" 2>&1; then
      cat "$cloud_data/upgrade.log" >&2; exit 1
    fi
    tail -1 "$cloud_data/upgrade.log"
    "${psql[@]}" -c 'drop database local_preference_upgrade'
  fi
  if [[ "$name" == 0242_managed_model_lineup_policy.sql ]]; then
    # Prove both forward refusal paths against the exact 0241 predecessor in
    # disposable clones: neither a live provider grant nor an accepted owner
    # choice may be silently reinterpreted by the new policy map.
    for scenario in live_grant accepted_choice; do
      guard_db="model_lineup_forward_${scenario}"
      "${psql[@]}" -c "create database $guard_db template postgres"
      guard_psql=("$pg_bin/psql" -X -q -h 127.0.0.1 -p "$cloud_port" -d "$guard_db" -v ON_ERROR_STOP=1)
      "${guard_psql[@]}" -1 -f "$repo_root/scripts/cloud-file-test-fixture.sql" \
        >"$cloud_data/${guard_db}-fixture.log" 2>&1 || {
          cat "$cloud_data/${guard_db}-fixture.log" >&2; exit 1;
        }
      expected='0242: live model grant exists'
      if [[ "$scenario" == accepted_choice ]]; then
        "${guard_psql[@]}" -c "update atum_private.cloud_model_grants set stopped_at=clock_timestamp();
          insert into atum_private.matrix_model_choices(owner,agent,revision,model,effort,policy_digest)
          select owner_principal,principal,1,'nguyet-thuc','medium',
            '53c77b31c774170dddd8f94561651d786dced5b0d7b743d9fb92d3f68b6d4e03'
          from atum.assistants order by created_at limit 1" \
          >"$cloud_data/${guard_db}-state.log" 2>&1 || {
            cat "$cloud_data/${guard_db}-state.log" >&2; exit 1;
          }
        expected='0242: accepted model choice exists'
      fi
      if "${guard_psql[@]}" -1 -f "$migration" >"$cloud_data/${guard_db}-migration.log" 2>&1; then
        echo "0242 accepted forbidden forward state: $scenario" >&2; exit 1
      fi
      if ! grep -q "$expected" "$cloud_data/${guard_db}-migration.log"; then
        cat "$cloud_data/${guard_db}-migration.log" >&2; exit 1
      fi
      "${psql[@]}" -c "drop database $guard_db"
    done
    echo "CLOUD_MODEL_LINEUP_FORWARD_GUARDS_OK live_grant=refused accepted_choice=refused"
  fi
  if [[ "$name" == 0276_team_space_offboarding.sql ]]; then
    # Pre-0276 production shape: both removals are already fully reconciled at the
    # current generation, so ordinary work would never revisit them. The mapped person
    # must be re-planned; the never-mapped/unacknowledged person has nothing to ban.
    "${psql[@]}" -1 -c "
      insert into atum.principals(id,kind) values
        ('27600000-0000-4000-8000-000000000001','human'),
        ('27600000-0000-4000-8000-000000000002','human'),
        ('27600000-0000-4000-8000-000000000003','human'),
        ('27600000-0000-4000-8000-000000000006','human'),
        ('27600000-0000-4000-8000-000000000004','organization');
      insert into atum.principal_identities(issuer,subject,principal) values
        ('https://repair-0276.invalid','REPAIROWNER','27600000-0000-4000-8000-000000000001'),
        ('https://repair-0276.invalid','REPAIRMAPPED','27600000-0000-4000-8000-000000000002'),
        ('https://repair-0276.invalid','REPAIRUNMAPPED','27600000-0000-4000-8000-000000000003'),
        ('https://repair-0276.invalid','REPAIRREMOVED','27600000-0000-4000-8000-000000000006');
      insert into atum_private.human_matrix_users(principal,issuer,mas_user,matrix_user) values
        ('27600000-0000-4000-8000-000000000001','https://repair-0276.invalid','REPAIROWNER','@repair-owner:repair-0276.invalid'),
        ('27600000-0000-4000-8000-000000000002','https://repair-0276.invalid','REPAIRMAPPED','@repair-mapped:repair-0276.invalid');
      insert into atum_private.company_workspaces(principal,issuer,display_name,created_by,generation) values
        ('27600000-0000-4000-8000-000000000004','https://repair-0276.invalid','0276 repair fixture',
         '27600000-0000-4000-8000-000000000001',7);
      insert into atum_private.company_memberships(company,member,role,state,invited_by,accepted_at) values
        ('27600000-0000-4000-8000-000000000004','27600000-0000-4000-8000-000000000001','admin','active',
         '27600000-0000-4000-8000-000000000001',clock_timestamp()),
        ('27600000-0000-4000-8000-000000000004','27600000-0000-4000-8000-000000000002','member','revoking',
         '27600000-0000-4000-8000-000000000001',clock_timestamp()),
        ('27600000-0000-4000-8000-000000000004','27600000-0000-4000-8000-000000000003','member','revoking',
         '27600000-0000-4000-8000-000000000001',clock_timestamp()),
        ('27600000-0000-4000-8000-000000000004','27600000-0000-4000-8000-000000000006','member','removed',
         '27600000-0000-4000-8000-000000000001',clock_timestamp());
      insert into atum_private.company_channels(id,company,display_name,state,created_by) values
        ('27600000-0000-4000-8000-000000000005','27600000-0000-4000-8000-000000000004','Repair room','active',
         '27600000-0000-4000-8000-000000000001');
      insert into atum_private.company_member_removal_channels(company,member,channel) values
        ('27600000-0000-4000-8000-000000000004','27600000-0000-4000-8000-000000000006',
         '27600000-0000-4000-8000-000000000005');
      update atum_private.company_channel_rooms set create_attempted=true,
        room='!repair:repair-0276.invalid',room_digest=repeat('2',64),policy_witness=repeat('3',64),
        reconciled_authority_generation=7,reconciled_channel_generation=1,reconciled_manager_epoch=1,
        reconciled_channel_state='active',
        reconciled_members=array['27600000-0000-4000-8000-000000000001'::uuid],
        reconciled_exclusions=array['27600000-0000-4000-8000-000000000002'::uuid,
          '27600000-0000-4000-8000-000000000003'::uuid]
        where company='27600000-0000-4000-8000-000000000004';
      update atum_private.company_member_removal_channels set effect_state='bound',
        room='!repair:repair-0276.invalid',room_generation=1,banned_at=clock_timestamp()
        where company='27600000-0000-4000-8000-000000000004';" \
      >"$cloud_data/0276-repair-fixture.log" 2>&1 || {
        cat "$cloud_data/0276-repair-fixture.log" >&2; exit 1;
      }
  fi
  if [[ "$name" == 0321_company_ai_identity.sql ]]; then
    "${psql[@]}" -f "$repo_root/scripts/sql/company-ai-identity-preflight.sql" \
      >"$cloud_data/0321-preflight.log" 2>&1 || {
        cat "$cloud_data/0321-preflight.log" >&2; exit 1;
      }
    tail -n 1 "$cloud_data/0321-preflight.log"
    echo "CLOUD_COMPANY_AI_IDENTITY_PREFLIGHT_OK migration=0321 collisions=0"
  fi
  if [[ "$name" == 0323_company_ai_execution.sql ]]; then
    "${psql[@]}" -f "$repo_root/scripts/sql/company-ai-execution-preflight.sql" \
      >"$cloud_data/0323-preflight.log" 2>&1 || {
        cat "$cloud_data/0323-preflight.log" >&2; exit 1;
      }
    tail -n 1 "$cloud_data/0323-preflight.log"
  fi
  if [[ "$name" == 0366_cloud_model_limits_64k_140k.sql ]]; then
    # A source-only replay deliberately has no operational dispatch row. Seed
    # the exact production predecessor so 0366 proves the real 20B -> 43.5B
    # hold resize rather than only its no-row behavior.
    "${psql[@]}" -c "insert into atum_private.cloud_dispatch_policy(
        model_ceiling_micro_protons,compute_seconds,aliases,active)
      values(20000000000,120,'[\"default\",\"nguyet-thuc\",\"nhat-thuc\"]',true)" \
      >"$cloud_data/0366-dispatch-predecessor.log" 2>&1 || {
        cat "$cloud_data/0366-dispatch-predecessor.log" >&2; exit 1;
      }
  fi
  if [[ "$name" == 0443_owner_model_read_model.sql && "$cloud_test_only" == 0443_owner_model* ]]; then
    "${psql[@]}" -f "$repo_root/scripts/sql/company-agent-pre0442.sql" >/dev/null
    "${psql[@]}" -c 'create database owner_o0_baselines template postgres'
    if [[ "$cloud_test_only" == 0443_owner_model_native_no_apple ]]; then
      # Capability-isolation fixture, NOT a supported migration order: 0442 requires
      # 0441, whose eraser guard requires Apple. Hide all six distinguishing Apple
      # objects after canonical replay to exercise O0's object-based independence.
      "${psql[@]}" -f "$repo_root/scripts/sql/owner-model-hide-apple.sql" >/dev/null
    elif [[ "$cloud_test_only" != 0443_owner_model_held ]]; then
      "${psql[@]}" -f "$repo_root/scripts/sql/owner-model-apple-fixture.sql" >/dev/null
    fi
    "${psql[@]}" -f "$repo_root/scripts/sql/owner-model-lifecycle-fixture.sql" >"$cloud_data/lifecycle.log" 2>&1 || { cat "$cloud_data/lifecycle.log"; exit 1; }
    PGHOST=127.0.0.1 PGPORT="$cloud_port" PGDATABASE=postgres python3 "$repo_root/scripts/owner-model-proof.py" snapshot --psql "$pg_bin/psql" >"$cloud_data/money-before.json"
  fi
  if [[ "$name" == 0444_company_agent_native_requeue.sql && "$cloud_test_only" == 0442_company_agent_canonical ]]; then
    # Canonical assertions run at MAX. Rehearse 0442's destructive rollback on
    # its dependency boundary, before the additive 0444 foreign keys exist.
    "${psql[@]}" -c 'create database canonical_pre0444 template postgres'
  fi
  if [[ "$name" == 0446_owner_model_agent_management.sql && "$cloud_test_only" == 0446_owner_model_agent_management ]]; then
    "${psql[@]}" -c "create table public.o1_pre_0446 as select p.oid,p.prosrc from pg_proc p
      join pg_namespace n on n.oid=p.pronamespace where n.nspname='ledger' or p.proname in
      ('matrix_agent_create_begin','matrix_agent_create_finish','matrix_agents_projection','cloud_admission_reserve',
       'agent_hire_renew','renew_due_agent_seats','matrix_wallet_history')"
  fi
  if [[ "$name" == 0466_agent_ratelimit_receipt.sql && "$cloud_test_only" == 0466_agent_ratelimit_receipt ]]; then
    "${psql[@]}" -c "create table public.ratelimit_pre_functions as select p.oid::regprocedure::text signature,p.prosrc body,
      (select jsonb_agg(to_jsonb(a) order by grantee,privilege_type) from aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a) acl
      from pg_proc p join pg_namespace n on n.oid=p.pronamespace where n.nspname='atum'
      and p.proname in ('agent_runtime_read','agent_runtime_snapshot','agent_runtime_configure','agent_runtime_begin',
        'agent_runtime_finish','agent_runtime_abort','agent_runtime_start','host_bridge_stop','agent_runtime_host_snapshot')"
  fi
  if ! "${psql[@]}" -1 -f "$migration" >"$cloud_data/replay.log" 2>&1; then
    echo "Replay failed: $name" >&2; cat "$cloud_data/replay.log" >&2; exit 1
  fi
  if [[ "$name" == 0443_owner_model_read_model.sql && "$cloud_test_only" == 0443_owner_model* && "$cloud_max" > 0445 ]]; then
    # Certify O0 itself before later financial/authority migrations alter the graph.
    PGHOST=127.0.0.1 PGPORT="$cloud_port" PGDATABASE=postgres python3 "$repo_root/scripts/owner-model-proof.py" snapshot --psql "$pg_bin/psql" >"$cloud_data/money-o0-installed.json"
    python3 "$repo_root/scripts/owner-model-proof.py" diff "$cloud_data/money-before.json" "$cloud_data/money-o0-installed.json"
    echo OWNER_MODEL_O0_INSTALL_SNAPSHOT_OK
  fi
  if [[ "$name" == 0343_company_board_welcome.sql ]]; then
    # 0343 is deliberately data-idempotent as well as schema-idempotent. A
    # migration replay must preserve existing welcome receipts and install no
    # duplicate trigger/function surface.
    "${psql[@]}" -1 -f "$migration" >"$cloud_data/0343-idempotent-replay.log" 2>&1 || {
      cat "$cloud_data/0343-idempotent-replay.log" >&2; exit 1;
    }
    echo "CLOUD_COMPANY_BOARD_WELCOME_IDEMPOTENT_REPLAY_OK migration=0343"
  fi
  if [[ "$name" == 0276_team_space_offboarding.sql ]]; then
    [[ "$("${psql[@]}" -Atc "select
      (select generation=8 from atum_private.company_workspaces
        where principal='27600000-0000-4000-8000-000000000004')
      and (select state='revoking' from atum_private.company_memberships
        where company='27600000-0000-4000-8000-000000000004'
          and member='27600000-0000-4000-8000-000000000002')
      and (select state='removed' from atum_private.company_memberships
        where company='27600000-0000-4000-8000-000000000004'
          and member='27600000-0000-4000-8000-000000000003')
      and not exists(select 1 from atum_private.company_member_removal_channels
        where company='27600000-0000-4000-8000-000000000004'
          and member in ('27600000-0000-4000-8000-000000000003',
            '27600000-0000-4000-8000-000000000006'))
      and exists(select 1 from atum_private.company_channel_rooms
        where company='27600000-0000-4000-8000-000000000004'
          and reconciled_authority_generation=7)" )" == t ]] || {
      echo "0276 did not repair the already-stuck revocation fixture" >&2; exit 1;
    }
    "${psql[@]}" -1 -c "
      delete from atum_private.company_member_removal_channels where company='27600000-0000-4000-8000-000000000004';
      delete from atum_private.company_channel_rooms where company='27600000-0000-4000-8000-000000000004';
      delete from atum_private.company_channels where company='27600000-0000-4000-8000-000000000004';
      delete from atum_private.company_memberships where company='27600000-0000-4000-8000-000000000004';
      delete from atum_private.company_workspaces where principal='27600000-0000-4000-8000-000000000004';
      delete from atum_private.human_matrix_users where principal in
        ('27600000-0000-4000-8000-000000000001','27600000-0000-4000-8000-000000000002');
      delete from atum.principal_identities where principal in
        ('27600000-0000-4000-8000-000000000001','27600000-0000-4000-8000-000000000002',
         '27600000-0000-4000-8000-000000000003','27600000-0000-4000-8000-000000000006');
      delete from atum.principals where id in
        ('27600000-0000-4000-8000-000000000001','27600000-0000-4000-8000-000000000002',
         '27600000-0000-4000-8000-000000000003','27600000-0000-4000-8000-000000000004',
         '27600000-0000-4000-8000-000000000006');" \
      >"$cloud_data/0276-repair-cleanup.log" 2>&1 || {
        cat "$cloud_data/0276-repair-cleanup.log" >&2; exit 1;
      }
    echo "CLOUD_TEAM_SPACE_OFFBOARDING_REPAIR_OK mapped=due unmapped=removed generation=8"
  fi
  if [[ "$cloud_test_only" == 0443_owner_model* ]]; then
    "${psql[@]}" -c "insert into public.o0_replayed_migrations values('${name:0:4}')"
  fi
  cloud_count=$((cloud_count+1))
done
echo "CLOUD_NATIVE_REPLAY_OK migrations=$cloud_count max=$cloud_max"

if [[ "$cloud_test_only" == 0588_identity_forward_drive_shares ]]; then
  # Replay may run past 0588 (later migrations such as 0592 stay applied) so the rollback proves 0588 is independent of them.
  (( 10#$cloud_max >= 588 )) || { echo "Drive share rollback requires max>=0588" >&2; exit 2; }
  suite="$repo_root/supabase/tests/$cloud_test_only.test.sql"
  for phase in first reapplied; do
    tap_log="$cloud_data/drive-shares-$phase.tap"
    "${psql[@]}" -At -f "$suite" >"$tap_log" 2>&1 || { cat "$tap_log" >&2; exit 1; }
    cat "$tap_log"
    if grep -Eq "^not ok|Looks like you|^ERROR:" "$tap_log"; then exit 1; fi
    grep -q "^ok " "$tap_log" || exit 1
    [[ "$phase" == reapplied ]] && break
    "${psql[@]}" -f "$repo_root/supabase/rollbacks/$cloud_test_only.down.sql"
    [[ "$("${psql[@]}" -Atc "select to_regclass('atum_private.drive_share_grants') is null
      and to_regprocedure('atum.drive_share_ingress_check(text,uuid,text)') is null")" == t ]]
    "${psql[@]}" -f "$repo_root/supabase/migrations/$cloud_test_only.sql"
  done
  if (( 10#$cloud_max >= 592 )); then
    [[ "$("${psql[@]}" -Atc "select to_regclass('atum_private.device_service_power') is not null
      and to_regprocedure('atum_private.work_mac_order(uuid)') is not null")" == t ]] \
      || { echo "0592 objects lost across the 0588 rollback" >&2; exit 1; }
    echo "DRIVE_SHARE_NATIVE_WITH_0592_OK"
  fi
  echo "DRIVE_SHARE_NATIVE_OK migration=0588 max=$cloud_max rollback_reapply"
  exit 0
fi

if [[ "$cloud_test_only" == 0564_daily_cap_unlimited_default ]]; then
  suite="$repo_root/supabase/tests/$cloud_test_only.test.sql"
  bash "$repo_root/scripts/run-model-policy-pgtap.sh" "$suite" "${psql[@]}" -At \
    >"$cloud_data/0564.tap" 2>&1 || { cat "$cloud_data/0564.tap" >&2; exit 1; }
  cat "$cloud_data/0564.tap"
  if grep -Eq '^not ok|Looks like you|^ERROR:' "$cloud_data/0564.tap"; then exit 1; fi
  grep -q '^ok ' "$cloud_data/0564.tap" || exit 1
  ATUM_CLOUD_TEST_PORT="$cloud_port" python3 "$repo_root/scripts/test-daily-cap-notice-contention.py"
  echo "CLOUD_DAILY_CAP_UNLIMITED_OK migration=0564 history=${ATUM_CLOUD_TEST_HISTORY:-full}"
  exit 0
fi

if [[ "$cloud_test_only" == 0558_contact_email_invitations ]]; then
  [[ "$cloud_max" == 0558 ]] || { echo 'contact invitation rollback requires max=0558' >&2; exit 2; }
  suite="$repo_root/supabase/tests/$cloud_test_only.test.sql"
  for stage in initial reapplied; do
    if [[ "$stage" == reapplied ]]; then
      "${psql[@]}" -f "$repo_root/supabase/rollbacks/$cloud_test_only.down.sql"
      [[ "$("${psql[@]}" -Atc "select to_regclass('atum_private.contact_invitations') is null
        and to_regclass('atum_private.contact_invitation_outbox') is null")" == t ]]
      "${psql[@]}" -f "$repo_root/supabase/migrations/$cloud_test_only.sql"
    fi
    log="$cloud_data/0558-$stage.log"
    "${psql[@]}" -At -f "$suite" >"$log" 2>&1 || { cat "$log"; exit 1; }
    cat "$log"
    [[ "$(grep -c '^ok ' "$log")" == 25 ]]
    if grep -Eq '^not ok|Looks like you' "$log"; then exit 1; fi
  done
  echo 'CLOUD_CONTACT_EMAIL_INVITATIONS_OK migration=0558 assertions=50'
  exit 0
fi

if [[ "$cloud_test_only" == 0553_managed_model_usage_provenance ]]; then
  suite="$repo_root/supabase/tests/$cloud_test_only.test.sql"
  down="$repo_root/supabase/rollbacks/$cloud_test_only.down.sql"
  up="$repo_root/supabase/migrations/$cloud_test_only.sql"
  for stage in initial reapplied; do
    if [[ "$stage" == reapplied ]]; then
      "${psql[@]}" -f "$down"
      [[ "$("${psql[@]}" -Atc "select prosrc not like '%turn.provider_model%' from pg_proc
        where oid='atum.owner_managed_usage_history(integer)'::regprocedure")" == t ]]
      "${psql[@]}" -f "$up"
    fi
    log="$cloud_data/0553-$stage.log"
    "${psql[@]}" -At -f "$suite" >"$log" 2>&1 || { cat "$log"; exit 1; }
    cat "$log"
    [[ "$(grep -c '^ok ' "$log")" == 9 ]]
    if grep -Eq '^not ok|Looks like you' "$log"; then exit 1; fi
  done
  log="$cloud_data/0435-admin-reports.log"
  "${psql[@]}" -At -c 'delete from atum_private.cloud_dispatch_policy' \
    -f "$repo_root/supabase/tests/0435_admin_people_reports.test.sql" >"$log" 2>&1 || { cat "$log"; exit 1; }
  cat "$log"
  if grep -Eq '^not ok|Looks like you' "$log"; then exit 1; fi
  echo "CLOUD_MANAGED_MODEL_USAGE_PROVENANCE_OK migration=0553 assertions=18"
  exit 0
fi
if [[ "$cloud_test_only" == 0488_host_image_upgrade ]]; then
  "${psql[@]}" -f "$repo_root/scripts/cloud-native-integration-seed.sql" >"$cloud_data/seed.log"
  for round in forward reapply; do
    "${psql[@]}" -At -f "$repo_root/supabase/tests/0488_host_image_upgrade.test.sql" >"$cloud_data/upgrade.log" 2>&1 || { cat "$cloud_data/upgrade.log"; exit 1; }
    cat "$cloud_data/upgrade.log"
    ! grep -Eq '^not ok|Looks like you|^ERROR:' "$cloud_data/upgrade.log" || exit 1
    echo "IMAGE_UPGRADE_TAP_OK history=${ATUM_CLOUD_TEST_HISTORY:-full} round=$round assertions=$(grep -c '^ok ' "$cloud_data/upgrade.log")"
    if [[ "$round" == forward ]]; then
      "${psql[@]}" -f "$repo_root/supabase/rollbacks/0488_host_image_upgrade.down.sql"
      "${psql[@]}" -f "$repo_root/supabase/migrations/0488_host_image_upgrade.sql"
    fi
  done
  exit 0
fi
if [[ "$cloud_test_only" == billing_login_held ]]; then
  export PGHOST=127.0.0.1 PGPORT="$cloud_port" PGDATABASE=postgres
  PYTHONDONTWRITEBYTECODE=1 "${G6_PYTHON:-python3}" -m unittest discover -s "$repo_root/deploy/gateway" -p test_billing_login_database.py -v
  exit 0
fi
if [[ "$cloud_test_only" == prod_held_safe ]]; then
  source "$repo_root/scripts/test-prod-held-safe-db.sh"
  exit 0
fi

if [[ "$cloud_test_only" == 0483_host_selection_fallback_marker ]]; then
  source "$repo_root/scripts/test-host-selection-marker-db.sh"
  exit 0
fi

if [[ "$cloud_test_only" == s2_postmove_assembly ]]; then
  source "$repo_root/scripts/test-s2-postmove-db.sh"
  exit 0
fi

if [[ "$cloud_test_only" == 0482_host_google_witness ]]; then
  # Reapplying must preserve an operator's policy revocation.
  "${psql[@]}" -c "update atum_private.provider_connection_policy set google_data='not_allowed' where provider='atum_nguyet_thuc_zdr'"
  "${psql[@]}" -f "$repo_root/supabase/migrations/0482_host_google_witness.sql"
  "${psql[@]}" <<'SQL'
do $$ begin
  if not exists(select 1 from atum_private.provider_connection_policy
    where provider='atum_nguyet_thuc_zdr' and google_data='not_allowed') then
    raise exception 'policy_revocation_overwritten';
  end if;
end $$;
SQL
  "${psql[@]}" -c "update atum_private.provider_connection_policy set google_data='allowed' where provider='atum_nguyet_thuc_zdr'"
  echo "S2_GOOGLE_WITNESS_IDEMPOTENCE_OK revocation_preserved=true"
  for phase in forward reapplied; do
    log="$cloud_data/google-witness-$phase.log"
    "${psql[@]}" -At -f "$repo_root/supabase/tests/0482_host_google_witness.test.sql" >"$log" 2>&1 || { cat "$log"; exit 1; }
    cat "$log"
    if grep -Eq '^not ok|Looks like you|^ERROR:' "$log"; then exit 1; fi
    echo "S2_GOOGLE_WITNESS_TAP_OK phase=$phase assertions=$(grep -c '^ok ' "$log")"
    if [[ "$phase" == forward ]]; then
      "${psql[@]}" -f "$repo_root/supabase/rollbacks/0482_host_google_witness.down.sql"
      "${psql[@]}" -f "$repo_root/supabase/rollbacks/0482_host_google_witness.down.sql"
      echo "S2_GOOGLE_WITNESS_ROLLBACK_OK repeated=true"
      "${psql[@]}" -f "$repo_root/supabase/migrations/0482_host_google_witness.sql"
    fi
  done
  exit 0
fi

if [[ "$cloud_test_only" == 0474_hermes_model_key ]]; then
  for phase in forward reapplied; do
    log="$cloud_data/model-key-$phase.log"
    "${psql[@]}" -At -f "$repo_root/supabase/tests/0474_hermes_model_key.test.sql" >"$log" 2>&1 || { cat "$log"; exit 1; }
    cat "$log"
    if grep -Eq '^not ok|Looks like you|^ERROR:' "$log"; then exit 1; fi
    echo "S2_MODEL_KEY_TAP_OK phase=$phase assertions=$(grep -c '^ok ' "$log")"
    if [[ "$phase" == forward ]]; then
      "${psql[@]}" -f "$repo_root/supabase/rollbacks/0474_hermes_model_key.down.sql"
      "${psql[@]}" -f "$repo_root/supabase/migrations/0474_hermes_model_key.sql"
    fi
  done
  export PGHOST=127.0.0.1 PGPORT="$cloud_port" PGDATABASE=postgres
  PYTHONDONTWRITEBYTECODE=1 "${G6_PYTHON:-python3}" -m unittest discover -s "$repo_root/services/cloud-host-bridge/tests" -p 'test_*.py' -q
  exit 0
fi

if [[ "$cloud_test_only" == 0466_agent_ratelimit_receipt ]]; then
  for phase in forward reapplied; do
    (( $(df -k /System/Volumes/Data | awk 'NR==2 {print $4}') >= 5242880 )) || { echo DISK_GUARD; exit 3; }
    for suite in 0466_agent_ratelimit_receipt.test host_bridge_rpc 0464_agent_runtime_roster.test; do
      log="$cloud_data/$suite-$phase.log"
      "${psql[@]}" -At -f "$repo_root/supabase/tests/$suite.sql" >"$log" 2>&1 || { cat "$log"; exit 1; }
      cat "$log"
      if grep -Eq '^not ok|Looks like you|^ERROR:' "$log"; then exit 1; fi
      grep -q '^ok ' "$log" || exit 1
      echo "AGENT_RATELIMIT_TAP_OK phase=$phase suite=$suite assertions=$(grep -c '^ok ' "$log")"
    done
    if [[ "$phase" == forward ]]; then
      "${psql[@]}" -f "$repo_root/supabase/rollbacks/0466_agent_ratelimit_receipt.down.sql"
      "${psql[@]}" -c "do \$\$ begin if exists(select 1 from public.ratelimit_pre_functions b join pg_proc p on p.oid=to_regprocedure(b.signature)
        where p.prosrc is distinct from b.body or b.acl is distinct from
          (select jsonb_agg(to_jsonb(a) order by grantee,privilege_type) from aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a))
        then raise exception '0466 rollback body/ACL mismatch'; end if; end \$\$;"
      echo AGENT_RATELIMIT_ROLLBACK_BODY_ACL_OK
      "${psql[@]}" -f "$repo_root/supabase/migrations/0466_agent_ratelimit_receipt.sql"
    fi
  done
  # An occupied rollback must fail without discarding evidence.
  "${psql[@]}" -c "insert into atum.principals(id,kind) values('46500000-0000-4000-8000-000000000091','human'),('46500000-0000-4000-8000-000000000092','agent');
    insert into atum_private.agent_runtime(owner,agent,ratelimit_override_receipt) values('46500000-0000-4000-8000-000000000091','46500000-0000-4000-8000-000000000092','{}')"
  if "${psql[@]}" -f "$repo_root/supabase/rollbacks/0466_agent_ratelimit_receipt.down.sql" >"$cloud_data/occupied.log" 2>&1; then
    echo '0466 occupied rollback discarded receipt'; exit 1
  fi
  grep -q '0466 rollback refused: preparation receipts remain' "$cloud_data/occupied.log"
  echo AGENT_RATELIMIT_OCCUPIED_ROLLBACK_REFUSED
  "${psql[@]}" -c "delete from atum_private.agent_runtime where agent='46500000-0000-4000-8000-000000000092'"
  export PGHOST=127.0.0.1 PGPORT="$cloud_port" PGDATABASE=postgres
  PYTHONDONTWRITEBYTECODE=1 /tmp/gateway-overflow-1112-venv/bin/python -m unittest discover -s deploy/chat -p test_agent_ratelimit_native.py -v
  (( $(df -k /System/Volumes/Data | awk 'NR==2 {print $4}') >= 5242880 )) || { echo DISK_GUARD; exit 3; }
  "${psql[@]}" -c 'create database ratelimit_g12 template postgres'
  "${psql[@]}" -d ratelimit_g12 -At -f "$repo_root/scripts/sql/0455-agent-runtime-fence.sql" >"$cloud_data/g12.log" 2>&1 || { cat "$cloud_data/g12.log"; exit 1; }
  cat "$cloud_data/g12.log"
  PGDATABASE=ratelimit_g12 python3 "$repo_root/scripts/test-agent-runtime-concurrency.py" "$pg_bin/psql"
  "${psql[@]}" -c 'drop database ratelimit_g12'
  export ATUM_W8_DISPOSABLE_REHEARSAL=yes
  source "$repo_root/scripts/w8b/rehearse-rollback.sh"
  exit 0
fi


if [[ "$cloud_test_only" == 0447_model_budget_concurrency ]]; then
  ledger_snapshot() {
    "${psql[@]}" -Atc "select jsonb_object_agg(tablename,rows) from (
      select tablename,query_to_xml(format('select * from ledger.%I order by 1',tablename),false,true,'')::text rows
      from pg_tables where schemaname='ledger' order by tablename) s"
  }
  ledger_before="$(ledger_snapshot)"
  assertions=0
  for phase in forward reapplied; do
    tap_log="$cloud_data/0447-$phase.log"
    "${psql[@]}" -At -f "$repo_root/supabase/tests/0447_model_budget_concurrency.test.sql" >"$tap_log" 2>&1 || { cat "$tap_log"; exit 1; }
    cat "$tap_log"
    if grep -Eq '^not ok|Looks like you|^ERROR:' "$tap_log"; then exit 1; fi
    count="$(grep -c '^ok ' "$tap_log")"
    [[ "$count" -gt 0 ]] || exit 1
    assertions=$((assertions+count))
    [[ "$ledger_before" == "$(ledger_snapshot)" ]] || { echo '0447 leaked ledger rows'; exit 1; }
    if [[ "$phase" == forward ]]; then
      "${psql[@]}" -f "$repo_root/supabase/rollbacks/0447_model_budget_concurrency.down.sql" >"$cloud_data/0447-down.log" 2>&1 || { cat "$cloud_data/0447-down.log"; exit 1; }
      # Drift is injected in a transaction; rejected apply rolls it back too.
      if "${psql[@]}" -1 -c "create or replace function atum.cloud_admission_model_reserve(p_reservation uuid,p_request_key text,p_alias text,p_ceiling bigint) returns jsonb language sql as 'select null::jsonb'" \
          -f "$repo_root/supabase/migrations/0447_model_budget_concurrency.sql" >"$cloud_data/0447-drift.log" 2>&1; then
        echo '0447 accepted predecessor body drift'; exit 1
      fi
      grep -q '0447 refused: model reserve predecessor drift' "$cloud_data/0447-drift.log" || { cat "$cloud_data/0447-drift.log"; exit 1; }
      "${psql[@]}" -f "$repo_root/supabase/migrations/0447_model_budget_concurrency.sql" >"$cloud_data/0447-reapply.log" 2>&1 || { cat "$cloud_data/0447-reapply.log"; exit 1; }
    fi
  done
  # Explicit plain-psql CI entry, independently of the array-based phase loop.
  "$pg_bin/psql" -X -At -h 127.0.0.1 -p "$cloud_port" -d postgres -v ON_ERROR_STOP=1 \
    -f "$repo_root/supabase/tests/0447_model_budget_concurrency.test.sql" >"$cloud_data/0447-plain.log" 2>&1 || { cat "$cloud_data/0447-plain.log"; exit 1; }
  if grep -Eq '^not ok|Looks like you|^ERROR:' "$cloud_data/0447-plain.log"; then cat "$cloud_data/0447-plain.log"; exit 1; fi
  echo "MODEL_BUDGET_PLAIN_PSQL_OK assertions=$(grep -c '^ok ' "$cloud_data/0447-plain.log")"
  "${psql[@]}" -c 'create database model_budget_0447 template postgres'
  python3 "$repo_root/scripts/test-model-budget-contention.py"
  "${psql[@]}" -c 'drop database model_budget_0447'
  # Policy digest uses the same canonical JSON algorithm as the existing policy verifier.
  "${psql[@]}" -Atc "select jsonb_build_object('digest',(select policy_digest from atum_private.matrix_model_policy where singleton),
    'models',(select jsonb_object_agg(alias,max_turn_micro_protons) from atum_private.matrix_model_catalog where active))" >"$cloud_data/0447-policy.json"
  python3 - "$repo_root/docs/policies/0447-live-policy.json" "$cloud_data/0447-policy.json" <<'PY0447'
import json,hashlib,sys
p=json.load(open(sys.argv[1]));db=json.load(open(sys.argv[2]))
assert hashlib.sha256(json.dumps(p,sort_keys=True,ensure_ascii=False,separators=(',',':')).encode()).hexdigest()==db['digest']
assert {m['alias']:m['maxTurnMicroProtons'] for m in p['models']}==db['models']
print('MODEL_BUDGET_POLICY_DIGEST_OK')
PY0447
  echo "MODEL_BUDGET_CONCURRENCY_OK assertions=$assertions forward_back_forward ledger_unchanged"
  exit 0
fi

if [[ "$cloud_test_only" == 0468_hermes_gateway_refill ]]; then
  "${psql[@]}" -f "$repo_root/supabase/rollbacks/0468_hermes_gateway_refill.down.sql"
  "${psql[@]}" -Atc "select pg_get_functiondef('atum_private.hermes_wallet_lock(uuid)'::regprocedure)" >"$cloud_data/refill-wallet.sql"
  "${psql[@]}" -c 'create or replace function atum_private.hermes_wallet_lock(p_payer uuid) returns bigint language plpgsql security definer set search_path=pg_catalog,pg_temp as $$begin return 0; end $$;'
  if "${psql[@]}" -f "$repo_root/supabase/migrations/0468_hermes_gateway_refill.sql" >"$cloud_data/refill-predecessor.log" 2>&1; then
    echo 'refill accepted unreviewed wallet predecessor'; exit 1
  fi
  grep -q '0468 G6 wallet predecessor mismatch' "$cloud_data/refill-predecessor.log"
  "${psql[@]}" -f "$cloud_data/refill-wallet.sql"
  echo 'G6_REFILL_PREDECESSOR_GUARD_OK'
  "${psql[@]}" -c 'create database g6_pre0468 template postgres'
  export PGHOST=127.0.0.1 PGPORT="$cloud_port" PGDATABASE=g6_pre0468 G6_DISPOSABLE=yes
  PYTHONPATH="$repo_root/services/gateway" "${G6_PYTHON:-python3}" "$repo_root/scripts/test-gateway-refill-native.py" PreRefillMigrationTests
  "${psql[@]}" -c 'drop database g6_pre0468'
  "${psql[@]}" -f "$repo_root/supabase/migrations/0468_hermes_gateway_refill.sql"
  echo 'G6_REFILL_ROLLBACK_REAPPLY_OK'
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0468_hermes_gateway_refill.test.sql" >"$cloud_data/refill.log" 2>&1 || { cat "$cloud_data/refill.log"; exit 1; }
  cat "$cloud_data/refill.log"
  if grep -Eq '^not ok|Looks like you|^ERROR:' "$cloud_data/refill.log"; then exit 1; fi
  # New committed fixtures must not contaminate the unchanged consumer suites'
  # absolute empty-state assertions. Clone this exact replayed native schema.
  "${psql[@]}" -c 'create database g6_refill template postgres'
  export PGHOST=127.0.0.1 PGPORT="$cloud_port" PGDATABASE=g6_refill G6_DISPOSABLE=yes
  PYTHONPATH="$repo_root/services/gateway" "${G6_PYTHON:-python3}" "$repo_root/scripts/test-gateway-refill-native.py" NativeRefillTests
  if "${psql[@]}" -d g6_refill -f "$repo_root/supabase/rollbacks/0468_hermes_gateway_refill.down.sql" >"$cloud_data/refill-occupied.log" 2>&1; then
    echo 'refill rollback discarded occupied receipts'; exit 1
  fi
  grep -q '0468 rollback refused: refill receipts remain' "$cloud_data/refill-occupied.log"
  echo 'G6_REFILL_OCCUPIED_ROLLBACK_REFUSED_OK'
  "${psql[@]}" -c 'drop database g6_refill'
  cloud_test_only=0457_hermes_usage_ledger
fi

if [[ "$cloud_test_only" == 0632_hermes_counter_evidence ]]; then
  # Wallet 1.5 groundwork (coordinator decision 2026-12-12): per-observation
  # counter evidence. Display only; the native script also rolls 0632 back and
  # forward under a running worker and proves 0522 and both 1.4 bodies intact.
  tap_log="$cloud_data/0632-forward.log"
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0632_hermes_counter_evidence.test.sql" >"$tap_log" 2>&1 || { cat "$tap_log"; exit 1; }
  cat "$tap_log"
  if grep -Eq '^not ok|Looks like you|^ERROR:' "$tap_log"; then exit 1; fi
  grep -q '^ok ' "$tap_log" || exit 1
  export PGHOST=127.0.0.1 PGPORT="$cloud_port" PGDATABASE=postgres
  PYTHONPATH="$repo_root/services/gateway" "${G6_PYTHON:-python3}" "$repo_root/scripts/test-hermes-counter-evidence-native.py"
  tap_again="$cloud_data/0632-reapply-tap.log"
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0632_hermes_counter_evidence.test.sql" >"$tap_again" 2>&1 || { cat "$tap_again"; exit 1; }
  if grep -Eq '^not ok|Looks like you|^ERROR:' "$tap_again"; then cat "$tap_again"; exit 1; fi
  [[ $(grep -c '^ok ' "$tap_again") == 21 && $(grep -c '^ok ' "$tap_log") == 21 ]] || exit 1
  echo "HERMES_COUNTER_EVIDENCE_TAP_OK assertions=21 forward_rollback_forward"
  # Continue through the full 0522 regression lane, including ordered rollback.
  cloud_test_only=0522_hermes_live_balance
fi

if [[ "$cloud_test_only" == 0522_hermes_live_balance ]]; then
  # Owner decision 2026-11-19: the wallet's live balance. Display only, so the
  # forward/rollback/forward round also proves no money surface moved.
  tap_log="$cloud_data/0522-forward.log"
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0522_hermes_live_balance.test.sql" >"$tap_log" 2>&1 || { cat "$tap_log"; exit 1; }
  cat "$tap_log"
  if grep -Eq '^not ok|Looks like you|^ERROR:' "$tap_log"; then exit 1; fi
  grep -q '^ok ' "$tap_log" || exit 1
  if [[ ! "$cloud_max" < 0632 ]]; then
    # 0632's trigger depends on both 0522 columns: roll the evidence back first.
    "${psql[@]}" -f "$repo_root/supabase/rollbacks/0632_hermes_counter_evidence.down.sql" >"$cloud_data/0632-down.log" 2>&1 || { cat "$cloud_data/0632-down.log"; exit 1; }
  fi
  "${psql[@]}" -f "$repo_root/supabase/rollbacks/0522_hermes_live_balance.down.sql" >"$cloud_data/0522-down.log" 2>&1 || { cat "$cloud_data/0522-down.log"; exit 1; }
  "${psql[@]}" -c "do \$\$ begin
    if exists(select 1 from pg_attribute where attrelid='atum_private.hermes_usage_keys'::regclass
      and attname in ('observed_micro_usd', 'observed_at') and not attisdropped)
      then raise exception '0522 rollback left the observation cache'; end if;
    if to_regprocedure('atum_private.hermes_unbilled_micro_protons(uuid)') is not null then raise exception '0522 rollback left the projection'; end if;
    if (select md5(prosrc) from pg_proc where oid=to_regprocedure('atum.matrix_wallet(uuid)'))
      is distinct from '8f4c22a7d7c326e6eba94b79d1b53d4f'
      then raise exception '0522 rollback did not restore the 0151 wallet body'; end if;
  end \$\$" >"$cloud_data/0522-down-check.log" 2>&1 || { cat "$cloud_data/0522-down-check.log"; exit 1; }
  if "${psql[@]}" -1 -c "create or replace function atum.matrix_wallet(p_owner uuid) returns jsonb language sql as 'select null::jsonb'" \
      -f "$repo_root/supabase/migrations/0522_hermes_live_balance.sql" >"$cloud_data/0522-drift.log" 2>&1; then
    echo '0522 accepted wallet predecessor drift'; exit 1
  fi
  grep -q '0522 refused: atum.matrix_wallet(uuid) predecessor drift' "$cloud_data/0522-drift.log" || { cat "$cloud_data/0522-drift.log"; exit 1; }
  echo 'HERMES_LIVE_BALANCE_PREDECESSOR_DRIFT_REFUSED'
  "${psql[@]}" -f "$repo_root/supabase/migrations/0522_hermes_live_balance.sql" >"$cloud_data/0522-reapply.log" 2>&1 || { cat "$cloud_data/0522-reapply.log"; exit 1; }
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0522_hermes_live_balance.test.sql" >"$cloud_data/0522-reapply-tap.log" 2>&1 || { cat "$cloud_data/0522-reapply-tap.log"; exit 1; }
  if grep -Eq '^not ok|Looks like you|^ERROR:' "$cloud_data/0522-reapply-tap.log"; then cat "$cloud_data/0522-reapply-tap.log"; exit 1; fi
  if [[ ! "$cloud_max" < 0632 ]]; then
    "${psql[@]}" -f "$repo_root/supabase/migrations/0632_hermes_counter_evidence.sql" >"$cloud_data/0632-reapply.log" 2>&1 || { cat "$cloud_data/0632-reapply.log"; exit 1; }
  fi
  # The adapter half on the same replayed schema: tick writes the observation the
  # wallet reads, and the 5% step debits exactly that step.
  export PGHOST=127.0.0.1 PGPORT="$cloud_port" PGDATABASE=postgres
  PYTHONPATH="$repo_root/services/gateway" "${G6_PYTHON:-python3}" "$repo_root/scripts/test-hermes-live-steps-native.py"
  # The cadence change must not disturb the shipped G6 money contracts (write
  # bound, burst replenishment, empty-wallet notice, loss stops, counters).
  PYTHONPATH="$repo_root/services/gateway" "${G6_PYTHON:-python3}" "$repo_root/scripts/test-hermes-r6-native.py"
  echo "HERMES_LIVE_BALANCE_TAP_OK assertions=$(grep -c '^ok ' "$tap_log") forward_rollback_forward"
  exit 0
fi

if [[ "$cloud_test_only" == s2_lineage_assembly ]]; then
  source "$repo_root/scripts/test-s2-db-lineage.sh"
  # Continue through the original complete G6/r6 native suite.
  cloud_test_only=0457_hermes_usage_ledger
fi

if [[ "$cloud_test_only" == 0456_account_oauth_connections ]]; then
  export PGHOST=127.0.0.1 PGPORT="$cloud_port" PGDATABASE=postgres
  python3 "$repo_root/scripts/test-account-oauth-concurrency.py" "$pg_bin/psql"
fi

if [[ "$cloud_test_only" == 0457_hermes_usage_ledger ]]; then
  if [[ "$cloud_max" < 0458 ]]; then
    "${psql[@]}" -f "$repo_root/supabase/rollbacks/0457_hermes_usage_ledger.down.sql"
    "${psql[@]}" -f "$repo_root/supabase/migrations/0457_hermes_usage_ledger.sql"
  fi
  export PGHOST=127.0.0.1 PGPORT="$cloud_port" PGDATABASE=postgres
  for suite in 0314_agent_hire_billing 0331_pet_companions 0392_company_member_fund 0143_proton_ledger 0393_usage_billing 0190_operator_refunds 0445_apple_refund_clawback; do
    { cat "$repo_root/scripts/sql/hermes-r6-enrolled-fixture.sql"; cat "$repo_root/supabase/tests/$suite.test.sql"; } | "${psql[@]}" -At >"$cloud_data/r6-$suite.log" 2>&1 || { cat "$cloud_data/r6-$suite.log"; exit 1; }
    if grep -Eq '^not ok|Looks like you|^ERROR:' "$cloud_data/r6-$suite.log"; then cat "$cloud_data/r6-$suite.log"; exit 1; fi
    echo "G6_R6_NATIVE_CONSUMER_OK $suite assertions=$(grep -c '^ok ' "$cloud_data/r6-$suite.log")"
  done
  PYTHONPATH="$repo_root/services/gateway" "${G6_PYTHON:-python3}" "$repo_root/scripts/test-hermes-usage-native.py"
  PYTHONPATH="$repo_root/services/gateway" "${G6_PYTHON:-python3}" "$repo_root/scripts/test-hermes-r6-native.py"
  exit 0
fi

if [[ "$cloud_test_only" == 0455_agent_runtime_fence ]]; then
  "${psql[@]}" -f "$repo_root/supabase/rollbacks/0455_agent_runtime_fence.down.sql"
  "${psql[@]}" -f "$repo_root/supabase/migrations/0455_agent_runtime_fence.sql"
  echo 'G12_ROLLBACK_REAPPLY_OK inert_only'
  "${psql[@]}" -At -f "$repo_root/scripts/sql/0455-agent-runtime-fence.sql" >"$cloud_data/runtime.log" 2>&1 || { cat "$cloud_data/runtime.log"; exit 1; }
  cat "$cloud_data/runtime.log"
  export PGHOST=127.0.0.1 PGPORT="$cloud_port" PGDATABASE=postgres
  python3 "$repo_root/scripts/test-agent-runtime-concurrency.py" "$pg_bin/psql"
  exit 0
fi

if [[ "$cloud_test_only" == 0449_owner_model_company_agents ]]; then
  export PGHOST=127.0.0.1 PGPORT="$cloud_port" PGDATABASE=postgres
  if [[ "${ATUM_O2_INVENTORY:-0}" == 1 ]]; then
    python3 "$repo_root/scripts/owner-model-inventory.py" --psql "$pg_bin/psql" --artifact "${ATUM_O2_INVENTORY_DIR:?set an external inventory directory}/post-catalog.json" ${ATUM_O2_INVENTORY_WRITE:+--write}
  fi
  "${psql[@]}" -Atc "select 'O2_FUNCTION_SHA256 '||p.oid::regprocedure::text||' '||encode(sha256(convert_to(pg_get_functiondef(p.oid),'UTF8')),'hex') from pg_proc p where p.proname in ('cloud_controller_assignments','cloud_controller_mas_binding','matrix_agent_profiles','matrix_store_cloud_model_binding','cloud_controller_agent_lifecycle_room','matrix_model_daily_notice','agent_sweep_warmup_zone_changed','agent_sweep_zone_changed','admin_report_assistants') order by p.oid::regprocedure::text"
  # Historical personal fixtures own their disposable dispatch singleton.
  "${psql[@]}" -c 'delete from atum_private.cloud_dispatch_policy'
  for phase in forward down reapplied; do
    echo "O2_PHASE $phase"
    "${psql[@]}" -At -f "$repo_root/scripts/sql/owner-model-o2-personal-parity.sql" >"$cloud_data/o2-personal-parity.log" 2>&1 || { cat "$cloud_data/o2-personal-parity.log"; exit 1; }
    cat "$cloud_data/o2-personal-parity.log"
    if grep -Eq '^not ok|Looks like you|^ERROR:' "$cloud_data/o2-personal-parity.log"; then exit 1; fi
    "${psql[@]}" -c "do \$\$ begin if (select count(distinct snapshot) from public.o2_personal_parity)<>1 or exists(select 1 from public.o2_personal_parity where tombstones<>2) then raise exception 'O2 personal fixture parity failed'; end if; end \$\$;"
    echo 'O2_PERSONAL_PARITY_OK assistants routines receipts tombstones=2'

    if [[ "$phase" != down ]]; then
      "${psql[@]}" -At -f "$repo_root/scripts/sql/owner-model-o2-residue.sql" >"$cloud_data/o2-residue.log" 2>&1 || { cat "$cloud_data/o2-residue.log"; exit 1; }
      cat "$cloud_data/o2-residue.log"
      if [[ "${ATUM_O2_INVENTORY:-0}" == 1 ]]; then
        "${psql[@]}" -At -f "$repo_root/scripts/sql/owner-model-o2-body-inventory.sql" >"$cloud_data/o2-body-inventory.log" 2>&1 || { cat "$cloud_data/o2-body-inventory.log"; exit 1; }
        cat "$cloud_data/o2-body-inventory.log"
        if grep -Eq '^not ok|Looks like you|^ERROR:' "$cloud_data/o2-body-inventory.log"; then exit 1; fi
      fi
      "${psql[@]}" -At -f "$repo_root/scripts/sql/owner-model-o2-company-fixture.sql" >"$cloud_data/o2-company.log" 2>&1 || { cat "$cloud_data/o2-company.log"; exit 1; }
      cat "$cloud_data/o2-company.log"
      if grep -Eq '^not ok|Looks like you|^ERROR:' "$cloud_data/o2-company.log"; then exit 1; fi
      "${psql[@]}" -At -f "$repo_root/scripts/sql/owner-model-o2-route-guards.sql" >"$cloud_data/o2-routes.log" 2>&1 || { cat "$cloud_data/o2-routes.log"; exit 1; }
      cat "$cloud_data/o2-routes.log"
      if grep -Eq '^not ok|Looks like you|^ERROR:' "$cloud_data/o2-routes.log"; then exit 1; fi


      if grep -Eq '^not ok|Looks like you|^ERROR:' "$cloud_data/o2-residue.log"; then exit 1; fi
    fi
    for suite in 0314_agent_hire_billing 0028_memory_consent_context_binding 0169_cloud_owner_reader 0220_cloud_agent_profiles 0270_daily_cap_warning 0330_canonical_agent_room_bind 0328_agent_sweep_warmup; do
      "${psql[@]}" -At -f "$repo_root/supabase/tests/$suite.test.sql" >"$cloud_data/o2-$suite.log" 2>&1 || { cat "$cloud_data/o2-$suite.log"; exit 1; }
      cat "$cloud_data/o2-$suite.log"
      if grep -Eq '^not ok|Looks like you|^ERROR:' "$cloud_data/o2-$suite.log"; then exit 1; fi
    done
    [[ "$phase" == reapplied ]] && break
    if [[ "$phase" == forward ]]; then
      if "${psql[@]}" -c "begin; insert into atum.principals(id,kind) values('44900000-0000-4000-8000-000000000041','organization'),('44900000-0000-4000-8000-000000000042','agent'),('44900000-0000-4000-8000-000000000043','human'); insert into atum_private.company_agents(company,agent,origin,display_name,created_by,created_role) values('44900000-0000-4000-8000-000000000041','44900000-0000-4000-8000-000000000042','created','Rollback fixture','44900000-0000-4000-8000-000000000043','owner');" -f "$repo_root/supabase/rollbacks/0449_owner_model_company_agents.down.sql" >"$cloud_data/o2-down-refusal.log" 2>&1; then
        echo 'O2 rollback discarded occupied records'; exit 1
      fi
      grep -q '0449 rollback refused: company agent records remain' "$cloud_data/o2-down-refusal.log" || { cat "$cloud_data/o2-down-refusal.log"; exit 1; }
      echo 'O2_OCCUPIED_ROLLBACK_REFUSED'
      "${psql[@]}" -f "$repo_root/supabase/rollbacks/0449_owner_model_company_agents.down.sql"
      "${psql[@]}" -c "do \$\$ begin if exists(select 1 from public.o2_pre_functions b join pg_proc p on p.oid=to_regprocedure(b.signature) where p.prosrc is distinct from b.prosrc) then raise exception 'O2 rollback body parity failed'; end if; end \$\$;"
      echo 'O2_ROLLBACK_EXACT_BODY_PARITY_OK'

    else
      "${psql[@]}" -f "$repo_root/supabase/migrations/0449_owner_model_company_agents.sql"
    fi
  done
  exit 0
fi
if [[ "$cloud_test_only" == 0443_owner_model* ]]; then
  if [[ "$cloud_max" > 0445 ]]; then
    # The forward/down/reapply proof must compare the same assembled graph.
    # The install-only proof above still checks the original O0 boundary.
    PGHOST=127.0.0.1 PGPORT="$cloud_port" PGDATABASE=postgres python3 "$repo_root/scripts/owner-model-proof.py" snapshot --psql "$pg_bin/psql" >"$cloud_data/money-before.json"
    echo OWNER_MODEL_O0_ASSEMBLED_SNAPSHOT_BEGIN
  fi
  "${psql[@]}" -c "create table public.o0_history_shape as select '$cloud_test_only'::text name"
  "${psql[@]}" -d owner_o0_baselines -f "$repo_root/supabase/migrations/0443_owner_model_read_model.sql"
  if [[ "$cloud_max" > 0447 ]]; then
    "${psql[@]}" -d owner_o0_baselines -f "$repo_root/supabase/migrations/0448_owner_model_check_legacy.sql"
  fi
  for phase in forward down reapplied; do
    suites=()
    if [[ "$phase" != down ]]; then
      "${psql[@]}" -f "$repo_root/scripts/sql/owner-model-capabilities.sql"
      suites=(0443_owner_model_read_model 0443_owner_model_acceptance)
      if [[ "$cloud_max" > 0447 ]]; then suites+=(0448_owner_model_check_legacy); fi
      PGHOST=127.0.0.1 PGPORT="$cloud_port" PGDATABASE=postgres python3 "$repo_root/scripts/test-owner-model-timeout-native.py" "$pg_bin/psql"
    fi
    if [[ "$cloud_test_only" != 0443_owner_model_held && "$cloud_test_only" != 0443_owner_model_native_no_apple ]]; then
      suites+=(0439_apple_proton_purchases 0440_apple_sandbox_allowlist 0432_company_cos_profiles)
    fi
    if [[ "$cloud_test_only" == 0443_owner_model_read_model || "$cloud_test_only" == 0443_owner_model_native_no_apple ]]; then
      suites+=(0442_company_agent_channel 0442_company_agent_full_power)
    fi
    suites+=(0314_agent_hire_billing 0392_company_member_fund)
    for database in postgres owner_o0_baselines; do
      installed="$("${psql[@]}" -d "$database" -Atc "select to_regprocedure('atum.owner_model_check()') is not null")"
      expected=t
      [[ "$phase" != down ]] || expected=f
      [[ "$installed" == "$expected" ]] || { echo "O0 phase mismatch database=$database phase=$phase"; exit 1; }
      echo "OWNER_MODEL_PHASE_OK database=$database phase=$phase installed=$installed"
    done
    for suite in "${suites[@]}"; do
      log="$cloud_data/$suite-$phase.log"
      suite_psql=("${psql[@]}")
      [[ "$suite" == 0443_owner_model* || "$suite" == 0448_owner_model* ]] || suite_psql+=(-d owner_o0_baselines)
      "${suite_psql[@]}" -At -f "$repo_root/supabase/tests/$suite.test.sql" >"$log" 2>&1 || { cat "$log"; exit 1; }
      cat "$log"
      if grep -Eq '^not ok|Looks like you|^ERROR:' "$log"; then exit 1; fi
    done
    [[ "$phase" == reapplied ]] && break
    if [[ "$phase" == forward ]]; then
      # Rehearse removal on both graphs; inherited fixtures run in all three phases.
      "${psql[@]}" -c "begin isolation level repeatable read; select atum_private.owner_model_check_record(); commit;"
      for database in postgres owner_o0_baselines; do
        if [[ "$cloud_max" > 0447 ]]; then
          "${psql[@]}" -d "$database" -f "$repo_root/supabase/rollbacks/0448_owner_model_check_legacy.down.sql"
          "${psql[@]}" -d "$database" -c "do \$\$ begin if md5((select prosrc from pg_proc where oid='atum.owner_model_check()'::regprocedure)) <> '15be20106e0d1534e2e63b2467cd6feb' then raise exception '0448 rollback body mismatch'; end if; end \$\$;"
          echo "OWNER_MODEL_0448_ROLLBACK_OK database=$database"
        fi
        "${psql[@]}" -d "$database" -f "$repo_root/supabase/rollbacks/0443_owner_model_read_model.down.sql"
      done
    else
      for database in postgres owner_o0_baselines; do
        "${psql[@]}" -d "$database" -f "$repo_root/supabase/migrations/0443_owner_model_read_model.sql"
        if [[ "$cloud_max" > 0447 ]]; then
          "${psql[@]}" -d "$database" -f "$repo_root/supabase/migrations/0448_owner_model_check_legacy.sql"
        fi
      done
    fi
  done
  PGHOST=127.0.0.1 PGPORT="$cloud_port" PGDATABASE=postgres python3 "$repo_root/scripts/owner-model-proof.py" snapshot --psql "$pg_bin/psql" >"$cloud_data/money-after.json"
  python3 "$repo_root/scripts/owner-model-proof.py" diff "$cloud_data/money-before.json" "$cloud_data/money-after.json"
  PGHOST=127.0.0.1 PGPORT="$cloud_port" PGDATABASE=owner_o0_baselines python3 "$repo_root/scripts/test-owner-model-snapshot-native.py" "$pg_bin/psql"
  echo "OWNER_MODEL_O0_OK history=$cloud_test_only forward_back_forward"
  exit 0
fi

if [[ "$cloud_test_only" == 0446_owner_model_agent_management ]]; then
  "${psql[@]}" -c 'delete from atum_private.cloud_dispatch_policy'
  for suite in 0220_cloud_agent_profiles 0221_matrix_agent_profile_photos 0446_owner_model_agent_management; do
    tap_log="$cloud_data/$suite.log"
    "${psql[@]}" -At -f "$repo_root/supabase/tests/$suite.test.sql" >"$tap_log" 2>&1 || { cat "$tap_log"; exit 1; }
    cat "$tap_log"
    if grep -Eq '^not ok|Looks like you|^ERROR:' "$tap_log"; then exit 1; fi
    grep -q '^ok ' "$tap_log" || exit 1
  done
  PGHOST=127.0.0.1 PGPORT="$cloud_port" PGDATABASE=postgres python3 "$repo_root/scripts/test-owner-model-confirm-expiry-native.py" "$pg_bin/psql"
  "${psql[@]}" -f "$repo_root/scripts/sql/owner-model-o1-reversal.sql"
  "${psql[@]}" -f "$repo_root/supabase/rollbacks/0446_owner_model_agent_management.down.sql"
  "${psql[@]}" -c "do \$\$ begin if (select enabled from atum_private.agent_management_policy) then raise exception 'O1 reversal failed';end if;end \$\$"
  "${psql[@]}" -f "$repo_root/supabase/migrations/0446_owner_model_agent_management.sql"
  "${psql[@]}" -c "do \$\$ begin if not (select enabled from atum_private.agent_management_policy) or not exists(select 1 from atum_private.agent_management_proposals) then raise exception 'O1 reapply lost rows';end if;end \$\$"
  "${psql[@]}" -f "$repo_root/scripts/sql/owner-model-o1-reversal-check.sql"
  PGHOST=127.0.0.1 PGPORT="$cloud_port" PGDATABASE=postgres python3 "$repo_root/scripts/test-owner-model-finish-expiry-native.py" "$pg_bin/psql"
  echo OWNER_MODEL_O1_OK
  exit 0
fi
if [[ "$cloud_test_only" == 0450_company_agent_presentation_cleanup ]]; then
  for suite in 0450_company_agent_presentation_cleanup 0450_company_agent_private_cleanup; do
    tap_log="$cloud_data/$suite.log"
    "${psql[@]}" -At -f "$repo_root/supabase/tests/$suite.test.sql" >"$tap_log" 2>&1 || { cat "$tap_log"; exit 1; }
    cat "$tap_log"
    if grep -Eq '^not ok|Looks like you|^ERROR:' "$tap_log"; then exit 1; fi
    grep -q '^ok ' "$tap_log" || exit 1
    awk '/^ok / {count++} /^1[.][.][0-9]+$/ {split($0,p,"[.][.]");plan=p[2]}
      END {exit !(count>0 && count==plan)}' "$tap_log" || { echo "invalid TAP plan: $suite"; exit 1; }
  done
  echo COMPANY_AGENT_PRESENTATION_CLEANUP_OK
  exit 0
fi
if [[ "$cloud_test_only" == 0444_company_agent_native_requeue ]]; then
  for suite in 0442_company_agent_full_power 0442_company_agent_channel 0444_company_agent_native_requeue 0444_company_agent_private_requeue; do
    tap_log="$cloud_data/$suite.log"
    "${psql[@]}" -At -f "$repo_root/supabase/tests/$suite.test.sql" >"$tap_log" 2>&1 || { cat "$tap_log"; exit 1; }
    cat "$tap_log"
    if grep -Eq '^not ok|Looks like you|^ERROR:' "$tap_log"; then exit 1; fi
    grep -q '^ok ' "$tap_log" || exit 1
    awk '/^ok / {count++} /^1[.][.][0-9]+$/ {split($0,p,"[.][.]");plan=p[2]}
      END {exit !(count>0 && count==plan)}' "$tap_log" || { echo "invalid TAP plan: $suite"; exit 1; }
  done
  (cd "$repo_root" && python3 scripts/test-company-native-recovery-contention.py)
  echo COMPANY_AGENT_NATIVE_REQUEUE_OK
  exit 0
fi
if [[ "$cloud_test_only" == 0448_owner_model_canonical ]]; then
  for suite in 0028_memory_consent_context_binding 0448_owner_model_check_legacy; do
    log="$cloud_data/$suite.log"
    "${psql[@]}" -At -f "$repo_root/supabase/tests/$suite.test.sql" >"$log" 2>&1 || { cat "$log"; exit 1; }
    cat "$log"
    if grep -Eq '^not ok|Looks like you|^ERROR:' "$log"; then exit 1; fi
  done
  echo OWNER_MODEL_0448_CANONICAL_OK
  exit 0
fi

if [[ "$cloud_test_only" == 0442_company_agent_canonical ]]; then
  for suite in 0028_memory_consent_context_binding 0404_company_private_cos_erasure 0442_company_agent_full_power 0442_company_agent_channel; do
    "${psql[@]}" -At -f "$repo_root/supabase/tests/$suite.test.sql" >"$cloud_data/$suite.log" 2>&1 || {
      cat "$cloud_data/$suite.log"; exit 1;
    }
    cat "$cloud_data/$suite.log"
    if grep -Eq '^not ok|Looks like you|^ERROR:' "$cloud_data/$suite.log"; then exit 1; fi
  done
  canonical_psql=("${psql[@]}")
  if [[ "$cloud_max" > 0443 ]]; then canonical_psql+=(-d canonical_pre0444); fi
  "${canonical_psql[@]}" -f "$repo_root/supabase/rollbacks/0442_company_agent_full_power.down.sql"
  "${canonical_psql[@]}" -f "$repo_root/scripts/sql/company-agent-rollback-check.sql"
  while IFS= read -r signature; do
    if "${canonical_psql[@]}" -v target="$signature" -f "$repo_root/scripts/sql/company-agent-predecessor-drift.sql" \
      -f "$repo_root/supabase/migrations/0442_company_agent_full_power.sql" >"$cloud_data/canonical-drift.log" 2>&1; then
      echo "0442 accepted drift: $signature"; exit 1
    fi
    grep -q '0442 predecessor drift' "$cloud_data/canonical-drift.log" || { cat "$cloud_data/canonical-drift.log"; exit 1; }
    echo "COMPANY_AGENT_CANONICAL_DRIFT_REFUSED $signature"
  done < <("${canonical_psql[@]}" -Atc 'select signature from public.fp_predecessors_before order by signature')
  "${canonical_psql[@]}" -f "$repo_root/supabase/migrations/0442_company_agent_full_power.sql"
  echo 'COMPANY_AGENT_CANONICAL_OK all_history rollback_reapply'
  exit 0
fi

if [[ "$cloud_test_only" == 0442_company_agent_full_power ]]; then
  "${psql[@]}" -c "create extension if not exists pgtap with schema extensions"
  for phase in first reapplied; do
    tap_log="$cloud_data/full-power-$phase.log"
    "${psql[@]}" -At -f "$repo_root/supabase/tests/0442_company_agent_full_power.test.sql" >"$tap_log" 2>&1 || { cat "$tap_log"; exit 1; }
    cat "$tap_log"
    if grep -Eq '^not ok|Looks like you|^ERROR:' "$tap_log"; then exit 1; fi
    channel_log="$cloud_data/channel-$phase.log"
    "${psql[@]}" -At -f "$repo_root/supabase/tests/0442_company_agent_channel.test.sql" >"$channel_log" 2>&1 || { cat "$channel_log"; exit 1; }
    cat "$channel_log"
    node "$repo_root/scripts/sql/company-agent-native-seam.mjs" "$tap_log"
    "${ATUM_COMPANY_AGENT_C2A_RUNNER:-node}" "$repo_root/scripts/sql/company-agent-namespace-seam.mjs" "$tap_log"
    node "$repo_root/scripts/sql/company-agent-native-seam.mjs" "$channel_log"
    if [[ -n "${ATUM_COMPANY_AGENT_GATEWAY_PYTHON:-}" ]]; then
      PYTHONPATH="$repo_root/services/gateway" "$ATUM_COMPANY_AGENT_GATEWAY_PYTHON" \
        "$repo_root/scripts/sql/company-agent-native-seam.py" "$tap_log" "$channel_log"
    fi
    if grep -Eq '^not ok|Looks like you|^ERROR:' "$channel_log"; then exit 1; fi
    [[ "$phase" == reapplied ]] && break
    "${psql[@]}" -f "$repo_root/supabase/rollbacks/0442_company_agent_full_power.down.sql"
    [[ "$("${psql[@]}" -Atc "select p.prosrc=b.body from pg_proc p cross join public.fp_assignments_before b
      where p.oid='atum.cloud_controller_assignments(uuid,text,bigint)'::regprocedure")" == t ]] || { echo '0442 down did not restore 0441 assignments'; exit 1; }
    echo 'COMPANY_AGENT_0441_ROLLBACK_BODY_OK'
    "${psql[@]}" -f "$repo_root/scripts/sql/company-agent-rollback-check.sql"
    "${psql[@]}" -f "$repo_root/supabase/migrations/0442_company_agent_full_power.sql"
  done
  [[ "$("${psql[@]}" -Atc "select count(*)>0 and bool_and(b.row=to_jsonb(a)) from public.fp_legacy_before b join atum_private.company_ai_agents a on a.company=(b.row->>'company')::uuid")" == t ]] || exit 1
  if [[ -n "${ATUM_COMPANY_AGENT_GATEWAY_PYTHON:-}" ]]; then
    ATUM_CLOUD_TEST_PORT="$cloud_port" "$ATUM_COMPANY_AGENT_GATEWAY_PYTHON"       "$repo_root/scripts/sql/company-agent-native-contention.py"
  fi
  echo 'COMPANY_AGENT_FULL_POWER_OK seeded_legacy_unchanged rollback_reapply'
  exit 0
fi

# Focused 0427 proof at the assembled head, before unrelated historical rollback
# fixtures. The dedicated source-authority harness also exercises held-history,
# staged out-of-order apply, Shell seams and the guarded rollback.
if [[ "$cloud_test_only" == "0427_agent_source_gate_authority,0427_source_transport_fleet" ]]; then
  [[ "$cloud_max" > 0426 ]] || { echo "0427 suites require max >= 0427" >&2; exit 1; }
  # Remove the disposable 0366 replay seed; admission fixtures supply their own singleton.
  "${psql[@]}" -c 'delete from atum_private.cloud_dispatch_policy'
  source_assertions=0
  for stem in 0427_agent_source_gate_authority 0427_source_transport_fleet; do
    tap_log="$cloud_data/$stem.log"
    "${psql[@]}" -At -f "$repo_root/supabase/tests/$stem.test.sql" >"$tap_log" 2>&1 || { cat "$tap_log"; exit 1; }
    cat "$tap_log"
    if grep -Eq '^not ok|Looks like you|^ERROR:' "$tap_log"; then exit 1; fi
    assertions="$(grep -c '^ok ' "$tap_log")"
    [[ "$assertions" -gt 0 ]] || { echo "No executed assertions: $stem" >&2; exit 1; }
    source_assertions=$((source_assertions + assertions))
  done
  echo "CLOUD_NATIVE_FOCUSED_OK files=$cloud_test_only assertions=$source_assertions migrations=$cloud_count max=$cloud_max"
  exit 0
fi

# Card profiles run before historical rollback proofs using pre-upgrade fixtures.
if [[ "$cloud_test_only" == 0432_company_cos_profiles ]]; then
  [[ "$cloud_max" > 0431 ]] || { echo '0432 suite requires max >= 0432' >&2; exit 1; }
  "${psql[@]}" -f "$repo_root/scripts/sql/company-cos-profile-post0432.sql" >"$cloud_data/profile-post.log" 2>&1 || { cat "$cloud_data/profile-post.log"; exit 1; }
  profile_assertions=0
  "${psql[@]}" -At -f "$repo_root/scripts/sql/company-cos-profile-upgrade.test.sql" >"$cloud_data/profile-upgrade-tap.log" 2>&1 || { cat "$cloud_data/profile-upgrade-tap.log"; exit 1; }
  cat "$cloud_data/profile-upgrade-tap.log"
  if grep -Eq '^not ok|Looks like you|^ERROR:' "$cloud_data/profile-upgrade-tap.log"; then exit 1; fi
  for stem in 0432_company_cos_profiles; do
    tap_log="$cloud_data/$stem-profile.log"
    "${psql[@]}" -At -f "$repo_root/supabase/tests/$stem.test.sql" >"$tap_log" 2>&1 || { cat "$tap_log"; exit 1; }
    cat "$tap_log"
    if grep -Eq '^not ok|Looks like you|^ERROR:' "$tap_log"; then exit 1; fi
    assertions="$(grep -c '^ok ' "$tap_log")"
    [[ "$assertions" -gt 0 ]] || exit 1
    profile_assertions=$((profile_assertions + assertions))
  done
  echo "CLOUD_NATIVE_FOCUSED_OK files=$cloud_test_only assertions=$profile_assertions migrations=$cloud_count max=$cloud_max"
  exit 0
fi

# 0423 owns seeded managed-home lease down/up proof before inherited rollback lanes.
if [[ "$cloud_test_only" == 0431_openrouter_picker_catalog ]]; then
  [[ "$("${psql[@]}" -Atc "select bool_and(before_snapshot = public.openrouter_snapshot_for_case(owner,agent,choice)
    and jsonb_array_length(before_snapshot->'models')=2) from public.openrouter_snapshot_cases")" == t ]] || { echo '0431 changed installed-client snapshot'; exit 1; }
  echo 'OPENROUTER_SNAPSHOT_UNCHANGED_OK cases=default,nguyet-thuc,nhat-thuc models=2'
  # Real database → frozen policy seam for every curated row and monetary bound.
  "${psql[@]}" -Atc "select jsonb_agg(jsonb_build_object(
    'alias',alias,'providerModel',provider_model,'providerCanonical',provider_canonical,
    'contextBudget',context_tokens,'outputBudget',max_output_tokens,
    'efforts',efforts,'defaultEffort',default_effort,
    'inputUsdPerMtok',input_usd_per_mtok,'outputUsdPerMtok',output_usd_per_mtok,
    'maxTurnMicroProtons',max_turn_micro_protons,'active',active) order by sort_order)
    from atum_private.matrix_model_catalog" >"$cloud_data/catalog.json"
  "${psql[@]}" -Atc "select aliases from atum_private.cloud_dispatch_policy where singleton" >"$cloud_data/aliases.json"
  python3 - "$cloud_data/catalog.json" "$repo_root/spec/model-choice/v1.7/fixtures/shelf-policy.json" "$cloud_data/aliases.json" <<'PYSEAM'
import json,sys
actual=json.load(open(sys.argv[1]))
policy=json.load(open(sys.argv[2]))
expected=[{key:(row[key] if key!='active' else row['alias'] in ('nguyet-thuc','nhat-thuc')) for key in actual[0]} for row in policy['models']]
assert actual == expected, 'database catalog differs from frozen policy'
assert json.load(open(sys.argv[3])) == ['default','nguyet-thuc','nhat-thuc']
print('OPENROUTER_DB_POLICY_SEAM_OK aliases='+str(len(actual)))
PYSEAM
  "${psql[@]}" -Atc "select jsonb_build_object(
    'policy',(select to_jsonb(p) from atum_private.matrix_model_policy p where singleton),
    'dispatch',(select to_jsonb(d) from atum_private.cloud_dispatch_policy d where singleton),
    'models',(select jsonb_agg(to_jsonb(c) order by sort_order) from atum_private.matrix_model_catalog c))" >"$cloud_data/post-0431.json"
  node "$repo_root/scripts/test-openrouter-controller-pins.mjs" "$cloud_data/post-0431.json" "${ATUM_PLATFORM_REPO:-$repo_root}" "${ATUM_PLATFORM_REF:-HEAD}"
  # A safe down/up proof restores the exact old objects without reinterpreting grants.
  "${psql[@]}" -f "$repo_root/supabase/rollbacks/0431_openrouter_picker_catalog.down.sql" >"$cloud_data/down.log" 2>&1 || { cat "$cloud_data/down.log"; exit 1; }
  [[ "$("${psql[@]}" -Atc "select
    p.policy is not distinct from (select jsonb_agg(to_jsonb(x)) from atum_private.matrix_model_policy x)
    and p.models is not distinct from (select jsonb_agg(to_jsonb(x) order by alias) from atum_private.matrix_model_catalog x)
    and p.dispatch is not distinct from (select jsonb_agg(to_jsonb(x)) from atum_private.cloud_dispatch_policy x)
    and p.company is not distinct from (select jsonb_agg(to_jsonb(x)) from atum_private.company_funding_policy x)
    and p.grants is not distinct from (select jsonb_agg(to_jsonb(x) order by token_digest) from atum_private.cloud_model_grants x)
    from public.openrouter_pre_0431 p")" == t ]] || { echo '0431 rollback changed live objects'; exit 1; }
  "${psql[@]}" -f "$repo_root/supabase/migrations/0431_openrouter_picker_catalog.sql" >"$cloud_data/reapply.log" 2>&1 || { cat "$cloud_data/reapply.log"; exit 1; }
  # Activation must invalidate this dormant-state rollback. The failed session
  # rolls its temporary active flag back automatically; no state is left behind.
  { echo 'begin;'; echo "update atum_private.matrix_model_catalog set active=true where alias='opus';";
    cat "$repo_root/supabase/rollbacks/0431_openrouter_picker_catalog.down.sql"; } >"$cloud_data/unsafe-down.sql"
  if "${psql[@]}" -f "$cloud_data/unsafe-down.sql" >"$cloud_data/unsafe-down.log" 2>&1; then
    echo '0431 rollback accepted an activated shelf'; exit 1
  fi
  grep -q '0431 rollback refused' "$cloud_data/unsafe-down.log" || { cat "$cloud_data/unsafe-down.log"; exit 1; }
  echo 'OPENROUTER_ROLLBACK_REAPPLY_OK live_rows+policy+dispatch+company+grants=unchanged'
  # Historical admission fixtures insert their own disposable dispatch singleton.
  "${psql[@]}" -c 'delete from atum_private.cloud_dispatch_policy'
  for suite in 0431_openrouter_picker_catalog 0269_daily_cap_mac 0268_daily_cap_enforcement; do
    log_file="$cloud_data/$suite.tap"
    if [[ "$suite" == 0269_daily_cap_mac ]]; then
      "${psql[@]}" -c "set test.model_alias='sonnet'" -At -f "$repo_root/supabase/tests/$suite.test.sql" >"$log_file" 2>&1 || { cat "$log_file"; exit 1; }
    else
      "${psql[@]}" -At -f "$repo_root/supabase/tests/$suite.test.sql" >"$log_file" 2>&1 || { cat "$log_file"; exit 1; }
    fi
    cat "$log_file"
    if grep -Eq '^not ok|Looks like you|^ERROR:' "$log_file"; then exit 1; fi
    grep -q '^ok ' "$log_file" || exit 1
  done
  echo "OPENROUTER_NATIVE_OK migration=0431 cap=0269,0268"
  exit 0
fi

if [[ "$cloud_test_only" == 0423_executor_lease_selection_reason ]]; then
  lease_tap_log="$cloud_data/0423-lease-selection.log"
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0423_executor_lease_selection_reason.test.sql" >"$lease_tap_log" 2>&1 || {
    cat "$lease_tap_log" >&2; exit 1;
  }
  cat "$lease_tap_log"
  if grep -Eq '^not ok|Looks like you|^ERROR:' "$lease_tap_log"; then exit 1; fi
  lease_assertions="$(grep -c '^ok ' "$lease_tap_log")"
  [[ "$lease_assertions" -gt 0 ]] || exit 1
  echo "CLOUD_NATIVE_FOCUSED_OK files=$cloud_test_only assertions=$lease_assertions migrations=$cloud_count max=$cloud_max"
  exit 0
fi

# Host-device regression owns its seeded transaction, including exact-body down/up proof.
# Run it before inherited rollback lanes can peel the current resolver definitions.
if [[ "$cloud_max" > 0421 && ( -z "$cloud_test_only" || "$cloud_test_only" == 0422_agent_home_host_device ) ]]; then
  host_tap_log="$cloud_data/0422-host-device.log"
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0422_agent_home_host_device.test.sql" >"$host_tap_log" 2>&1 || {
    cat "$host_tap_log" >&2; exit 1;
  }
  cat "$host_tap_log"
  if grep -Eq '^not ok|Looks like you|^ERROR:' "$host_tap_log"; then exit 1; fi
  host_assertions="$(grep -c '^ok ' "$host_tap_log")"
  [[ "$host_assertions" -gt 0 ]] || { echo '0422 executed no assertions' >&2; exit 1; }
  echo "CLOUD_HOST_DEVICE_OK assertions=$host_assertions rollback=exact reapply=passed"
  if [[ "$cloud_test_only" == 0422_agent_home_host_device ]]; then
    echo "CLOUD_NATIVE_FOCUSED_OK files=$cloud_test_only assertions=$host_assertions migrations=$cloud_count max=$cloud_max"
    exit 0
  fi
fi

# Brief successor proof bypasses unrelated cloud-file fixtures and old-generation rollback lanes.
if [[ "$cloud_test_only" == "0421_morning_brief_open_originals" ]]; then
  brief_up="$repo_root/supabase/migrations/0421_morning_brief_open_originals.sql"
  brief_down="$repo_root/supabase/rollbacks/0421_morning_brief_open_originals.down.sql"
  run_brief_tap() {
    local suite
    for suite in 0273_main_agent_morning_brief 0274_morning_brief_v3 0327_morning_brief_v4 0362_morning_brief_investigate_first 0421_morning_brief_open_originals; do
      if [[ "${1:-current}" == rollback && "$suite" == 0421_morning_brief_open_originals ]]; then continue; fi
      "${psql[@]}" -At -f "$repo_root/supabase/tests/$suite.test.sql" >"$cloud_data/$suite.log" 2>&1 || {
        cat "$cloud_data/$suite.log" >&2; exit 1;
      }
      cat "$cloud_data/$suite.log"
      if grep -Eq '^not ok|Looks like you|^ERROR:' "$cloud_data/$suite.log"; then exit 1; fi
      grep -q '^ok ' "$cloud_data/$suite.log" || exit 1
    done
  }
  run_brief_tap
  echo 'BRIEF_0421_DEFAULTS phase=post'
  run_brief_proof_sql 0421_default_routines
  run_brief_proof_sql 0421_preserved_producers
  if "${psql[@]}" -1 -f "$brief_up" >"$cloud_data/0421-twice.log" 2>&1; then
    echo "0421 accepted double apply" >&2; exit 1
  fi
  grep -q '0421 refused: morning-brief v6 already exists' "$cloud_data/0421-twice.log"
  "${psql[@]}" -1 -f "$brief_down" >"$cloud_data/0421-down.log" 2>&1
  "${psql[@]}" -1 -f "$brief_down" >>"$cloud_data/0421-down.log" 2>&1
  [[ "$("${psql[@]}" -Atc "select to_regprocedure('atum_private.hoi_tham_instruction_v6(text)') is null
    and position('hoi_tham_instruction_v5' in pg_get_functiondef('atum_private.ensure_default_routines(uuid)'::regprocedure))>0")" == t ]]
  echo 'BRIEF_0421_DEFAULTS phase=rollback'
  run_brief_proof_sql 0421_default_routines
  run_brief_proof_sql 0421_rollback_bodies
  run_brief_tap rollback
  "${psql[@]}" -1 -f "$brief_up" >"$cloud_data/0421-reapply.log" 2>&1
  run_brief_tap
  echo 'BRIEF_0421_DEFAULTS phase=reapply'
  run_brief_proof_sql 0421_default_routines
  run_brief_proof_sql 0421_preserved_producers
  echo "CLOUD_MORNING_BRIEF_V6_OK double_apply=refused rollback=repeatable reapply=passed"
  exit 0
fi
if [[ "$cloud_test_only" == "0456_account_oauth_connections" ]]; then
  tap_log="$cloud_data/g13.log"
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0456_account_oauth_connections.test.sql" >"$tap_log" 2>&1 || { cat "$tap_log"; exit 1; }
  cat "$tap_log"
  if grep -Eq '^not ok|Looks like you|^ERROR:' "$tap_log"; then exit 1; fi
  grep -q '^ok ' "$tap_log" || exit 1
  echo "G13_NATIVE_OK migrations=$cloud_count"
  exit 0
fi
if [[ "$cloud_test_only" == "0366_cloud_model_limits_64k_140k" ]]; then
  tap_log="$cloud_data/tap-0366_cloud_model_limits_64k_140k.log"
  bash "$repo_root/scripts/run-model-policy-pgtap.sh" "$repo_root/supabase/tests/0366_cloud_model_limits_64k_140k.test.sql" "${psql[@]}" -At \
    >"$tap_log" 2>&1 || { cat "$tap_log" >&2; exit 1; }
  cat "$tap_log"
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' "$tap_log"; then exit 1; fi
  cloud_test_assertions="$(grep -c '^ok ' "$tap_log")"
  [[ "$cloud_test_assertions" -gt 0 ]] || { echo "No executed assertions: 0366 focused" >&2; exit 1; }
  echo "CLOUD_NATIVE_FOCUSED_OK files=$cloud_test_only assertions=$cloud_test_assertions migrations=$cloud_count max=$cloud_max"
  exit 0
fi
if [[ "$cloud_test_only" == "0436_nhat_thuc_terra" ]]; then
  if [[ "$cloud_max" > 0436 && "$terra_late_apply" == 1 ]]; then
    [[ "$("${psql[@]}" -Atc 'select to_jsonb(b)=to_jsonb(a) from public.terra_late_before b cross join public.terra_late_state a')" == t ]] || {
      echo '0436 changed wallet/trial state or replaced a later function' >&2; exit 1;
    }
    echo 'CLOUD_TERRA_LATE_APPLY_OK order=0437,0438,0436 wallet_and_functions=unchanged'
  fi
  if [[ "$cloud_max" > 0436 ]]; then
    # The replay seeds an operated dispatch row for 0366. The generic CI database
    # has no operational row; historical suites create their own R1/default fixture.
    "${psql[@]}" -c 'create table public.terra_dispatch_saved as select * from atum_private.cloud_dispatch_policy; delete from atum_private.cloud_dispatch_policy'
    for suite in 0242_managed_model_lineup_policy 0251_lineup_open_cloud 0366_cloud_model_limits_64k_140k 0431_openrouter_picker_catalog; do
      bash "$repo_root/scripts/run-model-policy-pgtap.sh" "$repo_root/supabase/tests/$suite.test.sql" "${psql[@]}" -At \
        >"$cloud_data/checkpoint-$suite.log" 2>&1 || { cat "$cloud_data/checkpoint-$suite.log"; exit 1; }
      cat "$cloud_data/checkpoint-$suite.log"
      if grep -Eq '^not ok|Looks like you|^ERROR:' "$cloud_data/checkpoint-$suite.log"; then exit 1; fi
    done
    "${psql[@]}" -c 'insert into atum_private.cloud_dispatch_policy select * from public.terra_dispatch_saved; drop table public.terra_dispatch_saved'
    echo 'CLOUD_TERRA_HISTORICAL_CHECKPOINTS_OK suites=4 unchanged_assertions=true'
  fi
  run_terra_tap() {
    local suffix="$1"
    local tap_log="$cloud_data/tap-0436-$suffix.log"
    "${psql[@]}" -At -f "$repo_root/supabase/tests/0436_nhat_thuc_terra.test.sql" \
      >"$tap_log" 2>&1 || { cat "$tap_log" >&2; exit 1; }
    cat "$tap_log"
    if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' "$tap_log"; then exit 1; fi
    grep -c '^ok ' "$tap_log"
  }
  first_assertions="$(run_terra_tap first | tee /dev/stderr | tail -1)"
  [[ "$first_assertions" -gt 0 ]] || { echo "No executed assertions: 0436 focused" >&2; exit 1; }
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0436_nhat_thuc_terra.down.sql" \
    >"$cloud_data/0436-down.log" 2>&1 || { cat "$cloud_data/0436-down.log" >&2; exit 1; }
  [[ "$("${psql[@]}" -Atc "select provider_model='openai/gpt-6.1-sol'
    and max_turn_micro_protons=43514496000 from atum_private.matrix_model_catalog where alias='nhat-thuc'")" == t ]] || {
    echo "0436 rollback did not restore Sol" >&2; exit 1;
  }
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0436_nhat_thuc_terra.sql" \
    >"$cloud_data/0436-reapply.log" 2>&1 || { cat "$cloud_data/0436-reapply.log" >&2; exit 1; }
  second_assertions="$(run_terra_tap reapply | tee /dev/stderr | tail -1)"
  [[ "$second_assertions" -eq "$first_assertions" ]] || {
    echo "0436 reapply assertion count changed: $first_assertions -> $second_assertions" >&2; exit 1;
  }
  echo "CLOUD_NHAT_THUC_TERRA_ROLLBACK_REAPPLY_OK migration=0436 assertions=$second_assertions"
  echo "CLOUD_NATIVE_FOCUSED_OK files=$cloud_test_only assertions=$((first_assertions+second_assertions)) migrations=$cloud_count max=$cloud_max"
  exit 0
fi
if [[ "$cloud_test_only" == "0388_company_ai_identity_recovery" ]]; then
  tap_log="$cloud_data/tap-0388_company_ai_identity_recovery.log"
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0388_company_ai_identity_recovery.test.sql" \
    >"$tap_log" 2>&1 || { cat "$tap_log" >&2; exit 1; }
  cat "$tap_log"
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' "$tap_log"; then exit 1; fi
  first_assertions="$(grep -c '^ok ' "$tap_log")"
  [[ "$first_assertions" -gt 0 ]] || { echo "No executed assertions: 0388 focused" >&2; exit 1; }
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0388_company_ai_identity_recovery.down.sql" \
    >"$cloud_data/0388-down.log" 2>&1 || { cat "$cloud_data/0388-down.log" >&2; exit 1; }
  [[ "$("${psql[@]}" -Atc "select
      to_regprocedure('atum.company_ai_identity_recover(text,uuid,uuid,uuid,uuid,text)') is null
      and not exists(select 1 from information_schema.columns where table_schema='atum_private'
        and table_name='company_ai_session_operations' and column_name='recovery_request')")" == t ]] || {
    echo "0388 rollback left recovery authority installed" >&2; exit 1;
  }
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0388_company_ai_identity_recovery.sql" \
    >"$cloud_data/0388-reapply.log" 2>&1 || { cat "$cloud_data/0388-reapply.log" >&2; exit 1; }
  reapply_log="$cloud_data/tap-0388_company_ai_identity_recovery-reapply.log"
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0388_company_ai_identity_recovery.test.sql" \
    >"$reapply_log" 2>&1 || { cat "$reapply_log" >&2; exit 1; }
  cat "$reapply_log"
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' "$reapply_log"; then exit 1; fi
  reapply_assertions="$(grep -c '^ok ' "$reapply_log")"
  [[ "$reapply_assertions" -eq "$first_assertions" ]] || {
    echo "0388 reapply assertion count changed: $first_assertions -> $reapply_assertions" >&2; exit 1;
  }
  echo "CLOUD_COMPANY_AI_IDENTITY_RECOVERY_ROLLBACK_REAPPLY_OK migration=0388 assertions=$reapply_assertions"
  echo "CLOUD_NATIVE_FOCUSED_OK files=$cloud_test_only assertions=$((first_assertions+reapply_assertions)) migrations=$cloud_count max=$cloud_max"
  exit 0
fi
if [[ "$cloud_test_only" == "0391_company_session_rotation_keep" ]]; then
  tap_log="$cloud_data/tap-0391_company_session_rotation_keep.log"
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0391_company_session_rotation_keep.test.sql" \
    >"$tap_log" 2>&1 || { cat "$tap_log" >&2; exit 1; }
  cat "$tap_log"
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' "$tap_log"; then exit 1; fi
  first_assertions="$(grep -c '^ok ' "$tap_log")"
  [[ "$first_assertions" -gt 0 ]] || { echo "No executed assertions: 0391 focused" >&2; exit 1; }
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0391_company_session_rotation_keep.down.sql" \
    >"$cloud_data/0391-down.log" 2>&1 || { cat "$cloud_data/0391-down.log" >&2; exit 1; }
  [[ "$("${psql[@]}" -Atc "select
      to_regprocedure('atum.company_ai_session_retain(uuid,text,uuid,jsonb)') is null
      and not exists(select 1 from information_schema.columns where table_schema='atum_private'
        and column_name='session_operation_at')")" == t ]] || {
    echo "0391 rollback left retain authority installed" >&2; exit 1;
  }
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0391_company_session_rotation_keep.sql" \
    >"$cloud_data/0391-reapply.log" 2>&1 || { cat "$cloud_data/0391-reapply.log" >&2; exit 1; }
  reapply_log="$cloud_data/tap-0391_company_session_rotation_keep-reapply.log"
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0391_company_session_rotation_keep.test.sql" \
    >"$reapply_log" 2>&1 || { cat "$reapply_log" >&2; exit 1; }
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' "$reapply_log"; then cat "$reapply_log" >&2; exit 1; fi
  reapply_assertions="$(grep -c '^ok ' "$reapply_log")"
  [[ "$reapply_assertions" -eq "$first_assertions" ]] || {
    echo "0391 reapply assertion count changed: $first_assertions -> $reapply_assertions" >&2; exit 1;
  }
  echo "CLOUD_COMPANY_SESSION_ROTATION_KEEP_ROLLBACK_REAPPLY_OK migration=0391 assertions=$reapply_assertions"
  echo "CLOUD_NATIVE_FOCUSED_OK files=$cloud_test_only assertions=$((first_assertions+reapply_assertions)) migrations=$cloud_count max=$cloud_max"
  exit 0
fi

# Production deliberately skipped this exact historical set (0307 is now
# applied there after the owner opened Team Space). Rebuild that shape in a
# second native PG17 database, then prove 0314 forward, rollback and reapply.
# This catches dependencies on held migrations that a full replay hides.
#
# The production-shaped history lives in its own cluster: roles are
# cluster-wide, and the clean replay above runs 0190 (creating ledger_operator),
# which would hide exactly the held-role dependency this shape must expose.
if [[ "$cloud_max" > 0313 ]]; then
  production_db=agent_hire_production_shape
  production_port="${ATUM_CLOUD_TEST_PROD_PORT:-$((cloud_port+1))}"
  if "$pg_bin/pg_isready" -h 127.0.0.1 -p "$production_port" >/dev/null 2>&1; then
    echo "refusing occupied PostgreSQL port $production_port" >&2; exit 1
  fi
  prod_data="$(mktemp -d "${TMPDIR:-/tmp}/atum-cloud-prod-pg.XXXXXX")"
  LC_ALL=C "$pg_bin/initdb" -D "$prod_data/data" -A trust --no-locale -E UTF8 >/dev/null
  "$pg_bin/pg_ctl" -D "$prod_data/data" -o "-h 127.0.0.1 -p $production_port -c timezone=UTC" \
    -w start >"$prod_data/start.log"
  prod_root_psql=("$pg_bin/psql" -X -q -h 127.0.0.1 -p "$production_port" -d postgres -v ON_ERROR_STOP=1)
  "${prod_root_psql[@]}" -c "create database $production_db" >/dev/null
  production_psql=("$pg_bin/psql" -X -q -h 127.0.0.1 -p "$production_port" -d "$production_db" -v ON_ERROR_STOP=1)
  # The isolated cluster supplies only the platform-provided Supabase roles;
  # every ledger/ingress role must come from an applied migration, exactly as
  # in production. In particular no held migration may be faked here.
  sed -e "s/alter database postgres /alter database $production_db /" \
    "$repo_root/scripts/cloud-native-bootstrap.sql" >"$cloud_data/production-shape-bootstrap.sql"
  "${production_psql[@]}" -f "$cloud_data/production-shape-bootstrap.sql" \
    >"$cloud_data/production-shape-bootstrap.log"
  # No held migration has run here yet, so the role 0190 creates must not exist.
  [[ "$("${production_psql[@]}" -Atc "select count(*) from pg_roles where rolname='ledger_operator'")" == 0 ]] || {
    echo "production-shaped bootstrap created held 0190's ledger_operator role" >&2; exit 1;
  }
  production_count=0
  for migration in "$repo_root"/supabase/migrations/[0-9][0-9][0-9][0-9]_*.sql; do
    name="$(basename "$migration")"; version="${name:0:4}"
    # 0314 itself is applied explicitly below after the shape is proven.
    [[ "$version" > 0313 ]] && continue
    case " 0074 0173 0190 0191 0192 0193 0202 0231 0232 0254 0261 0272 " in
      *" $version "*) continue ;;
    esac
    if [[ "$name" == 0013_specialist_turn_dispatch.sql ]]; then
      sed '/^create extension if not exists pg_net /d; /^create extension if not exists pg_cron;/d' \
        "$migration" >"$cloud_data/production-shape-0013.sql"
      migration="$cloud_data/production-shape-0013.sql"
    fi
    "${production_psql[@]}" -1 -f "$migration" >"$cloud_data/production-shape-replay.log" 2>&1 || {
      echo "Production-shape replay failed: $name" >&2
      cat "$cloud_data/production-shape-replay.log" >&2; exit 1;
    }
    production_count=$((production_count+1))
  done
  # The shape must be exactly production's: 0146's create_begin (0192 held), no
  # claw_back in the ledger check, and 0307 present.
  [[ "$("${production_psql[@]}" -Atc "select md5(prosrc) from pg_proc where oid='atum.matrix_agent_create_begin(uuid,uuid,text)'::regprocedure")" \
      == c1d49fd0bbbca496083be67fb7a32d98 ]] || {
    echo "production shape did not retain 0146's create_begin" >&2; exit 1;
  }
  [[ "$("${production_psql[@]}" -Atc "select position('claw_back' in pg_get_constraintdef(oid))=0
      and position('agent_hire' in pg_get_constraintdef(oid))=0
      from pg_constraint where conname='operations_kind_check' and conrelid='ledger.operations'::regclass")" == t ]] || {
    echo "production shape ledger check is not the pre-0190 set" >&2; exit 1;
  }
  [[ "$("${production_psql[@]}" -Atc "select obj_description(oid) like '0307:%'
      from pg_proc where oid=to_regprocedure('atum_private.company_admitted(uuid)')")" == t ]] || {
    echo "production shape is missing applied 0307" >&2; exit 1;
  }
  "${production_psql[@]}" -1 -f "$repo_root/supabase/migrations/0314_agent_hire_billing.sql" \
    >"$cloud_data/production-shape-up.log" 2>&1 || {
      cat "$cloud_data/production-shape-up.log" >&2; exit 1;
    }
  "${production_psql[@]}" -At -f "$repo_root/supabase/tests/0314_agent_hire_billing.test.sql" \
    >"$cloud_data/production-shape-tap.log" 2>&1 || {
      cat "$cloud_data/production-shape-tap.log" >&2; exit 1;
    }
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' \
      "$cloud_data/production-shape-tap.log"; then exit 1; fi
  "${production_psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0314_agent_hire_billing.down.sql" \
    >"$cloud_data/production-shape-down.log" 2>&1 || {
      cat "$cloud_data/production-shape-down.log" >&2; exit 1;
    }
  # The rollback restores exactly the pre-0314 production state: 0146's body and
  # the claw_back-free ledger check, with no hire objects left behind.
  [[ "$("${production_psql[@]}" -Atc "select md5(prosrc) from pg_proc where oid='atum.matrix_agent_create_begin(uuid,uuid,text)'::regprocedure")" \
      == c1d49fd0bbbca496083be67fb7a32d98 ]] || {
    echo "0314 production-shape rollback did not restore pre-0192 create_begin" >&2; exit 1;
  }
  [[ "$("${production_psql[@]}" -Atc "select to_regclass('atum_private.agent_hire_seats') is null
      and to_regclass('atum_private.agent_hire_predecessors') is null
      and to_regprocedure('atum_private.agent_hire_pre_create_begin(uuid,uuid,text)') is null
      and to_regprocedure('ledger.charge(uuid,bigint,text,text,text)') is null
      and to_regprocedure('atum.matrix_agent_create_begin(uuid,uuid,text,boolean)') is null
      and position('claw_back' in pg_get_constraintdef((select oid from pg_constraint
        where conname='operations_kind_check' and conrelid='ledger.operations'::regclass)))=0
      and position('agent_hire' in pg_get_constraintdef((select oid from pg_constraint
        where conname='operations_kind_check' and conrelid='ledger.operations'::regclass)))=0")" == t ]] || {
    echo "0314 production-shape rollback left hire state or changed the ledger kinds" >&2; exit 1;
  }
  "${production_psql[@]}" -1 -f "$repo_root/supabase/migrations/0314_agent_hire_billing.sql" \
    >"$cloud_data/production-shape-reapply.log" 2>&1 || {
      cat "$cloud_data/production-shape-reapply.log" >&2; exit 1;
    }
  [[ "$("${production_psql[@]}" -Atc "select position('claw_back' in pg_get_constraintdef(oid))=0
      and position('agent_hire' in pg_get_constraintdef(oid))>0
      from pg_constraint where conname='operations_kind_check' and conrelid='ledger.operations'::regclass")" == t ]] || {
    echo "0314 production-shape reapply fabricated held 0190's claw_back kind or missed the hire kinds" >&2; exit 1;
  }
  echo "CLOUD_AGENT_HIRE_PRODUCTION_SHAPE_OK migrations=$production_count held=0074,0173,0190-0193,0202,0231,0232,0254,0261,0272 applied_0307=yes rollback=reapply"

  # Rebuild the rest of the present production lineage in a clone before the
  # historical rollback exercises mutate the checkpoint below. Production
  # applied 0231/0232 late; after those two files, every post-0314 migration is
  # replayed in canonical order while the deliberately held migrations remain
  # absent from both this database and the isolated cluster's role catalog.
  production_current_db=""
  if [[ "$cloud_max" > 0314 ]]; then
    production_current_db=current_production_shape
    "${prod_root_psql[@]}" -c "create database $production_current_db template $production_db" >/dev/null
    production_current_psql=("$pg_bin/psql" -X -q -h 127.0.0.1 -p "$production_port" \
      -d "$production_current_db" -v ON_ERROR_STOP=1)
    production_current_count=0
    for version in 0231_team_space_project_reader 0232_team_space_project_brief; do
      "${production_current_psql[@]}" -1 -f "$repo_root/supabase/migrations/$version.sql" \
        >"$cloud_data/$version-production-current-replay.log" 2>&1 || {
        echo "Production-shape current replay failed: $version.sql" >&2
        cat "$cloud_data/$version-production-current-replay.log" >&2; exit 1;
      }
      production_current_count=$((production_current_count+1))
    done
    production_current_max=0314
    for migration in "$repo_root"/supabase/migrations/[0-9][0-9][0-9][0-9]_*.sql; do
      name="$(basename "$migration")"; version="${name:0:4}"
      [[ "$version" > 0314 ]] || continue
      [[ "$version" > "$cloud_max" ]] && continue
      case " 0190 0191 0192 0193 0202 0254 0261 0272 " in
        *" $version "*) continue ;;
      esac
      "${production_current_psql[@]}" -1 -f "$migration" \
        >"$cloud_data/$name-production-current-replay.log" 2>&1 || {
        echo "Production-shape current replay failed: $name" >&2
        cat "$cloud_data/$name-production-current-replay.log" >&2; exit 1;
      }
      production_current_count=$((production_current_count+1))
      production_current_max="$version"
    done
    [[ "$("${production_current_psql[@]}" -Atc \
      "select count(*) from pg_roles where rolname='ledger_operator'")" == 0 ]] || {
      echo "production-shaped current replay created held 0190's ledger_operator role" >&2; exit 1;
    }
    echo "CLOUD_PRODUCTION_SHAPE_CURRENT_REPLAY_OK base=0314 late=0231,0232 migrations=$production_current_count max=$production_current_max held=0190,0191,0192,0193,0202,0254,0261,0272 ledger_operator=absent"
  fi

  # Production still holds 0231/0232. Advance that exact held database to the
  # current 0319 head, then apply the original historical files late followed
  # by 0320. This is intentionally distinct from the clean replay above.
  for version in 0315_bot_api_authority 0316_builtin_followup_sweeps 0318_look_packs 0319_bot_api_send_burst; do
    "${production_psql[@]}" -1 -f "$repo_root/supabase/migrations/$version.sql" \
      >"$cloud_data/$version-held-history-up.log" 2>&1 || {
      cat "$cloud_data/$version-held-history-up.log" >&2; exit 1;
    }
  done
  # 0231 is the only held migration that replaces an existing function. The
  # body it replaces must be exactly production's 0225 predecessor; otherwise the
  # forward file would silently overwrite a different, unreviewed body (0314's
  # production break was a dependency on a held migration, not a stale body).
  held_pre_0231_md5="$("${production_psql[@]}" -Atc \
    "select md5(pg_get_functiondef('atum.company_drive_file_ingress_check(text,uuid,text)'::regprocedure))")"
  [[ "$held_pre_0231_md5" == 836dcfa45665feb751c4ff7ee9eb6a56 ]] || {
    echo "production-shaped 0231 predecessor md5 changed: $held_pre_0231_md5" >&2; exit 1;
  }
  [[ "$("${production_psql[@]}" -Atc "select count(*) from pg_proc p join pg_namespace n on n.oid=p.pronamespace
    where n.nspname in ('atum','atum_private') and p.proname like 'company_project_brief%'")" == 0 ]] || {
    echo "production-shaped history already has 0232 brief objects" >&2; exit 1;
  }
  for version in 0231_team_space_project_reader 0232_team_space_project_brief \
      0320_team_space_project_brain_admission 0321_company_ai_identity; do
    "${production_psql[@]}" -1 -f "$repo_root/supabase/migrations/$version.sql" \
      >"$cloud_data/$version-held-history-late.log" 2>&1 || {
      cat "$cloud_data/$version-held-history-late.log" >&2; exit 1;
    }
  done
  held_post_0231_md5="$("${production_psql[@]}" -Atc \
    "select md5(pg_get_functiondef('atum.company_drive_file_ingress_check(text,uuid,text)'::regprocedure))")"
  [[ "$held_post_0231_md5" != "$held_pre_0231_md5" ]] || {
    echo "0231 did not replace the production drive ingress body" >&2; exit 1;
  }
  [[ "$("${production_psql[@]}" -Atc "select position('company_project_readers' in
    pg_get_functiondef('atum.company_drive_file_ingress_check(text,uuid,text)'::regprocedure))>0")" == t ]] || {
    echo "0231 did not install the reader branch" >&2; exit 1;
  }
  [[ "$("${production_psql[@]}" -Atc "select
    to_regprocedure('atum.company_project_reader_work_v4(uuid,text,uuid,uuid)') is not null
    and position('company_channel_expected_members' in pg_get_functiondef(
      'atum_private.company_project_reader_ready_room(uuid,uuid)'::regprocedure))>0
    and position('company_channel_expected_exclusions' in pg_get_functiondef(
      'atum_private.company_project_reader_ready_room(uuid,uuid)'::regprocedure))>0
    and to_regprocedure('atum.company_drive_file_ingress_check(text,uuid,text)') is not null
    and to_regprocedure('atum.company_drive_file_ingress_check_v12(uuid,uuid)') is not null
    and to_regprocedure('atum.company_drive_file_download_check_v12(uuid,uuid)') is not null")" == t ]] || {
    echo "0320 held-history repair did not restore v4 authority and both file generations" >&2; exit 1;
  }
  "${production_psql[@]}" -At -f "$repo_root/supabase/tests/0320_team_space_project_brain_admission.test.sql" \
    >"$cloud_data/0320-held-history-tap.log" 2>&1 || {
    cat "$cloud_data/0320-held-history-tap.log" >&2; exit 1;
  }
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' \
      "$cloud_data/0320-held-history-tap.log"; then cat "$cloud_data/0320-held-history-tap.log" >&2; exit 1; fi
  held_history_assertions="$(grep -c '^ok ' "$cloud_data/0320-held-history-tap.log")"
  [[ "$held_history_assertions" -gt 0 ]] || { echo "No executed assertions: 0320 held history" >&2; exit 1; }
  echo "CLOUD_PROJECT_BRAIN_0320_TWO_HISTORY_OK clean=applied held_0319=late_0231_0232 assertions=$held_history_assertions v1_v2_files=current md5_pre=$held_pre_0231_md5 md5_post=$held_post_0231_md5"
  "${production_psql[@]}" -At -f "$repo_root/supabase/tests/0321_company_ai_identity.test.sql" \
    >"$cloud_data/0321-held-history-tap.log" 2>&1 || {
    cat "$cloud_data/0321-held-history-tap.log" >&2; exit 1;
  }
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' \
      "$cloud_data/0321-held-history-tap.log"; then cat "$cloud_data/0321-held-history-tap.log" >&2; exit 1; fi
  held_history_0321="$(grep -c '^ok ' "$cloud_data/0321-held-history-tap.log")"
  [[ "$held_history_0321" -gt 0 ]] || { echo "No executed assertions: 0321 held history" >&2; exit 1; }
  echo "CLOUD_COMPANY_AI_IDENTITY_0321_PROD_HISTORY_OK applied=late_0231_0232_0320_0321 assertions=$held_history_0321"

  # Release B is unapplied in production from 0322 on: 0231, 0232, 0320 and
  # 0321 landed before the 0322 failure. Continue from that exact state, run
  # every Release B suite, then peel it back. This is the apply order the
  # release runbook recommends, proven on production's migration history rather
  # than a clean replay that already had 0231/0232.
  if [[ "$cloud_max" > 0326 ]]; then
    # 0322 is rebased so it does not require production-held 0190. The refund
    # table is read only through guarded dynamic SQL when it exists; 0322
    # creates no refund object, so no later 0190 apply is refused by an invented
    # partial table. 0190 itself stays held: applied late it replaces the
    # company-aware payment recorder and rewrites ledger.operations without the
    # 0314 agent_hire kinds. This block proves both facts on production history.
    for version in 0322_company_ai_funding 0323_company_ai_execution \
        0324_company_master_board 0325_company_project_board_summary \
        0326_company_board_automation 0329_company_reader_controller_facts \
        0334_company_verified_event_facts 0343_company_board_welcome \
        0348_company_board_live_revision 0351_company_board_v11_platform; do
      [[ "${version:0:4}" > "$cloud_max" ]] && continue
      "${production_psql[@]}" -1 -f "$repo_root/supabase/migrations/$version.sql" \
        >"$cloud_data/$version-prod-history-up.log" 2>&1 || {
        cat "$cloud_data/$version-prod-history-up.log" >&2; exit 1;
      }
    done
    # Release B must not have required the held role to exist.
    [[ "$("${production_psql[@]}" -Atc "select count(*) from pg_roles where rolname='ledger_operator'")" == 0 ]] || {
      echo "Release B created held 0190's ledger_operator role" >&2; exit 1;
    }
    held_suite_psql=("${production_psql[@]}")
    if [[ -n "$production_current_db" ]]; then held_suite_psql=("${production_current_psql[@]}"); fi
    held_release_b_assertions=0
    for stem in 0322_company_ai_funding 0323_company_ai_execution \
        0324_company_master_board 0325_company_project_board_summary \
        0326_company_board_automation 0329_company_reader_controller_facts \
        0334_company_verified_event_facts 0343_company_board_welcome \
        0348_company_board_live_revision 0351_company_board_v11_platform; do
      [[ "${stem:0:4}" > "$cloud_max" ]] && continue
      # The standard 0322 suite exercises 0190's refund path, which this history
      # deliberately holds. Run the no-0190 suite instead on this database.
      held_test="$repo_root/supabase/tests/$stem.test.sql"
      [[ "$stem" == 0322_company_ai_funding ]] && held_test="$repo_root/supabase/prod-shaped-tests/company_ai_funding_without_0190.test.sql"
      "${held_suite_psql[@]}" -At -f "$held_test" \
        >"$cloud_data/$stem-prod-history-tap.log" 2>&1 || {
        cat "$cloud_data/$stem-prod-history-tap.log" >&2; exit 1;
      }
      if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' \
          "$cloud_data/$stem-prod-history-tap.log"; then
        cat "$cloud_data/$stem-prod-history-tap.log" >&2; exit 1;
      fi
      stem_assertions="$(grep -c '^ok ' "$cloud_data/$stem-prod-history-tap.log")"
      [[ "$stem_assertions" -gt 0 ]] || { echo "No executed assertions: $stem prod history" >&2; exit 1; }
      held_release_b_assertions=$((held_release_b_assertions+stem_assertions))
    done
    echo "CLOUD_RELEASE_B_PROD_HISTORY_OK applied_before=0231,0232,0320,0321 up=0322,0323,0324,0325,0326,0329,0334${board_welcome_up}${board_extensions_up} held=0190,0191,0192,0193,0202,0254,0261,0272 ledger_operator=absent pgTAP=$held_release_b_assertions"
    if [[ -n "$production_current_db" ]]; then
      "${prod_root_psql[@]}" -c "drop database $production_current_db" >/dev/null
      production_current_db=""
    fi
    # The rebased 0322 must be fully installed with no 0190 object in existence.
    [[ "$("${production_psql[@]}" -Atc "select
      to_regclass('atum_private.matrix_proton_topup_refunds') is null
      and to_regprocedure('atum.operator_topup_refund(bigint,text,text,text,bigint,text,boolean,bigint)') is null
      and to_regprocedure('atum.company_wallet_v2(uuid,uuid)') is not null
      and to_regprocedure('atum.company_ai_intake(uuid,text,jsonb,jsonb)') is not null
      and to_regprocedure('atum.company_ai_verified_facts(uuid,text,uuid,text,text)') is not null
      and to_regprocedure('atum.company_board_verified_room(uuid,text,uuid,uuid)') is not null
      and to_regprocedure('atum.company_proton_topup_record_payment(bigint,text,bigint,text,text)') is not null")" == t ]] || {
      echo "rebased 0322 still depends on held 0190 objects" >&2; exit 1;
    }
    echo "CLOUD_RELEASE_B_PROD_HISTORY_0322_WITHOUT_0190_OK operator_refunds=absent company_wallet=ready readers=ready"

    # Hold proof: an unmodified 0190 applied after 0322/0323 succeeds but
    # regresses exactly two reviewed surfaces. Run it in a rolled-back
    # transaction so the production-shaped database keeps the safe state.
    if ! "${production_psql[@]}" -v ON_ERROR_STOP=1 >"$cloud_data/0190-late-hold-proof.log" 2>&1 <<SQL
begin;
\i '$repo_root/supabase/migrations/0190_operator_refunds.sql'
select 'HIRE_LOST='||(position('agent_hire' in pg_get_constraintdef(oid))=0)::text
  from pg_constraint where conname='operations_kind_check' and conrelid='ledger.operations'::regclass;
select 'COMPANY_PAYMENT_REPLACED='||(position('company_funding_credit' in pg_get_functiondef(
  'atum.matrix_proton_topup_record_payment(bigint,text,bigint,text,text)'::regprocedure))=0)::text;
rollback;
SQL
    then
      cat "$cloud_data/0190-late-hold-proof.log" >&2; exit 1;
    fi
    grep -q 'HIRE_LOST=true' "$cloud_data/0190-late-hold-proof.log" || {
      cat "$cloud_data/0190-late-hold-proof.log" >&2; exit 1;
    }
    grep -q 'COMPANY_PAYMENT_REPLACED=true' "$cloud_data/0190-late-hold-proof.log" || {
      cat "$cloud_data/0190-late-hold-proof.log" >&2; exit 1;
    }
    [[ "$("${production_psql[@]}" -Atc "select to_regclass('atum_private.matrix_proton_topup_refunds') is null
      and to_regprocedure('atum.matrix_proton_topup_record_payment(bigint,text,bigint,text,text)') is not null")" == t ]] || {
      echo "the rolled-back 0190 hold proof leaked state" >&2; exit 1;
    }
    echo "CLOUD_RELEASE_B_PROD_HISTORY_0190_HOLD_PROOF_OK hire_kinds=lost payment=replaced rolled_back=yes"

    for version in 0351_company_board_v11_platform 0348_company_board_live_revision \
        0343_company_board_welcome 0334_company_verified_event_facts \
        0329_company_reader_controller_facts \
        0326_company_board_automation 0325_company_project_board_summary \
        0324_company_master_board 0323_company_ai_execution 0322_company_ai_funding \
        0321_company_ai_identity 0320_team_space_project_brain_admission \
        0232_team_space_project_brief 0231_team_space_project_reader; do
      [[ "${version:0:4}" > "$cloud_max" ]] && continue
      "${production_psql[@]}" -1 -f "$repo_root/supabase/rollbacks/$version.down.sql" \
        >"$cloud_data/$version-prod-history-down.log" 2>&1 || {
        cat "$cloud_data/$version-prod-history-down.log" >&2; exit 1;
      }
    done
    [[ "$("${production_psql[@]}" -Atc "select
      to_regclass('atum_private.company_project_readers') is null
      and to_regclass('atum_private.company_project_brief_sets') is null
      and to_regclass('atum_private.company_ai_agents') is null
      and to_regclass('atum_private.company_boards') is null
      and to_regclass('atum_private.company_project_reader_source_checkpoints') is null
      and to_regclass('atum_private.matrix_proton_topup_refunds') is null
      and to_regprocedure('atum.company_ai_verified_facts(uuid,text,uuid,text,text)') is null
      and to_regprocedure('atum.company_board_verified_room(uuid,text,uuid,uuid)') is null
      and to_regprocedure('atum.company_board_reminders_v11(uuid,text,uuid)') is null
      and to_regprocedure('atum.company_project_reader_work(uuid,text,uuid,uuid)') is null
      and to_regprocedure('atum.company_drive_file_ingress_check(text,uuid,text)') is not null
      and position('company_project_readers' in
        pg_get_functiondef('atum.company_drive_file_ingress_check(text,uuid,text)'::regprocedure))=0")" == t ]] || {
      echo "Release B rollback on production-shaped history left held or Release B authority" >&2; exit 1;
    }
    echo "CLOUD_RELEASE_B_PROD_HISTORY_ROLLBACK_OK down=${board_extensions_down}${board_welcome_down}0334,0329,0326,0325,0324,0323,0322,0321,0320,0232,0231 restored=0225_ingress"
  fi
fi

if [[ "$cloud_test_only" == "production_shape_replay" ]]; then
  [[ "$cloud_max" > 0326 ]] || { echo "production_shape_replay requires ATUM_CLOUD_TEST_MAX above 0326" >&2; exit 1; }
  echo "CLOUD_NATIVE_FOCUSED_OK files=$cloud_test_only assertions=$((held_history_assertions+held_history_0321+held_release_b_assertions)) migrations=$cloud_count max=$cloud_max"
  exit 0
fi

# Team Space 0277-0279 plus the disjoint 0286 lifecycle follow-up are an
# unapplied authority stack. Prove the shipped
# rollback order and the exact forward files can restore it before any pgTAP
# fixture writes live administration, admission, conversation, or file data.
if [[ -z "$cloud_test_only" || ",$cloud_test_only," == *,0277_team_space_administration,* ||
    ",$cloud_test_only," == *,0278_team_space_channel_admission,* ||
    ",$cloud_test_only," == *,0279_team_space_conversations_files,* ||
    ",$cloud_test_only," == *,0286_team_space_conversation_room_lifecycle,* ]]; then
  board_stack_peeled_for_team_space=false
  if [[ "$cloud_max" > 0325 ]]; then
    for version in 0351_company_board_v11_platform 0348_company_board_live_revision \
        0343_company_board_welcome 0334_company_verified_event_facts \
        0329_company_reader_controller_facts \
        0326_company_board_automation 0325_company_project_board_summary \
        0324_company_master_board 0320_team_space_project_brain_admission; do
      [[ "${version:0:4}" > "$cloud_max" ]] && continue
      "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/$version.down.sql" \
        >"$cloud_data/$version-team-space-peel.log" 2>&1 || {
        cat "$cloud_data/$version-team-space-peel.log" >&2; exit 1;
      }
    done
    board_stack_peeled_for_team_space=true
    echo "CLOUD_COMPANY_BOARD_PEEL_FOR_TEAM_SPACE_OK down=${board_extensions_down}${board_welcome_down}0334,0329,0326,0325,0324,0320"
fi
  if [[ "$cloud_max" > 0316 ]]; then
    "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0317_company_avatar.down.sql" \
      >"$cloud_data/0317_company_avatar-team-space-down.log" 2>&1 || {
      cat "$cloud_data/0317_company_avatar-team-space-down.log" >&2; exit 1;
    }
  fi
  if [[ "$cloud_max" > 0285 ]]; then
    "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0286_team_space_conversation_room_lifecycle.down.sql" \
      >"$cloud_data/0286_team_space_conversation_room_lifecycle-down.log" 2>&1 || {
      cat "$cloud_data/0286_team_space_conversation_room_lifecycle-down.log" >&2; exit 1;
    }
  fi
  for version in 0279_team_space_conversations_files 0278_team_space_channel_admission 0277_team_space_administration; do
    "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/$version.down.sql" >"$cloud_data/$version-down.log" 2>&1 || {
      cat "$cloud_data/$version-down.log" >&2; exit 1;
    }
  done
  for version in 0277_team_space_administration 0278_team_space_channel_admission 0279_team_space_conversations_files; do
    "${psql[@]}" -1 -f "$repo_root/supabase/migrations/$version.sql" >"$cloud_data/$version-reapply.log" 2>&1 || {
      cat "$cloud_data/$version-reapply.log" >&2; exit 1;
    }
  done
  if [[ "$cloud_max" > 0285 ]]; then
    "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0286_team_space_conversation_room_lifecycle.sql" \
      >"$cloud_data/0286_team_space_conversation_room_lifecycle-reapply.log" 2>&1 || {
      cat "$cloud_data/0286_team_space_conversation_room_lifecycle-reapply.log" >&2; exit 1;
    }
  fi
  if [[ "$cloud_max" > 0316 ]]; then
    "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0317_company_avatar.sql" \
      >"$cloud_data/0317_company_avatar-team-space-reapply.log" 2>&1 || {
      cat "$cloud_data/0317_company_avatar-team-space-reapply.log" >&2; exit 1;
    }
  fi
  [[ "$("${psql[@]}" -Atc "select to_regprocedure('atum.company_admin_command(uuid,text,uuid,uuid,jsonb)') is not null
    and to_regprocedure('atum.company_channel_room_reconciled_v11(uuid,text,uuid,uuid,jsonb)') is not null
    and to_regprocedure('atum.company_drive_file_status_v12(uuid,jsonb)') is not null
    and not exists(select 1 from atum_private.company_channels where visibility='company')")" == t ]] || {
    echo "0277-0279 rollback/reapply did not restore the forward authority" >&2; exit 1;
  }
  if [[ "$cloud_max" > 0285 ]] && [[ "$("${psql[@]}" -Atc \
      "select to_regprocedure('atum.company_conversation_room_lifecycle_v12(uuid,text,uuid,jsonb,jsonb)') is not null")" != t ]]; then
    echo "0286 did not reapply over the restored Team Space authority" >&2; exit 1
  fi
  if [[ "$cloud_max" > 0285 ]]; then
    if [[ "$cloud_max" > 0316 ]]; then
      echo "CLOUD_TEAM_SPACE_0277_0317_ROLLBACK_REAPPLY_OK down=0317,0286,0279..0277 up=0277..0279,0286,0317 visibility=public"
    else
      echo "CLOUD_TEAM_SPACE_0277_0286_ROLLBACK_REAPPLY_OK down=0286,0279..0277 up=0277..0279,0286 visibility=public"
    fi
  else
    echo "CLOUD_TEAM_SPACE_0277_0279_ROLLBACK_REAPPLY_OK down=0279..0277 up=0277..0279 visibility=public"
  fi

  # 0278's backfill admits only `active` members. A membership still `revoking` when it applies
  # would later complete with no ban, so the apply guard refuses it. Prove that on a clone peeled
  # back to 0277: the refusal names a count (never a member), changes nothing, and the same file
  # applies once the in-flight removal has finished.
  guard_db=team_space_cutover_guard
  guard_member=27800000-0000-4000-8000-000000000002
  "${psql[@]}" -c "create database $guard_db template postgres" >/dev/null
  guard_psql=("$pg_bin/psql" -X -q -h 127.0.0.1 -p "$cloud_port" -d "$guard_db" -v ON_ERROR_STOP=1)
  if [[ "$cloud_max" > 0285 ]]; then
    "${guard_psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0286_team_space_conversation_room_lifecycle.down.sql" \
      >"$cloud_data/0286_team_space_conversation_room_lifecycle-guard-down.log" 2>&1 || {
      cat "$cloud_data/0286_team_space_conversation_room_lifecycle-guard-down.log" >&2; exit 1;
    }
  fi
  for version in 0279_team_space_conversations_files 0278_team_space_channel_admission; do
    "${guard_psql[@]}" -1 -f "$repo_root/supabase/rollbacks/$version.down.sql" >"$cloud_data/$version-guard-down.log" 2>&1 || {
      cat "$cloud_data/$version-guard-down.log" >&2; exit 1;
    }
  done
  "${guard_psql[@]}" -1 -c "
    insert into atum.principals(id,kind) values
      ('27800000-0000-4000-8000-000000000001','human'),
      ('$guard_member','human'),
      ('27800000-0000-4000-8000-000000000003','organization');
    insert into atum_private.company_workspaces(principal,issuer,display_name,created_by,owner) values
      ('27800000-0000-4000-8000-000000000003','https://cutover-0278.invalid','0278 cutover fixture',
       '27800000-0000-4000-8000-000000000001','27800000-0000-4000-8000-000000000001');
    insert into atum_private.company_memberships(company,member,role,state,invited_by,accepted_at) values
      ('27800000-0000-4000-8000-000000000003','27800000-0000-4000-8000-000000000001','admin','active',
       '27800000-0000-4000-8000-000000000001',clock_timestamp()),
      ('27800000-0000-4000-8000-000000000003','$guard_member','member','revoking',
       '27800000-0000-4000-8000-000000000001',clock_timestamp());" \
    >"$cloud_data/0278-cutover-fixture.log" 2>&1 || { cat "$cloud_data/0278-cutover-fixture.log" >&2; exit 1; }
  if "${guard_psql[@]}" -1 -f "$repo_root/supabase/migrations/0278_team_space_channel_admission.sql" \
    >"$cloud_data/0278-cutover-refused.log" 2>&1; then
    echo "0278 applied over a revoking membership" >&2; exit 1
  fi
  grep -q '0278 apply refused: 1 company membership(s) are revoking' "$cloud_data/0278-cutover-refused.log" || {
    cat "$cloud_data/0278-cutover-refused.log" >&2; exit 1;
  }
  if grep -q "$guard_member" "$cloud_data/0278-cutover-refused.log"; then
    echo "0278's cutover refusal named a member instead of a count" >&2; exit 1
  fi
  [[ "$("${guard_psql[@]}" -Atc "select to_regclass('atum_private.company_channel_admissions') is null
    and to_regprocedure('atum.company_channel_command_v14(uuid,uuid,uuid,jsonb)') is null
    and exists(select 1 from atum_private.company_memberships where state='revoking')")" == t ]] || {
    echo "0278's refused apply changed the database" >&2; exit 1;
  }
  "${guard_psql[@]}" -c "update atum_private.company_memberships set state='removed',accepted_at=null
    where state='revoking'" >/dev/null
  "${guard_psql[@]}" -1 -f "$repo_root/supabase/migrations/0278_team_space_channel_admission.sql" \
    >"$cloud_data/0278-cutover-applied.log" 2>&1 || { cat "$cloud_data/0278-cutover-applied.log" >&2; exit 1; }
  [[ "$("${guard_psql[@]}" -Atc "select to_regclass('atum_private.company_channel_admissions') is not null")" == t ]] || {
    echo "0278 did not apply once the removal had finished" >&2; exit 1;
  }
  "${psql[@]}" -c "drop database $guard_db" >/dev/null
  echo "CLOUD_TEAM_SPACE_0278_CUTOVER_GUARD_OK revoking=refused count_only=true unchanged=true finished=applies"

  # The empty-database replay above proves only that the files run. Prove rollback against a
  # populated clone as well: a company with two channels, four first-generation admissions and one
  # member removed through a recorded ban. That state is representable by 0277, so the shipped
  # order rolls back, keeps the removal and its ban, and reapplies to the same admissions.
  seed_db=team_space_rollback_seeded
  "${psql[@]}" -c "create database $seed_db template postgres" >/dev/null
  seed_psql=("$pg_bin/psql" -X -q -h 127.0.0.1 -p "$cloud_port" -d "$seed_db" -v ON_ERROR_STOP=1)
  "${seed_psql[@]}" -f "$repo_root/scripts/cloud-team-space-rollback-fixture.sql" \
    >"$cloud_data/0278-rollback-seed.log" 2>&1 || { cat "$cloud_data/0278-rollback-seed.log" >&2; exit 1; }
  seeded_head_sql="select (select count(*) from atum_private.company_channels)=2
    and (select count(*) from atum_private.company_channel_admissions where state='active' and generation=1)=4
    and (select count(*) from atum_private.company_memberships where state='removed')=1
    and (select count(*) from atum_private.company_member_removal_channels
      where banned_at is not null and nothing_to_ban_at is null)=2
    and not exists(select 1 from atum_private.company_channels where visibility<>'public')
    and not exists(select 1 from atum_private.company_channel_v14_requests)"
  [[ "$("${seed_psql[@]}" -Atc "$seeded_head_sql")" == t ]] || {
    echo "0278 rollback seed did not reach the expected populated state" >&2; exit 1;
  }
  if [[ "$cloud_max" > 0285 ]]; then
    "${seed_psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0286_team_space_conversation_room_lifecycle.down.sql" \
      >"$cloud_data/0286_team_space_conversation_room_lifecycle-seeded-down.log" 2>&1 || {
      cat "$cloud_data/0286_team_space_conversation_room_lifecycle-seeded-down.log" >&2; exit 1;
    }
  fi
  for version in 0279_team_space_conversations_files 0278_team_space_channel_admission; do
    "${seed_psql[@]}" -1 -f "$repo_root/supabase/rollbacks/$version.down.sql" >"$cloud_data/$version-seeded-down.log" 2>&1 || {
      cat "$cloud_data/$version-seeded-down.log" >&2; exit 1;
    }
  done
  [[ "$("${seed_psql[@]}" -Atc "select to_regclass('atum_private.company_channel_admissions') is null
    and not exists(select 1 from pg_attribute where attrelid='atum_private.company_member_removal_channels'::regclass
      and attname='nothing_to_ban_at' and not attisdropped)
    and to_regprocedure('atum.company_channel_command_pre_0278(uuid,text,uuid,uuid,jsonb)') is null
    and not exists(select 1 from atum_private.company_channels where visibility<>'company')
    and (select count(*) from atum_private.company_channels c join atum_private.company_channel_rooms r
      on r.channel=c.id where r.room is not null)=2
    and (select count(*) from atum_private.company_memberships where state='removed')=1
    and (select count(*) from atum_private.company_member_removal_channels where banned_at is not null)=2")" == t ]] || {
    echo "0278 rollback on a populated database lost the channels, rooms, removal or ban" >&2; exit 1;
  }
  for version in 0278_team_space_channel_admission 0279_team_space_conversations_files; do
    "${seed_psql[@]}" -1 -f "$repo_root/supabase/migrations/$version.sql" >"$cloud_data/$version-seeded-up.log" 2>&1 || {
      cat "$cloud_data/$version-seeded-up.log" >&2; exit 1;
    }
  done
  if [[ "$cloud_max" > 0285 ]]; then
    "${seed_psql[@]}" -1 -f "$repo_root/supabase/migrations/0286_team_space_conversation_room_lifecycle.sql" \
      >"$cloud_data/0286_team_space_conversation_room_lifecycle-seeded-up.log" 2>&1 || {
      cat "$cloud_data/0286_team_space_conversation_room_lifecycle-seeded-up.log" >&2; exit 1;
    }
  fi
  [[ "$("${seed_psql[@]}" -Atc "$seeded_head_sql")" == t ]] || {
    echo "0278 reapply on a populated database did not restore the admissions" >&2; exit 1;
  }
  # A completed removal recorded through the negative witness is not representable by the 0197
  # gate, so the same rollback must now refuse (0279 first, as shipped) and leave 0278 applied.
  "${seed_psql[@]}" -c "update atum_private.company_member_removal_channels
    set banned_at=null,nothing_to_ban_at=clock_timestamp()
    where channel=(select id from atum_private.company_channels where system_key='default')" >/dev/null
  if [[ "$cloud_max" > 0285 ]]; then
    "${seed_psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0286_team_space_conversation_room_lifecycle.down.sql" \
      >"$cloud_data/0286_team_space_conversation_room_lifecycle-witness-down.log" 2>&1 || {
      cat "$cloud_data/0286_team_space_conversation_room_lifecycle-witness-down.log" >&2; exit 1;
    }
  fi
  "${seed_psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0279_team_space_conversations_files.down.sql" \
    >"$cloud_data/0279-witness-down.log" 2>&1 || { cat "$cloud_data/0279-witness-down.log" >&2; exit 1; }
  if "${seed_psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0278_team_space_channel_admission.down.sql" \
    >"$cloud_data/0278-witness-down-refused.log" 2>&1; then
    echo "0278 rollback accepted a negative-witness removal" >&2; exit 1
  fi
  grep -q '0278 rollback refused: admission or metadata authority has live changes' \
    "$cloud_data/0278-witness-down-refused.log" || { cat "$cloud_data/0278-witness-down-refused.log" >&2; exit 1; }
  [[ "$("${seed_psql[@]}" -Atc "select to_regclass('atum_private.company_channel_admissions') is not null
    and to_regprocedure('atum.company_channel_command_v14(uuid,uuid,uuid,jsonb)') is not null
    and (select count(*) from atum_private.company_member_removal_channels where nothing_to_ban_at is not null)=1
    and (select count(*) from atum_private.company_channel_admissions where state='active' and generation=1)=4")" == t ]] || {
    echo "0278's refused rollback changed the database" >&2; exit 1;
  }
  "${psql[@]}" -c "drop database $seed_db" >/dev/null
  echo "CLOUD_TEAM_SPACE_0278_ROLLBACK_SEEDED_OK populated=rolled_back_and_reapplied ban_removal=kept witness_removal=refused"
  if [[ "$board_stack_peeled_for_team_space" == true ]]; then
    for version in 0320_team_space_project_brain_admission 0324_company_master_board \
        0325_company_project_board_summary 0326_company_board_automation \
        0329_company_reader_controller_facts 0334_company_verified_event_facts \
        0343_company_board_welcome 0348_company_board_live_revision \
        0351_company_board_v11_platform; do
      [[ "${version:0:4}" > "$cloud_max" ]] && continue
      "${psql[@]}" -1 -f "$repo_root/supabase/migrations/$version.sql" \
        >"$cloud_data/$version-team-space-restore.log" 2>&1 || {
        cat "$cloud_data/$version-team-space-restore.log" >&2; exit 1;
      }
    done
    echo "CLOUD_COMPANY_BOARD_RESTORE_AFTER_TEAM_SPACE_OK up=0320,0324,0325,0326,0329,0334${board_welcome_up}${board_extensions_up}"
  fi
fi
if [[ "$cloud_max" > 0159 ]]; then
  # Exercise the actual migration's cluster-role fence. A pre-existing role
  # must never be accepted with login, inheritance, or elevated privileges.
  for unsafe_flag in LOGIN INHERIT SUPERUSER BYPASSRLS CREATEROLE CREATEDB REPLICATION; do
    "${psql[@]}" -c "alter role atum_drive_ingress $unsafe_flag"
    if "${psql[@]}" -f "$repo_root/supabase/migrations/0160_drive_identity.sql" >"$cloud_data/unsafe-role.log" 2>&1; then
      echo "unsafe ingress role was accepted: $unsafe_flag" >&2; exit 1
    fi
    if ! grep -q 'unsafe_existing_drive_ingress_role' "$cloud_data/unsafe-role.log"; then
      cat "$cloud_data/unsafe-role.log" >&2; exit 1
    fi
    "${psql[@]}" -c "alter role atum_drive_ingress NO$unsafe_flag"
  done
  "${psql[@]}" -c "grant service_role to atum_drive_ingress"
  if "${psql[@]}" -f "$repo_root/supabase/migrations/0160_drive_identity.sql" >"$cloud_data/unsafe-role.log" 2>&1; then
    echo "ingress role membership was accepted" >&2; exit 1
  fi
  if ! grep -q 'unsafe_existing_drive_ingress_role' "$cloud_data/unsafe-role.log"; then
    cat "$cloud_data/unsafe-role.log" >&2; exit 1
  fi
  "${psql[@]}" -c "revoke service_role from atum_drive_ingress"
  echo "CLOUD_NATIVE_INGRESS_ROLE_FENCE_OK unsafe_flags=7 unsafe_membership=1"
fi
cloud_test_assertions=${host_assertions:-0}
for test_file in "$repo_root"/supabase/tests/0028_memory_consent_context_binding.test.sql "$repo_root"/supabase/tests/0096_private_advisory_conversations.test.sql "$repo_root"/supabase/tests/0146_matrix_many_local_agents.test.sql "$repo_root"/supabase/tests/0153_matrix_withdrawn_sessions.test.sql "$repo_root"/supabase/tests/015[89]_*.test.sql "$repo_root"/supabase/tests/016[0123456789]_*.test.sql "$repo_root"/supabase/tests/017[0-9]_*.test.sql "$repo_root"/supabase/tests/018[0-9]_*.test.sql "$repo_root"/supabase/tests/0192_assistant_name_rules.test.sql "$repo_root"/supabase/tests/019[567]_*.test.sql "$repo_root"/supabase/tests/0209_agent_conversation_readiness.test.sql "$repo_root"/supabase/tests/021[0-9]_*.test.sql "$repo_root"/supabase/tests/022[0-9]_*.test.sql "$repo_root"/supabase/tests/023[0-9]_*.test.sql "$repo_root"/supabase/tests/024[0-9]_*.test.sql "$repo_root"/supabase/tests/025[0-9]_*.test.sql "$repo_root"/supabase/tests/026[0-9]_*.test.sql "$repo_root"/supabase/tests/027[0-9]_*.test.sql "$repo_root"/supabase/tests/0286_team_space_conversation_room_lifecycle.test.sql "$repo_root"/supabase/tests/029[0-9]_*.test.sql "$repo_root"/supabase/tests/030[0-4]_*.test.sql "$repo_root"/supabase/tests/0309_*.test.sql "$repo_root"/supabase/tests/0311_*.test.sql "$repo_root"/supabase/tests/031[23]_*.test.sql "$repo_root"/supabase/tests/031[0-9]_*.test.sql "$repo_root"/supabase/tests/032[0-9]_*.test.sql "$repo_root"/supabase/tests/034[38]_*.test.sql "$repo_root"/supabase/tests/035[1-5]_*.test.sql "$repo_root"/supabase/tests/0132_matrix_domain_authority.test.sql "$repo_root"/supabase/tests/0361_default_execution_policies.test.sql "$repo_root"/supabase/tests/036[4-9]_*.test.sql; do
  [[ -e "$test_file" ]] || continue
  name="$(basename "$test_file")"
  [[ "${name:0:4}" > "$cloud_max" ]] && continue
  stem="${name%.test.sql}"
  if [[ -n "$cloud_test_only" && ",$cloud_test_only," != *",$stem,"* ]]; then continue; fi
  # The assembled high-lineage suites below run while peeling their migrations
  # in descending order, so 0316, 0317 and 0318 each see exactly their own head.
  if [[ -z "$cloud_test_only" && ( "$stem" == 0316_builtin_followup_sweeps ||
      "$stem" == 0317_company_avatar || "$stem" == 0318_look_packs ) ]]; then
    continue
  fi
  repeated_assertions=0
  for ((repeat_index=1; repeat_index<=cloud_test_repeat; repeat_index++)); do
    tap_log="$cloud_data/tap-$stem-$repeat_index.log"
    if ! bash "$repo_root/scripts/run-model-policy-pgtap.sh" "$test_file" "${psql[@]}" -At >"$tap_log" 2>&1; then
      cat "$tap_log" >&2; exit 1
    fi
    if [[ "$cloud_test_repeat" -eq 1 ]]; then cat "$tap_log"; fi
    if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' "$tap_log"; then
      cat "$tap_log" >&2; exit 1
    fi
    if ! awk '/^ok [0-9]+/ { tests++ } END { exit !(tests>0) }' "$tap_log"; then
      echo "No executed assertions: $test_file (repeat $repeat_index)" >&2; exit 1
    fi
    assertions="$(grep -c '^ok ' "$tap_log")"
    repeated_assertions=$((repeated_assertions+assertions))
    cloud_test_assertions=$((cloud_test_assertions+assertions))
  done
  if [[ "$cloud_test_repeat" -gt 1 ]]; then
    echo "CLOUD_NATIVE_REPEAT_OK file=$stem repeats=$cloud_test_repeat assertions=$repeated_assertions"
  fi
done
if [[ "$cloud_test_only" == "0174_team_space_channels,0354_team_space_collection_recovery,0368_company_space_onboarding" ]]; then
  [[ "$cloud_test_assertions" == 138 ]] || {
    echo "expected 138 channel/onboarding assertions, got $cloud_test_assertions" >&2
    exit 1
  }
  echo "CLOUD_NATIVE_FOCUSED_OK files=$cloud_test_only assertions=$cloud_test_assertions migrations=$cloud_count max=$cloud_max"
  exit 0
fi
if [[ -n "$cloud_test_only" && ",$cloud_test_only," == *,0353_occurrence_outcome_contract,* ]]; then
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0353_occurrence_outcome_contract.down.sql" \
    >"$cloud_data/0353-down.log" 2>&1 || { cat "$cloud_data/0353-down.log" >&2; exit 1; }
  [[ "$("${psql[@]}" -Atc "select
      (to_regprocedure('atum_private.occurrence_outcome_valid(jsonb,text)') is null)
      and (to_regprocedure('atum.cloud_controller_agent(uuid,text,uuid,jsonb)') is not null)
      and not exists(select 1 from information_schema.columns where table_schema='atum_private'
        and table_name='cloud_occurrences' and column_name='outcome_stage')")" == t ]] || {
    echo "0353 rollback left receipt authority behind" >&2; exit 1;
  }
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0353_occurrence_outcome_contract.sql" \
    >"$cloud_data/0353-reapply.log" 2>&1 || { cat "$cloud_data/0353-reapply.log" >&2; exit 1; }
  echo "CLOUD_OCCURRENCE_OUTCOME_ROLLBACK_REAPPLY_OK migration=0353"
  echo "CLOUD_NATIVE_FOCUSED_OK files=$cloud_test_only assertions=$cloud_test_assertions migrations=$cloud_count max=$cloud_max"
  exit 0
fi
if [[ "$cloud_max" > 0368 && ( -z "$cloud_test_only" || ",$cloud_test_only," == *,0369_company_wallet_checkout,* ) ]]; then
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0369_company_wallet_checkout.down.sql" \
    >"$cloud_data/company-wallet-checkout-down.log" 2>&1 || {
      cat "$cloud_data/company-wallet-checkout-down.log" >&2; exit 1;
    }
  [[ "$("${psql[@]}" -Atc "select count(*)=4 and bool_and(provolatile='s') from pg_proc where oid=any(array[
      'atum.company_wallet_v2(uuid,uuid)'::regprocedure,
      'atum.company_proton_topup_catalog(uuid,uuid)'::regprocedure,
      'atum.company_proton_topup_owner_authorize(uuid,uuid)'::regprocedure,
      'atum.company_proton_topup_order(uuid,uuid,uuid)'::regprocedure])")" == t ]] || {
    echo "0369 rollback did not restore the exact STABLE predecessor metadata" >&2; exit 1;
  }
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0369_company_wallet_checkout.sql" \
    >"$cloud_data/company-wallet-checkout-reapply.log" 2>&1 || {
      cat "$cloud_data/company-wallet-checkout-reapply.log" >&2; exit 1;
    }
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0369_company_wallet_checkout.test.sql" \
    >"$cloud_data/company-wallet-checkout-reapply-tap.log" 2>&1 || {
      cat "$cloud_data/company-wallet-checkout-reapply-tap.log" >&2; exit 1;
    }
  cat "$cloud_data/company-wallet-checkout-reapply-tap.log"
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' \
      "$cloud_data/company-wallet-checkout-reapply-tap.log"; then exit 1; fi
  wallet_checkout_assertions="$(grep -c '^ok ' "$cloud_data/company-wallet-checkout-reapply-tap.log")"
  [[ "$wallet_checkout_assertions" -gt 0 ]] || {
    echo "No executed assertions: 0369 reapply" >&2; exit 1;
  }
  cloud_test_assertions=$((cloud_test_assertions+wallet_checkout_assertions))
  echo "CLOUD_COMPANY_WALLET_CHECKOUT_ROLLBACK_REAPPLY_OK migration=0369 assertions=$wallet_checkout_assertions"
  if [[ -z "$cloud_test_only" ]]; then
    "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0369_company_wallet_checkout.down.sql" \
      >"$cloud_data/company-wallet-checkout-peel.log" 2>&1 || {
        cat "$cloud_data/company-wallet-checkout-peel.log" >&2; exit 1;
      }
    echo "CLOUD_COMPANY_WALLET_CHECKOUT_PEEL_OK migration=0369 predecessor=0368"
  fi
fi
if [[ -n "$cloud_test_only" && ",$cloud_test_only," == *,0369_company_wallet_checkout,* ]]; then
  echo "CLOUD_NATIVE_FOCUSED_OK files=$cloud_test_only assertions=$cloud_test_assertions migrations=$cloud_count max=$cloud_max"
  exit 0
fi
if [[ -n "$cloud_test_only" ]] && { [[ ",$cloud_test_only," == *,0364_d1_cloud_periodic_checkpoints,* ]] ||
    [[ ",$cloud_test_only," == *,0365_d1_slow_failover,* ]]; }; then
  echo "CLOUD_NATIVE_FOCUSED_OK files=$cloud_test_only assertions=$cloud_test_assertions migrations=$cloud_count max=$cloud_max"
  exit 0
fi
if [[ "$cloud_max" > 0351 && ( -z "$cloud_test_only" || ",$cloud_test_only," == *,0352_agent_home_generation_sync,* ) ]]; then
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0352_agent_home_generation_sync.down.sql" \
    >"$cloud_data/agent-home-generation-sync-down.log" 2>&1 || {
      cat "$cloud_data/agent-home-generation-sync-down.log" >&2; exit 1;
    }
  [[ "$("${psql[@]}" -Atc "select md5(prosrc)||'|'||
      (to_regprocedure('atum_private.agent_home_generation_reconcile()') is null)::text
      from pg_proc where oid='atum_private.cloud_agent_home_write(uuid,uuid,jsonb,bigint,uuid)'::regprocedure")" \
      == "8d137340f8cda3b78d9cef6fb598c532|true" ]] || {
    echo "0352 rollback did not restore the exact 0182 writer" >&2; exit 1;
  }
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0352_agent_home_generation_sync.sql" \
    >"$cloud_data/agent-home-generation-sync-reapply.log" 2>&1 || {
      cat "$cloud_data/agent-home-generation-sync-reapply.log" >&2; exit 1;
    }
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0352_agent_home_generation_sync.test.sql" \
    >"$cloud_data/agent-home-generation-sync-reapply-tap.log" 2>&1 || {
      cat "$cloud_data/agent-home-generation-sync-reapply-tap.log" >&2; exit 1;
    }
  cat "$cloud_data/agent-home-generation-sync-reapply-tap.log"
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' \
      "$cloud_data/agent-home-generation-sync-reapply-tap.log"; then exit 1; fi
  generation_sync_assertions="$(grep -c '^ok ' "$cloud_data/agent-home-generation-sync-reapply-tap.log")"
  [[ "$generation_sync_assertions" -gt 0 ]] || {
    echo "No executed assertions: 0352 reapply" >&2; exit 1;
  }
  cloud_test_assertions=$((cloud_test_assertions+generation_sync_assertions))
  echo "CLOUD_AGENT_HOME_GENERATION_SYNC_ROLLBACK_REAPPLY_OK migration=0352 assertions=$generation_sync_assertions"
fi
if [[ "$cloud_max" > 0354 && ( -z "$cloud_test_only" || ",$cloud_test_only," == *,0355_company_board_rest_reads,* ) ]]; then
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0355_company_board_rest_reads.down.sql" \
    >"$cloud_data/company-board-rest-reads-down.log" 2>&1 || {
      cat "$cloud_data/company-board-rest-reads-down.log" >&2; exit 1;
    }
  [[ "$("${psql[@]}" -Atc "select count(*)=5 and bool_and(provolatile='s') from pg_proc where oid=any(array[
      'atum.company_board_view(uuid,uuid)'::regprocedure,
      'atum.company_board_card_read_v11(uuid,uuid,uuid)'::regprocedure,
      'atum.company_board_list_v11(uuid,uuid,jsonb)'::regprocedure,
      'atum.company_board_activity_v11(uuid,uuid,jsonb)'::regprocedure,
      'atum.company_board_search_v11(uuid,uuid,jsonb)'::regprocedure])")" == t ]] || {
    echo "0355 rollback did not restore the exact STABLE predecessor metadata" >&2; exit 1;
  }
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0355_company_board_rest_reads.sql" \
    >"$cloud_data/company-board-rest-reads-reapply.log" 2>&1 || {
      cat "$cloud_data/company-board-rest-reads-reapply.log" >&2; exit 1;
    }
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0355_company_board_rest_reads.test.sql" \
    >"$cloud_data/company-board-rest-reads-reapply-tap.log" 2>&1 || {
      cat "$cloud_data/company-board-rest-reads-reapply-tap.log" >&2; exit 1;
    }
  cat "$cloud_data/company-board-rest-reads-reapply-tap.log"
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' \
      "$cloud_data/company-board-rest-reads-reapply-tap.log"; then exit 1; fi
  board_rest_read_assertions="$(grep -c '^ok ' "$cloud_data/company-board-rest-reads-reapply-tap.log")"
  [[ "$board_rest_read_assertions" -gt 0 ]] || {
    echo "No executed assertions: 0355 reapply" >&2; exit 1;
  }
  cloud_test_assertions=$((cloud_test_assertions+board_rest_read_assertions))
  echo "CLOUD_COMPANY_BOARD_REST_READS_ROLLBACK_REAPPLY_OK migration=0355 assertions=$board_rest_read_assertions"
fi
if [[ "$cloud_max" > 0331 && ( -z "$cloud_test_only" || ",$cloud_test_only," == *,0332_agent_home_move_platform,* ) ]]; then
  # 0332 replaces three 0302 bodies (export, commit, owner move request). Prove the head, then
  # the exact rollback (all three 0302 bodies restored) and reapply, running the move-bound-fence,
  # Mac→cloud pointer and request/commit receipt suite at each head.
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0332_agent_home_move_platform.test.sql" \
    >"$cloud_data/agent-home-move-head-tap.log" 2>&1 || {
      cat "$cloud_data/agent-home-move-head-tap.log" >&2; exit 1;
    }
  cat "$cloud_data/agent-home-move-head-tap.log"
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' \
      "$cloud_data/agent-home-move-head-tap.log"; then exit 1; fi
  agent_home_move_head_assertions="$(grep -c '^ok ' "$cloud_data/agent-home-move-head-tap.log")"
  [[ "$agent_home_move_head_assertions" -gt 0 ]] || {
    echo "No executed assertions: 0332 head" >&2; exit 1;
  }
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0332_agent_home_move_platform.down.sql" \
    >"$cloud_data/agent-home-move-down.log" 2>&1 || {
      cat "$cloud_data/agent-home-move-down.log" >&2; exit 1;
    }
  [[ "$("${psql[@]}" -Atc "select (select md5(prosrc) from pg_proc
      where oid='atum.agent_home_cloud_export_admit(uuid,uuid,jsonb,boolean)'::regprocedure)
      ||'|'|| (select md5(prosrc) from pg_proc
      where oid='atum.agent_home_move_commit(uuid,uuid,jsonb)'::regprocedure)
      ||'|'|| (select md5(prosrc) from pg_proc
      where oid='atum.agent_home_owner_move_request(uuid,uuid,jsonb)'::regprocedure)")" \
      == "79e81d554b009716f41529f08d71f095|3ba62f2ea5282514715cebf8f7fbfe30|44077b1c4055c6c3d26605de51756d3e" ]] || {
    echo "0332 rollback did not restore the exact 0302 bodies" >&2; exit 1;
  }
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0332_agent_home_move_platform.sql" \
    >"$cloud_data/agent-home-move-reapply.log" 2>&1 || {
      cat "$cloud_data/agent-home-move-reapply.log" >&2; exit 1;
    }
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0332_agent_home_move_platform.test.sql" \
    >"$cloud_data/agent-home-move-reapply-tap.log" 2>&1 || {
      cat "$cloud_data/agent-home-move-reapply-tap.log" >&2; exit 1;
    }
  cat "$cloud_data/agent-home-move-reapply-tap.log"
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' \
      "$cloud_data/agent-home-move-reapply-tap.log"; then exit 1; fi
  agent_home_move_reapply_assertions="$(grep -c '^ok ' "$cloud_data/agent-home-move-reapply-tap.log")"
  [[ "$agent_home_move_reapply_assertions" -gt 0 ]] || {
    echo "No executed assertions: 0332 reapply" >&2; exit 1;
  }
  cloud_test_assertions=$((cloud_test_assertions+agent_home_move_head_assertions+agent_home_move_reapply_assertions))
  echo "CLOUD_AGENT_HOME_MOVE_ROLLBACK_REAPPLY_OK migration=0332 restores=0302 head_pgTAP=$agent_home_move_head_assertions reapply_pgTAP=$agent_home_move_reapply_assertions"
fi
if [[ "$cloud_max" > 0327 ]]; then
  # 0328 wraps the 0316 sweep entry points and extends their tables. Peel it before the inherited
  # 0316 rollback stack, then restore it only after 0319 is back at head.
  # Prove the rollback clamps warm-up peak counters in a disposable clone first: the durable test
  # database holds no sweep state, and the seeded fixture must not survive into later suites.
  clamp_db=agent_sweep_warmup_clamp
  "${psql[@]}" -c "create database $clamp_db template postgres" >/dev/null
  clamp_psql=("$pg_bin/psql" -X -q -h 127.0.0.1 -p "$cloud_port" -d "$clamp_db" -v ON_ERROR_STOP=1)
  cat >"$cloud_data/agent-sweep-warmup-peak.sql" <<SQL
\ir $repo_root/scripts/cloud-file-test-fixture.sql
insert into atum_private.agent_sweep_state(agent,owner,assistant,next_due_at,
    checks_used,checks_held,models_used,models_held)
  select current_setting('f.agent')::uuid,current_setting('f.owner')::uuid,id,clock_timestamp(),
    24,0,16,0 from atum.assistants where principal=current_setting('f.agent')::uuid
  on conflict(agent) do update set checks_used=24,checks_held=0,models_used=16,models_held=0;
SQL
  "${clamp_psql[@]}" -1 -f "$cloud_data/agent-sweep-warmup-peak.sql" \
    >"$cloud_data/agent-sweep-warmup-peak-seed.log" 2>&1 || {
      cat "$cloud_data/agent-sweep-warmup-peak-seed.log" >&2; exit 1;
    }
  "${clamp_psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0328_agent_sweep_warmup.down.sql" \
    >"$cloud_data/agent-sweep-warmup-peak-peel.log" 2>&1 || {
      cat "$cloud_data/agent-sweep-warmup-peak-peel.log" >&2; exit 1;
    }
  "${clamp_psql[@]}" -At -f "$repo_root/scripts/sql/0328_agent_sweep_warmup_rollback_clamp.pgtap.sql" \
    >"$cloud_data/agent-sweep-warmup-peak-tap.log" 2>&1 || {
      cat "$cloud_data/agent-sweep-warmup-peak-tap.log" >&2; exit 1;
    }
  cat "$cloud_data/agent-sweep-warmup-peak-tap.log"
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' \
      "$cloud_data/agent-sweep-warmup-peak-tap.log"; then exit 1; fi
  warmup_clamp_assertions="$(grep -c '^ok ' "$cloud_data/agent-sweep-warmup-peak-tap.log")"
  [[ "$warmup_clamp_assertions" -gt 0 ]] || { echo "No executed assertions: 0328 rollback clamp" >&2; exit 1; }
  cloud_test_assertions=$((cloud_test_assertions+warmup_clamp_assertions))
  "${psql[@]}" -c "drop database $clamp_db" >/dev/null
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0328_agent_sweep_warmup.down.sql" \
    >"$cloud_data/agent-sweep-warmup-peel.log" 2>&1 || {
      cat "$cloud_data/agent-sweep-warmup-peel.log" >&2; exit 1;
    }
  [[ "$("${psql[@]}" -Atc "select not exists(select 1 from information_schema.columns
      where table_schema='atum_private' and table_name='agent_sweep_state' and column_name='warmup_anchor_at')
      and to_regprocedure('atum_private.cloud_controller_agent_sweep_pre_0328(uuid,text,uuid,jsonb)') is null
      and to_regprocedure('atum_private.agent_sweep_settle_valid_pre_0328(jsonb)') is null")" == t ]] || {
    echo "0328 peel left warm-up state or predecessor wrappers installed" >&2; exit 1;
  }
  "${psql[@]}" -At -f "$repo_root/scripts/sql/0328_agent_sweep_warmup_rollback.pgtap.sql"     >"$cloud_data/agent-sweep-warmup-rollback-tap.log" 2>&1 || {
      cat "$cloud_data/agent-sweep-warmup-rollback-tap.log" >&2; exit 1;
    }
  cat "$cloud_data/agent-sweep-warmup-rollback-tap.log"
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }'       "$cloud_data/agent-sweep-warmup-rollback-tap.log"; then exit 1; fi
  warmup_rollback_assertions="$(grep -c '^ok ' "$cloud_data/agent-sweep-warmup-rollback-tap.log")"
  [[ "$warmup_rollback_assertions" -gt 0 ]] || { echo "No executed assertions: 0328 rollback" >&2; exit 1; }
  cloud_test_assertions=$((cloud_test_assertions+warmup_rollback_assertions))
  echo "CLOUD_AGENT_SWEEP_WARMUP_PEEL_OK migration=0328 predecessor=0319 rollback_assertions=$warmup_rollback_assertions"
  if [[ -n "$cloud_test_only" && ",${cloud_test_only}," == *,0328_agent_sweep_warmup,* ]]; then
    "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0328_agent_sweep_warmup.sql" \
      >"$cloud_data/agent-sweep-warmup-focused-reapply.log" 2>&1 || {
        cat "$cloud_data/agent-sweep-warmup-focused-reapply.log" >&2; exit 1;
      }
    "${psql[@]}" -At -f "$repo_root/supabase/tests/0328_agent_sweep_warmup.test.sql" \
      >"$cloud_data/agent-sweep-warmup-focused-reapply-tap.log" 2>&1 || {
        cat "$cloud_data/agent-sweep-warmup-focused-reapply-tap.log" >&2; exit 1;
      }
    if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' \
        "$cloud_data/agent-sweep-warmup-focused-reapply-tap.log"; then
      cat "$cloud_data/agent-sweep-warmup-focused-reapply-tap.log" >&2; exit 1;
    fi
    warmup_reapply_assertions="$(grep -c '^ok ' "$cloud_data/agent-sweep-warmup-focused-reapply-tap.log")"
    [[ "$warmup_reapply_assertions" -gt 0 ]] || { echo "No executed assertions: 0328 focused reapply" >&2; exit 1; }
    cloud_test_assertions=$((cloud_test_assertions+warmup_reapply_assertions))
    "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0328_agent_sweep_warmup.down.sql" \
      >"$cloud_data/agent-sweep-warmup-focused-final-peel.log" 2>&1 || {
        cat "$cloud_data/agent-sweep-warmup-focused-final-peel.log" >&2; exit 1;
      }
    echo "CLOUD_AGENT_SWEEP_WARMUP_ROLLBACK_REAPPLY_OK migration=0328 predecessor=0319 assertions=$warmup_reapply_assertions"
  fi
fi
if [[ "$cloud_max" > 0326 && -n "$cloud_test_only" && ",${cloud_test_only}," == *,0327_morning_brief_v4,* ]]; then
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0327_morning_brief_v4.down.sql" \
    >"$cloud_data/morning-brief-v4-focused-down.log" 2>&1 || {
      cat "$cloud_data/morning-brief-v4-focused-down.log" >&2; exit 1;
    }
  [[ "$("${psql[@]}" -Atc "select to_regprocedure('atum_private.hoi_tham_instruction_v4(text)') is null
      and to_regprocedure('atum_private.morning_brief_v4_repair()') is null
      and to_regprocedure('atum_private.morning_brief_v3_write_guard()') is not null
      and exists(select 1 from pg_trigger where tgrelid='atum_private.agent_routines'::regclass
        and tgname='morning_brief_v3_write_guard' and tgenabled='O')
      and position('hoi_tham_instruction_v3' in (select prosrc from pg_proc
        where oid='atum_private.ensure_default_routines(uuid)'::regprocedure))>0
      and position('hoi_tham_instruction_v4' in (select prosrc from pg_proc
        where oid='atum_private.ensure_default_routines(uuid)'::regprocedure))=0")" == t ]] || {
    echo "0327 rollback did not restore the v3 seeding path and write guard" >&2; exit 1;
  }
  "${psql[@]}" -At -f "$repo_root/scripts/sql/0327_morning_brief_v4_rollback.pgtap.sql" \
    >"$cloud_data/morning-brief-v4-focused-rollback-tap.log" 2>&1 || {
      cat "$cloud_data/morning-brief-v4-focused-rollback-tap.log" >&2; exit 1;
    }
  cat "$cloud_data/morning-brief-v4-focused-rollback-tap.log"
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' \
      "$cloud_data/morning-brief-v4-focused-rollback-tap.log"; then exit 1; fi
  morning_brief_v4_rollback_assertions="$(grep -c '^ok ' "$cloud_data/morning-brief-v4-focused-rollback-tap.log")"
  if [[ "$morning_brief_v4_rollback_assertions" -le 0 ]]; then
    echo "No executed assertions: 0327 focused rollback" >&2; exit 1
  fi
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0327_morning_brief_v4.sql" \
    >"$cloud_data/morning-brief-v4-focused-up.log" 2>&1 || {
      cat "$cloud_data/morning-brief-v4-focused-up.log" >&2; exit 1;
    }
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0327_morning_brief_v4.test.sql" \
    >"$cloud_data/morning-brief-v4-focused-reapply-tap.log" 2>&1 || {
      cat "$cloud_data/morning-brief-v4-focused-reapply-tap.log" >&2; exit 1;
    }
  cat "$cloud_data/morning-brief-v4-focused-reapply-tap.log"
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' \
      "$cloud_data/morning-brief-v4-focused-reapply-tap.log"; then exit 1; fi
  morning_brief_v4_focused_assertions="$(grep -c '^ok ' "$cloud_data/morning-brief-v4-focused-reapply-tap.log")"
  if [[ "$morning_brief_v4_focused_assertions" -le 0 ]]; then
    echo "No executed assertions: 0327 focused reapply" >&2; exit 1
  fi
  echo "CLOUD_MORNING_BRIEF_V4_ROLLBACK_REAPPLY_OK migration=0327 restores=0274 rollback_assertions=$morning_brief_v4_rollback_assertions reapply_assertions=$morning_brief_v4_focused_assertions"
fi
if [[ -z "$cloud_test_only" && "$cloud_max" > 0326 ]]; then
  # 0327 is the highest applied migration. Peel it before the previous 0319
  # maximum, then restore it only after the inherited stack is back at 0319.
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0327_morning_brief_v4.down.sql" \
    >"$cloud_data/morning-brief-v4-peel.log" 2>&1 || {
      cat "$cloud_data/morning-brief-v4-peel.log" >&2; exit 1;
    }
  [[ "$("${psql[@]}" -Atc "select to_regprocedure('atum_private.hoi_tham_instruction_v4(text)') is null
      and to_regprocedure('atum_private.morning_brief_v3_write_guard()') is not null")" == t ]] || {
    echo "0327 peel did not restore v3" >&2; exit 1;
  }
  "${psql[@]}" -At -f "$repo_root/scripts/sql/0327_morning_brief_v4_rollback.pgtap.sql" \
    >"$cloud_data/morning-brief-v4-rollback-tap.log" 2>&1 || {
      cat "$cloud_data/morning-brief-v4-rollback-tap.log" >&2; exit 1;
    }
  cat "$cloud_data/morning-brief-v4-rollback-tap.log"
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' \
      "$cloud_data/morning-brief-v4-rollback-tap.log"; then exit 1; fi
  morning_brief_v4_rollback_assertions="$(grep -c '^ok ' "$cloud_data/morning-brief-v4-rollback-tap.log")"
  if [[ "$morning_brief_v4_rollback_assertions" -le 0 ]]; then
    echo "No executed assertions: 0327 rollback" >&2; exit 1
  fi
  echo "CLOUD_MORNING_BRIEF_V4_PEEL_OK migration=0327 restores=0274 ordered_before=0319 assertions=$morning_brief_v4_rollback_assertions"
fi
if [[ "$cloud_max" > 0322 && ( -z "$cloud_test_only" || ",${cloud_test_only}," == *,0323_company_ai_execution,* ) ]]; then
  # Two controllers losing the same reserve response race the exact task key.
  # The task advisory lock plus ledger replay must converge on one company hold
  # and one reciprocal cloud-admission row.
  execution_db=company_ai_execution_contention
  "${psql[@]}" -c "create database $execution_db template postgres" >/dev/null
  execution_psql=("$pg_bin/psql" -X -q -h 127.0.0.1 -p "$cloud_port" -d "$execution_db" -v ON_ERROR_STOP=1)
  "${execution_psql[@]}" -f "$repo_root/scripts/sql/company-ai-execution-contention-fixture.sql" \
    >"$cloud_data/0323-contention-fixture.log" 2>&1 || {
      cat "$cloud_data/0323-contention-fixture.log" >&2;exit 1;
    }
  execution_task="$("${execution_psql[@]}" -Atc "select task from atum_private.company_ai_runs where trigger_event='\$contention'")"
  execution_sql="select atum.company_funding_reserve_v2('$execution_task',10317213000,120)->>'reservationId'"
  "${execution_psql[@]}" -Atc "$execution_sql" >"$cloud_data/0323-contention-a.log" 2>&1 & execution_a=$!
  "${execution_psql[@]}" -Atc "$execution_sql" >"$cloud_data/0323-contention-b.log" 2>&1 & execution_b=$!
  execution_a_status=0;execution_b_status=0
  wait "$execution_a" || execution_a_status=$?;wait "$execution_b" || execution_b_status=$?
  [[ "$execution_a_status" == 0 && "$execution_b_status" == 0 ]] || {
    cat "$cloud_data/0323-contention-a.log" "$cloud_data/0323-contention-b.log" >&2;exit 1;
  }
  [[ "$(tail -n 1 "$cloud_data/0323-contention-a.log")" == "$(tail -n 1 "$cloud_data/0323-contention-b.log")" ]] || {
    echo "0323 concurrent reserve returned different reservations" >&2;exit 1;
  }
  [[ "$("${execution_psql[@]}" -Atc "select
      (select count(*) from atum_private.company_funding_reservations where task='$execution_task')||'/'||
      (select count(*) from atum.cloud_admission_reservations where company_task='$execution_task')||'/'||
      (select count(*) from ledger.holds h join atum_private.company_funding_reservations r on r.hold=h.id where r.task='$execution_task')")" == 1/1/1 ]] || {
    echo "0323 concurrent reserve did not converge on one hold/admission" >&2;exit 1;
  }
  # Two recovery loops find the same crashed, reserved row under one new lease.
  # Adopt and release race: exactly one wins, and a release refunds one hold.
  execution_executor="$("${execution_psql[@]}" -Atc "select executor from atum_private.company_ai_agents
    where company='32300000-0000-4000-8000-000000000001'")"
  execution_seq="$("${execution_psql[@]}" -Atc "select queue_seq from atum_private.company_ai_runs
    where task='$execution_task'")"
  "${execution_psql[@]}" -Atc "update atum_private.company_ai_leases
    set acquired_at=clock_timestamp()-interval '2 minutes',expires_at=clock_timestamp()-interval '1 second'
    where executor='$execution_executor'" >/dev/null
  execution_recovery_token="$("${execution_psql[@]}" -Atc "select atum.company_ai_controller(
    '32300000-0000-4000-8000-000000000002',repeat('3',64),'$execution_executor','lease',
    jsonb_build_object('schemaVersion',1,'operation','acquire','assignmentEpoch',1,'homeEpoch',1,
      'holderId',gen_random_uuid()))->>'leaseToken'")"
  [[ -n "$execution_recovery_token" ]] || { echo "0323 recovery lease missing" >&2; exit 1; }
  recovery_sql() {
    printf "select atum.company_ai_agent('32300000-0000-4000-8000-000000000002',repeat('3',64),'%s'::uuid,jsonb_build_object('schemaVersion',1,'operation','recover','leaseToken','%s','seq',%s,'taskId','%s','action','%s'))" \
      "$execution_executor" "$execution_recovery_token" "$execution_seq" "$execution_task" "$1"
  }
  "${execution_psql[@]}" -Atc "$(recovery_sql adopt)" >"$cloud_data/0323-recovery-adopt.log" 2>&1 & recovery_adopt=$!
  "${execution_psql[@]}" -Atc "$(recovery_sql release)" >"$cloud_data/0323-recovery-release.log" 2>&1 & recovery_release=$!
  recovery_adopt_status=0;recovery_release_status=0
  wait "$recovery_adopt" || recovery_adopt_status=$?
  wait "$recovery_release" || recovery_release_status=$?
  if [[ "$recovery_adopt_status" == 0 && "$recovery_release_status" == 0 ]] \
    || [[ "$recovery_adopt_status" != 0 && "$recovery_release_status" != 0 ]]; then
    cat "$cloud_data/0323-recovery-adopt.log" "$cloud_data/0323-recovery-release.log" >&2;exit 1
  fi
  grep -q 'matrix_request_conflict' "$cloud_data/0323-recovery-adopt.log" "$cloud_data/0323-recovery-release.log" || {
    echo "0323 recovery loser did not conflict" >&2;exit 1;
  }
  execution_recovery_state="$("${execution_psql[@]}" -Atc "select q.state||'/'||r.state||'/'||h.state||'/'||
    (select count(*) from ledger.operations o where o.kind='settle_usage' and o.reference=h.id::text)
    from atum_private.cloud_agent_queue q
    join atum_private.company_ai_runs r on r.agent=q.agent_principal and r.queue_seq=q.seq
    join atum_private.company_funding_reservations f on f.task=r.task
    join ledger.holds h on h.id=f.hold where r.task='$execution_task'")"
  if [[ "$recovery_adopt_status" == 0 ]]; then
    [[ "$execution_recovery_state" == taken/claimed/open/0 ]] || {
      echo "0323 recovery adopt lost without a clean binding: $execution_recovery_state" >&2;exit 1;
    }
    execution_recovery_winner=adopt
  else
    [[ "$execution_recovery_state" == dropped/cancelled/settled/1 ]] || {
      echo "0323 recovery release did not refund once: $execution_recovery_state" >&2;exit 1;
    }
    execution_recovery_winner=release
  fi
  echo "CLOUD_COMPANY_AI_EXECUTION_RECOVERY_CONTENTION_OK winner=$execution_recovery_winner recoveries=1"
  "${psql[@]}" -c "drop database $execution_db" >/dev/null
  echo "CLOUD_COMPANY_AI_EXECUTION_CONTENTION_OK writers=2 holds=1 admissions=1"

  if "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0323_company_ai_execution.sql" \
      >"$cloud_data/0323-preflight-refusal.log" 2>&1; then
    echo "0323 applied over itself" >&2;exit 1
  fi
  grep -q '0323 apply refused: already applied or partial state' "$cloud_data/0323-preflight-refusal.log" || {
    cat "$cloud_data/0323-preflight-refusal.log" >&2;exit 1;
  }
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0323_company_ai_execution.down.sql" \
    >"$cloud_data/0323-down.log" 2>&1 || { cat "$cloud_data/0323-down.log" >&2;exit 1; }
  [[ "$("${psql[@]}" -Atc "select to_regclass('atum_private.company_ai_runs') is null
      and to_regprocedure('atum.company_ai_intake(uuid,text,jsonb,jsonb)') is null
      and not exists(select 1 from information_schema.columns where table_schema='atum'
        and table_name='cloud_admission_reservations' and column_name='company_task')")" == t ]] || {
    echo "0323 rollback left Company AI execution authority installed" >&2;exit 1;
  }
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0323_company_ai_execution.sql" \
    >"$cloud_data/0323-reapply.log" 2>&1 || { cat "$cloud_data/0323-reapply.log" >&2;exit 1; }
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0323_company_ai_execution.test.sql" \
    >"$cloud_data/0323-reapply-tap.log" 2>&1 || { cat "$cloud_data/0323-reapply-tap.log" >&2;exit 1; }
  cat "$cloud_data/0323-reapply-tap.log"
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' "$cloud_data/0323-reapply-tap.log"; then exit 1;fi
  execution_reapply_assertions="$(grep -c '^ok ' "$cloud_data/0323-reapply-tap.log")"
  [[ "$execution_reapply_assertions" -gt 0 ]] || { echo "No executed assertions: 0323 reapply" >&2;exit 1; }
  echo "CLOUD_COMPANY_AI_EXECUTION_ROLLBACK_REAPPLY_OK migration=0323 assertions=$execution_reapply_assertions"
  if [[ -n "$cloud_test_only" ]]; then
    echo "CLOUD_NATIVE_FOCUSED_OK files=$cloud_test_only assertions=$cloud_test_assertions migrations=$cloud_count max=$cloud_max"
    exit 0
  fi
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0323_company_ai_execution.down.sql" \
    >"$cloud_data/0323-stack-peel.log" 2>&1 || { cat "$cloud_data/0323-stack-peel.log" >&2;exit 1; }
  echo "CLOUD_COMPANY_AI_EXECUTION_PEEL_OK migration=0323 predecessor=0322"
fi
if [[ "$cloud_max" > 0320 && -n "$cloud_test_only" && ",${cloud_test_only}," == *,0321_company_ai_identity,* ]]; then
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0321_company_ai_identity.down.sql" \
    >"$cloud_data/company-ai-identity-focused-down.log" 2>&1 || {
      cat "$cloud_data/company-ai-identity-focused-down.log" >&2; exit 1;
    }
  [[ "$("${psql[@]}" -Atc "select to_regclass('atum_private.company_ai_agents') is null
    and to_regprocedure('atum.company_ai_read(uuid,uuid)') is null
    and position('company_ai' in pg_get_constraintdef((select oid from pg_constraint
      where conrelid='atum.matrix_executors'::regclass and conname='matrix_executors_kind_check')))=0")" == t ]] || {
    echo "0321 rollback left Company AI authority or executor kind behind" >&2; exit 1;
  }
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0321_company_ai_identity.sql" \
    >"$cloud_data/company-ai-identity-focused-up.log" 2>&1 || {
      cat "$cloud_data/company-ai-identity-focused-up.log" >&2; exit 1;
    }
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0321_company_ai_identity.test.sql" \
    >"$cloud_data/company-ai-identity-focused-reapply-tap.log" 2>&1 || {
      cat "$cloud_data/company-ai-identity-focused-reapply-tap.log" >&2; exit 1;
    }
  cat "$cloud_data/company-ai-identity-focused-reapply-tap.log"
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' \
      "$cloud_data/company-ai-identity-focused-reapply-tap.log"; then exit 1; fi
  reapply_assertions="$(grep -c '^ok ' "$cloud_data/company-ai-identity-focused-reapply-tap.log")"
  echo "CLOUD_COMPANY_AI_IDENTITY_ROLLBACK_REAPPLY_OK migration=0321 predecessor=0319 assertions=$reapply_assertions"
  echo "CLOUD_NATIVE_FOCUSED_OK files=$cloud_test_only assertions=$cloud_test_assertions migrations=$cloud_count max=$cloud_max"
  exit 0
fi
if [[ -z "$cloud_test_only" && "$cloud_max" > 0320 ]]; then
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0321_company_ai_identity.down.sql" \
    >"$cloud_data/company-ai-identity-peel.log" 2>&1 || {
      cat "$cloud_data/company-ai-identity-peel.log" >&2; exit 1;
    }
  echo "CLOUD_COMPANY_AI_IDENTITY_PEEL_OK migration=0321 predecessor=0319"
fi
if [[ "$cloud_max" > 0321 && ( -z "$cloud_test_only" || ",${cloud_test_only}," == *,0322_company_ai_funding,* ) ]]; then
  # Two independent signed-status handlers may observe the same PayOS payment.
  # Race the exact company recorder in a disposable clone and prove the existing
  # order row lock plus ledger idempotency produce one paid and one promo credit.
  funding_db=company_ai_funding_contention
  "${psql[@]}" -c "create database $funding_db template postgres" >/dev/null
  funding_psql=("$pg_bin/psql" -X -q -h 127.0.0.1 -p "$cloud_port" -d "$funding_db" -v ON_ERROR_STOP=1)
  "${funding_psql[@]}" -1 -c "
    insert into atum.principals(id,kind) values
      ('32200000-0000-4000-8000-000000000001','human'),
      ('32200000-0000-4000-8000-000000000002','organization');
    insert into atum.principal_identities(issuer,subject,principal) values
      ('https://contention-0322.invalid','OWNER322','32200000-0000-4000-8000-000000000001');
    insert into atum_private.company_workspaces(principal,issuer,display_name,created_by,owner)
      values('32200000-0000-4000-8000-000000000002','https://contention-0322.invalid',
        '0322 contention','32200000-0000-4000-8000-000000000001','32200000-0000-4000-8000-000000000001');
    insert into atum_private.company_memberships(company,member,role,state,invited_by,accepted_at)
      values('32200000-0000-4000-8000-000000000002','32200000-0000-4000-8000-000000000001',
        'admin','active','32200000-0000-4000-8000-000000000001',clock_timestamp());
    update ledger.settings set checkout_open=true where singleton;
    select atum.company_proton_topup_create(
      '32200000-0000-4000-8000-000000000001','32200000-0000-4000-8000-000000000002',
      '{\"schemaVersion\":2,\"requestId\":\"32200000-0000-4000-8000-000000000003\",\"packId\":\"protons-100k\"}'::jsonb,
      'https://checkout.atum.test');
    select atum.company_proton_topup_claim_creation(id)
      from atum_private.matrix_proton_topup_orders
      where idempotency_key='32200000-0000-4000-8000-000000000003';" \
    >"$cloud_data/0322-contention-fixture.log" 2>&1 || {
      cat "$cloud_data/0322-contention-fixture.log" >&2;exit 1;
    }
  funding_code="$("${funding_psql[@]}" -Atc "select order_code from atum_private.matrix_proton_topup_orders
    where idempotency_key='32200000-0000-4000-8000-000000000003'")"
  funding_sql="select atum.company_proton_topup_record_payment($funding_code,
    'company_contention_322',95000,'paid','https://pay.payos.vn/web/company_contention_322')"
  "${funding_psql[@]}" -c "$funding_sql" >"$cloud_data/0322-contention-a.log" 2>&1 & funding_a=$!
  "${funding_psql[@]}" -c "$funding_sql" >"$cloud_data/0322-contention-b.log" 2>&1 & funding_b=$!
  funding_a_status=0;funding_b_status=0
  wait "$funding_a" || funding_a_status=$?;wait "$funding_b" || funding_b_status=$?
  [[ "$funding_a_status" == 0 && "$funding_b_status" == 0 ]] || {
    cat "$cloud_data/0322-contention-a.log" "$cloud_data/0322-contention-b.log" >&2;exit 1;
  }
  [[ "$("${funding_psql[@]}" -Atc "select
      (select status from atum_private.matrix_proton_topup_orders where order_code=$funding_code)||'/'||
      (select count(*) from ledger.operations where principal='32200000-0000-4000-8000-000000000002'
        and kind='topup')||'/'||
      (select count(*) from ledger.operations where principal='32200000-0000-4000-8000-000000000002'
        and kind='grant_promo')||'/'||
      (ledger._balances('32200000-0000-4000-8000-000000000002')->>'available')")" == paid/1/1/100000000000 ]] || {
    echo "0322 concurrent confirmed payment did not converge on one company pack credit" >&2;exit 1;
  }
  "${psql[@]}" -c "drop database $funding_db" >/dev/null
  echo "CLOUD_COMPANY_AI_FUNDING_CONTENTION_OK writers=2 paid_credits=1 promo_credits=1"

  # A second apply must fail at the explicit preflight without changing state.
  if "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0322_company_ai_funding.sql" \
      >"$cloud_data/0322-preflight.log" 2>&1; then
    echo "0322 applied over itself" >&2;exit 1
  fi
  grep -q '0322 apply refused: already applied or partial state' "$cloud_data/0322-preflight.log" || {
    cat "$cloud_data/0322-preflight.log" >&2;exit 1;
  }
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0322_company_ai_funding.down.sql" \
    >"$cloud_data/0322-down.log" 2>&1 || { cat "$cloud_data/0322-down.log" >&2;exit 1; }
  [[ "$("${psql[@]}" -Atc "select to_regprocedure('atum.company_wallet_v2(uuid,uuid)') is null
      and not exists(select 1 from information_schema.columns where table_schema='atum_private'
        and table_name='matrix_proton_topup_orders' and column_name='payee_kind')")" == t ]] || {
    echo "0322 rollback left company wallet authority installed" >&2;exit 1;
  }
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0322_company_ai_funding.sql" \
    >"$cloud_data/0322-reapply.log" 2>&1 || { cat "$cloud_data/0322-reapply.log" >&2;exit 1; }
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0322_company_ai_funding.test.sql" \
    >"$cloud_data/0322-reapply-tap.log" 2>&1 || { cat "$cloud_data/0322-reapply-tap.log" >&2;exit 1; }
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' "$cloud_data/0322-reapply-tap.log"; then
    cat "$cloud_data/0322-reapply-tap.log" >&2;exit 1
  fi
  funding_reapply_assertions="$(grep -c '^ok ' "$cloud_data/0322-reapply-tap.log")"
  [[ "$funding_reapply_assertions" -gt 0 ]] || { echo "No executed assertions: 0322 reapply" >&2;exit 1; }
  echo "CLOUD_COMPANY_AI_FUNDING_ROLLBACK_REAPPLY_OK migration=0322 assertions=$funding_reapply_assertions"
  if [[ -z "$cloud_test_only" ]]; then
    # The inherited full rollback stack peels older checkout/refund bodies.
    # Leave 0322 peeled until those predecessors have been rebuilt below.
    "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0322_company_ai_funding.down.sql" \
      >"$cloud_data/0322-stack-peel.log" 2>&1 || { cat "$cloud_data/0322-stack-peel.log" >&2;exit 1; }
    echo "CLOUD_COMPANY_AI_FUNDING_PEEL_OK migration=0322 predecessor=0319"
  fi
fi
if [[ "$cloud_max" > 0325 ]] && { [[ -z "$cloud_test_only" ]] ||
    [[ ",$cloud_test_only," == *,0320_team_space_project_brain_admission,* ]] ||
    [[ ",$cloud_test_only," == *,0324_company_master_board,* ]] ||
    [[ ",$cloud_test_only," == *,0325_company_project_board_summary,* ]] ||
    [[ ",$cloud_test_only," == *,0326_company_board_automation,* ]] ||
    [[ ",$cloud_test_only," == *,0343_company_board_welcome,* ]] ||
    [[ ",$cloud_test_only," == *,0348_company_board_live_revision,* ]] ||
    [[ ",$cloud_test_only," == *,0351_company_board_v11_platform,* ]]; }; then
  for version in 0351_company_board_v11_platform 0348_company_board_live_revision \
      0343_company_board_welcome 0334_company_verified_event_facts \
      0329_company_reader_controller_facts \
      0326_company_board_automation 0325_company_project_board_summary \
      0324_company_master_board 0320_team_space_project_brain_admission; do
    [[ "${version:0:4}" > "$cloud_max" ]] && continue
    "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/$version.down.sql" \
      >"$cloud_data/$version-board-down.log" 2>&1 || {
      cat "$cloud_data/$version-board-down.log" >&2; exit 1;
    }
  done
  [[ "$("${psql[@]}" -Atc "select
    to_regclass('atum_private.company_boards') is null
    and to_regclass('atum_private.company_project_source_publications') is null
    and to_regprocedure('atum.company_project_reader_work_v4(uuid,text,uuid,uuid)') is null
    and to_regprocedure('atum.company_drive_file_download_check_v12_pre_0320(uuid,uuid)') is null
    and to_regprocedure('atum.company_drive_file_download_check_v12(uuid,uuid)') is not null")" == t ]] || {
    echo "0326..0320 rollback did not restore the exact predecessor surface" >&2; exit 1;
  }
  for version in 0320_team_space_project_brain_admission 0324_company_master_board \
      0325_company_project_board_summary 0326_company_board_automation \
      0329_company_reader_controller_facts 0334_company_verified_event_facts \
      0343_company_board_welcome 0348_company_board_live_revision \
      0351_company_board_v11_platform; do
    [[ "${version:0:4}" > "$cloud_max" ]] && continue
    "${psql[@]}" -1 -f "$repo_root/supabase/migrations/$version.sql" \
      >"$cloud_data/$version-board-reapply.log" 2>&1 || {
      cat "$cloud_data/$version-board-reapply.log" >&2; exit 1;
    }
  done
  board_reapply_assertions=0
  for stem in 0320_team_space_project_brain_admission 0324_company_master_board \
      0325_company_project_board_summary 0326_company_board_automation \
      0329_company_reader_controller_facts 0343_company_board_welcome \
      0348_company_board_live_revision 0351_company_board_v11_platform; do
    [[ "${stem:0:4}" > "$cloud_max" ]] && continue
    "${psql[@]}" -At -f "$repo_root/supabase/tests/$stem.test.sql" \
      >"$cloud_data/$stem-board-reapply-tap.log" 2>&1 || {
      cat "$cloud_data/$stem-board-reapply-tap.log" >&2; exit 1;
    }
    if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' \
        "$cloud_data/$stem-board-reapply-tap.log"; then
      cat "$cloud_data/$stem-board-reapply-tap.log" >&2; exit 1
    fi
    stem_assertions="$(grep -c '^ok ' "$cloud_data/$stem-board-reapply-tap.log")"
    [[ "$stem_assertions" -gt 0 ]] || { echo "No executed assertions: $stem reapply" >&2; exit 1; }
    board_reapply_assertions=$((board_reapply_assertions+stem_assertions))
  done
  cloud_test_assertions=$((cloud_test_assertions+board_reapply_assertions))
  echo "CLOUD_COMPANY_BOARD_ROLLBACK_REAPPLY_OK down=${board_extensions_down}${board_welcome_down}0334,0329,0326,0325,0324,0320 up=0320,0324,0325,0326,0329,0334${board_welcome_up}${board_extensions_up} pgTAP=$board_reapply_assertions"
fi
if [[ -z "$cloud_test_only" && "$cloud_max" > 0318 ]]; then
  # With 0327 peeled, remove the previous maximum. 0319 wraps Bot API authority
  # from 0315; the independent 0318 Look Pack, 0317 avatar and 0316 sweep
  # migrations follow.
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0319_bot_api_send_burst.down.sql" \
    >"$cloud_data/bot-api-send-burst-peel.log" 2>&1 || {
      cat "$cloud_data/bot-api-send-burst-peel.log" >&2; exit 1;
    }
  echo "CLOUD_BOT_API_SEND_BURST_PEEL_OK migration=0319 predecessor=0315"
fi
if [[ -z "$cloud_test_only" && "$cloud_max" > 0317 ]]; then
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0318_look_packs.test.sql" \
    >"$cloud_data/look-pack-head-tap.log" 2>&1 || {
      cat "$cloud_data/look-pack-head-tap.log" >&2; exit 1;
    }
  cat "$cloud_data/look-pack-head-tap.log"
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' \
      "$cloud_data/look-pack-head-tap.log"; then exit 1; fi
  look_pack_head_assertions="$(grep -c '^ok ' "$cloud_data/look-pack-head-tap.log")"
  [[ "$look_pack_head_assertions" -gt 0 ]] || { echo "No executed assertions: 0318 head" >&2; exit 1; }
  cloud_test_assertions=$((cloud_test_assertions+look_pack_head_assertions))
  echo "CLOUD_LOOK_PACK_HEAD_OK migration=0318 predecessor=0317 assertions=$look_pack_head_assertions"
fi
if [[ "$cloud_max" > 0317 ]]; then
  # Look Pack seed rows reference apps owned by the inherited rollback stack.
  # Peel 0318 before that stack runs. Focused runs restore it here because they
  # exit before the full reassembly; full runs restore it at the final head.
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0318_look_packs.down.sql" \
    >"$cloud_data/look-pack-down.log" 2>&1 || { cat "$cloud_data/look-pack-down.log" >&2; exit 1; }
  [[ "$("${psql[@]}" -Atc "select to_regclass('atum.look_packs') is null
      and to_regclass('atum.look_pack_versions') is null
      and to_regclass('atum.look_assets') is null
      and not exists(select 1 from storage.buckets where id='look-assets')")" == t ]] || {
    echo "0318 rollback left Look Pack state behind" >&2; exit 1;
  }
  if [[ -n "$cloud_test_only" ]]; then
    "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0318_look_packs.sql" \
      >"$cloud_data/look-pack-reapply.log" 2>&1 || { cat "$cloud_data/look-pack-reapply.log" >&2; exit 1; }
    "${psql[@]}" -At -f "$repo_root/supabase/tests/0318_look_packs.test.sql" \
      >"$cloud_data/look-pack-reapply-tap.log" 2>&1 || { cat "$cloud_data/look-pack-reapply-tap.log" >&2; exit 1; }
    if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' \
        "$cloud_data/look-pack-reapply-tap.log"; then cat "$cloud_data/look-pack-reapply-tap.log" >&2; exit 1; fi
    reapply_assertions="$(grep -c '^ok ' "$cloud_data/look-pack-reapply-tap.log")"
    [[ "$reapply_assertions" -gt 0 ]] || { echo "No executed assertions: 0318 reapply" >&2; exit 1; }
    cloud_test_assertions=$((cloud_test_assertions+reapply_assertions))
    echo "CLOUD_LOOK_PACK_ROLLBACK_REAPPLY_OK migration=0318 pgTAP=$reapply_assertions"
  else
    echo "CLOUD_LOOK_PACK_PEEL_OK migration=0318 predecessor=0317"
  fi
fi
if [[ -z "$cloud_test_only" && "$cloud_max" > 0316 ]]; then
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0317_company_avatar.test.sql" \
    >"$cloud_data/0317_company_avatar-head-tap.log" 2>&1 || {
      cat "$cloud_data/0317_company_avatar-head-tap.log" >&2; exit 1;
    }
  cat "$cloud_data/0317_company_avatar-head-tap.log"
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' \
      "$cloud_data/0317_company_avatar-head-tap.log"; then exit 1; fi
  company_avatar_head_assertions="$(grep -c '^ok ' "$cloud_data/0317_company_avatar-head-tap.log")"
  [[ "$company_avatar_head_assertions" -gt 0 ]] || { echo "No executed assertions: 0317 head" >&2; exit 1; }
  cloud_test_assertions=$((cloud_test_assertions+company_avatar_head_assertions))
  echo "CLOUD_COMPANY_AVATAR_HEAD_OK migration=0317 predecessor=0316 assertions=$company_avatar_head_assertions"
fi
if [[ -z "$cloud_test_only" && "$cloud_max" > 0316 ]]; then
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0317_company_avatar.down.sql" \
    >"$cloud_data/0317_company_avatar-stack-peel.log" 2>&1 || {
      cat "$cloud_data/0317_company_avatar-stack-peel.log" >&2; exit 1;
    }
  [[ "$("${psql[@]}" -Atc "select to_regprocedure('atum.company_set_avatar(uuid,uuid,jsonb)') is null
      and to_regprocedure('atum.company_room_target_plan_v13(uuid,text,uuid,jsonb,bigint)') is null
      and to_regprocedure('atum.company_channel_work_v11_pre_0317(uuid,text,bigint,uuid,uuid)') is null
      and to_regprocedure('atum.company_channel_work_v11(uuid,text,bigint,uuid,uuid)') is not null
      and not exists(select 1 from information_schema.columns where table_schema='atum_private'
        and table_name='company_workspaces' and column_name='avatar_uri')")" == t ]] || {
    echo "0317 full rollback did not restore the pre-avatar authority" >&2; exit 1;
  }
  echo "CLOUD_COMPANY_AVATAR_PEEL_OK migration=0317 predecessor=0286"
fi
if [[ -z "$cloud_test_only" && "$cloud_max" > 0315 ]]; then
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0316_builtin_followup_sweeps.test.sql" \
    >"$cloud_data/agent-sweep-head-tap.log" 2>&1 || {
      cat "$cloud_data/agent-sweep-head-tap.log" >&2; exit 1;
    }
  cat "$cloud_data/agent-sweep-head-tap.log"
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' \
      "$cloud_data/agent-sweep-head-tap.log"; then exit 1; fi
  agent_sweep_head_assertions="$(grep -c '^ok ' "$cloud_data/agent-sweep-head-tap.log")"
  [[ "$agent_sweep_head_assertions" -gt 0 ]] || { echo "No executed assertions: 0316 head" >&2; exit 1; }
  cloud_test_assertions=$((cloud_test_assertions+agent_sweep_head_assertions))
  echo "CLOUD_AGENT_SWEEP_HEAD_OK migration=0316 predecessor=0314 assertions=$agent_sweep_head_assertions"
fi
if [[ "$cloud_max" > 0315 ]]; then
  # 0316 wraps the cloud/home publication seams and 0275's occurrence authority. Peel it before
  # every inherited rollback, then reapply it only after 0302 and 0314 are back at head.
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0316_builtin_followup_sweeps.down.sql" \
    >"$cloud_data/agent-sweep-peel.log" 2>&1 || {
      cat "$cloud_data/agent-sweep-peel.log" >&2; exit 1;
    }
  [[ "$("${psql[@]}" -Atc "select to_regclass('atum_private.agent_sweep_state') is null
      and to_regprocedure('atum.cloud_controller_agent_sweep(uuid,text,uuid,jsonb)') is null
      and to_regprocedure('atum_private.cloud_controller_agent_pre_0316(uuid,text,uuid,jsonb)') is null
      and to_regprocedure('atum_private.agent_home_publication_claim_pre_0316(text,integer,integer)') is null")" == t ]] || {
    echo "0316 peel left sweep authority or predecessor wrappers installed" >&2; exit 1;
  }
  echo "CLOUD_AGENT_SWEEP_PEEL_OK migration=0316 predecessor=0314"
fi
if [[ "$cloud_max" > 0314 && ( -z "$cloud_test_only" || ",$cloud_test_only," == *,0315_bot_api_authority,* ) ]]; then
  # Exercise the actual Shell route/service/adapter stack against this native
  # PostgreSQL authority. The test owns one transaction and rolls it back, so
  # rollback/reapply proof below still sees an empty 0315 authority island.
  ATUM_BOT_API_DB_E2E_URL="postgresql://$cloud_db_user@127.0.0.1:$cloud_port/postgres" \
    pnpm --filter shell exec vitest run src/lib/bot-api/real-db.test.ts \
    >"$cloud_data/0315-shell-real-db-e2e.log" 2>&1 || {
      cat "$cloud_data/0315-shell-real-db-e2e.log" >&2;exit 1;
    }
  cat "$cloud_data/0315-shell-real-db-e2e.log"
  echo "CLOUD_BOT_API_SHELL_REAL_DB_E2E_OK bridge=photo-upload,ingress-admit,webhook-claim-complete,outbound-claim-complete app=sendMessage,sendPhoto media=direct-upload+signed-url"

  # Two independent connections race the same Matrix source event. The unique
  # admission key plus the app authority row lock must converge on one Update.
  "${psql[@]}" -c "select atum.bot_api_app_register('00000000-0000-4000-8000-000000000002');
    select atum.bot_api_operator_set_mode('00000000-0000-4000-8000-000000000002','bot_api','concurrent intake proof')" >/dev/null
  concurrent_sql="select atum.bot_api_ingress_admit('00000000-0000-4000-8000-000000000002',
    'client_sync','!0315-race:test','\$0315-race','message','!0315-race:test',
    '{\"sender_principal_ref\":\"31500000-0000-4000-8000-000000000001\",\"timestamp\":1792994400,\"kind\":\"text\",\"text\":\"race\"}'::jsonb)"
  "${psql[@]}" -c "$concurrent_sql" >"$cloud_data/0315-race-a.log" 2>&1 & race_a=$!
  "${psql[@]}" -c "$concurrent_sql" >"$cloud_data/0315-race-b.log" 2>&1 & race_b=$!
  race_a_status=0;race_b_status=0
  wait "$race_a" || race_a_status=$?;wait "$race_b" || race_b_status=$?
  [[ "$race_a_status" == 0 && "$race_b_status" == 0 ]] || {
    cat "$cloud_data/0315-race-a.log" "$cloud_data/0315-race-b.log" >&2;exit 1;
  }
  [[ "$("${psql[@]}" -Atc "select (select count(*) from atum_private.bot_api_admissions where event_ref='\$0315-race')::text||'/'||(select count(*) from atum_private.bot_api_deliveries)::text")" == 1/1 ]] || {
    echo "0315 concurrent duplicate intake did not converge on one Update" >&2;exit 1;
  }
  "${psql[@]}" -c "delete from atum_private.bot_api_deliveries;
    delete from atum_private.bot_api_admissions;delete from atum_private.bot_api_apps" >/dev/null
  echo "CLOUD_BOT_API_CONCURRENT_INTAKE_OK writers=2 admissions=1 updates=1"

  # The focused command must also prove the down/up lifecycle; otherwise its
  # early exit would skip the full-suite reapply block below.
  if [[ -n "$cloud_test_only" ]]; then
    if [[ "$cloud_max" > 0318 ]]; then
      "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0319_bot_api_send_burst.down.sql" \
        >"$cloud_data/bot-api-send-burst-focused-peel.log" 2>&1 || {
          cat "$cloud_data/bot-api-send-burst-focused-peel.log" >&2;exit 1;
        }
    fi
    "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0315_bot_api_authority.down.sql" \
      >"$cloud_data/bot-api-authority-focused-down.log" 2>&1 || {
        cat "$cloud_data/bot-api-authority-focused-down.log" >&2;exit 1;
      }
    "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0315_bot_api_authority.sql" \
      >"$cloud_data/bot-api-authority-focused-up.log" 2>&1 || {
        cat "$cloud_data/bot-api-authority-focused-up.log" >&2;exit 1;
      }
    if [[ "$cloud_max" > 0318 ]]; then
      "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0319_bot_api_send_burst.sql" \
        >"$cloud_data/bot-api-send-burst-focused-reapply.log" 2>&1 || {
          cat "$cloud_data/bot-api-send-burst-focused-reapply.log" >&2;exit 1;
        }
    fi
    echo "CLOUD_BOT_API_AUTHORITY_ROLLBACK_REAPPLY_OK migration=0315 predecessor=0314"
  fi
fi
if [[ "$cloud_max" > 0318 && -n "$cloud_test_only" && ",${cloud_test_only}," == *,0319_bot_api_send_burst,* ]]; then
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0319_bot_api_send_burst.down.sql" \
    >"$cloud_data/bot-api-send-burst-focused-down.log" 2>&1 || {
      cat "$cloud_data/bot-api-send-burst-focused-down.log" >&2;exit 1;
    }
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0319_bot_api_send_burst.sql" \
    >"$cloud_data/bot-api-send-burst-focused-up.log" 2>&1 || {
      cat "$cloud_data/bot-api-send-burst-focused-up.log" >&2;exit 1;
    }
  echo "CLOUD_BOT_API_SEND_BURST_ROLLBACK_REAPPLY_OK migration=0319 predecessor=0315"
fi
if [[ "$cloud_max" > 0314 && -z "$cloud_test_only" ]]; then
  # 0315 replaces the 0266 host catalog body, which inherited rollbacks guard
  # byte-for-byte. Higher migrations have already been peeled in descending
  # order (0319, 0318, 0317, then 0316), so remove the 0315 authority island
  # last.
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0315_bot_api_authority.down.sql" \
    >"$cloud_data/bot-api-authority-peel.log" 2>&1 || {
      cat "$cloud_data/bot-api-authority-peel.log" >&2; exit 1;
    }
  [[ "$("${psql[@]}" -Atc "select to_regclass('atum_private.bot_api_admissions') is null
      and to_regclass('atum_private.bot_api_deliveries') is null
      and to_regprocedure('atum.bot_api_health(uuid)') is null
      and position('bot_api' in (select prosrc from pg_proc
        where oid='atum.app_bot_host_bots(uuid,text)'::regprocedure))=0
      and md5((select prosrc from pg_proc
        where oid='atum.app_bot_host_bots(uuid,text)'::regprocedure))='9a1e890dd9eefcfc2c63f23c9f1421dc'")" == t ]] || {
    echo "0315 peel left Bot API authority or the Bot API host catalog body installed" >&2; exit 1;
  }
  bot_api_peel="0315"
  if [[ "$cloud_max" > 0315 ]]; then
    bot_api_peel="0316,0315"
  fi
  if [[ "$cloud_max" > 0316 ]]; then
    bot_api_peel="0317,0316,0315"
  fi
  if [[ "$cloud_max" > 0317 ]]; then
    bot_api_peel="0318,0317,0316,0315"
  fi
  if [[ "$cloud_max" > 0318 ]]; then
    bot_api_peel="0319,0318,0317,0316,0315"
  fi
  echo "CLOUD_BOT_API_STACK_PEEL_OK down=$bot_api_peel predecessor=0314"
fi
if [[ "$cloud_max" > 0313 ]]; then
  # 0314 replaces 0268/0269/0151 bodies and adds hire state used by 0244's
  # projection. Peel it before every older rollback, then put it back only
  # after the older stack has been fully rebuilt.
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0314_agent_hire_billing.down.sql" \
    >"$cloud_data/agent-hire-rollback.log" 2>&1 || {
      cat "$cloud_data/agent-hire-rollback.log" >&2; exit 1;
    }
  for expected in \
    "atum.cloud_admission_reserve(uuid,uuid,jsonb,text,bigint,integer)=698abe1934a5e708094e687cdbcf019d" \
    "atum.matrix_model_hold(uuid,uuid,bigint,text)=6940cc2a0b2b980649cc84dcea5930d7"; do
    signature="${expected%%=*}"; digest="${expected#*=}"
    actual="$("${psql[@]}" -Atc "select md5(prosrc) from pg_proc where oid='$signature'::regprocedure")"
    [[ "$actual" == "$digest" ]] || { echo "0314 rollback restored the wrong body for $signature: $actual" >&2; exit 1; }
  done
  [[ "$("${psql[@]}" -Atc "select to_regclass('atum_private.agent_hire_seats') is null
      and to_regprocedure('ledger.charge(uuid,bigint,text,text,text)') is null
      and position('agent_hire' in pg_get_constraintdef((select oid from pg_constraint
        where conname='operations_kind_check' and conrelid='ledger.operations'::regclass)))=0")" == t ]] || {
    echo "0314 rollback left hire state or ledger kinds behind" >&2; exit 1;
  }
  echo "CLOUD_AGENT_HIRE_PEEL_OK migration=0314 predecessors=0268,0269,0151"
fi
if [[ "$cloud_max" > 0301 ]]; then
  # 0302 (agent-home placement/connection platform) wraps two of the six
  # execution bodies 0238's rollback guards (desired, lease gate), and nothing
  # in the inherited stack peels it. Peel it first, while 0249's tables it
  # drops a trigger from are still installed, so R5's rollback sees exactly
  # its own bodies; it goes back on just before the final 0314 reapply.
  if [[ "$cloud_max" > 0331 ]]; then
    # 0332 replaces three 0302 bodies; peel it first so 0302's rollback sees its own bodies.
    "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0332_agent_home_move_platform.down.sql" \
      >"$cloud_data/agent-home-move-peel.log" 2>&1 || {
        cat "$cloud_data/agent-home-move-peel.log" >&2; exit 1;
      }
  fi
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0302_agent_placement_connection_platform.down.sql" \
    >"$cloud_data/agent-placement-peel.log" 2>&1 || {
      cat "$cloud_data/agent-placement-peel.log" >&2; exit 1;
    }
  [[ "$("${psql[@]}" -Atc "select to_regclass('atum_private.agent_home_owner_preflights') is null
      and to_regprocedure('atum_private.matrix_execution_desired_pre_0302(uuid,uuid)') is null")" == t ]] || {
    echo "0302 peel left the placement/connection platform installed" >&2; exit 1;
  }
  echo "CLOUD_AGENT_PLACEMENT_PEEL_OK migration=0302 predecessor=0301"
fi
if [[ "$cloud_max" > 0260 ]]; then
  # 0261 wraps the generated v5 name validator, replaces the future-primary default and changes no
  # rows. Its rollback refuses once an Atum Bot primary exists rather than renaming an account. On
  # this disposable pre-signup state, prove rollback -> v5 and reapply -> v6 while every stored
  # assistant/legacy name remains byte-identical.
  name_fingerprint_sql="select md5(
    coalesce((select string_agg(id::text||':'||display_name,',' order by id) from atum.assistants),'')||'|'||
    coalesce((select string_agg(user_id::text||':'||coalesce(assistant_name,'<null>'),',' order by user_id) from atum.handles),''))"
  names_before="$("${psql[@]}" -Atc "$name_fingerprint_sql")"
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0261_atum_bot_primary_name.down.sql" \
    >"$cloud_data/atum-bot-name-rollback.log" 2>&1 || { cat "$cloud_data/atum-bot-name-rollback.log" >&2; exit 1; }
  [[ "$("${psql[@]}" -Atc "select atum_private.assistant_name_reserved('Atum Bot',true)
    and position('Atum Bot' in (select prosrc from pg_proc where oid='atum_private.matrix_default_assistant()'::regprocedure))=0
    and position('Atum' in (select prosrc from pg_proc where oid='atum_private.matrix_default_assistant()'::regprocedure))>0")" == t ]] || {
    echo "0261 rollback did not restore the v5 name policy and Atum default" >&2; exit 1;
  }
  [[ "$("${psql[@]}" -Atc "$name_fingerprint_sql")" == "$names_before" ]] || {
    echo "0261 rollback changed an existing assistant or handle name" >&2; exit 1;
  }
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0261_atum_bot_primary_name.sql" \
    >"$cloud_data/atum-bot-name-reapply.log" 2>&1 || { cat "$cloud_data/atum-bot-name-reapply.log" >&2; exit 1; }
  [[ "$("${psql[@]}" -Atc "$name_fingerprint_sql")" == "$names_before" ]] || {
    echo "0261 reapply changed an existing assistant or handle name" >&2; exit 1;
  }
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0261_atum_bot_primary_name.test.sql" \
    >"$cloud_data/atum-bot-name-reapply-tap.log" 2>&1 || { cat "$cloud_data/atum-bot-name-reapply-tap.log" >&2; exit 1; }
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' "$cloud_data/atum-bot-name-reapply-tap.log"; then
    cat "$cloud_data/atum-bot-name-reapply-tap.log" >&2; exit 1
  fi
  if ! awk '/^ok [0-9]+/ { tests++ } END { exit !(tests>0) }' "$cloud_data/atum-bot-name-reapply-tap.log"; then
    echo "No executed assertions: 0261 reapply" >&2; exit 1
  fi
  echo "CLOUD_ATUM_BOT_NAME_ROLLBACK_REAPPLY_OK migration=0261 predecessor=0260 names_unchanged=true"
fi
if [[ "$cloud_max" > 0255 ]]; then
  # 0256 widens only the home byte constraints/validator and adds the optional invocation
  # heartbeat. Peel it before older authority bodies, prove repeatable rollback and reapply,
  # then run its service-role suite on the restored head.
  if "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0256_agent_home_claim_liveness.sql" >"$cloud_data/claim-liveness-twice.log" 2>&1; then
    echo "0256 applied over itself" >&2; exit 1
  fi
  grep -q "0256 apply refused" "$cloud_data/claim-liveness-twice.log" || {
    cat "$cloud_data/claim-liveness-twice.log" >&2; exit 1;
  }
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0256_agent_home_claim_liveness.down.sql" \
    >"$cloud_data/claim-liveness-rollback.log" 2>&1 || { cat "$cloud_data/claim-liveness-rollback.log" >&2; exit 1; }
  [[ "$("${psql[@]}" -Atc "select md5((select prosrc from pg_proc where oid='atum_private.cloud_agent_home_ref_valid(jsonb,uuid,uuid,bigint)'::regprocedure))='aacbb2ab6af8cd12843f3128ceb84dd9' and md5((select prosrc from pg_proc where oid='atum.matrix_participant_invocation(uuid,jsonb,uuid,uuid)'::regprocedure))='cfe6f279b071248adc44b9410191ea9f' and (select count(*) from pg_constraint where conrelid in ('atum_private.cloud_agent_home'::regclass,'atum_private.cloud_agent_home_history'::regclass) and pg_get_constraintdef(oid) ~ 'size_bytes.*536870912')=2")" == t ]] || {
    echo "0256 rollback did not restore its reviewed predecessor" >&2; exit 1;
  }
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0256_agent_home_claim_liveness.down.sql" \
    >"$cloud_data/claim-liveness-rollback-again.log" 2>&1 || { cat "$cloud_data/claim-liveness-rollback-again.log" >&2; exit 1; }
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0256_agent_home_claim_liveness.sql" \
    >"$cloud_data/claim-liveness-reapply.log" 2>&1 || { cat "$cloud_data/claim-liveness-reapply.log" >&2; exit 1; }
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0256_agent_home_claim_liveness.test.sql" \
    >"$cloud_data/claim-liveness-reapply-tap.log" 2>&1 || { cat "$cloud_data/claim-liveness-reapply-tap.log" >&2; exit 1; }
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' "$cloud_data/claim-liveness-reapply-tap.log"; then
    cat "$cloud_data/claim-liveness-reapply-tap.log" >&2; exit 1
  fi
  if ! awk '/^ok [0-9]+/ { tests++ } END { exit !(tests>0) }' "$cloud_data/claim-liveness-reapply-tap.log"; then
    echo "No executed assertions: 0256 reapply" >&2; exit 1
  fi
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0256_agent_home_claim_liveness.down.sql" \
    >"$cloud_data/claim-liveness-peel.log" 2>&1 || { cat "$cloud_data/claim-liveness-peel.log" >&2; exit 1; }
  echo "CLOUD_AGENT_HOME_CLAIM_LIVENESS_PEEL_OK migration=0256 predecessor=0249"
fi
if [[ "$cloud_max" > 0256 ]]; then
  # 0257 changes one reviewed function and four attempt envelopes. Prove the operational down file
  # restores 0239 exactly on a clean clone, then prove the same forward bytes reapply.
  "${psql[@]}" -c 'create database requeue_age_rollback template postgres' >/dev/null
  requeue_age_psql=("$pg_bin/psql" -X -q -h 127.0.0.1 -p "$cloud_port" -d requeue_age_rollback -v ON_ERROR_STOP=1)
  if [[ "$cloud_max" > 0274 ]]; then
    # 0275 is the real later wrapper around this same authority. Peel it in the
    # clone so 0257's own rollback is checked against its immediate reviewed
    # successor, not against the independently assembled silent-delivery body.
    "${requeue_age_psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0275_silent_occurrence_delivery.down.sql" \
      >"$cloud_data/requeue-age-0275-peel.log" 2>&1 || { cat "$cloud_data/requeue-age-0275-peel.log" >&2; exit 1; }
  fi
  requeue_age_up_hash="$("${requeue_age_psql[@]}" -Atc "select md5(prosrc) from pg_proc where oid='atum.cloud_controller_agent(uuid,text,uuid,jsonb)'::regprocedure")"
  "${requeue_age_psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0257_cloud_requeue_by_age.down.sql" \
    >"$cloud_data/requeue-age-down.log" 2>&1 || { cat "$cloud_data/requeue-age-down.log" >&2; exit 1; }
  [[ "$("${requeue_age_psql[@]}" -Atc "select md5(prosrc)='11c503fd027e00e6c46ec175050bd41f' from pg_proc where oid='atum.cloud_controller_agent(uuid,text,uuid,jsonb)'::regprocedure")" == t ]] || {
    echo "0257 rollback did not restore the reviewed 0239 function" >&2; exit 1;
  }
  [[ "$("${requeue_age_psql[@]}" -Atc "select count(*)=4 from pg_constraint where (conrelid,conname) in (
    ('atum.matrix_invocations'::regclass,'matrix_invocations_requeues_check'),
    ('atum_private.cloud_agent_queue'::regclass,'cloud_agent_queue_requeues_check'),
    ('atum_private.cloud_occurrences'::regclass,'cloud_occurrences_requeues_check'),
    ('atum_private.cloud_requeues'::regclass,'cloud_requeues_attempt_check')) and pg_get_constraintdef(oid) like '%<= 2%'")" == t ]] || {
    echo "0257 rollback did not restore all four attempt-2 constraints" >&2; exit 1;
  }
  "${requeue_age_psql[@]}" -1 -f "$repo_root/supabase/migrations/0257_cloud_requeue_by_age.sql" \
    >"$cloud_data/requeue-age-up.log" 2>&1 || { cat "$cloud_data/requeue-age-up.log" >&2; exit 1; }
  [[ "$("${requeue_age_psql[@]}" -Atc "select md5(prosrc)='$requeue_age_up_hash' from pg_proc where oid='atum.cloud_controller_agent(uuid,text,uuid,jsonb)'::regprocedure")" == t ]] || {
    echo "0257 reapply did not restore the reviewed forward function" >&2; exit 1;
  }
  [[ "$("${requeue_age_psql[@]}" -Atc "select count(*)=4 from pg_constraint where (conrelid,conname) in (
    ('atum.matrix_invocations'::regclass,'matrix_invocations_requeues_check'),
    ('atum_private.cloud_agent_queue'::regclass,'cloud_agent_queue_requeues_check'),
    ('atum_private.cloud_occurrences'::regclass,'cloud_occurrences_requeues_check'),
    ('atum_private.cloud_requeues'::regclass,'cloud_requeues_attempt_check')) and pg_get_constraintdef(oid) like '%<= 100%'")" == t ]] || {
    echo "0257 reapply did not restore all four attempt-100 constraints" >&2; exit 1;
  }
  "${psql[@]}" -c 'drop database requeue_age_rollback' >/dev/null
  echo "CLOUD_REQUEUE_AGE_ROLLBACK_REAPPLY_OK migration=0257 function_md5=$requeue_age_up_hash"
fi
if [[ "$cloud_max" == 0270 ]]; then
  # The 80% notice rollback: it refuses while a claim exists (dropping it would let a later apply
  # notify the same agent/day again), then restores 0240's outbox validator byte for byte and can
  # be re-applied.  The pk/claim shape is exercised by the 0270 pgTAP suite above.
  "${psql[@]}" -1 -c "
    insert into atum.principals(id,kind) values
      ('27000000-0000-4000-8000-00000000b001','human'),
      ('27000000-0000-4000-8000-00000000b002','agent');
    insert into atum_private.matrix_model_daily_notices(owner,agent,day,kind,notice_key,state,
      claim_token,claimed_at)
    select '27000000-0000-4000-8000-00000000b001'::uuid,
      '27000000-0000-4000-8000-00000000b002'::uuid,
      (clock_timestamp() at time zone 'Asia/Ho_Chi_Minh')::date,'eighty_percent',
      'daily-cap-notice:27000000-0000-4000-8000-00000000b002:'||
        to_char((clock_timestamp() at time zone 'Asia/Ho_Chi_Minh')::date,'YYYY-MM-DD')||':eighty_percent',
      'claimed',gen_random_uuid(),clock_timestamp()" >/dev/null
  if "${psql[@]}" -f "$repo_root/supabase/rollbacks/0270_daily_cap_warning.down.sql" >"$cloud_data/0270-down-refused.log" 2>&1; then
    echo "0270 rollback accepted a live notice" >&2; exit 1
  fi
  grep -q '0270 rollback refused: daily-cap notices exist' "$cloud_data/0270-down-refused.log" || {
    cat "$cloud_data/0270-down-refused.log" >&2; exit 1;
  }
  "${psql[@]}" -c 'delete from atum_private.matrix_model_daily_notices' >/dev/null
  "${psql[@]}" -f "$repo_root/supabase/rollbacks/0270_daily_cap_warning.down.sql" >"$cloud_data/0270-down.log" 2>&1 || {
    cat "$cloud_data/0270-down.log" >&2; exit 1;
  }
  [[ "$("${psql[@]}" -Atc "select md5(prosrc) from pg_proc where oid='atum_private.cloud_agent_outbox_ref_valid(jsonb,uuid,uuid)'::regprocedure")" == 0424bc06d01b03b467f33f9438cc5de3 ]] || {
    echo "0270 rollback did not restore 0240's outbox validator" >&2; exit 1;
  }
  [[ "$("${psql[@]}" -Atc "select count(*) from pg_proc where oid in (
    to_regprocedure('atum.matrix_model_daily_notice(uuid,uuid,jsonb)'),
    to_regprocedure('atum.cloud_controller_daily_cap_notice(uuid,text,uuid,jsonb)'))")" == 0 ]] || {
    echo "0270 rollback left a wrapper behind" >&2; exit 1;
  }
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0270_daily_cap_warning.sql" >"$cloud_data/0270-reapply.log" 2>&1 || {
    cat "$cloud_data/0270-reapply.log" >&2; exit 1;
  }
  echo "CLOUD_0270_ROLLBACK_REAPPLY_OK refuse_on_notice=true validator_restored=true"
fi

if [[ "$cloud_max" == 0270 ]]; then
  ATUM_CLOUD_TEST_PORT="$cloud_port" python3 "$repo_root/scripts/test-daily-cap-notice-contention.py"
fi

if [[ "$cloud_max" == 0271 ]]; then
  # 0271 writes no rows. Prove the real operator dry run for the four rollout
  # rows, the active-configuration and audit-only rollback guards, rollback/reapply,
  # then rerun the focused pgTAP suite on the reapplied schema.
  roster_url="postgresql://$(id -un)@127.0.0.1:$cloud_port/postgres"
  : >"$cloud_data/0271-operator-dry-run.log"
  for pair in \
    "6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1001 6" \
    "6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1002 7" \
    "6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1003 8" \
    "6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1004 9"; do
    read -r roster_id roster_order <<<"$pair"
    ATUM_ROSTER_POLICY_DATABASE_URL="$roster_url" node --experimental-strip-types \
      "$repo_root/scripts/matrix-authority/roster-policy.mjs" \
      --entry-kind app --entry-id "$roster_id" --audience public --default true --order "$roster_order" \
      --state coming_soon --operator proof:0271 --reason 'rollout dry run' \
      >>"$cloud_data/0271-operator-dry-run.log" 2>&1 || {
        cat "$cloud_data/0271-operator-dry-run.log" >&2; exit 1;
      }
  done
  [[ "$(grep -c '^ROSTER_POLICY_DRY_RUN nothing changed' "$cloud_data/0271-operator-dry-run.log")" == 4 ]] || {
    cat "$cloud_data/0271-operator-dry-run.log" >&2; exit 1;
  }
  grep -q 'entry=app:6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1001 audience=public current=none generation=0' \
    "$cloud_data/0271-operator-dry-run.log" || {
      cat "$cloud_data/0271-operator-dry-run.log" >&2; exit 1;
    }
  cat "$cloud_data/0271-operator-dry-run.log"
  echo "CLOUD_0271_OPERATOR_DRY_RUN_OK rows=4 applied=0"

  # An active assignment must refuse the rollback before anything is dropped.
  roster_internal="$("${psql[@]}" -Atc "select atum.matrix_resolve_principal('https://roster-0271-proof.example',
    'INTERNAL0271000000000000000001')->>'principal'")"
  "${psql[@]}" -c "set role service_role; select atum.roster_audience_assign('proof:0271',
    '27000000-0000-4000-8000-0000000000a1', '$roster_internal'::uuid, 'rollback guard')" >/dev/null
  audit_before="$("${psql[@]}" -Atc "select count(*) from atum_private.roster_policy_events")"
  [[ "$audit_before" -ge 1 ]] || { echo "0271 guard fixture wrote no audit event" >&2; exit 1; }
  if "${psql[@]}" -f "$repo_root/supabase/rollbacks/0271_roster_policy.down.sql" \
    >"$cloud_data/0271-down-refused.log" 2>&1; then
    echo "0271 rollback accepted an active assignment" >&2; exit 1
  fi
  grep -q '0271 rollback refused: roster policy activity exists' "$cloud_data/0271-down-refused.log" || {
    cat "$cloud_data/0271-down-refused.log" >&2; exit 1;
  }
  roster_fingerprint_sql="select
    (select count(*) from atum_private.roster_policy)::int||'/'||
    (select count(*) from atum_private.roster_audience_assignments)::int||'/'||
    (select count(*) from atum_private.roster_policy_events)::int||'/'||
    (select md5(prosrc) from pg_proc where oid='atum.official_accounts(uuid)'::regprocedure)"
  roster_state_before="$("${psql[@]}" -Atc "$roster_fingerprint_sql")"
  # Removing the synthetic configuration must still refuse while its audit-only
  # history remains: roster_policy_events is the only record of operator activity.
  "${psql[@]}" -c "delete from atum_private.roster_audience_assignments where principal = '$roster_internal'::uuid" >/dev/null
  roster_state_after_config="$("${psql[@]}" -Atc "$roster_fingerprint_sql")"
  [[ "$roster_state_after_config" == "0/0/$audit_before/${roster_state_before#*/*/*/}" ]] || {
    echo "0271 fixture did not reduce configuration to audit-only history: $roster_state_before -> $roster_state_after_config" >&2; exit 1;
  }
  if "${psql[@]}" -f "$repo_root/supabase/rollbacks/0271_roster_policy.down.sql" \
    >"$cloud_data/0271-down-audit-refused.log" 2>&1; then
    echo "0271 rollback accepted audit-only history" >&2; exit 1
  fi
  grep -q '0271 rollback refused: roster policy activity exists' "$cloud_data/0271-down-audit-refused.log" || {
    cat "$cloud_data/0271-down-audit-refused.log" >&2; exit 1;
  }
  roster_state_after_refusal="$("${psql[@]}" -Atc "$roster_fingerprint_sql")"
  [[ "$roster_state_after_refusal" == "$roster_state_after_config" ]] || {
    echo "0271 audit-only refusal changed rows or the official_accounts body" >&2; exit 1;
  }
  # FIXTURE-ONLY explicit audit cleanup of this disposable test database; real
  # rollbacks release audit history only through documented operator custody.
  "${psql[@]}" -c "delete from atum_private.roster_policy_events" >/dev/null
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0271_roster_policy.down.sql" \
    >"$cloud_data/0271-down.log" 2>&1 || { cat "$cloud_data/0271-down.log" >&2; exit 1; }
  [[ "$("${psql[@]}" -Atc "select to_regclass('atum_private.roster_policy') is null
    and to_regprocedure('atum.roster_policy_effective(uuid)') is null
    and to_regprocedure('atum.roster_policy_set(text,uuid,text,text,text,boolean,integer,text,text)') is null
    and position('roster_audience' in (select prosrc from pg_proc
      where oid='atum.official_accounts(uuid)'::regprocedure)) = 0")" == t ]] || {
    echo "0271 rollback left roster schema or did not restore the official answer" >&2; exit 1;
  }
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0271_roster_policy.sql" \
    >"$cloud_data/0271-reapply.log" 2>&1 || { cat "$cloud_data/0271-reapply.log" >&2; exit 1; }
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0271_roster_policy.test.sql" \
    >"$cloud_data/0271-reapply-tap.log" 2>&1 || { cat "$cloud_data/0271-reapply-tap.log" >&2; exit 1; }
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' "$cloud_data/0271-reapply-tap.log"; then
    cat "$cloud_data/0271-reapply-tap.log" >&2; exit 1
  fi
  if ! awk '/^ok [0-9]+/ { tests++ } END { exit !(tests>0) }' "$cloud_data/0271-reapply-tap.log"; then
    echo "No executed assertions: 0271 reapply" >&2; exit 1
  fi
  echo "CLOUD_0271_ROLLBACK_REAPPLY_OK guard=refused audit_only=refused restores_0187=true reapply_assertions=$(grep -c '^ok ' "$cloud_data/0271-reapply-tap.log")"
fi

if [[ -n "$cloud_test_only" ]]; then
  if [[ "$cloud_max" > 0316 && ",$cloud_test_only," == *,0317_company_avatar,* ]]; then
    "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0317_company_avatar.down.sql" \
      >"$cloud_data/0317-focused-down.log" 2>&1 || {
      cat "$cloud_data/0317-focused-down.log" >&2; exit 1;
    }
    [[ "$("${psql[@]}" -Atc "select to_regprocedure('atum.company_set_avatar(uuid,uuid,jsonb)') is null
      and to_regprocedure('atum.company_room_target_plan_v13(uuid,text,uuid,jsonb,bigint)') is null
      and to_regprocedure('atum.company_channel_work_v11_pre_0317(uuid,text,bigint,uuid,uuid)') is null
      and to_regprocedure('atum.company_channel_work_v11(uuid,text,bigint,uuid,uuid)') is not null
      and not exists(select 1 from information_schema.columns where table_schema='atum_private'
        and table_name='company_workspaces' and column_name='avatar_uri')")" == t ]] || {
      echo "0317 focused rollback did not restore the pre-avatar authority" >&2; exit 1;
    }
    "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0317_company_avatar.sql" \
      >"$cloud_data/0317-focused-reapply.log" 2>&1 || {
      cat "$cloud_data/0317-focused-reapply.log" >&2; exit 1;
    }
    "${psql[@]}" -At -f "$repo_root/supabase/tests/0317_company_avatar.test.sql" \
      >"$cloud_data/0317-focused-reapply-tap.log" 2>&1 || {
      cat "$cloud_data/0317-focused-reapply-tap.log" >&2; exit 1;
    }
    cat "$cloud_data/0317-focused-reapply-tap.log"
    if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' \
      "$cloud_data/0317-focused-reapply-tap.log"; then exit 1; fi
    reapply_assertions="$(grep -c '^ok ' "$cloud_data/0317-focused-reapply-tap.log")"
    [[ "$reapply_assertions" -gt 0 ]] || { echo "No executed assertions: 0317 reapply" >&2; exit 1; }
    cloud_test_assertions=$((cloud_test_assertions+reapply_assertions))
    echo "CLOUD_COMPANY_AVATAR_ROLLBACK_REAPPLY_OK migration=0317 assertions=$reapply_assertions"
  fi
  if [[ "$cloud_max" > 0196 && ",$cloud_test_only," == *,0197_team_space_channel_rooms,* ]]; then
    ATUM_COMPANY_PROOF_DATABASE_URL="postgresql://$(id -un)@127.0.0.1:$cloud_port/postgres" \
      "${ATUM_DRIVE_TEST_NODE:-node}" --experimental-strip-types \
      "$repo_root/scripts/matrix-authority/company-channel-room-seam.mjs"
  fi
  echo "CLOUD_NATIVE_FOCUSED_OK files=$cloud_test_only assertions=$cloud_test_assertions migrations=$cloud_count max=$cloud_max"
  exit 0
fi
# The older rollback stack expects the reviewed 0239 controller body. The clone
# proof above leaves the source database at head, so peel the real 0275 wrapper
# before peeling 0257 there explicitly.
if [[ "$cloud_max" > 0256 ]]; then
  if [[ "$cloud_max" > 0274 ]]; then
    "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0275_silent_occurrence_delivery.down.sql" \
      >"$cloud_data/silent-occurrence-peel.log" 2>&1 || { cat "$cloud_data/silent-occurrence-peel.log" >&2; exit 1; }
    echo "CLOUD_SILENT_OCCURRENCE_PEEL_OK migration=0275 predecessor=0257"
  fi
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0257_cloud_requeue_by_age.down.sql" \
    >"$cloud_data/requeue-age-peel.log" 2>&1 || { cat "$cloud_data/requeue-age-peel.log" >&2; exit 1; }
  echo "CLOUD_REQUEUE_AGE_PEEL_OK migration=0257 predecessor=0239"
fi
if [[ "$cloud_max" > 0272 ]]; then
  # 0273 and 0274 (the Main-agent morning brief) wrap 0253's seeding body, and 0274's repair
  # receipts reference the routines table that 0230's rollback drops. The inherited rollbacks
  # below were written before either existed, so peel both, newest first, and put them back once
  # the inherited stack has restored 0253.
  if [[ "$cloud_max" > 0273 ]]; then
    "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0274_morning_brief_v3.down.sql" \
      >"$cloud_data/morning-brief-v3-peel.log" 2>&1 || { cat "$cloud_data/morning-brief-v3-peel.log" >&2; exit 1; }
  fi
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0273_main_agent_morning_brief.down.sql" \
    >"$cloud_data/morning-brief-peel.log" 2>&1 || { cat "$cloud_data/morning-brief-peel.log" >&2; exit 1; }
  echo "CLOUD_MORNING_BRIEF_PEEL_OK down=0274..0273 predecessor=0271"
fi
if [[ "$cloud_max" > 0196 ]]; then
  # Keep the local replay honest about the same TypeScript-to-SQL boundary as
  # hosted integration. This caught projection/fixture drift that pgTAP alone
  # cannot observe while remaining loopback-only and self-cleaning. It commits real
  # company, channel and admission rows, so it runs on a disposable clone: the Team
  # Space rollbacks below refuse a database that holds live admission data.
  "${psql[@]}" -c 'create database company_channel_room_seam template postgres' >/dev/null
  ATUM_COMPANY_PROOF_DATABASE_URL="postgresql://$(id -un)@127.0.0.1:$cloud_port/company_channel_room_seam" \
    "${ATUM_DRIVE_TEST_NODE:-node}" --experimental-strip-types \
    "$repo_root/scripts/matrix-authority/company-channel-room-seam.mjs"
  "${psql[@]}" -c 'drop database company_channel_room_seam' >/dev/null
fi
if [[ "$cloud_max" > 0278 ]]; then
  # The inherited rollback stack below predates Team Space. Its guards pin the exact 0248, 0267 and
  # 0225 bodies, which 0276-0279 wrap or replace, and it reapplies those migrations over the state
  # they were written for. Peel the whole stack here, newest first, once the Team Space-only seam
  # above has run on it, and put it back after the inherited stack has finished.
  board_stack_peeled_for_inherited=false
  if [[ "$cloud_max" > 0325 ]]; then
    for version in 0351_company_board_v11_platform 0348_company_board_live_revision \
        0343_company_board_welcome 0334_company_verified_event_facts \
        0329_company_reader_controller_facts \
        0326_company_board_automation 0325_company_project_board_summary \
        0324_company_master_board 0320_team_space_project_brain_admission; do
      [[ "${version:0:4}" > "$cloud_max" ]] && continue
      "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/$version.down.sql" \
        >"$cloud_data/$version-inherited-stack-peel.log" 2>&1 || {
        cat "$cloud_data/$version-inherited-stack-peel.log" >&2; exit 1;
      }
    done
    board_stack_peeled_for_inherited=true
    echo "CLOUD_COMPANY_BOARD_INHERITED_STACK_PEEL_OK down=${board_extensions_down}${board_welcome_down}0334,0329,0326,0325,0324,0320"
  fi
  if [[ "$cloud_max" > 0285 ]]; then
    "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0286_team_space_conversation_room_lifecycle.down.sql" \
      >"$cloud_data/0286_team_space_conversation_room_lifecycle-stack-peel.log" 2>&1 || {
      cat "$cloud_data/0286_team_space_conversation_room_lifecycle-stack-peel.log" >&2; exit 1;
    }
  fi
  for version in 0279_team_space_conversations_files 0278_team_space_channel_admission \
      0277_team_space_administration 0276_team_space_offboarding; do
    "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/$version.down.sql" >"$cloud_data/$version-stack-peel.log" 2>&1 || {
      cat "$cloud_data/$version-stack-peel.log" >&2; exit 1;
    }
  done
  [[ "$("${psql[@]}" -Atc "select to_regprocedure('atum.company_admin_command(uuid,text,uuid,uuid,jsonb)') is null
    and to_regprocedure('atum.company_channel_command_v14(uuid,uuid,uuid,jsonb)') is null
    and to_regprocedure('atum.company_drive_file_status_v12(uuid,jsonb)') is null
    and to_regprocedure('atum.company_member_revoke_pre_0276(text,uuid,uuid,uuid,uuid,jsonb)') is null")" == t ]] || {
    echo "the Team Space stack did not peel back to 0275" >&2; exit 1;
  }
  echo "CLOUD_TEAM_SPACE_STACK_PEEL_OK down=0279..0276 predecessor=0275"
fi
if [[ "$cloud_max" > 0246 ]]; then
  # 0247 adds the owner-keyed table and two functions and replaces 0233's assignments body with
  # exactly one added jsonb pair. Its rollback must drop the table and both functions, restore
  # 0233's body byte for byte, and be repeatable. The suite then runs on the reapplied state.
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0247_owner_time_zone.down.sql" \
    >"$cloud_data/owner-time-zone-rollback.log" 2>&1 || { cat "$cloud_data/owner-time-zone-rollback.log" >&2; exit 1; }
  [[ "$("${psql[@]}" -Atc "select to_regclass('atum_private.owner_time_zones') is null and to_regprocedure('atum.owner_time_zone_report(uuid,text)') is null and to_regprocedure('atum.owner_time_zone_erase(uuid)') is null and md5((select prosrc from pg_proc where oid='atum.cloud_controller_assignments(uuid,text,bigint)'::regprocedure))='eab62f549faeb2e35e889201e56fca30'")" == t ]] || {
    echo "0247 rollback left the time-zone functions/table or did not restore 0233's assignments body" >&2; exit 1;
  }
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0247_owner_time_zone.down.sql" \
    >"$cloud_data/owner-time-zone-rollback-again.log" 2>&1 || { cat "$cloud_data/owner-time-zone-rollback-again.log" >&2; exit 1; }
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0247_owner_time_zone.sql" \
    >"$cloud_data/owner-time-zone-reapply.log" 2>&1 || { cat "$cloud_data/owner-time-zone-reapply.log" >&2; exit 1; }
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0247_owner_time_zone.test.sql" \
    >"$cloud_data/owner-time-zone-reapply-tap.log" 2>&1 || { cat "$cloud_data/owner-time-zone-reapply-tap.log" >&2; exit 1; }
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' "$cloud_data/owner-time-zone-reapply-tap.log"; then
    cat "$cloud_data/owner-time-zone-reapply-tap.log" >&2; exit 1
  fi
  if ! awk '/^ok [0-9]+/ { tests++ } END { exit !(tests>0) }' "$cloud_data/owner-time-zone-reapply-tap.log"; then
    echo "No executed assertions: 0247 reapply" >&2; exit 1
  fi
  echo "CLOUD_OWNER_TIME_ZONE_ROLLBACK_REAPPLY_OK migration=0247 predecessor=0246"
fi
if [[ "$cloud_max" > 0254 ]]; then
  # 0255 adds one owner-keyed fence table and four functions; it replaces nothing. Its rollback must remove exactly
  # those and be repeatable, and a migration run over itself must fail loudly rather than silently re-fence. The
  # suite then runs on the reapplied state.
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0255_chat_view_sessions.down.sql" \
    >"$cloud_data/chat-view-rollback.log" 2>&1 || { cat "$cloud_data/chat-view-rollback.log" >&2; exit 1; }
  [[ "$("${psql[@]}" -Atc "select to_regclass('atum_private.chat_view_sessions') is null and to_regprocedure('atum.chat_view_begin(uuid,text,text)') is null and to_regprocedure('atum.chat_view_finish(uuid,uuid,text,timestamptz)') is null and to_regprocedure('atum.chat_view_abandon(uuid,uuid,text)') is null and to_regprocedure('atum.chat_view_erase(uuid)') is null and to_regprocedure('atum_private.chat_view_device()') is null")" == t ]] || {
    echo "0255 rollback left the chat-view fence behind" >&2; exit 1;
  }
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0255_chat_view_sessions.down.sql" \
    >"$cloud_data/chat-view-rollback-again.log" 2>&1 || { cat "$cloud_data/chat-view-rollback-again.log" >&2; exit 1; }
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0255_chat_view_sessions.sql" \
    >"$cloud_data/chat-view-reapply.log" 2>&1 || { cat "$cloud_data/chat-view-reapply.log" >&2; exit 1; }
  if "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0255_chat_view_sessions.sql" >"$cloud_data/chat-view-twice.log" 2>&1; then
    echo "0255 applied over itself" >&2; exit 1
  fi
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0255_chat_view_sessions.test.sql" \
    >"$cloud_data/chat-view-reapply-tap.log" 2>&1 || { cat "$cloud_data/chat-view-reapply-tap.log" >&2; exit 1; }
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' "$cloud_data/chat-view-reapply-tap.log"; then
    cat "$cloud_data/chat-view-reapply-tap.log" >&2; exit 1
  fi
  if ! awk '/^ok [0-9]+/ { tests++ } END { exit !(tests>0) }' "$cloud_data/chat-view-reapply-tap.log"; then
    echo "No executed assertions: 0255 reapply" >&2; exit 1
  fi
  echo "CLOUD_CHAT_VIEW_ROLLBACK_REAPPLY_OK migration=0255"
fi
if [[ "$cloud_max" > 0245 ]]; then
  # 0246 only adds atum.cloud_signup_begin and atum.cloud_signup_eligible over 0233's unchanged lifecycle table, so its rollback is a plain drop: it must remove
  # exactly those two functions, leave 0233's lifecycle functions alone, and be repeatable. The suite then runs on the reapplied state.
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0246_cloud_signup_begin.down.sql" \
    >"$cloud_data/cloud-signup-rollback.log" 2>&1 || { cat "$cloud_data/cloud-signup-rollback.log" >&2; exit 1; }
  [[ "$("${psql[@]}" -Atc "select to_regprocedure('atum.cloud_signup_begin(uuid,uuid,integer,uuid)') is null and to_regprocedure('atum.cloud_signup_eligible(uuid,uuid)') is null and to_regprocedure('atum.mobile_agent_lifecycle_resume(uuid,uuid)') is not null and to_regclass('atum_private.mobile_agent_lifecycle_requests') is not null")" == t ]] || {
    echo "0246 rollback left the sign-up function or removed 0233 state" >&2; exit 1;
  }
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0246_cloud_signup_begin.down.sql" \
    >"$cloud_data/cloud-signup-rollback-again.log" 2>&1 || { cat "$cloud_data/cloud-signup-rollback-again.log" >&2; exit 1; }
  # Without 0233's table the migration refuses (apply 0233 then 0246): proven on a scratch database that never had it.
  "${psql[@]}" -c "create database signup_no_0233" >/dev/null
  if "${psql[@]}" -d signup_no_0233 -1 -f "$repo_root/supabase/migrations/0246_cloud_signup_begin.sql" >"$cloud_data/cloud-signup-no-0233.log" 2>&1; then
    echo "0246 installed without 0233" >&2; exit 1
  fi
  grep -q "0246 refused: 0233" "$cloud_data/cloud-signup-no-0233.log" || { cat "$cloud_data/cloud-signup-no-0233.log" >&2; exit 1; }
  "${psql[@]}" -c "drop database signup_no_0233" >/dev/null
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0246_cloud_signup_begin.sql" \
    >"$cloud_data/cloud-signup-reapply.log" 2>&1 || { cat "$cloud_data/cloud-signup-reapply.log" >&2; exit 1; }
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0246_cloud_signup_begin.test.sql" \
    >"$cloud_data/cloud-signup-reapply-tap.log" 2>&1 || { cat "$cloud_data/cloud-signup-reapply-tap.log" >&2; exit 1; }
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' "$cloud_data/cloud-signup-reapply-tap.log"; then
    cat "$cloud_data/cloud-signup-reapply-tap.log" >&2; exit 1
  fi
  if ! awk '/^ok [0-9]+/ { tests++ } END { exit !(tests>0) }' "$cloud_data/cloud-signup-reapply-tap.log"; then
    echo "No executed assertions: 0246 reapply" >&2; exit 1
  fi
  echo "CLOUD_SIGNUP_BEGIN_ROLLBACK_REAPPLY_OK migration=0246 predecessor=0245"
fi
if [[ "$cloud_max" > 0266 ]]; then
  # 0267 adds the account-deletion hook over 0248's one revocation core and freezes that
  # core by rename. Peel it before 0248's rollback, which drops the core and its tables;
  # it goes back on after 0248 is reapplied. Prove the up refuses over itself, the down
  # refuses a tampered body and an occupied (still revoking) deletion, and the down is
  # repeatable while restoring 0248's core byte for byte.
  if "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0267_company_account_deletion_hook.sql" \
      >"$cloud_data/company-account-deletion-twice.log" 2>&1; then
    echo "0267 applied over itself" >&2; exit 1
  fi
  grep -q "0267 apply refused" "$cloud_data/company-account-deletion-twice.log" || {
    cat "$cloud_data/company-account-deletion-twice.log" >&2; exit 1;
  }

  "${psql[@]}" -c 'create database company_deletion_tamper template postgres'
  "${psql[@]}" -d company_deletion_tamper -c "
    create or replace function atum.company_member_revoke(
      p_entry text,p_caller uuid,p_company uuid,p_member uuid,p_request uuid,p_input jsonb
    ) returns jsonb language sql as \$\$ select '{}'::jsonb \$\$" \
    >"$cloud_data/company-deletion-tamper-setup.log" 2>&1 || {
      cat "$cloud_data/company-deletion-tamper-setup.log" >&2; exit 1;
    }
  if "${psql[@]}" -d company_deletion_tamper -1 \
      -f "$repo_root/supabase/rollbacks/0267_company_account_deletion_hook.down.sql" \
      >"$cloud_data/company-deletion-tamper.log" 2>&1; then
    echo "0267 rollback overwrote a tampered body" >&2; exit 1
  fi
  grep -q "unsafe_0267_rollback" "$cloud_data/company-deletion-tamper.log" || {
    cat "$cloud_data/company-deletion-tamper.log" >&2; exit 1;
  }
  "${psql[@]}" -c 'drop database company_deletion_tamper'

  "${psql[@]}" -c 'create database company_deletion_occupied template postgres'
  "${psql[@]}" -d company_deletion_occupied -c "
    insert into atum.principals(id,kind,state) values
      ('26790000-0000-4000-8000-000000000001','human','active'),
      ('26790000-0000-4000-8000-000000000002','human','active'),
      ('26790000-0000-4000-8000-000000000003','organization','active');
    insert into atum_private.company_workspaces(principal,issuer,display_name,created_by)
      values('26790000-0000-4000-8000-000000000003','https://company-deletion.test/','Occupied',
        '26790000-0000-4000-8000-000000000001');
    insert into atum_private.company_memberships(company,member,role,state,invited_by)
      values('26790000-0000-4000-8000-000000000003','26790000-0000-4000-8000-000000000001',
        'admin','revoking','26790000-0000-4000-8000-000000000001'),
        ('26790000-0000-4000-8000-000000000003','26790000-0000-4000-8000-000000000002',
        'member','active','26790000-0000-4000-8000-000000000001');
    insert into atum_private.company_revocations(actor,request,entry,company,member,retired)
      values('26790000-0000-4000-8000-000000000001','26970000-0000-4000-8000-000000000001',
        'account-deletion','26790000-0000-4000-8000-000000000003',
        '26790000-0000-4000-8000-000000000001',false)" \
    >"$cloud_data/company-deletion-occupied-setup.log" 2>&1 || {
      cat "$cloud_data/company-deletion-occupied-setup.log" >&2; exit 1;
    }
  if "${psql[@]}" -d company_deletion_occupied -1 \
      -f "$repo_root/supabase/rollbacks/0267_company_account_deletion_hook.down.sql" \
      >"$cloud_data/company-deletion-occupied.log" 2>&1; then
    echo "0267 rollback removed the hook while a deletion was still revoking" >&2; exit 1
  fi
  grep -q "0267 rollback refused: an account deletion is still revoking" \
    "$cloud_data/company-deletion-occupied.log" || {
      cat "$cloud_data/company-deletion-occupied.log" >&2; exit 1;
  }
  "${psql[@]}" -c 'drop database company_deletion_occupied'

  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0267_company_account_deletion_hook.down.sql" \
    >"$cloud_data/company-account-deletion-rollback.log" 2>&1 || {
      cat "$cloud_data/company-account-deletion-rollback.log" >&2; exit 1;
    }
  [[ "$("${psql[@]}" -Atc "select
      to_regprocedure('atum.company_account_deletion(uuid,uuid)') is null
      and to_regprocedure('atum.company_member_revoke_pre_0267(text,uuid,uuid,uuid,uuid,jsonb)') is null
      and md5((select prosrc from pg_proc where oid='atum.company_member_revoke(text,uuid,uuid,uuid,uuid,jsonb)'::regprocedure))='bf9e6838a073b6461556f9aee13e0fbd'
      and has_function_privilege('service_role','atum.company_member_revoke(text,uuid,uuid,uuid,uuid,jsonb)','EXECUTE')
      and not has_function_privilege('authenticated','atum.company_member_revoke(text,uuid,uuid,uuid,uuid,jsonb)','EXECUTE')")" == t ]] || {
    echo "0267 rollback left the hook or did not restore 0248's core" >&2; exit 1;
  }
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0267_company_account_deletion_hook.down.sql" \
    >"$cloud_data/company-account-deletion-rollback-again.log" 2>&1 || {
      cat "$cloud_data/company-account-deletion-rollback-again.log" >&2; exit 1;
    }
  echo "CLOUD_COMPANY_ACCOUNT_DELETION_PEEL_OK migration=0267 predecessor=0248 repeated=2"
fi
if [[ "$cloud_max" > 0247 ]]; then
  # 0248 adds the 1.1 entry points and state over unchanged v1 semantics. Its rollback must
  # remove them, restore the 0196 v1 wrapper by name with its grant, and be repeatable; the
  # reapply then runs the same 1.1 suite on the restored state.
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0248_company_workspace_v1_1_platform.down.sql" \
    >"$cloud_data/company-v11-rollback.log" 2>&1 || { cat "$cloud_data/company-v11-rollback.log" >&2; exit 1; }
  [[ "$("${psql[@]}" -Atc "select to_regprocedure('atum.company_workspace_command_v11(uuid,text,uuid,jsonb)') is null and to_regprocedure('atum.company_member_revoke(text,uuid,uuid,uuid,uuid,jsonb)') is null and to_regclass('atum_private.company_member_refs') is null and to_regprocedure('atum.company_workspace_command(uuid,text,uuid,jsonb)') is not null and has_function_privilege('service_role','atum.company_workspace_command(uuid,text,uuid,jsonb)','EXECUTE')")" == t ]] || {
    echo "0248 rollback left the 1.1 surface or broke the v1 wrapper" >&2; exit 1;
  }
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0248_company_workspace_v1_1_platform.down.sql" \
    >"$cloud_data/company-v11-rollback-again.log" 2>&1 || { cat "$cloud_data/company-v11-rollback-again.log" >&2; exit 1; }
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0248_company_workspace_v1_1_platform.sql" \
    >"$cloud_data/company-v11-reapply.log" 2>&1 || { cat "$cloud_data/company-v11-reapply.log" >&2; exit 1; }
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0248_company_workspace_v1_1_platform.test.sql" \
    >"$cloud_data/company-v11-reapply-tap.log" 2>&1 || { cat "$cloud_data/company-v11-reapply-tap.log" >&2; exit 1; }
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' "$cloud_data/company-v11-reapply-tap.log"; then
    cat "$cloud_data/company-v11-reapply-tap.log" >&2; exit 1
  fi
  if ! awk '/^ok [0-9]+/ { tests++ } END { exit !(tests>0) }' "$cloud_data/company-v11-reapply-tap.log"; then
    echo "No executed assertions: 0248 reapply" >&2; exit 1
  fi
  echo "CLOUD_COMPANY_WORKSPACE_V11_ROLLBACK_REAPPLY_OK migration=0248 predecessor=0247"
fi

if [[ "$cloud_max" > 0266 ]]; then
  # 0267 goes back on after 0248's core and tables are restored, before 0266 is peeled.
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0267_company_account_deletion_hook.sql" \
    >"$cloud_data/company-account-deletion-reapply.log" 2>&1 || {
      cat "$cloud_data/company-account-deletion-reapply.log" >&2; exit 1;
    }
  [[ "$("${psql[@]}" -Atc "select
      md5((select prosrc from pg_proc where oid='atum.company_member_revoke(text,uuid,uuid,uuid,uuid,jsonb)'::regprocedure))='81f93d36b7eb2188f7a4e9a32ceed97c'
      and md5((select prosrc from pg_proc where oid='atum.company_member_revoke_pre_0267(text,uuid,uuid,uuid,uuid,jsonb)'::regprocedure))='bf9e6838a073b6461556f9aee13e0fbd'
      and to_regprocedure('atum.company_account_deletion(uuid,uuid)') is not null
      and has_function_privilege('service_role','atum.company_account_deletion(uuid,uuid)','EXECUTE')
      and not has_function_privilege('authenticated','atum.company_account_deletion(uuid,uuid)','EXECUTE')")" == t ]] || {
    echo "0267 reapply did not restore the hook and its frozen predecessor" >&2; exit 1;
  }
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0267_company_account_deletion_hook.test.sql" \
    >"$cloud_data/company-account-deletion-reapply-tap.log" 2>&1 || {
      cat "$cloud_data/company-account-deletion-reapply-tap.log" >&2; exit 1;
    }
  cat "$cloud_data/company-account-deletion-reapply-tap.log"
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' "$cloud_data/company-account-deletion-reapply-tap.log"; then
    exit 1
  fi
  if ! awk '/^ok [0-9]+/ { tests++ } END { exit !(tests>0) }' "$cloud_data/company-account-deletion-reapply-tap.log"; then
    echo "No executed assertions: 0267 reapply" >&2; exit 1
  fi
  echo "CLOUD_COMPANY_ACCOUNT_DELETION_REAPPLY_OK migration=0267 predecessor=0248"
fi
if [[ "$cloud_max" > 0265 ]]; then
  # 0266 must be peeled before 0244 because it replaces app_bot_status on top
  # of 0244. Prove forward idempotence refusal, durable guest-state refusal,
  # tamper refusal, exact predecessor restoration, complete object cleanup and
  # repeatable down before any older rollback sees its expected function body.
  if "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0266_skinexa_guest_authority.sql" \
      >"$cloud_data/skinexa-guest-twice.log" 2>&1; then
    echo "0266 applied over itself" >&2; exit 1
  fi
  grep -q "0266 apply refused" "$cloud_data/skinexa-guest-twice.log" || {
    cat "$cloud_data/skinexa-guest-twice.log" >&2; exit 1;
  }

  "${psql[@]}" -c 'create database skinexa_guest_occupied template postgres'
  "${psql[@]}" -d skinexa_guest_occupied -c "
    insert into atum.principals(id,kind,state)
      values('26690000-0000-4000-8000-000000000001','human','active');
    insert into atum_private.app_bot_consents(
      principal,app_id,disclosure_version,locale,accepted_via
    ) values(
      '26690000-0000-4000-8000-000000000001',
      '337ead93-5add-4977-b4c9-88a6cdc531bc',1,'vi','desktop'
    )" >"$cloud_data/skinexa-guest-occupied-setup.log" 2>&1 || {
      cat "$cloud_data/skinexa-guest-occupied-setup.log" >&2; exit 1;
    }
  if "${psql[@]}" -d skinexa_guest_occupied -1 \
      -f "$repo_root/supabase/rollbacks/0266_skinexa_guest_authority.down.sql" \
      >"$cloud_data/skinexa-guest-occupied.log" 2>&1; then
    echo "0266 rollback discarded durable guest consent" >&2; exit 1
  fi
  grep -q "0266 rollback refused: durable guest/v2 authority exists" \
    "$cloud_data/skinexa-guest-occupied.log" || {
      cat "$cloud_data/skinexa-guest-occupied.log" >&2; exit 1;
  }
  "${psql[@]}" -c 'drop database skinexa_guest_occupied'

  "${psql[@]}" -c 'create database skinexa_guest_tamper template postgres'
  "${psql[@]}" -d skinexa_guest_tamper -c "
    create or replace function atum.app_bot_status(p_principal uuid,p_slug text)
    returns jsonb language sql as \$\$ select '{}'::jsonb \$\$" \
    >"$cloud_data/skinexa-guest-tamper-setup.log" 2>&1 || {
      cat "$cloud_data/skinexa-guest-tamper-setup.log" >&2; exit 1;
    }
  if "${psql[@]}" -d skinexa_guest_tamper -1 \
      -f "$repo_root/supabase/rollbacks/0266_skinexa_guest_authority.down.sql" \
      >"$cloud_data/skinexa-guest-tamper.log" 2>&1; then
    echo "0266 rollback overwrote a tampered body" >&2; exit 1
  fi
  grep -q "unsafe_0266_rollback" "$cloud_data/skinexa-guest-tamper.log" || {
    cat "$cloud_data/skinexa-guest-tamper.log" >&2; exit 1;
  }
  "${psql[@]}" -c 'drop database skinexa_guest_tamper'

  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0266_skinexa_guest_authority.down.sql" \
    >"$cloud_data/skinexa-guest-rollback.log" 2>&1 || {
      cat "$cloud_data/skinexa-guest-rollback.log" >&2; exit 1;
    }
  for expected in \
    "atum_private.app_bot_turn_grant(atum_private.app_bot_turns,atum_private.app_bots)=147a16102dd806dc4b707aa8f003a277" \
    "atum_private.app_bot_turn_guard()=a76dbcd85e5fbad5aeed292c802ff53f" \
    "atum.app_bot_host_bots(uuid,text)=ae0b4a915a791bd0e23bbbb6a9bb4840" \
    "atum.app_bot_catalog(uuid)=090fef5c95bdbf5e30c8b68064624897" \
    "atum.app_bot_status(uuid,text)=1af7d552614e1cf2a998f46e0559e9df" \
    "atum.app_bot_consent(uuid,text,integer,text)=7cf19846165ed98c475caed80cacef7f" \
    "atum.app_bot_consent(uuid,text,integer,text,text)=0142999f64e95337c33ed3ed6f835e3b" \
    "atum.app_bot_provision(text,text,text,text)=4b15127ace299e85238b1e216238f39a" \
    "atum.app_bot_turn_begin(uuid,text,text,uuid,text,text,timestamptz,text,text,text,text,integer,text,text,text,bytea)=26f484732b7a47a63cc9e0755ccff95c" \
    "atum.app_bot_turn_attempt_begin(uuid,text,text,uuid,uuid,text)=5ef401f99843e53403c187d659964d2e" \
    "atum.app_bot_turn_outcome(uuid,text,text,text)=b91adb6e1463ec2720d83fd92b16e77e" \
    "atum_private.member_disconnect_app_account_owned(uuid,uuid,uuid)=bc2e7d20c7a73ae8a525aa4f2ee2c3b4" \
    "atum.member_disconnect_app_account(uuid,uuid)=7971eeab3b532db78a74d0ba37ac1507" \
    "atum.matrix_member_disconnect_app_account(uuid,uuid)=c4531249e452455ffdfdbdce8877b9d8" \
    "atum_private.issue_app_launch_code_owned(uuid,uuid,uuid,text,integer,text,text,text)=4d7841a0a7efc4c077cc306b4df71db1" \
    "atum.issue_app_launch_code(uuid,uuid,text,integer,text,text,text)=c33a1dc7f69449df10392e555b75de39" \
    "atum.matrix_issue_app_launch_code(uuid,uuid,text,integer,text,text,text)=ccb8bec16c7f30b66ed5d67ba04d4599" \
    "atum.matrix_issue_app_launch_code_for_version(uuid,uuid,uuid,text,integer,text,text,text)=f462844e4511c8342b4ce70f53c64470" \
    "atum_private.guard_connected_app_launch()=6d0f1aa1dc49ee3ab298f20f9bd8ed61" \
    "atum.redeem_app_launch_code(uuid,text,uuid,text)=42b0c2b02b9d50376da2161df7d79e34" \
    "atum.app_launch_session_authorized(uuid,uuid)=d001f118e094e9eccd516c0e9144eb8f"; do
    signature="${expected%%=*}"; digest="${expected#*=}"
    actual="$("${psql[@]}" -Atc "select md5(prosrc) from pg_proc where oid='$signature'::regprocedure")"
    [[ "$actual" == "$digest" ]] || { echo "unexpected 0266 rollback hash for $signature: $actual" >&2; exit 1; }
  done
  [[ "$("${psql[@]}" -Atc "select
      not exists(select 1 from pg_proc p join pg_namespace n on n.oid=p.pronamespace
        where p.proname like '%\_pre\_0266' escape '\\' and n.nspname in ('atum','atum_private'))
      and to_regprocedure('atum_private.app_bot_consent_microseconds(timestamptz)') is null
      and not exists(select 1 from information_schema.columns
        where table_schema='atum_private' and table_name='app_bots' and column_name='guest_enabled')
      and not exists(select 1 from atum.apps where id='337ead93-5add-4977-b4c9-88a6cdc531bc')
      and not exists(select 1 from atum.principals where id='00000000-0000-4000-8000-00000000b004')
      and has_function_privilege('service_role','atum.app_bot_status(uuid,text)','EXECUTE')
      and not has_function_privilege('authenticated','atum.app_bot_status(uuid,text)','EXECUTE')")" == t ]] || {
    echo "0266 rollback left objects/aliases/seed rows or changed grants" >&2; exit 1;
  }
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0266_skinexa_guest_authority.down.sql" \
    >"$cloud_data/skinexa-guest-rollback-again.log" 2>&1 || {
      cat "$cloud_data/skinexa-guest-rollback-again.log" >&2; exit 1;
    }
  "${psql[@]}" -c 'create database skinexa_guest_up_tamper template postgres'
  "${psql[@]}" -d skinexa_guest_up_tamper -c "
    create or replace function atum.app_bot_status(p_principal uuid,p_slug text)
    returns jsonb language sql as \$\$ select '{}'::jsonb \$\$" \
    >"$cloud_data/skinexa-guest-up-tamper-setup.log" 2>&1 || {
      cat "$cloud_data/skinexa-guest-up-tamper-setup.log" >&2; exit 1;
    }
  if "${psql[@]}" -d skinexa_guest_up_tamper -1 \
      -f "$repo_root/supabase/migrations/0266_skinexa_guest_authority.sql" \
      >"$cloud_data/skinexa-guest-up-tamper.log" 2>&1; then
    echo "0266 forward migration accepted a tampered predecessor" >&2; exit 1
  fi
  grep -q "0266 apply refused: unexpected predecessor" "$cloud_data/skinexa-guest-up-tamper.log" || {
    cat "$cloud_data/skinexa-guest-up-tamper.log" >&2; exit 1;
  }
  "${psql[@]}" -c 'drop database skinexa_guest_up_tamper'
  echo "CLOUD_SKINEXA_GUEST_ROLLBACK_OK migration=0266 predecessor=0258/0244 repeated=2"
fi
if [[ "$cloud_max" > 0252 ]]; then
  # Peel 0253 before the Google/provider rollback stack; 0263's occurrence
  # hook is peeled separately below. The dedicated 0253 block below
  # re-runs the repeatable down assertions before 0252/0250 are peeled.
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0253_default_brief_on.down.sql" \
    >"$cloud_data/default-brief-early-peel.log" 2>&1 || {
      cat "$cloud_data/default-brief-early-peel.log" >&2; exit 1;
    }
  echo "CLOUD_DEFAULT_BRIEF_EARLY_PEEL_OK migration=0253 before=0241"
fi
if [[ "$cloud_max" > 0262 ]]; then
  # 0263 reads 0241's google_connections table. This disposable replay restores
  # the retained predecessor helper before 0241 is removed, then restores the
  # exact 0263 head after 0241/0290 return. This is not a full 0263 down migration.
  [[ "$("${psql[@]}" -Atc "select
      md5((select prosrc from pg_proc where oid='atum_private.agent_routine_before_occurrence(uuid,text,uuid,jsonb)'::regprocedure))='6d4ca74610a56670cfad40782bf3c21e'
      and md5((select prosrc from pg_proc where oid='atum_private.agent_routine_before_occurrence_pre_0263(uuid,text,uuid,jsonb)'::regprocedure))='bf7966af58c32bb9b679db691659266a'")" == t ]] || {
    echo "0263 occurrence bodies changed before provider peel" >&2; exit 1;
  }
  "${psql[@]}" -c "alter function atum_private.agent_routine_before_occurrence(uuid,text,uuid,jsonb)
      rename to agent_routine_before_occurrence_0263_head;
    alter function atum_private.agent_routine_before_occurrence_pre_0263(uuid,text,uuid,jsonb)
      rename to agent_routine_before_occurrence" >/dev/null
  echo "CLOUD_FIRST_RUN_GOOGLE_OCCURRENCE_PEEL_OK migration=0263 before=0241"
fi
if [[ "$cloud_max" > 0244 ]]; then
  # 0245 only adds two principal-aware memory functions over unchanged state, so its rollback is a plain drop: it must remove
  # exactly those two functions, leave the legacy desktop_* memory functions and the memory ledger alone, and be repeatable.
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0245_matrix_agent_memory_principal.down.sql" \
    >"$cloud_data/matrix-memory-rollback.log" 2>&1 || { cat "$cloud_data/matrix-memory-rollback.log" >&2; exit 1; }
  [[ "$("${psql[@]}" -Atc "select to_regprocedure('atum.matrix_read_agent_memory(uuid,uuid)') is null and to_regprocedure('atum.matrix_write_agent_memory(uuid,uuid,bigint,boolean,jsonb)') is null and to_regprocedure('atum.desktop_read_assistant_memory(uuid,uuid)') is not null and to_regclass('atum_private.assistant_memory') is not null")" == t ]] || {
    echo "0245 rollback left the principal-aware memory functions or removed legacy state" >&2; exit 1;
  }
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0245_matrix_agent_memory_principal.down.sql" \
    >"$cloud_data/matrix-memory-rollback-again.log" 2>&1 || { cat "$cloud_data/matrix-memory-rollback-again.log" >&2; exit 1; }
  echo "CLOUD_MATRIX_AGENT_MEMORY_ROLLBACK_OK migration=0245"
fi
if [[ "$cloud_max" > 0243 ]]; then
  # LA10 (0244) adds the canonical room authority and replaces two reviewed read bodies (0223's
  # app_bot_status and 0179's matrix_agents_projection), so it is peeled first and goes back on last
  # (below). The rollback must refuse while a mapping is recorded, must refuse a tampered body, must
  # restore both bodies byte for byte, and a repeated rollback is a no-op.
  "${psql[@]}" -c 'create database canonical_room_occupied template postgres'
  "${psql[@]}" -d canonical_room_occupied -c "insert into atum_private.canonical_rooms(owner,app_id,room_id) select p.id,'00000000-0000-4000-8000-000000000002','!occupied:atum.test' from atum.principals p order by p.id limit 1"
  if "${psql[@]}" -d canonical_room_occupied -1 -f "$repo_root/supabase/rollbacks/0244_canonical_room_lookup.down.sql" >"$cloud_data/canonical-room-occupied.log" 2>&1; then
    echo "0244 rollback discarded a recorded mapping" >&2; exit 1
  fi
  grep -q "0244 rollback refused: canonical room mappings exist" "$cloud_data/canonical-room-occupied.log" || {
    cat "$cloud_data/canonical-room-occupied.log" >&2; exit 1;
  }
  "${psql[@]}" -c 'drop database canonical_room_occupied'
  "${psql[@]}" -c 'create database canonical_room_tamper template postgres'
  "${psql[@]}" -d canonical_room_tamper -c "create or replace function atum.matrix_agents_projection(p_owner uuid) returns jsonb language sql as \$\$ select '[]'::jsonb \$\$"
  if "${psql[@]}" -d canonical_room_tamper -1 -f "$repo_root/supabase/rollbacks/0244_canonical_room_lookup.down.sql" >"$cloud_data/canonical-room-tamper.log" 2>&1; then
    echo "0244 rollback overwrote a tampered body" >&2; exit 1
  fi
  grep -q "unsafe_0244_rollback" "$cloud_data/canonical-room-tamper.log" || {
    cat "$cloud_data/canonical-room-tamper.log" >&2; exit 1;
  }
  "${psql[@]}" -c 'drop database canonical_room_tamper'
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0244_canonical_room_lookup.down.sql" \
    >"$cloud_data/canonical-room-rollback.log" 2>&1 || { cat "$cloud_data/canonical-room-rollback.log" >&2; exit 1; }
  for expected in \
    "atum.app_bot_status(uuid,text)=f377e7363e93eac6f3b504c1eede3ef7" \
    "atum.matrix_agents_projection(uuid)=4052b1fb6df808f48d911e4f109168bd"; do
    signature="${expected%%=*}"; digest="${expected#*=}"
    actual="$("${psql[@]}" -Atc "select md5(prosrc) from pg_proc where oid='$signature'::regprocedure")"
    [[ "$actual" == "$digest" ]] || { echo "unexpected 0244 rollback hash for $signature: $actual" >&2; exit 1; }
  done
  [[ "$("${psql[@]}" -Atc "select to_regclass('atum_private.canonical_rooms') is null and to_regprocedure('atum_private.canonical_room_record(uuid,uuid,uuid,text)') is null")" == t ]] || {
    echo "0244 rollback left the canonical room authority installed" >&2; exit 1;
  }
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0244_canonical_room_lookup.down.sql" \
    >"$cloud_data/canonical-room-rollback-again.log" 2>&1 || { cat "$cloud_data/canonical-room-rollback-again.log" >&2; exit 1; }
  echo "CLOUD_CANONICAL_ROOM_ROLLBACK_OK migration=0244"
fi
if [[ "$cloud_max" > 0250 ]]; then
  # 0251 (line-up open on cloud) only widens the one dispatch row, so a fresh replay (no row) is a no-op and the suite ran in the main
  # pass.  Its guards and effect are proved on clones that carry the fixture's dispatch row: it refuses a changed predecessor, a hold
  # below the largest turn, a missing 0249 and a missing 0242 line-up; with the production ceiling it widens the row to the line-up,
  # repeats as a no-op, and its rollback restores the Default-only fence first and drains a live non-default grant, and repeats.
  lineup_clone() {
    "${psql[@]}" -c "create database $1 template postgres" >/dev/null
    "${psql[@]}" -d "$1" -1 -f "$repo_root/scripts/cloud-file-test-fixture.sql" \
      >"$cloud_data/$1-fixture.log" 2>&1 || { cat "$cloud_data/$1-fixture.log" >&2; exit 1; }
  }
  lineup_refused() {
    local db="$1" expected="$2"
    if "${psql[@]}" -d "$db" -1 -f "$repo_root/supabase/migrations/0251_lineup_open_cloud.sql" >"$cloud_data/$db.log" 2>&1; then
      echo "0251 accepted forbidden forward state: $db" >&2; exit 1
    fi
    grep -q "$expected" "$cloud_data/$db.log" || { cat "$cloud_data/$db.log" >&2; exit 1; }
    [[ "$("${psql[@]}" -d "$db" -Atc "select aliases from atum_private.cloud_dispatch_policy where singleton")" != *nhat-thuc* ]] || {
      echo "0251 refusal still widened dispatch: $db" >&2; exit 1; }
    "${psql[@]}" -c "drop database $db" >/dev/null
  }
  lineup_clone lineup_changed
  "${psql[@]}" -d lineup_changed -c "update atum_private.cloud_dispatch_policy set model_ceiling_micro_protons=20000000000,aliases='[\"default\",\"nguyet-thuc\"]'::jsonb"
  lineup_refused lineup_changed "0251 refused: dispatch aliases are neither"
  lineup_clone lineup_hold
  lineup_refused lineup_hold "0251 refused: the per-turn hold"
  lineup_clone lineup_no_0249
  "${psql[@]}" -d lineup_no_0249 -c "update atum_private.cloud_dispatch_policy set model_ceiling_micro_protons=20000000000;
    drop function atum.matrix_model_destination_write(uuid,uuid,jsonb)"
  lineup_refused lineup_no_0249 "0251 refused: 0249"
  lineup_clone lineup_no_0242
  "${psql[@]}" -d lineup_no_0242 -c "update atum_private.cloud_dispatch_policy set model_ceiling_micro_protons=20000000000;
    alter table atum_private.matrix_model_catalog disable trigger matrix_model_catalog_guard;
    update atum_private.matrix_model_catalog set active=false where alias='nhat-thuc'"
  lineup_refused lineup_no_0242 "0251 refused: 0242"

  lineup_clone lineup_open
  lineup_psql=("$pg_bin/psql" -X -q -h 127.0.0.1 -p "$cloud_port" -d lineup_open -v ON_ERROR_STOP=1)
  "${lineup_psql[@]}" -c "update atum_private.cloud_dispatch_policy set model_ceiling_micro_protons=20000000000"
  default_grants="$("${lineup_psql[@]}" -Atc "select count(*) from atum_private.cloud_model_grants where stopped_at is null and model_alias='default'")"
  "${lineup_psql[@]}" -1 -f "$repo_root/supabase/migrations/0251_lineup_open_cloud.sql" >"$cloud_data/lineup-up.log" 2>&1 \
    || { cat "$cloud_data/lineup-up.log" >&2; exit 1; }
  [[ "$("${lineup_psql[@]}" -Atc "select aliases='[\"default\",\"nguyet-thuc\",\"nhat-thuc\"]'::jsonb and active and model_ceiling_micro_protons=20000000000 from atum_private.cloud_dispatch_policy where singleton")" == t ]] || {
    echo "0251 did not widen dispatch to the line-up" >&2; exit 1; }
  [[ "$("${lineup_psql[@]}" -Atc "select count(*) from atum_private.cloud_model_grants where stopped_at is null and model_alias='default'")" == "$default_grants" ]] || {
    echo "0251 touched a live Default grant" >&2; exit 1; }
  "${lineup_psql[@]}" -1 -f "$repo_root/supabase/migrations/0251_lineup_open_cloud.sql" >"$cloud_data/lineup-up-again.log" 2>&1 \
    || { cat "$cloud_data/lineup-up-again.log" >&2; exit 1; }
  # A live non-default grant (minted while the line-up was open) is drained by the rollback; a Default grant is not.
  "${lineup_psql[@]}" -c "update atum_private.cloud_model_grants set model_alias='nhat-thuc',model_choice='nhat-thuc' where stopped_at is null"
  "${lineup_psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0251_lineup_open_cloud.down.sql" >"$cloud_data/lineup-down.log" 2>&1 \
    || { cat "$cloud_data/lineup-down.log" >&2; exit 1; }
  [[ "$("${lineup_psql[@]}" -Atc "select aliases='[\"default\"]'::jsonb from atum_private.cloud_dispatch_policy where singleton")" == t \
    && "$("${lineup_psql[@]}" -Atc "select count(*) from atum_private.cloud_model_grants where stopped_at is null and model_alias<>'default'")" == 0 \
    && "$("${lineup_psql[@]}" -Atc "select count(*)>0 from atum_private.cloud_model_grants where stopped_at is not null and model_alias='nhat-thuc'")" == t ]] || {
    echo "0251 rollback did not restore the Default-only fence and drain the non-default grant" >&2; exit 1; }
  "${lineup_psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0251_lineup_open_cloud.down.sql" >"$cloud_data/lineup-down-again.log" 2>&1 \
    || { cat "$cloud_data/lineup-down-again.log" >&2; exit 1; }
  "${lineup_psql[@]}" -1 -f "$repo_root/supabase/migrations/0251_lineup_open_cloud.sql" >"$cloud_data/lineup-reapply.log" 2>&1 \
    || { cat "$cloud_data/lineup-reapply.log" >&2; exit 1; }
  "${psql[@]}" -c 'drop database lineup_open' >/dev/null
  echo "CLOUD_LINEUP_OPEN_FORWARD_ROLLBACK_OK migration=0251 refusals=4 widened=1 drained=1"
fi
if [[ "$cloud_max" > 0268 ]]; then
  # 0269 adds the Matrix Mac hold, its attribution table and replaces 0268's spend helper.  It is
  # peeled before 0268 (whose rollback drops the helper 0269 reads and the inert attribution
  # column), and reapplied after 0268.  Prove the up refuses over itself, the down refuses a
  # tampered current helper and an occupied attribution, restores 0268's helper byte for byte,
  # drops the function and table, and is repeatable.  The tamper clone is copied from the live
  # replayed database so the `spend helper changed` branch runs, not a missing-object branch.
  if "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0269_daily_cap_mac.sql" \
      >"$cloud_data/daily-cap-mac-twice.log" 2>&1; then
    echo "0269 applied over itself" >&2; exit 1
  fi
  grep -q "0269 apply refused: already applied or partial 0269 state" "$cloud_data/daily-cap-mac-twice.log" || {
    cat "$cloud_data/daily-cap-mac-twice.log" >&2; exit 1;
  }

  "${psql[@]}" -c 'create database daily_cap_mac_tamper template postgres'
  "${psql[@]}" -d daily_cap_mac_tamper -c "
    create or replace function atum_private.matrix_model_daily_spend(p_agent uuid,p_day date)
    returns jsonb language sql as \$function\$ select null::jsonb \$function\$" \
    >"$cloud_data/daily-cap-mac-tamper-setup.log" 2>&1 || {
      cat "$cloud_data/daily-cap-mac-tamper-setup.log" >&2; exit 1;
    }
  if "${psql[@]}" -d daily_cap_mac_tamper -1 \
      -f "$repo_root/supabase/rollbacks/0269_daily_cap_mac.down.sql" \
      >"$cloud_data/daily-cap-mac-tamper.log" 2>&1; then
    echo "0269 rollback overwrote a tampered helper" >&2; exit 1
  fi
  grep -q "unsafe_0269_rollback: spend helper changed" "$cloud_data/daily-cap-mac-tamper.log" || {
    cat "$cloud_data/daily-cap-mac-tamper.log" >&2; exit 1;
  }
  "${psql[@]}" -c 'drop database daily_cap_mac_tamper'

  "${psql[@]}" -c 'create database daily_cap_mac_occupied template postgres'
  "${psql[@]}" -d daily_cap_mac_occupied -c "
    select set_config('dmo.owner',atum.matrix_resolve_principal('https://daily-cap-mac-rollback.test/','OWNER')->>'principal',false);
    select set_config('dmo.agent',atum.matrix_assign_agent(current_setting('dmo.owner')::uuid,
      'https://daily-cap-mac-rollback.test/','daily-cap-mac-rollback','@daily-cap-mac-rollback:test')::text,false);
    select ledger.grant_promo(current_setting('dmo.owner')::uuid,1000000,'test-wallet','daily-cap-mac-occupied-wallet');
    select atum.matrix_model_hold(current_setting('dmo.owner')::uuid,current_setting('dmo.agent')::uuid,
      1000000,'daily-cap-mac-occupied-hold')" \
    >"$cloud_data/daily-cap-mac-occupied-setup.log" 2>&1 || {
      cat "$cloud_data/daily-cap-mac-occupied-setup.log" >&2; exit 1;
    }
  if "${psql[@]}" -d daily_cap_mac_occupied -1 \
      -f "$repo_root/supabase/rollbacks/0269_daily_cap_mac.down.sql" \
      >"$cloud_data/daily-cap-mac-occupied.log" 2>&1; then
    echo "0269 rollback discarded an attributed Mac hold" >&2; exit 1
  fi
  grep -q "0269 rollback refused: attributed Mac holds exist" "$cloud_data/daily-cap-mac-occupied.log" || {
    cat "$cloud_data/daily-cap-mac-occupied.log" >&2; exit 1;
  }
  "${psql[@]}" -c 'drop database daily_cap_mac_occupied'

  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0269_daily_cap_mac.down.sql" \
    >"$cloud_data/daily-cap-mac-rollback.log" 2>&1 || { cat "$cloud_data/daily-cap-mac-rollback.log" >&2; exit 1; }
  [[ "$("${psql[@]}" -Atc "select md5(prosrc) from pg_proc
      where oid='atum_private.matrix_model_daily_spend(uuid,date)'::regprocedure")" == ff566c7fe1787c19d8b2e83f647da3e0 ]] || {
    echo "0269 rollback did not restore 0268's spend helper" >&2; exit 1;
  }
  [[ "$("${psql[@]}" -Atc "select to_regclass('atum_private.matrix_model_usage_attributions') is null
      and to_regprocedure('atum.matrix_model_hold(uuid,uuid,bigint,text)') is null")" == t ]] || {
    echo "0269 rollback left the Mac hold or the attribution table" >&2; exit 1;
  }
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0269_daily_cap_mac.down.sql" \
    >"$cloud_data/daily-cap-mac-rollback-again.log" 2>&1 || { cat "$cloud_data/daily-cap-mac-rollback-again.log" >&2; exit 1; }
  echo "CLOUD_DAILY_CAP_MAC_PEEL_OK migration=0269 predecessor=0268 repeated=2"
fi
if [[ "$cloud_max" > 0267 ]]; then
  # 0268 adds the daily-spend helper, the Mac attribution column and the cloud cap authority, and
  # replaces three reviewed bodies (0234's reserve, 0158's model reserve, 0249's snapshot).  It is
  # peeled here, before 0249's rollback drops the snapshot and before 0234's rollback fences the
  # reserve, and goes back on after both are reapplied.  Prove the up refuses over itself, the
  # down refuses a tampered body and an attributed (occupied) Mac reservation, restores the three
  # predecessors byte for byte, and is repeatable.
  if "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0268_daily_cap_enforcement.sql" \
      >"$cloud_data/daily-cap-twice.log" 2>&1; then
    echo "0268 applied over itself" >&2; exit 1
  fi
  grep -q "0268 apply refused: already applied or partial 0268 state" "$cloud_data/daily-cap-twice.log" || {
    cat "$cloud_data/daily-cap-twice.log" >&2; exit 1;
  }

  "${psql[@]}" -c 'create database daily_cap_tamper template postgres'
  "${psql[@]}" -d daily_cap_tamper -c "
    create or replace function atum_private.matrix_model_destination_snapshot(p_owner uuid,p_agent uuid)
    returns jsonb language sql as \$function\$ select null::jsonb \$function\$" \
    >"$cloud_data/daily-cap-tamper-setup.log" 2>&1 || {
      cat "$cloud_data/daily-cap-tamper-setup.log" >&2; exit 1;
    }
  if "${psql[@]}" -d daily_cap_tamper -1 \
      -f "$repo_root/supabase/rollbacks/0268_daily_cap_enforcement.down.sql" \
      >"$cloud_data/daily-cap-tamper.log" 2>&1; then
    echo "0268 rollback overwrote a tampered body" >&2; exit 1
  fi
  grep -q "unsafe_0268_rollback" "$cloud_data/daily-cap-tamper.log" || {
    cat "$cloud_data/daily-cap-tamper.log" >&2; exit 1;
  }
  "${psql[@]}" -c 'drop database daily_cap_tamper'

  "${psql[@]}" -c 'create database daily_cap_occupied template postgres'
  "${psql[@]}" -d daily_cap_occupied -c "
    select set_config('dco.owner',atum.matrix_resolve_principal('https://daily-cap-rollback.test/','OWNER')->>'principal',false);
    select set_config('dco.agent',atum.matrix_assign_agent(current_setting('dco.owner')::uuid,
      'https://daily-cap-rollback.test/','daily-cap-rollback','@daily-cap-rollback:test')::text,false);
    insert into atum.owner_managed_grants(subject_id,issued_microcredits)
      values(current_setting('dco.owner')::uuid,0);
    insert into atum.owner_managed_reservations(id,grant_id,subject_id,status,quoted_microcredits,access_alias,
      alias_version,provider,provider_model,provider_price_book_version,rate_cache_hit_100_picodollars,
      rate_cache_miss_100_picodollars,rate_output_100_picodollars,max_aggregate_input_tokens,
      max_aggregate_output_tokens,max_provider_calls,max_aggregate_request_bytes,expires_at,agent_principal)
    select '26800000-0000-4000-8000-000000000001',g.id,g.subject_id,'dispatched',1000,'nhat-thuc','test',
      'deepseek','m','test',100,100,100,1000,100,1,1000,clock_timestamp()+interval '1 hour',
      current_setting('dco.agent')::uuid
    from atum.owner_managed_grants g where g.subject_id=current_setting('dco.owner')::uuid" \
    >"$cloud_data/daily-cap-occupied-setup.log" 2>&1 || {
      cat "$cloud_data/daily-cap-occupied-setup.log" >&2; exit 1;
    }
  if "${psql[@]}" -d daily_cap_occupied -1 \
      -f "$repo_root/supabase/rollbacks/0268_daily_cap_enforcement.down.sql" \
      >"$cloud_data/daily-cap-occupied.log" 2>&1; then
    echo "0268 rollback discarded an attributed Mac reservation" >&2; exit 1
  fi
  grep -q "0268 rollback refused: attributed Mac spend exists" "$cloud_data/daily-cap-occupied.log" || {
    cat "$cloud_data/daily-cap-occupied.log" >&2; exit 1;
  }
  "${psql[@]}" -c 'drop database daily_cap_occupied'

  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0268_daily_cap_enforcement.down.sql" \
    >"$cloud_data/daily-cap-rollback.log" 2>&1 || { cat "$cloud_data/daily-cap-rollback.log" >&2; exit 1; }
  for expected in \
    "atum.cloud_admission_reserve(uuid,uuid,jsonb,text,bigint,integer)=9b6097b50769295ae16eedb7dc102f32" \
    "atum.cloud_admission_model_reserve(uuid,text,text,bigint)=678ec2bee1e16971c402cc01728660a9" \
    "atum_private.matrix_model_destination_snapshot(uuid,uuid)=e206c644f565c0fdad820b796e6aaeba"; do
    signature="${expected%%=*}"; digest="${expected#*=}"
    actual="$("${psql[@]}" -Atc "select md5(prosrc) from pg_proc where oid='$signature'::regprocedure")"
    [[ "$actual" == "$digest" ]] || { echo "unexpected 0268 rollback hash for $signature: $actual" >&2; exit 1; }
  done
  [[ "$("${psql[@]}" -Atc "select to_regprocedure('atum_private.matrix_model_daily_spend(uuid,date)') is null
      and to_regprocedure('atum_private.matrix_model_daily_cap(uuid,uuid)') is null
      and to_regprocedure('atum_private.matrix_model_daily_cap_refusal(uuid,uuid,date)') is null
      and not exists(select 1 from information_schema.columns where table_schema='atum'
        and table_name='owner_managed_reservations' and column_name='agent_principal')")" == t ]] || {
    echo "0268 rollback left a helper or the attribution column" >&2; exit 1;
  }
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0268_daily_cap_enforcement.down.sql" \
    >"$cloud_data/daily-cap-rollback-again.log" 2>&1 || { cat "$cloud_data/daily-cap-rollback-again.log" >&2; exit 1; }
  echo "CLOUD_DAILY_CAP_ENFORCEMENT_PEEL_OK migration=0268 predecessors=0234/0158/0249 repeated=2"
fi
if [[ "$cloud_max" > 0248 ]]; then
  # 0249 (model-choice/1.3 destination record) adds three tables, a trigger on 0226's matrix_model_choices and five functions, all
  # dropped by its rollback.  Its suite already ran in the main pass above.  It is peeled before the 0242 and 0226 rollbacks below (the
  # trigger and the policy-digest foreign key sit on their tables) and goes back on after both are reapplied.  The up migration must
  # refuse to run over itself; the rollback must remove every object, refuse while an accepted Mac choice or cap exists, and a
  # repeated rollback is a no-op.
  if "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0249_model_destination_choice.sql" >"$cloud_data/model-destination-twice.log" 2>&1; then
    echo "0249 applied over itself" >&2; exit 1
  fi
  "${psql[@]}" -c 'create database model_destination_guard template postgres'
  "${psql[@]}" -d model_destination_guard -1 -f "$repo_root/scripts/cloud-file-test-fixture.sql" \
    >"$cloud_data/model-destination-guard-fixture.log" 2>&1 || { cat "$cloud_data/model-destination-guard-fixture.log" >&2; exit 1; }
  "${psql[@]}" -d model_destination_guard -c "update atum_private.cloud_dispatch_policy set aliases='[\"default\",\"nguyet-thuc\"]'::jsonb;
    insert into atum_private.matrix_model_destination_state(owner,agent,revision,daily_protons)
    select owner_principal,principal,1,5000 from atum.assistants order by created_at limit 1" \
    >"$cloud_data/model-destination-guard-state.log" 2>&1 || { cat "$cloud_data/model-destination-guard-state.log" >&2; exit 1; }
  if "${psql[@]}" -d model_destination_guard -1 -f "$repo_root/supabase/rollbacks/0249_model_destination_choice.down.sql" \
      >"$cloud_data/model-destination-guard.log" 2>&1; then
    echo "0249 rollback discarded an accepted daily cap" >&2; exit 1
  fi
  grep -q "0249 rollback refused" "$cloud_data/model-destination-guard.log" || { cat "$cloud_data/model-destination-guard.log" >&2; exit 1; }
  "${psql[@]}" -c 'drop database model_destination_guard'
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0249_model_destination_choice.down.sql" \
    >"$cloud_data/model-destination-rollback.log" 2>&1 || { cat "$cloud_data/model-destination-rollback.log" >&2; exit 1; }
  [[ "$("${psql[@]}" -Atc "select to_regclass('atum_private.matrix_model_destination_state') is null
      and to_regclass('atum_private.matrix_model_destination_choices') is null
      and to_regclass('atum_private.matrix_model_destination_requests') is null
      and to_regprocedure('atum.matrix_model_destination_read(uuid,uuid)') is null
      and to_regprocedure('atum.matrix_model_destination_write(uuid,uuid,jsonb)') is null
      and to_regprocedure('atum.matrix_model_daily_cap_write(uuid,uuid,jsonb)') is null
      and to_regprocedure('atum_private.matrix_model_destination_snapshot(uuid,uuid)') is null
      and to_regprocedure('atum_private.matrix_model_destination_gate(uuid,uuid,uuid,text,bigint)') is null
      and to_regprocedure('atum_private.matrix_model_destination_bump()') is null
      and not exists(select 1 from pg_trigger where tgname='matrix_model_destination_bump')
      and to_regclass('atum_private.matrix_model_choices') is not null")" == t ]] || {
    echo "0249 rollback left destination objects behind or touched 0226 state" >&2; exit 1;
  }
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0249_model_destination_choice.down.sql" \
    >"$cloud_data/model-destination-rollback-again.log" 2>&1 || { cat "$cloud_data/model-destination-rollback-again.log" >&2; exit 1; }
  echo "CLOUD_MODEL_DESTINATION_ROLLBACK_OK migration=0249"
fi
if [[ "$cloud_max" > 0289 ]]; then
  # 0290 (full-power Google) replaces five 0241 bodies, each md5-pinned to the body it replaces.  Its proofs run first, while it is applied:
  # the Shell's real Google authority against the real SQL (the scope bytes SQL validates, the controller mint the Shell's parser accepts,
  # no latch, no grant rewrite), then the operational rollback.  The up migration must refuse to run over itself; the rollback must refuse
  # a tampered body and a connection holding the full scope set, restore 0241's five bodies byte for byte, and a repeated rollback is a
  # no-op.  0290 is peeled before everything it sits on and goes back on in the 0241 reapply block below.
  "${psql[@]}" -c 'create database google_full_power_seam template postgres'
  ATUM_GOOGLE_FULL_POWER_PROOF_DATABASE_URL="postgresql://$(id -un)@127.0.0.1:$cloud_port/google_full_power_seam" \
    "${ATUM_DRIVE_TEST_NODE:-node}" --experimental-strip-types --no-warnings "$repo_root/scripts/matrix-authority/google-full-power-seam.mjs"
  if "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0290_google_full_power.sql" >"$cloud_data/google-full-power-twice.log" 2>&1; then
    echo "0290 applied over itself" >&2; exit 1
  fi
  grep -q "0290 refused" "$cloud_data/google-full-power-twice.log" || { cat "$cloud_data/google-full-power-twice.log" >&2; exit 1; }
  "${psql[@]}" -c 'create database google_tamper template postgres'
  "${psql[@]}" -d google_tamper -c "create or replace function atum_private.google_route_state(p_owner uuid,p_agent uuid) returns text language sql as \$\$ select 'eligible'::text \$\$"
  if "${psql[@]}" -d google_tamper -1 -f "$repo_root/supabase/rollbacks/0290_google_full_power.down.sql" >"$cloud_data/google-full-power-tamper.log" 2>&1; then
    echo "0290 rollback overwrote a tampered body" >&2; exit 1
  fi
  grep -q "unsafe_0290_rollback" "$cloud_data/google-full-power-tamper.log" || { cat "$cloud_data/google-full-power-tamper.log" >&2; exit 1; }
  "${psql[@]}" -c 'drop database google_tamper'
  "${psql[@]}" -c 'create database google_connected template postgres'
  "${psql[@]}" -d google_connected <<'SQL' >"$cloud_data/google-full-power-connected-setup.log" 2>&1 || { cat "$cloud_data/google-full-power-connected-setup.log" >&2; exit 1; }
insert into atum_private.google_connections(owner,revision,state,refresh_ciphertext,key_version,scopes,connected_at)
  select (atum.matrix_resolve_principal('https://authority.test/','GOOGLEROLLBACK')->>'principal')::uuid,1,'ready',
    'v1.'||repeat('A',16)||'.'||repeat('B',22)||'.'||repeat('C',32),1,
    array['openid','https://www.googleapis.com/auth/userinfo.email','https://www.googleapis.com/auth/gmail.readonly',
      'https://www.googleapis.com/auth/gmail.send','https://www.googleapis.com/auth/calendar.calendarlist.readonly',
      'https://www.googleapis.com/auth/calendar.events','https://www.googleapis.com/auth/drive.readonly',
      'https://www.googleapis.com/auth/gmail.modify','https://www.googleapis.com/auth/calendar','https://www.googleapis.com/auth/drive',
      'https://www.googleapis.com/auth/contacts.readonly','https://www.googleapis.com/auth/spreadsheets',
      'https://www.googleapis.com/auth/documents'],clock_timestamp();
SQL
  if "${psql[@]}" -d google_connected -1 -f "$repo_root/supabase/rollbacks/0290_google_full_power.down.sql" >"$cloud_data/google-full-power-connected.log" 2>&1; then
    echo "0290 rollback ran over a connection holding the full scope set" >&2; exit 1
  fi
  grep -q "unsafe_0290_rollback" "$cloud_data/google-full-power-connected.log" || { cat "$cloud_data/google-full-power-connected.log" >&2; exit 1; }
  "${psql[@]}" -c 'drop database google_connected'
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0290_google_full_power.down.sql" \
    >"$cloud_data/google-full-power-rollback.log" 2>&1 || { cat "$cloud_data/google-full-power-rollback.log" >&2; exit 1; }
  for expected in \
    "atum_private.google_main_agent(uuid,uuid)=d0bfab115f3efc7ffe25173ff7093403" \
    "atum_private.google_scopes_valid(text[])=65ba727b37566d994605e87f4fd5f549" \
    "atum_private.google_route_state(uuid,uuid)=d651a08517d13ec4e86339e563084699" \
    "atum.google_controller_token_prepare(uuid,text,jsonb)=819ff383cc9684388b48f281aaaa7ded" \
    "atum.google_controller_token_confirm(uuid,text,jsonb,bigint)=6a0ca74c7c523db800d306b81eaf1d8e"; do
    signature="${expected%%=*}"; digest="${expected#*=}"
    actual="$("${psql[@]}" -Atc "select md5(prosrc) from pg_proc where oid='$signature'::regprocedure")"
    [[ "$actual" == "$digest" ]] || { echo "unexpected 0290 rollback hash for $signature: $actual" >&2; exit 1; }
  done
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0290_google_full_power.down.sql" \
    >"$cloud_data/google-full-power-rollback-again.log" 2>&1 || { cat "$cloud_data/google-full-power-rollback-again.log" >&2; exit 1; }
  # With 0290 rolled back the seven-scope set is valid again.  A connection holding it makes the up migration refuse: the table CHECK
  # would reject that row's next update under the thirteen-scope set.
  "${psql[@]}" -c 'create database google_legacy_connection template postgres'
  "${psql[@]}" -d google_legacy_connection <<'SQL' >"$cloud_data/google-full-power-legacy-setup.log" 2>&1 || { cat "$cloud_data/google-full-power-legacy-setup.log" >&2; exit 1; }
insert into atum_private.google_connections(owner,revision,state,refresh_ciphertext,key_version,scopes,connected_at)
  select (atum.matrix_resolve_principal('https://authority.test/','GOOGLELEGACY')->>'principal')::uuid,1,'ready',
    'v1.'||repeat('A',16)||'.'||repeat('B',22)||'.'||repeat('C',32),1,
    array['openid','https://www.googleapis.com/auth/userinfo.email','https://www.googleapis.com/auth/gmail.readonly',
      'https://www.googleapis.com/auth/gmail.send','https://www.googleapis.com/auth/calendar.calendarlist.readonly',
      'https://www.googleapis.com/auth/calendar.events','https://www.googleapis.com/auth/drive.readonly'],clock_timestamp();
SQL
  if "${psql[@]}" -d google_legacy_connection -1 -f "$repo_root/supabase/migrations/0290_google_full_power.sql" >"$cloud_data/google-full-power-legacy.log" 2>&1; then
    echo "0290 applied over a former seven-scope connection" >&2; exit 1
  fi
  grep -q "0290 refused: a Google connection holding the former seven scopes" "$cloud_data/google-full-power-legacy.log" || { cat "$cloud_data/google-full-power-legacy.log" >&2; exit 1; }
  "${psql[@]}" -c 'drop database google_legacy_connection'
  echo "CLOUD_GOOGLE_FULL_POWER_ROLLBACK_OK migration=0290"
fi
if [[ "$cloud_max" > 0242 ]]; then
  # R8 (0243) replaces only the 0238 inventory body, and 0238's rollback refuses while the inventory is not its own body, so 0243 is
  # peeled first and goes back on last (below).  The up migration must refuse to run over itself, the rollback must refuse a tampered
  # body, restore 0238's body byte for byte (production's), and a repeated rollback is a no-op.
  if "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0243_busy_needs_live_term.sql" >"$cloud_data/busy-live-term-twice.log" 2>&1; then
    echo "0243 applied over itself" >&2; exit 1
  fi
  grep -q "0243 refused" "$cloud_data/busy-live-term-twice.log" || { cat "$cloud_data/busy-live-term-twice.log" >&2; exit 1; }
  "${psql[@]}" -c 'create database busy_live_term_tamper template postgres'
  "${psql[@]}" -d busy_live_term_tamper -c "create or replace function atum_private.matrix_execution_inventory(p_owner uuid,p_agent uuid) returns table(destination text,executor uuid,eligible boolean,stable boolean,activity text,observed_at timestamptz,unavailable_state text,unavailable_reason text) language sql as \$\$ select null::text,null::uuid,null::boolean,null::boolean,null::text,null::timestamptz,null::text,null::text where false \$\$"
  if "${psql[@]}" -d busy_live_term_tamper -1 -f "$repo_root/supabase/rollbacks/0243_busy_needs_live_term.down.sql" >"$cloud_data/busy-live-term-tamper.log" 2>&1; then
    echo "0243 rollback overwrote a tampered body" >&2; exit 1
  fi
  grep -q "unsafe_0243_rollback" "$cloud_data/busy-live-term-tamper.log" || { cat "$cloud_data/busy-live-term-tamper.log" >&2; exit 1; }
  "${psql[@]}" -c 'drop database busy_live_term_tamper'
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0243_busy_needs_live_term.down.sql" \
    >"$cloud_data/busy-live-term-rollback.log" 2>&1 || { cat "$cloud_data/busy-live-term-rollback.log" >&2; exit 1; }
  actual="$("${psql[@]}" -Atc "select md5(prosrc) from pg_proc where oid='atum_private.matrix_execution_inventory(uuid,uuid)'::regprocedure")"
  [[ "$actual" == ffdff58ae63037d7163a5d34546ffcd0 ]] || { echo "unexpected 0243 rollback hash for the inventory: $actual" >&2; exit 1; }
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0243_busy_needs_live_term.down.sql" \
    >"$cloud_data/busy-live-term-rollback-again.log" 2>&1 || { cat "$cloud_data/busy-live-term-rollback-again.log" >&2; exit 1; }
  echo "CLOUD_BUSY_LIVE_TERM_ROLLBACK_OK migration=0243"
fi
if [[ "$cloud_max" > 0241 ]]; then
  "${psql[@]}" -c 'create database model_lineup_rollback_guard template postgres'
  rollback_guard_psql=("$pg_bin/psql" -X -q -h 127.0.0.1 -p "$cloud_port" -d model_lineup_rollback_guard -v ON_ERROR_STOP=1)
  "${rollback_guard_psql[@]}" -1 -f "$repo_root/scripts/cloud-file-test-fixture.sql" \
    >"$cloud_data/model-lineup-rollback-guard-fixture.log" 2>&1 || {
      cat "$cloud_data/model-lineup-rollback-guard-fixture.log" >&2; exit 1;
    }
  "${rollback_guard_psql[@]}" -c "update atum_private.cloud_model_grants
      set model_alias='nhat-thuc',model_choice='nhat-thuc',aliases='[\"nhat-thuc\"]'::jsonb,
        model_context_tokens=120000,model_output_tokens=16384,
        model_max_turn_micro_protons=19626624000" \
    >"$cloud_data/model-lineup-rollback-guard-state.log" 2>&1 || {
      cat "$cloud_data/model-lineup-rollback-guard-state.log" >&2; exit 1;
    }
  if "${rollback_guard_psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0242_managed_model_lineup_policy.down.sql" \
      >"$cloud_data/model-lineup-rollback-guard.log" 2>&1; then
    echo "0242 rollback accepted a live non-default grant" >&2; exit 1
  fi
  if ! grep -q '0242 rollback refused: accepted model state exists' "$cloud_data/model-lineup-rollback-guard.log"; then
    cat "$cloud_data/model-lineup-rollback-guard.log" >&2; exit 1
  fi
  "${psql[@]}" -c 'drop database model_lineup_rollback_guard'
  echo "CLOUD_MODEL_LINEUP_ROLLBACK_GUARD_OK live_non_default_grant=refused"
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0242_managed_model_lineup_policy.down.sql" \
    >"$cloud_data/model-lineup-rollback.log" 2>&1 || {
      cat "$cloud_data/model-lineup-rollback.log" >&2; exit 1;
    }
  [[ "$("${psql[@]}" -Atc "select policy_version||':'||policy_digest from atum_private.matrix_model_policy where singleton")" \
      == "2026-10-13.1:53c77b31c774170dddd8f94561651d786dced5b0d7b743d9fb92d3f68b6d4e03" ]] || {
    echo "0242 rollback did not restore the predecessor policy" >&2; exit 1;
  }
  [[ "$("${psql[@]}" -Atc "select jsonb_agg(alias order by sort_order) from atum_private.matrix_model_catalog")" \
      == '["nguyet-thuc", "gemini", "glm", "muse", "sonnet"]' ]] || {
    echo "0242 rollback did not restore the predecessor catalogue" >&2; exit 1;
  }
  # 0226 now asserts the two-model 0242 state and runs in the main pass above,
  # as CI's integration job runs it; the rollback proof is the restored policy and catalogue.
  echo "CLOUD_MODEL_LINEUP_ROLLBACK_OK migration=0242"
fi
if [[ "$cloud_max" > 0240 ]]; then
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0241_google_connection_provider.down.sql" \
    >"$cloud_data/google-provider-rollback.log" 2>&1 || {
      cat "$cloud_data/google-provider-rollback.log" >&2; exit 1;
    }
  [[ "$("${psql[@]}" -Atc "select to_regprocedure('atum.google_connection_status(uuid)') is null")" == t ]] || {
    echo "0241 rollback left Google provider API installed" >&2; exit 1;
  }
  for expected in \
    "atum_private.matrix_model_apply_grant(jsonb,uuid)=e8467ab8007b983702b1e01fe332687f" \
    "atum.cloud_model_grant_check(text,uuid,text)=9e5b8e33fd369e1ee99bac60802a8eca"; do
    signature="${expected%%=*}"; digest="${expected#*=}"
    actual="$("${psql[@]}" -Atc "select md5(prosrc) from pg_proc where oid='$signature'::regprocedure")"
    [[ "$actual" == "$digest" ]] || {
      echo "unexpected 0241 rollback hash for $signature: $actual" >&2; exit 1;
    }
  done
  echo "CLOUD_GOOGLE_PROVIDER_ROLLBACK_OK migration=0241"
fi
if [[ "$cloud_max" > 0239 ]]; then
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0240_cloud_access_status_provider.down.sql" \
    >"$cloud_data/access-provider-rollback.log" 2>&1 || {
      cat "$cloud_data/access-provider-rollback.log" >&2; exit 1;
    }
  [[ "$("${psql[@]}" -Atc "select to_regprocedure('atum.cloud_controller_access(uuid,text,uuid,jsonb)') is null")" == t ]] || {
    echo "0240 rollback left access provider API installed" >&2; exit 1;
  }
  for expected in \
    "atum_private.cloud_agent_outbox_ref_valid(jsonb,uuid,uuid)=0d311f849d3d41737117b11cdbd6d6a1" \
    "atum_private.cloud_controller_session_begin_cloud(uuid,uuid,text,text)=1a4534c8dbf6aec380e419e04e6b4fdb" \
    "atum.cloud_controller_session_finish(uuid,uuid,text,uuid,text,timestamptz)=60d66e828d5710196faee5369747b245"; do
    signature="${expected%%=*}"; digest="${expected#*=}"
    actual="$("${psql[@]}" -Atc "select md5(prosrc) from pg_proc where oid='$signature'::regprocedure")"
    [[ "$actual" == "$digest" ]] || {
      echo "unexpected 0240 rollback hash for $signature: $actual" >&2; exit 1;
    }
  done
  echo "CLOUD_ACCESS_PROVIDER_ROLLBACK_OK migration=0240"
fi
if [[ "$cloud_max" > 0238 ]]; then
  # R3 cloud requeue (0239) replaces 0238 bodies, so peel it before R5.
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0239_cloud_agent_requeue.down.sql" \
    >"$cloud_data/requeue-rollback.log" 2>&1 || {
      cat "$cloud_data/requeue-rollback.log" >&2; exit 1;
    }
  [[ "$("${psql[@]}" -Atc "select to_regclass('atum_private.cloud_requeues') is null")" == t ]] || {
    echo "0239 rollback left cloud requeue authority installed" >&2; exit 1;
  }
  echo "CLOUD_REQUEUE_ROLLBACK_OK migration=0239"
fi
if [[ "$cloud_max" > 0237 ]]; then
  # After 0239 is peeled, R5 (0238) is peeled so every inherited rollback stack below runs on the state it was
  # written for (the bodies 0235's rollback guards are 0235's again), and it goes back on after the last of them.
  # The up migration must refuse to run over itself, the rollback must refuse a tampered body, restore the six
  # reviewed bodies byte for byte (they are production's on 2026-10-17), keep its two audit artifacts and drop the
  # rest, and a repeated rollback is a no-op.
  if "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0238_r5_platform_hardening.sql" >"$cloud_data/hardening-twice.log" 2>&1; then
    echo "0238 applied over itself" >&2; exit 1
  fi
  grep -q "0238 refused" "$cloud_data/hardening-twice.log" || { cat "$cloud_data/hardening-twice.log" >&2; exit 1; }
  "${psql[@]}" -c 'create database hardening_tamper template postgres'
  "${psql[@]}" -d hardening_tamper -c "create or replace function atum_private.matrix_execution_desired(p_owner uuid,p_agent uuid) returns table(destination text,executor uuid) language sql as \$\$ select null::text,null::uuid where false \$\$"
  if "${psql[@]}" -d hardening_tamper -1 -f "$repo_root/supabase/rollbacks/0238_r5_platform_hardening.down.sql" >"$cloud_data/hardening-tamper.log" 2>&1; then
    echo "0238 rollback overwrote a tampered body" >&2; exit 1
  fi
  grep -q "unsafe_0238_rollback" "$cloud_data/hardening-tamper.log" || { cat "$cloud_data/hardening-tamper.log" >&2; exit 1; }
  "${psql[@]}" -c 'drop database hardening_tamper'
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0238_r5_platform_hardening.down.sql" \
    >"$cloud_data/hardening-rollback.log" 2>&1 || { cat "$cloud_data/hardening-rollback.log" >&2; exit 1; }
  for expected in \
    "atum_private.matrix_execution_inventory(uuid,uuid)=6bbd02ebc9172e12562a7906d379fc78" \
    "atum_private.matrix_execution_desired(uuid,uuid)=9f4e454a44b4253912597828690a3d38" \
    "atum_private.matrix_execution_policy_lease_gate(uuid,uuid,uuid,jsonb,jsonb)=e893a9678cf2a8ebccad30cc3a6215ed" \
    "atum.matrix_execution_policy_write(uuid,uuid,jsonb)=e5969667f99c343aecc5d23b0cbe1621" \
    "atum.cloud_controller_invocation_pre_0224(uuid,jsonb)=d3f8b91a14756c07cf68d81507a259fe" \
    "atum_private.cloud_occurrence_complete(uuid,uuid,text,integer)=b5cebfd1e16465faf5e6e5b1f3eba755"; do
    signature="${expected%%=*}"; digest="${expected#*=}"
    actual="$("${psql[@]}" -Atc "select md5(prosrc) from pg_proc where oid='$signature'::regprocedure")"
    [[ "$actual" == "$digest" ]] || { echo "unexpected 0238 rollback hash for $signature: $actual" >&2; exit 1; }
  done
  [[ "$("${psql[@]}" -Atc "select to_regprocedure('atum.cloud_watchdog_run(boolean)') is null and to_regprocedure('atum.matrix_execution_policy_off(uuid,uuid,jsonb)') is null and to_regprocedure('atum_private.cloud_admission_settle_outcome(uuid,text,jsonb,integer,text)') is null and to_regprocedure('atum_private.cloud_watchdog_release_turn(uuid,uuid)') is null and to_regprocedure('atum_private.cloud_holder_idle_since(uuid,uuid,uuid)') is null and to_regprocedure('atum_private.cloud_answer_published(uuid)') is null and to_regprocedure('atum_private.matrix_cloud_turn_in_flight(uuid,timestamptz)') is null and to_regclass('atum_private.matrix_failover_policy') is null and to_regclass('atum_private.matrix_watchdog_holds') is null and to_regclass('atum_private.cloud_agent_outbox_agent_recent') is null and not exists(select 1 from information_schema.columns where table_schema='atum_private' and table_name='matrix_lease_attempts' and column_name='eligible_since')")" == t ]] || {
    echo "0238 rollback left objects installed" >&2; exit 1;
  }
  [[ "$("${psql[@]}" -Atc "select to_regclass('atum_private.matrix_watchdog_events') is not null and exists(select 1 from information_schema.columns where table_schema='atum' and table_name='cloud_admission_reservations' and column_name='settled_outcome')")" == t ]] || {
    echo "0238 rollback dropped an audit artifact" >&2; exit 1;
  }
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0238_r5_platform_hardening.down.sql" \
    >"$cloud_data/hardening-rollback-again.log" 2>&1 || { cat "$cloud_data/hardening-rollback-again.log" >&2; exit 1; }
  echo "CLOUD_HARDENING_ROLLBACK_OK migration=0238"
fi
if [[ "$cloud_max" > 0236 ]]; then
  # R3 Mac requeue (0237) replaces a body that 0235's rollback fences.
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0237_matrix_requeue.down.sql" \
    >"$cloud_data/matrix-requeue-rollback.log" 2>&1 || {
      cat "$cloud_data/matrix-requeue-rollback.log" >&2; exit 1;
    }
  [[ "$("${psql[@]}" -Atc "select count(*)=0 from pg_attribute where attrelid='atum.matrix_invocations'::regclass and attname in ('requeues','resume_effect','resume_tools') and not attisdropped")" == t ]] || {
    echo "0237 rollback left invocation requeue columns installed" >&2; exit 1;
  }
  echo "CLOUD_MATRIX_REQUEUE_ROLLBACK_OK migration=0237"
fi
if [[ "$cloud_max" > 0235 ]]; then
  # R7 cloud health (0236) wraps the 0226 invocation authority.
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0236_cloud_health.down.sql" \
    >"$cloud_data/cloud-health-rollback.log" 2>&1 || {
      cat "$cloud_data/cloud-health-rollback.log" >&2; exit 1;
    }
  [[ "$("${psql[@]}" -Atc "select to_regprocedure('atum.cloud_health()') is null")" == t ]] || {
    echo "0236 rollback left cloud health authority installed" >&2; exit 1;
  }
  echo "CLOUD_HEALTH_ROLLBACK_OK migration=0236"
fi
if [[ "$cloud_max" > 0233 ]]; then
  # 0234 replaces two admission bodies. Its rollback must restore 0215's reserve and 0158's close
  # byte for byte (the md5s its own guards pin) and drop its column, and the migration must then
  # reapply cleanly and pass its suite and the admission suites whose behaviour it must keep.
  # This block runs BEFORE 0235 is peeled below, so 0183 and 0234 (which both assume 0235's read-only
  # entitlement and expiry sweep) run on the tree they are written for. 0234 stays applied while the older
  # rollback stacks run, exactly as on its own branch.
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0234_cloud_paid_access_funding.down.sql" \
    >"$cloud_data/paid-access-funding-rollback.log" 2>&1 || {
      cat "$cloud_data/paid-access-funding-rollback.log" >&2; exit 1;
    }
  for expected in \
    "atum.cloud_admission_reserve(uuid,uuid,jsonb,text,bigint,integer)=68059cc60474b24daf36090e52dc1cfb" \
    "atum_private.cloud_admission_close(atum.cloud_admission_reservations,text,text,bigint,integer)=719baa3b782b64db960d06410c352280"; do
    signature="${expected%%=*}"; digest="${expected#*=}"
    actual="$("${psql[@]}" -Atc "select md5(prosrc) from pg_proc where oid='$signature'::regprocedure")"
    [[ "$actual" == "$digest" ]] || { echo "unexpected 0234 rollback hash for $signature: $actual" >&2; exit 1; }
  done
  [[ "$("${psql[@]}" -Atc "select not exists(select 1 from information_schema.columns where table_schema='atum' and table_name='cloud_admission_reservations' and column_name='compute_funding')")" == t ]] || {
    echo "0234 rollback left its column behind" >&2; exit 1;
  }
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0234_cloud_paid_access_funding.sql" \
    >"$cloud_data/paid-access-funding-reapply.log" 2>&1 || {
      cat "$cloud_data/paid-access-funding-reapply.log" >&2; exit 1;
    }
  for test_file in "$repo_root/supabase/tests/0158_cloud_admission.test.sql" \
    "$repo_root/supabase/tests/0183_cloud_trial_expiry.test.sql" \
    "$repo_root/supabase/tests/0215_cloud_admission_busy.test.sql" \
    "$repo_root/supabase/tests/0217_cloud_admission_settlement.test.sql" \
    "$repo_root/supabase/tests/0234_cloud_paid_access_funding.test.sql"; do
    "${psql[@]}" -At -f "$test_file" >"$cloud_data/paid-access-funding-reapply-tap.log" 2>&1 || {
      cat "$cloud_data/paid-access-funding-reapply-tap.log" >&2; exit 1;
    }
    if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' "$cloud_data/paid-access-funding-reapply-tap.log"; then
      cat "$cloud_data/paid-access-funding-reapply-tap.log" >&2; exit 1
    fi
    if ! awk '/^ok [0-9]+/ { tests++ } END { exit !(tests>0) }' "$cloud_data/paid-access-funding-reapply-tap.log"; then
      echo "No executed assertions: $test_file" >&2; exit 1
    fi
  done
  echo "CLOUD_PAID_ACCESS_FUNDING_ROLLBACK_REAPPLY_OK migration=0234 predecessor=0232"
fi
if [[ "$cloud_max" > 0234 ]]; then
  # R2 (0235) is peeled first, newest first: the inherited rollback stacks below run on the state they were
  # written for, and 0235 is reapplied (with its tests) after the last of them. The up migration must refuse
  # to run over itself, the rollback must restore the thirteen reviewed bodies byte for byte (they are production's
  # on 2026-10-17), a repeated rollback is a no-op, and a tampered body is never overwritten.
  if "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0235_rotation_safe_leases.sql" >"$cloud_data/rotation-twice.log" 2>&1; then
    echo "0235 applied over itself" >&2; exit 1
  fi
  grep -q "0235 refused" "$cloud_data/rotation-twice.log" || { cat "$cloud_data/rotation-twice.log" >&2; exit 1; }
  # A tampered body is never overwritten: prove it on a copy, while 0235 is still applied.
  "${psql[@]}" -c 'create database rotation_tamper template postgres'
  "${psql[@]}" -d rotation_tamper -c "create or replace function atum_private.matrix_execution_destination(p_owner uuid,p_agent uuid,p_executor uuid) returns text language sql as \$\$ select null::text \$\$"
  if "${psql[@]}" -d rotation_tamper -1 -f "$repo_root/supabase/rollbacks/0235_rotation_safe_leases.down.sql" >"$cloud_data/rotation-tamper.log" 2>&1; then
    echo "0235 rollback overwrote a tampered body" >&2; exit 1
  fi
  grep -q "unsafe_0235_rollback" "$cloud_data/rotation-tamper.log" || { cat "$cloud_data/rotation-tamper.log" >&2; exit 1; }
  "${psql[@]}" -c 'drop database rotation_tamper'
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0235_rotation_safe_leases.down.sql" \
    >"$cloud_data/rotation-rollback.log" 2>&1 || { cat "$cloud_data/rotation-rollback.log" >&2; exit 1; }
  for expected in \
    "atum.cloud_entitlement(uuid)=1253966821a8609690763a29c6d035bf" \
    "atum_private.cloud_admission_expire_owner(uuid,integer)=f816993686b92d36c2d5e7402bd0953e" \
    "atum_private.matrix_execution_destination(uuid,uuid,uuid)=7aac3ada02db775e0a43047277aa4eac" \
    "atum_private.matrix_execution_inventory(uuid,uuid)=39a090dc2d5abe468f92a1079e60482d" \
    "atum_private.matrix_execution_policy_lease_gate(uuid,uuid,uuid,jsonb,jsonb)=22fe05cf6d5bbbdd037b16d408082520" \
    "atum.cloud_controller_lease(uuid,jsonb)=42a40764ffaecaf796c8655123bfb7c5" \
    "atum.matrix_execution_status(uuid,uuid)=52074673910feebf424427995c9241bb" \
    "atum_private.cloud_controller_lease_inner(uuid,jsonb)=a0a7ced681929f6ba7126f91ea8c7225" \
    "atum_private.matrix_executor_lease_selected(uuid,jsonb,boolean,jsonb)=e9e1278714f4a936523693b32db95145" \
    "atum.matrix_participant_invocation(uuid,jsonb,uuid,uuid)=ad765d515dd6853ff6afb4ef2293797d" \
    "atum_private.cloud_model_grant_check_pre_0226(text,uuid,text)=3c89ae8a14294f881d52d325d93a1b3e" \
    "atum.cloud_controller_room_cursors(uuid,text,uuid,jsonb)=d685d82537c6f9e41bdf56db7b0f2c17" \
    "atum.cloud_file_status(uuid)=ab008025831037b592760db7b33f5726"; do
    signature="${expected%%=*}"; digest="${expected#*=}"
    actual="$("${psql[@]}" -Atc "select md5(prosrc) from pg_proc where oid='$signature'::regprocedure")"
    [[ "$actual" == "$digest" ]] || { echo "unexpected 0235 rollback hash for $signature: $actual" >&2; exit 1; }
  done
  [[ "$("${psql[@]}" -Atc "select to_regprocedure('atum_private.matrix_executor_serving(text,text,timestamptz,timestamptz,timestamptz)') is null and to_regprocedure('atum_private.cloud_trial_expire_ended(uuid)') is null")" == t ]] || {
    echo "0235 rollback left its helpers installed" >&2; exit 1;
  }
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0235_rotation_safe_leases.down.sql" \
    >"$cloud_data/rotation-rollback-again.log" 2>&1 || { cat "$cloud_data/rotation-rollback-again.log" >&2; exit 1; }
  echo "CLOUD_ROTATION_ROLLBACK_OK migration=0235"
fi
if [[ "$cloud_max" > 0231 ]]; then
  "$pg_bin/psql" -X -q -h 127.0.0.1 -p "$cloud_port" -d postgres -v ON_ERROR_STOP=1 -1 \
    -f "$repo_root/supabase/rollbacks/0232_team_space_project_brief.down.sql" \
    >"$cloud_data/project-brief-rollback.log" 2>&1 || {
      cat "$cloud_data/project-brief-rollback.log" >&2; exit 1;
    }
  [[ "$("${psql[@]}" -Atc "select to_regprocedure('atum.company_project_brief_read(uuid,uuid,uuid)') is null")" == t ]] || {
    echo "0232 rollback left project brief API installed" >&2; exit 1;
  }
  echo "CLOUD_PROJECT_BRIEF_ROLLBACK_OK migration=0232"
fi
if [[ "$cloud_max" > 0230 ]]; then
  "$pg_bin/psql" -X -q -h 127.0.0.1 -p "$cloud_port" -d postgres -v ON_ERROR_STOP=1 -1 \
    -f "$repo_root/supabase/rollbacks/0231_team_space_project_reader.down.sql" \
    >"$cloud_data/project-reader-rollback.log" 2>&1 || {
      cat "$cloud_data/project-reader-rollback.log" >&2; exit 1;
    }
  [[ "$("${psql[@]}" -Atc "select to_regprocedure('atum.company_project_reader_status_read(uuid,uuid,uuid)') is null")" == t ]] || {
    echo "0231 rollback left project reader API installed" >&2; exit 1;
  }
  echo "CLOUD_PROJECT_READER_ROLLBACK_OK migration=0231"
fi
if [[ "$cloud_max" > 0252 ]]; then
  # 0253 (the brief ON by default) turns the seed gate ON, replaces 0250's ensure_default_routines body with a locale-aware one and
  # adds two private functions. Its rollback must put the gate back OFF and the 0250 body back, never touch a routine or a receipt, and
  # be repeatable. It is peeled first (before 0252 and 0250) and goes back on after both.
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0253_default_brief_on.down.sql" \
    >"$cloud_data/default-brief-rollback.log" 2>&1 || { cat "$cloud_data/default-brief-rollback.log" >&2; exit 1; }
  [[ "$("${psql[@]}" -Atc "select to_regprocedure('atum_private.hoi_tham_instruction(text)') is null and to_regprocedure('atum_private.agent_routine_seed_backfill(integer)') is null and to_regprocedure('atum_private.ensure_default_routines(uuid)') is not null and position('v_title constant text' in pg_get_functiondef('atum_private.ensure_default_routines(uuid)'::regprocedure))>0 and not (select enabled from atum_private.agent_routine_seed_settings where seed_key='hoi_tham' and agent is null)")" == t ]] || {
    echo "0253 rollback left its surface behind or did not restore 0250" >&2; exit 1;
  }
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0253_default_brief_on.down.sql" \
    >"$cloud_data/default-brief-rollback-again.log" 2>&1 || { cat "$cloud_data/default-brief-rollback-again.log" >&2; exit 1; }
  echo "CLOUD_DEFAULT_BRIEF_ROLLBACK_OK migration=0253"
fi
if [[ "$cloud_max" > 0251 ]]; then
  # 0252 (routine import) adds two private tables, three functions and one trigger over 0230/0250 and replaces no body. Its
  # rollback must refuse while an import receipt exists (the record of which old jobs became which routines), then drop
  # exactly its own surface and be repeatable. It is peeled before 0250 and goes back on right after it.
  "${psql[@]}" -c 'create database routine_import_occupied template postgres'
  "$pg_bin/psql" -X -q -h 127.0.0.1 -p "$cloud_port" -d routine_import_occupied -v ON_ERROR_STOP=1 -1 \
    -f "$repo_root/scripts/cloud-file-test-fixture.sql" >"$cloud_data/routine-import-occupied-fixture.log" 2>&1 || { cat "$cloud_data/routine-import-occupied-fixture.log" >&2; exit 1; }
  "$pg_bin/psql" -X -q -h 127.0.0.1 -p "$cloud_port" -d routine_import_occupied -v ON_ERROR_STOP=1 -c \
    "insert into atum_private.agent_routine_imports(agent,owner,assistant,home_generation,request) select a.principal,a.owner_principal,a.id,1,gen_random_uuid() from atum.assistants a limit 1"
  [[ "$("$pg_bin/psql" -X -At -h 127.0.0.1 -p "$cloud_port" -d routine_import_occupied -c 'select count(*) from atum_private.agent_routine_imports')" == 1 ]] || { echo "0252 occupied fixture has no receipt" >&2; exit 1; }
  if "$pg_bin/psql" -X -q -h 127.0.0.1 -p "$cloud_port" -d routine_import_occupied -v ON_ERROR_STOP=1 -1 \
    -f "$repo_root/supabase/rollbacks/0252_agent_routine_import.down.sql" >"$cloud_data/routine-import-occupied.log" 2>&1; then
    echo "0252 rollback discarded an import receipt" >&2; exit 1
  fi
  grep -q "0252 rollback refused: import receipts exist" "$cloud_data/routine-import-occupied.log" || { cat "$cloud_data/routine-import-occupied.log" >&2; exit 1; }
  "${psql[@]}" -c 'drop database routine_import_occupied'
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0252_agent_routine_import.down.sql" \
    >"$cloud_data/routine-import-rollback.log" 2>&1 || { cat "$cloud_data/routine-import-rollback.log" >&2; exit 1; }
  [[ "$("${psql[@]}" -Atc "select to_regclass('atum_private.agent_routine_imports') is null and to_regclass('atum_private.agent_routine_import_items') is null and to_regprocedure('atum.cloud_controller_agent_routine_import(uuid,uuid,text,jsonb)') is null and to_regprocedure('atum_private.agent_routine_import_enable_on_clear()') is null and not exists(select 1 from pg_trigger where tgname='agent_routine_import_after_inventory') and to_regprocedure('atum.cloud_controller_agent_routine_command(uuid,uuid,text,jsonb)') is not null and exists(select 1 from pg_trigger where tgname='agent_routine_seed_after_inventory')")" == t ]] || {
    echo "0252 rollback left its surface behind or touched 0250" >&2; exit 1;
  }
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0252_agent_routine_import.down.sql" \
    >"$cloud_data/routine-import-rollback-again.log" 2>&1 || { cat "$cloud_data/routine-import-rollback-again.log" >&2; exit 1; }
  echo "CLOUD_AGENT_ROUTINE_IMPORT_ROLLBACK_OK migration=0252"
fi
if [[ "$cloud_max" > 0249 ]]; then
  # 0250 (agent routine commands + the default-routine seed) is additive over 0230: it replaces no body, so its rollback is a
  # plain drop. It must refuse while a seed receipt exists (a deleted seed must never come back), be repeatable, and it is
  # peeled before 0230 (whose rollback drops the inventory table the seed trigger sits on) and goes back on right after 0230.
  "${psql[@]}" -c 'create database routine_seed_occupied template postgres'
  "$pg_bin/psql" -X -q -h 127.0.0.1 -p "$cloud_port" -d routine_seed_occupied -v ON_ERROR_STOP=1 <<'SQL'
select set_config('g.owner',(atum.matrix_resolve_principal('https://routine-seed.example','owner')->>'principal'),false) \gset
insert into atum_private.agent_routine_seeds(agent,seed_key,routine) values(current_setting('g.owner')::uuid,'hoi_tham',gen_random_uuid());
SQL
  if "$pg_bin/psql" -X -q -h 127.0.0.1 -p "$cloud_port" -d routine_seed_occupied -v ON_ERROR_STOP=1 -1 \
    -f "$repo_root/supabase/rollbacks/0250_agent_routine_commands.down.sql" >"$cloud_data/routine-seed-occupied.log" 2>&1; then
    echo "0250 rollback discarded a seed receipt" >&2; exit 1
  fi
  grep -q "0250 rollback refused: seed receipts exist" "$cloud_data/routine-seed-occupied.log" || { cat "$cloud_data/routine-seed-occupied.log" >&2; exit 1; }
  "${psql[@]}" -c 'drop database routine_seed_occupied'
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0250_agent_routine_commands.down.sql" \
    >"$cloud_data/routine-commands-rollback.log" 2>&1 || { cat "$cloud_data/routine-commands-rollback.log" >&2; exit 1; }
  [[ "$("${psql[@]}" -Atc "select to_regclass('atum_private.agent_routine_seeds') is null and to_regclass('atum_private.agent_routine_seed_settings') is null and to_regprocedure('atum.cloud_controller_agent_routine_command(uuid,uuid,text,jsonb)') is null and to_regprocedure('atum_private.ensure_default_routines(uuid)') is null and not exists(select 1 from pg_trigger where tgname in ('agent_routine_seed_after_inventory','agent_routine_seed_after_enrollment')) and to_regprocedure('atum.matrix_agent_routine_mutate(uuid,uuid,jsonb)') is not null")" == t ]] || {
    echo "0250 rollback left its surface behind or touched 0230" >&2; exit 1;
  }
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0250_agent_routine_commands.down.sql" \
    >"$cloud_data/routine-commands-rollback-again.log" 2>&1 || { cat "$cloud_data/routine-commands-rollback-again.log" >&2; exit 1; }
  echo "CLOUD_AGENT_ROUTINE_COMMANDS_ROLLBACK_OK migration=0250"
fi
if [[ "$cloud_max" > 0229 ]]; then
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0230_agent_routines.down.sql" \
    >"$cloud_data/agent-routines-rollback.log" 2>&1 || {
      cat "$cloud_data/agent-routines-rollback.log" >&2; exit 1;
    }
  echo "CLOUD_AGENT_ROUTINES_ROLLBACK_OK migration=0230"
fi
if [[ "$cloud_max" > 0228 ]]; then
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0229_agent_presentation.down.sql" \
    >"$cloud_data/agent-presentation-rollback.log" 2>&1 || {
      cat "$cloud_data/agent-presentation-rollback.log" >&2; exit 1;
    }
  echo "CLOUD_AGENT_PRESENTATION_ROLLBACK_OK migration=0229"
fi
if [[ "$cloud_max" > 0227 ]]; then
  "$pg_bin/psql" -X -q -h 127.0.0.1 -p "$cloud_port" -d postgres -v ON_ERROR_STOP=1 -1 \
    -f "$repo_root/supabase/rollbacks/0228_execution_status_clock.down.sql" \
    >"$cloud_data/execution-status-clock-rollback.log" 2>&1 || {
      cat "$cloud_data/execution-status-clock-rollback.log" >&2; exit 1;
    }
  actual="$("${psql[@]}" -Atc "select md5(prosrc) from pg_proc where oid='atum.matrix_execution_status(uuid,uuid)'::regprocedure")"
  [[ "$actual" == 92675166bb852d3784cbd9f7c259b8f9 ]] || {
    echo "unexpected 0228 rollback hash for atum.matrix_execution_status: $actual" >&2; exit 1;
  }
  echo "CLOUD_EXECUTION_STATUS_CLOCK_ROLLBACK_OK migration=0228"
fi
if [[ "$cloud_max" > 0226 ]]; then
  # T3b1 has no provider effect. Its rolled-back pgTAP leaves the guard empty,
  # so prove the source tables/functions can be removed before inherited stacks.
  "$pg_bin/psql" -X -q -h 127.0.0.1 -p "$cloud_port" -d postgres -v ON_ERROR_STOP=1 -1 \
    -f "$repo_root/supabase/rollbacks/0227_team_space_project_sources.down.sql" \
    >"$cloud_data/project-sources-rollback.log" 2>&1 || {
      cat "$cloud_data/project-sources-rollback.log" >&2; exit 1;
    }
  [[ "$("${psql[@]}" -Atc "select to_regprocedure('atum.company_project_sources_read(uuid,uuid,uuid)') is null")" == t ]] || {
    echo "0227 rollback left project source API installed" >&2; exit 1;
  }
  echo "CLOUD_PROJECT_SOURCES_ROLLBACK_OK migration=0227"
fi
if [[ "$cloud_max" > 0225 ]]; then
  for expected in \
    "atum.cloud_controller_invocation(uuid,jsonb)=301e346f0801f991e81d486392b02d95" \
    "atum.cloud_controller_occurrence(uuid,text,uuid,jsonb)=66009cbbc47988eac3caf4dfc3993681" \
    "atum.cloud_model_grant_check(text,uuid,text)=9e5b8e33fd369e1ee99bac60802a8eca"; do
    signature="${expected%%=*}"; digest="${expected#*=}"
    actual="$("${psql[@]}" -Atc "select md5(prosrc) from pg_proc where oid='$signature'::regprocedure")"
    [[ "$actual" == "$digest" ]] || {
      echo "unexpected pre-0226 rollback hash for $signature: $actual" >&2; exit 1;
    }
  done
  "$pg_bin/psql" -X -q -h 127.0.0.1 -p "$cloud_port" -d postgres -v ON_ERROR_STOP=1 -1 \
    -f "$repo_root/supabase/rollbacks/0226_managed_model_authority_provider.down.sql" \
    >"$cloud_data/model-choice-rollback.log" 2>&1 || {
      cat "$cloud_data/model-choice-rollback.log" >&2; exit 1;
    }
  for expected in \
    "atum.cloud_controller_invocation(uuid,jsonb)=8ef8946f720e47c9272c8374f0b09214" \
    "atum.cloud_controller_occurrence(uuid,text,uuid,jsonb)=239281e5d108422354d6aacee9a62085" \
    "atum.cloud_model_grant_check(text,uuid,text)=3c89ae8a14294f881d52d325d93a1b3e"; do
    signature="${expected%%=*}"; digest="${expected#*=}"
    actual="$("${psql[@]}" -Atc "select md5(prosrc) from pg_proc where oid='$signature'::regprocedure")"
    [[ "$actual" == "$digest" ]] || { echo "unexpected 0226 rollback hash for $signature: $actual" >&2; exit 1; }
  done
  echo "CLOUD_MODEL_CHOICE_ROLLBACK_OK migration=0226"
fi
if [[ "$cloud_max" > 0223 ]]; then
  # H-F must restore the exact 0222 entry points and then reapply cleanly. Its
  # pgTAP fixtures roll back, so this never discards an accepted policy.
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0224_execution_policy_provider.down.sql" \
    >"$cloud_data/execution-policy-rollback.log" 2>&1 || {
      cat "$cloud_data/execution-policy-rollback.log" >&2; exit 1;
    }
  for expected in \
    "atum.matrix_executor_lease(uuid,jsonb)=2bc4765a904208c0338d4ab6ff492b80" \
    "atum.cloud_controller_lease(uuid,jsonb)=2a4337fb4210267fa15b8a09078354fe" \
    "atum.matrix_invocation(uuid,jsonb)=61a1b6d8c9bb17f159daf942b5b4c909" \
    "atum.cloud_controller_invocation(uuid,jsonb)=d3f8b91a14756c07cf68d81507a259fe" \
    "atum.matrix_agent_set_answering_mode(uuid,uuid,text,text)=46be11c0e02f8a88f033dc101576094d" \
    "atum_private.matrix_answering_fenced(uuid)=edc40cdd58148ab803324f9d98f97b51"; do
    signature="${expected%%=*}"; digest="${expected#*=}"
    actual="$("${psql[@]}" -Atc "select md5(prosrc) from pg_proc where oid='$signature'::regprocedure")"
    [[ "$actual" == "$digest" ]] || { echo "unexpected 0224 rollback hash for $signature: $actual" >&2; exit 1; }
  done
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0224_execution_policy_provider.sql" \
    >"$cloud_data/execution-policy-reapply.log" 2>&1 || {
      cat "$cloud_data/execution-policy-reapply.log" >&2; exit 1;
    }
  for test_file in "$repo_root/supabase/tests/0179_cloud_answering_mode.test.sql" \
    "$repo_root/supabase/tests/0224_execution_policy_provider.test.sql"; do
    "${psql[@]}" -At -f "$test_file" >"$cloud_data/execution-policy-reapply-tap.log" 2>&1 || {
      cat "$cloud_data/execution-policy-reapply-tap.log" >&2; exit 1;
    }
    cat "$cloud_data/execution-policy-reapply-tap.log"
    if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' "$cloud_data/execution-policy-reapply-tap.log"; then exit 1; fi
  done
  echo "CLOUD_EXECUTION_POLICY_ROLLBACK_REAPPLY_OK migration=0224"
fi
if [[ "$cloud_max" > 0224 ]]; then
  # Team Space T2b is independently reversible after its pgTAP fixtures roll
  # back. Reapply it before exercising inherited rollback stacks.
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0225_team_space_company_drive_files.down.sql" \
    >"$cloud_data/team-space-rollback.log" 2>&1 || {
      cat "$cloud_data/team-space-rollback.log" >&2; exit 1;
    }
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0225_team_space_company_drive_files.sql" \
    >"$cloud_data/team-space-reapply.log" 2>&1 || {
      cat "$cloud_data/team-space-reapply.log" >&2; exit 1;
    }
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0225_team_space_company_drive_files.test.sql" \
    >"$cloud_data/team-space-reapply-tap.log" 2>&1 || {
      cat "$cloud_data/team-space-reapply-tap.log" >&2; exit 1;
    }
  cat "$cloud_data/team-space-reapply-tap.log"
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' "$cloud_data/team-space-reapply-tap.log"; then exit 1; fi
  echo "CLOUD_TEAM_SPACE_ROLLBACK_REAPPLY_OK migration=0225"
fi
if [[ "$cloud_max" == 0222 ]]; then
  # Tests roll back their fixtures, so no durable task/upload is erased here.
  # The real assembled branch must exercise authority-body guards both ways.
  for version in 0222_agent_tasks 0221_matrix_agent_profile_photos 0220_cloud_agent_profiles \
    0219_agent_service_status_cursors 0218_matrix_group_relevance; do
    "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/$version.down.sql" >"$cloud_data/rollback.log" 2>&1 || {
      cat "$cloud_data/rollback.log" >&2; exit 1;
    }
  done
  for version in 0218_matrix_group_relevance 0219_agent_service_status_cursors 0220_cloud_agent_profiles \
    0221_matrix_agent_profile_photos 0222_agent_tasks; do
    "${psql[@]}" -1 -f "$repo_root/supabase/migrations/$version.sql" >"$cloud_data/reapply.log" 2>&1 || {
      cat "$cloud_data/reapply.log" >&2; exit 1;
    }
  done
  for test_file in "$repo_root"/supabase/tests/021[89]_*.test.sql "$repo_root"/supabase/tests/022[0-2]_*.test.sql; do
    "${psql[@]}" -At -f "$test_file" >"$cloud_data/reapply-tap.log" 2>&1 || {
      cat "$cloud_data/reapply-tap.log" >&2; exit 1;
    }
    cat "$cloud_data/reapply-tap.log"
    if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' "$cloud_data/reapply-tap.log"; then exit 1; fi
    if ! awk '/^ok [0-9]+/ { tests++ } END { exit !(tests>0) }' "$cloud_data/reapply-tap.log"; then exit 1; fi
  done
  echo "CLOUD_CAPABILITIES_ROLLBACK_REAPPLY_OK down=0222..0218 up=0218..0222"
fi
if [[ "$cloud_max" > 0223 ]]; then
  # Preserve the inherited 0218..0222 rollback-stack proof after H-F and later
  # additive migrations: remove H-F first, exercise the old stack, then restore it.
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0224_execution_policy_provider.down.sql" \
    >"$cloud_data/stack-rollback.log" 2>&1 || { cat "$cloud_data/stack-rollback.log" >&2; exit 1; }
  for version in 0222_agent_tasks 0221_matrix_agent_profile_photos 0220_cloud_agent_profiles \
    0219_agent_service_status_cursors 0218_matrix_group_relevance; do
    "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/$version.down.sql" >"$cloud_data/stack-rollback.log" 2>&1 || {
      cat "$cloud_data/stack-rollback.log" >&2; exit 1;
    }
  done
  for version in 0218_matrix_group_relevance 0219_agent_service_status_cursors 0220_cloud_agent_profiles \
    0221_matrix_agent_profile_photos 0222_agent_tasks; do
    "${psql[@]}" -1 -f "$repo_root/supabase/migrations/$version.sql" >"$cloud_data/stack-reapply.log" 2>&1 || {
      cat "$cloud_data/stack-reapply.log" >&2; exit 1;
    }
  done
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0224_execution_policy_provider.sql" \
    >"$cloud_data/stack-reapply.log" 2>&1 || { cat "$cloud_data/stack-reapply.log" >&2; exit 1; }
  for test_file in "$repo_root"/supabase/tests/021[89]_*.test.sql "$repo_root"/supabase/tests/022[01245]_*.test.sql; do
    [[ -e "$test_file" ]] || continue
    "${psql[@]}" -At -f "$test_file" >"$cloud_data/stack-reapply-tap.log" 2>&1 || {
      cat "$cloud_data/stack-reapply-tap.log" >&2; exit 1;
    }
    cat "$cloud_data/stack-reapply-tap.log"
    if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' "$cloud_data/stack-reapply-tap.log"; then exit 1; fi
    if ! awk '/^ok [0-9]+/ { tests++ } END { exit !(tests>0) }' "$cloud_data/stack-reapply-tap.log"; then exit 1; fi
  done
  echo "CLOUD_CAPABILITIES_ROLLBACK_REAPPLY_OK down=0224,0222..0218 up=0218..0222,0224"
fi
if [[ "$cloud_max" > 0225 ]]; then
  # Reapply H-M only after every inherited 0224/0225 rollback proof has run
  # against its real predecessor. Then re-run all three authority seams plus
  # both provider migrations on the assembled 0225 -> 0226 state.
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0226_managed_model_authority_provider.sql" \
    >"$cloud_data/model-choice-reapply.log" 2>&1 || {
      cat "$cloud_data/model-choice-reapply.log" >&2; exit 1;
    }
  for test_file in "$repo_root/supabase/tests/0159_cloud_execution_authority.test.sql" \
    "$repo_root/supabase/tests/0181_cloud_occurrences.test.sql" \
    "$repo_root/supabase/tests/0224_execution_policy_provider.test.sql" \
    "$repo_root/supabase/tests/0225_team_space_company_drive_files.test.sql" \
    "$repo_root/supabase/tests/0226_managed_model_authority_provider.test.sql"; do
    "${psql[@]}" -At -f "$test_file" >"$cloud_data/model-choice-reapply-tap.log" 2>&1 || {
      cat "$cloud_data/model-choice-reapply-tap.log" >&2; exit 1;
    }
    cat "$cloud_data/model-choice-reapply-tap.log"
    if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' "$cloud_data/model-choice-reapply-tap.log"; then exit 1; fi
  done
  echo "CLOUD_MODEL_CHOICE_REAPPLY_OK migration=0226 predecessor=0225"
fi
if [[ "$cloud_max" > 0226 ]]; then
  "$pg_bin/psql" -X -q -h 127.0.0.1 -p "$cloud_port" -d postgres -v ON_ERROR_STOP=1 -1 \
    -f "$repo_root/supabase/migrations/0227_team_space_project_sources.sql" \
    >"$cloud_data/project-sources-reapply.log" 2>&1 || {
      cat "$cloud_data/project-sources-reapply.log" >&2; exit 1;
    }
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0227_team_space_project_sources.test.sql" \
    >"$cloud_data/project-sources-reapply-tap.log" 2>&1 || {
      cat "$cloud_data/project-sources-reapply-tap.log" >&2; exit 1;
    }
  cat "$cloud_data/project-sources-reapply-tap.log"
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' "$cloud_data/project-sources-reapply-tap.log"; then exit 1; fi
  echo "CLOUD_PROJECT_SOURCES_REAPPLY_OK migration=0227 predecessor=0226"
fi
if [[ "$cloud_max" > 0227 ]]; then
  # The inherited stack proof above drops and recreates 0224. Restore the
  # clock repair only after 0226 and the independent 0227 provider are present.
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0228_execution_status_clock.sql" \
    >"$cloud_data/execution-status-clock-final-reapply.log" 2>&1 || {
      cat "$cloud_data/execution-status-clock-final-reapply.log" >&2; exit 1;
    }
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0228_execution_status_clock.test.sql" \
    >"$cloud_data/execution-status-clock-final-tap.log" 2>&1 || {
      cat "$cloud_data/execution-status-clock-final-tap.log" >&2; exit 1;
    }
  cat "$cloud_data/execution-status-clock-final-tap.log"
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' "$cloud_data/execution-status-clock-final-tap.log"; then exit 1; fi
  echo "CLOUD_EXECUTION_STATUS_CLOCK_FINAL_REAPPLY_OK migration=0228 predecessor=0227"
fi
if [[ "$cloud_max" > 0228 ]]; then
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0229_agent_presentation.sql" \
    >"$cloud_data/agent-presentation-reapply.log" 2>&1 || {
      cat "$cloud_data/agent-presentation-reapply.log" >&2; exit 1;
    }
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0229_agent_presentation.test.sql" \
    >"$cloud_data/agent-presentation-reapply-tap.log" 2>&1 || {
      cat "$cloud_data/agent-presentation-reapply-tap.log" >&2; exit 1;
    }
  cat "$cloud_data/agent-presentation-reapply-tap.log"
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' "$cloud_data/agent-presentation-reapply-tap.log"; then exit 1; fi
  echo "CLOUD_AGENT_PRESENTATION_REAPPLY_OK migration=0229 predecessor=0228"
fi
if [[ "$cloud_max" > 0229 ]]; then
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0230_agent_routines.sql" \
    >"$cloud_data/agent-routines-reapply.log" 2>&1 || {
      cat "$cloud_data/agent-routines-reapply.log" >&2; exit 1;
    }
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0230_agent_routines.test.sql" \
    >"$cloud_data/agent-routines-reapply-tap.log" 2>&1 || {
      cat "$cloud_data/agent-routines-reapply-tap.log" >&2; exit 1;
    }
  cat "$cloud_data/agent-routines-reapply-tap.log"
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' "$cloud_data/agent-routines-reapply-tap.log"; then exit 1; fi
  echo "CLOUD_AGENT_ROUTINES_REAPPLY_OK migration=0230 predecessor=0229"
fi
if [[ "$cloud_max" > 0249 ]]; then
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0250_agent_routine_commands.sql" \
    >"$cloud_data/routine-commands-reapply.log" 2>&1 || { cat "$cloud_data/routine-commands-reapply.log" >&2; exit 1; }
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0250_agent_routine_commands.test.sql" \
    >"$cloud_data/routine-commands-reapply-tap.log" 2>&1 || { cat "$cloud_data/routine-commands-reapply-tap.log" >&2; exit 1; }
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' "$cloud_data/routine-commands-reapply-tap.log"; then
    cat "$cloud_data/routine-commands-reapply-tap.log" >&2; exit 1
  fi
  if ! awk '/^ok [0-9]+/ { tests++ } END { exit !(tests>0) }' "$cloud_data/routine-commands-reapply-tap.log"; then
    echo "No executed assertions: 0250 reapply" >&2; exit 1
  fi
  echo "CLOUD_AGENT_ROUTINE_COMMANDS_REAPPLY_OK migration=0250 predecessor=0230"
fi
if [[ "$cloud_max" > 0251 ]]; then
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0252_agent_routine_import.sql" \
    >"$cloud_data/routine-import-reapply.log" 2>&1 || { cat "$cloud_data/routine-import-reapply.log" >&2; exit 1; }
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0252_agent_routine_import.test.sql" \
    >"$cloud_data/routine-import-reapply-tap.log" 2>&1 || { cat "$cloud_data/routine-import-reapply-tap.log" >&2; exit 1; }
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' "$cloud_data/routine-import-reapply-tap.log"; then
    cat "$cloud_data/routine-import-reapply-tap.log" >&2; exit 1
  fi
  if ! awk '/^ok [0-9]+/ { tests++ } END { exit !(tests>0) }' "$cloud_data/routine-import-reapply-tap.log"; then
    echo "No executed assertions: 0252 reapply" >&2; exit 1
  fi
  echo "CLOUD_AGENT_ROUTINE_IMPORT_REAPPLY_OK migration=0252 predecessor=0250"
fi
if [[ "$cloud_max" > 0252 ]]; then
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0253_default_brief_on.sql" \
    >"$cloud_data/default-brief-reapply.log" 2>&1 || { cat "$cloud_data/default-brief-reapply.log" >&2; exit 1; }
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0253_default_brief_on.test.sql" \
    >"$cloud_data/default-brief-reapply-tap.log" 2>&1 || { cat "$cloud_data/default-brief-reapply-tap.log" >&2; exit 1; }
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' "$cloud_data/default-brief-reapply-tap.log"; then
    cat "$cloud_data/default-brief-reapply-tap.log" >&2; exit 1
  fi
  if ! awk '/^ok [0-9]+/ { tests++ } END { exit !(tests>0) }' "$cloud_data/default-brief-reapply-tap.log"; then
    echo "No executed assertions: 0253 reapply" >&2; exit 1
  fi
  echo "CLOUD_DEFAULT_BRIEF_REAPPLY_OK migration=0253 predecessor=0252"
fi
if [[ "$cloud_max" > 0230 ]]; then
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0231_team_space_project_reader.sql" \
    >"$cloud_data/project-reader-reapply.log" 2>&1 || {
      cat "$cloud_data/project-reader-reapply.log" >&2; exit 1;
    }
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0231_team_space_project_reader.test.sql" \
    >"$cloud_data/project-reader-reapply-tap.log" 2>&1 || {
      cat "$cloud_data/project-reader-reapply-tap.log" >&2; exit 1;
    }
  cat "$cloud_data/project-reader-reapply-tap.log"
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' "$cloud_data/project-reader-reapply-tap.log"; then exit 1; fi
  echo "CLOUD_PROJECT_READER_REAPPLY_OK migration=0231 predecessor=0230"
fi
if [[ "$cloud_max" > 0231 ]]; then
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0232_team_space_project_brief.sql" \
    >"$cloud_data/project-brief-reapply.log" 2>&1 || {
      cat "$cloud_data/project-brief-reapply.log" >&2; exit 1;
    }
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0232_team_space_project_brief.test.sql" \
    >"$cloud_data/project-brief-reapply-tap.log" 2>&1 || {
      cat "$cloud_data/project-brief-reapply-tap.log" >&2; exit 1;
    }
  cat "$cloud_data/project-brief-reapply-tap.log"
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' "$cloud_data/project-brief-reapply-tap.log"; then exit 1; fi
  echo "CLOUD_PROJECT_BRIEF_REAPPLY_OK migration=0232 predecessor=0231"
fi
if [[ "$cloud_max" > 0234 ]]; then
  # R2: 0235 goes back on after every inherited rollback stack has finished, over the exact predecessors it
  # guards (0158, 0168, 0146, 0214/0219, 0224 and 0228 as the stack rebuilt them). The suites that pin or
  # exercise the bodies it replaces then run on that final state, 0235's own last.
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0235_rotation_safe_leases.sql" \
    >"$cloud_data/rotation-reapply.log" 2>&1 || { cat "$cloud_data/rotation-reapply.log" >&2; exit 1; }
  for test_file in "$repo_root/supabase/tests/0158_cloud_admission.test.sql" \
    "$repo_root/supabase/tests/0159_cloud_execution_authority.test.sql" \
    "$repo_root/supabase/tests/0161_cloud_task_files.test.sql" \
    "$repo_root/supabase/tests/0162_cloud_task_file_consumers.test.sql" \
    "$repo_root/supabase/tests/0163_cloud_file_readiness.test.sql" \
    "$repo_root/supabase/tests/0179_cloud_answering_mode.test.sql" \
    "$repo_root/supabase/tests/0183_cloud_trial_expiry.test.sql" \
    "$repo_root/supabase/tests/0214_cloud_lease_local_mode.test.sql" \
    "$repo_root/supabase/tests/0215_cloud_admission_busy.test.sql" \
    "$repo_root/supabase/tests/0217_cloud_admission_settlement.test.sql" \
    "$repo_root/supabase/tests/0219_agent_service_status_cursors.test.sql" \
    "$repo_root/supabase/tests/0224_execution_policy_provider.test.sql" \
    "$repo_root/supabase/tests/0226_managed_model_authority_provider.test.sql" \
    "$repo_root/supabase/tests/0228_execution_status_clock.test.sql" \
    "$repo_root/supabase/tests/0234_cloud_paid_access_funding.test.sql" \
    "$repo_root/supabase/tests/0235_rotation_safe_leases.test.sql"; do
    "${psql[@]}" -At -f "$test_file" >"$cloud_data/rotation-reapply-tap.log" 2>&1 || {
      cat "$cloud_data/rotation-reapply-tap.log" >&2; exit 1;
    }
    cat "$cloud_data/rotation-reapply-tap.log"
    if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' "$cloud_data/rotation-reapply-tap.log"; then exit 1; fi
    if ! awk '/^ok [0-9]+/ { tests++ } END { exit !(tests>0) }' "$cloud_data/rotation-reapply-tap.log"; then exit 1; fi
  done
  echo "CLOUD_ROTATION_REAPPLY_OK migration=0235 predecessor=0232"
fi
if [[ "$cloud_max" > 0235 ]]; then
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0236_cloud_health.sql" \
    >"$cloud_data/cloud-health-reapply.log" 2>&1 || {
      cat "$cloud_data/cloud-health-reapply.log" >&2; exit 1;
    }
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0236_cloud_health.test.sql" \
    >"$cloud_data/cloud-health-reapply-tap.log" 2>&1 || {
      cat "$cloud_data/cloud-health-reapply-tap.log" >&2; exit 1;
    }
  cat "$cloud_data/cloud-health-reapply-tap.log"
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' "$cloud_data/cloud-health-reapply-tap.log"; then exit 1; fi
  echo "CLOUD_HEALTH_REAPPLY_OK migration=0236 predecessor=0235"
fi
if [[ "$cloud_max" > 0236 ]]; then
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0237_matrix_requeue.sql" \
    >"$cloud_data/matrix-requeue-reapply.log" 2>&1 || {
      cat "$cloud_data/matrix-requeue-reapply.log" >&2; exit 1;
    }
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0237_matrix_requeue.test.sql" \
    >"$cloud_data/matrix-requeue-reapply-tap.log" 2>&1 || {
      cat "$cloud_data/matrix-requeue-reapply-tap.log" >&2; exit 1;
    }
  cat "$cloud_data/matrix-requeue-reapply-tap.log"
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' "$cloud_data/matrix-requeue-reapply-tap.log"; then exit 1; fi
  echo "CLOUD_MATRIX_REQUEUE_REAPPLY_OK migration=0237 predecessor=0236"
fi
if [[ "$cloud_max" > 0237 ]]; then
  # R5: 0238 goes back on last, over the exact predecessors it guards (0224, 0235, 0222, 0181 as the stack rebuilt
  # them), and every suite that pins or exercises the bodies it replaces runs on that final state, 0238's own last.
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0238_r5_platform_hardening.sql" \
    >"$cloud_data/hardening-reapply.log" 2>&1 || { cat "$cloud_data/hardening-reapply.log" >&2; exit 1; }
  if [[ "$cloud_max" > 0283 ]]; then
    # 0284 wraps this public lease after 0238 in production. The 0238 replay
    # above necessarily overwrites that wrapper, so restore the exact reviewed
    # 0284 overlay before asserting the final current-lineage state.
    "${psql[@]}" -1 -f "$repo_root/scripts/cloud-native-0284-lease-wrapper.sql" \
      >"$cloud_data/agent-home-0284-lease-overlay.log" 2>&1 || {
        cat "$cloud_data/agent-home-0284-lease-overlay.log" >&2; exit 1;
      }
  fi
  for test_file in "$repo_root/supabase/tests/0158_cloud_admission.test.sql" \
    "$repo_root/supabase/tests/0159_cloud_execution_authority.test.sql" \
    "$repo_root/supabase/tests/0179_cloud_answering_mode.test.sql" \
    "$repo_root/supabase/tests/0181_cloud_occurrences.test.sql" \
    "$repo_root/supabase/tests/0182_cloud_agent_home.test.sql" \
    "$repo_root/supabase/tests/0215_cloud_admission_busy.test.sql" \
    "$repo_root/supabase/tests/0217_cloud_admission_settlement.test.sql" \
    "$repo_root/supabase/tests/0222_agent_tasks.test.sql" \
    "$repo_root/supabase/tests/0224_execution_policy_provider.test.sql" \
    "$repo_root/supabase/tests/0226_managed_model_authority_provider.test.sql" \
    "$repo_root/supabase/tests/0228_execution_status_clock.test.sql" \
    "$repo_root/supabase/tests/0230_agent_routines.test.sql" \
    "$repo_root/supabase/tests/0234_cloud_paid_access_funding.test.sql" \
    "$repo_root/supabase/tests/0235_rotation_safe_leases.test.sql" \
    "$repo_root/supabase/tests/0238_r5_platform_hardening.test.sql"; do
    "${psql[@]}" -At -f "$test_file" >"$cloud_data/hardening-reapply-tap.log" 2>&1 || {
      cat "$cloud_data/hardening-reapply-tap.log" >&2; exit 1;
    }
    cat "$cloud_data/hardening-reapply-tap.log"
    if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' "$cloud_data/hardening-reapply-tap.log"; then exit 1; fi
    if ! awk '/^ok [0-9]+/ { tests++ } END { exit !(tests>0) }' "$cloud_data/hardening-reapply-tap.log"; then exit 1; fi
  done
  echo "CLOUD_HARDENING_REAPPLY_OK migration=0238 predecessor=0237"
fi
if [[ "$cloud_max" > 0238 ]]; then
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0239_cloud_agent_requeue.sql" \
    >"$cloud_data/requeue-reapply.log" 2>&1 || {
      cat "$cloud_data/requeue-reapply.log" >&2; exit 1;
    }
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0239_cloud_agent_requeue.test.sql" \
    >"$cloud_data/requeue-reapply-tap.log" 2>&1 || {
      cat "$cloud_data/requeue-reapply-tap.log" >&2; exit 1;
    }
  cat "$cloud_data/requeue-reapply-tap.log"
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' "$cloud_data/requeue-reapply-tap.log"; then exit 1; fi
  echo "CLOUD_REQUEUE_REAPPLY_OK migration=0239 predecessor=0238"
fi
if [[ "$cloud_max" > 0239 ]]; then
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0240_cloud_access_status_provider.sql" \
    >"$cloud_data/access-provider-reapply.log" 2>&1 || {
      cat "$cloud_data/access-provider-reapply.log" >&2; exit 1;
    }
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0240_cloud_access_status_provider.test.sql" \
    >"$cloud_data/access-provider-reapply-tap.log" 2>&1 || {
      cat "$cloud_data/access-provider-reapply-tap.log" >&2; exit 1;
    }
  cat "$cloud_data/access-provider-reapply-tap.log"
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' "$cloud_data/access-provider-reapply-tap.log"; then exit 1; fi
  echo "CLOUD_ACCESS_PROVIDER_REAPPLY_OK migration=0240 predecessor=0239"
fi
if [[ "$cloud_max" > 0240 ]]; then
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0241_google_connection_provider.sql" \
    >"$cloud_data/google-provider-reapply.log" 2>&1 || {
      cat "$cloud_data/google-provider-reapply.log" >&2; exit 1;
    }
  if [[ "$cloud_max" > 0289 ]]; then
    # 0290 goes back on over 0241's reviewed bodies (its own guard proves they are exactly those) before 0241's suite runs: that suite
    # describes the head, 0241 with 0290 over it.
    "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0290_google_full_power.sql" \
      >"$cloud_data/google-full-power-reapply.log" 2>&1 || {
        cat "$cloud_data/google-full-power-reapply.log" >&2; exit 1;
      }
  fi
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0241_google_connection_provider.test.sql" \
    >"$cloud_data/google-provider-reapply-tap.log" 2>&1 || {
      cat "$cloud_data/google-provider-reapply-tap.log" >&2; exit 1;
    }
  cat "$cloud_data/google-provider-reapply-tap.log"
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' "$cloud_data/google-provider-reapply-tap.log"; then exit 1; fi
  if [[ "$cloud_max" > 0289 ]]; then
    "${psql[@]}" -At -f "$repo_root/supabase/tests/0290_google_full_power.test.sql" \
      >"$cloud_data/google-full-power-reapply-tap.log" 2>&1 || {
        cat "$cloud_data/google-full-power-reapply-tap.log" >&2; exit 1;
      }
    cat "$cloud_data/google-full-power-reapply-tap.log"
    if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' "$cloud_data/google-full-power-reapply-tap.log"; then exit 1; fi
    if ! awk '/^ok [0-9]+/ { tests++ } END { exit !(tests>0) }' "$cloud_data/google-full-power-reapply-tap.log"; then
      echo "No executed assertions: 0290_google_full_power.test.sql" >&2; exit 1
    fi
    echo "CLOUD_GOOGLE_FULL_POWER_REAPPLY_OK migration=0290 predecessor=0241"
  fi
  for test_file in \
    "$repo_root/supabase/tests/0159_cloud_execution_authority.test.sql" \
    "$repo_root/supabase/tests/0224_execution_policy_provider.test.sql" \
    "$repo_root/supabase/tests/0228_execution_status_clock.test.sql"; do
    "${psql[@]}" -At -f "$test_file" >"$cloud_data/c1-final-state-tap.log" 2>&1 || {
      cat "$cloud_data/c1-final-state-tap.log" >&2; exit 1;
    }
    cat "$cloud_data/c1-final-state-tap.log"
    if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' "$cloud_data/c1-final-state-tap.log"; then exit 1; fi
    if ! awk '/^ok [0-9]+/ { tests++ } END { exit !(tests>0) }' "$cloud_data/c1-final-state-tap.log"; then
      echo "No executed assertions: $test_file" >&2; exit 1;
    fi
  done
  echo "CLOUD_GOOGLE_PROVIDER_REAPPLY_OK migration=0241 predecessor=0240"
fi
if [[ "$cloud_max" == 0241 ]]; then
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0226_managed_model_authority_provider.test.sql" \
    >"$cloud_data/model-choice-final-state-tap.log" 2>&1 || {
      cat "$cloud_data/model-choice-final-state-tap.log" >&2; exit 1;
    }
  cat "$cloud_data/model-choice-final-state-tap.log"
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' "$cloud_data/model-choice-final-state-tap.log"; then exit 1; fi
fi
if [[ "$cloud_max" > 0241 ]]; then
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0242_managed_model_lineup_policy.sql" \
    >"$cloud_data/model-lineup-reapply.log" 2>&1 || {
      cat "$cloud_data/model-lineup-reapply.log" >&2; exit 1;
    }
  for test_file in \
    "$repo_root/supabase/tests/0242_managed_model_lineup_policy.test.sql"; do
    "${psql[@]}" -At -f "$test_file" >"$cloud_data/model-lineup-reapply-tap.log" 2>&1 || {
      cat "$cloud_data/model-lineup-reapply-tap.log" >&2; exit 1;
    }
    cat "$cloud_data/model-lineup-reapply-tap.log"
    if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' "$cloud_data/model-lineup-reapply-tap.log"; then exit 1; fi
  done
  echo "CLOUD_MODEL_LINEUP_REAPPLY_OK migration=0242 predecessor=0241"
fi
if [[ "$cloud_max" > 0242 ]]; then
  # R8: 0243 goes back on last, over the exact 0238 inventory body it guards (as the stack rebuilt it), and every suite that exercises the
  # inventory through the lease gate, desired or status runs on that final state, 0243's own last.
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0243_busy_needs_live_term.sql" \
    >"$cloud_data/busy-live-term-reapply.log" 2>&1 || { cat "$cloud_data/busy-live-term-reapply.log" >&2; exit 1; }
  for test_file in "$repo_root/supabase/tests/0179_cloud_answering_mode.test.sql" \
    "$repo_root/supabase/tests/0214_cloud_lease_local_mode.test.sql" \
    "$repo_root/supabase/tests/0224_execution_policy_provider.test.sql" \
    "$repo_root/supabase/tests/0228_execution_status_clock.test.sql" \
    "$repo_root/supabase/tests/0235_rotation_safe_leases.test.sql" \
    "$repo_root/supabase/tests/0238_r5_platform_hardening.test.sql" \
    "$repo_root/supabase/tests/0243_busy_needs_live_term.test.sql"; do
    "${psql[@]}" -At -f "$test_file" >"$cloud_data/busy-live-term-reapply-tap.log" 2>&1 || {
      cat "$cloud_data/busy-live-term-reapply-tap.log" >&2; exit 1;
    }
    cat "$cloud_data/busy-live-term-reapply-tap.log"
    if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' "$cloud_data/busy-live-term-reapply-tap.log"; then exit 1; fi
    if ! awk '/^ok [0-9]+/ { tests++ } END { exit !(tests>0) }' "$cloud_data/busy-live-term-reapply-tap.log"; then
      echo "No executed assertions: $test_file" >&2; exit 1;
    fi
  done
  echo "CLOUD_BUSY_LIVE_TERM_REAPPLY_OK migration=0243 predecessor=0242"
fi
if [[ "$cloud_max" > 0243 ]]; then
  # LA10: 0244 goes back on last, over the two reviewed bodies it replaces (as the inherited stacks rebuilt them), and
  # the suites that exercise the canonical reads and their consumers run on that final state, 0244's own last.
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0244_canonical_room_lookup.sql" \
    >"$cloud_data/canonical-room-reapply.log" 2>&1 || { cat "$cloud_data/canonical-room-reapply.log" >&2; exit 1; }
  for test_file in "$repo_root/supabase/tests/0244_canonical_room_lookup.test.sql" \
    "$repo_root/supabase/tests/0146_matrix_many_local_agents.test.sql" \
    "$repo_root/supabase/tests/0185_app_bots.test.sql" \
    "$repo_root/supabase/tests/0223_moon_history_consent.test.sql"; do
    "${psql[@]}" -At -f "$test_file" >"$cloud_data/canonical-room-reapply-tap.log" 2>&1 || {
      cat "$cloud_data/canonical-room-reapply-tap.log" >&2; exit 1;
    }
    cat "$cloud_data/canonical-room-reapply-tap.log"
    if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' "$cloud_data/canonical-room-reapply-tap.log"; then exit 1; fi
    if ! awk '/^ok [0-9]+/ { tests++ } END { exit !(tests>0) }' "$cloud_data/canonical-room-reapply-tap.log"; then
      echo "No executed assertions: $test_file" >&2; exit 1;
    fi
  done
  echo "CLOUD_CANONICAL_ROOM_REAPPLY_OK migration=0244 predecessor=0243"
fi
if [[ "$cloud_max" > 0244 ]]; then
  # 0245 goes back on last; its suite runs on that final state.
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0245_matrix_agent_memory_principal.sql" \
    >"$cloud_data/matrix-memory-reapply.log" 2>&1 || { cat "$cloud_data/matrix-memory-reapply.log" >&2; exit 1; }
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0245_matrix_agent_memory_principal.test.sql" \
    >"$cloud_data/matrix-memory-reapply-tap.log" 2>&1 || {
      cat "$cloud_data/matrix-memory-reapply-tap.log" >&2; exit 1;
    }
  cat "$cloud_data/matrix-memory-reapply-tap.log"
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' "$cloud_data/matrix-memory-reapply-tap.log"; then exit 1; fi
  if ! awk '/^ok [0-9]+/ { tests++ } END { exit !(tests>0) }' "$cloud_data/matrix-memory-reapply-tap.log"; then
    echo "No executed assertions: 0245 reapply" >&2; exit 1;
  fi
  echo "CLOUD_MATRIX_AGENT_MEMORY_REAPPLY_OK migration=0245 predecessor=0244"
fi
if [[ "$cloud_max" > 0248 ]]; then
  # 0249 goes back on last of the model-choice stack, after 0226 and 0242 are reapplied (its guard proves the 0242 policy is present),
  # and its suite runs on that final state.
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0249_model_destination_choice.sql" \
    >"$cloud_data/model-destination-reapply.log" 2>&1 || { cat "$cloud_data/model-destination-reapply.log" >&2; exit 1; }
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0249_model_destination_choice.test.sql" \
    >"$cloud_data/model-destination-reapply-tap.log" 2>&1 || { cat "$cloud_data/model-destination-reapply-tap.log" >&2; exit 1; }
  cat "$cloud_data/model-destination-reapply-tap.log"
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' "$cloud_data/model-destination-reapply-tap.log"; then exit 1; fi
  if ! awk '/^ok [0-9]+/ { tests++ } END { exit !(tests>0) }' "$cloud_data/model-destination-reapply-tap.log"; then
    echo "No executed assertions: 0249 reapply" >&2; exit 1
  fi
  echo "CLOUD_MODEL_DESTINATION_REAPPLY_OK migration=0249 predecessor=0242"
fi
if [[ "$cloud_max" > 0267 ]]; then
  # 0268 goes back on after 0249's tables and snapshot exist and 0234's reserve body is restored,
  # and the 0249 snapshot suite runs on that state.  0268's own suite builds its Mac fixtures through
  # 0269's hold, so it runs below once 0269 is back.
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0268_daily_cap_enforcement.sql" \
    >"$cloud_data/daily-cap-reapply.log" 2>&1 || { cat "$cloud_data/daily-cap-reapply.log" >&2; exit 1; }
  [[ "$("${psql[@]}" -Atc "select md5(prosrc) from pg_proc
      where oid='atum.cloud_admission_reserve(uuid,uuid,jsonb,text,bigint,integer)'::regprocedure")" == 698abe1934a5e708094e687cdbcf019d ]] || {
    echo "0268 reapply did not restore the reviewed reserve body" >&2; exit 1;
  }
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0249_model_destination_choice.test.sql" \
    >"$cloud_data/daily-cap-reapply-tap.log" 2>&1 || {
      cat "$cloud_data/daily-cap-reapply-tap.log" >&2; exit 1;
    }
  cat "$cloud_data/daily-cap-reapply-tap.log"
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' "$cloud_data/daily-cap-reapply-tap.log"; then exit 1; fi
  if ! awk '/^ok [0-9]+/ { tests++ } END { exit !(tests>0) }' "$cloud_data/daily-cap-reapply-tap.log"; then
    echo "No executed assertions: 0249 snapshot on the 0268 reapply" >&2; exit 1;
  fi
  echo "CLOUD_DAILY_CAP_ENFORCEMENT_REAPPLY_OK migration=0268 predecessor=0249"
fi
if [[ "$cloud_max" > 0268 ]]; then
  # 0269 goes back on after 0268's helpers and 0234's reserve body are in place.  Its suite and
  # 0268's run on that state: 0268's suite builds its Mac fixtures through 0269's hold, so it is
  # only valid with 0269 applied.
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0269_daily_cap_mac.sql" \
    >"$cloud_data/daily-cap-mac-reapply.log" 2>&1 || { cat "$cloud_data/daily-cap-mac-reapply.log" >&2; exit 1; }
  for expected in \
    "atum.matrix_model_hold(uuid,uuid,bigint,text)=6940cc2a0b2b980649cc84dcea5930d7" \
    "atum_private.matrix_model_daily_spend(uuid,date)=964b9a963de0be0e5dbc4561dfa36282"; do
    signature="${expected%%=*}"; digest="${expected#*=}"
    actual="$("${psql[@]}" -Atc "select md5(prosrc) from pg_proc where oid='$signature'::regprocedure")"
    [[ "$actual" == "$digest" ]] || { echo "0269 reapply did not restore the reviewed body for $signature: $actual" >&2; exit 1; }
  done
  for test_file in "$repo_root/supabase/tests/0269_daily_cap_mac.test.sql" \
    "$repo_root/supabase/tests/0268_daily_cap_enforcement.test.sql"; do
    "${psql[@]}" -At -f "$test_file" >"$cloud_data/daily-cap-mac-reapply-tap.log" 2>&1 || {
      cat "$cloud_data/daily-cap-mac-reapply-tap.log" >&2; exit 1;
    }
    cat "$cloud_data/daily-cap-mac-reapply-tap.log"
    if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' "$cloud_data/daily-cap-mac-reapply-tap.log"; then exit 1; fi
    if ! awk '/^ok [0-9]+/ { tests++ } END { exit !(tests>0) }' "$cloud_data/daily-cap-mac-reapply-tap.log"; then
      echo "No executed assertions: $test_file" >&2; exit 1
    fi
  done
  echo "CLOUD_DAILY_CAP_MAC_REAPPLY_OK migration=0269 predecessor=0268"
fi
if [[ "$cloud_max" > 0254 ]]; then
  # 0256 goes back on after 0237 and the later main-sequence state have been rebuilt.
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0256_agent_home_claim_liveness.sql" \
    >"$cloud_data/claim-liveness-final-reapply.log" 2>&1 || { cat "$cloud_data/claim-liveness-final-reapply.log" >&2; exit 1; }
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0256_agent_home_claim_liveness.test.sql" \
    >"$cloud_data/claim-liveness-final-tap.log" 2>&1 || { cat "$cloud_data/claim-liveness-final-tap.log" >&2; exit 1; }
  cat "$cloud_data/claim-liveness-final-tap.log"
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' "$cloud_data/claim-liveness-final-tap.log"; then exit 1; fi
  if ! awk '/^ok [0-9]+/ { tests++ } END { exit !(tests>0) }' "$cloud_data/claim-liveness-final-tap.log"; then
    echo "No executed assertions: 0256 final reapply" >&2; exit 1
  fi
  echo "CLOUD_AGENT_HOME_CLAIM_LIVENESS_ROLLBACK_REAPPLY_OK migration=0256 predecessor=0249"
fi
if [[ "$cloud_max" > 0256 ]]; then
  # 0239's retained audit table makes PostgreSQL suffix the regenerated live attempt CHECK.
  # Capture the exact live preimage and the audit relation identity, then prove 0257 canonicalizes
  # only the live name while leaving the retained audit relation and its attempt-2 fence intact.
  requeue_attempt_pre="$("${psql[@]}" -Atc "select conname from pg_constraint
    where conrelid='atum_private.cloud_requeues'::regclass and contype='c' and convalidated and not connoinherit
      and pg_get_constraintdef(oid)='CHECK (((attempt >= 1) AND (attempt <= 2)))'")"
  [[ -n "$requeue_attempt_pre" && "$requeue_attempt_pre" != cloud_requeues_attempt_check ]] || {
    echo "0257 replay did not reproduce the audit-induced live constraint suffix: ${requeue_attempt_pre:-missing}" >&2; exit 1;
  }
  requeue_audit_pre="$("${psql[@]}" -Atc "select string_agg(c.oid::text||':'||c.relname||':'||k.conname||':'||pg_get_constraintdef(k.oid),E'\\n' order by c.oid,k.oid)
    from pg_class c join pg_namespace n on n.oid=c.relnamespace join pg_constraint k on k.conrelid=c.oid
    where n.nspname='atum_private' and c.relname like 'cloud_requeues_0239_audit_%'
      and k.contype='c' and k.convalidated and not k.connoinherit
      and pg_get_constraintdef(k.oid)='CHECK (((attempt >= 1) AND (attempt <= 2)))'")"
  [[ -n "$requeue_audit_pre" ]] || { echo "0257 replay lost the retained 0239 audit relation" >&2; exit 1; }
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0257_cloud_requeue_by_age.sql" \
    >"$cloud_data/requeue-age-final-up.log" 2>&1 || { cat "$cloud_data/requeue-age-final-up.log" >&2; exit 1; }
  [[ "$("${psql[@]}" -Atc "select md5(prosrc)='$requeue_age_up_hash' from pg_proc where oid='atum.cloud_controller_agent(uuid,text,uuid,jsonb)'::regprocedure")" == t ]] || {
    echo "0257 final reapply did not restore the reviewed forward function" >&2; exit 1;
  }
  [[ "$("${psql[@]}" -Atc "select count(*)=4 from pg_constraint where (conrelid,conname) in (
    ('atum.matrix_invocations'::regclass,'matrix_invocations_requeues_check'),
    ('atum_private.cloud_agent_queue'::regclass,'cloud_agent_queue_requeues_check'),
    ('atum_private.cloud_occurrences'::regclass,'cloud_occurrences_requeues_check'),
    ('atum_private.cloud_requeues'::regclass,'cloud_requeues_attempt_check')) and pg_get_constraintdef(oid) like '%<= 100%'")" == t ]] || {
    echo "0257 final reapply did not canonicalize all four attempt-100 constraints" >&2; exit 1;
  }
  requeue_audit_post="$("${psql[@]}" -Atc "select string_agg(c.oid::text||':'||c.relname||':'||k.conname||':'||pg_get_constraintdef(k.oid),E'\\n' order by c.oid,k.oid)
    from pg_class c join pg_namespace n on n.oid=c.relnamespace join pg_constraint k on k.conrelid=c.oid
    where n.nspname='atum_private' and c.relname like 'cloud_requeues_0239_audit_%'
      and k.contype='c' and k.convalidated and not k.connoinherit
      and pg_get_constraintdef(k.oid)='CHECK (((attempt >= 1) AND (attempt <= 2)))'")"
  [[ "$requeue_audit_post" == "$requeue_audit_pre" ]] || {
    echo "0257 final reapply changed the retained 0239 audit relation or its attempt-2 fence" >&2; exit 1;
  }
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0257_cloud_requeue_by_age.test.sql" \
    >"$cloud_data/requeue-age-final-tap.log" 2>&1 || { cat "$cloud_data/requeue-age-final-tap.log" >&2; exit 1; }
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' "$cloud_data/requeue-age-final-tap.log"; then
    cat "$cloud_data/requeue-age-final-tap.log" >&2; exit 1
  fi
  if ! awk '/^ok [0-9]+/ { tests++ } END { exit !(tests>0) }' "$cloud_data/requeue-age-final-tap.log"; then
    echo "No executed assertions: 0257 final reapply" >&2; exit 1
  fi
  echo "CLOUD_REQUEUE_AGE_FINAL_REAPPLY_OK migration=0257 canonicalized=$requeue_attempt_pre audit=preserved function_md5=$requeue_age_up_hash"
fi
if [[ "$cloud_max" > 0262 ]]; then
  # 0263 reads 0241's google_connections table. This disposable replay restores
  # the retained predecessor helper before 0241 is removed, then restores the
  # exact 0263 head after 0241/0290 return. This is not a full 0263 down migration.
  [[ "$("${psql[@]}" -Atc "select
      md5((select prosrc from pg_proc where oid='atum_private.agent_routine_before_occurrence(uuid,text,uuid,jsonb)'::regprocedure))='bf7966af58c32bb9b679db691659266a'
      and md5((select prosrc from pg_proc where oid='atum_private.agent_routine_before_occurrence_0263_head(uuid,text,uuid,jsonb)'::regprocedure))='6d4ca74610a56670cfad40782bf3c21e'
      and to_regclass('atum_private.google_connections') is not null")" == t ]] || {
    echo "0263 occurrence predecessor/head or 0241 table missing before restore" >&2; exit 1;
  }
  "${psql[@]}" -c "alter function atum_private.agent_routine_before_occurrence(uuid,text,uuid,jsonb)
      rename to agent_routine_before_occurrence_pre_0263;
    alter function atum_private.agent_routine_before_occurrence_0263_head(uuid,text,uuid,jsonb)
      rename to agent_routine_before_occurrence" >/dev/null
  echo "CLOUD_FIRST_RUN_GOOGLE_OCCURRENCE_RESTORE_OK migration=0263 predecessor=0253 google=0241"
fi
if [[ "$cloud_max" > 0265 ]]; then
  # Reapply 0266 only after 0244 and every retained predecessor stack are back
  # on their reviewed final bodies. Verify the forward hashes, hidden snapshots,
  # schema/grants and both guest-v2 and legacy-v1 behavior.
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0266_skinexa_guest_authority.sql" \
    >"$cloud_data/skinexa-guest-final-reapply.log" 2>&1 || {
      cat "$cloud_data/skinexa-guest-final-reapply.log" >&2; exit 1;
    }
  [[ "$("${psql[@]}" -Atc "select
      md5((select prosrc from pg_proc where oid='atum.app_bot_status(uuid,text)'::regprocedure))='f853f38b201968cb707108102ba14671'
      and md5((select prosrc from pg_proc where oid='atum.app_bot_consent(uuid,text,integer,text)'::regprocedure))='d6521915225d84d10ca3971759d81b79'
      and md5((select prosrc from pg_proc where oid='atum.app_bot_consent(uuid,text,integer,text,text)'::regprocedure))='e2712edce52b4c268be6a6b930c9476a'
      and md5((select prosrc from pg_proc where oid='atum.app_bot_status_pre_0266(uuid,text)'::regprocedure))='1af7d552614e1cf2a998f46e0559e9df'
      and (select count(*) from pg_proc p join pg_namespace n on n.oid=p.pronamespace
        where p.proname like '%\_pre\_0266' escape '\\' and n.nspname in ('atum','atum_private'))=21
      and not has_function_privilege('service_role','atum.app_bot_status_pre_0266(uuid,text)','EXECUTE')
      and has_function_privilege('service_role','atum.app_bot_status(uuid,text)','EXECUTE')
      and not has_function_privilege('authenticated','atum.app_bot_status(uuid,text)','EXECUTE')
      and exists(select 1 from information_schema.columns
        where table_schema='atum_private' and table_name='app_bots' and column_name='guest_enabled')
      and exists(select 1 from atum.apps where id='337ead93-5add-4977-b4c9-88a6cdc531bc'
        and status='disabled' and active_version_id is null)")" == t ]] || {
    echo "0266 final reapply did not restore hashes, aliases, schema, seed or grants" >&2; exit 1;
  }
  for test_file in "$repo_root/supabase/tests/0185_app_bots.test.sql" \
    "$repo_root/supabase/tests/0266_skinexa_guest_authority.test.sql"; do
    "${psql[@]}" -At -f "$test_file" >"$cloud_data/skinexa-guest-final-tap.log" 2>&1 || {
      cat "$cloud_data/skinexa-guest-final-tap.log" >&2; exit 1;
    }
    cat "$cloud_data/skinexa-guest-final-tap.log"
    if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' \
        "$cloud_data/skinexa-guest-final-tap.log"; then exit 1; fi
    if ! awk '/^ok [0-9]+/ { tests++ } END { exit !(tests>0) }' \
        "$cloud_data/skinexa-guest-final-tap.log"; then
      echo "No executed assertions: 0266 final reapply $test_file" >&2; exit 1
    fi
  done
  echo "CLOUD_SKINEXA_GUEST_FINAL_REAPPLY_OK migration=0266 predecessor=0258/0244 guest_v2=true legacy_v1=true"
fi
if [[ "$cloud_max" > 0216 ]]; then
  # Prove both guard directions and leave the test cluster on the new body.
  "${psql[@]}" -1 -f "$repo_root/supabase/rollbacks/0217_cloud_admission_settlement.down.sql" \
    >"$cloud_data/settlement-rollback.log" 2>&1
  settlement_old_hash="$("${psql[@]}" -Atc "select md5(prosrc) from pg_proc where oid='atum.cloud_admission_settle(uuid,text,jsonb,integer)'::regprocedure")"
  [[ "$settlement_old_hash" == "fb7c253c3a5f5d9180eeec92c3da61d7" ]] || {
    echo "unexpected settlement rollback hash: $settlement_old_hash" >&2; exit 1;
  }
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0217_cloud_admission_settlement.sql" \
    >"$cloud_data/settlement-reapply.log" 2>&1
  settlement_new_hash="$("${psql[@]}" -Atc "select md5(prosrc) from pg_proc where oid='atum.cloud_admission_settle(uuid,text,jsonb,integer)'::regprocedure")"
  [[ "$settlement_new_hash" == "ce6416f7d0621e067184631cd97f3275" ]] || {
    echo "unexpected settlement reapply hash: $settlement_new_hash" >&2; exit 1;
  }
  echo "CLOUD_SETTLEMENT_ROLLBACK_OK old=$settlement_old_hash new=$settlement_new_hash"
fi
if [[ "$cloud_max" > 0160 ]]; then
  # The network proof commits authority transitions across separate connections.
  # Isolate its private operator/fixture rows from the older contention proof.
  "${psql[@]}" -c 'create database task_files template postgres'
  "${psql[@]}" -c "alter database task_files set atum.cloud_native_test='true'"
  ATUM_TASK_FILE_TEST_PORT="$cloud_port" ATUM_TASK_FILE_TEST_DATABASE=task_files ATUM_TASK_FILE_PSQL="$pg_bin/psql" \
    "${ATUM_DRIVE_TEST_NODE:-node}" --experimental-strip-types --test "$repo_root/services/drive-ingress/test/files.seam.test.ts"
fi
if [[ "$cloud_max" > 0181 ]]; then
  # S1 authority (0179-0182): route code to SQL, with the two-connection races.
  "${psql[@]}" -c 'create database s1_seam template postgres'
  ATUM_S1_PROOF_DATABASE_URL="postgresql://$(id -un)@127.0.0.1:$cloud_port/s1_seam" \
    "${ATUM_DRIVE_TEST_NODE:-node}" --experimental-strip-types "$repo_root/scripts/matrix-authority/s1-authority-seam.mjs"
fi
if [[ "$cloud_max" > 0223 ]]; then
  # H-F policy/CAS and claim ordering on separate real connections.
  "${psql[@]}" -c 'create database execution_policy_seam template postgres'
  ATUM_EXECUTION_POLICY_PROOF_DATABASE_URL="postgresql://$(id -un)@127.0.0.1:$cloud_port/execution_policy_seam" \
    "${ATUM_DRIVE_TEST_NODE:-node}" "$repo_root/scripts/matrix-authority/execution-policy-seam.mjs"
fi
if [[ "$cloud_max" > 0225 ]]; then
  # H-M carries the exact TypeScript snapshot and grant bytes across real SQL,
  # including concurrent CAS and the gateway's live-check projection.
  "${psql[@]}" -c 'create database managed_model_seam template postgres'
  ATUM_MANAGED_MODEL_PROOF_DATABASE_URL="postgresql://$(id -un)@127.0.0.1:$cloud_port/managed_model_seam" \
    "${ATUM_DRIVE_TEST_NODE:-node}" "$repo_root/scripts/matrix-authority/managed-model-seam.mjs"
fi
if [[ "$cloud_max" > 0249 ]]; then
  # 0250 carries the Shell's strict routine-command route (pack fixtures in, SQL answers out) across the real SQL: a
  # drift between the two languages' closed shapes fails here instead of as a production outage.
  "${psql[@]}" -c 'create database routine_command_seam template postgres'
  "${psql[@]}" -d routine_command_seam -1 -f "$repo_root/scripts/cloud-file-test-fixture.sql" \
    >"$cloud_data/routine-command-seam-fixture.log" 2>&1 || { cat "$cloud_data/routine-command-seam-fixture.log" >&2; exit 1; }
  ATUM_ROUTINE_COMMAND_PROOF_DATABASE_URL="postgresql://$(id -un)@127.0.0.1:$cloud_port/routine_command_seam" \
    "${ATUM_DRIVE_TEST_NODE:-node}" --experimental-strip-types --no-warnings "$repo_root/scripts/matrix-authority/routine-command-seam.mjs"
fi
# P-3 carries the workspace SQL/network seam on top of P-2. Once its migration is
# present, a missing seam is an assembly error; it must never silently skip acceptance.
if [[ -f "$repo_root/supabase/migrations/0178_cloud_workspace_transactions.sql" && "$cloud_max" > 0177 ]]; then
  workspace_seam="$repo_root/services/drive-ingress/test/workspace-sql.seam.test.ts"
  [[ -f "$workspace_seam" ]] || { echo "missing workspace SQL seam" >&2; exit 1; }
  "${psql[@]}" -c 'create database workspace_seam template postgres'
  "${psql[@]}" -c "alter database workspace_seam set atum.cloud_native_test='true'"
  ATUM_TASK_FILE_TEST_PORT="$cloud_port" ATUM_WORKSPACE_TEST_DATABASE=workspace_seam ATUM_TASK_FILE_PSQL="$pg_bin/psql" \
    "${ATUM_DRIVE_TEST_NODE:-node}" --experimental-strip-types --test "$workspace_seam"
fi
if [[ -n "${ATUM_LOCAL_PREFERENCE_APP_REPO:-}" ]]; then
  app_root="$ATUM_LOCAL_PREFERENCE_APP_REPO"
  if [[ ! -f "$app_root/packages/cloud-controller/test/local-preference-seam.test.ts" ]]; then
    echo "missing native local-preference seam test" >&2; exit 1
  fi
  "${psql[@]}" -c 'create database local_preference_seam template postgres'
  "${psql[@]}" -d local_preference_seam -1 -f "$repo_root/scripts/cloud-file-test-fixture.sql" >"$cloud_data/preference-seam.log" 2>&1
  (
    cd "$app_root/packages/cloud-controller"
    ATUM_LOCAL_PREFERENCE_PLATFORM="$repo_root" ATUM_LOCAL_PREFERENCE_DATABASE=local_preference_seam \
      ATUM_CLOUD_TEST_PORT="$cloud_port" PG_BIN="$pg_bin" \
      "${ATUM_DRIVE_TEST_NODE:-node}" "$app_root/packages/cloud-controller/node_modules/vitest/vitest.mjs" run test/local-preference-seam.test.ts
  )
fi

# The seams above ran on the state the inherited stack leaves, which is the state they were written
# for: routine-command-seam.mjs, for one, predates 0273's rule that a default brief waits for a
# reported owner time zone. The migrations the inherited stack peeled now go back on, in order, each
# with its suites. The older contention proof runs after them because it commits rows into this
# database (a controller credential that 0279's suite also inserts).
if [[ "$cloud_max" > 0272 ]]; then
  # The morning brief goes back on over the restored 0253.
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0273_main_agent_morning_brief.sql" \
    >"$cloud_data/morning-brief-reapply.log" 2>&1 || { cat "$cloud_data/morning-brief-reapply.log" >&2; exit 1; }
  morning_brief_suites=("$repo_root/supabase/tests/0273_main_agent_morning_brief.test.sql")
  if [[ "$cloud_max" > 0273 ]]; then
    "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0274_morning_brief_v3.sql" \
      >"$cloud_data/morning-brief-v3-reapply.log" 2>&1 || { cat "$cloud_data/morning-brief-v3-reapply.log" >&2; exit 1; }
    morning_brief_suites+=("$repo_root/supabase/tests/0274_morning_brief_v3.test.sql")
  fi
  for test_file in "${morning_brief_suites[@]}"; do
    "${psql[@]}" -At -f "$test_file" >"$cloud_data/morning-brief-reapply-tap.log" 2>&1 || {
      cat "$cloud_data/morning-brief-reapply-tap.log" >&2; exit 1;
    }
    cat "$cloud_data/morning-brief-reapply-tap.log"
    if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' "$cloud_data/morning-brief-reapply-tap.log"; then exit 1; fi
    if ! awk '/^ok [0-9]+/ { tests++ } END { exit !(tests>0) }' "$cloud_data/morning-brief-reapply-tap.log"; then
      echo "No executed assertions: $test_file" >&2; exit 1
    fi
  done
  echo "CLOUD_MORNING_BRIEF_REAPPLY_OK up=0273..0274 predecessor=0253"
fi
if [[ "$cloud_max" > 0274 ]]; then
  # 0316 depends on 0275's delivery columns and wrapped controller body. The inherited rollback
  # stack peels 0275 before 0257, so restore it in sequence before Team Space, placement and 0316.
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0275_silent_occurrence_delivery.sql" \
    >"$cloud_data/silent-occurrence-reapply.log" 2>&1 || {
      cat "$cloud_data/silent-occurrence-reapply.log" >&2; exit 1;
    }
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0275_silent_occurrence_delivery.test.sql" \
    >"$cloud_data/silent-occurrence-reapply-tap.log" 2>&1 || {
      cat "$cloud_data/silent-occurrence-reapply-tap.log" >&2; exit 1;
    }
  cat "$cloud_data/silent-occurrence-reapply-tap.log"
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' \
      "$cloud_data/silent-occurrence-reapply-tap.log"; then exit 1; fi
  if ! awk '/^ok [0-9]+/ { tests++ } END { exit !(tests>0) }' \
      "$cloud_data/silent-occurrence-reapply-tap.log"; then
    echo "No executed assertions: 0275 final reapply" >&2; exit 1
  fi
  echo "CLOUD_SILENT_OCCURRENCE_REAPPLY_OK migration=0275 predecessor=0274 assertions=$(grep -c '^ok ' "$cloud_data/silent-occurrence-reapply-tap.log")"
fi
if [[ "$cloud_max" > 0278 ]]; then
  # Team Space goes back on once the inherited stack has restored every older migration. Its suites
  # run on that state: the inherited stack ran 0225, 0248 and 0267 on the pre-Team-Space state, and
  # these are the Team Space files themselves.
  for version in 0276_team_space_offboarding 0277_team_space_administration \
      0278_team_space_channel_admission 0279_team_space_conversations_files; do
    "${psql[@]}" -1 -f "$repo_root/supabase/migrations/$version.sql" >"$cloud_data/$version-stack-reapply.log" 2>&1 || {
      cat "$cloud_data/$version-stack-reapply.log" >&2; exit 1;
    }
  done
  if [[ "$cloud_max" > 0285 ]]; then
    "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0286_team_space_conversation_room_lifecycle.sql" \
      >"$cloud_data/0286_team_space_conversation_room_lifecycle-stack-reapply.log" 2>&1 || {
      cat "$cloud_data/0286_team_space_conversation_room_lifecycle-stack-reapply.log" >&2; exit 1;
    }
  fi
  [[ "$("${psql[@]}" -Atc "select to_regprocedure('atum.company_admin_command(uuid,text,uuid,uuid,jsonb)') is not null
    and to_regprocedure('atum.company_channel_command_v14(uuid,uuid,uuid,jsonb)') is not null
    and to_regprocedure('atum.company_drive_file_status_v12(uuid,jsonb)') is not null
    and not exists(select 1 from atum_private.company_channels where visibility='company')")" == t ]] || {
    echo "the Team Space stack did not reapply over the restored older migrations" >&2; exit 1;
  }
  for test_file in "$repo_root/supabase/tests/0225_team_space_company_drive_files.test.sql" \
    "$repo_root/supabase/tests/0248_company_workspace_v1_1_platform.test.sql" \
    "$repo_root/supabase/tests/0267_company_account_deletion_hook.test.sql" \
    "$repo_root/supabase/tests/0277_team_space_administration.test.sql" \
    "$repo_root/supabase/tests/0278_team_space_channel_admission.test.sql" \
    "$repo_root/supabase/tests/0279_team_space_conversations_files.test.sql" \
    "$repo_root/supabase/tests/0286_team_space_conversation_room_lifecycle.test.sql"; do
    [[ "${test_file##*/}" == 0286_* && "$cloud_max" < 0286 ]] && continue
    "${psql[@]}" -At -f "$test_file" >"$cloud_data/team-space-stack-reapply-tap.log" 2>&1 || {
      cat "$cloud_data/team-space-stack-reapply-tap.log" >&2; exit 1;
    }
    cat "$cloud_data/team-space-stack-reapply-tap.log"
    if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' "$cloud_data/team-space-stack-reapply-tap.log"; then exit 1; fi
    if ! awk '/^ok [0-9]+/ { tests++ } END { exit !(tests>0) }' "$cloud_data/team-space-stack-reapply-tap.log"; then
      echo "No executed assertions: $test_file" >&2; exit 1
    fi
  done
  if [[ "$cloud_max" > 0285 ]]; then
    echo "CLOUD_TEAM_SPACE_STACK_REAPPLY_OK up=0276..0286 suites=0225,0248,0267,0277,0278,0279,0286"
  else
    echo "CLOUD_TEAM_SPACE_STACK_REAPPLY_OK up=0276..0279 suites=0225,0248,0267,0277,0278,0279"
  fi

  # The legacy channel command takes the company lock before the channel lock, as every admission
  # writer does. One session holds the company lock (as join, leave and invite do) and asks for the
  # channel only after a second session has started the legacy archive. With the order inverted the
  # two wait on each other and PostgreSQL aborts one with `deadlock detected`; in order, the archive
  # simply waits for the company lock and both finish.
  lock_db=team_space_lock_order
  "${psql[@]}" -c "create database $lock_db template postgres" >/dev/null
  lock_psql=("$pg_bin/psql" -X -q -h 127.0.0.1 -p "$cloud_port" -d "$lock_db" -v ON_ERROR_STOP=1 -At)
  lock_ids="$("${lock_psql[@]}" -f "$repo_root/scripts/cloud-team-space-lock-order-fixture.sql" \
    2>"$cloud_data/lock-order-fixture.log" | tail -n 1)" || { cat "$cloud_data/lock-order-fixture.log" >&2; exit 1; }
  IFS='|' read -r lock_owner lock_company lock_channel <<<"$lock_ids"
  [[ -n "$lock_owner" && -n "$lock_company" && -n "$lock_channel" ]] || {
    cat "$cloud_data/lock-order-fixture.log" >&2; echo "the lock-order fixture produced no ids" >&2; exit 1;
  }
  "${lock_psql[@]}" -c "begin; set local statement_timeout='30s';
    select 1 from atum_private.company_workspaces where principal='$lock_company' for update;
    select pg_sleep(4);
    select 1 from atum_private.company_channels where id='$lock_channel' for update; commit;" \
    >"$cloud_data/lock-order-holder.log" 2>&1 &
  lock_holder=$!
  sleep 1
  "${lock_psql[@]}" -c "set statement_timeout='30s'; select atum.company_channel_command('$lock_owner','archive',
    '$lock_company','$lock_channel',jsonb_build_object('requestId',gen_random_uuid()))#>>'{channel,state}'" \
    >"$cloud_data/lock-order-archive.log" 2>&1 &
  lock_archive=$!
  lock_holder_status=0; lock_archive_status=0
  wait "$lock_holder" || lock_holder_status=$?
  wait "$lock_archive" || lock_archive_status=$?
  if grep -qi 'deadlock detected' "$cloud_data/lock-order-holder.log" "$cloud_data/lock-order-archive.log" ||
      [[ "$lock_holder_status" -ne 0 || "$lock_archive_status" -ne 0 ]] ||
      [[ "$(tail -n 1 "$cloud_data/lock-order-archive.log")" != archived ]]; then
    cat "$cloud_data/lock-order-holder.log" "$cloud_data/lock-order-archive.log" >&2
    echo "the legacy channel archive inverted the company/channel lock order" >&2; exit 1
  fi
  "${psql[@]}" -c "drop database $lock_db" >/dev/null
  echo "CLOUD_TEAM_SPACE_LOCK_ORDER_OK company_then_channel=true deadlock=none archive=archived"
fi
if [[ "$cloud_max" > 0301 ]]; then
  # 0302 goes back on over the rebuilt execution bodies, restoring the head
  # state before the final 0314 reapply above the whole stack.
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0302_agent_placement_connection_platform.sql" \
    >"$cloud_data/agent-placement-reapply.log" 2>&1 || {
      cat "$cloud_data/agent-placement-reapply.log" >&2; exit 1;
    }
  [[ "$("${psql[@]}" -Atc "select to_regclass('atum_private.agent_home_owner_preflights') is not null
      and to_regprocedure('atum_private.matrix_execution_desired_pre_0302(uuid,uuid)') is not null")" == t ]] || {
    echo "0302 reapply did not restore the placement/connection platform" >&2; exit 1;
  }
  echo "CLOUD_AGENT_PLACEMENT_REAPPLY_OK migration=0302 predecessor=0301"
  if [[ "$cloud_max" > 0331 ]]; then
    "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0332_agent_home_move_platform.sql" \
      >"$cloud_data/agent-home-move-stack-reapply.log" 2>&1 || {
        cat "$cloud_data/agent-home-move-stack-reapply.log" >&2; exit 1;
      }
    echo "CLOUD_AGENT_HOME_MOVE_REAPPLY_OK migration=0332 predecessor=0302"
  fi
fi
if [[ "$cloud_max" > 0306 ]]; then
  # The inherited 0248 rollback/reapply proof restores the historical pilot
  # admission body. Put 0307's open-creation successor back before later Team
  # Space consumers such as 0317 exercise fresh company creation.
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0307_team_space_open_creation.sql" \
    >"$cloud_data/team-space-open-creation-reapply.log" 2>&1 || {
      cat "$cloud_data/team-space-open-creation-reapply.log" >&2; exit 1;
    }
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0307_team_space_open_creation.test.sql" \
    >"$cloud_data/team-space-open-creation-reapply-tap.log" 2>&1 || {
      cat "$cloud_data/team-space-open-creation-reapply-tap.log" >&2; exit 1;
    }
  cat "$cloud_data/team-space-open-creation-reapply-tap.log"
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' \
      "$cloud_data/team-space-open-creation-reapply-tap.log"; then exit 1; fi
  team_space_open_assertions="$(grep -c '^ok ' "$cloud_data/team-space-open-creation-reapply-tap.log")"
  if [[ "$team_space_open_assertions" -le 0 ]]; then
    echo "No executed assertions: 0307 final reapply" >&2; exit 1
  fi
  echo "CLOUD_TEAM_SPACE_OPEN_CREATION_REAPPLY_OK migration=0307 predecessor=0306 assertions=$team_space_open_assertions"
fi
if [[ "$cloud_max" > 0313 ]]; then
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0314_agent_hire_billing.sql" \
    >"$cloud_data/agent-hire-reapply.log" 2>&1 || {
      cat "$cloud_data/agent-hire-reapply.log" >&2; exit 1;
    }
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0314_agent_hire_billing.test.sql" \
    >"$cloud_data/agent-hire-reapply-tap.log" 2>&1 || {
      cat "$cloud_data/agent-hire-reapply-tap.log" >&2; exit 1;
    }
  cat "$cloud_data/agent-hire-reapply-tap.log"
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' "$cloud_data/agent-hire-reapply-tap.log"; then exit 1; fi
  if ! awk '/^ok [0-9]+/ { tests++ } END { exit !(tests>0) }' "$cloud_data/agent-hire-reapply-tap.log"; then
    echo "No executed assertions: 0314 final reapply" >&2; exit 1
  fi
  echo "CLOUD_AGENT_HIRE_REAPPLY_OK migration=0314 predecessors=0268,0269,0151"
fi
if [[ "$cloud_max" > 0314 ]]; then
  # The full rollback stack peeled the higher migrations before inspecting
  # older guarded bodies. Restore the exact forward files in ascending order.
  # Each independent suite runs immediately after its migration; 0315's suite
  # is the one exception because its current assertions include 0319's burst
  # correction and therefore run after that dependent overlay is restored.
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0315_bot_api_authority.sql" \
    >"$cloud_data/bot-api-authority-reapply.log" 2>&1 || {
      cat "$cloud_data/bot-api-authority-reapply.log" >&2; exit 1;
    }
fi
if [[ "$cloud_max" > 0315 ]]; then
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0316_builtin_followup_sweeps.sql" \
    >"$cloud_data/agent-sweep-reapply.log" 2>&1 || {
      cat "$cloud_data/agent-sweep-reapply.log" >&2; exit 1;
    }
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0316_builtin_followup_sweeps.test.sql" \
    >"$cloud_data/agent-sweep-reapply-tap.log" 2>&1 || {
      cat "$cloud_data/agent-sweep-reapply-tap.log" >&2; exit 1;
    }
  cat "$cloud_data/agent-sweep-reapply-tap.log"
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' \
      "$cloud_data/agent-sweep-reapply-tap.log"; then exit 1; fi
  agent_sweep_reapply_assertions="$(grep -c '^ok ' "$cloud_data/agent-sweep-reapply-tap.log")"
  [[ "$agent_sweep_reapply_assertions" -gt 0 ]] || {
    echo "No executed assertions: 0316 final reapply" >&2; exit 1;
  }
  echo "CLOUD_AGENT_SWEEP_REAPPLY_OK migration=0316 predecessor=0314 assertions=$agent_sweep_reapply_assertions"
fi
if [[ "$cloud_max" > 0316 ]]; then
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0317_company_avatar.sql" \
    >"$cloud_data/0317_company_avatar-stack-reapply.log" 2>&1 || {
      cat "$cloud_data/0317_company_avatar-stack-reapply.log" >&2; exit 1;
    }
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0317_company_avatar.test.sql" \
    >"$cloud_data/0317_company_avatar-stack-reapply-tap.log" 2>&1 || {
      cat "$cloud_data/0317_company_avatar-stack-reapply-tap.log" >&2; exit 1;
    }
  cat "$cloud_data/0317_company_avatar-stack-reapply-tap.log"
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' \
      "$cloud_data/0317_company_avatar-stack-reapply-tap.log"; then exit 1; fi
  company_avatar_assertions="$(grep -c '^ok ' "$cloud_data/0317_company_avatar-stack-reapply-tap.log")"
  if [[ "$company_avatar_assertions" -le 0 ]]; then
    echo "No executed assertions: 0317 final reapply" >&2; exit 1
  fi
  echo "CLOUD_COMPANY_AVATAR_REAPPLY_OK migration=0317 predecessor=0316 assertions=$company_avatar_assertions"
fi
if [[ "$cloud_max" > 0317 ]]; then
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0318_look_packs.sql" \
    >"$cloud_data/look-pack-final-reapply.log" 2>&1 || {
      cat "$cloud_data/look-pack-final-reapply.log" >&2; exit 1;
    }
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0318_look_packs.test.sql" \
    >"$cloud_data/look-pack-final-reapply-tap.log" 2>&1 || {
      cat "$cloud_data/look-pack-final-reapply-tap.log" >&2; exit 1;
    }
  cat "$cloud_data/look-pack-final-reapply-tap.log"
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' \
      "$cloud_data/look-pack-final-reapply-tap.log"; then exit 1; fi
  reapply_assertions="$(grep -c '^ok ' "$cloud_data/look-pack-final-reapply-tap.log")"
  [[ "$reapply_assertions" -gt 0 ]] || { echo "No executed assertions: 0318 final reapply" >&2; exit 1; }
  cloud_test_assertions=$((cloud_test_assertions+reapply_assertions))
  echo "CLOUD_LOOK_PACK_ROLLBACK_REAPPLY_OK migration=0318 pgTAP=$reapply_assertions"
fi
if [[ "$cloud_max" > 0318 ]]; then
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0319_bot_api_send_burst.sql" \
    >"$cloud_data/bot-api-send-burst-reapply.log" 2>&1 || {
      cat "$cloud_data/bot-api-send-burst-reapply.log" >&2; exit 1;
    }
fi
if [[ "$cloud_max" > 0320 ]]; then
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0321_company_ai_identity.sql" \
    >"$cloud_data/company-ai-identity-reapply.log" 2>&1 || {
      cat "$cloud_data/company-ai-identity-reapply.log" >&2; exit 1;
    }
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0321_company_ai_identity.test.sql" \
    >"$cloud_data/company-ai-identity-reapply-tap.log" 2>&1 || {
      cat "$cloud_data/company-ai-identity-reapply-tap.log" >&2; exit 1;
    }
  cat "$cloud_data/company-ai-identity-reapply-tap.log"
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' \
      "$cloud_data/company-ai-identity-reapply-tap.log"; then exit 1; fi
  company_ai_assertions="$(grep -c '^ok ' "$cloud_data/company-ai-identity-reapply-tap.log")"
  [[ "$company_ai_assertions" -gt 0 ]] || { echo "No executed assertions: 0321 final reapply" >&2; exit 1; }
  echo "CLOUD_COMPANY_AI_IDENTITY_REAPPLY_OK migration=0321 predecessor=0319 assertions=$company_ai_assertions"
fi
if [[ "$cloud_max" > 0314 ]]; then
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0315_bot_api_authority.test.sql" \
    >"$cloud_data/bot-api-authority-reapply-tap.log" 2>&1 || {
      cat "$cloud_data/bot-api-authority-reapply-tap.log" >&2; exit 1;
    }
  cat "$cloud_data/bot-api-authority-reapply-tap.log"
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' "$cloud_data/bot-api-authority-reapply-tap.log"; then exit 1; fi
  bot_api_assertions="$(grep -c '^ok ' "$cloud_data/bot-api-authority-reapply-tap.log")"
  if [[ "$bot_api_assertions" -le 0 ]]; then
    echo "No executed assertions: 0315 final reapply" >&2; exit 1
  fi
  echo "CLOUD_BOT_API_AUTHORITY_REAPPLY_OK migration=0315 predecessor=0314 assertions=$bot_api_assertions"
fi
if [[ "$cloud_max" > 0318 ]]; then
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0319_bot_api_send_burst.test.sql" \
    >"$cloud_data/bot-api-send-burst-reapply-tap.log" 2>&1 || {
      cat "$cloud_data/bot-api-send-burst-reapply-tap.log" >&2; exit 1;
    }
  cat "$cloud_data/bot-api-send-burst-reapply-tap.log"
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' \
      "$cloud_data/bot-api-send-burst-reapply-tap.log"; then exit 1; fi
  bot_api_0319_assertions="$(grep -c '^ok ' "$cloud_data/bot-api-send-burst-reapply-tap.log")"
  if [[ "$bot_api_0319_assertions" -le 0 ]]; then
    echo "No executed assertions: 0319 final reapply" >&2; exit 1
  fi
  echo "CLOUD_BOT_API_SEND_BURST_REAPPLY_OK migration=0319 predecessor=0315 assertions=$bot_api_0319_assertions"
fi
if [[ "$cloud_max" > 0326 ]]; then
  # Restore 0327 only after the previous 0319 maximum is back, preserving the
  # global ascending reapply order across the reserved 0320-0326 allocations.
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0327_morning_brief_v4.sql" \
    >"$cloud_data/morning-brief-v4-reapply.log" 2>&1 || {
      cat "$cloud_data/morning-brief-v4-reapply.log" >&2; exit 1;
    }
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0327_morning_brief_v4.test.sql" \
    >"$cloud_data/morning-brief-v4-reapply-tap.log" 2>&1 || {
      cat "$cloud_data/morning-brief-v4-reapply-tap.log" >&2; exit 1;
    }
  cat "$cloud_data/morning-brief-v4-reapply-tap.log"
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' \
      "$cloud_data/morning-brief-v4-reapply-tap.log"; then exit 1; fi
  morning_brief_v4_assertions="$(grep -c '^ok ' "$cloud_data/morning-brief-v4-reapply-tap.log")"
  if [[ "$morning_brief_v4_assertions" -le 0 ]]; then
    echo "No executed assertions: 0327 final reapply" >&2; exit 1
  fi
  echo "CLOUD_MORNING_BRIEF_V4_REAPPLY_OK migration=0327 after=0319 assertions=$morning_brief_v4_assertions"
fi
if [[ "$cloud_max" > 0321 ]]; then
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0322_company_ai_funding.sql" \
    >"$cloud_data/company-ai-funding-final-reapply.log" 2>&1 || {
      cat "$cloud_data/company-ai-funding-final-reapply.log" >&2;exit 1;
    }
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0322_company_ai_funding.test.sql" \
    >"$cloud_data/company-ai-funding-final-reapply-tap.log" 2>&1 || {
      cat "$cloud_data/company-ai-funding-final-reapply-tap.log" >&2;exit 1;
    }
  cat "$cloud_data/company-ai-funding-final-reapply-tap.log"
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' \
      "$cloud_data/company-ai-funding-final-reapply-tap.log"; then exit 1;fi
  company_funding_assertions="$(grep -c '^ok ' "$cloud_data/company-ai-funding-final-reapply-tap.log")"
  [[ "$company_funding_assertions" -gt 0 ]] || {
    echo "No executed assertions: 0322 final reapply" >&2;exit 1;
  }
  echo "CLOUD_COMPANY_AI_FUNDING_REAPPLY_OK migration=0322 assertions=$company_funding_assertions"
fi
if [[ "${board_stack_peeled_for_inherited:-false}" == true ]]; then
  for version in 0320_team_space_project_brain_admission 0324_company_master_board \
      0325_company_project_board_summary 0326_company_board_automation \
      0329_company_reader_controller_facts 0334_company_verified_event_facts \
      0343_company_board_welcome 0348_company_board_live_revision \
      0351_company_board_v11_platform; do
    [[ "${version:0:4}" > "$cloud_max" ]] && continue
    "${psql[@]}" -1 -f "$repo_root/supabase/migrations/$version.sql" \
      >"$cloud_data/$version-final-reapply.log" 2>&1 || {
      cat "$cloud_data/$version-final-reapply.log" >&2; exit 1;
    }
  done
  board_final_assertions=0
  for stem in 0320_team_space_project_brain_admission 0324_company_master_board \
      0325_company_project_board_summary 0326_company_board_automation \
      0329_company_reader_controller_facts 0343_company_board_welcome \
      0348_company_board_live_revision 0351_company_board_v11_platform; do
    [[ "${stem:0:4}" > "$cloud_max" ]] && continue
    "${psql[@]}" -At -f "$repo_root/supabase/tests/$stem.test.sql" \
      >"$cloud_data/$stem-final-reapply-tap.log" 2>&1 || {
      cat "$cloud_data/$stem-final-reapply-tap.log" >&2; exit 1;
    }
    if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' \
        "$cloud_data/$stem-final-reapply-tap.log"; then
      cat "$cloud_data/$stem-final-reapply-tap.log" >&2; exit 1
    fi
    stem_assertions="$(grep -c '^ok ' "$cloud_data/$stem-final-reapply-tap.log")"
    [[ "$stem_assertions" -gt 0 ]] || { echo "No executed assertions: $stem final reapply" >&2; exit 1; }
    board_final_assertions=$((board_final_assertions+stem_assertions))
  done
  cloud_test_assertions=$((cloud_test_assertions+board_final_assertions))
  echo "CLOUD_COMPANY_BOARD_FINAL_REAPPLY_OK up=0320,0324,0325,0326,0329,0334${board_welcome_up}${board_extensions_up} pgTAP=$board_final_assertions"
fi
if [[ "$cloud_max" > 0327 ]]; then
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0328_agent_sweep_warmup.sql" \
    >"$cloud_data/agent-sweep-warmup-reapply.log" 2>&1 || {
      cat "$cloud_data/agent-sweep-warmup-reapply.log" >&2; exit 1;
    }
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0328_agent_sweep_warmup.test.sql" \
    >"$cloud_data/agent-sweep-warmup-reapply-tap.log" 2>&1 || {
      cat "$cloud_data/agent-sweep-warmup-reapply-tap.log" >&2; exit 1;
    }
  cat "$cloud_data/agent-sweep-warmup-reapply-tap.log"
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' \
      "$cloud_data/agent-sweep-warmup-reapply-tap.log"; then exit 1; fi
  warmup_assertions="$(grep -c '^ok ' "$cloud_data/agent-sweep-warmup-reapply-tap.log")"
  [[ "$warmup_assertions" -gt 0 ]] || { echo "No executed assertions: 0328 final reapply" >&2; exit 1; }
  cloud_test_assertions=$((cloud_test_assertions+warmup_assertions))
  echo "CLOUD_AGENT_SWEEP_WARMUP_ROLLBACK_REAPPLY_OK migration=0328 predecessor=0319 assertions=$warmup_assertions"
fi
python3 "$repo_root/scripts/test-cloud-contention.py"
python3 "$repo_root/scripts/test-sweep-release-contention.py"
if [[ "$cloud_max" > 0322 ]]; then
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/0323_company_ai_execution.sql" \
    >"$cloud_data/company-ai-execution-final-reapply.log" 2>&1 || {
      cat "$cloud_data/company-ai-execution-final-reapply.log" >&2;exit 1;
    }
  "${psql[@]}" -At -f "$repo_root/supabase/tests/0323_company_ai_execution.test.sql" \
    >"$cloud_data/company-ai-execution-final-reapply-tap.log" 2>&1 || {
      cat "$cloud_data/company-ai-execution-final-reapply-tap.log" >&2;exit 1;
    }
  cat "$cloud_data/company-ai-execution-final-reapply-tap.log"
  if awk '/^not ok|Looks like you|^ERROR:/ { bad=1 } END { exit !bad }' \
      "$cloud_data/company-ai-execution-final-reapply-tap.log"; then exit 1;fi
  company_execution_assertions="$(grep -c '^ok ' "$cloud_data/company-ai-execution-final-reapply-tap.log")"
  [[ "$company_execution_assertions" -gt 0 ]] || {
    echo "No executed assertions: 0323 final reapply" >&2;exit 1;
  }
  echo "CLOUD_COMPANY_AI_EXECUTION_REAPPLY_OK migration=0323 assertions=$company_execution_assertions"
fi

if [[ "$cloud_max" == 0219 ]]; then
  # Prove the operational down file after every forward and contention seam has
  # finished. Replaying it must preserve the restored 0214 entry point rather
  # than deleting it on the second invocation.
  "${psql[@]}" -f "$repo_root/supabase/rollbacks/0219_agent_service_status_cursors.down.sql" >/dev/null
  "${psql[@]}" -f "$repo_root/supabase/rollbacks/0219_agent_service_status_cursors.down.sql" >/dev/null
  rollback_hash="$("${psql[@]}" -Atc "select md5(prosrc) from pg_proc where oid='atum.cloud_controller_lease(uuid,jsonb)'::regprocedure")"
  [[ "$rollback_hash" == a0a7ced681929f6ba7126f91ea8c7225 ]] || {
    echo "0219 rollback did not restore the reviewed 0214 lease body" >&2; exit 1;
  }
  rollback_residue="$("${psql[@]}" -Atc "select count(*) from pg_proc where oid in (
    to_regprocedure('atum.agent_service_status(uuid,uuid)'),
    to_regprocedure('atum.cloud_controller_room_cursors(uuid,text,uuid,jsonb)'),
    to_regprocedure('atum_private.cloud_controller_lease_inner(uuid,jsonb)'))")"
  [[ "$rollback_residue" == 0 ]] || { echo "0219 rollback left functions behind" >&2; exit 1; }
  echo "CLOUD_0219_ROLLBACK_OK repeated=2 lease_md5=$rollback_hash"
fi
if [[ -z "$cloud_test_only" ]]; then
  echo "CLOUD_NATIVE_OK assertions=$cloud_test_assertions migrations=$cloud_count max=$cloud_max"
fi
