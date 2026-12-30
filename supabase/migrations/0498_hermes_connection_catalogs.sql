-- Signed owner-Mac catalogs describe connections, independently of legacy execution.
begin;
do $$ begin
 if (select md5(prosrc) from pg_proc where oid='atum.agent_home_catalog_ingest(uuid,uuid,jsonb,boolean)'::regprocedure) is distinct from '4314128bc193b9086d54492d5fa5cb87' then
  raise exception '0498 predecessor drift: atum.agent_home_catalog_ingest(uuid,uuid,jsonb,boolean)';
 end if;
end $$;
create or replace function atum.agent_home_catalog_ingest(p_owner uuid,p_agent uuid,p_input jsonb,p_signature_valid boolean)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements; c atum_private.agent_home_connection_catalogs;
  prior atum_private.agent_home_catalog_requests; d atum_private.device_services;
  v_key uuid; v_publish uuid; v_device uuid; v_hash text; v_previous bigint; v_revision bigint;
  v_client bigint; v_changed boolean; v_now timestamptz:=clock_timestamp(); v_generated timestamptz;
  v_fresh timestamptz; v_reason text; result jsonb; v_allowed_epoch bigint; v_active uuid; v_is_target boolean:=false;
begin
  if p_input is null or not atum_private.json_uuid(p_input->'idempotencyKey')
    or not atum_private.json_uuid(p_input->'publishId') or not atum_private.json_uuid(p_input->'deviceServiceId')
    or p_input->>'agentPrincipal'<>p_agent::text or p_signature_valid is not true then
    raise exception 'agent_home_invalid' using errcode='22023'; end if;
  v_key:=(p_input->>'idempotencyKey')::uuid; v_publish:=(p_input->>'publishId')::uuid;
  v_device:=(p_input->>'deviceServiceId')::uuid; v_client:=(p_input->>'clientCatalogRevision')::bigint;
  v_hash:=atum_private.agent_home_owner_effect_hash(p_input);
  select * into prior from atum_private.agent_home_catalog_requests where owner_principal=p_owner
    and agent_principal=p_agent and idempotency_key=v_key;
  if found then
    if prior.request_hash=v_hash then
      result:=(prior.result||jsonb_build_object('outcome','replay','contentChanged',false,
        'previousCatalogRevision',prior.result->'catalogRevision'));
    else
      select * into c from atum_private.agent_home_connection_catalogs where owner_principal=p_owner
        and agent_principal=p_agent and device_service_id=v_device;
      result:=jsonb_build_object('publishId',v_publish,'deviceServiceId',v_device,
        'previousCatalogRevision',coalesce(c.catalog_revision,1),'catalogRevision',coalesce(c.catalog_revision,1),
        'contentSha256',p_input->>'contentSha256','contentChanged',false,
        'receivedAtPlatform',floor(extract(epoch from coalesce(c.received_at_platform,v_now))*1000)::bigint,
        'effectiveGeneratedAtPlatform',floor(extract(epoch from coalesce(c.effective_generated_at_platform,v_now))*1000)::bigint,
        'effectiveFreshUntilPlatform',floor(extract(epoch from coalesce(c.effective_fresh_until_platform,v_now))*1000)::bigint,
        'outcome','refused','reason','idempotency_conflict');
    end if;
    return result||jsonb_build_object('_platformSequence',atum_private.agent_home_platform_sequence_next(p_owner,p_agent));
  end if;
  select * into prior from atum_private.agent_home_catalog_requests where owner_principal=p_owner
    and agent_principal=p_agent and publish_id=v_publish;
  if found then
    select * into c from atum_private.agent_home_connection_catalogs where owner_principal=p_owner
      and agent_principal=p_agent and device_service_id=v_device;
    result:=jsonb_build_object('publishId',v_publish,'deviceServiceId',v_device,
      'previousCatalogRevision',coalesce(c.catalog_revision,1),'catalogRevision',coalesce(c.catalog_revision,1),
      'contentSha256',p_input->>'contentSha256','contentChanged',false,
      'receivedAtPlatform',floor(extract(epoch from coalesce(c.received_at_platform,v_now))*1000)::bigint,
      'effectiveGeneratedAtPlatform',floor(extract(epoch from coalesce(c.effective_generated_at_platform,v_now))*1000)::bigint,
      'effectiveFreshUntilPlatform',floor(extract(epoch from coalesce(c.effective_fresh_until_platform,v_now))*1000)::bigint,
      'outcome','refused','reason','idempotency_conflict');
    return result||jsonb_build_object('_platformSequence',atum_private.agent_home_platform_sequence_next(p_owner,p_agent));
  end if;
  select * into p from atum_private.agent_home_placements where owner_principal=p_owner and agent_principal=p_agent for update;
  if not atum_private.agent_home_owned(p_owner,p_agent) or not found then
    raise exception 'agent_home_denied' using errcode='42501'; end if;
  select * into d from atum_private.device_services where device_service_id=v_device and owner_principal=p_owner and state='active';
  select * into c from atum_private.agent_home_connection_catalogs where owner_principal=p_owner
    and agent_principal=p_agent and device_service_id=v_device for update;
  v_previous:=coalesce(c.catalog_revision,1);
  if d.device_service_id is null or p.home_id::text<>p_input->>'homeId'
    or p_input->>'ownerUserId' is distinct from
      (select matrix_user from atum_private.human_matrix_users where principal=p_owner)
    or not (exists(select 1 from atum_private.agent_runtime r
      where r.owner=p_owner and r.agent=p_agent and r.runtime='hermes'
        and atum_private.agent_runtime_enrolled(p_owner,p_agent))
      or exists(select 1 from atum.matrix_executors x
      where x.owner=p_owner and x.agent=p_agent and x.kind='local'
        and (x.host_device=d.matrix_device_id or x.device=d.matrix_device_id)
        and x.state in ('active','rotating') and x.expires_at>v_now)) then v_reason:='stale_home';
  else
    v_active:=nullif(p_input->>'activeMoveId','')::uuid;
    v_allowed_epoch:=p.home_epoch;
    select exists(select 1 from atum_private.agent_home_moves m
      where m.move_id=p.active_move_id and m.home_id=p.home_id and m.target_kind='mac'
        and m.target_device_service_id=v_device and m.status in ('requested','draining','ready_to_commit')) into v_is_target;
    if v_is_target then v_allowed_epoch:=p.home_epoch+1; end if;
    if (p_input->>'homeEpoch')::bigint<>v_allowed_epoch then v_reason:='stale_home';
    elsif v_active is distinct from (case when v_is_target then p.active_move_id else null end) then
      v_reason:='active_move_changed';
    elsif c.device_service_id is not null and (v_client<c.client_catalog_revision
      or (v_client=c.client_catalog_revision and c.content_sha256<>p_input->>'contentSha256')) then
      v_reason:='stale_catalog_revision';
    end if;
  end if;
  v_changed:=v_reason is null and (c.device_service_id is null or c.content_sha256<>p_input->>'contentSha256');
  v_revision:=v_previous+case when v_changed then 1 else 0 end;
  v_generated:=greatest(v_now-interval '300 seconds',least(v_now+interval '300 seconds',
    to_timestamp((p_input->>'generatedAtPlatformEstimate')::numeric/1000.0)));
  v_fresh:=greatest(v_now,least(v_now+interval '300 seconds',to_timestamp((p_input->>'freshUntilPlatform')::numeric/1000.0)));
  if v_reason is null then
    insert into atum_private.agent_home_connection_catalogs(owner_principal,agent_principal,device_service_id,
      home_id,home_epoch,active_move_id,client_catalog_revision,catalog_revision,content_sha256,connections,
      received_at_platform,effective_generated_at_platform,effective_fresh_until_platform)
    values(p_owner,p_agent,v_device,p.home_id,(p_input->>'homeEpoch')::bigint,v_active,v_client,v_revision,
      p_input->>'contentSha256',p_input->'connections',v_now,v_generated,v_fresh)
    on conflict(owner_principal,agent_principal,device_service_id) do update set
      home_id=excluded.home_id,home_epoch=excluded.home_epoch,active_move_id=excluded.active_move_id,
      client_catalog_revision=greatest(atum_private.agent_home_connection_catalogs.client_catalog_revision,excluded.client_catalog_revision),
      catalog_revision=excluded.catalog_revision,content_sha256=excluded.content_sha256,connections=excluded.connections,
      received_at_platform=excluded.received_at_platform,effective_generated_at_platform=excluded.effective_generated_at_platform,
      effective_fresh_until_platform=excluded.effective_fresh_until_platform,updated_at=clock_timestamp();
  end if;
  result:=jsonb_build_object('publishId',v_publish,'deviceServiceId',v_device,'previousCatalogRevision',v_previous,
    'catalogRevision',case when v_reason is null then v_revision else v_previous end,
    'contentSha256',p_input->>'contentSha256','contentChanged',case when v_reason is null then v_changed else false end,
    'receivedAtPlatform',floor(extract(epoch from v_now)*1000)::bigint,
    'effectiveGeneratedAtPlatform',floor(extract(epoch from v_generated)*1000)::bigint,
    'effectiveFreshUntilPlatform',floor(extract(epoch from v_fresh)*1000)::bigint,
    'outcome',case when v_reason is null then 'accepted' else 'refused' end,'reason',v_reason);
  insert into atum_private.agent_home_catalog_requests(owner_principal,agent_principal,idempotency_key,publish_id,request_hash,result)
    values(p_owner,p_agent,v_key,v_publish,v_hash,result);
  return result||jsonb_build_object('_platformSequence',atum_private.agent_home_platform_sequence_next(p_owner,p_agent));
end $fn$;
commit;
