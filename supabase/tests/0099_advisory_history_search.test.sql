begin;
create extension if not exists pgtap with schema extensions;
select no_plan();

-- This fixture deliberately uses canonical advisory rooms and messages.  It
-- never manufactures local Desktop receipts: authorization and source
-- freshness belong to the platform RPC alone.
create function pg_temp.ar_user(n integer) returns uuid language sql immutable as $$
  select ('98000000-0000-4000-8000-' || lpad(n::text,12,'0'))::uuid;
$$;
create function pg_temp.ar_assistant(n integer) returns uuid language sql immutable as $$
  select ('98000000-0000-4000-8100-' || lpad(n::text,12,'0'))::uuid;
$$;

insert into auth.users(id,email,created_at,updated_at) values
  (pg_temp.ar_user(1),'advisory-search-owner@example.test',now(),now()),
  (pg_temp.ar_user(2),'advisory-search-foreign@example.test',now(),now());
insert into atum.handles(user_id,handle,display_name) values
  (pg_temp.ar_user(1),'advisory-search-owner','Advisory Search Owner'),
  (pg_temp.ar_user(2),'advisory-search-foreign','Advisory Search Foreign');
insert into atum.account_memberships(user_id,status,email_verified) values
  (pg_temp.ar_user(1),'active',true),(pg_temp.ar_user(2),'active',true);
update atum_private.account_membership_runtime_settings set data_access_enforced=false;
update atum_private.private_advisory_runtime_settings set enabled=true;
insert into atum.assistants(id,owner_user_id,display_name,avatar,is_default,lifecycle_revision) values
  (pg_temp.ar_assistant(1),pg_temp.ar_user(1),'Search Advisor A','A',true,1),
  (pg_temp.ar_assistant(2),pg_temp.ar_user(1),'Search Advisor B','B',false,1),
  (pg_temp.ar_assistant(3),pg_temp.ar_user(2),'Foreign Search Advisor','F',true,1);

create temporary table ar_rooms(room_key text primary key,result jsonb not null);
insert into ar_rooms(room_key,result) values
  ('a1',atum.create_private_advisory_conversation(pg_temp.ar_user(1),'Advisory A one',jsonb_build_array(jsonb_build_object('target',jsonb_build_object('type','assistant','id',pg_temp.ar_assistant(1)))),gen_random_uuid())),
  ('a2',atum.create_private_advisory_conversation(pg_temp.ar_user(1),'Advisory A two',jsonb_build_array(jsonb_build_object('target',jsonb_build_object('type','assistant','id',pg_temp.ar_assistant(1)))),gen_random_uuid())),
  ('a3',atum.create_private_advisory_conversation(pg_temp.ar_user(1),'Advisory A three',jsonb_build_array(jsonb_build_object('target',jsonb_build_object('type','assistant','id',pg_temp.ar_assistant(1)))),gen_random_uuid())),
  ('a4',atum.create_private_advisory_conversation(pg_temp.ar_user(1),'Advisory A four',jsonb_build_array(jsonb_build_object('target',jsonb_build_object('type','assistant','id',pg_temp.ar_assistant(1)))),gen_random_uuid())),
  ('a5',atum.create_private_advisory_conversation(pg_temp.ar_user(1),'Advisory A five',jsonb_build_array(jsonb_build_object('target',jsonb_build_object('type','assistant','id',pg_temp.ar_assistant(1)))),gen_random_uuid())),
  ('a6',atum.create_private_advisory_conversation(pg_temp.ar_user(1),'Advisory A six',jsonb_build_array(jsonb_build_object('target',jsonb_build_object('type','assistant','id',pg_temp.ar_assistant(1)))),gen_random_uuid())),
  ('b1',atum.create_private_advisory_conversation(pg_temp.ar_user(1),'Advisory B only',jsonb_build_array(jsonb_build_object('target',jsonb_build_object('type','assistant','id',pg_temp.ar_assistant(2)))),gen_random_uuid())),
  ('foreign',atum.create_private_advisory_conversation(pg_temp.ar_user(2),'Foreign advisory',jsonb_build_array(jsonb_build_object('target',jsonb_build_object('type','assistant','id',pg_temp.ar_assistant(3)))),gen_random_uuid()));
create function pg_temp.ar_room(room_key text) returns uuid language sql stable as $$
  select (result->>'conversation_id')::uuid from ar_rooms where ar_rooms.room_key=ar_room.room_key;
