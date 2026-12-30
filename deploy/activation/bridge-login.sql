-- Operator-only login provisioning/rotation; never a migration or service_role credential.
-- Render locally: BRIDGE_PW set in the environment, then:
--   python3 deploy/activation/bridge-password.py --sql-output /private/path/bridge-login.sql
--   supabase db query --linked -f /private/path/bridge-login.sql
-- Only the SCRAM verifier enters SQL. The unrendered template refuses before any write.
-- Exact RPC signatures from the dispatcher, checked against migrations by test_bridge_login_sql.py.
begin;
do $$
declare
  bridge_verifier text := '__BRIDGE_VERIFIER__';
  signature text;
  f regprocedure;
  wanted text[] := array[
    'atum.agent_runtime_credential_check(text)',
    'atum.agent_runtime_credential_renew(text)',
    'atum.agent_runtime_host_account(uuid,uuid,text,uuid,uuid,bigint)',
    'atum.agent_runtime_host_discovery(uuid,uuid,text)',
    'atum.agent_runtime_host_enrollments()',
    'atum.agent_runtime_host_snapshot(uuid,uuid,text)',
    'atum.host_alert_record(uuid,uuid,text,uuid,uuid,text,timestamptz,boolean)',
    'atum.host_bridge_lease(uuid,uuid,text,uuid,uuid,bigint,uuid,text)',
    'atum.host_bridge_start(uuid,uuid,text,uuid,uuid,text,bigint,uuid)',
    'atum.host_bridge_upgrade(uuid,uuid,text,uuid,uuid,bigint,text)',
    'atum.host_bridge_stop(uuid,uuid,text,uuid,uuid,bigint)',
    'atum.host_chatgpt_relay(uuid,uuid,text,uuid,uuid,bigint,uuid,uuid,bigint,boolean,bigint,text)',
    'atum.host_company_brain(uuid,uuid,text,uuid,text,jsonb)',
    'atum.host_drain_ack(uuid,uuid,text,uuid,uuid,text,jsonb,text)',
    'atum.host_drain_poll(uuid,uuid,text,uuid)',
    'atum.host_drain_request(uuid,uuid,jsonb,integer)',
    'atum.host_drain_status(uuid,uuid,text)',
    'atum.host_drive_token_mint(uuid,uuid,text,uuid,uuid,bigint)',
    'atum.host_google_route(uuid,uuid,text,uuid,uuid,bigint,text,text,text,boolean)',
    'atum.host_native_mac_list(uuid,uuid,text,uuid,uuid,bigint)',
    'atum.host_native_mac_publish_key(uuid,uuid,text,uuid,uuid,bigint,text)',
    'atum.host_native_mac_publish_key(uuid,uuid,text,uuid,uuid,bigint,text,text)',
    'atum.host_native_mac_publish_key(uuid,uuid,text,uuid,uuid,bigint,text,text,uuid,integer)',
    'atum.host_model_key_check(uuid,uuid,text,uuid,uuid,bigint)',
    'atum.host_model_selection(uuid,uuid,text,uuid,uuid,bigint)',
    'atum.host_model_selection(uuid,uuid,text,uuid,uuid,bigint,text)',
    'atum.host_owner_notice(uuid,uuid,text,uuid,uuid,text)',
    'atum.host_owner_notice_ack(uuid,uuid,text,uuid,uuid,uuid,text)',
    'atum.host_payment_authority(uuid,uuid,text,uuid,uuid,bigint)',
    'atum.host_payment_authority_commit(uuid,uuid,text)',
    'atum.host_payment_authority_floor(uuid)',
    'atum.company_hire_host_ready(uuid,uuid,text,uuid,uuid,bigint)',
    'atum.host_write_card_soul(uuid,uuid,text,uuid,uuid,bigint,bigint,bigint,text)'];
  allowed oid[] := '{}';
begin
  if bridge_verifier !~ '^SCRAM-SHA-256\$4096:[A-Za-z0-9+/]{22}==\$[A-Za-z0-9+/]{43}=:[A-Za-z0-9+/]{43}=$' then
    raise exception 'BRIDGE_PW client verifier missing or invalid; render with bridge-password.py';
  end if;
  if not exists (select 1 from pg_roles where rolname = 'atum_host_bridge') then
    create role atum_host_bridge login noinherit nosuperuser nocreatedb nocreaterole nobypassrls connection limit 10;
  end if;
  execute format('alter role atum_host_bridge password %L', bridge_verifier);
  grant usage on schema atum to atum_host_bridge;
  foreach signature in array wanted loop
    f := to_regprocedure(signature);
    if f is null then raise exception 'missing bridge function: %', signature; end if;
    if not (select prosecdef from pg_proc where oid = f) then raise exception 'not security definer: %', f; end if;
    if not coalesce((select proconfig @> array['search_path=pg_catalog, pg_temp'] from pg_proc where oid = f), false) then
      raise exception 'unsafe search_path: %', f;
    end if;
    execute format('grant execute on function %s to atum_host_bridge', f);
    if not has_function_privilege('atum_host_bridge', f::oid, 'execute') then
      raise exception 'bridge execute grant missing: %', f;
    end if;
    allowed := array_append(allowed, f::oid);
  end loop;
  -- Older rotations granted this exact receipt RPC. Retire only the bridge's
  -- direct grant in the same transaction as the password and allowlist audit.
  f := to_regprocedure('atum.shell_connection_receipt(uuid,text,text,text,boolean,uuid,text)');
  if f is not null and has_function_privilege('atum_host_bridge', f::oid, 'execute') then
    execute format('revoke execute on function %s from atum_host_bridge', f);
  end if;
  -- PUBLIC must not execute even an intended bridge RPC. Never silently revoke production grants.
  if exists (select 1 from pg_proc p join pg_namespace s on s.oid = p.pronamespace,
    lateral aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
    where s.nspname = 'atum' and a.grantee = 0 and a.privilege_type = 'EXECUTE') then
    raise exception 'PUBLIC executable function in atum';
  end if;
  if exists (select 1 from pg_proc p join pg_namespace s on s.oid = p.pronamespace
    where s.nspname = 'atum' and has_function_privilege('atum_host_bridge', p.oid, 'execute')
      and not (p.oid = any(allowed))) then
    raise exception 'unexpected executable function for atum_host_bridge';
  end if;
end $$;
commit;
