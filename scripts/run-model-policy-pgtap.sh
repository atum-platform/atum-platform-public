#!/usr/bin/env bash
set -euo pipefail
# Historical policy suites must exercise their reviewed predecessor, not a later
# model identity. Reuse the guarded production down migration, but strip its
# transaction delimiters so the suite's ROLLBACK also undoes the restore.
# Usage: bash scripts/run-model-policy-pgtap.sh <suite.sql> <psql command + args...>
suite="$1"; shift
repo_root="$(cd "$(dirname "$0")/.." && pwd)"
suite_name="$(basename "$suite")"
# Reuse source migrations instead of mirroring function bodies in fixtures.
restore_function() {
  local migration="$1" function_name="$2"
  awk -v name="$function_name(" '
    /^create (or replace )?function / && index($0, "function " name) {
      sub(/^create function /, "create or replace function "); in_function=1
    }
    in_function { print }
    in_function && /[$][$];$/ { in_function=0 }
  ' "$repo_root"/supabase/migrations/"${migration}"_*.sql
}
strip_transaction() { sed '/^begin;$/d; /^commit;$/d' "$1"; }
unwind_scoped_work_if_installed() {
  local installed
  installed="$("$@" -Atc "select to_regprocedure('atum.scoped_work_route(text,text,text,text,uuid,text,text)') is not null")"
  if [[ "$("$@" -Atc "select to_regprocedure('atum.scoped_work_stop_route(text,text,text,text,uuid)') is not null")" == t ]]; then
    strip_transaction "$repo_root/supabase/rollbacks/0687_scoped_work_withdrawal.down.sql"
  fi
  if [[ "$installed" == t ]]; then
    strip_transaction "$repo_root/supabase/rollbacks/0681_scoped_work_relay.down.sql"
  fi
}
# 0680 wraps company_base_mac_* and other tail RPCs. Unwind it before 0676/0646 rollback tests.
unwind_single_rpc_0680_if_installed() {
  local installed
  installed="$("$@" -Atc "select to_regprocedure('atum.matrix_app_connection_states_batch(uuid,uuid[])') is not null")"
  if [[ "$installed" == t ]]; then
    strip_transaction "$repo_root/supabase/rollbacks/0680_single_rpc_app_states_and_matrix_tail.down.sql"
  fi
}
# 0679 wraps company_work_* in single-RPC admission helpers. Unwind it before 0646's rollback test.
unwind_single_rpc_0679_if_installed() {
  local installed
  installed="$("$@" -Atc "select to_regprocedure('atum.company_work_capabilities_list(uuid)') is not null")"
  if [[ "$installed" == t ]]; then
    strip_transaction "$repo_root/supabase/rollbacks/0679_single_rpc_work_phone_company_work.down.sql"
  fi
}
# 0677 reads the room, adoption and Base Mac authorities. Restore the
# original channel trigger before historical suites unwind those dependencies.
unwind_company_onboarding_if_installed() {
  local installed
  installed="$("$@" -Atc "select to_regclass('atum_private.company_s4_onboarding_config') is not null")"
  if [[ "$installed" == t ]]; then
    strip_transaction "$repo_root/supabase/rollbacks/0677_company_s4_onboarding.down.sql"
  fi
}
# 0676 depends on 0672's company_rollout_is_held. Unwind it before 0672 when installed.
unwind_company_base_mac_if_installed() {
  local installed
  installed="$("$@" -Atc "select to_regclass('atum_private.company_base_macs') is not null")"
  if [[ "$installed" == t ]]; then
    strip_transaction "$repo_root/supabase/rollbacks/0676_company_base_macs.down.sql"
  fi
}
# 0683 calls work_multimac_company_host. Keep 0675's dependent check intact and
# unwind unused enrollment, publication and admission in the historical suite's own transaction.
unwind_personal_mac_if_installed() {
  local installed
  installed="$("$@" -Atc "select to_regclass('atum_private.personal_mac_registrations') is not null")"
  if [[ "$installed" == t ]]; then
    strip_transaction "$repo_root/supabase/rollbacks/0686_personal_mac_enrollment.down.sql"
  fi
  installed="$("$@" -Atc "select to_regprocedure('atum_private.personal_mac_start_send(uuid,uuid,jsonb,text)') is not null")"
  if [[ "$installed" == t ]]; then
    strip_transaction "$repo_root/supabase/rollbacks/0685_personal_mac_send.down.sql"
  fi
  installed="$("$@" -Atc "select to_regclass('atum_private.personal_mac_turns') is not null")"
  if [[ "$installed" == t ]]; then
    strip_transaction "$repo_root/supabase/rollbacks/0683_personal_mac_admission.down.sql"
  fi
}
# 0675 changes 0668's Mac order and snapshot revision bodies.
unwind_multimac_if_installed() {
  local installed
  installed="$("$@" -Atc "select to_regclass('atum_private.work_relay_priority') is not null")"
  if [[ "$installed" == t ]]; then
    unwind_personal_mac_if_installed "$@"
    strip_transaction "$repo_root/supabase/rollbacks/0675_work_relay_priority.down.sql"
  fi
}
# 0673 changes both 0564's s2_company_turn and 0646's company Work dependencies.
# Restore their reviewed bodies first, inside the historical suite's transaction.
unwind_company_s2_if_installed() {
  local installed
  installed="$("$@" -Atc "select to_regclass('atum_private.company_s2_adoptions') is not null")"
  if [[ "$installed" == t ]]; then
    strip_transaction "$repo_root/supabase/rollbacks/0673_company_s2_adoption.down.sql"
  fi
}
# A `docker exec [-i] <container> psql ...` command reads its files inside the container. Copy the staged SQL there and
# set staged_dir to the path psql can read; for a host psql that is the local directory itself.
staged_container=""
stage_sql() {
  local dir="$1" arg; shift
  staged_dir="$dir"
  [[ "${1:-}" == docker && "${2:-}" == exec ]] || return 0
  for arg in "${@:3}"; do
    case "$arg" in
      -*) ;;
      *) staged_container="$arg"; break ;;
    esac
  done
  [[ -n "$staged_container" ]] || return 0
  staged_dir="/tmp/$(basename "$dir")"
  docker cp "$dir" "$staged_container:$staged_dir"
}
unstage_sql() {
  python3 -c "import shutil,sys; shutil.rmtree(sys.argv[1], ignore_errors=True)" "$1"
  if [[ -n "$staged_container" ]]; then docker exec "$staged_container" rm -rf "$staged_dir" >/dev/null 2>&1 || true; fi
}
case "$suite_name" in
  0512_native_mac_ssh_registry.test.sql|0514_native_mac_bridge.test.sql|0515_chatgpt_relay_native_ssh.test.sql)
    # These suites pin the retired owner-wide API. Restore its state inside the
    # suite's rollback. 0563's own suite exercises the live scoped API.
    if [[ "$("$@" -Atc "select to_regprocedure('atum_private.native_mac_publish_key(uuid,uuid,text,text,uuid,integer)') is not null")" == t ]]; then
      checkpoint="$(mktemp "${TMPDIR:-/tmp}/atum-native-mac-pre-0563.XXXXXX")"
      trap 'rm -f "$checkpoint"' EXIT
      {
        printf '%s\n' 'drop trigger native_mac_device_key_withdraw on atum_private.device_services;' \
          'alter table atum_private.device_ssh_agent_keys drop constraint if exists device_ssh_agent_keys_pkey,' \
          'drop constraint if exists device_ssh_agent_keys_scope,' \
          'drop column device_service_id, drop column enrollment_epoch, add primary key(owner,agent,purpose);'
        restore_function 0515 atum_private.native_mac_publish_key
        restore_function 0515 atum.device_ssh_authorized_keys
      } > "$checkpoint"
      "$@" -c BEGIN -f "$checkpoint" -f "$suite"
      exit 0
    fi
    ;;
  0595_native_mac_scoped_recovery.test.sql)
    recovery="$(mktemp -d "${TMPDIR:-/tmp}/atum-mac-recovery.XXXXXX")"
    trap 'python3 -c "import shutil,sys; shutil.rmtree(sys.argv[1])" "$recovery"' EXIT
    restore_function 0515 atum_private.native_mac_publish_key > "$recovery/legacy.sql"
    restore_function 0515 atum.device_ssh_authorized_keys >> "$recovery/legacy.sql"
    sed '/^begin;$/d; /^commit;$/d' "$repo_root/supabase/migrations/0595_native_mac_scoped_recovery.sql" > "$recovery/up.sql"
    sed '/^begin;$/d; /^commit;$/d' "$repo_root/supabase/rollbacks/0595_native_mac_scoped_recovery.down.sql" > "$recovery/down.sql"
    "$@" -v mac_legacy="$recovery/legacy.sql" -v mac_up="$recovery/up.sql" -v mac_down="$recovery/down.sql" -f "$suite"
    exit 0
    ;;
  0559_plan_consent_backfill.test.sql|0529_work_subscriptions.test.sql)
    c5_tmp="$(mktemp -d "${TMPDIR:-/tmp}/atum-c5-backfill.XXXXXX")"
    trap 'python3 -c "import shutil; shutil.rmtree(\"$c5_tmp\")"' EXIT
    sed '/^begin;$/d; /^commit;$/d' "$repo_root/supabase/migrations/0559_plan_consent_all_owner_agents.sql" > "$c5_tmp/up.sql"
    sed -n '/^-- BEGIN LEGACY COVERAGE BACKFILL/,/^-- END LEGACY COVERAGE BACKFILL/p' "$c5_tmp/up.sql" > "$c5_tmp/backfill.sql"
    "$@" -v c5_migration="$c5_tmp/up.sql" -v c5_backfill="$c5_tmp/backfill.sql" -f "$suite"
    exit 0
    ;;
  0564_daily_cap_unlimited_default.test.sql)
    cap_tmp="$(mktemp -d "${TMPDIR:-/tmp}/atum-daily-cap-0564.XXXXXX")"
    trap 'unstage_sql "$cap_tmp"' EXIT
    {
      unwind_company_onboarding_if_installed "$@"
      unwind_multimac_if_installed "$@"
      unwind_company_s2_if_installed "$@"
      sed '/^begin;$/d; /^commit;$/d' "$repo_root/supabase/rollbacks/0564_daily_cap_unlimited_default.down.sql"
    } > "$cap_tmp/down.sql"
    sed '/^begin;$/d; /^commit;$/d' "$repo_root/supabase/migrations/0564_daily_cap_unlimited_default.sql" > "$cap_tmp/up.sql"
    stage_sql "$cap_tmp" "$@"
    "$@" -v cap_down="$staged_dir/down.sql" -v cap_up="$staged_dir/up.sql" -f "$suite"
    exit 0
    ;;
  0668_bootstrap_plan_reuse_and_failover_index.test.sql)
    # This suite pins 0668's own bodies before its first fixture.
    mac_tmp="$(mktemp -d "${TMPDIR:-/tmp}/atum-bootstrap-0668.XXXXXX")"
    trap 'unstage_sql "$mac_tmp"' EXIT
    unwind_multimac_if_installed "$@" > "$mac_tmp/down0675.sql"
    if [[ -s "$mac_tmp/down0675.sql" ]]; then
      stage_sql "$mac_tmp" "$@"
      "$@" -c BEGIN -f "$staged_dir/down0675.sql" -f "$suite"
      exit 0
    fi
    ;;
  0680_single_rpc_app_states_and_matrix_tail.test.sql)
    # Exercise the real rollback and re-apply scripts inside the suite's own transaction.
    b5d_tmp="$(mktemp -d "${TMPDIR:-/tmp}/atum-single-rpc-0680.XXXXXX")"
    trap 'unstage_sql "$b5d_tmp"' EXIT
    strip_transaction "$repo_root/supabase/rollbacks/0680_single_rpc_app_states_and_matrix_tail.down.sql" > "$b5d_tmp/down.sql"
    strip_transaction "$repo_root/supabase/migrations/0680_single_rpc_app_states_and_matrix_tail.sql" > "$b5d_tmp/up.sql"
    stage_sql "$b5d_tmp" "$@"
    "$@" -v batch5d_down="$staged_dir/down.sql" -v batch5d_up="$staged_dir/up.sql" -f "$suite"
    exit 0
    ;;
  0676_company_base_macs.test.sql)
    # The rollback, its refusals and the re-apply run inside the suite's own transaction (delimiters stripped).
    base_tmp="$(mktemp -d "${TMPDIR:-/tmp}/atum-base-mac-0676.XXXXXX")"
    trap 'unstage_sql "$base_tmp"' EXIT
    {
      unwind_scoped_work_if_installed "$@"
      unwind_single_rpc_0680_if_installed "$@"
      unwind_company_onboarding_if_installed "$@"
      strip_transaction "$repo_root/supabase/rollbacks/0676_company_base_macs.down.sql"
    } > "$base_tmp/down.sql"
    strip_transaction "$repo_root/supabase/migrations/0676_company_base_macs.sql" > "$base_tmp/up.sql"
    stage_sql "$base_tmp" "$@"
    "$@" -v base_down="$staged_dir/down.sql" -v base_up="$staged_dir/up.sql" -f "$suite"
    exit 0
    ;;
  0675_work_relay_priority.test.sql)
    # The rollback, its refusals and the re-apply run inside the suite's own transaction (delimiters stripped).
    mac_tmp="$(mktemp -d "${TMPDIR:-/tmp}/atum-relay-priority-0675.XXXXXX")"
    trap 'unstage_sql "$mac_tmp"' EXIT
    # The suite executes mac_down repeatedly, including a second rollback
    # refusal. Unwind its successor once, outside those repeated assertions.
    unwind_personal_mac_if_installed "$@" > "$mac_tmp/pre.sql"
    strip_transaction "$repo_root/supabase/rollbacks/0675_work_relay_priority.down.sql" > "$mac_tmp/down.sql"
    strip_transaction "$repo_root/supabase/migrations/0675_work_relay_priority.sql" > "$mac_tmp/up.sql"
    stage_sql "$mac_tmp" "$@"
    "$@" -v mac_down="$staged_dir/down.sql" -v mac_up="$staged_dir/up.sql" -c BEGIN -f "$staged_dir/pre.sql" -f "$suite"
    exit 0
    ;;
  0538_account_google_admission.test.sql)
    if [[ "$("$@" -Atc "select to_regprocedure('atum_private.google_data_allowed(uuid,text)') is null")" == t ]]; then
      migration="$(mktemp "${TMPDIR:-/tmp}/atum-account-google-up.XXXXXX")"
      trap 'rm -f "$migration"' EXIT
      sed '/^begin;$/d; /^commit;$/d' "$repo_root/supabase/migrations/0538_account_google_admission.sql" > "$migration"
      "$@" -v c2_migration="$migration" -f "$suite"
      exit 0
    fi
    ;;
  0473_host_backends.test.sql|0475_runtime_google_fence.test.sql|0482_host_google_witness.test.sql|0503_google_mcp_latch.test.sql|0505_s2_media_models.test.sql|0506_s2_video_output.test.sql|0507_s2_protected_media.test.sql|0508_video_generation_consent.test.sql|0509_s2_protected_media_fallback.test.sql|0511_native_openrouter_key_policy.test.sql|0517_selection_authoritative.test.sql)
    if [[ "$("$@" -Atc "select to_regprocedure('atum_private.google_data_allowed(uuid,text)') is not null")" == t ]]; then
      checkpoint="$(mktemp -d "${TMPDIR:-/tmp}/atum-google-policy-checkpoint.XXXXXX")"
      trap 'rm -rf "$checkpoint"' EXIT
      {
        restore_function 0507 atum_private.google_protected_route_available
        restore_function 0508 atum_private.video_funding_current
        restore_function 0511 atum_private.host_media_allowed
        restore_function 0511 atum_private.agent_runtime_google_prepare
        restore_function 0511 atum.host_google_route
        restore_function 0511 atum.google_mcp_prepare
        restore_function 0517 atum_private.agent_runtime_google_refusal
        restore_function 0517 atum.host_model_selection
      } > "$checkpoint/restore.sql"
      args=(-c BEGIN -f "$checkpoint/restore.sql")
      if [[ "$suite_name" == 0517_selection_authoritative.test.sql ]]; then
        sed '/^begin;$/d; /^commit;$/d' "$repo_root/supabase/migrations/0517_selection_authoritative.sql" > "$checkpoint/0517.sql"
        args+=(-f "$repo_root/supabase/tests/fixtures/0517_selection_authoritative.seed.sql" -f "$checkpoint/0517.sql")
      fi
      "$@" "${args[@]}" -f "$suite"
      exit 0
    fi
    ;;
