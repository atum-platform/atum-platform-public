-- S2 `backends`, P0: the platform authority a Hermes process (G14 on the cloud host) needs for
-- Google, Drive and the management tools. Design: BACKENDS-DESIGN.md §4 P0. No table changes.
-- Legacy data routes refuse moved Hermes agents; controller agents retain access.
--
-- Every function here is authenticated by the process's runtime bearer (0455's
-- agent_runtime_credential_check): the bearer names the owner, the agent, the generation and the
-- runtime host binding. SQL binds owner, agent and generation, but NOT processCredentialId:
-- that digest comes from the request body and is only host-attested, not SQL-verified. The same
-- bearer can supply a different digest and abandon its own live open/staged task (ws_abandon).
-- The Shell host routes under /api/matrix/v1/cloud/host
-- re-check the enrolled host and the Matrix participants around these calls.
--
--   * files: the Drive DA `ws_*` host branch. It is 0438's controller branch with two differences,
--     both marked below: the term is the runtime generation and the process-credential digest
--     (stored in the same lease_generation / lease_token_hash columns, as the device hub does for
--     its grants; the digest is the host's attestation of which process is calling), and there is no controller, executor row or lease. Everything from the grant on
--     is 0438's body, unchanged; the tests keep the two in step until S6 retires the lease branch.
--   * google: prepare/confirm of one access-token mint from the owner's sealed connection. The
--     refresh token never leaves the Shell; this only returns the sealed ciphertext to it. The
--     answer is refused unless the agent may hold Google (an active, non-app agent of the owner),
--     every connected provider is `google_data = allowed` (0456; Atum's own models hold no
--     connection and pass), and the owner's `google` source gate (0342) is on.
--   * profiles: the owner-roster reads and edits of 0220, for the runtime's own agent.
--
-- UNVERIFIED #2 (does DA `devices list` answer for a Hermes agent's old executor row): it does,
-- for the controller credential, because atum.cloud_controller_devices needs only a current
-- controller and an active, trusted enrollment (no lease, no runtime check). 0473's test proves it
-- with a hermes-runtime agent. A host process has no controller credential, and the Mac path goes
-- through the hub in the controller, so no owner-keyed variant is added here.
-- Rollback: supabase/rollbacks/0473_host_backends.down.sql.
begin;
set local lock_timeout='10s';
-- Fail closed before replacing live controller authority (0213/0235/0240/0270).
do $$ begin
 if (select md5(prosrc) from pg_proc where oid=to_regprocedure('atum_private.cloud_controller_assistant(uuid,uuid,text)')) is distinct from '628558f9f179548f8b1805e71e59d2b6' then raise exception '0473 predecessor mismatch: atum_private.cloud_controller_assistant(uuid,uuid,text)'; end if;
 if (select md5(prosrc) from pg_proc where oid=to_regprocedure('atum.cloud_controller_room_cursors(uuid,text,uuid,jsonb)')) is distinct from '41396eed365380f18f2514284c8507d9' then raise exception '0473 predecessor mismatch: atum.cloud_controller_room_cursors(uuid,text,uuid,jsonb)'; end if;
 if (select md5(prosrc) from pg_proc where oid=to_regprocedure('atum.cloud_controller_access(uuid,text,uuid,jsonb)')) is distinct from 'ac74a8000373777d45de770d79dd7eff' then raise exception '0473 predecessor mismatch: atum.cloud_controller_access(uuid,text,uuid,jsonb)'; end if;
 if (select md5(prosrc) from pg_proc where oid=to_regprocedure('atum.cloud_controller_daily_cap_notice(uuid,text,uuid,jsonb)')) is distinct from '53f22748c5d1a075362e591f7feb6537' then raise exception '0473 predecessor mismatch: atum.cloud_controller_daily_cap_notice(uuid,text,uuid,jsonb)'; end if;
end $$;

-- Legacy executor data authority ends when the agent moves to Hermes.
-- The shared assistant gate covers definition/SOUL, profiles, routines and jobs.
-- Cursors, access ticks and cap notices have independent executor-only gates.
-- Enrollment/session/MAS plumbing remains for the host/device hub; devices is allowed.
create or replace function atum_private.cloud_controller_assistant(p_controller uuid,p_executor uuid,p_credential_digest text)
returns atum.assistants language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b jsonb; v_owner uuid; v_agent uuid; v_id uuid; a atum.assistants;
begin
  -- Lock order: the owner serial first, as every controller function since 0159 (advisory
  -- lock, then the owner principal FOR SHARE), then the assistant row, and only then the
  -- binding's enrollment and executor share locks. Retire (0146: assistant, then executors)
  -- and owner suspension (0153: principal, then executors) take them in that order, so an
  -- agent reading or writing its instructions can never deadlock either. A controller that
  -- does not hold the executor finds no enrollment and is refused before any row lock.
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest)
    or not atum_private.cloud_owner_serial((select owner from atum_private.cloud_enrollments
      where executor=p_executor and controller=p_controller))
  then raise exception 'matrix_denied'; end if;
  select owner,agent into v_owner,v_agent from atum_private.cloud_enrollments
    where executor=p_executor and controller=p_controller and kind='cloud';
  if v_agent is null then raise exception 'matrix_denied'; end if;
  -- Absent runtime rows are the legacy controller default (0455). Lock against a move.
  if coalesce((select runtime from atum_private.agent_runtime where agent=v_agent for share),'controller')<>'controller'
    then raise exception 'matrix_denied'; end if;
  select id into v_id from atum.assistants where owner_principal=v_owner and principal=v_agent;
  if v_id is null then raise exception 'matrix_not_found'; end if;
  -- matrix_not_found for a retired assistant, checked before the executor retiring stopped.
  a := atum_private.matrix_owned_assistant(v_owner,v_id);
  b := atum.cloud_controller_mas_binding(p_controller,p_executor,p_credential_digest);
  if b->>'kind' is distinct from 'cloud' or (b->>'ownerPrincipal')::uuid is distinct from v_owner
    or (b->>'agentPrincipal')::uuid is distinct from v_agent then raise exception 'matrix_denied'; end if;
  perform 1 from atum_private.cloud_enrollments e join atum.matrix_executors x on x.id=e.executor and x.owner=e.owner
    where e.executor=p_executor and e.controller=p_controller and e.kind='cloud' and e.agent=v_agent
      and e.state='active' and e.trust='trusted' and x.state='active' and x.expires_at>clock_timestamp();
  if not found then raise exception 'matrix_denied'; end if;
  return a;
