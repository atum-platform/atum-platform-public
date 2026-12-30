\set ON_ERROR_STOP on
-- 0637: Payment Authority Contract v1 — Wave P1 SQL foundation.
-- Covers SQL-01..SQL-24, SQL-28..SQL-31, SQL-33, SQL-35, SQL-36, SQL-38..SQL-41,
-- SQL-43 (READ COMMITTED refusal), and SQL-44. Real multi-session concurrency
-- proofs (SQL-30 10-way commit, SQL-32 concurrent commit vs rollback, SQL-37,
-- SQL-42 incl. 0604/0384 occurrence race, SQL-43 snapshot race, SQL-45) run
-- in scripts/verify-payment-authority-p1-native.py against disposable PG 17.11.
-- P1b optional ledger proof (SQL-25..SQL-27) is deferred to slice P1b.

-- SQL-43 (part 1): READ COMMITTED calls refuse before any write (no DB state touched).
do $$
declare v_state text; v_msg text;
begin
  begin
    perform atum.host_payment_authority(
      gen_random_uuid(), gen_random_uuid(), repeat('a', 64),
      gen_random_uuid(), gen_random_uuid(), 1
    );
    perform set_config('t0637.rc_decision', 'no error', false);
  exception when others then
    get stacked diagnostics v_state = returned_sqlstate, v_msg = message_text;
    perform set_config('t0637.rc_decision', v_state || '/' || v_msg, false);
  end;

  begin
    perform atum.host_key_release(
      gen_random_uuid(), gen_random_uuid(), repeat('a', 64),
      gen_random_uuid(), gen_random_uuid(), 1, 'chat', null
    );
    perform set_config('t0637.rc_release', 'no error', false);
  exception when others then
    get stacked diagnostics v_state = returned_sqlstate, v_msg = message_text;
    perform set_config('t0637.rc_release', v_state || '/' || v_msg, false);
  end;
end $$;

begin isolation level repeatable read;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(113);

-- =========================================================================
-- SQL-03: Migration leaves affirmation table empty and policy unarmed.
-- =========================================================================
select is(
  (select count(*)::int from atum_private.agent_managed_selections),
  0,
  'SQL-03: agent_managed_selections starts empty'
);
select is(
  (select cleanup_armed from atum_private.payment_authority_policy where singleton),
  false,
  'SQL-03: payment_authority_policy starts unarmed'
);

