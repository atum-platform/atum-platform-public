-- Rollback of 0416: forget the pinned Google accounts and restore the 0241 callback, status and disconnect
-- functions. Grants and revisions are untouched; a connection simply stops being pinned. Operations refused for
-- a mismatch are recorded as `invalid` (the closest reason the earlier constraint allows).
begin;
set local lock_timeout='10s';
lock table atum_private.google_connections,atum_private.google_oauth_operations in access exclusive mode;
create or replace function atum.google_connection_callback_finish(
  p_operation uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare op atum_private.google_oauth_operations; v_owner uuid;
  connection atum_private.google_connections; v_now timestamptz:=clock_timestamp();
begin
  if p_operation is null or p_input is null or jsonb_typeof(p_input)<>'object'
    or p_input->>'profile'<>'atum.google-connection/1'
    or p_input->>'state' not in ('connected','refused')
  then raise exception 'matrix_invalid'; end if;
  select owner into v_owner from atum_private.google_oauth_operations
    where operation=p_operation;
  if not found or not atum_private.cloud_owner_serial(v_owner)
  then raise exception 'matrix_denied' using detail='invalid'; end if;
  select * into op from atum_private.google_oauth_operations
    where operation=p_operation for update;
  if not found or op.owner<>v_owner
  then raise exception 'matrix_denied' using detail='invalid'; end if;
  if op.state='connected' then return jsonb_build_object(
    'profile','atum.google-connection/1','state','connected','operationId',op.operation);
  end if;
  if op.state='refused' then return jsonb_build_object(
    'profile','atum.google-connection/1','state','refused',
    'operationId',op.operation,'reason',op.reason);
  end if;
  if op.state<>'exchanging' then raise exception 'matrix_conflict'
    using errcode='PT409',detail='request_conflict'; end if;

  if p_input->>'state'='refused' then
    if (select array_agg(k order by k) from jsonb_object_keys(p_input) k)
        is distinct from array['profile','reason','state']::text[]
      or p_input->>'reason' not in
        ('invalid','expired','provider_refused','provider_unavailable')
    then raise exception 'matrix_invalid'; end if;
    update atum_private.google_oauth_operations
      set state='refused',reason=p_input->>'reason',verifier_ciphertext=null,
        updated_at=v_now where operation=op.operation returning * into op;
    return jsonb_build_object('profile','atum.google-connection/1',
      'state','refused','operationId',op.operation,'reason',op.reason);
  end if;

  if (select array_agg(k order by k) from jsonb_object_keys(p_input) k)
      is distinct from array['keyVersion','profile','refreshCiphertext','scopes','state']::text[]
    or not atum_private.google_ciphertext_valid(p_input->>'refreshCiphertext')
    or jsonb_typeof(p_input->'keyVersion')<>'number'
    or coalesce(p_input->>'keyVersion','') !~ '^[1-9][0-9]{0,8}$'
    or jsonb_typeof(p_input->'scopes')<>'array'
    or not atum_private.google_scopes_valid(array(
      select jsonb_array_elements_text(p_input->'scopes')))
  then raise exception 'matrix_invalid'; end if;
  insert into atum_private.google_connections(
      owner,revision,state,refresh_ciphertext,key_version,scopes,connected_at,
      reason,disconnect_operation,disconnect_request,updated_at)
    values(op.owner,1,'ready',p_input->>'refreshCiphertext',
      (p_input->>'keyVersion')::integer,
      array(select jsonb_array_elements_text(p_input->'scopes')),
      v_now,null,null,null,v_now)
    on conflict(owner) do update set
      revision=atum_private.google_connections.revision+1,state='ready',
      refresh_ciphertext=excluded.refresh_ciphertext,key_version=excluded.key_version,
      scopes=excluded.scopes,connected_at=excluded.connected_at,reason=null,
      disconnect_operation=null,disconnect_request=null,updated_at=excluded.updated_at
    returning * into connection;
  update atum_private.google_oauth_operations
    set state='connected',reason=null,verifier_ciphertext=null,updated_at=v_now
    where operation=op.operation;
  return jsonb_build_object('profile','atum.google-connection/1',
    'state','connected','operationId',op.operation);
end $$;

create or replace function atum.google_connection_status(p_owner uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare c atum_private.google_connections; v_latched boolean;
begin
  if not atum_private.cloud_owner_serial(p_owner)
  then raise exception 'matrix_denied'; end if;
  select * into c from atum_private.google_connections where owner=p_owner;
  select exists(select 1 from atum_private.google_agent_latches
      where owner=p_owner) into v_latched;
  if c.owner is null or c.state='disconnected' then
    return jsonb_build_object('profile','atum.google-connection/1',
      'revision',coalesce(c.revision,0),'state','disconnected','scopes','[]'::jsonb,
      'approvedAgents',jsonb_build_array('main'),
      'latchState',case when v_latched then 'latched' else 'none' end,
      'modelPolicy',case when v_latched then 'google_protected_only' else 'none' end);
  end if;
  if c.state='ready' then
    return jsonb_build_object('profile','atum.google-connection/1',
      'revision',c.revision,'state','ready','scopes',to_jsonb(c.scopes),
      'approvedAgents',jsonb_build_array('main'),
      'latchState',case when v_latched then 'latched' else 'none' end,
      'modelPolicy','google_protected_only',
      'connectedAt',floor(extract(epoch from c.connected_at)*1000));
  end if;
  return jsonb_build_object('profile','atum.google-connection/1',
    'revision',c.revision,'state','attention','scopes',to_jsonb(c.scopes),
    'approvedAgents',jsonb_build_array('main'),
    'latchState',case when v_latched then 'latched' else 'none' end,
    'modelPolicy','google_protected_only',
    'reason',case when c.state='revoking' then 'revocation_unknown'
      else coalesce(c.reason,'provider_unavailable') end);
end $$;

create or replace function atum.google_connection_disconnect_finish(
  p_owner uuid,p_operation uuid,p_outcome text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare c atum_private.google_connections; v_now timestamptz:=clock_timestamp();
begin
  if p_operation is null or p_outcome not in ('confirmed','unknown')
  then raise exception 'matrix_invalid'; end if;
  if not atum_private.cloud_owner_serial(p_owner)
  then raise exception 'matrix_denied'; end if;
  select * into c from atum_private.google_connections
    where owner=p_owner for update;
  if not found or c.disconnect_operation<>p_operation
    or c.state not in ('revoking','attention')
  then raise exception 'matrix_conflict' using errcode='PT409',detail='request_conflict'; end if;
  if p_outcome='confirmed' then
    update atum_private.google_connections set state='disconnected',
      refresh_ciphertext=null,key_version=null,scopes='{}',connected_at=null,
      reason=null,disconnect_operation=null,disconnect_request=null,updated_at=v_now
      where owner=p_owner returning * into c;
  else
    update atum_private.google_connections set state='attention',
      reason='revocation_unknown',updated_at=v_now
      where owner=p_owner returning * into c;
  end if;
  return atum.google_connection_status(p_owner);
end $$;

update atum_private.google_oauth_operations set reason='invalid' where reason='google_account_mismatch';
alter table atum_private.google_oauth_operations
  drop constraint google_oauth_operations_reason_check,
  add constraint google_oauth_operations_reason_check check (reason is null or reason in
    ('invalid','expired','provider_refused','provider_unavailable'));
alter table atum_private.google_connections
  drop constraint google_connections_pin_only_when_connected,
  drop constraint google_connections_pin_values,
  drop constraint google_connections_pin_shape,
  drop column google_email,
  drop column google_sub;
commit;
