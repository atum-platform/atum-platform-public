begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(18);
\ir ../../scripts/cloud-file-test-fixture.sql

create function pg_temp.err(p_sql text) returns text language plpgsql as $$
declare v_state text; v_msg text;
begin
  execute p_sql; return 'no error';
exception when others then
  get stacked diagnostics v_state=returned_sqlstate,v_msg=message_text;
  return v_state||':'||v_msg;
end $$;

select is((select profile||':'||policy_version||':'||policy_digest||':'||default_alias
    from atum_private.matrix_model_policy where singleton),
  'atum.managed-model-policy/1:2026-10-31.1:08310d288546bac9e6ef43fcce0481a17ef3cd762791c71e7dfe6a1c3bcc615c:nguyet-thuc',
  'the line-up publishes one exact policy identity');
select is(
  (select jsonb_build_object(
      'profile',p.profile,
      'policyVersion',p.policy_version,
      'defaultModel',p.default_alias,
      'models',(select jsonb_agg(jsonb_build_object(
        'alias',c.alias,
        'displayName',c.display_name,
        'providerModel',c.provider_model,
        'providerCanonical',c.provider_canonical,
        'providerContextBudget',c.provider_context_tokens,
        'providerOutputLimit',c.provider_max_output_tokens,
        'contextBudget',c.context_tokens,
        'outputBudget',c.max_output_tokens,
        'efforts',c.efforts,
        'defaultEffort',c.default_effort,
        'inputUsdPerMtok',c.input_usd_per_mtok,
        'outputUsdPerMtok',c.output_usd_per_mtok,
        'maxTurnMicroProtons',c.max_turn_micro_protons,
        'supportsTools',true,
        'inputModalities',c.input_modalities
      ) order by c.sort_order) from atum_private.matrix_model_catalog c where c.active)
    ) from atum_private.matrix_model_policy p where p.singleton),
  $policy${
    "profile":"atum.managed-model-policy/1",
    "policyVersion":"2026-10-31.1",
    "defaultModel":"nguyet-thuc",
    "models":[
      {"alias":"nguyet-thuc","displayName":"Nguyệt Thực 1.3","providerModel":"openai/gpt-6-luna","providerCanonical":"openai/gpt-6-luna-20260922","providerContextBudget":1050000,"providerOutputLimit":128000,"contextBudget":140000,"outputBudget":65536,"efforts":["low","medium","high"],"defaultEffort":"medium","inputUsdPerMtok":"0.20","outputUsdPerMtok":"0.75","maxTurnMicroProtons":3749611500,"supportsTools":true,"inputModalities":["file","image","text"]},
      {"alias":"nhat-thuc","displayName":"Nhật Thực 1.1","providerModel":"openai/gpt-6.1-sol","providerCanonical":"openai/gpt-6.1-sol-20260929","providerContextBudget":1050000,"providerOutputLimit":128000,"contextBudget":120000,"outputBudget":65536,"efforts":["low","medium","high"],"defaultEffort":"medium","inputUsdPerMtok":"2.00","outputUsdPerMtok":"10.00","maxTurnMicroProtons":43514496000,"supportsTools":true,"inputModalities":["file","image","text"]}
    ]
  }$policy$::jsonb,
  'SQL authority exactly matches the reviewed policy-map fixture');
select is((select count(*)::integer from pg_constraint
    where conrelid='atum_private.matrix_model_policy'::regclass and contype='c'
      and pg_get_constraintdef(oid) like '%policy_version%2026-10-31.1%'),1,
  'the literal version constraint moved with the policy');
select ok((select bool_and(tgenabled='O') from pg_trigger
    where tgrelid in ('atum_private.matrix_model_policy'::regclass,'atum_private.matrix_model_catalog'::regclass)
      and tgname in ('matrix_model_policy_guard','matrix_model_catalog_guard')),
  'both immutable guards are enabled after revision');
select is((select jsonb_agg(alias order by sort_order) from atum_private.matrix_model_catalog where active),
  '["nguyet-thuc","nhat-thuc"]'::jsonb,'the active catalogue contains only the two reviewed aliases');
select ok((select display_name='Nguyệt Thực 1.3' and provider_model='openai/gpt-6-luna'
    and provider_canonical='openai/gpt-6-luna-20260922' and context_tokens=140000
    and max_output_tokens=65536 and input_usd_per_mtok='0.20' and output_usd_per_mtok='0.75'
    and max_turn_micro_protons=3749611500 and sort_order=1 and active
    from atum_private.matrix_model_catalog where alias='nguyet-thuc'),
  'Nguyệt Thực pins Luna and its reviewed 140K/64K product budget');
