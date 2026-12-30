begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(77);

-- From one account to many: per-owner bounds on executor creation, session re-issue and
-- never-enrolled tombstones, and an app proxy's identity provisioned for its own owner.

-- ── Surface ─────────────────────────────────────────────────────────────────────────────
select has_function('atum_private','matrix_owner_bound',array['uuid','text'],'the per-owner bound exists');
select has_function('atum','matrix_app_proxy_provision_begin',array['uuid','uuid'],'app-proxy provisioning begin exists');
select has_function('atum','matrix_app_proxy_provision_finish',array['uuid','uuid','text','text','text'],
  'app-proxy provisioning finish exists');
select ok(has_function_privilege('service_role',f,'EXECUTE') and not has_function_privilege('anon',f,'EXECUTE')
  and not has_function_privilege('authenticated',f,'EXECUTE') and not has_function_privilege('public',f,'EXECUTE'),
  f||' is service-only')
from unnest(array['atum_private.matrix_owner_bound(uuid,text)','atum_private.matrix_executor_begin(uuid,uuid,text,uuid,uuid,uuid)',
  'atum.matrix_app_proxy_provision_begin(uuid,uuid)','atum.matrix_app_proxy_provision_finish(uuid,uuid,text,text,text)']) f;
select ok((select relrowsecurity from pg_class where oid='atum_private.matrix_app_proxy_reservations'::regclass),
  'app-proxy reservations have RLS enabled');
select ok(not has_table_privilege('service_role','atum_private.matrix_app_proxy_reservations','SELECT')
  and not has_table_privilege('anon','atum_private.matrix_app_proxy_reservations','SELECT')
  and not has_table_privilege('authenticated','atum_private.matrix_app_proxy_reservations','SELECT')
  and not has_table_privilege('public','atum_private.matrix_app_proxy_reservations','SELECT'),
  'app-proxy reservations are reachable only through the functions');
select is((select count(*) from pg_proc p join pg_namespace n on n.oid=p.pronamespace
  where ((n.nspname,p.proname) in (('atum_private','matrix_owner_bound'),('atum','matrix_app_proxy_provision_begin'),
    ('atum','matrix_app_proxy_provision_finish'))
    or (n.nspname='atum_private' and p.proname='matrix_executor_begin'))
  and not exists (select 1 from unnest(coalesce(p.proconfig,'{}')) c where c like 'search_path=%pg_temp')), 0::bigint,
  'every function 0150 creates or replaces searches pg_temp last');
select throws_ok($$select atum_private.matrix_owner_bound(gen_random_uuid(),'unknown')$$,'P0001','matrix_invalid',
  'an unknown bound is refused, never silently unbounded');
select throws_ok($$select atum_private.matrix_owner_bound(null,'create')$$,'P0001','matrix_invalid',
  'a bound always names its owner');

-- ── Fixtures: three owners, each with a default agent ───────────────────────────────────
select set_config('t.a',atum.matrix_resolve_principal('https://issuer.example','g4-owner-a')->>'principal',true);
select set_config('t.b',atum.matrix_resolve_principal('https://issuer.example','g4-owner-b')->>'principal',true);
select set_config('t.c',atum.matrix_resolve_principal('https://issuer.example','g4-owner-c')->>'principal',true);
select lives_ok($$select atum.matrix_assign_agent(current_setting('t.a')::uuid,'https://issuer.example','g4-agent-a','@g4-agent-a:example');
  select atum.matrix_assign_agent(current_setting('t.b')::uuid,'https://issuer.example','g4-agent-b','@g4-agent-b:example');
  select atum.matrix_assign_agent(current_setting('t.c')::uuid,'https://issuer.example','g4-agent-c','@g4-agent-c:example')$$,
  'three people each have their default agent');

-- ── Executor creation: 60 an hour per owner ─────────────────────────────────────────────
create temporary table g4_created(id uuid primary key) on commit drop;
select is((select count(*) from (select atum.matrix_executor_begin(current_setting('t.a')::uuid,x.id,'enroll')->>'action' act
    from (select gen_random_uuid() id from generate_series(1,60)) x) r where act='create'),60::bigint,
  'an owner enrolls sixty new executors within the hour');
