-- 0270: the 80% daily-cap notice claim.
--
-- The platform decides from the real committed-spend helper (0268/0269) and owns one unique
-- (owner, agent, HCM day, kind) send reservation. Only the first atomic insert receives a send
-- grant; a same-token replay, a rival, an old claimed row, and a delivered or superseded row get
-- none/held without a grant. This suite proves that at-most-one rule, the owner boundary, cap 0,
-- the 80% threshold, cap changes, the day key, token-bound acknowledgement idempotency and the two
-- additive outbox status codes.
--
-- Identities are distinct and never rely on auth.uid(): S (Supabase user, never an owner), O
-- (Matrix human), A/A2/A3 (O's agents), X (attacker), AX (X's agent), H (a human), Z (random).
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir ../../scripts/cloud-file-test-fixture.sql
select to_regprocedure('atum.matrix_store_cloud_model_binding_pre_0449(text,uuid,text)') is not null as o2_store_parity \gset
\if :o2_store_parity
select is((select count(*) from atum_private.cloud_model_grants where invocation=current_setting('f.invocation')::uuid),1::bigint,'O2 personal Store parity has a real dispatched grant');
select is(atum.matrix_store_cloud_model_binding(g.token_digest,g.controller,repeat('c',64)),
 atum.matrix_store_cloud_model_binding_pre_0449(g.token_digest,g.controller,repeat('c',64)),
 'O2 personal Store binding is byte-equivalent to predecessor')
from atum_private.cloud_model_grants g where invocation=current_setting('f.invocation')::uuid;
\endif


select set_config('d.today',(clock_timestamp() at time zone 'Asia/Ho_Chi_Minh')::date::text,true);
select set_config('d.yesterday',((clock_timestamp() at time zone 'Asia/Ho_Chi_Minh')::date-1)::text,true);

create function pg_temp.err(p_sql text) returns text language plpgsql as $$
declare v_state text; v_msg text;
begin
  execute p_sql; return 'no error';
exception when others then
  get stacked diagnostics v_state=returned_sqlstate,v_msg=message_text;
  return v_state||':'||v_msg;
end $$;

create function pg_temp.human(p_subject text) returns uuid language sql as $$
  select (atum.matrix_resolve_principal('https://daily-cap-270.test/',p_subject)->>'principal')::uuid
$$;

create function pg_temp.default_agent(p_owner uuid,p_subject text) returns uuid language sql as $$
  select atum.matrix_assign_agent(p_owner,'https://daily-cap-270.test/',p_subject,
    '@'||p_subject||':daily-cap-270.test')
$$;

create function pg_temp.extra_agent(p_owner uuid,p_request uuid,p_name text) returns uuid
language plpgsql as $$
declare v_username text; v_result jsonb;
begin
  if to_regprocedure('atum.matrix_agent_create_begin(uuid,uuid,text,boolean)') is null then
    v_result := atum.matrix_agent_create_begin(p_owner,p_request,p_name);
  else
    execute 'select atum.matrix_agent_create_begin($1,$2,$3,true)' into v_result using p_owner,p_request,p_name;
  end if;
  if v_result->>'state' <> 'create' then raise exception 'unexpected create state %',v_result; end if;
  v_username := v_result->>'username';
  return (atum.matrix_agent_create_finish(p_owner,p_request,'https://daily-cap-270.test/',v_username,
    '@'||v_username||':daily-cap-270.test')->'agent'->>'principal')::uuid;
end $$;

create function pg_temp.grant(p_owner uuid,p_amount bigint,p_key text) returns jsonb language sql as $$
  select ledger.grant_promo(p_owner,p_amount,'test-wallet',p_key)
$$;

create function pg_temp.claim_key(p_agent uuid,p_day text) returns text language sql immutable as $$
  select 'daily-cap-notice:'||p_agent::text||':'||p_day||':eighty_percent'
$$;

