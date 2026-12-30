begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(50);
\ir ../../scripts/cloud-file-test-fixture.sql
-- 0290: full-power Google for every agent the account owns.  Sections: A the scope set, B connecting Google changes nothing about
-- how the assistant answers (the failure 0241 alone would cause), C the controller mint without a latch or a grant rewrite, D who may
-- still mint, E disconnect, F the same calls as the roles production uses.

create function pg_temp.err(p_sql text) returns text language plpgsql as $$
declare v_state text; v_msg text; v_detail text;
begin
  execute p_sql; return 'no error';
exception when others then
  get stacked diagnostics v_state=returned_sqlstate,v_msg=message_text,v_detail=pg_exception_detail;
  return v_state||':'||v_msg||coalesce(':'||nullif(v_detail,''),'');
end $$;

select set_config('g.operation','29000000-0000-4000-8000-000000000001',true);
select set_config('g.request','29000000-0000-4000-8000-000000000002',true);
select set_config('g.state_hash',repeat('a',64),true);
select set_config('g.cipher','v1.'||repeat('A',16)||'.'||repeat('B',22)||'.'||repeat('C',32),true);
-- The thirteen scopes, in order: the seven of 0241, then the six Hermes' google-workspace skill adds.
select set_config('g.scopes',array_to_json(array[
  'openid','https://www.googleapis.com/auth/userinfo.email',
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
  'https://www.googleapis.com/auth/documents'])::text,true);
select set_config('g.scopes7',array_to_json(array[
  'openid','https://www.googleapis.com/auth/userinfo.email',
  'https://www.googleapis.com/auth/gmail.readonly',
  'https://www.googleapis.com/auth/gmail.send',
  'https://www.googleapis.com/auth/calendar.calendarlist.readonly',
  'https://www.googleapis.com/auth/calendar.events',
  'https://www.googleapis.com/auth/drive.readonly'])::text,true);
create function pg_temp.scopes(p_json text) returns text[] language sql as $$
  select array(select jsonb_array_elements_text(p_json::jsonb))
$$;

-- ══ A. The scope set is Hermes' ══════════════════════════════════════════════════════════════════
select ok(atum_private.google_scopes_valid(pg_temp.scopes(current_setting('g.scopes'))),
  'the thirteen-scope set (Hermes'' eight, the identity pair and the three narrower ones of 0241) is the valid connection set');
select ok(not atum_private.google_scopes_valid(pg_temp.scopes(current_setting('g.scopes7'))),
  'the former seven-scope set is no longer a valid connection set');
select ok((select bool_and(not atum_private.google_scopes_valid(array_remove(pg_temp.scopes(current_setting('g.scopes')),s)))
    from unnest(pg_temp.scopes(current_setting('g.scopes'))) s),
  'every one of the thirteen is required: dropping any single scope is refused');
select ok(not atum_private.google_scopes_valid(pg_temp.scopes(current_setting('g.scopes'))||array['https://mail.google.com/'])
    and not atum_private.google_scopes_valid(array(select s from unnest(pg_temp.scopes(current_setting('g.scopes'))) s order by s)),
  'an extra scope, or the right scopes in another order, is refused');
select ok(has_function_privilege('service_role','atum.google_controller_token_prepare(uuid,text,jsonb)','EXECUTE')
    and has_function_privilege('service_role','atum.google_controller_token_confirm(uuid,text,jsonb,bigint)','EXECUTE')
    and has_function_privilege('service_role','atum.google_connection_status(uuid)','EXECUTE')
    and not has_function_privilege('authenticated','atum.google_controller_token_prepare(uuid,text,jsonb)','EXECUTE')
    and not has_function_privilege('anon','atum.google_controller_token_confirm(uuid,text,jsonb,bigint)','EXECUTE')
    and not has_function_privilege('ledger_service','atum.google_controller_token_prepare(uuid,text,jsonb)','EXECUTE'),
  'the replaced controller entry points keep their privileges: only the service role executes them');
