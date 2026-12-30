begin;
create extension if not exists pgtap with schema extensions;
select plan(18);

-- P2: store copy locales accept a two-letter language optionally followed by
-- a four-letter script subtag, all lowercase — the desktop's Traditional
-- Chinese locale id is zh-hant. vi stays required and non-blank.
select ok(atum_private.valid_store_copy('{"vi":"Xin chào","zh-hant":"你好"}'::jsonb),
  'store copy accepts a lowercase language-script locale (zh-hant)');
select ok(atum_private.valid_store_copy('{"vi":"Xin chào","zh":"中文"}'::jsonb),
  'store copy still accepts a plain two-letter locale');
select ok(not atum_private.valid_store_copy('{"vi":"Xin chào","ZH-Hant":"你好"}'::jsonb),
  'an uppercase language subtag is refused');
select ok(not atum_private.valid_store_copy('{"vi":"Xin chào","zh-Hant":"你好"}'::jsonb),
  'a mixed-case script subtag is refused');
select ok(not atum_private.valid_store_copy('{"vi":"Xin chào","zh-hant-tw":"你好"}'::jsonb),
  'a locale with a third subtag is refused');
select ok(not atum_private.valid_store_copy('{"vi":"Xin chào","zhh":"中文"}'::jsonb),
  'a three-letter locale is refused');
select ok(not atum_private.valid_store_copy('{"vi":"Xin chào","z":"中文"}'::jsonb),
  'a one-letter locale is refused');
select ok(not atum_private.valid_store_copy('{"zh-hant":"你好"}'::jsonb),
  'store copy still requires vi');
select ok(atum_private.valid_store_detail(jsonb_build_object(
    'description', jsonb_build_object('vi','Mô tả','zh-hant','說明'),
    'try_prompt', jsonb_build_object('vi','Thử xem','zh-hant','試試看'),
    'needs', '[]'::jsonb)),
  'store detail copy accepts zh-hant through the shared locale rule');

