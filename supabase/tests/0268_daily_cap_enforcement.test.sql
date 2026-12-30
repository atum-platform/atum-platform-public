-- 0268: the per-agent daily-cap accounting and the cloud stop.
--
-- One helper sums both ledgers (cloud admission calls and attributed Mac provider attempts) as
-- held plus settled, ceiled once on the Asia/Ho_Chi_Minh day.  The cloud per-call reserve is the
-- authority: a call admitted while committed was below the cap is allowed to cross it and finish,
-- and the next call is refused with the exact cloud-execution/1.11 body.  The cloud turn reserve
-- refuses before it mints anything, and the 0249 snapshot reads the same numbers.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir ../../scripts/cloud-file-test-fixture.sql

select set_config('d.today',(clock_timestamp() at time zone 'Asia/Ho_Chi_Minh')::date::text,true);
select set_config('d.start',((clock_timestamp() at time zone 'Asia/Ho_Chi_Minh')::date::timestamp at time zone 'Asia/Ho_Chi_Minh')::text,true);

create function pg_temp.err(p_sql text) returns text language plpgsql as $$
declare v_state text; v_msg text;
begin
  execute p_sql; return 'no error';
exception when others then
  get stacked diagnostics v_state=returned_sqlstate,v_msg=message_text;
  return v_state||':'||v_msg;
end $$;

-- A trial-backed cloud reservation the admission functions can write calls against.
create function pg_temp.cloud_res(p_owner uuid,p_agent uuid,p_ceiling bigint,p_key text)
returns uuid language plpgsql as $$
declare v_hold uuid; v_res uuid;
begin
  perform ledger.grant_promo(p_owner,p_ceiling+100000000,'cap-fixture',p_key||':fund');
  v_hold:=(ledger.hold(p_owner,p_ceiling,'usage',p_key||':hold')->>'hold')::uuid;
  insert into atum.cloud_admission_reservations(owner,agent,subject,idempotency_key,fingerprint,funding,wallet_hold,
    ceiling_micro_protons,compute_seconds,expires_at,compute_funding)
  values(p_owner,p_agent,'{"kind":"turn"}'::jsonb,p_key,md5(p_key),'wallet',v_hold,p_ceiling,60,
    clock_timestamp()+interval '1 hour','wallet') returning id into v_res;
  return v_res;
end $$;

-- A Mac turn reservation with pinned Proton conversion, plus its empty hold row.
create function pg_temp.mac_res(p_owner uuid,p_agent uuid,p_fx integer,p_markup integer,p_rates bigint,p_max_out integer)
returns uuid language plpgsql as $$
declare v_grant uuid; v_id uuid:=gen_random_uuid(); v_subject uuid:=gen_random_uuid();
begin
  insert into auth.users(id) values(v_subject);
  insert into atum_private.proton_wallets(user_id) values(v_subject);
  insert into atum.owner_managed_grants(subject_id,issued_microcredits) values(v_subject,0)
    returning id into v_grant;
  insert into atum.owner_managed_reservations(id,grant_id,subject_id,status,quoted_microcredits,access_alias,
    alias_version,provider,provider_model,provider_price_book_version,rate_cache_hit_100_picodollars,
    rate_cache_miss_100_picodollars,rate_output_100_picodollars,max_aggregate_input_tokens,
    max_aggregate_output_tokens,max_provider_calls,max_aggregate_request_bytes,expires_at,agent_principal)
  values(v_id,v_grant,v_subject,'dispatched',1000,'nhat-thuc','test','deepseek','m','test',p_rates,p_rates,p_rates,
    1000000,p_max_out,5,400000,clock_timestamp()+interval '1 hour',p_agent);
  insert into atum_private.proton_usage_holds(reservation_id,user_id,usd_vnd_rate,markup_bps,pricing_version,held_protons)
    values(v_id,v_subject,p_fx,p_markup,1,0);
  return v_id;
end $$;

-- A real 0269 gateway hold: the shipping Matrix Mac attribution path. `mac_res` above
-- remains only as the legacy owner-managed fixture that 0269 deliberately no longer counts.
create function pg_temp.mac_hold(p_owner uuid,p_agent uuid,p_amount bigint,p_key text)
returns uuid language plpgsql as $$
begin
  perform ledger.grant_promo(p_owner,p_amount*2,'test-wallet',p_key||':grant');
  return (atum.matrix_model_hold(p_owner,p_agent,p_amount,p_key)->>'hold')::uuid;
