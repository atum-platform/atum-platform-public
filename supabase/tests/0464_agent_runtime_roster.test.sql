begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
select set_config('r.owner',atum.matrix_resolve_principal('https://roster.invalid','ROSTEROWNER')->>'principal',true);
select set_config('r.agent',atum.matrix_assign_agent(current_setting('r.owner')::uuid,'https://roster.invalid','roster-agent','@roster:roster.invalid')::text,true);
create function pg_temp.roster() returns jsonb language sql as $$
 select e from jsonb_array_elements(atum.matrix_agents_projection(current_setting('r.owner')::uuid)) e
 where e->>'principal'=current_setting('r.agent')
$$;
select ok(not (pg_temp.roster() ? 'runtime'),'absent runtime row omits key');
insert into atum_private.cloud_controllers(id,capacity) values('46400000-0000-4000-8000-000000000010',10);
insert into atum.matrix_executors(id,owner,agent,device,operation_id,state)
 values('46400000-0000-4000-8000-000000000011',current_setting('r.owner')::uuid,current_setting('r.agent')::uuid,'ROSTER',gen_random_uuid(),'active');
insert into atum_private.cloud_enrollments(owner,agent,kind,executor,controller,request_id,request_hash,disclosure_version,state,trust)
 values(current_setting('r.owner')::uuid,current_setting('r.agent')::uuid,'cloud','46400000-0000-4000-8000-000000000011','46400000-0000-4000-8000-000000000010',gen_random_uuid(),repeat('d',64),1,'active','trusted');
insert into atum_private.agent_runtime(owner,agent,runtime,computer)
 values(current_setting('r.owner')::uuid,current_setting('r.agent')::uuid,'controller','46400000-0000-4000-8000-000000000001');
select ok(not (pg_temp.roster() ? 'runtime'),'controller omits key');
select is(pg_temp.roster()->>'answering',(select answering_mode from atum.matrix_agents where principal=current_setting('r.agent')::uuid),'controller roster reads stored answering');
select atum.agent_runtime_configure(current_setting('r.owner')::uuid,current_setting('r.agent')::uuid,'46400000-0000-4000-8000-000000000001','46400000-0000-4000-8000-000000000003','hermes:test','/agents/roster','roster-credentials');
-- Assembly with 0466 requires platform preparation before granting Hermes authority.
-- Match the synthetic G12 fixture; receipt validation itself is covered by 0466.
do $$ begin
 if to_regprocedure('atum.agent_ratelimit_record(uuid,uuid,bigint,text)') is not null then
  update atum_private.agent_runtime r set ratelimit_override_receipt=jsonb_build_object(
   'matrix_user',a.matrix_user,'override',jsonb_build_object('messages_per_second',0,'burst_count',0),'cleanup','complete')
  from atum.matrix_agents a where a.principal=r.agent and r.agent=current_setting('r.agent')::uuid;
 end if;
end $$;
select atum.agent_runtime_begin(current_setting('r.owner')::uuid,current_setting('r.agent')::uuid,0,'hermes','46400000-0000-4000-8000-000000000001');
select atum.agent_runtime_finish(owner,agent,generation,handover,
 '{"version":1,"syncToken":null,"roomFrontiers":[],"acceptedUnanswered":[],"deliveryObligations":[],"schedules":[],"homeGeneration":0,"senderId":"roster","matrixDeviceId":"ROSTER"}',
 '{"drained":true,"stopped":true,"credentialsRevoked":true,"storageFenced":true}') from atum_private.agent_runtime where agent=current_setting('r.agent')::uuid;
select is(pg_temp.roster()->>'runtime','hermes','trusted active Hermes runtime published');
select is((select answering_mode from atum.matrix_agents where principal=current_setting('r.agent')::uuid),'cloud','real cutover persists cloud answering');
select is(pg_temp.roster()->>'answering',(select answering_mode from atum.matrix_agents where principal=current_setting('r.agent')::uuid),'Hermes roster reads stored answering without override');
select throws_ok(format('select atum.matrix_agent_set_answering_mode(%L,%L,''local'',''cloud'')',current_setting('r.owner'),current_setting('r.agent')),'P0001','matrix_denied','Hermes refuses local through existing setter');
select throws_ok(format('update atum.matrix_agents set answering_mode=''local'' where principal=%L',current_setting('r.agent')),'P0001','matrix_denied','row guard covers policy/compatibility writers');
create function pg_temp.local_refusal() returns text language plpgsql as $$
declare detail text;
begin
 perform atum.matrix_agent_set_answering_mode(current_setting('r.owner')::uuid,current_setting('r.agent')::uuid,'local','cloud');
 return 'accepted';
exception when others then get stacked diagnostics detail=pg_exception_detail; return sqlstate||':'||sqlerrm||':'||detail;
end $$;
select is(pg_temp.local_refusal(),'P0001:matrix_denied:cloud_answering','local refusal uses existing typed cloud_answering reason');
insert into atum_private.matrix_execution_policies(agent,owner,revision,destination_order,disabled,legacy_answering_mode,updated_at)
 values(current_setting('r.agent')::uuid,current_setting('r.owner')::uuid,1,array['cloud'],array[]::text[],'cloud',clock_timestamp())
 on conflict(agent) do nothing;
select is(pg_temp.local_refusal(),'P0001:matrix_denied:cloud_answering','policy-backed Hermes setter keeps typed cloud_answering refusal');
select is((select count(*) from atum_private.agent_runtime r join atum.matrix_agents m on m.principal=r.agent and m.owner=r.owner where atum_private.agent_roster_runtime(r.owner,r.agent)='hermes' and m.answering_mode='local'),0::bigint,'precondition: no eligible Hermes agent stores local');
select ok(pg_temp.roster() ?& array['hire','answering','answeringChangedAt','roomId','principal','matrixUser','retired_agents'],'existing roster fields preserved');
update atum_private.agent_runtime set desired='stopped' where agent=current_setting('r.agent')::uuid;
select is(pg_temp.roster()->>'runtime','hermes','stopped runtime keeps routing identity');
update atum_private.cloud_enrollments set trust='pending' where agent=current_setting('r.agent')::uuid;
select ok(not (pg_temp.roster() ? 'runtime'),'pending trust omits key');
update atum_private.cloud_enrollments set trust='trusted',state='revoking' where agent=current_setting('r.agent')::uuid;
select ok(not (pg_temp.roster() ? 'runtime'),'revoking enrollment omits key');
update atum_private.cloud_enrollments set state='active' where agent=current_setting('r.agent')::uuid;
update atum.principals set state='suspended' where id=current_setting('r.owner')::uuid;
select throws_ok(format('select atum.matrix_agents_projection(%L::uuid)',current_setting('r.owner')),'P0001','matrix_denied','suspended owner retains existing denial');
select is(atum_private.agent_roster_runtime(current_setting('r.owner')::uuid,current_setting('r.agent')::uuid),null,'suspended owner runtime ineligible');
select ok(not has_function_privilege('service_role','atum_private.agent_roster_runtime(uuid,uuid)','EXECUTE'),'helper remains private');
select * from finish();
rollback;