end $$;

create or replace function atum.cloud_controller_room_cursors(p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments; x atum.matrix_executors; item jsonb; v_now timestamptz:=clock_timestamp();
begin
  if p_input is null or jsonb_typeof(p_input)<>'object' or p_input->>'operation' not in ('read','write')
    or p_input->>'executorId' is distinct from p_executor::text
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('operation','executorId','cursors'))
    or (p_input->>'operation'='read' and p_input ? 'cursors')
    or (p_input->>'operation'='write' and (not (p_input ? 'cursors') or jsonb_typeof(p_input->'cursors')<>'array'
      or jsonb_array_length(p_input->'cursors')>100)) then
    raise exception 'matrix_invalid';
  end if;
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest) then raise exception 'matrix_denied'; end if;
  select * into e from atum_private.cloud_enrollments where controller=p_controller and executor=p_executor for share;
  select * into x from atum.matrix_executors where id=p_executor and owner=e.owner for share;
  -- Absent runtime rows are the legacy controller default (0455). Lock against a move.
  if coalesce((select runtime from atum_private.agent_runtime where agent=e.agent for share),'controller')<>'controller'
    then raise exception 'matrix_denied'; end if;
  if not found or e.kind<>'cloud' or e.state<>'active' or e.trust<>'trusted' or e.agent is null
    or not atum_private.matrix_executor_serving(x.state,x.session_id,x.expires_at,x.updated_at,v_now) then raise exception 'matrix_denied'; end if;

  if p_input->>'operation'='read' then
    return jsonb_build_object('profile','atum.cloud-room-cursors/1','cursors',coalesce((
      select jsonb_agg(jsonb_build_object('roomId',c.room,'cursor',c.cursor) order by c.room)
      from (select room,cursor from atum_private.cloud_room_cursors
        where owner=e.owner and agent=e.agent order by updated_at desc,room limit 1000) c),'[]'::jsonb));
  end if;
  if (select count(*)<>count(distinct value->>'roomId') from jsonb_array_elements(p_input->'cursors')) then
    raise exception 'matrix_invalid';
  end if;
  for item in select value from jsonb_array_elements(p_input->'cursors') loop
    if jsonb_typeof(item)<>'object' or exists(select 1 from jsonb_object_keys(item) k where k not in ('roomId','cursor'))
      or not (item ?& array['roomId','cursor']) or octet_length(coalesce(item->>'roomId','')) not between 2 and 1024
      or coalesce(item->>'roomId','') !~ '^![!-~]+$'
      or jsonb_typeof(item->'cursor')<>'number' or coalesce(item->>'cursor','') !~ '^(0|[1-9][0-9]{0,15})$'
      or (item->>'cursor')::numeric>9007199254740991 then raise exception 'matrix_invalid'; end if;
    insert into atum_private.cloud_room_cursors(agent,owner,room,cursor,updated_at)
      values(e.agent,e.owner,item->>'roomId',(item->>'cursor')::bigint,v_now)
      on conflict(agent,room) do update set cursor=excluded.cursor,updated_at=excluded.updated_at
        where atum_private.cloud_room_cursors.cursor<excluded.cursor;
  end loop;
  return jsonb_build_object('profile','atum.cloud-room-cursors/1','saved',true);
end $$;