end $$;

-- ── The helper: cloud settled and held are separate components, ceiled once ─────────────────────
select set_config('d.agent',current_setting('f.agent'),true);
select set_config('d.owner',current_setting('f.owner'),true);
select set_config('d.res',(select id::text from atum.cloud_admission_reservations
  where owner=current_setting('d.owner')::uuid and agent=current_setting('d.agent')::uuid order by created_at limit 1),true);
insert into atum_private.matrix_model_destination_state(owner,agent,revision,daily_protons)
  values(current_setting('d.owner')::uuid,current_setting('d.agent')::uuid,1,1000);

insert into atum.cloud_admission_model_calls(reservation,request_key,alias,ceiling_micro_protons,charged_micro_protons)
  values(current_setting('d.res')::uuid,'spend-1','default',900000000,799000001);
select is(atum_private.matrix_model_daily_spend(current_setting('d.agent')::uuid,current_setting('d.today')::date)->>'usedProtons',
  '800','a settled cloud charge is ceiled once: 799.000001 Protons is 800');
select is((atum_private.matrix_model_daily_spend(current_setting('d.agent')::uuid,current_setting('d.today')::date)->>'cloudHeldMicroProtons')::numeric::bigint,
  0::bigint,'a charged call holds nothing');

insert into atum.cloud_admission_model_calls(reservation,request_key,alias,ceiling_micro_protons)
  values(current_setting('d.res')::uuid,'spend-held','default',500000000);
select is((atum_private.matrix_model_daily_spend(current_setting('d.agent')::uuid,current_setting('d.today')::date)->>'heldMicroProtons')::numeric::bigint,
  500000000::bigint,'an uncharged call holds its full remaining ceiling');
select is((atum_private.matrix_model_daily_spend(current_setting('d.agent')::uuid,current_setting('d.today')::date)->>'usedProtons')::bigint,
  1300::bigint,'settled 799.000001 plus held 500 is 1,300 after one ceiling');
update atum.cloud_admission_model_calls set charged_micro_protons=300000000
  where reservation=current_setting('d.res')::uuid and request_key='spend-held';
select is((atum_private.matrix_model_daily_spend(current_setting('d.agent')::uuid,current_setting('d.today')::date)->>'usedProtons')::bigint,
  1100::bigint,'settling at 300 replaces the 500 hold: 1,099.000001 is 1,100');

-- ── Mac attempts: authorized is held, completed is settled, and the turn quote is not spend ─────
select set_config('m.owner',(select atum.matrix_resolve_principal('https://authority.test/','MAC-AGENT-268')->>'principal'),true);
select set_config('m.agent',atum.matrix_assign_agent(current_setting('m.owner')::uuid,'https://authority.test/','mac-agent-268','@mac-268:authority.test')::text,true);
select set_config('m.hold',pg_temp.mac_hold(current_setting('m.owner')::uuid,current_setting('m.agent')::uuid,
  5196000000,'268:m-hold')::text,true);
-- estimate = ((1000+4096)*10000 + 100*10000 + 9999)/10000 = 5196 microcredits; at 100000x markup
-- 1 microcredit is 1 Proton, so the hold is 5,196 Protons.
select is((atum_private.matrix_model_daily_spend(current_setting('m.agent')::uuid,current_setting('d.today')::date)->>'macHeldMicroProtons')::numeric::bigint,
  5196000000::bigint,'an authorized Mac attempt holds its estimated cost converted by the pinned rate');
select ledger.settle_usage(current_setting('m.hold')::uuid,1100000000,'268:m-settle');
select is((atum_private.matrix_model_daily_spend(current_setting('m.agent')::uuid,current_setting('d.today')::date)->>'macSettledMicroProtons')::numeric::bigint,
  1100000000::bigint,'a completed Mac attempt settles at its actual token cost');
select is((atum_private.matrix_model_daily_spend(current_setting('m.agent')::uuid,current_setting('d.today')::date)->>'macHeldMicroProtons')::numeric::bigint,
  0::bigint,'completion releases the estimate hold');
