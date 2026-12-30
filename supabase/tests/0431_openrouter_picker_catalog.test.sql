-- One self-contained pgTAP transaction/plan, as required by CI's generic file loop.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(10);
select is((select count(*)::integer from atum_private.matrix_model_catalog),12,'curated models registered');
select is((select policy_version from atum_private.matrix_model_policy where singleton),'2026-10-31.1','live policy unchanged');
select is((select count(*)::integer from atum_private.matrix_model_catalog where alias='muse'),0,'uncurated route absent from grant catalog');
insert into atum.principals(id,kind,state) values('43100000-0000-4000-8000-000000000001','human','active');
select throws_ok($$select ledger.hold('43100000-0000-4000-8000-000000000001',1000000,'usage','431:zero')$$,
 'P0001','ledger_insufficient_protons','zero balance refuses a positive model hold');
select is((select count(*)::integer from ledger.check_invariants() where not ok),0,'ledger invariants remain intact');
select is((select count(*)::integer from atum_private.matrix_model_catalog where active),2,'only live models active');
select is((select count(*)::integer from atum_private.matrix_model_catalog where alias not in ('nguyet-thuc','nhat-thuc') and active),0,'ten new aliases inactive');
select is(atum_private.matrix_model_eligibility(null,null,'opus','opus'),'provider_unavailable','installed picker cannot select Opus');
select is((select policy_digest from atum_private.matrix_model_policy where singleton),'08310d288546bac9e6ef43fcce0481a17ef3cd762791c71e7dfe6a1c3bcc615c','deployed digest preserved');
select is((select context_tokens from atum_private.matrix_model_catalog where alias='nhat-thuc'),120000,'deployed Sol context preserved');
select * from finish();
rollback;
