\set ON_ERROR_STOP on
begin;
set local search_path = public, extensions;
select no_plan();

-- Mac choice (atum.work-route/1.5): stored choice, validation, clearing, keep-awake fact and the one Automatic ranking.
\if :{?reuse_seed}
select set_config('w.owner', owner::text, true), set_config('w.a1', principal::text, true)
from atum.matrix_agents where mas_user = 'wrelay-a1';
select set_config('w.other', owner::text, true), set_config('w.b1', principal::text, true)
from atum.matrix_agents where mas_user = 'wrelay-b1';
select set_config('w.dev', 'e1b1d4e3-8f72-4a1b-8d4c-3e5f7a9b1c2d', true);
select set_config('w.dev2', 'e2b1d4e3-8f72-4a1b-8d4c-3e5f7a9b1c2d', true);
\else
\ir fixtures/0536_work_relay.inline-seed.sql
\endif

create function pg_temp.mc_err(p_sql text) returns text language plpgsql as $$
declare v_state text; v_msg text; v_detail text;
begin
  execute p_sql; return 'no error';
exception when others then
  get stacked diagnostics v_state=returned_sqlstate,v_msg=message_text,v_detail=pg_exception_detail;
  return v_msg||coalesce(':'||nullif(v_detail,''),'');
end $$;
create function pg_temp.mc_rev() returns bigint language sql as $$
  select coalesce((select revision from atum_private.matrix_model_choices where owner=current_setting('w.owner')::uuid and agent=current_setting('w.a1')::uuid),0) $$;
create function pg_temp.mc_pick(p_device jsonb default null, p_model text default 'gpt-6.2-sol', p_plan text default 'codex', p_rev bigint default null, p_effort text default null) returns jsonb language sql as $$
  select atum.device_service_work_selection_set(current_setting('w.owner')::uuid,jsonb_build_object(
    'operation','work_selection_set','agentPrincipal',current_setting('w.a1'),'expectedRevision',coalesce(p_rev,pg_temp.mc_rev()),
    'selection',jsonb_build_object('provider','atum-work','plan',p_plan,'model',p_model)
      || case when p_device is null then '{}'::jsonb else jsonb_build_object('deviceServiceId',p_device) end
      || case when p_effort is null then '{}'::jsonb else jsonb_build_object('effort',p_effort) end))
$$;
create function pg_temp.mc_stored() returns jsonb language sql as $$
  select atum.device_service_work_selection_read(current_setting('w.owner')::uuid,current_setting('w.a1')::uuid)->'selection' $$;
create function pg_temp.mc_report(p_device text, p_state text default 'connected') returns jsonb language sql as $$
  select atum.device_service_work_subscription_report(current_setting('w.owner')::uuid,jsonb_build_object(
    'operation','work_subscription_report','accountId',current_setting('w.owner'),'deviceServiceId',p_device,'routeEpoch',1,
    'provider','codex','state',p_state,'observedAt',floor(extract(epoch from clock_timestamp())*1000))) $$;
create function pg_temp.mc_consent(p_devices jsonb) returns jsonb language sql as $$
  select atum.device_service_work_consent_set(current_setting('w.owner')::uuid,jsonb_build_object('operation','work_consent_set',
    'provider','codex','agents','"all"'::jsonb,'devices',p_devices,'alsoWhenScheduled',true)) $$;
create function pg_temp.mc_machines(p_plan text default 'codex') returns jsonb language sql as $$
  select p->'machines' from jsonb_array_elements(atum.device_service_work_plan_machines_read(
    current_setting('w.owner')::uuid,current_setting('w.a1')::uuid,array['codex','claude','antigravity'])->'plans') p where p->>'plan'=p_plan $$;
create function pg_temp.mc_order_ids() returns jsonb language sql as $$
  select coalesce(jsonb_agg(device_service_id order by ord),'[]'::jsonb) from atum_private.work_mac_order(current_setting('w.owner')::uuid) $$;