select is((atum_private.matrix_model_daily_spend(current_setting('m.agent')::uuid,current_setting('d.today')::date)->>'usedProtons')::bigint,
  1100::bigint,'the Mac settled spend is 1,100 Protons; the turn quote was never counted');
select set_config('m.release',pg_temp.mac_hold(current_setting('m.owner')::uuid,current_setting('m.agent')::uuid,
  500000000,'268:m-release')::text,true);
select ledger.release(current_setting('m.release')::uuid,'268:m-release-life');
select is((atum_private.matrix_model_daily_spend(current_setting('m.agent')::uuid,current_setting('d.today')::date)->>'usedProtons')::bigint,
  1100::bigint,'a released Mac hold is neither held nor settled');

-- Ceiling is applied once over the combined total: 0.5 cloud + 0.486 Mac is 1, not 2.
select set_config('c.owner',(select atum.matrix_resolve_principal('https://authority.test/','CEIL-ONCE-268')->>'principal'),true);
select set_config('c.agent',atum.matrix_assign_agent(current_setting('c.owner')::uuid,'https://authority.test/','ceil-once-268','@ceil-268:authority.test')::text,true);
select set_config('c.res',pg_temp.cloud_res(current_setting('c.owner')::uuid,current_setting('c.agent')::uuid,10000000,'ceil-cloud')::text,true);
select set_config('c.mac',pg_temp.mac_hold(current_setting('c.owner')::uuid,current_setting('c.agent')::uuid,
  486000,'268:c-hold')::text,true);
insert into atum.cloud_admission_model_calls(reservation,request_key,alias,ceiling_micro_protons,charged_micro_protons,created_at)
  values(current_setting('c.res')::uuid,'ceil-1','default',1000000,500000,current_setting('d.start')::timestamptz);
select ledger.settle_usage(current_setting('c.mac')::uuid,486000,'268:c-settle');
-- 486,000 micro-Protons = 0.486 Protons. Combined with 0.5 cloud, 0.986 is one Proton.
select is((atum_private.matrix_model_daily_spend(current_setting('c.agent')::uuid,current_setting('d.today')::date)->>'usedProtons')::bigint,
  1::bigint,'the combined committed total is ceiled once, not per ledger');

-- ── Attribution: only this agent and only attributed Mac rows, and no other agent's spend ───────
select set_config('x.owner',(select atum.matrix_resolve_principal('https://authority.test/','OTHER-AGENT-268')->>'principal'),true);
select set_config('x.agent',atum.matrix_assign_agent(current_setting('x.owner')::uuid,'https://authority.test/','other-agent-268','@other-268:authority.test')::text,true);
select set_config('x.res',pg_temp.cloud_res(current_setting('x.owner')::uuid,current_setting('x.agent')::uuid,10000000,'other-cloud')::text,true);
select set_config('x.mac',pg_temp.mac_hold(current_setting('x.owner')::uuid,current_setting('x.agent')::uuid,
  2000000000,'268:x-hold')::text,true);
insert into atum.cloud_admission_model_calls(reservation,request_key,alias,ceiling_micro_protons,charged_micro_protons,created_at)
  values(current_setting('x.res')::uuid,'other-1','default',10000000,7000000,current_setting('d.start')::timestamptz);
select ledger.settle_usage(current_setting('x.mac')::uuid,2000000000,'268:x-settle');
select is((atum_private.matrix_model_daily_spend(current_setting('c.agent')::uuid,current_setting('d.today')::date)->>'usedProtons')::bigint,
  1::bigint,'another agent''s cloud and Mac spend is not counted');
select is((atum_private.matrix_model_daily_spend(current_setting('x.agent')::uuid,current_setting('d.today')::date)->>'usedProtons')::bigint,
  2007::bigint,'the other agent sees its own cloud (7) and Mac (2,000) spend');
-- The legacy owner-managed path is dead under 0269: neither its nullable attribution nor
-- a legacy row that still names the agent is counted, and the inert column is never adopted.
create temporary table legacy as select pg_temp.mac_res(current_setting('m.owner')::uuid,null,100000,100000,10000,100) id;
insert into atum.owner_managed_provider_attempts(reservation_id,call_index,request_bytes,status,created_at)
  values((select id from legacy),1,1000,'authorized',current_setting('d.start')::timestamptz);