-- =========================================================================
-- SQL-01: Objects exist, RLS enabled, zero client/service table grants, triggers wired.
-- =========================================================================
select ok(
  (select bool_and(c.relrowsecurity)
   from pg_class c join pg_namespace n on n.oid = c.relnamespace
   where n.nspname = 'atum_private'
     and c.relname in ('agent_managed_selections', 'payment_authority_policy'))
  and (select count(*) from pg_class c join pg_namespace n on n.oid = c.relnamespace
       where n.nspname = 'atum_private'
         and c.relname in ('agent_managed_selections', 'payment_authority_policy')) = 2,
  'SQL-01: new tables exist with RLS enabled'
);
select ok(
  not has_table_privilege('anon', 'atum_private.agent_managed_selections', 'SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('authenticated', 'atum_private.agent_managed_selections', 'SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('service_role', 'atum_private.agent_managed_selections', 'SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('anon', 'atum_private.payment_authority_policy', 'SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('authenticated', 'atum_private.payment_authority_policy', 'SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('service_role', 'atum_private.payment_authority_policy', 'SELECT,INSERT,UPDATE,DELETE')
  and not exists (
    select 1 from pg_class c join pg_namespace n on n.oid = c.relnamespace,
      aclexplode(coalesce(c.relacl, acldefault('r', c.relowner))) x
    where n.nspname = 'atum_private'
      and c.relname in ('agent_managed_selections', 'payment_authority_policy')
      and x.grantee = 0
  ),
  'SQL-01: zero table grants to public/anon/authenticated/service_role'
);
select ok(
  exists (
    select 1 from information_schema.columns
    where table_schema = 'atum_private'
      and table_name = 'agent_runtime_hosts'
      and column_name = 'payment_authority_profile'
  )
  and exists (
    select 1 from pg_constraint
    where conrelid = 'atum_private.agent_managed_selections'::regclass
      and contype = 'f'
      and confrelid = 'atum_private.matrix_model_destination_state'::regclass
      and confdeltype = 'c'
  ),
  'SQL-01: host profile column and CASCADE FK to matrix_model_destination_state exist'
);
select ok(
  (select pg_get_triggerdef(t.oid) like '%WHEN ((new.work_selection IS NULL))%'
   from pg_trigger t where t.tgrelid = 'atum_private.matrix_model_choices'::regclass
     and t.tgname = 'matrix_subscription_choice_clear')
  and (select pg_get_triggerdef(t.oid) like '%WHEN ((new.work_selection IS NULL))%'
   from pg_trigger t where t.tgrelid = 'atum_private.matrix_model_choices'::regclass
     and t.tgname = 'matrix_atum_choice_clear_chatgpt')
  and exists (select 1 from pg_trigger where tgrelid = 'atum_private.matrix_subscription_model_choices'::regclass
     and tgname = 'agent_managed_selection_withdraw_subscription')
  and exists (select 1 from pg_trigger where tgrelid = 'atum_private.matrix_chatgpt_model_choices'::regclass
     and tgname = 'agent_managed_selection_withdraw_chatgpt')
  and exists (select 1 from pg_trigger where tgrelid = 'atum_private.matrix_model_choices'::regclass
     and tgname = 'agent_managed_selection_withdraw_choice_update')
  and exists (select 1 from pg_trigger where tgrelid = 'atum_private.matrix_model_choices'::regclass
     and tgname = 'agent_managed_selection_withdraw_choice_delete'),
  'SQL-01: Work-safe WHEN clauses and all withdraw triggers exist'
);

-- =========================================================================
-- SQL-02: Function security attributes, ACLs, client denials, closed inputs.
-- =========================================================================
select ok(
  (select bool_and(p.prosecdef and p.proconfig = array['search_path=pg_catalog, pg_temp'])
     and count(*) = 10
   from pg_proc p
   where p.oid in (
     to_regprocedure('atum_private.agent_managed_selection_affirm(uuid,uuid,text,text,uuid,text)'),
     to_regprocedure('atum_private.agent_managed_selection_withdraw_route()'),
     to_regprocedure('atum_private.agent_managed_selection_withdraw_choice()'),
     to_regprocedure('atum_private.host_payment_authority_core(uuid,uuid,text,uuid,uuid,bigint)'),
     to_regprocedure('atum.agent_managed_selection_withdraw(uuid,uuid,jsonb)'),
     to_regprocedure('atum.host_payment_authority(uuid,uuid,text,uuid,uuid,bigint)'),
     to_regprocedure('atum.host_key_release(uuid,uuid,text,uuid,uuid,bigint,text,text)'),
     to_regprocedure('atum.host_payment_authority_commit(uuid,uuid,text)'),
     to_regprocedure('atum.host_payment_authority_floor(uuid)'),
     to_regprocedure('atum.payment_authority_arm()')
   )),
  'SQL-02: all 10 new functions are security definer with pinned search_path'
);
select ok(
  not exists (
    select 1 from pg_proc p, aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) x
    where p.oid in (
      to_regprocedure('atum_private.agent_managed_selection_affirm(uuid,uuid,text,text,uuid,text)'),
      to_regprocedure('atum_private.agent_managed_selection_withdraw_route()'),
      to_regprocedure('atum_private.agent_managed_selection_withdraw_choice()'),
      to_regprocedure('atum_private.host_payment_authority_core(uuid,uuid,text,uuid,uuid,bigint)'),
      to_regprocedure('atum.agent_managed_selection_withdraw(uuid,uuid,jsonb)'),
      to_regprocedure('atum.host_payment_authority(uuid,uuid,text,uuid,uuid,bigint)'),
      to_regprocedure('atum.host_key_release(uuid,uuid,text,uuid,uuid,bigint,text,text)'),
      to_regprocedure('atum.host_payment_authority_commit(uuid,uuid,text)'),
      to_regprocedure('atum.host_payment_authority_floor(uuid)'),
      to_regprocedure('atum.payment_authority_arm()')
    ) and x.grantee = 0
  )
  and not has_function_privilege('service_role', 'atum_private.agent_managed_selection_affirm(uuid,uuid,text,text,uuid,text)', 'EXECUTE')
  and not has_function_privilege('service_role', 'atum_private.host_payment_authority_core(uuid,uuid,text,uuid,uuid,bigint)', 'EXECUTE')
  and has_function_privilege('service_role', 'atum.agent_managed_selection_withdraw(uuid,uuid,jsonb)', 'EXECUTE')
  and has_function_privilege('service_role', 'atum.host_payment_authority(uuid,uuid,text,uuid,uuid,bigint)', 'EXECUTE')
  and has_function_privilege('service_role', 'atum.host_key_release(uuid,uuid,text,uuid,uuid,bigint,text,text)', 'EXECUTE')
  and has_function_privilege('service_role', 'atum.host_payment_authority_commit(uuid,uuid,text)', 'EXECUTE')
  and has_function_privilege('service_role', 'atum.host_payment_authority_floor(uuid)', 'EXECUTE')
  and has_function_privilege('service_role', 'atum.payment_authority_arm()', 'EXECUTE'),
  'SQL-02: zero PUBLIC execute; private helpers private; public RPCs granted to service_role'
);

create function pg_temp.err_code(p_sql text) returns text language plpgsql as $$
declare v_state text; v_msg text;
begin
  execute p_sql;
  return 'no error';
exception when others then
  get stacked diagnostics v_state = returned_sqlstate, v_msg = message_text;
  return v_state || '/' || v_msg;
end $$;

do $$
declare r text; fn text; v_state text; all_denied boolean := true;
begin
  foreach r in array array['anon', 'authenticated'] loop
    execute format('set local role %I', r);
    foreach fn in array array[
      'select atum.host_payment_authority(null,null,null,null,null,null)',
      'select atum.host_key_release(null,null,null,null,null,null,null,null)',
      'select atum.host_payment_authority_commit(null,null,null)',
      'select atum.host_payment_authority_floor(null)',
      'select atum.payment_authority_arm()',
      'select atum.agent_managed_selection_withdraw(null,null,null)'
    ] loop
      begin
        execute fn;
        all_denied := false;
      exception when insufficient_privilege then
        null;
      when others then
        all_denied := false;
      end;
    end loop;
    reset role;
  end loop;
  perform set_config('t0637.client_denied', all_denied::text, true);
end $$;
select is(current_setting('t0637.client_denied'), 'true', 'SQL-02: anon and authenticated denied execute on all 6 public RPCs');

select is(
  pg_temp.err_code($$select atum.agent_managed_selection_withdraw(
    gen_random_uuid(), gen_random_uuid(),
    jsonb_build_object('profile','atum.payment-authority/1','requestId',gen_random_uuid(),'expectedRevision',0,'extra',1)
  )$$),
  'P0001/matrix_invalid',
  'SQL-02: withdraw rejects extra input fields'
);
select is(
  pg_temp.err_code($$select atum.host_key_release(
    gen_random_uuid(), gen_random_uuid(), repeat('a',64),
    gen_random_uuid(), gen_random_uuid(), 1, 'video', repeat('b',64)
  )$$),
  'P0001/runtime_invalid',
  'SQL-02: host_key_release rejects decisionId on video purpose'
);
select is(
  pg_temp.err_code($$select atum.host_key_release(
    gen_random_uuid(), gen_random_uuid(), repeat('a',64),
    gen_random_uuid(), gen_random_uuid(), 1, 'chat', 'not-hex'
  )$$),
  'P0001/runtime_invalid',
  'SQL-02: host_key_release rejects malformed decisionId'
);

-- =========================================================================
-- SQL-29: Unchanged guarded functions keep exact §1.1 md5s.
-- =========================================================================
select ok(
  (select md5(prosrc) from pg_proc where oid = to_regprocedure('atum.matrix_model_choice_write(uuid,uuid,jsonb)'))
    = '83a2a5b00f0078d38fbcad9e4bfd6276'
  and (select md5(prosrc) from pg_proc where oid = to_regprocedure('atum.host_model_key_check(uuid,uuid,text,uuid,uuid,bigint)'))
    = '45ab0b9e75766de5d0acb21e0a4ca5b3'
  and (select md5(prosrc) from pg_proc where oid = to_regprocedure('atum.host_model_selection(uuid,uuid,text,uuid,uuid,bigint)'))
    = '6dfa6690e00ff6b608ed66b6f101a3a6'
  and (select md5(prosrc) from pg_proc where oid = to_regprocedure('atum.host_model_selection(uuid,uuid,text,uuid,uuid,bigint,text)'))
    = '6391527ffab8711296e075354a7b9eb9',
  'SQL-29: unchanged functions keep exact §1.1 md5 hashes'
);

-- =========================================================================
-- SQL-43 (part 1): READ COMMITTED refused on decision and release.
-- =========================================================================
select is(current_setting('t0637.rc_decision'), '25001/payment_authority_isolation_required',
  'SQL-43: host_payment_authority refuses READ COMMITTED');
select is(current_setting('t0637.rc_release'), '25001/payment_authority_isolation_required',
  'SQL-43: host_key_release refuses READ COMMITTED');

-- =========================================================================
-- Synthetic Fixtures (all rolled back at end of test transaction)
-- =========================================================================
insert into atum_private.cloud_disclosures(kind, version, active)
  values ('cloud', 1, true)
  on conflict (kind) do update set version = 1, active = true;
insert into atum_private.cloud_dispatch_policy(model_ceiling_micro_protons, compute_seconds, aliases)
  values (600, 60, '["nguyet-thuc","nhat-thuc","default"]')
  on conflict (singleton) do update set active = true,
    aliases = case
      when atum_private.cloud_dispatch_policy.aliases @> '["nguyet-thuc","nhat-thuc"]'::jsonb
        then atum_private.cloud_dispatch_policy.aliases
      else atum_private.cloud_dispatch_policy.aliases || '["nguyet-thuc","nhat-thuc"]'::jsonb
    end;
insert into atum_private.cloud_controllers(id, active, capacity)
  values ('63700000-0000-4000-8000-000000000010', true, 20)
  on conflict (id) do nothing;

select set_config('p.comp1', '63700000-0000-4000-8000-000000000001', true);
select set_config('p.inc1',  '63700000-0000-4000-8000-000000000002', true);
select set_config('p.dig1',  repeat('a', 64), true);
select set_config('p.comp2', '63700000-0000-4000-8000-000000000003', true);
select set_config('p.inc2',  '63700000-0000-4000-8000-000000000004', true);
select set_config('p.dig2',  repeat('b', 64), true);
select set_config('p.policy', (select policy_digest from atum_private.matrix_model_policy where singleton), true);
select set_config('p.cipher1', 'v1.' || repeat('A', 16) || '.' || repeat('B', 22) || '.' || repeat('C', 32), true);
select set_config('p.cipher2', 'v1.' || repeat('D', 16) || '.' || repeat('E', 22) || '.' || repeat('F', 32), true);
select set_config('p.og_model', (select model from atum_private.provider_connection_models where provider = 'opencode_go' and active order by sort_order, model limit 1), true);
select set_config('p.og_effort', (select case when efforts = '[]'::jsonb then 'medium' else efforts->>0 end from atum_private.provider_connection_models where provider = 'opencode_go' and model = current_setting('p.og_model')), true);
select set_config('p.free_model', 'nvidia/nemotron-3-ultra-550b-a55b:free', true);

select atum.agent_runtime_host_register(current_setting('p.comp1')::uuid, current_setting('p.inc1')::uuid, current_setting('p.dig1'));
select atum.agent_runtime_host_register(current_setting('p.comp2')::uuid, current_setting('p.inc2')::uuid, current_setting('p.dig2'));

-- Helper to create a funded, consented owner + active Hermes agent.
create function pg_temp.make_owner(p_tag text) returns uuid language plpgsql as $$
declare v_owner uuid;
begin
  v_owner := (atum.matrix_resolve_principal('https://pa0637.test', p_tag)->>'principal')::uuid;
  insert into atum_private.cloud_consent_epochs(owner, kind, disclosure_version)
    values (v_owner, 'cloud', 1)
    on conflict do nothing;
  return v_owner;
end $$;

create function pg_temp.make_agent(
  p_owner uuid, p_tag text, p_default boolean default true,
  p_comp uuid default current_setting('p.comp1')::uuid,
  p_inc uuid default current_setting('p.inc1')::uuid
) returns uuid language plpgsql as $$
declare v_agent uuid; v_exec uuid := gen_random_uuid();
begin
  if p_default then
    v_agent := atum.matrix_assign_agent(p_owner, 'https://pa0637.test', p_tag, '@' || lower(p_tag) || ':pa0637.test');
  else
    v_agent := gen_random_uuid();
    insert into atum.principals(id, kind) values (v_agent, 'agent');
    insert into atum.matrix_agents(owner, principal, issuer, mas_user, matrix_user)
      values (p_owner, v_agent, 'https://pa0637.test', p_tag, '@' || lower(p_tag) || ':pa0637.test');
    insert into atum.assistants(owner_principal, principal, identity_id, display_name, is_default)
      values (p_owner, v_agent, gen_random_uuid(), p_tag, false);
  end if;
  insert into atum.matrix_executors(id, owner, agent, device, operation_id, state, kind)
    values (v_exec, p_owner, v_agent, 'DEV-' || p_tag, gen_random_uuid(), 'active', 'cloud');
  insert into atum_private.cloud_enrollments(owner, agent, kind, executor, controller, request_id, request_hash, disclosure_version, state, trust)
    values (p_owner, v_agent, 'cloud', v_exec, '63700000-0000-4000-8000-000000000010', gen_random_uuid(), repeat('e', 64), 1, 'active', 'trusted');
  insert into atum_private.agent_runtime(agent, owner, runtime, generation, computer, incarnation, image, home_root, credential_binding)
    values (v_agent, p_owner, 'hermes', 1, p_comp, p_inc, 'hermes:test', '/agents/' || p_tag, 'opaque');
  return v_agent;
end $$;

create function pg_temp.decide(
  p_owner uuid, p_agent uuid, p_gen bigint default 1,
  p_comp uuid default current_setting('p.comp1')::uuid,
  p_inc uuid default current_setting('p.inc1')::uuid,
  p_dig text default current_setting('p.dig1')
) returns jsonb language sql as $$
  select atum.host_payment_authority(p_comp, p_inc, p_dig, p_owner, p_agent, p_gen)
$$;

create function pg_temp.dest_write(
  p_owner uuid, p_agent uuid, p_profile text, p_req uuid, p_rev bigint,
  p_src text, p_model text, p_effort text, p_dest text default 'cloud'
) returns jsonb language sql as $$
  select atum.matrix_model_destination_write(
    p_owner, p_agent,
    jsonb_build_object(
      'profile', p_profile,
      'requestId', p_req,
      'expectedRevision', p_rev,
      'policyDigest', current_setting('p.policy'),
      'choice', jsonb_build_object(
        'destination', p_dest, 'source', p_src, 'model', p_model, 'effort', p_effort
      )
    )
  )
$$;

select set_config('p.o1', pg_temp.make_owner('PA-O1')::text, true);
select set_config('p.a1', pg_temp.make_agent(current_setting('p.o1')::uuid, 'PA-A1', true)::text, true);
select set_config('p.a2', pg_temp.make_agent(current_setting('p.o1')::uuid, 'PA-A2', false)::text, true);
select set_config('p.o2', pg_temp.make_owner('PA-O2')::text, true);
select set_config('p.b1', pg_temp.make_agent(current_setting('p.o2')::uuid, 'PA-B1', true)::text, true);

-- =========================================================================
-- SQL-04: No managed row -> selection_required.
-- =========================================================================
select set_config('p.d', pg_temp.decide(current_setting('p.o1')::uuid, current_setting('p.a1')::uuid)::text, true);
select is(
  current_setting('p.d')::jsonb->>'route' || '/' || (current_setting('p.d')::jsonb->>'decision')
    || '/' || (current_setting('p.d')::jsonb->>'reason') || '/' || (current_setting('p.d')::jsonb->>'provenance')
    || '/' || (current_setting('p.d')::jsonb->>'managedKey'),
  'managed/denied/selection_required/none/false',
  'SQL-04: no managed row returns selection_required'
);
select is(
  (select array_agg(k order by k) from jsonb_object_keys(current_setting('p.d')::jsonb) k),
  array['binding','cleanupArmed','decision','decisionId','grant','grantKey','managedKey','profile','provenance','reason','route','selection','selectionRevision','ttlSeconds'],
  'SQL-04: decision answer conforms to exact 14-key closed schema'
);

-- =========================================================================
-- SQL-05: Pre-v1 managed row with no affirmation -> provenance_unknown.
-- =========================================================================
insert into atum_private.matrix_model_choices(owner, agent, revision, model, effort, policy_digest)
  values (current_setting('p.o1')::uuid, current_setting('p.a1')::uuid, 1, 'nguyet-thuc', 'medium', current_setting('p.policy'));
select set_config('p.d', pg_temp.decide(current_setting('p.o1')::uuid, current_setting('p.a1')::uuid)::text, true);
select is(
  current_setting('p.d')::jsonb->>'reason' || '/' || (current_setting('p.d')::jsonb->>'provenance')
    || '/' || (current_setting('p.d')::jsonb->>'managedKey'),
  'provenance_unknown/unknown/false',
  'SQL-05: managed row without affirmation returns provenance_unknown'
);

-- =========================================================================
-- SQL-06: Destination write cloud + atum for profiles 1.3, 1.4, 1.5 -> active & authorized.
-- =========================================================================
select set_config('p.req13', gen_random_uuid()::text, true);
select pg_temp.dest_write(current_setting('p.o1')::uuid, current_setting('p.a1')::uuid, 'atum.model-choice/1.3', current_setting('p.req13')::uuid, 1, 'atum', 'nguyet-thuc', 'medium');
select set_config('p.d', pg_temp.decide(current_setting('p.o1')::uuid, current_setting('p.a1')::uuid)::text, true);
select is(
  current_setting('p.d')::jsonb->>'decision' || '/' || (current_setting('p.d')::jsonb->>'provenance')
    || '/' || (current_setting('p.d')::jsonb->>'managedKey')
    || '/' || (current_setting('p.d')::jsonb#>>'{grant,kind}')
    || '/' || (current_setting('p.d')::jsonb#>>'{grant,revision}'),
  'authorized/affirmed/true/managed_selection/1',
  'SQL-06: profile 1.3 cloud atum write affirms and authorizes'
);

select set_config('p.req14', gen_random_uuid()::text, true);
select pg_temp.dest_write(current_setting('p.o1')::uuid, current_setting('p.a1')::uuid, 'atum.model-choice/1.4', current_setting('p.req14')::uuid, 2, 'atum', 'nhat-thuc', 'medium');
select set_config('p.d', pg_temp.decide(current_setting('p.o1')::uuid, current_setting('p.a1')::uuid)::text, true);
select is(
  current_setting('p.d')::jsonb->>'decision' || '/' || (current_setting('p.d')::jsonb#>>'{selection,model}')
    || '/' || (current_setting('p.d')::jsonb->>'managedKey'),
  'authorized/nhat-thuc/true',
  'SQL-06: profile 1.4 cloud atum write affirms and authorizes'
);

select set_config('p.req15', gen_random_uuid()::text, true);
select pg_temp.dest_write(current_setting('p.o1')::uuid, current_setting('p.a1')::uuid, 'atum.model-choice/1.5', current_setting('p.req15')::uuid, 3, 'atum', 'nguyet-thuc', 'medium');
select set_config('p.d', pg_temp.decide(current_setting('p.o1')::uuid, current_setting('p.a1')::uuid)::text, true);
select is(
  current_setting('p.d')::jsonb->>'decision' || '/' || (current_setting('p.d')::jsonb#>>'{selection,model}')
    || '/' || (select source from atum_private.agent_managed_selections where owner = current_setting('p.o1')::uuid and agent = current_setting('p.a1')::uuid),
  'authorized/nguyet-thuc/owner_choice',
  'SQL-06: profile 1.5 cloud atum write affirms with source owner_choice'
);

-- =========================================================================
-- SQL-22: Two agents of one owner are independent (a1 affirmed, a2 still selection_required).
-- =========================================================================
select is(
  pg_temp.decide(current_setting('p.o1')::uuid, current_setting('p.a2')::uuid)->>'reason',
  'selection_required',
  'SQL-22: sibling agent a2 remains selection_required while a1 is affirmed'
);

-- =========================================================================
-- SQL-07, SQL-08, SQL-09, SQL-38: Plan choice withdraws affirmation; erase resurfaces denied.
-- =========================================================================
select atum.provider_connection_connect(current_setting('p.o1')::uuid, jsonb_build_object(
  'profile', 'atum.provider-connections/1', 'provider', 'opencode_go',
  'requestId', gen_random_uuid(), 'secretCiphertext', current_setting('p.cipher1'), 'keyVersion', 1
));
select set_config('p.rev_before_plan', (select revision::text from atum_private.matrix_model_destination_state where owner = current_setting('p.o1')::uuid and agent = current_setting('p.a1')::uuid), true);
select pg_temp.dest_write(current_setting('p.o1')::uuid, current_setting('p.a1')::uuid, 'atum.model-choice/1.4', gen_random_uuid(), current_setting('p.rev_before_plan')::bigint, 'opencode_go', current_setting('p.og_model'), current_setting('p.og_effort'));

select set_config('p.d', pg_temp.decide(current_setting('p.o1')::uuid, current_setting('p.a1')::uuid)::text, true);
select is(
  current_setting('p.d')::jsonb->>'route' || '/' || (current_setting('p.d')::jsonb->>'decision')
    || '/' || (current_setting('p.d')::jsonb->>'managedKey')
    || '/' || (current_setting('p.d')::jsonb#>>'{grant,kind}')
    || '/' || (select state || ':' || withdrawn_reason from atum_private.agent_managed_selections where owner = current_setting('p.o1')::uuid and agent = current_setting('p.a1')::uuid),
  'plan/authorized/false/plan/withdrawn:route_changed',
  'SQL-07: plan choice withdraws affirmation (route_changed) and authorizes plan route'
);
select ok(
  (current_setting('p.d')::jsonb#>>'{grant,epoch}')::bigint > 1000000000000000,
  'SQL-07: plan grant carries microsecond epoch'
);

-- SQL-38 (part 1): delayed fenced write from pre-plan revision conflicts.
select is(
  pg_temp.dest_write(current_setting('p.o1')::uuid, current_setting('p.a1')::uuid, 'atum.model-choice/1.4', gen_random_uuid(), current_setting('p.rev_before_plan')::bigint, 'atum', 'nguyet-thuc', 'medium')#>>'{_modelChoiceError,reason}',
  'revision_conflict',
  'SQL-38: delayed fenced write after plan selection returns revision_conflict'
);

-- Put a2 on plan with NO earlier managed row (for SQL-09).
select pg_temp.dest_write(current_setting('p.o1')::uuid, current_setting('p.a2')::uuid, 'atum.model-choice/1.4', gen_random_uuid(), 0, 'opencode_go', current_setting('p.og_model'), current_setting('p.og_effort'));
select is(
  pg_temp.decide(current_setting('p.o1')::uuid, current_setting('p.a2')::uuid)->>'route',
  'plan',
  'SQL-09 prep: a2 authorized on plan with no managed row'
);

-- Erase provider connection -> SQL-08 (a1 resurfaces withdrawn) and SQL-09 (a2 selection_required).
select atum.provider_connection_erase(current_setting('p.o1')::uuid);
select is(
  pg_temp.decide(current_setting('p.o1')::uuid, current_setting('p.a1')::uuid)->>'reason',
  'selection_withdrawn',
  'SQL-08: erasing plan after earlier managed choice returns selection_withdrawn'
);
select is(
  pg_temp.decide(current_setting('p.o1')::uuid, current_setting('p.a2')::uuid)->>'reason',
  'selection_required',
  'SQL-09: erasing plan with no managed row returns selection_required'
);

-- =========================================================================
-- SQL-15, SQL-16, SQL-39: Re-select same managed model while on plan; switch model; clear ChatGPT.
-- =========================================================================
select atum.provider_connection_connect(current_setting('p.o1')::uuid, jsonb_build_object(
  'profile', 'atum.provider-connections/1', 'provider', 'opencode_go',
  'requestId', gen_random_uuid(), 'secretCiphertext', current_setting('p.cipher1'), 'keyVersion', 1
));
select set_config('p.r', (select revision::text from atum_private.matrix_model_destination_state where owner = current_setting('p.o1')::uuid and agent = current_setting('p.a1')::uuid), true);
select pg_temp.dest_write(current_setting('p.o1')::uuid, current_setting('p.a1')::uuid, 'atum.model-choice/1.4', gen_random_uuid(), current_setting('p.r')::bigint, 'opencode_go', current_setting('p.og_model'), current_setting('p.og_effort'));
select set_config('p.aff_rev_before', (select revision::text from atum_private.agent_managed_selections where owner = current_setting('p.o1')::uuid and agent = current_setting('p.a1')::uuid), true);
select set_config('p.r', (select revision::text from atum_private.matrix_model_destination_state where owner = current_setting('p.o1')::uuid and agent = current_setting('p.a1')::uuid), true);
-- Re-select SAME managed model (nguyet-thuc / medium) while on plan.
select set_config('p.req_affirm', gen_random_uuid()::text, true);
select pg_temp.dest_write(current_setting('p.o1')::uuid, current_setting('p.a1')::uuid, 'atum.model-choice/1.4', current_setting('p.req_affirm')::uuid, current_setting('p.r')::bigint, 'atum', 'nguyet-thuc', 'medium');
select is(
  (select exists(select 1 from atum_private.matrix_subscription_model_choices where owner = current_setting('p.o1')::uuid and agent = current_setting('p.a1')::uuid))::text
    || '/' || (select state || ':' || (revision = current_setting('p.aff_rev_before')::bigint + 1)::text from atum_private.agent_managed_selections where owner = current_setting('p.o1')::uuid and agent = current_setting('p.a1')::uuid),
  'false/active:true',
  'SQL-15 & SQL-39: re-selecting same managed model clears plan and reactivates with revision +1'
);

-- SQL-16: Select a different managed model -> new grantKey.
select set_config('p.gk1', pg_temp.decide(current_setting('p.o1')::uuid, current_setting('p.a1')::uuid)->>'grantKey', true);
select set_config('p.r', (select revision::text from atum_private.matrix_model_destination_state where owner = current_setting('p.o1')::uuid and agent = current_setting('p.a1')::uuid), true);
select pg_temp.dest_write(current_setting('p.o1')::uuid, current_setting('p.a1')::uuid, 'atum.model-choice/1.4', gen_random_uuid(), current_setting('p.r')::bigint, 'atum', 'nhat-thuc', 'medium');
select set_config('p.gk2', pg_temp.decide(current_setting('p.o1')::uuid, current_setting('p.a1')::uuid)->>'grantKey', true);
select ok(
  current_setting('p.gk1') <> current_setting('p.gk2')
  and pg_temp.decide(current_setting('p.o1')::uuid, current_setting('p.a1')::uuid)->>'decision' = 'authorized',
  'SQL-16: selecting a different managed model produces a new grantKey'
);

-- SQL-39 (ChatGPT part) & SQL-13 (chatgpt_persist_atum_selection).
insert into atum_private.device_services(device_service_id, owner_principal, display_name, os_version,
    identity_key_spki, identity_key_id, approval_key_spki, approval_key_id, matrix_user_id, matrix_device_id,
    matrix_fingerprint, enrollment_epoch, scopes, pinned_controller_keys, state, created_at, revoked_at)
  values (
    '63700000-0000-4000-8000-000000000099', current_setting('p.o1')::uuid, 'Mac 637', '26.6.2',
    decode(repeat('51', 91), 'hex'), atum_private.key_id(decode(repeat('51', 91), 'hex')),
    decode(repeat('52', 91), 'hex'), atum_private.key_id(decode(repeat('52', 91), 'hex')),
    '@o1:pa0637.test', 'MAC637', 'aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho',
    1, array['terminal'], array['test-controller'], 'active', clock_timestamp(), null
  );
select atum.chatgpt_relay_enable(current_setting('p.o1')::uuid, jsonb_build_object(
  'profile', 'atum.chatgpt-relay/1', 'requestId', gen_random_uuid(),
  'deviceServiceId', '63700000-0000-4000-8000-000000000099',
  'models', jsonb_build_array(jsonb_build_object(
    'id', 'gpt-5.6-luna', 'displayName', 'GPT-5.6 Luna', 'efforts', '["low","medium","high"]'::jsonb,
    'defaultEffort', 'medium', 'contextBudget', 196608, 'outputBudget', 16384
  ))
));
select set_config('p.r', (select revision::text from atum_private.matrix_model_destination_state where owner = current_setting('p.o1')::uuid and agent = current_setting('p.a1')::uuid), true);
select pg_temp.dest_write(current_setting('p.o1')::uuid, current_setting('p.a1')::uuid, 'atum.model-choice/1.5', gen_random_uuid(), current_setting('p.r')::bigint, 'chatgpt_plan', 'gpt-5.6-luna', 'medium');
select is(
  pg_temp.decide(current_setting('p.o1')::uuid, current_setting('p.a1')::uuid)->>'route'
    || '/' || (pg_temp.decide(current_setting('p.o1')::uuid, current_setting('p.a1')::uuid)->>'reason'),
  'unsupported/route_unsupported',
  'SQL-39 prep: chatgpt_plan returns unsupported/route_unsupported and withdraws affirmation'
);
select set_config('p.r', (select revision::text from atum_private.matrix_model_destination_state where owner = current_setting('p.o1')::uuid and agent = current_setting('p.a1')::uuid), true);
select pg_temp.dest_write(current_setting('p.o1')::uuid, current_setting('p.a1')::uuid, 'atum.model-choice/1.4', gen_random_uuid(), current_setting('p.r')::bigint, 'atum', 'nguyet-thuc', 'medium');
select is(
  (select count(*)::int from atum_private.matrix_chatgpt_model_choices where owner = current_setting('p.o1')::uuid and agent = current_setting('p.a1')::uuid),
  0,
  'SQL-39: explicit managed write clears ChatGPT choice row'
);

-- SQL-13: chatgpt_persist_atum_selection on a2 (no managed row) creates no affirmation.
select set_config('p.r2', (select revision::text from atum_private.matrix_model_destination_state where owner = current_setting('p.o1')::uuid and agent = current_setting('p.a2')::uuid), true);
select pg_temp.dest_write(current_setting('p.o1')::uuid, current_setting('p.a2')::uuid, 'atum.model-choice/1.5', gen_random_uuid(), current_setting('p.r2')::bigint, 'chatgpt_plan', 'gpt-5.6-luna', 'medium');
select atum_private.chatgpt_persist_atum_selection(current_setting('p.o1')::uuid);
select is(
  (select count(*)::int from atum_private.agent_managed_selections where owner = current_setting('p.o1')::uuid and agent = current_setting('p.a2')::uuid)::text
    || '/' || (pg_temp.decide(current_setting('p.o1')::uuid, current_setting('p.a2')::uuid)->>'reason'),
  '0/provenance_unknown',
  'SQL-13: chatgpt_persist_atum_selection never affirms'
);

-- =========================================================================
-- SQL-17, SQL-18, SQL-38: Withdraw RPC, conflict, replay after later choice, replay of affirming write.
-- =========================================================================
select set_config('p.r', (select revision::text from atum_private.matrix_model_destination_state where owner = current_setting('p.o1')::uuid and agent = current_setting('p.a1')::uuid), true);
select set_config('p.req_aff2', gen_random_uuid()::text, true);
select pg_temp.dest_write(current_setting('p.o1')::uuid, current_setting('p.a1')::uuid, 'atum.model-choice/1.4', current_setting('p.req_aff2')::uuid, current_setting('p.r')::bigint, 'atum', 'nhat-thuc', 'medium');
select set_config('p.r_after_aff2', (select revision::text from atum_private.matrix_model_destination_state where owner = current_setting('p.o1')::uuid and agent = current_setting('p.a1')::uuid), true);

-- Wrong expectedRevision -> revision_conflict.
select is(
  atum.agent_managed_selection_withdraw(
    current_setting('p.o1')::uuid, current_setting('p.a1')::uuid,
    jsonb_build_object('profile', 'atum.payment-authority/1', 'requestId', gen_random_uuid(), 'expectedRevision', 0)
  )#>>'{_modelChoiceError,reason}',
  'revision_conflict',
  'SQL-17: withdraw with wrong expectedRevision returns revision_conflict'
);

-- Correct expectedRevision -> withdrawn + revision +1.
select set_config('p.req_wd', gen_random_uuid()::text, true);
select set_config('p.wd_snap', atum.agent_managed_selection_withdraw(
  current_setting('p.o1')::uuid, current_setting('p.a1')::uuid,
  jsonb_build_object('profile', 'atum.payment-authority/1', 'requestId', current_setting('p.req_wd')::uuid, 'expectedRevision', current_setting('p.r_after_aff2')::bigint)
)::text, true);
select is(
  (current_setting('p.wd_snap')::jsonb->>'revision')::bigint,
  current_setting('p.r_after_aff2')::bigint + 1,
  'SQL-17: withdraw advances agent-wide revision by 1'
);
select is(
  (select state || ':' || withdrawn_reason from atum_private.agent_managed_selections where owner = current_setting('p.o1')::uuid and agent = current_setting('p.a1')::uuid)
    || '/' || (pg_temp.decide(current_setting('p.o1')::uuid, current_setting('p.a1')::uuid)->>'reason'),
  'withdrawn:owner_withdrawn/selection_withdrawn',
  'SQL-17: withdraw sets owner_withdrawn and decision returns selection_withdrawn'
);

-- SQL-38 (part 2): delayed fenced write from pre-withdrawal revision -> revision_conflict.
select is(
  pg_temp.dest_write(current_setting('p.o1')::uuid, current_setting('p.a1')::uuid, 'atum.model-choice/1.4', gen_random_uuid(), current_setting('p.r_after_aff2')::bigint, 'atum', 'nguyet-thuc', 'medium')#>>'{_modelChoiceError,reason}',
  'revision_conflict',
  'SQL-38: delayed fenced write after withdrawal returns revision_conflict'
);

-- SQL-18: exact replay of the affirming request after withdrawal stays withdrawn.
select pg_temp.dest_write(current_setting('p.o1')::uuid, current_setting('p.a1')::uuid, 'atum.model-choice/1.4', current_setting('p.req_aff2')::uuid, current_setting('p.r')::bigint, 'atum', 'nhat-thuc', 'medium');
select is(
  pg_temp.decide(current_setting('p.o1')::uuid, current_setting('p.a1')::uuid)->>'reason',
  'selection_withdrawn',
  'SQL-18: replay of affirming request after withdrawal stays withdrawn'
);

-- SQL-17: exact repeat of withdraw returns stored snapshot; also after a later affirming choice!
select is(
  atum.agent_managed_selection_withdraw(
    current_setting('p.o1')::uuid, current_setting('p.a1')::uuid,
    jsonb_build_object('profile', 'atum.payment-authority/1', 'requestId', current_setting('p.req_wd')::uuid, 'expectedRevision', current_setting('p.r_after_aff2')::bigint)
  ),
  current_setting('p.wd_snap')::jsonb,
  'SQL-17: exact repeat of withdraw returns stored snapshot'
);
select pg_temp.dest_write(current_setting('p.o1')::uuid, current_setting('p.a1')::uuid, 'atum.model-choice/1.4', gen_random_uuid(), current_setting('p.r_after_aff2')::bigint + 1, 'atum', 'nguyet-thuc', 'medium');
select is(
  atum.agent_managed_selection_withdraw(
    current_setting('p.o1')::uuid, current_setting('p.a1')::uuid,
    jsonb_build_object('profile', 'atum.payment-authority/1', 'requestId', current_setting('p.req_wd')::uuid, 'expectedRevision', current_setting('p.r_after_aff2')::bigint)
  ),
  current_setting('p.wd_snap')::jsonb,
  'SQL-17: repeat of withdraw after a later choice still returns stored snapshot'
);
select is(
  pg_temp.decide(current_setting('p.o1')::uuid, current_setting('p.a1')::uuid)->>'decision',
  'authorized',
  'SQL-17: replayed withdraw does not undo the later affirming choice'
);

-- =========================================================================
-- SQL-19: Legacy 1.1 write on fresh, withdrawn same-model, and active different-model agent.
-- =========================================================================
select set_config('p.o19', pg_temp.make_owner('PA-O19')::text, true);
select set_config('p.a19_fresh', pg_temp.make_agent(current_setting('p.o19')::uuid, 'PA-A19F', true)::text, true);
select set_config('p.a19_diff', pg_temp.make_agent(current_setting('p.o19')::uuid, 'PA-A19D', false)::text, true);
select set_config('p.a19_same', pg_temp.make_agent(current_setting('p.o19')::uuid, 'PA-A19S', false)::text, true);

-- Fresh agent via 1.1 -> no affirmation.
select atum.matrix_model_choice_write(current_setting('p.o19')::uuid, current_setting('p.a19_fresh')::uuid, jsonb_build_object(
  'profile', 'atum.model-choice/1.1', 'requestId', gen_random_uuid(), 'expectedRevision', 0,
  'policyDigest', current_setting('p.policy'),
  'choice', jsonb_build_object('v', 2, 'source', 'atum', 'model', 'nguyet-thuc', 'effort', 'medium')
));
select is(
  pg_temp.decide(current_setting('p.o19')::uuid, current_setting('p.a19_fresh')::uuid)->>'reason',
  'provenance_unknown',
  'SQL-19: 1.1 write on fresh agent never affirms'
);

-- Active agent switched to different model via 1.1 -> withdrawn (choice_changed).
select pg_temp.dest_write(current_setting('p.o19')::uuid, current_setting('p.a19_diff')::uuid, 'atum.model-choice/1.4', gen_random_uuid(), 0, 'atum', 'nguyet-thuc', 'medium');
select atum.matrix_model_choice_write(current_setting('p.o19')::uuid, current_setting('p.a19_diff')::uuid, jsonb_build_object(
  'profile', 'atum.model-choice/1.1', 'requestId', gen_random_uuid(), 'expectedRevision', 1,
  'policyDigest', current_setting('p.policy'),
  'choice', jsonb_build_object('v', 2, 'source', 'atum', 'model', 'nhat-thuc', 'effort', 'medium')
));
select is(
  (select state || ':' || withdrawn_reason from atum_private.agent_managed_selections where owner = current_setting('p.o19')::uuid and agent = current_setting('p.a19_diff')::uuid)
    || '/' || (pg_temp.decide(current_setting('p.o19')::uuid, current_setting('p.a19_diff')::uuid)->>'reason'),
  'withdrawn:choice_changed/selection_withdrawn',
  'SQL-19: 1.1 write to different model withdraws prior affirmation'
);

-- Withdrawn agent written with same model via 1.1 -> stays withdrawn (never active by 1.1).
select pg_temp.dest_write(current_setting('p.o19')::uuid, current_setting('p.a19_same')::uuid, 'atum.model-choice/1.4', gen_random_uuid(), 0, 'atum', 'nguyet-thuc', 'medium');
select atum.agent_managed_selection_withdraw(current_setting('p.o19')::uuid, current_setting('p.a19_same')::uuid,
  jsonb_build_object('profile', 'atum.payment-authority/1', 'requestId', gen_random_uuid(), 'expectedRevision', 1));
select atum.matrix_model_choice_write(current_setting('p.o19')::uuid, current_setting('p.a19_same')::uuid, jsonb_build_object(
  'profile', 'atum.model-choice/1.1', 'requestId', gen_random_uuid(), 'expectedRevision', 1,
  'policyDigest', current_setting('p.policy'),
  'choice', jsonb_build_object('v', 2, 'source', 'atum', 'model', 'nguyet-thuc', 'effort', 'medium')
));
select is(
  pg_temp.decide(current_setting('p.o19')::uuid, current_setting('p.a19_same')::uuid)->>'reason',
  'selection_withdrawn',
  'SQL-19: 1.1 write with same model never reactivates a withdrawn affirmation'
);

-- =========================================================================
-- SQL-10, SQL-11, SQL-12, SQL-28: Work setter & sweeps preserve affirmation and plan/Free choices.
-- =========================================================================
select set_config('p.ow', pg_temp.make_owner('PA-OW')::text, true);
select set_config('p.aw_none', pg_temp.make_agent(current_setting('p.ow')::uuid, 'PA-AWN', true)::text, true);
select set_config('p.aw_aff',  pg_temp.make_agent(current_setting('p.ow')::uuid, 'PA-AWA', false)::text, true);
select set_config('p.aw_plan', pg_temp.make_agent(current_setting('p.ow')::uuid, 'PA-AWP', false)::text, true);
select set_config('p.aw_plan_ret', pg_temp.make_agent(current_setting('p.ow')::uuid, 'PA-AWPR', false)::text, true);
select set_config('p.aw_free', pg_temp.make_agent(current_setting('p.ow')::uuid, 'PA-AWF', false)::text, true);
select set_config('p.aw_free_ret', pg_temp.make_agent(current_setting('p.ow')::uuid, 'PA-AWFR', false)::text, true);
select set_config('p.wdev', '63700000-0000-4000-8000-000000000077', true);
insert into atum_private.device_services(device_service_id, owner_principal, display_name, os_version,
    identity_key_spki, identity_key_id, approval_key_spki, approval_key_id, matrix_user_id, matrix_device_id,
    matrix_fingerprint, enrollment_epoch, scopes, pinned_controller_keys, state, created_at, revoked_at)
  values (
    current_setting('p.wdev')::uuid, current_setting('p.ow')::uuid, 'Work Mac 637', '26.6.2',
    decode(repeat('71', 91), 'hex'), atum_private.key_id(decode(repeat('71', 91), 'hex')),
    decode(repeat('72', 91), 'hex'), atum_private.key_id(decode(repeat('72', 91), 'hex')),
    '@ow:pa0637.test', 'WORKMAC637', 'aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho',
    1, array['terminal'], array['test-controller'], 'active', clock_timestamp(), null
  );
select atum.device_service_work_enroll(current_setting('p.ow')::uuid, jsonb_build_object(
  'operation', 'work_enroll', 'deviceServiceId', current_setting('p.wdev'),
  'socketPath', '/Users/nm/.atum/w/0123456789ab/g',
  'gateId', jsonb_build_object('deviceServiceId', current_setting('p.wdev'), 'accountId', current_setting('p.ow'), 'routeEpoch', 1)
));
update atum_private.work_routes set grant_accepted_ms = 1790000000000, grant_epoch = 1
  where device_service_id = current_setting('p.wdev')::uuid;
select atum.device_service_work_subscription_report(current_setting('p.ow')::uuid, jsonb_build_object(
  'operation', 'work_subscription_report', 'deviceServiceId', current_setting('p.wdev'),
  'accountId', current_setting('p.ow'), 'routeEpoch', 1, 'provider', 'codex', 'state', 'connected',
  'observedAt', floor(extract(epoch from clock_timestamp()) * 1000)::bigint,
  'models', '[{"id":"gpt-5.3-codex","displayName":"Codex"}]'::jsonb
));
select atum.device_service_work_subscription_report(current_setting('p.ow')::uuid, jsonb_build_object(
  'operation', 'work_subscription_report', 'deviceServiceId', current_setting('p.wdev'),
  'accountId', current_setting('p.ow'), 'routeEpoch', 1, 'provider', 'opencode-go', 'state', 'connected',
  'observedAt', floor(extract(epoch from clock_timestamp()) * 1000)::bigint,
  'models', '[{"id":"opencode-go/deepseek-v4.1-flash","displayName":"Go Flash"}]'::jsonb
));
select atum.device_service_work_t3_mcp_set(
  current_setting('p.ow')::uuid, current_setting('p.wdev')::uuid,
  'https://work637.test/mcp', 'v1.' || repeat('a', 16) || '.' || repeat('b', 22) || '.cc',
  1, floor(extract(epoch from clock_timestamp()) * 1000)::bigint + 600000
);
select atum.device_service_work_consent_set(current_setting('p.ow')::uuid, jsonb_build_object(
  'operation', 'work_consent_set', 'provider', 'codex', 'agents', 'all',
  'devices', jsonb_build_array(current_setting('p.wdev')), 'alsoWhenScheduled', false
));
select atum.device_service_work_consent_set(current_setting('p.ow')::uuid, jsonb_build_object(
  'operation', 'work_consent_set', 'provider', 'opencode-go', 'agents', 'all',
  'devices', jsonb_build_array(current_setting('p.wdev')), 'alsoWhenScheduled', false
));

-- SQL-10: Real Work setter insert on an agent with no row -> provenance_unknown.
select atum.device_service_work_selection_set(current_setting('p.ow')::uuid, jsonb_build_object(
  'operation', 'work_selection_set', 'agentPrincipal', current_setting('p.aw_none'), 'expectedRevision', 0,
  'selection', jsonb_build_object('provider', 'atum-work', 'plan', 'codex', 'model', 'gpt-5.3-codex', 'deviceServiceId', current_setting('p.wdev'))
));
select is(
  pg_temp.decide(current_setting('p.ow')::uuid, current_setting('p.aw_none')::uuid)->>'reason',
  'provenance_unknown',
  'SQL-10: Work setter insert on agent with no row yields provenance_unknown'
);

-- SQL-11 & SQL-28: Work setter update and both sweeps on an affirmed agent keep affirmation and grantKey unchanged.
select pg_temp.dest_write(current_setting('p.ow')::uuid, current_setting('p.aw_aff')::uuid, 'atum.model-choice/1.4', gen_random_uuid(), 0, 'atum', 'nguyet-thuc', 'medium');
select set_config('p.d_before_work', pg_temp.decide(current_setting('p.ow')::uuid, current_setting('p.aw_aff')::uuid)::text, true);
select atum.device_service_work_selection_set(current_setting('p.ow')::uuid, jsonb_build_object(
  'operation', 'work_selection_set', 'agentPrincipal', current_setting('p.aw_aff'), 'expectedRevision', 1,
  'selection', jsonb_build_object('provider', 'atum-work', 'plan', 'opencode-go', 'model', 'opencode-go/deepseek-v4.1-flash', 'deviceServiceId', current_setting('p.wdev'))
));
select set_config('p.d_after_work', pg_temp.decide(current_setting('p.ow')::uuid, current_setting('p.aw_aff')::uuid)::text, true);
select is(
  current_setting('p.d_after_work')::jsonb->>'grantKey',
  current_setting('p.d_before_work')::jsonb->>'grantKey',
  'SQL-11 & SQL-28: Work setter update preserves grantKey on affirmed agent'
);
select ok(
  current_setting('p.d_after_work')::jsonb->>'decisionId' <> current_setting('p.d_before_work')::jsonb->>'decisionId'
  and current_setting('p.d_after_work')::jsonb->>'decision' = 'authorized',
  'SQL-11 & SQL-28: Work setter update moves selectionRevision/decisionId while keeping authorized'
);
-- Trigger both sweeps: (1) opencode-go trigger sweep by removing model from work_subscription_facts, (2) work_selection_mac_sweep.
update atum_private.work_subscription_facts set models = '[]'::jsonb
  where device_service_id = current_setting('p.wdev')::uuid and provider = 'opencode-go';
select atum_private.work_selection_mac_sweep(current_setting('p.ow')::uuid);
select is(
  pg_temp.decide(current_setting('p.ow')::uuid, current_setting('p.aw_aff')::uuid)->>'grantKey'
    || '/' || (select state || ':' || revision::text from atum_private.agent_managed_selections where owner = current_setting('p.ow')::uuid and agent = current_setting('p.aw_aff')::uuid),
  (current_setting('p.d_before_work')::jsonb->>'grantKey') || '/active:1',
  'SQL-11: both Work sweeps keep affirmation revision and grantKey unchanged'
);

-- Restore opencode-go fact for SQL-12.
update atum_private.work_subscription_facts
  set models = '[{"id":"opencode-go/deepseek-v4.1-flash","displayName":"Go Flash"}]'::jsonb
  where device_service_id = current_setting('p.wdev')::uuid and provider = 'opencode-go';

-- SQL-12: Work setter and sweeps on plan and Free agents (with and without retained managed row).
select atum.provider_connection_connect(current_setting('p.ow')::uuid, jsonb_build_object(
  'profile', 'atum.provider-connections/1', 'provider', 'opencode_go',
  'requestId', gen_random_uuid(), 'secretCiphertext', current_setting('p.cipher1'), 'keyVersion', 1
));
select atum.provider_connection_connect(current_setting('p.ow')::uuid, jsonb_build_object(
  'profile', 'atum.provider-connections/1', 'provider', 'openrouter_free',
  'requestId', gen_random_uuid(), 'secretCiphertext', current_setting('p.cipher1'), 'keyVersion', 1, 'keyHash', repeat('1', 64)
));
-- Plan without retained managed row:
select pg_temp.dest_write(current_setting('p.ow')::uuid, current_setting('p.aw_plan')::uuid, 'atum.model-choice/1.4', gen_random_uuid(), 0, 'opencode_go', current_setting('p.og_model'), current_setting('p.og_effort'));
-- Plan with retained managed row:
select pg_temp.dest_write(current_setting('p.ow')::uuid, current_setting('p.aw_plan_ret')::uuid, 'atum.model-choice/1.4', gen_random_uuid(), 0, 'atum', 'nguyet-thuc', 'medium');
select pg_temp.dest_write(current_setting('p.ow')::uuid, current_setting('p.aw_plan_ret')::uuid, 'atum.model-choice/1.4', gen_random_uuid(), 1, 'opencode_go', current_setting('p.og_model'), current_setting('p.og_effort'));
-- Free without retained managed row:
select pg_temp.dest_write(current_setting('p.ow')::uuid, current_setting('p.aw_free')::uuid, 'atum.model-choice/1.4', gen_random_uuid(), 0, 'openrouter_free', current_setting('p.free_model'), 'medium');
-- Free with retained managed row:
select pg_temp.dest_write(current_setting('p.ow')::uuid, current_setting('p.aw_free_ret')::uuid, 'atum.model-choice/1.4', gen_random_uuid(), 0, 'atum', 'nguyet-thuc', 'medium');
select pg_temp.dest_write(current_setting('p.ow')::uuid, current_setting('p.aw_free_ret')::uuid, 'atum.model-choice/1.4', gen_random_uuid(), 1, 'openrouter_free', current_setting('p.free_model'), 'medium');

select set_config('p.gk_plan',     pg_temp.decide(current_setting('p.ow')::uuid, current_setting('p.aw_plan')::uuid)->>'grantKey', true);
select set_config('p.gk_plan_ret', pg_temp.decide(current_setting('p.ow')::uuid, current_setting('p.aw_plan_ret')::uuid)->>'grantKey', true);
select set_config('p.gk_free',     pg_temp.decide(current_setting('p.ow')::uuid, current_setting('p.aw_free')::uuid)->>'grantKey', true);
select set_config('p.gk_free_ret', pg_temp.decide(current_setting('p.ow')::uuid, current_setting('p.aw_free_ret')::uuid)->>'grantKey', true);

-- Run Work setter on all four (insert on no-row pair, update on retained-row pair), then both sweeps.
select atum.device_service_work_selection_set(current_setting('p.ow')::uuid, jsonb_build_object(
  'operation', 'work_selection_set', 'agentPrincipal', current_setting('p.aw_plan'), 'expectedRevision', 0,
  'selection', jsonb_build_object('provider', 'atum-work', 'plan', 'opencode-go', 'model', 'opencode-go/deepseek-v4.1-flash', 'deviceServiceId', current_setting('p.wdev'))
));
select atum.device_service_work_selection_set(current_setting('p.ow')::uuid, jsonb_build_object(
  'operation', 'work_selection_set', 'agentPrincipal', current_setting('p.aw_plan_ret'), 'expectedRevision', 1,
  'selection', jsonb_build_object('provider', 'atum-work', 'plan', 'opencode-go', 'model', 'opencode-go/deepseek-v4.1-flash', 'deviceServiceId', current_setting('p.wdev'))
));
select atum.device_service_work_selection_set(current_setting('p.ow')::uuid, jsonb_build_object(
  'operation', 'work_selection_set', 'agentPrincipal', current_setting('p.aw_free'), 'expectedRevision', 0,
  'selection', jsonb_build_object('provider', 'atum-work', 'plan', 'codex', 'model', 'gpt-5.3-codex', 'deviceServiceId', current_setting('p.wdev'))
));
select atum.device_service_work_selection_set(current_setting('p.ow')::uuid, jsonb_build_object(
  'operation', 'work_selection_set', 'agentPrincipal', current_setting('p.aw_free_ret'), 'expectedRevision', 1,
  'selection', jsonb_build_object('provider', 'atum-work', 'plan', 'codex', 'model', 'gpt-5.3-codex', 'deviceServiceId', current_setting('p.wdev'))
));
update atum_private.work_subscription_facts set models = '[]'::jsonb
  where device_service_id = current_setting('p.wdev')::uuid and provider = 'opencode-go';
select atum_private.work_selection_mac_sweep(current_setting('p.ow')::uuid);

select is(
  pg_temp.decide(current_setting('p.ow')::uuid, current_setting('p.aw_plan')::uuid)->>'route'
    || '/' || (pg_temp.decide(current_setting('p.ow')::uuid, current_setting('p.aw_plan')::uuid)->>'grantKey'),
  'plan/' || current_setting('p.gk_plan'),
  'SQL-12: Work setter + sweeps preserve plan route and grantKey (no retained managed row)'
);
select is(
  pg_temp.decide(current_setting('p.ow')::uuid, current_setting('p.aw_plan_ret')::uuid)->>'route'
    || '/' || (pg_temp.decide(current_setting('p.ow')::uuid, current_setting('p.aw_plan_ret')::uuid)->>'grantKey'),
  'plan/' || current_setting('p.gk_plan_ret'),
  'SQL-12: Work setter + sweeps preserve plan route and grantKey (retained managed row)'
);
select is(
  pg_temp.decide(current_setting('p.ow')::uuid, current_setting('p.aw_free')::uuid)->>'route'
    || '/' || (pg_temp.decide(current_setting('p.ow')::uuid, current_setting('p.aw_free')::uuid)->>'grantKey'),
  'free/' || current_setting('p.gk_free'),
  'SQL-12: Work setter + sweeps preserve Free route and grantKey (no retained managed row)'
);
select is(
  pg_temp.decide(current_setting('p.ow')::uuid, current_setting('p.aw_free_ret')::uuid)->>'route'
    || '/' || (pg_temp.decide(current_setting('p.ow')::uuid, current_setting('p.aw_free_ret')::uuid)->>'grantKey'),
  'free/' || current_setting('p.gk_free_ret'),
  'SQL-12: Work setter + sweeps preserve Free route and grantKey (retained managed row)'
);

-- =========================================================================
-- SQL-14 & SQL-40: Direct home choice (eligible, ineligible, stale rev, replay) and stored move apply.
-- =========================================================================
select set_config('p.oh', pg_temp.make_owner('PA-OH')::text, true);
select set_config('p.ah', pg_temp.make_agent(current_setting('p.oh')::uuid, 'PA-AH', true)::text, true);
select set_config('p.ah_move', pg_temp.make_agent(current_setting('p.oh')::uuid, 'PA-AHM', false)::text, true);
select set_config('p.home_id', gen_random_uuid()::text, true);
insert into atum_private.agent_home_placements(
  home_id, owner_principal, agent_principal, location_kind, home_epoch, placement_revision,
  selected_generation, rollback_floor_generation
) values (
  current_setting('p.home_id')::uuid, current_setting('p.oh')::uuid, current_setting('p.ah')::uuid,
  'cloud', 1, 1, 1, 1
);

create function pg_temp.home_write_payload(
  p_agent uuid, p_home uuid, p_idem uuid, p_req uuid, p_rev bigint, p_model text, p_effort text
) returns jsonb language sql as $$
  select jsonb_build_object(
    'meta', jsonb_build_object(
      'profile', 'atum.agent-home/2.4', 'requestId', p_req,
      'sentAtClient', 1797140000000, 'clientInstanceId', 'test-client'
    ),
    'idempotencyKey', p_idem,
    'agentPrincipal', p_agent,
    'currentHome', jsonb_build_object('kind', 'cloud'),
    'expectedHomeId', p_home,
    'expectedHomeEpoch', 1,
    'expectedActiveMoveId', null,
    'expectedChoiceRevision', p_rev,
    'choice', jsonb_build_object(
      'destination', 'cloud', 'source', 'atum', 'connectionRef', 'conn_atummanaged000001',
      'model', p_model, 'effort', p_effort
    )
  )
$$;

-- Eligible direct home write -> affirmed with source='home_choice'.
select set_config('p.h_idem1', gen_random_uuid()::text, true);
select set_config('p.h_req1',  gen_random_uuid()::text, true);
select set_config('p.h_res1', atum.agent_home_owner_model_choice_write(
  current_setting('p.oh')::uuid, current_setting('p.ah')::uuid,
  pg_temp.home_write_payload(current_setting('p.ah')::uuid, current_setting('p.home_id')::uuid,
    current_setting('p.h_idem1')::uuid, current_setting('p.h_req1')::uuid, 0, 'nguyet-thuc', 'medium')
)::text, true);
select is(
  current_setting('p.h_res1')::jsonb->>'outcome'
    || '/' || (select state || ':' || source from atum_private.agent_managed_selections where owner = current_setting('p.oh')::uuid and agent = current_setting('p.ah')::uuid)
    || '/' || (pg_temp.decide(current_setting('p.oh')::uuid, current_setting('p.ah')::uuid)->>'decision'),
  'applied/active:home_choice/authorized',
  'SQL-14: eligible direct home cloud/atum write affirms with home_choice'
);

-- Stale expectedChoiceRevision -> stale_choice_revision.
select is(
  atum.agent_home_owner_model_choice_write(
    current_setting('p.oh')::uuid, current_setting('p.ah')::uuid,
    pg_temp.home_write_payload(current_setting('p.ah')::uuid, current_setting('p.home_id')::uuid,
      gen_random_uuid(), gen_random_uuid(), 0, 'nhat-thuc', 'medium')
  )->>'reason',
  'stale_choice_revision',
  'SQL-14: direct home write rejects stale expectedChoiceRevision'
);

-- Ineligible model -> model_unavailable with nothing applied/affirmed.
select is(
  atum.agent_home_owner_model_choice_write(
    current_setting('p.oh')::uuid, current_setting('p.ah')::uuid,
    pg_temp.home_write_payload(current_setting('p.ah')::uuid, current_setting('p.home_id')::uuid,
      gen_random_uuid(), gen_random_uuid(), 1, 'nonexistent-alias', 'medium')
  )->>'reason',
  'model_unavailable',
  'SQL-14: direct home write rejects ineligible model with model_unavailable'
);
select is(
  (select model from atum_private.agent_managed_selections where owner = current_setting('p.oh')::uuid and agent = current_setting('p.ah')::uuid),
  'nguyet-thuc',
  'SQL-14: refused ineligible direct home write applies and affirms nothing'
);

-- Withdraw then replay exact direct home request -> stored receipt with outcome='replay', stays withdrawn!
select atum.agent_managed_selection_withdraw(
  current_setting('p.oh')::uuid, current_setting('p.ah')::uuid,
  jsonb_build_object('profile', 'atum.payment-authority/1', 'requestId', gen_random_uuid(), 'expectedRevision', 1)
);
select is(
  atum.agent_home_owner_model_choice_write(
    current_setting('p.oh')::uuid, current_setting('p.ah')::uuid,
    pg_temp.home_write_payload(current_setting('p.ah')::uuid, current_setting('p.home_id')::uuid,
      current_setting('p.h_idem1')::uuid, current_setting('p.h_req1')::uuid, 0, 'nguyet-thuc', 'medium')
  )->>'outcome',
  'replay',
  'SQL-14: exact direct home write replay returns stored receipt'
);
select is(
  pg_temp.decide(current_setting('p.oh')::uuid, current_setting('p.ah')::uuid)->>'reason',
  'selection_withdrawn',
  'SQL-14: exact direct home write replay does not re-affirm after withdrawal'
);

-- SQL-40: agent_home_apply_choice (stored move application) never affirms.
select atum_private.agent_home_apply_choice(
  current_setting('p.oh')::uuid, current_setting('p.ah_move')::uuid,
  jsonb_build_object('destination', 'cloud', 'source', 'atum', 'connectionRef', 'conn_atummanaged000001', 'model', 'nguyet-thuc', 'effort', 'medium')
);
select is(
  (select count(*)::int from atum_private.agent_managed_selections where owner = current_setting('p.oh')::uuid and agent = current_setting('p.ah_move')::uuid)::text
    || '/' || (pg_temp.decide(current_setting('p.oh')::uuid, current_setting('p.ah_move')::uuid)->>'reason'),
  '0/provenance_unknown',
  'SQL-40: stored move application (agent_home_apply_choice) never affirms'
);

-- =========================================================================
-- SQL-20, SQL-23, SQL-28: Payer stop, invalid bindings, byte-exact fingerprints.
-- =========================================================================
select set_config('p.d_ok', pg_temp.decide(current_setting('p.o1')::uuid, current_setting('p.a1')::uuid)::text, true);

-- Verify SQL-28 byte-exact grantKey & decisionId for managed authorized fixture.
do $$
declare
  v_d jsonb := current_setting('p.d_ok')::jsonb;
  v_g_fields text[];
  v_d_fields text[];
begin
  v_g_fields := array[
    'atum.payment-authority/1',
    lower(current_setting('p.comp1')),
    lower(current_setting('p.inc1')),
    lower(current_setting('p.o1')),
    lower(current_setting('p.a1')),
    '1',
    'managed',
    'managed_selection',
    v_d#>>'{grant,revision}',
    '',
    '',
    'openrouter',
    v_d#>>'{selection,model}',
    v_d#>>'{selection,effort}'
  ];
  v_d_fields := v_g_fields || array[
    'authorized', '', 'affirmed', v_d->>'selectionRevision', ''
  ];
  perform set_config('p.exp_gk', encode(sha256(convert_to(array_to_string(v_g_fields, E'\x1f', ''), 'utf8')), 'hex'), true);
  perform set_config('p.exp_did', encode(sha256(convert_to(array_to_string(v_d_fields, E'\x1f', ''), 'utf8')), 'hex'), true);
end $$;
select is(current_setting('p.d_ok')::jsonb->>'grantKey', current_setting('p.exp_gk'),
  'SQL-28: managed grantKey matches byte-exact SQL SHA-256 specification');
select is(current_setting('p.d_ok')::jsonb->>'decisionId', current_setting('p.exp_did'),
  'SQL-28: managed decisionId matches byte-exact SQL SHA-256 specification');

-- SQL-20: Payer stop added -> denied/payer_stopped (grant kept, decisionId changes); removed -> authorized.
insert into atum_private.hermes_payer_stops(payer, reason)
  values (current_setting('p.o1')::uuid, 'tick_loss_over_2_usd');
select set_config('p.d_stop', pg_temp.decide(current_setting('p.o1')::uuid, current_setting('p.a1')::uuid)::text, true);
select is(
  current_setting('p.d_stop')::jsonb->>'decision' || '/' || (current_setting('p.d_stop')::jsonb->>'reason')
    || '/' || (current_setting('p.d_stop')::jsonb->>'provenance')
    || '/' || (current_setting('p.d_stop')::jsonb->>'managedKey')
    || '/' || (current_setting('p.d_stop')::jsonb#>>'{grant,kind}'),
  'denied/payer_stopped/affirmed/false/managed_selection',
  'SQL-20: payer stop denies managed decision while retaining affirmed grant'
);
select ok(
  current_setting('p.d_stop')::jsonb->>'grantKey' = current_setting('p.d_ok')::jsonb->>'grantKey'
  and current_setting('p.d_stop')::jsonb->>'decisionId' <> current_setting('p.d_ok')::jsonb->>'decisionId',
  'SQL-20 & SQL-28: payer stop keeps grantKey and changes decisionId'
);
delete from atum_private.hermes_payer_stops where payer = current_setting('p.o1')::uuid;
select is(
  pg_temp.decide(current_setting('p.o1')::uuid, current_setting('p.a1')::uuid)->>'decision',
  'authorized',
  'SQL-20: removing payer stop restores authorized decision'
);

-- SQL-23: Wrong generation, wrong computer, wrong desired state, foreign owner -> runtime_binding_invalid.
select is(
  pg_temp.err_code(format('select atum.host_payment_authority(%L,%L,%L,%L,%L,99)',
    current_setting('p.comp1'), current_setting('p.inc1'), current_setting('p.dig1'),
    current_setting('p.o1'), current_setting('p.a1'))),
  'P0001/runtime_binding_invalid',
  'SQL-23: wrong generation rejected'
);
select is(
  pg_temp.err_code(format('select atum.host_payment_authority(%L,%L,%L,%L,%L,1)',
    current_setting('p.comp2'), current_setting('p.inc2'), current_setting('p.dig2'),
    current_setting('p.o1'), current_setting('p.a1'))),
  'P0001/runtime_binding_invalid',
  'SQL-23: wrong computer rejected'
);
select is(
  pg_temp.err_code(format('select atum.host_payment_authority(%L,%L,%L,%L,%L,1)',
    current_setting('p.comp1'), current_setting('p.inc1'), current_setting('p.dig1'),
    current_setting('p.o2'), current_setting('p.a1'))),
  'P0001/runtime_binding_invalid',
  'SQL-23: other owner agent rejected'
);
update atum_private.agent_runtime set desired = 'stopped' where agent = current_setting('p.a1')::uuid;
select is(
  pg_temp.err_code(format('select atum.host_payment_authority(%L,%L,%L,%L,%L,1)',
    current_setting('p.comp1'), current_setting('p.inc1'), current_setting('p.dig1'),
    current_setting('p.o1'), current_setting('p.a1'))),
  'P0001/runtime_binding_invalid',
  'SQL-23: stopped desired state rejected'
);
update atum_private.agent_runtime set desired = 'running' where agent = current_setting('p.a1')::uuid;

-- =========================================================================
-- SQL-21, SQL-24, SQL-44: Plan revoke/reconnect/erase; Free active/stale/ineligible/erase-reconnect.
-- =========================================================================
select set_config('p.op', pg_temp.make_owner('PA-OP')::text, true);
select set_config('p.ap', pg_temp.make_agent(current_setting('p.op')::uuid, 'PA-AP', true)::text, true);
select set_config('p.af', pg_temp.make_agent(current_setting('p.op')::uuid, 'PA-AF', false)::text, true);

-- Plan connect (rev 1) & pick.
select atum.provider_connection_connect(current_setting('p.op')::uuid, jsonb_build_object(
  'profile', 'atum.provider-connections/1', 'provider', 'opencode_go',
  'requestId', gen_random_uuid(), 'secretCiphertext', current_setting('p.cipher1'), 'keyVersion', 1
));
select pg_temp.dest_write(current_setting('p.op')::uuid, current_setting('p.ap')::uuid, 'atum.model-choice/1.4', gen_random_uuid(), 0, 'opencode_go', current_setting('p.og_model'), current_setting('p.og_effort'));
select set_config('p.plan_d1', pg_temp.decide(current_setting('p.op')::uuid, current_setting('p.ap')::uuid)::text, true);

-- SQL-21(a): Revoke (rev 2) -> plan_unavailable; reconnect (rev 3) with choice row kept -> still plan_unavailable until re-selected.
select atum.provider_connection_revoke(current_setting('p.op')::uuid, jsonb_build_object(
  'profile', 'atum.provider-connections/1', 'provider', 'opencode_go',
  'requestId', gen_random_uuid(), 'expectedRevision', 1
));
select is(
  pg_temp.decide(current_setting('p.op')::uuid, current_setting('p.ap')::uuid)->>'route'
    || '/' || (pg_temp.decide(current_setting('p.op')::uuid, current_setting('p.ap')::uuid)->>'reason'),
  'plan/plan_unavailable',
  'SQL-21(a): revoked plan with choice kept returns plan/plan_unavailable'
);
select atum.provider_connection_connect(current_setting('p.op')::uuid, jsonb_build_object(
  'profile', 'atum.provider-connections/1', 'provider', 'opencode_go',
  'requestId', gen_random_uuid(), 'secretCiphertext', current_setting('p.cipher2'), 'keyVersion', 2
));
select is(
  pg_temp.decide(current_setting('p.op')::uuid, current_setting('p.ap')::uuid)->>'route'
    || '/' || (pg_temp.decide(current_setting('p.op')::uuid, current_setting('p.ap')::uuid)->>'reason'),
  'plan/plan_unavailable',
  'SQL-21(a): reconnected plan with stale choice revision stays plan_unavailable until re-selected'
);

-- SQL-21(b) & SQL-44 (Plan): erase deletes choice -> managed denial; reconnect at revision 1 + re-select -> new microsecond epoch & new grantKey!
select atum.provider_connection_erase(current_setting('p.op')::uuid);
select is(
  pg_temp.decide(current_setting('p.op')::uuid, current_setting('p.ap')::uuid)->>'route'
    || '/' || (pg_temp.decide(current_setting('p.op')::uuid, current_setting('p.ap')::uuid)->>'reason'),
  'managed/selection_required',
  'SQL-21(b): erase deletes plan choice and returns managed denial'
);
select pg_sleep(0.002);
select atum.provider_connection_connect(current_setting('p.op')::uuid, jsonb_build_object(
  'profile', 'atum.provider-connections/1', 'provider', 'opencode_go',
  'requestId', gen_random_uuid(), 'secretCiphertext', current_setting('p.cipher2'), 'keyVersion', 1
));
select set_config('p.r_ap', (select revision::text from atum_private.matrix_model_destination_state where owner = current_setting('p.op')::uuid and agent = current_setting('p.ap')::uuid), true);
select pg_temp.dest_write(current_setting('p.op')::uuid, current_setting('p.ap')::uuid, 'atum.model-choice/1.4', gen_random_uuid(), current_setting('p.r_ap')::bigint, 'opencode_go', current_setting('p.og_model'), current_setting('p.og_effort'));
select set_config('p.plan_d2', pg_temp.decide(current_setting('p.op')::uuid, current_setting('p.ap')::uuid)::text, true);
select ok(
  (current_setting('p.plan_d1')::jsonb#>>'{grant,revision}')::bigint = 1
  and (current_setting('p.plan_d2')::jsonb#>>'{grant,revision}')::bigint = 1
  and (current_setting('p.plan_d2')::jsonb#>>'{grant,epoch}')::bigint > (current_setting('p.plan_d1')::jsonb#>>'{grant,epoch}')::bigint
  and current_setting('p.plan_d2')::jsonb->>'grantKey' <> current_setting('p.plan_d1')::jsonb->>'grantKey',
  'SQL-44: Plan erase + reconnect at revision 1 yields newer microsecond epoch and new grantKey'
);

-- SQL-24 & SQL-44 (Free): active with credentialDigest; byte-exact Free fingerprint (§14.3); choice revision behind; erase+reconnect at rev 1; ineligible.
select atum.provider_connection_connect(current_setting('p.op')::uuid, jsonb_build_object(
  'profile', 'atum.provider-connections/1', 'provider', 'openrouter_free',
  'requestId', gen_random_uuid(), 'secretCiphertext', current_setting('p.cipher1'), 'keyVersion', 1, 'keyHash', repeat('2', 64)
));
select pg_temp.dest_write(current_setting('p.op')::uuid, current_setting('p.af')::uuid, 'atum.model-choice/1.4', gen_random_uuid(), 0, 'openrouter_free', current_setting('p.free_model'), 'medium');
select set_config('p.free_d1', pg_temp.decide(current_setting('p.op')::uuid, current_setting('p.af')::uuid)::text, true);
select is(
  current_setting('p.free_d1')::jsonb->>'route' || '/' || (current_setting('p.free_d1')::jsonb->>'decision')
    || '/' || (current_setting('p.free_d1')::jsonb#>>'{grant,kind}')
    || '/' || (current_setting('p.free_d1')::jsonb#>>'{grant,credentialDigest}'),
  'free/authorized/free/' || repeat('2', 64),
  'SQL-24: active Free authorized with credentialDigest'
);
-- Verify Free grantKey includes credentialDigest (§14.3).
do $$
declare v_d jsonb := current_setting('p.free_d1')::jsonb; v_f text[];
begin
  v_f := array[
    'atum.payment-authority/1',
    lower(current_setting('p.comp1')), lower(current_setting('p.inc1')),
    lower(current_setting('p.op')), lower(current_setting('p.af')), '1',
    'free', 'free', v_d#>>'{grant,revision}', v_d#>>'{grant,epoch}', repeat('2', 64),
    'openrouter_free', current_setting('p.free_model'), 'medium'
  ];
  perform set_config('p.exp_free_gk', encode(sha256(convert_to(array_to_string(v_f, E'\x1f', ''), 'utf8')), 'hex'), true);
end $$;
select is(current_setting('p.free_d1')::jsonb->>'grantKey', current_setting('p.exp_free_gk'),
  'SQL-28 & §14.3: Free grantKey includes credentialDigest and microsecond epoch');

-- Free choice revision behind connection revision -> free/denied/plan_unavailable.
select atum.provider_connection_connect(current_setting('p.op')::uuid, jsonb_build_object(
  'profile', 'atum.provider-connections/1', 'provider', 'openrouter_free',
  'requestId', gen_random_uuid(), 'secretCiphertext', current_setting('p.cipher2'), 'keyVersion', 2, 'keyHash', repeat('3', 64)
));
select is(
  pg_temp.decide(current_setting('p.op')::uuid, current_setting('p.af')::uuid)->>'route'
    || '/' || (pg_temp.decide(current_setting('p.op')::uuid, current_setting('p.af')::uuid)->>'reason'),
  'free/plan_unavailable',
  'SQL-24: Free choice behind connection revision returns free/plan_unavailable'
);

-- SQL-44 (Free): erase, reconnect with another keyHash at revision 1, re-select -> new epoch, new credentialDigest, new grantKey.
select atum.provider_connection_erase(current_setting('p.op')::uuid);
select pg_sleep(0.002);
select atum.provider_connection_connect(current_setting('p.op')::uuid, jsonb_build_object(
  'profile', 'atum.provider-connections/1', 'provider', 'openrouter_free',
  'requestId', gen_random_uuid(), 'secretCiphertext', current_setting('p.cipher2'), 'keyVersion', 1, 'keyHash', repeat('4', 64)
));
select set_config('p.r_af', (select revision::text from atum_private.matrix_model_destination_state where owner = current_setting('p.op')::uuid and agent = current_setting('p.af')::uuid), true);
select pg_temp.dest_write(current_setting('p.op')::uuid, current_setting('p.af')::uuid, 'atum.model-choice/1.4', gen_random_uuid(), current_setting('p.r_af')::bigint, 'openrouter_free', current_setting('p.free_model'), 'medium');
select set_config('p.free_d2', pg_temp.decide(current_setting('p.op')::uuid, current_setting('p.af')::uuid)::text, true);
select ok(
  (current_setting('p.free_d1')::jsonb#>>'{grant,revision}')::bigint = 1
  and (current_setting('p.free_d2')::jsonb#>>'{grant,revision}')::bigint = 1
  and (current_setting('p.free_d2')::jsonb#>>'{grant,epoch}')::bigint > (current_setting('p.free_d1')::jsonb#>>'{grant,epoch}')::bigint
  and current_setting('p.free_d2')::jsonb#>>'{grant,credentialDigest}' = repeat('4', 64)
  and current_setting('p.free_d2')::jsonb->>'grantKey' <> current_setting('p.free_d1')::jsonb->>'grantKey',
  'SQL-44: Free erase + reconnect at rev 1 yields new epoch, credentialDigest, and grantKey'
);

-- SQL-24 (ineligible): adding google_agent_latches makes Free ineligible -> runtime_ineligible exception.
insert into atum_private.google_agent_latches(agent, owner, source, latched_at, request_id)
  values (current_setting('p.af')::uuid, current_setting('p.op')::uuid, 'token', clock_timestamp(), gen_random_uuid());
select is(
  pg_temp.err_code(format('select atum.host_payment_authority(%L,%L,%L,%L,%L,1)',
    current_setting('p.comp1'), current_setting('p.inc1'), current_setting('p.dig1'),
    current_setting('p.op'), current_setting('p.af'))),
  '42501/runtime_ineligible',
  'SQL-24: ineligible Free agent raises runtime_ineligible'
);

-- =========================================================================
-- SQL-36: All 6 eligibility loss paths yield managed_ineligible.
-- =========================================================================
select set_config('p.oe', pg_temp.make_owner('PA-OE')::text, true);
select set_config('p.ae', pg_temp.make_agent(current_setting('p.oe')::uuid, 'PA-AE', true)::text, true);
select pg_temp.dest_write(current_setting('p.oe')::uuid, current_setting('p.ae')::uuid, 'atum.model-choice/1.4', gen_random_uuid(), 0, 'atum', 'nhat-thuc', 'medium');
select is(pg_temp.decide(current_setting('p.oe')::uuid, current_setting('p.ae')::uuid)->>'decision', 'authorized',
  'SQL-36 prep: affirmed agent starts authorized');

-- 36.1 Consent lost.
delete from atum_private.cloud_consent_epochs where owner = current_setting('p.oe')::uuid and kind = 'cloud';
select is(pg_temp.decide(current_setting('p.oe')::uuid, current_setting('p.ae')::uuid)->>'reason', 'managed_ineligible',
  'SQL-36(1): consent lost -> managed_ineligible');
insert into atum_private.cloud_consent_epochs(owner, kind, disclosure_version) values (current_setting('p.oe')::uuid, 'cloud', 1);

-- 36.2 Policy disabled.
update atum_private.cloud_dispatch_policy set active = false where singleton;
select is(pg_temp.decide(current_setting('p.oe')::uuid, current_setting('p.ae')::uuid)->>'reason', 'managed_ineligible',
  'SQL-36(2): dispatch policy disabled -> managed_ineligible');
update atum_private.cloud_dispatch_policy set active = true where singleton;

-- 36.3 Alias not allowed.
select set_config('p.orig_aliases', (select aliases::text from atum_private.cloud_dispatch_policy where singleton), true);
update atum_private.cloud_dispatch_policy set aliases = '["nguyet-thuc"]'::jsonb where singleton;
select is(pg_temp.decide(current_setting('p.oe')::uuid, current_setting('p.ae')::uuid)->>'reason', 'managed_ineligible',
  'SQL-36(3): alias removed from dispatch policy -> managed_ineligible');
update atum_private.cloud_dispatch_policy set aliases = current_setting('p.orig_aliases')::jsonb where singleton;

-- 36.4 Catalogue row inactive.
update atum_private.matrix_model_catalog set active = false where alias = 'nhat-thuc';
select is(pg_temp.decide(current_setting('p.oe')::uuid, current_setting('p.ae')::uuid)->>'reason', 'managed_ineligible',
  'SQL-36(4): catalogue row inactive -> managed_ineligible');
update atum_private.matrix_model_catalog set active = true where alias = 'nhat-thuc';

-- 36.5 Effort removed from catalogue row (test-only disable of immutability trigger, restored immediately).
select set_config('p.orig_efforts', (select efforts::text from atum_private.matrix_model_catalog where alias = 'nhat-thuc'), true);
select set_config('p.orig_def_effort', (select default_effort from atum_private.matrix_model_catalog where alias = 'nhat-thuc'), true);
alter table atum_private.matrix_model_catalog disable trigger matrix_model_catalog_guard;
update atum_private.matrix_model_catalog set efforts = '["low"]'::jsonb, default_effort = 'low' where alias = 'nhat-thuc';
select is(pg_temp.decide(current_setting('p.oe')::uuid, current_setting('p.ae')::uuid)->>'reason', 'managed_ineligible',
  'SQL-36(5): effort removed from catalogue row -> managed_ineligible');
update atum_private.matrix_model_catalog
  set efforts = current_setting('p.orig_efforts')::jsonb, default_effort = current_setting('p.orig_def_effort')
  where alias = 'nhat-thuc';
alter table atum_private.matrix_model_catalog enable trigger matrix_model_catalog_guard;

-- 36.6 Entitlement lost via test-transaction replacement of cloud_entitlement.
select set_config('p.orig_ent_fn', pg_get_functiondef('atum.cloud_entitlement(uuid)'::regprocedure), true);
create or replace function atum.cloud_entitlement(p_owner uuid) returns jsonb
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select '{"effective":"none"}'::jsonb
$$;
select is(pg_temp.decide(current_setting('p.oe')::uuid, current_setting('p.ae')::uuid)->>'reason', 'managed_ineligible',
  'SQL-36(6): entitlement lost -> managed_ineligible');
do $$ begin execute current_setting('p.orig_ent_fn'); end $$;
select is(pg_temp.decide(current_setting('p.oe')::uuid, current_setting('p.ae')::uuid)->>'decision', 'authorized',
  'SQL-36: restoring eligibility returns authorized');

-- =========================================================================
-- SQL-30, SQL-41, & §3.4 host_key_release (legacy/video/company_only + 6 typed codes).
-- =========================================================================
-- Before commit and before arming: floor is null, legacy chat -> scope=legacy, video -> scope=video.
select is(atum.host_payment_authority_floor(current_setting('p.comp1')::uuid), null,
  'SQL-30: uncommitted host floor is null');
select is(
  atum.host_key_release(current_setting('p.comp1')::uuid, current_setting('p.inc1')::uuid, current_setting('p.dig1'),
    current_setting('p.o1')::uuid, current_setting('p.a1')::uuid, 1, 'chat', null),
  '{"scope":"legacy"}'::jsonb,
  'SQL-41: un-negotiated chat on uncommitted host while unarmed returns scope=legacy'
);
select is(
  atum.host_key_release(current_setting('p.comp1')::uuid, current_setting('p.inc1')::uuid, current_setting('p.dig1'),
    current_setting('p.o1')::uuid, current_setting('p.a1')::uuid, 1, 'video', null),
  '{"scope":"video"}'::jsonb,
  'SQL-41: video pull returns scope=video'
);

-- Arming refused while comp1 holds active Hermes rows and is uncommitted.
select ok(
  pg_temp.err_code('select atum.payment_authority_arm()') like 'P0001/payment_authority_uncommitted_hosts:%',
  'SQL-41: payment_authority_arm refuses while an active Hermes host is uncommitted'
);

-- Commit comp1: sets profile, idempotent, survives agent_runtime_host_register, floor returns profile.
select is(
  atum.host_payment_authority_commit(current_setting('p.comp1')::uuid, current_setting('p.inc1')::uuid, current_setting('p.dig1')),
  '{"profile":"atum.payment-authority/1","cleanupArmed":false}'::jsonb,
  'SQL-30: host_payment_authority_commit sets v1 profile and returns cleanupArmed=false'
);
select is(
  atum.host_payment_authority_commit(current_setting('p.comp1')::uuid, current_setting('p.inc1')::uuid, current_setting('p.dig1')),
  '{"profile":"atum.payment-authority/1","cleanupArmed":false}'::jsonb,
  'SQL-30: host_payment_authority_commit is idempotent'
);
select atum.agent_runtime_host_register(current_setting('p.comp1')::uuid, current_setting('p.inc1')::uuid, current_setting('p.dig1'));
select is(
  atum.host_payment_authority_floor(current_setting('p.comp1')::uuid),
  'atum.payment-authority/1',
  'SQL-30: committed profile survives agent_runtime_host_register and is returned by floor'
);
select is(
  pg_temp.err_code(format('select atum.host_payment_authority_commit(%L,%L,%L)',
    current_setting('p.comp1'), current_setting('p.inc1'), repeat('0', 64))),
  'P0001/runtime_host_denied',
  'SQL-30: commit refuses wrong host digest'
);

-- Un-negotiated chat on committed comp1 -> company_only.
select is(
  atum.host_key_release(current_setting('p.comp1')::uuid, current_setting('p.inc1')::uuid, current_setting('p.dig1'),
    current_setting('p.o1')::uuid, current_setting('p.a1')::uuid, 1, 'chat', null),
  '{"scope":"company_only"}'::jsonb,
  'SQL-41: un-negotiated chat on committed host returns company_only'
);

-- Negotiated chat pull: test all 6 typed codes in strict §3.4 precedence order + managed release!
select set_config('p.did1', pg_temp.decide(current_setting('p.o1')::uuid, current_setting('p.a1')::uuid)->>'decisionId', true);

-- key_not_provisioned (no key row).
select is(
  atum.host_key_release(current_setting('p.comp1')::uuid, current_setting('p.inc1')::uuid, current_setting('p.dig1'),
    current_setting('p.o1')::uuid, current_setting('p.a1')::uuid, 1, 'chat', current_setting('p.did1')),
  '{"code":"key_not_provisioned"}'::jsonb,
  'host_key_release: missing key -> key_not_provisioned'
);

-- Insert unsealed key -> still key_not_provisioned (even when disabled & cap unconfirmed!).
insert into atum_private.hermes_usage_keys(key_hash, payer, agent, audience_type, audience_scope_id, purpose, state, sealed_key)
  values (repeat('9', 64), current_setting('p.o1')::uuid, current_setting('p.a1')::uuid, 'owner', current_setting('p.o1')::uuid,
    'chat', '{"final":false,"provider_disabled":true,"disable_reason":"manual","applied_rev":-1}'::jsonb, null);
select is(
  atum.host_key_release(current_setting('p.comp1')::uuid, current_setting('p.inc1')::uuid, current_setting('p.dig1'),
    current_setting('p.o1')::uuid, current_setting('p.a1')::uuid, 1, 'chat', current_setting('p.did1')),
  '{"code":"key_not_provisioned"}'::jsonb,
  'host_key_release precedence: key_not_provisioned beats key_disabled and key_cap_unconfirmed'
);

-- Seal key -> key_disabled beats key_cap_unconfirmed.
update atum_private.hermes_usage_keys set sealed_key = current_setting('p.cipher1') where key_hash = repeat('9', 64);
select is(
  atum.host_key_release(current_setting('p.comp1')::uuid, current_setting('p.inc1')::uuid, current_setting('p.dig1'),
    current_setting('p.o1')::uuid, current_setting('p.a1')::uuid, 1, 'chat', current_setting('p.did1')),
  '{"code":"key_disabled"}'::jsonb,
  'host_key_release precedence: key_disabled beats key_cap_unconfirmed'
);

-- Enable key, keep applied_rev = -1 -> key_cap_unconfirmed.
update atum_private.hermes_usage_keys
  set state = '{"final":false,"provider_disabled":false,"disable_reason":null,"applied_rev":-1}'::jsonb
  where key_hash = repeat('9', 64);
select is(
  atum.host_key_release(current_setting('p.comp1')::uuid, current_setting('p.inc1')::uuid, current_setting('p.dig1'),
    current_setting('p.o1')::uuid, current_setting('p.a1')::uuid, 1, 'chat', current_setting('p.did1')),
  '{"code":"key_cap_unconfirmed"}'::jsonb,
  'host_key_release: negative applied_rev -> key_cap_unconfirmed'
);

-- Confirm cap (applied_rev = 0) -> scope='managed' + keyHash!
update atum_private.hermes_usage_keys
  set state = '{"final":false,"provider_disabled":false,"disable_reason":null,"applied_rev":0}'::jsonb
  where key_hash = repeat('9', 64);
select is(
  atum.host_key_release(current_setting('p.comp1')::uuid, current_setting('p.inc1')::uuid, current_setting('p.dig1'),
    current_setting('p.o1')::uuid, current_setting('p.a1')::uuid, 1, 'chat', current_setting('p.did1')),
  jsonb_build_object('scope', 'managed', 'keyHash', repeat('9', 64)),
  'host_key_release: authorized managed decision + healthy key releases scope=managed and keyHash'
);

-- Wrong decisionId -> payment_authority_changed.
select is(
  atum.host_key_release(current_setting('p.comp1')::uuid, current_setting('p.inc1')::uuid, current_setting('p.dig1'),
    current_setting('p.o1')::uuid, current_setting('p.a1')::uuid, 1, 'chat', repeat('0', 64)),
  '{"code":"payment_authority_changed"}'::jsonb,
  'host_key_release: mismatched decisionId -> payment_authority_changed'
);

-- Denied agent (a2 is provenance_unknown) -> payment_authority_denied (beats payment_authority_changed).
select is(
  atum.host_key_release(current_setting('p.comp1')::uuid, current_setting('p.inc1')::uuid, current_setting('p.dig1'),
    current_setting('p.o1')::uuid, current_setting('p.a2')::uuid, 1, 'chat', repeat('0', 64)),
  '{"code":"payment_authority_denied"}'::jsonb,
  'host_key_release precedence: payment_authority_denied beats payment_authority_changed'
);

-- Payer stop -> payer_stopped beats payment_authority_denied!
insert into atum_private.hermes_payer_stops(payer, reason) values (current_setting('p.o1')::uuid, 'manual_stop');
select is(
  atum.host_key_release(current_setting('p.comp1')::uuid, current_setting('p.inc1')::uuid, current_setting('p.dig1'),
    current_setting('p.o1')::uuid, current_setting('p.a2')::uuid, 1, 'chat', repeat('0', 64)),
  '{"code":"payer_stopped"}'::jsonb,
  'host_key_release precedence: payer_stopped beats payment_authority_denied'
);
delete from atum_private.hermes_payer_stops where payer = current_setting('p.o1')::uuid;

-- SQL-41: Now all active Hermes hosts (comp1 only; comp2 has no active Hermes row yet) are committed -> arm succeeds!
select is(
  (atum.payment_authority_arm()->>'cleanupArmed')::boolean,
  true,
  'SQL-41: payment_authority_arm succeeds when all active Hermes hosts are committed'
);
select is(
  (pg_temp.decide(current_setting('p.o1')::uuid, current_setting('p.a1')::uuid)->>'cleanupArmed')::boolean,
  true,
  'SQL-41: decisions reflect cleanupArmed=true after arming'
);
-- Add an active agent on uncommitted comp2 -> un-negotiated chat returns company_only because policy is armed!
select set_config('p.b2', pg_temp.make_agent(current_setting('p.o2')::uuid, 'PA-B2', false, current_setting('p.comp2')::uuid, current_setting('p.inc2')::uuid)::text, true);
select is(
  atum.host_key_release(current_setting('p.comp2')::uuid, current_setting('p.inc2')::uuid, current_setting('p.dig2'),
    current_setting('p.o2')::uuid, current_setting('p.b2')::uuid, 1, 'chat', null),
  '{"scope":"company_only"}'::jsonb,
  'SQL-41: after arming, un-negotiated chat on an uncommitted computer returns company_only'
);

-- =========================================================================
-- SQL-31: Real 0573 account deletion completion cascades active & withdrawn affirmations.
-- =========================================================================
select set_config('p.odel', pg_temp.make_owner('PA-ODEL')::text, true);
select set_config('p.adel1', pg_temp.make_agent(current_setting('p.odel')::uuid, 'PA-ADEL1', true)::text, true);
select set_config('p.adel2', pg_temp.make_agent(current_setting('p.odel')::uuid, 'PA-ADEL2', false)::text, true);
select set_config('p.okeep', pg_temp.make_owner('PA-OKEEP')::text, true);
select set_config('p.akeep', pg_temp.make_agent(current_setting('p.okeep')::uuid, 'PA-AKEEP', true)::text, true);

-- odel has one active row (adel1) and one withdrawn row (adel2); okeep has one active row (akeep).
select pg_temp.dest_write(current_setting('p.odel')::uuid, current_setting('p.adel1')::uuid, 'atum.model-choice/1.4', gen_random_uuid(), 0, 'atum', 'nguyet-thuc', 'medium');
select pg_temp.dest_write(current_setting('p.odel')::uuid, current_setting('p.adel2')::uuid, 'atum.model-choice/1.4', gen_random_uuid(), 0, 'atum', 'nhat-thuc', 'medium');
select atum.agent_managed_selection_withdraw(current_setting('p.odel')::uuid, current_setting('p.adel2')::uuid,
  jsonb_build_object('profile', 'atum.payment-authority/1', 'requestId', gen_random_uuid(), 'expectedRevision', 1));
select pg_temp.dest_write(current_setting('p.okeep')::uuid, current_setting('p.akeep')::uuid, 'atum.model-choice/1.4', gen_random_uuid(), 0, 'atum', 'nguyet-thuc', 'medium');

select is(
  (select count(*)::int from atum_private.agent_managed_selections where owner = current_setting('p.odel')::uuid),
  2,
  'SQL-31 prep: deleting owner has 2 affirmation rows (1 active, 1 withdrawn)'
);

-- Run real 0573 account deletion completion sequence for odel.
select set_config('p.del_req', gen_random_uuid()::text, true);
insert into atum_private.account_deletion_requests(
  id, principal, idempotency_key, body_digest, recovery_bearer_hash,
  status_token_hash, mas_subject, completes_by, apple_code_presented
) values (
  current_setting('p.del_req')::uuid, current_setting('p.odel')::uuid, 'pa-del-0637',
  repeat('a', 64), repeat('b', 64), repeat('c', 64), 'PA-ODEL', clock_timestamp() + interval '29 days', false
);
update atum.principals set state = 'deleting' where id = current_setting('p.odel')::uuid;
select atum.account_deletion_confirm_lock(current_setting('p.del_req')::uuid, repeat('c', 64));
insert into atum_private.account_deletion_steps(request, system, ordinal, state)
  select current_setting('p.del_req')::uuid, s, o, case when s = 'principal' then 'running' else 'done' end
  from unnest(array['turns_and_cloud','apps_and_agents','drive','knowledge','storage','commerce',
    'apple_and_google','matrix','telemetry','principal']) with ordinality t(s, o);
select set_config('p.del_prep', atum_private.account_deletion_operator_prepare(current_setting('p.del_req')::uuid, 'ops.pa0637.test')::text, true);
select atum_private.account_deletion_operator_shutdown(
  current_setting('p.del_req')::uuid, 'ops.pa0637.test', current_setting('p.del_prep')::jsonb,
  '{"drained":true,"stopped":true,"credentialsRevoked":true,"storageFenced":true,"workspaceReconciled":true}'
);
update atum_private.cloud_enrollments set state = 'revoked' where owner = current_setting('p.odel')::uuid;
update atum.matrix_executors set state = 'revoked' where owner = current_setting('p.odel')::uuid;
set local session authorization account_deletion_verifier;
select atum_private.account_deletion_attest_legacy(
  current_setting('p.del_req')::uuid, current_setting('p.odel')::uuid, null, null, repeat('f', 64)
);
reset session authorization;
set local session authorization account_deletion_operator;
select atum_private.account_deletion_operator_legacy(
  current_setting('p.del_req')::uuid, 'ops.pa0637.test', null, null
);
reset session authorization;
select is(
  atum_private.account_deletion_operator_step(current_setting('p.del_req')::uuid, 'principal', 'verified', 'ops.pa0637.test'),
  'done',
  'SQL-31: real 0573 account deletion completes cleanly'
);
select is(
  (select count(*)::int from atum_private.agent_managed_selections where owner = current_setting('p.odel')::uuid),
  0,
  'SQL-31: erased owner has 0 rows remaining in agent_managed_selections'
);
select is(
  (select count(*)::int from atum_private.agent_managed_selections where owner = current_setting('p.okeep')::uuid and state = 'active'),
  1,
  'SQL-31: other owner active affirmation row remains intact'
);

-- =========================================================================
-- SQL-33 & SQL-35: Provisioned role boundary checks (when roles exist in cluster).
-- Note: verify-payment-authority-p1-native.py also runs both rendered login scripts
-- twice and asserts these live roles; here we verify role-level privilege boundary
-- if roles are already provisioned or via isolated test roles in this transaction.
-- =========================================================================
do $$
begin
  if not exists (select 1 from pg_roles where rolname = 'atum_host_bridge') then
    create role atum_host_bridge login noinherit nosuperuser nocreatedb nocreaterole nobypassrls;
  end if;
  if not exists (select 1 from pg_roles where rolname = 'atum_gateway_billing') then
    create role atum_gateway_billing login noinherit nosuperuser nocreatedb nocreaterole nobypassrls;
  end if;
  grant usage on schema atum to atum_host_bridge, atum_gateway_billing;
  grant execute on function
    atum.host_payment_authority(uuid, uuid, text, uuid, uuid, bigint),
    atum.host_payment_authority_commit(uuid, uuid, text),
    atum.host_payment_authority_floor(uuid)
    to atum_host_bridge;
  grant execute on function
    atum.host_key_release(uuid, uuid, text, uuid, uuid, bigint, text, text)
    to atum_gateway_billing;
end $$;

select ok(
  has_function_privilege('atum_host_bridge', 'atum.host_payment_authority(uuid,uuid,text,uuid,uuid,bigint)', 'EXECUTE')
  and has_function_privilege('atum_host_bridge', 'atum.host_payment_authority_commit(uuid,uuid,text)', 'EXECUTE')
  and has_function_privilege('atum_host_bridge', 'atum.host_payment_authority_floor(uuid)', 'EXECUTE')
  and not has_function_privilege('atum_host_bridge', 'atum.host_key_release(uuid,uuid,text,uuid,uuid,bigint,text,text)', 'EXECUTE')
  and not has_function_privilege('atum_host_bridge', 'atum.payment_authority_arm()', 'EXECUTE')
  and not has_function_privilege('atum_host_bridge', 'atum.agent_managed_selection_withdraw(uuid,uuid,jsonb)', 'EXECUTE')
  and not has_table_privilege('atum_host_bridge', 'atum_private.agent_managed_selections', 'SELECT')
  and not has_table_privilege('atum_host_bridge', 'atum_private.payment_authority_policy', 'SELECT')
  and not has_table_privilege('atum_host_bridge', 'atum_private.agent_runtime_hosts', 'SELECT'),
  'SQL-33: atum_host_bridge executes only the 3 bridge functions and reads no tables'
);
select ok(
  has_function_privilege('atum_gateway_billing', 'atum.host_key_release(uuid,uuid,text,uuid,uuid,bigint,text,text)', 'EXECUTE')
  and not has_function_privilege('atum_gateway_billing', 'atum.host_payment_authority(uuid,uuid,text,uuid,uuid,bigint)', 'EXECUTE')
  and not has_function_privilege('atum_gateway_billing', 'atum.host_payment_authority_commit(uuid,uuid,text)', 'EXECUTE')
  and not has_function_privilege('atum_gateway_billing', 'atum.host_payment_authority_floor(uuid)', 'EXECUTE')
  and not has_function_privilege('atum_gateway_billing', 'atum.payment_authority_arm()', 'EXECUTE')
  and not has_function_privilege('atum_gateway_billing', 'atum.agent_managed_selection_withdraw(uuid,uuid,jsonb)', 'EXECUTE')
  and not has_table_privilege('atum_gateway_billing', 'atum_private.agent_managed_selections', 'SELECT')
  and not has_table_privilege('atum_gateway_billing', 'atum_private.payment_authority_policy', 'SELECT')
  and not has_table_privilege('atum_gateway_billing', 'atum_private.agent_runtime_hosts', 'SELECT'),
  'SQL-35: atum_gateway_billing executes host_key_release only and reads no new tables'
);

-- Live execution as atum_host_bridge and atum_gateway_billing!
set local role atum_host_bridge;
select set_config('p.br_dec', atum.host_payment_authority(
  current_setting('p.comp1')::uuid, current_setting('p.inc1')::uuid, current_setting('p.dig1'),
  current_setting('p.o1')::uuid, current_setting('p.a1')::uuid, 1
)::text, true);
select set_config('p.br_flr', atum.host_payment_authority_floor(current_setting('p.comp1')::uuid), true);
select set_config('p.br_cmt', atum.host_payment_authority_commit(
  current_setting('p.comp1')::uuid, current_setting('p.inc1')::uuid, current_setting('p.dig1')
)::text, true);
reset role;
select is(
  (current_setting('p.br_dec')::jsonb->>'decision') || '/' || current_setting('p.br_flr')
    || '/' || (current_setting('p.br_cmt')::jsonb->>'profile'),
  'authorized/atum.payment-authority/1/atum.payment-authority/1',
  'SQL-33: live calls as atum_host_bridge succeed for decision, floor, and commit'
);

set local role atum_gateway_billing;
select set_config('p.gw_rel', atum.host_key_release(
  current_setting('p.comp1')::uuid, current_setting('p.inc1')::uuid, current_setting('p.dig1'),
  current_setting('p.o1')::uuid, current_setting('p.a1')::uuid, 1, 'chat',
  current_setting('p.br_dec')::jsonb->>'decisionId'
)::text, true);
reset role;
select is(
  current_setting('p.gw_rel')::jsonb,
  jsonb_build_object('scope', 'managed', 'keyHash', repeat('9', 64)),
  'SQL-35: live call as atum_gateway_billing releases managed keyHash'
);

select * from finish();
rollback;
