begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
-- Source-only CI has no operational policy; keep this fixture transaction-local.
insert into atum_private.cloud_dispatch_policy(model_ceiling_micro_protons,compute_seconds,aliases,active)
values(21757248000,120,'["default","nguyet-thuc","nhat-thuc"]',true)
on conflict(singleton) do update set model_ceiling_micro_protons=excluded.model_ceiling_micro_protons,
 compute_seconds=excluded.compute_seconds,aliases=excluded.aliases,active=excluded.active;
select is((select max_turn_micro_protons from atum_private.matrix_model_catalog where alias='nhat-thuc'),21757248000::bigint,'Terra initial R unchanged');
select is((select max_turn_micro_protons from atum_private.matrix_model_catalog where alias='nguyet-thuc'),3749611500::bigint,'Luna initial R unchanged');
select is((select policy_digest from atum_private.matrix_model_policy where singleton),'ac97cd7649cf0c30c8ed053043048c6c9c067c1ff1af5adb8be5afa7aba12087','immutable policy byte-identical');
select is((select model_ceiling_micro_protons from atum_private.cloud_dispatch_policy where singleton),21757248000::bigint,'dispatch start funding unchanged');
select ok(not has_function_privilege('service_role','atum_private.cloud_admission_model_reserve_pre_0447(uuid,text,text,bigint)','execute'),'predecessor private');
delete from atum_private.cloud_dispatch_policy;
\ir ../../scripts/cloud-file-test-fixture.sql
insert into atum.cloud_wallet_funding(owner,wallet_for_cloud) values(current_setting('f.owner')::uuid,true) on conflict(owner) do update set wallet_for_cloud=true;
insert into atum_private.matrix_model_destination_state(owner,agent,revision,daily_protons) values(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,1,0) on conflict(owner,agent) do update set daily_protons=0;
create function pg_temp.res(ceiling bigint, key text) returns uuid language plpgsql as $$
declare h uuid; r uuid;
begin
 h:=(ledger.hold(current_setting('f.owner')::uuid,ceiling,'usage',key)->>'hold')::uuid;
 insert into atum.cloud_admission_reservations(owner,agent,subject,idempotency_key,fingerprint,funding,wallet_hold,ceiling_micro_protons,compute_seconds,expires_at,compute_funding)
 values(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,'{"kind":"turn"}',key,md5(key),'wallet',h,ceiling,60,clock_timestamp()+interval '1 hour','paid') returning id into r;
 return r;
end $$;
create temp table initial_balance as select (ledger._balances(current_setting('f.owner')::uuid)->>'available')::bigint available;
select set_config('c.res',pg_temp.res(21757248000,'0447-terra')::text,true);
create temp table answers as select i,atum.cloud_admission_model_reserve(current_setting('c.res')::uuid,'child-'||i,'nhat-thuc',21757248000) result from generate_series(1,11) i;
select is((select count(*) from answers where result->>'state'='reserved'),11::bigint,'Axe all ten children plus parent admitted elastically');
select is((select count(*) from atum_private.model_budget_growth_0447 where reservation=current_setting('c.res')::uuid),1::bigint,'one consolidated growth wallet hold');
select is((select ceiling_micro_protons from atum.cloud_admission_reservations where id=current_setting('c.res')::uuid),239329728000::bigint,'funded outstanding liability grows at call time');
select is(atum.cloud_admission_model_reserve(current_setting('c.res')::uuid,'next','nhat-thuc',15925248000)->'admission'->>'classification','admitted','funding permits overlap above eleven');
select is(atum.cloud_admission_model_reserve(current_setting('c.res')::uuid,'oversize','nhat-thuc',21757248001)->'admission'->>'classification','single_call_exceeds_slice','single call bound stays original R');
select is(atum.cloud_admission_model_reserve(current_setting('c.res')::uuid,'child-1','nhat-thuc',21757248000)-'admission',atum_private.cloud_admission_model_reserve_pre_0447(current_setting('c.res')::uuid,'child-1','nhat-thuc',21757248000),'old replay result unchanged');
select atum.cloud_admission_charge(current_setting('c.res')::uuid,'child-1',100000000);
select is(atum.cloud_admission_model_reserve(current_setting('c.res')::uuid,'next','nhat-thuc',15925248000)->>'state','reserved','native charge releases self-held capacity');
-- Charge and settle every real receipt. Net wallet loss must equal actual charges.