-- Later retirement0202 closes the publisher; private validators remain private.
select ok(
  not has_function_privilege('service_role', 'atum.publish_store_catalog(jsonb,text,uuid)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'atum.publish_store_catalog(jsonb,text,uuid)', 'EXECUTE')
  and not has_function_privilege('anon', 'atum.publish_store_catalog(jsonb,text,uuid)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'atum_private.valid_store_copy(jsonb)', 'EXECUTE'),
  'retired publication denies API roles and validators remain private (0202)');

-- P1: an existing catalog item's install identifier is immutable across
-- republish. Fixtures: pet bundled/mocha installed as slug mocha, and skill
-- community/echo installed as its hub identifier.
create function pg_temp.store_pet(item_id text, slug text) returns jsonb language sql as $$
  select jsonb_build_object(
    'kind','pet','id',item_id,
    'title',jsonb_build_object('vi','Thú cưng Mocha','en','Mocha the pet'),
    'summary',jsonb_build_object('vi','Một người bạn nhỏ trên màn hình','en','A small companion on your screen'),
    'detail',jsonb_build_object(
      'description',jsonb_build_object('vi','Mocha sống trong Atum.','en','Mocha lives in Atum.'),
      'try_prompt',jsonb_build_object('vi','Chào Mocha.','en','Say hi to Mocha.'),
      'needs','[]'::jsonb),
    'glyph','🐾','accent','var(--atum-pet-mocha)',
    'source',jsonb_build_object('type','bundled','slug',slug),
    'featured',false,'sort_order',30,'state','listed',
    'hashes','[]'::jsonb);
$$;
create function pg_temp.store_skill(item_id text, identifier text) returns jsonb language sql as $$
  select jsonb_build_object(
    'kind','skill','id',item_id,
    'title',jsonb_build_object('vi','Kỹ năng Echo','en','Echo the skill'),
    'summary',jsonb_build_object('vi','Một kỹ năng nhỏ','en','A small skill'),
    'detail',jsonb_build_object(
      'description',jsonb_build_object('vi','Echo chạy trong Atum.','en','Echo runs in Atum.'),
      'try_prompt',jsonb_build_object('vi','Chạy Echo.','en','Run Echo.'),
      'needs','[]'::jsonb),
    'glyph','🔁','accent','var(--atum-skill-echo)',
    'source',jsonb_build_object('type','hermes_optional','identifier',identifier),
    'featured',false,'sort_order',40,'state','listed',
    'hashes','[]'::jsonb);
$$;

create temporary table pub_1 as
select atum.publish_store_catalog(
  jsonb_build_object(
    'version',1,'publisher','owner',
    'items',jsonb_build_array(
      pg_temp.store_pet('bundled/mocha','mocha'),
      pg_temp.store_skill('community/echo','community/echo')),
    'offers','[]'::jsonb),
  'pgtap 0123 publish 1', null) as result;
select ok((select result->>'publication_id' from pub_1) is not null, 'the initial publish succeeds');

create temporary table pub_2 as
select atum.publish_store_catalog(
  jsonb_build_object(
    'version',1,'publisher','owner',
    'items',jsonb_build_array(
      pg_temp.store_pet('bundled/mocha','mocha'),
      pg_temp.store_skill('community/echo','community/echo')),
    'offers','[]'::jsonb),
  'pgtap 0123 publish 2', (select (result->>'publication_id')::uuid from pub_1)) as result;
select ok((select result->>'publication_id' from pub_2) is not null,
  'republishing an unchanged install identifier succeeds');

-- Snapshot before the refused republishes: the refusal must write nothing, so
-- the head publication and the stored item row stay exactly as they were.
create temporary table pre_refusal as
select (select p.id from atum_private.catalog_publications p order by p.seq desc limit 1) as head_id,
  (select i.source from atum_private.catalog_items i where i.kind = 'pet' and i.id = 'bundled/mocha') as mocha_source;

select throws_ok($q$select atum.publish_store_catalog(
  jsonb_build_object(
    'version',1,'publisher','owner',
    'items',jsonb_build_array(pg_temp.store_pet('bundled/mocha','mocha-classic')),
    'offers','[]'::jsonb),
  'pgtap 0123 slug change', (select head_id from pre_refusal))$q$,
  '22023', 'invalid_request', 'changing the slug of an existing pet is refused');
select throws_ok($q$select atum.publish_store_catalog(
  jsonb_build_object(
    'version',1,'publisher','owner',
    'items',jsonb_build_array(pg_temp.store_skill('community/echo','community/echo-classic')),
    'offers','[]'::jsonb),
  'pgtap 0123 identifier change', (select head_id from pre_refusal))$q$,
  '22023', 'invalid_request', 'changing the source identifier of an existing skill is refused');

select is((select p.id from atum_private.catalog_publications p order by p.seq desc limit 1),
  (select head_id from pre_refusal),
  'a refused publish leaves the head publication unchanged');
select is((select i.source from atum_private.catalog_items i where i.kind = 'pet' and i.id = 'bundled/mocha'),
  (select mocha_source from pre_refusal),
  'a refused publish leaves the existing item row unchanged');

-- A brand-new item id may claim any free install identifier — including the
-- slug the refused republish tried to move to.
create temporary table pub_3 as
select atum.publish_store_catalog(
  jsonb_build_object(
    'version',1,'publisher','owner',
    'items',jsonb_build_array(
      pg_temp.store_pet('bundled/mocha','mocha'),
      pg_temp.store_pet('bundled/mocha-classic','mocha-classic')),
    'offers','[]'::jsonb),
  'pgtap 0123 new item', (select head_id from pre_refusal)) as result;
select ok((select result->>'publication_id' from pub_3) is not null,
  'a brand-new item id may claim any free install identifier');
select is((select atum_private.catalog_item_identifier(i.kind, i.id, i.source)
    from atum_private.catalog_items i where i.kind = 'pet' and i.id = 'bundled/mocha-classic'),
  'mocha-classic', 'the new item owns its install identifier');

select * from finish();
rollback;
