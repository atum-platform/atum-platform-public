-- 0416: pin the Google account an owner connected (security-audit lead L3, owner choice C, 2026-11-07).
--
-- Lead google-connection/callback/state-not-bound-to-initiating-browser-or-identity: the callback is
-- cookieless and keyed only by the single-use `state`, so whoever completes Google's consent screen for
-- an owner's authorization link decides WHICH Google account becomes that owner's grant. Owner decision:
--   * the first successful connect pins the consenting Google account (the id_token's `sub` + `email`);
--   * a later connect whose `sub` differs is refused with the closed reason `google_account_mismatch`
--     and the existing grant is left untouched;
--   * status returns the pinned email to its owner (and, for 15 minutes after a refusal, `refusal`);
--   * a confirmed disconnect clears the pin, so the owner may deliberately connect another account.
--
-- Additive and order-safe: the callback input's pin keys are optional (an older Shell that sends only
-- the five original keys is accepted only for an unpinned connection). Once pinned, identity-free
-- replacements are refused as invalid, leaving the grant untouched. Existing connections carry no pin
-- until the next successful identity-bearing connect pins them.
alter table atum_private.google_connections
  add column google_sub text,
  add column google_email text,
  add constraint google_connections_pin_shape check ((google_sub is null)=(google_email is null)),
  add constraint google_connections_pin_values check (google_sub is null or
    (google_sub ~ '^[^[:space:][:cntrl:]]{1,255}$' and length(google_email) between 3 and 320
      and google_email ~ '^[^[:space:][:cntrl:]@]+@[^[:space:][:cntrl:]@]+$')),
  add constraint google_connections_pin_only_when_connected check (state<>'disconnected' or google_sub is null);

alter table atum_private.google_oauth_operations
  drop constraint google_oauth_operations_reason_check,
  add constraint google_oauth_operations_reason_check check (reason is null or reason in
    ('invalid','expired','provider_refused','provider_unavailable','google_account_mismatch'));

