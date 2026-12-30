-- 0249: model-choice/1.3 destination record. One choice per agent and destination, the cloud
-- destination is the 1.1 cloud choice, a client can never pick an alias dispatch refuses, Mac
-- destinations are the caller's own active devices, the cap is stored, and spend state is derived.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir ../../scripts/cloud-file-test-fixture.sql

select set_config('m.digest',(select policy_digest from atum_private.matrix_model_policy where singleton),true);
select set_config('m.default',(select default_alias from atum_private.matrix_model_policy where singleton),true);
select set_config('m.mac_a','mac:22222222-2222-4222-8222-222222222222',true);
select set_config('m.mac_b','mac:33333333-3333-4333-8333-333333333333',true);
select set_config('m.other','44444444-4444-4444-8444-444444444444',true);

create function pg_temp.err(p_sql text) returns text language plpgsql as $$
declare v_state text; v_msg text;
begin
  execute p_sql; return 'no error';
exception when others then
  get stacked diagnostics v_state=returned_sqlstate,v_msg=message_text;
  return v_state||':'||v_msg;
end $$;
create function pg_temp.req(n integer) returns uuid language sql as $$
  select ('24900000-0000-4000-8000-'||lpad(n::text,12,'0'))::uuid $$;
create function pg_temp.write(n integer,rev bigint,dest text,src text,model text,effort text,digest text default null)
returns jsonb language sql as $$
  select atum.matrix_model_destination_write(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
    jsonb_build_object('profile','atum.model-choice/1.3','requestId',pg_temp.req(n),'expectedRevision',rev,
      'policyDigest',coalesce(digest,current_setting('m.digest')),
      'choice',jsonb_build_object('destination',dest,'source',src,'model',model,'effort',effort))) $$;
create function pg_temp.cap(n integer,rev bigint,protons bigint) returns jsonb language sql as $$
  select atum.matrix_model_daily_cap_write(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
    jsonb_build_object('profile','atum.model-choice/1.3','requestId',pg_temp.req(n),
      'expectedRevision',rev,'dailyProtons',protons)) $$;
create function pg_temp.read() returns jsonb language sql as $$
  select atum.matrix_model_destination_read(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid) $$;

-- Two active Macs for the caller, a revoked one, and one owned by somebody else.
select set_config('f.other_owner',atum.matrix_resolve_principal('https://authority.test/','OTHER-OWNER-249')->>'principal',true);
insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,
    identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,matrix_user_id,matrix_device_id,
    matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state,created_at,revoked_at)
select id,owner,label,'26.6.2',identity_key,atum_private.key_id(identity_key),
  approval_key,atum_private.key_id(approval_key),'@owner:authority.test',matrix_device,
  'aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho',1,array['terminal'],array['test-controller'],state,created_at,
  case when state='revoked' then clock_timestamp() end
from (values
  ('22222222-2222-4222-8222-222222222222'::uuid,current_setting('f.owner')::uuid,'Mac A','MAC-A',decode(repeat('11',91),'hex'),decode(repeat('12',91),'hex'),'active','2026-10-13T00:00:00Z'::timestamptz),
  ('33333333-3333-4333-8333-333333333333'::uuid,current_setting('f.owner')::uuid,'Mac B','MAC-B',decode(repeat('21',91),'hex'),decode(repeat('22',91),'hex'),'active','2026-10-13T00:01:00Z'::timestamptz),
  ('55555555-5555-4555-8555-555555555555'::uuid,current_setting('f.owner')::uuid,'Mac R','MAC-R',decode(repeat('31',91),'hex'),decode(repeat('32',91),'hex'),'revoked','2026-10-13T00:02:00Z'::timestamptz),
  ('44444444-4444-4444-8444-444444444444'::uuid,current_setting('f.other_owner')::uuid,'Mac X','MAC-X',decode(repeat('41',91),'hex'),decode(repeat('42',91),'hex'),'active','2026-10-13T00:03:00Z'::timestamptz)
) d(id,owner,label,matrix_device,identity_key,approval_key,state,created_at);