create or replace function atum.cloud_controller_access(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare
  e atum_private.cloud_enrollments;
  x atum.matrix_executors;
  access jsonb;
  row atum_private.cloud_access_episodes;
  v_now timestamptz:=clock_timestamp();
  v_reason text;
  v_status text;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or (select array_agg(k order by k) from jsonb_object_keys(p_input) k)
      is distinct from array['executorId','operation','profile']::text[]
    or p_input->>'profile'<>'atum.agent-access/1'
    or p_input->>'operation'<>'tick'
    or p_input->>'executorId' is distinct from p_executor::text
  then raise exception 'matrix_invalid'; end if;
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest)
  then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  if not atum_private.cloud_owner_serial((select owner from atum_private.cloud_enrollments
      where executor=p_executor and controller=p_controller))
  then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  select * into e from atum_private.cloud_enrollments
    where executor=p_executor and controller=p_controller for share;
  select * into x from atum.matrix_executors
    where id=p_executor and owner=e.owner for share;
  -- Absent runtime rows are the legacy controller default (0455). Lock against a move.
  if coalesce((select runtime from atum_private.agent_runtime where agent=e.agent for share),'controller')<>'controller'
    then raise exception 'matrix_denied'; end if;
  if e.id is null or e.kind<>'cloud' or e.agent is null
    or e.state<>'active' or e.trust<>'trusted'
    or x.id is null or x.state<>'active' or x.expires_at<=v_now
  then raise exception 'matrix_denied' using detail='not_eligible'; end if;

  access:=atum.cloud_entitlement(e.owner);
  if access->>'effective'<>'none' then
    delete from atum_private.cloud_access_episodes
      where agent=e.agent and owner=e.owner;
    return jsonb_build_object('profile','atum.agent-access/1','state','available',
      'effective',access->>'effective','rotationAllowed',true,'asOf',
      floor(extract(epoch from v_now)*1000));
  end if;
  v_reason:=coalesce(access->>'reason','entitlement_required');
  if v_reason not in
      ('trial_expired','trial_not_accepted','paid_lapsed','no_offer','entitlement_required')
  then v_reason:='entitlement_required'; end if;
  insert into atum_private.cloud_access_episodes(
      agent,owner,episode,reason,started_at,seen_at)
    values(e.agent,e.owner,gen_random_uuid(),v_reason,v_now,v_now)
    on conflict(agent) do update set
      owner=excluded.owner,
      episode=case when atum_private.cloud_access_episodes.owner<>excluded.owner
          or atum_private.cloud_access_episodes.reason<>excluded.reason
        then excluded.episode else atum_private.cloud_access_episodes.episode end,
      reason=excluded.reason,
      started_at=case when atum_private.cloud_access_episodes.owner<>excluded.owner
          or atum_private.cloud_access_episodes.reason<>excluded.reason
        then excluded.started_at else atum_private.cloud_access_episodes.started_at end,
      seen_at=excluded.seen_at
    returning * into row;
  v_status:=case
    when v_now>=row.started_at+interval '30 days' then 'access_final'
    when v_now>=row.started_at+interval '5 minutes' then 'stuck'
  end;
  return jsonb_strip_nulls(jsonb_build_object(
    'profile','atum.agent-access/1','state','refused','effective','none',
    'reason',row.reason,'episodeId',row.episode,
    'startedAt',floor(extract(epoch from row.started_at)*1000),
    'stuckAt',floor(extract(epoch from row.started_at+interval '5 minutes')*1000),
    'finalAt',floor(extract(epoch from row.started_at+interval '30 days')*1000),
    'statusCode',v_status,
    'rotationAllowed',v_now<row.started_at+interval '30 days',
    'asOf',floor(extract(epoch from v_now)*1000)));
end $$;

create or replace function atum.cloud_controller_daily_cap_notice(
  p_controller uuid, p_credential_digest text, p_executor uuid, p_input jsonb) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  e atum_private.cloud_enrollments;
  x atum.matrix_executors;
  a atum.matrix_agents;
  v_op text;
  v_result jsonb;
begin
  if p_input is null or jsonb_typeof(p_input) <> 'object' then raise exception 'matrix_invalid'; end if;
  v_op := p_input->>'operation';
  if p_input->>'profile' is distinct from 'atum.daily-cap-notice/1'
    or p_input->>'executorId' is distinct from p_executor::text then
    raise exception 'matrix_invalid';
  end if;
  if v_op = 'claim' then
    if not atum_private.json_keys_exact(p_input, array['executorId','operation','profile','claimToken'])
      or not atum_private.json_uuid(p_input->'claimToken') then
      raise exception 'matrix_invalid';
    end if;
  elsif v_op = 'published' then
    if not atum_private.json_keys_exact(p_input, array['executorId','operation','profile','claimToken','noticeKey','publishedEvent'])
      or not atum_private.json_uuid(p_input->'claimToken')
      or not atum_private.json_text(p_input->'noticeKey', '^daily-cap-notice:[0-9a-fA-F-]{36}:[0-9]{4}-[0-9]{2}-[0-9]{2}:eighty_percent$', 200)
      or not atum_private.json_text(p_input->'publishedEvent', '^\$[!-~]+$', 1024) then
      raise exception 'matrix_invalid';
    end if;
  else
    raise exception 'matrix_invalid';
  end if;
  if not atum_private.cloud_controller_current(p_controller, p_credential_digest) then
    raise exception 'matrix_denied';
  end if;
  if not atum_private.cloud_owner_serial((select owner from atum_private.cloud_enrollments
      where executor = p_executor and controller = p_controller)) then
    raise exception 'matrix_denied' using detail = 'not_eligible';
  end if;
  select * into e from atum_private.cloud_enrollments
    where executor = p_executor and controller = p_controller for share;
  select * into x from atum.matrix_executors
    where id = p_executor and owner = e.owner for share;
  -- Absent runtime rows are the legacy controller default (0455). Lock against a move.
  if coalesce((select runtime from atum_private.agent_runtime where agent=e.agent for share),'controller')<>'controller'
    then raise exception 'matrix_denied'; end if;
  if e.id is null or e.kind <> 'cloud' or e.agent is null
    or e.state <> 'active' or e.trust <> 'trusted'
    or x.id is null or x.state <> 'active' or x.expires_at <= clock_timestamp() then
    raise exception 'matrix_denied' using detail = 'not_eligible';
  end if;
  select * into a from atum.matrix_agents
    where principal = e.agent and owner = e.owner and app_id is null;
  if not found then raise exception 'matrix_denied' using detail = 'not_eligible'; end if;
  if v_op = 'claim' then
    v_result := atum_private.matrix_model_daily_notice_claim(e.owner, e.agent, (p_input->>'claimToken')::uuid);
  else
    v_result := atum_private.matrix_model_daily_notice_published(e.owner, e.agent,
      p_input->>'noticeKey', p_input->>'publishedEvent', (p_input->>'claimToken')::uuid);
  end if;
  return jsonb_build_object('profile', 'atum.daily-cap-notice/1') || v_result;
end
$$;

