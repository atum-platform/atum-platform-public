-- Rollback is intentionally for the dormant 0431 state only. Live policy/rows,
-- digest, dispatch aliases/ceiling, company funding and grants were never changed.
-- Refuse after activation/usage; that successor needs its own rollback.
begin;
set local lock_timeout='10s';
do $guard$
begin
  if not exists(select 1 from atum_private.matrix_model_policy where singleton and active
      and policy_version='2026-10-31.1' and policy_digest='08310d288546bac9e6ef43fcce0481a17ef3cd762791c71e7dfe6a1c3bcc615c'
      and protons_per_usd=40500 and hold_safety_bps=12000)
    -- Fresh CI/first-install replay has no dispatch row. Preserve that absence;
    -- validate every configured row without inventing production configuration.
    or exists(select 1 from atum_private.cloud_dispatch_policy where not (singleton and active
      and aliases='["default","nguyet-thuc","nhat-thuc"]'::jsonb and model_ceiling_micro_protons=43514496000))
    or exists(select 1 from atum_private.matrix_model_catalog where alias not in ('nguyet-thuc','nhat-thuc') and active)
    or exists(select 1 from atum_private.matrix_model_choices where model not in ('nguyet-thuc','nhat-thuc'))
    or exists(select 1 from atum.cloud_admission_model_calls where alias in ('gemini','glm','sonnet','opus','gemini-pro','grok','deepseek','kimi','qwen','glm-plus'))
    or exists(select 1 from atum_private.cloud_model_grants where model_alias in ('gemini','glm','sonnet','opus','gemini-pro','grok','deepseek','kimi','qwen','glm-plus'))
  then raise exception '0431 rollback refused: shelf activated, used, or live predecessor changed'; end if;
end $guard$;
-- Exact deployed body compared with prod-read/or-r3-elig.out (0242).
-- Keep the signature, ownership and ACLs; change only catalog visibility.
do $snapshot$
declare definition text;
begin
  if md5((select prosrc from pg_proc where oid=to_regprocedure('atum_private.matrix_model_choice_snapshot(uuid,uuid)'))) is distinct from 'aede5e5557ab6dc46b20f2c2c3a44745' then
    raise exception '0431 snapshot predecessor changed';
  end if;
  select pg_get_functiondef(to_regprocedure('atum_private.matrix_model_choice_snapshot(uuid,uuid)')) into definition;
  execute replace(definition, $old$ then 'default' else c.alias end) reason) e
  where c.active;$old$, $new$ then 'default' else c.alias end) reason) e;$new$);
  if md5((select prosrc from pg_proc where oid=to_regprocedure('atum_private.matrix_model_choice_snapshot(uuid,uuid)'))) is distinct from '53d32d94918cb880b279858f287617ff' then
    raise exception '0431 snapshot replacement invalid';
  end if;
end $snapshot$;

alter table atum_private.matrix_model_catalog disable trigger matrix_model_catalog_guard;
delete from atum_private.matrix_model_catalog where alias in
 ('gemini','glm','sonnet','opus','gemini-pro','grok','deepseek','kimi','qwen','glm-plus');
alter table atum_private.matrix_model_catalog enable trigger matrix_model_catalog_guard;
-- Restored state: original policy row/digest, original live model rows,
-- [default,nguyet-thuc,nhat-thuc], 43,514,496,000 ceiling, no grants stopped.
commit;
