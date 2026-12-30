-- Rollback of 0180_device_services: drops the device-service registry, its rotation chain
-- and the controller signing keys. Every enrolled Mac must enroll again after a re-apply.
-- Roll back 0182 (the agent home, whose wake reads this registry) first.
begin;
do $$ begin
  if to_regclass('atum_private.cloud_agent_queue') is not null then
    raise exception '0180 rollback: roll back 0182_cloud_agent_home first';
  end if;
end $$;
drop function atum.cloud_controller_devices(uuid,text,uuid,jsonb);
drop function atum.cloud_controller_keys();
drop function atum.device_service_revoke(uuid,uuid);
drop function atum.device_services_list(uuid);
drop function atum.device_service_enroll(uuid,jsonb,boolean);
drop function atum.device_service_registration(uuid,uuid);
drop function atum_private.device_service_controller_json(atum_private.device_services);
drop function atum_private.device_service_json(atum_private.device_services);
drop table atum_private.device_service_rotations;
drop table atum_private.device_services;
drop table atum_private.cloud_controller_signing_keys;
drop function atum_private.p256_spki(text);
drop function atum_private.key_id(bytea);
drop function atum_private.b64u(bytea);
commit;
