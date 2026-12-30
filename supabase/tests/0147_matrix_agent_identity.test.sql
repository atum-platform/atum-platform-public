begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(29);

create function pg_temp.agent_create_begin(p_owner uuid,p_request uuid,p_name text) returns jsonb
language plpgsql as $$ declare r jsonb; begin
  if to_regprocedure('atum.matrix_agent_create_begin(uuid,uuid,text,boolean)') is null then
    return atum.matrix_agent_create_begin(p_owner,p_request,p_name);
  end if;
  execute 'select atum.matrix_agent_create_begin($1,$2,$3,true)' into r using p_owner,p_request,p_name;
  return r;
end $$;

-- An initializer is a permanent, per-local-agent fact. It is deliberately not
-- the answering lease: a later executor restores Matrix secrets and can never
-- replace the executor that published them first.
select has_function('atum','matrix_agent_identity',array['uuid','uuid'],
  'the immutable initializer authority is exposed');
select ok((select relrowsecurity from pg_class where oid='atum_private.matrix_agent_initializers'::regclass),
  'initializer records retain RLS');
select ok(not has_table_privilege('service_role','atum_private.matrix_agent_initializers','SELECT')
  and not has_table_privilege('authenticated','atum_private.matrix_agent_initializers','SELECT')
  and not has_table_privilege('anon','atum_private.matrix_agent_initializers','SELECT'),
  'initializer records are reachable only through the authority function');
select ok(has_function_privilege('service_role','atum.matrix_agent_identity(uuid,uuid)','EXECUTE')
  and not has_function_privilege('authenticated','atum.matrix_agent_identity(uuid,uuid)','EXECUTE')
  and not has_function_privilege('anon','atum.matrix_agent_identity(uuid,uuid)','EXECUTE')
  and not has_function_privilege('public','atum.matrix_agent_identity(uuid,uuid)','EXECUTE'),
  'only service authority may claim an initializer');
select is((select count(*) from pg_proc p where p.oid='atum.matrix_agent_identity(uuid,uuid)'::regprocedure
  and not exists (select 1 from unnest(coalesce(p.proconfig,'{}')) c where c like 'search_path=%pg_temp')),
  0::bigint,'the initializer authority searches pg_temp last');

select set_config('test.owner',(atum.matrix_resolve_principal('https://identity.example','owner')->>'principal'),true);
select set_config('test.other',(atum.matrix_resolve_principal('https://identity.example','other')->>'principal'),true);
select set_config('test.default',atum.matrix_assign_agent(current_setting('test.owner')::uuid,
  'https://identity.example','mas-default','@default:identity.example')::text,true);
select set_config('test.other_default',atum.matrix_assign_agent(current_setting('test.other')::uuid,
  'https://identity.example','mas-other','@other:identity.example')::text,true);
select ledger.topup(current_setting('test.owner')::uuid, 120000000000, '0147-hire', '0147:hire:owner');

-- Create two additional local agents so permanent claims are independently
-- exercised after the default agent's initializer is no longer usable.
create temporary table alpha_begin on commit drop as select atum.matrix_agent_create_begin(
  current_setting('test.owner')::uuid,'14700000-0000-4000-8000-0000000000a1','Alpha') as r;
create temporary table alpha on commit drop as select atum.matrix_agent_create_finish(current_setting('test.owner')::uuid,
  '14700000-0000-4000-8000-0000000000a1','https://identity.example','mas-alpha',
  '@'||(select r->>'username' from alpha_begin)||':identity.example') as r;
select set_config('test.alpha',(select r->'agent'->>'principal' from alpha),true);
create temporary table beta_begin on commit drop as select pg_temp.agent_create_begin(
  current_setting('test.owner')::uuid,'14700000-0000-4000-8000-0000000000b1','Beta') as r;
create temporary table beta on commit drop as select atum.matrix_agent_create_finish(current_setting('test.owner')::uuid,
  '14700000-0000-4000-8000-0000000000b1','https://identity.example','mas-beta',
  '@'||(select r->>'username' from beta_begin)||':identity.example') as r;
select set_config('test.beta',(select r->'agent'->>'principal' from beta),true);

