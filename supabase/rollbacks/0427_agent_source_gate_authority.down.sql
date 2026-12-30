-- Disable remote reads first, commit that change, drain readers, then run this rollback.
begin;
set local lock_timeout='10s';
lock table atum_private.agent_source_remote_control in exclusive mode;
do $$ begin
  if md5((select prosrc from pg_proc where oid='atum.agent_source_gates_write(uuid,uuid,jsonb)'::regprocedure))
    is distinct from '9a9061102bc5ea8497726814c9eaddfb' or md5((select prosrc from pg_proc where oid='atum_private.agent_source_gates_write_0427(uuid,uuid,jsonb,text)'::regprocedure))
    is distinct from 'e8338c8d2310f862ce4bc12c1057e267' then raise exception '0427 rollback refused: gate writer changed'; end if;
  if md5((select prosrc from pg_proc where oid='atum_private.device_service_json(atum_private.device_services)'::regprocedure))
    is distinct from 'b38df07155f4a28a8f765d544c8c34c9' then raise exception '0427 rollback refused: fleet projection drift'; end if;
  if (select enabled from atum_private.agent_source_remote_control where singleton) then
    raise exception '0427 rollback refused: disable remote source reads first';
  end if;
end $$;
update atum_private.agent_source_remote_control set authority_active=false where singleton;
create or replace function atum.agent_source_gates_write(p_owner uuid,p_agent uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare row atum_private.agent_source_gates; v_hash text; v_revision bigint; v_gates jsonb;
begin
  if p_input is null or not atum_private.json_keys_exact(p_input,
      array['profile','requestId','expectedRevision','gates'])
    or p_input->>'profile'<>'atum.agent-source-gates/1'
    or not atum_private.json_uuid(p_input->'requestId')
    or atum_private.json_int(p_input->'expectedRevision',0,9007199254740991) is null
    or not atum_private.agent_source_gate_map_valid(p_input->'gates')
  then raise exception 'matrix_invalid' using detail='invalid'; end if;
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  perform atum_private.agent_source_gates_snapshot(p_owner,p_agent);
  v_hash:=encode(extensions.digest(convert_to(p_input::text,'utf8'),'sha256'),'hex');
  select * into row from atum_private.agent_source_gates where owner=p_owner for update;
  if found and row.last_request=(p_input->>'requestId')::uuid then
    if row.last_request_hash<>v_hash then
      raise exception 'matrix_conflict' using errcode='PT409',detail='request_conflict'; end if;
    return jsonb_build_object('profile','atum.agent-source-gates/1','revision',row.revision,'gates',row.gates);
  end if;
  v_revision:=coalesce(row.revision,0); v_gates:=coalesce(row.gates,atum_private.agent_source_gate_default());
  if (p_input->>'expectedRevision')::bigint<>v_revision then
    return jsonb_build_object('profile','atum.agent-source-gates/1','error','revision_conflict',
      'current',jsonb_build_object('profile','atum.agent-source-gates/1','revision',v_revision,'gates',v_gates));
  end if;
  if not found then
    insert into atum_private.agent_source_gates(owner,revision,gates,last_request,last_request_hash)
      values(p_owner,case when p_input->'gates'=v_gates then 0 else 1 end,p_input->'gates',
        (p_input->>'requestId')::uuid,v_hash) returning * into row;
  else
    update atum_private.agent_source_gates set
      revision=revision+case when gates=p_input->'gates' then 0 else 1 end,
      gates=p_input->'gates',last_request=(p_input->>'requestId')::uuid,last_request_hash=v_hash,
      updated_at=clock_timestamp() where owner=p_owner returning * into row;
  end if;
  return jsonb_build_object('profile','atum.agent-source-gates/1','revision',row.revision,'gates',row.gates);
end $$;


-- Retain authority, merge receipts, control and the read RPC. enabled=false makes reads fail closed.
create or replace function atum_private.device_service_json(d atum_private.device_services) returns jsonb
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object('deviceServiceId',d.device_service_id,'displayName',d.display_name,'platform',d.platform,
    'identityKeyId',d.identity_key_id,'approvalKeyId',d.approval_key_id,
    'matrix',jsonb_build_object('deviceId',d.matrix_device_id,'fingerprint',d.matrix_fingerprint),
    'enrollmentEpoch',d.enrollment_epoch,'scopes',to_jsonb(d.scopes),'pinnedControllerKeys',to_jsonb(d.pinned_controller_keys),
    'state',d.state,'revokeSeq',d.revoke_seq,'createdAt',floor(extract(epoch from d.created_at)*1000),
    'rotatedAt',case when d.rotated_at is null then null else floor(extract(epoch from d.rotated_at)*1000) end,
    'revokedAt',case when d.revoked_at is null then null else floor(extract(epoch from d.revoked_at)*1000) end)
$$;

commit;
