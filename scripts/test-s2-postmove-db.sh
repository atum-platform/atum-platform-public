#!/usr/bin/env bash
# Sourced by test-cloud-native.sh; uses its disposable superuser DB and cleanup.
# Canonical full pgTAP at the assembled head; historical model tests use the
# same checkpoint helper as the native harness's inherited suites.
set -euo pipefail
[[ "$cloud_max" == 0482 ]] || { echo "S2 assembly requires ceiling 0482"; exit 1; }
"${psql[@]}" <<'SQL'
do $$ begin
  if not exists(select 1 from pg_roles where rolname='postgres') then
    create role postgres superuser nologin;
  end if;
end $$;
SQL
"${psql[@]}" -f "$repo_root/scripts/cloud-native-integration-seed.sql"
# Migration 0366 replay supplies an operated upgrade row; CI starts empty.
"${psql[@]}" -c "delete from atum_private.cloud_dispatch_policy"
postmove_files=0
postmove_assertions=0
postmove_tap() {
  local file="$1" log="$cloud_data/postmove-tap.log" count
  (( $(df -k /System/Volumes/Data | awk 'NR==2 {print $4}') >= 5242880 )) || { echo DISK_GUARD; exit 3; }
  bash "$repo_root/scripts/run-model-policy-pgtap.sh" "$file" "${psql[@]}" -At >"$log" 2>&1 || { cat "$log"; exit 1; }
  cat "$log"
  if grep -Eq '^not ok|Looks like you|^ERROR:' "$log"; then exit 1; fi
  count=$(grep -c '^ok ' "$log")
  [[ "$count" -gt 0 ]] || { echo "No assertions: $file"; exit 1; }
  postmove_assertions=$((postmove_assertions+count))
  echo "S2_POSTMOVE_TAP_OK file=$(basename "$file") assertions=$count"
}
if [[ "${ATUM_S2_POSTMOVE_REHEARSAL_ONLY:-0}" == 1 ]]; then
  for stem in 0478_first_learning_admission 0479_born_on_hermes 0480_dynamic_host 0482_host_google_witness; do
    postmove_tap "$repo_root/supabase/tests/$stem.test.sql"
  done
  echo "S2_POSTMOVE_FORWARD_OK assertions=$postmove_assertions"
else
  for file in "$repo_root"/supabase/tests/*.test.sql; do
    [[ "$(basename "$file" | cut -c1-4)" > "$cloud_max" ]] && continue
    postmove_tap "$file"
    postmove_files=$((postmove_files+1))
  done
  echo "S2_POSTMOVE_FULL_OK files=$postmove_files assertions=$postmove_assertions max=$cloud_max"
fi
# Reverse dependency order. Occupied-state refusal remains in each down file;
# test fixtures roll back and never authorize disposal of real placement rows.
for stem in 0482_host_google_witness 0480_dynamic_host 0479_born_on_hermes 0478_first_learning_admission; do
  "${psql[@]}" -f "$repo_root/supabase/rollbacks/$stem.down.sql"
  echo "S2_POSTMOVE_DOWN_OK migration=${stem:0:4}"
done
for stem in 0478_first_learning_admission 0479_born_on_hermes 0480_dynamic_host 0482_host_google_witness; do
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/$stem.sql"
  echo "S2_POSTMOVE_REAPPLY_OK migration=${stem:0:4}"
done
# Test at the restored assembled head: 0478's no-desktop fixture uses 0479 placement.
for stem in 0478_first_learning_admission 0479_born_on_hermes 0480_dynamic_host 0482_host_google_witness; do
  postmove_tap "$repo_root/supabase/tests/$stem.test.sql"
done
if [[ -n "${ATUM_HOST_BRIDGE_TEST_PYTHON:-}" ]]; then
  PGHOST=127.0.0.1 PGPORT="$cloud_port" PGDATABASE=postgres "$ATUM_HOST_BRIDGE_TEST_PYTHON" -m unittest discover -s "$repo_root/services/cloud-host-bridge/tests"
fi