select ok(not has_function_privilege('service_role','atum_private.google_scopes_valid(text[])','EXECUTE')
    and not has_function_privilege('service_role','atum_private.google_route_state(uuid,uuid)','EXECUTE')
    and not has_function_privilege('authenticated','atum_private.google_route_state(uuid,uuid)','EXECUTE')
    and not has_function_privilege('anon','atum_private.google_scopes_valid(text[])','EXECUTE'),
  'and the replaced helpers stay private even from the service role');

-- ══ B. Connecting Google does not change how the assistant answers ═══════════════════════════════
create temporary table begun on commit drop as select atum.google_connection_begin(
  current_setting('f.owner')::uuid,jsonb_build_object(
    'profile','atum.google-connection/1','requestId',current_setting('g.request'),
    'operationId',current_setting('g.operation'),'returnTo','desktop',
    'stateHash',current_setting('g.state_hash'),
    'verifierCiphertext',current_setting('g.cipher'),'keyVersion',1)) r;
select is((select r->>'state' from begun),'pending','a valid owner connect starts one pending operation');
create temporary table taken on commit drop as select atum.google_connection_callback_take(
  current_setting('g.state_hash')) r;
select is((select r->>'state' from taken),'exchange','the callback consumes the state digest once');
select is(pg_temp.err(format($q$select atum.google_connection_callback_finish(%L,
    jsonb_build_object('profile','atum.google-connection/1','state','connected',
      'refreshCiphertext',%L,'keyVersion',1,'scopes',%L::jsonb))$q$,
    current_setting('g.operation'),current_setting('g.cipher'),current_setting('g.scopes7'))),
  'P0001:matrix_invalid','a callback that stored only the former seven scopes is refused');
create temporary table connected on commit drop as select atum.google_connection_callback_finish(
  current_setting('g.operation')::uuid,jsonb_build_object(
    'profile','atum.google-connection/1','state','connected',
    'refreshCiphertext',current_setting('g.cipher'),'keyVersion',1,
    'scopes',current_setting('g.scopes')::jsonb)) r;
select is((select r->>'state' from connected),'connected','a callback carrying the thirteen scopes activates the account grant');
select ok((select refresh_ciphertext=current_setting('g.cipher') and cardinality(scopes)=13
      and atum_private.google_scopes_valid(scopes)
    from atum_private.google_connections where owner=current_setting('f.owner')::uuid),
  'the database retains only sealed refresh custody and the exact thirteen scopes');
create temporary table ready on commit drop as select atum.google_connection_status(
  current_setting('f.owner')::uuid) r;
select ok((select r->>'state'='ready' and jsonb_array_length(r->'scopes')=13 and r->>'latchState'='none' from ready),
  'the ready status reports the thirteen scopes and no latch');
select is(atum_private.google_route_state(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid),'none',
  'with the account ready, the default assistant''s route state is none: there is no protected route');

-- The live grant of the turn already running, read before anything mints.
create temporary table grant_before on commit drop as
  select model_alias,aliases,model_choice,model_effort,model_policy_digest,model_context_tokens,model_output_tokens
  from atum_private.cloud_model_grants where invocation=current_setting('f.invocation')::uuid;
select ok((select model_alias<>'google-protected' and aliases<>'["google-protected"]'::jsonb from grant_before),
  'the running turn holds an ordinary model grant, not the protected alias');
select lease_token as lease from (select r->>'leaseToken' as lease_token from fl) q \gset

-- ══ C. The controller mint neither latches nor rewrites the grant ════════════════════════════════
select atum.google_controller_token_prepare('16100000-0000-4000-8000-000000000001',repeat('c',64),jsonb_build_object(
  'profile','atum.google-connection/1','operation','mint','requestId','29000000-0000-4000-8000-000000000014',
  'executorId',current_setting('f.executor'),'leaseToken',:'lease','invocationId',current_setting('f.invocation')))::text as prepared \gset
select ok((:'prepared'::jsonb)->>'ownerPrincipal'=current_setting('f.owner')
    and (:'prepared'::jsonb)->>'agentPrincipal'=current_setting('f.agent')
    and (:'prepared'::jsonb)->>'refreshCiphertext'=current_setting('g.cipher')
    and (:'prepared'::jsonb)->>'keyVersion'='1' and ((:'prepared'::jsonb)->>'revision')::integer=1,
  'controller preparation derives owner and agent from the live term and invocation and returns sealed custody only to Shell');
