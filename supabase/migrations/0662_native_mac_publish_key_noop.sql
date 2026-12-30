-- Skip the scoped device key row update when every persisted value already
-- matches. Authority checks, lock order, transaction scope, conflicts and the
-- reply are those of 0595. ON CONFLICT DO UPDATE locks the conflicting row even
-- when its WHERE skips the write, so the unchanged reply is read under that lock.
begin;
set local lock_timeout = '5s';
do $$ begin
  if (select md5(prosrc) from pg_proc
      where oid='atum_private.native_mac_publish_key(uuid,uuid,text,text,uuid,integer)'::regprocedure)
    not in ('c43aec38e31b0fdfb1010153dbc6cdfc','43694386b5ef4b19f5fe661289be49f8')
  then raise exception 'native_mac_publish_key is not the 0595 or 0662 body'; end if;
end $$;
create or replace function atum_private.native_mac_publish_key(p_owner uuid,p_agent uuid,p_public_key text,p_purpose text,p_device uuid,p_epoch integer) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_key atum_private.device_ssh_agent_keys; v_runtime atum_private.agent_runtime;
begin
  if p_purpose is null or p_purpose not in ('shell','relay') then raise exception 'matrix_invalid'; end if;
  if atum_private.ssh_ed25519_valid(p_public_key) is distinct from true then raise exception 'matrix_invalid' using detail='invalid'; end if;
  perform 1 from atum.matrix_agents a join atum.principals p on p.id=a.principal
    join atum.assistants s on s.principal=a.principal and s.owner_principal=a.owner
    where a.owner=p_owner and a.principal=p_agent and a.app_id is null and p.kind='agent' and p.state='active' and s.status='active'
    for share of a,p,s;
  if not found then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  perform 1 from atum_private.device_services d where d.device_service_id=p_device
    and d.owner_principal=p_owner and d.state='active' and d.enrollment_epoch=p_epoch
    and atum_private.device_native_ssh(d) is not null for share;
  if not found then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  -- Lock the binding through publication so a concurrent move withdraws this key.
  select * into v_runtime from atum_private.agent_runtime where agent=p_agent and owner=p_owner for share;
  if not found then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  insert into atum_private.device_ssh_agent_keys(owner,agent,public_key,computer,incarnation,purpose,device_service_id,enrollment_epoch)
    values(p_owner,p_agent,p_public_key,v_runtime.computer,v_runtime.incarnation,p_purpose,p_device,p_epoch)
    on conflict(owner,agent,purpose,device_service_id,enrollment_epoch) do update set public_key=excluded.public_key,computer=excluded.computer,incarnation=excluded.incarnation,
      updated_at=case when device_ssh_agent_keys.public_key=excluded.public_key then device_ssh_agent_keys.updated_at else clock_timestamp() end
      where (device_ssh_agent_keys.public_key,device_ssh_agent_keys.computer,device_ssh_agent_keys.incarnation)
        is distinct from (excluded.public_key,excluded.computer,excluded.incarnation)
    returning * into v_key;
  if not found then
    -- The skipped conflict row stays locked by this statement until transaction end.
    select * into strict v_key from atum_private.device_ssh_agent_keys
      where owner=p_owner and agent=p_agent and purpose=p_purpose and device_service_id=p_device and enrollment_epoch=p_epoch;
  end if;
  return jsonb_build_object('agentId',v_key.agent,'publicKey',v_key.public_key,'updatedAt',floor(extract(epoch from v_key.updated_at)*1000));
exception when unique_violation then
  raise exception 'matrix_conflict' using errcode='PT409',detail='key_conflict';
end $$;
revoke all on function atum_private.native_mac_publish_key(uuid,uuid,text,text,uuid,integer) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
commit;
