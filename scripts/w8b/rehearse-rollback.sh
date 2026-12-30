#!/usr/bin/env bash
# Dry-run only: source within test-cloud-native's disposable cluster, never an operator DB.
if [[ ${ATUM_W8_DISPOSABLE_REHEARSAL:-} != yes || -z ${cloud_data:-} || ! -f "$cloud_data/data/PG_VERSION" ]]; then
 echo 'refusing rollback outside disposable native harness' >&2
 return 2 2>/dev/null || exit 2
fi
# Never discard receipts: even this disposable rehearsal refuses occupied state.
"${psql[@]}" -c "do \$\$ begin if exists(select 1 from atum_private.shell_connection_receipts) or exists(select 1 from atum_private.shell_connection_mints) or exists(select 1 from atum_private.shell_connection_polls) then raise exception 'rehearsal requires empty W8 receipts'; end if; end \$\$;"
for stem in 0477_hermes_wallet_funding_signal 0476_chatgpt_carry 0475_runtime_google_fence 0474_hermes_model_key 0473_host_backends 0472_company_host_erasure 0471_host_desk_read_admission 0470_company_native_erasure 0469_mac_jobs_cutover 0468_hermes_gateway_refill 0467_company_host_authority 0466_agent_ratelimit_receipt 0465_hermes_chats_binding 0464_agent_runtime_roster 0463_async_owner_drains 0462_hermes_owner_notices 0461_s2_money_login_repairs 0460_host_alert_delivery 0459_shell_connection_receipts 0458_cloud_host_bridge 0457_hermes_usage_ledger 0456_account_oauth_connections 0455_agent_runtime_fence; do
 [[ "${stem:0:4}" > "${cloud_max:-0461}" ]] && continue
 "${psql[@]}" -f "$repo_root/supabase/rollbacks/$stem.down.sql"
 echo "W8_ROLLBACK_OK $stem"
done
[[ $("${psql[@]}" -Atc "select to_regclass('atum_private.agent_runtime') is null and to_regclass('atum_private.host_start_receipts') is null and to_regclass('atum_private.shell_connection_receipts') is null") == t ]]
for stem in 0455_agent_runtime_fence 0456_account_oauth_connections 0457_hermes_usage_ledger 0458_cloud_host_bridge 0459_shell_connection_receipts 0460_host_alert_delivery 0461_s2_money_login_repairs 0462_hermes_owner_notices 0463_async_owner_drains 0464_agent_runtime_roster 0465_hermes_chats_binding 0466_agent_ratelimit_receipt 0467_company_host_authority 0468_hermes_gateway_refill 0469_mac_jobs_cutover 0470_company_native_erasure 0471_host_desk_read_admission 0472_company_host_erasure 0473_host_backends 0474_hermes_model_key 0475_runtime_google_fence 0476_chatgpt_carry 0477_hermes_wallet_funding_signal; do
 [[ "${stem:0:4}" > "${cloud_max:-0461}" ]] && continue
 "${psql[@]}" -f "$repo_root/supabase/migrations/$stem.sql"
 echo "W8_REAPPLY_OK $stem"
done
echo "W8_REHEARSAL_OK reverse=${cloud_max:-0461}..0455 forward=0455..${cloud_max:-0461} disposable_only"
