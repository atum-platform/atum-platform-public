-- 0331 pet companions: owner-private chat memory, the quiet daily limit, the
-- closed "pet" alias and the owner-principal Proton hold/settle. No assistant,
-- room or picker row is created.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

select has_table('atum_private','pet_companions','companion rows are private');
select ok(not has_table_privilege('service_role','atum_private.pet_companions','SELECT')
  and not has_table_privilege('authenticated','atum_private.pet_companions','SELECT'),
  'only the bounded RPCs read companion rows');
select ok(has_function_privilege('service_role','atum.pet_chat_context(uuid,text)','EXECUTE')
  and has_function_privilege('service_role','atum.pet_chat_record(uuid,text,uuid,text,text,jsonb,text)','EXECUTE')
  and has_function_privilege('service_role','atum.pet_chat_personality_write(uuid,text,text)','EXECUTE')
  and has_function_privilege('service_role','atum.pet_chat_personality_claim(uuid,text,text)','EXECUTE')
  and has_function_privilege('service_role','atum.pet_chat_turn_begin(uuid,uuid,text)','EXECUTE')
  and has_function_privilege('service_role','atum.pet_chat_turn_settle(uuid,uuid,text,uuid,bigint)','EXECUTE')
  and not has_function_privilege('authenticated','atum.pet_chat_context(uuid,text)','EXECUTE')
  and not has_function_privilege('anon','atum.pet_chat_turn_begin(uuid,uuid,text)','EXECUTE')
  and not has_function_privilege('service_role','atum_private.pet_chat_owns(uuid,text)','EXECUTE')
  and not has_function_privilege('service_role','atum_private.valid_pet_chat_action(jsonb)','EXECUTE'),
  'pet chat RPCs are service-role only');

insert into atum.principals(id,kind) values
  ('33100000-0000-4000-8000-000000000001','human'),
  ('33100000-0000-4000-8000-000000000002','human');
insert into auth.users(id) values
  ('33100000-0000-4000-8000-000000000011');
-- Matrix-hatched pet: owned by the principal, exactly as 0171 stores it.
insert into atum_private.account_pets(
  pet_id,owner_principal,revision,display_name,description,content_sha256,byte_size
) values(
  '33110000-0000-4000-8000-000000000001','33100000-0000-4000-8000-000000000001',1,
  'Mochi Jr','A small round cloud with opinions',repeat('a',64),100
),(
  '33110000-0000-4000-8000-000000000002','33100000-0000-4000-8000-000000000001',1,
  'Deleted Pet','This pet is soft-deleted',repeat('b',64),100
);
update atum_private.account_pets set deleted_at=now() where pet_id='33110000-0000-4000-8000-000000000002';
-- Legacy desktop-account pet stays readable by its account.
insert into atum_private.account_pets(
  pet_id,account_id,revision,display_name,description,content_sha256,byte_size
) values(
  '33110000-0000-4000-8000-000000000003','33100000-0000-4000-8000-000000000011',1,
  'Desktop Pet','Hatched on the old desktop path',repeat('c',64),100
);

select is(atum.pet_chat_context(
  '33100000-0000-4000-8000-000000000001','personal:33110000-0000-4000-8000-000000000001')->>'display_name',
  'Mochi Jr','a Matrix-owned personal pet resolves by owner principal');
select is(atum.pet_chat_context(
  '33100000-0000-4000-8000-000000000001','personal:33110000-0000-4000-8000-000000000001')->>'description',
  'A small round cloud with opinions','the context carries the owner description');
select is(atum.pet_chat_context(
  '33100000-0000-4000-8000-000000000011','personal:33110000-0000-4000-8000-000000000003')->>'display_name',
  'Desktop Pet','the legacy account CAS still resolves its own pet');
select throws_ok($$select atum.pet_chat_context(
  '33100000-0000-4000-8000-000000000002','personal:33110000-0000-4000-8000-000000000001')$$,
  'P0002','pet_not_found','another principal cannot read a personal pet');
select throws_ok($$select atum.pet_chat_context(
  '33100000-0000-4000-8000-000000000011','personal:33110000-0000-4000-8000-000000000001')$$,
  'P0002','pet_not_found','an account cannot borrow a principal pet');
