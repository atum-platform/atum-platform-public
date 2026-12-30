-- Unapplied 0431: inactive shelf only. Live 0366 rows, policy digest, dispatch, company funding and grants are untouched.
begin;
set local lock_timeout='10s';
do $guard$ begin
  if not exists(select 1 from atum_private.matrix_model_policy where singleton and active
    and policy_version='2026-10-31.1' and policy_digest='08310d288546bac9e6ef43fcce0481a17ef3cd762791c71e7dfe6a1c3bcc615c'
    and protons_per_usd=40500 and hold_safety_bps=12000)
    or (select count(*) from atum_private.matrix_model_catalog)<>2
    or not exists(select 1 from atum_private.matrix_model_catalog where alias='nguyet-thuc'
      and provider_model='openai/gpt-6-luna' and context_tokens=140000 and max_output_tokens=65536
      and input_usd_per_mtok='0.20' and output_usd_per_mtok='0.75' and max_turn_micro_protons=3749611500 and active)
    or not exists(select 1 from atum_private.matrix_model_catalog where alias='nhat-thuc'
      and provider_model='openai/gpt-6.1-sol' and context_tokens=120000 and max_output_tokens=65536
      and input_usd_per_mtok='2.00' and output_usd_per_mtok='10.00' and max_turn_micro_protons=43514496000 and active)
    or exists(select 1 from atum_private.company_funding_policy
      where model_policy_digest<>'08310d288546bac9e6ef43fcce0481a17ef3cd762791c71e7dfe6a1c3bcc615c')
    -- Fresh CI/first-install replay has no dispatch row. Preserve that absence;
    -- validate every configured row without inventing production configuration.
    or exists(select 1 from atum_private.cloud_dispatch_policy where not (singleton and active
      and aliases='["default","nguyet-thuc","nhat-thuc"]'::jsonb and model_ceiling_micro_protons=43514496000))
  then raise exception '0431: model policy predecessor changed'; end if;
end $guard$;

-- Exact deployed body compared with prod-read/or-r3-elig.out (0242).
-- Keep the signature, ownership and ACLs; change only catalog visibility.
do $snapshot$
declare definition text;
begin
  if md5((select prosrc from pg_proc where oid=to_regprocedure('atum_private.matrix_model_choice_snapshot(uuid,uuid)'))) is distinct from '53d32d94918cb880b279858f287617ff' then
    raise exception '0431 snapshot predecessor changed';
  end if;
  select pg_get_functiondef(to_regprocedure('atum_private.matrix_model_choice_snapshot(uuid,uuid)')) into definition;
  execute replace(definition, $old$ then 'default' else c.alias end) reason) e;$old$, $new$ then 'default' else c.alias end) reason) e
  where c.active;$new$);
  if md5((select prosrc from pg_proc where oid=to_regprocedure('atum_private.matrix_model_choice_snapshot(uuid,uuid)'))) is distinct from 'aede5e5557ab6dc46b20f2c2c3a44745' then
    raise exception '0431 snapshot replacement invalid';
  end if;
end $snapshot$;

insert into atum_private.matrix_model_catalog(alias,display_name,provider_model,provider_canonical,provider_context_tokens,provider_max_output_tokens,context_tokens,max_output_tokens,efforts,default_effort,input_modalities,input_usd_per_mtok,output_usd_per_mtok,max_turn_micro_protons,sort_order,active) values
('gemini','Google: Gemini 3.8 Flash','google/gemini-3.8-flash','google/gemini-3.8-flash-20260902',1048576,65536,450000,16384,'["low", "medium", "high"]','medium','["text"]','0.825','4.125',21327340500,3,false),
('glm','Z.ai: GLM 5.3 Flash','z-ai/glm-5.3-flash','z-ai/glm-5.3-flash-20260826',1048576,131072,1000000,16384,'["low", "high"]','high','["text"]','0.0335','0.083',1694196000,4,false),
('sonnet','Anthropic: Claude Sonnet 5.5','anthropic/claude-sonnet-5.5','anthropic/claude-sonnet-5.5-20260928',1000000,128000,128000,16384,'["low", "medium", "high"]','high','["text"]','2','10',32845824000,5,false),
('opus','Anthropic: Claude Opus 5.5','anthropic/claude-opus-5.5','anthropic/claude-opus-5.5-20260921',1000000,128000,128000,16384,'["low", "medium", "high"]','high','["text"]','4','20',65691648000,6,false),
('gemini-pro','Google: Gemini 3.1 Pro Preview','google/gemini-3.1-pro-preview','google/gemini-3.1-pro-preview-20260219',1048576,65536,128000,16384,'["low", "medium", "high"]','medium','["text"]','2','12',21996765000,7,false),
('grok','SpaceXAI: Grok 4.7','x-ai/grok-4.7','x-ai/grok-4.7-20260916',500000,450000,128000,16384,'["low", "medium", "high"]','high','["text"]','2','6',17219182500,8,false),
('deepseek','DeepSeek: DeepSeek V4.1 Flash 1017','deepseek/deepseek-v4.1-flash-1017','deepseek/deepseek-v4.1-flash-20261017',1048576,943718,128000,16384,'["low", "high"]','high','["text"]','0.006','0.5',435456000,9,false),
('kimi','MoonshotAI: Kimi K3.1 Pro','moonshotai/kimi-k3.1-pro','moonshotai/kimi-k3.1-pro-20261023',1048576,943718,128000,16384,'["low", "high"]','high','["text"]','2','10',20404224000,10,false),
('qwen','Qwen: Qwen3.8 2.4T A95B','qwen/qwen3.8-2.4t-a95b','qwen/qwen3.8-2.4t-a95b-20260812',1048576,131072,128000,16384,'["low", "medium"]','medium','["text"]','2','6',17219182500,11,false),
('glm-plus','Z.ai: GLM 5.3 FlashX','z-ai/glm-5.3-flashx','z-ai/glm-5.3-flashx-20260918',1048576,131072,128000,16384,'["low", "high"]','high','["text"]','0.37','1.25',3297024000,12,false);

-- Activation requires S2 + S3 and a separate reviewed migration. Never enable under the old controller.
commit;