$$;

-- The decisions begin before the most recent 80 messages.  This proves the
-- retrieval source is historical rather than a duplicate of the live prompt
-- window, and pins PostgreSQL simple-search's exact Vietnamese diacritics.
do $$
declare n integer;
begin
  for n in 1..100 loop
    insert into atum.messages(conversation_id,sender_type,sender_id,content,created_at,metadata) values (
      pg_temp.ar_room('a1'),'user',pg_temp.ar_user(1)::text,
      case n
        when 1 then 'English decision: launch decision is to ship the staffed limited beta on Friday.'
        when 2 then 'Quyết định chuyển nhà vào tháng mười.'
        else 'historical filler message ' || n::text
      end,
      clock_timestamp()-make_interval(secs => 240-n),jsonb_build_object('locale',case when n=2 then 'vi' else 'en' end)
    );
    -- Preserve the production limit while creating a 100-message historical
    -- fixture; each next chunk intentionally starts a fresh test window.
    if n % 10 = 0 then
      delete from atum.rate_limits
        where bucket='message:' || pg_temp.ar_room('a1')::text || ':' || pg_temp.ar_user(1)::text;
    end if;
  end loop;
end;
$$;
insert into atum.messages(conversation_id,sender_type,sender_id,content,created_at,metadata)
select pg_temp.ar_room('a' || n::text),'user',pg_temp.ar_user(1)::text,
  'launch decision candidate room ' || n::text,clock_timestamp()+make_interval(secs => n),jsonb_build_object('locale','en')
from generate_series(2,6) n;
insert into atum.messages(conversation_id,sender_type,sender_id,content,metadata) values
  (pg_temp.ar_room('a2'),'user',pg_temp.ar_user(1)::text,'room two cross scope decision',jsonb_build_object('locale','en')),
  (pg_temp.ar_room('a3'),'user',pg_temp.ar_user(1)::text,'room three remove advisor decision',jsonb_build_object('locale','en')),
  (pg_temp.ar_room('a4'),'user',pg_temp.ar_user(1)::text,'room four retire decision',jsonb_build_object('locale','en')),
  (pg_temp.ar_room('a5'),'user',pg_temp.ar_user(1)::text,'room five exact scope decision',jsonb_build_object('locale','en')),
  (pg_temp.ar_room('a5'),'user',pg_temp.ar_user(1)::text,repeat('đ',500),jsonb_build_object('locale','vi')),
  (pg_temp.ar_room('b1'),'user',pg_temp.ar_user(1)::text,'advisor B only decision',jsonb_build_object('locale','en')),
  (pg_temp.ar_room('foreign'),'user',pg_temp.ar_user(2)::text,'foreign owner decision',jsonb_build_object('locale','en'));

-- Canonical identifiers are not restricted to UUID v4. A historical human
-- sender is the sole owner of this private advisory conversation.
update atum.messages set id='98000000-0000-7000-8000-000000000099',sender_type='human'
  where conversation_id=pg_temp.ar_room('a1') and content like 'English decision:%';
insert into atum.messages(conversation_id,sender_type,sender_id,content,created_at,metadata) values
  (pg_temp.ar_room('a6'),'user',pg_temp.ar_user(1)::text,'launch decision: older suggestion',
   clock_timestamp()-interval '1 day',jsonb_build_object('locale','en'));

select has_function('atum','desktop_private_advisory_search',array['uuid','uuid','uuid','text','text','integer'],
  'bounded owner advisory-history RPC exists');
select ok(not has_function_privilege('authenticated','atum.desktop_private_advisory_search(uuid,uuid,uuid,text,text,integer)','EXECUTE'),
  'authenticated clients cannot invoke the service RPC with a forged actor');
select ok(not has_function_privilege('anon','atum.desktop_private_advisory_search(uuid,uuid,uuid,text,text,integer)','EXECUTE'),
  'anonymous clients cannot invoke the source RPC');
select ok(has_function_privilege('service_role','atum.desktop_private_advisory_search(uuid,uuid,uuid,text,text,integer)','EXECUTE'),
  'the authenticated owner API can invoke its service RPC');