insert into g4_created select id from atum.matrix_executors where owner=current_setting('t.a')::uuid;
select is((select count(*) from g4_created),60::bigint,'each enrollment left its creating row');
select set_config('t.refused',gen_random_uuid()::text,true);
select throws_ok(format('select atum.matrix_executor_begin(%L,%L,''enroll'')',current_setting('t.a'),current_setting('t.refused')),
  'PT429','matrix_rate_limited','the sixty-first new executor in the hour is refused with 429');
select ok(not exists(select 1 from atum.matrix_executors where id=current_setting('t.refused')::uuid),
  'a refused enrollment leaves no executor row (its transaction rolls back)');
select is(atum.matrix_executor_begin(current_setting('t.b')::uuid,gen_random_uuid(),'enroll')->>'action','create',
  'another owner is unaffected: the bound is per owner');
select throws_ok(format('select atum.matrix_executor_begin(%L,%L,''enroll'')',current_setting('t.a'),
  (select id from g4_created limit 1)),'P0001','matrix_pending',
  'an existing in-flight enrollment still answers pending, not 429: replays never count');
select is(atum.matrix_executor_begin(current_setting('t.a')::uuid,(select id from g4_created order by id limit 1),'revoke')->>'action',
  'pending','withdrawing an existing executor is never bounded, even at the limit');
do $$
declare detail text;
begin
  perform atum.matrix_executor_begin(current_setting('t.a')::uuid,gen_random_uuid(),'enroll');
  raise exception 'expected a refusal';
exception when sqlstate 'PT429' then
  get stacked diagnostics detail = pg_exception_detail;
  perform set_config('t.retry',detail,true);
end $$;
select ok(current_setting('t.retry') ~ '^[0-9]+$' and current_setting('t.retry')::integer between 1 and 3600,
  'the refusal names the seconds until the hourly window ends');

-- ── Never-enrolled tombstones: 60 an hour per owner ─────────────────────────────────────
select is((select count(*) from (select atum.matrix_executor_begin(current_setting('t.a')::uuid,gen_random_uuid(),'revoke')->>'action' act
    from generate_series(1,60)) r where act='done'),60::bigint,
  'DELETE of a never-enrolled UUID leaves a revoked tombstone, sixty times in the hour');
select throws_ok(format('select atum.matrix_executor_begin(%L,%L,''revoke'')',current_setting('t.a'),current_setting('t.refused')),
  'PT429','matrix_rate_limited','the sixty-first never-enrolled tombstone in the hour is refused with 429');
select ok(not exists(select 1 from atum.matrix_executors where id=current_setting('t.refused')::uuid),
  'a refused tombstone leaves no row');
select is((select count(*) from atum.matrix_executors where owner=current_setting('t.a')::uuid and state='revoked'),60::bigint,
  'tombstone growth stops at the bound');
select is(atum.matrix_executor_begin(current_setting('t.a')::uuid,(select id from g4_created order by id offset 1 limit 1),'revoke')->>'action',
  'pending','an existing executor is still withdrawn after both bounds are reached');
select is(atum.matrix_executor_begin(current_setting('t.b')::uuid,gen_random_uuid(),'revoke')->>'action','done',
  'another owner can still leave a tombstone');

-- ── Session re-issue: 300 an hour per owner ─────────────────────────────────────────────
select set_config('t.cx',gen_random_uuid()::text,true);
select set_config('t.cop',atum.matrix_executor_begin(current_setting('t.c')::uuid,current_setting('t.cx')::uuid,'enroll')->>'operationId',true);
select ok(atum.matrix_executor_finish(current_setting('t.c')::uuid,current_setting('t.cx')::uuid,current_setting('t.cop')::uuid,
  'G4Session1',clock_timestamp()+interval '1 hour'),'the fixture executor is active');
do $$ begin
  for i in 1..299 loop perform atum_private.matrix_owner_bound(current_setting('t.c')::uuid,'rotate'); end loop;
end $$;
select set_config('t.rot',atum.matrix_executor_begin(current_setting('t.c')::uuid,current_setting('t.cx')::uuid,'enroll')::text,true);
select is(current_setting('t.rot')::jsonb->>'action','rotate','the three-hundredth session re-issue in the hour is allowed');
select ok(atum.matrix_executor_finish(current_setting('t.c')::uuid,current_setting('t.cx')::uuid,
  (current_setting('t.rot')::jsonb->>'operationId')::uuid,'G4Session1',clock_timestamp()+interval '1 hour'),
  'the re-issued session is active again');