select ok((select array_agg(k order by k) from jsonb_object_keys(:'prepared'::jsonb) k)=array['agentPrincipal','keyVersion','latchedAt',
    'ownerPrincipal','refreshCiphertext','revision','scopes'],
  'the response keeps the seven keys the Shell parses');
select ok(atum_private.google_scopes_valid(pg_temp.scopes(((:'prepared'::jsonb)->'scopes')::text))
    and ((:'prepared'::jsonb)->>'latchedAt')::bigint=0,
  'it carries the thirteen scopes and latchedAt 0');
select is((select count(*)::integer from atum_private.google_agent_latches where owner=current_setting('f.owner')::uuid),0,
  'the first mint leaves no latch row');
select ok((select g.model_alias=b.model_alias and g.aliases=b.aliases and g.model_choice=b.model_choice
      and g.model_effort=b.model_effort and g.model_policy_digest=b.model_policy_digest
      and g.model_context_tokens=b.model_context_tokens and g.model_output_tokens=b.model_output_tokens
    from atum_private.cloud_model_grants g,grant_before b where g.invocation=current_setting('f.invocation')::uuid),
  'and it does not rewrite the running turn''s model grant: the assistant keeps its normal model');
select ok(atum.google_controller_token_confirm('16100000-0000-4000-8000-000000000001',repeat('c',64),jsonb_build_object(
    'profile','atum.google-connection/1','operation','mint','requestId','29000000-0000-4000-8000-000000000014',
    'executorId',current_setting('f.executor'),'leaseToken',:'lease','invocationId',current_setting('f.invocation')),1),
  'access token release rechecks the exact live term, invocation, connection revision and an agent of the account (not an app bot)');
select is((select r->>'state' from (select atum.cloud_model_grant_check(
    encode(extensions.digest((select cloud_controller_operation->'grants'->'model'->>'token' from fd),'sha256'),'hex'),
    '16100000-0000-4000-8000-000000000001',repeat('c',64)) r) q),'active',
  'the gateway''s live check still accepts the turn''s grant after the mint');
select is((select r->>'alias' from (select atum.cloud_model_grant_check(
    encode(extensions.digest((select cloud_controller_operation->'grants'->'model'->>'token' from fd),'sha256'),'hex'),
    '16100000-0000-4000-8000-000000000001',repeat('c',64)) r) q),(select model_alias from grant_before),
  'and answers the saved model alias, not the protected one');
select is(pg_temp.err(format($q$select atum.google_controller_token_prepare(
    '16100000-0000-4000-8000-000000000001',%L,jsonb_build_object(
      'profile','atum.google-connection/1','operation','mint','requestId','29000000-0000-4000-8000-000000000015',
      'executorId',%L,'leaseToken',%L,'invocationId',%L))$q$,
    repeat('c',64),current_setting('f.executor'),gen_random_uuid(),current_setting('f.invocation'))),
  'P0001:matrix_denied:not_eligible','a stale lease cannot mint a controller token');
select ok(not atum.google_controller_token_confirm('16100000-0000-4000-8000-000000000001',repeat('c',64),jsonb_build_object(
    'profile','atum.google-connection/1','operation','mint','requestId','29000000-0000-4000-8000-000000000015',
    'executorId',current_setting('f.executor'),'leaseToken',gen_random_uuid(),
    'invocationId',current_setting('f.invocation')),1),
  'a term revoked during the Google refresh discards the access token');
select is(pg_temp.err(format($q$select atum.google_controller_token_prepare(
    '16100000-0000-4000-8000-000000000001',%L,jsonb_build_object(
      'profile','atum.google-connection/1','operation','mint','requestId','29000000-0000-4000-8000-000000000016',
      'executorId',%L,'leaseToken',%L,'invocationId',%L))$q$,
    repeat('c',64),current_setting('f.executor'),:'lease',gen_random_uuid())),
  'P0001:matrix_denied:not_eligible','an unrelated invocation cannot mint a controller token');
