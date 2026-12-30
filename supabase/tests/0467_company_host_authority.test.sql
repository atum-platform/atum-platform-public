begin;
create extension if not exists pgtap with schema extensions;
select no_plan();
select has_function('atum','company_host_binding',array['text'],'company runtime binding exists');
select has_function('atum','company_host_execute',array['text','jsonb','jsonb'],'closed company dispatch exists');
\ir fixtures/0467_company_host.seed.sql
create function pg_temp.d0_request(op text,payload jsonb default '{}'::jsonb,binding jsonb default null) returns jsonb language sql as $$
 select jsonb_build_object('profile','atum.company-host/1','binding',coalesce(binding,current_setting('d0.binding')::jsonb),
   'processCredentialId',repeat('a',64),'operationId','d0-operation','effectId','d0-effect',
   'source',case when op like 'reminders.%' then jsonb_build_object('kind','schedule','job','000000000003','purpose','company-reminders','scheduledAt',1794528000000::bigint)
     when op like 'welcome.%' then jsonb_build_object('kind','schedule','job','000000000004','purpose','company-welcome','scheduledAt',1794528000000::bigint)
     else jsonb_build_object('kind','owner_turn','room','!owner:company-host.invalid','event','$owner') end,
   'call',jsonb_build_object('operation',op,'payload',payload))
$$;
create temp table d0_operations(op text primary key);
insert into d0_operations select unnest(array['company.read','channels.list','members.list','channel.members','board.list','board.revision',
 'board.card','board.search','board.activity','board.evidence','project.work','project.snapshot','project.checkpoint','project.receipt','project.summary',
 'files.status','files.download','files.preview','reminders.work','reminders.commit','welcome.work','welcome.commit']);
select ok(not has_function_privilege('anon','atum.company_host_execute(text,jsonb,jsonb)','execute')
 and not has_function_privilege('authenticated','atum.company_host_binding(text)','execute')
 and has_function_privilege('service_role','atum.company_host_execute(text,jsonb,jsonb)','execute'), 'host domain RPCs service-only');