-- ── Identities ──────────────────────────────────────────────────────────────────────────────────
select set_config('id.s','27000000-0000-4000-8000-000000000010',true);
insert into auth.users(id) values(current_setting('id.s')::uuid);
select set_config('id.o',pg_temp.human('OWNER')::text,true);
select set_config('id.x',pg_temp.human('ATTACKER')::text,true);
select set_config('id.h',pg_temp.human('HUMAN-NOT-AGENT')::text,true);
select set_config('id.z',gen_random_uuid()::text,true);
select set_config('id.a',pg_temp.default_agent(current_setting('id.o')::uuid,'agent-a')::text,true);
select set_config('id.ax',pg_temp.default_agent(current_setting('id.x')::uuid,'agent-ax')::text,true);
select pg_temp.grant(current_setting('id.o')::uuid,1000000000000,'270:grant-o');
select pg_temp.grant(current_setting('id.x')::uuid,1000000000000,'270:grant-x');
select set_config('id.a2',pg_temp.extra_agent(current_setting('id.o')::uuid,
  '27000000-0000-4000-8000-0000000000a2','Second Agent')::text,true);
select set_config('id.a3',pg_temp.extra_agent(current_setting('id.o')::uuid,
  '27000000-0000-4000-8000-0000000000a3','Third Agent')::text,true);
select is((select count(distinct v) from unnest(array[
    current_setting('id.s'),current_setting('id.o'),current_setting('id.a'),current_setting('id.a2'),
    current_setting('id.a3'),current_setting('id.x'),current_setting('id.ax'),current_setting('id.h'),
    current_setting('id.z')]) v),9::bigint,
  'S, O, A, A2, A3, X, AX, H and Z are nine distinct identities');
select ok(not exists(select 1 from atum.principal_identities where principal=current_setting('id.s')::uuid),
  'the Supabase user S is not a Matrix principal');

-- A, A2 and A3 exercise opt-in warnings for a configured cap.
select atum.matrix_model_daily_cap_write(current_setting('id.o')::uuid,current_setting(agent)::uuid,
  jsonb_build_object('profile','atum.model-choice/1.3','requestId',gen_random_uuid(),
    'expectedRevision',0,'dailyProtons',200000))
from unnest(array['id.a','id.a2','id.a3']) agent;

-- ══ A: the warning, delivered once, and no re-notify after a cap change ═════════════════════════
select set_config('t.a.hold',atum.matrix_model_hold(current_setting('id.o')::uuid,
  current_setting('id.a')::uuid,160000000000,'270:a-hold')::text,true);
select is(atum_private.matrix_model_daily_spend(current_setting('id.a')::uuid,
    current_setting('d.today')::date)->>'usedProtons','160000',
  'the agent-day is at exactly 80% of the configured 200,000-Proton cap');

select set_config('t.a.claim',atum.matrix_model_daily_notice(current_setting('id.o')::uuid,
  current_setting('id.a')::uuid,jsonb_build_object('operation','claim',
    'claimToken','27000000-0000-4000-8000-000000000101'))::text,true);
select is(current_setting('t.a.claim')::jsonb->>'state','claim','80% claims the one warning');
select is(current_setting('t.a.claim')::jsonb->>'noticeKey',
  pg_temp.claim_key(current_setting('id.a')::uuid,current_setting('d.today')),
  'the notice key names the agent, the HCM day and the kind');
select ok(not (current_setting('t.a.claim')::jsonb ?| array['usedProtons','committedMicroProtons','cap','spend']),
  'the claim carries no spend, cap or remaining figure');
select is((select array_agg(k order by k) from jsonb_object_keys(current_setting('t.a.claim')::jsonb) k),
  array['day','kind','noticeKey','profile','state'],'the claim answer has the closed five-key shape');

select is(atum.matrix_model_daily_notice(current_setting('id.o')::uuid,current_setting('id.a')::uuid,
    jsonb_build_object('operation','claim','claimToken','27000000-0000-4000-8000-000000000102'))->>'state',
  'held','a rival token gets no second send grant');
select is(atum.matrix_model_daily_notice(current_setting('id.o')::uuid,current_setting('id.a')::uuid,
    jsonb_build_object('operation','claim','claimToken','27000000-0000-4000-8000-000000000101'))->>'state',
  'none','a same-token replay gets no second send grant');
