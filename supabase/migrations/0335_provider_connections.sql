-- 0335: account-wide subscription provider connections (R1): OpenCode Go.
--
-- Owner decision 2026-10-27: a subscription connected once is available to every agent on the
-- account. The OpenCode Go API key is held by the platform (Shell-sealed ciphertext at rest; the
-- plaintext exists only in Shell memory for one provider call), never in the renderer, a sandbox,
-- a log, an error or the controller. A cloud agent's chosen subscription model is stored as a
-- source-aware model choice; the controller receives a turn-scoped opaque grant token and never
-- the key. The managed Proton gateway refuses a subscription grant, so no Atum billing is possible
-- and there is no silent fallback when the connection is revoked or unavailable.
--
-- Contract: spec/provider-connections/v1; additive spec/model-choice/v1.4 and
-- spec/cloud-execution/v1.13. Rollback: supabase/rollbacks/0335_provider_connections.down.sql.
begin;

do $$ begin
  if to_regclass('atum_private.matrix_model_destination_state') is null then
    raise exception '0335 refused: 0249 (model destination) must be applied first';
  end if;
  if to_regclass('atum_private.google_connections') is null then
    raise exception '0335 refused: 0241 (Google custody) must be applied first';
  end if;
  if to_regclass('atum_private.cloud_model_grants') is null then
    raise exception '0335 refused: 0159 (cloud execution) must be applied first';
  end if;
  if md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum_private.matrix_model_apply_grant(jsonb,uuid)')))
      is distinct from 'f8ce3b2348594dc194a168fbca2e3e7b'
    or md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum.cloud_model_grant_check(text,uuid,text)')))
      is distinct from 'b45f78655320e8c6fdd32560087e78e8'
    or md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum_private.matrix_model_destination_snapshot(uuid,uuid)')))
      is distinct from 'cf13d374cdf136feea4dc72a820b9343'
    or md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum.matrix_model_destination_write(uuid,uuid,jsonb)')))
      is distinct from 'f493953c16090f60227e575c880d0c51'
    or md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum_private.matrix_model_grant_resolve(uuid,uuid)')))
      is distinct from '4be06e91db8ad9211c0bb13039cea4e4'
  then raise exception '0335 refused: predecessor bodies changed'; end if;
end $$;

-- The server-owned catalogue a picker may offer. Only OpenAI-compatible chat-completion models
-- are listed in R1; OpenCode Go serves MiniMax and Qwen over Anthropic Messages, which this edge
-- does not implement. A later version adds them together with that transport.
create table atum_private.provider_connection_models (
  provider text not null check (provider in ('opencode_go')),
  model text not null check (model ~ '^[A-Za-z0-9][A-Za-z0-9._/-]{0,199}$'),
  display_name text not null check (length(display_name) between 1 and 120),
  efforts jsonb not null check (jsonb_typeof(efforts)='array'
    and jsonb_array_length(efforts) between 0 and 3
    and efforts <@ '["low","medium","high"]'::jsonb),
  default_effort text not null check (default_effort in ('low','medium','high')),
  context_tokens integer not null check (context_tokens between 1 and 2000000),
  output_tokens integer not null check (output_tokens between 1 and 2000000),
  active boolean not null default true,
  sort_order smallint not null check (sort_order between 0 and 32767),
  primary key (provider,model)
);

insert into atum_private.provider_connection_models(
  provider,model,display_name,efforts,default_effort,context_tokens,output_tokens,sort_order)
values
  ('opencode_go','glm-5.2','GLM-5.2','["low","medium","high"]','medium',131072,16384,10),
  ('opencode_go','glm-5.1','GLM-5.1','[]','medium',131072,16384,20),
  ('opencode_go','glm-5','GLM-5','[]','medium',131072,16384,30),
  ('opencode_go','kimi-k3','Kimi K3','[]','medium',131072,16384,40),
  ('opencode_go','kimi-k2.7-code','Kimi K2.7 Code','["low","medium","high"]','medium',131072,16384,50),
  ('opencode_go','kimi-k2.6','Kimi K2.6','["low","medium","high"]','medium',131072,16384,60),
  ('opencode_go','kimi-k2.5','Kimi K2.5','["low","medium","high"]','medium',131072,16384,70),
  ('opencode_go','mimo-v2.5-pro','MiMo v2.5 Pro','[]','medium',131072,16384,80),
  ('opencode_go','mimo-v2.5','MiMo v2.5','[]','medium',131072,16384,90),
  ('opencode_go','mimo-v2-pro','MiMo v2 Pro','[]','medium',131072,16384,100),
  ('opencode_go','mimo-v2-omni','MiMo v2 Omni','[]','medium',131072,16384,110),
  ('opencode_go','deepseek-v4-pro','DeepSeek V4 Pro','["low","medium","high"]','medium',131072,16384,120),
  ('opencode_go','deepseek-v4-flash','DeepSeek V4 Flash','["low","medium","high"]','medium',131072,16384,130);

create function atum_private.provider_connection_catalog_digest(p_provider text) returns text
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select encode(extensions.digest(convert_to(coalesce(string_agg(
    model||':'||context_tokens::text||':'||output_tokens::text,',' order by model),''),'utf8'),'sha256'),'hex')
  from atum_private.provider_connection_models
  where provider=p_provider and active
$$;

create table atum_private.provider_connections (
  owner uuid not null references atum.principals(id) on delete restrict,
  provider text not null check (provider in ('opencode_go')),
  revision bigint not null check (revision between 1 and 9007199254740991),
  state text not null check (state in ('connected','revoked')),
  secret_ciphertext text,
  key_version integer check (key_version between 1 and 2147483647),
  connected_at timestamptz,
  revoked_at timestamptz,
  updated_at timestamptz not null default clock_timestamp(),
  primary key (owner,provider),
  check ((state='connected')=(secret_ciphertext is not null)),
  check ((state='connected')=(key_version is not null)),
  check ((state='connected')=(connected_at is not null)),
  check ((state='revoked')=(revoked_at is not null)),
  check (secret_ciphertext is null or
    length(secret_ciphertext) between 59 and 16384 and secret_ciphertext
      ~ '^v1[.][A-Za-z0-9_-]{16}[.][A-Za-z0-9_-]{22}[.][A-Za-z0-9_-]+$')
);

