-- Refuse drift before restoring exact predecessor bodies. No receipt cleanup.

begin;
-- Revised O2 successor hashes; retained predecessor hashes below are unchanged.
do $successor$ declare r record; begin
  for r in select * from (values
    ('atum_private.matrix_default_assistant()',array['3d0e83573fcdcc5a31243ccec8d25505','486865e6f93898bf5ae0f2b251acdc6a']::text[]),
    ('atum_private.matrix_execution_policy_agent_default()',array['693f87b283b9085751e22d57e0e99395']::text[]),
    ('atum_private.agent_routine_seed_on_assistant()',array['ca087ae55f10d8c797426eff35492256']::text[]),
    ('atum_private.matrix_seed_default_pet()',array['7c5c62b865c2bb7c4573e5a0c5fd64ec']::text[]),
    ('atum_private.matrix_execution_policy_assistant_default()',array['8b1a900eca7c35062a08960d4187612f']::text[]),
    ('atum_private.assistant_slug_for_default()',array['560ec37b7e7846bbd50e5301c20eb9fc']::text[]),
    ('atum_private.assistant_mirror_to_handle()',array['9bb32dca296c18de15b71feb281f60fa','65f2b7b2aabca2dafbf5b2c61c41605f']::text[]),
    ('atum_private.agent_seat_cancel_on_retire()',array['931166bd0a645c793ec1a968ca8c62b5']::text[]),
    ('atum_private.agent_sweep_assistant_lifecycle()',array['9b49c9bf50edca9af04458daf645f0c4']::text[]),
    ('atum_private.agent_sweep_warmup_lifecycle()',array['a9f36e74f563e062d141e235a07f58fc']::text[]),
    ('atum_private.agent_sweep_warmup_retire()',array['2df0116c8218e8f77b0d23ecfd1c35fa']::text[]),
    ('atum_private.ensure_default_routines(uuid)',array['de532abb3d5f3151ba8f98501d9ea881']::text[]),
    ('atum_private.morning_brief_zone_reconcile(uuid,text)',array['79b1acbd9be7410e60e23b8eb19d68f4']::text[]),
    ('atum_private.agent_sweep_warmup_activate(uuid)',array['7230c4cf983f71f8b9b62573c491fb42']::text[]),
    ('atum_private.agent_sweep_job_project(uuid)',array['b3aee2471aa6ec4fe57b2f18ecfc68dd']::text[]),
    ('atum_private.renew_agent_seat(uuid)',array['a5dd5a24e2a98f629bd1b7a79679da41']::text[]),
    ('atum_private.agent_sweep_warmup_zone_changed()',array['1e9b7119f6db70cffcb83316ee8451af']::text[]),
    ('atum_private.agent_sweep_zone_changed()',array['986e9535e2bbd649e1579cf131f01ba8']::text[])
  ) expected(signature, hashes) loop
    if not coalesce((select md5(prosrc)=any(r.hashes) from pg_proc
      where oid=to_regprocedure(r.signature)),false) then
      raise exception '0449 rollback successor drift: %',r.signature;
    end if;
  end loop;
end $successor$;
do $$ begin
 if exists(select 1 from atum_private.company_agents)
 or exists(select 1 from atum_private.company_agent_create_requests)
 or exists(select 1 from atum_private.company_agent_identity_jobs)
 then raise exception '0449 rollback refused: company agent records remain'; end if;
end $$;
drop trigger company_agent_binding_guard on atum.matrix_agents;
drop function atum_private.company_agent_binding_guard();
drop function atum_private.company_agent_definition_write(uuid,uuid,bigint,bigint,text,text,jsonb);
drop table atum_private.company_agent_identity_jobs;
drop table atum_private.company_agent_create_requests;
drop function atum_private.company_agent_request_guard();
drop table atum_private.company_agents;
drop function atum_private.company_agent_record_guard();


do $rollback$ declare d text; begin
 select pg_get_functiondef(oid) into d from pg_proc where oid=to_regprocedure('atum_private.matrix_default_assistant_pre_0449()') and md5(prosrc) in ('38ea364b0188fda9efe8431314deffae','2420be5a1cae9a1d2d59f0daae480b9b');
 if d is null then raise exception '0449 rollback predecessor drift: atum_private.matrix_default_assistant()'; end if;
 execute replace(d,'FUNCTION atum_private.matrix_default_assistant_pre_0449(', 'FUNCTION atum_private.matrix_default_assistant('); end $rollback$;

