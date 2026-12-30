-- H-G provider: account-level Google Web OAuth custody and the Main-only,
-- one-way cloud latch frozen by atum.google-connection/1.
--
-- SQL never receives a plaintext authorization code, refresh token, client
-- secret or sealing key. The Shell seals the PKCE verifier and refresh token
-- before these service-only functions store either ciphertext. Access tokens
-- are minted in Shell memory and never enter this schema.
-- Rollback: supabase/rollbacks/0241_google_connection_provider.down.sql.
begin;

do $$
begin
  if md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum_private.matrix_model_apply_grant(jsonb,uuid)')))
      is distinct from 'e8467ab8007b983702b1e01fe332687f'
    or md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum.cloud_model_grant_check(text,uuid,text)')))
      is distinct from '9e5b8e33fd369e1ee99bac60802a8eca'
  then raise exception '0241 refused: H-M grant predecessor bodies changed'; end if;
end $$;

create function atum_private.google_scopes_valid(p_scopes text[]) returns boolean
language sql immutable set search_path=pg_catalog,pg_temp as $$
  select p_scopes=array[
    'openid',
    'https://www.googleapis.com/auth/userinfo.email',
    'https://www.googleapis.com/auth/gmail.readonly',
    'https://www.googleapis.com/auth/gmail.send',
    'https://www.googleapis.com/auth/calendar.calendarlist.readonly',
    'https://www.googleapis.com/auth/calendar.events',
    'https://www.googleapis.com/auth/drive.readonly']::text[]
$$;

create table atum_private.google_oauth_operations (
  operation uuid primary key,
  owner uuid not null references atum.principals(id) on delete restrict,
  request_id uuid not null,
  request_hash text not null check (request_hash ~ '^[a-f0-9]{64}$'),
  return_to text not null check (return_to in ('desktop','mobile')),
  state_hash text not null unique check (state_hash ~ '^[a-f0-9]{64}$'),
  verifier_ciphertext text,
  key_version integer not null check (key_version between 1 and 2147483647),
  state text not null check (state in ('pending','exchanging','connected','refused')),
  reason text check (reason is null or reason in
    ('invalid','expired','provider_refused','provider_unavailable')),
  expires_at timestamptz not null,
  created_at timestamptz not null default clock_timestamp(),
  updated_at timestamptz not null default clock_timestamp(),
  unique(owner,request_id),
  check (expires_at<=created_at+interval '10 minutes'),
  check ((state in ('pending','exchanging'))=(verifier_ciphertext is not null)),
  check ((state='refused')=(reason is not null)),
  check (verifier_ciphertext is null or
    length(verifier_ciphertext) between 59 and 16384 and verifier_ciphertext
      ~ '^v1[.][A-Za-z0-9_-]{16}[.][A-Za-z0-9_-]{22}[.][A-Za-z0-9_-]+$')
);
create index google_oauth_operations_owner_created
  on atum_private.google_oauth_operations(owner,created_at desc);

create table atum_private.google_connections (
  owner uuid primary key references atum.principals(id) on delete restrict,
  revision bigint not null check (revision between 0 and 9007199254740991),
  state text not null check (state in ('disconnected','ready','revoking','attention')),
  refresh_ciphertext text,
  key_version integer check (key_version between 1 and 2147483647),
  scopes text[] not null default '{}',
  connected_at timestamptz,
  reason text check (reason is null or reason in
    ('revocation_unknown','provider_unavailable')),
  disconnect_operation uuid,
  disconnect_request uuid,
  updated_at timestamptz not null default clock_timestamp(),
  check ((state='disconnected')=(refresh_ciphertext is null)),
  check ((state='disconnected')=(key_version is null)),
  check ((state='disconnected')=(cardinality(scopes)=0)),
  check ((state='disconnected')=(connected_at is null)),
  check ((state='attention')=(reason is not null)),
  check (state='attention' or reason is null),
  check (refresh_ciphertext is null or
    length(refresh_ciphertext) between 59 and 16384 and refresh_ciphertext
      ~ '^v1[.][A-Za-z0-9_-]{16}[.][A-Za-z0-9_-]{22}[.][A-Za-z0-9_-]+$'),
  check (state='disconnected' or atum_private.google_scopes_valid(scopes)),
  check (state<>'revoking' or
    (disconnect_operation is not null and disconnect_request is not null)),
  check (reason<>'revocation_unknown' or
    (disconnect_operation is not null and disconnect_request is not null)),
  check ((disconnect_operation is null)=(disconnect_request is null))
);

