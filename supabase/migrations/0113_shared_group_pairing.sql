-- Shared-group credentials cannot execute personal computer actions. Reuse
-- canonical pairing/rotation without requiring the unrelated action signing key.
-- Narrow scopes in the same transaction before any credential is returned.
create or replace function atum.register_shared_group_device(actor uuid,nonce_digest bytea,credential_digest bytea,
 code_digest bytea,device_name text,client_version text) returns jsonb
language plpgsql security definer set search_path='' as $$
declare result jsonb;
begin
 perform atum.group_assert_actor(actor);
 if not coalesce((select shared_agents_enabled from atum_private.group_runtime_settings where singleton),false) then
  raise exception 'feature_unavailable' using errcode='55000'; end if;
 perform atum.issue_device_pairing(actor,device_name,code_digest);
 result:=atum.exchange_device_pairing_transport_internal(code_digest,nonce_digest,credential_digest,device_name,client_version,'','',nonce_digest,array[actor]);
 if result ? 'error' then raise exception 'device_unauthorized' using errcode='42501'; end if;
 update atum.device_credentials c set scopes=array['shared_group','heartbeat']
  where c.credential_digest=register_shared_group_device.credential_digest and c.state='active';
 return result;
end $$;