select throws_ok(format('select atum.matrix_executor_begin(%L,%L,''enroll'')',current_setting('t.c'),current_setting('t.cx')),
  'PT429','matrix_rate_limited','the next re-issue in the hour is refused with 429');
select is((select state from atum.matrix_executors where id=current_setting('t.cx')::uuid),'active',
  'a refused re-issue leaves the executor active with its current session');
select is(atum.matrix_executor_begin(current_setting('t.c')::uuid,current_setting('t.cx')::uuid,'revoke')->>'action','revoke',
  'an owner at the re-issue bound still revokes its session');

-- ── The daily creation bound ────────────────────────────────────────────────────────────
select set_config('t.d',atum.matrix_resolve_principal('https://issuer.example','g4-owner-d')->>'principal',true);
select lives_ok($$select atum.matrix_assign_agent(current_setting('t.d')::uuid,'https://issuer.example','g4-agent-d','@g4-agent-d:example')$$,
  'a fourth person has their default agent');
insert into atum.rate_limits(bucket,window_start,count)
  values('matrix-executor-create-86400:'||current_setting('t.d'),
    to_timestamp(floor(extract(epoch from clock_timestamp())/86400)*86400),240);
select throws_ok(format('select atum.matrix_executor_begin(%L,%L,''enroll'')',current_setting('t.d'),gen_random_uuid()),
  'PT429','matrix_rate_limited','after 240 new executors in the day the next is refused, whatever the hour');
insert into atum.rate_limits(bucket,window_start,count)
  values('matrix-executor-tombstone-86400:'||current_setting('t.d'),
    to_timestamp(floor(extract(epoch from clock_timestamp())/86400)*86400),200);
select set_config('t.dt',gen_random_uuid()::text,true);
select throws_ok(format('select atum.matrix_executor_begin(%L,%L,''revoke'')',current_setting('t.d'),current_setting('t.dt')),
  'PT429','matrix_rate_limited','after 200 never-enrolled tombstones in the day the next is refused, whatever the hour');
select ok(not exists(select 1 from atum.matrix_executors where id=current_setting('t.dt')::uuid),
  'the refused daily tombstone leaves no row');

-- ── A named agent's executors count against the same owner ─────────────────────────────
select set_config('t.e',atum.matrix_resolve_principal('https://issuer.example','g4-owner-e')->>'principal',true);
select lives_ok($$select atum.matrix_assign_agent(current_setting('t.e')::uuid,'https://issuer.example','g4-agent-e','@g4-agent-e:example')$$,
  'a fifth person has their default agent');
select set_config('t.er',gen_random_uuid()::text,true);
select set_config('t.eu',atum.matrix_agent_create_begin(current_setting('t.e')::uuid,current_setting('t.er')::uuid,'Second')->>'username',true);
select set_config('t.e2',atum.matrix_agent_create_finish(current_setting('t.e')::uuid,current_setting('t.er')::uuid,'https://issuer.example',
  'MASg4second','@'||current_setting('t.eu')||':example')->'agent'->>'principal',true);
select set_config('t.ex',gen_random_uuid()::text,true);
select set_config('t.eb',atum.matrix_agent_executor_begin(current_setting('t.e')::uuid,current_setting('t.e2')::uuid,
  current_setting('t.ex')::uuid,'enroll')::text,true);
select is(current_setting('t.eb')::jsonb->>'agentPrincipal',current_setting('t.e2'),'the named agent''s executor enrolls');
select ok(atum.matrix_executor_finish(current_setting('t.e')::uuid,current_setting('t.ex')::uuid,
  (current_setting('t.eb')::jsonb->>'operationId')::uuid,'G4Named1',clock_timestamp()+interval '1 hour'),'and becomes active');
do $$ begin
  for i in 1..299 loop perform atum_private.matrix_owner_bound(current_setting('t.e')::uuid,'rotate'); end loop;
end $$;
select set_config('t.eb',atum.matrix_agent_executor_begin(current_setting('t.e')::uuid,current_setting('t.e2')::uuid,
  current_setting('t.ex')::uuid,'enroll')::text,true);
