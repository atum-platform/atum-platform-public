-- 0663: host runtime reads keep their exact queries and authority while
-- running as PL/pgSQL. Each new function is compared with a pg_temp copy of
-- its predecessor SQL body over a state matrix: personal, placement, company,
-- revoked, suspended, receipt, foreign-host and expiry states.
\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

-- Shape: language changes; security, search_path, volatility and ACL do not.
select is((select string_agg(format('%s|%s|%s|%s|%s|%s',p.oid::regprocedure,l.lanname,p.prosecdef,p.provolatile,
    array_to_string(p.proconfig,';'),array_to_string(p.proacl,';')),E'\n' order by p.oid::regprocedure::text collate "C")
  from pg_proc p join pg_language l on l.oid=p.prolang
  where p.oid in ('atum.agent_runtime_host_snapshot(uuid,uuid,text)'::regprocedure,'atum.agent_runtime_host_enrollments()'::regprocedure,
    'atum_private.agent_runtime_enrolled(uuid,uuid)'::regprocedure,'atum_private.s2_personal_enrolled(uuid,uuid)'::regprocedure,
    'atum_private.agent_ratelimit_verified(uuid)'::regprocedure)),
  concat_ws(E'\n',
    'atum.agent_runtime_host_enrollments()|plpgsql|t|v|search_path=pg_catalog, pg_temp|postgres=X/postgres;service_role=X/postgres',
    'atum.agent_runtime_host_snapshot(uuid,uuid,text)|plpgsql|t|v|search_path=pg_catalog, pg_temp|postgres=X/postgres;service_role=X/postgres',
    'atum_private.agent_ratelimit_verified(uuid)|plpgsql|t|s|search_path=pg_catalog, pg_temp|postgres=X/postgres',
    'atum_private.agent_runtime_enrolled(uuid,uuid)|plpgsql|t|v|search_path=pg_catalog, pg_temp|postgres=X/postgres',
    'atum_private.s2_personal_enrolled(uuid,uuid)|plpgsql|t|s|search_path=pg_catalog, pg_temp|postgres=X/postgres'),
  'PL/pgSQL bodies keep security definer, search_path, volatility and ACL');
select ok((select string_agg(md5(prosrc),',' order by oid::regprocedure::text collate "C") in (
    '35e22718e051371cc81a3c9326bf6582,578c03db0647b1c52290eb41f23851e6,622b727791c19d5f125a0076066e6390,a7447b28f70dba80be2131f376d05177,b35e38d6de7847d644181c65d82436ea',
    '4a1c04033532764f23062888672f6114,578c03db0647b1c52290eb41f23851e6,622b727791c19d5f125a0076066e6390,a7447b28f70dba80be2131f376d05177,b35e38d6de7847d644181c65d82436ea'
  ) from pg_proc
  where oid in ('atum.agent_runtime_host_snapshot(uuid,uuid,text)'::regprocedure,'atum.agent_runtime_host_enrollments()'::regprocedure,
    'atum_private.agent_runtime_enrolled(uuid,uuid)'::regprocedure,'atum_private.s2_personal_enrolled(uuid,uuid)'::regprocedure,
    'atum_private.agent_ratelimit_verified(uuid)'::regprocedure)),
  '0663 or reviewed 0670 bodies are installed');
select ok(not has_function_privilege(r,f,'execute'),format('%s cannot execute %s',r,f))
  from unnest(array['anon','authenticated']) r,
  unnest(array['atum.agent_runtime_host_snapshot(uuid,uuid,text)','atum.agent_runtime_host_enrollments()']) f;
select ok(has_function_privilege('service_role',f,'execute'),format('service_role keeps %s',f))
  from unnest(array['atum.agent_runtime_host_snapshot(uuid,uuid,text)','atum.agent_runtime_host_enrollments()']) f;
select ok(not has_function_privilege(r,f,'execute'),format('%s cannot execute private %s',r,f))
  from unnest(array['anon','authenticated','service_role']) r,
  unnest(array['atum_private.agent_runtime_enrolled(uuid,uuid)','atum_private.s2_personal_enrolled(uuid,uuid)','atum_private.agent_ratelimit_verified(uuid)']) f;

