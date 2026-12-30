begin;
drop function atum.host_model_selection(uuid,uuid,text,uuid,uuid,bigint);
alter function atum.host_model_selection_pre_0493(uuid,uuid,text,uuid,uuid,bigint) rename to host_model_selection;
grant execute on function atum.host_model_selection(uuid,uuid,text,uuid,uuid,bigint) to service_role;
commit;