select ok((select display_name='Nhật Thực 1.1' and provider_model='openai/gpt-6.1-sol'
    and provider_canonical='openai/gpt-6.1-sol-20260929' and context_tokens=120000
    and max_output_tokens=65536 and input_usd_per_mtok='2.00' and output_usd_per_mtok='10.00'
    and max_turn_micro_protons=43514496000 and sort_order=2 and active
    from atum_private.matrix_model_catalog where alias='nhat-thuc'),
  'Nhật Thực pins GPT-6.1 Sol and its reviewed 64K bounded hold');
select ok((select bool_and(context_tokens+max_output_tokens<=provider_context_tokens
      and max_output_tokens<=provider_max_output_tokens and max_turn_micro_protons<=43514496000)
    from atum_private.matrix_model_catalog where active),
  'every active line-up row stays inside provider and dispatch bounds');
select is((select aliases from atum_private.cloud_dispatch_policy where singleton),
  '["default"]'::jsonb,'R1 does not widen cloud dispatch');
select is((select count(*) from atum_private.matrix_model_choices)
    +(select count(*) from atum_private.matrix_model_choice_requests),0::bigint,
  'the revision fabricates no owner choice or replay row');
select ok(has_function_privilege('service_role','atum.matrix_model_choice_read(uuid,uuid)','EXECUTE')
    and has_function_privilege('service_role','atum.matrix_model_choice_write(uuid,uuid,jsonb)','EXECUTE')
    and not has_function_privilege('authenticated','atum.matrix_model_choice_read(uuid,uuid)','EXECUTE'),
  'the existing private model-choice authority is unchanged');

create temporary table snapshot on commit drop as select
  atum.matrix_model_choice_read(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid) r;
select ok((select r->>'policyVersion'='2026-10-31.1'
      and r->>'policyDigest'='08310d288546bac9e6ef43fcce0481a17ef3cd762791c71e7dfe6a1c3bcc615c'
      and jsonb_array_length(r->'models')=2 from snapshot),
  'the owner snapshot carries the two-row reviewed policy');
select ok((select r->'choice'->>'model'='nguyet-thuc' and r->'grant'->>'alias'='default'
      and r->'grant'->>'model'='nguyet-thuc'
      and (r->'grant'->>'contextBudget')::integer=140000
      and (r->'grant'->>'outputBudget')::integer=65536 from snapshot),
  'an unsaved agent remains Default on Luna');
select ok((select
      (select model->'eligibility'->>'state' from jsonb_array_elements(r->'models') model
        where model->>'alias'='nguyet-thuc')='ready'
      and (select model->'eligibility'->>'reason' from jsonb_array_elements(r->'models') model
        where model->>'alias'='nhat-thuc')='model_not_allowed'
    from snapshot),
  'R1 presents Default Nguyệt Thực as ready and named Nhật Thực as unavailable');
select is(atum.matrix_model_choice_write(
    current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
    jsonb_build_object(
      'profile','atum.model-choice/1.1','requestId',gen_random_uuid(),
      'expectedRevision',0,'policyDigest','08310d288546bac9e6ef43fcce0481a17ef3cd762791c71e7dfe6a1c3bcc615c',
      'choice',jsonb_build_object('v',2,'source','atum','model','nhat-thuc','effort','medium'))
  ) -> '_modelChoiceError' ->> 'reason','model_unavailable',
  'R1 production dispatch refuses Nhật Thực instead of fabricating a grant');
select is(atum.matrix_model_choice_write(
    current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
    jsonb_build_object(
      'profile','atum.model-choice/1.1','requestId',gen_random_uuid(),
      'expectedRevision',0,'policyDigest','08310d288546bac9e6ef43fcce0481a17ef3cd762791c71e7dfe6a1c3bcc615c',
      'choice',jsonb_build_object('v',2,'source','atum','model','nguyet-thuc','effort','medium'))
  ) -> '_modelChoiceError' ->> 'reason','model_unavailable',
  'R1 refuses an explicit saved choice of the default model instead of widening dispatch');
select ok((select r::text !~* '"(secret|accessToken|refresh_token|api_key|authorization|password|baseUrl|endpoint|url)"'
    from snapshot),'the revised snapshot exposes no credential or endpoint field');
select is(pg_temp.err($sql$update atum_private.matrix_model_policy
    set policy_digest=repeat('f',64) where singleton$sql$),
  '22023:model_policy_is_immutable','the revised policy remains immutable');

select * from finish();
rollback;
