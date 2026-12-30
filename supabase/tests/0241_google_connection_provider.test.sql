begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(47);
\ir ../../scripts/cloud-file-test-fixture.sql
-- This suite runs on the assembled head, i.e. with 0290 (full-power Google) applied over 0241.  It covers what 0241 still owns: OAuth
-- custody, the callback, status, disconnect, the owner (Mac) path and its latch row, privileges, and the controller mint's term,
-- invocation and connection checks.  What 0290 changed (the thirteen-scope set, no protected route, a controller mint that neither
-- latches nor rewrites the grant) is asserted here as the head behaviour and in depth in 0290_google_full_power.test.sql.

create function pg_temp.err(p_sql text) returns text language plpgsql as $$
declare v_state text; v_msg text; v_detail text;
begin
  execute p_sql; return 'no error';
exception when others then
  get stacked diagnostics v_state=returned_sqlstate,v_msg=message_text,v_detail=pg_exception_detail;
  return v_state||':'||v_msg||coalesce(':'||nullif(v_detail,''),'');
end $$;

select set_config('g.operation','23500000-0000-4000-8000-000000000001',true);
select set_config('g.request','23500000-0000-4000-8000-000000000002',true);
select set_config('g.state_hash',repeat('a',64),true);
select set_config('g.cipher','v1.'||repeat('A',16)||'.'||repeat('B',22)||'.'||repeat('C',32),true);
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

select ok((select bool_and(relrowsecurity) from pg_class where oid in (
    'atum_private.google_oauth_operations'::regclass,
    'atum_private.google_connections'::regclass,
    'atum_private.google_agent_latches'::regclass)),
  'OAuth, custody and latch rows are private RLS state');
select ok(not has_table_privilege('service_role','atum_private.google_connections','SELECT')
    and not has_table_privilege('authenticated','atum_private.google_connections','SELECT')
    and not has_table_privilege('anon','atum_private.google_agent_latches','SELECT'),
  'no API role reads Google custody or latch tables directly');
select ok(has_function_privilege('service_role','atum.google_connection_status(uuid)','EXECUTE')
    and has_function_privilege('service_role','atum.google_controller_token_prepare(uuid,text,jsonb)','EXECUTE')
    and has_function_privilege('service_role','atum.google_owner_token_confirm(uuid,uuid,bigint)','EXECUTE')
    and has_function_privilege('service_role','atum.google_controller_token_confirm(uuid,text,jsonb,bigint)','EXECUTE')
    and not has_function_privilege('authenticated','atum.google_connection_status(uuid)','EXECUTE')
    and not has_function_privilege('anon','atum.google_owner_token_prepare(uuid,uuid,jsonb)','EXECUTE'),
  'only service composition executes the Google provider');
select ok(not has_function_privilege('service_role','atum_private.google_latch(uuid,uuid,text,uuid)','EXECUTE')
    and not has_function_privilege('service_role','atum_private.google_main_agent(uuid,uuid)','EXECUTE')
    and not has_function_privilege('service_role','atum_private.google_scopes_valid(text[])','EXECUTE')
    and not has_function_privilege('service_role','atum_private.google_route_state(uuid,uuid)','EXECUTE')
    and not has_function_privilege('service_role','atum_private.google_protect_grant(uuid,uuid,uuid)','EXECUTE')
    and not has_function_privilege('service_role','atum_private.matrix_model_apply_grant(jsonb,uuid)','EXECUTE'),
  'custody and eligibility helpers stay private even from service_role');

create temporary table begun on commit drop as select atum.google_connection_begin(
  current_setting('f.owner')::uuid,jsonb_build_object(
    'profile','atum.google-connection/1','requestId',current_setting('g.request'),
    'operationId',current_setting('g.operation'),'returnTo','desktop',
    'stateHash',current_setting('g.state_hash'),
    'verifierCiphertext',current_setting('g.cipher'),'keyVersion',1)) r;
select is((select r->>'state' from begun),'pending','a valid owner connect starts one pending operation');
select ok((select r->>'operationId'=current_setting('g.operation')
      and r->>'verifierCiphertext'=current_setting('g.cipher')
      and r->>'stateHash'=current_setting('g.state_hash') from begun),
  'Shell receives only its sealed PKCE custody and random state digest');
