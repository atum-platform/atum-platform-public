\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
-- 0529 compatibility: retain scoped 1.2 records, snapshots and revision acknowledgments.
-- Owner decision 2026-11-23 / 0540: connection consents every eligible assistant, scheduled included; the per-Mac switch is the off switch.
-- The current cloud reader follows connection authority, not legacy standing grants. Nothing carries a token or authored text.

create function pg_temp.err(p_sql text) returns text language plpgsql as $$
declare v_state text; v_msg text; v_detail text;
begin
  execute p_sql; return 'no error';
exception when others then
  get stacked diagnostics v_state=returned_sqlstate,v_msg=message_text,v_detail=pg_exception_detail;
  return v_state||':'||v_msg||coalesce(':'||nullif(v_detail,''),'');
end $$;

-- ── Fixtures: an owner with two assistants and two Macs, a second owner with one assistant ──────────────────────────
select set_config('w.owner',atum.matrix_resolve_principal('https://work.test','O-WSUB-1')->>'principal',true);
select set_config('w.other',atum.matrix_resolve_principal('https://work.test','O-WSUB-2')->>'principal',true);
select set_config('w.a1',atum.matrix_assign_agent(current_setting('w.owner')::uuid,'https://work.test','wsub-a1','@wsub-a1:work.test')::text,true);
select set_config('w.a2',gen_random_uuid()::text,true);
insert into atum.principals(id,kind) values (current_setting('w.a2')::uuid,'agent');
insert into atum.matrix_agents(owner,principal,issuer,mas_user,matrix_user)
  values (current_setting('w.owner')::uuid,current_setting('w.a2')::uuid,'https://work.test','wsub-a2','@wsub-a2:work.test');
insert into atum.assistants(owner_principal,principal,identity_id,display_name,is_default)
  values (current_setting('w.owner')::uuid,current_setting('w.a2')::uuid,gen_random_uuid(),'Subscription fixture two',false);
select set_config('w.b1',atum.matrix_assign_agent(current_setting('w.other')::uuid,'https://work.test','wsub-b1','@wsub-b1:work.test')::text,true);
select set_config('w.dev','d1b1d4e3-8f72-4a1b-8d4c-3e5f7a9b1c2d',true);
select set_config('w.dev2','d2b1d4e3-8f72-4a1b-8d4c-3e5f7a9b1c2d',true);
insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,
  matrix_user_id,matrix_device_id,matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state)
select d,current_setting('w.owner')::uuid,'MacBook Pro','26.6.2',k,atum_private.key_id(k),k,atum_private.key_id(k),'@w:work.test',m,
  'aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho',1,array['terminal'],array['fixture'],'active'
from (values
  (current_setting('w.dev')::uuid,'WSUBMAC1',atum_private.p256_spki('MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEn7MS_Ta1NcBesRiLAERvMa8mF_C4HIXDTWMQNKoAG53QotMH0l6fM9PMoM3sLL9Fss8ZWenswDiW5Fod98NpNg')),
  (current_setting('w.dev2')::uuid,'WSUBMAC2',atum_private.p256_spki('MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEzQA1jzcQW-YCPTcj-Z8_Jl0nUInMgICzWUqAudHJQ70kwSRyJu8CrB760jBeO10g_h2M4NNBV3kr-Km2RkhBtQ'))
) v(d,m,k);

create function pg_temp.enroll(p_dev text,p_epoch int default 1) returns jsonb language sql as $$
  select atum.device_service_work_enroll(current_setting('w.owner')::uuid,jsonb_build_object('operation','work_enroll','deviceServiceId',p_dev,
    'socketPath','/Users/nm/.atum/w/0123456789ab/g','gateId',jsonb_build_object('deviceServiceId',p_dev,'accountId',current_setting('w.owner'),'routeEpoch',p_epoch))) $$;
create function pg_temp.pull(p_applied bigint,p_dev text default current_setting('w.dev'),p_extra jsonb default '{}') returns jsonb language sql as $$
  select atum.device_service_work_sync_pull_12(current_setting('w.owner')::uuid,jsonb_build_object('operation','work_sync_pull','deviceServiceId',p_dev,
    'accountId',current_setting('w.owner'),'appliedSeq',p_applied,'routeEpoch',1,'contract','1.2')||p_extra) $$;
create function pg_temp.ack(p_extra jsonb default '{}',p_applied bigint default 0) returns jsonb language sql as $$
  select atum.device_service_work_sync_ack_12(current_setting('w.owner')::uuid,jsonb_build_object('operation','work_sync_ack','deviceServiceId',current_setting('w.dev'),
    'accountId',current_setting('w.owner'),'appliedSeq',p_applied,'settledSeq',p_applied,'routeEpoch',1,'appliedAt',floor(extract(epoch from clock_timestamp())*1000))||p_extra) $$;
