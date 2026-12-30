\set ON_ERROR_STOP on
begin;
set local search_path=public,extensions;
select plan(6);

select set_config('read.owner',atum.matrix_resolve_principal('https://work.test','O-WORK-SEL-READ')->>'principal',true);
select set_config('read.other',atum.matrix_resolve_principal('https://work.test','O-WORK-SEL-OTHER')->>'principal',true);
select set_config('read.agent',atum.matrix_assign_agent(current_setting('read.owner')::uuid,
  'https://work.test','work-sel-read','@work-sel-read:work.test')::text,true);

select is(atum.device_service_work_selection_read(current_setting('read.owner')::uuid,current_setting('read.agent')::uuid),
  '{"revision":0,"selection":null}'::jsonb,'an agent with no stored choice starts at revision zero');

insert into atum_private.matrix_model_choices(owner,agent,revision,model,effort,policy_digest,work_selection)
select current_setting('read.owner')::uuid,current_setting('read.agent')::uuid,2,c.alias,c.default_effort,p.policy_digest,
  '{"provider":"atum-work","plan":"claude","model":"claude-opus-5-5"}'::jsonb
from atum_private.matrix_model_policy p join atum_private.matrix_model_catalog c on c.alias='nguyet-thuc'
where p.singleton;

select ok(not exists(select 1 from atum_private.work_agent_state where agent_principal=current_setting('read.agent')::uuid),
  'this agent has no announcement on any Mac');
select is(atum.device_service_work_selection_read(current_setting('read.owner')::uuid,current_setting('read.agent')::uuid),
  '{"revision":2,"selection":{"provider":"atum-work","plan":"claude","model":"claude-opus-5-5"}}'::jsonb,
  'the owner reads the native plan and its write revision without an announcement');
select throws_ok($q$select atum.device_service_work_selection_read(current_setting('read.other')::uuid,
  current_setting('read.agent')::uuid)$q$,'P0001','matrix_not_found','another owner cannot read the agent');

update atum_private.matrix_model_choices set work_selection=null,revision=3
where owner=current_setting('read.owner')::uuid and agent=current_setting('read.agent')::uuid;
select is(atum.device_service_work_selection_read(current_setting('read.owner')::uuid,current_setting('read.agent')::uuid),
  '{"revision":3,"selection":null}'::jsonb,'clearing the selection preserves the current write fence');
select ok(has_function_privilege('service_role','atum.device_service_work_selection_read(uuid,uuid)','execute') and
  not has_function_privilege('authenticated','atum.device_service_work_selection_read(uuid,uuid)','execute') and
  not has_function_privilege('anon','atum.device_service_work_selection_read(uuid,uuid)','execute'),
  'only the Shell service role can invoke the owner read through the Data API');

select * from finish();
rollback;