select throws_ok($$select atum.pet_chat_context(
  '33100000-0000-4000-8000-000000000001','personal:33110000-0000-4000-8000-000000000002')$$,
  'P0002','pet_not_found','a soft-deleted pet is not owned');
select throws_ok($$select atum.pet_chat_context(
  '33100000-0000-4000-8000-000000000001','personal:00000000-0000-4000-8000-000000000000')$$,
  'P0002','pet_not_found','an unknown personal pet is not found');
select is(atum.pet_chat_context(
  '33100000-0000-4000-8000-000000000002','bundled:gigi')->>'display_name','Gigi',
  'bundled house pets resolve for every active owner');
select is(atum.pet_chat_context(
  '33100000-0000-4000-8000-000000000001','bundled:bailey')->>'description','Bernese Mountain Dog',
  'bundled species come from the curated house table');
select is((select count(*) from atum_private.pet_companions),0::bigint,
  'reading a context never creates a companion row');
select throws_ok($$select atum.pet_chat_context(
  '33100000-0000-4000-8000-000000000001','bundled:rex')$$,
  'P0002','pet_not_found','an unknown house slug is not a pet');

create temporary table gigi_first as select atum.pet_chat_record(
  '33100000-0000-4000-8000-000000000001','bundled:gigi',
  '33120000-0000-4000-8000-000000000001','hello','Woof','{"action":"sit"}'::jsonb,
  'Gigi likes sunbeams'
) result;
select is((select result->>'messages_today' from gigi_first),'1','the first chat counts one message');
select is((select jsonb_array_length(result->'recent') from gigi_first),2,'one exchange adds two turns');
select is((select result->'recent'->0->>'role' from gigi_first),'user','the first turn is the user');
select is((select result->'recent'->1->>'role' from gigi_first),'pet','the second turn is the pet');
select is((select result->>'memory_summary' from gigi_first),'Gigi likes sunbeams','the summary is stored');
select is((select result->>'last_message_id' from gigi_first),'33120000-0000-4000-8000-000000000001',
  'the last message id is readable for an idempotent retry');
select is((select result->'last_action' from gigi_first),'{"action":"sit"}'::jsonb,
  'the recorded action is stored with the turn');
select is((select result->>'personality' from gigi_first),'',
  'a house pet has no stored personality; its persona is curated in the Shell');

select is((atum.pet_chat_record(
  '33100000-0000-4000-8000-000000000001','bundled:gigi',
  '33120000-0000-4000-8000-000000000001','hello','Woof','{"action":"sit"}'::jsonb,
  'different summary'))->>'messages_today','1',
  'a replayed message id neither counts nor rewrites memory');
select is((atum.pet_chat_record(
  '33100000-0000-4000-8000-000000000001','bundled:gigi',
  '33120000-0000-4000-8000-000000000001','hello','Woof',null,'different summary'))->'last_action',
  '{"action":"sit"}'::jsonb,
  'a replayed message id returns the action recorded with it');
select is(jsonb_array_length((atum.pet_chat_context(
  '33100000-0000-4000-8000-000000000001','bundled:gigi'))->'recent'),2,
  'a replayed message id appends no turns');
select is((select count(*) from atum_private.pet_companions
  where owner_principal='33100000-0000-4000-8000-000000000001' and pet_key='bundled:gigi'),1::bigint,
  'a principal chat writes one principal-keyed companion row');

select is((atum.pet_chat_personality_write(
  '33100000-0000-4000-8000-000000000001','personal:33110000-0000-4000-8000-000000000001',
  'Gentle, hungry, unbothered by deadlines'))->>'personality',
  'Gentle, hungry, unbothered by deadlines','a hatched pet personality is stored');
select is((atum.pet_chat_personality_claim(
  '33100000-0000-4000-8000-000000000001','personal:33110000-0000-4000-8000-000000000001',
  'Fallback Mochi'))->>'claimed','false',
  'an existing personality is never claimed for another paid generation');
select is((atum.pet_chat_personality_claim(
  '33100000-0000-4000-8000-000000000001','bundled:bailey',
  'Bailey fallback'))->>'claimed','true',
  'the first chat claims the one lazy personality generation');