create table atum_private.provider_connection_requests (
  owner uuid not null references atum.principals(id) on delete restrict,
  request_id uuid not null,
  request_hash text not null check (request_hash ~ '^[a-f0-9]{64}$'),
  result jsonb not null check (jsonb_typeof(result)='object'),
  created_at timestamptz not null default clock_timestamp(),
  primary key (owner,request_id)
);
create index provider_connection_requests_retention
  on atum_private.provider_connection_requests(created_at);

-- The sandbox presents only the opaque turn token, never a controller credential, so the edge
-- cannot bind a call to a controller the way cloud_model_grant_check does. Instead the grant's
-- token is counted: one turn can spend no more subscription calls than its model iterations. The
-- token is already bound to one owner/agent/invocation/model by the grant, and the row dies with
-- the grant. The retention job below removes stale counters.
create table atum_private.provider_connection_edge_calls (
  token_digest text primary key
    references atum_private.cloud_model_grants(token_digest) on delete cascade,
  owner uuid not null references atum.principals(id) on delete cascade,
  calls integer not null check (calls between 1 and 1000000),
  first_at timestamptz not null default clock_timestamp(),
  last_at timestamptz not null default clock_timestamp()
);
create index provider_connection_edge_calls_retention
  on atum_private.provider_connection_edge_calls(last_at);

-- An audit trail without secrets: what happened, to which provider/model, at which revision and
-- why a call was refused. No ciphertext, key, credential or upstream body is ever a column here.
create table atum_private.provider_connection_audit (
  id bigint generated always as identity primary key,
  owner uuid not null references atum.principals(id) on delete cascade,
  provider text not null check (provider in ('opencode_go')),
  action text not null check (action in ('connect','revoke','erase','edge_refused')),
  request_id uuid,
  model text check (model is null or model ~ '^[A-Za-z0-9][A-Za-z0-9._/-]{0,199}$'),
  revision bigint check (revision is null or revision between 0 and 9007199254740991),
  reason text check (reason is null or reason in
    ('connection_revoked','grant_revoked','grant_expired','grant_exhausted','not_connected',
     'not_subscription')),
  created_at timestamptz not null default clock_timestamp()
);
create index provider_connection_audit_owner_created
  on atum_private.provider_connection_audit(owner,created_at desc);

-- Cloud agents select a subscription source here. The existing matrix_model_choices row stays the
-- Atum preference (and is cleared back to it explicitly by an Atum cloud write), so a subscription
-- failure never silently falls back to Atum billing.
create table atum_private.matrix_subscription_model_choices (
  owner uuid not null references atum.principals(id) on delete restrict,
  agent uuid not null references atum.principals(id) on delete restrict,
  provider text not null check (provider in ('opencode_go')),
  model text not null check (model ~ '^[A-Za-z0-9][A-Za-z0-9._/-]{0,199}$'),
  effort text not null check (effort in ('low','medium','high')),
  connection_revision bigint not null check (connection_revision between 1 and 9007199254740991),
  updated_at timestamptz not null default clock_timestamp(),
  primary key (owner,agent),
  foreign key (provider,model) references atum_private.provider_connection_models(provider,model)
    on update cascade on delete restrict
);
create index matrix_subscription_model_choices_agent_idx
  on atum_private.matrix_subscription_model_choices(agent);

alter table atum_private.provider_connection_models enable row level security;
alter table atum_private.provider_connections enable row level security;
alter table atum_private.provider_connection_requests enable row level security;
alter table atum_private.provider_connection_edge_calls enable row level security;
alter table atum_private.provider_connection_audit enable row level security;
alter table atum_private.matrix_subscription_model_choices enable row level security;
revoke all on atum_private.provider_connection_models,atum_private.provider_connections,
  atum_private.provider_connection_requests,atum_private.provider_connection_edge_calls,
  atum_private.provider_connection_audit,atum_private.matrix_subscription_model_choices
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

alter table atum_private.cloud_model_grants
  add column model_source text not null default 'atum' check (model_source in ('atum','opencode_go')),
  add column subscription_model text check (subscription_model is null
    or subscription_model ~ '^[A-Za-z0-9][A-Za-z0-9._/-]{0,199}$'),
  add column subscription_connection_revision bigint
    check (subscription_connection_revision is null or subscription_connection_revision between 1 and 9007199254740991),
  add constraint cloud_model_grants_subscription_shape check (
    (model_source='opencode_go')=(subscription_model is not null
      and subscription_connection_revision is not null));
-- A subscription grant stores the sentinel 0: it spends the owner's own plan and has no Proton
-- ceiling. 0226's lower bound of 1 is widened only for that source, and the equality below keeps
-- the sentinel honest, so a managed grant can never be stored as free.
alter table atum_private.cloud_model_grants
  drop constraint cloud_model_grants_model_max_turn_micro_protons_check,
  add constraint cloud_model_grants_model_max_turn_micro_protons_check
    check (model_max_turn_micro_protons between 0 and 9007199254740991),
  add constraint cloud_model_grants_subscription_zero_protons
    check ((model_source='opencode_go')=(model_max_turn_micro_protons=0));

create function atum_private.provider_connection_owner(p_owner uuid) returns void
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  perform 1 from atum.principals p where p.id=p_owner and p.kind='human' and p.state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
end $$;

