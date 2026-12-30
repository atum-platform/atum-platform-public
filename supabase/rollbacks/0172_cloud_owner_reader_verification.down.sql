-- Disable the extension without erasing durable SAS comparison history.
begin;
revoke execute on function atum.cloud_controller_reader_verification(uuid,uuid,text,jsonb),atum.cloud_owner_reader_verification(uuid,uuid,jsonb) from service_role;
commit;