select atum.cloud_admission_charge(current_setting('c.res')::uuid,request_key,100000000) from atum.cloud_admission_model_calls where reservation=current_setting('c.res')::uuid and charged_micro_protons is null;
select set_config('c.settle',atum.cloud_admission_settle(current_setting('c.res')::uuid,'0447-settle',
 (select jsonb_agg(jsonb_build_object('requestKey',request_key,'chargedMicroProtons',charged_micro_protons) order by request_key) from atum.cloud_admission_model_calls where reservation=current_setting('c.res')::uuid),0)::text,true);
select is((current_setting('c.settle')::jsonb->>'chargedMicroProtons')::bigint,1200000000::bigint,'settlement charges actual receipts only');
select is((current_setting('c.settle')::jsonb->>'releasedMicroProtons')::bigint,254054976000::bigint,'all unused base and growth returned');
select ok(not exists(select 1 from atum_private.model_budget_growth_0447 g join ledger.holds h on h.id=g.wallet_hold where g.reservation=current_setting('c.res')::uuid and h.state='open'),'no leaked growth holds');
select is(atum.cloud_admission_settle(current_setting('c.res')::uuid,'0447-settle',
 (select jsonb_agg(jsonb_build_object('requestKey',request_key,'chargedMicroProtons',charged_micro_protons) order by request_key) from atum.cloud_admission_model_calls where reservation=current_setting('c.res')::uuid),0),current_setting('c.settle')::jsonb,'settlement exact replay');
