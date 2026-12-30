begin;
create extension if not exists pgtap with schema extensions;
select plan(48);

select has_table('atum_private', 'catalog_items', 'store catalog items use a private ledger');
select has_table('atum_private', 'catalog_item_hashes', 'catalog-owned hashes use a private ledger');
select has_table('atum_private', 'catalog_offers', 'store catalog offers use a private ledger');
select has_table('atum_private', 'catalog_offer_versions', 'offer history uses a private ledger');
select has_table('atum_private', 'catalog_publications', 'the publish audit uses a private ledger');
select has_column('atum_private', 'catalog_publications', 'seq', 'publications carry a monotonic ordering sequence');
select ok(
  not has_table_privilege('service_role', 'atum_private.catalog_items', 'SELECT')
  and not has_table_privilege('service_role', 'atum_private.catalog_item_hashes', 'SELECT')
  and not has_table_privilege('service_role', 'atum_private.catalog_offers', 'SELECT')
  and not has_table_privilege('service_role', 'atum_private.catalog_offer_versions', 'SELECT')
  and not has_table_privilege('service_role', 'atum_private.catalog_publications', 'SELECT'),
  'service callers cannot read any catalog table directly');
select ok(
  not has_function_privilege('service_role', 'atum.publish_store_catalog(jsonb,text,uuid)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'atum.publish_store_catalog(jsonb,text,uuid)', 'EXECUTE')
  and not has_function_privilege('anon', 'atum.publish_store_catalog(jsonb,text,uuid)', 'EXECUTE'),
  'retired publish is not executable by API roles (0202)');

select is((select count(*) from atum_private.catalog_items where kind = 'skill' and state = 'listed'), 7::bigint,
  'the seed lists exactly the seven official skills');
-- Scoped to skills, which is what these two are about: a global count also
-- takes in anything else the local database holds (a real publish, or the
-- race harness's fixtures), and fails a seed that is perfectly correct.
select is((select count(*) from atum_private.catalog_offers
  where active and kind = 'skill' and item_id is not null and price_protons = 0), 7::bigint,
  'each seeded skill carries one active free offer');
select is((select count(*) from atum_private.catalog_offer_versions v
  where v.deactivated_at is null
    and exists(select 1 from atum_private.catalog_offers o where o.id = v.offer_id and o.kind = 'skill')),
  7::bigint, 'each seeded offer opens exactly one immutable version row');

select ok(atum_private.valid_store_copy('{"vi":"Xin chào","en":"Hello"}'::jsonb), 'store copy accepts bounded vi and en strings');
select ok(not atum_private.valid_store_copy('{"en":"Hello"}'::jsonb), 'store copy requires vi');
select ok(not atum_private.valid_store_copy('{"vi":"   "}'::jsonb), 'store copy requires a non-blank vi');
select ok(not atum_private.valid_store_copy(jsonb_build_object('vi', repeat('x', 2001))), 'store copy bounds every locale string');
select ok(atum_private.valid_catalog_source('skill', '{"type":"hermes_optional","identifier":"official/creative/pixel-art"}'::jsonb),
  'a skill may source from the hermes optional tree');
select ok(not atum_private.valid_catalog_source('skill', '{"type":"bundled","slug":"luna"}'::jsonb),
  'a skill cannot source from a pet source class');
select ok(atum_private.valid_catalog_source('agent', null), 'an agent source stays reserved null');

insert into auth.users(id,instance_id,aud,role,email,encrypted_password,email_confirmed_at,raw_app_meta_data,raw_user_meta_data,created_at,updated_at) values
('11a00000-0000-4000-8000-000000000001','00000000-0000-0000-0000-000000000000','authenticated','authenticated','store-owner@example.test','',now(),'{}','{}',now(),now());
insert into atum.handles(user_id,handle,display_name,assistant_name,assistant_naming_state) values
('11a00000-0000-4000-8000-000000000001','store-owner','Store Owner','Helper','done');
insert into atum.assistants(id,owner_user_id,identity_id,display_name,avatar,is_default,lifecycle_revision,status) values
('11a00000-0000-4000-8000-0000000000a1','11a00000-0000-4000-8000-000000000001','11a00000-0000-4000-8000-000000000011','Writer','✍️',false,1,'active');

-- What the catalog held before the publish below delists everything absent
-- from its document.
create temporary table listed_before as
  select (select count(*)::integer from atum_private.catalog_items where state = 'listed') as listed,
         (select count(*)::integer from atum_private.catalog_offers where active) as offers;

create temporary table pub_a as
select atum.publish_store_catalog(
  jsonb_build_object(
    'version',1,'publisher','owner',
    'items',jsonb_build_array(jsonb_build_object(
      'kind','pet','id','bundled/luna',
      'title',jsonb_build_object('vi','Thú cưng Luna','en','Luna the pet'),
      'summary',jsonb_build_object('vi','Một người bạn nhỏ trên màn hình','en','A small companion on your screen'),
      'detail',jsonb_build_object(
        'description',jsonb_build_object('vi','Luna sống trong Atum và đi theo trợ lý của bạn.','en','Luna lives in Atum and follows your assistant.'),
        'try_prompt',jsonb_build_object('vi','Giới thiệu Luna cho mình.','en','Introduce Luna to me.'),
        'needs','[]'::jsonb),
      'glyph','🌙','accent','var(--atum-pet-luna)',
      'source',jsonb_build_object('type','bundled','slug','luna'),
      'featured',false,'sort_order',20,'state','listed',
      'hashes',jsonb_build_array(jsonb_build_object('sha256',repeat('a',64))))),
    'offers',jsonb_build_array(jsonb_build_object('kind','pet','item_id','bundled/luna','price_protons',500))),
  'pgtap 0120 publish a', null) as result;
select ok((select result->>'publication_id' from pub_a) is not null, 'the first publish returns a publication id');
select ok((select p.document_sha256 ~ '^[a-f0-9]{64}$' and p.publisher = 'owner' and p.reason = 'pgtap 0120 publish a'
  from atum_private.catalog_publications p
  where p.id = (select (result->>'publication_id')::uuid from pub_a)),
  'the publish records publisher, reason, and the document hash');
select is((select count(*) from atum_private.catalog_items where kind = 'skill'), 7::bigint,
  'delisting by absence never deletes an item');
select is((select count(*) from atum_private.catalog_items where kind = 'skill' and state = 'listed'), 0::bigint,
  'an item absent from the document becomes delisted');
select is((select o.price_protons from atum_private.catalog_offers o
  where o.kind = 'pet' and o.item_id = 'bundled/luna' and o.active), 500::bigint,
  'the published pet carries its active offer');
-- The publish delists everything absent from the document, so the diff counts
-- whatever the catalog held — the seven seeded skills plus anything else on
-- this database. Compare against what was actually listed beforehand.
select is((select (result->'changed'->>'items_delisted')::integer from pub_a),
  (select listed from listed_before),
  'the publish diff counts the delisted rows');
select is((select (result->'changed'->>'offers_withdrawn')::integer from pub_a),
  (select offers from listed_before),
  'offers absent from the document are withdrawn');
select cmp_ok((select listed from listed_before), '>=', 7,
  'and the seven seeded skills were among them — the two lines above are not vacuous');
select is((select count(*) from atum_private.catalog_offers o where o.active and o.kind = 'skill'), 0::bigint,
  'a withdrawn offer is no longer active or purchasable');
select is((select count(*) from atum_private.catalog_offer_versions v where v.deactivated_at is null), 1::bigint,
  'withdrawing an offer closes its open immutable version row');

create temporary table pub_b as
select atum.publish_store_catalog(
  jsonb_build_object(
    'version',1,'publisher','owner',
    'items',jsonb_build_array(jsonb_build_object(
      'kind','pet','id','bundled/luna',
      'title',jsonb_build_object('vi','Thú cưng Luna','en','Luna the pet'),
      'summary',jsonb_build_object('vi','Một người bạn nhỏ trên màn hình','en','A small companion on your screen'),
      'detail',jsonb_build_object(
        'description',jsonb_build_object('vi','Luna sống trong Atum và đi theo trợ lý của bạn.','en','Luna lives in Atum and follows your assistant.'),
        'try_prompt',jsonb_build_object('vi','Giới thiệu Luna cho mình.','en','Introduce Luna to me.'),
        'needs','[]'::jsonb),
      'glyph','🌙','accent','var(--atum-pet-luna)',
      'source',jsonb_build_object('type','bundled','slug','luna'),
      'featured',false,'sort_order',20,'state','listed',
      'hashes',jsonb_build_array(jsonb_build_object('sha256',repeat('a',64))))),
    'offers',jsonb_build_array(jsonb_build_object('kind','pet','item_id','bundled/luna','price_protons',700))),
  'pgtap 0120 publish b', (select (result->>'publication_id')::uuid from pub_a)) as result;
select ok((select o.version = 2 and o.price_protons = 700 from atum_private.catalog_offers o
  where o.kind = 'pet' and o.item_id = 'bundled/luna' and o.active),
  'a price change advances the same offer to a new version');
select ok((select count(*) = 2
    and count(*) filter (where v.version = 1 and v.deactivated_at is not null) = 1
    and count(*) filter (where v.version = 2 and v.deactivated_at is null) = 1
  from atum_private.catalog_offer_versions v
  join atum_private.catalog_offers o on o.id = v.offer_id
  where o.kind = 'pet' and o.item_id = 'bundled/luna'),
  'a price change closes the old immutable version and opens the next');
select throws_ok($$update atum_private.catalog_offer_versions set price_protons = 1 where version = 1$$,
  '22023', 'catalog_offer_version_immutable', 'offer history prices are immutable');
select throws_ok($$delete from atum_private.catalog_offer_versions$$,
  '22023', 'catalog_offer_version_immutable', 'offer history is never deleted');

-- Withdrawing an offer that had versions: a document without the luna offer
-- deactivates the live row and closes version 2 (review: publish could never
-- withdraw an offer).
create temporary table pub_c as
select atum.publish_store_catalog(
  jsonb_build_object(
    'version',1,'publisher','owner',
    'items',jsonb_build_array(jsonb_build_object(
      'kind','pet','id','bundled/luna',
      'title',jsonb_build_object('vi','Thú cưng Luna','en','Luna the pet'),
      'summary',jsonb_build_object('vi','Một người bạn nhỏ trên màn hình','en','A small companion on your screen'),
      'detail',jsonb_build_object(
        'description',jsonb_build_object('vi','Luna sống trong Atum và đi theo trợ lý của bạn.','en','Luna lives in Atum and follows your assistant.'),
        'try_prompt',jsonb_build_object('vi','Giới thiệu Luna cho mình.','en','Introduce Luna to me.'),
        'needs','[]'::jsonb),
      'glyph','🌙','accent','var(--atum-pet-luna)',
      'source',jsonb_build_object('type','bundled','slug','luna'),
      'featured',false,'sort_order',20,'state','listed',
      'hashes',jsonb_build_array(jsonb_build_object('sha256',repeat('a',64))))),
    'offers','[]'::jsonb),
  'pgtap 0120 publish c', (select (result->>'publication_id')::uuid from pub_b)) as result;
select ok((select not o.active from atum_private.catalog_offers o
  where o.kind = 'pet' and o.item_id = 'bundled/luna'),
  'an offer absent from the document is withdrawn');
select ok((select count(*) = 2 and count(*) filter (where v.deactivated_at is null) = 0
  from atum_private.catalog_offer_versions v
  join atum_private.catalog_offers o on o.id = v.offer_id
  where o.kind = 'pet' and o.item_id = 'bundled/luna'),
  'withdrawing an offer closes its open version, history intact');
select is((select (result->'changed'->>'offers_withdrawn')::integer from pub_c), 1,
  'the publish diff counts the withdrawn offer, so the dry run can show it');

-- Determinism proof: pub_a, pub_b and pub_c ran in this one transaction, so
-- they share a single now(). The head must still resolve to pub_c — the
-- greatest seq — not to whichever random uuid sorted higher.
select ok((select count(*) = 3 and count(distinct p.published_at) = 1 and count(distinct p.seq) = 3
  from atum_private.catalog_publications p),
  'publishes in one transaction tie on published_at yet keep distinct monotonic seq values');
select is((select p.id from atum_private.catalog_publications p order by p.seq desc limit 1),
  (select (result->>'publication_id')::uuid from pub_c),
  'the head is the latest publication by seq, never a random uuid tie-break');

-- The head is the greatest seq, so the stale id below is simply a publication
-- that is not that head.
create temporary table pub_head as
  select p.id from atum_private.catalog_publications p
    order by p.seq desc limit 1;

select throws_ok($q$select atum.publish_store_catalog(
  jsonb_build_object(
    'version',1,'publisher','owner',
    'items',jsonb_build_array(jsonb_build_object(
      'kind','pet','id','bundled/nana',
      'title',jsonb_build_object('vi','Nana','en','Nana'),
      'summary',jsonb_build_object('vi','Thú cưng Nana','en','Nana the pet'),
      'detail',jsonb_build_object(
        'description',jsonb_build_object('vi','Nana sống trong Atum.','en','Nana lives in Atum.'),
        'try_prompt',jsonb_build_object('vi','Chào Nana.','en','Say hi to Nana.'),
        'needs','[]'::jsonb),
      'glyph','🐾','accent','var(--atum-pet-nana)',
      'source',jsonb_build_object('type','bundled','slug','nana'),
      'featured',false,'sort_order',21,'state','listed',
      'hashes',jsonb_build_array(jsonb_build_object('sha256',repeat('a',64))))),
    'offers','[]'::jsonb),
  'pgtap 0120 hash conflict', (select id from pub_head))$q$,
  '22023', 'invalid_request', 'a hash already owned by another item is refused');
select throws_ok($q$select atum.publish_store_catalog(
  jsonb_build_object(
    'version',1,'publisher','owner',
    'items',jsonb_build_array(jsonb_build_object(
      'kind','pet','id','bundled/luna',
      'title',jsonb_build_object('vi','Thú cưng Luna','en','Luna the pet'),
      'summary',jsonb_build_object('vi','Một người bạn nhỏ trên màn hình','en','A small companion on your screen'),
      'detail',jsonb_build_object(
        'description',jsonb_build_object('vi','Luna sống trong Atum và đi theo trợ lý của bạn.','en','Luna lives in Atum and follows your assistant.'),
        'try_prompt',jsonb_build_object('vi','Giới thiệu Luna cho mình.','en','Introduce Luna to me.'),
        'needs','[]'::jsonb),
      'glyph','🌙','accent','var(--atum-pet-luna)',
      'source',jsonb_build_object('type','bundled','slug','luna'),
      'featured',false,'sort_order',20,'state','listed',
      'hashes','[]'::jsonb)),
    'offers',jsonb_build_array(jsonb_build_object('kind','pet','item_id','bundled/luna','price_protons',700))),
  'pgtap 0120 stale head', (select p.id from atum_private.catalog_publications p
    where p.id <> (select id from pub_head) order by p.seq limit 1))$q$,
  '40001', 'publication_conflict', 'a stale expected publication is refused');
select throws_ok($q$select atum.publish_store_catalog(
  jsonb_build_object(
    'version',1,'publisher','owner',
    'items',jsonb_build_array(jsonb_build_object(
      'kind','pet','id','bundled/sola',
      'title',jsonb_build_object('en','Sola only'),
      'summary',jsonb_build_object('vi','Thú cưng Sola','en','Sola the pet'),
      'detail',jsonb_build_object(
        'description',jsonb_build_object('vi','Sola sống trong Atum.','en','Sola lives in Atum.'),
        'try_prompt',jsonb_build_object('vi','Chào Sola.','en','Say hi to Sola.'),
        'needs','[]'::jsonb),
      'glyph','☀️','accent','var(--atum-pet-sola)',
      'source',jsonb_build_object('type','bundled','slug','sola'),
      'featured',false,'sort_order',22,'state','listed',
      'hashes','[]'::jsonb)),
    'offers','[]'::jsonb),
  'pgtap 0120 invalid copy', (select id from pub_head))$q$,
  '22023', 'invalid_request', 'a document without vi copy is refused');

-- Enforcement matches on the install identifier, so publish refuses a skill
-- whose id differs from it and any identifier shared by two items — inside
-- the document or against the catalog, in any state (review finding).
select throws_ok($q$select atum.publish_store_catalog(
  jsonb_build_object(
    'version',1,'publisher','owner',
    'items',jsonb_build_array(jsonb_build_object(
      'kind','skill','id','official/creative/pixel-art-two',
      'title',jsonb_build_object('vi','Pixel art hai','en','Pixel art two'),
      'summary',jsonb_build_object('vi','Vẽ pixel art','en','Draw pixel art'),
      'detail',jsonb_build_object(
        'description',jsonb_build_object('vi','Mô tả.','en','Description.'),
        'try_prompt',jsonb_build_object('vi','Thử vẽ.','en','Try drawing.'),
        'needs','[]'::jsonb),
      'glyph','👾','accent','var(--atum-pet-none)',
      'source',jsonb_build_object('type','hermes_optional','identifier','official/creative/pixel-art-three'),
      'featured',false,'sort_order',40,'state','draft',
      'hashes','[]'::jsonb)),
    'offers','[]'::jsonb),
  'pgtap 0120 skill id identifier mismatch', null)$q$,
  '22023', 'invalid_request', 'a hermes_optional skill id must equal its install identifier');
select throws_ok($q$select atum.publish_store_catalog(
  jsonb_build_object(
    'version',1,'publisher','owner',
    'items',jsonb_build_array(
      jsonb_build_object(
        'kind','pet','id','bundled/aa',
        'title',jsonb_build_object('vi','AA','en','AA'),
        'summary',jsonb_build_object('vi','Thú cưng AA','en','AA the pet'),
        'detail',jsonb_build_object(
          'description',jsonb_build_object('vi','AA sống trong Atum.','en','AA lives in Atum.'),
          'try_prompt',jsonb_build_object('vi','Chào AA.','en','Say hi to AA.'),
          'needs','[]'::jsonb),
        'glyph','🐾','accent','var(--atum-pet-aa)',
        'source',jsonb_build_object('type','bundled','slug','shared-slug'),
        'featured',false,'sort_order',41,'state','draft',
        'hashes','[]'::jsonb),
      jsonb_build_object(
        'kind','pet','id','bundled/bb',
        'title',jsonb_build_object('vi','BB','en','BB'),
        'summary',jsonb_build_object('vi','Thú cưng BB','en','BB the pet'),
        'detail',jsonb_build_object(
          'description',jsonb_build_object('vi','BB sống trong Atum.','en','BB lives in Atum.'),
          'try_prompt',jsonb_build_object('vi','Chào BB.','en','Say hi to BB.'),
          'needs','[]'::jsonb),
        'glyph','🐾','accent','var(--atum-pet-bb)',
        'source',jsonb_build_object('type','bundled','slug','shared-slug'),
        'featured',false,'sort_order',42,'state','draft',
        'hashes','[]'::jsonb)),
    'offers','[]'::jsonb),
  'pgtap 0120 shared identifier in document', null)$q$,
  '22023', 'invalid_request', 'two items in one document cannot share an install identifier');
select throws_ok($q$select atum.publish_store_catalog(
  jsonb_build_object(
    'version',1,'publisher','owner',
    'items',jsonb_build_array(jsonb_build_object(
      'kind','pet','id','bundled/luna-clone',
      'title',jsonb_build_object('vi','Luna nhái','en','Luna clone'),
      'summary',jsonb_build_object('vi','Thú cưng Luna nhái','en','Luna clone the pet'),
      'detail',jsonb_build_object(
        'description',jsonb_build_object('vi','Luna nhái sống trong Atum.','en','Luna clone lives in Atum.'),
        'try_prompt',jsonb_build_object('vi','Chào Luna nhái.','en','Say hi to Luna clone.'),
        'needs','[]'::jsonb),
      'glyph','🌙','accent','var(--atum-pet-luna-clone)',
      'source',jsonb_build_object('type','bundled','slug','luna'),
      'featured',false,'sort_order',43,'state','draft',
      'hashes','[]'::jsonb)),
    'offers','[]'::jsonb),
  'pgtap 0120 identifier owned by another item', null)$q$,
  '22023', 'invalid_request', 'an install identifier already claimed by another item is refused');
select throws_ok($$insert into atum_private.catalog_items(
    kind,id,title,summary,detail,glyph,accent,source,featured,sort_order,state,updated_reason)
  values('pet','bundled/luna-direct','{"vi":"Luna trực tiếp"}','{"vi":"Luna trực tiếp"}',
    '{"description":{"vi":"X"},"try_prompt":{"vi":"X"},"needs":[]}',
    '🌙','var(--atum-pet-luna-direct)','{"type":"bundled","slug":"luna"}',false,44,'draft','pgtap_0120_direct')$$,
  '23505', 'duplicate key value violates unique constraint "catalog_item_identifier_unique"',
  'the install identifier is unique per kind even outside the publish RPC');

do $$ begin
  set local role authenticated;
  begin
    perform atum.publish_store_catalog('{}'::jsonb, 'pgtap 0120 denied publish', null);
    raise exception 'authenticated executed publish';
  exception when insufficient_privilege then null; end;
end $$;
reset role;
select pass('publish refuses a client role');

select throws_ok($$select atum.desktop_reserve_assistant_skill_bundle(
  '11a00000-0000-4000-8000-000000000001','11a00000-0000-4000-8000-0000000000a1',repeat('a',64),12)$$,
  '42501', 'catalog_owned', 'a catalog-owned hash is refused at owner-CAS reserve');
select throws_ok($$select atum.desktop_read_assistant_skill_bundle(
  '11a00000-0000-4000-8000-000000000001','11a00000-0000-4000-8000-0000000000a1',repeat('a',64))$$,
  '42501', 'catalog_owned', 'a catalog-owned hash is refused at owner-CAS read');
select is((atum.desktop_reserve_assistant_skill_bundle(
  '11a00000-0000-4000-8000-000000000001','11a00000-0000-4000-8000-0000000000a1',repeat('b',64),12))->>'storage_path',
  '11a00000-0000-4000-8000-000000000001/' || repeat('b',64) || '.json',
  'a non-catalog hash still reserves through the 0118 path');

select * from finish();
rollback;
