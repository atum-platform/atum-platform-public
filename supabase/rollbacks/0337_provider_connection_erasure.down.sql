-- Roll back 0337 to the exact 0335/0336 per-capability erasers. No table or stored value is
-- introduced by 0337; dropping the aggregate operator step and restoring the predecessor bodies is
-- the complete reversal.
begin;

drop function atum_private.operator_erase_account_provider_location_state(uuid);

create or replace function atum.provider_connection_erase(p_owner uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare removed integer;
begin
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  delete from atum_private.matrix_subscription_model_choices where owner=p_owner;
  delete from atum_private.provider_connection_requests where owner=p_owner;
  delete from atum_private.provider_connection_edge_calls where owner=p_owner;
  delete from atum_private.provider_connections where owner=p_owner;
  get diagnostics removed=row_count;
  insert into atum_private.provider_connection_audit(owner,provider,action)
    values(p_owner,'opencode_go','erase');
  return jsonb_build_object('erased',removed>0);
end $$;

create or replace function atum.chatgpt_relay_erase(p_owner uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare removed integer;
begin
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  delete from atum_private.matrix_chatgpt_model_choices where owner=p_owner;
  delete from atum_private.chatgpt_relay_requests where owner=p_owner;
  delete from atum_private.chatgpt_relay_models where owner=p_owner;
  delete from atum_private.chatgpt_relays where owner=p_owner;
  get diagnostics removed=row_count;
  insert into atum_private.chatgpt_relay_audit(owner,action) values(p_owner,'erase');
  return jsonb_build_object('erased',removed>0);
end $$;

revoke all on function atum.provider_connection_erase(uuid),atum.chatgpt_relay_erase(uuid)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.provider_connection_erase(uuid),atum.chatgpt_relay_erase(uuid)
  to service_role;

commit;