select is((select count(*)::integer from atum_private.matrix_model_daily_notices
    where owner=current_setting('id.o')::uuid and agent=current_setting('id.a')::uuid),
  1,'rivals and retries still leave exactly one reservation row');

select is(atum.matrix_model_daily_notice(current_setting('id.o')::uuid,current_setting('id.a')::uuid,
    jsonb_build_object('operation','published','claimToken','27000000-0000-4000-8000-000000000101',
      'noticeKey',pg_temp.claim_key(current_setting('id.a')::uuid,current_setting('d.today')),
      'publishedEvent','$evt-daily-cap-a'))->>'state',
  'published','the runtime acknowledges the Matrix event it produced');
select is(atum.matrix_model_daily_notice(current_setting('id.o')::uuid,current_setting('id.a')::uuid,
    jsonb_build_object('operation','published','claimToken','27000000-0000-4000-8000-000000000101',
      'noticeKey',pg_temp.claim_key(current_setting('id.a')::uuid,current_setting('d.today')),
      'publishedEvent','$evt-daily-cap-a'))->>'state',
  'published','a repeated acknowledgement for the same event is idempotent');
select is(pg_temp.err(format('select atum.matrix_model_daily_notice(%L,%L,%L)',
    current_setting('id.o'),current_setting('id.a'),jsonb_build_object('operation','published',
      'claimToken','27000000-0000-4000-8000-000000000101',
      'noticeKey',pg_temp.claim_key(current_setting('id.a')::uuid,current_setting('d.today')),
      'publishedEvent','$evt-other'))),
  'PT409:matrix_conflict','a different event for one notice key is a conflict, never a silent second line');
select is(pg_temp.err(format('select atum.matrix_model_daily_notice(%L,%L,%L)',
    current_setting('id.o'),current_setting('id.a'),jsonb_build_object('operation','published',
      'claimToken','27000000-0000-4000-8000-000000000102',
      'noticeKey',pg_temp.claim_key(current_setting('id.a')::uuid,current_setting('d.today')),
      'publishedEvent','$evt-daily-cap-a'))),
  'PT409:matrix_conflict','a different token cannot acknowledge the delivered event');

select is(atum.matrix_model_daily_notice(current_setting('id.o')::uuid,current_setting('id.a')::uuid,
    jsonb_build_object('operation','claim','claimToken','27000000-0000-4000-8000-000000000103'))->>'state',
  'none','once delivered, the day never grants again');

-- A cap change after delivery does not re-notify the same day.
select atum.matrix_model_daily_cap_write(current_setting('id.o')::uuid,current_setting('id.a')::uuid,
    jsonb_build_object('profile','atum.model-choice/1.3','requestId','27000000-0000-4000-8000-0000000001a1',
      'expectedRevision',1,'dailyProtons',500000));
select is(atum.matrix_model_daily_notice(current_setting('id.o')::uuid,current_setting('id.a')::uuid,
    jsonb_build_object('operation','claim','claimToken','27000000-0000-4000-8000-000000000104'))->>'state',
  'none','a cap change never re-notifies the same day');

-- ══ A2: a warning reserved before exhaustion is not re-granted; the send stands or is missed ═════
select is(atum.matrix_model_daily_notice(current_setting('id.o')::uuid,current_setting('id.a2')::uuid,
    jsonb_build_object('operation','claim','claimToken','27000000-0000-4000-8000-000000000201'))->>'state',
  'none','below 80% there is no notice');
select set_config('t.a2.h1',atum.matrix_model_hold(current_setting('id.o')::uuid,
  current_setting('id.a2')::uuid,160000000000,'270:a2-hold-1')::text,true);
select is(atum.matrix_model_daily_notice(current_setting('id.o')::uuid,current_setting('id.a2')::uuid,
    jsonb_build_object('operation','claim','claimToken','27000000-0000-4000-8000-000000000202'))->>'state',
  'claim','A2 claims at 80%');
select set_config('t.a2.h2',atum.matrix_model_hold(current_setting('id.o')::uuid,
  current_setting('id.a2')::uuid,40000000000,'270:a2-hold-2')::text,true);