-- Predecessor reference bodies (0479, 0495, 0466, 0527, 0480 as installed
-- through 0662), wired to each other instead of to the 0663 functions.
create function pg_temp.ref_personal_enrolled(p_owner uuid,p_agent uuid) returns boolean language sql stable as $$
 select exists(select 1 from atum_private.cloud_enrollments e where e.owner=p_owner and e.agent=p_agent
 and e.kind='cloud' and e.state='active' and e.trust='trusted')
 or exists(select 1 from atum_private.agent_runtime_placements e where e.owner=p_owner and e.agent=p_agent
 and e.state='active' and e.disclosure_basis='service_policy')
$$;
create function pg_temp.ref_enrolled(p_owner uuid,p_agent uuid) returns boolean language sql as $$
 select pg_temp.ref_personal_enrolled(p_owner,p_agent)
 or atum_private.company_runtime_eligible(p_owner,p_agent)
$$;
create function pg_temp.ref_ratelimit_verified(p_agent uuid) returns boolean language sql stable as $$
 select coalesce((select r.ratelimit_override_receipt->>'matrix_user'=a.matrix_user
   and r.ratelimit_override_receipt->'override'='{"messages_per_second":0,"burst_count":0}'::jsonb
   and r.ratelimit_override_receipt->>'cleanup'='complete'
   from atum_private.agent_runtime r join atum.matrix_agents a on a.principal=r.agent and a.owner=r.owner
   where r.agent=p_agent),false)
$$;
-- Unchanged plpgsql pre-snapshot, calling the reference enrollment helper.
create function pg_temp.ref_pre_snapshot(p_computer uuid,p_incarnation uuid,p_digest text) returns jsonb language plpgsql as $$
declare result jsonb;
begin
 if not exists(select 1 from atum_private.agent_runtime_hosts where computer=p_computer and incarnation=p_incarnation and digest=p_digest) then raise exception 'runtime_host_denied'; end if;
 perform atum.agent_runtime_expire_moves();
 select coalesce(jsonb_agg(to_jsonb(r) order by r.agent),'[]'::jsonb) into result from atum_private.agent_runtime r
 where r.computer=p_computer and r.incarnation=p_incarnation and r.runtime='hermes'
 and (exists(select 1 from atum.principals p where p.id=r.owner and p.kind='human' and p.state='active') or atum_private.company_runtime_eligible(r.owner,r.agent))
 and pg_temp.ref_enrolled(r.owner,r.agent);
 return result;
end $$;
select ok((select md5(prosrc) in ('d37bf573d466986118bf047f227ed686','a1cfc169f0c60113767e693879beb359')
  from pg_proc where oid='atum_private.ratelimit_pre_host_snapshot(uuid,uuid,text)'::regprocedure),
  'pre-snapshot body is 0663 or its reviewed 0670 successor');
create function pg_temp.ref_snapshot(p_computer uuid,p_incarnation uuid,p_digest text) returns jsonb language sql as $$
 select coalesce(jsonb_agg(atum_private.s2_native_runtime_scope((row-'ratelimit_override_receipt')||jsonb_build_object(
   'ratelimit_override_applied',pg_temp.ref_ratelimit_verified((row->>'agent')::uuid))) order by row->>'agent'),'[]'::jsonb)
 from jsonb_array_elements(pg_temp.ref_pre_snapshot(p_computer,p_incarnation,p_digest)) row
$$;
create function pg_temp.ref_enrollments() returns jsonb language sql as $$
 select coalesce(jsonb_agg(jsonb_build_object('computer',h.computer,'incarnation',h.incarnation,
 'digest',h.digest,'owners',coalesce((select jsonb_agg(distinct r.owner order by r.owner)
 from atum_private.agent_runtime r where r.computer=h.computer and r.incarnation=h.incarnation
 and r.runtime='hermes' and pg_temp.ref_enrolled(r.owner,r.agent)
 and (exists(select 1 from atum.principals p where p.id=r.owner and p.state='active' and p.kind='human') or atum_private.company_runtime_eligible(r.owner,r.agent))),'[]'::jsonb))
 order by h.computer),'[]'::jsonb) from atum_private.agent_runtime_hosts h
