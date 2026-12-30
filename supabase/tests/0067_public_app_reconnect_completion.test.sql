begin;

create extension if not exists pgtap with schema extensions;
select plan(8);

select has_function('atum', 'autocomplete_app_claim',
  array['uuid','uuid','text','text','uuid','integer'],
  'automatic completion remains a stable service contract');
select ok(has_function_privilege('service_role',
  'atum.autocomplete_app_claim(uuid,uuid,text,text,uuid,integer)', 'EXECUTE'),
  'service runtime retains automatic completion authority');
select ok(not has_function_privilege('authenticated',
  'atum.autocomplete_app_claim(uuid,uuid,text,text,uuid,integer)', 'EXECUTE'),
  'browser users cannot invoke automatic completion directly');
select ok(not has_function_privilege('anon',
  'atum.autocomplete_app_claim(uuid,uuid,text,text,uuid,integer)', 'EXECUTE'),
  'anonymous users cannot invoke automatic completion');

select ok(pg_get_constraintdef(oid) like '%provider_authorization%',
  'consumed initiation constraint admits provider authorization provenance')
from pg_constraint
where conrelid = 'atum.app_link_initiations'::regclass
  and conname = 'app_link_initiations_consent_source_check';

select throws_ok(
  $$select atum_private.consume_app_link_initiation(
    '67000000-0000-4000-8000-000000000001',
    '67000000-0000-4000-8000-000000000002',
    '00000000-0000-4000-8000-000000000002',
    '67000000-0000-4000-8000-000000000003',
    'browser_payload'
  )$$,
  '22023', 'link_initiation_invalid_request',
  'arbitrary browser provenance is rejected before any row lookup'
);

select ok(
  pg_get_functiondef(
    'atum_private.autocomplete_app_claim(uuid,uuid,text,text,uuid,integer)'::regprocedure
  ) like '%provider_authorization%',
  'automatic completion derives browser provenance inside the database'
);

select ok(
  obj_description(
    'atum.autocomplete_app_claim(uuid,uuid,text,text,uuid,integer)'::regprocedure,
    'pg_proc'
  ) like '%desktop or browser initiation%',
  'the public function documents the bounded Atum-origin authority'
);

select * from finish();
rollback;