select is(atum.matrix_model_daily_notice(current_setting('id.o')::uuid,current_setting('id.a2')::uuid,
    jsonb_build_object('operation','claim','claimToken','27000000-0000-4000-8000-000000000202'))->>'state',
  'none','a same-token replay after exhaustion is not a late send');
select is((select state from atum_private.matrix_model_daily_notices
    where owner=current_setting('id.o')::uuid and agent=current_setting('id.a2')::uuid
      and day=current_setting('d.today')::date and kind='eighty_percent'),
  'claimed','the one reservation stands even after exhaustion; the send is authorized');
select is(atum.matrix_model_daily_notice(current_setting('id.o')::uuid,current_setting('id.a2')::uuid,
    jsonb_build_object('operation','claim','claimToken','27000000-0000-4000-8000-000000000203'))->>'state',
  'none','a new token after a lost acknowledgement gets no second send');

-- ══ A3: correct HCM day reset, and a cap change cannot re-grant the day ══════════════════════════
insert into atum_private.matrix_model_daily_notices(owner,agent,day,kind,notice_key,state,
  claim_token,claimed_at,delivered_event,delivered_at)
values(current_setting('id.o')::uuid,current_setting('id.a3')::uuid,current_setting('d.yesterday')::date,
  'eighty_percent',pg_temp.claim_key(current_setting('id.a3')::uuid,current_setting('d.yesterday')),
  'delivered','27000000-0000-4000-8000-000000000301',clock_timestamp()-interval '1 day',
  '$evt-yesterday',clock_timestamp()-interval '1 day');
select set_config('t.a3.h',atum.matrix_model_hold(current_setting('id.o')::uuid,
  current_setting('id.a3')::uuid,160000000000,'270:a3-hold')::text,true);
select set_config('t.a3.claim',atum.matrix_model_daily_notice(current_setting('id.o')::uuid,
  current_setting('id.a3')::uuid,jsonb_build_object('operation','claim',
    'claimToken','27000000-0000-4000-8000-000000000302'))::text,true);
select is(current_setting('t.a3.claim')::jsonb->>'state','claim',
  'a delivered notice yesterday does not suppress today''s claim');
select is(current_setting('t.a3.claim')::jsonb->>'noticeKey',
  pg_temp.claim_key(current_setting('id.a3')::uuid,current_setting('d.today')),
  'today''s key is a new HCM day key');
select atum.matrix_model_daily_cap_write(current_setting('id.o')::uuid,current_setting('id.a3')::uuid,
    jsonb_build_object('profile','atum.model-choice/1.3','requestId','27000000-0000-4000-8000-0000000003a1',
      'expectedRevision',1,'dailyProtons',500000));
select is(atum.matrix_model_daily_notice(current_setting('id.o')::uuid,current_setting('id.a3')::uuid,
    jsonb_build_object('operation','claim','claimToken','27000000-0000-4000-8000-000000000303'))->>'state',
  'none','a raised cap cannot re-grant or retire another runtime''s reservation');
select is((select state from atum_private.matrix_model_daily_notices
    where owner=current_setting('id.o')::uuid and agent=current_setting('id.a3')::uuid
      and day=current_setting('d.today')::date),
  'claimed','the first reservation stands; its send is authorized or missed');
select set_config('t.a3.h2',atum.matrix_model_hold(current_setting('id.o')::uuid,
  current_setting('id.a3')::uuid,240000000000,'270:a3-hold-2')::text,true);
update atum_private.matrix_model_daily_notices
  set state='superseded',claim_token=null
  where owner=current_setting('id.o')::uuid and agent=current_setting('id.a3')::uuid
    and day=current_setting('d.today')::date;
select is(atum.matrix_model_daily_notice(current_setting('id.o')::uuid,current_setting('id.a3')::uuid,
    jsonb_build_object('operation','claim','claimToken','27000000-0000-4000-8000-000000000304'))->>'state',
  'none','a superseded row is never reopened, even back at 80%');