select is((select available from initial_balance)-(ledger._balances(current_setting('f.owner')::uuid)->>'available')::bigint,1200000000::bigint,'net ledger wallet diff equals charges only');
-- Review r3 follow-up: a grown, idle reservation must not admit one call above original R.
select set_config('c.grown',pg_temp.res(21757248000,'0447-grown')::text,true);
select atum.cloud_admission_model_reserve(current_setting('c.grown')::uuid,'g-'||i,'nhat-thuc',21757248000) from generate_series(1,2) i;
select atum.cloud_admission_charge(current_setting('c.grown')::uuid,'g-'||i,0) from generate_series(1,2) i;
select is(atum.cloud_admission_model_reserve(current_setting('c.grown')::uuid,'g-big','nhat-thuc',43514496000)->'admission'->>'classification','single_call_exceeds_slice','grown reservation keeps the original per-call bound');
select ok(not exists(select 1 from atum.cloud_admission_model_calls where reservation=current_setting('c.grown')::uuid and request_key='g-big'),'oversized call not recorded');
select is(atum.cloud_admission_model_reserve(current_setting('c.grown')::uuid,'g-3','nhat-thuc',21757248000)->>'state','reserved','full-size call still fits the grown reservation');
select set_config('c.luna',pg_temp.res(3749611500,'0447-luna')::text,true);
select is((select count(*) from generate_series(1,11) i where atum.cloud_admission_model_reserve(current_setting('c.luna')::uuid,'luna-'||i,'nguyet-thuc',3749611500)->>'state'='reserved'),11::bigint,'Luna full-power overlap also grows elastically');
update atum_private.matrix_model_destination_state set daily_protons=1 where owner=current_setting('f.owner')::uuid and agent=current_setting('f.agent')::uuid;
select is(atum.cloud_admission_model_reserve(current_setting('c.luna')::uuid,'cap','nguyet-thuc',1)->'admission'->>'classification','daily_cap_exhausted','daily cap binds before growth');
select is((atum.cloud_admission_model_reserve(current_setting('c.luna')::uuid,'cap','nguyet-thuc',1)->'admission'->>'retryable')::boolean,false,'day refusal terminal');
select is(atum.cloud_admission_model_reserve(gen_random_uuid(),'missing','default',1)->'admission'->>'classification','reservation_closed','missing terminal');
select throws_ok($$select atum.cloud_admission_model_reserve(null,'x','default',1)$$,'P0001','cloud_invalid','invalid input unchanged');
-- A new wallet can start at today's R, but cannot fund a second call.
select set_config('c.owner',atum.matrix_resolve_principal('https://budget-small.test/','owner')->>'principal',true);
select set_config('c.agent',atum.matrix_assign_agent(current_setting('c.owner')::uuid,'https://budget-small.test/','agent','@agent:budget-small.test')::text,true);
select ledger.grant_promo(current_setting('c.owner')::uuid,22757248000,'small','0447-small');
insert into atum.cloud_wallet_funding(owner,wallet_for_cloud) values(current_setting('c.owner')::uuid,true);
create temp table small_start as select atum.cloud_admission_reserve(current_setting('c.owner')::uuid,current_setting('c.agent')::uuid,'{"kind":"turn"}','0447-small-start',21757248000,60) r;
-- Compute may require its native additional hold. This fixture uses paid coverage.
select is((select r->>'state' from small_start),'reserved','wallet covering native R can start');
select set_config('c.small',(select r->>'reservationId' from small_start),true);
select is(atum.cloud_admission_model_reserve(current_setting('c.small')::uuid,'a','nhat-thuc',21757248000)->>'state','reserved','initial call admitted');
select is(atum.cloud_admission_model_reserve(current_setting('c.small')::uuid,'b','nhat-thuc',21757248000)->'admission'->>'classification','capacity_pending','unfunded sibling waits for own in-flight call');
select is((atum.cloud_admission_model_reserve(current_setting('c.small')::uuid,'b','nhat-thuc',21757248000)->'admission'->>'retryable')::boolean,true,'sibling wait is retryable');
select atum.cloud_admission_charge(current_setting('c.small')::uuid,'a',1000000000);
select is(atum.cloud_admission_model_reserve(current_setting('c.small')::uuid,'b','nhat-thuc',20000000000)->>'state','reserved','sibling admitted once own call settles');
select is(atum.cloud_admission_model_reserve(current_setting('c.small')::uuid,'c','nhat-thuc',21757248000)->'admission'->>'classification','funding_exhausted','no in-flight room to wait for: terminal');
select is((atum.cloud_admission_model_reserve(current_setting('c.small')::uuid,'c','nhat-thuc',21757248000)->'admission'->>'retryable')::boolean,false,'no funding cannot hang');
select is((select count(*) from atum_private.model_budget_growth_0447 where reservation=current_setting('c.small')::uuid),0::bigint,'refusal leaves no growth');
update atum_private.matrix_model_destination_state set daily_protons=0 where owner=current_setting('f.owner')::uuid and agent=current_setting('f.agent')::uuid;
-- Historical trial slices continue using their existing tagged accounts, with no new offer.
insert into atum.cloud_trials(owner,offer_version,state,starts_at,ends_at,accepted_at)
 values(current_setting('f.owner')::uuid,161,'active',clock_timestamp(),clock_timestamp()+interval '1 day',clock_timestamp());
create temp table trial_grant as select (atum_private.cloud_trial_grant(current_setting('f.owner')::uuid,
 (select t from atum.cloud_trials t where owner=current_setting('f.owner')::uuid and offer_version=161),
 (select o from atum.cloud_trial_offers o where version=161))).*;
select ledger._move(gen_random_uuid(),'cloud_admission_hold','0447-trial-base',array[ledger._tr(g.available_account,g.held_account,100)]) from trial_grant g;
update ledger.cloud_trial_grants set compute_held=60 where id=(select id from trial_grant);
with r as (insert into atum.cloud_admission_reservations(owner,agent,subject,idempotency_key,fingerprint,funding,trial_grant,ceiling_micro_protons,compute_seconds,expires_at,compute_funding)
 select current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,'{"kind":"turn"}','0447-trial',md5('trial'),'trial',id,100,60,clock_timestamp()+interval '1 hour','trial' from trial_grant returning id)
 select set_config('c.trial',id::text,true) from r;