select is(current_setting('t.eb')::jsonb->>'action','rotate','a named agent''s re-issue takes the owner''s last re-issue of the hour');
select ok(atum.matrix_executor_finish(current_setting('t.e')::uuid,current_setting('t.ex')::uuid,
  (current_setting('t.eb')::jsonb->>'operationId')::uuid,'G4Named1',clock_timestamp()+interval '1 hour'),'and completes');
select throws_ok(format('select atum.matrix_agent_executor_begin(%L,%L,%L,''enroll'')',current_setting('t.e'),current_setting('t.e2'),
  current_setting('t.ex')),'PT429','matrix_rate_limited','the named agent''s next re-issue meets the owner''s bound');
do $$ begin
  for i in 1..59 loop perform atum_private.matrix_owner_bound(current_setting('t.e')::uuid,'create'); end loop;
  for i in 1..60 loop perform atum_private.matrix_owner_bound(current_setting('t.e')::uuid,'tombstone'); end loop;
end $$;
select throws_ok(format('select atum.matrix_agent_executor_begin(%L,%L,%L,''enroll'')',current_setting('t.e'),current_setting('t.e2'),
  gen_random_uuid()),'PT429','matrix_rate_limited','a named agent''s new executor meets the owner''s creation bound');
select throws_ok(format('select atum.matrix_agent_executor_begin(%L,%L,%L,''revoke'')',current_setting('t.e'),current_setting('t.e2'),
  gen_random_uuid()),'PT429','matrix_rate_limited','a named agent''s never-enrolled tombstone meets the owner''s tombstone bound');
select is(atum.matrix_agent_executor_begin(current_setting('t.e')::uuid,current_setting('t.e2')::uuid,current_setting('t.ex')::uuid,'revoke')->>'action',
  'revoke','the named agent''s executor is still withdrawn at every bound');

-- ── An app proxy's identity, provisioned for its owner ──────────────────────────────────
-- An eligible, uncohorted app and one person's own ready link, built through the
-- canonical consent functions (as scripts/matrix-authority/app-connection-proof.mjs does).
select set_config('t.app',gen_random_uuid()::text,true);
select set_config('t.ver',gen_random_uuid()::text,true);
insert into atum.apps(id,slug,display_name,verification_tier)
  values(current_setting('t.app')::uuid,'g4-proxy-'||left(current_setting('t.app'),8),'G4 proxy','unverified');
insert into atum.app_versions(id,app_id,version,runtime_kind,protocol_version,config_digest,status,conformance_status,conformance_evidence_digest)
  values(current_setting('t.ver')::uuid,current_setting('t.app')::uuid,'1.0.0','internal',2,repeat('1',64),'approved','passed',repeat('2',64));
update atum.apps set active_version_id=current_setting('t.ver')::uuid,status='active',launch_policy='linked_only',connection_required=true
  where id=current_setting('t.app')::uuid;
insert into atum.app_claim_return_uris(app_id,app_version_id,return_uri)
  values(current_setting('t.app')::uuid,current_setting('t.ver')::uuid,'https://g4-proxy.example/linked');
select lives_ok($$select atum.configure_app_launch_eligibility(current_setting('t.app')::uuid,true,'G4 disposable proof',false)$$,
  'the app is eligible and not cohort-gated');
select set_config('t.p',atum.matrix_resolve_principal('https://issuer.example','g4-proxy-owner')->>'principal',true);
select set_config('t.q',atum.matrix_resolve_principal('https://issuer.example','g4-proxy-stranger')->>'principal',true);
select set_config('t.init',atum.matrix_issue_app_link_initiation_v2(current_setting('t.p')::uuid,current_setting('t.app')::uuid,'desktop',
  repeat('a',64),repeat('b',64),'http://127.0.0.1:54321/atum/app-link/'||repeat('C',43),120,1800)->>'initiation_id',true);
select is(atum.bind_app_link_initiation_v2(repeat('a',64),repeat('b',64))->>'principal',current_setting('t.p'),
  'the provider binds the owner''s own initiation');
select set_config('t.claim',atum.create_bound_app_claim(current_setting('t.app')::uuid,current_setting('t.ver')::uuid,
  repeat('E',43),gen_random_uuid()::text,600,'https://g4-proxy.example/linked',repeat('c',64),repeat('d',64),repeat('b',64))->>'claim_id',true);