select is((atum.pet_chat_personality_claim(
  '33100000-0000-4000-8000-000000000001','bundled:bailey',
  'A second generation'))->'personality','"Bailey fallback"'::jsonb,
  'a concurrent first chat adopts the claim instead of paying again');
select is((atum.pet_chat_context(
  '33100000-0000-4000-8000-000000000001','bundled:bailey'))->>'personality','Bailey fallback',
  'the claim stores the deterministic fallback immediately');
select throws_ok($$select atum.pet_chat_personality_claim(
  '33100000-0000-4000-8000-000000000002','personal:33110000-0000-4000-8000-000000000001',
  'Stolen')$$,'P0002','pet_not_found','another principal cannot claim a personality');
select throws_ok($$select atum.pet_chat_personality_claim(
  '33100000-0000-4000-8000-000000000001','bundled:gigi','')$$,
  '22023','invalid_pet_personality','an empty fallback is refused');
select is((atum.pet_chat_record(
  '33100000-0000-4000-8000-000000000001','personal:33110000-0000-4000-8000-000000000001',
  '33120000-0000-4000-8000-000000000002','are you hungry?','Always.',null,'Mochi Jr is always hungry'))->>'personality',
  'Gentle, hungry, unbothered by deadlines','chat never overwrites an explicit personality');
select is((atum.pet_chat_context(
  '33100000-0000-4000-8000-000000000001','personal:33110000-0000-4000-8000-000000000001'))->'last_action',
  'null'::jsonb,'a turn without an action stores JSON null, not a stale action');

select throws_ok($$select atum.pet_chat_record(
  '33100000-0000-4000-8000-000000000001','bundled:gigi',
  '33120000-0000-4000-8000-000000000003','hello',repeat('x',241),null,null)$$,
  '22023','invalid_pet_chat','a pet reply over 240 characters is refused');
select throws_ok($$select atum.pet_chat_record(
  '33100000-0000-4000-8000-000000000001','bundled:gigi',
  '33120000-0000-4000-8000-000000000004','hello','Woof',null,repeat('m',601))$$,
  '22023','invalid_pet_chat','a summary over 600 characters is refused');
select throws_ok($$select atum.pet_chat_record(
  '33100000-0000-4000-8000-000000000001','bundled:gigi',
  '33120000-0000-4000-8000-000000000005','hello','Woof','{"action":"spin"}'::jsonb,null)$$,
  '22023','invalid_pet_action','an action outside the allowlist is refused');
select throws_ok($$select atum.pet_chat_personality_write(
  '33100000-0000-4000-8000-000000000002','personal:33110000-0000-4000-8000-000000000001',
  'Stolen')$$,'P0002','pet_not_found','another principal cannot write a personality');

-- Rolling memory keeps the newest eight turns, oldest first.
select atum.pet_chat_record(
  '33100000-0000-4000-8000-000000000001','bundled:cookie',
  '33120000-0000-4000-8000-000000000010','m1','r1',null,null);
select atum.pet_chat_record(
  '33100000-0000-4000-8000-000000000001','bundled:cookie',
  '33120000-0000-4000-8000-000000000011','m2','r2',null,null);
select atum.pet_chat_record(
  '33100000-0000-4000-8000-000000000001','bundled:cookie',
  '33120000-0000-4000-8000-000000000012','m3','r3',null,null);
select atum.pet_chat_record(
  '33100000-0000-4000-8000-000000000001','bundled:cookie',
  '33120000-0000-4000-8000-000000000013','m4','r4',null,null);
create temporary table cookie_trimmed as select atum.pet_chat_record(
  '33100000-0000-4000-8000-000000000001','bundled:cookie',
  '33120000-0000-4000-8000-000000000014','m5','r5',null,null) result;
select is((select jsonb_array_length(result->'recent') from cookie_trimmed),8,
  'the rolling window keeps exactly eight turns');
select is((select result->'recent'->0->>'text' from cookie_trimmed),'m2',
  'the oldest retained turn is the second exchange');
select is((select result->'recent'->7->>'text' from cookie_trimmed),'r5',
  'the newest turn is the pet reply');

