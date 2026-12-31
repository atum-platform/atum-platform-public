-- Disable new offers first. Disconnect through the normal owner revoke
-- path and let exchanges drain. Never promote or discard a sealed grant.
begin;
set local transaction_timeout = '2s';
set local lock_timeout = '200ms';
lock table atum_private.google_oauth_operations, atum_private.google_connections in access exclusive mode nowait;
update atum_private.google_oauth_operations set state='refused', reason='expired',
  verifier_ciphertext=null, updated_at=clock_timestamp()
  where state='pending' and expires_at<=clock_timestamp();
do $guard$
begin
  if exists(select 1 from atum_private.google_connections where atum_private.google_personal_scopes(scopes))
    or exists(select 1 from atum_private.google_oauth_operations where state in ('pending','exchanging'))
  then raise exception '0684 rollback requires drained operations and confirmed limited disconnects'; end if;
end $guard$;

do $guard$
begin
  if (select md5(prosrc) from pg_proc where oid='atum.google_connection_begin(uuid,jsonb)'::regprocedure) is distinct from '97583fc809775ac9b964ef7522dc7649'
  then raise exception '0684 predecessor drift: google_connection_begin'; end if;
end $guard$;
CREATE OR REPLACE FUNCTION atum.google_connection_begin(p_owner uuid, p_input jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
declare row atum_private.google_oauth_operations; v_hash text;
  v_now timestamptz:=clock_timestamp();
begin
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or (select array_agg(k order by k) from jsonb_object_keys(p_input) k)
      is distinct from array['keyVersion','operationId','profile','requestId',
        'returnTo','stateHash','verifierCiphertext']::text[]
    or p_input->>'profile'<>'atum.google-connection/1'
    or coalesce(p_input->>'operationId','')
      !~ '^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$'
    or coalesce(p_input->>'requestId','')
      !~ '^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$'
    or p_input->>'returnTo' not in ('desktop','mobile')
    or coalesce(p_input->>'stateHash','') !~ '^[a-f0-9]{64}$'
    or not atum_private.google_ciphertext_valid(p_input->>'verifierCiphertext')
    or jsonb_typeof(p_input->'keyVersion')<>'number'
    or coalesce(p_input->>'keyVersion','') !~ '^[1-9][0-9]{0,8}$'
  then raise exception 'matrix_invalid'; end if;
  if not atum_private.cloud_owner_serial(p_owner)
  then raise exception 'matrix_denied'; end if;
  -- Idempotency covers the public owner request only. Random OAuth state and
  -- PKCE bytes are provider output; an exact retry receives the first sealed
  -- payload and rebuilds the same authorize URL.
  v_hash:=encode(extensions.digest(convert_to(jsonb_build_object(
    'returnTo',p_input->>'returnTo')::text,'utf8'),'sha256'),'hex');
  perform pg_advisory_xact_lock(hashtextextended(
    'atum.google-connect:'||p_owner::text||':'||(p_input->>'requestId'),235));
  select * into row from atum_private.google_oauth_operations
    where owner=p_owner and request_id=(p_input->>'requestId')::uuid for update;
  if found then
    if row.request_hash<>v_hash then raise exception 'matrix_conflict'
      using errcode='PT409',detail='request_conflict'; end if;
    if row.state<>'pending' then raise exception 'matrix_conflict'
      using errcode='PT409',detail='request_conflict'; end if;
  else
    insert into atum_private.google_oauth_operations(
      operation,owner,request_id,request_hash,return_to,state_hash,
      verifier_ciphertext,key_version,state,expires_at,created_at,updated_at)
    values((p_input->>'operationId')::uuid,p_owner,(p_input->>'requestId')::uuid,
      v_hash,p_input->>'returnTo',p_input->>'stateHash',
      p_input->>'verifierCiphertext',(p_input->>'keyVersion')::integer,
      'pending',v_now+interval '10 minutes',v_now,v_now)
    returning * into row;
  end if;
  return jsonb_strip_nulls(jsonb_build_object(
    'operationId',row.operation,'state',row.state,
    'expiresAt',floor(extract(epoch from row.expires_at)*1000),
    'returnTo',row.return_to,'stateHash',row.state_hash,
    'verifierCiphertext',row.verifier_ciphertext,'keyVersion',row.key_version));
end $function$;

do $guard$
begin
  if (select md5(prosrc) from pg_proc where oid='atum.google_connection_callback_finish(uuid,jsonb)'::regprocedure) is distinct from 'b4b6c5b4ff239bf9c9fc9e571cae930c'
  then raise exception '0684 predecessor drift: google_connection_callback_finish'; end if;
end $guard$;
CREATE OR REPLACE FUNCTION atum.google_connection_callback_finish(p_operation uuid, p_input jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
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
end $function$;

-- Surgical substitutions preserve installed RPC OIDs, ACLs, erasure
-- exceptions and other policies. Pin both sides of every change.
do $patch$
declare r record; body text; i int;
begin
  for r in select * from (values
    ('atum.google_connection_callback_take(text)'::regprocedure,'619c8362472402ae6d3060b4f3fdd89b','e45b055a6189dd997ebc79c50ba111ce',array[
      $s$'keyVersion',row.key_version)
    ||case when row.requested_scopes is null then '{}'::jsonb
      else jsonb_build_object('profile','atum.google-connection/3','requestedScopes',row.requested_scopes) end;$s$, $s$'keyVersion',row.key_version);$s$,
      $s$'profile',case when row.requested_scopes is null then 'atum.google-connection/1' else 'atum.google-connection/3' end$s$, $s$'profile','atum.google-connection/1'$s$]),
    ('atum.google_connection_status(uuid)'::regprocedure,'1dfc22fec194872fa05b003ca94c94d2','98f7c82b304ecd4e06986fd8605756a1',array[
      $s$if atum_private.google_personal_scopes(c.scopes) then
    v_pin:=v_pin||jsonb_build_object('profile','atum.google-connection/3');
  end if;
  if c.state in ('ready','limited') then$s$, $s$if c.state='ready' then$s$]),
    ('atum.account_connections(uuid)'::regprocedure,'cd66d9446c71aba22bd14b0987d04dbf','62fc93bc8b8bace239f5e1ee88acf126',array[
      $s$case g.state when 'limited' then 'needs_attention' when 'ready'$s$, $s$case g.state when 'ready'$s$]),
    ('atum.google_connection_disconnect_begin(uuid,jsonb)'::regprocedure,'1ed84f835ded0aae97fc8b546b76e2f3','950494553fbede804c6b7fb0ec22b9ad',array[
      $s$  if p_input->>'profile'='atum.google-connection/1' and atum_private.google_personal_scopes(c.scopes)
    and not atum_private.account_deletion_erasing(p_owner)
  then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  if c.disconnect_request=$s$, $s$  if c.disconnect_request=$s$,
      $s$coalesce(p_input->>'profile','') not in ('atum.google-connection/1','atum.google-connection/3')$s$, $s$p_input->>'profile'<>'atum.google-connection/1'$s$]),
    ('atum.google_connection_disconnect_finish(uuid,uuid,text)'::regprocedure,'2ade2329b90cc0314de75b112d6258e1','5ca9be292c0b5390382761ddd2c8c7f4',array[
      $s$c.disconnect_operation is distinct from p_operation$s$, $s$c.disconnect_operation<>p_operation$s$]),
    ('atum.google_connection_token_rotate(uuid,bigint,text,text,integer)'::regprocedure,'29d3af034340fe36654cc364136b3d35','0898347170762c5ce36bb377f9e9d397',array[
      $s$        state in ('ready','limited')
        or (atum_private.google_scopes_valid(scopes) and state = 'attention'$s$, $s$        state = 'ready'
        or (state = 'attention'$s$,
      $s$        state = case when state='limited' then 'limited' else 'ready' end,$s$, $s$        state = 'ready',$s$]),
    ('atum.google_connection_token_failed_if_current(uuid,bigint,text)'::regprocedure,'ba1531cc1c17db063d279e680e67d1f2','c41857c74d74afe179ec292e78331b68',array[
      $s$and state in ('ready','limited')$s$, $s$and state = 'ready'$s$]),
    ('atum.google_mcp_prepare(uuid,uuid,uuid)'::regprocedure,'a5c16555efaad897a513277ffc93e0e7','00f20486f4e26e35ae8fec2b038fbd49',array[
      $s$'latchedAt',0)
   ||case when c.state='limited' then jsonb_build_object('googleSub',c.google_sub) else '{}'::jsonb end;$s$, $s$'latchedAt',0);$s$,
      $s$and (state='ready' or (state='limited' and exists(select 1 from atum.assistants a
     where a.owner_principal=p_owner and a.principal=p_agent and a.is_default and a.status='active'))) for share$s$, $s$and state='ready' for share$s$]),
    ('atum.google_mcp_confirm(uuid,uuid,bigint)'::regprocedure,'3ab1ffb5ea39e7c961cb77ff83bf3682','a155e2af18934e287fe04716b6d2b7bb',array[
      $s$and (atum.google_owner_token_confirm(p_owner,p_agent,p_revision)
     or exists(select 1 from atum_private.google_connections c join atum.assistants a on a.owner_principal=c.owner
       where c.owner=p_owner and c.revision=p_revision and c.state='limited' and a.principal=p_agent
         and a.is_default and a.status='active' for share of a,c));$s$, $s$and atum.google_owner_token_confirm(p_owner,p_agent,p_revision);$s$]),
    ('atum.google_mcp_human_prepare(uuid)'::regprocedure,'026354e3895ca26f46eef62ce511344d','13709886b512cf7851bd0dcd49df7991',array[
      $s$to_jsonb(c.scopes))
    ||case when c.state='limited' then jsonb_build_object('googleSub',c.google_sub) else '{}'::jsonb end;$s$, $s$to_jsonb(c.scopes));$s$,
      $s$and state in ('ready','limited') for share$s$, $s$and state='ready' for share$s$]),
    ('atum.google_mcp_human_confirm(uuid,bigint)'::regprocedure,'8b295a0c907820539a174391ba60d849','20876b50f8d6860160a97f9e8cd86c6a',array[
      $s$and state in ('ready','limited') for share$s$, $s$and state='ready' for share$s$]),
    ('atum.google_mcp_work_propose(uuid,bigint,jsonb,text,jsonb,text)'::regprocedure,'bdba0b209834505f0b94aeb77172b22e','75f3c3f26c420e005a278d885a00c2b7',array[
      $s$if atum.google_mcp_human_confirm(p_owner,p_revision) is distinct from true
    or not exists(select 1 from atum_private.google_connections where owner=p_owner and revision=p_revision and state='ready') then$s$, $s$if atum.google_mcp_human_confirm(p_owner,p_revision) is distinct from true then$s$]),
    ('atum.google_mcp_work_approve(uuid,uuid,text,bigint)'::regprocedure,'e5f60ddcd37aa5dfb135825d325f0040','0aa75879080c936db2a9bdee9a72c297',array[
      $s$if atum.google_mcp_human_confirm(p_owner,p_revision) is distinct from true
    or not exists(select 1 from atum_private.google_connections where owner=p_owner and revision=p_revision and state='ready') then$s$, $s$if atum.google_mcp_human_confirm(p_owner,p_revision) is distinct from true then$s$])
  ) as changes(fn,pre,post,edits) loop
    -- 0688 may already hold this routine in its stricter form. Keep it.
    if r.fn='atum.google_connection_disconnect_finish(uuid,uuid,text)'::regprocedure
      and (select md5(prosrc) from pg_proc where oid=r.fn)='6bbaca8861e2fea07557971baa83d393'
    then continue; end if;
    if (select md5(prosrc) from pg_proc where oid=r.fn) is distinct from r.pre then
      raise exception '0684 predecessor drift: %', r.fn;
    end if;
    body:=pg_get_functiondef(r.fn);
    for i in 1..cardinality(r.edits) by 2 loop
      body:=replace(body,r.edits[i],r.edits[i+1]);
    end loop;
    execute body;
    if (select md5(prosrc) from pg_proc where oid=r.fn) is distinct from r.post then
      raise exception '0684 unexpected result: %', r.fn;
    end if;
  end loop;
end $patch$;
-- Old callbacks must not report limited success under /1 after rollback.
update atum_private.google_oauth_operations set state='refused',reason='invalid'
  where requested_scopes is not null and state='connected';
drop trigger google_legacy_begin_snapshot on atum_private.google_oauth_operations;
drop function atum_private.google_legacy_begin_snapshot();
alter table atum_private.google_oauth_operations drop column requested_scopes, drop column base_revision, drop column base_state;
alter table atum_private.google_connections
  drop constraint google_connections_state_check, drop constraint google_connections_check6,
  add constraint google_connections_state_check check (state in ('disconnected','ready','revoking','attention')),
  add constraint google_connections_check6 check (state='disconnected' or atum_private.google_scopes_valid(scopes));
drop function atum_private.google_personal_scopes(text[]);
commit;