select is((select count(*) from generate_series(1,3) i where atum.cloud_admission_model_reserve(current_setting('c.trial')::uuid,'trial-'||i,'default',100)->>'state'='reserved'),3::bigint,'historical trial funds extra concurrent calls from existing grant');
select atum.cloud_admission_charge(current_setting('c.trial')::uuid,request_key,1) from atum.cloud_admission_model_calls where reservation=current_setting('c.trial')::uuid;
select is(atum_private.cloud_admission_releasable(current_setting('f.owner')::uuid,'trial',(select id from trial_grant)),297::bigint,'trial releasability uses grown ceiling without double counting');
select atum.cloud_admission_settle(current_setting('c.trial')::uuid,'trial-settle',(select jsonb_agg(jsonb_build_object('requestKey',request_key,'chargedMicroProtons',charged_micro_protons) order by request_key) from atum.cloud_admission_model_calls where reservation=current_setting('c.trial')::uuid),0);
select is((select a.balance::bigint from ledger.pgledger_accounts a join trial_grant g on a.id=g.available_account),2997::bigint,'trial unused growth returns exactly, net charge three');
select is((select a.balance::bigint from ledger.pgledger_accounts a join trial_grant g on a.id=g.held_account),0::bigint,'trial no held balance leaked');
select set_config('c.expiry',pg_temp.res(100,'0447-expiry')::text,true);
select atum.cloud_admission_model_reserve(current_setting('c.expiry')::uuid,'e1','default',100);
select atum.cloud_admission_model_reserve(current_setting('c.expiry')::uuid,'e2','default',100);
select atum.cloud_admission_model_reserve(current_setting('c.expiry')::uuid,'e3','default',100);
update atum.cloud_admission_reservations set expires_at=clock_timestamp()-interval '1 second' where id=current_setting('c.expiry')::uuid;
select atum_private.cloud_admission_expire_one(current_setting('c.expiry')::uuid);
select is((select settled_model_micro_protons from atum.cloud_admission_reservations where id=current_setting('c.expiry')::uuid),300::bigint,'expiry conservatively charges base and growth exactly once');
select is((atum_private.cloud_requeue_credit(current_setting('c.expiry')::uuid)->>'creditedMicroProtons')::bigint,300::bigint,'native undelivered-turn recovery reverses every growth operation');
select is((atum_private.cloud_requeue_credit(current_setting('c.expiry')::uuid)->>'creditedMicroProtons')::bigint,300::bigint,'recovery replay retains full credited amount');
-- Both active models use the unchanged native up-front envelope plus compute.
create function pg_temp.start_model(model text, ceiling bigint) returns jsonb language plpgsql as $$
declare owner_id uuid; agent_id uuid;
begin
 owner_id:=(atum.matrix_resolve_principal('https://start-budget.test/',model)->>'principal')::uuid;
 agent_id:=atum.matrix_assign_agent(owner_id,'https://start-budget.test/','agent-'||model,'@'||model||':start-budget.test');
 perform ledger.grant_promo(owner_id,1000000000000,'start','start-'||model);
 return atum.cloud_admission_reserve(owner_id,agent_id,'{"kind":"turn"}','start-'||model,ceiling,60);
end $$;
create temp table starts as select alias,max_turn_micro_protons,
 pg_temp.start_model(alias,max_turn_micro_protons) r
 from atum_private.matrix_model_catalog where active;
select is((select count(*) from starts where r->>'state'='reserved'),2::bigint,'both active models start at original policy R');
select ok((select bool_and(h.amount=s.max_turn_micro_protons+case when r.compute_funding='wallet' then r.compute_ceiling_micro_protons else 0 end)
 from starts s join atum.cloud_admission_reservations r on r.id=(s.r->>'reservationId')::uuid join ledger.holds h on h.id=r.wallet_hold),
 'up-front holds exactly native R plus unchanged compute for every active model');