create or replace function atum.google_connection_callback_finish(
  p_operation uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare op atum_private.google_oauth_operations; v_owner uuid;
  connection atum_private.google_connections; v_now timestamptz:=clock_timestamp();
  v_keys text[]; v_sub text; v_email text;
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
        ('invalid','expired','provider_refused','provider_unavailable','google_account_mismatch')
    then raise exception 'matrix_invalid'; end if;
    update atum_private.google_oauth_operations
      set state='refused',reason=p_input->>'reason',verifier_ciphertext=null,
        updated_at=v_now where operation=op.operation returning * into op;
    return jsonb_build_object('profile','atum.google-connection/1',
      'state','refused','operationId',op.operation,'reason',op.reason);
  end if;

  v_keys:=(select array_agg(k order by k collate "C") from jsonb_object_keys(p_input) k);
  if v_keys is distinct from array['keyVersion','profile','refreshCiphertext','scopes','state']::text[]
    and v_keys is distinct from array['googleEmail','googleSub','keyVersion','profile','refreshCiphertext',
      'scopes','state']::text[]
    or not atum_private.google_ciphertext_valid(p_input->>'refreshCiphertext')
    or jsonb_typeof(p_input->'keyVersion')<>'number'
    or coalesce(p_input->>'keyVersion','') !~ '^[1-9][0-9]{0,8}$'
    or jsonb_typeof(p_input->'scopes')<>'array'
    or not atum_private.google_scopes_valid(array(
      select jsonb_array_elements_text(p_input->'scopes')))
  then raise exception 'matrix_invalid'; end if;
  -- Keep owner -> operation -> connection lock order, even for legacy identity-free payloads.
  select * into connection from atum_private.google_connections where owner=op.owner for update;
  if connection.google_sub is not null and not (p_input ? 'googleSub') then
    update atum_private.google_oauth_operations
      set state='refused',reason='invalid',verifier_ciphertext=null,
        updated_at=v_now where operation=op.operation returning * into op;
    return jsonb_build_object('profile','atum.google-connection/1',
      'state','refused','operationId',op.operation,'reason',op.reason);
  end if;
  if p_input ? 'googleSub' then
    if jsonb_typeof(p_input->'googleSub')<>'string' or jsonb_typeof(p_input->'googleEmail')<>'string'
    then raise exception 'matrix_invalid'; end if;
    v_sub:=p_input->>'googleSub'; v_email:=lower(p_input->>'googleEmail');
    if v_sub !~ '^[^[:space:][:cntrl:]]{1,255}$' or length(v_email) not between 3 and 320
      or v_email !~ '^[^[:space:][:cntrl:]@]+@[^[:space:][:cntrl:]@]+$'
    then raise exception 'matrix_invalid'; end if;
    -- A different Google account than the one pinned: refuse, and leave the grant exactly as it was.
    if connection.google_sub is not null and connection.google_sub<>v_sub then
      update atum_private.google_oauth_operations
        set state='refused',reason='google_account_mismatch',verifier_ciphertext=null,
          updated_at=v_now where operation=op.operation returning * into op;
      return jsonb_build_object('profile','atum.google-connection/1',
        'state','refused','operationId',op.operation,'reason',op.reason);
    end if;
  end if;
  insert into atum_private.google_connections(
      owner,revision,state,refresh_ciphertext,key_version,scopes,connected_at,
      reason,disconnect_operation,disconnect_request,updated_at,google_sub,google_email)
    values(op.owner,1,'ready',p_input->>'refreshCiphertext',
      (p_input->>'keyVersion')::integer,
      array(select jsonb_array_elements_text(p_input->'scopes')),
      v_now,null,null,null,v_now,v_sub,v_email)
    on conflict(owner) do update set
      revision=atum_private.google_connections.revision+1,state='ready',
      refresh_ciphertext=excluded.refresh_ciphertext,key_version=excluded.key_version,
      scopes=excluded.scopes,connected_at=excluded.connected_at,reason=null,
      disconnect_operation=null,disconnect_request=null,updated_at=excluded.updated_at,
      google_sub=coalesce(excluded.google_sub,atum_private.google_connections.google_sub),
      google_email=coalesce(excluded.google_email,atum_private.google_connections.google_email)
    returning * into connection;
  update atum_private.google_oauth_operations
    set state='connected',reason=null,verifier_ciphertext=null,updated_at=v_now
    where operation=op.operation;
  return jsonb_build_object('profile','atum.google-connection/1',
    'state','connected','operationId',op.operation);
end $$;

create or replace function atum.google_connection_status(p_owner uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare c atum_private.google_connections; v_latched boolean; v_mismatch boolean;
  v_pin jsonb:='{}'::jsonb;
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
  -- The pinned account, for its owner only; and a refusal of the newest attempt for 15 minutes.
  if c.google_email is not null then v_pin:=jsonb_build_object('googleEmail',c.google_email); end if;
  select coalesce(o.state='refused' and o.reason='google_account_mismatch'
      and o.updated_at>clock_timestamp()-interval '15 minutes',false) into v_mismatch
    from atum_private.google_oauth_operations o where o.owner=p_owner
    order by o.created_at desc,o.operation limit 1;
  if coalesce(v_mismatch,false) then v_pin:=v_pin||jsonb_build_object('refusal','google_account_mismatch'); end if;
  if c.state='ready' then
    return jsonb_build_object('profile','atum.google-connection/1',
      'revision',c.revision,'state','ready','scopes',to_jsonb(c.scopes),
      'approvedAgents',jsonb_build_array('main'),
      'latchState',case when v_latched then 'latched' else 'none' end,
      'modelPolicy','google_protected_only',
      'connectedAt',floor(extract(epoch from c.connected_at)*1000))||v_pin;
  end if;
  return jsonb_build_object('profile','atum.google-connection/1',
    'revision',c.revision,'state','attention','scopes',to_jsonb(c.scopes),
    'approvedAgents',jsonb_build_array('main'),
    'latchState',case when v_latched then 'latched' else 'none' end,
    'modelPolicy','google_protected_only',
    'reason',case when c.state='revoking' then 'revocation_unknown'
      else coalesce(c.reason,'provider_unavailable') end)||v_pin;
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
      reason=null,disconnect_operation=null,disconnect_request=null,
      google_sub=null,google_email=null,updated_at=v_now
      where owner=p_owner returning * into c;
  else
    update atum_private.google_connections set state='attention',
      reason='revocation_unknown',updated_at=v_now
      where owner=p_owner returning * into c;
  end if;
  return atum.google_connection_status(p_owner);
end $$;