update atum_private.pet_companions
set messages_today=7,message_day=(now() at time zone 'Asia/Ho_Chi_Minh')::date-interval '1 day'
where owner_principal='33100000-0000-4000-8000-000000000001' and pet_key='bundled:cookie';
select is((atum.pet_chat_record(
  '33100000-0000-4000-8000-000000000001','bundled:cookie',
  '33120000-0000-4000-8000-000000000015','new day','good morning',null,null))->>'messages_today','1',
  'a new Saigon day resets the quiet counter');
select is((atum.pet_chat_context(
  '33100000-0000-4000-8000-000000000001','bundled:cookie'))->>'allowed','true',
  'a reset day is allowed');

update atum_private.pet_companions
set messages_today=200,message_day=(now() at time zone 'Asia/Ho_Chi_Minh')::date
where owner_principal='33100000-0000-4000-8000-000000000001' and pet_key='bundled:cookie';
select is((atum.pet_chat_context(
  '33100000-0000-4000-8000-000000000001','bundled:cookie'))->>'allowed','false',
  'the context reports the reached daily cap');
select throws_ok($$select atum.pet_chat_record(
  '33100000-0000-4000-8000-000000000001','bundled:cookie',
  '33120000-0000-4000-8000-000000000016','over','no',null,null)$$,
  '22023','pet_daily_limit','the record refuses message 201');
update atum_private.pet_companions
set messages_today=199
where owner_principal='33100000-0000-4000-8000-000000000001' and pet_key='bundled:cookie';
select is((atum.pet_chat_record(
  '33100000-0000-4000-8000-000000000001','bundled:cookie',
  '33120000-0000-4000-8000-000000000017','last','goodnight',null,null))->>'messages_today','200',
  'message 200 is the last stored chat');
select throws_ok($$select atum.pet_chat_record(
  '33100000-0000-4000-8000-000000000002','personal:33110000-0000-4000-8000-000000000001',
  '33120000-0000-4000-8000-000000000018','hello','Woof',null,null)$$,
  'P0002','pet_not_found','a chat cannot record against another owner pet');

select is((select count(*) from atum.assistants),0::bigint,
  'pet chat creates no assistant row');
select is((select count(*) from atum_private.matrix_model_catalog where alias='pet'),0::bigint,
  'the pet alias never enters the user model catalog');

-- Alias: closed, priced at the protected Google route, and never an agent pick.
select is((select provider from atum.owner_managed_model_aliases where access_alias='pet'),'openrouter',
  'pet is an OpenRouter managed alias');
select is((select provider_route from atum.owner_managed_model_aliases where access_alias='pet'),'google-vertex/global',
  'pet pins the proven Vertex route');
select is((select provider_model from atum.owner_managed_model_aliases where access_alias='pet'),'google/gemini-2.5-flash',
  'pet uses Gemini 2.5 Flash');
select is((select max_aggregate_output_tokens from atum.owner_managed_model_aliases where access_alias='pet'),160,
  'pet caps one reply at 160 output tokens');
select is((select max_provider_calls from atum.owner_managed_model_aliases where access_alias='pet'),1,
  'pet allows one provider call per message');

-- Ledger billing: worst-case hold, actual-cost settle, full release, funding refusal.
insert into atum_private.proton_commercial_settings(singleton) values(true)
on conflict(singleton) do nothing;
update atum_private.proton_commercial_settings
set spending_enabled=true,usd_vnd_rate=27000,ai_markup_bps=15000 where singleton;
update atum.owner_managed_model_control
set dispatch_enabled=true,updated_at=now(),updated_reason='0331 pet test';
select ledger.topup('33100000-0000-4000-8000-000000000001',1000000000,'test funding','pet-0331-topup');

-- The pet alias is companion-only: it is neither a user-reservable alias nor an
-- agent execution candidate. The generic managed route and the agent selector
-- must both refuse it.
insert into atum.account_memberships(user_id,status,email_verified)
  values('33100000-0000-4000-8000-000000000011','active',true)
  on conflict(user_id) do update set status='active';
select set_config('request.jwt.claim.sub','33100000-0000-4000-8000-000000000011',true);
select throws_ok($$select atum.reserve_managed_turn('pet',gen_random_uuid())$$,
  '22023','owner_managed_alias_unavailable','the managed turn RPC refuses the pet alias');
