begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir fixtures/0542_company_agent.seed.sql

create function pg_temp.id(k text) returns uuid language sql as $$ select current_setting(k)::uuid $$;
create function pg_temp.read_card(k text,p_actor text default 'd0.owner') returns jsonb language sql as $$
  select atum.company_board_wave_a_read(pg_temp.id(p_actor),pg_temp.id('d0.company'),
    jsonb_build_object('cardId',pg_temp.id(k)))->'card'
$$;
create function pg_temp.change(k text,op text,p jsonb,p_actor text default 'd0.owner') returns jsonb language sql as $$
  select atum.company_board_wave_a_card(pg_temp.id(p_actor),pg_temp.id('d0.company'),pg_temp.id(k),
    jsonb_build_object('operation',op,'expectedRevision',c.revision)||p)
  from atum_private.company_board_cards c where (c.company,c.id)=(pg_temp.id('d0.company'),pg_temp.id(k))
$$;
create function pg_temp.new_card(k text,p_channel uuid default null,p_status text default 'to_do') returns text
language plpgsql as $$
declare v_key text; v_card uuid:=gen_random_uuid();
begin
  insert into atum_private.company_board_cards(company,board,id,display_key,title,status,publication_kind,
    publication_channel,publication_admission_generation,publication_scope_digest,conversation_thread,
    field_provenance,origin,created_actor,updated_actor)
  select b.company,b.id,v_card,'tsk_'||substr(replace(v_card::text,'-',''),1,12),k,p_status,
    case when p_channel is null then 'company' else 'channel' end,p_channel,
    case when p_channel is not null then 1 end,case when p_channel is not null then repeat('a',64) end,
    case when p_channel is not null then '$wave-a' end,'{}',
    case when p_status='suggested' then 'cos' else 'human' end,pg_temp.id('d0.owner'),pg_temp.id('d0.owner')
  from atum_private.company_boards b where b.company=pg_temp.id('d0.company') returning short_key into v_key;
  perform set_config(k,v_card::text,true);
  return v_key;
end $$;

select ok(not has_function_privilege('authenticated','atum.company_board_wave_a_read(uuid,uuid,jsonb)','execute'),
  'authenticated direct RPC denied');
select ok(not has_table_privilege('service_role','atum_private.company_card_approvals','insert'),'no service table insertion');
select ok(has_function_privilege('atum_drive_ingress','atum.company_drive_mount_token_verify(text)','execute')
  and not has_function_privilege('service_role','atum.company_drive_mount_token_verify(text)','execute'),'verify is ingress-only');

select pg_temp.new_card('wave.first');
select pg_temp.new_card('wave.hidden',pg_temp.id('s1.private_channel'));
select is(split_part(pg_temp.read_card('wave.hidden')->>'shortKey','-',2)::bigint,
  split_part(pg_temp.read_card('wave.first')->>'shortKey','-',2)::bigint+1,'company keys allocate sequentially');
select pg_temp.new_card('wave.deleted');
select set_config('wave.deleted_key',pg_temp.read_card('wave.deleted')->>'shortKey',true);
delete from atum_private.company_board_cards where id=pg_temp.id('wave.deleted');
select pg_temp.new_card('wave.third');
select is(split_part(pg_temp.read_card('wave.third')->>'shortKey','-',2)::bigint,
  split_part(current_setting('wave.deleted_key'),'-',2)::bigint+1,'deleting a card cannot recycle its key');
select pg_temp.new_card('wave.fourth');
select pg_temp.new_card('wave.triage',null,'suggested');
select pg_temp.new_card('wave.duplicate',null,'suggested');
select is(atum.company_board_wave_a_read(pg_temp.id('d0.owner'),pg_temp.id('d0.company'),
  jsonb_build_object('shortKey',pg_temp.read_card('wave.first')->>'shortKey'))#>>'{card,cardId}',
  pg_temp.id('wave.first')::text,'lookup by short key preserves the original ID');
select throws_ok($$select pg_temp.read_card('wave.hidden','d0.member')$$,'P0001','matrix_not_found','private card lookup hides existence');