create function pg_temp.now_ms() returns bigint language sql as $$ select floor(extract(epoch from clock_timestamp())*1000)::bigint $$;
create function pg_temp.report(p_state text,p_at bigint,p_over jsonb default '{}',p_dev text default current_setting('w.dev'),p_owner uuid default current_setting('w.owner')::uuid) returns jsonb language sql as $$
  select atum.device_service_work_subscription_report(p_owner,jsonb_build_object('operation','work_subscription_report','deviceServiceId',p_dev,
    'accountId',current_setting('w.owner'),'routeEpoch',1,'provider','codex','state',p_state,'observedAt',p_at)||p_over) $$;
create function pg_temp.cset(p_agents jsonb,p_devs jsonb,p_sched boolean default false,p_over jsonb default '{}',p_owner uuid default current_setting('w.owner')::uuid) returns jsonb language sql as $$
  select atum.device_service_work_consent_set(p_owner,jsonb_build_object('operation','work_consent_set','provider','codex','agents',p_agents,'devices',p_devs,
    'alsoWhenScheduled',p_sched)||p_over) $$;
create function pg_temp.crevoke(p_owner uuid default current_setting('w.owner')::uuid) returns jsonb language sql as $$
  select atum.device_service_work_consent_revoke(p_owner,'{"operation":"work_consent_revoke","provider":"codex"}') $$;
create function pg_temp.state(p_owner uuid default current_setting('w.owner')::uuid) returns jsonb language sql as $$
  select atum.device_service_work_subscription_state(p_owner,'{"operation":"work_subscription_read"}') $$;
create function pg_temp.snap(p_dev text default current_setting('w.dev')) returns jsonb language sql as $$
  select atum_private.work_consent_snapshot(current_setting('w.owner')::uuid,p_dev::uuid) $$;
create function pg_temp.cloud(p_cred text default current_setting('w.cred',true)) returns jsonb language sql as $$
  select atum.agent_runtime_work_subscriptions(p_cred)->'subscriptions' $$;
create function pg_temp.sorted(p_ids text[]) returns jsonb language sql as $$ select jsonb_agg(x order by x) from unnest(p_ids::uuid[]) x $$;
create function pg_temp.a1(p_dev text) returns jsonb language sql as $$
  select (select e from jsonb_array_elements(pg_temp.cloud()) e where e->>'deviceServiceId'=p_dev and e->>'provider'='codex') $$;
select set_config('w.a1j',to_jsonb(current_setting('w.a1'))::text,true);
select set_config('w.a2j',to_jsonb(current_setting('w.a2'))::text,true);
select set_config('w.d1j',to_jsonb(current_setting('w.dev'))::text,true);
select set_config('w.d2j',to_jsonb(current_setting('w.dev2'))::text,true);
select set_config('w.t0',pg_temp.now_ms()::text,true);

-- ── Privileges and token-freedom ────────────────────────────────────────────────────────────────────────────────────
select ok(not has_table_privilege('service_role','atum_private.work_subscription_facts','SELECT') and not has_table_privilege('authenticated','atum_private.work_consents','SELECT')
  and not has_table_privilege('anon','atum_private.work_consent_events','SELECT') and not has_table_privilege('service_role','atum_private.work_consent_delivery','SELECT'),
  'the four tables are private; only the RPCs reach them');
select ok(has_function_privilege('service_role','atum.device_service_work_subscription_report(uuid,jsonb)','EXECUTE')
  and has_function_privilege('service_role','atum.device_service_work_consent_set(uuid,jsonb)','EXECUTE')
  and has_function_privilege('service_role','atum.device_service_work_consent_revoke(uuid,jsonb)','EXECUTE')
  and has_function_privilege('service_role','atum.device_service_work_subscription_state(uuid,jsonb)','EXECUTE')
  and has_function_privilege('service_role','atum.device_service_work_sync_pull_12(uuid,jsonb)','EXECUTE')
  and has_function_privilege('service_role','atum.device_service_work_sync_ack_12(uuid,jsonb)','EXECUTE')
  and has_function_privilege('service_role','atum.agent_runtime_work_subscriptions(text)','EXECUTE'),'the service composition calls every subscription RPC');
select ok(not has_function_privilege('anon','atum.device_service_work_consent_set(uuid,jsonb)','EXECUTE') and not has_function_privilege('authenticated','atum.device_service_work_consent_set(uuid,jsonb)','EXECUTE')
  and not has_function_privilege('authenticated','atum.agent_runtime_work_subscriptions(text)','EXECUTE') and not has_function_privilege('authenticated','atum.device_service_work_subscription_report(uuid,jsonb)','EXECUTE')
  and not has_function_privilege('authenticated','atum.device_service_work_sync_pull_12(uuid,jsonb)','EXECUTE'),'no client role calls a consent, fact, sync or agent RPC directly');
select ok(not has_function_privilege('service_role','atum_private.work_consent_snapshot(uuid,uuid)','EXECUTE') and not has_function_privilege('service_role','atum_private.work_consent_covers(uuid,uuid,uuid)','EXECUTE'),
  'the private readers are not callable from outside');
select is((select string_agg(column_name::text,',' order by column_name::text collate "C") from information_schema.columns where table_schema='atum_private' and table_name='work_subscription_facts'),
  'device_service_id,models,observed_ms,provider,recorded_at,state','the fact table holds only device capability fields');