-- ══ AX: cap 0 never notices, even with millions of Protons committed ════════════════════════════
select atum.matrix_model_daily_cap_write(current_setting('id.x')::uuid,current_setting('id.ax')::uuid,
    jsonb_build_object('profile','atum.model-choice/1.3','requestId','27000000-0000-4000-8000-0000000004a1',
      'expectedRevision',0,'dailyProtons',0));
select set_config('t.ax.h',atum.matrix_model_hold(current_setting('id.x')::uuid,
  current_setting('id.ax')::uuid,160000000000,'270:ax-hold')::text,true);
select is(atum.matrix_model_daily_notice(current_setting('id.x')::uuid,current_setting('id.ax')::uuid,
    jsonb_build_object('operation','claim','claimToken','27000000-0000-4000-8000-000000000401'))->>'state',
  'none','cap 0 never claims a notice');
select is((select count(*)::integer from atum_private.matrix_model_daily_notices
    where agent=current_setting('id.ax')::uuid),0,'cap 0 leaves no claim row at all');

-- ══ Owner boundary: a claim for a foreign or non-agent principal is refused ═════════════════════
select is(pg_temp.err(format('select atum.matrix_model_daily_notice(%L,%L,%L)',
    current_setting('id.o'),current_setting('id.ax'),jsonb_build_object('operation','claim',
      'claimToken','27000000-0000-4000-8000-000000000501'))),
  '42501:matrix_denied','O cannot claim X''s agent');
select is(pg_temp.err(format('select atum.matrix_model_daily_notice(%L,%L,%L)',
    current_setting('id.x'),current_setting('id.a'),jsonb_build_object('operation','claim',
      'claimToken','27000000-0000-4000-8000-000000000502'))),
  '42501:matrix_denied','X cannot claim O''s agent');
select is(pg_temp.err(format('select atum.matrix_model_daily_notice(%L,%L,%L)',
    current_setting('id.o'),current_setting('id.h'),jsonb_build_object('operation','claim',
      'claimToken','27000000-0000-4000-8000-000000000503'))),
  '42501:matrix_denied','a human principal is not an agent');
select is(pg_temp.err(format('select atum.matrix_model_daily_notice(%L,%L,%L)',
    current_setting('id.o'),current_setting('id.z'),jsonb_build_object('operation','claim',
      'claimToken','27000000-0000-4000-8000-000000000504'))),
  '42501:matrix_denied','a random unregistered uuid is not an agent');
select is(pg_temp.err(format('select atum.matrix_model_daily_notice(%L,%L,%L)',
    current_setting('id.s'),current_setting('id.a'),jsonb_build_object('operation','claim',
      'claimToken','27000000-0000-4000-8000-000000000505'))),
  '42501:matrix_denied','a Supabase user is never accepted as the Matrix owner');
select is((select count(*)::integer from atum_private.matrix_model_daily_notices
    where agent=current_setting('id.ax')::uuid),0,'refused foreign claims write nothing');

-- ══ No lease takeover: an old claimed row still owns the one reservation ════════════════════════
-- Put A back at the warning threshold, then simulate a runtime that claimed and died.  Time
-- passing does not take the reservation over; a rival and a same-token replay both get no grant.
select atum.matrix_model_daily_cap_write(current_setting('id.o')::uuid,current_setting('id.a')::uuid,
    jsonb_build_object('profile','atum.model-choice/1.3','requestId','27000000-0000-4000-8000-0000000001a2',
      'expectedRevision',2,'dailyProtons',200000));
update atum_private.matrix_model_daily_notices
  set state='claimed',claim_token='27000000-0000-4000-8000-000000000601',
    claimed_at=clock_timestamp()-interval '2 minutes',
    delivered_event=null,delivered_at=null
  where owner=current_setting('id.o')::uuid and agent=current_setting('id.a')::uuid
    and day=current_setting('d.today')::date and kind='eighty_percent';
select is(atum.matrix_model_daily_notice(current_setting('id.o')::uuid,current_setting('id.a')::uuid,
    jsonb_build_object('operation','claim','claimToken','27000000-0000-4000-8000-000000000601'))->>'state',
  'none','a same-token replay after an old claim gets no new send');