create function atum_private.provider_connection_status_json(p_owner uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare c atum_private.provider_connections; models jsonb; v_revision bigint;
begin
  select * into c from atum_private.provider_connections
    where owner=p_owner and provider='opencode_go';
  select coalesce(jsonb_agg(jsonb_build_object(
      'id',m.model,'displayName',m.display_name,'efforts',m.efforts,
      'defaultEffort',m.default_effort,'contextBudget',m.context_tokens,
      'outputBudget',m.output_tokens) order by m.sort_order,m.model),'[]'::jsonb)
    into models
    from atum_private.provider_connection_models m
    where m.provider='opencode_go' and m.active;
  v_revision:=coalesce(c.revision,0);
  return jsonb_build_object(
    'profile','atum.provider-connections/1',
    'revision',v_revision,
    'connections',jsonb_build_array(jsonb_build_object(
      'provider','opencode_go',
      'state',case when c.state='connected' then 'connected' else 'disconnected' end,
      'revision',v_revision,
      'models',models,
      'modelPolicy',case when c.state='connected' then 'subscription' else 'none' end)
      || case when c.state='connected' then jsonb_build_object(
        'connectedAt',floor(extract(epoch from c.connected_at)*1000)::bigint,
        'keyVersion',c.key_version) else '{}'::jsonb end));
end $$;

create function atum.provider_connection_status(p_owner uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  return atum_private.provider_connection_status_json(p_owner);
end $$;

create function atum.provider_connection_connect(p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare prior atum_private.provider_connection_requests; current_revision bigint;
  v_request uuid; v_hash text; v_now timestamptz:=clock_timestamp(); result jsonb;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or (select array_agg(k order by k) from jsonb_object_keys(p_input) k)
      is distinct from array['keyVersion','profile','provider','requestId','secretCiphertext']::text[]
    or p_input->>'profile'<>'atum.provider-connections/1'
    or p_input->>'provider'<>'opencode_go'
    or coalesce(p_input->>'requestId','') !~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
    or coalesce(p_input->>'secretCiphertext','') !~ '^v1[.][A-Za-z0-9_-]{16}[.][A-Za-z0-9_-]{22}[.][A-Za-z0-9_-]+$'
    or length(p_input->>'secretCiphertext')>16384
    or jsonb_typeof(p_input->'keyVersion')<>'number'
    or coalesce(p_input->>'keyVersion','') !~ '^[1-9][0-9]{0,8}$'
  then raise exception 'matrix_invalid'; end if;
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  v_request:=(p_input->>'requestId')::uuid;
  v_hash:=encode(extensions.digest(convert_to(p_input::text,'utf8'),'sha256'),'hex');
  perform pg_advisory_xact_lock(hashtextextended('atum.provider-connections:'||p_owner::text,335));
  select * into prior from atum_private.provider_connection_requests
    where owner=p_owner and request_id=v_request;
  if found then
    if atum_private.cloud_digest_equal(prior.request_hash,v_hash) then return prior.result; end if;
    raise exception 'request_conflict' using errcode='PT409';
  end if;
  select revision into current_revision from atum_private.provider_connections
    where owner=p_owner and provider='opencode_go' for update;
  insert into atum_private.provider_connections(
      owner,provider,revision,state,secret_ciphertext,key_version,connected_at,revoked_at)
    values(p_owner,'opencode_go',coalesce(current_revision,0)+1,'connected',
      p_input->>'secretCiphertext',(p_input->>'keyVersion')::integer,v_now,null)
    on conflict(owner,provider) do update set
      revision=atum_private.provider_connections.revision+1,state='connected',
      secret_ciphertext=excluded.secret_ciphertext,key_version=excluded.key_version,
      connected_at=excluded.connected_at,revoked_at=null,updated_at=v_now;
  insert into atum_private.provider_connection_audit(owner,provider,action,request_id,revision)
    select p_owner,'opencode_go','connect',v_request,revision from atum_private.provider_connections
    where owner=p_owner and provider='opencode_go';
  result:=atum_private.provider_connection_status_json(p_owner);
  insert into atum_private.provider_connection_requests(owner,request_id,request_hash,result)
    values(p_owner,v_request,v_hash,result);
  return result;
end $$;

create function atum.provider_connection_revoke(p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare prior atum_private.provider_connection_requests; c atum_private.provider_connections;
  v_request uuid; v_hash text; v_expected bigint; result jsonb;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or (select array_agg(k order by k) from jsonb_object_keys(p_input) k)
      is distinct from array['expectedRevision','profile','provider','requestId']::text[]
    or p_input->>'profile'<>'atum.provider-connections/1'
    or p_input->>'provider'<>'opencode_go'
    or coalesce(p_input->>'requestId','') !~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
    or jsonb_typeof(p_input->'expectedRevision')<>'number'
    or coalesce(p_input->>'expectedRevision','') !~ '^(0|[1-9][0-9]{0,15})$'
    or (p_input->>'expectedRevision')::numeric>9007199254740991
  then raise exception 'matrix_invalid'; end if;
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  v_request:=(p_input->>'requestId')::uuid;
  v_expected:=(p_input->>'expectedRevision')::bigint;
  v_hash:=encode(extensions.digest(convert_to(p_input::text,'utf8'),'sha256'),'hex');
  perform pg_advisory_xact_lock(hashtextextended('atum.provider-connections:'||p_owner::text,335));
  select * into prior from atum_private.provider_connection_requests
    where owner=p_owner and request_id=v_request;
  if found then
    if atum_private.cloud_digest_equal(prior.request_hash,v_hash) then return prior.result; end if;
    raise exception 'request_conflict' using errcode='PT409';
  end if;
  select * into c from atum_private.provider_connections
    where owner=p_owner and provider='opencode_go' for update;
  if not found or c.state<>'connected' then raise exception 'not_connected'; end if;
  if c.revision<>v_expected then
    return jsonb_build_object('_providerConnectionError',
      jsonb_build_object('reason','revision_conflict','revision',c.revision));
  end if;
  update atum_private.provider_connections set revision=revision+1,state='revoked',
    secret_ciphertext=null,key_version=null,connected_at=null,revoked_at=clock_timestamp(),
    updated_at=clock_timestamp()
    where owner=p_owner and provider='opencode_go';
  insert into atum_private.provider_connection_audit(owner,provider,action,request_id,revision)
    values(p_owner,'opencode_go','revoke',v_request,c.revision+1);
  result:=atum_private.provider_connection_status_json(p_owner);
  insert into atum_private.provider_connection_requests(owner,request_id,request_hash,result)
    values(p_owner,v_request,v_hash,result);
  return result;
end $$;

-- The only function that returns stored credential material. It returns the Shell-sealed
-- ciphertext, never plaintext, and only service_role may execute it. The Shell opens it in memory
-- for exactly one provider call.
create function atum.provider_connection_resolve(p_owner uuid,p_provider text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare c atum_private.provider_connections;
begin
  if p_provider<>'opencode_go' then raise exception 'matrix_invalid'; end if;
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  select * into c from atum_private.provider_connections
    where owner=p_owner and provider=p_provider for share;
  if not found or c.state<>'connected' then
    insert into atum_private.provider_connection_audit(owner,provider,action,revision,reason)
      values(p_owner,p_provider,'edge_refused',coalesce(c.revision,0),'connection_revoked');
    return jsonb_build_object('state','revoked','reason','not_connected','revision',coalesce(c.revision,0));
  end if;
  return jsonb_build_object('state','connected','revision',c.revision,
    'secretCiphertext',c.secret_ciphertext,'keyVersion',c.key_version);
end $$;

-- A live subscription grant token resolves only to the bound owner/agent/invocation/model. The
-- managed Proton gateway refuses this grant; this is the one edge that may spend the subscription.
create function atum.provider_connection_edge_authorize(p_token_digest text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare g atum_private.cloud_model_grants; c atum_private.provider_connections; m atum_private.provider_connection_models;
  v_calls integer;
  -- The one knob: the default agent turn's maximum tool-calling iterations (90). A turn cannot
  -- need more subscription calls than it has iterations; change this when that default changes.
  c_max_calls constant integer:=90;
begin
  if p_token_digest !~ '^[a-f0-9]{64}$' then raise exception 'matrix_invalid'; end if;
  select * into g from atum_private.cloud_model_grants where token_digest=p_token_digest;
  if not found or g.model_source<>'opencode_go' then
    return jsonb_build_object('state','revoked','reason','not_subscription');
  end if;
  if g.stopped_at is not null or g.expires_at<=clock_timestamp() then
    insert into atum_private.provider_connection_audit(owner,provider,action,revision,reason)
      values(g.owner,'opencode_go','edge_refused',g.subscription_connection_revision,
        case when g.stopped_at is not null then 'grant_revoked' else 'grant_expired' end);
    return jsonb_build_object('state','revoked','reason',case when g.stopped_at is not null
      then 'grant_revoked' else 'grant_expired' end);
  end if;
  select * into c from atum_private.provider_connections
    where owner=g.owner and provider='opencode_go' and state='connected'
      and revision=g.subscription_connection_revision for share;
  if not found then
    insert into atum_private.provider_connection_audit(owner,provider,action,revision,reason)
      values(g.owner,'opencode_go','edge_refused',g.subscription_connection_revision,'connection_revoked');
    return jsonb_build_object('state','revoked','reason','connection_revoked');
  end if;
  select * into m from atum_private.provider_connection_models
    where provider='opencode_go' and model=g.subscription_model and active;
  if not found then
    insert into atum_private.provider_connection_audit(owner,provider,action,revision,reason)
      values(g.owner,'opencode_go','edge_refused',g.subscription_connection_revision,'connection_revoked');
    return jsonb_build_object('state','revoked','reason','connection_revoked');
  end if;
  -- The authority minted at dispatch is rechecked here: a suspended owner, retired agent,
  -- revoked enrollment or inactive executor refuses the subscription exactly as it refuses Atum.
  perform 1 from atum.principals p where p.id=g.owner and p.kind='human' and p.state='active';
  if not found then
    insert into atum_private.provider_connection_audit(owner,provider,action,revision,reason)
      values(g.owner,'opencode_go','edge_refused',g.subscription_connection_revision,'grant_revoked');
    return jsonb_build_object('state','revoked','reason','grant_revoked');
  end if;
  perform 1 from atum.principals p join atum.assistants a on a.principal=p.id
    where p.id=g.agent and p.kind='agent' and p.state='active'
      and a.owner_principal=g.owner and a.status='active';
  if not found then
    insert into atum_private.provider_connection_audit(owner,provider,action,revision,reason)
      values(g.owner,'opencode_go','edge_refused',g.subscription_connection_revision,'grant_revoked');
    return jsonb_build_object('state','revoked','reason','grant_revoked');
  end if;
  perform 1 from atum_private.cloud_enrollments e
    where e.id=g.enrollment and e.state='active' and e.trust='trusted';
  if not found then
    insert into atum_private.provider_connection_audit(owner,provider,action,revision,reason)
      values(g.owner,'opencode_go','edge_refused',g.subscription_connection_revision,'grant_revoked');
    return jsonb_build_object('state','revoked','reason','grant_revoked');
  end if;
  perform 1 from atum.matrix_executors x where x.id=g.executor and x.state='active';
  if not found then
    insert into atum_private.provider_connection_audit(owner,provider,action,revision,reason)
      values(g.owner,'opencode_go','edge_refused',g.subscription_connection_revision,'grant_revoked');
    return jsonb_build_object('state','revoked','reason','grant_revoked');
  end if;
  -- The counter is the replay bound the sandbox can enforce without a controller credential.
  -- DO UPDATE ... WHERE false returns no row once the cap is reached; the refusal is audited.
  insert into atum_private.provider_connection_edge_calls(token_digest,owner,calls)
    values(p_token_digest,g.owner,1)
    on conflict(token_digest) do update
      set calls=atum_private.provider_connection_edge_calls.calls+1,last_at=clock_timestamp()
      where atum_private.provider_connection_edge_calls.calls<c_max_calls
    returning calls into v_calls;
  if v_calls is null then
    insert into atum_private.provider_connection_audit(owner,provider,action,revision,reason)
      values(g.owner,'opencode_go','edge_refused',g.subscription_connection_revision,'grant_exhausted');
    return jsonb_build_object('state','revoked','reason','grant_exhausted');
  end if;
  return jsonb_build_object('state','active','owner',g.owner,'agent',g.agent,
    'invocation',g.invocation,'provider','opencode_go','model',g.subscription_model,
    'effort',g.model_effort,'connectionRevision',g.subscription_connection_revision,
    'contextBudget',m.context_tokens,'outputBudget',m.output_tokens);
end $$;

create function atum.provider_connection_erase(p_owner uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare removed integer;
begin
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  delete from atum_private.matrix_subscription_model_choices where owner=p_owner;
  delete from atum_private.provider_connection_requests where owner=p_owner;
  delete from atum_private.provider_connection_edge_calls where owner=p_owner;
  delete from atum_private.provider_connections where owner=p_owner;
  get diagnostics removed=row_count;
  insert into atum_private.provider_connection_audit(owner,provider,action)
    values(p_owner,'opencode_go','erase');
  return jsonb_build_object('erased',removed>0);
end $$;

-- Replay rows and exhausted/abandoned turn-token counters are not needed forever. The existing
-- hourly retention job (0236) gains two bounded deletes: connect/revoke replay rows after 30 days
-- and edge counters after 7 days (a token dies with its turn grant; an edge call is cut at 120 s).
-- Sizing: one replay row per connect/revoke request, one counter per turn token; both are tiny and
-- the batch ceiling of 10,000 keeps a run short whatever the backlog.
create or replace function atum_private.cloud_health_retention(p_batch integer default 10000) returns integer
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_terms integer; v_denials integer; v_replays integer; v_edges integer;
begin
  if p_batch is null or p_batch not between 1 and 20000 then
    raise exception 'invalid_request' using errcode = '22023';
  end if;
  with old_terms as (
    select o.id from atum_private.matrix_lease_term_log o
      where o.started_at < clock_timestamp() - interval '14 days'
      order by o.started_at limit p_batch for update skip locked)
  delete from atum_private.matrix_lease_term_log t using old_terms where t.id = old_terms.id;
  get diagnostics v_terms = row_count;
  with old_hours as (
    select d.agent, d.reason, d.hour from atum_private.cloud_admission_denial_log d
      where d.hour < clock_timestamp() - interval '30 days'
      order by d.hour limit p_batch for update skip locked)
  delete from atum_private.cloud_admission_denial_log t using old_hours h
    where t.agent = h.agent and t.reason = h.reason and t.hour = h.hour;
  get diagnostics v_denials = row_count;
  with old_replays as (
    select r.owner, r.request_id from atum_private.provider_connection_requests r
      where r.created_at < clock_timestamp() - interval '30 days'
      order by r.created_at limit p_batch for update skip locked)
  delete from atum_private.provider_connection_requests t using old_replays o
    where t.owner = o.owner and t.request_id = o.request_id;
  get diagnostics v_replays = row_count;
  with old_edges as (
    select e.token_digest from atum_private.provider_connection_edge_calls e
      where e.last_at < clock_timestamp() - interval '7 days'
      order by e.last_at limit p_batch for update skip locked)
  delete from atum_private.provider_connection_edge_calls t using old_edges o
    where t.token_digest = o.token_digest;
  get diagnostics v_edges = row_count;
  return v_terms + v_denials + v_replays + v_edges;
end $$;

-- The destination revision advances on a subscription choice exactly as it does on an Atum one, so
-- a client holding a stale snapshot is fenced either way. Writing an Atum cloud choice clears the
-- subscription choice: switching billing source is explicit, never silent.
create function atum_private.matrix_subscription_choice_bump() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_owner uuid; v_agent uuid;
begin
  if tg_op='DELETE' then v_owner:=old.owner; v_agent:=old.agent;
  else v_owner:=new.owner; v_agent:=new.agent; end if;
  insert into atum_private.matrix_model_destination_state(owner,agent,revision)
    values(v_owner,v_agent,1)
    on conflict(owner,agent) do update
      set revision=atum_private.matrix_model_destination_state.revision+1,updated_at=clock_timestamp();
  return null;
end $$;
create trigger matrix_subscription_choice_bump after insert or update or delete
  on atum_private.matrix_subscription_model_choices
  for each row execute function atum_private.matrix_subscription_choice_bump();

create function atum_private.matrix_subscription_choice_clear() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  delete from atum_private.matrix_subscription_model_choices
    where owner=new.owner and agent=new.agent;
  return new;
end $$;
create trigger matrix_subscription_choice_clear after insert or update
  on atum_private.matrix_model_choices
  for each row execute function atum_private.matrix_subscription_choice_clear();

create or replace function atum_private.matrix_model_grant_resolve(p_owner uuid,p_agent uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare snapshot jsonb; s atum_private.matrix_subscription_model_choices;
  c atum_private.provider_connections; m atum_private.provider_connection_models; digest text;
begin
  select * into s from atum_private.matrix_subscription_model_choices
    where owner=p_owner and agent=p_agent for share;
  if found then
    digest:=atum_private.provider_connection_catalog_digest(s.provider);
    select * into c from atum_private.provider_connections
      where owner=p_owner and provider=s.provider for share;
    select * into m from atum_private.provider_connection_models
      where provider=s.provider and model=s.model and active;
    if c.state is distinct from 'connected' or c.revision<>s.connection_revision or m.model is null then
      return jsonb_build_object('profile','atum.model-grant/1','state','unavailable',
        'reason','provider_unavailable','source',s.provider,'policyDigest',digest);
    end if;
    return jsonb_build_object('profile','atum.model-grant/1','state','active',
      'source',s.provider,'connectionId',s.provider,'alias',s.model,'model',s.model,
      'effort',s.effort,'policyDigest',digest,'contextBudget',m.context_tokens,
      'outputBudget',m.output_tokens,'maxTurnMicroProtons',0,
      'connectionRevision',c.revision);
  end if;
  snapshot:=atum_private.matrix_model_choice_snapshot(p_owner,p_agent);
  return snapshot->'grant';
end $$;

create or replace function atum_private.matrix_model_apply_grant(p_result jsonb,p_invocation uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare g atum_private.cloud_model_grants; resolved jsonb; model jsonb; changed integer; google_state text;
begin
  if p_result is null or jsonb_typeof(p_result)<>'object' or p_result#>'{grants,model}' is null then
    raise exception 'unavailable';
  end if;
  select * into g from atum_private.cloud_model_grants where invocation=p_invocation for update;
  if not found then raise exception 'unavailable'; end if;
  perform pg_advisory_xact_lock_shared(hashtextextended('atum.model-choice:'||g.agent::text,0));
  resolved:=atum_private.matrix_model_grant_resolve(g.owner,g.agent);
  if resolved->>'state'<>'active' then
    raise exception 'matrix_denied' using detail=coalesce(resolved->>'reason','provider_unavailable');
  end if;
  if resolved->>'source'='opencode_go' then
    update atum_private.cloud_model_grants set
      aliases=jsonb_build_array(resolved->>'model'),model_alias='opencode-go',
      model_choice='opencode-go',model_effort=resolved->>'effort',
      model_policy_digest=resolved->>'policyDigest',
      model_context_tokens=(resolved->>'contextBudget')::integer,
      model_output_tokens=(resolved->>'outputBudget')::integer,
      model_max_turn_micro_protons=0,model_source='opencode_go',
      subscription_model=resolved->>'model',
      subscription_connection_revision=(resolved->>'connectionRevision')::bigint
      where invocation=p_invocation;
    get diagnostics changed=row_count;
    if changed<>1 then raise exception 'unavailable'; end if;
    model:=(p_result#>'{grants,model}') || jsonb_build_object(
      'aliases',jsonb_build_array(resolved->>'model'),'alias',resolved->>'model',
      'model',resolved->>'model','source','opencode_go','provider','opencode_go',
      'effort',resolved->>'effort','policyDigest',resolved->>'policyDigest',
      'contextBudget',(resolved->>'contextBudget')::integer,
      'outputBudget',(resolved->>'outputBudget')::integer,
      'maxTurnMicroProtons',0,'funding','subscription',
      'connectionRevision',(resolved->>'connectionRevision')::bigint);
    return jsonb_set(p_result,'{grants,model}',model,false);
  end if;
  google_state:=atum_private.google_route_state(g.owner,g.agent);
  if google_state<>'none' then
    perform atum_private.google_protect_grant(p_invocation,g.owner,g.agent);
    update atum_private.cloud_model_grants set model_source='atum',subscription_model=null,
      subscription_connection_revision=null where invocation=p_invocation;
    model:=((p_result#>'{grants,model}')-'effort'-'policyDigest') || jsonb_build_object(
      'aliases',jsonb_build_array('google-protected'),'alias','google-protected',
      'model','google-protected','googlePolicy','limited_use_v1','latchState',google_state,
      'contextBudget',1032192,'outputBudget',16384,
      'maxTurnMicroProtons',least(17040015360,g.ceiling_micro_protons),'source','atum');
    return jsonb_set(p_result,'{grants,model}',model,false);
  end if;
  update atum_private.cloud_model_grants set
    aliases=jsonb_build_array(resolved->>'alias'),model_alias=resolved->>'alias',model_choice=resolved->>'model',
    model_effort=resolved->>'effort',model_policy_digest=resolved->>'policyDigest',
    model_context_tokens=(resolved->>'contextBudget')::integer,
    model_output_tokens=(resolved->>'outputBudget')::integer,
    model_max_turn_micro_protons=(resolved->>'maxTurnMicroProtons')::bigint,
    model_source='atum',subscription_model=null,subscription_connection_revision=null
    where invocation=p_invocation;
  get diagnostics changed=row_count;
  if changed<>1 then raise exception 'unavailable'; end if;
  model:=(p_result#>'{grants,model}') || jsonb_build_object(
    'aliases',jsonb_build_array(resolved->>'alias'),'alias',resolved->>'alias','model',resolved->>'model',
    'effort',resolved->>'effort','policyDigest',resolved->>'policyDigest',
    'contextBudget',(resolved->>'contextBudget')::integer,
    'outputBudget',(resolved->>'outputBudget')::integer,
    'maxTurnMicroProtons',(resolved->>'maxTurnMicroProtons')::bigint,'source','atum');
  return jsonb_set(p_result,'{grants,model}',model,false);
end $$;

-- 0323 made the company-wallet grant check authoritative for company agents. Preserve it as the
-- exact fallback and add the subscription refusal around it; replacing it with the older 0316
-- body would silently discard the company funding, lease and publication-scope fences.
alter function atum.cloud_model_grant_check(text,uuid,text) set schema atum_private;
alter function atum_private.cloud_model_grant_check(text,uuid,text)
  rename to cloud_model_grant_check_pre_0335;
create function atum.cloud_model_grant_check(
  p_token_digest text,p_controller uuid,p_credential_digest text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare result jsonb; g atum_private.cloud_model_grants; mp atum_private.matrix_model_policy; google_state text;
begin
  select * into g from atum_private.cloud_model_grants
    where token_digest=p_token_digest and controller=p_controller for share;
  if g.token_digest is null then return jsonb_build_object('state','revoked'); end if;
  -- A subscription grant spends the owner's OpenCode Go plan at the platform edge. It is never a
  -- managed Proton alias, so this gateway refuses it before any hold or provider call.
  if g.model_source='opencode_go' then return jsonb_build_object('state','revoked'); end if;
  if g.funding='company_wallet' then
    return atum_private.cloud_model_grant_check_pre_0335(
      p_token_digest,p_controller,p_credential_digest);
  end if;
  result:=atum_private.cloud_model_grant_check_pre_0316(p_token_digest,p_controller,p_credential_digest);
  if result->>'state'<>'active' then return result; end if;
  -- 0316's follow-up-sweep projection is carried unchanged for managed and Google grants.
  if g.task_kind='followup_sweep' then
    return result || jsonb_build_object('kind',case when g.model_alias='google-protected'
        then 'google_protected' else 'managed' end,
      'contextBudget',8000,'outputBudget',1000,'maxTurnMicroProtons',g.ceiling_micro_protons);
  end if;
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

create or replace function atum_private.matrix_model_destination_snapshot(p_owner uuid,p_agent uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare mp atum_private.matrix_model_policy; st atum_private.matrix_model_destination_state;
  rec atum_private.matrix_model_catalog; s atum_private.matrix_subscription_model_choices;
  choices jsonb; cap bigint; today date; used bigint; spend_state text;
begin
  perform atum_private.matrix_model_owned_agent(p_owner,p_agent);
  select * into mp from atum_private.matrix_model_policy where singleton for share;
  if not found then raise exception 'unavailable'; end if;
  select * into rec from atum_private.matrix_model_catalog where alias=mp.default_alias and active for share;
  if not found then raise exception 'unavailable'; end if;
  select * into st from atum_private.matrix_model_destination_state where owner=p_owner and agent=p_agent;
  select * into s from atum_private.matrix_subscription_model_choices
    where owner=p_owner and agent=p_agent for share;

  select coalesce(jsonb_agg(item order by ord,dest),'[]'::jsonb) into choices from (
    select 0 ord,'cloud' dest,
      case when s.owner is not null then jsonb_build_object('destination','cloud',
        'source',s.provider,'model',s.model,'effort',s.effort)
      else jsonb_build_object('destination','cloud','source','atum',
        'model',c.model,'effort',c.effort) end item
    from (select 1) one
    left join atum_private.matrix_model_choices c on c.owner=p_owner and c.agent=p_agent
    where s.owner is not null or c.owner is not null
    union all
    select 1,d.destination,jsonb_build_object('destination',d.destination,'source',d.source,
      'model',d.model,'effort',d.effort)
    from atum_private.matrix_model_destination_choices d
    join atum_private.device_services s2 on s2.owner_principal=d.owner and s2.state='active'
      and 'mac:'||s2.device_service_id::text=d.destination
    left join atum_private.matrix_model_catalog k on d.source='atum' and k.alias=d.model and k.active
    where d.owner=p_owner and d.agent=p_agent
      and (d.source<>'atum' or (k.alias is not null and k.efforts @> jsonb_build_array(d.effort)))
  ) rows;

  cap:=coalesce(st.daily_protons,200000);
  today:=(clock_timestamp() at time zone 'Asia/Ho_Chi_Minh')::date;
  -- 0268's one daily-spend helper over both ledgers; subscription calls never enter either.
  used:=(atum_private.matrix_model_daily_spend(p_agent,today)->>'usedProtons')::bigint;
  spend_state:=case when cap=0 then 'normal' when used>=cap then 'exhausted'
    when used*100>=cap*80 then 'warning' else 'normal' end;

  return jsonb_build_object(
    'profile',case when s.owner is not null then 'atum.model-choice/1.4' else 'atum.model-choice/1.3' end,
    'agentPrincipal',p_agent,
    'revision',coalesce(st.revision,0),'policyDigest',mp.policy_digest,
    'recommended',jsonb_build_object('source','atum','model',rec.alias,'effort',rec.default_effort),
    'choices',choices,
    'dailyCap',jsonb_build_object('dailyProtons',cap,'timeZone','Asia/Ho_Chi_Minh',
      'warningPercent',80,'counts','atum_billed_only'),
    'spend',jsonb_build_object('day',to_char(today,'YYYY-MM-DD'),'usedProtons',used,'state',spend_state,
      'notice',case spend_state when 'normal' then 'none' when 'warning' then 'eighty_percent' else 'exhausted' end));
end $$;

create or replace function atum.matrix_model_destination_write(p_owner uuid,p_agent uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare mp atum_private.matrix_model_policy; candidate atum_private.matrix_model_catalog;
  gate jsonb; v_request uuid; expected bigint; fingerprint text; ch jsonb; v_dest text; v_source text;
  v_model text; v_effort text; denial text; result jsonb; c atum_private.provider_connections;
  m atum_private.provider_connection_models;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or (select array_agg(k order by k) from jsonb_object_keys(p_input) k)
       is distinct from array['choice','expectedRevision','policyDigest','profile','requestId']
    or p_input->>'profile' not in ('atum.model-choice/1.3','atum.model-choice/1.4')
    or coalesce(p_input->>'requestId','') !~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
    or jsonb_typeof(p_input->'expectedRevision')<>'number'
    or coalesce(p_input->>'expectedRevision','') !~ '^(0|[1-9][0-9]{0,15})$'
    or (p_input->>'expectedRevision')::numeric>9007199254740991
    or coalesce(p_input->>'policyDigest','') !~ '^[a-f0-9]{64}$'
    or jsonb_typeof(p_input->'choice')<>'object'
    or (select array_agg(k order by k) from jsonb_object_keys(p_input->'choice') k)
       is distinct from array['destination','effort','model','source']
    or jsonb_typeof(p_input->'choice'->'destination') is distinct from 'string'
    or jsonb_typeof(p_input->'choice'->'source') is distinct from 'string'
    or jsonb_typeof(p_input->'choice'->'model') is distinct from 'string'
    or jsonb_typeof(p_input->'choice'->'effort') is distinct from 'string'
  then raise exception 'matrix_invalid'; end if;
  ch:=p_input->'choice';
  v_dest:=ch->>'destination'; v_source:=ch->>'source'; v_model:=ch->>'model'; v_effort:=ch->>'effort';
  if not (v_dest='cloud' or v_dest ~ '^mac:[A-Za-z0-9_-]{1,128}$')
    or not (v_source in ('atum','chatgpt_plan','opencode_go') or v_source ~ '^own_key:[a-z0-9][a-z0-9_-]{0,71}$')
    or v_effort not in ('low','medium','high','max')
    -- Cloud is Atum-billed or the owner's OpenCode Go subscription; ChatGPT-plan and own-key
    -- sources stay local to a Mac.
    or (v_dest='cloud' and v_source not in ('atum','opencode_go'))
    or (v_source='opencode_go' and (v_dest<>'cloud' or v_model !~ '^[A-Za-z0-9][A-Za-z0-9._/-]{0,199}$'
      or v_effort='max'))
    or (v_source='atum' and (v_model !~ '^[a-z0-9][a-z0-9-]{0,39}$' or v_effort='max'))
    or (v_source<>'atum' and v_source<>'opencode_go' and v_model !~ '^[A-Za-z0-9][A-Za-z0-9._/-]{0,199}$')
  then raise exception 'matrix_invalid'; end if;
  v_request:=(p_input->>'requestId')::uuid;
  expected:=(p_input->>'expectedRevision')::bigint;
  fingerprint:=encode(extensions.digest(convert_to(p_input::text,'utf8'),'sha256'),'hex');

  gate:=atum_private.matrix_model_destination_gate(p_owner,p_agent,v_request,fingerprint,expected);
  if gate is not null then return coalesce(gate->'_replay',gate); end if;
  select * into mp from atum_private.matrix_model_policy where singleton and active for share;
  if not found then raise exception 'unavailable'; end if;
  if not atum_private.cloud_digest_equal(mp.policy_digest,p_input->>'policyDigest') then
    return jsonb_build_object('_modelChoiceError',jsonb_build_object('reason','policy_changed','policyDigest',mp.policy_digest));
  end if;

  if v_source='atum' then
    select * into candidate from atum_private.matrix_model_catalog where alias=v_model and active for share;
    if not found then return jsonb_build_object('_modelChoiceError',jsonb_build_object('reason','model_unavailable')); end if;
    if not candidate.efforts @> jsonb_build_array(v_effort) then
      return jsonb_build_object('_modelChoiceError',jsonb_build_object('reason','effort_unavailable'));
    end if;
  elsif v_source='opencode_go' then
    select * into c from atum_private.provider_connections
      where owner=p_owner and provider='opencode_go' and state='connected' for share;
    if not found then return jsonb_build_object('_modelChoiceError',jsonb_build_object('reason','not_connected')); end if;
    select * into m from atum_private.provider_connection_models
      where provider='opencode_go' and model=v_model and active for share;
    if not found then return jsonb_build_object('_modelChoiceError',jsonb_build_object('reason','model_unavailable')); end if;
    if not (m.efforts @> jsonb_build_array(v_effort) or (m.efforts='[]'::jsonb and v_effort='medium')) then
      return jsonb_build_object('_modelChoiceError',jsonb_build_object('reason','effort_unavailable'));
    end if;
  end if;

  if v_source='opencode_go' then
    insert into atum_private.matrix_subscription_model_choices(
        owner,agent,provider,model,effort,connection_revision)
      values(p_owner,p_agent,'opencode_go',v_model,v_effort,c.revision)
      on conflict(owner,agent) do update set provider=excluded.provider,model=excluded.model,
        effort=excluded.effort,connection_revision=excluded.connection_revision,updated_at=clock_timestamp();
  elsif v_dest='cloud' then
    -- Exactly the 1.1 write's refusal: dispatch aliases, enrolment, entitlement and consent.
    denial:=atum_private.matrix_model_eligibility(p_owner,p_agent,candidate.alias,candidate.alias);
    if denial is not null then
      return jsonb_build_object('_modelChoiceError',jsonb_build_object('reason',case denial
        when 'entitlement_required' then denial when 'consent_required' then denial when 'cost_limit' then denial
        when 'data_restricted' then denial else 'model_unavailable' end));
    end if;
    -- The matrix_model_choices trigger advances the agent-wide revision and clears any
    -- subscription choice, so an Atum choice always wins once it is written explicitly.
    insert into atum_private.matrix_model_choices(owner,agent,revision,model,effort,policy_digest)
      values(p_owner,p_agent,1,candidate.alias,v_effort,mp.policy_digest)
      on conflict(owner,agent) do update set revision=atum_private.matrix_model_choices.revision+1,
        model=excluded.model,effort=excluded.effort,policy_digest=excluded.policy_digest,updated_at=clock_timestamp();
  else
    perform 1 from atum_private.device_services s
      where s.owner_principal=p_owner and s.state='active' and 'mac:'||s.device_service_id::text=v_dest;
    if not found then raise exception 'matrix_not_found'; end if;
    insert into atum_private.matrix_model_destination_choices(owner,agent,destination,source,model,effort,policy_digest)
      values(p_owner,p_agent,v_dest,v_source,v_model,v_effort,mp.policy_digest)
      on conflict(owner,agent,destination) do update set source=excluded.source,model=excluded.model,
        effort=excluded.effort,policy_digest=excluded.policy_digest,updated_at=clock_timestamp();
    insert into atum_private.matrix_model_destination_state(owner,agent,revision) values(p_owner,p_agent,1)
      on conflict(owner,agent) do update
        set revision=atum_private.matrix_model_destination_state.revision+1,updated_at=clock_timestamp();
  end if;
  result:=atum_private.matrix_model_destination_snapshot(p_owner,p_agent);
  insert into atum_private.matrix_model_destination_requests(owner,request_id,agent,request_hash,result)
    values(p_owner,v_request,p_agent,fingerprint,result);
  return result;
end $$;

revoke all on function atum_private.provider_connection_catalog_digest(text),
  atum_private.provider_connection_owner(uuid),
  atum_private.provider_connection_status_json(uuid),
  atum_private.matrix_subscription_choice_bump(),
  atum_private.matrix_subscription_choice_clear(),
  atum_private.cloud_model_grant_check_pre_0335(text,uuid,text)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function atum.provider_connection_status(uuid),
  atum.provider_connection_connect(uuid,jsonb),atum.provider_connection_revoke(uuid,jsonb),
  atum.provider_connection_resolve(uuid,text),
  atum.provider_connection_edge_authorize(text),atum.provider_connection_erase(uuid),
  atum.cloud_model_grant_check(text,uuid,text)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.provider_connection_status(uuid),
  atum.provider_connection_connect(uuid,jsonb),atum.provider_connection_revoke(uuid,jsonb),
  atum.provider_connection_resolve(uuid,text),
  atum.provider_connection_edge_authorize(text),atum.provider_connection_erase(uuid)
  to service_role;
grant execute on function atum.cloud_model_grant_check(text,uuid,text) to ledger_service;

commit;