-- Two Macs of the owner, both signed in to Codex and covered by an account-wide consent; one foreign Mac of another owner.
update atum_private.device_services set display_name='Mac mini' where device_service_id=current_setting('w.dev2')::uuid;
select pg_temp.mc_report(current_setting('w.dev')); select pg_temp.mc_report(current_setting('w.dev2'));
select pg_temp.mc_consent(jsonb_build_array(current_setting('w.dev'),current_setting('w.dev2')));
select set_config('w.foreign','e3b1d4e3-8f72-4a1b-8d4c-3e5f7a9b1c2d',true);
insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,
  matrix_user_id,matrix_device_id,matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state)
select current_setting('w.foreign')::uuid,current_setting('w.other')::uuid,'MacBook Pro','26.6.2',k,atum_private.key_id(k),k,atum_private.key_id(k),'@x:work.test','MCHOICEFOREIGN',
  repeat('a',43),1,array['terminal'],array['fixture'],'active' from (select repeat('c',89)::bytea || int2send(77::smallint) as k) keys;

-- Acceptance: a selection with and without deviceServiceId is stored; absent means Automatic.
select is(pg_temp.mc_pick()-'revision','{"provider":"atum-work","plan":"codex","model":"gpt-6.2-sol"}'::jsonb,'a selection without a Mac saves as Automatic');
select is(pg_temp.mc_pick(to_jsonb(current_setting('w.dev2')))->>'deviceServiceId',current_setting('w.dev2'),'a named Mac saves');
select is(pg_temp.mc_stored()->>'deviceServiceId',current_setting('w.dev2'),'the owner read returns the stored Mac');

-- Acceptance: a write without the field keeps the stored Mac; null clears it.
select is(pg_temp.mc_pick(null,'gpt-6.2-terra')->>'deviceServiceId',current_setting('w.dev2'),'an older write (field absent) keeps the stored Mac');
select is(pg_temp.mc_stored()->>'model','gpt-6.2-terra','the model still changed');
select is(pg_temp.mc_pick('null'::jsonb)->'deviceServiceId' is null,true,'null clears the Mac (Automatic)') ;
select is(pg_temp.mc_stored()?'deviceServiceId',false,'no key is stored after null (JSON null is never stored)');

-- A model and its effort must be available on the same Mac as the saved pin.
select set_config('t.mac1_models', models::text, true) from atum_private.work_subscription_facts
  where device_service_id=current_setting('w.dev')::uuid and provider='codex';
select set_config('t.mac2_models', models::text, true) from atum_private.work_subscription_facts
  where device_service_id=current_setting('w.dev2')::uuid and provider='codex';
update atum_private.work_subscription_facts set models = case device_service_id
  when current_setting('w.dev')::uuid then '[{"id":"gpt-6.2-sol","displayName":"Sol","efforts":["low","max"]}]'::jsonb
  else '[{"id":"gpt-6.2-terra","displayName":"Terra","efforts":["high","medium"]}]'::jsonb end
  where device_service_id in (current_setting('w.dev')::uuid,current_setting('w.dev2')::uuid) and provider='codex';
select is(pg_temp.mc_pick(to_jsonb(current_setting('w.dev')), p_effort=>'max')->>'effort','max','explicit Max is stored on its supporting Mac');
select is(pg_temp.mc_err($q$select pg_temp.mc_pick(null,'gpt-6.2-terra')$q$),
  'matrix_invalid:invalid_field','the inherited pin refuses a model only offered on the other Mac');
select is(pg_temp.mc_err($q$select pg_temp.mc_pick(to_jsonb(current_setting('w.dev')),p_effort=>'medium')$q$),
  'matrix_invalid:invalid_field','a level offered on another model or Mac cannot be stored on the pin');
select is(pg_temp.mc_pick(to_jsonb(current_setting('w.dev'))) ? 'effort',false,'the native default clears the effort key without dropping the pin');
select is(pg_temp.mc_stored()->>'deviceServiceId',current_setting('w.dev'),'clearing effort preserves the explicit Mac');
select pg_temp.mc_pick('null'::jsonb);
update atum_private.work_subscription_facts set models = case device_service_id
  when current_setting('w.dev')::uuid then current_setting('t.mac1_models')::jsonb
  else current_setting('t.mac2_models')::jsonb end
  where device_service_id in (current_setting('w.dev')::uuid,current_setting('w.dev2')::uuid) and provider='codex';