select is((select count(*)::int from pg_proc p join pg_namespace n on n.oid=p.pronamespace
   where n.nspname in ('atum','atum_private') and p.proname like any(array['%work_subscription%','%work_consent%','%work_sync_%_12','%work_subscriptions'])
     and p.prosecdef and not (p.proconfig @> array['search_path=pg_catalog, pg_temp'])),0,'every subscription function is a security definer with a fixed search_path');

-- ── Default off ─────────────────────────────────────────────────────────────────────────────────────────────────────
select is(atum_private.work_consent_record(current_setting('w.owner')::uuid),'{"provider":"codex","state":"off","agents":[],"devices":[],"alsoWhenScheduled":false,"revision":0}'::jsonb,
  'with nothing recorded the consent is off at revision 0');
select is(pg_temp.state()->'facts','[]'::jsonb,'no fact reads as absent, never as disconnected');
select is(pg_temp.err(format('select pg_temp.report(%L,%s)','connected',current_setting('w.t0'))),'P0001:matrix_not_found:not_enrolled','a Mac that has not enrolled for Work reports nothing');
select pg_temp.enroll(current_setting('w.dev'));
select pg_temp.enroll(current_setting('w.dev2'));
update atum_private.work_routes set grant_accepted_ms=1790000000000,grant_epoch=1;
select is(pg_temp.snap(),'{"provider":"codex","state":"off","revision":0,"agents":[],"alsoWhenScheduled":false}'::jsonb,'the Mac''s snapshot of an account that never consented is off, empty, revision 0');
select is(atum_private.work_consent_covers(current_setting('w.owner')::uuid,current_setting('w.dev')::uuid,current_setting('w.a1')::uuid),false,'default off: nothing is covered');

-- ── G9: the fact ────────────────────────────────────────────────────────────────────────────────────────────────────
select is(pg_temp.report('connected',current_setting('w.t0')::bigint)->>'state','connected','a Mac reports Codex connected');
select is(pg_temp.state()->'facts'->0->>'status','connected','... and the account reads it connected');
select is(pg_temp.state()->'facts'->0->>'deviceServiceId',current_setting('w.dev'),'... for that Mac');
select is(pg_temp.report('connected',current_setting('w.t0')::bigint)->>'state','connected','the same report again is acknowledged as recorded');
select is(pg_temp.report('disconnected',current_setting('w.t0')::bigint-5000)->>'state','connected','an OLDER report changes nothing and is answered as recorded');
select is(pg_temp.report('disconnected',current_setting('w.t0')::bigint)->>'state','disconnected','at equal time a disconnect beats a connect (the safe tie)');
select is(pg_temp.report('connected',current_setting('w.t0')::bigint)->>'state','disconnected','... and a connect at that time cannot undo it');
select is(pg_temp.report('connected',current_setting('w.t0')::bigint+1000)->>'state','connected','a newer connect is recorded');
select is(pg_temp.state()->'facts'->0->>'status','connected','... read connected');
select is(pg_temp.err(format('select pg_temp.report(%L,%s)','connected',pg_temp.now_ms()+300000)),'P0001:matrix_invalid:invalid','a report time from the future is refused');
select is(pg_temp.err(format('select pg_temp.report(%L,%s)','stale',pg_temp.now_ms())),'P0001:matrix_invalid:invalid','`stale` is something a read says, never a Mac');
select is(pg_temp.err(format('select pg_temp.report(%L,%s,%L)','connected',pg_temp.now_ms(),'{"accessToken":"x"}')),'P0001:matrix_invalid:invalid','a token key is refused: the platform never takes one');
select is(pg_temp.err(format('select pg_temp.report(%L,%s,%L)','connected',pg_temp.now_ms(),'{"email":"p@example.test"}')),'P0001:matrix_invalid:invalid','an e-mail key is refused');
select is(pg_temp.err(format('select pg_temp.report(%L,%s,%L)','connected',pg_temp.now_ms(),jsonb_build_object('accountId',current_setting('w.other'))::text)),'P0001:matrix_invalid:invalid','a body naming another account is refused');
select is(pg_temp.err(format('select pg_temp.report(%L,%s,%L,%L,%L)','connected',pg_temp.now_ms(),'{}',current_setting('w.dev'),current_setting('w.other'))),'P0001:matrix_invalid:invalid','another owner''s session cannot report for this account''s Mac');
select is(pg_temp.err(format('select pg_temp.report(%L,%s,%L)','connected',pg_temp.now_ms(),'{"routeEpoch":0}')),'P0001:matrix_invalid:invalid','a route epoch of zero is refused');
-- A fact the platform no longer vouches for reads stale, and stale is never connected.
update atum_private.work_subscription_facts set recorded_at=clock_timestamp()-interval '90000 seconds' where device_service_id=current_setting('w.dev')::uuid;
select is(pg_temp.state()->'facts'->0->>'status','stale','a connected fact older than a day reads stale (an expired fact)');
select is(atum_private.work_subscription_status(current_setting('w.dev')::uuid),'stale','... in the private reader as well');
select is(pg_temp.report('connected',current_setting('w.t0')::bigint+2000)->>'state','connected','a fresh report revives it');
select is(pg_temp.state()->'facts'->0->>'status','connected','... read connected again');
select is(pg_temp.report('connected',current_setting('w.t0')::bigint,'{}',current_setting('w.dev2'))->>'state','connected','a second Mac reports its own fact');
select is(jsonb_array_length(pg_temp.state()->'facts'),2,'the account reads one fact per Mac');
-- The consent sheet tells the owner's Macs apart by the registry's own label, a display name and nothing more.
update atum_private.device_services set display_name='Studio Mac' where device_service_id=current_setting('w.dev2')::uuid;
select is((select jsonb_object_agg(e->>'deviceServiceId',e->>'displayName') from jsonb_array_elements(pg_temp.state()->'facts') e),
  jsonb_build_object(current_setting('w.dev'),'MacBook Pro',current_setting('w.dev2'),'Studio Mac'),'each fact names its Mac by the registry display name');
