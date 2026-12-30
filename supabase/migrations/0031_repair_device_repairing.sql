-- A revoked or locally unpaired installation may be paired again only by
-- exchanging a fresh, owner-issued one-time code. The stable installation
-- nonce preserves device identity; prior credentials remain revoked.

create or replace function atum.exchange_device_pairing(
  target_code_digest bytea,target_nonce_digest bytea,target_credential_digest bytea,
  target_device_name text,target_client_version text,target_device_model text,target_os_version text,
  target_owner_user_ids uuid[]
)
returns jsonb language plpgsql security definer set search_path='' as $$
declare pairing atum.device_pairings%rowtype; installation atum.device_installations%rowtype; credential atum.device_credentials%rowtype;
  rotating boolean:=false; prior_installation_state text;
begin
  if octet_length(target_code_digest)<>32 or octet_length(target_nonce_digest)<>32 or octet_length(target_credential_digest)<>32
     or char_length(trim(target_device_name)) not between 1 and 100 or char_length(target_client_version) not between 1 and 100
     or target_client_version ~ '[[:space:]]' then raise exception 'invalid_pairing_exchange' using errcode='22023'; end if;
  select * into pairing from atum.device_pairings where code_digest=target_code_digest and state='issued'
    order by issued_at desc limit 1 for update;
  if pairing.id is null then
    select * into pairing from atum.device_pairings where code_digest=target_code_digest
      order by issued_at desc limit 1 for update;
  end if;
  if pairing.id is null then raise exception 'pairing_not_found' using errcode='P0002'; end if;
  if not (pairing.user_id=any(coalesce(target_owner_user_ids,array[]::uuid[]))) then
    raise exception 'device_unauthorized' using errcode='28000';
  end if;
  if pairing.state='exchanged' then raise exception 'pairing_consumed' using errcode='23505'; end if;
  if pairing.state<>'issued' or pairing.expires_at<=now() then
    if pairing.state='issued' then update atum.device_pairings set state='expired' where id=pairing.id; end if;
    raise exception 'pairing_expired' using errcode='22023';
  end if;
  select * into installation from atum.device_installations
    where user_id=pairing.user_id and installation_nonce_digest=target_nonce_digest for update;
  if installation.id is null then
    insert into atum.device_installations(user_id,pairing_id,installation_nonce_digest,display_name,device_model,os_version,client_version)
      values(pairing.user_id,pairing.id,target_nonce_digest,trim(target_device_name),nullif(trim(target_device_model),''),nullif(trim(target_os_version),''),target_client_version)
      returning * into installation;
  else
    prior_installation_state:=installation.state;
    if prior_installation_state in ('paired','online') then
      rotating:=true;
      update atum.device_credentials set state='rotated',rotated_at=now()
        where installation_id=installation.id and state='active';
    elsif prior_installation_state not in ('revoked','unpaired') then
      raise exception 'device_state_invalid' using errcode='42501';
    end if;
    update atum.device_installations set pairing_id=pairing.id,display_name=trim(target_device_name),
      device_model=nullif(trim(target_device_model),''),os_version=nullif(trim(target_os_version),''),
      client_version=target_client_version,state='paired',paired_at=now(),last_seen_at=null,
      revoked_at=null,unpaired_at=null,updated_at=now()
      where id=installation.id returning * into installation;
    delete from atum.device_presence where installation_id=installation.id;
  end if;
  insert into atum.device_credentials(installation_id,credential_digest,expires_at)
    values(installation.id,target_credential_digest,now()+interval '7 days') returning * into credential;
  update atum.device_pairings set state='exchanged',exchanged_at=now(),installation_id=installation.id where id=pairing.id;
  insert into atum.device_audit_events(installation_id,pairing_id,user_id,event_type,details)
    values(installation.id,pairing.id,pairing.user_id,'pairing_exchanged',
      case when prior_installation_state in ('revoked','unpaired')
        then jsonb_build_object('reactivated_from',prior_installation_state) else '{}'::jsonb end);
  if rotating then
    insert into atum.device_audit_events(installation_id,pairing_id,user_id,event_type)
      values(installation.id,pairing.id,pairing.user_id,'credential_rotated');
  end if;
  return jsonb_build_object('installation_id',installation.id,'credential_expires_at',credential.expires_at,'heartbeat_interval_seconds',30);
end; $$;

revoke all on function atum.exchange_device_pairing(bytea,bytea,bytea,text,text,text,text,uuid[]) from public,anon,authenticated,service_role;
grant execute on function atum.exchange_device_pairing(bytea,bytea,bytea,text,text,text,text,uuid[]) to service_role;