-- Acceptance: only the owner's own active, consented Mac; anything else is invalid_field.
select is(pg_temp.mc_err(format($q$select pg_temp.mc_pick(%L::jsonb)$q$,to_jsonb(current_setting('w.foreign')))),'matrix_invalid:invalid_field','another owner''s Mac is refused');
select is(pg_temp.mc_err(format($q$select pg_temp.mc_pick(%L::jsonb)$q$,to_jsonb('e9b1d4e3-8f72-4a1b-8d4c-3e5f7a9b1c2d'::text))),'matrix_invalid:invalid_field','an unknown Mac is refused');
select is(pg_temp.mc_err($q$select pg_temp.mc_pick('"not-a-uuid"'::jsonb)$q$),'matrix_invalid:invalid','a malformed id is refused');
select is(pg_temp.mc_err(format($q$select atum.device_service_work_selection_set(%L::uuid,jsonb_build_object('operation','work_selection_set','agentPrincipal',%L,
  'expectedRevision',pg_temp.mc_rev(),'selection',jsonb_build_object('provider','atum-work','plan','codex','model','gpt-6.2-sol','deviceServiceId',null,'x',1)))$q$,
  current_setting('w.owner'),current_setting('w.a1'))),'matrix_invalid:invalid','an unknown selection key is refused');
select pg_temp.mc_consent(jsonb_build_array(current_setting('w.dev')));
select is(pg_temp.mc_err(format($q$select pg_temp.mc_pick(%L::jsonb)$q$,to_jsonb(current_setting('w.dev2')))),'matrix_invalid:invalid_field','a Mac outside the plan consent is refused');
select pg_temp.mc_consent(jsonb_build_array(current_setting('w.dev'),current_setting('w.dev2')));

-- Acceptance: an asleep Mac is selectable (its plan fact is stale, not gone).
update atum_private.work_subscription_facts set recorded_at=clock_timestamp()-interval '3 days' where device_service_id=current_setting('w.dev2')::uuid;
select is(atum_private.work_subscription_status(current_setting('w.dev2')::uuid,'codex'),'stale','the Mac is asleep (stale fact)');
select is(pg_temp.mc_pick(to_jsonb(current_setting('w.dev2')))->>'deviceServiceId',current_setting('w.dev2'),'an asleep Mac can be chosen');
select is(pg_temp.mc_machines(),jsonb_build_array(current_setting('w.dev2'),current_setting('w.dev')),'machines lists the asleep Mac too (mini first)');

-- Acceptance: revoking or narrowing the consent clears the choice and bumps the revision.
select set_config('t.rev',pg_temp.mc_rev()::text,true);
select pg_temp.mc_consent(jsonb_build_array(current_setting('w.dev')));
select is(pg_temp.mc_stored()?'deviceServiceId',false,'narrowing the consent clears a Mac it no longer covers');
select is(pg_temp.mc_rev(),current_setting('t.rev')::bigint+1,'and bumps the revision');
select pg_temp.mc_consent(jsonb_build_array(current_setting('w.dev'),current_setting('w.dev2')));
select pg_temp.mc_pick(to_jsonb(current_setting('w.dev')));
select set_config('t.rev',pg_temp.mc_rev()::text,true);
select atum.device_service_work_consent_revoke(current_setting('w.owner')::uuid,'{"operation":"work_consent_revoke","provider":"codex"}');
select is(pg_temp.mc_stored()?'deviceServiceId',false,'revoking the plan consent clears the choice');
select is(pg_temp.mc_rev(),current_setting('t.rev')::bigint+1,'and bumps the revision (revoke)');
select is((pg_temp.mc_stored()->>'model') is not null,true,'the plan and model stay');

