-- 0437 retires paid/trial/credits coverage for NEW work. Historical settlement is
-- rehearsed before/after the migration by test-remove-cloud-trial-native.sh.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
insert into atum.cloud_trial_offers(version,disclosure_version,enabled,model_alias,
 model_micro_protons,compute_seconds,concurrent_tasks) values(234,1,false,'default',100000,3600,1);
create function pg_temp.funding_case(n text,paid boolean,trial_state text,credits integer,opt_in boolean,amount bigint)
returns jsonb language plpgsql as $$
declare o uuid; a uuid; r jsonb;
begin
 o:=(atum.matrix_resolve_principal('https://paid-234.invalid/',n)->>'principal')::uuid;
 a:=atum.matrix_assign_agent(o,'https://paid-234.invalid/',n||'-agent','@'||n||':paid-234.invalid');
 if amount>0 then perform ledger.grant_promo(o,amount,'234-wallet',n);end if;
 if paid then insert into atum.cloud_paid_access(owner,paid_through) values(o,clock_timestamp()+interval '30 days');end if;
 if trial_state is not null then
  insert into atum.cloud_trials(owner,offer_version,state,starts_at,ends_at,accepted_at)
   values(o,234,trial_state,case when trial_state='expired' then clock_timestamp()-interval '8 days' end,
    case when trial_state='expired' then clock_timestamp()-interval '1 day' end,clock_timestamp()-interval '8 days');
 end if;
 if credits is not null then insert into atum.cloud_wallet_compute_credits(owner,available_seconds) values(o,credits);end if;
 if opt_in is not null then insert into atum.cloud_wallet_funding(owner,wallet_for_cloud) values(o,opt_in);end if;
 r:=atum.cloud_admission_reserve(o,a,jsonb_build_object('kind','turn','roomId','!234:test','eventId','$'||n),'turn:234:'||n,600,60);
 return jsonb_build_object('owner',o,'agent',a,'reservation',r);
end $$;
create temporary table funding_cases as select n,
 pg_temp.funding_case(n,paid,trial_state,credits,opt_in,1000000000) w
from (values
 ('paid',true,null::text,null::integer,true),
 ('expired-paid',true,'expired',null,true),
 ('expired-wallet',false,'expired',null,true),
 ('declined-wallet',false,'declined',null,true),
 ('credits-paid',true,null,3600,true),
 ('credits-zero',true,null,0,true),
 ('opt-out',false,null,null,false),
 ('no-opt-in',false,null,null,null)
) v(n,paid,trial_state,credits,opt_in);
select is(w#>>'{reservation,funding}','wallet',n||': new work uses wallet regardless of historical coverage') from funding_cases;
select ok(r.compute_funding='wallet' and r.trial_grant is null and h.amount=38633202,
 c.n||': one combined hold includes compute and model') from funding_cases c
join atum.cloud_admission_reservations r on r.id=(c.w#>>'{reservation,reservationId}')::uuid
join ledger.holds h on h.id=r.wallet_hold;
create temporary table settlements as select n,w,
 atum.cloud_admission_settle((w#>>'{reservation,reservationId}')::uuid,'complete:234:'||n,'[]',10) r from funding_cases;
select is((r->>'chargedMicroProtons')::bigint,6438767::bigint,n||': measured compute is charged at cost') from settlements;
select is((ledger._balances((w->>'owner')::uuid)->>'available')::bigint,993561233::bigint,
 n||': exactly one wallet debit') from settlements;
select is(l.covered_micro_protons,0::bigint,c.n||': no new free coverage') from funding_cases c
join ledger.usage_lines l on l.source_reference='cloud_turn:'||(c.w#>>'{reservation,reservationId}');
select is(pg_temp.funding_case('empty-paid',true,'expired',3600,true,0)#>'{reservation}',
 '{"state":"denied","reason":"budget_exhausted"}'::jsonb,'paid access and compute credits cannot fund an empty wallet');
select is((select count(*) from ledger.check_invariants() where not ok),0::bigint,'all ledger invariants hold');
select * from finish();
rollback;
