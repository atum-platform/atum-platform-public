-- 0341: restore the frozen cloud-execution model-grant response at the shared dispatch seam.
--
-- 0335/0336 correctly persisted source-aware grant authority, but their result composition also
-- leaked routing-only discriminator fields into the older managed grant and retained predecessor
-- Proton fields in subscription grants. The controller's pinned 1.14 pack rejects both shapes. An
-- ordinary invocation reaches that pack directly; the occurrence route's stricter Shell validator
-- rejected first, after SQL had committed, which surfaced as `503 internal` and stranded the run as
-- a prior dispatch. This wrapper changes response bytes only; stored grant authority is unchanged.
-- Rollback: supabase/rollbacks/0341_scheduled_occurrence_model_grant.down.sql.
begin;

do $$ begin
  if to_regprocedure('atum_private.matrix_model_apply_grant(jsonb,uuid)') is null
    or to_regprocedure('atum_private.matrix_model_apply_grant_pre_0341(jsonb,uuid)') is not null then
    raise exception '0341 refused: model-grant predecessor is absent or already wrapped';
  end if;
  if md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum_private.matrix_model_apply_grant(jsonb,uuid)')))
      is distinct from '4c5a2defc3555e28972e5350abbf549b' then
    raise exception '0341 refused: matrix_model_apply_grant changed after 0336 review';
  end if;
end $$;

alter function atum_private.matrix_model_apply_grant(jsonb,uuid)
  rename to matrix_model_apply_grant_pre_0341;

create function atum_private.matrix_model_apply_grant(p_result jsonb,p_invocation uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare result jsonb; model jsonb; source text;
begin
  result:=atum_private.matrix_model_apply_grant_pre_0341(p_result,p_invocation);
  model:=result#>'{grants,model}';
  if model is null or jsonb_typeof(model)<>'object' then return result; end if;
  source:=model->>'source';
  if source='atum' then
    model:=model-'source';
  elsif source in ('opencode_go','chatgpt_plan') then
    model:=model-'provider'-'funding'-'ceilingMicroProtons';
  end if;
  return jsonb_set(result,'{grants,model}',model,false);
end $$;

revoke all on function atum_private.matrix_model_apply_grant(jsonb,uuid),
  atum_private.matrix_model_apply_grant_pre_0341(jsonb,uuid)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

commit;
