-- Contain Mac SSH under the existing admission gate. Retain the registry,
-- withdrawal triggers, and fail-closed legacy shapes. Reapply 0595 to reopen.
begin;
set local lock_timeout = '5s';
revoke execute on function atum.host_native_mac_publish_key(uuid,uuid,text,uuid,uuid,bigint,text,text,uuid,integer),
  atum.device_ssh_authorized_keys(uuid,jsonb) from service_role;
do $$ begin
  if exists(select 1 from pg_roles where rolname='atum_host_bridge') then
    revoke execute on function atum.host_native_mac_publish_key(uuid,uuid,text,uuid,uuid,bigint,text,text,uuid,integer)
      from atum_host_bridge;
  end if;
end $$;
commit;
