begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(4);

select is((select disclosure_version from atum_private.app_bots where slug='moon'),2,
  'Moon history requires disclosure version 2');
select is((select disclosure_version from atum_private.app_bots where slug='andy'),1,
  'apps without history keep their existing disclosure');

insert into atum.principals(id,kind) values ('22300000-0000-4000-8000-000000000001','human');
insert into atum_private.app_bot_consents(principal,app_id,disclosure_version,locale,accepted_via)
select '22300000-0000-4000-8000-000000000001',app_id,1,'en','desktop'
from atum_private.app_bots where slug='moon';
select is(atum.app_bot_status('22300000-0000-4000-8000-000000000001','moon')->'consent'->>'state','required',
  'v1 consent cannot authorize linked history');
select throws_ok(
  $$select atum.app_bot_consent('22300000-0000-4000-8000-000000000001','moon',1,'en')$$,
  'PT409','disclosure_version_stale','the platform refuses new consent to stale words');

select * from finish();
rollback;