select is((select string_agg(k,',' order by k collate "C") from jsonb_object_keys(pg_temp.state()->'facts'->0) k),'deviceServiceId,displayName,observedAt,provider,status',
  'a fact carries exactly those keys: a name and no token, login, e-mail or plan name');
select is(pg_temp.state(current_setting('w.other')::uuid)->'facts','[]'::jsonb,'another account reads none of them');

-- ── 4b-2: the consent: eligibility, shape, scope ────────────────────────────────────────────────────────────────────
select is(pg_temp.err(format('select pg_temp.cset(%L,%L)',jsonb_build_array(current_setting('w.b1')),jsonb_build_array(current_setting('w.dev')))),'P0001:matrix_denied:not_eligible','another account''s assistant cannot be named');
select is(pg_temp.err(format('select pg_temp.cset(%L,%L)',jsonb_build_array(gen_random_uuid()),jsonb_build_array(current_setting('w.dev')))),'P0001:matrix_denied:not_eligible','an unknown assistant cannot be named');
select is(pg_temp.err(format('select pg_temp.cset(%L,%L)',jsonb_build_array(current_setting('w.a1')),jsonb_build_array(gen_random_uuid()))),'P0001:matrix_denied:unknown_device','an unknown Mac cannot be named');
select is(pg_temp.err(format('select pg_temp.cset(%L,%L)','[]'::jsonb,jsonb_build_array(current_setting('w.dev')))),'P0001:matrix_invalid:invalid','the legacy consent payload names at least one assistant');
select is(pg_temp.err(format('select pg_temp.cset(%L,%L)',jsonb_build_array(current_setting('w.a1')),'[]'::jsonb)),'P0001:matrix_invalid:invalid','... and at least one Mac');
select is(pg_temp.err(format('select pg_temp.cset(%L,%L)',jsonb_build_array(current_setting('w.a1'),current_setting('w.a1')),jsonb_build_array(current_setting('w.dev')))),'P0001:matrix_invalid:invalid','a duplicate assistant is refused');
select is(pg_temp.err(format('select pg_temp.cset(%L,%L)','"*"'::jsonb,jsonb_build_array(current_setting('w.dev')))),'P0001:matrix_invalid:invalid','the legacy consent payload requires IDs, not a wildcard');
select is(pg_temp.err(format('select pg_temp.cset(%L,%L)',jsonb_build_array('not-a-uuid'),jsonb_build_array(current_setting('w.dev')))),'P0001:matrix_invalid:invalid','a malformed id is refused');
select is(pg_temp.err(format('select pg_temp.cset(%L,%L,false,%L)',jsonb_build_array(current_setting('w.a1')),jsonb_build_array(current_setting('w.dev')),'{"provider":"unknown-plan"}')),'P0001:matrix_invalid:invalid','an unknown plan cannot be consented');
select is(pg_temp.err(format('select pg_temp.cset(%L,%L,false,%L)',jsonb_build_array(current_setting('w.a1')),jsonb_build_array(current_setting('w.dev')),jsonb_build_object('accountId',current_setting('w.owner'))::text)),'P0001:matrix_invalid:invalid','the account is the session''s, never a field');
select is(pg_temp.err(format('select pg_temp.cset(%L,%L,false,%L)',jsonb_build_array(current_setting('w.a1')),jsonb_build_array(current_setting('w.dev')),'{"alsoWhenScheduled":"yes"}')),'P0001:matrix_invalid:invalid','the scheduled flag is a boolean');
select is((select count(*)::int from atum_private.work_consents),0,'every refusal left the account off');
-- Owner decision 2026-11-23 / 0540: Claude and Antigravity are eligible plans too.
select is(pg_temp.cset(jsonb_build_array(current_setting('w.a1')),jsonb_build_array(current_setting('w.dev')),false,'{"provider":"claude"}')->>'state','on','Claude can be consented');
select is(pg_temp.cset(jsonb_build_array(current_setting('w.a1')),jsonb_build_array(current_setting('w.dev')),false,'{"provider":"antigravity"}')->>'state','on','Antigravity can be consented');