create function pg_temp.ar_search(
  actor uuid,
  advisor uuid,
  room uuid default null,
  query_text text default '',
  source_reference text default null,
  requested_limit integer default 3
) returns jsonb language sql stable as $$
  select atum.desktop_private_advisory_search(actor,advisor,room,query_text,source_reference,requested_limit);
$$;
create function pg_temp.ar_discovery() returns jsonb language sql stable as $$
  select pg_temp.ar_search(pg_temp.ar_user(1),pg_temp.ar_assistant(1),null,'launch decision',null,5);
$$;
create function pg_temp.ar_a1_english() returns jsonb language sql stable as $$
  select pg_temp.ar_search(pg_temp.ar_user(1),pg_temp.ar_assistant(1),pg_temp.ar_room('a1'),'English decision',null,3);
$$;
create function pg_temp.ar_a1_reference() returns text language sql stable as $$
  select pg_temp.ar_a1_english()#>>'{results,0,session_id}';
$$;
create temporary table ar_references (reference_key text primary key, value text not null);
insert into ar_references(reference_key,value) values ('a1',pg_temp.ar_a1_reference());

update atum_private.private_advisory_runtime_settings set enabled=false;
select is(pg_temp.ar_discovery()->>'status','unavailable','disabled source rejects discovery');
select is(pg_temp.ar_search(pg_temp.ar_user(1),pg_temp.ar_assistant(1),pg_temp.ar_room('a1'),'',
  (select value from ar_references where reference_key='a1'),3)->>'status','unavailable',
  'disabled source also rejects already-issued read references');
update atum_private.private_advisory_runtime_settings set enabled=true;
select is(pg_temp.ar_a1_english()#>>'{results,0,messages,0,id}','98000000-0000-7000-8000-000000000099',
  'source preserves a valid version-seven client message identifier');
select is(pg_temp.ar_a1_english()#>>'{results,0,messages,0,speaker,kind}','owner',
  'historical human sender is attributed to the sole room owner');
select is(pg_temp.ar_discovery()#>>'{results,0,conversation_id}',pg_temp.ar_room('a6')::text,
  'discovery ranks rooms by newest matching evidence rather than random UUID');
select is(pg_temp.ar_discovery()#>>'{results,0,messages,0,text}','launch decision candidate room 6',
  'discovery returns the most recent matching source instead of the older mention');
select is(pg_temp.ar_search(pg_temp.ar_user(1),pg_temp.ar_assistant(1),null,'',
  atum_private.advisory_history_reference(jsonb_build_object('v',1,'k','r','o',pg_temp.ar_user(1),
  'a',pg_temp.ar_assistant(1),'s',null,'q','','c',pg_temp.ar_room('foreign'),'r',1,'x',1,'i',0)),3)->>'status',
  'denied','a well-formed forged foreign-room reference is not an access grant');

select is(pg_temp.ar_a1_english()->>'status','ok','exact active advisory-room search returns the historical English decision');
select ok(pg_temp.ar_a1_english()::text like '%staffed limited beta%',
  'more-than-80-message history includes the early English decision');
select is(
  (pg_temp.ar_search(pg_temp.ar_user(1),pg_temp.ar_assistant(1),pg_temp.ar_room('a1'),'quyết định chuyển nhà',null,3))->>'status',
  'ok','exact Vietnamese diacritics are searchable with simple/plainto_tsquery');
select ok(
  (pg_temp.ar_search(pg_temp.ar_user(1),pg_temp.ar_assistant(1),pg_temp.ar_room('a1'),'quyết định chuyển nhà',null,3))::text
    like '%Quyết định chuyển nhà%',
  'Vietnamese source result retains the canonical exact-diacritic text');

select is(pg_temp.ar_discovery()->>'status','ok','owner private discovery succeeds across more than three rooms');
select is(jsonb_array_length(pg_temp.ar_discovery()->'results'),5,'discovery caps candidates at five rooms');
select ok(pg_temp.ar_discovery()->>'next_reference' is not null,'more-than-five discovery exposes a bounded next cursor');
select ok(char_length(pg_temp.ar_discovery()::text)<=6000,'entire serialized source response is capped at 6000 characters');
select ok((select coalesce(sum(jsonb_array_length(candidate.value->'messages')),0) from jsonb_array_elements(pg_temp.ar_discovery()->'results') candidate(value))<=12,
  'discovery caps all returned room messages at twelve');