-- Acceptance: removing the Mac clears the choice.
select pg_temp.mc_consent(jsonb_build_array(current_setting('w.dev'),current_setting('w.dev2')));
select pg_temp.mc_pick(to_jsonb(current_setting('w.dev2')));
select set_config('t.rev',pg_temp.mc_rev()::text,true);
update atum_private.device_services set state='revoked',revoked_at=clock_timestamp() where device_service_id=current_setting('w.dev2')::uuid;
select is(pg_temp.mc_stored()?'deviceServiceId',false,'removing the Mac clears the choice');
select is(pg_temp.mc_rev(),current_setting('t.rev')::bigint+1,'and bumps the revision (remove)');
select is(pg_temp.mc_err(format($q$select pg_temp.mc_pick(%L::jsonb)$q$,to_jsonb(current_setting('w.dev2')))),'matrix_invalid:invalid_field','a removed Mac is refused');
update atum_private.device_services set state='active',revoked_at=null where device_service_id=current_setting('w.dev2')::uuid;

-- Acceptance: keep-awake is a stored fact, and only the owner's own Mac can report one.
select pg_temp.mc_pick(to_jsonb(current_setting('w.dev')));
select is(atum.device_service_power_report(current_setting('w.owner')::uuid,current_setting('w.dev')::uuid,true),jsonb_build_object('deviceServiceId',current_setting('w.dev')),'power report stored');
select is((select keep_awake from atum_private.device_service_power where device_service_id=current_setting('w.dev')::uuid),true,'keep-awake is stored beside the Mac');
select is(pg_temp.mc_err(format($q$select atum.device_service_power_report(%L::uuid,%L::uuid,true)$q$,current_setting('w.other'),current_setting('w.dev'))),'matrix_not_found','another owner cannot report for this Mac');
select ok(has_function_privilege('service_role','atum.device_service_power_report(uuid,uuid,boolean)','execute')
  and not has_function_privilege('authenticated','atum.device_service_power_report(uuid,uuid,boolean)','execute')
  and not has_function_privilege('anon','atum.device_service_power_report(uuid,uuid,boolean)','execute')
  and has_function_privilege('service_role','atum.device_service_work_plan_machines_read(uuid,uuid,text[])','execute')
  and not has_function_privilege('authenticated','atum.device_service_work_plan_machines_read(uuid,uuid,text[])','execute'),
  'only the Shell service role can invoke the new RPCs');

-- Acceptance: ranking. Mac mini (keep-awake unknown) before MacBook with keep-awake on, before MacBook with it off.
select set_config('w.air','e4b1d4e3-8f72-4a1b-8d4c-3e5f7a9b1c2d',true);
insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,
  matrix_user_id,matrix_device_id,matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state)
select current_setting('w.air')::uuid,current_setting('w.owner')::uuid,'MacBook Air','26.6.2',k,atum_private.key_id(k),k,atum_private.key_id(k),'@x:work.test','MCHOICEAIR',
  repeat('a',43),1,array['terminal'],array['fixture'],'active' from (select repeat('d',89)::bytea || int2send(78::smallint) as k) keys;
-- dev = MacBook Pro keep-awake on (tier 1); air = MacBook Air keep-awake off (tier 2); dev2 = Mac mini unknown (tier 0).
select atum.device_service_power_report(current_setting('w.owner')::uuid,current_setting('w.air')::uuid,false);
select is(pg_temp.mc_order_ids(),jsonb_build_array(current_setting('w.dev2'),current_setting('w.dev'),current_setting('w.air')),
  'mini (unknown) before MacBook (on) before MacBook (off)');
select atum.device_service_power_report(current_setting('w.owner')::uuid,current_setting('w.dev2')::uuid,false);
select is(pg_temp.mc_order_ids(),jsonb_build_array(current_setting('w.dev'),current_setting('w.dev2'),current_setting('w.air')),
  'a mini with keep-awake off drops to tier 1; tier 1 ties go to the more recently reported (bucketed), then registration order');