select is(atum.matrix_attach_app_claim(repeat('c',64),repeat('e',64))->>'initiation_id',current_setting('t.init'),
  'the provider-attested claim attaches to that initiation');
select lives_ok($$select atum.matrix_confirm_app_link(current_setting('t.p')::uuid,current_setting('t.app')::uuid,
  current_setting('t.init')::uuid,repeat('e',64))$$,'the owner confirms with the native return proof');
update atum.app_claim_lifecycle_outbox set delivered_at=clock_timestamp() where claim_id=current_setting('t.claim')::uuid;
select isnt(atum.matrix_app_proxy_context(current_setting('t.p')::uuid,current_setting('t.app')::uuid),null::jsonb,
  'the owner''s link is ready');

select throws_ok(format('select atum.matrix_app_proxy_provision_begin(%L,%L)',current_setting('t.q'),current_setting('t.app')),
  'P0001','matrix_denied','a person without their own ready link is refused before any MAS account exists');
select ok(not exists(select 1 from atum_private.matrix_app_proxy_reservations where owner=current_setting('t.q')::uuid),
  'and nothing is reserved for them');
select throws_ok(format('select atum.matrix_app_proxy_provision_finish(%L,%L,%L,%L,%L)',current_setting('t.q'),current_setting('t.app'),
  'https://issuer.example','MASforged','@agent-00000000000000000000:example'),'P0001','matrix_invalid',
  'finish binds nothing without a reservation');
select set_config('t.begin',atum.matrix_app_proxy_provision_begin(current_setting('t.p')::uuid,current_setting('t.app')::uuid)::text,true);
select is(current_setting('t.begin')::jsonb->>'state','create','the owner gets a reservation');
select ok(current_setting('t.begin')::jsonb->>'username' ~ '^agent-[0-9a-f]{20}$','the reserved MAS username is random and unguessable');
select is(atum.matrix_app_proxy_provision_begin(current_setting('t.p')::uuid,current_setting('t.app')::uuid),current_setting('t.begin')::jsonb,
  'a retry reuses the same reservation');
select throws_ok(format('select atum.matrix_app_proxy_provision_finish(%L,%L,%L,%L,%L)',current_setting('t.p'),current_setting('t.app'),
  'https://issuer.example','MASother','@agent-ffffffffffffffffffff:example'),'P0001','matrix_invalid',
  'only the reserved account can be bound');
select set_config('t.user','@'||(current_setting('t.begin')::jsonb->>'username')||':example',true);
select set_config('t.finish',atum.matrix_app_proxy_provision_finish(current_setting('t.p')::uuid,current_setting('t.app')::uuid,
  'https://issuer.example','MASg4proxy',current_setting('t.user'))::text,true);
select is(current_setting('t.finish')::jsonb->>'state','bound','finish binds the reserved account');
select is(current_setting('t.finish')::jsonb->>'matrixUser',current_setting('t.user'),'as the reserved Matrix user');
select is((select kind from atum.principals where id=(current_setting('t.finish')::jsonb->>'agentPrincipal')::uuid),'app',
  'the proxy is an app principal of its own');
select is((select installation_id from atum.matrix_agents where principal=(current_setting('t.finish')::jsonb->>'agentPrincipal')::uuid),
  (atum.matrix_app_proxy_context(current_setting('t.p')::uuid,current_setting('t.app')::uuid)->>'installationId')::uuid,
  'bound to the owner''s own installation');
select ok(not exists(select 1 from atum.assistants where principal=(current_setting('t.finish')::jsonb->>'agentPrincipal')::uuid),
  'an app proxy is not an assistant');
select is(atum.matrix_app_proxy_provision_finish(current_setting('t.p')::uuid,current_setting('t.app')::uuid,
  'https://issuer.example','MASg4proxy',current_setting('t.user')),current_setting('t.finish')::jsonb,'a repeated finish is idempotent');
select throws_ok(format('select atum.matrix_app_proxy_provision_finish(%L,%L,%L,%L,%L)',current_setting('t.p'),current_setting('t.app'),
  'https://issuer.example','MASdifferent',current_setting('t.user')),'P0001','matrix_conflict',
  'a different MAS account never replaces the binding');