select is((atum_private.matrix_model_daily_spend(current_setting('x.agent')::uuid,current_setting('d.today')::date)->>'usedProtons')::bigint,
  2007::bigint,'a Mac reservation without an agent principal is uncounted, never guessed');
create temporary table legacy_attributed as select pg_temp.mac_res(current_setting('x.owner')::uuid,
  current_setting('x.agent')::uuid,100000,100000,10000,100) id;
insert into atum.owner_managed_provider_attempts(reservation_id,call_index,request_bytes,status,created_at)
  values((select id from legacy_attributed),1,1000,'authorized',current_setting('d.start')::timestamptz);
select is((atum_private.matrix_model_daily_spend(current_setting('x.agent')::uuid,current_setting('d.today')::date)->>'usedProtons')::bigint,
  2007::bigint,'a legacy owner-managed attempt with the inert agent_principal is uncounted too');

-- ── Exactly at Asia/Ho_Chi_Minh midnight ────────────────────────────────────────────────────────
select is(to_char((current_setting('d.start')::timestamptz at time zone 'UTC'),'YYYY-MM-DD HH24:MI:SS.US'),
  to_char((current_setting('d.today')::date-1)::timestamp + interval '17 hours','YYYY-MM-DD HH24:MI:SS.US'),
  'the HCM day starts at 17:00:00.000000 UTC');
select is(to_char(((current_setting('d.start')::timestamptz-interval '1 microsecond') at time zone 'UTC'),'YYYY-MM-DD HH24:MI:SS.US'),
  to_char((current_setting('d.today')::date-1)::timestamp + interval '16 hours 59 minutes 59.999999 seconds','YYYY-MM-DD HH24:MI:SS.US'),
  'one microsecond before is 16:59:59.999999 UTC');
select set_config('b.owner',(select atum.matrix_resolve_principal('https://authority.test/','BOUNDARY-268')->>'principal'),true);
select set_config('b.agent',atum.matrix_assign_agent(current_setting('b.owner')::uuid,'https://authority.test/','boundary-268','@boundary-268:authority.test')::text,true);
select set_config('b.res',pg_temp.cloud_res(current_setting('b.owner')::uuid,current_setting('b.agent')::uuid,10000000,'boundary-cloud')::text,true);
insert into atum.cloud_admission_model_calls(reservation,request_key,alias,ceiling_micro_protons,charged_micro_protons,created_at) values
  (current_setting('b.res')::uuid,'b-0','default',1000000,1000000,current_setting('d.start')::timestamptz),
  (current_setting('b.res')::uuid,'b-1','default',4000000,4000000,current_setting('d.start')::timestamptz-interval '1 microsecond');
select is((atum_private.matrix_model_daily_spend(current_setting('b.agent')::uuid,current_setting('d.today')::date)->>'usedProtons')::bigint,
  1::bigint,'a call exactly at 00:00 HCM belongs to the new day');
select is((atum_private.matrix_model_daily_spend(current_setting('b.agent')::uuid,current_setting('d.today')::date-1)->>'usedProtons')::bigint,
  4::bigint,'a call one microsecond before belongs to the previous day');

-- ── The cloud per-call authority: crossing call allowed, the next refused ───────────────────────
select set_config('a.owner',(select atum.matrix_resolve_principal('https://authority.test/','ADMIT-AGENT-268')->>'principal'),true);
select set_config('a.agent',atum.matrix_assign_agent(current_setting('a.owner')::uuid,'https://authority.test/','admit-agent-268','@admit-268:authority.test')::text,true);
select atum.cloud_trial_decide(current_setting('a.owner')::uuid,gen_random_uuid(),'accept',161,1);
select set_config('a.res1',(atum.cloud_admission_reserve(current_setting('a.owner')::uuid,current_setting('a.agent')::uuid,
  '{"kind":"turn","roomId":"!warm:authority.test","eventId":"$warm"}'::jsonb,'warm-a',600,30)->>'reservationId'),true);