drop function atum_private.matrix_default_assistant_pre_0449();

do $rollback$ declare d text; begin
 select pg_get_functiondef(oid) into d from pg_proc where oid=to_regprocedure('atum_private.matrix_execution_policy_agent_default_pre_0449()') and md5(prosrc)='e81672e11ba354ac6f0ca4a21fd693ee';
 if d is null then raise exception '0449 rollback predecessor drift: atum_private.matrix_execution_policy_agent_default()'; end if;
 execute replace(d,'FUNCTION atum_private.matrix_execution_policy_agent_default_pre_0449(', 'FUNCTION atum_private.matrix_execution_policy_agent_default('); end $rollback$;

drop function atum_private.matrix_execution_policy_agent_default_pre_0449();

do $rollback$ declare d text; begin
 select pg_get_functiondef(oid) into d from pg_proc where oid=to_regprocedure('atum_private.agent_routine_seed_on_assistant_pre_0449()') and md5(prosrc)='9c396e33c5bc854ffd3c96d44c6357f4';
 if d is null then raise exception '0449 rollback predecessor drift: atum_private.agent_routine_seed_on_assistant()'; end if;
 execute replace(d,'FUNCTION atum_private.agent_routine_seed_on_assistant_pre_0449(', 'FUNCTION atum_private.agent_routine_seed_on_assistant('); end $rollback$;

drop function atum_private.agent_routine_seed_on_assistant_pre_0449();

do $rollback$ declare d text; begin
 select pg_get_functiondef(oid) into d from pg_proc where oid=to_regprocedure('atum_private.matrix_seed_default_pet_pre_0449()') and md5(prosrc)='99412943fa068ee1a5ae1dec368ee84d';
 if d is null then raise exception '0449 rollback predecessor drift: atum_private.matrix_seed_default_pet()'; end if;
 execute replace(d,'FUNCTION atum_private.matrix_seed_default_pet_pre_0449(', 'FUNCTION atum_private.matrix_seed_default_pet('); end $rollback$;

drop function atum_private.matrix_seed_default_pet_pre_0449();

do $rollback$ declare d text; begin
 select pg_get_functiondef(oid) into d from pg_proc where oid=to_regprocedure('atum_private.matrix_execution_policy_assistant_default_pre_0449()') and md5(prosrc)='bbbe4f7afd43e928af38715fa333e387';
 if d is null then raise exception '0449 rollback predecessor drift: atum_private.matrix_execution_policy_assistant_default()'; end if;
 execute replace(d,'FUNCTION atum_private.matrix_execution_policy_assistant_default_pre_0449(', 'FUNCTION atum_private.matrix_execution_policy_assistant_default('); end $rollback$;

drop function atum_private.matrix_execution_policy_assistant_default_pre_0449();

do $rollback$ declare d text; begin
 select pg_get_functiondef(oid) into d from pg_proc where oid=to_regprocedure('atum_private.assistant_slug_for_default_pre_0449()') and md5(prosrc)='190511800222e65e4bb7b0e60894c7e9';
 if d is null then raise exception '0449 rollback predecessor drift: atum_private.assistant_slug_for_default()'; end if;
 execute replace(d,'FUNCTION atum_private.assistant_slug_for_default_pre_0449(', 'FUNCTION atum_private.assistant_slug_for_default('); end $rollback$;

drop function atum_private.assistant_slug_for_default_pre_0449();

do $rollback$ declare d text; begin
 select pg_get_functiondef(oid) into d from pg_proc where oid=to_regprocedure('atum_private.assistant_mirror_to_handle_pre_0449()') and md5(prosrc) in ('36d00830e34960ad174d697eed3dc0a7','4fcdffa15ec81fbfad8d78233b308598');
 if d is null then raise exception '0449 rollback predecessor drift: atum_private.assistant_mirror_to_handle()'; end if;
 execute replace(d,'FUNCTION atum_private.assistant_mirror_to_handle_pre_0449(', 'FUNCTION atum_private.assistant_mirror_to_handle('); end $rollback$;