$$;
-- Every host's snapshot plus enrollments, from the 0663 or reference bodies.
create function pg_temp.views(p_new boolean) returns jsonb language plpgsql as $$
begin
 return jsonb_build_object('enrollments',case when p_new then atum.agent_runtime_host_enrollments() else pg_temp.ref_enrollments() end,
  'snapshots',(select coalesce(jsonb_object_agg(h.computer::text,case when p_new
     then atum.agent_runtime_host_snapshot(h.computer,h.incarnation,h.digest)
     else pg_temp.ref_snapshot(h.computer,h.incarnation,h.digest) end),'{}'::jsonb) from atum_private.agent_runtime_hosts h),
  'enrolled',(select coalesce(jsonb_object_agg(r.agent::text,jsonb_build_array(
     case when p_new then atum_private.agent_runtime_enrolled(r.owner,r.agent) else pg_temp.ref_enrolled(r.owner,r.agent) end,
     case when p_new then atum_private.s2_personal_enrolled(r.owner,r.agent) else pg_temp.ref_personal_enrolled(r.owner,r.agent) end,
     case when p_new then atum_private.agent_ratelimit_verified(r.agent) else pg_temp.ref_ratelimit_verified(r.agent) end)),'{}'::jsonb)
     from atum_private.agent_runtime r));
end $$;

-- Company host fixture (two organization runtimes on their own hosts).
\ir fixtures/0467_company_host.seed.sql

-- Personal fixture: one human owner, five agents on one host and one elsewhere.
select set_config('p.owner',atum.matrix_resolve_principal('https://p0663.invalid','P0663OWNER')->>'principal',false);
select set_config('p.c','66300000-0000-4000-8000-000000000001',false);
select set_config('p.i','66300000-0000-4000-8000-000000000002',false);
insert into atum_private.cloud_controllers(id,capacity) values('66300000-0000-4000-8000-000000000010',10);
select atum.agent_runtime_host_register(current_setting('p.c')::uuid,current_setting('p.i')::uuid,repeat('a',64));
select atum.agent_runtime_host_register('66300000-0000-4000-8000-000000000003','66300000-0000-4000-8000-000000000004',repeat('b',64));
insert into atum_private.agent_runtime_placement_hosts(computer,capacity,enabled,image,home_root,credential_binding)
 values(current_setting('p.c')::uuid,4,true,'hermes:test','/agents','opaque');
do $$
declare o uuid:=current_setting('p.owner')::uuid; a uuid; ex uuid;
begin
 for i in 1..6 loop
  if i=1 then a:=atum.matrix_assign_agent(o,'https://p0663.invalid','p0663-agent-1','@p0663a1:p0663.invalid');
  else
   insert into atum.principals(kind) values('agent') returning id into a;
   insert into atum.matrix_agents(owner,principal,issuer,mas_user,matrix_user) values(o,a,'https://p0663.invalid','p0663-agent-'||i,'@p0663a'||i||':p0663.invalid');
  end if;
  perform set_config('p.a'||i,a::text,false);
  -- a1, a3, a4, a6 cloud-enrolled; a2 by service-policy placement; a5 not enrolled.
  if i in (1,3,4,6) then
   ex:=gen_random_uuid();
   insert into atum.matrix_executors(id,owner,agent,device,operation_id,state) values(ex,o,a,'P'||i,gen_random_uuid(),'active');
   insert into atum_private.cloud_enrollments(owner,agent,kind,executor,controller,request_id,request_hash,disclosure_version,state,trust)
    values(o,a,'cloud',ex,'66300000-0000-4000-8000-000000000010',gen_random_uuid(),repeat('d',64),1,'active','trusted');
  end if;
  -- The runtime row follows the executor, as the legacy-path gate requires.
  insert into atum_private.agent_runtime(agent,owner,runtime,generation,computer,incarnation,image,home_root,credential_binding)
   values(a,o,'hermes',1,case when i=6 then '66300000-0000-4000-8000-000000000003'::uuid else current_setting('p.c')::uuid end,
     case when i=6 then '66300000-0000-4000-8000-000000000004'::uuid else current_setting('p.i')::uuid end,'hermes:test','/agents/p'||i,'opaque');
  if i=2 then
   insert into atum_private.agent_runtime_placements(agent,owner,computer,disclosure_version,state)
    values(a,o,current_setting('p.c')::uuid,1,'active');
  end if;
 end loop;
