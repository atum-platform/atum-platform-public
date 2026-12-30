-- Rollback of 0290_google_full_power.sql.  Run once, in one transaction:
--   psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -1 -f supabase/rollbacks/0290_google_full_power.down.sql
-- It restores, byte for byte, the five bodies 0290 replaced, as 0241 installed them: atum_private.google_main_agent(uuid,uuid) (md5
-- d0bfab115f3efc7ffe25173ff7093403), atum_private.google_scopes_valid(text[]) (md5
-- 65ba727b37566d994605e87f4fd5f549), atum_private.google_route_state(uuid,uuid) (d651a08517d13ec4e86339e563084699), atum.google_controller_token_prepare(uuid,text,jsonb)
-- (819ff383cc9684388b48f281aaaa7ded) and atum.google_controller_token_confirm(uuid,text,jsonb,bigint) (6a0ca74c7c523db800d306b81eaf1d8e).  The 0241 behaviour returns with them: the
-- seven-scope set, the default-assistant-only Google predicate, the protected `google-protected` route for the default assistant once the owner's connection is ready, and the
-- one-way latch and grant rewrite on the first controller mint.  Nothing else is changed or dropped: 0290 added no object.
-- It refuses (unsafe_0290_rollback) unless every body is exactly 0290's or already 0241's (a repeated rollback is a no-op), so a later
-- change is never silently overwritten; roll that one back first.  It also refuses while a connection exists that holds the full
-- thirteen-scope set: the seven-scope CHECK would reject that row's next update (a token failure, a disconnect).  Disconnect first.
-- Order: this goes BEFORE the rollback of 0241, which drops these functions and refuses once any Google row exists.
begin;
set local lock_timeout = '5s';

do $guard$
declare v_scopes text; v_full boolean;
begin
  v_scopes:=md5((select prosrc from pg_proc where oid = to_regprocedure('atum_private.google_scopes_valid(text[])')));
  -- A missing function reads as null; null is in neither list, so it refuses too.
  if coalesce(v_scopes not in ('cbf6ca8a15d395990f5cb82d0097e427', '65ba727b37566d994605e87f4fd5f549'), true)
    or coalesce(md5((select prosrc from pg_proc where oid = to_regprocedure('atum_private.google_route_state(uuid,uuid)')))
      not in ('84fa122a0dbb9ec3cea28bb914bac89e', 'd651a08517d13ec4e86339e563084699'), true)
    or coalesce(md5((select prosrc from pg_proc where oid = to_regprocedure('atum.google_controller_token_prepare(uuid,text,jsonb)')))
      not in ('b9e632a29f17dbc99f146badfac203e4', '819ff383cc9684388b48f281aaaa7ded'), true)
    or coalesce(md5((select prosrc from pg_proc where oid = to_regprocedure('atum.google_controller_token_confirm(uuid,text,jsonb,bigint)')))
      not in ('d013c43817ea31d16702285996208646', '6a0ca74c7c523db800d306b81eaf1d8e'), true)
    or coalesce(md5((select prosrc from pg_proc where oid = to_regprocedure('atum_private.google_main_agent(uuid,uuid)')))
      not in ('6bb47e4d28c9b3430c0cf25734713ea6', 'd0bfab115f3efc7ffe25173ff7093403'), true) then
    raise exception 'unsafe_0290_rollback: a Google provider body is neither 0290''s nor 0241''s';
  end if;
  if v_scopes = 'cbf6ca8a15d395990f5cb82d0097e427' and exists(select 1 from atum_private.google_connections where state <> 'disconnected') then
    raise exception 'unsafe_0290_rollback: a Google connection holding the full scope set exists; disconnect it first';
  end if;
end $guard$;

-- atum_private.google_main_agent(uuid,uuid), verbatim (0241): the default assistant only.
create or replace function atum_private.google_main_agent(p_owner uuid,p_agent uuid) returns boolean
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

-- atum_private.google_scopes_valid(text[]), verbatim (0241).
create or replace function atum_private.google_scopes_valid(p_scopes text[]) returns boolean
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

-- atum_private.google_route_state(uuid,uuid), verbatim (0241).
create or replace function atum_private.google_route_state(p_owner uuid,p_agent uuid) returns text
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

-- atum.google_controller_token_prepare(uuid,text,jsonb), verbatim (0241).
create or replace function atum.google_controller_token_prepare(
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

-- atum.google_controller_token_confirm(uuid,text,jsonb,bigint), verbatim (0241).
create or replace function atum.google_controller_token_confirm(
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

do $post$
begin
  if md5((select prosrc from pg_proc where oid = to_regprocedure('atum_private.google_scopes_valid(text[])'))) is distinct from '65ba727b37566d994605e87f4fd5f549'
    or md5((select prosrc from pg_proc where oid = to_regprocedure('atum_private.google_route_state(uuid,uuid)'))) is distinct from 'd651a08517d13ec4e86339e563084699'
    or md5((select prosrc from pg_proc where oid = to_regprocedure('atum.google_controller_token_prepare(uuid,text,jsonb)'))) is distinct from '819ff383cc9684388b48f281aaaa7ded'
    or md5((select prosrc from pg_proc where oid = to_regprocedure('atum.google_controller_token_confirm(uuid,text,jsonb,bigint)'))) is distinct from '6a0ca74c7c523db800d306b81eaf1d8e'
    or md5((select prosrc from pg_proc where oid = to_regprocedure('atum_private.google_main_agent(uuid,uuid)'))) is distinct from 'd0bfab115f3efc7ffe25173ff7093403'
  then raise exception '0290 rollback internal: the restored bodies are not 0241''s'; end if;
end $post$;

commit;