select is((select count(*) from starts s join atum_private.model_budget_growth_0447 g on g.reservation=(s.r->>'reservationId')::uuid),0::bigint,'starting turns acquires zero growth holds');
-- Reviewer P1a: small sequential growth never consumes a finite slot envelope.
select set_config('c.sequential',pg_temp.res(100,'0447-sequential')::text,true);
create function pg_temp.small_calls() returns integer language plpgsql as $$
declare i integer; admitted integer:=0;
begin
 for i in 1..40 loop
   if atum.cloud_admission_model_reserve(current_setting('c.sequential')::uuid,'small-'||i,'default',100)->>'state'='reserved' then
     admitted:=admitted+1;
     perform atum.cloud_admission_charge(current_setting('c.sequential')::uuid,'small-'||i,1);
   end if;
 end loop;
 return admitted;
end $$;
select is(pg_temp.small_calls(),40,'forty sequential requests funded after ten tiny growth events');
select is((select count(*) from atum_private.model_budget_growth_0447 where reservation=current_setting('c.sequential')::uuid),1::bigint,'sequential growth retains one backing row');
select is((select amount from atum_private.model_budget_growth_0447 where reservation=current_setting('c.sequential')::uuid),39::bigint,'incremental backing bounded by actual money needed');
select is((atum_private.matrix_model_daily_spend(current_setting('f.agent')::uuid,(clock_timestamp() at time zone 'Asia/Ho_Chi_Minh')::date)->>'cloudSettledMicroProtons')::bigint,
 (select coalesce(sum(c.charged_micro_protons),0)::bigint from atum.cloud_admission_model_calls c join atum.cloud_admission_reservations r on r.id=c.reservation where r.agent=current_setting('f.agent')::uuid),
 'daily view counts call charges once across top-ups');
-- Reviewer P1b: exercise native 0437 admission with wallet money held by an existing turn.
select set_config('c.waitowner',atum.matrix_resolve_principal('https://budget-wait.test/','owner')->>'principal',true);
select set_config('c.waitagent',atum.matrix_assign_agent(current_setting('c.waitowner')::uuid,'https://budget-wait.test/','first','@first:budget-wait.test')::text,true);
select set_config('c.waitagent2',current_setting('c.waitagent'),true);
update atum.cloud_trial_offers set concurrent_tasks=2;
select ledger.grant_promo(current_setting('c.waitowner')::uuid,20000000000,'wait','0447-wait');
with h as (select (ledger.hold(current_setting('c.waitowner')::uuid,10000000000,'usage','wait-base')->>'hold')::uuid id),
r as (insert into atum.cloud_admission_reservations(owner,agent,subject,idempotency_key,fingerprint,funding,wallet_hold,ceiling_micro_protons,compute_seconds,expires_at,compute_funding)
 select current_setting('c.waitowner')::uuid,current_setting('c.waitagent')::uuid,'{"kind":"turn"}','wait-base',md5('wait-base'),'wallet',h.id,10000000000,60,clock_timestamp()+interval '1 hour','paid' from h returning id)
 select set_config('c.waitres',id::text,true) from r;
select atum.cloud_admission_model_reserve(current_setting('c.waitres')::uuid,'w1','default',10000000000);
select atum.cloud_admission_model_reserve(current_setting('c.waitres')::uuid,'w2','default',10000000000);
select atum.cloud_admission_charge(current_setting('c.waitres')::uuid,'w1',0);
select atum.cloud_admission_charge(current_setting('c.waitres')::uuid,'w2',0);
select is(atum_private.cloud_admission_releasable(current_setting('c.waitowner')::uuid,'wallet',null),20000000000::bigint,'native helper includes base and growth hold');
select is(atum.cloud_admission_reserve(current_setting('c.waitowner')::uuid,current_setting('c.waitagent2')::uuid,'{"kind":"turn"}','wait-turn',10000000000,60)->>'reason','busy','native turn admission recognises releasable growth');
select ok((select bool_and(ok) from ledger.check_invariants()),'native ledger invariants hold after top-ups, settlement and recovery');
select * from finish();
rollback;