select set_config('a.res2',pg_temp.cloud_res(current_setting('a.owner')::uuid,current_setting('a.agent')::uuid,10000000000,'admit-2')::text,true);
insert into atum_private.matrix_model_destination_state(owner,agent,revision,daily_protons)
  values(current_setting('a.owner')::uuid,current_setting('a.agent')::uuid,1,1000);
insert into atum.cloud_admission_model_calls(reservation,request_key,alias,ceiling_micro_protons,charged_micro_protons)
  values(current_setting('a.res1')::uuid,'a-settled','default',999000000,999000000);

select set_config('a.cross',(atum.cloud_admission_model_reserve(current_setting('a.res2')::uuid,'a-cross','default',2000000))::text,true);
select is((current_setting('a.cross')::jsonb)->>'state','reserved',
  'a call admitted at 999 of 1,000 Protons is allowed to cross the cap');
select is((atum_private.matrix_model_daily_spend(current_setting('a.agent')::uuid,current_setting('d.today')::date)->>'usedProtons')::bigint,
  1001::bigint,'the crossing call''s ceiling is now held: committed is 1,001');

select is(atum.cloud_admission_model_reserve(current_setting('a.res2')::uuid,'a-refused','default',1000000) - 'admission',
  jsonb_build_object('state','denied','reason','daily_cap_exhausted',
    'cap',jsonb_build_object('dailyProtons',1000,'timeZone','Asia/Ho_Chi_Minh','warningPercent',80,'counts','atum_billed_only'),
    'spend',jsonb_build_object('day',current_setting('d.today'),'usedProtons',1001)),
  'the next call is refused with the exact cloud-execution/1.11 body');
select is((select count(*)::integer from atum.cloud_admission_model_calls
  where reservation=current_setting('a.res2')::uuid and request_key='a-refused'),0,
  'a refused call inserts no call row');
select is((select count(*)::integer from atum.cloud_admission_denials where idempotency_key like '%a-refused%'),0,
  'a daily-cap refusal is not stored as a denial');
select ok(((atum.cloud_admission_model_reserve(current_setting('a.res2')::uuid,'a-refused-2','default',1000000)->'spend'->>'usedProtons')::bigint
    >= (1000)::bigint),'a refusal always names usedProtons at or above the cap (the 1.11 invariant)');

-- Mid-day edits: a raise admits, a lower refuses, cap 0 never refuses, and spend is unchanged.
update atum_private.matrix_model_destination_state set daily_protons=1002,revision=2
  where owner=current_setting('a.owner')::uuid and agent=current_setting('a.agent')::uuid;
select is((atum.cloud_admission_model_reserve(current_setting('a.res2')::uuid,'a-raised','default',1000000)->>'state'),'reserved',
  'raising the cap above committed admits the next call');
update atum_private.matrix_model_destination_state set daily_protons=999,revision=3
  where owner=current_setting('a.owner')::uuid and agent=current_setting('a.agent')::uuid;
select is((atum.cloud_admission_model_reserve(current_setting('a.res2')::uuid,'a-lowered','default',1000000)->>'reason'),'daily_cap_exhausted',
  'lowering the cap below committed refuses the next call immediately');
select is((atum_private.matrix_model_daily_spend(current_setting('a.agent')::uuid,current_setting('d.today')::date)->>'usedProtons')::bigint,
  1002::bigint,'a cap edit never resets or changes spend');
update atum_private.matrix_model_destination_state set daily_protons=0,revision=4
  where owner=current_setting('a.owner')::uuid and agent=current_setting('a.agent')::uuid;
select is((atum.cloud_admission_model_reserve(current_setting('a.res2')::uuid,'a-zero','default',1000000)->>'state'),'reserved',
  'cap 0 is uncapped and admits even far above the former cap');

-- ── The cloud turn early check: refuse before minting, never store, raising admits ──────────────
update atum_private.matrix_model_destination_state set daily_protons=1000,revision=5
  where owner=current_setting('a.owner')::uuid and agent=current_setting('a.agent')::uuid;
-- Close the two synthetic reservations so only the agent-day cap, not the agent concurrency
-- bound, is what the turn check meets.  Their calls remain in the day's ledger.
update atum.cloud_admission_reservations set state='settled',settled_at=clock_timestamp(),
  settled_model_micro_protons=999000000,settled_compute_seconds=0,settlement_key='synthetic',
  settlement_fingerprint='synthetic',settlement_result='{}'::jsonb
  where id=current_setting('a.res1')::uuid;