select set_config('w.rec1',pg_temp.cset(jsonb_build_array(current_setting('w.a1')),jsonb_build_array(current_setting('w.dev')),false)::text,true);
select is(current_setting('w.rec1')::jsonb->>'state','on','a valid set turns the consent on');
select is(current_setting('w.rec1')::jsonb->>'revision','1','... at revision 1');
select is(current_setting('w.rec1')::jsonb->'agents',jsonb_build_array(current_setting('w.a1')),'... naming that assistant only');
select is(current_setting('w.rec1')::jsonb->'devices',jsonb_build_array(current_setting('w.dev')),'... and that Mac only');
select is(current_setting('w.rec1')::jsonb->>'alsoWhenScheduled','false','... retaining the legacy scheduled flag');
select ok((current_setting('w.rec1')::jsonb->>'grantedAt')::bigint between current_setting('w.t0')::bigint-1000 and pg_temp.now_ms()+1000,'... recorded with the time it was granted');
select ok(not (current_setting('w.rec1')::jsonb ? 'revokedAt'),'... and no revocation time');
select is(pg_temp.cset(jsonb_build_array(current_setting('w.a1')),jsonb_build_array(current_setting('w.dev')),false),current_setting('w.rec1')::jsonb,'the same scope again (a retry) changes nothing, not even the time');
select is(pg_temp.state()->'consent',current_setting('w.rec1')::jsonb,'the account reads the record the app wrote');
-- Legacy 1.2 scope by assistant and Mac; current connection authority is checked alongside it.
select pg_temp.pull(0); -- announces both assistants to this Mac
select pg_temp.pull(0,current_setting('w.dev2'));
\i :c5_backfill
select is(atum_private.work_consent_covers(current_setting('w.owner')::uuid,current_setting('w.dev')::uuid,current_setting('w.a1')::uuid),true,'the named assistant on the named Mac is covered');
select is(atum_private.work_consent_covers(current_setting('w.owner')::uuid,current_setting('w.dev')::uuid,current_setting('w.a2')::uuid),true,'backfilled legacy scope covers another owner assistant');
select ok(atum_private.work_consent_covers(current_setting('w.owner')::uuid,current_setting('w.dev')::uuid,current_setting('w.a2')::uuid,'codex'),'backfill preserves connection authority');
select ok(not atum_private.work_consent_covers(current_setting('w.owner')::uuid,current_setting('w.dev')::uuid,current_setting('w.b1')::uuid,'codex'),'connection never consents another account''s assistant');
select is(atum_private.work_consent_covers(current_setting('w.owner')::uuid,current_setting('w.dev2')::uuid,current_setting('w.a1')::uuid),true,'backfill covers the owner second Mac');
select is(pg_temp.snap()->'agents',pg_temp.sorted(array[current_setting('w.a1'),current_setting('w.a2')]),'backfilled snapshot covers both assistants');
select is(pg_temp.snap(current_setting('w.dev2'))->'agents',pg_temp.sorted(array[current_setting('w.a1'),current_setting('w.a2')]),'backfilled second Mac snapshot covers both assistants');
select is(pg_temp.snap(current_setting('w.dev2'))->>'state','on','... though the account''s consent is on');
-- A change of scope is a new revision; alsoWhenScheduled is the owner's choice.
select is(pg_temp.cset(jsonb_build_array(current_setting('w.a1'),current_setting('w.a2')),jsonb_build_array(current_setting('w.dev'),current_setting('w.dev2')),true)->>'revision','3','a wider scope is revision 2');
select is(pg_temp.snap()->>'alsoWhenScheduled','true','... with scheduled use the owner chose');
select is(pg_temp.snap(current_setting('w.dev2'))->'agents',pg_temp.sorted(array[current_setting('w.a1'),current_setting('w.a2')]),'... and both Macs now name both assistants');
select is((select count(*)::int from atum_private.work_consent_events where owner=current_setting('w.owner')::uuid and provider='codex' and kind='grant'),3,'each Codex grant is recorded independently of other plans');
select is((select count(*)::int from atum_private.work_consent_events where owner=current_setting('w.owner')::uuid and kind='grant'),7,'all plan grants are audited: two Codex, one Claude and one Antigravity');
-- The effective scope is read live.
select atum.device_service_work_agent_set(current_setting('w.owner')::uuid,jsonb_build_object('operation','work_agent_remove','deviceServiceId',current_setting('w.dev'),'agentPrincipal',current_setting('w.a2')));
select is(pg_temp.snap()->'agents',jsonb_build_array(current_setting('w.a1')),'an assistant the owner removed from this Mac drops out of its snapshot');
select atum.device_service_work_agent_set(current_setting('w.owner')::uuid,jsonb_build_object('operation','work_agent_add','deviceServiceId',current_setting('w.dev'),'agentPrincipal',current_setting('w.a2')));
select is(pg_temp.snap()->'agents',pg_temp.sorted(array[current_setting('w.a1'),current_setting('w.a2')]),'... and is back when the owner adds it back');

