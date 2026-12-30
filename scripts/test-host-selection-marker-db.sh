#!/usr/bin/env bash
# Sourced in the native harness's trap-owned disposable PostgreSQL cluster.
set -euo pipefail
[[ "$cloud_max" == 0483 ]] || { echo "Host selection marker requires ceiling 0483"; exit 1; }
marker_tap() {
  local stem="$1" phase="$2" log="$cloud_data/marker-$2.log"
  (( $(df -k /System/Volumes/Data | awk 'NR==2 {print $4}') >= 5242880 )) || { echo DISK_GUARD; exit 3; }
  "${psql[@]}" -At -f "$repo_root/supabase/tests/$stem.test.sql" >"$log" 2>&1 || { cat "$log"; exit 1; }
  cat "$log"
  if grep -Eq '^not ok|Looks like you|^ERROR:' "$log"; then exit 1; fi
  grep -q '^ok ' "$log" || exit 1
  echo "HOST_SELECTION_TAP_OK phase=$phase assertions=$(grep -c '^ok ' "$log")"
}
marker_tap 0483_host_selection_fallback_marker forward
"${psql[@]}" -f "$repo_root/supabase/rollbacks/0483_host_selection_fallback_marker.down.sql"
# Compare the restored definition with the immutable 0482 definition itself.
"${psql[@]}" -Atc "select pg_get_functiondef('atum.host_model_selection(uuid,uuid,text,uuid,uuid,bigint)'::regprocedure)" >"$cloud_data/restored-selection.sql"
"${psql[@]}" -f "$repo_root/supabase/migrations/0482_host_google_witness.sql"
"${psql[@]}" -Atc "select pg_get_functiondef('atum.host_model_selection(uuid,uuid,text,uuid,uuid,bigint)'::regprocedure)" >"$cloud_data/0482-selection.sql"
cmp "$cloud_data/restored-selection.sql" "$cloud_data/0482-selection.sql"
echo HOST_SELECTION_ROLLBACK_OK definition=0482
marker_tap 0482_host_google_witness rollback
"${psql[@]}" -f "$repo_root/supabase/migrations/0483_host_selection_fallback_marker.sql"
"${psql[@]}" -f "$repo_root/supabase/migrations/0483_host_selection_fallback_marker.sql"
marker_tap 0483_host_selection_fallback_marker reapplied
if [[ -n "${ATUM_HOST_BRIDGE_TEST_PYTHON:-}" ]]; then
  PGHOST=127.0.0.1 PGPORT="$cloud_port" PGDATABASE=postgres "$ATUM_HOST_BRIDGE_TEST_PYTHON" -m unittest discover -s "$repo_root/services/cloud-host-bridge/tests"
fi