update atum.cloud_admission_reservations set state='settled',settled_at=clock_timestamp(),
  settled_model_micro_protons=0,settled_compute_seconds=0,settlement_key='synthetic-2',
  settlement_fingerprint='synthetic-2',settlement_result='{}'::jsonb
  where id=current_setting('a.res2')::uuid;
-- committed is now far above 1,000.
select is(atum.cloud_admission_reserve(current_setting('a.owner')::uuid,current_setting('a.agent')::uuid,
    '{"kind":"turn","roomId":"!cap:authority.test","eventId":"$turn-cap"}'::jsonb,'turn-cap:one',600,30),
  jsonb_build_object('state','denied','reason','daily_cap_exhausted',
    'cap',jsonb_build_object('dailyProtons',1000,'timeZone','Asia/Ho_Chi_Minh','warningPercent',80,'counts','atum_billed_only'),
    'spend',jsonb_build_object('day',current_setting('d.today'),'usedProtons',
      (atum_private.matrix_model_daily_spend(current_setting('a.agent')::uuid,current_setting('d.today')::date)->>'usedProtons')::bigint)),
  'the turn early check refuses with the same 1.11 facts');
select is((select count(*)::integer from atum.cloud_admission_reservations where idempotency_key='turn-cap:one'),0,
  'a refused turn mints no reservation');
select is((select count(*)::integer from atum.cloud_admission_denials where idempotency_key='turn-cap:one'),0,
  'a refused turn is not a stored denial');
update atum_private.matrix_model_destination_state set daily_protons=100000,revision=6
  where owner=current_setting('a.owner')::uuid and agent=current_setting('a.agent')::uuid;
select is((atum.cloud_admission_reserve(current_setting('a.owner')::uuid,current_setting('a.agent')::uuid,
    '{"kind":"turn","roomId":"!cap:authority.test","eventId":"$turn-cap"}'::jsonb,'turn-cap:one',600,30)->>'state'),
  'reserved','after a cap raise the same turn key is admitted, so the refusal was never permanent');
-- Cap 0 with millions of Protons of spend is admitted and never refused.
select set_config('z.owner',(select atum.matrix_resolve_principal('https://authority.test/','ZERO-AGENT-268')->>'principal'),true);
select set_config('z.agent',atum.matrix_assign_agent(current_setting('z.owner')::uuid,'https://authority.test/','zero-agent-268','@zero-268:authority.test')::text,true);
select atum.cloud_trial_decide(current_setting('z.owner')::uuid,gen_random_uuid(),'accept',161,1);
select set_config('z.res',pg_temp.cloud_res(current_setting('z.owner')::uuid,current_setting('z.agent')::uuid,9000000000,'zero-cloud')::text,true);
insert into atum_private.matrix_model_destination_state(owner,agent,revision,daily_protons)
  values(current_setting('z.owner')::uuid,current_setting('z.agent')::uuid,1,0);
insert into atum.cloud_admission_model_calls(reservation,request_key,alias,ceiling_micro_protons,charged_micro_protons)
  values(current_setting('z.res')::uuid,'z-1','default',9000000000,9000000000);
update atum.cloud_admission_reservations set state='settled',settled_at=clock_timestamp(),
  settled_model_micro_protons=9000000000,settled_compute_seconds=0,settlement_key='synthetic-zero',
  settlement_fingerprint='synthetic-zero',settlement_result='{}'::jsonb
  where id=current_setting('z.res')::uuid;
select is((atum.cloud_admission_reserve(current_setting('z.owner')::uuid,current_setting('z.agent')::uuid,
    '{"kind":"turn","roomId":"!cap:authority.test","eventId":"$turn-zero"}'::jsonb,'turn-cap:zero',600,30)->>'state'),
  'reserved','cap 0 admits a turn with millions of Protons of spend and never refuses');
select is(atum_private.matrix_model_daily_cap_refusal(current_setting('z.owner')::uuid,
    current_setting('z.agent')::uuid,current_setting('d.today')::date),null::jsonb,
  'cap 0 short-circuits the refusal and can never produce the 1.11 body');