create function pg_temp.ar_next_page() returns jsonb language sql stable as $$
  select pg_temp.ar_search(pg_temp.ar_user(1),pg_temp.ar_assistant(1),null,'launch decision',pg_temp.ar_discovery()->>'next_reference',5);
$$;
select is(pg_temp.ar_next_page()->>'status','ok','continuation cursor reads the next bounded discovery page');
select is(pg_temp.ar_next_page()#>>'{results,0,conversation_id}',pg_temp.ar_room('a1')::text,
  'the sixth matching room and its early decision remain reachable after recency paging');
select is(jsonb_array_length(pg_temp.ar_next_page()->'results'),1,
  'keyset continuation neither repeats nor skips unchanged matching rooms');
create function pg_temp.ar_a1_read_first() returns jsonb language sql stable as $$
  select pg_temp.ar_search(pg_temp.ar_user(1),pg_temp.ar_assistant(1),pg_temp.ar_room('a1'),'',
    (select value from ar_references where reference_key='a1'),3);
$$;
create function pg_temp.ar_a1_read_next() returns jsonb language sql stable as $$
  select pg_temp.ar_search(pg_temp.ar_user(1),pg_temp.ar_assistant(1),pg_temp.ar_room('a1'),'',
    pg_temp.ar_a1_read_first()->>'next_reference',3);
$$;
select ok(char_length(pg_temp.ar_a1_read_first()::text)<=6000,
  'a source read window keeps its entire serialized response inside 6000 characters');
select ok(jsonb_array_length(pg_temp.ar_a1_read_first()->'results'->0->'messages')<=12,
  'a source read window caps returned messages at twelve');
select ok(pg_temp.ar_a1_read_next()->>'previous_reference' is not null,
  'next read window supplies a previous cursor for earlier/later history traversal');

create function pg_temp.ar_long_query_result() returns jsonb language sql stable as $$
  select pg_temp.ar_search(pg_temp.ar_user(1),pg_temp.ar_assistant(1),pg_temp.ar_room('a5'),repeat('đ',500),null,1);
$$;
create function pg_temp.ar_long_query_reference() returns text language sql stable as $$
  select pg_temp.ar_long_query_result()#>>'{results,0,session_id}';
$$;
select is(pg_temp.ar_long_query_result()->>'status','ok','500-character UTF-8 query is accepted');
select ok(char_length(pg_temp.ar_long_query_reference())<=4096,'UTF-8 query continuation stays inside the 4096-character reference bound');
select is(
  (pg_temp.ar_search(pg_temp.ar_user(1),pg_temp.ar_assistant(1),pg_temp.ar_room('a5'),repeat('đ',500),pg_temp.ar_long_query_reference(),1))->>'status',
  'ok','long UTF-8 query reference remains readable without truncating its source scope');

select is(
  (pg_temp.ar_search(pg_temp.ar_user(1),pg_temp.ar_assistant(1),null,'launch decision','atum-advisory:not-a-valid-reference',3))->>'status',
  'denied','malformed reference is denied without source disclosure');
select is(
  (pg_temp.ar_search(pg_temp.ar_user(1),pg_temp.ar_assistant(1),null,'launch decision','atum-advisory:eyJwcm9maWxlIjoiYW5keSJ9',3))->>'status',
  'denied','profile-spoofed opaque reference is denied');
select is(
  (pg_temp.ar_search(pg_temp.ar_user(2),pg_temp.ar_assistant(1),null,'launch decision',null,3))->>'status',
  'denied','another owner cannot discover the first owner advisory history');
select is(
  (pg_temp.ar_search(pg_temp.ar_user(1),pg_temp.ar_assistant(3),null,'foreign owner decision',null,3))->>'status',
  'denied','foreign-owner assistant identity cannot be used as a read authority');
select is(
  (pg_temp.ar_search(pg_temp.ar_user(1),pg_temp.ar_assistant(1),null,'advisor B only decision',null,3))->>'status',
  'empty','advisor A cannot discover advisor B only room content');
select is(
  (pg_temp.ar_search(pg_temp.ar_user(1),pg_temp.ar_assistant(2),null,'advisor B only decision',null,3))->>'status',
  'ok','advisor B discovers only its own active advisory room');

create function pg_temp.ar_a2_reference() returns text language sql stable as $$
  select pg_temp.ar_search(pg_temp.ar_user(1),pg_temp.ar_assistant(1),null,'room two cross scope',null,3)#>>'{results,0,session_id}';