drop function atum_private.assistant_mirror_to_handle_pre_0449();

do $rollback$ declare d text; begin
 select pg_get_functiondef(oid) into d from pg_proc where oid=to_regprocedure('atum_private.agent_seat_cancel_on_retire_pre_0449()') and md5(prosrc)='061dff0bec5e53de67c2e5ad2f8cf4b6';
 if d is null then raise exception '0449 rollback predecessor drift: atum_private.agent_seat_cancel_on_retire()'; end if;
 execute replace(d,'FUNCTION atum_private.agent_seat_cancel_on_retire_pre_0449(', 'FUNCTION atum_private.agent_seat_cancel_on_retire('); end $rollback$;

drop function atum_private.agent_seat_cancel_on_retire_pre_0449();

do $rollback$ declare d text; begin
 select pg_get_functiondef(oid) into d from pg_proc where oid=to_regprocedure('atum_private.agent_sweep_assistant_lifecycle_pre_0449()') and md5(prosrc)='9e42cffa8d02324ce394e7970195e270';
 if d is null then raise exception '0449 rollback predecessor drift: atum_private.agent_sweep_assistant_lifecycle()'; end if;
 execute replace(d,'FUNCTION atum_private.agent_sweep_assistant_lifecycle_pre_0449(', 'FUNCTION atum_private.agent_sweep_assistant_lifecycle('); end $rollback$;

drop function atum_private.agent_sweep_assistant_lifecycle_pre_0449();

do $rollback$ declare d text; begin
 select pg_get_functiondef(oid) into d from pg_proc where oid=to_regprocedure('atum_private.agent_sweep_warmup_lifecycle_pre_0449()') and md5(prosrc)='142a54175978cb3c8202eb515bbf25d7';
 if d is null then raise exception '0449 rollback predecessor drift: atum_private.agent_sweep_warmup_lifecycle()'; end if;
 execute replace(d,'FUNCTION atum_private.agent_sweep_warmup_lifecycle_pre_0449(', 'FUNCTION atum_private.agent_sweep_warmup_lifecycle('); end $rollback$;

drop function atum_private.agent_sweep_warmup_lifecycle_pre_0449();

do $rollback$ declare d text; begin
 select pg_get_functiondef(oid) into d from pg_proc where oid=to_regprocedure('atum_private.agent_sweep_warmup_retire_pre_0449()') and md5(prosrc)='ec2ce3b8fe8616603904b6fd096feda7';
 if d is null then raise exception '0449 rollback predecessor drift: atum_private.agent_sweep_warmup_retire()'; end if;
 execute replace(d,'FUNCTION atum_private.agent_sweep_warmup_retire_pre_0449(', 'FUNCTION atum_private.agent_sweep_warmup_retire('); end $rollback$;

drop function atum_private.agent_sweep_warmup_retire_pre_0449();

do $rollback$ declare d text; begin
 select pg_get_functiondef(oid) into d from pg_proc where oid=to_regprocedure('atum_private.ensure_default_routines_pre_0449(uuid)') and md5(prosrc)='209dcaa8d8028191306c117feefeed09';
 if d is null then raise exception '0449 rollback predecessor drift: atum_private.ensure_default_routines(uuid)'; end if;
 execute replace(d,'FUNCTION atum_private.ensure_default_routines_pre_0449(', 'FUNCTION atum_private.ensure_default_routines('); end $rollback$;

drop function atum_private.ensure_default_routines_pre_0449(uuid);

do $rollback$ declare d text; begin
 select pg_get_functiondef(oid) into d from pg_proc where oid=to_regprocedure('atum_private.morning_brief_zone_reconcile_pre_0449(uuid,text)') and md5(prosrc)='0965ca5fe7ebe013c05401cdd5211cfb';
 if d is null then raise exception '0449 rollback predecessor drift: atum_private.morning_brief_zone_reconcile(uuid,text)'; end if;
 execute replace(d,'FUNCTION atum_private.morning_brief_zone_reconcile_pre_0449(', 'FUNCTION atum_private.morning_brief_zone_reconcile('); end $rollback$;