select is(pg_temp.err(format($q$select atum.google_controller_token_prepare(
    '16100000-0000-4000-8000-000000000001',%L,jsonb_build_object(
      'profile','atum.google-connection/1','operation','mint','requestId','29000000-0000-4000-8000-000000000017',
      'executorId',%L,'leaseToken',%L,'invocationId',%L,'extra',true))$q$,
    repeat('c',64),current_setting('f.executor'),:'lease',current_setting('f.invocation'))),
  'P0001:matrix_invalid','a controller request carrying any extra field is refused');
select is(atum.google_connection_status(current_setting('f.owner')::uuid)->>'latchState','none',
  'after minting, status still reports no latch');

-- A later turn of the same assistant, with the account ready, starts on the ordinary route.
select is(atum.cloud_controller_operation(
  '16100000-0000-4000-8000-000000000001',repeat('c',64),'invocations',
  current_setting('f.executor')::uuid,jsonb_build_object(
    'operation','complete','executorId',current_setting('f.executor'),
    'roomId','!files:test','eventId','$files','requestHash',repeat('a',64),
    'senderDevice','OWNER','protocol',3,'admission','automatic',
    'leaseToken',:'lease','invocationId',current_setting('f.invocation'),'outcome','answered',
    'usage',jsonb_build_object('computeSeconds',0)))->>'state','completed',
  'the first turn settles through the ordinary authority');
create temporary table google_claim on commit drop as select atum.cloud_controller_operation(
  '16100000-0000-4000-8000-000000000001',repeat('c',64),'invocations',
  current_setting('f.executor')::uuid,jsonb_build_object(
    'operation','claim','executorId',current_setting('f.executor'),
    'roomId','!google:test','eventId','$google','requestHash',repeat('b',64),
    'senderDevice','OWNER','protocol',3,'admission','automatic',
    'leaseToken',:'lease')) r;
create temporary table google_dispatch on commit drop as select atum.cloud_controller_operation(
  '16100000-0000-4000-8000-000000000001',repeat('c',64),'invocations',
  current_setting('f.executor')::uuid,jsonb_build_object(
    'operation','dispatch','executorId',current_setting('f.executor'),
    'roomId','!google:test','eventId','$google','requestHash',repeat('b',64),
    'senderDevice','OWNER','protocol',3,'admission','automatic',
    'leaseToken',:'lease',
    'invocationId',(select r->>'invocationId' from google_claim))) r;