select set_config('request.jwt.claim.sub','',true);
insert into atum_private.proton_wallets(user_id,balance_protons,funded) values
  ('33100000-0000-4000-8000-000000000011',5000,true);
insert into atum_private.proton_trial_grants(user_id,amount_protons,subsidy_microcredits) values
  ('33100000-0000-4000-8000-000000000011',10000,1);
insert into atum.assistants(id,owner_user_id,identity_id,display_name) values(
  '33100000-0000-4000-8000-000000000021','33100000-0000-4000-8000-000000000011',
  '33100000-0000-4000-8000-000000000022','Pet Selector');
insert into atum_private.catalog_items(kind,id,title,summary,detail,glyph,accent,source,sort_order,state,updated_reason) values
 ('agent','test/pet-selector','{"en":"Selector","vi":"Selector"}','{"vi":"Selector"}',
 '{"description":{"vi":"Selector"},"try_prompt":{"vi":"Viết"},"needs":[]}',
 'A','var(--atum-test)','{"type":"cloud_agent"}',100,'listed','pet_fixture');
insert into atum_private.catalog_offers(id,kind,item_id,price_protons,version,active,updated_reason)
 values('33100000-0000-4000-8000-0000000000ff','agent','test/pet-selector',1000,1,true,'pet_fixture');
insert into atum_private.catalog_offer_versions(offer_id,version,price_protons)
 values('33100000-0000-4000-8000-0000000000ff',1,1000);
select atum.publish_protected_catalog_revision('agent','test/pet-selector','PRIVATE selector',
  '{"preferred":[],"requiredCapabilities":[]}'::jsonb);
select atum.desktop_hire_agent('33100000-0000-4000-8000-000000000011',
  '33100000-0000-4000-8000-000000000021','33100000-0000-4000-8000-0000000000ff',1,
  '33100000-0000-4000-8000-000000000101',true);
select atum.desktop_start_agent_task('33100000-0000-4000-8000-000000000011',
  '33100000-0000-4000-8000-000000000021','pet-selector',null);
select ok(not exists(
  select 1 from jsonb_array_elements(atum.execution_model_options(
    '33100000-0000-4000-8000-000000000011','33100000-0000-4000-8000-000000000022',
    'pet-selector',null,false)->'candidates') c where c->>'alias'='pet'),
  'the agent selector never yields the pet alias as a candidate');
select ok(not (atum.execution_model_options(
  '33100000-0000-4000-8000-000000000011','33100000-0000-4000-8000-000000000022',
  'pet-selector',null,false)->'denials' ? 'pet'),
  'the agent selector never exposes the pet alias in denials');

-- The daily cap is re-checked before a hold: a capped pet is refused with the
-- nap code and no charge, and the check is per pet key.
create temporary table holds_at_cap as
  select count(*) n from ledger.holds where principal='33100000-0000-4000-8000-000000000001';
select throws_ok($$select atum.pet_chat_turn_begin(
  '33100000-0000-4000-8000-000000000001','33130000-0000-4000-8000-000000000010','bundled:cookie')$$,
  '22023','pet_daily_limit','a capped pet cannot begin a paid turn');
select is((select count(*) from ledger.holds
  where principal='33100000-0000-4000-8000-000000000001'),(select n from holds_at_cap),
  'the refused cap placed no hold');
create temporary table gigi_turn as select atum.pet_chat_turn_begin(
  '33100000-0000-4000-8000-000000000001','33130000-0000-4000-8000-000000000011','bundled:gigi') result;
select ok((select result->>'hold' is not null from gigi_turn),
  'the cap is per pet key: another pet still begins');
select is((atum.pet_chat_turn_settle(
  '33100000-0000-4000-8000-000000000001','33130000-0000-4000-8000-000000000011','bundled:gigi',
  (select (result->>'hold')::uuid from gigi_turn),null))->>'state','released',
  'the per-pet cap probe releases its hold');

create temporary table pet_turn as select atum.pet_chat_turn_begin(
  '33100000-0000-4000-8000-000000000001','33130000-0000-4000-8000-000000000001','bundled:gigi') result;
select is((select (result->>'quoted_microcredits')::bigint from pet_turn),10000::bigint,
  'the worst-case quote is 10,000 micro-USD (32,000 input tokens)');