esac
case "$(basename "$suite")" in
  0517_selection_authoritative.test.sql)
    restore="$(mktemp "${TMPDIR:-/tmp}/atum-selection-checkpoint.XXXXXX")"
    trap 'rm -f "$restore"' EXIT
    sed '/^begin;$/d; /^commit;$/d' "$repo_root/supabase/migrations/0517_selection_authoritative.sql" > "$restore"
    "$@" -c BEGIN -f "$repo_root/supabase/tests/fixtures/0517_selection_authoritative.seed.sql" -f "$restore" -f "$suite"
    exit 0
    ;;
  0646_company_work_authority_v1.test.sql)
    # Both rollback units of company Work and the re-apply run inside the suite's own transaction (delimiters stripped).
    cw_tmp="$(mktemp -d "${TMPDIR:-/tmp}/atum-company-work-0646.XXXXXX")"
    trap 'unstage_sql "$cw_tmp"' EXIT
    # Unwind dependent migrations in reverse order inside 0646's transaction.
    {
      unwind_scoped_work_if_installed "$@"
      unwind_single_rpc_0680_if_installed "$@"
      unwind_single_rpc_0679_if_installed "$@"
      unwind_company_onboarding_if_installed "$@"
      unwind_company_base_mac_if_installed "$@"
      unwind_multimac_if_installed "$@"
      unwind_company_s2_if_installed "$@"
      sed '/^begin;$/d; /^commit;$/d' "$repo_root/supabase/rollbacks/0672_company_agent_rooms_s1.down.sql"
    } > "$cw_tmp/down0672.sql"
    sed '/^begin;$/d; /^commit;$/d' "$repo_root/supabase/rollbacks/0646_company_work_authority_v1.down.sql" > "$cw_tmp/down1.sql"
    sed '/^begin;$/d; /^commit;$/d' "$repo_root/supabase/rollbacks/0646_company_work_personal_floor_v1.down.sql" > "$cw_tmp/down2.sql"
    sed '/^begin;$/d; /^commit;$/d' "$repo_root/supabase/migrations/0646_company_work_authority_v1.sql" > "$cw_tmp/up.sql"
    # CI runs this suite with `docker exec -i <container> psql ...`.
    stage_sql "$cw_tmp" "$@"
    "$@" -v cw_pre_down="$staged_dir/down0672.sql" -v cw_down1="$staged_dir/down1.sql" \
      -v cw_down2="$staged_dir/down2.sql" -v cw_up="$staged_dir/up.sql" -f "$suite"
    exit 0
    ;;
  0524_work_route_rollback.test.sql)
    # The rollback and re-apply of the Work route, run inside the suite's own transaction (their delimiters stripped).
    work_tmp="$(mktemp -d "${TMPDIR:-/tmp}/atum-work-rollback.XXXXXX")"
    trap 'rm -rf "$work_tmp"' EXIT
    sed '/^begin;$/d; /^commit;$/d' "$repo_root/supabase/rollbacks/0526_work_route_settlements.down.sql" > "$work_tmp/down0526.sql"
    sed '/^begin;$/d; /^commit;$/d' "$repo_root/supabase/rollbacks/0524_work_route_sync.down.sql" > "$work_tmp/down0524.sql"
    sed '/^begin;$/d; /^commit;$/d' "$repo_root/supabase/rollbacks/0523_work_route_enrollment.down.sql" > "$work_tmp/down0523.sql"
    sed '/^begin;$/d; /^commit;$/d' "$repo_root/supabase/migrations/0524_work_route_sync.sql" > "$work_tmp/up0524.sql"
    sed '/^begin;$/d; /^commit;$/d' "$repo_root/supabase/migrations/0526_work_route_settlements.sql" > "$work_tmp/up0526.sql"
    "$@" -v down0526="$work_tmp/down0526.sql" -v down0524="$work_tmp/down0524.sql" -v down0523="$work_tmp/down0523.sql" -v up0524="$work_tmp/up0524.sql" -v up0526="$work_tmp/up0526.sql" -c BEGIN -f "$suite"
    exit 0
    ;;
  0528_work_route_edge_rollback.test.sql)
    # The rollback and re-apply of the Work edge provisioner's SQL, inside the suite's own transaction (their delimiters stripped).
    work_tmp="$(mktemp -d "${TMPDIR:-/tmp}/atum-work-edge-rollback.XXXXXX")"
    trap 'rm -rf "$work_tmp"' EXIT
    sed '/^begin;$/d; /^commit;$/d' "$repo_root/supabase/rollbacks/0528_work_route_edge.down.sql" > "$work_tmp/down0528.sql"
    sed '/^begin;$/d; /^commit;$/d' "$repo_root/supabase/migrations/0528_work_route_edge.sql" > "$work_tmp/up0528.sql"
    "$@" -v down0528="$work_tmp/down0528.sql" -v up0528="$work_tmp/up0528.sql" -c BEGIN -f "$suite"
    exit 0
    ;;
  0529_work_subscriptions_rollback.test.sql|0530_chatgpt_uncarry_rollback.test.sql)
    # The rollback and re-apply of the subscription / un-carry migrations, inside the suite's own transaction (their delimiters stripped).
    n="${suite##*/}"; n="${n%%_*}"
    sub_tmp="$(mktemp -d "${TMPDIR:-/tmp}/atum-sub-rollback.XXXXXX")"
    trap 'rm -rf "$sub_tmp"' EXIT
    down="$(ls "$repo_root"/supabase/rollbacks/"${n}"_*.down.sql)"; up="$(ls "$repo_root"/supabase/migrations/"${n}"_*.sql)"
    sed '/^begin;$/d; /^commit;$/d' "$down" > "$sub_tmp/down.sql"
    sed '/^begin;$/d; /^commit;$/d' "$up" > "$sub_tmp/up.sql"
    "$@" -v "down$n=$sub_tmp/down.sql" -v "up$n=$sub_tmp/up.sql" -c BEGIN -f "$suite"
    exit 0
    ;;
  0242_managed_model_lineup_policy.test.sql|0251_lineup_open_cloud.test.sql|0366_cloud_model_limits_64k_140k.test.sql|0431_openrouter_picker_catalog.test.sql)
    version="$("$@" -Atc 'select policy_version from atum_private.matrix_model_policy where singleton')"
    if [[ "$version" == 2026-11-10.1 ]]; then
      restore="$(mktemp "${TMPDIR:-/tmp}/atum-policy-checkpoint.XXXXXX")"
      trap 'rm -f "$restore"' EXIT
      sed '/^begin;$/d; /^commit;$/d' "$repo_root/supabase/rollbacks/0436_nhat_thuc_terra.down.sql" > "$restore"
      "$@" -c BEGIN -f "$restore" -f "$suite"
      [[ "$("$@" -Atc 'select policy_version from atum_private.matrix_model_policy where singleton')" == "$version" ]] || {
        echo 'historical policy suite leaked its predecessor restore' >&2; exit 1;
      }
      exit 0
    fi
    ;;
esac
"$@" -f "$suite"