drop function atum_private.morning_brief_zone_reconcile_pre_0449(uuid,text);

do $rollback$ declare d text; begin
 select pg_get_functiondef(oid) into d from pg_proc where oid=to_regprocedure('atum_private.agent_sweep_warmup_activate_pre_0449(uuid)') and md5(prosrc)='b6dd3ce89d608d8174a9b2411d37a367';
 if d is null then raise exception '0449 rollback predecessor drift: atum_private.agent_sweep_warmup_activate(uuid)'; end if;
 execute replace(d,'FUNCTION atum_private.agent_sweep_warmup_activate_pre_0449(', 'FUNCTION atum_private.agent_sweep_warmup_activate('); end $rollback$;

drop function atum_private.agent_sweep_warmup_activate_pre_0449(uuid);

do $rollback$ declare d text; begin
 select pg_get_functiondef(oid) into d from pg_proc where oid=to_regprocedure('atum_private.agent_sweep_job_project_pre_0449(uuid)') and md5(prosrc)='107d2dac8b0e4029c0eef407f64f96ef';
 if d is null then raise exception '0449 rollback predecessor drift: atum_private.agent_sweep_job_project(uuid)'; end if;
 execute replace(d,'FUNCTION atum_private.agent_sweep_job_project_pre_0449(', 'FUNCTION atum_private.agent_sweep_job_project('); end $rollback$;

drop function atum_private.agent_sweep_job_project_pre_0449(uuid);

do $rollback$ declare d text; begin
 select pg_get_functiondef(oid) into d from pg_proc where oid=to_regprocedure('atum_private.renew_agent_seat_pre_0449(uuid)') and md5(prosrc)='f410935309c5610e98e761feec8911fd';
 if d is null then raise exception '0449 rollback predecessor drift: atum_private.renew_agent_seat(uuid)'; end if;
 execute replace(d,'FUNCTION atum_private.renew_agent_seat_pre_0449(', 'FUNCTION atum_private.renew_agent_seat('); end $rollback$;

drop function atum_private.renew_agent_seat_pre_0449(uuid);

do $rollback$ declare d text; begin
 select pg_get_functiondef(oid) into d from pg_proc where oid=to_regprocedure('atum.cloud_controller_assignments_pre_0449(uuid,text,bigint)') and md5(prosrc)='e54fceb3956b40065ca7cd5495e08e75';
 if d is null then raise exception '0449 rollback predecessor drift: atum.cloud_controller_assignments(uuid,text,bigint)'; end if;
 execute replace(d,'FUNCTION atum.cloud_controller_assignments_pre_0449(', 'FUNCTION atum.cloud_controller_assignments('); end $rollback$;
drop function atum.cloud_controller_assignments_pre_0449(uuid,text,bigint);

do $rollback$ declare d text; begin
 select pg_get_functiondef(oid) into d from pg_proc where oid=to_regprocedure('atum.cloud_controller_mas_binding_pre_0449(uuid,uuid,text)') and md5(prosrc)='d2d7713c48545b3f56b99b87d02434e6';
 if d is null then raise exception '0449 rollback predecessor drift: atum.cloud_controller_mas_binding(uuid,uuid,text)'; end if;
 execute replace(d,'FUNCTION atum.cloud_controller_mas_binding_pre_0449(', 'FUNCTION atum.cloud_controller_mas_binding('); end $rollback$;
drop function atum.cloud_controller_mas_binding_pre_0449(uuid,uuid,text);

do $rollback$ declare d text; begin
 select pg_get_functiondef(oid) into d from pg_proc where oid=to_regprocedure('atum.matrix_agent_profiles_pre_0449(uuid,uuid,jsonb)') and md5(prosrc)='2602e0b23870b8dbf26c7200530cedea';
 if d is null then raise exception '0449 rollback predecessor drift: atum.matrix_agent_profiles(uuid,uuid,jsonb)'; end if;
 execute replace(d,'FUNCTION atum.matrix_agent_profiles_pre_0449(', 'FUNCTION atum.matrix_agent_profiles('); end $rollback$;
drop function atum.matrix_agent_profiles_pre_0449(uuid,uuid,jsonb);

