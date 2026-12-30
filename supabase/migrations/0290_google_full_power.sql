-- 0290: full-power Google for every agent the account owns (Claude hotfix reserve 0290-0299).
--
-- Decision (owner, 2026-10-19: "forget safety right now because I'm literally the only user. I want the full power agent, never
-- ever less than Hermes itself in any way"). Atum's main assistant runs in the cloud with the owner's Gmail, Calendar and Drive at
-- Hermes' own scopes, on whatever model the owner chose, with web, browser and MCP, and nothing fenced.
-- Widened (owner, 2026-10-19: "every agent should get the same access", reaffirming 2026-10-10): not only the default assistant but
-- every active agent the account owns mints, the account's main agent, agents the owner creates and Store hires alike. Integrated
-- apps' bots are not agents and stay excluded.
--
-- Evidence. 0241 (H-G provider, merged, NOT applied in production when this was written) is built the other way round: it makes the
-- default assistant's cloud turns SAFER than a normal turn. Four things in it would break or limit the agent the moment the owner
-- connects Google:
--   1. atum_private.google_route_state returns 'eligible' for the default assistant as soon as the owner's connection is `ready`
--      (and 'latched' for ever after). matrix_model_apply_grant and cloud_model_grant_check then project the frozen
--      `google-protected` grant: the saved model choice goes inert and every turn is forced onto an alias the gateway does not serve,
--      so the next dispatch is refused. Connecting Google would silence the assistant.
--   2. atum.google_controller_token_prepare latches the agent one way (a durable row nothing deletes, not even a confirmed
--      disconnect) and rewrites the live invocation's model grant to `google-protected` before it releases the credential.
--   3. atum.google_controller_token_confirm releases the access token only if that rewritten grant and the latch are in place.
--   4. atum_private.google_scopes_valid pins the seven scopes of the limited-use design (read mail, send mail, list calendars,
--      edit events, read Drive). Hermes' own google-workspace skill asks for six scopes beyond them (gmail.modify, calendar, drive,
--      contacts.readonly, spreadsheets, documents), so the agent would be strictly less than Hermes.
--
-- What this replaces (five bodies, each md5-pinned to the 0241 body it replaces; it refuses anything else):
--   * atum_private.google_scopes_valid  -> the exact thirteen-scope set below, in this order. The seven of 0241 come first, unchanged;
--     the six Hermes adds follow. The Shell (apps/shell/src/lib/google-connection-authority.ts GOOGLE_SCOPES) stores and sends this same
--     ordered array; the equality is exact on purpose, so a connection holding any other set is refused at the database.
--   * atum_private.google_route_state   -> always 'none'. The three callers read it (0241's apply_grant, grant_check and
--     google_protect_grant), so with 'none' none of them projects `google-protected` any more: the H-M choice (or `default`) applies
--     exactly as 0226 wrote it. A leftover `google-protected` grant (none exists in production) is answered `revoked`, never honoured.
--   * atum.google_controller_token_prepare  -> the same checks (current controller, owner serialization, active trusted cloud
--     enrollment, active executor, live lease term, the dispatched invocation, the owner's `ready` connection, an agent the account owns)
--     and the same response keys, but it neither latches nor touches the grant. `latchedAt` is the constant 0 (a valid timestamp for the
--     Shell's parser, which requires the key).
--   * atum.google_controller_token_confirm  -> the same recheck after Google's refresh round-trip, without the protected-grant and
--     latched conditions.
--   * atum_private.google_main_agent  -> every active, non-app agent the account owns (0241 also required `is_default`). The name is
--     0241's and stays because 0241's own latch, owner-token and rollback bodies call it; it now means "an agent of this account
--     that may hold Google", and the two controller entry points above and the owner path (google_owner_token_prepare, google_latch)
--     all read it, so they widen together. Ownership is the join itself: the agent's matrix_agents row must belong to p_owner.
-- Kept as they are: the connection and OAuth-operation tables, the owner path (google_owner_token_prepare still records its latch row, which nothing reads for routing
-- any more), google_connection_status (its labels `approvedAgents: ["main"]`, `latchState` and `modelPolicy: google_protected_only` belong to the frozen
-- atum.google-connection/1 pack and no longer mean a route restriction), and every grant and privilege (create or replace keeps them).
--
-- What this does not do. It changes no table, adds no object and moves no row. It does not apply 0241; it requires it. Apply order in
-- production: 0241, then this, in the same window, BEFORE any owner connects (a `ready` connection under 0241 alone is exactly
-- failure 1). It refuses when a connection holding the former seven scopes already exists, because the table CHECK would reject the
-- connection's next update; disconnect it and reconnect. The sealed refresh token never reaches SQL in clear and nothing here
-- changes that.
-- Rollback: supabase/rollbacks/0290_google_full_power.down.sql (restores the five 0241 bodies byte for byte).
begin;

do $guard$
begin
  -- A missing function reads as null, and null differs from every pin, so it refuses too (0241 absent, or 0290 already applied).
  if md5((select prosrc from pg_proc where oid=to_regprocedure('atum_private.google_scopes_valid(text[])')))
        is distinct from '65ba727b37566d994605e87f4fd5f549'
    or md5((select prosrc from pg_proc where oid=to_regprocedure('atum_private.google_route_state(uuid,uuid)')))
        is distinct from 'd651a08517d13ec4e86339e563084699'
    or md5((select prosrc from pg_proc where oid=to_regprocedure('atum.google_controller_token_prepare(uuid,text,jsonb)')))
        is distinct from '819ff383cc9684388b48f281aaaa7ded'
    or md5((select prosrc from pg_proc where oid=to_regprocedure('atum.google_controller_token_confirm(uuid,text,jsonb,bigint)')))
        is distinct from '6a0ca74c7c523db800d306b81eaf1d8e'
    or md5((select prosrc from pg_proc where oid=to_regprocedure('atum_private.google_main_agent(uuid,uuid)')))
        is distinct from 'd0bfab115f3efc7ffe25173ff7093403'
  then raise exception '0290 refused: the 0241 Google provider bodies are not the reviewed ones (0241 missing, changed, or 0290 already applied)'; end if;
  if exists(select 1 from atum_private.google_connections where state<>'disconnected') then
    raise exception '0290 refused: a Google connection holding the former seven scopes exists; disconnect it, apply this, then reconnect';
  end if;
end $guard$;

-- Hermes' google-workspace skill asks for gmail.readonly, gmail.send, gmail.modify, calendar, drive, contacts.readonly, spreadsheets and
-- documents; openid and userinfo.email identify the account. The three narrower scopes of 0241 (calendar.calendarlist.readonly,
-- calendar.events, drive.readonly) stay in the set so the seven of 0241 remain a prefix of it.
create or replace function atum_private.google_scopes_valid(p_scopes text[]) returns boolean
language sql immutable set search_path=pg_catalog,pg_temp as $$
  select p_scopes=array[
    'openid',
    'https://www.googleapis.com/auth/userinfo.email',
    'https://www.googleapis.com/auth/gmail.readonly',
    'https://www.googleapis.com/auth/gmail.send',
    'https://www.googleapis.com/auth/calendar.calendarlist.readonly',
    'https://www.googleapis.com/auth/calendar.events',
    'https://www.googleapis.com/auth/drive.readonly',
    'https://www.googleapis.com/auth/gmail.modify',
    'https://www.googleapis.com/auth/calendar',
    'https://www.googleapis.com/auth/drive',
    'https://www.googleapis.com/auth/contacts.readonly',
    'https://www.googleapis.com/auth/spreadsheets',
    'https://www.googleapis.com/auth/documents']::text[]
$$;

-- No protected route. The three readers of this answer (matrix_model_apply_grant, cloud_model_grant_check, google_protect_grant)
-- treat 'none' as "an ordinary agent", which is what the owner asked for.
create or replace function atum_private.google_route_state(p_owner uuid,p_agent uuid) returns text
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  return 'none';
end;
$$;

-- Who may hold Google: an active agent of this account that is not an integrated app's bot. 0241's body, minus `and a.is_default`.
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
      and a.status='active'
    for share of owner_row,m,agent_row,a;
  return found;
end;
$$;

create or replace function atum.google_controller_token_prepare(
  p_controller uuid,p_credential_digest text,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments; x atum.matrix_executors;
  l atum_private.matrix_executor_leases; i atum.matrix_invocations;
  c atum_private.google_connections;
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
  -- Full power: no latch row, no grant rewrite. latchedAt stays in the response because the Shell's parser requires the key.
  return jsonb_build_object('ownerPrincipal',e.owner,'agentPrincipal',e.agent,
    'revision',c.revision,'refreshCiphertext',c.refresh_ciphertext,
    'keyVersion',c.key_version,'scopes',to_jsonb(c.scopes),
    'latchedAt',0);
end $$;

create or replace function atum.google_controller_token_confirm(
  p_controller uuid,p_credential_digest text,p_input jsonb,p_revision bigint) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments; x atum.matrix_executors;
  l atum_private.matrix_executor_leases; i atum.matrix_invocations;
  c atum_private.google_connections;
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
  return e.id is not null and e.kind='cloud' and e.state='active' and e.trust='trusted'
    and x.id is not null and x.state='active' and x.expires_at>clock_timestamp()
    and l.agent is not null and i.fence is not null and c.owner is not null
    and atum_private.google_main_agent(e.owner,e.agent);
end $$;

do $post$
begin
  if md5((select prosrc from pg_proc where oid=to_regprocedure('atum_private.google_scopes_valid(text[])')))
        is distinct from 'cbf6ca8a15d395990f5cb82d0097e427'
    or md5((select prosrc from pg_proc where oid=to_regprocedure('atum_private.google_route_state(uuid,uuid)')))
        is distinct from '84fa122a0dbb9ec3cea28bb914bac89e'
    or md5((select prosrc from pg_proc where oid=to_regprocedure('atum.google_controller_token_prepare(uuid,text,jsonb)')))
        is distinct from 'b9e632a29f17dbc99f146badfac203e4'
    or md5((select prosrc from pg_proc where oid=to_regprocedure('atum.google_controller_token_confirm(uuid,text,jsonb,bigint)')))
        is distinct from 'd013c43817ea31d16702285996208646'
    or md5((select prosrc from pg_proc where oid=to_regprocedure('atum_private.google_main_agent(uuid,uuid)')))
        is distinct from '6bb47e4d28c9b3430c0cf25734713ea6'
  then raise exception '0290 internal: the Google provider bodies are not the reviewed ones'; end if;
end $post$;

-- Privileges are those of the functions replaced (create or replace keeps them): service_role executes the two controller entry
-- points; no API role executes google_scopes_valid or google_route_state.
commit;