-- The owner, agent and generation a runtime bearer stands for, after the live check.
create function atum_private.agent_runtime_host_term(p_credential text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r jsonb;
begin
  r:=atum.agent_runtime_credential_check(p_credential);
  if r->>'audience' is distinct from 'owner' or r->>'runtime' is distinct from 'hermes'
    or (r->>'generation')::bigint<1 then raise exception 'matrix_denied' using errcode='42501'; end if;
  return jsonb_build_object('owner',r->'owner','agent',r->'agent','generation',(r->>'generation')::bigint);
end $$;

-- ── Drive: the `ws_*` host branch ─────────────────────────────────────────────────────
create function atum_private.agent_runtime_file_operation(p_credential text,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare op text:=p_input->>'operation'; step text:=p_input->>'step'; e atum_private.cloud_enrollments;
  g atum_private.cloud_workspace_grants; t atum_private.cloud_workspace_tasks; m atum_private.drive_mappings; v_gen bigint; v_hash text;
  v_now timestamptz:=clock_timestamp(); v_live boolean; v_ok boolean; v_count integer; v_total bigint; v_paths text[]; v_artifacts jsonb;
  v_request text; x jsonb; v_auth jsonb; v_task uuid; v_result jsonb; v_term jsonb; v_shape jsonb;
begin
  -- 1. The host form is the controller form with `leaseToken` replaced by the process's own
  --    identity. Authenticate before judging the shape, so a probe learns nothing without a bearer.
  if p_input is null or jsonb_typeof(p_input) is distinct from 'object' or op is null
    or not (p_input ?& array['executorId','processCredentialId','operationId','owner','agent','generation']) or p_input ? 'leaseToken'
    then raise exception 'matrix_invalid' using detail='invalid'; end if;
  v_term:=atum_private.agent_runtime_host_term(p_credential);
  -- The agent is its own executor here: the same convention the profile and drive answers use.
  if p_input->>'owner' is distinct from v_term->>'owner' or p_input->>'agent' is distinct from v_term->>'agent'
    or p_input->>'executorId' is distinct from v_term->>'agent'
    or p_input->'generation' is distinct from v_term->'generation'
    or jsonb_typeof(p_input->'operationId') is distinct from 'string'
    or char_length(p_input->>'operationId') not between 1 and 512
    then raise exception 'matrix_denied' using errcode='42501'; end if;
  -- The process credential's digest is the host's own attestation (G14 names which of the agent's
  -- processes is calling); the bearer above proves the enrolled host and the generation.
  if jsonb_typeof(p_input->'processCredentialId') is distinct from 'string'
    or p_input->>'processCredentialId' !~ '^[a-f0-9]{64}$' then raise exception 'matrix_invalid' using detail='invalid'; end if;
  v_shape:=(p_input-array['processCredentialId','operationId','owner','agent','generation'])
    ||case when op='ws_grant' then '{}'::jsonb else jsonb_build_object('leaseToken','00000000-0000-4000-8000-000000000000') end;
  v_ok:=case op
    when 'ws_grant' then atum_private.json_keys_exact(v_shape,array['executorId','operation'])
    when 'ws_abandon' then atum_private.json_keys_exact(v_shape,array['executorId','operation','leaseToken','grantId','taskId'])
    when 'ws_manifest' then atum_private.json_keys_exact(v_shape,array['executorId','operation','leaseToken','grantId','taskId'])
    when 'ws_read' then atum_private.json_keys_exact(v_shape,array['executorId','operation','leaseToken','grantId','taskId','resource','etag'])
      and atum_private.cloud_workspace_resource_valid(v_shape->'resource',(v_shape->'resource'->>'storage')||'$'||(v_shape->'resource'->>'space'))
      and atum_private.cloud_workspace_etag_valid(v_shape->'etag')
    when 'ws_stage' then atum_private.json_keys_exact(v_shape,array['executorId','operation','leaseToken','grantId','taskId','artifactId','sha256','size'])
      and atum_private.json_uuid(v_shape->'artifactId') and atum_private.json_text(v_shape->'sha256','^[a-f0-9]{64}$',64)
      and atum_private.json_int(v_shape->'size',0,33554432) is not null
    when 'ws_commit' then atum_private.json_keys_exact(v_shape,array['executorId','operation','leaseToken','grantId','taskId','inputManifestHash',
        'dependencies','placements'])
      and atum_private.json_text(v_shape->'inputManifestHash','^[a-f0-9]{64}$',64)
      and jsonb_typeof(v_shape->'dependencies')='array' and jsonb_array_length(v_shape->'dependencies')<=5000
      and jsonb_typeof(v_shape->'placements')='array' and jsonb_array_length(v_shape->'placements')<=16
      and not exists(select 1 from jsonb_array_elements(v_shape->'dependencies') d where not (
        atum_private.json_keys_exact(d,array['resource','path','etag']) and atum_private.cloud_workspace_path_valid(d->'path')
        and atum_private.cloud_workspace_etag_valid(d->'etag') and jsonb_typeof(d->'resource')='object'))
      and not exists(select 1 from jsonb_array_elements(v_shape->'placements') x2 where not (
        atum_private.json_keys_exact(x2,array['path','mode','baseEtag','artifactId','sha256']) and atum_private.cloud_workspace_path_valid(x2->'path')
        and x2->>'mode' in ('create','replace') and atum_private.json_uuid(x2->'artifactId')
        and atum_private.json_text(x2->'sha256','^[a-f0-9]{64}$',64)
        and (jsonb_typeof(x2->'baseEtag')='null' or atum_private.cloud_workspace_etag_valid(x2->'baseEtag'))
        and (x2->>'mode'='replace' or jsonb_typeof(x2->'baseEtag')='null')))
    when 'ws_place' then case step
      when 'activate' then atum_private.json_keys_exact(v_shape,array['executorId','operation','leaseToken','grantId','taskId','step','resource'],array['previous'])
        and jsonb_typeof(v_shape->'resource')='object' and (not v_shape ? 'previous' or jsonb_typeof(v_shape->'previous')='object')
      when 'guard' then atum_private.json_keys_exact(v_shape,array['executorId','operation','leaseToken','grantId','taskId','step','admissionId'])
        and atum_private.json_uuid(v_shape->'admissionId')
      when 'finish' then atum_private.json_keys_exact(v_shape,array['executorId','operation','leaseToken','grantId','taskId','step','admissionId','result'])
        and atum_private.json_uuid(v_shape->'admissionId') and jsonb_typeof(v_shape->'result')='object'
      when 'record' then atum_private.json_keys_exact(v_shape,array['executorId','operation','leaseToken','grantId','taskId','step','recordSha256','summary'])
        and atum_private.json_text(v_shape->'recordSha256','^[a-f0-9]{64}$',64)
        and atum_private.json_keys_exact(v_shape->'summary',array['result','inputManifestHash','outputs'])
        and jsonb_typeof(v_shape->'summary'->'outputs')='array' and jsonb_array_length(v_shape->'summary'->'outputs')<=16
        and not exists(select 1 from jsonb_array_elements(v_shape->'summary'->'outputs') o where not (
          atum_private.json_keys_exact(o,array['path','state']) and jsonb_typeof(o->'path')='string' and jsonb_typeof(o->'state')='string'))
      else false end
    else false end
    and (op='ws_grant' or (atum_private.json_uuid(v_shape->'leaseToken') and atum_private.json_uuid(v_shape->'grantId') and atum_private.json_uuid(v_shape->'taskId')));
  if v_ok is not true then raise exception 'matrix_invalid' using detail='invalid'; end if;
  v_task:=nullif(p_input->>'taskId','')::uuid;

  -- 2. The owner and agent come from the bearer, never the body (0438 read them from the enrollment).
  e.owner:=(v_term->>'owner')::uuid; e.agent:=(v_term->>'agent')::uuid; e.executor:=e.agent;
  if not exists(select 1 from atum.assistants a join atum.principals p on p.id=a.principal and p.state='active'
      join atum.matrix_agents ma on ma.principal=a.principal and ma.owner=e.owner and ma.app_id is null
      where a.owner_principal=e.owner and a.principal=e.agent and a.status='active')
    then return atum_private.cloud_workspace_denied('not_eligible'); end if;

  -- 3. A lookup needs no lease.
  if op='ws_grant' then
    select * into g from atum_private.cloud_workspace_grants where owner_principal=e.owner and agent_principal=e.agent and state in ('pending','active');
    if not found then return jsonb_build_object('state','none'); end if;
    return atum_private.cloud_workspace_grant_json(g)||jsonb_build_object('state',g.state)
      ||case when g.state='active' then jsonb_build_object('resource',g.workspace_resource) else '{}'::jsonb end;
  end if;


  -- 4. DIFFERENCE FROM 0438: no lease. The term is the runtime generation and the process
  --    credential's digest (as the device hub carries it, base64url); the bearer was just checked
  --    live, so the term is live. (0438's finish
  --    after a term ended is not reachable here: a dead bearer cannot call. The commit's identical
  --    replay under a new bearer settles such a task, as 0438 already allows.)
  v_gen:=(v_term->>'generation')::bigint; v_hash:=atum_private.b64u(decode(p_input->>'processCredentialId','hex')); v_live:=true;

  -- 5. The grant (the agent's own), and the owner's Drive.
  select * into g from atum_private.cloud_workspace_grants where grant_id=(p_input->>'grantId')::uuid
    and owner_principal=e.owner and agent_principal=e.agent for update;
  if not found then return atum_private.cloud_workspace_denied('not_found'); end if;
  -- Provider recovery operation: the current writer can close an old term's task before
  -- any placement was admitted. It touches no Drive bytes and can run after grant revocation.
  -- Checking/terminal tasks keep their existing record; unknown effects never become retryable.
  if op='ws_abandon' then
    select * into t from atum_private.cloud_workspace_tasks where task_id=v_task and grant_id=g.grant_id
      and owner_principal=e.owner and agent_principal=e.agent for update;
    if not found then return atum_private.cloud_workspace_denied('not_found'); end if;
    if t.state='abandoned' then return jsonb_build_object('state','abandoned'); end if;
    if t.state not in ('open','staged') then return atum_private.cloud_workspace_denied('conflict'); end if;
    if t.lease_generation=v_gen and t.lease_token_hash=v_hash then return atum_private.cloud_workspace_denied('conflict'); end if;
    update atum_private.cloud_workspace_tasks set state='abandoned',finished_at=v_now where task_id=t.task_id;
    return jsonb_build_object('state','abandoned');
  end if;
  if g.state='revoked' and not (op='ws_place' and step='finish') then return atum_private.cloud_workspace_denied('grant_revoked'); end if;
  select * into m from atum_private.drive_mappings where principal=e.owner and state='active' and personal_space_id is not null for share;
  if not found and not (op='ws_place' and step='finish') then return atum_private.cloud_workspace_denied('not_eligible'); end if;
  if g.state='active' and not atum_private.cloud_workspace_resource_valid(g.workspace_resource,m.personal_space_id)
    and not (op='ws_place' and step='finish') then return atum_private.cloud_workspace_denied('not_eligible'); end if;

  -- 6. The task: opened by ws_manifest under this term; every later step is the same term's.
  select * into t from atum_private.cloud_workspace_tasks where task_id=v_task for update;
  if op='ws_manifest' then
    if not found then
      insert into atum_private.cloud_workspace_tasks(task_id,grant_id,owner_principal,agent_principal,executor,invocation_id,lease_generation,
          lease_token_hash,workspace_resource,state)
        values(v_task,g.grant_id,e.owner,e.agent,e.executor,
          (select i.fence from atum.matrix_invocations i where i.fence=v_task and i.agent=e.agent and i.owner=e.owner),
          v_gen,v_hash,g.workspace_resource,'open')
        returning * into t;
    elsif t.grant_id<>g.grant_id or t.agent_principal<>e.agent or t.lease_generation<>v_gen or t.lease_token_hash<>v_hash then
      return atum_private.cloud_workspace_denied('stale_term');
    elsif t.state<>'open' then return atum_private.cloud_workspace_denied('conflict');
    end if;
  else
    if not found or t.grant_id<>g.grant_id or t.agent_principal<>e.agent then return atum_private.cloud_workspace_denied('not_found'); end if;
    if (t.lease_token_hash<>v_hash or (v_live and t.lease_generation<>v_gen)) and not
      (op='ws_commit' and v_live and t.executor=e.executor and t.state in ('checking','committed','committed_with_siblings','stale_inputs','unknown')) then return atum_private.cloud_workspace_denied('stale_term'); end if;
  end if;

  v_auth:=jsonb_build_object('principal',e.owner,'agent',e.agent,'userId',m.opencloud_user_id,'username',m.username,
    'personalSpaceId',m.personal_space_id,'grantId',g.grant_id,'workspace',jsonb_build_object('resource',g.workspace_resource,'label',g.label),
    'taskId',t.task_id,'leaseGeneration',t.lease_generation,'invocationId',t.invocation_id);

  if op='ws_manifest' then
    return jsonb_build_object('state','active','authorization',v_auth);
  end if;

  if op='ws_read' then
    if t.state not in ('open','staged') then return atum_private.cloud_workspace_denied('conflict'); end if;
    if g.state<>'active' then return atum_private.cloud_workspace_denied('not_eligible'); end if;
    if not atum_private.cloud_workspace_resource_valid(p_input->'resource',m.personal_space_id) then return atum_private.cloud_workspace_denied('not_found'); end if;
    return jsonb_build_object('state','active','authorization',v_auth,'read',jsonb_build_object('resource',p_input->'resource','etag',p_input->'etag'));
  end if;

  if op='ws_stage' then
    if t.state not in ('open','staged') then return atum_private.cloud_workspace_denied('conflict'); end if;
    if g.state<>'active' or t.workspace_resource is distinct from g.workspace_resource then return atum_private.cloud_workspace_denied('not_eligible'); end if;
    select to_jsonb(a) into x from atum_private.cloud_workspace_artifacts a where a.task_id=t.task_id and a.artifact_id=(p_input->>'artifactId')::uuid;
    if x is not null then
      if x->>'sha256'<>p_input->>'sha256' or (x->>'size')::bigint<>(p_input->>'size')::bigint then return atum_private.cloud_workspace_denied('conflict'); end if;
    else
      select count(*),coalesce(sum(size),0) into v_count,v_total from atum_private.cloud_workspace_artifacts where task_id=t.task_id;
      if v_count>=16 then return atum_private.cloud_workspace_denied('too_many'); end if;
      if v_total+(p_input->>'size')::bigint>67108864 then return atum_private.cloud_workspace_denied('too_large'); end if;
      insert into atum_private.cloud_workspace_artifacts(task_id,artifact_id,sha256,size)
        values(t.task_id,(p_input->>'artifactId')::uuid,p_input->>'sha256',(p_input->>'size')::bigint);
      if t.state='open' then update atum_private.cloud_workspace_tasks set state='staged' where task_id=t.task_id; end if;
    end if;
    return jsonb_build_object('state','active','authorization',v_auth,'artifactId',p_input->>'artifactId',
      'artifact',jsonb_build_object('sha256',p_input->>'sha256','size',(p_input->>'size')::bigint));
  end if;

  if op='ws_commit' then
    v_request:=encode(extensions.digest(p_input::text,'sha256'),'hex');
    if t.state in ('committed','committed_with_siblings','stale_inputs','unknown') then
      -- A finished commit is never run again: the identical request learns what it did.
      if (t.commit_request_hash=v_request or (t.placements=p_input->'placements' and t.input_manifest_hash=p_input->>'inputManifestHash' and p_input->'dependencies'='[]'::jsonb)) then return jsonb_build_object('state','terminal','result',t.result); end if;
      return atum_private.cloud_workspace_denied('conflict');
    end if;
    if t.state='checking' then
      if not (t.commit_request_hash=v_request or (t.placements=p_input->'placements' and t.input_manifest_hash=p_input->>'inputManifestHash' and p_input->'dependencies'='[]'::jsonb)) then return atum_private.cloud_workspace_denied('conflict'); end if;
      -- A preceding upload ticket has a 120s client deadline. Wait twice that after its last
      -- guard before replacing the admission; old guards/finish calls are then fenced out.
      if coalesce(t.recovery_after,t.checking_at+interval '240 seconds')>v_now then
        return atum_private.cloud_workspace_denied('unknown');
      end if;
    end if;
    if g.state<>'active' or t.workspace_resource is distinct from g.workspace_resource then return atum_private.cloud_workspace_denied('not_eligible'); end if;
    if exists(select 1 from jsonb_array_elements(p_input->'dependencies') d where d->'resource' is distinct from g.workspace_resource)
      then return atum_private.cloud_workspace_denied('invalid'); end if;
    select array_agg(x2->>'path') into v_paths from jsonb_array_elements(p_input->'placements') x2;
    if coalesce(array_length(v_paths,1),0)<>(select count(distinct lower(p)) from unnest(coalesce(v_paths,'{}')) p)
      then return atum_private.cloud_workspace_denied('invalid'); end if;
    if exists(select 1 from unnest(coalesce(v_paths,'{}')) p where atum_private.cloud_workspace_excluded(p))
      then return atum_private.cloud_workspace_denied('excluded_name'); end if;
    -- Every placement is an artifact staged for this task, byte for byte.
    if exists(select 1 from jsonb_array_elements(p_input->'placements') x2 where not exists(select 1 from atum_private.cloud_workspace_artifacts a
        where a.task_id=t.task_id and a.artifact_id=(x2->>'artifactId')::uuid and a.sha256=x2->>'sha256'))
      or (select count(distinct x2->>'artifactId') from jsonb_array_elements(p_input->'placements') x2)<>jsonb_array_length(p_input->'placements')
      then return atum_private.cloud_workspace_denied('not_found'); end if;
    select coalesce(jsonb_agg(jsonb_build_object('artifactId',a.artifact_id,'sha256',a.sha256,'size',a.size) order by a.artifact_id),'[]'::jsonb),
        coalesce(sum(a.size),0) into v_artifacts,v_total
      from atum_private.cloud_workspace_artifacts a where a.task_id=t.task_id
        and a.artifact_id in (select (x2->>'artifactId')::uuid from jsonb_array_elements(p_input->'placements') x2);
    if v_total>67108864 then return atum_private.cloud_workspace_denied('too_large'); end if;
    update atum_private.cloud_workspace_tasks set lease_token_hash=v_hash,lease_generation=v_gen,state='checking',commit_admission=gen_random_uuid(),commit_request_hash=v_request,recovery_after=v_now+interval '240 seconds',
        input_manifest_hash=p_input->>'inputManifestHash',placements=p_input->'placements',checking_at=coalesce(checking_at,v_now)
      where task_id=t.task_id returning * into t;
    return jsonb_build_object('state','active','authorization',v_auth||jsonb_build_object('leaseGeneration',v_gen),'admissionId',t.commit_admission,'commitAt',floor(extract(epoch from t.checking_at)*1000),'artifacts',v_artifacts);
  end if;

  -- ws_place
  if step='activate' then
    if t.state<>'open' then return atum_private.cloud_workspace_denied('conflict'); end if;
    if not atum_private.cloud_workspace_resource_valid(p_input->'resource',m.personal_space_id) then return atum_private.cloud_workspace_denied('invalid'); end if;
    if g.state='pending' then
      update atum_private.cloud_workspace_grants set state='active',workspace_resource=p_input->'resource',activated_at=v_now
        where grant_id=g.grant_id returning * into g;
    elsif g.workspace_resource is distinct from p_input->'resource' then
      -- The broker found the folder gone and made it again at the grant's label.
      if not p_input ? 'previous' or p_input->'previous' is distinct from g.workspace_resource then return atum_private.cloud_workspace_denied('conflict'); end if;
      update atum_private.cloud_workspace_grants set workspace_resource=p_input->'resource',activated_at=v_now where grant_id=g.grant_id returning * into g;
    end if;
    update atum_private.cloud_workspace_tasks set workspace_resource=g.workspace_resource where task_id=t.task_id;
    return jsonb_build_object('state','active','authorization',v_auth||jsonb_build_object('workspace',jsonb_build_object('resource',g.workspace_resource,'label',g.label)));
  end if;
  if step='guard' then
    if t.state<>'checking' or t.commit_admission<>(p_input->>'admissionId')::uuid then return atum_private.cloud_workspace_denied('conflict'); end if;
    update atum_private.cloud_workspace_tasks set recovery_after=v_now+interval '240 seconds' where task_id=t.task_id;
    return jsonb_build_object('state','active','authorization',v_auth,'admissionId',t.commit_admission);
  end if;
  if step='finish' then
    if t.commit_admission is distinct from (p_input->>'admissionId')::uuid then return atum_private.cloud_workspace_denied('conflict'); end if;
    v_result:=p_input->'result';
    if not (atum_private.json_keys_exact(v_result,array['result','dependencyCheck','outputs'])
        and v_result->>'result' in ('committed','committed_with_siblings','stale_inputs','unknown')
        and atum_private.json_keys_exact(v_result->'dependencyCheck',array['at','changed'])
        and atum_private.json_int(v_result->'dependencyCheck'->'at',0,9007199254740991) is not null
        and jsonb_typeof(v_result->'dependencyCheck'->'changed')='array' and jsonb_array_length(v_result->'dependencyCheck'->'changed')<=5000
        and not exists(select 1 from jsonb_array_elements(v_result->'dependencyCheck'->'changed') c where not (
          atum_private.json_keys_exact(c,array['path','expected','actual']) and atum_private.cloud_workspace_path_valid(c->'path')
          and atum_private.cloud_workspace_etag_valid(c->'expected') and atum_private.cloud_workspace_etag_valid(c->'actual')))
        and jsonb_typeof(v_result->'outputs')='array'
        and not exists(select 1 from jsonb_array_elements(v_result->'outputs') o where not (
          atum_private.json_keys_exact(o,array['path','state','placed','siblingPath'])
          and o->>'state' in ('placed','sibling','unknown','not_attempted')
          and (jsonb_typeof(o->'placed')='null' or (atum_private.json_keys_exact(o->'placed',array['resource','etag'])
            and atum_private.cloud_workspace_etag_valid(o->'placed'->'etag') and jsonb_typeof(o->'placed'->'resource')='object'))
          and (jsonb_typeof(o->'siblingPath')='null' or atum_private.cloud_workspace_path_valid(o->'siblingPath'))))
        -- The outputs are exactly the admitted placements.
        and (select coalesce(array_agg(o->>'path' order by o->>'path'),'{}') from jsonb_array_elements(v_result->'outputs') o)
          =(select coalesce(array_agg(x2->>'path' order by x2->>'path'),'{}') from jsonb_array_elements(t.placements) x2))
      then raise exception 'matrix_invalid' using detail='invalid'; end if;
    if t.state='checking' then
      update atum_private.cloud_workspace_tasks set state=v_result->>'result',result=v_result,finished_at=v_now where task_id=t.task_id;
      return jsonb_build_object('state','recorded');
    end if;
    if t.result=v_result then return jsonb_build_object('state','recorded'); end if;
    return atum_private.cloud_workspace_denied('conflict');
  end if;
  if step='record' then
    -- The controller's transaction manifest must say what DA recorded: its result, its input
    -- manifest and each output's state. Only then may the broker write it, once.
    if t.result is null or p_input->'summary'->>'result' is distinct from t.result->>'result'
      or p_input->'summary'->>'inputManifestHash' is distinct from t.input_manifest_hash
      or (select coalesce(array_agg((o->>'path')||'|'||(o->>'state') order by o->>'path'),'{}') from jsonb_array_elements(p_input->'summary'->'outputs') o)
        is distinct from (select coalesce(array_agg((o->>'path')||'|'||(o->>'state') order by o->>'path'),'{}') from jsonb_array_elements(t.result->'outputs') o)
      then return atum_private.cloud_workspace_denied('conflict'); end if;
    if t.record_sha256 is not null and t.record_sha256<>p_input->>'recordSha256' then return atum_private.cloud_workspace_denied('conflict'); end if;
    if t.record_sha256 is null then update atum_private.cloud_workspace_tasks set record_sha256=p_input->>'recordSha256' where task_id=t.task_id; end if;
    return jsonb_build_object('state','active','authorization',v_auth);
  end if;
  raise exception 'matrix_invalid' using detail='invalid';
end $$;

create function atum.agent_runtime_file_operation(p_credential text,p_input jsonb) returns jsonb
language sql security definer set search_path=pg_catalog,pg_temp as $$
  select atum_private.agent_runtime_file_operation(p_credential,p_input)
$$;

-- ── Google: one access-token mint, from the owner's sealed connection ─────────────────
-- Null when this agent may hold Google, else the reason. Atum's own models hold no provider
-- connection and pass; every connected key or sign-in must be `google_data = allowed`, and a
-- missing policy row is "unchecked". The owner's `google` source gate (default on) must be on.
create function atum_private.agent_runtime_google_refusal(p_owner uuid,p_agent uuid) returns text
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if not atum_private.google_main_agent(p_owner,p_agent) then return 'not_eligible'; end if;
  if exists(select 1 from atum_private.provider_connections pc
      left join atum_private.provider_connection_policy pp on pp.provider=pc.provider
      where pc.owner=p_owner and pc.state='connected' and pp.google_data is distinct from 'allowed')
    then return 'not_eligible'; end if;
  if coalesce((select s.gates from atum_private.agent_source_gates s where s.owner=p_owner),
      atum_private.agent_source_gate_default())->>'google' is distinct from 'true' then return 'not_eligible'; end if;
  return null;
end $$;

create function atum_private.agent_runtime_google_prepare(p_credential text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare t jsonb:=atum_private.agent_runtime_host_term(p_credential); v_reason text; c atum_private.google_connections;
begin
  v_reason:=atum_private.agent_runtime_google_refusal((t->>'owner')::uuid,(t->>'agent')::uuid);
  if v_reason is not null then raise exception 'matrix_denied' using detail=v_reason; end if;
  select * into c from atum_private.google_connections where owner=(t->>'owner')::uuid and state='ready' for share;
  if not found then raise exception 'matrix_denied' using detail='not_connected'; end if;
  return jsonb_build_object('ownerPrincipal',t->'owner','agentPrincipal',t->'agent','revision',c.revision,
    'refreshCiphertext',c.refresh_ciphertext,'keyVersion',c.key_version,'scopes',to_jsonb(c.scopes),'latchedAt',0);
end $$;

create function atum_private.agent_runtime_google_confirm(p_credential text,p_revision bigint) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare t jsonb:=atum_private.agent_runtime_host_term(p_credential);
begin
  if p_revision is null or p_revision<1 then raise exception 'matrix_invalid'; end if;
  if atum_private.agent_runtime_google_refusal((t->>'owner')::uuid,(t->>'agent')::uuid) is not null then return false; end if;
  perform 1 from atum_private.google_connections where owner=(t->>'owner')::uuid and revision=p_revision and state='ready' for share;
  return found;
end $$;

create function atum.agent_runtime_google_prepare(p_credential text) returns jsonb
language sql security definer set search_path=pg_catalog,pg_temp as $$
  select atum_private.agent_runtime_google_prepare(p_credential)
$$;
create function atum.agent_runtime_google_confirm(p_credential text,p_revision bigint) returns boolean
language sql security definer set search_path=pg_catalog,pg_temp as $$
  select atum_private.agent_runtime_google_confirm(p_credential,p_revision)
$$;

-- ── Profiles: the runtime's own agent, with 0220's owner roster rules ─────────────────
-- executorId is the agent itself, as for the drive answers.
create function atum.agent_runtime_agent_profiles(p_credential text,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare t jsonb:=atum_private.agent_runtime_host_term(p_credential);
begin
  return atum_private.agent_profiles((t->>'owner')::uuid,(t->>'agent')::uuid,p_input,(t->>'agent')::uuid,true);
end $$;

revoke all on function atum_private.agent_runtime_host_term(text),atum_private.agent_runtime_file_operation(text,jsonb),
  atum_private.agent_runtime_google_refusal(uuid,uuid),atum_private.agent_runtime_google_prepare(text),
  atum_private.agent_runtime_google_confirm(text,bigint)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function atum.agent_runtime_file_operation(text,jsonb),atum.agent_runtime_google_prepare(text),
  atum.agent_runtime_google_confirm(text,bigint),
  atum.agent_runtime_agent_profiles(text,jsonb)
  from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.agent_runtime_file_operation(text,jsonb),atum.agent_runtime_google_prepare(text),
  atum.agent_runtime_google_confirm(text,bigint),
  atum.agent_runtime_agent_profiles(text,jsonb) to service_role;

commit;
