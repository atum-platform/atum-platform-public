\set ON_ERROR_STOP on
begin;
set local search_path=public,extensions;
select no_plan();
\ir fixtures/0536_work_relay.inline-seed.sql

select set_config('w.go_model','opencode-go/deepseek-v4.1-flash',true),
       set_config('w.go_other_model','opencode-go/muse-spark-1.3',true);

create function pg_temp.go_report(p_device text, p_model text,
  p_state text default 'connected', p_over jsonb default '{}') returns jsonb
language sql as $$
  select pg_temp.report(p_state, current_setting('w.t0')::bigint+1000, jsonb_build_object(
    'provider','opencode-go',
    'models',case when p_model is null then '[]'::jsonb
                  else jsonb_build_array(jsonb_build_object('id',p_model,'displayName','Fixture Model')) end
  )||p_over,p_device)
$$;
create function pg_temp.go_consent(p_devices jsonb, p_scheduled boolean default false) returns jsonb
language sql as $$
  select pg_temp.cset('"all"',p_devices,p_scheduled,'{"provider":"opencode-go"}')
$$;
create function pg_temp.go_snapshot() returns jsonb language sql as $$
  select atum.device_service_work_selection_read(current_setting('w.owner')::uuid,current_setting('w.a1')::uuid)
$$;
create function pg_temp.go_pick(p_model text default current_setting('w.go_model'), p_extra jsonb default '{}',
  p_revision bigint default (pg_temp.go_snapshot()->>'revision')::bigint,
  p_agent text default current_setting('w.a1')) returns jsonb language sql as $$
  select atum.device_service_work_selection_set(current_setting('w.owner')::uuid,jsonb_build_object(
    'operation','work_selection_set','agentPrincipal',p_agent,'expectedRevision',p_revision,
    'selection',jsonb_build_object('provider','atum-work','plan','opencode-go','model',p_model)||p_extra))
$$;
create function pg_temp.go_eligible() returns jsonb language sql as $$
  select atum.device_service_work_plan_eligibility_read(current_setting('w.owner')::uuid,current_setting('w.a1')::uuid,
    array['codex','claude','antigravity','opencode-go'])->'plans'->3
$$;
create function pg_temp.go_machines() returns jsonb language sql as $$
  select atum.device_service_work_plan_machines_read(current_setting('w.owner')::uuid,current_setting('w.a1')::uuid,
    array['codex','claude','antigravity','opencode-go'])->'plans'->3->'machines'
$$;
create function pg_temp.go_sync(p_contract text, p_device text default current_setting('w.dev'),
  p_extra jsonb default '{"planConsent":true}') returns jsonb language sql as $$
  select atum.device_service_work_sync_pull_13(current_setting('w.owner')::uuid,jsonb_build_object(
    'operation','work_sync_pull','deviceServiceId',p_device,'accountId',current_setting('w.owner'),
    'appliedSeq',0,'routeEpoch',1,'contract',p_contract)||p_extra)
$$;
create function pg_temp.go_sync_consent(p_device text default current_setting('w.dev')) returns jsonb language sql as $$
  select p from jsonb_array_elements(pg_temp.go_sync('1.6',p_device)->'planConsents') p
  where p->>'provider'='opencode-go'
$$;
create function pg_temp.go_publish(p_device text) returns jsonb language sql as $$
  select atum.device_service_work_t3_mcp_set(current_setting('w.owner')::uuid,p_device::uuid,
    'https://mac.work.test/mcp','v1.'||repeat('a',16)||'.'||repeat('b',22)||'.cc',1,pg_temp.now_ms()+600000)
$$;

select is(pg_temp.go_eligible()->>'status','connect','an unreported Go plan offers Connect');
select is(pg_temp.err($q$select pg_temp.go_report(current_setting('w.dev'),'opencode_go/slug')$q$),
  'P0001:matrix_invalid:invalid','the cloud provider spelling is not a native model prefix');
