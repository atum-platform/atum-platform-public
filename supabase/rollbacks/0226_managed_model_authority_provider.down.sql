-- Roll back H-M only after DA has restored the allowed alias set to Default and
-- all non-default grants have drained. Never discard an accepted owner choice.
begin;

do $$ begin
  if md5((select prosrc from pg_proc where oid=to_regprocedure('atum.cloud_controller_invocation(uuid,jsonb)')))
      <> '301e346f0801f991e81d486392b02d95'
    or md5((select prosrc from pg_proc where oid=to_regprocedure('atum.cloud_controller_occurrence(uuid,text,uuid,jsonb)')))
      <> '66009cbbc47988eac3caf4dfc3993681'
    or md5((select prosrc from pg_proc where oid=to_regprocedure('atum.cloud_model_grant_check(text,uuid,text)')))
      <> '9e5b8e33fd369e1ee99bac60802a8eca'
  then raise exception '0226 rollback refused: authority body changed'; end if;
  perform atum_private.matrix_model_rollback_guard();
end $$;

drop function atum.cloud_controller_invocation(uuid,jsonb);
drop function atum.cloud_controller_occurrence(uuid,text,uuid,jsonb);
drop function atum.cloud_model_grant_check(text,uuid,text);

alter function atum_private.cloud_controller_invocation_pre_0226(uuid,jsonb) set schema atum;
alter function atum.cloud_controller_invocation_pre_0226(uuid,jsonb) rename to cloud_controller_invocation;
alter function atum_private.cloud_controller_occurrence_pre_0226(uuid,text,uuid,jsonb) set schema atum;
alter function atum.cloud_controller_occurrence_pre_0226(uuid,text,uuid,jsonb) rename to cloud_controller_occurrence;
alter function atum_private.cloud_model_grant_check_pre_0226(text,uuid,text) set schema atum;
alter function atum.cloud_model_grant_check_pre_0226(text,uuid,text) rename to cloud_model_grant_check;

revoke all on function atum.cloud_controller_invocation(uuid,jsonb),
  atum.cloud_controller_occurrence(uuid,text,uuid,jsonb),
  atum.cloud_model_grant_check(text,uuid,text)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.cloud_controller_invocation(uuid,jsonb),
  atum.cloud_controller_occurrence(uuid,text,uuid,jsonb) to service_role;
grant execute on function atum.cloud_model_grant_check(text,uuid,text) to ledger_service;

drop function atum_private.matrix_model_apply_grant(jsonb,uuid);
drop function atum_private.matrix_model_rollback_guard();
drop function atum.matrix_model_choice_write(uuid,uuid,jsonb);
drop function atum.matrix_model_choice_read(uuid,uuid);
drop function atum_private.matrix_model_grant_resolve(uuid,uuid);
drop function atum_private.matrix_model_choice_snapshot(uuid,uuid);
drop function atum_private.matrix_model_eligibility(uuid,uuid,text,text);
drop function atum_private.matrix_model_owned_agent(uuid,uuid);

drop index atum_private.cloud_model_grants_invocation_once;
alter table atum_private.cloud_model_grants
  drop column model_max_turn_micro_protons,
  drop column model_output_tokens,
  drop column model_context_tokens,
  drop column model_policy_digest,
  drop column model_effort,
  drop column model_choice,
  drop column model_alias;

drop table atum_private.matrix_model_choice_requests;
drop table atum_private.matrix_model_choices;
drop table atum_private.matrix_model_catalog;
drop table atum_private.matrix_model_policy;
drop function atum_private.matrix_model_catalog_guard();
drop function atum_private.matrix_model_policy_guard();
drop function atum_private.matrix_model_modalities_valid(jsonb);
drop function atum_private.matrix_model_efforts_valid(jsonb,text);

commit;
