-- Restore the pre-line-up catalogue only while no accepted choice depends on it.
begin;

do $$
declare version_constraint text;
begin
  if not exists(select 1 from atum_private.matrix_model_policy
      where singleton and policy_version='2026-10-17.1'
        and policy_digest='489e82bcce6008fd0cae824623b3e323bf7a8820a18e34bf8bab815f7999d7a0'
        and profile='atum.managed-model-policy/1' and default_alias='nguyet-thuc'
        and verified_on=date '2026-10-18' and protons_per_usd=40500
        and hold_safety_bps=12000 and active)
    or exists(select 1 from atum_private.matrix_model_choices)
    or exists(select 1 from atum_private.matrix_model_choice_requests)
    or exists(select 1 from atum_private.cloud_model_grants
      where stopped_at is null and expires_at>clock_timestamp() and model_alias<>'default')
  then raise exception '0242 rollback refused: accepted model state exists'; end if;

  select conname into version_constraint from pg_constraint
    where conrelid='atum_private.matrix_model_policy'::regclass and contype='c'
      and pg_get_constraintdef(oid) like '%policy_version%2026-10-17.1%';
  if version_constraint is null then
    raise exception '0242 rollback refused: policy version constraint changed';
  end if;
  execute format('alter table atum_private.matrix_model_policy drop constraint %I',version_constraint);
end $$;

alter table atum_private.matrix_model_policy disable trigger matrix_model_policy_guard;
update atum_private.matrix_model_policy
  set policy_version='2026-10-13.1',
      policy_digest='53c77b31c774170dddd8f94561651d786dced5b0d7b743d9fb92d3f68b6d4e03',
      verified_on=date '2026-10-13'
  where singleton;
alter table atum_private.matrix_model_policy
  add constraint matrix_model_policy_policy_version_check check(policy_version='2026-10-13.1');
alter table atum_private.matrix_model_policy enable trigger matrix_model_policy_guard;

alter table atum_private.matrix_model_catalog disable trigger matrix_model_catalog_guard;
delete from atum_private.matrix_model_catalog where alias='nhat-thuc';
update atum_private.matrix_model_catalog
  set display_name='OpenAI GPT-6 Luna'
  where alias='nguyet-thuc';
insert into atum_private.matrix_model_catalog(
  alias,display_name,provider_model,provider_canonical,provider_context_tokens,provider_max_output_tokens,
  context_tokens,max_output_tokens,efforts,default_effort,input_modalities,input_usd_per_mtok,output_usd_per_mtok,
  max_turn_micro_protons,sort_order
) values
  ('gemini','Google Gemini 3.8 Flash','google/gemini-3.8-flash','google/gemini-3.8-flash-20260902',1048576,65536,
    450000,16384,'["low","medium","high"]','medium','["text","image","video","file","audio"]','0.75','3.75',19388484000,2),
  ('glm','Z.ai GLM 5.3 Flash','z-ai/glm-5.3-flash','z-ai/glm-5.3-flash-20260826',1048576,943718,
    1000000,16384,'["low","high"]','high','["text","image","video"]','0.0261','0.90',1985107500,3),
  ('muse','Meta Muse Spark 1.3','meta/muse-spark-1.3','meta/muse-spark-1.3-20260902',1048576,943718,
    256000,16384,'["low","medium","high"]','medium','["text","image","video","file"]','1.25','4.25',18936139500,4),
  ('sonnet','Anthropic Claude Sonnet 5.5','anthropic/claude-sonnet-5.5','anthropic/claude-sonnet-5.5-20260928',1000000,128000,
    120000,16384,'["low","medium","high"]','high','["text","image","file"]','2.00','10.00',19626624000,5);
alter table atum_private.matrix_model_catalog enable trigger matrix_model_catalog_guard;

