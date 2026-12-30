-- Panel context on Bot API messages (spec/bot-api/v1.7). One isolated transaction, synthetic identities.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir fixtures/0656_chip_refresh.seed.sql
\set app '65600000-0000-4000-8000-000000000001'
\set room '!chips0656:chat.example'
\set person '@chips_person_0656:atumplatform.com'

create function pg_temp.draft(p_context jsonb, p_kind text default 'text') returns jsonb language sql as $$
  select jsonb_build_object('sender_principal_ref','@chips_person_0656:atumplatform.com','display_name','Ada',
      'timestamp',1766391000,'kind',p_kind)
    || case p_kind when 'text' then '{"text":"how about this?"}'::jsonb
         when 'photo' then jsonb_build_object('caption','receipt','photo',jsonb_build_array(jsonb_build_object(
           'object_ref','bot-api-ingress/65600000-0000-4000-8000-000000000001/panelcontext0674.jpg','sha256',repeat('a',64),
           'mime','image/jpeg','width',1,'height',1,'size',4)))
         else '{}'::jsonb end
    || case when p_context is null then '{}'::jsonb else jsonb_build_object('panel_context',p_context) end $$;
create function pg_temp.admit(p_event text, p_draft jsonb, p_source text default 'message') returns jsonb language sql as $$
  select atum.bot_api_ingress_admit('65600000-0000-4000-8000-000000000001','client_sync','!chips0656:chat.example',p_event,p_source,
    '!chips0656:chat.example',p_draft) $$;
create temporary table ctx(name text primary key, value jsonb);
insert into ctx values
  ('full','{"surface":"panel","route_id":"market","path":"/atum/market/FPT","entity":{"kind":"ticker","id":"FPT","label":"FPT"}}'),
  ('route','{"surface":"panel","route_id":"market"}'),
  ('root','{"surface":"panel","route_id":"market","path":"/atum/market"}'),
  ('vietnamese','{"surface":"panel","route_id":"reports","path":"/bao-cao","entity":{"kind":"report","id":"r-1","label":"Báo cáo tuần 51"}}');

-- Patch identity, authority and ACL.
select is(encode(sha256(convert_to(pg_get_functiondef(
  'atum.bot_api_ingress_admit(uuid,text,text,text,text,text,jsonb)'::regprocedure),'UTF8')),'hex'),
  '331a2cf47e029329c9061b4d9febcc4c5ddb5a823463a57166a433fc655fe161','admission is the reviewed 0674 body');
select ok(p.prosecdef and p.proconfig=array['search_path=pg_catalog, pg_temp'],'admission keeps its definer and search path')
  from pg_proc p where p.oid='atum.bot_api_ingress_admit(uuid,text,text,text,text,text,jsonb)'::regprocedure;
select is(has_function_privilege(role,'atum.bot_api_ingress_admit(uuid,text,text,text,text,text,jsonb)','execute'),
  role='service_role','admission execute: '||role) from unnest(array['anon','authenticated','service_role']) role;
select ok(not has_function_privilege(role,'atum_private.bot_api_panel_context_field(jsonb)','execute'),
  'helper is not executable by '||role) from unnest(array['anon','authenticated','service_role']) role;
select is((select count(*)::integer from pg_proc p, lateral aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a
  where p.oid='atum_private.bot_api_panel_context_field(jsonb)'::regprocedure and a.grantee<>p.proowner),0,
  'nobody but its owner holds a grant on the helper');
select ok(not p.prosecdef and p.provolatile='i','helper is an immutable invoker function')
  from pg_proc p where p.oid='atum_private.bot_api_panel_context_field(jsonb)'::regprocedure;

-- Accepted on text and photo, unchanged.
create temporary table admitted as
  select name,'text' kind,pg_temp.admit('$text-'||name,pg_temp.draft(value)) result from ctx
  union all select name,'photo',pg_temp.admit('$photo-'||name,pg_temp.draft(value,'photo')) from ctx;
