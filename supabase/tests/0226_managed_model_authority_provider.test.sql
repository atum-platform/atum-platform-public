begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(54);
\ir ../../scripts/cloud-file-test-fixture.sql

-- Derive the installed line-up instead of pinning it: this migration alone
-- publishes the five-model 2026-10-13.1 offer while the assembled stack carries
-- 0366's two-model 2026-10-31.1 successor. The exact successor snapshot is
-- pinned by 0366's own test; this suite asserts only behaviour both share.
select set_config('m.digest',(select policy_digest from atum_private.matrix_model_policy where singleton),true);
select set_config('m.default',(select default_alias from atum_private.matrix_model_policy where singleton),true);
select set_config('m.default_effort',(select default_effort from atum_private.matrix_model_catalog
  where alias=current_setting('m.default')),true);
select set_config('m.default_context',(select context_tokens::text from atum_private.matrix_model_catalog
  where alias=current_setting('m.default')),true);
select set_config('m.second',(select alias from atum_private.matrix_model_catalog
  where active and alias<>current_setting('m.default') order by sort_order limit 1),true);
select set_config('m.second_context',(select context_tokens::text from atum_private.matrix_model_catalog
  where alias=current_setting('m.second')),true);
select set_config('m.second_output',(select max_output_tokens::text from atum_private.matrix_model_catalog
  where alias=current_setting('m.second')),true);
select set_config('m.count',(select count(*)::text from atum_private.matrix_model_catalog where active),true);

-- Source activation is separate; the fixture opts its synthetic cloud policy
-- into every curated alias while preserving its small 600 micro-Proton ceiling.
update atum_private.cloud_dispatch_policy
  set aliases=(select jsonb_build_array('default')||jsonb_agg(alias order by sort_order)
    from atum_private.matrix_model_catalog where active);

create function pg_temp.err(p_sql text) returns text language plpgsql as $$
declare v_state text; v_msg text; v_detail text;
begin
  execute p_sql; return 'no error';
exception when others then
  get stacked diagnostics v_state=returned_sqlstate,v_msg=message_text,v_detail=pg_exception_detail;
  return v_state||':'||v_msg||coalesce(':'||nullif(v_detail,''),'');
end $$;
create function pg_temp.choice(p_request uuid,p_revision bigint,p_digest text,p_model text,p_effort text)
returns jsonb language sql as $$
  select atum.matrix_model_choice_write(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
    jsonb_build_object('profile','atum.model-choice/1.1','requestId',p_request,
      'expectedRevision',p_revision,'policyDigest',p_digest,
      'choice',jsonb_build_object('v',2,'source','atum','model',p_model,'effort',p_effort)))
$$;

select ok((select bool_and(relrowsecurity) from pg_class where oid in (
    'atum_private.matrix_model_policy'::regclass,'atum_private.matrix_model_catalog'::regclass,
    'atum_private.matrix_model_choices'::regclass,'atum_private.matrix_model_choice_requests'::regclass))
    and not has_table_privilege('service_role','atum_private.matrix_model_catalog','SELECT'),
  'policy, catalog, choice and replay rows are private RLS state');
select ok(has_function_privilege('service_role','atum.matrix_model_choice_read(uuid,uuid)','EXECUTE')
    and has_function_privilege('service_role','atum.matrix_model_choice_write(uuid,uuid,jsonb)','EXECUTE')
    and not has_function_privilege('authenticated','atum.matrix_model_choice_read(uuid,uuid)','EXECUTE'),
  'only service composition reaches model choice RPCs');
select ok(not has_function_privilege('service_role','atum_private.cloud_controller_invocation_pre_0226(uuid,jsonb)','EXECUTE')
    and not has_function_privilege('service_role','atum_private.cloud_controller_occurrence_pre_0226(uuid,text,uuid,jsonb)','EXECUTE')
    and not has_function_privilege('ledger_service','atum_private.cloud_model_grant_check_pre_0226(text,uuid,text)','EXECUTE'),
  'the three exact predecessor bodies are private');
select ok((select bool_and(context_tokens+max_output_tokens<=provider_context_tokens
      and max_output_tokens<=provider_max_output_tokens) from atum_private.matrix_model_catalog),
  'every input/output budget stays within its provider bounds');
