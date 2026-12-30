begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(22);

-- First sign-in: the platform reserves, creates and binds each person's default agent
-- account (never a client-chosen identity), and grants the starter Protons once.
select has_function('atum','matrix_agent_provision_begin',array['uuid'],'provisioning begin is exposed');
select has_function('atum','matrix_agent_provision_finish',array['uuid','text','text','text'],'provisioning finish is exposed');
select has_function('atum','matrix_starter_grant',array['uuid'],'starter grant is exposed');
select ok(has_function_privilege('service_role','atum.matrix_agent_provision_begin(uuid)','EXECUTE')
  and has_function_privilege('service_role','atum.matrix_agent_provision_finish(uuid,text,text,text)','EXECUTE')
  and has_function_privilege('service_role','atum.matrix_starter_grant(uuid)','EXECUTE')
  and not has_function_privilege('authenticated','atum.matrix_agent_provision_begin(uuid)','EXECUTE')
  and not has_function_privilege('anon','atum.matrix_agent_provision_finish(uuid,text,text,text)','EXECUTE')
  and not has_function_privilege('authenticated','atum.matrix_starter_grant(uuid)','EXECUTE'),
  'only the service authority can provision');
select ok(not has_table_privilege('service_role','atum_private.matrix_agent_reservations','SELECT'),
  'reservations are reachable only through the provisioning functions');
select is((select count(*) from unnest(array['atum.matrix_agent_provision_begin(uuid)'::regprocedure,
    'atum.matrix_agent_provision_finish(uuid,text,text,text)'::regprocedure,'atum.matrix_starter_grant(uuid)'::regprocedure]) f
  join pg_proc p on p.oid = f
  where not exists (select 1 from unnest(coalesce(p.proconfig, '{}')) c where c like 'search_path=%pg_temp')), 0::bigint,
  'every provisioning function searches pg_temp last');
select ok(not has_function_privilege('public','atum.matrix_agent_provision_begin(uuid)','EXECUTE')
  and not has_function_privilege('public','atum.matrix_agent_provision_finish(uuid,text,text,text)','EXECUTE')
  and not has_function_privilege('public','atum.matrix_starter_grant(uuid)','EXECUTE'),
  'PUBLIC cannot provision');

insert into atum.principals(id,kind,state) values
  ('14400000-0000-4000-8000-000000000001','human','active'),
  ('14400000-0000-4000-8000-000000000002','human','active'),
  ('14400000-0000-4000-8000-000000000003','human','suspended');
insert into atum.principal_identities(issuer,subject,principal) values
  ('https://first-sign-in.example.test','owner','14400000-0000-4000-8000-000000000001'),
  ('https://first-sign-in.example.test','other','14400000-0000-4000-8000-000000000002'),
  ('https://first-sign-in.example.test','suspended','14400000-0000-4000-8000-000000000003');

create temporary table begun on commit drop as
  select atum.matrix_agent_provision_begin('14400000-0000-4000-8000-000000000001') as r;
select is((select r->>'state' from begun),'create','a new person gets a reservation to create');
select matches((select r->>'username' from begun),'^agent-[0-9a-f]{20}$','the reserved name is random and unguessable');
select is((select atum.matrix_agent_provision_begin('14400000-0000-4000-8000-000000000001')->>'username'),
  (select r->>'username' from begun),'a retry before binding reuses the same reservation');
select isnt((select atum.matrix_agent_provision_begin('14400000-0000-4000-8000-000000000002')->>'username'),
  (select r->>'username' from begun),'each person gets their own name');
select throws_ok($$select atum.matrix_agent_provision_begin('14400000-0000-4000-8000-000000000003')$$,
  'matrix_denied','a suspended person cannot provision');

select throws_ok($$select atum.matrix_agent_provision_finish('14400000-0000-4000-8000-000000000001',
  'https://first-sign-in.example.test','MASother','@someone-else:example.test')$$,
  'matrix_invalid','only the reserved account can be bound');
select throws_ok(format($$select atum.matrix_agent_provision_finish('14400000-0000-4000-8000-000000000002',
  'https://first-sign-in.example.test','MASagent1','@%s:example.test')$$, (select r->>'username' from begun)),
  'matrix_invalid','one person cannot bind another person''s reservation');

create temporary table finished on commit drop as
  select atum.matrix_agent_provision_finish('14400000-0000-4000-8000-000000000001','https://first-sign-in.example.test',
    'MASagent1','@' || (select r->>'username' from begun) || ':example.test') as r;
select is((select r->>'state' from finished),'bound','the reserved account is bound');
select is((select display_name from atum.assistants where owner_principal='14400000-0000-4000-8000-000000000001' and is_default),
  'Atom','binding gives a new primary assistant the language-neutral default');
select is((select atum.matrix_agent_provision_finish('14400000-0000-4000-8000-000000000001','https://first-sign-in.example.test',
    'MASagent1','@' || (select r->>'username' from begun) || ':example.test')->>'agentPrincipal'),
  (select r->>'agentPrincipal' from finished),'repeating the finish is idempotent');
update atum.assistants set display_name = 'Mai'
  where owner_principal = '14400000-0000-4000-8000-000000000001' and is_default;
select atum.matrix_agent_provision_finish('14400000-0000-4000-8000-000000000001','https://first-sign-in.example.test',
  'MASagent1','@' || (select r->>'username' from begun) || ':example.test');
select is((select display_name from atum.assistants where owner_principal='14400000-0000-4000-8000-000000000001' and is_default),
  'Mai','sign-in retry preserves the owner’s chosen assistant name');
select is((select atum.matrix_agent_provision_begin('14400000-0000-4000-8000-000000000001')->>'state'),'bound',
  'once bound, begin reports the existing agent and creates nothing');

-- 0151 made the amount the founding allowance for the first places and the standard one
-- after (O13); its own test covers the tiers and the daily limit.
create temporary table starter on commit drop as
  select atum.matrix_starter_grant('14400000-0000-4000-8000-000000000001') as r;
select ok((select (r->>'amount')::bigint from starter) in
    (select founding_amount from ledger.allowance_policy union all select standard_amount from ledger.allowance_policy),
  'the starter grant is the founding or the standard allowance');
select is((select atum.matrix_starter_grant('14400000-0000-4000-8000-000000000001')->>'amount')::bigint,
  (select (r->>'amount')::bigint from starter),'a repeat returns the same grant');
select is((ledger.balances('14400000-0000-4000-8000-000000000001')->>'promo')::bigint,
  (select (r->>'amount')::bigint from starter),
  'the person holds exactly one starter grant, in the promo bucket');

select * from finish();
rollback;
