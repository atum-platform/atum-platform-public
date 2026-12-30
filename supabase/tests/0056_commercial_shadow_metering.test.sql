begin;
create extension if not exists pgtap with schema extensions;
select plan(25);

select has_table('atum','commercial_shadow_runs','commercial shadow run evidence exists');
select has_function('atum','record_commercial_shadow_run',array['jsonb'],'server recorder exists');
select ok((select relrowsecurity from pg_class where oid='atum.commercial_shadow_runs'::regclass),
  'shadow evidence uses RLS');
select ok(not has_table_privilege('service_role','atum.commercial_shadow_runs','SELECT'),
  'service role cannot read shadow evidence directly');
select ok(not has_table_privilege('service_role','atum.commercial_shadow_runs','INSERT'),
  'service role cannot insert shadow evidence directly');
select ok(not has_table_privilege('authenticated','atum.commercial_shadow_runs','SELECT'),
  'authenticated clients cannot read shadow evidence');
select ok(has_function_privilege('service_role','atum.record_commercial_shadow_run(jsonb)','EXECUTE'),
  'service role may use the bounded recorder');
select ok(not has_function_privilege('authenticated','atum.record_commercial_shadow_run(jsonb)','EXECUTE'),
  'authenticated clients cannot record shadow evidence');

create temporary table commercial_shadow_fixture(payload jsonb not null);
insert into commercial_shadow_fixture(payload) values (jsonb_build_object(
  'idempotency_key','fixture-commercial-shadow-0001',
  'internal_subject_id','00000000-0000-4000-8000-000000000001',
  'owner_reservation_id',null,
  'run_mode','fixture',
  'gateway','litellm',
  'access_alias','binh-minh',
  'alias_version','binh-minh-2026-08-20.1',
  'provider','deepseek',
  'provider_model','deepseek-v4-flash',
  'provider_price_book_version','deepseek-v4-flash-2026-08-20-usd',
  'rates_100_picodollars_per_token',jsonb_build_object(
    'cache_hit_input',28,'cache_miss_input',1400,'output',2800
  ),
  'wholesale_cost_100_picodollars','285040',
  'canonical_usage',jsonb_build_object(
    'input_tokens',100,'output_tokens',50,'cache_read_tokens',180,'cache_write_tokens',0,
    'reasoning_tokens',25,'prompt_tokens',280,'total_tokens',330,'request_count',2
  ),
  'tool_call_count',1,
  'raw_provider_usage',jsonb_build_array(
    jsonb_build_object(
      'provider_request_id','fixture-1','provider_model','deepseek-v4-flash',
      'raw_usage',jsonb_build_object(
        'prompt_tokens',120,'prompt_cache_hit_tokens',80,'prompt_cache_miss_tokens',40,
        'completion_tokens',30,'completion_tokens_details',jsonb_build_object('reasoning_tokens',20),
        'total_tokens',150
      )
    ),
    jsonb_build_object(
      'provider_request_id','fixture-2','provider_model','deepseek-v4-flash',
      'raw_usage',jsonb_build_object(
        'prompt_tokens',160,'prompt_cache_hit_tokens',100,'prompt_cache_miss_tokens',60,
        'completion_tokens',20,'completion_tokens_details',jsonb_build_object('reasoning_tokens',5),
        'total_tokens',180
      )
    )
  ),
  'result_sha256',repeat('a',64),
  'hermes_source_commit',repeat('b',40),
  'provider_observed_at','2026-08-20T12:00:00Z',
  'evidence_digest_sha256',repeat('c',64)
));

select set_config('test.shadow_run_id',
  atum.record_commercial_shadow_run((select payload from commercial_shadow_fixture))::text,true);
select ok(current_setting('test.shadow_run_id')::uuid is not null,'valid evidence records once');
select is((select access_alias from atum.commercial_shadow_runs
  where id=current_setting('test.shadow_run_id')::uuid),'binh-minh','alias is server-recorded');
select is((select input_tokens from atum.commercial_shadow_runs
  where id=current_setting('test.shadow_run_id')::uuid),100::bigint,'cache-miss input is retained');
select is((select cache_read_tokens from atum.commercial_shadow_runs
  where id=current_setting('test.shadow_run_id')::uuid),180::bigint,'cache-hit input is retained');
select is((select wholesale_cost_100_picodollars from atum.commercial_shadow_runs
  where id=current_setting('test.shadow_run_id')::uuid),285040::bigint,'exact wholesale cost is retained');
select is(jsonb_array_length((select raw_provider_usage from atum.commercial_shadow_runs
  where id=current_setting('test.shadow_run_id')::uuid)),2,'each provider call is retained');
select ok(not ((select raw_provider_usage from atum.commercial_shadow_runs
  where id=current_setting('test.shadow_run_id')::uuid)::text ~* '"prompt"|response_text|api_key|authorization'),
  'retained evidence contains no prompt, response, or credential field names');
select is(atum.record_commercial_shadow_run((select payload from commercial_shadow_fixture)),
  current_setting('test.shadow_run_id')::uuid,'identical replay is idempotent');
select is((select count(*)::integer from atum.commercial_shadow_runs
  where idempotency_key='fixture-commercial-shadow-0001'),1,'idempotent replay creates one row');

select throws_ok(
  $$select atum.record_commercial_shadow_run(jsonb_set((select payload from commercial_shadow_fixture),'{tool_call_count}','2'))$$,
  '22023','commercial_shadow_idempotency_conflict','conflicting replay fails closed');
select throws_ok(
  $$select atum.record_commercial_shadow_run(jsonb_set((select payload from commercial_shadow_fixture),'{idempotency_key}','"fixture-commercial-shadow-extra"') || jsonb_build_object('unexpected','value'))$$,
  '22023','commercial_shadow_payload_invalid','unknown top-level fields are rejected');
select throws_ok(
  $$select atum.record_commercial_shadow_run(jsonb_set(jsonb_set((select payload from commercial_shadow_fixture),'{idempotency_key}','"fixture-commercial-shadow-raw-extra"'),'{raw_provider_usage,0,raw_usage,prompt}','"private"'))$$,
  '22023','commercial_shadow_attempt_invalid','raw provider evidence cannot retain arbitrary content');
select throws_ok(
  $$select atum.record_commercial_shadow_run(jsonb_set(jsonb_set((select payload from commercial_shadow_fixture),'{idempotency_key}','"fixture-commercial-shadow-aggregate"'),'{canonical_usage,input_tokens}','101'))$$,
  '22023','commercial_shadow_usage_invalid','canonical arithmetic mismatch is rejected');
select throws_ok(
  $$select atum.record_commercial_shadow_run(jsonb_set(jsonb_set((select payload from commercial_shadow_fixture),'{idempotency_key}','"fixture-commercial-shadow-cost"'),'{wholesale_cost_100_picodollars}','"285041"'))$$,
  '22023','commercial_shadow_cost_mismatch','incorrect wholesale cost is rejected');
select throws_ok(format('update atum.commercial_shadow_runs set tool_call_count=2 where id=%L::uuid',
  current_setting('test.shadow_run_id')),'22023',null,'shadow evidence is append-only');
select throws_ok(format('delete from atum.commercial_shadow_runs where id=%L::uuid',
  current_setting('test.shadow_run_id')),'22023',null,'shadow evidence cannot be deleted');
select ok(exists(select 1 from pg_indexes where schemaname='atum'
  and indexname='commercial_shadow_runs_subject_time_idx'),'subject/time evidence index exists');

select * from finish();
rollback;