select is(pg_temp.change('wave.third','patch',jsonb_build_object('patch',jsonb_build_object('parentCard',pg_temp.id('wave.first'))))
  #>>'{card,parentCard}',pg_temp.id('wave.first')::text,'one-level parent visible');
select throws_ok($$select pg_temp.change('wave.fourth','patch',jsonb_build_object('patch',jsonb_build_object('parentCard',pg_temp.id('wave.third'))))$$,
  'PT409','matrix_conflict','nested subtasks rejected');
select lives_ok($$select pg_temp.change('wave.first','block',jsonb_build_object('targetCard',pg_temp.id('wave.third')))$$,
  'block relation writes to board graph');
select lives_ok($$select pg_temp.change('wave.third','block',jsonb_build_object('targetCard',pg_temp.id('wave.fourth')))$$,
  'future card can be blocked');
select throws_ok($$select pg_temp.change('wave.fourth','block',jsonb_build_object('targetCard',pg_temp.id('wave.first')))$$,
  'PT409','matrix_conflict','transitive blocking cycle rejected');
select throws_ok($$select pg_temp.change('wave.first','block',jsonb_build_object('targetCard',pg_temp.id('wave.first')))$$,
  'PT409','matrix_conflict','self block rejected');
-- Simulate a trusted data repair that narrows an existing relation's endpoint.
insert into atum_private.company_board_card_blocks values
  (pg_temp.id('d0.company'),pg_temp.id('wave.first'),pg_temp.id('wave.hidden'));
update atum_private.company_board_cards set parent_card=pg_temp.id('wave.hidden') where id=pg_temp.id('wave.fourth');
select is(jsonb_array_length(pg_temp.read_card('wave.first','d0.member')->'blocks'),1,'hidden blocker relationship omitted');
select is(jsonb_array_length(pg_temp.read_card('wave.first')->'blocks'),2,'admitted viewer sees both ends');
select is(pg_temp.read_card('wave.fourth','d0.member')->'parentCard','null'::jsonb,'hidden parent omitted');
select is(pg_temp.read_card('wave.fourth')->>'parentCard',pg_temp.id('wave.hidden')::text,'admitted viewer sees parent');
select lives_ok($$select pg_temp.change('wave.duplicate','patch',jsonb_build_object('patch',jsonb_build_object('duplicateOfCard',pg_temp.id('wave.hidden'))))$$,
  'triage duplicate can reference another visible card');
select is(pg_temp.read_card('wave.duplicate','d0.member')->'duplicateOfCard','null'::jsonb,'hidden duplicate omitted');
select is(pg_temp.change('wave.fourth','patch','{"patch":{"status":"cancelled","priority":"medium","labels":["ops"],"sortRank":"A1"}}')
    #>>'{card,stateGroup}','cancelled','new state has canonical group');
select is(atum.company_board_card_read_v11(pg_temp.id('d0.owner'),pg_temp.id('d0.company'),pg_temp.id('wave.fourth'))->>'status',
  'done','legacy reader gets a supported terminal state');
select is(atum.company_board_card_read_v11(pg_temp.id('d0.owner'),pg_temp.id('d0.company'),pg_temp.id('wave.fourth'))->>'priority',
  'normal','legacy priority is preserved on the old wire');
select throws_ok($$select pg_temp.change('wave.first','patch','{"patch":{"labels":["abcdefghijklmnopqrstuvwxyz1234567"]}}')$$,
  'P0001','matrix_invalid','labels bounded in SQL');
select lives_ok($$select pg_temp.change('wave.duplicate','patch',jsonb_build_object('patch',
  jsonb_build_object('snoozedUntil',clock_timestamp()+interval '1 day')))$$,'snooze triage card');
create function pg_temp.grouped(p_lens text,p_actor text default 'd0.owner',p_more jsonb default '{}') returns jsonb language sql as $$
  select atum.company_board_wave_a_read(pg_temp.id(p_actor),pg_temp.id('d0.company'),
    jsonb_build_object('lens',p_lens,'limit',1)||p_more)->'groups'
$$;
update atum_private.company_board_cards set snoozed_until=clock_timestamp()+interval '1 day'
  where company=pg_temp.id('d0.company') and status='suggested' and id<>pg_temp.id('wave.triage');
select is(pg_temp.grouped('triage')#>>'{0,count}','1','snooze removes cards from triage lens');
select is(pg_temp.grouped('triage')#>>'{0,cards,0,cardId}',pg_temp.id('wave.triage')::text,'triage returns unsnoozed intake');
select ok(pg_temp.grouped('board','d0.member')#>'{1,nextCursor}'<>'null'::jsonb,'backlog reports per-group cursor');
select isnt(pg_temp.grouped('board','d0.member')#>>'{1,cards,0,cardId}',
  pg_temp.grouped('board','d0.member',jsonb_build_object('cursors',jsonb_build_object('backlog',
    pg_temp.grouped('board','d0.member')#>>'{1,nextCursor}')))#>>'{1,cards,0,cardId}','next page advances that group');
select is(pg_temp.grouped('board','d0.member')#>>'{1,count}',
  ((pg_temp.grouped('board')#>>'{1,count}')::integer-1)::text,'group count omits private card');

update atum_private.company_workspaces set bot_fleet_cap=5 where principal=pg_temp.id('d0.company');
select set_config('wave.bot',atum.company_bot_create(pg_temp.id('d0.owner'),pg_temp.id('d0.company'),
  '{"botKind":"custom","audienceTier":"members","displayName":"Wave A bot","roleTitle":"Executor"}')->>'id',true);
do $$
declare a uuid; e uuid:=gen_random_uuid(); v_computer uuid:=gen_random_uuid(); v_incarnation uuid:=gen_random_uuid();
begin
  select agent into a from atum_private.company_bots where id=pg_temp.id('wave.bot');
  insert into atum.matrix_agents(owner,principal,issuer,mas_user,matrix_user)
    values(pg_temp.id('d0.company'),a,current_setting('d0.issuer'),'WAVEA','@wave-a:company-host.invalid');
  insert into atum.matrix_executors(id,owner,device,operation_id,state,agent,kind)
    values(e,pg_temp.id('d0.company'),gen_random_uuid(),gen_random_uuid(),'active',a,'company_bot');
  insert into atum_private.cloud_enrollments(owner,agent,kind,executor,controller,request_id,request_hash,disclosure_version,state,trust)
    values(pg_temp.id('d0.company'),a,'company_bot',e,pg_temp.id('d0.controller'),gen_random_uuid(),repeat('f',64),1,'active','trusted');
  perform atum.agent_runtime_host_register(v_computer,v_incarnation,repeat('6',64));
  insert into atum_private.agent_runtime(agent,owner,runtime,generation,state,desired,computer,incarnation,image)
    values(a,pg_temp.id('d0.company'),'hermes',1,'active','running',v_computer,v_incarnation,'sha256:wave-a');
  insert into atum_private.agent_runtime_credentials
    values(encode(sha256(convert_to('fleet-runtime','UTF8')),'hex'),a,1,v_computer,v_incarnation,'owner',clock_timestamp()+interval '1 hour');
  update atum_private.company_bots set executor=e,state='active' where id=pg_temp.id('wave.bot');
  perform set_config('wave.agent',a::text,true);
end $$;
insert into atum_private.company_board_execution_policy values(pg_temp.id('d0.company'),true);
insert into atum_private.company_board_execution_categories(company,category,label,auto_complete)
  values(pg_temp.id('d0.company'),'review','Requires review',false),(pg_temp.id('d0.company'),'auto','Trivial finish',true);
insert into atum_private.company_board_card_members(company,card,member,relation,primary_owner)
  values(pg_temp.id('d0.company'),pg_temp.id('wave.hidden'),pg_temp.id('d0.owner'),'owner',true),
        (pg_temp.id('d0.company'),pg_temp.id('wave.third'),pg_temp.id('d0.member'),'owner',true);
insert into atum_private.company_projects(company,id,display_name,created_by)
  values(pg_temp.id('d0.company'),gen_random_uuid(),'Wave A Project',pg_temp.id('d0.owner'));
update atum_private.company_board_cards set project=(select id from atum_private.company_projects where company=pg_temp.id('d0.company') limit 1)
where id=pg_temp.id('wave.hidden');

create function pg_temp.dispatch_id(n integer) returns uuid language sql as $$
  select ('06140000-0000-4000-8000-'||lpad(n::text,12,'0'))::uuid
$$;
create function pg_temp.assign(n integer,k text,p_category text default 'review',extra jsonb default '{}') returns jsonb language sql as $$
  select atum.company_board_wave_a_dispatch(pg_temp.id('d0.owner'),pg_temp.id('d0.company'),pg_temp.id(k),
    jsonb_build_object('operation','assign','dispatchId',pg_temp.dispatch_id(n),'agentId',pg_temp.id('wave.agent'),
      'cardRevision',c.revision,'category',p_category)||extra)
  from atum_private.company_board_cards c where c.id=pg_temp.id(k)
$$;
create function pg_temp.host(n integer,op text,extra jsonb default '{}') returns jsonb language sql as $$
  select atum.company_board_execution_host('fleet-runtime',jsonb_build_object('operation',op,
    'dispatchId',pg_temp.dispatch_id(n),'nativeTaskId','t_abcdef'||n,'fleetEnabled',true,'hostDigest',repeat('6',64))||extra)
$$;
select throws_ok($$select pg_temp.assign(1,'wave.hidden')$$,'P0001','matrix_denied','private execution needs fleet channel admission');
select atum.company_bot_channel_admit(pg_temp.id('d0.owner'),pg_temp.id('d0.company'),pg_temp.id('wave.bot'),pg_temp.id('s1.private_channel'),0);
update atum_private.company_channels set bot_audience_tier='leadership' where id=pg_temp.id('s1.private_channel');
select throws_ok($$select pg_temp.assign(1,'wave.hidden')$$,'P0001','matrix_denied','current tier mismatch fences fleet');
update atum_private.company_channels set bot_audience_tier='members' where id=pg_temp.id('s1.private_channel');
select atum.company_bot_channel_admit(pg_temp.id('d0.owner'),pg_temp.id('d0.company'),pg_temp.id('wave.bot'),pg_temp.id('s1.private_channel'),2);

insert into atum_private.hermes_usage_keys(key_hash,payer,agent,audience_type,audience_scope_id,state)
  values(repeat('6',64),pg_temp.id('d0.company'),pg_temp.id('wave.agent'),'company',pg_temp.id('d0.company'),'{"settled":0,"raw_highwater":"0"}');
insert into atum_private.hermes_cap_outbox(key_hash,payer,audience_type,audience_scope_id)
  values(repeat('6',64),pg_temp.id('d0.company'),'company',pg_temp.id('d0.company'));
select ledger._topup(pg_temp.id('d0.company'),10000000000,'0614-funded','funded',
  atum_private.company_ledger_accounts(pg_temp.id('d0.company')));
update atum_private.company_funding_policy set enabled=true,task_limit=3000000000 where company=pg_temp.id('d0.company');
select ok((atum.company_board_wave_a_dispatch(pg_temp.id('d0.owner'),pg_temp.id('d0.company'),pg_temp.id('wave.hidden'),
  '{"operation":"execution_options"}')->'agentIds') ? pg_temp.id('wave.agent')::text,'private card options advertise admitted fleet bot');
select is(pg_temp.assign(1,'wave.hidden')->>'state','queued','admitted trusted bot runs a project-tagged private card');
select throws_ok($$select pg_temp.assign(7,'wave.hidden','review','{"cardRevision":0}')$$,
  'PT409','matrix_conflict','stale card revision returns a conflict');
select throws_ok($$select pg_temp.assign(7,'wave.hidden')$$,
  'PT409','matrix_conflict','active dispatch returns a conflict');
select is(pg_temp.grouped('running')#>>'{1,count}','1','queued execution appears in running lens');
select is(pg_temp.grouped('running','d0.member')#>>'{1,count}','0','running lens cannot count hidden work');
select throws_ok($$select pg_temp.host(1,'poll','{"hostDigest":"stale"}')$$,
  'P0001','matrix_denied','host credential must match live fleet placement');
select is(pg_temp.host(1,'enqueue')#>>'{dispatch,state}','enqueued','native host enqueues fleet dispatch');
select is(pg_temp.host(1,'claim')#>>'{card,title}','wave.hidden','native host receives scoped card once funding is reserved');
select ok(atum.company_usage_ceiling(pg_temp.id('d0.company'),pg_temp.id('wave.agent'))>0,'fleet uses the live provider ceiling');
select is(pg_temp.host(1,'receipt','{"outcome":"succeeded","summary":"Ready for review"}')#>>'{dispatch,state}',
  'succeeded','host writes success receipt');
select is(pg_temp.read_card('wave.hidden')#>>'{ball,reason}','review_needed','success returns the ball for review');
select is(pg_temp.read_card('wave.hidden')#>>'{ball,actor}',
  atum_private.company_member_ref(pg_temp.id('d0.company'),pg_temp.id('d0.owner')),'review holder is the human primary owner');
select is(pg_temp.grouped('needs_me')#>>'{1,cards,0,cardId}',pg_temp.id('wave.hidden')::text,'review appears in Needs me');
select is(pg_temp.assign(2,'wave.third','auto')->>'state','queued','auto category can dispatch');
select pg_temp.host(2,'enqueue');
select pg_temp.host(2,'claim');
select pg_temp.host(2,'receipt','{"outcome":"succeeded","summary":"Done"}');
select is(pg_temp.read_card('wave.third')->>'stateGroup','completed','only explicitly opted-in category auto-completes');
select is(pg_temp.read_card('wave.third')#>>'{ball,reason}','done','auto-completion clears the review handoff');

create function pg_temp.approval(k text,p_actor text,op text,extra jsonb) returns jsonb language sql as $$
  select atum.company_board_wave_a_approval(pg_temp.id(p_actor),pg_temp.id('d0.company'),pg_temp.id(k),
    jsonb_build_object('operation',op)||extra)
$$;
create function pg_temp.request_approval(p_kind text default 'workspace_tools') returns jsonb language sql as $$
  select pg_temp.approval('wave.hidden','d0.owner','request',jsonb_build_object('kind',p_kind,'requestedBot',pg_temp.id('wave.bot'),
    'summary','Read the scoped artifacts','expectedRevision',c.revision,'payload',
      jsonb_build_object('agentId',pg_temp.id('wave.agent'),'category','review','artifact','scope.txt')))
  from atum_private.company_board_cards c where c.id=pg_temp.id('wave.hidden')
$$;
create function pg_temp.action(p_approval uuid,p_artifact text default 'scope.txt') returns jsonb language sql as $$
  select jsonb_build_object('action',jsonb_build_object('approvalId',p_approval,'approvalKind','workspace_tools',
    'actionPayload',jsonb_build_object('agentId',pg_temp.id('wave.agent'),'category','review','artifact',p_artifact)))
$$;
select set_config('wave.approval',pg_temp.request_approval()->>'id',true);
select is(pg_temp.read_card('wave.hidden')#>>'{ball,reason}','approval_needed','pending approval drives card ball');
select is(pg_temp.grouped('needs_me')#>>'{1,cards,0,cardId}',pg_temp.id('wave.hidden')::text,'approval is on the card in Needs me');
insert into atum_private.company_channel_admissions(company,channel,member,membership_epoch,generation,state)
  values(pg_temp.id('d0.company'),pg_temp.id('s1.private_channel'),pg_temp.id('d0.member'),1,1,'active');
select throws_ok($$select pg_temp.approval('wave.hidden','d0.member','approve',jsonb_build_object('id',pg_temp.id('wave.approval')))$$,
  'P0001','matrix_denied','ordinary admitted member cannot approve');
select atum.company_channel_lead_set(pg_temp.id('d0.owner'),pg_temp.id('d0.company'),pg_temp.id('s1.private_channel'),pg_temp.id('d0.member'),0);
select is(pg_temp.approval('wave.hidden','d0.member','approve',jsonb_build_object('id',pg_temp.id('wave.approval')))->>'state',
  'approved','current channel lead can approve leadership action');
select is(pg_temp.read_card('wave.hidden')#>>'{ball,reason}','review_needed','deciding approval restores review handoff');
select throws_ok($$select pg_temp.assign(3,'wave.hidden','review',pg_temp.action(pg_temp.id('wave.approval'),'tampered.txt'))$$,
  'P0001','matrix_denied','changed payload cannot consume approval');
select is(pg_temp.assign(3,'wave.hidden','review',pg_temp.action(pg_temp.id('wave.approval')))->>'state','queued','exact payload consumes approval atomically');
select is(pg_temp.assign(3,'wave.hidden','review',pg_temp.action(pg_temp.id('wave.approval')))->>'state','queued','identical dispatch retries idempotently');
select atum.company_board_execution_human(pg_temp.id('d0.owner'),pg_temp.id('d0.company'),pg_temp.id('wave.hidden'),
  jsonb_build_object('operation','revoke','dispatchId',pg_temp.dispatch_id(3)));
select throws_ok($$select pg_temp.assign(4,'wave.hidden','review',pg_temp.action(pg_temp.id('wave.approval')))$$,
  'P0001','matrix_denied','a second dispatch cannot reuse consumed authority');

select set_config('wave.expired',pg_temp.request_approval()->>'id',true);
select pg_temp.approval('wave.hidden','d0.owner','approve',jsonb_build_object('id',pg_temp.id('wave.expired')));
update atum_private.company_card_approvals set expires_at=clock_timestamp()-interval '1 second' where id=pg_temp.id('wave.expired');
select throws_ok($$select pg_temp.assign(4,'wave.hidden','review',pg_temp.action(pg_temp.id('wave.expired')))$$,
  'P0001','matrix_denied','approved action expires at server TTL');
select is(pg_temp.approval('wave.hidden','d0.owner','approve',jsonb_build_object('id',pg_temp.id('wave.expired')))->>'state',
  'expired','expired decision persists expiry');
-- A consumed approval still has to be live at claim time.
select set_config('wave.claim_approval',pg_temp.request_approval()->>'id',true);
select pg_temp.approval('wave.hidden','d0.owner','approve',jsonb_build_object('id',pg_temp.id('wave.claim_approval')));
select is(pg_temp.assign(4,'wave.hidden','review',pg_temp.action(pg_temp.id('wave.claim_approval')))->>'state',
  'queued','live approval is consumed by the queued dispatch');
savepoint queued_approval_expiry;
update atum_private.company_card_approvals set expires_at=clock_timestamp() where id=pg_temp.id('wave.claim_approval');
select is((pg_temp.host(4,'claim')->'dispatch') - 'dispatchId'::text,
  '{"state":"failed","nativeTaskId":null,"error":"approval_required"}'::jsonb,
  'claim fails closed when approval expires while queued');
rollback to queued_approval_expiry;
select is(pg_temp.host(4,'enqueue')#>>'{dispatch,state}','enqueued','live approval allows enqueue');
savepoint enqueued_approval_expiry;
update atum_private.company_card_approvals set expires_at=clock_timestamp() where id=pg_temp.id('wave.claim_approval');
create temp table wave_expired_claim as select pg_temp.host(4,'claim') as response;
select is((select response - 'dispatch' from wave_expired_claim),
  '{"start":false,"fundingReady":false,"card":null}'::jsonb,'expired claim withholds the start grant and card payload');
select is((select response#>>'{dispatch,error}' from wave_expired_claim),
  'approval_required','enqueued dispatch fails closed before claim');
rollback to enqueued_approval_expiry;
select is(pg_temp.host(4,'claim')#>>'{card,actionPayload,artifact}','scope.txt','live claim grants the exact approved action');
update atum_private.company_card_approvals set expires_at=clock_timestamp() where id=pg_temp.id('wave.claim_approval');
select is(pg_temp.host(4,'check')#>>'{dispatch,state}','running','running dispatch survives approval expiry within its deadline');
select is(pg_temp.host(4,'receipt','{"outcome":"succeeded","summary":"Approved work completed"}')#>>'{dispatch,state}',
  'succeeded','running dispatch can complete after approval TTL');

select set_config('wave.spend',pg_temp.request_approval('spend_override')->>'id',true);
select throws_ok($$select pg_temp.approval('wave.hidden','d0.member','approve',jsonb_build_object('id',pg_temp.id('wave.spend')))$$,
  'P0001','matrix_denied','lead cannot approve spend override');
select is(pg_temp.approval('wave.hidden','d0.owner','reject',jsonb_build_object('id',pg_temp.id('wave.spend')))->>'state',
  'rejected','company owner can reject owner-tier approval');

select is(pg_temp.change('wave.first','link_doc','{"docPath":"/Leadership/plan.md","linkKind":"source"}')
  #>>'{card,documents,0,path}','/Leadership/plan.md','owner can see tier-fenced doc link');
select is(pg_temp.read_card('wave.first','d0.member')->'documents','[]'::jsonb,'ordinary member cannot see leadership doc path');
select throws_ok($$select atum.company_board_wave_a_read(pg_temp.id('d0.member'),pg_temp.id('d0.company'),
  '{"docPath":"/Leadership/plan.md"}')$$,'P0001','matrix_not_found','reverse lookup enforces same tier');
select lives_ok($$select pg_temp.change('wave.hidden','link_doc','{"docPath":"/Shared/plan.md","linkKind":"artifact"}')$$,
  'admitted member can link shared doc to private card');
update atum_private.company_channel_admissions set state='removed',revoke_reason=null
  where (channel,member)=(pg_temp.id('s1.private_channel'),pg_temp.id('d0.member'));
select is(atum.company_board_wave_a_read(pg_temp.id('d0.member'),pg_temp.id('d0.company'), '{"docPath":"/Shared/plan.md"}')->'cards',
  '[]'::jsonb,'reverse link never reveals a hidden card');
select is(jsonb_array_length(atum.company_board_wave_a_read(pg_temp.id('d0.owner'),pg_temp.id('d0.company'),
  '{"docPath":"/Shared/plan.md"}')->'cards'),1,'reverse link available to admitted human');

select is(atum.company_board_wave_a_views(pg_temp.id('d0.owner'),pg_temp.id('d0.company'),
  '{"operation":"create","scope":"personal","name":"My filtered view","definition":{"layout":"board","group_by":"priority","sort":"rank","filters":{"label":"ops"},"display_properties":["labels"]}}')
  #>>'{view,scope}','personal','flat personal view is saved');
select is(atum.company_board_wave_a_views(pg_temp.id('d0.member'),pg_temp.id('d0.company'),'{"operation":"list"}')->'views',
  '[]'::jsonb,'private views belong to their creator');
select throws_ok($$select atum.company_board_wave_a_views(pg_temp.id('d0.owner'),pg_temp.id('d0.company'),
  '{"operation":"create","scope":"company","name":"AST","definition":{"layout":"board","group_by":"priority","sort":"rank","filters":{"or":[]},"display_properties":[]}}')$$,
  'P0001','matrix_invalid','nested filter AST is denied in SQL');

select throws_ok($$select pg_temp.grouped('board','d0.owner','{"limit":"bad"}')$$,
  'P0001','matrix_invalid','direct grouped read normalizes bad integer input');
select throws_ok($$select atum.company_board_wave_a_views(pg_temp.id('d0.owner'),pg_temp.id('d0.company'),
  '{"operation":"create","scope":"channel","channelId":"bad"}')$$,'P0001','matrix_invalid','direct view write normalizes bad channel UUID');
select throws_ok($$select atum.company_board_wave_a_views(pg_temp.id('d0.owner'),pg_temp.id('d0.company'),
  '{"operation":"delete","id":"bad"}')$$,'P0001','matrix_invalid','direct view write normalizes bad view UUID');
select throws_ok($$select pg_temp.approval('wave.hidden','d0.owner','request','{"requestedBot":"bad"}')$$,
  'P0001','matrix_invalid','direct approval request normalizes bad bot UUID');
select throws_ok($$select atum.company_board_wave_a_mount('fleet-runtime','{"channelId":"bad"}')$$,
  'P0001','matrix_invalid','direct mount request normalizes bad channel UUID');

insert into atum_private.company_board_saved_views(company,scope,created_by,name,definition)
  select company,scope,created_by,'Saved view '||n,definition
  from atum_private.company_board_saved_views cross join generate_series(1,98) n
  where company=pg_temp.id('d0.company') and created_by=pg_temp.id('d0.owner');
create function pg_temp.save_view(p_actor text,p_scope text) returns jsonb language sql as $$
  select atum.company_board_wave_a_views(pg_temp.id(p_actor),pg_temp.id('d0.company'),
    jsonb_build_object('operation','create','scope',p_scope,'name','Quota check',
      'definition','{"layout":"board","group_by":"priority","sort":"rank","filters":{},"display_properties":[]}'::jsonb))
$$;
select is(pg_temp.save_view('d0.owner','company')#>>'{view,scope}','company','hundredth saved view can use a shared scope');
select throws_ok($$select pg_temp.save_view('d0.owner','personal')$$,'PT429','matrix_limit','saved-view quota spans the actor’s scopes');
select is(pg_temp.save_view('d0.member','personal')#>>'{view,scope}','personal','one actor cannot exhaust another actor’s quota');

insert into atum_private.company_drive_spaces(company,state,space_id,root_resource,quota_bytes,reconciled_generation)
  values(pg_temp.id('d0.company'),'active','storage$company-wave-a','{"storage":"storage","space":"company-wave-a","opaque":"root"}',1048576,1)
  on conflict(company) do update set state=excluded.state,space_id=excluded.space_id,root_resource=excluded.root_resource,
    quota_bytes=excluded.quota_bytes,reconciled_generation=atum_private.company_drive_spaces.desired_generation;
insert into atum_private.company_drive_mount_authority(company,enabled,opencloud_user_id)
  values(pg_temp.id('d0.company'),true,'company-wave-service-user');
select throws_ok($$select atum.company_board_wave_a_mount('specialist-runtime','{}')$$,'P0001','matrix_denied','legacy hire cannot use fleet mount authority');
select set_config('wave.mount',atum.company_board_wave_a_mount('fleet-runtime',
  jsonb_build_object('channelId',pg_temp.id('s1.private_channel'),'hostDigest',repeat('6',64)))->>'token',true);
select is(atum.company_drive_mount_token_verify(encode(sha256(convert_to(current_setting('wave.mount'),'UTF8')),'hex'))->>'folder',
  'Channels/'||pg_temp.id('s1.private_channel')::text,'company mount is pinned to admitted folder');
select is(atum.drive_mount_token_verify(encode(sha256(convert_to(current_setting('wave.mount'),'UTF8')),'hex')),
  null::jsonb,'company bearer cannot enter personal token verifier');
select atum.company_bot_channel_revoke(pg_temp.id('d0.owner'),pg_temp.id('d0.company'),pg_temp.id('wave.bot'),pg_temp.id('s1.private_channel'),3);
select is(atum.company_drive_mount_token_verify(encode(sha256(convert_to(current_setting('wave.mount'),'UTF8')),'hex')),
  null::jsonb,'revoked admission invalidates company token immediately');
-- Both legacy hosts use the standalone 0467 functions with the frozen v1.1 wire.
select set_config('wave.compat_active',gen_random_uuid()::text,true);
select set_config('wave.compat_cancelled',gen_random_uuid()::text,true);
select atum.company_board_command(pg_temp.id('d0.owner'),pg_temp.id('d0.company'),jsonb_build_object(
  'schemaVersion',1,'operation','create','requestId',gen_random_uuid(),'cardId',pg_temp.id(card),'title',title))->'duplicate'
from (values ('wave.compat_active','wavecompat active'),('wave.compat_cancelled','wavecompat cancelled')) as cards(card,title);
select pg_temp.change('wave.compat_cancelled','patch','{"patch":{"status":"cancelled","priority":"medium"}}')#>>'{card,status}';
create function pg_temp.legacy_host(p_credential text,p_op text,p_payload jsonb) returns jsonb language sql as $$
  select atum.company_host_execute(p_credential,jsonb_build_object(
    'profile','atum.company-host/1','binding',atum.company_host_binding(p_credential),
    'processCredentialId',repeat('a',64),'operationId','wave-legacy','effectId','wave-legacy',
    'source',jsonb_build_object('kind','owner_turn','room','!owner:company-host.invalid','event','$owner'),
    'call',jsonb_build_object('operation',p_op,'payload',p_payload)),null)
$$;
create temp table wave_legacy_hosts(name text,credential text);
insert into wave_legacy_hosts values ('CoS','d0-company-runtime'),('Private CoS','d0-pair-runtime');
create temp table wave_legacy_reads(operation text,result_key text,params jsonb);
insert into wave_legacy_reads values
  ('board.list','cards','{"schemaVersion":1,"cursor":null,"projectId":null,"ownerMemberRef":null,"due":"all","includeArchived":false,"priority":"normal","limit":100}'),
  ('board.search','results','{"schemaVersion":1,"query":"wavecompat","cursor":null,"projectId":null,"ownerMemberRef":null,"due":"all","includeArchived":false,"priority":"normal","limit":25,"fields":["title","description","checklist_text"]}');
select is((select jsonb_object_agg(card->>'cardId',jsonb_build_array(card->>'status',card->>'priority'))
  from jsonb_array_elements(pg_temp.legacy_host(credential,operation,params)->result_key) card
  where card->>'cardId' in (current_setting('wave.compat_active'),current_setting('wave.compat_cancelled'))),
  jsonb_build_object(current_setting('wave.compat_active'),jsonb_build_array('to_do','normal'),
    current_setting('wave.compat_cancelled'),jsonb_build_array('done','normal')),
  name||' '||operation||' filters normal and projects none/medium and cancelled')
from wave_legacy_hosts cross join wave_legacy_reads;
select is(pg_temp.legacy_host(credential,'board.card',jsonb_build_object('cardId',pg_temp.id('wave.compat_cancelled')))->>'status',
  'done',name||' board.card projects cancelled as done')
from wave_legacy_hosts;
select is(pg_temp.legacy_host(credential,'board.card',jsonb_build_object('cardId',pg_temp.id('wave.compat_cancelled')))->>'priority',
  'normal',name||' board.card projects medium as normal')
from wave_legacy_hosts;
select is((select jsonb_agg(event->>'operation') from jsonb_array_elements(pg_temp.legacy_host(credential,'board.activity',
  jsonb_build_object('schemaVersion',1,'cardId',pg_temp.id('wave.compat_cancelled'),'cursor',null,'limit',50))->'events') event),
  '["create"]'::jsonb,name||' board.activity keeps create and hides Wave A status')
from wave_legacy_hosts;

select set_config('wave.compat_project',gen_random_uuid()::text,true);
insert into atum_private.company_projects(company,id,display_name,created_by)
  values(pg_temp.id('d0.company'),pg_temp.id('wave.compat_project'),'Wave compatibility project',pg_temp.id('d0.owner'));
update atum_private.company_board_cards set project=pg_temp.id('wave.compat_project'),due_at=clock_timestamp()-interval '1 day'
  where id in (pg_temp.id('wave.compat_active'),pg_temp.id('wave.compat_cancelled'));
create temp table wave_project_snapshot as select atum_private.company_project_board_snapshot_v4(
  pg_temp.id('d0.company'),pg_temp.id('wave.compat_project')) as snapshot;
select is((select task->>'status' from wave_project_snapshot,
  jsonb_array_elements(snapshot->'acceptedTasks') task where task->>'cardId'=current_setting('wave.compat_cancelled')),
  'done','project snapshot projects cancelled as done');
select is((select snapshot->>'overdueAcceptedCount' from wave_project_snapshot),'1',
  'project snapshot counts only the active past-due task');

create function pg_temp.legacy_due_cards(p_due text, p_credential text,p_operation text,p_params jsonb,p_key text)
returns text[] language sql as $$
  select array(select card->>'cardId' from jsonb_array_elements(
    pg_temp.legacy_host(p_credential,p_operation,p_params||jsonb_build_object('due',p_due))->p_key) card
    where card->>'cardId' in (current_setting('wave.compat_active'),current_setting('wave.compat_cancelled'))
    order by card->>'cardId')
$$;
select is(pg_temp.legacy_due_cards('overdue',credential,operation,params,result_key),
  array[current_setting('wave.compat_active')],name||' '||operation||' excludes cancelled from overdue')
from wave_legacy_hosts cross join wave_legacy_reads;
update atum_private.company_board_cards set due_at=clock_timestamp()+interval '1 day'
  where id in (pg_temp.id('wave.compat_active'),pg_temp.id('wave.compat_cancelled'));
select is(pg_temp.legacy_due_cards('due_soon',credential,operation,params,result_key),
  array[current_setting('wave.compat_active')],name||' '||operation||' excludes cancelled from due soon')
from wave_legacy_hosts cross join wave_legacy_reads;

select * from finish();
rollback;