-- ── Revocation propagation inside the sync ──────────────────────────────────────────────────────────────────────────
select is(pg_temp.pull(0)->'consent'->>'revision','3','a 1.2 pull carries this Mac''s consent snapshot');
select ok((select pg_temp.pull(0) ? 'consent' and pg_temp.pull(0) ?& array['deviceServiceId','accountId','issuedAt','fromSeq','headSeq','entitled','changes','hasMore']),'... beside the usual page');
select is((select array_agg(k order by k) from jsonb_object_keys(atum.device_service_work_sync_pull(current_setting('w.owner')::uuid,jsonb_build_object('operation','work_sync_pull',
    'deviceServiceId',current_setting('w.dev'),'accountId',current_setting('w.owner'),'appliedSeq',0,'routeEpoch',1)) ) k),
  array['accountId','changes','deviceServiceId','entitled','fromSeq','hasMore','headSeq','issuedAt'],'a 1.1 pull is answered by the 0524 function with no key it does not know');
select is(pg_temp.err(format('select pg_temp.pull(0,%L,%L)',current_setting('w.dev'),'{"contract":"1.3"}')),'P0001:matrix_invalid:invalid','a pull naming a future contract is refused');
select is(pg_temp.err(format('select pg_temp.pull(0,%L,%L)',current_setting('w.dev'),'{"note":"x"}')),'P0001:matrix_invalid:invalid','an unknown key on the pull is still refused');
-- The ack reports the revision the Mac applied, forward only, never above the platform's.
select is(coalesce((select applied_revision from atum_private.work_consent_delivery where device_service_id=current_setting('w.dev')::uuid),0)::int,0,'before any ack nothing is applied');
select is(pg_temp.ack('{"consentRevision":2}')->>'deviceServiceId',current_setting('w.dev'),'the ack carries the applied consent revision');
select is((select applied_revision from atum_private.work_consent_delivery where device_service_id=current_setting('w.dev')::uuid)::int,2,'... recorded for that Mac');
select is(pg_temp.err(format('select pg_temp.ack(%L)','{"consentRevision":99}')),'PT409:matrix_conflict:ahead_of_head','a revision above the platform''s is refused');
select pg_temp.ack('{"consentRevision":1}');
select is((select applied_revision from atum_private.work_consent_delivery where device_service_id=current_setting('w.dev')::uuid)::int,2,'a lower revision never lowers it');
select is(pg_temp.err(format('select pg_temp.ack(%L)','{"consentRevision":-1}')),'P0001:matrix_invalid:invalid','a negative revision is refused');
select is((select applied_revision from atum_private.work_consent_delivery where device_service_id=current_setting('w.dev2')::uuid)::int,null,'another Mac''s delivery is untouched');

-- ── The cloud's read ────────────────────────────────────────────────────────────────────────────────────────────────
insert into atum_private.cloud_controllers(id,capacity) values ('45900000-0000-4000-8000-000000000010',10);
insert into atum.matrix_executors(id,owner,agent,device,operation_id,state)
  values ('45900000-0000-4000-8000-000000000011',current_setting('w.owner')::uuid,current_setting('w.a1')::uuid,'WSUBX',gen_random_uuid(),'active');
insert into atum_private.cloud_enrollments(owner,agent,kind,executor,controller,request_id,request_hash,disclosure_version,state,trust)
  values (current_setting('w.owner')::uuid,current_setting('w.a1')::uuid,'cloud','45900000-0000-4000-8000-000000000011','45900000-0000-4000-8000-000000000010',gen_random_uuid(),repeat('d',64),1,'active','trusted');
insert into atum_private.agent_runtime(agent,owner,runtime,generation,computer,incarnation,image,home_root,credential_binding)
  values (current_setting('w.a1')::uuid,current_setting('w.owner')::uuid,'hermes',1,'45900000-0000-4000-8000-000000000001','45900000-0000-4000-8000-000000000002','hermes:test','/agents/w','opaque');
