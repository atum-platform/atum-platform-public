begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir fixtures/0542_company_agent.seed.sql

create temp table execution_fixture as select current_setting('d0.company')::uuid as company,
  current_setting('d0.owner')::uuid as owner, current_setting('d0.member')::uuid as member,
  current_setting('s1.agent')::uuid as agent, gen_random_uuid() as card;
create function pg_temp.assign(p_dispatch integer, p_category text default 'source-review', p_agent uuid default null,
  p_actor uuid default null, p_company uuid default null,p_revision bigint default 1) returns jsonb language sql as $$
  select atum.company_board_execution_human(coalesce(p_actor,owner),coalesce(p_company,company),card,
    jsonb_build_object('operation','assign','cardRevision',p_revision,'agentId',coalesce(p_agent,agent),'category',p_category,
      'dispatchId','05790000-0000-4000-8000-'||lpad(p_dispatch::text,12,'0'))) from execution_fixture
$$;
create function pg_temp.host(p_op text,p_dispatch integer,p_extra jsonb default '{}', p_token text default 'specialist-runtime') returns jsonb language sql as $$
  select atum.company_board_execution_host(p_token,jsonb_build_object(
     'operation',p_op,'dispatchId','05790000-0000-4000-8000-'||lpad(p_dispatch::text,12,'0'),
     'nativeTaskId','t_abcdef0'||p_dispatch)||p_extra)
$$;
create function pg_temp.cos(p_dispatch integer,p_category text,p_token text default 'd0-company-runtime',p_revision bigint default 1) returns jsonb
language sql as $$
  select atum.company_board_execution_host(p_token,jsonb_build_object('operation','assign','cardId',card,
     'dispatchId','05790000-0000-4000-8000-'||lpad(p_dispatch::text,12,'0'),'agentId',agent,
     'cardRevision',p_revision,'category',p_category)) from execution_fixture
$$;
create function pg_temp.assignments() returns jsonb language sql as $$
  select atum.company_board_execution_human(owner,company,card,'{"operation":"list"}')->'assignments' from execution_fixture
$$;
create function pg_temp.revoke(p_dispatch integer) returns text language sql as $$
  select atum.company_board_execution_human(owner,company,card,
    jsonb_build_object('operation','revoke','dispatchId','05790000-0000-4000-8000-'||lpad(p_dispatch::text,12,'0')))->>'state'
  from execution_fixture
$$;

insert into atum_private.company_board_cards(company,board,id,display_key,revision,title,description,status,
  publication_kind,field_provenance,origin,created_actor,updated_actor)
select f.company,b.id,f.card,'tsk_be000001',1,'Review evidence','Scoped test text','to_do','company','{}','human',f.member,f.member
from execution_fixture f join atum_private.company_boards b on b.company=f.company;
insert into atum_private.company_board_card_members(company,card,member,relation,primary_owner)
select company,card,member,'owner',true from execution_fixture;

select is(atum.company_board_execution_capability(owner,company)->>'assignToAgent','false','company execution starts disabled')
  from execution_fixture;
insert into atum_private.company_board_execution_policy(company,enabled) select company,true from execution_fixture;
insert into atum_private.company_board_execution_categories(company,category,label,cos_enabled,spends_money,external_send)
select company,q.* from execution_fixture cross join (values ('source-review','Source review',true,false,false),
  ('human-only','Human assignment only',false,false,false),('buy','Buy',true,true,false),
  ('external','Send externally',true,false,true)) q(category,label,cos_enabled,spends_money,external_send);
select is(atum.company_board_execution_capability(owner,company)->>'assignToAgent','true','configured company with eligible hire advertises')
  from execution_fixture;