create table atum_private.google_agent_latches (
  agent uuid primary key references atum.principals(id) on delete restrict,
  owner uuid not null references atum.principals(id) on delete restrict,
  source text not null check (source in ('token','desktop')),
  latched_at timestamptz not null,
  request_id uuid not null,
  unique(owner,agent)
);
create index google_agent_latches_owner_agent
  on atum_private.google_agent_latches(owner,agent);

alter table atum_private.google_oauth_operations enable row level security;
alter table atum_private.google_connections enable row level security;
alter table atum_private.google_agent_latches enable row level security;
revoke all on atum_private.google_oauth_operations,
  atum_private.google_connections,atum_private.google_agent_latches
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

create function atum_private.google_ciphertext_valid(p_value text) returns boolean
language sql immutable set search_path=pg_catalog,pg_temp as $$
  select length(p_value) between 59 and 16384 and p_value
    ~ '^v1[.][A-Za-z0-9_-]{16}[.][A-Za-z0-9_-]{22}[.][A-Za-z0-9_-]+$'
$$;

create function atum_private.google_main_agent(p_owner uuid,p_agent uuid) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  perform 1 from atum.principals owner_row
    join atum.matrix_agents m on m.owner=owner_row.id
    join atum.principals agent_row on agent_row.id=m.principal
    join atum.assistants a on a.owner_principal=m.owner and a.principal=m.principal
    where owner_row.id=p_owner and owner_row.kind='human' and owner_row.state='active'
      and m.principal=p_agent and m.app_id is null
      and agent_row.kind='agent' and agent_row.state='active'
      and a.status='active' and a.is_default
    for share of owner_row,m,agent_row,a;
  return found;
end;
$$;

create function atum_private.google_latch(
  p_owner uuid,p_agent uuid,p_source text,p_request uuid) returns atum_private.google_agent_latches
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare row atum_private.google_agent_latches; v_now timestamptz:=clock_timestamp();
begin
  if p_source not in ('token','desktop') or p_request is null
    or not atum_private.google_main_agent(p_owner,p_agent)
  then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  perform pg_advisory_xact_lock(hashtextextended(
    'atum.google-latch:'||p_owner::text||':'||p_agent::text,235));
  insert into atum_private.google_agent_latches(
      agent,owner,source,latched_at,request_id)
    values(p_agent,p_owner,p_source,v_now,p_request)
    on conflict(agent) do nothing;
  select * into row from atum_private.google_agent_latches
    where agent=p_agent and owner=p_owner;
  if not found then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  return row;
end $$;

-- Protected-route authority is derived from server state only. A ready account
-- is eligible before its first read; the one-way latch keeps later turns on the
-- protected route even after disconnect.
create function atum_private.google_route_state(p_owner uuid,p_agent uuid) returns text
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if not atum_private.google_main_agent(p_owner,p_agent) then return 'none'; end if;
  perform 1 from atum_private.google_agent_latches
    where owner=p_owner and agent=p_agent for share;
  if found then return 'latched'; end if;
  perform 1 from atum_private.google_connections
    where owner=p_owner and state='ready' for share;
  if found then return 'eligible'; end if;
  return 'none';
end;
$$;

create function atum_private.google_protect_grant(
  p_invocation uuid,p_owner uuid,p_agent uuid) returns text
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare g atum_private.cloud_model_grants; v_state text;
begin
  select * into g from atum_private.cloud_model_grants
    where invocation=p_invocation for update;
  if not found or g.owner<>p_owner or g.agent<>p_agent
    or g.stopped_at is not null or g.expires_at<=clock_timestamp()
  then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  v_state:=atum_private.google_route_state(p_owner,p_agent);
  if v_state='none' then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  update atum_private.cloud_model_grants set
    aliases='["google-protected"]'::jsonb,
    model_alias='google-protected',model_choice='google-protected',
    model_effort='medium',
    model_policy_digest='ec29ded74774b309aebda8ab979bb2c77a827965d9be34eec92612f8a9af520c',
    model_context_tokens=1032192,model_output_tokens=16384,
    model_max_turn_micro_protons=least(17040015360,ceiling_micro_protons)
    where invocation=p_invocation;
  return v_state;