select atum.agent_runtime_host_register('45900000-0000-4000-8000-000000000001','45900000-0000-4000-8000-000000000002',repeat('a',64));
select set_config('w.cred',atum.agent_runtime_start('45900000-0000-4000-8000-000000000001','45900000-0000-4000-8000-000000000002',repeat('a',64),current_setting('w.a1')::uuid,'owner',1)->>'credential',true);
select is(atum.agent_runtime_work_subscriptions(current_setting('w.cred'))->>'agent',current_setting('w.a1'),'the read is for the credential''s own agent');
select is(atum.agent_runtime_work_subscriptions(current_setting('w.cred'))->>'owner',current_setting('w.owner'),'... on that agent''s owner''s Macs');
select is(jsonb_array_length(pg_temp.cloud()),2,'one entry per Mac of the owner with a Work route');
select is((pg_temp.a1(current_setting('w.dev')))->>'consented','true','the named assistant on the named Mac is consented');
select is((pg_temp.a1(current_setting('w.dev')))->>'connected','true','... with the plan connected there');
select is((pg_temp.a1(current_setting('w.dev')))->>'consentRevision','3','... at the explicit consent revision');
select is((pg_temp.a1(current_setting('w.dev')))->>'appliedRevision','3','... explicit consent revision matches the applied ack');
select is((pg_temp.a1(current_setting('w.dev')))->>'alsoWhenScheduled','true','... for scheduled use too, as the owner chose');
select is((pg_temp.a1(current_setting('w.dev2')))->>'consented','true','the second Mac is named too');
select is((pg_temp.a1(current_setting('w.dev2')))->>'appliedRevision','3','... reports the current explicit consent revision');
select is(atum.agent_runtime_work_subscriptions(current_setting('w.cred'))::text like '%sealed%' or atum.agent_runtime_work_subscriptions(current_setting('w.cred'))::text like '%grant%',false,'the read carries no grant and nothing sealed');
select is(pg_temp.err('select atum.agent_runtime_work_subscriptions(''not-a-credential'')'),'P0001:runtime_credential_denied','a wrong credential is refused');
select is(pg_temp.err('select atum.agent_runtime_work_subscriptions(null)'),'P0001:runtime_credential_denied','a missing credential is refused');
-- A stale fact is not a connection.
update atum_private.work_subscription_facts set recorded_at=clock_timestamp()-interval '90000 seconds' where device_service_id=current_setting('w.dev')::uuid;
select is((pg_temp.a1(current_setting('w.dev')))->>'connected','false','a stale fact reads as not connected to the cloud');
update atum_private.work_subscription_facts set state='disconnected',recorded_at=clock_timestamp() where device_service_id=current_setting('w.dev')::uuid;
select is((pg_temp.a1(current_setting('w.dev')))->>'connected','false','a disconnected plan reads as not connected');
update atum_private.work_subscription_facts set state='connected' where device_service_id=current_setting('w.dev')::uuid;
-- C5 / 0559: explicit scopes restrict legacy connection-derived authority.
select pg_temp.cset(jsonb_build_array(current_setting('w.a2')),jsonb_build_array(current_setting('w.dev')),false);
\i :c5_backfill
select is((pg_temp.a1(current_setting('w.dev')))->>'consented','true','legacy scope backfill retains another assistant');
select pg_temp.cset(jsonb_build_array(current_setting('w.a1')),jsonb_build_array(current_setting('w.dev')),false);
\i :c5_backfill
select is((pg_temp.a1(current_setting('w.dev2')))->>'consented','true','legacy scope backfill retains another connected Mac');
select pg_temp.cset(jsonb_build_array(current_setting('w.a1')),jsonb_build_array(current_setting('w.dev')),false);

\i :c5_backfill
-- Owner decision 2026-11-23 / 0540: the per-Mac switch stops both owner and scheduled turns.
select is((pg_temp.a1(current_setting('w.dev')))->>'alsoWhenScheduled','true','backfilled legacy scope retains scheduled authority');
select atum.device_service_work_agent_set(current_setting('w.owner')::uuid,jsonb_build_object('operation','work_agent_remove','deviceServiceId',current_setting('w.dev'),'agentPrincipal',current_setting('w.a1')));
select is((pg_temp.a1(current_setting('w.dev')))->>'consented','false','per-Mac exclusion stops connection consent immediately');
select is((pg_temp.a1(current_setting('w.dev')))->>'alsoWhenScheduled','false','per-Mac exclusion stops scheduled consent too');
select is((pg_temp.a1(current_setting('w.dev2')))->>'consented','true','the other Mac remains covered by the legacy backfill');
select atum.device_service_work_agent_set(current_setting('w.owner')::uuid,jsonb_build_object('operation','work_agent_add','deviceServiceId',current_setting('w.dev'),'agentPrincipal',current_setting('w.a1')));

-- ── Revocation ──────────────────────────────────────────────────────────────────────────────────────────────────────
select set_config('w.rev',pg_temp.crevoke()::text,true);
select is(current_setting('w.rev')::jsonb->>'state','off','a revoke turns the consent off');
select ok((current_setting('w.rev')::jsonb->>'revision')::int>(current_setting('w.rec1')::jsonb->>'revision')::int,'... at a higher revision');
select ok((current_setting('w.rev')::jsonb->>'revokedAt')::bigint>0 and current_setting('w.rev')::jsonb ? 'grantedAt','... recorded with the time it was revoked');
select is(current_setting('w.rev')::jsonb->'agents','[]'::jsonb,'... keeping nothing of the scope');
select is(current_setting('w.rev')::jsonb->'devices','[]'::jsonb,'... of the Macs either');
select is(pg_temp.snap()->>'state','off','the Mac learns it on its next pull');
select is(pg_temp.pull(0)->'consent'->'agents','[]'::jsonb,'... with no assistant named');
select is(pg_temp.pull(0)->'consent'->>'revision',current_setting('w.rev')::jsonb->>'revision','... at the revoking revision');
select is((pg_temp.a1(current_setting('w.dev')))->>'consented','false','explicit revocation overrides connection authority');
select is((pg_temp.a1(current_setting('w.dev')))->>'consentRevision',current_setting('w.rev')::jsonb->>'revision','... reporting the revoking revision');
-- C5 / 0559: explicit consent revisions replace connection timestamps; delivery remains forward only.
select ok((select applied_revision from atum_private.work_consent_delivery where device_service_id=current_setting('w.dev')::uuid)<(current_setting('w.rev')::jsonb->>'revision')::bigint,'legacy delivery remains behind the revoked revision until ack');
select is(atum_private.work_consent_covers(current_setting('w.owner')::uuid,current_setting('w.dev')::uuid,current_setting('w.a1')::uuid),false,'a revoked legacy consent covers nothing in the 1.2 reader');
select is(pg_temp.crevoke(),current_setting('w.rev')::jsonb,'a second revoke is the same answer, not a new revision');
select is((select count(*)::int from atum_private.work_consent_events where owner=current_setting('w.owner')::uuid and kind='revoke'),1,'... and one revoke is recorded');
select pg_temp.ack(format('{"consentRevision":%s}',current_setting('w.rev')::jsonb->>'revision')::jsonb);
select is((select applied_revision from atum_private.work_consent_delivery where device_service_id=current_setting('w.dev')::uuid),(current_setting('w.rev')::jsonb->>'revision')::bigint,'the Mac''s legacy ack closes the delivery gap');
select is(pg_temp.crevoke(current_setting('w.other')::uuid)->>'state','off','another account''s revoke is its own default and touches nothing here');
select is((select count(*)::int from atum_private.work_consents where owner=current_setting('w.owner')::uuid and state='off'),1,'this account stays off');
-- A grant after a revoke is a new, explicit act.
select is(pg_temp.cset(jsonb_build_array(current_setting('w.a1')),jsonb_build_array(current_setting('w.dev')),false)->>'state','on','the owner can consent again');
select ok((pg_temp.cset(jsonb_build_array(current_setting('w.a1')),jsonb_build_array(current_setting('w.dev')),false)->>'revision')::int>(current_setting('w.rev')::jsonb->>'revision')::int,'... at a still higher revision');
select ok(not (atum_private.work_consent_record(current_setting('w.owner')::uuid) ? 'revokedAt'),'... with no revocation time showing');