select throws_ok($$select pg_temp.assign(1,p_company=>gen_random_uuid())$$,'P0001','matrix_denied','unjoined company denied');
select set_config('d0.other_company',atum.company_workspace_command_v11(current_setting('d0.member')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Other company'))#>>'{company,id}',false);
select throws_ok($$select pg_temp.assign(1,p_actor=>current_setting('d0.member')::uuid,
  p_company=>current_setting('d0.other_company')::uuid)$$,'P0001','matrix_not_found','card ID cannot cross two real companies');
select throws_ok($$select pg_temp.assign(1,'undeclared')$$,'P0001','matrix_denied','undeclared category refused');
select throws_ok($$select pg_temp.assign(1,p_agent=>current_setting('d0.pair')::uuid)$$,'P0001','matrix_denied','private pair ineligible');
select throws_ok($$select pg_temp.assign(1,p_agent=>current_setting('d0.agent')::uuid)$$,'P0001','matrix_denied','shared CoS is not a specialist executor');
update atum_private.company_agent_hires set paid_through_at=clock_timestamp()-interval '1 minute';
select throws_ok($$select pg_temp.assign(1)$$,'P0001','matrix_denied','expired hire entitlement denied');
update atum_private.company_agent_hires set paid_through_at=clock_timestamp()+interval '1 day';
select throws_ok($$select pg_temp.cos(1,'source-review','d0-pair-runtime')$$,'P0001','matrix_denied','private pair cannot dispatch for company');
select throws_ok($$select pg_temp.cos(1,'human-only')$$,'P0001','matrix_denied','CoS needs approved category');
select throws_ok($$select pg_temp.cos(1,'buy')$$,'P0001','matrix_denied','CoS cannot dispatch spend');
select throws_ok($$select pg_temp.cos(1,'external')$$,'P0001','matrix_denied','CoS cannot dispatch external sends');
select is(jsonb_array_length(atum.company_board_execution_host('d0-company-runtime','{"operation":"capability"}')->'categories'),
  1,'CoS discovers only categories with autonomy granted');
select is(atum.company_board_execution_host('d0-company-runtime','{"operation":"capability"}')#>>'{cards,0,cardId}',
  card::text,'CoS discovers an eligible company-wide card and its revision') from execution_fixture;
select is(pg_temp.cos(1,'source-review')#>>'{createdBy,agentId}',current_setting('d0.agent'),'CoS attribution survives API projection');
select throws_ok($$select pg_temp.assign(2)$$,'PT409','matrix_conflict','second active dispatch rejected');
select is(pg_temp.cos(1,'source-review')->>'state','queued','exact CoS replay returns current dispatch');
select throws_ok($$select pg_temp.cos(1,'human-only')$$,'PT409','matrix_request_conflict','changed intent cannot reuse dispatch ID');
select is(pg_temp.revoke(1),'revoked','human can revoke a CoS dispatch');
select is(pg_temp.host('claim',1)#>>'{dispatch,state}','revoked','revocation prevents a start');

select is(pg_temp.assign(2,p_actor=>current_setting('d0.member')::uuid)->>'state','queued','card owner can dispatch');
update atum_private.company_memberships set state='removed'
  where member=current_setting('d0.member')::uuid and company=current_setting('d0.company')::uuid;
select is(pg_temp.host('enqueue',2)#>>'{dispatch,error}','membership_withdrawn','membership revalidated before enqueue');
select throws_ok($$select pg_temp.assign(2,p_actor=>current_setting('d0.member')::uuid)$$,'P0001','matrix_denied','removed member cannot replay');
update atum_private.company_memberships set state='active'
  where member=current_setting('d0.member')::uuid and company=current_setting('d0.company')::uuid;

select is(pg_temp.assign(3)->>'state','queued','retry creates fresh dispatch');
select is(pg_temp.host('enqueue',3)#>>'{dispatch,nativeTaskId}','t_abcdef03','native queue ID attached');
select is(pg_temp.host('enqueue',3)#>>'{dispatch,state}','enqueued','exact enqueue replay');
select throws_ok($$select pg_temp.host('enqueue',3,'{"nativeTaskId":"t_abcdef02"}')$$,
  'P0001','matrix_conflict','native task substitution denied');
select is(pg_temp.host('claim',3)#>>'{dispatch,error}','funding_unavailable','claim does not infer with an unfunded wallet');

insert into atum_private.hermes_usage_keys(key_hash,payer,agent,audience_type,audience_scope_id,state)
select repeat('b',64),company,agent,'company',company,'{"settled":0,"raw_highwater":"0"}' from execution_fixture;
insert into atum_private.hermes_cap_outbox(key_hash,payer,audience_type,audience_scope_id)
select repeat('b',64),company,'company',company from execution_fixture;
select ledger._topup(company,10000000000,'0579-funded','funded',atum_private.company_ledger_accounts(company)) from execution_fixture;
update atum_private.company_funding_policy set task_limit=3000000000 where company=current_setting('d0.company')::uuid;
select is(pg_temp.assign(4)->>'state','queued','funded retry');
select is(pg_temp.host('enqueue',4)#>>'{dispatch,state}','enqueued','funded task enqueued');
select is(pg_temp.host('claim',4)#>>'{card,description}','Scoped test text','first claim receives only scoped content');
select is(pg_temp.host('claim',4)->>'start','false','second claim cannot start the same dispatch');
select ok(pg_temp.host('claim',4)->'card'='null'::jsonb,'claim replay never returns card content');
select ok(atum.company_usage_ceiling(company,agent)>0,'active grant admits native model use') from execution_fixture;
select ok((select revision>delivered from atum_private.hermes_cap_outbox where key_hash=repeat('b',64)),
  'claim schedules cap synchronization');
select is(pg_temp.host('check',4)->>'fundingReady','false','funded claim waits while provider cap is cold');
update atum_private.hermes_usage_keys set state=state||'{"applied_limit":74074,"write_state":"unknown","provider_disabled":false}';
select is(pg_temp.host('check',4)->>'fundingReady','false','unknown provider write does not authorize inference');
update atum_private.hermes_usage_keys set state=state||'{"write_state":"idle","provider_disabled":true}';
select is(pg_temp.host('check',4)->>'fundingReady','false','disabled provider key does not authorize inference');
update atum_private.hermes_usage_keys set state=state||'{"provider_disabled":false}';
select is(pg_temp.host('check',4)->>'fundingReady','true','provider-confirmed cap authorizes inference');

select is(pg_temp.host('receipt',4,'{"outcome":"succeeded","summary":"Draft ready"}')#>>'{dispatch,state}',
  'succeeded','receipt commits once');
select is(pg_temp.host('receipt',4,'{"outcome":"succeeded","summary":"Draft ready"}')#>>'{dispatch,state}',
  'succeeded','lost receipt acknowledgement is safe to replay');
select throws_ok($$select pg_temp.host('receipt',4,'{"outcome":"succeeded","summary":"Replaced"}')$$,
  'PT409','matrix_request_conflict','different summary cannot overwrite a receipt');
select is(pg_temp.assignments()#>>'{0,receipt,summary}','Draft ready','human authorized card reader sees evidence');
select is(c.status,'to_do','receipt does not complete shared card')
  from execution_fixture f join atum_private.company_board_cards c on f.company=c.company and f.card=c.id;
select ok(cm.primary_owner,'card human owner preserved')
  from execution_fixture f join atum_private.company_board_card_members cm on f.company=cm.company and f.card=cm.card and f.member=cm.member;

select is(pg_temp.assign(5)->>'state','queued','new execution for cancellation test');
select is(pg_temp.host('enqueue',5)#>>'{dispatch,state}','enqueued','next dispatch enqueued');
select is(pg_temp.host('claim',5)->>'start','true','next dispatch started');
select is(pg_temp.revoke(5),'revoked','revoke after start');
select is(pg_temp.host('receipt',5,'{"outcome":"succeeded","summary":"Stale result"}')#>>'{dispatch,state}',
  'revoked','late worker cannot publish after revoke');

select is(pg_temp.assign(6)->>'state','queued','queued on current generation');
update atum_private.agent_runtime set desired='stopped' where agent=current_setting('s1.agent')::uuid;
select is(pg_temp.assignments()#>>'{0,error}','placement_withdrawn','read surfaces withdrawn placement');
update atum_private.agent_runtime set desired='running' where agent=current_setting('s1.agent')::uuid;
select is(pg_temp.assign(7)->>'state','queued','queued to synthetic unreachable worker');
update atum_private.company_board_executions set deadline=clock_timestamp()-interval '1 second' where state='queued';
select is(pg_temp.assignments()#>>'{0,error}','executor_unreachable','read surfaces unreachable executor after deadline');
select ok(not ((atum.company_board_execution_host('d0-company-runtime','{"operation":"capability"}')->'cards')
  @> jsonb_build_array(jsonb_build_object('cardId',card))), 'failed current revision is withheld from CoS discovery')
  from execution_fixture;
select throws_ok($$select pg_temp.cos(9,'source-review')$$,'PT409','matrix_conflict','CoS cannot bypass the human retry fence');

-- A second enrolled specialist in the same company has the same category and
-- channel eligibility, but no authority over the original specialist's jobs.
do $$ declare
  a uuid:=gen_random_uuid(); x uuid:=gen_random_uuid(); h uuid:=gen_random_uuid();
  co uuid:=current_setting('d0.company')::uuid; rt atum_private.agent_runtime;
begin
  select * into strict rt from atum_private.agent_runtime where agent=current_setting('s1.agent')::uuid;
  insert into atum.principals(id,kind) values(a,'agent');
  insert into atum.matrix_agents(owner,principal,issuer,mas_user,matrix_user)
    values(co,a,current_setting('d0.issuer'),'SPECIALIST2','@specialist2:company-host.invalid');
  insert into atum.matrix_executors(id,owner,device,operation_id,state,agent,kind)
    values(x,co,gen_random_uuid(),gen_random_uuid(),'active',a,'company_agent');
  insert into atum_private.cloud_enrollments(owner,agent,kind,executor,controller,request_id,request_hash,disclosure_version,state,trust)
    values(co,a,'company_agent',x,current_setting('d0.controller')::uuid,gen_random_uuid(),repeat('f',64),1,'active','trusted');
  insert into atum_private.agent_runtime(agent,owner,runtime,generation,state,desired,computer,incarnation,image)
    values(a,co,'hermes',1,'active','running',rt.computer,rt.incarnation,rt.image);
  insert into atum_private.company_agent_hires(id,request,username,company,agent,executor,offer_id,offer_version,definition_revision,
    purchase,entitlement,state,paid_through_at,authority_generation,revision,definition,skills,model)
    select h,gen_random_uuid(),'agent-specialist-two',co,a,x,'company/researcher-two',offer_version,definition_revision,
      gen_random_uuid(),gen_random_uuid(),state,paid_through_at,authority_generation,revision,definition,skills,model
    from atum_private.company_agent_hires where agent=rt.agent;
  insert into atum_private.company_agent_admissions values(h,co,current_setting('d0.channel')::uuid,1,true);
  insert into atum_private.agent_runtime_credentials values(encode(sha256(convert_to('other-specialist-runtime','UTF8')),'hex'),
    a,1,rt.computer,rt.incarnation,'owner',clock_timestamp()+interval '10 minutes');
end $$;

create function pg_temp.start_board_execution(p_dispatch integer,p_revision bigint default 1) returns text language plpgsql as $$
begin
  perform pg_temp.assign(p_dispatch,p_revision=>p_revision);
  perform pg_temp.host('enqueue',p_dispatch);
  return pg_temp.host('claim',p_dispatch)->>'start';
end $$;

select is(pg_temp.start_board_execution(10),'true','claim before policy withdrawal');
update atum_private.company_board_execution_policy set enabled=false;
select is(pg_temp.host('receipt',10,'{"outcome":"succeeded","summary":"Old policy"}')#>>'{dispatch,error}',
  'policy_withdrawn','policy withdrawal fences a running receipt');
update atum_private.company_board_execution_policy set enabled=true;
select is(pg_temp.start_board_execution(11),'true','claim before category withdrawal');
update atum_private.company_board_execution_categories set external_send=true where category='source-review';
select is(pg_temp.host('check',11)#>>'{dispatch,error}','policy_withdrawn','category withdrawal fences inference');
update atum_private.company_board_execution_categories set external_send=false where category='source-review';

-- A card edit restores discoverability for a new CoS intent while preserving historical dispatch identity.
update atum_private.company_board_cards set revision=2 where id=(select card from execution_fixture);
select is(pg_temp.cos(12,'source-review',p_revision=>2)->>'state','queued','edited card can be assigned again by CoS');
select is(pg_temp.host('enqueue',12)#>>'{dispatch,state}','enqueued','CoS work enqueued');
select is(pg_temp.host('claim',12)->>'start','true','CoS work started');
update atum_private.company_ai_agents set enabled=false where agent=current_setting('d0.agent')::uuid;
select is(pg_temp.host('check',12)#>>'{dispatch,error}','cos_authority_withdrawn','disabling CoS fences inference');
update atum_private.company_ai_agents set enabled=true where agent=current_setting('d0.agent')::uuid;
select is(pg_temp.cos(12,'source-review',p_revision=>2)->>'state','failed',
  'retrying the stable CoS intent returns the original failed record');
select ok(not ((atum.company_board_execution_host('d0-company-runtime','{"operation":"capability"}')->'cards')
  @> jsonb_build_array(jsonb_build_object('cardId',card))), 'failed CoS dispatch disappears from discovery at the same revision')
  from execution_fixture;
update atum_private.company_board_cards set revision=3 where id=(select card from execution_fixture);
select is(pg_temp.cos(13,'source-review',p_revision=>3)->>'state','queued','new CoS intent at revision three');
select is(pg_temp.host('enqueue',13)#>>'{dispatch,state}','enqueued','CoS work re-enqueued');
select is(pg_temp.host('claim',13)->>'start','true','CoS work restarted on new revision');
update atum_private.company_ai_agents set revision=revision+1 where agent=current_setting('d0.agent')::uuid;
select is(pg_temp.host('receipt',13,'{"outcome":"succeeded","summary":"Stale authority"}')#>>'{dispatch,error}',
  'cos_authority_withdrawn','CoS revision fences publication');

select is(pg_temp.start_board_execution(14,3),'true','claim before card edit');
update atum_private.company_board_cards set revision=4 where id=(select card from execution_fixture);
select is(pg_temp.host('receipt',14,'{"outcome":"succeeded","summary":"Stale card"}')#>>'{dispatch,error}',
  'card_changed','card revision change fences publication');

select is(pg_temp.assign(15,p_revision=>4)->>'state','queued','queue first card');
insert into atum_private.company_board_cards(company,board,id,display_key,revision,title,status,
  publication_kind,field_provenance,origin,created_actor,updated_actor)
select f.company,b.id,gen_random_uuid(),'tsk_be000002',1,'Second queued card','to_do','company','{}','human',f.member,f.member
from execution_fixture f join atum_private.company_boards b on b.company=f.company;
select is(atum.company_board_execution_human(f.owner,f.company,c.id,jsonb_build_object(
  'operation','assign','cardRevision',1,'agentId',f.agent,'category','source-review',
  'dispatchId','05790000-0000-4000-8000-000000000016'))->>'state','queued','queue second card for same specialist')
from execution_fixture f join atum_private.company_board_cards c on c.company=f.company and c.display_key='tsk_be000002';
update atum_private.company_board_executions set created_at=created_at-interval '1 hour'
  where dispatch in ('05790000-0000-4000-8000-000000000015','05790000-0000-4000-8000-000000000016');
select ok(bool_and(deadline is null),'age alone starts no timer on either queued dispatch')
  from atum_private.company_board_executions where state='queued';
select is(pg_temp.host('poll',15)#>>'{dispatch,dispatchId}','05790000-0000-4000-8000-000000000015','poll chooses oldest queued card');
select ok((select deadline>clock_timestamp() from atum_private.company_board_executions
  where dispatch='05790000-0000-4000-8000-000000000015'),'front of queue receives a fresh eligibility window');
select is(pg_temp.host('enqueue',15)#>>'{dispatch,state}','enqueued','first card ready locally');
insert into atum_private.s2_company_turn_receipts(payer,agent,room,event,source,amount,usage_ceiling,policy_revision)
select f.company,f.agent,'!synthetic:company-host.invalid','$active','{}',0,1,p.revision
  from execution_fixture f join atum_private.company_funding_policy p on p.company=f.company;
select is(pg_temp.host('claim',15)#>>'{dispatch,state}','enqueued','active chat defers claim without failing it');
select ok((select deadline is null from atum_private.company_board_executions
  where dispatch='05790000-0000-4000-8000-000000000015'),'busy deferral resets eligibility timer');
select is(pg_temp.host('poll',15)#>>'{dispatch,state}','enqueued','busy poll keeps front card pending');
select ok((select deadline is null from atum_private.company_board_executions
  where dispatch='05790000-0000-4000-8000-000000000015'),'busy poll keeps eligibility timer paused');
select is(pg_temp.host('claim',15,'{}','specialist-runtime')->>'start','false','busy claim never grants card content');
update atum_private.s2_company_turn_receipts set completed_at=clock_timestamp() where event='$active';
select throws_ok($$select pg_temp.host('claim',15,'{}','other-specialist-runtime')$$,
  'P0001','matrix_not_found','another enrolled specialist cannot claim the dispatch');
select is(pg_temp.host('claim',15)->>'start','true','same claim can start after chat ends');
select throws_ok($$select pg_temp.host('receipt',15,'{"outcome":"succeeded","summary":"Unowned"}','other-specialist-runtime')$$,
  'P0001','matrix_not_found','another enrolled specialist cannot post a receipt');
select is(pg_temp.host('poll',16)#>>'{dispatch,dispatchId}','05790000-0000-4000-8000-000000000015','running work blocks later queue eligibility');
select ok((select deadline is null from atum_private.company_board_executions
  where dispatch='05790000-0000-4000-8000-000000000016'),'later dispatch retains its full eligibility window');
update atum_private.company_board_executions set deadline=clock_timestamp()-interval '1 second'
  where dispatch='05790000-0000-4000-8000-000000000015';
select is(pg_temp.host('check',15)#>>'{dispatch,error}','outcome_unknown','running dispatch ages into uncertain outcome');
select ok((select completed_at is not null from atum_private.s2_company_turn_receipts
  where room='board-execution' and event='05790000-0000-4000-8000-000000000015'),'expiry trigger closes funding receipt');
select is(pg_temp.host('poll',16)#>>'{dispatch,dispatchId}','05790000-0000-4000-8000-000000000016','next dispatch becomes eligible after prior run settles');
select is(pg_temp.host('enqueue',16)#>>'{dispatch,state}','enqueued','second aged dispatch enqueues');
select is(pg_temp.host('claim',16)->>'start','true','second aged dispatch gets an attempt');
select is(pg_temp.host('receipt',16,'{"outcome":"failed","summary":null}')#>>'{dispatch,error}',
  'worker_failed','worker failure closes the second run');



update atum_private.company_board_cards set publication_kind='channel',publication_channel=current_setting('s1.private_channel')::uuid,
  publication_admission_generation=1,publication_scope_digest=repeat('a',64),conversation_thread='$private'
  where id=(select card from execution_fixture);
select throws_ok($$select pg_temp.assign(8,p_revision=>4)$$,'P0001','matrix_denied','private channel content cannot cross to specialist');
select is(jsonb_array_length(pg_temp.assignments()),0,'previous audience assignments hidden after scope change');

update atum_private.company_board_cards set publication_channel=current_setting('d0.channel')::uuid
  where id=(select card from execution_fixture);
update atum_private.company_channel_admissions set state='removed',revoke_reason=null
  where channel=current_setting('d0.channel')::uuid and member=current_setting('d0.member')::uuid;
select throws_ok($$select pg_temp.assign(17,p_actor=>current_setting('d0.member')::uuid,p_revision=>4)$$,
  'P0001','matrix_not_found','public channel assignment still requires an admitted human');
insert into atum_private.company_channel_admissions(company,channel,member,membership_epoch,generation,state)
select company,current_setting('d0.channel')::uuid,member,
  (select admission_epoch from atum_private.company_memberships m where m.company=f.company and m.member=f.member),1,'active'
from execution_fixture f on conflict(company,channel,member) do update set
  state='active',revoke_reason=null,membership_epoch=excluded.membership_epoch;
select is(pg_temp.assign(17,p_actor=>current_setting('d0.member')::uuid,p_revision=>4)#>>'{audience,kind}','channel',
  'admitted card owner may assign into matching public channel');
select is(pg_temp.host('enqueue',17)#>>'{dispatch,state}','enqueued','admitted public card enqueues');
select is(pg_temp.host('claim',17)->>'start','true','admitted public card can start');
-- The shared host fixture enrolls the 0368 welcome publisher. Remove its
-- separate onboarding record before exercising the 0343 board cascade.
delete from atum_private.company_onboarding_welcomes where company=(select company from execution_fixture);
select lives_ok(format('delete from atum_private.company_boards where company=%L',current_setting('d0.company')),
  '0343 whole-board teardown cascades even with running execution');
select is((select count(*) from atum_private.company_board_executions),0::bigint,'teardown removes execution ledger rows');
select is(pg_temp.host('inspect',17)->'dispatch','null'::jsonb,'retained worker can archive a dispatch removed by teardown');
select ok((select completed_at is not null from atum_private.s2_company_turn_receipts
  where room='board-execution' and event='05790000-0000-4000-8000-000000000017'),'teardown releases active turn funding');
select is((select count(*) from pg_constraint where contype='f' and confdeltype='c' and conrelid in
  ('atum_private.company_board_execution_policy'::regclass,'atum_private.company_board_execution_categories'::regclass)),
  2::bigint,'workspace deletion cascades through execution policy and categories');
select * from finish();
rollback;