end $$;
create function pg_temp.psnap() returns jsonb language sql as $$
 select atum.agent_runtime_host_snapshot(current_setting('p.c')::uuid,current_setting('p.i')::uuid,repeat('a',64))
$$;
create function pg_temp.powners() returns jsonb language sql as $$
 select e->'owners' from jsonb_array_elements(atum.agent_runtime_host_enrollments()) e where e->>'computer'=current_setting('p.c')
$$;

-- S0: baseline.
select is(pg_temp.views(true),pg_temp.views(false),'S0 baseline: 0663 equals predecessor');
select is((select jsonb_agg(x->>'agent' order by x->>'agent') from jsonb_array_elements(pg_temp.psnap()) x),
  (select jsonb_agg(a order by a) from unnest(array[current_setting('p.a1'),current_setting('p.a2'),current_setting('p.a3'),current_setting('p.a4')]) a),
  'S0 snapshot lists cloud and placement enrollees on this host only');
select is(pg_temp.powners(),jsonb_build_array(current_setting('p.owner')),'S0 enrollments list the personal owner');
select ok(jsonb_array_length(atum.agent_runtime_host_enrollments())>=4,'S0 company and personal hosts are all discovered');
select ok((select bool_and(x->>'audience'='owner' and x->'ratelimit_override_applied'='false'::jsonb and not x ? 'ratelimit_override_receipt')
  from jsonb_array_elements(pg_temp.psnap()) x),'S0 personal rows keep owner audience, receipt hidden, override not applied');
select ok((select bool_and(atum.agent_runtime_host_snapshot(r.computer,r.incarnation,h.digest)->0 ? 'company_binding')
  from atum_private.agent_runtime r join atum_private.agent_runtime_hosts h using(computer,incarnation)
  where r.owner=current_setting('d0.company')::uuid),'S0 company rows carry the company binding');

-- S1: a verified receipt applies the override; a mismatched one does not.
update atum_private.agent_runtime set ratelimit_override_receipt=jsonb_build_object('matrix_user','@p0663a1:p0663.invalid',
  'override','{"messages_per_second":0,"burst_count":0}'::jsonb,'cleanup','complete') where agent=current_setting('p.a1')::uuid;
update atum_private.agent_runtime set ratelimit_override_receipt=jsonb_build_object('matrix_user','@other:p0663.invalid',
  'override','{"messages_per_second":0,"burst_count":0}'::jsonb,'cleanup','complete') where agent=current_setting('p.a3')::uuid;
select is(pg_temp.views(true),pg_temp.views(false),'S1 receipts: 0663 equals predecessor');
select is((select jsonb_object_agg(x->>'agent',x->'ratelimit_override_applied') from jsonb_array_elements(pg_temp.psnap()) x
  where x->>'agent' in (current_setting('p.a1'),current_setting('p.a3'))),
  jsonb_build_object(current_setting('p.a1'),true,current_setting('p.a3'),false),'S1 only the matching receipt applies');

-- S2: revoked cloud enrollment and revoked placement drop out immediately.
update atum_private.cloud_enrollments set state='revoked' where agent=current_setting('p.a3')::uuid;
update atum_private.agent_runtime_placements set state='revoked' where agent=current_setting('p.a2')::uuid;
select is(pg_temp.views(true),pg_temp.views(false),'S2 revocation: 0663 equals predecessor');
select is((select jsonb_agg(x->>'agent' order by x->>'agent') from jsonb_array_elements(pg_temp.psnap()) x),
  (select jsonb_agg(a order by a) from unnest(array[current_setting('p.a1'),current_setting('p.a4')]) a),
  'S2 revoked enrollees leave the snapshot in the same transaction');