select ok((select bool_and(input_modalities @> '["text","image"]'::jsonb)
    from atum_private.matrix_model_catalog where active),
  'every active model truthfully supports the text and image path');
select ok((select bool_and(not efforts ? 'max' and not efforts ? 'xhigh'
      and not efforts ? 'minimal' and not efforts ? 'none') from atum_private.matrix_model_catalog),
  'unverified effort levels are absent from every offer');
select ok((select bool_and(max_turn_micro_protons<=43514496000) from atum_private.matrix_model_catalog where active),
  'every full product budget fits the reviewed live dispatch ceiling');
select is(pg_temp.err($sql$update atum_private.matrix_model_catalog
    set input_usd_per_mtok='0.21' where alias=current_setting('m.default')$sql$),
  '22023:model_policy_is_immutable','reviewed catalog identity and price cannot drift in place');
select is(pg_temp.err($sql$update atum_private.matrix_model_policy
    set policy_digest=repeat('f',64) where singleton$sql$),
  '22023:model_policy_is_immutable','the compatibility digest cannot drift in place');

create temporary table initial on commit drop as
  select atum.matrix_model_choice_read(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid) r;
select is((select r->>'profile' from initial),'atum.model-choice/1.1','read returns the H-M provider profile');
select ok((select r->>'source'='default' and (r->>'revision')::integer=0 from initial),
  'an unsaved agent has revision-zero server default');
select is((select r->'choice' from initial),
  jsonb_build_object('v',2,'source','atum','model',current_setting('m.default'),
    'effort',current_setting('m.default_effort')),
  'the logical default is the installed policy default at its default effort');
select ok((select r->'grant'->>'state'='active' and r->'grant'->>'alias'='default'
      and (r->'grant'->>'maxTurnMicroProtons')::bigint=600 from initial),
  'compatibility grants use Default and expose the actual smaller admission ceiling');
select is((select r->>'policyDigest' from initial),current_setting('m.digest'),
  'owner and grant receive the stable map digest');
select is((select jsonb_array_length(r->'models') from initial),current_setting('m.count')::integer,
  'the offer returns all curated rows');
select is((select count(*)::integer from initial,jsonb_array_elements(r->'models') m where m->'eligibility'->>'state'='ready'),current_setting('m.count')::integer,
  'every opted-in synthetic alias is truthfully ready');
select ok((select bool_and((m->>'supportsTools')::boolean and m->'inputModalities' @> '["text","image"]'::jsonb)
    from initial,jsonb_array_elements(r->'models') m),
  'the owner offer carries verified tool and text/image compatibility');
select ok((select r::text !~* '"(secret|accessToken|refresh_token|api_key|authorization|password|baseUrl|endpoint|url)"' from initial),
  'the provider response exposes no credential or endpoint field');

select set_config('m.request','22600000-0000-4000-8000-000000000001',true);
create temporary table saved on commit drop as select pg_temp.choice(
  current_setting('m.request')::uuid,0,current_setting('m.digest'),current_setting('m.second'),'high') r;
select ok((select r->>'source'='saved' and (r->>'revision')::integer=1 from saved),
  'the first accepted per-agent choice advances to saved revision one');
select is((select r->'choice' from saved),
  jsonb_build_object('v',2,'source','atum','model',current_setting('m.second'),'effort','high'),
  'the exact selected model and effort persist');
select ok((select r->'grant'->>'alias'=current_setting('m.second') and r->'grant'->>'effort'='high'
      and (r->'grant'->>'contextBudget')::integer=current_setting('m.second_context')::integer
      and (r->'grant'->>'outputBudget')::integer=current_setting('m.second_output')::integer from saved),
  'grant resolution carries the selected alias, effort and budgets');
select is(pg_temp.choice(current_setting('m.request')::uuid,0,current_setting('m.digest'),current_setting('m.second'),'high'),
  (select r from saved),'an exact accepted request replays its snapshot');
select is(pg_temp.choice(current_setting('m.request')::uuid,1,current_setting('m.digest'),current_setting('m.default'),current_setting('m.default_effort'))
    ->'_modelChoiceError'->>'reason','request_conflict','one request ID cannot name different choice bytes');
select is(pg_temp.choice('22600000-0000-4000-8000-000000000002',0,current_setting('m.digest'),current_setting('m.default'),current_setting('m.default_effort'))
    ->'_modelChoiceError'->>'reason','revision_conflict','a stale expected revision is fenced');