-- A retired assistant leaves every read with no write by the owner, and cannot be named again.
select pg_temp.cset(jsonb_build_array(current_setting('w.a1'),current_setting('w.a2')),jsonb_build_array(current_setting('w.dev')),false);
update atum.assistants set status='retired' where principal=current_setting('w.a2')::uuid;
select is(pg_temp.snap()->'agents',jsonb_build_array(current_setting('w.a1')),'a retired assistant drops out of every snapshot with no write by the owner');
select is(pg_temp.err(format('select pg_temp.cset(%L,%L)',jsonb_build_array(current_setting('w.a2')),jsonb_build_array(current_setting('w.dev')))),'P0001:matrix_denied:not_eligible','... and cannot be named again');
select is(pg_temp.snap()->'agents',jsonb_build_array(current_setting('w.a1')),'... and a1 stays');

-- ── A revoked Mac and a rotated key withdraw the fact and the scope ────────────────────────────────────────────────
update atum_private.device_services set enrollment_epoch=2 where device_service_id=current_setting('w.dev')::uuid;
select is(atum_private.work_subscription_status(current_setting('w.dev')::uuid),null,'after a native key rotation the fact is withdrawn until the Mac enrolls again');
select is(atum_private.work_consent_covers(current_setting('w.owner')::uuid,current_setting('w.dev')::uuid,current_setting('w.a1')::uuid),false,'... and so is the consent on that Mac');
select is(pg_temp.err(format('select pg_temp.report(%L,%s)','connected',pg_temp.now_ms())),'PT409:matrix_conflict:stale_enrollment','... and a report is refused until it does');
update atum_private.device_services set enrollment_epoch=1 where device_service_id=current_setting('w.dev')::uuid;
-- Native enrollment invalidates the old fact on key rotation. Restore a fresh
-- fact for the first Mac so this checks which Mac survives the revocation.
select pg_temp.report('connected',pg_temp.now_ms());
update atum_private.device_services set state='revoked',revoked_at=clock_timestamp() where device_service_id=current_setting('w.dev2')::uuid;
select is(atum_private.work_subscription_status(current_setting('w.dev2')::uuid),null,'a revoked Mac has no fact');
select is(pg_temp.state()->'facts'->0->>'deviceServiceId',current_setting('w.dev'),
  'only the first Mac remains in the account read');
select is(jsonb_array_length(pg_temp.cloud()),1,'... and out of the cloud''s');
select is(pg_temp.err(format('select pg_temp.report(%L,%s,%L,%L)','connected',pg_temp.now_ms(),'{}',current_setting('w.dev2'))),'P0001:matrix_denied:revoked','a revoked Mac cannot report');
select is(pg_temp.err(format('select pg_temp.cset(%L,%L)',jsonb_build_array(current_setting('w.a1')),jsonb_build_array(current_setting('w.dev2')))),'P0001:matrix_denied:unknown_device','... nor be named in a consent');
-- The owner stops being active: nothing is read for them.
update atum.principals set state='suspended' where id=current_setting('w.owner')::uuid;
select is(pg_temp.err('select pg_temp.state()'),'P0001:matrix_denied','a suspended owner reads nothing');
select is(pg_temp.err(format('select pg_temp.cset(%L,%L)',jsonb_build_array(current_setting('w.a1')),jsonb_build_array(current_setting('w.dev')))),'P0001:matrix_denied','... and sets nothing');
select * from finish();
rollback;
