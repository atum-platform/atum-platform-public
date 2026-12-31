begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(25);
select is(has_function_privilege(r,f,'EXECUTE'),
  r='service_role' and f not like '%pre_0685%' and f not like '%close_send%',r||' access to '||f)
from unnest(array['public','anon','authenticated','service_role','atum_drive_ingress','ledger_service']) r,
  unnest(array['atum.agent_home_publication_lease(uuid,text,uuid,integer)',
    'atum_private.agent_home_publication_lease_pre_0685(uuid,text,uuid,integer)',
    'atum_private.personal_mac_close_send()',
    'atum_private.personal_mac_start_send(uuid,uuid,jsonb,text)']) f;
select throws_ok($q$select atum_private.personal_mac_start_send(gen_random_uuid(),gen_random_uuid(),
  '{"check":{"phase":"document"}}',repeat('a',64))$q$, 'P0001','personal_conflict',
  'a document receipt cannot authorize a wire payload');
select * from finish();
rollback;