end $$;

-- Replace only the H-M grant projection seam. Saved H-M choices remain intact;
-- ready/latched Main turns project the frozen cloud-execution/1.8 grant, while
-- every other agent retains 0226 exactly.
create or replace function atum_private.matrix_model_apply_grant(
  p_result jsonb,p_invocation uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare g atum_private.cloud_model_grants; resolved jsonb; model jsonb; changed integer; google_state text;
begin
  if p_result is null or jsonb_typeof(p_result)<>'object' or p_result#>'{grants,model}' is null then
    raise exception 'unavailable';
  end if;
  select * into g from atum_private.cloud_model_grants where invocation=p_invocation for update;
  if not found then raise exception 'unavailable'; end if;
  google_state:=atum_private.google_route_state(g.owner,g.agent);
  if google_state<>'none' then
    perform atum_private.google_protect_grant(p_invocation,g.owner,g.agent);
    model:=((p_result#>'{grants,model}')-'effort'-'policyDigest') || jsonb_build_object(
      'aliases',jsonb_build_array('google-protected'),'alias','google-protected',
      'model','google-protected','googlePolicy','limited_use_v1','latchState',google_state,
      'contextBudget',1032192,'outputBudget',16384,
      'maxTurnMicroProtons',least(17040015360,g.ceiling_micro_protons));
    return jsonb_set(p_result,'{grants,model}',model,false);
  end if;
  perform pg_advisory_xact_lock_shared(hashtextextended('atum.model-choice:'||g.agent::text,0));
  resolved:=atum_private.matrix_model_grant_resolve(g.owner,g.agent);
  if resolved->>'state'<>'active' then
    raise exception 'matrix_denied' using detail=coalesce(resolved->>'reason','provider_unavailable');
  end if;
  update atum_private.cloud_model_grants set
    aliases=jsonb_build_array(resolved->>'alias'),model_alias=resolved->>'alias',model_choice=resolved->>'model',
    model_effort=resolved->>'effort',model_policy_digest=resolved->>'policyDigest',
    model_context_tokens=(resolved->>'contextBudget')::integer,
    model_output_tokens=(resolved->>'outputBudget')::integer,
    model_max_turn_micro_protons=(resolved->>'maxTurnMicroProtons')::bigint
    where invocation=p_invocation;
  get diagnostics changed=row_count;
  if changed<>1 then raise exception 'unavailable'; end if;
  model:=(p_result#>'{grants,model}') || jsonb_build_object(
    'aliases',jsonb_build_array(resolved->>'alias'),'alias',resolved->>'alias','model',resolved->>'model',
    'effort',resolved->>'effort','policyDigest',resolved->>'policyDigest',
    'contextBudget',(resolved->>'contextBudget')::integer,
    'outputBudget',(resolved->>'outputBudget')::integer,
    'maxTurnMicroProtons',(resolved->>'maxTurnMicroProtons')::bigint);
  return jsonb_set(p_result,'{grants,model}',model,false);
end $$;

create or replace function atum.cloud_model_grant_check(
  p_token_digest text,p_controller uuid,p_credential_digest text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare result jsonb; g atum_private.cloud_model_grants; mp atum_private.matrix_model_policy; google_state text;
begin
  result:=atum_private.cloud_model_grant_check_pre_0226(p_token_digest,p_controller,p_credential_digest);
  if result->>'state'<>'active' then return result; end if;
  select * into g from atum_private.cloud_model_grants
    where token_digest=p_token_digest and controller=p_controller for share;
  if g.token_digest is null then return jsonb_build_object('state','revoked'); end if;
  google_state:=atum_private.google_route_state(g.owner,g.agent);
  if g.model_alias='google-protected' then
    if google_state='none' or g.aliases<>'["google-protected"]'::jsonb
      or g.model_choice<>'google-protected' or g.model_effort<>'medium'
      or g.model_policy_digest<>'ec29ded74774b309aebda8ab979bb2c77a827965d9be34eec92612f8a9af520c'
      or g.model_context_tokens<>1032192 or g.model_output_tokens<>16384
      or g.model_max_turn_micro_protons<>least(17040015360,g.ceiling_micro_protons)
    then return jsonb_build_object('state','revoked'); end if;
    return (result-'aliases') || jsonb_build_object(
      'aliases',jsonb_build_array('google-protected'),'alias','google-protected',
      'model','google-protected','googlePolicy','limited_use_v1','latchState',google_state,
      'contextBudget',1032192,'outputBudget',16384,
      'maxTurnMicroProtons',g.model_max_turn_micro_protons);
  end if;
  select * into mp from atum_private.matrix_model_policy where singleton and active for share;
  if mp.singleton is null
      or not atum_private.cloud_digest_equal(g.model_policy_digest,mp.policy_digest)
      or g.aliases<>jsonb_build_array(g.model_alias)
      or not exists(select 1 from atum_private.matrix_model_catalog c
        where c.alias=g.model_choice and c.active and c.context_tokens=g.model_context_tokens
          and c.max_output_tokens=g.model_output_tokens and g.model_max_turn_micro_protons<=c.max_turn_micro_protons
          and c.efforts @> jsonb_build_array(g.model_effort)) then
    return jsonb_build_object('state','revoked');
  end if;
  return (result-'aliases') || jsonb_build_object(
    'aliases',jsonb_build_array(g.model_alias),'alias',g.model_alias,'model',g.model_choice,
    'effort',g.model_effort,'policyDigest',g.model_policy_digest,
    'contextBudget',g.model_context_tokens,'outputBudget',g.model_output_tokens,
    'maxTurnMicroProtons',g.model_max_turn_micro_protons);
end $$;

create function atum.google_connection_begin(p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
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
end $$;

-- Browser state is a random 256-bit capability; this service-only function
-- consumes only its digest. A duplicate while exchange is in flight stays
-- uncertain instead of replaying Google's single-use authorization code.
create function atum.google_connection_callback_take(p_state_hash text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare row atum_private.google_oauth_operations; v_now timestamptz:=clock_timestamp();
begin
  if p_state_hash is null or p_state_hash !~ '^[a-f0-9]{64}$'
  then raise exception 'matrix_invalid'; end if;
  select * into row from atum_private.google_oauth_operations
    where state_hash=p_state_hash for update;
  if not found then raise exception 'matrix_denied' using detail='invalid'; end if;
  if row.state='connected' then return jsonb_build_object(
    'profile','atum.google-connection/1','state','connected','operationId',row.operation);
  end if;
  if row.state='refused' then return jsonb_build_object(
    'profile','atum.google-connection/1','state','refused',
    'operationId',row.operation,'reason',row.reason);
  end if;
  if row.state='exchanging' then raise exception 'matrix_conflict'
    using errcode='PT409',detail='request_conflict'; end if;
  if row.expires_at<=v_now then
    update atum_private.google_oauth_operations
      set state='refused',reason='expired',verifier_ciphertext=null,
        updated_at=v_now where operation=row.operation returning * into row;
    return jsonb_build_object('profile','atum.google-connection/1',
      'state','refused','operationId',row.operation,'reason','expired');
  end if;
  update atum_private.google_oauth_operations
    set state='exchanging',updated_at=v_now where operation=row.operation
    returning * into row;
  return jsonb_build_object('state','exchange','operationId',row.operation,
    'ownerPrincipal',row.owner,'returnTo',row.return_to,
    'verifierCiphertext',row.verifier_ciphertext,'keyVersion',row.key_version);
end $$;

create function atum.google_connection_callback_finish(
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

create function atum.google_connection_status(p_owner uuid) returns jsonb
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

create function atum.google_connection_disconnect_begin(
  p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare c atum_private.google_connections; v_now timestamptz:=clock_timestamp();
  v_operation uuid:=gen_random_uuid();
begin
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or (select array_agg(k order by k) from jsonb_object_keys(p_input) k)
      is distinct from array['expectedRevision','profile','requestId']::text[]
    or p_input->>'profile'<>'atum.google-connection/1'
    or coalesce(p_input->>'requestId','')
      !~ '^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$'
    or jsonb_typeof(p_input->'expectedRevision')<>'number'
    or coalesce(p_input->>'expectedRevision','') !~ '^(0|[1-9][0-9]{0,15})$'
  then raise exception 'matrix_invalid'; end if;
  if not atum_private.cloud_owner_serial(p_owner)
  then raise exception 'matrix_denied'; end if;
  select * into c from atum_private.google_connections
    where owner=p_owner for update;
  if not found or c.state='disconnected' or c.refresh_ciphertext is null
  then raise exception 'matrix_denied' using detail='not_connected'; end if;
  if c.disconnect_request=(p_input->>'requestId')::uuid then
    return jsonb_build_object('operationId',c.disconnect_operation,
      'revision',c.revision,'refreshCiphertext',c.refresh_ciphertext,
      'keyVersion',c.key_version);
  end if;
  if c.revision<>(p_input->>'expectedRevision')::bigint
  then raise exception 'matrix_conflict' using errcode='PT409',detail='stale_revision'; end if;
  update atum_private.google_connections
    set revision=revision+1,state='revoking',reason=null,
      disconnect_operation=v_operation,
      disconnect_request=(p_input->>'requestId')::uuid,updated_at=v_now
    where owner=p_owner returning * into c;
  return jsonb_build_object('operationId',c.disconnect_operation,
    'revision',c.revision,'refreshCiphertext',c.refresh_ciphertext,
    'keyVersion',c.key_version);
end $$;

create function atum.google_connection_disconnect_finish(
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

create function atum.google_agent_latch(
  p_owner uuid,p_agent uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare row atum_private.google_agent_latches;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or (select array_agg(k order by k) from jsonb_object_keys(p_input) k)
      is distinct from array['profile','requestId']::text[]
    or p_input->>'profile'<>'atum.google-connection/1'
    or coalesce(p_input->>'requestId','')
      !~ '^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$'
  then raise exception 'matrix_invalid'; end if;
  if not atum_private.cloud_owner_serial(p_owner)
  then raise exception 'matrix_denied'; end if;
  row:=atum_private.google_latch(
    p_owner,p_agent,'desktop',(p_input->>'requestId')::uuid);
  return jsonb_build_object('profile','atum.google-connection/1',
    'state','latched','latchedAt',floor(extract(epoch from row.latched_at)*1000),
    'modelPolicy','google_protected_only');
end $$;

create function atum.google_owner_token_prepare(
  p_owner uuid,p_agent uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare c atum_private.google_connections; row atum_private.google_agent_latches;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or (select array_agg(k order by k) from jsonb_object_keys(p_input) k)
      is distinct from array['profile','requestId']::text[]
    or p_input->>'profile'<>'atum.google-connection/1'
    or coalesce(p_input->>'requestId','')
      !~ '^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$'
  then raise exception 'matrix_invalid'; end if;
  if not atum_private.cloud_owner_serial(p_owner)
  then raise exception 'matrix_denied'; end if;
  if not atum_private.google_main_agent(p_owner,p_agent)
  then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  select * into c from atum_private.google_connections
    where owner=p_owner and state='ready' for share;
  if not found then raise exception 'matrix_denied' using detail='not_connected'; end if;
  row:=atum_private.google_latch(
    p_owner,p_agent,'token',(p_input->>'requestId')::uuid);
  return jsonb_build_object('ownerPrincipal',p_owner,'agentPrincipal',p_agent,
    'revision',c.revision,'refreshCiphertext',c.refresh_ciphertext,
    'keyVersion',c.key_version,'scopes',to_jsonb(c.scopes),
    'latchedAt',floor(extract(epoch from row.latched_at)*1000));
end $$;

create function atum.google_controller_token_prepare(
  p_controller uuid,p_credential_digest text,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments; x atum.matrix_executors;
  l atum_private.matrix_executor_leases; i atum.matrix_invocations;
  c atum_private.google_connections; row atum_private.google_agent_latches;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or (select array_agg(k order by k) from jsonb_object_keys(p_input) k)
      is distinct from array['executorId','invocationId','leaseToken','operation',
        'profile','requestId']::text[]
    or p_input->>'profile'<>'atum.google-connection/1'
    or p_input->>'operation'<>'mint'
    or coalesce(p_input->>'requestId','')
      !~ '^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$'
    or coalesce(p_input->>'executorId','')
      !~ '^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$'
    or coalesce(p_input->>'leaseToken','')
      !~ '^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$'
    or coalesce(p_input->>'invocationId','')
      !~ '^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$'
  then raise exception 'matrix_invalid'; end if;
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest)
  then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  if not atum_private.cloud_owner_serial((select owner from atum_private.cloud_enrollments
      where executor=(p_input->>'executorId')::uuid and controller=p_controller))
  then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  select * into e from atum_private.cloud_enrollments
    where executor=(p_input->>'executorId')::uuid and controller=p_controller for share;
  select * into x from atum.matrix_executors
    where id=e.executor and owner=e.owner for share;
  select * into l from atum_private.matrix_executor_leases
    where agent=e.agent and executor=e.executor
      and token=(p_input->>'leaseToken')::uuid
      and expires_at>clock_timestamp() for share;
  select * into i from atum.matrix_invocations
    where fence=(p_input->>'invocationId')::uuid and owner=e.owner
      and agent=e.agent and executor=e.executor and state='dispatched'
      and lease_token=(p_input->>'leaseToken')::uuid for share;
  if e.id is null or e.kind<>'cloud' or e.state<>'active' or e.trust<>'trusted'
    or x.id is null or x.state<>'active' or x.expires_at<=clock_timestamp()
    or l.agent is null or i.fence is null
    or not atum_private.google_main_agent(e.owner,e.agent)
  then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  select * into c from atum_private.google_connections
    where owner=e.owner and state='ready' for share;
  if not found then raise exception 'matrix_denied' using detail='not_connected'; end if;
  row:=atum_private.google_latch(
    e.owner,e.agent,'token',(p_input->>'requestId')::uuid);
  perform atum_private.google_protect_grant(i.fence,e.owner,e.agent);
  return jsonb_build_object('ownerPrincipal',e.owner,'agentPrincipal',e.agent,
    'revision',c.revision,'refreshCiphertext',c.refresh_ciphertext,
    'keyVersion',c.key_version,'scopes',to_jsonb(c.scopes),
    'latchedAt',floor(extract(epoch from row.latched_at)*1000));
end $$;

-- Permanent refresh failures close the connection into attention without
-- deleting the ciphertext. Transient network/5xx failures never call this.
create function atum.google_owner_token_confirm(
  p_owner uuid,p_agent uuid,p_revision bigint) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if p_revision is null or p_revision<1
    or not atum_private.cloud_owner_serial(p_owner)
  then raise exception 'matrix_invalid'; end if;
  if not atum_private.google_main_agent(p_owner,p_agent) then return false; end if;
  perform 1 from atum_private.google_connections
    where owner=p_owner and revision=p_revision and state='ready' for share;
  return found;
end $$;

create function atum.google_controller_token_confirm(
  p_controller uuid,p_credential_digest text,p_input jsonb,p_revision bigint) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments; x atum.matrix_executors;
  l atum_private.matrix_executor_leases; i atum.matrix_invocations;
  c atum_private.google_connections; g atum_private.cloud_model_grants;
begin
  if p_revision is null or p_revision<1 or p_input is null
    or jsonb_typeof(p_input)<>'object'
    or (select array_agg(k order by k) from jsonb_object_keys(p_input) k)
      is distinct from array['executorId','invocationId','leaseToken','operation',
        'profile','requestId']::text[]
    or p_input->>'profile'<>'atum.google-connection/1'
    or p_input->>'operation'<>'mint'
    or coalesce(p_input->>'requestId','')
      !~ '^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$'
    or coalesce(p_input->>'executorId','')
      !~ '^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$'
    or coalesce(p_input->>'leaseToken','')
      !~ '^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$'
    or coalesce(p_input->>'invocationId','')
      !~ '^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$'
  then raise exception 'matrix_invalid'; end if;
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest)
  then return false; end if;
  if not atum_private.cloud_owner_serial((select owner from atum_private.cloud_enrollments
      where executor=(p_input->>'executorId')::uuid and controller=p_controller))
  then return false; end if;
  select * into e from atum_private.cloud_enrollments
    where executor=(p_input->>'executorId')::uuid and controller=p_controller for share;
  select * into x from atum.matrix_executors
    where id=e.executor and owner=e.owner for share;
  select * into l from atum_private.matrix_executor_leases
    where agent=e.agent and executor=e.executor
      and token=(p_input->>'leaseToken')::uuid
      and expires_at>clock_timestamp() for share;
  select * into i from atum.matrix_invocations
    where fence=(p_input->>'invocationId')::uuid and owner=e.owner
      and agent=e.agent and executor=e.executor and state='dispatched'
      and lease_token=(p_input->>'leaseToken')::uuid for share;
  select * into c from atum_private.google_connections
    where owner=e.owner and revision=p_revision and state='ready' for share;
  select * into g from atum_private.cloud_model_grants
    where invocation=i.fence and owner=e.owner and agent=e.agent
      and model_alias='google-protected' and aliases='["google-protected"]'::jsonb
      and stopped_at is null and expires_at>clock_timestamp() for share;
  return e.id is not null and e.kind='cloud' and e.state='active' and e.trust='trusted'
    and x.id is not null and x.state='active' and x.expires_at>clock_timestamp()
    and l.agent is not null and i.fence is not null and c.owner is not null
    and g.invocation is not null and atum_private.google_main_agent(e.owner,e.agent)
    and atum_private.google_route_state(e.owner,e.agent)='latched';
end $$;

create function atum.google_connection_token_failed(
  p_owner uuid,p_revision bigint) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if p_revision is null or p_revision<1
    or not atum_private.cloud_owner_serial(p_owner)
  then raise exception 'matrix_invalid'; end if;
  update atum_private.google_connections
    set state='attention',reason='provider_unavailable',
      updated_at=clock_timestamp()
    where owner=p_owner and revision=p_revision and state='ready';
  return found;
end $$;

revoke all on function atum_private.google_scopes_valid(text[]),
  atum_private.google_ciphertext_valid(text),
  atum_private.google_main_agent(uuid,uuid),
  atum_private.google_latch(uuid,uuid,text,uuid),
  atum_private.google_route_state(uuid,uuid),
  atum_private.google_protect_grant(uuid,uuid,uuid),
  atum_private.matrix_model_apply_grant(jsonb,uuid)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function atum.google_connection_begin(uuid,jsonb),
  atum.google_connection_callback_take(text),
  atum.google_connection_callback_finish(uuid,jsonb),
  atum.google_connection_status(uuid),
  atum.google_connection_disconnect_begin(uuid,jsonb),
  atum.google_connection_disconnect_finish(uuid,uuid,text),
  atum.google_agent_latch(uuid,uuid,jsonb),
  atum.google_owner_token_prepare(uuid,uuid,jsonb),
  atum.google_controller_token_prepare(uuid,text,jsonb),
  atum.google_owner_token_confirm(uuid,uuid,bigint),
  atum.google_controller_token_confirm(uuid,text,jsonb,bigint),
  atum.google_connection_token_failed(uuid,bigint)
  from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.google_connection_begin(uuid,jsonb),
  atum.google_connection_callback_take(text),
  atum.google_connection_callback_finish(uuid,jsonb),
  atum.google_connection_status(uuid),
  atum.google_connection_disconnect_begin(uuid,jsonb),
  atum.google_connection_disconnect_finish(uuid,uuid,text),
  atum.google_agent_latch(uuid,uuid,jsonb),
  atum.google_owner_token_prepare(uuid,uuid,jsonb),
  atum.google_controller_token_prepare(uuid,text,jsonb),
  atum.google_owner_token_confirm(uuid,uuid,bigint),
  atum.google_controller_token_confirm(uuid,text,jsonb,bigint),
  atum.google_connection_token_failed(uuid,bigint)
  to service_role;
revoke all on function atum.cloud_model_grant_check(text,uuid,text)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.cloud_model_grant_check(text,uuid,text)
  to ledger_service;

commit;
