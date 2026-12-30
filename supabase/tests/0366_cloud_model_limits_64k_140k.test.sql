begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(16);

select is((select policy_version||':'||policy_digest from atum_private.matrix_model_policy where singleton),
  '2026-10-31.1:08310d288546bac9e6ef43fcce0481a17ef3cd762791c71e7dfe6a1c3bcc615c',
  'the 64K/140K catalogue has one successor policy identity');
select is((select jsonb_agg(alias order by sort_order) from atum_private.matrix_model_catalog where active),
  '["nguyet-thuc","nhat-thuc"]'::jsonb,'the active Atum cloud line-up is unchanged');
select ok((select context_tokens=140000 and max_output_tokens=65536
    and provider_context_tokens=1050000 and provider_max_output_tokens=128000
    from atum_private.matrix_model_catalog where alias='nguyet-thuc'),
  'Nguyet Thuc grants Luna a 140K context and 64K output inside provider limits');
select ok((select context_tokens=120000 and max_output_tokens=65536
    and provider_context_tokens=1050000 and provider_max_output_tokens=128000
    from atum_private.matrix_model_catalog where alias='nhat-thuc'),
  'Nhat Thuc keeps its context and grants Sol 64K output inside provider limits');
select ok(not exists(select 1 from atum_private.matrix_model_catalog
    where active and provider_max_output_tokens<65536),
  'no active Atum cloud model needs a lower output cap');
select ok((select bool_and(context_tokens+max_output_tokens<=provider_context_tokens
      and max_output_tokens<=provider_max_output_tokens)
    from atum_private.matrix_model_catalog where active),
  'every product budget remains within its provider context and output limits');
select is((select input_usd_per_mtok||'/'||output_usd_per_mtok
    from atum_private.matrix_model_catalog where alias='nguyet-thuc'),'0.20/0.75',
  'Nguyet Thuc prices are unchanged');
select is((select input_usd_per_mtok||'/'||output_usd_per_mtok
    from atum_private.matrix_model_catalog where alias='nhat-thuc'),'2.00/10.00',
  'Nhat Thuc prices are unchanged');
select is((select max_turn_micro_protons from atum_private.matrix_model_catalog where alias='nguyet-thuc'),
  3749611500::bigint,'Nguyet Thuc full-turn hold is recalculated for 140K plus 64K');
select is((select max_turn_micro_protons from atum_private.matrix_model_catalog where alias='nhat-thuc'),
  43514496000::bigint,'Nhat Thuc full-turn hold is recalculated for 120K plus 64K');
select ok((select bool_and(max_turn_micro_protons=
      ceil((context_tokens*input_usd_per_mtok::numeric+max_output_tokens*output_usd_per_mtok::numeric)
        * p.hold_safety_bps/10000)::bigint*p.protons_per_usd)
    from atum_private.matrix_model_catalog c cross join atum_private.matrix_model_policy p
    where c.active and p.singleton),
  'every full-turn hold uses unchanged price, 20 percent safety and 40,500 Protons per USD');
select ok(not exists(select 1 from atum_private.cloud_dispatch_policy)
    or exists(select 1 from atum_private.cloud_dispatch_policy where singleton and active
      and aliases='["default","nguyet-thuc","nhat-thuc"]'::jsonb
      and model_ceiling_micro_protons=43514496000),
  'an operated dispatch row reserves enough Protons for the largest 64K turn');
select ok(not exists(select 1 from atum_private.company_funding_policy
    where model_policy_digest<>(select policy_digest from atum_private.matrix_model_policy where singleton)),
  'company cloud execution follows the successor model policy');
select ok((select bool_and(tgenabled='O') from pg_trigger
    where tgrelid in ('atum_private.matrix_model_policy'::regclass,'atum_private.matrix_model_catalog'::regclass)
      and tgname in ('matrix_model_policy_guard','matrix_model_catalog_guard')),
  'the immutable model guards are enabled after the successor revision');

-- Exercise the real grant projection after the catalogue assertions. The
-- shared fixture needs to own the singleton dispatch row, so remove an
-- operated row only inside this rollback-only pgTAP transaction.
delete from atum_private.cloud_dispatch_policy;
\ir ../../scripts/cloud-file-test-fixture.sql
select ok((select model_context_tokens=140000 and model_output_tokens=65536
      and model_max_turn_micro_protons=600
    from atum_private.cloud_model_grants where invocation=current_setting('f.invocation')::uuid),
  'a newly minted default grant snapshots 140K/64K and remains cut by its actual turn hold');

update atum_private.cloud_dispatch_policy set
  model_ceiling_micro_protons=43514496000,
  aliases='["default","nguyet-thuc","nhat-thuc"]'::jsonb;
select is((select concat_ws('/',r->>'model',r->>'contextBudget',r->>'outputBudget',r->>'maxTurnMicroProtons')
    from (select atum_private.matrix_model_grant_resolve(
      current_setting('f.owner')::uuid,current_setting('f.agent')::uuid) r) resolved),
  'nguyet-thuc/140000/65536/3749611500',
  'grant resolution exposes the full Luna 140K/64K budget and recalculated ceiling');

select * from finish();
rollback;