select is((pg_temp.choice('22600000-0000-4000-8000-000000000003',0,current_setting('m.digest'),current_setting('m.default'),current_setting('m.default_effort'))
    ->'_modelChoiceError'->>'revision')::integer,1,'revision conflict includes the current revision');
select is(pg_temp.choice('22600000-0000-4000-8000-000000000004',1,repeat('f',64),current_setting('m.default'),current_setting('m.default_effort'))
    ->'_modelChoiceError'->>'reason','policy_changed','a stale map digest requires a fresh offer');
select is(pg_temp.choice('22600000-0000-4000-8000-000000000005',1,current_setting('m.digest'),'unknown','medium')
    ->'_modelChoiceError'->>'reason','model_unavailable','unknown aliases never silently become Default');
-- The installed offer may only publish models that carry every supported
-- effort, so the write path's effort-set enforcement needs a narrower model.
-- Synthesize one above the current maximum sort_order, so it cannot collide in
-- either line-up: the catalog guard blocks UPDATE/DELETE, not INSERT, and the
-- row rolls back with the test, so it never lands or leaks into another file.
insert into atum_private.matrix_model_catalog(
  alias,display_name,provider_model,provider_canonical,provider_context_tokens,provider_max_output_tokens,
  context_tokens,max_output_tokens,efforts,default_effort,input_modalities,input_usd_per_mtok,output_usd_per_mtok,
  max_turn_micro_protons,sort_order
) values (
  'synthetic-effort','Synthetic Effort Probe','openai/synthetic-effort-probe',
  'openai/synthetic-effort-probe-20260101',1000000,128000,100000,16384,'["low","high"]','high',
  '["text"]','1.00','1.00',1000000000,
  (select max(sort_order)+1 from atum_private.matrix_model_catalog));
select is(pg_temp.choice('22600000-0000-4000-8000-000000000006',1,current_setting('m.digest'),'synthetic-effort','medium')
    ->'_modelChoiceError'->>'reason','effort_unavailable','the offer effort set is enforced at write time');
select matches(pg_temp.err(format($q$select atum.matrix_model_choice_write(%L,%L,
  '{"profile":"atum.model-choice/1.1","requestId":"22600000-0000-4000-8000-000000000007","expectedRevision":1,
    "policyDigest":"%s","choice":{"v":2,"source":"atum","model":"%s","effort":"high","accessToken":"synthetic"}}'::jsonb)$q$,
  current_setting('f.owner'),current_setting('f.agent'),current_setting('m.digest'),current_setting('m.second'))),
  'P0001:matrix_invalid','secret-shaped choice fields are rejected before storage');
select matches(pg_temp.err(format($q$select atum.matrix_model_choice_write(%L,%L,
  '{"profile":"atum.model-choice/1.1","requestId":"22600000-0000-4000-8000-000000000008","expectedRevision":1,
    "policyDigest":"%s","choice":{"v":2,"source":"atum","model":"%s","effort":"max"}}'::jsonb)$q$,
  current_setting('f.owner'),current_setting('f.agent'),current_setting('m.digest'),current_setting('m.second'))),
  'P0001:matrix_invalid','Max remains unavailable instead of silently collapsing');
select matches(pg_temp.err(format($q$select atum.matrix_model_choice_write(%L,%L,
  '{"profile":"atum.model-choice/1.1","requestId":"22600000-0000-4000-8000-000000000009","expectedRevision":1,
    "policyDigest":"%s","choice":{"v":2,"source":"connection","model":"%s","effort":"high"}}'::jsonb)$q$,
  current_setting('f.owner'),current_setting('f.agent'),current_setting('m.digest'),current_setting('m.second'))),
  'P0001:matrix_invalid','cloud subscription and connection sources are outside this provider');
select is(pg_temp.err(format('select atum.matrix_model_choice_read(%L,%L)',gen_random_uuid(),current_setting('f.agent'))),
  'P0001:matrix_denied','another owner cannot read the saved choice');
select is((select count(*)::integer from atum_private.matrix_model_choice_requests),1,
  'only accepted writes consume replay IDs');