select is(atum.matrix_model_daily_notice(current_setting('id.o')::uuid,current_setting('id.a')::uuid,
    jsonb_build_object('operation','claim','claimToken','27000000-0000-4000-8000-000000000602'))->>'state',
  'held','a rival after any amount of time gets no new send');
select is((select count(*)::integer from atum_private.matrix_model_daily_notices
    where owner=current_setting('id.o')::uuid and agent=current_setting('id.a')::uuid
      and day=current_setting('d.today')::date and kind='eighty_percent'),
  1,'the old reservation still leaves exactly one row');

-- ══ Outbox compatibility: the two additive status codes are accepted, other codes unchanged ═════
select ok(atum_private.cloud_agent_outbox_ref_valid(jsonb_build_object(
    'outboxId','27000000-0000-4000-8000-000000000701','kind','status','statusCode','daily_cap',
    'bodySha256',repeat('a',64),'bodyKey','v1/'||current_setting('id.o')||'/'||current_setting('id.a')
      ||'/outbox/27000000-0000-4000-8000-000000000701'),
  current_setting('id.o')::uuid,current_setting('id.a')::uuid),
  'the cloud outbox accepts the terminal daily_cap status');
select ok(atum_private.cloud_agent_outbox_ref_valid(jsonb_build_object(
    'outboxId','27000000-0000-4000-8000-000000000702','kind','status','statusCode','daily_cap_warning',
    'bodySha256',repeat('b',64),'bodyKey','v1/'||current_setting('id.o')||'/'||current_setting('id.a')
      ||'/outbox/27000000-0000-4000-8000-000000000702'),
  current_setting('id.o')::uuid,current_setting('id.a')::uuid),
  'the cloud outbox accepts the quiet daily_cap_warning status');
select ok(not atum_private.cloud_agent_outbox_ref_valid(jsonb_build_object(
    'outboxId','27000000-0000-4000-8000-000000000703','kind','status','statusCode','daily_cap_bogus',
    'bodySha256',repeat('c',64),'bodyKey','v1/'||current_setting('id.o')||'/'||current_setting('id.a')
      ||'/outbox/27000000-0000-4000-8000-000000000703'),
  current_setting('id.o')::uuid,current_setting('id.a')::uuid),
  'an unknown status code is still refused');

-- ══ Grants and shape ═════════════════════════════════════════════════════════════════════════════
select ok(has_function_privilege('service_role','atum.matrix_model_daily_notice(uuid,uuid,jsonb)','EXECUTE'),
  'service_role may execute the owner wrapper');
select ok(not has_function_privilege('anon','atum.matrix_model_daily_notice(uuid,uuid,jsonb)','EXECUTE')
    and not has_function_privilege('authenticated','atum.matrix_model_daily_notice(uuid,uuid,jsonb)','EXECUTE')
    and not has_function_privilege('ledger_service','atum.matrix_model_daily_notice(uuid,uuid,jsonb)','EXECUTE'),
  'anon, authenticated and ledger_service may not execute the owner wrapper');
select ok(not has_function_privilege('service_role',
    'atum_private.matrix_model_daily_notice_claim(uuid,uuid,uuid)','EXECUTE'),
  'the private claim stays closed to service_role');
select ok(not has_table_privilege('anon','atum_private.matrix_model_daily_notices','SELECT')
    and not has_table_privilege('authenticated','atum_private.matrix_model_daily_notices','SELECT')
    and not has_table_privilege('service_role','atum_private.matrix_model_daily_notices','SELECT')
    and not has_table_privilege('ledger_service','atum_private.matrix_model_daily_notices','SELECT'),
  'the notice table is unreadable to every API role');
select ok(exists(select 1 from pg_proc where oid='atum.matrix_model_daily_notice(uuid,uuid,jsonb)'::regprocedure
    and prosecdef and proconfig @> array['search_path=pg_catalog, pg_temp']),
  'the owner wrapper is security definer with a pinned search_path');

select * from finish();
rollback;