select is((select (result->>'quoted_micro_protons')::bigint from pet_turn),405000000::bigint,
  'the hold is 405 Protons in the ledger micro-Proton unit');
select is((select (result->>'provider_model') from pet_turn),'google/gemini-2.5-flash',
  'the turn pins the concrete model');
select is((select amount from ledger.holds where id=(select (result->>'hold')::uuid from pet_turn)),405000000::bigint,
  'the hold is placed on the owner principal ledger');
select is((atum.pet_chat_turn_begin(
  '33100000-0000-4000-8000-000000000001','33130000-0000-4000-8000-000000000001','bundled:gigi'))->>'hold',
  (select result->>'hold' from pet_turn),
  'a lost request id replays the same hold instead of holding twice');
select is((select state from ledger.holds where id=(select (result->>'hold')::uuid from pet_turn)),'open'::text,
  'the replayed hold stays open');
select is((select amount from ledger.holds where id=(select (result->>'hold')::uuid from pet_turn)),405000000::bigint,
  'the replay did not place a second hold');
create temporary table pet_turn_other_pet as select atum.pet_chat_turn_begin(
  '33100000-0000-4000-8000-000000000001','33130000-0000-4000-8000-000000000001','bundled:bailey') result;
select isnt((select result->>'hold' from pet_turn_other_pet),(select result->>'hold' from pet_turn),
  'the hold memo includes the pet key, so one request id cannot replay another pet''s hold');
select is((atum.pet_chat_turn_settle(
  '33100000-0000-4000-8000-000000000001','33130000-0000-4000-8000-000000000001','bundled:bailey',
  (select (result->>'hold')::uuid from pet_turn_other_pet),null))->>'state','released',
  'the second pet''s hold releases cleanly');
select is((atum.pet_chat_turn_settle(
  '33100000-0000-4000-8000-000000000001','33130000-0000-4000-8000-000000000001','bundled:gigi',
  (select (result->>'hold')::uuid from pet_turn),3000))->>'state','settled',
  'the turn settles to the provider cost');
select is((atum.pet_chat_turn_settle(
  '33100000-0000-4000-8000-000000000001','33130000-0000-4000-8000-000000000001','bundled:gigi',
  (select (result->>'hold')::uuid from pet_turn),3000))->>'charged_micro_protons','122000000',
  '3,000 micro-USD settles to 122 Protons and replays idempotently');
select throws_ok($$select atum.pet_chat_turn_begin(
  '33100000-0000-4000-8000-000000000001','33130000-0000-4000-8000-000000000001','bundled:gigi')$$,
  '22023','managed_model_unavailable','a settled request id cannot start another provider turn');
create temporary table pet_released as select atum.pet_chat_turn_begin(
  '33100000-0000-4000-8000-000000000001','33130000-0000-4000-8000-000000000002','bundled:gigi') result;
select is((atum.pet_chat_turn_settle(
  '33100000-0000-4000-8000-000000000001','33130000-0000-4000-8000-000000000002','bundled:gigi',
  (select (result->>'hold')::uuid from pet_released),null))->>'state','released',
  'an unreadable provider answer releases the whole hold');
select throws_ok($$select atum.pet_chat_turn_begin(
  '33100000-0000-4000-8000-000000000002','33130000-0000-4000-8000-000000000003','bundled:gigi')$$,
  '22023','insufficient_protons','an unfunded owner cannot hold a pet turn');
select throws_ok($$select atum.pet_chat_turn_settle(
  '33100000-0000-4000-8000-000000000002','33130000-0000-4000-8000-000000000001','bundled:gigi',
  (select (result->>'hold')::uuid from pet_turn),1000)$$,
  'P0002','pet_chat_hold_invalid','another owner cannot settle a hold');

select atum.pet_chat_personality_write(
  '33100000-0000-4000-8000-000000000001','personal:33110000-0000-4000-8000-000000000001',
  'Still here');
update atum_private.account_pets set deleted_at=now()
where pet_id='33110000-0000-4000-8000-000000000001';
select is((select count(*) from atum_private.pet_companions
  where pet_key='personal:33110000-0000-4000-8000-000000000001'),0::bigint,
  'soft-deleting a personal pet forgets its companion row');

select * from finish();
rollback;