select atum.device_service_power_report(current_setting('w.owner')::uuid,current_setting('w.dev2')::uuid,true);
-- Ties follow registration order, oldest first (same tier, same hour bucket).
update atum_private.device_services set created_at=timestamptz '2026-01-01 00:00:00+00' where device_service_id=current_setting('w.dev')::uuid;
update atum_private.device_services set created_at=timestamptz '2026-02-01 00:00:00+00' where device_service_id=current_setting('w.dev2')::uuid;
update atum_private.device_services set display_name='Mac studio' where device_service_id=current_setting('w.dev')::uuid;
update atum_private.device_service_power set reported_at=timestamptz '2026-12-01 10:10:00+00' where device_service_id in (current_setting('w.dev')::uuid,current_setting('w.dev2')::uuid);
update atum_private.work_subscription_facts set recorded_at=timestamptz '2026-12-01 10:50:00+00' where device_service_id in (current_setting('w.dev')::uuid,current_setting('w.dev2')::uuid);
select is((select jsonb_agg(device_service_id order by ord) from atum_private.work_mac_order(current_setting('w.owner')::uuid) where device_service_id in (current_setting('w.dev')::uuid,current_setting('w.dev2')::uuid)),
  jsonb_build_array(current_setting('w.dev'),current_setting('w.dev2')),'ties in tier and hour follow registration order');
update atum_private.device_services set display_name='MacBook Pro' where device_service_id=current_setting('w.dev')::uuid;

-- The agent's server list and the clients' machines read share one order.
insert into atum_private.cloud_controllers(id,capacity) values ('45920000-0000-4000-8000-000000000010',10);
insert into atum.matrix_executors(id,owner,agent,device,operation_id,state)
  values ('45920000-0000-4000-8000-000000000011',current_setting('w.owner')::uuid,current_setting('w.a1')::uuid,'MCHOICEX',gen_random_uuid(),'active');
insert into atum_private.cloud_enrollments(owner,agent,kind,executor,controller,request_id,request_hash,disclosure_version,state,trust)
  values (current_setting('w.owner')::uuid,current_setting('w.a1')::uuid,'cloud','45920000-0000-4000-8000-000000000011','45920000-0000-4000-8000-000000000010',gen_random_uuid(),repeat('d',64),1,'active','trusted');
insert into atum_private.agent_runtime(agent,owner,runtime,generation,computer,incarnation,image,home_root,credential_binding)
  values (current_setting('w.a1')::uuid,current_setting('w.owner')::uuid,'hermes',1,'45920000-0000-4000-8000-000000000001','45920000-0000-4000-8000-000000000002','hermes:test','/agents/w','opaque');
select atum.agent_runtime_host_register('45920000-0000-4000-8000-000000000001','45920000-0000-4000-8000-000000000002',repeat('a',64));
select set_config('w.cred',atum.agent_runtime_start('45920000-0000-4000-8000-000000000001','45920000-0000-4000-8000-000000000002',repeat('a',64),current_setting('w.a1')::uuid,'owner',1)->>'credential',true);
select count(atum.device_service_work_t3_mcp_set(current_setting('w.owner')::uuid,d,'https://mac.test/mcp',
  'v1.'||repeat('a',16)||'.'||repeat('b',22)||'.cc',7,floor(extract(epoch from clock_timestamp())*1000)::bigint+600000))
from unnest(array[current_setting('w.dev')::uuid,current_setting('w.dev2')::uuid,current_setting('w.air')::uuid]) d;
select is((select jsonb_agg(s->>'deviceServiceId') from jsonb_array_elements(atum.agent_runtime_t3_mcp_servers(current_setting('w.cred'))->'servers') s),
  (select jsonb_agg(device_service_id order by ord) from atum_private.work_mac_order(current_setting('w.owner')::uuid)
    where device_service_id in (current_setting('w.dev')::uuid,current_setting('w.dev2')::uuid,current_setting('w.air')::uuid)),
  'the agent server order is the ranking');
select pg_temp.mc_report(current_setting('w.dev')); select pg_temp.mc_report(current_setting('w.dev2'));
select is((select jsonb_agg(m) from jsonb_array_elements(pg_temp.mc_machines()) m where m in (to_jsonb(current_setting('w.dev')),to_jsonb(current_setting('w.dev2')))),
  (select jsonb_agg(s->'deviceServiceId') from jsonb_array_elements(atum.agent_runtime_t3_mcp_servers(current_setting('w.cred'))->'servers') s
    where s->>'deviceServiceId' in (current_setting('w.dev'),current_setting('w.dev2'))),
  'the machines read has the same order as the agent server list');
select is(pg_temp.mc_machines('claude'),'[]'::jsonb,'a plan nothing is signed in to lists no Macs');

select * from finish();
rollback;
