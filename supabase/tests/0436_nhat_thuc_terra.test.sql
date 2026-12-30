begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(17);

select is((select policy_version||':'||policy_digest from atum_private.matrix_model_policy where singleton),
  '2026-11-10.1:ac97cd7649cf0c30c8ed053043048c6c9c067c1ff1af5adb8be5afa7aba12087',
  'Terra has one exact successor policy identity');
select is((select count(*)::integer from atum_private.matrix_model_catalog),12,
  'the dormant OpenRouter shelf remains registered');
select is((select jsonb_agg(alias order by sort_order) from atum_private.matrix_model_catalog where active),
  '["nguyet-thuc","nhat-thuc"]'::jsonb,'only the two branded aliases remain active');
select ok((select display_name='Nhật Thực 1.2'
    and provider_model='openai/gpt-6.1-terra'
    and provider_canonical='openai/gpt-6.1-terra-20261026'
    and provider_context_tokens=1050000 and provider_max_output_tokens=128000
    and context_tokens=120000 and max_output_tokens=65536
    and efforts='["low","medium","high"]'::jsonb and default_effort='medium'
    and input_modalities='["file","image","text"]'::jsonb
    and input_usd_per_mtok='1.00' and output_usd_per_mtok='5.00'
    and max_turn_micro_protons=21757248000 and sort_order=2 and active
    from atum_private.matrix_model_catalog where alias='nhat-thuc'),
  'Nhật Thực 1.2 pins Terra while preserving capabilities and product caps');
select ok((select display_name='Nguyệt Thực 1.3' and provider_model='openai/gpt-6-luna'
    and context_tokens=140000 and max_output_tokens=65536
    and input_usd_per_mtok='0.20' and output_usd_per_mtok='0.75'
    and max_turn_micro_protons=3749611500 and active
    from atum_private.matrix_model_catalog where alias='nguyet-thuc'),
  'Nguyệt Thực remains unchanged');
select is((select max_turn_micro_protons from atum_private.matrix_model_catalog where alias='nhat-thuc'),
  21757248000::bigint,'the Terra full-turn hold is exactly half the Sol hold');
select ok((select bool_and(max_turn_micro_protons=
      ceil((context_tokens*input_usd_per_mtok::numeric+max_output_tokens*output_usd_per_mtok::numeric)
        * p.hold_safety_bps/10000)::bigint*p.protons_per_usd)
    from atum_private.matrix_model_catalog c cross join atum_private.matrix_model_policy p
    where c.active and p.singleton),
  'every active hold uses the policy conversion and safety formula');
select ok((select bool_and(context_tokens+max_output_tokens<=provider_context_tokens
      and max_output_tokens<=provider_max_output_tokens)
    from atum_private.matrix_model_catalog where active),
  'both active product budgets remain inside provider bounds');
select ok(not exists(select 1 from atum_private.cloud_dispatch_policy)
    or exists(select 1 from atum_private.cloud_dispatch_policy where singleton and active
      and aliases='["default","nguyet-thuc","nhat-thuc"]'::jsonb
      and model_ceiling_micro_protons=21757248000),
  'the operated dispatch ceiling follows the largest active Terra turn');
select ok(not exists(select 1 from atum_private.company_funding_policy
    where model_policy_digest<>'ac97cd7649cf0c30c8ed053043048c6c9c067c1ff1af5adb8be5afa7aba12087'),
  'company funding follows the Terra policy when configured');
select ok(not exists(select 1 from atum_private.cloud_model_grants
    where model_source='atum' and stopped_at is null
      and model_policy_digest<>'ac97cd7649cf0c30c8ed053043048c6c9c067c1ff1af5adb8be5afa7aba12087'),
  'no unstopped Atum grant carries the predecessor digest');
select is((select count(*)::integer from pg_constraint
    where conrelid='atum_private.matrix_model_policy'::regclass and contype='c'
      and pg_get_constraintdef(oid) like '%policy_version%2026-11-10.1%'),1,
  'the literal version constraint advances with the policy');
select ok((select bool_and(tgenabled='O') from pg_trigger
    where tgrelid in ('atum_private.matrix_model_policy'::regclass,'atum_private.matrix_model_catalog'::regclass)
      and tgname in ('matrix_model_policy_guard','matrix_model_catalog_guard')),
  'both immutable guards are re-enabled');
select ok(has_function_privilege('service_role','atum.matrix_model_choice_read(uuid,uuid)','EXECUTE'),
  'the Shell service role retains the model-choice read');

delete from atum_private.cloud_dispatch_policy;
\ir ../../scripts/cloud-file-test-fixture.sql
update atum_private.cloud_dispatch_policy set
  aliases='["default","nguyet-thuc","nhat-thuc"]'::jsonb,
  model_ceiling_micro_protons=21757248000;
set local role service_role;
select atum.matrix_model_choice_read(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid) as terra_snapshot \gset
reset role;
select is((:'terra_snapshot'::jsonb)->>'policyDigest',
  'ac97cd7649cf0c30c8ed053043048c6c9c067c1ff1af5adb8be5afa7aba12087',
  'the service-role snapshot carries the Terra policy digest');
select ok((select model->>'displayName'='Nhật Thực 1.2'
      and model->>'providerModel'='openai/gpt-6.1-terra'
      and model->'cost'->>'inputPerMtok'='1.00'
      and model->'cost'->>'outputPerMtok'='5.00'
      and (model->'cost'->>'maxTurnMicroProtons')::bigint=21757248000
    from jsonb_array_elements(:'terra_snapshot'::jsonb->'models') model
    where model->>'alias'='nhat-thuc'),
  'the service-role snapshot publishes Terra and its halved prices');
select is((:'terra_snapshot'::jsonb)->'grant'->>'model','nguyet-thuc',
  'the default grant remains Nguyệt Thực');

select * from finish();
rollback;