select ok((select bool_and(relrowsecurity) from pg_class where oid in (
    'atum_private.matrix_model_destination_state'::regclass,'atum_private.matrix_model_destination_choices'::regclass,
    'atum_private.matrix_model_destination_requests'::regclass))
  and not has_table_privilege('service_role','atum_private.matrix_model_destination_choices','SELECT'),
  'destination, cap and replay rows are private RLS state');
select ok(has_function_privilege('service_role','atum.matrix_model_destination_read(uuid,uuid)','EXECUTE')
    and has_function_privilege('service_role','atum.matrix_model_destination_write(uuid,uuid,jsonb)','EXECUTE')
    and has_function_privilege('service_role','atum.matrix_model_daily_cap_write(uuid,uuid,jsonb)','EXECUTE')
    and not has_function_privilege('authenticated','atum.matrix_model_destination_read(uuid,uuid)','EXECUTE')
    and not has_function_privilege('service_role','atum_private.matrix_model_destination_snapshot(uuid,uuid)','EXECUTE'),
  'only service composition reaches the destination RPCs; the helpers are private');

-- ── A fresh agent: revision zero, the recommendation, the default cap, no spend ──
create temporary table fresh on commit drop as select pg_temp.read() r;
select is((select r->>'profile' from fresh),'atum.model-choice/1.3','read returns the 1.3 destination profile');
select ok((select (r->>'revision')::integer=0 and r->'choices'='[]'::jsonb from fresh),
  'an agent with no choice is revision zero with no stored choices');
select is((select r->>'policyDigest' from fresh),current_setting('m.digest'),'the snapshot carries the policy digest');
select is((select r->'recommended' from fresh),
  jsonb_build_object('source','atum','model',current_setting('m.default'),
    'effort',(select default_effort from atum_private.matrix_model_catalog where alias=current_setting('m.default'))),
  'the recommendation is the policy default at its default effort');
select to_regprocedure('atum_private.matrix_model_daily_cap(uuid,uuid)') is not null as has_daily_enforcement \gset
\if :has_daily_enforcement
select atum_private.matrix_model_daily_cap(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid) as default_cap \gset
\else
\set default_cap 200000
\endif
select is((select r->'dailyCap' from fresh),
  jsonb_build_object('dailyProtons',:default_cap::bigint,'timeZone','Asia/Ho_Chi_Minh',
    'warningPercent',80,'counts','atum_billed_only'),
  'the fresh read agrees with the admission cap on the Ho Chi Minh day');
select ok((select r->'spend'->>'state'='normal' and r->'spend'->>'notice'='none'
    and (r->'spend'->>'usedProtons')::bigint=0
    and r->'spend'->>'day'=to_char((clock_timestamp() at time zone 'Asia/Ho_Chi_Minh')::date,'YYYY-MM-DD') from fresh),
  'no settled call yet: normal, no notice, today in Asia/Ho_Chi_Minh');
select ok((select (select array_agg(k order by k) from jsonb_object_keys(r) k)=
    array['agentPrincipal','choices','dailyCap','policyDigest','profile','recommended','revision','spend'] from fresh),
  'the snapshot has exactly the v1.3 fields: no offer, route-state or other invented field');
select ok((select r::text !~* '"(secret|accessToken|refresh_token|api_key|authorization|password|baseUrl|endpoint|url)"' from fresh),
  'the snapshot exposes no credential or endpoint field');

-- ── Mac destinations ──
create temporary table mac_a on commit drop as
  select pg_temp.write(1,0,current_setting('m.mac_a'),'atum','nhat-thuc','medium') r;
select ok((select (r->>'revision')::integer=1 from mac_a),'the first accepted change is revision one');
select is((select r->'choices' from mac_a),
  jsonb_build_array(jsonb_build_object('destination',current_setting('m.mac_a'),'source','atum','model','nhat-thuc','effort','medium')),
  'Nhật Thực is selectable on a Mac today (no dispatch gate on a Mac)');
select is(pg_temp.write(1,0,current_setting('m.mac_a'),'atum','nhat-thuc','medium'),(select r from mac_a),
  'an exact accepted request replays its snapshot');
