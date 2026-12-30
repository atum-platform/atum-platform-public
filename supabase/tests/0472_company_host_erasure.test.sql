begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select to_regclass('atum_private.company_private_cos_erasure_intents') is not null as erasure_available \gset
\if :erasure_available
select no_plan();
select has_function('atum','company_private_cos_erasure_inventory',array['uuid','jsonb'],'native inventory extends existing erasure authority');
select ok(not has_function_privilege('authenticated','atum.company_private_cos_erasure_inventory(uuid,jsonb)','execute')
  and not has_table_privilege('service_role','atum_private.company_erasure_generations','insert,update,delete'),
  'neither a user nor worker can manufacture native generation history directly');
select ok(not has_function_privilege('service_role','atum_private.company_private_cos_erasure_worker_pre_0470(uuid,jsonb)','execute'),
  'native completeness cannot bypass the guarded worker through its predecessor');
\ir fixtures/0467_company_host.seed.sql

select is((select count(*)::int from atum_private.company_erasure_generations where company=current_setting('d0.company')::uuid),2,
  'actual company and pair native runtime inserts both record independent generation history');
update atum_private.agent_runtime set home_root='/fixture/'||agent::text||'/home',desired='stopped'
  where owner=current_setting('d0.company')::uuid;
select set_config('d5.pair',(select membership_incarnation::text from atum_private.company_private_cos_bindings
  where agent=current_setting('d0.pair')::uuid),true);
update atum_private.company_private_cos_pairs set state='retired',greeting_state='retired',
  retired_at=statement_timestamp()-interval '31 days',purge_at=statement_timestamp()-interval '1 day'
  where membership_incarnation=current_setting('d5.pair')::uuid;
update atum_private.company_private_cos_identity_jobs set state='retired',teardown_state='complete'
  where membership_incarnation=current_setting('d5.pair')::uuid;
