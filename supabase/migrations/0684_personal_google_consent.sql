-- /3 read-only personal Google. Preserve 0290's exact validator and 'ready'
-- sentinel for every unversioned consumer (including background learning,
-- sweeps, Teams, controller, host and Drive indexing). The owner and their
-- default assistant use the scope-aware Shell MCP broker, never raw tokens.
begin;
-- A sign-in may start after the operator's preflight. Check again under
-- both locks. An exchange can still be awaiting Google after link expiry.
set local transaction_timeout = '2s';
set local lock_timeout = '200ms';
lock table atum_private.google_oauth_operations, atum_private.google_connections in access exclusive mode nowait;
do $drain$
begin
  if exists (
    select from atum_private.google_oauth_operations
    where state='exchanging' or (state='pending' and expires_at>clock_timestamp())
  ) then
    raise exception '0684 requires drained Google sign-ins';
  end if;
end $drain$;

create function atum_private.google_personal_scopes(s text[]) returns boolean
language sql immutable strict set search_path=pg_catalog,pg_temp as $$
  select cardinality(s) between 3 and 5
    and s[1:2]=array['openid','https://www.googleapis.com/auth/userinfo.email']
    and s=array(select scope from unnest(array[
      'openid','https://www.googleapis.com/auth/userinfo.email',
      'https://www.googleapis.com/auth/gmail.readonly',
      'https://www.googleapis.com/auth/drive.readonly',
      'https://www.googleapis.com/auth/calendar.readonly'
    ]) with ordinality as allowed(scope,ord) where scope=any(s) order by ord)
$$;
revoke all on function atum_private.google_personal_scopes(text[])
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

alter table atum_private.google_connections
  drop constraint google_connections_state_check,
  drop constraint google_connections_check6,
  add constraint google_connections_state_check check (state in ('disconnected','ready','limited','revoking','attention')),
  add constraint google_connections_check6 check (state='disconnected'
    or (state<>'limited' and atum_private.google_scopes_valid(scopes))
    or (state<>'ready' and google_sub is not null and atum_private.google_personal_scopes(scopes)));

-- A null request set denotes /1. Leave previous connections and expired
-- operations untouched. The callback rejects an expired link.
alter table atum_private.google_oauth_operations
  add column requested_scopes text[] check (atum_private.google_personal_scopes(requested_scopes)),
  add column base_revision bigint,
  add column base_state text;

-- A /1 begin that entered the old function while the migration held the
-- lock can still insert its old column list after commit. It already holds
-- the owner lock. Only that insert needs the missing connection snapshot.
create function atum_private.google_legacy_begin_snapshot() returns trigger
language plpgsql set search_path=pg_catalog,pg_temp as $$
declare c atum_private.google_connections;
begin
  select * into c from atum_private.google_connections where owner=new.owner for update;
  if c.disconnect_operation is not null
    or (c.state<>'disconnected' and not atum_private.google_scopes_valid(c.scopes))
    or exists(select from atum_private.google_oauth_operations where owner=new.owner
      and requested_scopes is not null and state in ('pending','exchanging'))
  then raise exception 'matrix_conflict' using errcode='PT409',detail='stale_revision'; end if;
  new.base_revision:=coalesce(c.revision,0);
  new.base_state:=coalesce(c.state,'disconnected');
  return new;
end $$;
revoke all on function atum_private.google_legacy_begin_snapshot()
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
create trigger google_legacy_begin_snapshot before insert on atum_private.google_oauth_operations
  for each row when (new.state='pending' and new.requested_scopes is null
    and new.base_revision is null and new.base_state is null)
  execute function atum_private.google_legacy_begin_snapshot();

do $guard$
begin
  if (select md5(prosrc) from pg_proc where oid='atum.google_connection_begin(uuid,jsonb)'::regprocedure) is distinct from '27e4232e0bfb8c59e8f0c69c45e96d56'
  then raise exception '0684 predecessor drift: google_connection_begin'; end if;