select is(atum.google_connection_begin(current_setting('f.owner')::uuid,jsonb_build_object(
    'profile','atum.google-connection/1','requestId',current_setting('g.request'),
    'operationId','23500000-0000-4000-8000-000000000099','returnTo','desktop',
    'stateHash',repeat('b',64),'verifierCiphertext','v1.'||repeat('D',16)||'.'
      ||repeat('E',22)||'.'||repeat('F',32),'keyVersion',1))->>'operationId',
  current_setting('g.operation'),'an exact public request retry reuses its first OAuth operation');
select is(pg_temp.err(format($q$select atum.google_connection_begin(%L,
    jsonb_build_object('profile','atum.google-connection/1','requestId',%L,
      'operationId',%L,'returnTo','mobile','stateHash',%L,
      'verifierCiphertext',%L,'keyVersion',1))$q$,
    current_setting('f.owner'),current_setting('g.request'),
    '23500000-0000-4000-8000-000000000099',repeat('b',64),current_setting('g.cipher'))),
  'PT409:matrix_conflict:request_conflict','one request ID cannot change its public return target');

create temporary table taken on commit drop as select atum.google_connection_callback_take(
  current_setting('g.state_hash')) r;
select is((select r->>'state' from taken),'exchange','the random state digest is consumed once for exchange');
select ok((select r->>'ownerPrincipal'=current_setting('f.owner')
      and r->>'verifierCiphertext'=current_setting('g.cipher') from taken),
  'callback authority returns sealed PKCE custody only to Shell');
select is(pg_temp.err(format('select atum.google_connection_callback_take(%L)',current_setting('g.state_hash'))),
  'PT409:matrix_conflict:request_conflict','a concurrent callback cannot replay a single-use code');
