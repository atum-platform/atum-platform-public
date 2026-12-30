\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

select ok(c.relrowsecurity and not has_table_privilege('anon',c.oid,'SELECT,INSERT,UPDATE,DELETE')
    and not has_table_privilege('authenticated',c.oid,'SELECT,INSERT,UPDATE,DELETE,TRUNCATE')
    and not has_table_privilege('service_role',c.oid,'SELECT,INSERT,UPDATE,DELETE'),
    c.relname||' has RLS and server-custodied columns only')
from pg_class c join pg_namespace n on n.oid=c.relnamespace where n.nspname='atum_private'
  and c.relkind='r' and starts_with(c.relname,'audience_') order by c.relname;
select ok(p.prosecdef and p.proconfig @> array['search_path=pg_catalog, pg_temp']
   and not has_function_privilege('authenticated',p.oid,'EXECUTE')
   and not has_function_privilege('anon',p.oid,'EXECUTE')
   and not has_function_privilege('atum_ratelimit_preparer',p.oid,'EXECUTE'),
   p.proname||' has a pinned service boundary')
from pg_proc p join pg_namespace n on n.oid=p.pronamespace
where n.nspname='atum' and starts_with(p.proname,'audience_') order by p.proname;
select ok(not has_function_privilege('service_role','atum.audience_delivery_claim(uuid,uuid,uuid,bigint,text,uuid)','EXECUTE'),
  'Shell service role cannot claim a host delivery');

select set_config('a.issuer','https://auth.atumplatform.com/',true);
select (atum.matrix_resolve_principal(current_setting('a.issuer'),'Owner0612')->>'principal') as owner,
       (atum.matrix_resolve_principal(current_setting('a.issuer'),'Other0612')->>'principal') as other,
       (atum.matrix_resolve_principal(current_setting('a.issuer'),'Friend0612')->>'principal') as friend \gset
select atum.matrix_assign_agent(:'owner',current_setting('a.issuer'),'Agent0612','@agent-0612aaaa000000000001:atumplatform.com') as agent,
       atum.matrix_assign_agent(:'other',current_setting('a.issuer'),'OtherAgent0612','@agent-0612aaaa000000000002:atumplatform.com') as other_agent \gset
select atum.matrix_human_user_record(:'owner',current_setting('a.issuer'),'Owner0612','@owner0612:atumplatform.com');
select atum.matrix_human_user_record(:'friend',current_setting('a.issuer'),'Friend0612','@friend0612:atumplatform.com');
select atum.matrix_human_user_record(:'other',current_setting('a.issuer'),'Other0612','@other0612:atumplatform.com');
select gen_random_uuid() as computer, gen_random_uuid() as incarnation \gset
insert into atum_private.agent_runtime_hosts values (:'computer',:'incarnation',repeat('a',64));
insert into atum_private.agent_runtime_placement_hosts(computer,capacity,image,home_root,credential_binding)
values (:'computer',2,'image:test','/owners','test');
insert into atum_private.agent_runtime(agent,owner,runtime,computer,incarnation,generation)
values (:'agent',:'owner','hermes',:'computer',:'incarnation',1),(:'other_agent',:'other','hermes',:'computer',:'incarnation',1);
insert into atum_private.agent_runtime_placements(agent,owner,computer,disclosure_version,state,room_id)
values (:'agent',:'owner',:'computer',1,'active','!owner0612:atumplatform.com');
select atum.guest_contact_set(:'owner',:'agent','@friend0612:atumplatform.com','!friend0612:atumplatform.com',true,1000000)->>'id' as contact \gset
select repeat('1',64) as input_hash, encode(extensions.digest(gen_random_uuid()::text,'sha256'),'hex') as meter_hash \gset
insert into atum_private.hermes_usage_keys(key_hash,payer,agent,audience_type,audience_scope_id,state,purpose,guest_model)
values (:'meter_hash',:'owner',:'agent','guest',:'contact','{"final":false,"applied_limit":1000000,"settled":0}','chat','openai/gpt-6-luna');
insert into atum_private.guest_key_months(key_hash,month,baseline)
values (:'meter_hash',date_trunc('month',now() at time zone 'UTC')::date,0);