create or replace function atum_private.matrix_model_choice_snapshot(p_owner uuid,p_agent uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare mp atum_private.matrix_model_policy; saved atum_private.matrix_model_choices;
  selected atum_private.matrix_model_catalog; resolved_effort text; grant_alias text; denial text; models jsonb;
begin
  perform atum_private.matrix_model_owned_agent(p_owner,p_agent);
  select * into mp from atum_private.matrix_model_policy where singleton for share;
  if not found then raise exception 'unavailable'; end if;
  select * into saved from atum_private.matrix_model_choices where owner=p_owner and agent=p_agent for share;
  select * into selected from atum_private.matrix_model_catalog
    where alias=coalesce(saved.model,mp.default_alias) for share;
  if not found then raise exception 'unavailable'; end if;
  resolved_effort:=coalesce(saved.effort,selected.default_effort);
  grant_alias:=case when saved.owner is null then 'default' else selected.alias end;
  denial:=atum_private.matrix_model_eligibility(p_owner,p_agent,selected.alias,grant_alias);
  select jsonb_agg(jsonb_build_object(
      'alias',c.alias,'displayName',c.display_name,'providerModel',c.provider_model,
      'contextBudget',c.context_tokens,'outputBudget',c.max_output_tokens,
      'efforts',c.efforts,'defaultEffort',c.default_effort,'inputModalities',c.input_modalities,'supportsTools',true,
      'cost',jsonb_build_object('currency','USD','inputPerMtok',c.input_usd_per_mtok,
        'outputPerMtok',c.output_usd_per_mtok,'maxTurnMicroProtons',c.max_turn_micro_protons),
      'eligibility',case when e.reason is null then jsonb_build_object('state','ready')
        else jsonb_build_object('state','unavailable','reason',e.reason) end
    ) order by c.sort_order) into models
  from atum_private.matrix_model_catalog c
  cross join lateral (select atum_private.matrix_model_eligibility(p_owner,p_agent,c.alias,c.alias) reason) e
  ;
  if models is null or jsonb_array_length(models)=0 then raise exception 'unavailable'; end if;
  return jsonb_build_object(
    'profile','atum.model-choice/1.1','agentPrincipal',p_agent,
    'revision',coalesce(saved.revision,0),'source',case when saved.owner is null then 'default' else 'saved' end,
    'policyVersion',mp.policy_version,'policyDigest',mp.policy_digest,
    'choice',jsonb_build_object('v',2,'source','atum','model',selected.alias,'effort',resolved_effort),
    'models',models,'runtimes',jsonb_build_array(jsonb_build_object('runtime','cloud')),
    'grant',case when denial is null then jsonb_build_object(
      'profile','atum.model-grant/1','state','active','alias',grant_alias,'model',selected.alias,
      'effort',resolved_effort,'policyDigest',mp.policy_digest,'contextBudget',selected.context_tokens,
      'outputBudget',selected.max_output_tokens,'maxTurnMicroProtons',least(selected.max_turn_micro_protons,
        (select d.model_ceiling_micro_protons from atum_private.cloud_dispatch_policy d where d.singleton and d.active)))
    else jsonb_build_object('profile','atum.model-grant/1','state','unavailable','reason',denial,'policyDigest',mp.policy_digest) end
  );
end $$;

do $$ begin
  if not exists(select 1 from atum_private.matrix_model_policy
      where singleton and profile='atum.managed-model-policy/1'
        and policy_version='2026-10-13.1'
        and policy_digest='53c77b31c774170dddd8f94561651d786dced5b0d7b743d9fb92d3f68b6d4e03'
        and default_alias='nguyet-thuc' and verified_on=date '2026-10-13'
        and protons_per_usd=40500 and hold_safety_bps=12000 and active)
    or (select jsonb_agg(to_jsonb(c) order by c.sort_order)
          from atum_private.matrix_model_catalog c) is distinct from jsonb_build_array(
      jsonb_build_object(
        'alias','nguyet-thuc','display_name','OpenAI GPT-6 Luna',
        'provider_model','openai/gpt-6-luna','provider_canonical','openai/gpt-6-luna-20260922',
        'provider_context_tokens',1050000,'provider_max_output_tokens',128000,
        'context_tokens',1000000,'max_output_tokens',16384,
        'efforts','["low","medium","high"]'::jsonb,'default_effort','medium',
        'input_modalities','["file","image","text"]'::jsonb,
        'input_usd_per_mtok','0.20','output_usd_per_mtok','0.75',
        'max_turn_micro_protons',10317213000::bigint,'sort_order',1,'active',true),
      jsonb_build_object(
        'alias','gemini','display_name','Google Gemini 3.8 Flash',
        'provider_model','google/gemini-3.8-flash','provider_canonical','google/gemini-3.8-flash-20260902',
        'provider_context_tokens',1048576,'provider_max_output_tokens',65536,
        'context_tokens',450000,'max_output_tokens',16384,
        'efforts','["low","medium","high"]'::jsonb,'default_effort','medium',
        'input_modalities','["text","image","video","file","audio"]'::jsonb,
        'input_usd_per_mtok','0.75','output_usd_per_mtok','3.75',
        'max_turn_micro_protons',19388484000::bigint,'sort_order',2,'active',true),
      jsonb_build_object(
        'alias','glm','display_name','Z.ai GLM 5.3 Flash',
        'provider_model','z-ai/glm-5.3-flash','provider_canonical','z-ai/glm-5.3-flash-20260826',
        'provider_context_tokens',1048576,'provider_max_output_tokens',943718,
        'context_tokens',1000000,'max_output_tokens',16384,
        'efforts','["low","high"]'::jsonb,'default_effort','high',
        'input_modalities','["text","image","video"]'::jsonb,
        'input_usd_per_mtok','0.0261','output_usd_per_mtok','0.90',
        'max_turn_micro_protons',1985107500::bigint,'sort_order',3,'active',true),
      jsonb_build_object(
        'alias','muse','display_name','Meta Muse Spark 1.3',
        'provider_model','meta/muse-spark-1.3','provider_canonical','meta/muse-spark-1.3-20260902',
        'provider_context_tokens',1048576,'provider_max_output_tokens',943718,
        'context_tokens',256000,'max_output_tokens',16384,
        'efforts','["low","medium","high"]'::jsonb,'default_effort','medium',
        'input_modalities','["text","image","video","file"]'::jsonb,
        'input_usd_per_mtok','1.25','output_usd_per_mtok','4.25',
        'max_turn_micro_protons',18936139500::bigint,'sort_order',4,'active',true),
      jsonb_build_object(
        'alias','sonnet','display_name','Anthropic Claude Sonnet 5.5',
        'provider_model','anthropic/claude-sonnet-5.5','provider_canonical','anthropic/claude-sonnet-5.5-20260928',
        'provider_context_tokens',1000000,'provider_max_output_tokens',128000,
        'context_tokens',120000,'max_output_tokens',16384,
        'efforts','["low","medium","high"]'::jsonb,'default_effort','high',
        'input_modalities','["text","image","file"]'::jsonb,
        'input_usd_per_mtok','2.00','output_usd_per_mtok','10.00',
        'max_turn_micro_protons',19626624000::bigint,'sort_order',5,'active',true)
    )
  then raise exception '0242 rollback refused: catalogue restore invalid'; end if;
end $$;

commit;
