-- 0337: wire account-wide provider state into one principal-keyed operator erasure step.
--
-- The legacy Auth retirement in 0049 cannot identify an atum.principals row: the two identity
-- domains deliberately have no FK or other canonical mapping. Account-wide subscriptions, the
-- ChatGPT owner-Mac relay, owner location and owner time zone are all principal-keyed instead.
-- This direct-operator function is therefore the smallest safe deletion boundary until the frozen
-- account-deletion contract's principal-keyed orchestrator is deployed. The operator must fence
-- the principal out of active state first; the step then remains retryable on a later tombstone.
--
-- The 0335/0336 erasers remain the single per-capability paths. They now serialize with connect /
-- enable, accept a suspended human (account deletion must not strand their state), and remove live
-- subscription grants as well as choices, requests and connection/relay state. The aggregate step
-- then removes the deliberately retained capability audit rows so no provider/relay row survives
-- account erasure. Generic Atum-billed grants and generic model-destination replay state are outside
-- this capability slice.
--
-- Rollback: supabase/rollbacks/0337_provider_connection_erasure.down.sql.
begin;

do $$ begin
  if to_regprocedure('atum.provider_connection_erase(uuid)') is null
    or to_regprocedure('atum.chatgpt_relay_erase(uuid)') is null
    or to_regprocedure('atum.owner_time_zone_erase(uuid)') is null
    or to_regprocedure('atum.owner_location_erase(uuid)') is null
    or to_regclass('atum_private.cloud_model_grants') is null then
    raise exception '0337 refused: 0247, 0333, 0335 and 0336 erasers are required';
  end if;
end $$;

create or replace function atum.provider_connection_erase(p_owner uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare removed integer;
begin
  if p_owner is null then raise exception 'matrix_invalid'; end if;
  perform 1 from atum.principals p where p.id=p_owner and p.kind='human' for update;
  if not found then raise exception 'matrix_denied'; end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.provider-connections:'||p_owner::text,335));
  delete from atum_private.cloud_model_grants
    where owner=p_owner and model_source='opencode_go';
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
  if p_owner is null then raise exception 'matrix_invalid'; end if;
  perform 1 from atum.principals p where p.id=p_owner and p.kind='human' for update;
  if not found then raise exception 'matrix_denied'; end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.chatgpt-relay:'||p_owner::text,336));
  delete from atum_private.cloud_model_grants
    where owner=p_owner and model_source='chatgpt_plan';
  delete from atum_private.matrix_chatgpt_model_choices where owner=p_owner;
  delete from atum_private.chatgpt_relay_requests where owner=p_owner;
  delete from atum_private.chatgpt_relay_models where owner=p_owner;
  delete from atum_private.chatgpt_relays where owner=p_owner;
  get diagnostics removed=row_count;
  insert into atum_private.chatgpt_relay_audit(owner,action) values(p_owner,'erase');
  return jsonb_build_object('erased',removed>0);
end $$;

create function atum_private.operator_erase_account_provider_location_state(p_owner uuid)
returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare had_state boolean;
begin
  if p_owner is null then raise exception 'matrix_invalid'; end if;
  perform 1 from atum.principals p
    where p.id=p_owner and p.kind='human' and p.state<>'active' for update;
  if not found then raise exception 'matrix_denied'; end if;

  select exists(
    select 1 from atum_private.provider_connections where owner=p_owner
    union all select 1 from atum_private.provider_connection_requests where owner=p_owner
    union all select 1 from atum_private.provider_connection_edge_calls where owner=p_owner
    union all select 1 from atum_private.provider_connection_audit where owner=p_owner
    union all select 1 from atum_private.matrix_subscription_model_choices where owner=p_owner
    union all select 1 from atum_private.cloud_model_grants
      where owner=p_owner and model_source in ('opencode_go','chatgpt_plan')
    union all select 1 from atum_private.chatgpt_relays where owner=p_owner
    union all select 1 from atum_private.chatgpt_relay_models where owner=p_owner
    union all select 1 from atum_private.chatgpt_relay_requests where owner=p_owner
    union all select 1 from atum_private.chatgpt_relay_audit where owner=p_owner
    union all select 1 from atum_private.matrix_chatgpt_model_choices where owner=p_owner
    union all select 1 from atum_private.owner_locations where owner=p_owner
    union all select 1 from atum_private.owner_time_zones where owner=p_owner
  ) into had_state;

  perform atum.provider_connection_erase(p_owner);
  perform atum.chatgpt_relay_erase(p_owner);
  perform atum.owner_location_erase(p_owner);
  perform atum.owner_time_zone_erase(p_owner);

  -- Capability erasers normally retain a secret-free audit record. Account erasure does not.
  delete from atum_private.provider_connection_audit where owner=p_owner;
  delete from atum_private.chatgpt_relay_audit where owner=p_owner;
  return had_state;
end $$;

revoke all on function atum.provider_connection_erase(uuid),atum.chatgpt_relay_erase(uuid)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.provider_connection_erase(uuid),atum.chatgpt_relay_erase(uuid)
  to service_role;
revoke all on function atum_private.operator_erase_account_provider_location_state(uuid)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

commit;
