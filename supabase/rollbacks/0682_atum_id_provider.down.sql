-- Offline rollback only. Never erase an acknowledgement, denial or link.
begin;
set local lock_timeout='5s';
lock table atum_id.clients,atum_id.interactions,atum_id.consents,atum_id.grants,
  atum_id.receipts,atum.app_link_initiations in access exclusive mode;
do $down$
declare src text;
begin
  if exists(select from atum_id.consents) or exists(select from atum_id.withdrawals)
    or exists(select from atum_id.receipts) or exists(select from atum_id.grants)
    or exists(select from atum.app_link_initiations where origin='atum_id' or id_grant_ref is not null)
    then raise exception '0682 rollback refused: durable Atum ID facts' using errcode='55000'; end if;
  if (select md5(prosrc) from pg_proc where oid='atum.matrix_confirm_app_link(uuid,uuid,uuid,text)'::regprocedure)
       <> '2c63028ce44c06a70857ed8ca26df466'
    or (select md5(prosrc) from pg_proc where oid='atum_id.consume_return(uuid,uuid,uuid,text,boolean)'::regprocedure)
       <> '0e11a0b45b7ca5cd381d80047782f500'
    or (select md5(prosrc) from pg_proc where oid='atum_private.enqueue_app_onboarding_first_value()'::regprocedure)
       <> '0afd2e9d4404e806df32a316ea651c37'
    then raise exception '0682 rollback refused: successor changes'; end if;
  src:=pg_get_functiondef('atum_id.consume_return(uuid,uuid,uuid,text,boolean)'::regprocedure);
  src:=replace(src,'atum_id.consume_return(','atum.matrix_confirm_app_link(');
  src:=replace(src,', id_path boolean)',')');
  execute replace(src,' or (initiation.origin=''atum_id'') is distinct from id_path','');
  src:=pg_get_functiondef('atum_private.enqueue_app_onboarding_first_value()'::regprocedure);
  execute replace(src,E'    if initiation.origin=''atum_id'' then return new; end if;\n','');
  if (select md5(prosrc) from pg_proc where oid='atum.matrix_confirm_app_link(uuid,uuid,uuid,text)'::regprocedure)
       <> '7304873bc9eb8a85d815fbc9a87af74e'
    or (select md5(prosrc) from pg_proc where oid='atum_private.enqueue_app_onboarding_first_value()'::regprocedure)
       <> '28bb544245c78931812467d445bfada0'
    then raise exception '0682 rollback predecessor mismatch'; end if;
  execute format('revoke connect on database %I from atum_id_login',current_database());
end $down$;
alter table atum.app_link_initiations
  drop constraint app_link_initiations_origin_check, drop constraint matrix_return_code_shape,
  drop column id_grant_ref,
  add constraint app_link_initiations_origin_check check(origin in ('desktop','browser','ios')),
  add constraint matrix_return_code_shape check(
    (return_code_hash is null and return_issued_at is null and return_consumed_at is null)
    or (return_code_hash is not null and return_issued_at is not null and return_redirect_uri is not null));
drop schema atum_id cascade;
-- DROP ROLE fails closed on other dependencies, including other databases.
drop role atum_id_login,atum_id_provider,atum_id_owner;
commit;