insert into atum.matrix_executors(id,owner,agent,device,operation_id,state,expires_at) values
  ('14700000-0000-4000-8000-000000000001',current_setting('test.owner')::uuid,current_setting('test.default')::uuid,'DEFAULT-ONE',gen_random_uuid(),'active',clock_timestamp()+interval '1 hour'),
  ('14700000-0000-4000-8000-000000000002',current_setting('test.owner')::uuid,current_setting('test.default')::uuid,'DEFAULT-TWO',gen_random_uuid(),'active',clock_timestamp()+interval '1 hour'),
  ('14700000-0000-4000-8000-000000000003',current_setting('test.owner')::uuid,current_setting('test.default')::uuid,'DEFAULT-REVOKED',gen_random_uuid(),'revoked',clock_timestamp()+interval '1 hour'),
  ('14700000-0000-4000-8000-000000000004',current_setting('test.owner')::uuid,current_setting('test.default')::uuid,'DEFAULT-EXPIRED',gen_random_uuid(),'active',clock_timestamp()-interval '1 second'),
  ('14700000-0000-4000-8000-000000000005',current_setting('test.other')::uuid,current_setting('test.other_default')::uuid,'OTHER-ONE',gen_random_uuid(),'active',clock_timestamp()+interval '1 hour'),
  ('14700000-0000-4000-8000-000000000011',current_setting('test.owner')::uuid,current_setting('test.alpha')::uuid,'ALPHA-ONE',gen_random_uuid(),'active',clock_timestamp()+interval '1 hour'),
  ('14700000-0000-4000-8000-000000000012',current_setting('test.owner')::uuid,current_setting('test.alpha')::uuid,'ALPHA-TWO',gen_random_uuid(),'active',clock_timestamp()+interval '1 hour'),
  ('14700000-0000-4000-8000-000000000021',current_setting('test.owner')::uuid,current_setting('test.beta')::uuid,'BETA-ONE',gen_random_uuid(),'active',clock_timestamp()+interval '1 hour');

create temporary table first_claim on commit drop as select atum.matrix_agent_identity(current_setting('test.owner')::uuid,
  '14700000-0000-4000-8000-000000000001') as r;
select is((select r->>'executorId' from first_claim),'14700000-0000-4000-8000-000000000001',
  'the response names the first executor exactly');
select is((select r->>'agentPrincipal' from first_claim),current_setting('test.default'),
  'the response binds the local agent exactly');
select is((select r->>'userId' from first_claim),'@default:identity.example',
  'the response carries the agent Matrix user');
select is((select r->>'deviceId' from first_claim),'DEFAULT-ONE',
  'the response carries the claimed device');
select is((select (r->>'initializer')::boolean from first_claim),true,
  'the first active executor is the initializer');
select is((atum.matrix_agent_identity(current_setting('test.owner')::uuid,
  '14700000-0000-4000-8000-000000000001')->>'initializer')::boolean,true,
  'the winning executor replays idempotently');
select is((select executor::text from atum_private.matrix_agent_initializers
  where agent=current_setting('test.default')::uuid),'14700000-0000-4000-8000-000000000001',
  'the first executor is durably recorded');
select is((atum.matrix_agent_identity(current_setting('test.owner')::uuid,
  '14700000-0000-4000-8000-000000000002')->>'initializer')::boolean,false,
  'a second active executor must restore instead of initialize');
select is((select executor::text from atum_private.matrix_agent_initializers
  where agent=current_setting('test.default')::uuid),'14700000-0000-4000-8000-000000000001',
  'a later claim never overwrites the winner');

select throws_ok($$select atum.matrix_agent_identity(current_setting('test.owner')::uuid,
  '14700000-0000-4000-8000-000000000005')$$,'matrix_denied',
  'a foreign executor is rejected');
select throws_ok($$select atum.matrix_agent_identity(current_setting('test.owner')::uuid,
  '14700000-0000-4000-8000-000000000003')$$,'matrix_denied',
  'a revoked executor is rejected');
select throws_ok($$select atum.matrix_agent_identity(current_setting('test.owner')::uuid,
  '14700000-0000-4000-8000-000000000004')$$,'matrix_denied',
  'an expired executor is rejected');

-- An app proxy has a Matrix binding but is never a local-agent identity.
insert into atum.apps(id,slug,display_name,verification_tier) values
  ('14700000-0000-4000-8000-0000000000c0','matrix-identity-app','Matrix identity app','unverified');
insert into atum.app_versions(id,app_id,version,runtime_kind,protocol_version,config_digest,
  status,conformance_status,conformance_evidence_digest) values
  ('14700000-0000-4000-8000-0000000000c2','14700000-0000-4000-8000-0000000000c0','1.0.0','internal',2,repeat('4',64),
   'approved','passed',repeat('5',64));
update atum.apps set active_version_id='14700000-0000-4000-8000-0000000000c2',status='active'
  where id='14700000-0000-4000-8000-0000000000c0';
select set_config('test.app_installation',(select installation_id::text from atum.matrix_app_installation(
  current_setting('test.owner')::uuid,'14700000-0000-4000-8000-0000000000c0')),true);
