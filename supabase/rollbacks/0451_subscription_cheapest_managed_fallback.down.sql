-- Recreate the SELECT-captured production body (2026-11-12).
begin;
CREATE OR REPLACE FUNCTION atum_private.matrix_model_apply_managed_fallback(p_result jsonb, p_invocation uuid, p_reason text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
declare g atum_private.cloud_model_grants; resolved jsonb; model jsonb; google_state text;
begin
  select * into strict g from atum_private.cloud_model_grants where invocation=p_invocation for update;
  perform pg_advisory_xact_lock_shared(hashtextextended('atum.model-choice:'||g.agent::text,0));
  resolved:=atum_private.matrix_model_choice_snapshot(g.owner,g.agent)->'grant';
  if resolved->>'state' is distinct from 'active' then
    raise exception 'matrix_denied' using detail=coalesce(resolved->>'reason','model_unavailable');
  end if;
  update atum_private.cloud_model_grants set model_source='atum',subscription_model=null,
    subscription_connection_revision=null,relay_device_service_id=null,relay_revision=null,
    aliases=jsonb_build_array(resolved->>'alias'),model_alias=resolved->>'alias',model_choice=resolved->>'model',
    model_effort=resolved->>'effort',model_policy_digest=resolved->>'policyDigest',
    model_context_tokens=(resolved->>'contextBudget')::integer,model_output_tokens=(resolved->>'outputBudget')::integer,
    model_max_turn_micro_protons=least((resolved->>'maxTurnMicroProtons')::bigint,g.ceiling_micro_protons)
    where invocation=p_invocation;
  model:=jsonb_build_object('token',p_result#>>'{grants,model,token}','expiresAt',floor(extract(epoch from g.expires_at)*1000),
    'aliases',jsonb_build_array(resolved->>'alias'),'alias',resolved->>'alias','model',resolved->>'model',
    'effort',resolved->>'effort','policyDigest',resolved->>'policyDigest',
    'contextBudget',(resolved->>'contextBudget')::integer,'outputBudget',(resolved->>'outputBudget')::integer,
    'maxTurnMicroProtons',least((resolved->>'maxTurnMicroProtons')::bigint,g.ceiling_micro_protons),
    'funding',g.funding,'ceilingMicroProtons',g.ceiling_micro_protons);
  -- Keep the existing Google restricted route, including its live latch checks.
  google_state:=atum_private.google_route_state(g.owner,g.agent);
  if google_state<>'none' then
    perform atum_private.google_protect_grant(p_invocation,g.owner,g.agent);
    model:=(model-'effort'-'policyDigest')||jsonb_build_object('aliases',jsonb_build_array('google-protected'),
      'alias','google-protected','model','google-protected','googlePolicy','limited_use_v1','latchState',google_state,
      'contextBudget',1032192,'outputBudget',16384,'maxTurnMicroProtons',least(17040015360,g.ceiling_micro_protons));
  end if;
  update atum.cloud_admission_reservations set subscription_fallback_reason=p_reason where id=g.reservation and state='open';
  if not found then raise exception 'matrix_denied' using detail='wrong_state'; end if;
  return jsonb_set(p_result,'{grants,model}',model,false);
end $function$
;
commit;