select is(pg_temp.write(1,1,current_setting('m.mac_a'),'atum','nguyet-thuc','low')->'_modelChoiceError'->>'reason',
  'request_conflict','one request ID cannot name different choice bytes');
select is((pg_temp.write(2,0,current_setting('m.mac_b'),'atum','nguyet-thuc','low')->'_modelChoiceError'->>'revision')::integer,1,
  'a stale expected revision is fenced and names the current revision');
select is(pg_temp.write(3,1,current_setting('m.mac_b'),'chatgpt_plan','gpt-6-luna','max')->>'revision','2',
  'a ChatGPT-plan choice on a Mac is stored (Max is a plan effort)');
select is(pg_temp.write(4,2,current_setting('m.mac_b'),'own_key:openrouter','openai/gpt-6.1-sol','high')->>'revision','3',
  'an own-key choice replaces the same destination: one choice per destination');
select is((select jsonb_array_length(r->'choices') from (select pg_temp.read() r) s),2,
  'two destinations hold exactly one choice each');
select is((select r->'choices'->1 from (select pg_temp.read() r) s),
  jsonb_build_object('destination',current_setting('m.mac_b'),'source','own_key:openrouter',
    'model','openai/gpt-6.1-sol','effort','high'),'the latest source for a destination wins');

select is(pg_temp.err(format($q$select pg_temp.write(5,3,%L,'atum','nguyet-thuc','max')$q$,current_setting('m.mac_a'))),
  'P0001:matrix_invalid','Max is not an Atum-billed effort');
select is(pg_temp.err(format($q$select pg_temp.write(5,3,%L,'atum','openai/gpt-6.1-sol','high')$q$,current_setting('m.mac_a'))),
  'P0001:matrix_invalid','an Atum choice names a policy alias, not a provider model');
select is(pg_temp.err($q$select pg_temp.write(5,3,'cloud','chatgpt_plan','gpt-6-luna','medium')$q$),
  'P0001:matrix_invalid','cloud accepts only the Atum source');
select is(pg_temp.err($q$select pg_temp.write(5,3,'cloud','own_key:openrouter','openai/gpt-6.1-sol','medium')$q$),
  'P0001:matrix_invalid','a cloud own-key choice is refused');
select is(pg_temp.err(format($q$select atum.matrix_model_destination_write(%L,%L,
  jsonb_build_object('profile','atum.model-choice/1.3','requestId',pg_temp.req(5),'expectedRevision',3,
    'policyDigest',%L,'accessToken','synthetic',
    'choice',jsonb_build_object('destination',%L,'source','atum','model','nguyet-thuc','effort','low')))$q$,
  current_setting('f.owner'),current_setting('f.agent'),current_setting('m.digest'),current_setting('m.mac_a'))),
  'P0001:matrix_invalid','a secret-shaped field is refused before storage');
select is(pg_temp.err(format($q$select pg_temp.write(5,3,%L,'atum','nguyet-thuc','low')$q$,
    'mac:'||current_setting('m.other'))),'P0001:matrix_not_found',
  'another owner''s device is not a destination');
select is(pg_temp.err($q$select pg_temp.write(5,3,'mac:55555555-5555-4555-8555-555555555555','atum','nguyet-thuc','low')$q$),
  'P0001:matrix_not_found','a revoked device is not a destination');
select is(pg_temp.err($q$select pg_temp.write(5,3,'mac:never-enrolled','atum','nguyet-thuc','low')$q$),
  'P0001:matrix_not_found','an unknown device is not a destination');
select is(pg_temp.write(5,3,current_setting('m.mac_a'),'atum','gemini','low')->'_modelChoiceError'->>'reason',
  'model_unavailable','a retired catalogue alias is refused, never silently mapped');
select is(pg_temp.write(6,3,current_setting('m.mac_a'),'atum','nguyet-thuc','low',repeat('f',64))
    ->'_modelChoiceError'->>'reason','policy_changed','a stale policy digest requires a fresh offer');
select is((select (r->>'revision')::integer from (select pg_temp.read() r) s),3,
  'no refused request advanced the revision');
select is((select count(*)::integer from atum_private.matrix_model_destination_requests),3,
  'only accepted writes consume replay IDs');