select is(pg_temp.err(format($q$select atum.google_connection_callback_finish(%L,
    '{"profile":"atum.google-connection/1","state":"connected","refreshToken":"plaintext",
      "keyVersion":1,"scopes":[]}'::jsonb)$q$,current_setting('g.operation'))),
  'P0001:matrix_invalid','callback storage refuses a plaintext refresh credential field');
select is(pg_temp.err(format($q$select atum.google_connection_callback_finish(%L,
    jsonb_build_object('profile','atum.google-connection/1','state','connected',
      'refreshCiphertext',%L,'keyVersion',1,'scopes','[]'::jsonb))$q$,
    current_setting('g.operation'),current_setting('g.cipher'))),
  'P0001:matrix_invalid','callback storage refuses any scope loss');

create temporary table connected on commit drop as select atum.google_connection_callback_finish(
  current_setting('g.operation')::uuid,jsonb_build_object(
    'profile','atum.google-connection/1','state','connected',
    'refreshCiphertext',current_setting('g.cipher'),'keyVersion',1,
    'scopes',current_setting('g.scopes')::jsonb)) r;
select is((select r->>'state' from connected),'connected','a complete callback activates the account grant');
select ok((select refresh_ciphertext=current_setting('g.cipher')
      and refresh_ciphertext not like '%refresh%'
      and atum_private.google_scopes_valid(scopes)
    from atum_private.google_connections where owner=current_setting('f.owner')::uuid),
  'the database retains only sealed refresh custody and the exact thirteen scopes');
create temporary table ready on commit drop as select atum.google_connection_status(
  current_setting('f.owner')::uuid) r;
select ok((select r->>'state'='ready' and (r->>'revision')::integer=1
      and r->>'latchState'='none' and r->>'modelPolicy'='google_protected_only'
    from ready),'ready status exposes metadata but not custody');
select ok(atum.google_owner_token_confirm(current_setting('f.owner')::uuid,
    current_setting('f.agent')::uuid,1),
  'a token response may leave Shell only while its prepared connection revision is still ready');
select ok((select r::text !~* '(cipher|refresh|access.?token|client.?secret|sealing.?key|code)'
    from ready),'owner status contains no credential-shaped field');
select is(atum.google_connection_callback_take(current_setting('g.state_hash'))->>'state','connected',
  'a callback replay after commit returns only the durable public result');

-- A second owned agent that is retired cannot acquire Google authority (0290 widened the predicate from the default assistant to every
-- active agent of the account; the non-default, active case is asserted in 0290_google_full_power.test.sql).
insert into atum.principals(id,kind) values('23500000-0000-4000-8000-000000000010','agent');
insert into atum.matrix_agents(owner,principal,issuer,mas_user,matrix_user)
  values(current_setting('f.owner')::uuid,'23500000-0000-4000-8000-000000000010',
    'https://authority.test/','google-other','@google-other:authority.test');
insert into atum.assistants(owner_principal,principal,identity_id,display_name,is_default,status)
  values(current_setting('f.owner')::uuid,'23500000-0000-4000-8000-000000000010',
    gen_random_uuid(),'Other',false,'retired');
select is(pg_temp.err(format($q$select atum.google_owner_token_prepare(%L,%L,
    '{"profile":"atum.google-connection/1","requestId":"23500000-0000-4000-8000-000000000011"}'::jsonb)$q$,
    current_setting('f.owner'),'23500000-0000-4000-8000-000000000010')),
  'P0001:matrix_denied:not_eligible','a retired agent cannot mint an owner token');
select is(pg_temp.err(format($q$select atum.google_agent_latch(%L,%L,
    '{"profile":"atum.google-connection/1","requestId":"23500000-0000-4000-8000-000000000012"}'::jsonb)$q$,
    current_setting('f.owner'),'23500000-0000-4000-8000-000000000010')),
  'P0001:matrix_denied:not_eligible','a retired agent cannot report a latch');

create temporary table owner_token on commit drop as select atum.google_owner_token_prepare(
  current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
  '{"profile":"atum.google-connection/1","requestId":"23500000-0000-4000-8000-000000000013"}'::jsonb) r;
select ok((select r->>'ownerPrincipal'=current_setting('f.owner')
      and r->>'agentPrincipal'=current_setting('f.agent')
      and r->>'refreshCiphertext'=current_setting('g.cipher') from owner_token),
  'owner token preparation derives Main and returns sealed custody only to Shell');
select is((select count(*)::integer from atum_private.google_agent_latches
    where owner=current_setting('f.owner')::uuid and agent=current_setting('f.agent')::uuid),
  1,'the owner (Mac) path still records its latch row on the first token preparation; no route reads it any more');
select is(atum_private.google_route_state(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid),'none',
  'and a recorded latch no longer routes: the default assistant''s route state is none');

create temporary table controller_token on commit drop as select atum.google_controller_token_prepare(
  '16100000-0000-4000-8000-000000000001',repeat('c',64),jsonb_build_object(
    'profile','atum.google-connection/1','operation','mint',
    'requestId','23500000-0000-4000-8000-000000000014',
    'executorId',current_setting('f.executor'),
    'leaseToken',(select r->>'leaseToken' from fl),
    'invocationId',current_setting('f.invocation'))) r;
select ok((select r->>'ownerPrincipal'=current_setting('f.owner')
      and r->>'agentPrincipal'=current_setting('f.agent')
      and r->>'refreshCiphertext'=current_setting('g.cipher') from controller_token),
  'controller preparation derives owner and agent from the current term and invocation');
select ok((select model_alias<>'google-protected' and aliases<>'["google-protected"]'::jsonb
      and model_choice<>'google-protected'
    from atum_private.cloud_model_grants
    where invocation=current_setting('f.invocation')::uuid),
  'first token mint leaves the current turn on its ordinary model grant');
select ok(atum.google_controller_token_confirm(
    '16100000-0000-4000-8000-000000000001',repeat('c',64),jsonb_build_object(
      'profile','atum.google-connection/1','operation','mint',
      'requestId','23500000-0000-4000-8000-000000000014',
      'executorId',current_setting('f.executor'),
      'leaseToken',(select r->>'leaseToken' from fl),
      'invocationId',current_setting('f.invocation')),1),
  'access token release rechecks the exact live controller term, invocation and connection revision');
create temporary table protected_current on commit drop as select atum.cloud_model_grant_check(
  encode(extensions.digest((select cloud_controller_operation->'grants'->'model'->>'token' from fd),'sha256'),'hex'),
  '16100000-0000-4000-8000-000000000001',repeat('c',64)) r;
select ok((select r->>'state'='active' and r->>'alias'<>'google-protected' and not (r ? 'googlePolicy')
      and not (r ? 'latchState') and (r ? 'effort') from protected_current),
  'gateway live check keeps the current grant on its ordinary route');
select is(pg_temp.err(format($q$select atum.google_controller_token_prepare(
    '16100000-0000-4000-8000-000000000001',%L,jsonb_build_object(
      'profile','atum.google-connection/1','operation','mint',
      'requestId','23500000-0000-4000-8000-000000000015',
      'executorId',%L,'leaseToken',%L,'invocationId',%L))$q$,
    repeat('c',64),current_setting('f.executor'),gen_random_uuid(),current_setting('f.invocation'))),
  'P0001:matrix_denied:not_eligible','a stale lease cannot mint a controller token');
select ok(not atum.google_controller_token_confirm(
    '16100000-0000-4000-8000-000000000001',repeat('c',64),jsonb_build_object(
      'profile','atum.google-connection/1','operation','mint',
      'requestId','23500000-0000-4000-8000-000000000015',
      'executorId',current_setting('f.executor'),'leaseToken',gen_random_uuid(),
      'invocationId',current_setting('f.invocation')),1),
  'a term revoked during Google refresh discards the access token');
select is(pg_temp.err(format($q$select atum.google_controller_token_prepare(
    '16100000-0000-4000-8000-000000000001',%L,jsonb_build_object(
      'profile','atum.google-connection/1','operation','mint',
      'requestId','23500000-0000-4000-8000-000000000016',
      'executorId',%L,'leaseToken',%L,'invocationId',%L))$q$,
    repeat('c',64),current_setting('f.executor'),(select r->>'leaseToken' from fl),gen_random_uuid())),
  'P0001:matrix_denied:not_eligible','an unrelated invocation cannot mint a controller token');
select is(atum.google_connection_status(current_setting('f.owner')::uuid)->>'latchState','latched',
  'status reflects the latch row the owner (Mac) path recorded');

select is(atum.cloud_controller_operation(
  '16100000-0000-4000-8000-000000000001',repeat('c',64),'invocations',
  current_setting('f.executor')::uuid,jsonb_build_object(
    'operation','complete','executorId',current_setting('f.executor'),
    'roomId','!files:test','eventId','$files','requestHash',repeat('a',64),
    'senderDevice','OWNER','protocol',3,'admission','automatic',
    'leaseToken',(select r->>'leaseToken' from fl),
    'invocationId',current_setting('f.invocation'),'outcome','answered',
    'usage',jsonb_build_object('computeSeconds',0)))->>'state','completed',
  'the first turn still settles through the ordinary authority');
create temporary table google_claim on commit drop as select atum.cloud_controller_operation(
  '16100000-0000-4000-8000-000000000001',repeat('c',64),'invocations',
  current_setting('f.executor')::uuid,jsonb_build_object(
    'operation','claim','executorId',current_setting('f.executor'),
    'roomId','!google:test','eventId','$google','requestHash',repeat('b',64),
    'senderDevice','OWNER','protocol',3,'admission','automatic',
    'leaseToken',(select r->>'leaseToken' from fl))) r;
create temporary table google_dispatch on commit drop as select atum.cloud_controller_operation(
  '16100000-0000-4000-8000-000000000001',repeat('c',64),'invocations',
  current_setting('f.executor')::uuid,jsonb_build_object(
    'operation','dispatch','executorId',current_setting('f.executor'),
    'roomId','!google:test','eventId','$google','requestHash',repeat('b',64),
    'senderDevice','OWNER','protocol',3,'admission','automatic',
    'leaseToken',(select r->>'leaseToken' from fl),
    'invocationId',(select r->>'invocationId' from google_claim))) r;
select ok((select r#>>'{grants,model,alias}'<>'google-protected'
      and not (r#>'{grants,model}' ? 'latchState') and not (r#>'{grants,model}' ? 'googlePolicy')
      and (r#>'{grants,model}' ? 'effort') from google_dispatch),
  'every later Main turn starts on its ordinary model, with a latch row and a ready account');
select ok((select aliases=jsonb_build_array(model_alias) and model_alias<>'google-protected'
      and model_max_turn_micro_protons<=ceiling_micro_protons
    from atum_private.cloud_model_grants
    where invocation=(select (r->>'invocationId')::uuid from google_claim)),
  'the durable later grant is one ordinary alias bounded by its actual hold');
create temporary table protected_later on commit drop as select atum.cloud_model_grant_check(
  encode(extensions.digest((select r->'grants'->'model'->>'token' from google_dispatch),'sha256'),'hex'),
  '16100000-0000-4000-8000-000000000001',repeat('c',64)) r;
select is((select r->>'state' from protected_later),'active',
  'gateway accepts the later grant under the live term');

create temporary table disconnecting on commit drop as select atum.google_connection_disconnect_begin(
  current_setting('f.owner')::uuid,
  '{"profile":"atum.google-connection/1","requestId":"23500000-0000-4000-8000-000000000020","expectedRevision":1}'::jsonb) r;
select ok((select (r->>'revision')::integer=2 and r->>'refreshCiphertext'=current_setting('g.cipher')
    from disconnecting),'disconnect begins with sealed custody and advances the revision');
select is(atum.google_connection_status(current_setting('f.owner')::uuid)->>'state','attention',
  'an in-flight revocation is conservatively reported as attention');
create temporary table unknown on commit drop as select atum.google_connection_disconnect_finish(
  current_setting('f.owner')::uuid,(select (r->>'operationId')::uuid from disconnecting),'unknown') r;
select is((select r->>'reason' from unknown),'revocation_unknown','unknown provider effect never becomes false success');
select is((select r->>'latchState' from unknown),'latched','unknown revocation preserves the latch');

create temporary table retry_disconnect on commit drop as select atum.google_connection_disconnect_begin(
  current_setting('f.owner')::uuid,
  '{"profile":"atum.google-connection/1","requestId":"23500000-0000-4000-8000-000000000021","expectedRevision":2}'::jsonb) r;
create temporary table disconnected on commit drop as select atum.google_connection_disconnect_finish(
  current_setting('f.owner')::uuid,(select (r->>'operationId')::uuid from retry_disconnect),'confirmed') r;
select ok((select r->>'state'='disconnected' and (r->>'revision')::integer=3
      and r->>'latchState'='latched' and r->>'modelPolicy'='google_protected_only'
    from disconnected),'confirmed revocation clears custody but never clears the latch');
select ok((select refresh_ciphertext is null and cardinality(scopes)=0
    from atum_private.google_connections where owner=current_setting('f.owner')::uuid),
  'confirmed disconnect removes durable refresh custody');
select is(pg_temp.err(format($q$select atum.google_owner_token_prepare(%L,%L,
    '{"profile":"atum.google-connection/1","requestId":"23500000-0000-4000-8000-000000000022"}'::jsonb)$q$,
    current_setting('f.owner'),current_setting('f.agent'))),
  'P0001:matrix_denied:not_connected','disconnected Main cannot mint another access token');
select is(pg_temp.err(format($q$select atum.google_connection_disconnect_begin(%L,
    '{"profile":"atum.google-connection/1","requestId":"23500000-0000-4000-8000-000000000023","expectedRevision":3}'::jsonb)$q$,
    current_setting('f.owner'))),
  'P0001:matrix_denied:not_connected','disconnect does not claim success twice');
select is((select count(*)::integer from atum_private.google_agent_latches
    where agent=current_setting('f.agent')::uuid),1,'disconnect leaves the durable latch row intact');
select ok(not atum.google_owner_token_confirm(current_setting('f.owner')::uuid,
    current_setting('f.agent')::uuid,3),
  'disconnect racing a refresh invalidates its final readiness check');
select is(atum.cloud_model_grant_check(
    encode(extensions.digest((select r->'grants'->'model'->>'token' from google_dispatch),'sha256'),'hex'),
    '16100000-0000-4000-8000-000000000001',repeat('c',64))->>'state',
  'active','disconnect changes nothing about how the assistant answers');

select * from finish();
rollback;