select set_config('d5.worker',gen_random_uuid()::text,true);
select set_config('d5.claim',atum.company_private_cos_erasure_claim(current_setting('d5.worker')::uuid,10)::text,true);
select set_config('d5.erasure',current_setting('d5.claim')::jsonb#>>'{items,0,erasureId}',true);
select set_config('d5.operation',gen_random_uuid()::text,true);
select is(current_setting('d5.claim')::jsonb#>'{items,0,nativeRequired}','true'::jsonb,
  'native coverage is required even with no witness or published backup inventory');

create function pg_temp.step(op text,extra jsonb default '{}'::jsonb) returns jsonb language sql as $$
  select atum.company_private_cos_erasure_worker(current_setting('d5.worker')::uuid,
    jsonb_build_object('operation',op,'erasureId',current_setting('d5.erasure'))||extra)
$$;
create function pg_temp.inventory(rev integer) returns jsonb language sql as $$
  select jsonb_build_object('revision',rev,'sealed',true,'scope',jsonb_build_object('kind','pair',
    'companyId',i.company,'pairId',i.membership_incarnation,'incarnation',p.membership_epoch),
    'objectStores',jsonb_build_array(jsonb_build_object('bucket','native-backups','prefix',i.company::text||'/'||i.agent::text||'/')),
    'runtimes',(select jsonb_agg(jsonb_build_object('runtime',jsonb_build_object('hostId',g.host,'agentId',g.agent,'runtimeGeneration',g.generation),
      'items',jsonb_build_array(jsonb_build_object('kind','home','ref',g.home_ref),
        jsonb_build_object('kind','local_snapshot','ref','sha256:'||repeat('b',64)),
        jsonb_build_object('kind','derived','ref','native-recall:'||g.agent::text||':'||g.generation),
        jsonb_build_object('kind','backup_object','ref','s3://native-backups/'||i.company::text||'/'||i.agent::text||'/restore/1794528000000000001/private.zip','version','data-version-1'))))
      from atum_private.company_erasure_generations g where g.company=i.company and g.agent=i.agent))
  from atum_private.company_private_cos_erasure_intents i join atum_private.company_private_cos_pairs p using(membership_incarnation)
  where i.erasure_id=current_setting('d5.erasure')::uuid
$$;
create function pg_temp.report() returns jsonb language sql as $$
  select jsonb_build_object('report',jsonb_build_object('inventoryRevision',native_inventory->'revision','verified',true,
    'missingItems','[]'::jsonb,'unexpectedItems','[]'::jsonb,'witnessOperations',jsonb_build_array(jsonb_build_object(
      'operationId',current_setting('d5.operation'),'sha256',repeat('a',64)))))
  from atum_private.company_private_cos_erasure_intents where erasure_id=current_setting('d5.erasure')::uuid
$$;

select pg_temp.step('fenced');
select atum.company_private_cos_erasure_inventory(current_setting('d5.erasure')::uuid,pg_temp.inventory(1));

select has_function('atum','company_host_erasure',array['uuid','uuid','text','jsonb','text'],'host-only erasure authority exists');
create function pg_temp.witness() returns jsonb language sql as $$
 select jsonb_build_object('profile','atum.company-erasure-witness/1','operation_id',current_setting('d5.operation'),
 'scope',jsonb_build_object('kind','pair','company_id',i.company,'pair_id',i.membership_incarnation,'incarnation',p.membership_epoch),
 'runtime',jsonb_build_object('host_id',g.host,'agent_id',g.agent,'runtime_generation',g.generation),
 'items',(select jsonb_agg(value||jsonb_build_object('state',case when value->>'kind' in ('home','local_snapshot') then 'absent' else 'pending' end,
   'observed_at',clock_timestamp())) from jsonb_array_elements(pg_temp.inventory(1)#>'{runtimes,0,items}')),
 'complete',true,'issued_at',clock_timestamp())
 from atum_private.company_private_cos_erasure_intents i join atum_private.company_private_cos_pairs p using(membership_incarnation)
 join atum_private.company_erasure_generations g on g.company=i.company and g.agent=i.agent
 where i.erasure_id=current_setting('d5.erasure')::uuid
$$;
select set_config('d5.witness',pg_temp.witness()::text,true);
create function pg_temp.request(op text default 'erasure.witness') returns jsonb language sql as $$
 select jsonb_build_object('profile','atum.company-host/1','operationId',current_setting('d5.operation'),'effectId',current_setting('d5.operation'),
 'call',jsonb_build_object('operation',op,'payload',jsonb_build_object('physicalIncarnation',g.host_incarnation,'inventoryRevision',1)||
 case when op='erasure.witness' then jsonb_build_object('witness',current_setting('d5.witness')::jsonb)
 else jsonb_build_object('witnessOperationId',current_setting('d5.operation')) end))
 from atum_private.company_erasure_generations g where g.agent=current_setting('d0.pair')::uuid
$$;
create function pg_temp.send(op text default 'erasure.witness',digest text default encode(sha256(convert_to('d0-host-secret','UTF8')),'hex')) returns jsonb language sql as $$
 select atum.company_host_erasure(g.host,g.host_incarnation,digest,pg_temp.request(op),
 case when op='erasure.witness' then current_setting('d5.witness') else null end)
 from atum_private.company_erasure_generations g where g.agent=current_setting('d0.pair')::uuid
$$;
select throws_ok($$select pg_temp.send('erasure.witness',repeat('f',64))$$,'42501','matrix_denied','forged or process credential cannot issue receipt');
select throws_ok($$select atum.company_host_erasure(g.host,gen_random_uuid(),encode(sha256(convert_to('d0-host-secret','UTF8')),'hex'),pg_temp.request(),current_setting('d5.witness')) from atum_private.company_erasure_generations g where g.agent=current_setting('d0.pair')::uuid$$,
 '42501','matrix_denied','wrong physical incarnation refuses');
select throws_ok($$select atum.company_host_erasure(g.host,g.host_incarnation,encode(sha256(convert_to('d0-host-secret','UTF8')),'hex'),
 jsonb_set(pg_temp.request(),'{call,payload,inventoryRevision}','2'),current_setting('d5.witness')) from atum_private.company_erasure_generations g where g.agent=current_setting('d0.pair')::uuid$$,
 '42501','matrix_denied','stale inventory revision never receives ACK');
select set_config('d5.original',current_setting('d5.witness'),true);
select set_config('d5.witness',jsonb_set(current_setting('d5.original')::jsonb,'{runtime,runtime_generation}','99')::text,true);
select throws_ok($$select pg_temp.send()$$,'42501','matrix_denied','invented retired generation refuses');
select set_config('d5.witness',current_setting('d5.original'),true);
select set_config('d5.receipt',pg_temp.send()::text,true);
select is(pg_temp.send(),current_setting('d5.receipt')::jsonb,'identical replay returns immutable receipt');
select is(current_setting('d5.receipt')::jsonb->>'witnessDigest',encode(sha256(convert_to(current_setting('d5.witness'),'UTF8')),'hex'),'SQL hashes exact canonical UTF8 bytes');
select is(jsonb_array_length(atum.company_host_erasure_witnesses(current_setting('d5.erasure')::uuid)),1,'D5 receives durable authenticated witness');
select is((select local_cleanup_at is null from atum_private.company_private_cos_erasure_intents where erasure_id=current_setting('d5.erasure')::uuid),true,'complete bit never self ACKs cleanup');
select lives_ok($$select pg_temp.send('erasure.local_cleanup')$$,'host-only local cleanup ACK accepts all independently inventoried local roots');
select ok((select local_cleanup_at is not null from atum_private.company_private_cos_erasure_intents where erasure_id=current_setting('d5.erasure')::uuid),'native ACK feeds existing cleanup fence');
select throws_ok($$select pg_temp.send('erasure.local_cleanup',repeat('f',64))$$,'42501','matrix_denied','cleanup refuses process credentials too');
select ok(not has_function_privilege('authenticated','atum.company_host_erasure(uuid,uuid,text,jsonb,text)','execute'),'agent has no SQL cleanup grant');
update atum_private.agent_runtime_hosts set digest=repeat('e',64) where computer=(current_setting('d5.witness')::jsonb#>>'{runtime,host_id}')::uuid;
select throws_ok($$select pg_temp.send()$$,'42501','matrix_denied','revoked host cannot replay');
select * from finish();
\else
select plan(1);
select skip('0404 erasure authority deliberately held',1);
select * from finish();
\endif
rollback;