select is(pg_temp.err(format('select atum.matrix_model_destination_read(%L,%L)',gen_random_uuid(),current_setting('f.agent'))),
  'P0001:matrix_denied','another owner cannot read the destination record');
select is(pg_temp.err(format('select atum.matrix_model_destination_read(%L,%L)',current_setting('f.other_owner'),current_setting('f.agent'))),
  'P0001:matrix_not_found','nor can another owner address this agent');

-- ── Cloud destination: the same eligibility as dispatch, never an alias dispatch refuses ──
select is(pg_temp.write(7,3,'cloud','atum','nhat-thuc','medium')->'_modelChoiceError'->>'reason','model_unavailable',
  'with dispatch aliases ["default"] a cloud choice of Nhật Thực is refused');
select is(pg_temp.write(8,3,'cloud','atum','nguyet-thuc','medium')->'_modelChoiceError'->>'reason','model_unavailable',
  'so is a named Nguyệt Thực until dispatch names it');
select is((select count(*)::integer from atum_private.matrix_model_choices),0,'a refused cloud choice stores nothing');

update atum_private.cloud_dispatch_policy set aliases='["default","nguyet-thuc"]'::jsonb;
create temporary table cloud_luna on commit drop as select pg_temp.write(9,3,'cloud','atum','nguyet-thuc','high') r;
select ok((select (r->>'revision')::integer=4 from cloud_luna),'a dispatch-allowed cloud choice advances the revision by one');
select ok((select r->'choices' @> jsonb_build_array(jsonb_build_object('destination','cloud','source','atum',
    'model','nguyet-thuc','effort','high')) and jsonb_array_length(r->'choices')=3 from cloud_luna),
  'the cloud choice sits beside the Mac choices');
select ok((select model='nguyet-thuc' and effort='high' and revision=1 from atum_private.matrix_model_choices
    where owner=current_setting('f.owner')::uuid and agent=current_setting('f.agent')::uuid),
  'the cloud destination is the 1.1 cloud choice row that grant resolution reads');
select is(atum_private.matrix_model_grant_resolve(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid)->>'alias',
  'nguyet-thuc','dispatch resolves the grant from the choice written through the destination route');

-- The flip: Nhật Thực becomes selectable by a data change alone.
select is(pg_temp.write(10,4,'cloud','atum','nhat-thuc','medium')->'_modelChoiceError'->>'reason','model_unavailable',
  'Nhật Thực is still refused while dispatch does not name it');
update atum_private.cloud_dispatch_policy set aliases='["default","nguyet-thuc","nhat-thuc"]'::jsonb;
select is((pg_temp.write(11,4,'cloud','atum','nhat-thuc','medium')->>'revision')::integer,5,
  'after the dispatch data change, and no other change, the same write is accepted');

-- The 1.1 route and the 1.3 route fence each other.
select is((atum.matrix_model_choice_write(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
    jsonb_build_object('profile','atum.model-choice/1.1','requestId',pg_temp.req(13),'expectedRevision',2,
      'policyDigest',current_setting('m.digest'),
      'choice',jsonb_build_object('v',2,'source','atum','model','nguyet-thuc','effort','low')))->>'revision')::integer,3,
  'the 1.1 route still writes the cloud choice at its own revision');
select is((select (r->>'revision')::integer from (select pg_temp.read() r) s),6,
  'and that write moved the agent-wide destination revision, so a stale 1.3 holder is fenced');
select is(pg_temp.write(14,5,current_setting('m.mac_a'),'atum','nguyet-thuc','low')->'_modelChoiceError'->>'revision','6',
  'a 1.3 write holding the pre-1.1-write revision is refused with the current one');

-- ── A revoked Mac stops being emitted ──
update atum_private.device_services set state='revoked',revoked_at=clock_timestamp()
  where device_service_id='33333333-3333-4333-8333-333333333333';
select ok((select not (r->'choices' @> jsonb_build_array(jsonb_build_object('destination',current_setting('m.mac_b'))))
    and (select count(*) from jsonb_array_elements(r->'choices') c where c->>'destination' like 'mac:%')=1
  from (select pg_temp.read() r) s),'a revoked device''s choice is no longer emitted');