select is(pg_temp.err($q$select pg_temp.go_report(current_setting('w.dev'),'opencode-go/')$q$),
  'P0001:matrix_invalid:invalid','report rejects an empty model slug');
select is(pg_temp.err($q$select pg_temp.go_report(current_setting('w.dev'),'opencode-go/extra/path')$q$),
  'P0001:matrix_invalid:invalid','report rejects a nested slug');
select is(pg_temp.err($q$select pg_temp.go_report(current_setting('w.dev'),'opencode-go/'||repeat('a',189))$q$),
  'P0001:matrix_invalid:invalid','report rejects a 201-byte model ID');
select ok(atum_private.work_opencode_go_model_ok('opencode-go/'||repeat('a',188)),
  'a 200-byte model ID is valid');
select is(pg_temp.err($q$select pg_temp.go_report(current_setting('w.dev'),current_setting('w.go_model'),
  'connected',jsonb_build_object('accountId',current_setting('w.other')))$q$),
  'P0001:matrix_invalid:invalid','report is bound to the authenticated owner');

select pg_temp.go_report(current_setting('w.dev'),current_setting('w.go_model'));
select pg_temp.go_report(current_setting('w.dev2'),current_setting('w.go_other_model'));
select pg_temp.go_publish(current_setting('w.dev'));
select pg_temp.go_publish(current_setting('w.dev2'));
select is(pg_temp.go_eligible()->>'status','unavailable','sign-in and publication do not implicitly grant Go');
select is(pg_temp.go_machines(),'[]'::jsonb,'the automatic machine read respects default-off consent');
select is(pg_temp.err('select pg_temp.go_pick()'),'P0001:matrix_denied:plan_not_connected_or_consented',
  'an automatic selection requires explicit consent');
select is(pg_temp.go_sync_consent()->>'state','off','host sync cannot turn default-off into a grant');
select is(pg_temp.err($q$select pg_temp.go_consent(jsonb_build_array(current_setting('w.dev')),true)$q$),
  'P0001:matrix_invalid:invalid','Go cannot be granted for scheduled use');
select is(pg_temp.go_consent(jsonb_build_array(current_setting('w.dev')))->>'alsoWhenScheduled','false',
  'explicit foreground consent is accepted');
select is(pg_temp.go_eligible()->'models',
  jsonb_build_array(jsonb_build_object('id',current_setting('w.go_model'),'displayName','Fixture Model')),
  'eligibility includes only models from published Macs covered by consent');
select is(pg_temp.go_machines(),jsonb_build_array(current_setting('w.dev')),'machine list is scoped to the consent');
select is(pg_temp.err($q$select pg_temp.go_pick(p_extra=>'{"effort":"high"}')$q$),'P0001:matrix_invalid:invalid',
  'Go rejects selection effort');
select is(pg_temp.err($q$select pg_temp.go_pick('opencode-go/')$q$),'P0001:matrix_invalid:invalid',
  'selection rejects an empty model slug');
select is(pg_temp.err($q$select pg_temp.go_pick(p_agent=>current_setting('w.b1'))$q$),'P0001:matrix_not_found',
  'another owner''s agent cannot be assigned a Go model');
select is(pg_temp.err('select pg_temp.go_pick(p_revision=>0)'),'PT409:matrix_conflict:selection_revision',
  'a stale revision cannot overwrite the current choice');
select is(pg_temp.go_pick()-'revision',jsonb_build_object('provider','atum-work','plan','opencode-go','model',current_setting('w.go_model')),
  'automatic selection stores the exact model with no chosen machine');
select is(pg_temp.go_snapshot()->'selection'->>'plan','opencode-go','the internal owner read returns the persisted selection');

select pg_temp.go_consent(jsonb_build_array(current_setting('w.dev'),current_setting('w.dev2')));
select is(pg_temp.err($q$select pg_temp.go_pick(p_extra=>jsonb_build_object('deviceServiceId',current_setting('w.dev2')))$q$),
  'P0001:matrix_invalid:invalid_field','consent for a different Go model cannot satisfy a named machine');