$$;
insert into ar_references(reference_key,value) values ('a2',pg_temp.ar_a2_reference());
select is(
  (pg_temp.ar_search(pg_temp.ar_user(1),pg_temp.ar_assistant(1),pg_temp.ar_room('a1'),'room two cross scope',pg_temp.ar_a2_reference(),3))->>'status',
  'denied','exact advisory execution scope rejects another room reference');

update atum.messages set content='English decision superseded',version=version+1
  where conversation_id=pg_temp.ar_room('a1') and content like 'English decision:%';
select is(
  (pg_temp.ar_search(pg_temp.ar_user(1),pg_temp.ar_assistant(1),pg_temp.ar_room('a1'),'English decision',(select value from ar_references where reference_key='a1'),3))->>'status',
  'stale','source edit invalidates an old revision-bound reference');
select is(
  (pg_temp.ar_search(pg_temp.ar_user(1),pg_temp.ar_assistant(1),pg_temp.ar_room('a1'),'staffed limited beta',null,3))->>'status',
  'empty','fresh search cannot retrieve the superseded English source text');

update atum.messages set recalled_at=clock_timestamp(),version=version+1
  where conversation_id=pg_temp.ar_room('a2') and content='room two cross scope decision';
select is(
  (pg_temp.ar_search(pg_temp.ar_user(1),pg_temp.ar_assistant(1),null,'room two cross scope',(select value from ar_references where reference_key='a2'),3))->>'status',
  'stale','source recall invalidates an old revision-bound reference');
select is(
  (pg_temp.ar_search(pg_temp.ar_user(1),pg_temp.ar_assistant(1),null,'room two cross scope',null,3))->>'status',
  'empty','fresh search cannot retrieve recalled source text');

create function pg_temp.ar_a3_reference() returns text language sql stable as $$
  select pg_temp.ar_search(pg_temp.ar_user(1),pg_temp.ar_assistant(1),null,'room three remove advisor',null,3)#>>'{results,0,session_id}';
$$;
insert into ar_references(reference_key,value) values ('a3',pg_temp.ar_a3_reference());
select lives_ok($$select atum.private_advisory_mutate_advisor(pg_temp.ar_user(1),pg_temp.ar_room('a3'),'remove',
  jsonb_build_object('type','assistant','id',pg_temp.ar_assistant(1)),1,gen_random_uuid())$$,
  'fixture removes advisor A from one active room');
select is(
  (pg_temp.ar_search(pg_temp.ar_user(1),pg_temp.ar_assistant(1),null,'room three remove advisor',(select value from ar_references where reference_key='a3'),3))->>'status',
  'denied','removed active advisor loses every new source read');

create function pg_temp.ar_a4_reference() returns text language sql stable as $$
  select pg_temp.ar_search(pg_temp.ar_user(1),pg_temp.ar_assistant(1),null,'room four retire',null,3)#>>'{results,0,session_id}';
$$;
insert into ar_references(reference_key,value) values ('a4',pg_temp.ar_a4_reference());
update atum.conversations set retired_at=clock_timestamp() where id=pg_temp.ar_room('a4');
select is(
  (pg_temp.ar_search(pg_temp.ar_user(1),pg_temp.ar_assistant(1),null,'room four retire',(select value from ar_references where reference_key='a4'),3))->>'status',
  'denied','retired room denies every new source read');

-- JSON escaping counts toward the full response cap. A long control-character
-- message must make progress rather than returning the same empty cursor.
insert into atum.messages(conversation_id,sender_type,sender_id,content,metadata) values
  (pg_temp.ar_room('b1'),'user',pg_temp.ar_user(1)::text,'escaped source '||repeat(chr(1),3000),jsonb_build_object('locale','en'));
create temporary table ar_escaped as select pg_temp.ar_search(pg_temp.ar_user(1),pg_temp.ar_assistant(2),null,'escaped source',null,1) response;
create temporary table ar_escaped_read as select pg_temp.ar_search(pg_temp.ar_user(1),pg_temp.ar_assistant(2),null,'',
  (select response#>>'{results,0,session_id}' from ar_escaped),1) response;
select ok((select char_length(response::text)<=6000 and response->>'status'='ok' from ar_escaped_read),
  'escaped text still returns a nonempty bounded window');

select * from finish();
rollback;