-- ── Daily cap: stored, fenced, replayable; spend state is derived ──
create temporary table cap_row on commit drop as select pg_temp.cap(20,6,1000) r;
select ok((select (r->>'revision')::integer=7 and (r->'dailyCap'->>'dailyProtons')::integer=1000 from cap_row),
  'a cap write is fenced by the same agent-wide revision and returns the snapshot');
select is(pg_temp.cap(20,6,1000),(select r from cap_row),'an exact cap request replays');
select is(pg_temp.cap(21,6,5)->'_modelChoiceError'->>'reason','revision_conflict','a stale cap write is fenced');
select is(pg_temp.err($q$select atum.matrix_model_daily_cap_write(
  current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
  jsonb_build_object('profile','atum.model-choice/1.3','requestId',pg_temp.req(22),'expectedRevision',7,'dailyProtons',-1))$q$),
  'P0001:matrix_invalid','a negative cap is refused');
select is(pg_temp.err($q$select atum.matrix_model_daily_cap_write(
  current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
  jsonb_build_object('profile','atum.model-choice/1.3','requestId',pg_temp.req(22),'expectedRevision',7,
    'dailyProtons',10,'owner','x'))$q$),'P0001:matrix_invalid','an extra field on a cap write is refused');

select set_config('s.reservation',(select id::text from atum.cloud_admission_reservations
  where owner=current_setting('f.owner')::uuid and agent=current_setting('f.agent')::uuid order by created_at limit 1),true);
select ok(current_setting('s.reservation')<>'','the fixture dispatch holds an admission reservation to attach calls to');
insert into atum.cloud_admission_model_calls(reservation,request_key,alias,ceiling_micro_protons,charged_micro_protons)
  values(current_setting('s.reservation')::uuid,'t-0','default',900000000,799000001);
select is((select r->'spend' from (select pg_temp.read() r) s),
  jsonb_build_object('day',to_char((clock_timestamp() at time zone 'Asia/Ho_Chi_Minh')::date,'YYYY-MM-DD'),
    'usedProtons',800,'state','warning','notice','eighty_percent'),
  '800 of 1,000 Protons (rounded up from 799.000001) is the 80% warning');
insert into atum.cloud_admission_model_calls(reservation,request_key,alias,ceiling_micro_protons,charged_micro_protons,created_at)
  values(current_setting('s.reservation')::uuid,'t-old','default',900000000,900000000,
    (date_trunc('day',clock_timestamp() at time zone 'Asia/Ho_Chi_Minh') - interval '1 minute') at time zone 'Asia/Ho_Chi_Minh');
select is((select (r->'spend'->>'usedProtons')::integer from (select pg_temp.read() r) s),800,
  'a call before 00:00 Asia/Ho_Chi_Minh belongs to the previous day');
insert into atum.cloud_admission_model_calls(reservation,request_key,alias,ceiling_micro_protons,charged_micro_protons)
  values(current_setting('s.reservation')::uuid,'t-1','default',900000000,200000000);
select is((select r->'spend'->>'state' from (select pg_temp.read() r) s),'exhausted',
  'spend at or above the cap is exhausted');
select is((select r->'spend'->>'notice' from (select pg_temp.read() r) s),'exhausted','with the exhausted notice');
select ok((select (r->'spend'->>'usedProtons')::bigint>=(r->'dailyCap'->>'dailyProtons')::bigint from (select pg_temp.read() r) s),
  'the contract invariant holds: exhausted implies spend >= cap');
select is((pg_temp.cap(23,7,0)->'spend')->>'state','normal','cap 0 is uncapped and always normal');
select is((pg_temp.cap(24,8,999)->'spend')->>'state','exhausted','a lowered cap reclassifies spend');
select is((pg_temp.cap(25,9,1100)->'spend')->>'state','warning','1,000 of 1,100 is at least 80%');
select is((pg_temp.cap(26,10,1251)->'spend')->>'state','normal','1,000 of 1,251 is below 80% (1,000.8 is the threshold)');
select is((pg_temp.cap(27,11,1250)->'spend')->>'state','warning','1,000 of 1,250 is exactly 80%');

select * from finish();
rollback;