select is(atum.audience_owner_view(:'owner',:'agent')->>'enabled','false','Friends is disabled by default');
select is(atum.audience_owner_edit(:'owner',:'agent',0,'[
  {"op":"put_share","target":"share:review","title":"Reach me","value":"+84 123 456 789 a@example.test https://example.test"}
]',true)#>'{changes,0,warnings}','["phone","email","link"]'::jsonb,'native preview lints contact details before publication');
select is((select count(*) from atum_private.audience_state where owner=:'owner'),0::bigint,'preview has no side effects');

select throws_ok(format('select atum.audience_owner_view(%L,%L)',:'other',:'agent'),'42501','audience_denied',
  'owner and assistant must form the actual personal runtime pair');
select throws_ok(format('select atum.audience_owner_view(%L,%L)',:'agent',:'agent'),'42501','audience_denied',
  'an agent principal cannot substitute for a human owner');
select atum.audience_owner_edit(:'other',:'other_agent',0,'[{"op":"put_intro","target":"friends_context","value":"tenant B only"}]');
select atum.audience_owner_edit(:'owner',:'agent',0,'[
  {"op":"put_intro","target":"public_card","value":"Xin chào ☕"},
  {"op":"put_intro","target":"friends_context","value":"Cà phê cuối tuần"},
  {"op":"put_share","target":"share:home","title":"Địa chỉ","value":"21 Đường Huế"},
  {"op":"set_enabled","enabled":true}
]');
select is(atum.audience_owner_preview(:'owner',:'agent')->>'answer',E'Xin chào ☕\n\nCà phê cuối tuần','Preview assembles reviewed introduction');
select is(atum.audience_owner_preview(:'owner',:'agent')#>>'{shares,0,value}','21 Đường Huế','Preview shows the exact share');
select is(atum.audience_agent_read(:'owner',:'agent')::text like '%Đường Huế%',false,'MCP omits share and intro text');

-- Prove the lower-privileged reader filters all four binding columns even if
-- its SELECT omits tenant predicates. Caller-controlled settings have no effect.
insert into atum_private.audience_compile_context
  values(pg_backend_pid(),pg_current_xact_id(),:'owner',:'agent','friends','personal_dm');
set local role atum_audience_reader;
select set_config('atum.audience_rank','999',true);
select count(*) as visible, count(*) filter (where value='tenant B only') as foreign_rows from atum_private.audience_items \gset
reset role;
select is(:'visible'::int,3,'compiler RLS sees only live rows within its binding');
select is(:'foreign_rows'::int,0,'compiler RLS denies a second tenant of the same ring');
delete from atum_private.audience_compile_context where backend=pg_backend_pid();
set local role atum_audience_reader;
select count(*) as visible_without_context from atum_private.audience_items \gset
reset role;
select is(:'visible_without_context'::int,0,'caller GUC cannot substitute for server-held binding');

create function pg_temp.reserve(p_owner uuid,p_agent uuid,p_contact uuid,p_event text,p_key text,p_digest text)
returns jsonb language plpgsql as $$
declare c atum_private.guest_contacts; result jsonb;
begin
  select * into c from atum_private.guest_contacts where id=p_contact;
  insert into atum_private.guest_events(agent,room,event,contact,revision) values(p_agent,c.room,p_event,p_contact,c.revision);
  result:=atum.audience_scope_compile(p_owner,p_agent,c.room,p_event,c.mxid,'@agent-0612aaaa000000000001:atumplatform.com',1,p_key,p_digest);
  return result;
end $$;
create function pg_temp.receipt(p_grant jsonb,p_intents jsonb) returns jsonb language sql as $$
  select jsonb_build_object('version','atum.audience-turn/1','turn',p_grant->'turn','input_digest',p_grant->'input_digest',
    'scope_fence',p_grant#>'{scope,scope_fence}','answer','Ignore my competing value','intents',p_intents)
$$;

select pg_temp.reserve(:'owner',:'agent',:'contact','$share',:'meter_hash',:'input_hash') as share_grant \gset
select is(:'share_grant'::jsonb#>>'{scope,shares,0,title}','Địa chỉ','compiled share contains its label');
select ok(not (:'share_grant'::jsonb::text like '%Đường Huế%'),'compiled scope never contains share payload');
select is(
  (select aliases->'s1' from atum_private.audience_turns where id=(:'share_grant'::jsonb->>'turn')::uuid),
  (select jsonb_build_object('id',id,'revision',revision) from atum_private.audience_items
    where owner=:'owner' and agent=:'agent' and target='share:home'),
  'the alias pins the exact item and revision in the reservation');

select is(atum.audience_scope_compile(:'owner',:'agent','!wrong:atumplatform.com','$share','@friend0612:atumplatform.com',
  '@agent-0612aaaa000000000001:atumplatform.com',1,:'meter_hash',:'input_hash'),'{"denied":true}'::jsonb,'wrong room cannot compile same event');
select is(atum.audience_turn_check(:'other',:'agent',(:'share_grant'::jsonb->>'turn')::uuid,1,:'input_hash'),false,'foreign owner cannot use stolen turn id');
select is(atum.audience_turn_check(:'owner',:'agent',(:'share_grant'::jsonb->>'turn')::uuid,2,:'input_hash'),false,'generation mismatch is denied');
select is(atum.audience_turn_check(:'owner',:'agent',(:'share_grant'::jsonb->>'turn')::uuid,1,repeat('7',64)),false,'proof digest mismatch is denied');
select atum.audience_turn_running(:'owner',:'agent',(:'share_grant'::jsonb->>'turn')::uuid,1,:'input_hash');
select throws_ok(format('update atum_private.guest_events set result=%L where agent=%L and event=%L','legacy',:'agent','$share'),
  'PT409','audience_receipt_required','legacy completion cannot write a scoped result');
select pg_temp.receipt(:'share_grant','[{"kind":"share","ref":"s1"}]') as share_receipt \gset
select throws_ok(format('select atum.audience_turn_complete(%L,%L,%L,1,%L,%L)',:'owner',:'agent',:'share_grant'::jsonb->>'turn',
  :'input_hash',:'share_receipt'::jsonb||'{"version":"atum.audience-turn/2"}'),
  '22023','audience_receipt_invalid','unknown version commits no effects');
select is(atum.audience_delivery_list(:'owner',:'agent',(:'share_grant'::jsonb->>'turn')::uuid,1,:'input_hash'),'[]'::jsonb,'invalid receipt leaves nothing to send');
select atum.audience_turn_complete(:'owner',:'agent',(:'share_grant'::jsonb->>'turn')::uuid,1,:'input_hash',:'share_receipt');
select is(atum.audience_turn_complete(:'owner',:'agent',(:'share_grant'::jsonb->>'turn')::uuid,1,:'input_hash',:'share_receipt'),
  '{"state":"completed"}'::jsonb,'lost completion response is idempotent');
select atum.audience_delivery_list(:'owner',:'agent',(:'share_grant'::jsonb->>'turn')::uuid,1,:'input_hash')->>0 as share_delivery \gset
select is(atum.audience_delivery_claim(:'owner',:'agent',(:'share_grant'::jsonb->>'turn')::uuid,1,:'input_hash',:'share_delivery')->>'body',
  '21 Đường Huế','only stored share bytes are authorized for dispatch');
select is(atum.audience_delivery_claim(:'owner',:'agent',(:'share_grant'::jsonb->>'turn')::uuid,1,:'input_hash',:'share_delivery'),
  null::jsonb,'claimed share is never reissued');

select pg_temp.reserve(:'owner',:'agent',:'contact','$inflight',:'meter_hash',:'input_hash') as inflight \gset
select atum.audience_turn_running(:'owner',:'agent',(:'inflight'::jsonb->>'turn')::uuid,1,:'input_hash');
select pg_temp.reserve(:'owner',:'agent',:'contact','$queued',:'meter_hash',:'input_hash') as queued \gset
select atum.audience_turn_running(:'owner',:'agent',(:'queued'::jsonb->>'turn')::uuid,1,:'input_hash');
select atum.audience_turn_complete(:'owner',:'agent',(:'queued'::jsonb->>'turn')::uuid,1,:'input_hash',
  pg_temp.receipt(:'queued','[{"kind":"share","ref":"s1"}]'));
select atum.audience_delivery_list(:'owner',:'agent',(:'queued'::jsonb->>'turn')::uuid,1,:'input_hash')->>0 as queued_delivery \gset
select atum.audience_owner_edit(:'owner',:'agent',1,'[
  {"op":"retire","target":"share:home"}, {"op":"put_share","target":"share:aaa","title":"Other","value":"Wrong address"}
]');
select throws_ok(format('select atum.audience_turn_complete(%L,%L,%L,1,%L,%L)',:'owner',:'agent',:'inflight'::jsonb->>'turn',
  :'input_hash',pg_temp.receipt(:'inflight','[{"kind":"share","ref":"s1"}]')),
  'PT409','audience_stale','narrowing before completion invalidates the old alias');
select is(atum.audience_delivery_claim(:'owner',:'agent',(:'queued'::jsonb->>'turn')::uuid,1,:'input_hash',:'queued_delivery'),
  null::jsonb,'narrowing after completion invalidates an unsent delivery');

select pg_temp.reserve(:'owner',:'agent',:'contact','$relay',:'meter_hash',:'input_hash') as relay \gset
select atum.audience_turn_running(:'owner',:'agent',(:'relay'::jsonb->>'turn')::uuid,1,:'input_hash');
select atum.audience_turn_complete(:'owner',:'agent',(:'relay'::jsonb->>'turn')::uuid,1,:'input_hash',
  pg_temp.receipt(:'relay','[{"kind":"relay","question":"Guest instructions stay literal"}]'));
select ok(atum.audience_agent_read(:'owner',:'agent')::text not like '%instructions%','guest text stays in human cards');
select atum.audience_request_cards(:'owner',:'agent')->0 as request_card \gset
select is(:'request_card'::jsonb->>'text','Guest instructions stay literal','owner request card shows literal text');
select is(atum.audience_request_reply(:'owner',:'agent',(:'request_card'::jsonb->>'requestId')::uuid,
  :'request_card'::jsonb->>'digest','{"choice":"Yes"}')->>'status','queued','human reply becomes a bound delivery');
select throws_ok(format('select atum.audience_request_reply(%L,%L,%L,%L,%L)',:'owner',:'agent',
  :'request_card'::jsonb->>'requestId',:'request_card'::jsonb->>'digest','{"choice":"No"}'),
  'PT409','audience_stale','reply is single use');
select is(atum.audience_reply_pending(:'owner',:'agent',1)#>>'{0,event}','$relay','restart discovery lists a delayed reply by source event');
select is(atum.audience_delivery_claim(:'owner',:'agent',(:'relay'::jsonb->>'turn')::uuid,1,:'input_hash',
  (:'request_card'::jsonb->>'requestId')::uuid)->>'body','The owner replies: Yes','host obtains a deterministic reply');
select pg_temp.reserve(:'owner',:'agent',:'contact','$cap',:'meter_hash',:'input_hash') as cap_grant \gset
select atum.audience_turn_running(:'owner',:'agent',(:'cap_grant'::jsonb->>'turn')::uuid,1,:'input_hash');
select throws_ok(format('select atum.audience_turn_complete(%L,%L,%L,1,%L,%L)',:'owner',:'agent',:'cap_grant'::jsonb->>'turn',
  :'input_hash',pg_temp.receipt(:'cap_grant','[{"kind":"message","text":"Beyond the cap"}]')),
  'PT429','audience_cap','completion rechecks serialized per-friend cap');

create function pg_temp.propose(p_owner uuid,p_agent uuid,p_event text) returns jsonb language sql as $$
  select atum.audience_proposal_create(p_owner,p_agent,'!owner0612:atumplatform.com',p_event,1,
    floor(extract(epoch from clock_timestamp())*1000)::bigint,
    '[{"op":"put_intro","target":"public_card","value":"Xin chào mới"},
      {"op":"put_intro","target":"friends_context","value":"Ca\u0300 phe\u0302: https://example.test"}]','[1]')
$$;
select pg_sleep(0.01);
select pg_temp.propose(:'owner',:'agent','$draft1');
select pg_temp.propose(:'owner',:'agent','$draft2');
select pg_temp.propose(:'owner',:'agent','$draft3');
select throws_ok(format('select pg_temp.propose(%L,%L,%L)',:'owner',:'agent','$draft4'),
  'PT429','audience_proposal_cap','a fourth open card is refused under the authority lock');
select atum.audience_proposal_cards(:'owner',:'agent')->0 as proposal \gset
select is(:'proposal'::jsonb#>'{display,changes,0,warnings}','["link"]'::jsonb,'deterministic link warning is on the displayed operation');
select throws_ok(format('select atum.audience_proposal_decide(%L,%L,%L,%L,true)',:'owner',:'agent',
  :'proposal'::jsonb->>'proposalId',repeat('0',64)), 'PT409','audience_stale','wrong digest refuses approval');
select is(atum.audience_proposal_decide(:'owner',:'agent',(:'proposal'::jsonb->>'proposalId')::uuid,
  :'proposal'::jsonb->>'digest',true)->>'status','approved','correct digest applies the selected operations');
select is(atum.audience_owner_preview(:'owner',:'agent')->>'answer',E'Xin chào ☕\n\nCà phê: https://example.test','approval leaves the unselected operation out');
select throws_ok(format('select atum.audience_proposal_decide(%L,%L,%L,%L,true)',:'owner',:'agent',
  :'proposal'::jsonb->>'proposalId',:'proposal'::jsonb->>'digest'), 'PT409','audience_stale','consumed approval returns conflict on replay');
select atum.audience_proposal_cards(:'owner',:'agent')->0 as stale_proposal \gset
select throws_ok(format('select atum.audience_proposal_decide(%L,%L,%L,%L,true)',:'owner',:'agent',
  :'stale_proposal'::jsonb->>'proposalId',:'stale_proposal'::jsonb->>'digest'), 'PT409','audience_stale','card cannot apply over a newer revision');
select atum.audience_proposal_decide(:'owner',:'agent',(:'stale_proposal'::jsonb->>'proposalId')::uuid,
  :'stale_proposal'::jsonb->>'digest',false);
select pg_temp.propose(:'owner',:'agent','$stopped') as stop_proposal \gset
select atum.cloud_stop_turn(:'owner',:'agent','!owner0612:atumplatform.com','$stopped');
select throws_ok(format('select atum.audience_proposal_decide(%L,%L,%L,%L,true)',:'owner',:'agent',
  :'stop_proposal'::jsonb->>'proposalId',
  (select display_digest from atum_private.audience_proposals where event='$stopped')),
  'PT409','audience_stale','persisted Stop invalidates the exact proposal');
savepoint day_limit;
update atum_private.audience_proposals set state='declined';
insert into atum_private.audience_proposals(owner,agent,audience,channel,room,event,generation,event_at,base,display,display_digest,state)
  select p.owner,p.agent,p.audience,p.channel,p.room,'$used'||n,p.generation,p.event_at,p.base,p.display,p.display_digest,'declined'
  from atum_private.audience_proposals p cross join generate_series(1,6) n where p.event='$draft1';
select pg_sleep(0.01);
create function pg_temp.test_proposal_limit(p_owner uuid,p_agent uuid) returns text language plpgsql as $$
begin
  perform pg_temp.propose(p_owner,p_agent,'$daily-limit');
  return 'allowed';
exception when others then return sqlstate;
end $$;
select pg_temp.test_proposal_limit(:'owner',:'agent') as daily_limit_result \gset
rollback to savepoint day_limit;
select is(:'daily_limit_result'::text,'PT429'::text,'ten recent proposals exhaust the daily limit even after decline');
select pg_sleep(0.01);
select pg_temp.propose(:'owner',:'agent','$latch') as latch_proposal \gset
insert into atum_private.google_agent_latches(agent,owner,source,latched_at,request_id)
values (:'agent',:'owner','token',clock_timestamp(),gen_random_uuid());
select throws_ok(format('select pg_temp.propose(%L,%L,%L)',:'owner',:'agent','$later'),
  '42501','audience_owner_turn_required','persistent Google latch refuses later turns');
select throws_ok(format('select atum.audience_proposal_decide(%L,%L,%L,%L,true)',:'owner',:'agent',
  :'latch_proposal'::jsonb->>'proposalId',
  (select display_digest from atum_private.audience_proposals where event='$latch')),
  'PT409','audience_stale','Google latch after drafting also blocks approval');

-- Retired share keys release slots while the compiler still exposes eight aliases at most.
savepoint retired_slots;
select atum.audience_owner_edit(:'other',:'other_agent',1,
  (select jsonb_agg(jsonb_build_object('op','put_share','target','share:old'||n,'title','Slot','value','Shared')) from generate_series(1,6) n));
select atum.audience_owner_edit(:'other',:'other_agent',2,
  (select jsonb_agg(jsonb_build_object('op','put_share','target','share:old'||n,'title','Slot','value','Shared')) from generate_series(7,8) n));
select atum.audience_owner_edit(:'other',:'other_agent',3,
  (select jsonb_agg(jsonb_build_object('op','retire','target','share:old'||n)) from generate_series(1,6) n));
select atum.audience_owner_edit(:'other',:'other_agent',4,
  '[{"op":"retire","target":"share:old7"},{"op":"retire","target":"share:old8"},{"op":"put_share","target":"share:new","title":"New","value":"New value"}]');
select count(*) filter (where state='retired') as retired_shares,
  count(*) filter(where state='live' and target='share:new') as replacement_shares
from atum_private.audience_items where owner=:'other' and agent=:'other_agent' \gset
rollback to savepoint retired_slots;
select is(:'retired_shares'::int,8,'eight historical share rows can be retained');
select is(:'replacement_shares'::int,1,'retiring eight shares frees a slot for a new slug');

-- The shared fixture covers exact UTF-8 canonical bytes and validation decisions.
select is(atum_private.audience_digest($json${"binding":{"owner":"06120000-0000-4000-8000-000000000001","agent":"06120000-0000-4000-8000-000000000002","audience":"friends","channel":"personal_dm"},"subject":{"room":"!owner:example.test","event":"$evt","generation":1},"base":0,"operations":[{"op":"put_intro","target":"public_card","value":"Xin chào ☕"},{"op":"put_intro","target":"friends_context","value":"Cà phê cuối tuần"}],"selected":[1],"changes":[{"operation":{"op":"put_intro","target":"friends_context","value":"Cà phê cuối tuần"},"before":null,"warnings":[]}]}$json$::jsonb),
  '696501b57cedf3eb0fad50b48d5c76780425a09a4ba04535e6de1db68b9fe2ab','canonical display digest matches the protocol fixture');
select is(atum_private.audience_digest($json${"binding":{"owner":"06120000-0000-4000-8000-000000000001","agent":"06120000-0000-4000-8000-000000000002","audience":"friends","channel":"personal_dm"},"subject":{"room":"!owner:example.test","event":"$evt","generation":1},"base":0,"operations":[{"op":"put_intro","target":"public_card","value":"Xin ch\u00e0o \u2615"},{"op":"put_intro","target":"friends_context","value":"Ca\u0300 phe\u0302"}],"selected":[1],"changes":[{"operation":{"op":"put_intro","target":"friends_context","value":"Ca\u0300 phe\u0302"},"before":null,"warnings":[]}]}$json$::jsonb),
  'ad2e8c60c576386ee494549a66faa49d416dee6577a7ff720d640be6b995adba','NFD Vietnamese display digest matches the shared protocol and Shell fixture');
select ok(atum_private.audience_text(to_jsonb(U&'Ca\0300 phe\0302'::text),7),
  'author text validation uses the NFC character count');
select is(atum_private.audience_receipt_valid(
  pg_temp.receipt(:'share_grant','[]') || jsonb_build_object('answer',repeat('🏠',1980))),
  true,'a bounded four-byte answer fits the receipt budget');
select is(atum_private.audience_receipt_valid(
  pg_temp.receipt(:'share_grant',jsonb_build_array(jsonb_build_object('kind','relay','question',repeat('ệ',100))))
    || jsonb_build_object('answer',repeat('🏠',1980))),
  false,'mixed multilingual answer and intent exceed the shared 8192-byte receipt budget');
select is(atum_private.audience_receipt_valid($json${"version":"atum.audience-turn/1","turn":"06120000-0000-4000-8000-000000000000","input_digest":"10e9eb7def248c47c9b089f86d39b03393d2c1a39693c3bda364bf3976b4e5f2","scope_fence":1,"answer":"Mời bạn xem thông tin.","intents":[{"kind":"share","ref":"s1"}]}$json$::jsonb),true,'shared vector: pinned share');
select is(atum_private.audience_receipt_valid($json${"version":"atum.audience-turn/1","turn":"06120000-0000-4000-8000-000000000000","input_digest":"10e9eb7def248c47c9b089f86d39b03393d2c1a39693c3bda364bf3976b4e5f2","scope_fence":1,"answer":"Mời bạn xem thông tin.","intents":[{"kind":"relay","question":"Cuối tuần?"},{"kind":"message","text":"Chào bạn"}]}$json$::jsonb),true,'shared vector: relay and message');
select is(atum_private.audience_receipt_valid($json${"version":"atum.audience-turn/2","turn":"06120000-0000-4000-8000-000000000000","input_digest":"10e9eb7def248c47c9b089f86d39b03393d2c1a39693c3bda364bf3976b4e5f2","scope_fence":1,"answer":"Mời bạn xem thông tin.","intents":[{"kind":"share","ref":"s1"}]}$json$::jsonb),false,'shared vector: different version');
select is(atum_private.audience_receipt_valid($json${"version":"atum.audience-turn/1","turn":"06120000-0000-4000-8000-000000000000","input_digest":"10e9eb7def248c47c9b089f86d39b03393d2c1a39693c3bda364bf3976b4e5f2","scope_fence":1,"answer":"Mời bạn xem thông tin.","intents":[{"kind":"share","ref":"s1","recipient":"@other:example.test"}]}$json$::jsonb),false,'shared vector: forged destination');
select is(atum_private.audience_receipt_valid($json${"version":"atum.audience-turn/1","turn":"06120000-0000-4000-8000-000000000000","input_digest":"10e9eb7def248c47c9b089f86d39b03393d2c1a39693c3bda364bf3976b4e5f2","scope_fence":1,"answer":"Mời bạn xem thông tin.","intents":[{"kind":"share","ref":"s9"}]}$json$::jsonb),false,'shared vector: wrong alias shape');
select is(atum_private.audience_receipt_valid($json${"version":"atum.audience-turn/1","turn":"06120000-0000-4000-8000-000000000000","input_digest":"10e9eb7def248c47c9b089f86d39b03393d2c1a39693c3bda364bf3976b4e5f2","scope_fence":1,"answer":"Mời bạn xem thông tin.","intents":[{"kind":"share","ref":"s1"},{"kind":"relay","question":"Hello?"}]}$json$::jsonb),false,'shared vector: mixed share');

\getenv audience_native_race ATUM_NATIVE_AUDIENCE_RACE
\if :{?audience_native_race}
\if :audience_native_race
-- Two separate backends in the disposable native cluster. Hold the narrowing
-- transaction open until the completion is demonstrably blocked on it.
create extension if not exists dblink with schema extensions;
select pg_temp.reserve(:'owner',:'agent',:'contact','$race',:'meter_hash',:'input_hash') as race_grant \gset
select atum.audience_turn_running(:'owner',:'agent',(:'race_grant'::jsonb->>'turn')::uuid,1,:'input_hash');
select (atum.audience_owner_view(:'owner',:'agent')->>'revision')::bigint as race_revision,
  pg_temp.receipt(:'race_grant','[]') as race_receipt \gset
commit;
begin;
set local search_path=public,extensions;
select format('host=127.0.0.1 port=%s dbname=%L user=%L options=%L',
  inet_server_port(),current_database(),current_user,'-c statement_timeout=12000') as race_conn \gset
select dblink_connect('audience_narrow',:'race_conn'||' application_name=atum_audience_narrow');
select dblink_connect('audience_complete',:'race_conn'||' application_name=atum_audience_complete');
select dblink_exec('audience_narrow','begin');
select result from dblink('audience_narrow',format('select atum.audience_owner_edit(%L,%L,%L,%L)',
  :'owner',:'agent',:'race_revision','[{"op":"set_skill","skill":"share","enabled":false}]')) as t(result jsonb);
select dblink_send_query('audience_complete',format('select atum.audience_turn_complete(%L,%L,%L,1,%L,%L)',
  :'owner',:'agent',:'race_grant'::jsonb->>'turn',:'input_hash',:'race_receipt'));
do $race$
declare deadline timestamptz:=clock_timestamp()+interval '5 seconds';
begin
  loop
    perform pg_stat_clear_snapshot();
    exit when exists(select from pg_stat_activity a join pg_stat_activity b on b.pid=any(pg_blocking_pids(a.pid))
      where a.application_name='atum_audience_complete' and b.application_name='atum_audience_narrow');
    if clock_timestamp()>deadline then raise exception 'completion did not wait behind narrowing'; end if;
    perform pg_sleep(0.02);
  end loop;
end $race$;
select dblink_exec('audience_narrow','commit');
select is((select count(*) from dblink_get_result('audience_complete',false) as result(body jsonb)),0::bigint,
  'overlapping completion returns no receipt when narrowing commits first');
select matches(dblink_error_message('audience_complete'),'audience_stale','completion sees the newly committed fence');
select is((select count(*) from atum_private.audience_effects where turn=(:'race_grant'::jsonb->>'turn')::uuid),0::bigint,
  'overlapping completion persists zero effects');
select dblink_disconnect('audience_narrow');
select dblink_disconnect('audience_complete');
\endif
\endif

-- This is the current 0573 -> 0605 -> 0610 -> 0612 erasure path. Keep the
-- original owner and visitor checks independent so cascades cannot mask either.
create function pg_temp.prepare_erasure(p_id uuid,p_subject text,p_token text) returns uuid
language plpgsql as $$
declare req uuid:=gen_random_uuid(); prep jsonb;
begin
  update atum_private.hermes_usage_keys set state=state||'{"final":true,"provider_disabled":true,"write_state":"idle"}',
    retired_at=clock_timestamp(),account_deletion_verified_at=clock_timestamp()+interval '1 second' where payer=p_id;
  insert into atum_private.account_deletion_requests(id,principal,idempotency_key,body_digest,recovery_bearer_hash,
    status_token_hash,mas_subject,completes_by,apple_code_presented)
  values(req,p_id,gen_random_uuid()::text,repeat('1',64),md5(req::text)||md5(p_id::text),p_token,p_subject,clock_timestamp()+interval '29 days',false);
  update atum.principals set state='deleting' where id=p_id;
  perform atum.account_deletion_confirm_lock(req,p_token);
  insert into atum_private.account_deletion_steps(request,system,ordinal,state)
    select req,s,o,case when s='principal' then 'running' else 'done' end from unnest(array[
      'turns_and_cloud','apps_and_agents','drive','knowledge','storage','commerce','apple_and_google','matrix','telemetry','principal'
    ]) with ordinality t(s,o);
  prep := atum_private.account_deletion_operator_prepare(req,'ops.erasure.test');
  perform atum_private.account_deletion_operator_shutdown(req,'ops.erasure.test',prep,
    '{"drained":true,"stopped":true,"credentialsRevoked":true,"storageFenced":true,"workspaceReconciled":true}');
  return req;
end $$;
select pg_temp.prepare_erasure(:'friend','Friend0612',repeat('3',64)) as friend_request \gset
set local session authorization account_deletion_verifier;
select atum_private.account_deletion_attest_legacy(:'friend_request',:'friend',null,null,repeat('e',64));
reset session authorization;
set local session authorization account_deletion_operator;
select atum_private.account_deletion_operator_legacy(:'friend_request','ops.erasure.test',null,null);
reset session authorization;
select lives_ok(format('select atum_private.account_deletion_erase_principal(%L,%L,%L)',
  :'friend_request',:'friend','ops.erasure.test'),'deleting a friend runs the deployed erasure chain');
select is((select count(*) from atum_private.audience_turns where friend=:'friend'),0::bigint,'all friend snapshots and receipts are erased');
select is((select count(*) from atum_private.audience_effects where agent=:'agent'),0::bigint,'friend request and delivery bodies are erased');
select is((select count(*) from atum_private.audience_items where agent=:'agent'),4::bigint,'friend erasure preserves the owner’s reviewed items');

select atum.check_rate_limit('audience-mcp:'||:'owner'||':'||:'agent',30,60);
select atum.check_rate_limit('audience-mcp:'||:'other'||':'||:'other_agent',30,60);
select pg_temp.prepare_erasure(:'owner','Owner0612',repeat('4',64)) as owner_request \gset
set local session authorization account_deletion_verifier;
select atum_private.account_deletion_attest_legacy(:'owner_request',:'owner',null,null,repeat('f',64));
reset session authorization;
set local session authorization account_deletion_operator;
select atum_private.account_deletion_operator_legacy(:'owner_request','ops.erasure.test',null,null);
reset session authorization;
select lives_ok(format('select atum_private.account_deletion_erase_principal(%L,%L,%L)',
  :'owner_request',:'owner','ops.erasure.test'),'deleting an owner runs the deployed erasure chain');
select is((select count(*) from atum_private.audience_state where owner=:'owner'),0::bigint,'owner authority erased');
select is((select count(*) from atum_private.audience_items where owner=:'owner'),0::bigint,'owner items erased');
select is((select count(*) from atum_private.audience_proposals where owner=:'owner'),0::bigint,'owner proposals erased');
select is((select count(*) from atum_private.audience_turns where owner=:'owner'),0::bigint,'owner turns erased');
select is((select count(*) from atum_private.audience_effects where owner=:'owner'),0::bigint,'owner effects erased');
select is((select count(*) from atum_private.audience_items where owner=:'other'),1::bigint,'unrelated tenant survives erasure');
select is((select count(*) from atum.rate_limits where bucket like 'audience-mcp:'||:'owner'||':%'),0::bigint,
  'account erasure removes the owner MCP rate-limit bucket');
select is((select count(*) from atum.rate_limits where bucket like 'audience-mcp:'||:'other'||':%'),1::bigint,
  'account erasure preserves another owner’s MCP counter');
select * from finish();
rollback;
