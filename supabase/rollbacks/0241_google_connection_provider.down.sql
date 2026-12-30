-- Source rollback is safe only before the provider has accepted any OAuth,
-- connection or latch state. Operational rollback closes the Shell routes and
-- repairs forward; a Google latch is intentionally one-way and must survive.
-- Dependency order: peel later consumers before 0241, including 0263's
-- Google-aware occurrence helper. There is currently no full 0263 down migration.
-- test-cloud-native.sh substitutes its hash-checked retained predecessor only
-- inside the disposable replay, then restores the exact head after 0241/0290.
-- Do not treat that test-only substitution as a production rollback procedure.
begin;

do $$
begin
  if exists(select 1 from atum_private.google_oauth_operations)
    or exists(select 1 from atum_private.google_connections)
    or exists(select 1 from atum_private.google_agent_latches)
    or exists(select 1 from atum_private.cloud_model_grants
      where stopped_at is null and expires_at>clock_timestamp()
        and model_alias='google-protected')
  then raise exception '0241 rollback refused: Google custody or latch state exists'; end if;
end $$;

create or replace function atum_private.matrix_model_apply_grant(p_result jsonb,p_invocation uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare g atum_private.cloud_model_grants; resolved jsonb; model jsonb; changed integer;
begin
  if p_result is null or jsonb_typeof(p_result)<>'object' or p_result#>'{grants,model}' is null then
    raise exception 'unavailable';
  end if;
  select * into g from atum_private.cloud_model_grants where invocation=p_invocation for update;
  if not found then raise exception 'unavailable'; end if;
  perform pg_advisory_xact_lock_shared(hashtextextended('atum.model-choice:'||g.agent::text,0));
  resolved:=atum_private.matrix_model_grant_resolve(g.owner,g.agent);
  if resolved->>'state'<>'active' then
    raise exception 'matrix_denied' using detail=coalesce(resolved->>'reason','provider_unavailable');
  end if;
  update atum_private.cloud_model_grants set
    aliases=jsonb_build_array(resolved->>'alias'),model_alias=resolved->>'alias',model_choice=resolved->>'model',
    model_effort=resolved->>'effort',model_policy_digest=resolved->>'policyDigest',
    model_context_tokens=(resolved->>'contextBudget')::integer,
    model_output_tokens=(resolved->>'outputBudget')::integer,
    model_max_turn_micro_protons=(resolved->>'maxTurnMicroProtons')::bigint
    where invocation=p_invocation;
  get diagnostics changed=row_count;
  if changed<>1 then raise exception 'unavailable'; end if;
  model:=(p_result#>'{grants,model}') || jsonb_build_object(
    'aliases',jsonb_build_array(resolved->>'alias'),'alias',resolved->>'alias','model',resolved->>'model',
    'effort',resolved->>'effort','policyDigest',resolved->>'policyDigest',
    'contextBudget',(resolved->>'contextBudget')::integer,
    'outputBudget',(resolved->>'outputBudget')::integer,
    'maxTurnMicroProtons',(resolved->>'maxTurnMicroProtons')::bigint);
  return jsonb_set(p_result,'{grants,model}',model,false);
end $$;

create or replace function atum.cloud_model_grant_check(
  p_token_digest text,p_controller uuid,p_credential_digest text
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare result jsonb; g atum_private.cloud_model_grants; mp atum_private.matrix_model_policy;
begin
  result:=atum_private.cloud_model_grant_check_pre_0226(p_token_digest,p_controller,p_credential_digest);
  if result->>'state'<>'active' then return result; end if;
  select * into g from atum_private.cloud_model_grants
    where token_digest=p_token_digest and controller=p_controller for share;
  select * into mp from atum_private.matrix_model_policy where singleton and active for share;
  if g.token_digest is null or mp.singleton is null
      or not atum_private.cloud_digest_equal(g.model_policy_digest,mp.policy_digest)
      or g.aliases<>jsonb_build_array(g.model_alias)
      or not exists(select 1 from atum_private.matrix_model_catalog c
        where c.alias=g.model_choice and c.active and c.context_tokens=g.model_context_tokens
          and c.max_output_tokens=g.model_output_tokens and g.model_max_turn_micro_protons<=c.max_turn_micro_protons
          and c.efforts @> jsonb_build_array(g.model_effort)) then
    return jsonb_build_object('state','revoked');
  end if;
  return (result-'aliases') || jsonb_build_object(
    'aliases',jsonb_build_array(g.model_alias),'alias',g.model_alias,'model',g.model_choice,
    'effort',g.model_effort,'policyDigest',g.model_policy_digest,
    'contextBudget',g.model_context_tokens,'outputBudget',g.model_output_tokens,
    'maxTurnMicroProtons',g.model_max_turn_micro_protons);
end $$;

drop function atum.google_connection_token_failed(uuid,bigint);
drop function atum.google_controller_token_confirm(uuid,text,jsonb,bigint);
drop function atum.google_owner_token_confirm(uuid,uuid,bigint);
drop function atum.google_controller_token_prepare(uuid,text,jsonb);
drop function atum.google_owner_token_prepare(uuid,uuid,jsonb);
drop function atum.google_agent_latch(uuid,uuid,jsonb);
drop function atum.google_connection_disconnect_finish(uuid,uuid,text);
drop function atum.google_connection_disconnect_begin(uuid,jsonb);
drop function atum.google_connection_status(uuid);
drop function atum.google_connection_callback_finish(uuid,jsonb);
drop function atum.google_connection_callback_take(text);
drop function atum.google_connection_begin(uuid,jsonb);
drop function atum_private.google_protect_grant(uuid,uuid,uuid);
drop function atum_private.google_route_state(uuid,uuid);
drop function atum_private.google_latch(uuid,uuid,text,uuid);
drop function atum_private.google_main_agent(uuid,uuid);
drop function atum_private.google_ciphertext_valid(text);
drop table atum_private.google_agent_latches;
drop table atum_private.google_connections;
drop table atum_private.google_oauth_operations;
drop function atum_private.google_scopes_valid(text[]);

revoke all on function atum_private.matrix_model_apply_grant(jsonb,uuid)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function atum.cloud_model_grant_check(text,uuid,text)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.cloud_model_grant_check(text,uuid,text)
  to ledger_service;

commit;