-- S3: a recovery-needed enrollment and a non-Hermes runtime are excluded.
update atum_private.cloud_enrollments set trust='recovery_needed' where agent=current_setting('p.a4')::uuid;
update atum_private.agent_runtime set runtime='controller' where agent=current_setting('p.a1')::uuid;
select is(pg_temp.views(true),pg_temp.views(false),'S3 trust and runtime: 0663 equals predecessor');
select is(pg_temp.psnap(),'[]'::jsonb,'S3 no eligible personal row remains');
select is(pg_temp.powners(),'[]'::jsonb,'S3 host enrollment lists no owner');
update atum_private.cloud_enrollments set trust='trusted' where agent=current_setting('p.a4')::uuid;
update atum_private.agent_runtime set runtime='hermes' where agent=current_setting('p.a1')::uuid;

-- S4: a suspended owner disappears from snapshots and enrollments.
update atum.principals set state='suspended' where id=current_setting('p.owner')::uuid;
select is(pg_temp.views(true),pg_temp.views(false),'S4 suspended owner: 0663 equals predecessor');
select is(pg_temp.psnap(),'[]'::jsonb,'S4 suspended owner has no snapshot rows');
select is(pg_temp.powners(),'[]'::jsonb,'S4 suspended owner is not enrolled');
update atum.principals set state='active' where id=current_setting('p.owner')::uuid;

-- S5: a stopped company keeps scope; an unknown company agent is not eligible.
update atum_private.agent_runtime set desired='stopped' where owner=current_setting('d0.company')::uuid;
select is(pg_temp.views(true),pg_temp.views(false),'S5 stopped company: 0663 equals predecessor');
select ok(not atum_private.agent_runtime_enrolled(current_setting('d0.company')::uuid,current_setting('p.a1')::uuid),
  'S5 a personal agent is never enrolled under a company owner');

-- S6: an expired move is abandoned by the snapshot itself, as before.
update atum_private.agent_runtime set state='moving',handover=gen_random_uuid(),target_runtime='controller',
  moving_deadline=clock_timestamp()-interval '1 second' where agent=current_setting('p.a4')::uuid;
select is((select jsonb_agg(x->>'state') from jsonb_array_elements(pg_temp.psnap()) x where x->>'agent'=current_setting('p.a4')),
  '["active"]'::jsonb,'S6 snapshot expires the abandoned move before reading');
select is((select (state,desired,generation,handover) from atum_private.agent_runtime where agent=current_setting('p.a4')::uuid)::text,
  '(active,stopped,2,)','S6 expiry bumps the generation and stops the runtime');
select is(pg_temp.views(true),pg_temp.views(false),'S6 after expiry: 0663 equals predecessor');

-- S7: host authentication failures are unchanged.
select throws_ok($$select atum.agent_runtime_host_snapshot(current_setting('p.c')::uuid,current_setting('p.i')::uuid,repeat('b',64))$$,
  'P0001','runtime_host_denied','S7 wrong digest is denied');
select throws_ok($$select pg_temp.ref_snapshot(current_setting('p.c')::uuid,current_setting('p.i')::uuid,repeat('b',64))$$,
  'P0001','runtime_host_denied','S7 predecessor denies the same digest');
select throws_ok($$select atum.agent_runtime_host_snapshot(current_setting('p.c')::uuid,gen_random_uuid(),repeat('a',64))$$,
  'P0001','runtime_host_denied','S7 stale incarnation is denied');
select throws_ok($$select atum.agent_runtime_host_snapshot(null,null,null)$$,'P0001','runtime_host_denied','S7 null host is denied');

-- S8: re-registering the host under a new incarnation leaves old bindings out.
select atum.agent_runtime_host_register(current_setting('p.c')::uuid,'66300000-0000-4000-8000-000000000005',repeat('a',64));
select is(pg_temp.views(true),pg_temp.views(false),'S8 host reincarnation: 0663 equals predecessor');
select is(pg_temp.powners(),'[]'::jsonb,'S8 old-incarnation runtimes are not enrolled');

select * from finish();
rollback;