select is(atum.matrix_app_proxy_provision_begin(current_setting('t.p')::uuid,current_setting('t.app')::uuid),current_setting('t.finish')::jsonb,
  'afterwards begin reports the binding');
select throws_ok($$select atum.matrix_resolve_principal('https://issuer.example','MASg4proxy')$$,'P0001','matrix_denied',
  'the proxy''s MAS account can never become a human principal');
select set_config('t.px',gen_random_uuid()::text,true);
select set_config('t.pb',atum.matrix_app_executor_begin(current_setting('t.p')::uuid,current_setting('t.app')::uuid,
  current_setting('t.ver')::uuid,current_setting('t.px')::uuid,'enroll')::text,true);
select is(current_setting('t.pb')::jsonb->>'agentPrincipal',current_setting('t.finish')::jsonb->>'agentPrincipal',
  'the owner can now enroll the app proxy''s executor');
select throws_ok(format('select atum.matrix_app_executor_begin(%L,%L,%L,%L,''enroll'')',current_setting('t.q'),current_setting('t.app'),
  current_setting('t.ver'),gen_random_uuid()),'P0001','matrix_denied','another person still cannot enroll it');

-- The app proxy's executors count against the same owner.
select ok(atum.matrix_executor_finish(current_setting('t.p')::uuid,current_setting('t.px')::uuid,
  (current_setting('t.pb')::jsonb->>'operationId')::uuid,'G4Proxy1',clock_timestamp()+interval '1 hour'),'the proxy executor is active');
do $$ begin
  for i in 1..299 loop perform atum_private.matrix_owner_bound(current_setting('t.p')::uuid,'rotate'); end loop;
end $$;
select set_config('t.pb',atum.matrix_app_executor_begin(current_setting('t.p')::uuid,current_setting('t.app')::uuid,
  current_setting('t.ver')::uuid,current_setting('t.px')::uuid,'enroll')::text,true);
select is(current_setting('t.pb')::jsonb->>'action','rotate','an app proxy''s re-issue takes the owner''s last re-issue of the hour');
select ok(atum.matrix_executor_finish(current_setting('t.p')::uuid,current_setting('t.px')::uuid,
  (current_setting('t.pb')::jsonb->>'operationId')::uuid,'G4Proxy1',clock_timestamp()+interval '1 hour'),'and completes');
select throws_ok(format('select atum.matrix_app_executor_begin(%L,%L,%L,%L,''enroll'')',current_setting('t.p'),current_setting('t.app'),
  current_setting('t.ver'),current_setting('t.px')),'PT429','matrix_rate_limited','the app proxy''s next re-issue meets the owner''s bound');
do $$ begin
  for i in 1..59 loop perform atum_private.matrix_owner_bound(current_setting('t.p')::uuid,'create'); end loop;
  for i in 1..60 loop perform atum_private.matrix_owner_bound(current_setting('t.p')::uuid,'tombstone'); end loop;
end $$;
select throws_ok(format('select atum.matrix_app_executor_begin(%L,%L,%L,%L,''enroll'')',current_setting('t.p'),current_setting('t.app'),
  current_setting('t.ver'),gen_random_uuid()),'PT429','matrix_rate_limited','an app proxy''s new executor meets the owner''s creation bound');
select throws_ok(format('select atum.matrix_app_executor_begin(%L,%L,null,%L,''revoke'')',current_setting('t.p'),current_setting('t.app'),
  gen_random_uuid()),'PT429','matrix_rate_limited','an app proxy''s never-enrolled tombstone meets the owner''s tombstone bound');
select is(atum.matrix_app_executor_begin(current_setting('t.p')::uuid,current_setting('t.app')::uuid,null,current_setting('t.px')::uuid,
  'revoke')->>'action','revoke','the app proxy''s executor is still withdrawn at every bound');
update atum.principals set state='suspended' where id=current_setting('t.p')::uuid;
select throws_ok(format('select atum.matrix_app_proxy_provision_begin(%L,%L)',current_setting('t.p'),current_setting('t.app')),
  'P0001','matrix_denied','a suspended owner provisions nothing');
update atum.principals set state='active' where id=current_setting('t.p')::uuid;

select * from finish();
rollback;