select ok((select r#>>'{grants,model,alias}'=(select model_alias from grant_before)
      and r#>>'{grants,model,alias}'<>'google-protected'
      and not (r#>'{grants,model}' ? 'googlePolicy') and not (r#>'{grants,model}' ? 'latchState')
      and (r#>'{grants,model}' ? 'effort') from google_dispatch),
  'a later turn with the account ready dispatches on the saved model with its effort, exactly as without Google');
select ok((select aliases=jsonb_build_array(model_alias) and model_alias<>'google-protected'
    from atum_private.cloud_model_grants
    where invocation=(select (r->>'invocationId')::uuid from google_claim)),
  'the durable later grant is the ordinary one-alias grant');
select is((select r->>'state' from (select atum.cloud_model_grant_check(
    encode(extensions.digest((select r->'grants'->'model'->>'token' from google_dispatch),'sha256'),'hex'),
    '16100000-0000-4000-8000-000000000001',repeat('c',64)) r) q),'active',
  'the gateway accepts the later grant under the live term');

-- A leftover protected grant (none exists in production) is refused rather than honoured.
create temporary table legacy_grant on commit drop as
  select model_alias,aliases,model_choice,model_effort,model_policy_digest,model_context_tokens,model_output_tokens,model_max_turn_micro_protons
  from atum_private.cloud_model_grants where invocation=(select (r->>'invocationId')::uuid from google_claim);
update atum_private.cloud_model_grants set aliases='["google-protected"]'::jsonb,model_alias='google-protected',
    model_choice='google-protected',model_effort='medium',
    model_policy_digest='ec29ded74774b309aebda8ab979bb2c77a827965d9be34eec92612f8a9af520c',
    model_context_tokens=1032192,model_output_tokens=16384,
    model_max_turn_micro_protons=least(17040015360,ceiling_micro_protons)
  where invocation=(select (r->>'invocationId')::uuid from google_claim);
select is((select r->>'state' from (select atum.cloud_model_grant_check(
    encode(extensions.digest((select r->'grants'->'model'->>'token' from google_dispatch),'sha256'),'hex'),
    '16100000-0000-4000-8000-000000000001',repeat('c',64)) r) q),'revoked',
  'a leftover google-protected grant is answered revoked, never served');
update atum_private.cloud_model_grants g set aliases=l.aliases,model_alias=l.model_alias,model_choice=l.model_choice,
    model_effort=l.model_effort,model_policy_digest=l.model_policy_digest,model_context_tokens=l.model_context_tokens,
    model_output_tokens=l.model_output_tokens,model_max_turn_micro_protons=l.model_max_turn_micro_protons
  from legacy_grant l where g.invocation=(select (r->>'invocationId')::uuid from google_claim);

-- ══ D. Every agent the account owns mints; an integrated app's bot does not ═════════════════════════════════
-- The controller path is driven by the one enrolled, leased and dispatched chain of the fixture; each case below changes only the
-- agent's own row and calls prepare then confirm as service_role (the role production uses), then puts the row back.
select set_config('g.lease',:'lease',true);
select set_config('g.inv',(select r->>'invocationId' from google_claim),true);
create function pg_temp.mint(p_request text) returns text language plpgsql as $$
declare v_input jsonb; v_prepared jsonb; v_confirmed boolean; v_prepare text;
  v_state text; v_msg text; v_detail text;
begin
  v_input:=jsonb_build_object('profile','atum.google-connection/1','operation','mint','requestId',p_request,
    'executorId',current_setting('f.executor'),'leaseToken',current_setting('g.lease'),'invocationId',current_setting('g.inv'));
  begin
    v_prepared:=atum.google_controller_token_prepare('16100000-0000-4000-8000-000000000001',repeat('c',64),v_input);
    v_prepare:=v_prepared->>'agentPrincipal';
  exception when others then
    get stacked diagnostics v_state=returned_sqlstate,v_msg=message_text,v_detail=pg_exception_detail;
    v_prepare:=v_state||':'||v_msg||coalesce(':'||nullif(v_detail,''),'');
  end;
  v_confirmed:=atum.google_controller_token_confirm('16100000-0000-4000-8000-000000000001',repeat('c',64),v_input,1);
  return 'prepare='||v_prepare||';confirm='||v_confirmed;
end $$;
grant execute on function pg_temp.mint(text) to service_role;
select set_config('g.denied','prepare=P0001:matrix_denied:not_eligible;confirm=false',true);
select set_config('g.allowed','prepare='||current_setting('f.agent')||';confirm=true',true);

-- Every case runs inside a savepoint that is rolled back before its assertion: suspending or retiring an agent, or binding it to an
-- app, revokes or refuses what the fixture built (retirement is one-way), and pgTAP's own results are kept by asserting afterwards.
-- D1. The agent is not the account's default: it still mints.
savepoint d1;
update atum.assistants set is_default=false,display_name='Other' where principal=current_setting('f.agent')::uuid;
set local role service_role;
select pg_temp.mint('29000000-0000-4000-8000-000000000018') as d_nondefault \gset
reset role;
rollback to savepoint d1;
select is(:'d_nondefault'::text,current_setting('g.allowed'),
  'an active agent that is not the account''s default prepares and confirms a controller token as service_role');

-- D2. A retired agent, and an agent whose principal is not active, do not.
savepoint d2;
update atum.assistants set status='retired',is_default=false,display_name='Other' where principal=current_setting('f.agent')::uuid;
set local role service_role;
select pg_temp.mint('29000000-0000-4000-8000-000000000019') as d_retired \gset
reset role;
rollback to savepoint d2;
select is(:'d_retired'::text,current_setting('g.denied'),'a retired agent is refused at prepare and at confirm');
savepoint d2b;
update atum.principals set state='suspended' where id=current_setting('f.agent')::uuid;
set local role service_role;
select pg_temp.mint('29000000-0000-4000-8000-00000000001a') as d_suspended \gset
reset role;
rollback to savepoint d2b;
select is(:'d_suspended'::text,current_setting('g.denied'),'an agent whose principal is not active is refused at prepare and at confirm');

-- D3. An integrated app's bot does not: bind the enrolled agent's row to an app installation.
insert into atum.apps(id,slug,display_name,verification_tier) values
  ('29000000-0000-4000-8000-0000000000a1','google-full-power-app','Google full power app','unverified');
insert into atum.app_versions(id,app_id,version,runtime_kind,protocol_version,config_digest,
  status,conformance_status,conformance_evidence_digest) values
  ('29000000-0000-4000-8000-0000000000a2','29000000-0000-4000-8000-0000000000a1','1.0.0','internal',2,repeat('1',64),'approved','passed',repeat('2',64));
update atum.apps set active_version_id='29000000-0000-4000-8000-0000000000a2',status='active' where id='29000000-0000-4000-8000-0000000000a1';
set local role service_role;
select installation_id as app_installation from atum.matrix_app_installation(
  current_setting('f.owner')::uuid,'29000000-0000-4000-8000-0000000000a1') \gset
reset role;
savepoint d3;
update atum.matrix_agents set app_id='29000000-0000-4000-8000-0000000000a1',installation_id=:'app_installation'
  where principal=current_setting('f.agent')::uuid;
set local role service_role;
select pg_temp.mint('29000000-0000-4000-8000-00000000001b') as d_app \gset
reset role;
rollback to savepoint d3;
select is(:'d_app'::text,current_setting('g.denied'),'an app bot of the same account is refused at prepare and at confirm');

-- D4. The default assistant, untouched, mints as before.
set local role service_role;
select pg_temp.mint('29000000-0000-4000-8000-00000000001c') as d_default \gset
reset role;
select is(:'d_default'::text,current_setting('g.allowed'),'and the account''s default assistant still mints');

-- D5. A second real agent of the same account (created through the product path) is eligible, another account's agent is not, and
-- neither the owner's own principal nor an unknown one qualifies.
set local role service_role;
select atum.matrix_agent_create_begin(current_setting('f.owner')::uuid,'29000000-0000-4000-8000-0000000000b1','Second') ->>'username' as second_user \gset
select atum.matrix_agent_create_finish(current_setting('f.owner')::uuid,'29000000-0000-4000-8000-0000000000b1',
  'https://authority.test/','mas-second-google','@'||:'second_user'||':authority.test')->'agent'->>'principal' as second_agent \gset
select atum.matrix_resolve_principal('https://authority.test/','GOOGLEOTHERACCT')->>'principal' as other_owner \gset
select atum.matrix_assign_agent(:'other_owner'::uuid,'https://authority.test/','mas-other-google','@other-google:authority.test')::text as other_agent \gset
reset role;
select ok(atum_private.google_main_agent(current_setting('f.owner')::uuid,:'second_agent'::uuid)
    and not (select is_default from atum.assistants where principal=:'second_agent'::uuid),
  'a second, created agent of the account (never the default) may hold Google');
select ok(atum_private.google_main_agent(:'other_owner'::uuid,:'other_agent'::uuid)
    and not atum_private.google_main_agent(current_setting('f.owner')::uuid,:'other_agent'::uuid)
    and not atum_private.google_main_agent(:'other_owner'::uuid,:'second_agent'::uuid)
    and not atum_private.google_main_agent(:'other_owner'::uuid,current_setting('f.agent')::uuid),
  'another account''s agent may hold Google only for its own account: ownership is never crossed');
select ok(not atum_private.google_main_agent(current_setting('f.owner')::uuid,current_setting('f.owner')::uuid)
    and not atum_private.google_main_agent(current_setting('f.owner')::uuid,gen_random_uuid()),
  'the owner''s own principal and an unknown principal do not qualify');

-- ══ F. The same calls as the role production uses ════════════════════════════════════════════════
-- The native harness runs as a superuser, which would hide a privilege a replaced body needs.  Mint and dispatch as service_role.
select (select r->>'invocationId' from google_claim) as later \gset
set local role service_role;
select atum.google_controller_token_prepare('16100000-0000-4000-8000-000000000001',repeat('c',64),jsonb_build_object(
  'profile','atum.google-connection/1','operation','mint','requestId','29000000-0000-4000-8000-000000000030',
  'executorId',current_setting('f.executor'),'leaseToken',:'lease','invocationId',:'later'))->>'agentPrincipal' as svc_agent \gset
select atum.google_controller_token_confirm('16100000-0000-4000-8000-000000000001',repeat('c',64),jsonb_build_object(
  'profile','atum.google-connection/1','operation','mint','requestId','29000000-0000-4000-8000-000000000030',
  'executorId',current_setting('f.executor'),'leaseToken',:'lease','invocationId',:'later'),1) as svc_confirmed \gset
select atum.google_connection_status(current_setting('f.owner')::uuid)->>'state' as svc_status \gset
reset role;
select is(:'svc_agent'::text,current_setting('f.agent'),'as service_role the controller mint prepares for the account''s default assistant');
select is(:'svc_confirmed'::text,'t','and its confirmation passes');
select is(:'svc_status'::text,'ready','and the status read works');
select ok(has_function_privilege('ledger_service','atum.cloud_model_grant_check(text,uuid,text)','EXECUTE')
    and not has_function_privilege('service_role','atum.cloud_model_grant_check(text,uuid,text)','EXECUTE')
    and not has_function_privilege('authenticated','atum.cloud_model_grant_check(text,uuid,text)','EXECUTE'),
  'the gateway''s live check stays the gateway role''s alone: 0290 replaced no privilege');

-- ══ E. Disconnect ════════════════════════════════════════════════════════════════════════════════
create temporary table disconnecting on commit drop as select atum.google_connection_disconnect_begin(
  current_setting('f.owner')::uuid,
  '{"profile":"atum.google-connection/1","requestId":"29000000-0000-4000-8000-000000000020","expectedRevision":1}'::jsonb) r;
create temporary table disconnected on commit drop as select atum.google_connection_disconnect_finish(
  current_setting('f.owner')::uuid,(select (r->>'operationId')::uuid from disconnecting),'confirmed') r;
select ok((select r->>'state'='disconnected' and r->>'latchState'='none' from disconnected),
  'a confirmed disconnect clears custody and, there being no latch, reports none');
select is(pg_temp.err(format($q$select atum.google_controller_token_prepare(
    '16100000-0000-4000-8000-000000000001',%L,jsonb_build_object(
      'profile','atum.google-connection/1','operation','mint','requestId','29000000-0000-4000-8000-000000000031',
      'executorId',%L,'leaseToken',%L,'invocationId',%L))$q$,
    repeat('c',64),current_setting('f.executor'),:'lease',:'later')),
  'P0001:matrix_denied:not_connected','a disconnected account cannot mint another access token');
select ok(not atum.google_controller_token_confirm('16100000-0000-4000-8000-000000000001',repeat('c',64),jsonb_build_object(
    'profile','atum.google-connection/1','operation','mint','requestId','29000000-0000-4000-8000-000000000030',
    'executorId',current_setting('f.executor'),'leaseToken',:'lease','invocationId',:'later'),1),
  'a disconnect racing a refresh invalidates the final readiness check');
select is((select r->>'state' from (select atum.cloud_model_grant_check(
    encode(extensions.digest((select r->'grants'->'model'->>'token' from google_dispatch),'sha256'),'hex'),
    '16100000-0000-4000-8000-000000000001',repeat('c',64)) r) q),'active',
  'and disconnecting changes nothing about how the assistant answers');
select is((select count(*)::integer from atum_private.google_agent_latches where agent=current_setting('f.agent')::uuid),0,
  'no latch row exists at the end');
select ok(not exists(select 1 from atum_private.cloud_model_grants where model_alias='google-protected'),
  'and no google-protected grant was written anywhere');

select * from finish();
rollback;
