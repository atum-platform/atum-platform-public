-- 0269: the Matrix Mac half of the per-agent daily cap.
--
-- The shipping Matrix Mac sends the person's MAS bearer to the gateway; the gateway resolves the
-- bearer to a Matrix human principal O and calls `atum.matrix_model_hold(O, A, amount, key)` with
-- the claimed agent A.  The function verifies `matrix_agents.owner = O and principal = A` (never a
-- Supabase user), takes the same per-agent/day advisory lock as the cloud, re-reads the cap, holds
-- on O's real Proton ledger and records the attribution beside the hold.  The daily-spend helper
-- then sums cloud commits plus those attributed ledger holds: open amount, settled charged,
-- released zero, ceiled once.  The legacy 0268 owner-managed attribution column is inert.
--
-- Identities are generated from distinct issuer/subject pairs and asserted pairwise distinct:
-- S (a Supabase auth user, never an owner), O (Matrix human), A (O's default agent), A2 (O's
-- second agent), X (attacker human), AX (X's agent), H (a human that is not an agent), Z (a
-- random unregistered uuid), and a separate control human O2.  Nothing relies on auth.uid() being
-- equal to a principal.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
-- The fixture owns its dispatch singleton; preserve any populated policy on rollback.
delete from atum_private.cloud_dispatch_policy;
\ir ../../scripts/cloud-file-test-fixture.sql

select set_config('d.today',(clock_timestamp() at time zone 'Asia/Ho_Chi_Minh')::date::text,true);
select set_config('d.start',((clock_timestamp() at time zone 'Asia/Ho_Chi_Minh')::date::timestamp
  at time zone 'Asia/Ho_Chi_Minh')::text,true);

create function pg_temp.err(p_sql text) returns text language plpgsql as $$
declare v_state text; v_msg text;
begin
  execute p_sql; return 'no error';
exception when others then
  get stacked diagnostics v_state=returned_sqlstate,v_msg=message_text;
  return v_state||':'||v_msg;
end $$;

