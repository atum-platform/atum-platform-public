-- Dependent source-only consumer projection; no general Drive listing.
begin;
create function atum.cloud_controller_file_list(p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare model atum_private.cloud_model_grants; i atum.matrix_invocations; live jsonb; grants jsonb;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or (select array_agg(k order by k) from jsonb_object_keys(p_input) k) is distinct from array['invocationId','operation']
    or p_input->>'operation' is distinct from 'list'
    or jsonb_typeof(p_input->'invocationId') is distinct from 'string'
    or coalesce(p_input->>'invocationId','') !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
  then raise exception 'matrix_invalid'; end if;
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest) then raise exception 'matrix_denied'; end if;
  select * into model from atum_private.cloud_model_grants where invocation=(p_input->>'invocationId')::uuid
    and controller=p_controller and executor=p_executor;
  if not found then return jsonb_build_object('state','revoked'); end if;
  perform atum_private.cloud_owner_serial(model.owner);
  live:=atum.cloud_model_grant_check(model.token_digest,p_controller,p_credential_digest);
  if live->>'state' is distinct from 'active' then return jsonb_build_object('state','revoked'); end if;
  select * into i from atum.matrix_invocations where fence=model.invocation;
  if not found or i.expires_at<=clock_timestamp() then return jsonb_build_object('state','revoked'); end if;
  update atum_private.cloud_file_grants g set invocation=i.fence
    from atum_private.drive_mappings m where m.principal=model.owner and m.state='active'
    and g.owner=model.owner and g.agent=model.agent and g.room=i.room and g.event=i.event
    and g.invocation is null and g.expires_at>clock_timestamp()
    and m.personal_space_id=(g.resource->>'storage')||'$'||(g.resource->>'space');
  select coalesce(jsonb_agg(jsonb_build_object('grantId',g.id,'requestId',g.request_id,'mode',g.mode,'size',g.size,
    'label',coalesce(g.leaf_name,'Output'),'expiresAt',floor(extract(epoch from least(g.expires_at,i.expires_at))*1000)) order by g.id),'[]'::jsonb)
    into grants from atum_private.cloud_file_grants g join atum_private.drive_mappings m on m.principal=g.owner and m.state='active'
    where g.owner=model.owner and g.agent=model.agent and g.room=i.room and g.event=i.event and g.invocation=i.fence
      and g.expires_at>clock_timestamp() and m.personal_space_id=(g.resource->>'storage')||'$'||(g.resource->>'space');
  return jsonb_build_object('state','active','invocationId',i.fence,'grants',grants);
end $$;
revoke all on function atum.cloud_controller_file_list(uuid,text,uuid,jsonb) from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.cloud_controller_file_list(uuid,text,uuid,jsonb) to service_role;
commit;
