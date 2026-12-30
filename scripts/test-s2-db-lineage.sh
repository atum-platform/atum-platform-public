#!/usr/bin/env bash
# Sourced by the native harness after canonical replay; shares its trap/PG arrays.
set -euo pipefail
run_s2_tap() {
  local file="$1" log="$cloud_data/$(basename "$1").log"
  "${psql[@]}" -At -f "$repo_root/$file" >"$log" 2>&1 || { cat "$log"; exit 1; }
  cat "$log"
  if grep -Eq '^not ok|Looks like you|^ERROR:' "$log"; then exit 1; fi
  grep -q '^ok ' "$log"
  echo "S2_TAP_OK file=$file assertions=$(grep -c '^ok ' "$log")"
}
# Empty, unactivated state only; the down files fail closed on occupied state.
if [[ "$cloud_max" > 0457 ]]; then
  export ATUM_W8_DISPOSABLE_REHEARSAL=yes
  source "$repo_root/scripts/w8b/rehearse-rollback.sh"
else
for stem in 0457_hermes_usage_ledger 0456_account_oauth_connections 0455_agent_runtime_fence; do
  "${psql[@]}" -f "$repo_root/supabase/rollbacks/$stem.down.sql"
  echo "S2_ROLLBACK_OK $stem"
done
[[ "$("${psql[@]}" -Atc "select to_regclass('atum_private.agent_runtime') is null and to_regclass('atum_private.provider_connection_policy') is null and to_regclass('atum_private.hermes_usage_keys') is null")" == t ]]
for stem in 0455_agent_runtime_fence 0456_account_oauth_connections 0457_hermes_usage_ledger; do
  "${psql[@]}" -1 -f "$repo_root/supabase/migrations/$stem.sql"
  echo "S2_REAPPLY_OK $stem"
done
fi
run_s2_tap supabase/tests/s2_lineage_assembly.sql
if [[ "$cloud_max" > 0463 ]]; then run_s2_tap supabase/tests/0464_agent_runtime_roster.test.sql; fi
if [[ "$cloud_max" > 0464 ]]; then run_s2_tap supabase/tests/0465_hermes_chats_binding.test.sql; fi
if [[ "$cloud_max" > 0465 ]]; then run_s2_tap supabase/tests/0466_agent_ratelimit_receipt.test.sql; fi
if [[ "$cloud_max" > 0467 ]]; then run_s2_tap supabase/tests/0468_hermes_gateway_refill.test.sql; fi
run_s2_tap supabase/tests/0456_account_oauth_connections.test.sql
export PGHOST=127.0.0.1 PGPORT="$cloud_port" PGDATABASE=postgres
python3 "$repo_root/scripts/test-account-oauth-concurrency.py" "$pg_bin/psql"
# G12's long-lived concurrency fixture gets a clone, keeping its committed rows
# separate from G6's real native consumer fixtures on the same assembled schema.
"${psql[@]}" -c 'create database s2_g12 template postgres'
"$pg_bin/psql" -X -qAt -h 127.0.0.1 -p "$cloud_port" -d s2_g12 -v ON_ERROR_STOP=1 \
  -f "$repo_root/scripts/sql/0455-agent-runtime-fence.sql"
PGDATABASE=s2_g12 python3 "$repo_root/scripts/test-agent-runtime-concurrency.py" "$pg_bin/psql"
"${psql[@]}" -c 'drop database s2_g12'
echo "S2_LINEAGE_ASSEMBLY_OK ceiling=$cloud_max reverse_then_forward=verified"