select is(atum.company_host_binding('d0-company-runtime')->>'companyId',current_setting('d0.company'),'company binding derives scope from native enrollment');
select is(atum.company_host_binding('d0-pair-runtime')#>>'{audience,id}',current_setting('d0.member'),'pair binding derives exact member');
select is(atum.company_host_binding('d0-pair-runtime')->>'budgetScope',current_setting('d0.pair_binding')::jsonb->>'membershipIncarnation','pair budget is exclusive incarnation, not full company allowance');
-- 0495 (S2 for everyone) deliberately admits organization runtimes through company_runtime_eligible.
select lives_ok(format('select atum.agent_runtime_credential_check(%L)','d0-company-runtime'),'G12 admits the organization runtime only through company_runtime_eligible (0495)');

-- Every operation crosses the SAME independently checked company/member/fence
-- boundary before any native business parser or effect can run.
select throws_ok(format('select atum.company_host_execute(%L,%L,null)','d0-company-runtime',
 pg_temp.d0_request(op,'{}',jsonb_set(current_setting('d0.binding')::jsonb,'{companyId}',to_jsonb(gen_random_uuid())))),
 'P0001','matrix_denied',op||': wrong company') from d0_operations;
select throws_ok(format('select atum.company_host_execute(%L,%L,null)','d0-company-runtime',
 pg_temp.d0_request(op,'{}',jsonb_set(current_setting('d0.binding')::jsonb,'{payer}',to_jsonb(current_setting('d0.member'))))),
 'P0001','matrix_denied',op||': payer mismatch') from d0_operations;
select throws_ok(format('select atum.company_host_execute(%L,%L,null)','d0-pair-runtime',pg_temp.d0_request(op)),
 'P0001','matrix_denied',op||': private pair cannot borrow company scope') from d0_operations;
select throws_ok(format('select atum.company_host_execute(%L,%L,null)','d0-company-runtime',
 pg_temp.d0_request(op)||jsonb_build_object('source',jsonb_build_object('kind','schedule','job','bb3e9f102a61','purpose',null,'scheduledAt',1794528000000::bigint))),
 'P0001','matrix_denied',op||': unknown/null seeded policy fails closed') from d0_operations;
savepoint stale_generation;
update atum_private.agent_runtime set generation=generation+1 where agent=current_setting('d0.agent')::uuid;
select throws_ok(format('select atum.company_host_execute(%L,%L,null)','d0-company-runtime',pg_temp.d0_request(op)),
 'P0001','matrix_denied',op||': stale generation') from d0_operations;
rollback to stale_generation;
savepoint revoked_binding;
delete from atum_private.agent_runtime_credentials where agent=current_setting('d0.agent')::uuid;
select throws_ok(format('select atum.company_host_execute(%L,%L,null)','d0-company-runtime',pg_temp.d0_request(op)),
 'P0001','matrix_denied',op||': revoked binding') from d0_operations;
rollback to revoked_binding;
savepoint removed_member;
update atum_private.company_memberships set state='removed' where company=current_setting('d0.company')::uuid and member=current_setting('d0.owner')::uuid;
select throws_ok(format('select atum.company_host_execute(%L,%L,null)','d0-company-runtime',pg_temp.d0_request(op)),
 'P0001','matrix_denied',op||': removed member') from d0_operations;
rollback to removed_member;
savepoint rejoined_member;
update atum_private.company_memberships set admission_epoch=admission_epoch+1 where company=current_setting('d0.company')::uuid and member=current_setting('d0.member')::uuid;
select throws_ok(format('select atum.company_host_binding(%L)','d0-pair-runtime'),'P0001','matrix_denied','rejoined member does not revive an old pair incarnation');
rollback to rejoined_member;
savepoint host_rotation;
update atum_private.agent_runtime_hosts set incarnation=gen_random_uuid() where computer=(current_setting('d0.binding')::jsonb->>'computer')::uuid;
select throws_ok(format('select atum.company_host_binding(%L)','d0-company-runtime'),'P0001','matrix_denied','physical host incarnation rotation closes authority');
rollback to host_rotation;
savepoint stopped_runtime;
update atum_private.agent_runtime set desired='stopped' where agent=current_setting('d0.agent')::uuid;
select throws_ok(format('select atum.company_host_binding(%L)','d0-company-runtime'),'P0001','matrix_denied','Stop is not an empty work response');
rollback to stopped_runtime;

select is(atum.company_host_execute('d0-company-runtime',pg_temp.d0_request('company.read'),null)->>'id',current_setting('d0.company'),'real native company read');
select lives_ok(format('select atum.company_host_execute(%L,%L,null)','d0-company-runtime',pg_temp.d0_request('channels.list','{"cursor":null,"limit":100}')),'real native channel page');
select lives_ok(format('select atum.company_host_execute(%L,%L,null)','d0-company-runtime',pg_temp.d0_request('members.list','{"cursor":null,"limit":100}')),'real native people page');
select lives_ok(format('select atum.company_host_execute(%L,%L,null)','d0-company-runtime',pg_temp.d0_request('channel.members',
 jsonb_build_object('cursor',null,'limit',100,'channelId',current_setting('d0.channel')))),'real current channel members');
select lives_ok(format('select atum.company_host_execute(%L,%L,null)','d0-company-runtime',pg_temp.d0_request('board.list',
 '{"schemaVersion":1,"cursor":null,"projectId":null,"ownerMemberRef":null,"due":"all","includeArchived":false,"priority":null,"limit":100}')),'real permission-filtered board list');
select lives_ok(format('select atum.company_host_execute(%L,%L,null)','d0-company-runtime',pg_temp.d0_request('board.search',
 '{"schemaVersion":1,"query":"welcome","cursor":null,"limit":25,"fields":["title","description","checklist_text"],"projectId":null,"ownerMemberRef":null,"due":"all","priority":null,"includeArchived":false}')),'real permission-filtered board search');
select lives_ok(format('select atum.company_host_execute(%L,%L,null)','d0-company-runtime',pg_temp.d0_request('board.revision')),'real board revision');
select lives_ok(format('select atum.company_host_execute(%L,%L,null)','d0-company-runtime',pg_temp.d0_request('project.work','{"cursor":null}')),'real project work without legacy lease');
select lives_ok(format('select atum.company_host_execute(%L,%L,null)','d0-company-runtime',pg_temp.d0_request('reminders.work','{"cursor":null}')),'real reminder work without legacy controller');
select lives_ok(format('select atum.company_host_execute(%L,%L,null)','d0-company-runtime',pg_temp.d0_request('welcome.work','{"cursor":null}')),'real welcome work without legacy controller');
select lives_ok(format('select atum.company_host_execute(%L,%L,null)','d0-pair-runtime',pg_temp.d0_request('board.revision','{}',current_setting('d0.pair_binding')::jsonb)),'own pair current role read allowed');
select ok(atum_private.company_board_ai_binding(current_setting('d0.company')::uuid) is null,'native scope cannot use old board/controller publisher');
select ok(not atum_private.company_onboarding_welcome_ready(current_setting('d0.company')::uuid),'native scope cannot use old welcome controller');
savepoint pair_independence;
update atum_private.company_ai_identity_jobs set controller=current_setting('d0.controller')::uuid where company=current_setting('d0.company')::uuid;
update atum_private.agent_runtime set runtime='controller' where agent=current_setting('d0.agent')::uuid;
select ok(atum_private.company_board_ai_binding(current_setting('d0.company')::uuid) is not null,'a native private pair alone does not fence the unmoved shared company publisher');
rollback to pair_independence;
select ok(not exists(select 1 from atum_private.company_ai_runs where company=current_setting('d0.company')::uuid), 'host reads never queue legacy runs or funding');
select throws_ok(format('select atum.company_host_execute(%L,%L,null)','d0-company-runtime',pg_temp.d0_request('executor.lease')),'P0001','matrix_invalid','no arbitrary legacy executor operation');
select * from finish();
rollback;