-- ── The 0249 snapshot reads the helper, so cloud and Mac spend both move it ─────────────────────
select set_config('s.owner',(select atum.matrix_resolve_principal('https://authority.test/','SNAP-AGENT-268')->>'principal'),true);
select set_config('s.agent',atum.matrix_assign_agent(current_setting('s.owner')::uuid,'https://authority.test/','snap-agent-268','@snap-268:authority.test')::text,true);
select set_config('s.res',pg_temp.cloud_res(current_setting('s.owner')::uuid,current_setting('s.agent')::uuid,10000000,'snap-cloud')::text,true);
insert into atum_private.matrix_model_destination_state(owner,agent,revision,daily_protons)
  values(current_setting('s.owner')::uuid,current_setting('s.agent')::uuid,1,1000);
insert into atum.cloud_admission_model_calls(reservation,request_key,alias,ceiling_micro_protons,charged_micro_protons)
  values(current_setting('s.res')::uuid,'s-1','default',400000000,400000000);
select is((atum_private.matrix_model_destination_snapshot(current_setting('s.owner')::uuid,current_setting('s.agent')::uuid)->'spend'->>'usedProtons')::bigint,
  400::bigint,'the snapshot counts cloud spend');
select set_config('s.mac',pg_temp.mac_hold(current_setting('s.owner')::uuid,current_setting('s.agent')::uuid,
  200000000,'268:s-hold')::text,true);
select ledger.settle_usage(current_setting('s.mac')::uuid,200000000,'268:s-settle');
select is((atum_private.matrix_model_destination_snapshot(current_setting('s.owner')::uuid,current_setting('s.agent')::uuid)->'spend'->>'usedProtons')::bigint,
  600::bigint,'the snapshot adds attributed Mac spend: 400 cloud + 200 Mac');
select is(atum_private.matrix_model_destination_snapshot(current_setting('s.owner')::uuid,current_setting('s.agent')::uuid)->'spend'->>'state',
  'normal','600 of 1,000 is below 80 percent');
update atum_private.matrix_model_destination_state set daily_protons=600,revision=2
  where owner=current_setting('s.owner')::uuid and agent=current_setting('s.agent')::uuid;
select is(atum_private.matrix_model_destination_snapshot(current_setting('s.owner')::uuid,current_setting('s.agent')::uuid)->'spend'->>'state',
  'exhausted','the snapshot state agrees with the admission authority at the cap');
select ok((atum_private.matrix_model_destination_snapshot(current_setting('s.owner')::uuid,current_setting('s.agent')::uuid)->'spend'->>'usedProtons')::bigint
    >= (atum_private.matrix_model_destination_snapshot(current_setting('s.owner')::uuid,current_setting('s.agent')::uuid)->'dailyCap'->>'dailyProtons')::bigint,
  'the model-choice/1.3 invariant holds: exhausted implies spend >= cap');

-- ── The helper's shape and privacy ──────────────────────────────────────────────────────────────
select is((select array_agg(k order by k) from jsonb_object_keys(
    atum_private.matrix_model_daily_spend(current_setting('a.agent')::uuid,current_setting('d.today')::date)) k),
  array['cloudHeldMicroProtons','cloudSettledMicroProtons','committedMicroProtons','day','heldMicroProtons',
    'macHeldMicroProtons','macSettledMicroProtons','settledMicroProtons','usedProtons'],
  'the helper returns exactly the four components and their totals');
select ok(not has_function_privilege('service_role','atum_private.matrix_model_daily_spend(uuid,date)','EXECUTE')
    and not has_function_privilege('authenticated','atum_private.matrix_model_daily_cap(uuid,uuid)','EXECUTE')
    and not has_function_privilege('service_role','atum_private.matrix_model_daily_cap_refusal(uuid,uuid,date)','EXECUTE'),
  'the daily-spend, cap and refusal helpers are private');
select ok(exists(select 1 from information_schema.columns where table_schema='atum'
    and table_name='owner_managed_reservations' and column_name='agent_principal' and is_nullable='YES'),
  'the Mac attribution column is nullable for legacy rows');

select * from finish();
rollback;