insert into atum.principals(id,kind) values ('14700000-0000-4000-8000-0000000000c1','app');
insert into atum.matrix_agents(owner,principal,issuer,mas_user,matrix_user,app_id,installation_id) values
  (current_setting('test.owner')::uuid,'14700000-0000-4000-8000-0000000000c1','https://identity.example','mas-app',
   '@app:identity.example','14700000-0000-4000-8000-0000000000c0',current_setting('test.app_installation')::uuid);
insert into atum.matrix_executors(id,owner,agent,device,operation_id,state,expires_at,app_version,link_epoch) values
  ('14700000-0000-4000-8000-0000000000c3',current_setting('test.owner')::uuid,'14700000-0000-4000-8000-0000000000c1',
   'APP-ONE',gen_random_uuid(),'active',clock_timestamp()+interval '1 hour','14700000-0000-4000-8000-0000000000c2',1);
select throws_ok($$select atum.matrix_agent_identity(current_setting('test.owner')::uuid,
  '14700000-0000-4000-8000-0000000000c3')$$,'matrix_denied',
  'an app executor cannot initialize a local agent');

select lives_ok($$select atum.matrix_agent_retire(current_setting('test.owner')::uuid,
  (select id from atum.assistants where principal=current_setting('test.beta')::uuid))$$,
  'a local agent can be retired before its executor claims identity');
select throws_ok($$select atum.matrix_agent_identity(current_setting('test.owner')::uuid,
  '14700000-0000-4000-8000-000000000021')$$,'matrix_denied',
  'a retired agent cannot initialize identity');

-- Revoking or expiring the original executor is not recovery authority.
update atum.matrix_executors set state='revoked' where id='14700000-0000-4000-8000-000000000001';
select is((atum.matrix_agent_identity(current_setting('test.owner')::uuid,
  '14700000-0000-4000-8000-000000000002')->>'initializer')::boolean,false,
  'revocation never transfers the default agent initializer');
select is((select executor::text from atum_private.matrix_agent_initializers
  where agent=current_setting('test.default')::uuid),'14700000-0000-4000-8000-000000000001',
  'the revoked initializer remains the immutable record');
select is((atum.matrix_agent_identity(current_setting('test.owner')::uuid,
  '14700000-0000-4000-8000-000000000011')->>'initializer')::boolean,true,
  'a different active agent gets its own first initializer');
update atum.matrix_executors set expires_at=clock_timestamp()-interval '1 second'
  where id='14700000-0000-4000-8000-000000000011';
select is((atum.matrix_agent_identity(current_setting('test.owner')::uuid,
  '14700000-0000-4000-8000-000000000012')->>'initializer')::boolean,false,
  'expiry never transfers another agent initializer');
select is((select executor::text from atum_private.matrix_agent_initializers
  where agent=current_setting('test.alpha')::uuid),'14700000-0000-4000-8000-000000000011',
  'the expired initializer remains the immutable record');

-- Retire Beta above, then claim the other independent local agent Alpha has no
-- bearing on its own agent. Use a new active agent to show separate records.
create temporary table gamma_begin on commit drop as select pg_temp.agent_create_begin(
  current_setting('test.owner')::uuid,'14700000-0000-4000-8000-0000000000d1','Gamma') as r;
create temporary table gamma on commit drop as select atum.matrix_agent_create_finish(current_setting('test.owner')::uuid,
  '14700000-0000-4000-8000-0000000000d1','https://identity.example','mas-gamma',
  '@'||(select r->>'username' from gamma_begin)||':identity.example') as r;
select set_config('test.gamma',(select r->'agent'->>'principal' from gamma),true);
insert into atum.matrix_executors(id,owner,agent,device,operation_id,state,expires_at) values
  ('14700000-0000-4000-8000-000000000031',current_setting('test.owner')::uuid,current_setting('test.gamma')::uuid,
   'GAMMA-ONE',gen_random_uuid(),'active',clock_timestamp()+interval '1 hour');
select is((atum.matrix_agent_identity(current_setting('test.owner')::uuid,
  '14700000-0000-4000-8000-000000000031')->>'initializer')::boolean,true,
  'independent active agents may each have an initializer');
select is((select count(*) from atum_private.matrix_agent_initializers
  where agent in (current_setting('test.default')::uuid,current_setting('test.alpha')::uuid,current_setting('test.gamma')::uuid)),
  3::bigint,'each independent agent has exactly one record');
select throws_ok($$select atum.matrix_agent_identity(null,'14700000-0000-4000-8000-000000000031')$$,
  'matrix_invalid','an initializer claim requires an owner');
select throws_ok($$select atum.matrix_agent_identity(current_setting('test.owner')::uuid,null)$$,
  'matrix_invalid','an initializer claim requires an executor');

select * from finish();
rollback;
