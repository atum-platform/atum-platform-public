-- LU-R1: publish the two-model Atum line-up without widening cloud dispatch.
-- Source-only until the owner authorizes the gateway deploy and this apply.
begin;

do $$
declare version_constraint text;
begin
  if not exists(select 1 from atum_private.matrix_model_policy
      where singleton and profile='atum.managed-model-policy/1'
        and policy_version='2026-10-13.1'
        and policy_digest='53c77b31c774170dddd8f94561651d786dced5b0d7b743d9fb92d3f68b6d4e03'
        and default_alias='nguyet-thuc' and active) then
    raise exception '0242: policy predecessor changed';
  end if;
  if to_regprocedure('atum_private.matrix_model_choice_snapshot(uuid,uuid)') is null
      or md5((select prosrc from pg_proc
        where oid=to_regprocedure('atum_private.matrix_model_choice_snapshot(uuid,uuid)')))
        <> 'a7696d2aac9dbfa85f72ad04d0167284' then
    raise exception '0242: snapshot predecessor changed';
  end if;
  if (select count(*) from atum_private.matrix_model_catalog)<>5
      or exists(select 1 from atum_private.matrix_model_catalog where not active) then
    raise exception '0242: catalogue predecessor changed';
  end if;
  if exists(select 1 from atum_private.cloud_model_grants
      where stopped_at is null and expires_at>clock_timestamp()) then
    raise exception '0242: live model grant exists';
  end if;
  if exists(select 1 from atum_private.matrix_model_choices)
      or exists(select 1 from atum_private.matrix_model_choice_requests) then
    raise exception '0242: accepted model choice exists';
  end if;
  -- A source-only fresh replay has no operational dispatch row yet. In that
  -- state the runtime remains policy-disabled; if a row exists, it must be the
  -- active Default-only fence before this catalogue revision can proceed.
  if exists(select 1 from atum_private.cloud_dispatch_policy)
      and not exists(select 1 from atum_private.cloud_dispatch_policy
        where singleton and active and aliases='["default"]'::jsonb) then
    raise exception '0242: dispatch predecessor changed';
  end if;

  select conname into version_constraint from pg_constraint
    where conrelid='atum_private.matrix_model_policy'::regclass and contype='c'
      and pg_get_constraintdef(oid) like '%policy_version%2026-10-13.1%';
  if version_constraint is null then
    raise exception '0242: policy version constraint changed';
  end if;
  execute format('alter table atum_private.matrix_model_policy drop constraint %I',version_constraint);
end $$;

alter table atum_private.matrix_model_policy disable trigger matrix_model_policy_guard;
update atum_private.matrix_model_policy
  set policy_version='2026-10-17.1',
      policy_digest='489e82bcce6008fd0cae824623b3e323bf7a8820a18e34bf8bab815f7999d7a0',
      verified_on=date '2026-10-18'
  where singleton;
alter table atum_private.matrix_model_policy
  add constraint matrix_model_policy_policy_version_check check(policy_version='2026-10-17.1');
alter table atum_private.matrix_model_policy enable trigger matrix_model_policy_guard;

alter table atum_private.matrix_model_catalog disable trigger matrix_model_catalog_guard;
update atum_private.matrix_model_catalog
  set display_name='Nguyệt Thực 1.3'
  where alias='nguyet-thuc';
delete from atum_private.matrix_model_catalog where alias in ('gemini','glm','muse','sonnet');
insert into atum_private.matrix_model_catalog(
  alias,display_name,provider_model,provider_canonical,provider_context_tokens,provider_max_output_tokens,
  context_tokens,max_output_tokens,efforts,default_effort,input_modalities,input_usd_per_mtok,output_usd_per_mtok,
  max_turn_micro_protons,sort_order
) values (
  'nhat-thuc','Nhật Thực 1.1','openai/gpt-6.1-sol','openai/gpt-6.1-sol-20260929',1050000,128000,
  120000,16384,'["low","medium","high"]','medium','["file","image","text"]','2.00','10.00',19626624000,2
);
alter table atum_private.matrix_model_catalog enable trigger matrix_model_catalog_guard;

-- A fresh/default agent is dispatched under the neutral `default` alias even
-- though its displayed choice is the policy's default model. Offer projection
-- must evaluate that one row through `default`; named writes continue to call
-- matrix_model_eligibility with their own alias and remain unavailable in R1.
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
  cross join lateral (select atum_private.matrix_model_eligibility(
    p_owner,p_agent,c.alias,case when c.alias=mp.default_alias then 'default' else c.alias end) reason) e;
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
  if (select count(*) from atum_private.matrix_model_catalog)<>2
    or not exists(select 1 from atum_private.matrix_model_catalog
      where alias='nguyet-thuc' and display_name='Nguyệt Thực 1.3'
        and provider_model='openai/gpt-6-luna' and context_tokens=1000000
        and max_output_tokens=16384 and max_turn_micro_protons=10317213000 and sort_order=1)
    or not exists(select 1 from atum_private.matrix_model_catalog
      where alias='nhat-thuc' and display_name='Nhật Thực 1.1'
        and provider_model='openai/gpt-6.1-sol' and context_tokens=120000
        and max_output_tokens=16384 and max_turn_micro_protons=19626624000 and sort_order=2)
    or (exists(select 1 from atum_private.cloud_dispatch_policy)
      and not exists(select 1 from atum_private.cloud_dispatch_policy
        where singleton and aliases='["default"]'::jsonb))
  then raise exception '0242: managed-model result invalid'; end if;
end $$;

commit;