select is(pg_temp.err('select atum_private.matrix_model_rollback_guard()'),
  'P0001:0226 rollback refused: accepted model choice state exists',
  'rollback refuses to discard an accepted choice or its replay proof');

select ok((select model_alias='default' and model_choice=current_setting('m.default') and model_effort=current_setting('m.default_effort')
    and model_max_turn_micro_protons=600 from atum_private.cloud_model_grants
    where invocation=current_setting('f.invocation')::uuid),
  'the pre-existing Default dispatch is backfilled without expanding its spend');
select ok((select aliases='["default"]'::jsonb and model_policy_digest=current_setting('m.digest')
    from atum_private.cloud_model_grants where invocation=current_setting('f.invocation')::uuid),
  'legacy grant bytes are reduced to one bounded Default alias');

-- Close the fixture turn, then dispatch a real selected non-default turn.
select atum.cloud_controller_operation('16100000-0000-4000-8000-000000000001',repeat('c',64),'invocations',
  current_setting('f.executor')::uuid,jsonb_build_object('operation','complete','executorId',current_setting('f.executor'),
    'roomId','!files:test','eventId','$files','requestHash',repeat('a',64),'senderDevice','OWNER','protocol',3,
    'admission','automatic','leaseToken',(select r->>'leaseToken' from fl),'invocationId',current_setting('f.invocation'),
    'outcome','answered','usage',jsonb_build_object('computeSeconds',0)));
select is((select state from atum.matrix_invocations where fence=current_setting('f.invocation')::uuid),'completed',
  'the predecessor completion path remains intact');

create temporary table mc on commit drop as select atum.cloud_controller_operation(
  '16100000-0000-4000-8000-000000000001',repeat('c',64),'invocations',current_setting('f.executor')::uuid,
  jsonb_build_object('operation','claim','executorId',current_setting('f.executor'),'roomId','!model:test','eventId','$model',
    'requestHash',repeat('b',64),'senderDevice','OWNER','protocol',3,'admission','automatic',
    'leaseToken',(select r->>'leaseToken' from fl))) r;
select is((select r->>'state' from mc),'claimed','selected-model claim preserves the invocation ledger');
create temporary table md on commit drop as select atum.cloud_controller_operation(
  '16100000-0000-4000-8000-000000000001',repeat('c',64),'invocations',current_setting('f.executor')::uuid,
  jsonb_build_object('operation','dispatch','executorId',current_setting('f.executor'),'roomId','!model:test','eventId','$model',
    'requestHash',repeat('b',64),'senderDevice','OWNER','protocol',3,'admission','automatic',
    'leaseToken',(select r->>'leaseToken' from fl),'invocationId',(select r->>'invocationId' from mc))) r;
select ok((select r->'grants'->'model'->>'alias'=current_setting('m.second') and r->'grants'->'model'->>'effort'='high' from md),
  'dispatch emits the saved singleton alias and effort');
select ok((select r->'grants'->'model'->>'policyDigest'=current_setting('m.digest')
    and (r->'grants'->'model'->>'contextBudget')::integer=current_setting('m.second_context')::integer
    and (r->'grants'->'model'->>'outputBudget')::integer=current_setting('m.second_output')::integer from md),
  'dispatch pins policy and context/output budgets');
select ok((select aliases=jsonb_build_array(current_setting('m.second')) and model_alias=current_setting('m.second') and model_choice=current_setting('m.second')
    and model_effort='high' from atum_private.cloud_model_grants
    where invocation=(select (r->>'invocationId')::uuid from mc)),
  'the durable grant row is one selected model, never the whole allowed set');
create temporary table checked on commit drop as select atum.cloud_model_grant_check(
  encode(extensions.digest((select r->'grants'->'model'->>'token' from md),'sha256'),'hex'),
  '16100000-0000-4000-8000-000000000001',repeat('c',64)) r;
select ok((select r->>'state'='active' and r->>'alias'=current_setting('m.second') and r->>'effort'='high' from checked),
  'the gateway live check returns the pinned selected grant');
select ok((select (r->>'contextBudget')::integer=current_setting('m.second_context')::integer
    and (r->>'outputBudget')::integer=current_setting('m.second_output')::integer
    and (r->>'maxTurnMicroProtons')::bigint=600 from checked),
  'gateway bounds cannot exceed the admission ceiling');