select is(pg_temp.go_pick(p_extra=>jsonb_build_object('deviceServiceId',current_setting('w.dev')))->>'deviceServiceId',
  current_setting('w.dev'),'an active consented publisher of the exact model is selectable');

select is(jsonb_array_length(pg_temp.go_sync('1.3')->'planConsents'),3,'legacy plan-consent sync keeps three plans');
select is(pg_temp.go_sync('1.3')->'selections','[]'::jsonb,'legacy sync hides the stored Go selection');
select ok(not (pg_temp.go_sync('1.6',p_extra=>'{}') ? 'planConsents'),'the plan-consent field is still explicitly requested');
select is(jsonb_array_length(pg_temp.go_sync('1.6')->'planConsents'),4,'negotiated sync has four plans');
select is(pg_temp.go_sync('1.6')->'selections'->0->'selection'->>'model',current_setting('w.go_model'),
  'negotiated sync carries the saved selection');
select is(pg_temp.go_sync_consent() - array['revision','grantedAt'],
  jsonb_build_object('provider','opencode-go','state','on','agents',pg_temp.sorted(array[current_setting('w.a1'),current_setting('w.a2')]),
    'alsoWhenScheduled',false,'scheduledAgents','[]'::jsonb),
  'negotiated Go consent covers foreground only');
select is((pg_temp.go_sync('1.6')->'planConsents') - 3,pg_temp.go_sync('1.3')->'planConsents',
  'the three existing consent rows have identical wire values');
select ok(not (atum.device_service_work_plan_readiness_read(current_setting('w.owner')::uuid)->'plans' ? 'opencode-go'),
  'legacy readiness contains no fourth plan');
select ok(exists(select 1 from jsonb_array_elements(atum.account_connections(current_setting('w.owner')::uuid)->'connections') c
    where c->>'id'='opencode_go' and c->>'custody'='cloud')
  and not exists(select 1 from jsonb_array_elements(atum.account_connections(current_setting('w.owner')::uuid)->'connections') c
    where c->>'id'='opencode-go'),'account connections still report only the distinct cloud OpenCode Go entry');
select is(pg_temp.state()->'consent'->>'provider','codex','a provider-less owner subscription read is still Codex');

insert into atum_private.cloud_controllers(id,capacity) values ('45900000-0000-4000-8000-000000000010',10);
insert into atum.matrix_executors(id,owner,agent,device,operation_id,state)
  values ('45900000-0000-4000-8000-000000000011',current_setting('w.owner')::uuid,
    current_setting('w.a1')::uuid,'GOTEST',gen_random_uuid(),'active');
insert into atum_private.cloud_enrollments(owner,agent,kind,executor,controller,request_id,request_hash,disclosure_version,state,trust)
  values (current_setting('w.owner')::uuid,current_setting('w.a1')::uuid,'cloud','45900000-0000-4000-8000-000000000011',
    '45900000-0000-4000-8000-000000000010',gen_random_uuid(),repeat('d',64),1,'active','trusted');
insert into atum_private.agent_runtime(agent,owner,runtime,generation,computer,incarnation,image,home_root,credential_binding)
  values (current_setting('w.a1')::uuid,current_setting('w.owner')::uuid,'hermes',1,
    '45900000-0000-4000-8000-000000000001','45900000-0000-4000-8000-000000000002','hermes:test','/agents/w','opaque');
select atum.agent_runtime_host_register('45900000-0000-4000-8000-000000000001','45900000-0000-4000-8000-000000000002',repeat('a',64));
do $$
begin
  perform set_config('w.cred',atum.agent_runtime_start(
    '45900000-0000-4000-8000-000000000001','45900000-0000-4000-8000-000000000002',
    repeat('a',64),current_setting('w.a1')::uuid,'owner',1)->>'credential',true);
end $$;

select ok((select (r->>'consented')::boolean and (r->>'connected')::boolean and not (r->>'alsoWhenScheduled')::boolean
  from jsonb_array_elements(pg_temp.cloud()) r
  where r->>'provider'='opencode-go' and r->>'deviceServiceId'=current_setting('w.dev')),
  'the credential-bound runtime read reports a connected foreground-only plan');