do $rollback$ declare d text; begin
 select pg_get_functiondef(oid) into d from pg_proc where oid=to_regprocedure('atum.matrix_store_cloud_model_binding_pre_0449(text,uuid,text)') and md5(prosrc)='b0bbc7d0693dd165e9b8b766b2d2145f';
 if d is null then raise exception '0449 rollback predecessor drift: atum.matrix_store_cloud_model_binding(text,uuid,text)'; end if;
 execute replace(d,'FUNCTION atum.matrix_store_cloud_model_binding_pre_0449(', 'FUNCTION atum.matrix_store_cloud_model_binding('); end $rollback$;
drop function atum.matrix_store_cloud_model_binding_pre_0449(text,uuid,text);

do $rollback$ declare d text; begin
 select pg_get_functiondef(oid) into d from pg_proc where oid=to_regprocedure('atum.cloud_controller_agent_lifecycle_room_pre_0449(uuid,uuid,text,text)') and md5(prosrc)='4cf64343afdb7512c502f97fca911f50';
 if d is null then raise exception '0449 rollback predecessor drift: atum.cloud_controller_agent_lifecycle_room(uuid,uuid,text,text)'; end if;
 execute replace(d,'FUNCTION atum.cloud_controller_agent_lifecycle_room_pre_0449(', 'FUNCTION atum.cloud_controller_agent_lifecycle_room('); end $rollback$;
drop function atum.cloud_controller_agent_lifecycle_room_pre_0449(uuid,uuid,text,text);

do $rollback$ declare d text; begin
 select pg_get_functiondef(oid) into d from pg_proc where oid=to_regprocedure('atum.matrix_model_daily_notice_pre_0449(uuid,uuid,jsonb)') and md5(prosrc)='debf57400cf3f06e58dd6ec71a09ec15';
 if d is null then raise exception '0449 rollback predecessor drift: atum.matrix_model_daily_notice(uuid,uuid,jsonb)'; end if;
 execute replace(d,'FUNCTION atum.matrix_model_daily_notice_pre_0449(', 'FUNCTION atum.matrix_model_daily_notice('); end $rollback$;
drop function atum.matrix_model_daily_notice_pre_0449(uuid,uuid,jsonb);

do $rollback$ declare d text; begin
 select pg_get_functiondef(oid) into d from pg_proc where oid=to_regprocedure('atum_private.agent_sweep_warmup_zone_changed_pre_0449()') and md5(prosrc)='e036bc0c76d2cb22f5228c6c2e39ca60';
 if d is null then raise exception '0449 rollback predecessor drift: atum_private.agent_sweep_warmup_zone_changed()'; end if;
 execute replace(d,'FUNCTION atum_private.agent_sweep_warmup_zone_changed_pre_0449(', 'FUNCTION atum_private.agent_sweep_warmup_zone_changed('); end $rollback$;
drop function atum_private.agent_sweep_warmup_zone_changed_pre_0449();

do $rollback$ declare d text; begin
 select pg_get_functiondef(oid) into d from pg_proc where oid=to_regprocedure('atum.admin_report_assistants_pre_0449(integer)') and md5(prosrc)='b5317f48a19231001100ea58a331dc1b';
 if d is null then raise exception '0449 rollback predecessor drift: atum.admin_report_assistants(integer)'; end if;
 execute replace(d,'FUNCTION atum.admin_report_assistants_pre_0449(', 'FUNCTION atum.admin_report_assistants('); end $rollback$;
drop function atum.admin_report_assistants_pre_0449(integer);

do $rollback$ declare d text; begin
 select pg_get_functiondef(oid) into d from pg_proc where oid=to_regprocedure('atum_private.agent_sweep_zone_changed_pre_0449()') and md5(prosrc)='d02995a672eac82178d6f845be6f8528';
 if d is null then raise exception '0449 rollback predecessor drift: atum_private.agent_sweep_zone_changed()'; end if;
 execute replace(d,'FUNCTION atum_private.agent_sweep_zone_changed_pre_0449(', 'FUNCTION atum_private.agent_sweep_zone_changed('); end $rollback$;
drop function atum_private.agent_sweep_zone_changed_pre_0449();
commit;
