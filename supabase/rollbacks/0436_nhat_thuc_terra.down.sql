-- Restore the exact pre-0436 Sol policy. The gateway/controller must be rolled
-- back in the same window; current Atum grants are stopped before the digest moves.
begin;
set local lock_timeout='10s';

do $guard$
declare version_constraint text;
begin
  if not exists(select 1 from atum_private.matrix_model_policy
      where singleton and policy_version='2026-11-10.1'
        and policy_digest='ac97cd7649cf0c30c8ed053043048c6c9c067c1ff1af5adb8be5afa7aba12087'
        and verified_on=date '2026-11-10')
    or not exists(select 1 from atum_private.matrix_model_catalog
      where alias='nhat-thuc' and display_name='Nhật Thực 1.2'
        and provider_model='openai/gpt-6.1-terra'
        and provider_canonical='openai/gpt-6.1-terra-20261026'
        and context_tokens=120000 and max_output_tokens=65536
        and input_usd_per_mtok='1.00' and output_usd_per_mtok='5.00'
        and max_turn_micro_protons=21757248000 and active)
    or exists(select 1 from atum_private.cloud_dispatch_policy where not (singleton and active
      and aliases='["default","nguyet-thuc","nhat-thuc"]'::jsonb
      and model_ceiling_micro_protons=21757248000))
    or exists(select 1 from atum_private.company_funding_policy
      where model_policy_digest<>'ac97cd7649cf0c30c8ed053043048c6c9c067c1ff1af5adb8be5afa7aba12087')
  then raise exception '0436 rollback refused: Terra state changed'; end if;

  select conname into version_constraint from pg_constraint
    where conrelid='atum_private.matrix_model_policy'::regclass and contype='c'
      and pg_get_constraintdef(oid) like '%policy_version%2026-11-10.1%';
  if version_constraint is null then
    raise exception '0436 rollback refused: policy version constraint changed';
  end if;
  execute format('alter table atum_private.matrix_model_policy drop constraint %I',version_constraint);
end
$guard$;

update atum_private.cloud_model_grants
  set stopped_at=coalesce(stopped_at,clock_timestamp())
  where model_source='atum' and stopped_at is null;

alter table atum_private.matrix_model_policy disable trigger matrix_model_policy_guard;
update atum_private.matrix_model_policy set
  policy_version='2026-10-31.1',
  policy_digest='08310d288546bac9e6ef43fcce0481a17ef3cd762791c71e7dfe6a1c3bcc615c',
  verified_on=date '2026-10-31'
where singleton;
alter table atum_private.matrix_model_policy
  add constraint matrix_model_policy_policy_version_check check(policy_version='2026-10-31.1');
alter table atum_private.matrix_model_policy enable trigger matrix_model_policy_guard;

alter table atum_private.matrix_model_catalog disable trigger matrix_model_catalog_guard;
update atum_private.matrix_model_catalog set
  display_name='Nhật Thực 1.1',
  provider_model='openai/gpt-6.1-sol',
  provider_canonical='openai/gpt-6.1-sol-20260929',
  input_usd_per_mtok='2.00',
  output_usd_per_mtok='10.00',
  max_turn_micro_protons=43514496000
where alias='nhat-thuc';
alter table atum_private.matrix_model_catalog enable trigger matrix_model_catalog_guard;

update atum_private.company_funding_policy set
  model_policy_digest='08310d288546bac9e6ef43fcce0481a17ef3cd762791c71e7dfe6a1c3bcc615c',
  revision=revision+1
where model_policy_digest='ac97cd7649cf0c30c8ed053043048c6c9c067c1ff1af5adb8be5afa7aba12087';

update atum_private.cloud_dispatch_policy set
  model_ceiling_micro_protons=43514496000,
  updated_at=clock_timestamp()
where singleton;

do $result$
begin
  if not exists(select 1 from atum_private.matrix_model_policy
      where singleton and policy_version='2026-10-31.1'
        and policy_digest='08310d288546bac9e6ef43fcce0481a17ef3cd762791c71e7dfe6a1c3bcc615c')
    or not exists(select 1 from atum_private.matrix_model_catalog
      where alias='nhat-thuc' and display_name='Nhật Thực 1.1'
        and provider_model='openai/gpt-6.1-sol'
        and provider_canonical='openai/gpt-6.1-sol-20260929'
        and input_usd_per_mtok='2.00' and output_usd_per_mtok='10.00'
        and max_turn_micro_protons=43514496000 and active)
    or exists(select 1 from atum_private.cloud_dispatch_policy
      where model_ceiling_micro_protons<>43514496000)
    or exists(select 1 from atum_private.company_funding_policy
      where model_policy_digest<>'08310d288546bac9e6ef43fcce0481a17ef3cd762791c71e7dfe6a1c3bcc615c')
  then raise exception '0436 rollback refused: Sol restore invalid'; end if;
end
$result$;

commit;