select is(atum.agent_runtime_work_selection(current_setting('w.cred'))->'selection'->>'model',
  current_setting('w.go_model'),'runtime selection resolves the exact saved Go model');

update atum_private.device_service_work_t3_mcp set expires_at_ms=1
  where device_service_id=current_setting('w.dev')::uuid;
select pg_temp.go_report(current_setting('w.dev2'),current_setting('w.go_model'),'connected',
  jsonb_build_object('observedAt',current_setting('w.t0')::bigint+1001));
select is(pg_temp.go_snapshot()->'selection'->>'deviceServiceId',current_setting('w.dev'),
  'transient publication expiry preserves the saved preference');
select is(pg_temp.err($q$select pg_temp.go_pick(p_extra=>jsonb_build_object('deviceServiceId',current_setting('w.dev')))$q$),
  'P0001:matrix_invalid:invalid_field','a different live publisher does not validate an expired named Mac');
select is(pg_temp.go_pick()->>'deviceServiceId',null,
  'an omitted Mac cannot carry an expired publisher into a new write');
select pg_temp.go_publish(current_setting('w.dev'));
select pg_temp.go_pick(p_extra=>jsonb_build_object('deviceServiceId',current_setting('w.dev')));
select pg_temp.go_report(current_setting('w.dev2'),current_setting('w.go_other_model'),'connected',
  jsonb_build_object('observedAt',current_setting('w.t0')::bigint+1002));

select set_config('w.go_rev',pg_temp.go_snapshot()->>'revision',true);
select pg_temp.go_report(current_setting('w.dev'),current_setting('w.go_other_model'),'connected',
  jsonb_build_object('observedAt',current_setting('w.t0')::bigint+1001));
select is(pg_temp.go_snapshot()->'selection'->>'deviceServiceId',null,'losing the exact model drops a named Mac to Automatic');
select is((pg_temp.go_snapshot()->>'revision')::bigint,current_setting('w.go_rev')::bigint+1,'dropping the Mac advances the fence');
select is(pg_temp.go_snapshot()->'selection'->>'model',current_setting('w.go_model'),'the owner model preference is preserved');
select is(pg_temp.err('select pg_temp.go_pick()'),'P0001:matrix_denied:plan_not_connected_or_consented',
  'no Mac can be selected for the missing model');

select pg_temp.go_pick(current_setting('w.go_other_model'),jsonb_build_object('deviceServiceId',current_setting('w.dev2')));
update atum_private.device_services set enrollment_epoch=enrollment_epoch+1
  where device_service_id=current_setting('w.dev2')::uuid;
select is(pg_temp.go_snapshot()->'selection'->>'deviceServiceId',null,'rotating the native enrollment also drops a named Mac');
select is(pg_temp.err($q$select pg_temp.go_report(current_setting('w.dev2'),current_setting('w.go_other_model'))$q$),
  'PT409:matrix_conflict:stale_enrollment','old enrollment cannot republish a Go model');
select is(pg_temp.go_machines(),jsonb_build_array(current_setting('w.dev')),'the prior enrollment does not appear in automatic candidates');

select atum.device_service_work_consent_revoke(current_setting('w.owner')::uuid,
  '{"operation":"work_consent_revoke","provider":"opencode-go"}');
select is(pg_temp.go_sync_consent()->>'state','off','host sync reflects explicit Go revocation');
select is(pg_temp.go_machines(),'[]'::jsonb,'revocation removes Go candidates');
select ok(not has_function_privilege('authenticated','atum_private.work_opencode_go_macs(uuid,uuid,text)','execute')
  and not has_function_privilege('anon','atum.device_service_work_selection_set(uuid,jsonb)','execute')
  and has_function_privilege('service_role','atum.device_service_work_selection_set(uuid,jsonb)','execute'),
  'only the service role can invoke the extended selection RPC');

select * from finish();
rollback;
