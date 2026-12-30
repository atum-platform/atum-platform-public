-- Symmetric rollback for 0341. No occurrence, reservation or grant row is changed.
begin;

do $$ begin
  if to_regprocedure('atum_private.matrix_model_apply_grant(jsonb,uuid)') is null
    or to_regprocedure('atum_private.matrix_model_apply_grant_pre_0341(jsonb,uuid)') is null then
    raise exception '0341 rollback refused: wrapper or predecessor is absent';
  end if;
  if md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum_private.matrix_model_apply_grant(jsonb,uuid)')))
      is distinct from '9907ec8fea119c48613e04f6c234c165'
    or md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum_private.matrix_model_apply_grant_pre_0341(jsonb,uuid)')))
      is distinct from '4c5a2defc3555e28972e5350abbf549b' then
    raise exception '0341 rollback refused: successor bodies changed';
  end if;
end $$;

drop function atum_private.matrix_model_apply_grant(jsonb,uuid);
alter function atum_private.matrix_model_apply_grant_pre_0341(jsonb,uuid)
  rename to matrix_model_apply_grant;

commit;
