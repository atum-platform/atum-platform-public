-- Restore the exact retained 0443 body and its service-only operator boundary.
begin;
drop function atum.owner_model_check();
alter function atum_private.owner_model_check_pre_0448() rename to owner_model_check;
alter function atum_private.owner_model_check() set schema atum;
grant execute on function atum.owner_model_check() to service_role;
commit;
