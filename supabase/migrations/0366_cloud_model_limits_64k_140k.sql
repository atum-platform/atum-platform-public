-- R-28: raise every active Atum cloud model to a 65,536-token output budget,
-- bound Nguyet Thuc (GPT-6 Luna) to a 140,000-token cloud context, and resize
-- the Proton hold that backs one full turn. Prices and provider pins do not
-- change. Existing grants remain immutable snapshots and are stopped so a
-- caller must obtain a grant under this successor policy.
begin;
set local lock_timeout='10s';

do $guard$
declare version_constraint text;
begin
  if not exists(select 1 from atum_private.matrix_model_policy
      where singleton and profile='atum.managed-model-policy/1'
        and policy_version='2026-10-17.1'
        and policy_digest='489e82bcce6008fd0cae824623b3e323bf7a8820a18e34bf8bab815f7999d7a0'
        and default_alias='nguyet-thuc' and verified_on=date '2026-10-18'
        and protons_per_usd=40500 and hold_safety_bps=12000 and active) then
    raise exception '0366 refused: model policy predecessor changed';
  end if;
  if (select count(*) from atum_private.matrix_model_catalog)<>2
      or not exists(select 1 from atum_private.matrix_model_catalog
        where alias='nguyet-thuc' and provider_model='openai/gpt-6-luna'
          and provider_canonical='openai/gpt-6-luna-20260922'
          and provider_context_tokens=1050000 and provider_max_output_tokens=128000
          and context_tokens=1000000 and max_output_tokens=16384
          and input_usd_per_mtok='0.20' and output_usd_per_mtok='0.75'
          and max_turn_micro_protons=10317213000 and active)
      or not exists(select 1 from atum_private.matrix_model_catalog
        where alias='nhat-thuc' and provider_model='openai/gpt-6.1-sol'
          and provider_canonical='openai/gpt-6.1-sol-20260929'
          and provider_context_tokens=1050000 and provider_max_output_tokens=128000
          and context_tokens=120000 and max_output_tokens=16384
          and input_usd_per_mtok='2.00' and output_usd_per_mtok='10.00'
          and max_turn_micro_protons=19626624000 and active) then
    raise exception '0366 refused: model catalogue predecessor changed';
  end if;
  if exists(select 1 from atum_private.matrix_model_catalog
      where active and provider_max_output_tokens<65536) then
    raise exception '0366 refused: an active provider cannot support 65536 output tokens';
  end if;
  if exists(select 1 from atum_private.cloud_dispatch_policy)
      and not exists(select 1 from atum_private.cloud_dispatch_policy
        where singleton and active and model_ceiling_micro_protons=20000000000
          and aliases='["default","nguyet-thuc","nhat-thuc"]'::jsonb) then
    raise exception '0366 refused: cloud dispatch predecessor changed';
  end if;
  if exists(select 1 from atum_private.company_funding_policy
      where model_policy_digest<>'489e82bcce6008fd0cae824623b3e323bf7a8820a18e34bf8bab815f7999d7a0') then
    raise exception '0366 refused: company model policy predecessor changed';
  end if;
  select conname into version_constraint from pg_constraint
    where conrelid='atum_private.matrix_model_policy'::regclass and contype='c'
      and pg_get_constraintdef(oid) like '%policy_version%2026-10-17.1%';
  if version_constraint is null then
    raise exception '0366 refused: model policy version constraint changed';
  end if;
  execute format('alter table atum_private.matrix_model_policy drop constraint %I',version_constraint);
end
$guard$;

-- A grant is a historical budget snapshot. Do not reinterpret an in-flight
-- 16K/old-context grant as a 64K grant; stop only Atum-funded grants and let
-- the ordinary dispatcher mint a successor under the new digest.
update atum_private.cloud_model_grants
  set stopped_at=coalesce(stopped_at,clock_timestamp())
  where model_source='atum' and stopped_at is null;

alter table atum_private.matrix_model_policy disable trigger matrix_model_policy_guard;
update atum_private.matrix_model_policy
  set policy_version='2026-10-31.1',
      policy_digest='08310d288546bac9e6ef43fcce0481a17ef3cd762791c71e7dfe6a1c3bcc615c',
      verified_on=date '2026-10-31'
  where singleton;
alter table atum_private.matrix_model_policy
  add constraint matrix_model_policy_policy_version_check check(policy_version='2026-10-31.1');
alter table atum_private.matrix_model_policy enable trigger matrix_model_policy_guard;

alter table atum_private.matrix_model_catalog disable trigger matrix_model_catalog_guard;
update atum_private.matrix_model_catalog set
  context_tokens=case alias when 'nguyet-thuc' then 140000 else context_tokens end,
  max_output_tokens=65536,
  max_turn_micro_protons=case alias
    when 'nguyet-thuc' then 3749611500
    when 'nhat-thuc' then 43514496000
  end
where alias in ('nguyet-thuc','nhat-thuc');
alter table atum_private.matrix_model_catalog enable trigger matrix_model_catalog_guard;

-- Keep company execution on the current policy. Advancing the revision makes
-- old company reservations fail their existing authority check instead of
-- silently carrying a predecessor grant across the policy boundary.
update atum_private.company_funding_policy set
  model_policy_digest='08310d288546bac9e6ef43fcce0481a17ef3cd762791c71e7dfe6a1c3bcc615c',
  revision=revision+1
where model_policy_digest='489e82bcce6008fd0cae824623b3e323bf7a8820a18e34bf8bab815f7999d7a0';

-- cloud_admission_reserve holds this row's ceiling before a model call. The
-- largest active catalogue turn is Sol at 43,514,496,000 micro-Protons, so the
-- former 20,000,000,000 hold would make a 64K grant unaffordable.
update atum_private.cloud_dispatch_policy
  set model_ceiling_micro_protons=43514496000,updated_at=clock_timestamp()
  where singleton;

do $result$
begin
  if not exists(select 1 from atum_private.matrix_model_policy
      where singleton and policy_version='2026-10-31.1'
        and policy_digest='08310d288546bac9e6ef43fcce0481a17ef3cd762791c71e7dfe6a1c3bcc615c'
        and verified_on=date '2026-10-31')
    or not exists(select 1 from atum_private.matrix_model_catalog
      where alias='nguyet-thuc' and context_tokens=140000 and max_output_tokens=65536
        and max_turn_micro_protons=3749611500)
    or not exists(select 1 from atum_private.matrix_model_catalog
      where alias='nhat-thuc' and context_tokens=120000 and max_output_tokens=65536
        and max_turn_micro_protons=43514496000)
    or exists(select 1 from atum_private.matrix_model_catalog
      where active and (context_tokens+max_output_tokens>provider_context_tokens
        or max_output_tokens>provider_max_output_tokens))
    or exists(select 1 from atum_private.cloud_dispatch_policy
      where not (singleton and active and model_ceiling_micro_protons=43514496000
        and aliases='["default","nguyet-thuc","nhat-thuc"]'::jsonb))
    or exists(select 1 from atum_private.company_funding_policy
      where model_policy_digest<>'08310d288546bac9e6ef43fcce0481a17ef3cd762791c71e7dfe6a1c3bcc615c')
    or exists(select 1 from atum_private.cloud_model_grants
      where model_source='atum' and stopped_at is null
        and model_policy_digest<>'08310d288546bac9e6ef43fcce0481a17ef3cd762791c71e7dfe6a1c3bcc615c')
  then raise exception '0366: model limit result invalid'; end if;
end
$result$;

commit;