select is(a.result#>'{update,message,atum_panel_context}',c.value,a.kind||' carries '||a.name)
  from admitted a join ctx c using(name) order by a.kind,a.name;
select is((a.result#>'{update,message}')
    -array['atum_panel_context','message_id','date','chat','from','text','photo','caption'],
  '{}'::jsonb,a.kind||' '||a.name||' gains no other key') from admitted a order by a.kind,a.name;
select is(a.result#>>'{update,message,chat,id}',a.result#>>'{update,message,from,id}','identity is still built by SQL')
  from admitted a where a.name='full' and a.kind='text';

-- The stored update, the delivery bytes and their digest agree.
select is(d.exact_body::jsonb,x.public_update,'delivery body equals the public update: '||x.event_ref)
  from atum_private.bot_api_admissions x join atum_private.bot_api_deliveries d on d.admission_id=x.id
  where x.app_id=:'app' order by x.event_ref;
select is(d.exact_body_sha256,encode(sha256(convert_to(d.exact_body,'UTF8')),'hex'),'delivery digest covers its bytes: '||x.event_ref)
  from atum_private.bot_api_admissions x join atum_private.bot_api_deliveries d on d.admission_id=x.id
  where x.app_id=:'app' order by x.event_ref;

-- A message without a context keeps its exact earlier shape.
select is(pg_temp.admit('$plain',pg_temp.draft(null))#>'{update,message}' ? 'atum_panel_context',false,'no context, no key');
-- Never on start.
select is(pg_temp.admit('$start',pg_temp.draft((select value from ctx where name='full'),'start'),'start')
  #>'{update,message}' ? 'atum_panel_context',false,'start never carries a context');

select is(pg_temp.admit('$typed-start',pg_temp.draft((select value from ctx where name='full'))
  || '{"text":" /start@bot payload"}'::jsonb)#>'{update,message}' ? 'atum_panel_context',false,
  'a typed start still delivers without a context');

-- Each structural violation drops the key and still admits the message.
create temporary table bad(name text, value jsonb);
insert into bad values
  ('null','null'),('string','"panel"'),('number','1'),('array','[]'),('empty object','{}'),
  ('unknown key','{"surface":"panel","route_id":"market","app_id":"x"}'),
  ('missing surface','{"route_id":"market"}'),('other surface','{"surface":"browser","route_id":"market"}'),
  ('surface type','{"surface":["panel"],"route_id":"market"}'),
  ('missing route','{"surface":"panel"}'),('route type','{"surface":"panel","route_id":1}'),
  ('route capital','{"surface":"panel","route_id":"Market"}'),('route newline','{"surface":"panel","route_id":"market\n"}'),
  ('route length',jsonb_build_object('surface','panel','route_id',repeat('a',65))),
  ('path null','{"surface":"panel","route_id":"market","path":null}'),('path type','{"surface":"panel","route_id":"market","path":["/a"]}'),
  ('path relative','{"surface":"panel","route_id":"market","path":"atum"}'),('path query','{"surface":"panel","route_id":"market","path":"/a?b=1"}'),
  ('path fragment','{"surface":"panel","route_id":"market","path":"/a#b"}'),('path encoding','{"surface":"panel","route_id":"market","path":"/a%2fb"}'),
  ('path dots','{"surface":"panel","route_id":"market","path":"/a/../b"}'),('path one dot','{"surface":"panel","route_id":"market","path":"/a/."}'),
  ('path trailing slash','{"surface":"panel","route_id":"market","path":"/a/"}'),('path newline','{"surface":"panel","route_id":"market","path":"/a\n"}'),
  ('path nine segments',jsonb_build_object('surface','panel','route_id','market','path',repeat('/a',9))),
  ('path 161 bytes',jsonb_build_object('surface','panel','route_id','market','path','/'||repeat('a',53)||'/'||repeat('b',53)||'/'||repeat('c',52))),
  ('entity without path','{"surface":"panel","route_id":"market","entity":{"kind":"ticker","id":"FPT"}}'),
  ('entity null','{"surface":"panel","route_id":"market","path":"/a","entity":null}'),
  ('entity scalar','{"surface":"panel","route_id":"market","path":"/a","entity":"FPT"}'),
  ('entity array','{"surface":"panel","route_id":"market","path":"/a","entity":["kind","id"]}'),
  ('entity unknown key','{"surface":"panel","route_id":"market","path":"/a","entity":{"kind":"ticker","id":"FPT","href":"/x"}}'),
  ('entity missing id','{"surface":"panel","route_id":"market","path":"/a","entity":{"kind":"ticker"}}'),
  ('entity kind','{"surface":"panel","route_id":"market","path":"/a","entity":{"kind":"Ticker","id":"FPT"}}'),
  ('entity id type','{"surface":"panel","route_id":"market","path":"/a","entity":{"kind":"ticker","id":{"a":1}}}'),
  ('entity id slash','{"surface":"panel","route_id":"market","path":"/a","entity":{"kind":"ticker","id":"a/b"}}');
insert into bad select 'label '||label_name,jsonb_build_object('surface','panel','route_id','market','path','/a',
    'entity',jsonb_build_object('kind','ticker','id','FPT','label',label)) from (values
  ('null','null'::jsonb),('empty','""'),('number','1'),('49 scalars',to_jsonb(repeat('á ',24)||'á')),('markup','"<b>FPT</b>"'),
  ('url','"https://example.test"'),('token',to_jsonb(repeat('a',32))),('control','"a\tb"'),('newline','"a\nb"'),
  ('C1',to_jsonb(chr(133))),('soft hyphen',to_jsonb(chr(173))),('zero width',to_jsonb(chr(8203))),
  ('bidi',to_jsonb(chr(8238))),('line separator',to_jsonb(chr(8232))),('paragraph separator',to_jsonb(chr(8233))),
  ('supplementary format',to_jsonb(chr(917505))),('tag',to_jsonb(chr(917631))),
  ('decomposed',to_jsonb('Ba'||chr(769)||'o'))) labels(label_name,label);
-- Every field at its own limit, but too large together.
insert into bad values ('oversize',jsonb_build_object('surface','panel','route_id',repeat('r',64),
  'path','/'||repeat('a',53)||'/'||repeat('b',53)||'/'||repeat('c',51),
  'entity',jsonb_build_object('kind',repeat('k',32),'id',repeat('i',64),'label',repeat('字',48))));
create temporary table refused as
  select name,row_number() over(order by name) n,value from bad;
create temporary table refused_result as
  select name,pg_temp.admit('$bad-'||n,pg_temp.draft(value)) result from refused order by n;
select is(result->'update'->'message'->>'text','how about this?','still admitted: '||name) from refused_result order by name;
select ok(not (result->'update'->'message' ? 'atum_panel_context'),'dropped whole: '||name) from refused_result order by name;

-- The byte cap is exact: compact UTF-8 JSON, 512 in and 513 out.
create function pg_temp.sized(p_bytes integer) returns jsonb language sql as $$
  select jsonb_build_object('surface','panel','route_id',repeat('r',64),'path','/'||repeat('a',60),
      'entity',jsonb_build_object('kind','k','id',repeat('i',64),'label',repeat('😀',48)))
    || jsonb_build_object('path','/'||repeat('a',60)||'/'||repeat('b',p_bytes-466)) $$;
create function pg_temp.compact_bytes(c jsonb) returns integer language sql as $$
  select octet_length(replace(replace(c::text,'": "','":"'),', "',',"'))-(length(c::text)-length(replace(c::text,'": {','":{'))) $$;
select is(pg_temp.compact_bytes(pg_temp.sized(n)),n,'fixture measures '||n||' bytes') from unnest(array[512,513]) n;
select is(atum_private.bot_api_panel_context_field(pg_temp.draft(pg_temp.sized(512))),
  jsonb_build_object('atum_panel_context',pg_temp.sized(512)),'512 bytes is accepted');
select is(atum_private.bot_api_panel_context_field(pg_temp.draft(pg_temp.sized(513))),'{}'::jsonb,'513 bytes is refused');
select is(atum_private.bot_api_panel_context_field(d),'{}'::jsonb,'helper tolerates '||coalesce(d::text,'null'))
  from unnest(array[null,'null','1','[]','{}','{"kind":"text"}','{"kind":1,"panel_context":{}}']::jsonb[]) d;

-- A quoted message never brings its context along; the new message keeps its own.
create temporary table replied as select
  pg_temp.admit('$reply',pg_temp.draft(null)||'{"reply_source_event_ref":"$text-full"}') bare,
  pg_temp.admit('$reply-own',pg_temp.draft((select value from ctx where name='route'))||'{"reply_source_event_ref":"$photo-full"}') own;
select is(bare#>>'{update,message,reply_to_message,text}','how about this?','the reply quotes the context-bearing message') from replied;
select ok(not (bare#>'{update,message,reply_to_message}' ? 'atum_panel_context'),'the quote has no context') from replied;
select ok(not (bare#>'{update,message}' ? 'atum_panel_context'),'the reply inherits no context') from replied;
select ok(not (own#>'{update,message,reply_to_message}' ? 'atum_panel_context'),'a photo quote has no context') from replied;
select is(own#>'{update,message,atum_panel_context}',(select value from ctx where name='route'),'the reply keeps its own context') from replied;

-- A duplicate returns the first admission unchanged, whatever the retry says.
select is(pg_temp.admit('$text-full',pg_temp.draft(null))->'update',(select result->'update' from admitted where name='full' and kind='text'),
  'a retry without the context returns the original update');
select is(pg_temp.admit('$plain',pg_temp.draft((select value from ctx where name='full')))#>'{update,message}' ? 'atum_panel_context',false,
  'a retry cannot add a context');
select is(pg_temp.admit('$text-full',pg_temp.draft(null))->>'duplicate','true','and says it is a duplicate');
select is((select count(*)::integer from atum_private.bot_api_deliveries d join atum_private.bot_api_admissions x on x.id=d.admission_id
  where x.app_id=:'app' and x.event_ref in ('$text-full','$plain')),2,'one delivery each');

-- The context buys no admission: every earlier refusal still refuses.
update atum_private.app_bots set state='acceptance' where app_id=:'app';
select throws_ok($$select pg_temp.admit('$stranger',pg_temp.draft('{"surface":"panel","route_id":"market"}')
  ||'{"sender_principal_ref":"@stranger:atumplatform.com"}')$$,'42501','bot_api_sender_not_admitted','a sender outside the acceptance list is refused');
update atum_private.app_bots set state='active' where app_id=:'app';
select throws_ok($$select pg_temp.admit('$no-text',pg_temp.draft('{"surface":"panel","route_id":"market"}')-'text')$$,
  '22023','bot_api_invalid','a message without content is refused');

select * from finish();
rollback;