end $guard$;
CREATE OR REPLACE FUNCTION atum.google_connection_begin(p_owner uuid, p_input jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
declare row atum_private.google_oauth_operations; v_hash text;
  c atum_private.google_connections; requested text[];
  v_now timestamptz:=clock_timestamp();
begin
  if p_input->>'profile'='atum.google-connection/3' then
    if jsonb_typeof(p_input->'requestedScopes') is distinct from 'array'
      or jsonb_typeof(p_input->'expectedRevision') is distinct from 'number'
      or p_input->>'expectedRevision' !~ '^(0|[1-9][0-9]{0,15})$'
    then raise exception 'matrix_invalid'; end if;
    requested:=array(select jsonb_array_elements_text(p_input->'requestedScopes'));
    if not atum_private.google_personal_scopes(requested) then raise exception 'matrix_invalid'; end if;
  elsif p_input->>'profile' is distinct from 'atum.google-connection/1'
    or p_input ?| array['requestedScopes','expectedRevision'] then raise exception 'matrix_invalid';
  end if;
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or (select array_agg(k order by k) from jsonb_object_keys(p_input-'requestedScopes'-'expectedRevision') k)
      is distinct from array['keyVersion','operationId','profile','requestId',
        'returnTo','stateHash','verifierCiphertext']::text[]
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
  select * into c from atum_private.google_connections where owner=p_owner for update;
  if c.disconnect_operation is not null
    or (requested is not null and (p_input->>'expectedRevision')::bigint<>coalesce(c.revision,0))
    or (c.state<>'disconnected' and (requested is null)<>atum_private.google_scopes_valid(c.scopes))
  then raise exception 'matrix_conflict' using errcode='PT409',detail='stale_revision'; end if;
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
    if row.request_hash<>v_hash or row.requested_scopes is distinct from requested
      or row.base_revision is distinct from coalesce(c.revision,0)
      or row.base_state is distinct from coalesce(c.state,'disconnected') then raise exception 'matrix_conflict'
      using errcode='PT409',detail='request_conflict'; end if;
    if row.state<>'pending' then raise exception 'matrix_conflict'
      using errcode='PT409',detail='request_conflict'; end if;
  else
    -- A later personal consent supersedes outstanding links, including
    -- an earlier exchange still waiting on Google. Preserve /1-only retries.
    update atum_private.google_oauth_operations set state='refused', reason='invalid',
      verifier_ciphertext=null,updated_at=v_now
      where owner=p_owner and state in ('pending','exchanging')
        and (requested is not null or requested_scopes is not null);
    insert into atum_private.google_oauth_operations(
      requested_scopes,base_revision,base_state,
      operation,owner,request_id,request_hash,return_to,state_hash,
      verifier_ciphertext,key_version,state,expires_at,created_at,updated_at)
    values(requested,coalesce(c.revision,0),coalesce(c.state,'disconnected'),
      (p_input->>'operationId')::uuid,p_owner,(p_input->>'requestId')::uuid,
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
  if (select md5(prosrc) from pg_proc where oid='atum.google_connection_callback_finish(uuid,jsonb)'::regprocedure) is distinct from '6ece64127d5c90e1f07fa2196cef8d3d'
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
  v_keys text[]; v_profile text; v_scopes text[]; v_sub text; v_email text;
begin
  if p_operation is null or p_input is null or jsonb_typeof(p_input)<>'object'
    or p_input->>'state' is null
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
  v_profile:=case when op.requested_scopes is null then 'atum.google-connection/1' else 'atum.google-connection/3' end;
  if p_input->>'profile' is distinct from v_profile then raise exception 'matrix_invalid'; end if;
  if op.state='connected' then return jsonb_build_object(
    'profile',v_profile,'state','connected','operationId',op.operation);
  end if;
  if op.state='refused' then return jsonb_build_object(
    'profile',v_profile,'state','refused',
    'operationId',op.operation,'reason',op.reason);
  end if;
  if op.state<>'exchanging' then raise exception 'matrix_conflict'
    using errcode='PT409',detail='request_conflict'; end if;

  -- Same lock order as begin and disconnect. A stale success can never
  -- resurrect a revoked, replaced, expired or newly parked credential.
  select * into connection from atum_private.google_connections where owner=op.owner for update;
  v_now:=clock_timestamp();
  if op.expires_at<=v_now or op.base_revision is distinct from coalesce(connection.revision,0)
    or op.base_state is distinct from coalesce(connection.state,'disconnected')
    or connection.disconnect_operation is not null
  then p_input:=jsonb_build_object('profile',v_profile,'state','refused',
    'reason',case when op.expires_at<=v_now then 'expired' else 'invalid' end); end if;
  if p_input->>'state'='refused' then
    if (select array_agg(k order by k) from jsonb_object_keys(p_input) k)
        is distinct from array['profile','reason','state']::text[]
      or p_input->>'reason' not in
        ('invalid','expired','provider_refused','provider_unavailable','google_account_mismatch')
    then raise exception 'matrix_invalid'; end if;
    update atum_private.google_oauth_operations
      set state='refused',reason=p_input->>'reason',verifier_ciphertext=null,
        updated_at=v_now where operation=op.operation returning * into op;
    return jsonb_build_object('profile',v_profile,
      'state','refused','operationId',op.operation,'reason',op.reason);
  end if;

  if jsonb_typeof(p_input->'scopes') is distinct from 'array' then raise exception 'matrix_invalid'; end if;
  v_scopes:=array(select jsonb_array_elements_text(p_input->'scopes'));
  v_keys:=(select array_agg(k order by k collate "C") from jsonb_object_keys(p_input) k);
  if v_keys is distinct from array['keyVersion','profile','refreshCiphertext','scopes','state']::text[]
    and v_keys is distinct from array['googleEmail','googleSub','keyVersion','profile','refreshCiphertext',
      'scopes','state']::text[]
    or not atum_private.google_ciphertext_valid(p_input->>'refreshCiphertext')
    or jsonb_typeof(p_input->'keyVersion')<>'number'
    or coalesce(p_input->>'keyVersion','') !~ '^[1-9][0-9]{0,8}$'
    or (op.requested_scopes is null and not atum_private.google_scopes_valid(v_scopes))
    or (op.requested_scopes is not null and (not (p_input ? 'googleSub')
      or not atum_private.google_personal_scopes(v_scopes) or not v_scopes <@ op.requested_scopes))
  then raise exception 'matrix_invalid'; end if;
  if connection.google_sub is not null and not (p_input ? 'googleSub') then
    update atum_private.google_oauth_operations
      set state='refused',reason='invalid',verifier_ciphertext=null,
        updated_at=v_now where operation=op.operation returning * into op;
    return jsonb_build_object('profile',v_profile,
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
      return jsonb_build_object('profile',v_profile,
        'state','refused','operationId',op.operation,'reason',op.reason);
    end if;
  end if;
  insert into atum_private.google_connections(
      owner,revision,state,refresh_ciphertext,key_version,scopes,connected_at,
      reason,disconnect_operation,disconnect_request,updated_at,google_sub,google_email)
    values(op.owner,1,case when op.requested_scopes is null then 'ready' else 'limited' end,
      p_input->>'refreshCiphertext',
      (p_input->>'keyVersion')::integer,
      v_scopes,
      v_now,null,null,null,v_now,v_sub,v_email)
    on conflict(owner) do update set
      revision=atum_private.google_connections.revision+1,state=excluded.state,
      refresh_ciphertext=excluded.refresh_ciphertext,key_version=excluded.key_version,
      scopes=excluded.scopes,connected_at=excluded.connected_at,reason=null,
      disconnect_operation=null,disconnect_request=null,updated_at=excluded.updated_at,
      google_sub=coalesce(excluded.google_sub,atum_private.google_connections.google_sub),
      google_email=coalesce(excluded.google_email,atum_private.google_connections.google_email)
    returning * into connection;
  update atum_private.google_oauth_operations
    set state='connected',reason=null,verifier_ciphertext=null,updated_at=v_now
    where operation=op.operation;
  return jsonb_build_object('profile',v_profile,
    'state','connected','operationId',op.operation);
end $function$;

-- Surgical substitutions preserve installed RPC OIDs, ACLs, erasure
-- exceptions and other policies. Pin both sides of every change.
do $patch$
declare r record; body text; i int;
begin
  for r in select * from (values
    ('atum.google_connection_callback_take(text)'::regprocedure,'e45b055a6189dd997ebc79c50ba111ce','619c8362472402ae6d3060b4f3fdd89b',array[
      $s$'profile','atum.google-connection/1'$s$, $s$'profile',case when row.requested_scopes is null then 'atum.google-connection/1' else 'atum.google-connection/3' end$s$,
      $s$'keyVersion',row.key_version);$s$, $s$'keyVersion',row.key_version)
    ||case when row.requested_scopes is null then '{}'::jsonb
      else jsonb_build_object('profile','atum.google-connection/3','requestedScopes',row.requested_scopes) end;$s$]),
    ('atum.google_connection_status(uuid)'::regprocedure,'98f7c82b304ecd4e06986fd8605756a1','1dfc22fec194872fa05b003ca94c94d2',array[
      $s$if c.state='ready' then$s$, $s$if atum_private.google_personal_scopes(c.scopes) then
    v_pin:=v_pin||jsonb_build_object('profile','atum.google-connection/3');
  end if;
  if c.state in ('ready','limited') then$s$]),
    ('atum.account_connections(uuid)'::regprocedure,'62fc93bc8b8bace239f5e1ee88acf126','cd66d9446c71aba22bd14b0987d04dbf',array[
      $s$case g.state when 'ready'$s$, $s$case g.state when 'limited' then 'needs_attention' when 'ready'$s$]),
    ('atum.google_connection_disconnect_begin(uuid,jsonb)'::regprocedure,'950494553fbede804c6b7fb0ec22b9ad','1ed84f835ded0aae97fc8b546b76e2f3',array[
      $s$p_input->>'profile'<>'atum.google-connection/1'$s$, $s$coalesce(p_input->>'profile','') not in ('atum.google-connection/1','atum.google-connection/3')$s$,
      $s$  if c.disconnect_request=$s$, $s$  if p_input->>'profile'='atum.google-connection/1' and atum_private.google_personal_scopes(c.scopes)
    and not atum_private.account_deletion_erasing(p_owner)
  then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  if c.disconnect_request=$s$]),
    ('atum.google_connection_disconnect_finish(uuid,uuid,text)'::regprocedure,'5ca9be292c0b5390382761ddd2c8c7f4','2ade2329b90cc0314de75b112d6258e1',array[
      $s$c.disconnect_operation<>p_operation$s$, $s$c.disconnect_operation is distinct from p_operation$s$]),
    ('atum.google_connection_token_rotate(uuid,bigint,text,text,integer)'::regprocedure,'0898347170762c5ce36bb377f9e9d397','29d3af034340fe36654cc364136b3d35',array[
      $s$        state = 'ready',$s$, $s$        state = case when state='limited' then 'limited' else 'ready' end,$s$,
      $s$        state = 'ready'
        or (state = 'attention'$s$, $s$        state in ('ready','limited')
        or (atum_private.google_scopes_valid(scopes) and state = 'attention'$s$]),
    ('atum.google_connection_token_failed_if_current(uuid,bigint,text)'::regprocedure,'c41857c74d74afe179ec292e78331b68','ba1531cc1c17db063d279e680e67d1f2',array[
      $s$and state = 'ready'$s$, $s$and state in ('ready','limited')$s$]),
    ('atum.google_mcp_prepare(uuid,uuid,uuid)'::regprocedure,'00f20486f4e26e35ae8fec2b038fbd49','a5c16555efaad897a513277ffc93e0e7',array[
      $s$and state='ready' for share$s$, $s$and (state='ready' or (state='limited' and exists(select 1 from atum.assistants a
     where a.owner_principal=p_owner and a.principal=p_agent and a.is_default and a.status='active'))) for share$s$,
      $s$'latchedAt',0);$s$, $s$'latchedAt',0)
   ||case when c.state='limited' then jsonb_build_object('googleSub',c.google_sub) else '{}'::jsonb end;$s$]),
    ('atum.google_mcp_confirm(uuid,uuid,bigint)'::regprocedure,'a155e2af18934e287fe04716b6d2b7bb','3ab1ffb5ea39e7c961cb77ff83bf3682',array[
      $s$and atum.google_owner_token_confirm(p_owner,p_agent,p_revision);$s$, $s$and (atum.google_owner_token_confirm(p_owner,p_agent,p_revision)
     or exists(select 1 from atum_private.google_connections c join atum.assistants a on a.owner_principal=c.owner
       where c.owner=p_owner and c.revision=p_revision and c.state='limited' and a.principal=p_agent
         and a.is_default and a.status='active' for share of a,c));$s$]),
    ('atum.google_mcp_human_prepare(uuid)'::regprocedure,'13709886b512cf7851bd0dcd49df7991','026354e3895ca26f46eef62ce511344d',array[
      $s$and state='ready' for share$s$, $s$and state in ('ready','limited') for share$s$,
      $s$to_jsonb(c.scopes));$s$, $s$to_jsonb(c.scopes))
    ||case when c.state='limited' then jsonb_build_object('googleSub',c.google_sub) else '{}'::jsonb end;$s$]),
    ('atum.google_mcp_human_confirm(uuid,bigint)'::regprocedure,'20876b50f8d6860160a97f9e8cd86c6a','8b295a0c907820539a174391ba60d849',array[
      $s$and state='ready' for share$s$, $s$and state in ('ready','limited') for share$s$]),
    ('atum.google_mcp_work_propose(uuid,bigint,jsonb,text,jsonb,text)'::regprocedure,'75f3c3f26c420e005a278d885a00c2b7','bdba0b209834505f0b94aeb77172b22e',array[
      $s$if atum.google_mcp_human_confirm(p_owner,p_revision) is distinct from true then$s$, $s$if atum.google_mcp_human_confirm(p_owner,p_revision) is distinct from true
    or not exists(select 1 from atum_private.google_connections where owner=p_owner and revision=p_revision and state='ready') then$s$]),
    ('atum.google_mcp_work_approve(uuid,uuid,text,bigint)'::regprocedure,'0aa75879080c936db2a9bdee9a72c297','e5f60ddcd37aa5dfb135825d325f0040',array[
      $s$if atum.google_mcp_human_confirm(p_owner,p_revision) is distinct from true then$s$, $s$if atum.google_mcp_human_confirm(p_owner,p_revision) is distinct from true
    or not exists(select 1 from atum_private.google_connections where owner=p_owner and revision=p_revision and state='ready') then$s$])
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
commit;