create temporary table saved_two on commit drop as select pg_temp.choice(
  '22600000-0000-4000-8000-00000000000a',1,current_setting('m.digest'),current_setting('m.default'),current_setting('m.default_effort')) r;
select is((select (r->>'revision')::integer from saved_two),2,'a later turn-boundary choice advances independently');
select is((select r->'choice'->>'model' from saved_two),current_setting('m.default'),'the later saved choice is visible immediately');
select is((select r->>'alias' from checked),current_setting('m.second'),'an already minted grant remains on its original model');
update atum_private.matrix_model_catalog set active=false where alias=current_setting('m.second');
select is((select count(*)::integer from jsonb_array_elements(
    atum.matrix_model_choice_read(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid)->'models') model
    where model->>'alias'=current_setting('m.second')),0,
  'inactive models are omitted while active alternatives remain visible');
select is(atum.cloud_model_grant_check(
  encode(extensions.digest((select r->'grants'->'model'->>'token' from md),'sha256'),'hex'),
  '16100000-0000-4000-8000-000000000001',repeat('c',64))->>'state','revoked',
  'catalog removal revokes the next provider call instead of substituting');
update atum_private.matrix_model_catalog set active=true where alias=current_setting('m.second');

select atum.cloud_controller_operation('16100000-0000-4000-8000-000000000001',repeat('c',64),'invocations',
  current_setting('f.executor')::uuid,jsonb_build_object('operation','complete','executorId',current_setting('f.executor'),
    'roomId','!model:test','eventId','$model','requestHash',repeat('b',64),'senderDevice','OWNER','protocol',3,
    'admission','automatic','leaseToken',(select r->>'leaseToken' from fl),'invocationId',(select r->>'invocationId' from mc),
    'outcome','answered','usage',jsonb_build_object('computeSeconds',0)));

create temporary table oc on commit drop as select atum.cloud_controller_occurrence(
  '16100000-0000-4000-8000-000000000001',repeat('c',64),current_setting('f.executor')::uuid,
  jsonb_build_object('operation','claim','executorId',current_setting('f.executor'),'protocol',3,
    'leaseToken',(select r->>'leaseToken' from fl),'scheduleId','hm-daily',
    'occurrenceAt',floor(extract(epoch from clock_timestamp())*1000)::bigint,'definitionDigest',repeat('d',64),
    'catchupWindowMs',120000,'roomId','!model:test')) r;
select is((select r->>'state' from oc),'claimed','scheduled occurrence claim keeps predecessor behavior');
create temporary table od on commit drop as select atum.cloud_controller_occurrence(
  '16100000-0000-4000-8000-000000000001',repeat('c',64),current_setting('f.executor')::uuid,
  jsonb_build_object('operation','dispatch','executorId',current_setting('f.executor'),'protocol',3,
    'leaseToken',(select r->>'leaseToken' from fl),'occurrenceId',(select r->>'occurrenceId' from oc))) r;
select ok((select r->'grants'->'model'->>'alias'=current_setting('m.default') and r->'grants'->'model'->>'effort'=current_setting('m.default_effort') from od),
  'scheduled dispatch uses the same current per-agent choice');
select ok((select aliases=jsonb_build_array(current_setting('m.default')) and model_context_tokens=current_setting('m.default_context')::integer
    from atum_private.cloud_model_grants where invocation=(select (r->>'occurrenceId')::uuid from oc)),
  'scheduled grant persists the same singleton model and context bound');

delete from atum_private.matrix_model_choice_requests;
delete from atum_private.matrix_model_choices;
select is(pg_temp.err('select atum_private.matrix_model_rollback_guard()'),
  'P0001:0226 rollback refused: dispatch aliases are not Default',
  'rollback refuses while the dispatch policy can mint a non-default alias');
update atum_private.cloud_dispatch_policy set aliases='["default"]'::jsonb where singleton;
select is(pg_temp.err('select atum_private.matrix_model_rollback_guard()'),
  'P0001:0226 rollback refused: non-default model grant is active',
  'rollback refuses while a selected-model grant remains live');
update atum_private.cloud_model_grants set stopped_at=clock_timestamp()
  where model_alias<>'default' and stopped_at is null;
select lives_ok('select atum_private.matrix_model_rollback_guard()',
  'rollback is permitted only after accepted state is absent and selected grants drain');

select * from finish();
rollback;