-- The 1.11 refusal DETAIL (the gateway envelope's facts), or null when the call was admitted.
create function pg_temp.refusal(p_sql text) returns jsonb language plpgsql as $$
declare v_detail text;
begin
  execute p_sql; return null;
exception when others then
  if sqlerrm <> 'daily_cap_exhausted' then raise; end if;
  get stacked diagnostics v_detail=pg_exception_detail;
  return v_detail::jsonb;
end $$;

create function pg_temp.human(p_subject text) returns uuid language sql as $$
  select (atum.matrix_resolve_principal('https://mac-cap-269.test/',p_subject)->>'principal')::uuid
$$;

create function pg_temp.default_agent(p_owner uuid,p_subject text) returns uuid language sql as $$
  select atum.matrix_assign_agent(p_owner,'https://mac-cap-269.test/',p_subject,'@'||p_subject||':mac-cap-269.test')
$$;

create function pg_temp.grant(p_owner uuid,p_amount bigint,p_key text) returns jsonb language sql as $$
  select ledger.grant_promo(p_owner,p_amount,'test-wallet',p_key)
$$;

-- A second agent for O: the default agent must exist first, then the create/finish pair binds one
-- reserved MAS account.
create function pg_temp.second_agent(p_owner uuid,p_request uuid,p_name text) returns uuid language plpgsql as $$
declare v_username text; v_result jsonb;
begin
  v_result := atum.matrix_agent_create_begin(p_owner,p_request,p_name);
  if v_result->>'state' <> 'create' then raise exception 'unexpected create state %',v_result; end if;
  v_username := v_result->>'username';
  return (atum.matrix_agent_create_finish(p_owner,p_request,'https://mac-cap-269.test/',v_username,
    '@'||v_username||':mac-cap-269.test')->'agent'->>'principal')::uuid;
end $$;

-- A cloud reservation and one settled call for the same agent, so both ledgers combine.
create function pg_temp.cloud_spend(p_owner uuid,p_agent uuid,p_key text,p_charged bigint)
returns void language plpgsql as $$
declare v_res uuid; v_hold uuid;
begin
  perform ledger.grant_promo(p_owner,p_charged,'cap-fixture',p_key||':fund');
  v_hold:=(ledger.hold(p_owner,p_charged,'usage',p_key||':hold')->>'hold')::uuid;
  insert into atum.cloud_admission_reservations(owner,agent,subject,idempotency_key,fingerprint,funding,wallet_hold,
    ceiling_micro_protons,compute_seconds,expires_at,compute_funding)
  values(p_owner,p_agent,'{"kind":"turn"}'::jsonb,p_key,md5(p_key),'wallet',v_hold,p_charged,60,
    clock_timestamp()+interval '1 hour','wallet')
  returning id into v_res;
  insert into atum.cloud_admission_model_calls(reservation,request_key,alias,ceiling_micro_protons,charged_micro_protons)
    values(v_res,p_key||':call',coalesce(nullif(current_setting('test.model_alias',true),''),'default'),p_charged,p_charged);
end $$;

create function pg_temp.hold_of(p_result jsonb) returns uuid language sql immutable as $$
  select (p_result->>'hold')::uuid
$$;

create function pg_temp.attribution(p_hold uuid) returns jsonb language sql as $$
  select jsonb_build_object('owner',owner,'agent',agent,'request_key',request_key)
  from atum_private.matrix_model_usage_attributions where hold=p_hold
$$;

-- ── Distinct identities, never an auth.uid() coincidence ────────────────────────────────────────
select set_config('id.s','26900000-0000-4000-8000-000000000010',true);
insert into auth.users(id) values(current_setting('id.s')::uuid);
select set_config('id.o',pg_temp.human('OWNER')::text,true);
select set_config('id.o2',pg_temp.human('CONTROL')::text,true);
select set_config('id.x',pg_temp.human('ATTACKER')::text,true);
select set_config('id.h',pg_temp.human('HUMAN-NOT-AGENT')::text,true);
select set_config('id.z',gen_random_uuid()::text,true);
select set_config('id.a',pg_temp.default_agent(current_setting('id.o')::uuid,'agent-a')::text,true);
select set_config('id.ax',pg_temp.default_agent(current_setting('id.x')::uuid,'agent-ax')::text,true);
select set_config('id.a2',pg_temp.second_agent(current_setting('id.o')::uuid,
  '26900000-0000-4000-8000-0000000000a2','Second Agent')::text,true);
select is((select count(distinct v) from unnest(array[
    current_setting('id.s'),current_setting('id.o'),current_setting('id.a'),current_setting('id.a2'),
    current_setting('id.x'),current_setting('id.ax'),current_setting('id.h'),current_setting('id.z'),
    current_setting('id.o2')]) v),9::bigint,
  'S, O, A, A2, X, AX, H, Z and the control O2 are nine distinct identities');
select ok(not exists(select 1 from atum.principal_identities where principal=current_setting('id.s')::uuid),
  'the Supabase user S is not a Matrix principal at all');

select pg_temp.grant(current_setting('id.o')::uuid,1000000000,'269:grant-o');
select pg_temp.grant(current_setting('id.o2')::uuid,1000000000,'269:grant-o2');
select pg_temp.grant(current_setting('id.x')::uuid,1000000000,'269:grant-x');

-- ── Admission, attribution and the unchanged wallet lifecycle ───────────────────────────────────
select set_config('t.hold',atum.matrix_model_hold(current_setting('id.o')::uuid,
  current_setting('id.a')::uuid,2000000,'269:admit')::text,true);
select set_config('t.hold_id',pg_temp.hold_of(current_setting('t.hold')::jsonb)::text,true);
select is(pg_temp.attribution(current_setting('t.hold_id')::uuid),
  jsonb_build_object('owner',current_setting('id.o')::uuid,'agent',current_setting('id.a')::uuid,
    'request_key','269:admit'),
  'one attribution names the gateway owner, the claimed agent and the request key');
select is((select amount from ledger.holds where id=current_setting('t.hold_id')::uuid),2000000::bigint,
  'the ledger hold keeps the requested worst-case amount');
select is((select state from ledger.holds where id=current_setting('t.hold_id')::uuid),'open',
  'the gateways hold is the ordinary open usage hold');
select ledger.hold(current_setting('id.o2')::uuid,2000000,'usage','269:control-hold');
select is(ledger.balances(current_setting('id.o')::uuid),ledger.balances(current_setting('id.o2')::uuid),
  'the same inputs leave exactly the balances a direct ledger.hold leaves');
select is(atum_private.matrix_model_daily_spend(current_setting('id.a')::uuid,current_setting('d.today')::date)->>'macHeldMicroProtons',
  '2000000','an open attributed hold is counted at its amount');
select is(atum_private.matrix_model_daily_spend(current_setting('id.a')::uuid,current_setting('d.today')::date)->>'usedProtons',
  '2','the open hold is two Protons');

-- A lost-response replay is the same hold, never a second hold or attribution.
select set_config('t.replay',atum.matrix_model_hold(current_setting('id.o')::uuid,
  current_setting('id.a')::uuid,2000000,'269:admit')::text,true);
select is(current_setting('t.replay')::jsonb->>'hold',current_setting('t.hold')::jsonb->>'hold',
  'a lost-response replay returns the stored hold');
select is((select count(*)::integer from ledger.holds where principal=current_setting('id.o')::uuid),1,
  'a replay creates no second ledger hold');
select is((select count(*)::integer from atum_private.matrix_model_usage_attributions
  where owner=current_setting('id.o')::uuid and request_key='269:admit'),1,
  'a replay creates no second attribution');

-- The replay is bound to the same agent and amount; neither can silently move the hold.
select is(pg_temp.err(format('select atum.matrix_model_hold(%L,%L,%L,%L)',
    current_setting('id.o'),current_setting('id.a2'),2000000,'269:admit')),
  'P0001:matrix_hold_conflict',
  'a replay under a different agent is a conflict, never A2 attribution');
select is(pg_temp.err(format('select atum.matrix_model_hold(%L,%L,%L,%L)',
    current_setting('id.o'),current_setting('id.a'),3000000,'269:admit')),
  'P0001:matrix_hold_conflict',
  'a replay under a different amount is a conflict, never a silent re-hold');
select is((select count(*)::integer from atum_private.matrix_model_usage_attributions
  where owner=current_setting('id.o')::uuid),1,
  'the conflicting replays add no attribution');
select is((select count(*)::integer from atum_private.matrix_model_usage_attributions
  where agent=current_setting('id.a2')::uuid),0,
  'the conflicting agent replay never attributes A''s hold to A2');

-- A pre-existing unattributed ledger hold is never adopted, and it never counts against a cap.
select set_config('t.plain',ledger.hold(current_setting('id.o')::uuid,1000000,'usage','269:plain')::text,true);
select is(pg_temp.err(format('select atum.matrix_model_hold(%L,%L,%L,%L)',
    current_setting('id.o'),current_setting('id.a'),1000000,'269:plain')),
  'P0001:matrix_hold_conflict',
  'a pre-existing unattributed hold under the key is refused, never attributed');
select is((select count(*)::integer from atum_private.matrix_model_usage_attributions
  where hold=pg_temp.hold_of(current_setting('t.plain')::jsonb)),0,
  'the pre-existing plain hold keeps no attribution');
select is(atum_private.matrix_model_daily_spend(current_setting('id.a')::uuid,current_setting('d.today')::date)->>'usedProtons',
  '2','the unattributed plain hold does not move the agent''s cap');
select is(pg_temp.err(format('select atum.matrix_model_hold(%L,%L,%L,%L)',
    current_setting('id.x'),current_setting('id.ax'),1000000,'269:admit')),
  'P0001:matrix_hold_conflict',
  'another owner cannot replay this ledger key as its own agent');

-- ── Ownership: only the authenticated owner's own agent, never S, H or a foreign agent ─────────
select set_config('t.o_balance',ledger.balances(current_setting('id.o')::uuid)::text,true);
select set_config('t.x_balance',ledger.balances(current_setting('id.x')::uuid)::text,true);
select is(pg_temp.err(format('select atum.matrix_model_hold(%L,%L,%L,%L)',
    current_setting('id.x'),current_setting('id.a'),1000000,'269:foreign-agent')),
  '42501:matrix_denied',
  'another owner naming A is refused by the matrix_agents ownership test');
select is(pg_temp.err(format('select atum.matrix_model_hold(%L,%L,%L,%L)',
    current_setting('id.o'),current_setting('id.h'),1000000,'269:human')),
  '42501:matrix_denied','a human principal that owns no agent is refused');
select is(pg_temp.err(format('select atum.matrix_model_hold(%L,%L,%L,%L)',
    current_setting('id.o'),current_setting('id.z'),1000000,'269:random')),
  '42501:matrix_denied','an unregistered random uuid is refused');
select is(pg_temp.err(format('select atum.matrix_model_hold(%L,%L,%L,%L)',
    current_setting('id.o'),current_setting('id.o'),1000000,'269:owner-as-agent')),
  '42501:matrix_denied','the owner cannot claim itself as its own agent');
select is(pg_temp.err(format('select atum.matrix_model_hold(%L,%L,%L,%L)',
    current_setting('id.s'),current_setting('id.a'),1000000,'269:supabase-owner')),
  '42501:matrix_denied','the Supabase user S can never be an owner for A');
select is(pg_temp.err(format('select atum.matrix_model_hold(%L,%L,%L,%L)',
    current_setting('id.s'),current_setting('id.s'),1000000,'269:supabase-self')),
  '42501:matrix_denied','the Supabase user S can never be an owner for itself');
select is((select count(*)::integer from ledger.operations
  where kind='hold' and idempotency_key in ('269:foreign-agent','269:human','269:random',
    '269:owner-as-agent','269:supabase-owner','269:supabase-self')),0,
  'every refused identity leaves no ledger hold');
select is(ledger.balances(current_setting('id.o')::uuid)::text,current_setting('t.o_balance'),
  'O''s funds are unchanged by the foreign claims');
select is(ledger.balances(current_setting('id.x')::uuid)::text,current_setting('t.x_balance'),
  'X''s funds are unchanged by its refused claim');
select is(atum_private.matrix_model_daily_spend(current_setting('id.a')::uuid,current_setting('d.today')::date)->>'usedProtons',
  '2','A''s committed spend is unchanged by the foreign claims');

select set_config('t.ax',atum.matrix_model_hold(current_setting('id.x')::uuid,
  current_setting('id.ax')::uuid,1000000,'269:ax')::text,true);
select is(pg_temp.attribution(pg_temp.hold_of(current_setting('t.ax')::jsonb))->>'agent',
  current_setting('id.ax'),'X may hold for its own AX');
select set_config('t.a2',atum.matrix_model_hold(current_setting('id.o')::uuid,
  current_setting('id.a2')::uuid,1000000,'269:a2')::text,true);
select is(atum_private.matrix_model_daily_spend(current_setting('id.a2')::uuid,current_setting('d.today')::date)->>'usedProtons',
  '1','A2 sees exactly its own one-Proton hold');
select is(atum_private.matrix_model_daily_spend(current_setting('id.a')::uuid,current_setting('d.today')::date)->>'usedProtons',
  '2','A''s sum is unchanged by A2''s hold');

-- ── The cap refuses before any hold, with the exact 1.11 facts; a raise re-opens the same key ──
select set_config('c.owner',pg_temp.human('CAP-OWNER')::text,true);
select set_config('c.agent',pg_temp.default_agent(current_setting('c.owner')::uuid,'cap-agent')::text,true);
select pg_temp.grant(current_setting('c.owner')::uuid,1000000000,'269:grant-cap');
insert into atum_private.matrix_model_destination_state(owner,agent,revision,daily_protons)
  values(current_setting('c.owner')::uuid,current_setting('c.agent')::uuid,1,6);
select set_config('c.fill',atum.matrix_model_hold(current_setting('c.owner')::uuid,
  current_setting('c.agent')::uuid,6000000,'269:cap-fill')::text,true);
select set_config('c.balance',ledger.balances(current_setting('c.owner')::uuid)::text,true);
select set_config('c.holds',(select count(*)::text from ledger.holds where principal=current_setting('c.owner')::uuid),true);
select is(pg_temp.refusal(format('select atum.matrix_model_hold(%L,%L,%L,%L)',
    current_setting('c.owner'),current_setting('c.agent'),1000000,'269:cap-refused')),
  jsonb_build_object('state','denied','reason','daily_cap_exhausted',
    'cap',jsonb_build_object('dailyProtons',6,'timeZone','Asia/Ho_Chi_Minh','warningPercent',80,'counts','atum_billed_only'),
    'spend',jsonb_build_object('day',current_setting('d.today'),'usedProtons',6)),
  'a Mac hold at the cap raises the exact 1.11 refusal body');
select is((select count(*)::integer from ledger.operations
  where kind='hold' and idempotency_key='269:cap-refused'),0,
  'a refused Mac hold stores no ledger operation');
select is((select count(*)::integer from atum_private.matrix_model_usage_attributions
  where request_key='269:cap-refused'),0,
  'a refused Mac hold stores no attribution');
select is(ledger.balances(current_setting('c.owner')::uuid)::text,current_setting('c.balance'),
  'a refused Mac hold leaves the wallet untouched');
select is((select count(*)::text from ledger.holds where principal=current_setting('c.owner')::uuid),
  current_setting('c.holds'),'a refused Mac hold creates no hold');
update atum_private.matrix_model_destination_state set daily_protons=7,revision=2
  where owner=current_setting('c.owner')::uuid and agent=current_setting('c.agent')::uuid;
select is((atum.matrix_model_hold(current_setting('c.owner')::uuid,current_setting('c.agent')::uuid,
    1000000,'269:cap-refused')->>'hold') is not null,true,
  'raising the cap admits the same refused key, so the refusal was not stored');
select is(atum_private.matrix_model_daily_spend(current_setting('c.agent')::uuid,current_setting('d.today')::date)->>'usedProtons',
  '7','the raised-cap hold brings committed to seven Protons');

-- The crossing hold: admitted at the boundary because its own amount is not in the sum; the next
-- call is refused and the crossing hold remains a real open hold.
select set_config('x.owner',pg_temp.human('CROSS-OWNER')::text,true);
select set_config('x.agent',pg_temp.default_agent(current_setting('x.owner')::uuid,'cross-agent')::text,true);
select pg_temp.grant(current_setting('x.owner')::uuid,1000000000,'269:grant-cross');
select pg_temp.cloud_spend(current_setting('x.owner')::uuid,current_setting('x.agent')::uuid,'269:cross-cloud',5000000);
insert into atum_private.matrix_model_destination_state(owner,agent,revision,daily_protons)
  values(current_setting('x.owner')::uuid,current_setting('x.agent')::uuid,1,6);
select set_config('x.cross',atum.matrix_model_hold(current_setting('x.owner')::uuid,
  current_setting('x.agent')::uuid,2000000,'269:cross')::text,true);
select is((current_setting('x.cross')::jsonb->>'hold') is not null,true,
  'a Mac hold admitted at 5 of 6 Protons may cross the cap with its own amount');
select is(atum_private.matrix_model_daily_spend(current_setting('x.agent')::uuid,current_setting('d.today')::date)->>'usedProtons',
  '7','the crossing hold puts committed at seven Protons');
select is(atum_private.matrix_model_daily_spend(current_setting('x.agent')::uuid,current_setting('d.today')::date)->>'cloudSettledMicroProtons',
  '5000000','the cloud component is five settled Protons');
select is(atum_private.matrix_model_daily_spend(current_setting('x.agent')::uuid,current_setting('d.today')::date)->>'macHeldMicroProtons',
  '2000000','the Mac component is the crossing two-Proton hold');
select is(pg_temp.refusal(format('select atum.matrix_model_hold(%L,%L,%L,%L)',
    current_setting('x.owner'),current_setting('x.agent'),1000000,'269:after-cross'))->>'reason',
  'daily_cap_exhausted','the next Mac hold in the crossing day is refused');
select is((select state from ledger.holds where id=(current_setting('x.cross')::jsonb->>'hold')::uuid),
  'open','the crossing hold is not killed by the next refusal');

-- ── Settled, open and released: charged, amount, zero ──────────────────────────────────────────
select set_config('l.owner',pg_temp.human('LIFECYCLE-OWNER')::text,true);
select set_config('l.agent',pg_temp.default_agent(current_setting('l.owner')::uuid,'lifecycle-agent')::text,true);
select pg_temp.grant(current_setting('l.owner')::uuid,1000000000,'269:grant-life');
select set_config('l.settled',pg_temp.hold_of(atum.matrix_model_hold(current_setting('l.owner')::uuid,
  current_setting('l.agent')::uuid,1000000,'269:life-settled'))::text,true);
select set_config('l.open',pg_temp.hold_of(atum.matrix_model_hold(current_setting('l.owner')::uuid,
  current_setting('l.agent')::uuid,2000000,'269:life-open'))::text,true);
select set_config('l.released',pg_temp.hold_of(atum.matrix_model_hold(current_setting('l.owner')::uuid,
  current_setting('l.agent')::uuid,3000000,'269:life-released'))::text,true);
select ledger.settle_usage(current_setting('l.settled')::uuid,500000,'269:settle-life');
select ledger.release(current_setting('l.released')::uuid,'269:release-life');
select is(atum_private.matrix_model_daily_spend(current_setting('l.agent')::uuid,current_setting('d.today')::date)->>'macSettledMicroProtons',
  '500000','a settled hold counts its charged amount, not its original amount');
select is(atum_private.matrix_model_daily_spend(current_setting('l.agent')::uuid,current_setting('d.today')::date)->>'macHeldMicroProtons',
  '2000000','an open hold counts its amount');
select is(atum_private.matrix_model_daily_spend(current_setting('l.agent')::uuid,current_setting('d.today')::date)->>'usedProtons',
  '3','the released hold counts zero: 0.5 settled plus 2 open is three after one ceiling');

-- ── Day boundaries: exactly 00:00 HCM belongs to the new day ───────────────────────────────────
select set_config('b.owner',pg_temp.human('BOUNDARY-OWNER')::text,true);
select set_config('b.agent',pg_temp.default_agent(current_setting('b.owner')::uuid,'boundary-agent')::text,true);
select pg_temp.grant(current_setting('b.owner')::uuid,1000000000,'269:grant-boundary');
select set_config('b.day',pg_temp.hold_of(atum.matrix_model_hold(current_setting('b.owner')::uuid,
  current_setting('b.agent')::uuid,1000000,'269:boundary-day'))::text,true);
select set_config('b.prev',pg_temp.hold_of(atum.matrix_model_hold(current_setting('b.owner')::uuid,
  current_setting('b.agent')::uuid,1000000,'269:boundary-prev'))::text,true);
select set_config('b.next',pg_temp.hold_of(atum.matrix_model_hold(current_setting('b.owner')::uuid,
  current_setting('b.agent')::uuid,1000000,'269:boundary-next'))::text,true);
update ledger.holds set created_at=current_setting('d.start')::timestamptz
  where id=current_setting('b.day')::uuid;
update ledger.holds set created_at=current_setting('d.start')::timestamptz-interval '1 microsecond'
  where id=current_setting('b.prev')::uuid;
update ledger.holds set created_at=current_setting('d.start')::timestamptz+interval '1 day'
  where id=current_setting('b.next')::uuid;
select is(atum_private.matrix_model_daily_spend(current_setting('b.agent')::uuid,current_setting('d.today')::date)->>'usedProtons',
  '1','a hold exactly at the HCM day start belongs to the new day');
select is(atum_private.matrix_model_daily_spend(current_setting('b.agent')::uuid,current_setting('d.today')::date-1)->>'usedProtons',
  '1','a hold one microsecond before belongs to the previous day');
select is(atum_private.matrix_model_daily_spend(current_setting('b.agent')::uuid,current_setting('d.today')::date+1)->>'usedProtons',
  '1','a hold one day later belongs to the next day');

-- ── Cap 0 short-circuits before every sum ──────────────────────────────────────────────────────
select set_config('z.owner',pg_temp.human('ZERO-OWNER')::text,true);
select set_config('z.agent',pg_temp.default_agent(current_setting('z.owner')::uuid,'zero-agent')::text,true);
select pg_temp.grant(current_setting('z.owner')::uuid,1000000000,'269:grant-zero');
select pg_temp.cloud_spend(current_setting('z.owner')::uuid,current_setting('z.agent')::uuid,'269:zero-cloud',9000000000000);
insert into atum_private.matrix_model_destination_state(owner,agent,revision,daily_protons)
  values(current_setting('z.owner')::uuid,current_setting('z.agent')::uuid,1,0);
select is(atum_private.matrix_model_daily_cap_refusal(current_setting('z.owner')::uuid,
    current_setting('z.agent')::uuid,current_setting('d.today')::date),null::jsonb,
  'cap 0 short-circuits before the sum and can never produce a refusal');
select is((atum.matrix_model_hold(current_setting('z.owner')::uuid,current_setting('z.agent')::uuid,
    2000000,'269:zero-hold')->>'hold') is not null,true,
  'cap 0 admits a Mac hold with trillions of micro-Protons committed');

-- ── The snapshot reads the same helper, so Mac ledger spend moves usedProtons and state ────────
select set_config('s.owner',pg_temp.human('SNAPSHOT-OWNER')::text,true);
select set_config('s.agent',pg_temp.default_agent(current_setting('s.owner')::uuid,'snapshot-agent')::text,true);
select pg_temp.grant(current_setting('s.owner')::uuid,1000000000,'269:grant-snapshot');
select pg_temp.cloud_spend(current_setting('s.owner')::uuid,current_setting('s.agent')::uuid,'269:snap-cloud',4000000);
select set_config('s.mac',pg_temp.hold_of(atum.matrix_model_hold(current_setting('s.owner')::uuid,
  current_setting('s.agent')::uuid,2000000,'269:snap-mac'))::text,true);
select ledger.settle_usage(current_setting('s.mac')::uuid,2000000,'269:snap-settle');
insert into atum_private.matrix_model_destination_state(owner,agent,revision,daily_protons)
  values(current_setting('s.owner')::uuid,current_setting('s.agent')::uuid,1,1000);
select is((atum.matrix_model_destination_read(current_setting('s.owner')::uuid,
    current_setting('s.agent')::uuid)->'spend'->>'usedProtons')::bigint,6::bigint,
  'the destination read counts cloud 4 plus settled Mac 2');
select is(atum.matrix_model_destination_read(current_setting('s.owner')::uuid,
    current_setting('s.agent')::uuid)->'spend'->>'state','normal',
  '6 of 1,000 is below the warning threshold');
update atum_private.matrix_model_destination_state set daily_protons=6,revision=2
  where owner=current_setting('s.owner')::uuid and agent=current_setting('s.agent')::uuid;
select is(atum.matrix_model_destination_read(current_setting('s.owner')::uuid,
    current_setting('s.agent')::uuid)->'spend'->>'state','exhausted',
  'the destination read agrees with the admission authority at the cap');
select ok((atum.matrix_model_destination_read(current_setting('s.owner')::uuid,
    current_setting('s.agent')::uuid)->'spend'->>'usedProtons')::bigint
    >= (atum.matrix_model_destination_read(current_setting('s.owner')::uuid,
      current_setting('s.agent')::uuid)->'dailyCap'->>'dailyProtons')::bigint,
  'model-choice/1.3 invariant: exhausted implies usedProtons is at least the cap');

-- ── Insufficient balance rolls back the attribution; a cap refusal wins when both apply ───────
select set_config('p.owner',pg_temp.human('POOR-OWNER')::text,true);
select set_config('p.agent',pg_temp.default_agent(current_setting('p.owner')::uuid,'poor-agent')::text,true);
select is(pg_temp.err(format('select atum.matrix_model_hold(%L,%L,%L,%L)',
    current_setting('p.owner'),current_setting('p.agent'),2000000,'269:poor')),
  'P0001:ledger_insufficient_protons',
  'a hold larger than the wallet raises the ledger''s insufficient-Protons error');
select is((select count(*)::integer from atum_private.matrix_model_usage_attributions
  where request_key='269:poor'),0,
  'the failed hold leaves no orphan attribution');
select is((select count(*)::integer from ledger.operations
  where kind='hold' and idempotency_key='269:poor'),0,
  'the failed hold leaves no ledger operation');

select set_config('q.owner',pg_temp.human('BOTH-OWNER')::text,true);
select set_config('q.agent',pg_temp.default_agent(current_setting('q.owner')::uuid,'both-agent')::text,true);
select pg_temp.grant(current_setting('q.owner')::uuid,1000000,'269:grant-both');
select pg_temp.cloud_spend(current_setting('q.owner')::uuid,current_setting('q.agent')::uuid,'269:both-cloud',1000000);
insert into atum_private.matrix_model_destination_state(owner,agent,revision,daily_protons)
  values(current_setting('q.owner')::uuid,current_setting('q.agent')::uuid,1,1);
select is(pg_temp.refusal(format('select atum.matrix_model_hold(%L,%L,%L,%L)',
    current_setting('q.owner'),current_setting('q.agent'),2000000,'269:both'))->>'reason',
  'daily_cap_exhausted',
  'when the cap is reached and the wallet is also short, the terminal cap refusal wins');
select is((select count(*)::integer from ledger.operations
  where kind='hold' and idempotency_key='269:both'),0,
  'the both-limits refusal stores nothing');

-- ── Shape and grants ───────────────────────────────────────────────────────────────────────────
select ok(to_regprocedure('atum.matrix_model_hold(uuid,uuid,bigint,text)') is not null,
  'the atomic Mac hold exists with its frozen signature');
select ok(has_function_privilege('ledger_service','atum.matrix_model_hold(uuid,uuid,bigint,text)','EXECUTE')
    and not has_function_privilege('anon','atum.matrix_model_hold(uuid,uuid,bigint,text)','EXECUTE')
    and not has_function_privilege('authenticated','atum.matrix_model_hold(uuid,uuid,bigint,text)','EXECUTE')
    and not has_function_privilege('service_role','atum.matrix_model_hold(uuid,uuid,bigint,text)','EXECUTE'),
  'only ledger_service may execute the Mac hold; no API role can');
select ok(not has_table_privilege('anon','atum_private.matrix_model_usage_attributions','SELECT')
    and not has_table_privilege('authenticated','atum_private.matrix_model_usage_attributions','SELECT')
    and not has_table_privilege('service_role','atum_private.matrix_model_usage_attributions','SELECT')
    and not has_table_privilege('ledger_service','atum_private.matrix_model_usage_attributions','SELECT'),
  'the attribution table is unreadable to every API role, including ledger_service');
select is((select array_agg(k order by k) from jsonb_object_keys(
    atum_private.matrix_model_daily_spend(current_setting('id.a')::uuid,current_setting('d.today')::date)) k),
  array['cloudHeldMicroProtons','cloudSettledMicroProtons','committedMicroProtons','day','heldMicroProtons',
    'macHeldMicroProtons','macSettledMicroProtons','settledMicroProtons','usedProtons'],
  'the helper keeps its exact nine-key shape');
select ok(exists(select 1 from pg_proc where oid='atum.matrix_model_hold(uuid,uuid,bigint,text)'::regprocedure
    and prosecdef and proconfig @> array['search_path=""']),
  'the Mac hold is a security-definer function with an empty search_path');
select ok(exists(select 1 from information_schema.columns where table_schema='atum'
    and table_name='owner_managed_reservations' and column_name='agent_principal' and is_nullable='YES'),
  '0268''s legacy attribution column remains nullable and inert');
select is((select count(*)::integer from pg_indexes where schemaname='atum_private'
    and tablename='matrix_model_usage_attributions'
    and indexname='matrix_model_usage_attributions_agent_time'),1,
  'the per-agent time index exists for the helper''s Mac component');

select * from finish();
rollback;
