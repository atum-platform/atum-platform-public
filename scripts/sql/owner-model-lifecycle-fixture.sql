-- One retained graph, seeded before 0443 and kept through down/reapply. Real native
-- creation APIs where possible; lifecycle terminal states are seeded explicitly.
create table public.o0_people(name text primary key,id uuid not null);
insert into public.o0_people select n,(atum.matrix_resolve_principal('https://o0.test',n)->>'principal')::uuid
 from unnest(array['owner','admin','member','founder','deferred','standard']) n;
create table public.o0_expected_info(rule_code text,severity text,owner_principal uuid,agent_principal uuid);
do $$
declare person uuid; a uuid; fixture_request uuid; company_id uuid; controller_id uuid; j record;
 member_id uuid; incarnation uuid; pair_state text; job_state text; retired timestamptz;
begin
 select id into person from public.o0_people where name='owner';
 a:=atum.matrix_assign_agent(person,'https://o0.test','primary','@primary:o0.test');
 perform ledger.topup(person,500000000000,'o0-topup','o0:topup');
 for i in 1..5 loop
   fixture_request:=gen_random_uuid();
   perform atum.matrix_agent_create_begin(person,fixture_request,'Fixture '||i,true);
   a:=(atum.matrix_agent_create_finish(person,fixture_request,'https://o0.test','agent'||i,
      '@'||(select username from atum_private.matrix_agent_create_requests where owner=person and matrix_agent_create_requests.request=fixture_request)||':o0.test')#>>'{agent,principal}')::uuid;
   if i=1 then
     update atum.assistants set hire_grandfathered=true where principal=a;
   elsif i=4 then
     update atum_private.agent_hire_seats set period_start=now()-interval '31 days',period_end=now()-interval '1 day',renewal_error='insufficient_protons'
       where assistant_id=(select id from atum.assistants where principal=a);
   elsif i=5 then
     update atum.assistants set status='retired' where principal=a;
     insert into public.o0_expected_info values('I_RETIRED_ASSISTANT','info',person,a);
   end if;
 end loop;
 insert into atum_private.account_verifications(principal,tier,role,generation)
 select id,'official','founder',1 from public.o0_people where name='founder';
 insert into ledger.allowance_claims(principal,kind,amount,state)
 select id,case when name='deferred' then 'founding' else 'standard' end,100,'deferred'
 from public.o0_people where name in ('deferred','standard');
 select (row->>'company')::uuid into company_id from public.fp_legacy_before limit 1;
 -- Use the existing bound company; each person has a genuine membership and pair hook.
 insert into atum_private.company_memberships(company,member,role,state,invited_by,accepted_at,admission_epoch)
 select company_id,id,case when name='admin' then 'admin' else 'member' end,'active',person,now(),1
 from public.o0_people where name in ('admin','member');
 update atum_private.company_ai_agents set state='ready',enabled=true where company=company_id;
 select controller into controller_id from atum_private.company_ai_identity_jobs where company=company_id;
 for pair_state in select unnest(array['preparing','ready','retired','purged']) loop
   member_id:=(atum.matrix_resolve_principal('https://o0.test','pair'||pair_state)->>'principal')::uuid;
   insert into atum_private.company_memberships(company,member,role,state,invited_by,accepted_at,admission_epoch)
   values(company_id,member_id,'member','active',person,now(),1);
   perform atum.company_private_cos_ensure(member_id,company_id,jsonb_build_object('schemaVersion',1,
     'requestId',gen_random_uuid(),'action','ensure','trigger','dm_open'));
   select * into strict j from atum_private.company_private_cos_identity_jobs where company=company_id and member=member_id;
   job_state:=case pair_state when 'preparing' then 'attention' when 'ready' then 'bound' else 'retired' end;
   update atum_private.company_private_cos_identity_jobs set state=job_state,controller=controller_id,
     issuer='https://o0.test',mas_user='pair'||pair_state,matrix_user='@pair-'||pair_state||':o0.test'
     where membership_incarnation=j.membership_incarnation;
   if pair_state='ready' then
     update atum_private.company_private_cos_identity_jobs set state='desired' where membership_incarnation=j.membership_incarnation;
     perform atum.matrix_human_user_record(member_id,'https://o0.test','pairready','@member-ready:o0.test');
     perform atum.company_private_cos_identity_provisioned(controller_id,repeat('f',64),j.executor,
       jsonb_build_object('schemaVersion',1,'membershipIncarnation',j.membership_incarnation,
       'issuer','https://o0.test','masUser','COSREADY','matrixUser','@pair-ready:o0.test'));
     perform atum.company_channel_manager_assign(controller_id,repeat('f',64),'https://o0.test','O0MANAGER','@o0manager:o0.test');
     -- The native room manager is deliberately an agent principal with no
     -- matrix_agents binding; the checker reports it as information too.
     insert into public.o0_expected_info select 'I_UNBOUND_PRINCIPAL','info',null,principal
       from atum_private.company_channel_manager;
     update atum_private.company_channel_manager set session_state='active',trust='active',session_id='O0MANAGERSESSION',session_expires=now()+interval '1 hour';
     perform atum.company_private_cos_identity_bound(controller_id,repeat('f',64),j.executor,
       jsonb_build_object('schemaVersion',1,'membershipIncarnation',j.membership_incarnation,
       'issuer','https://o0.test','masUser','COSREADY','matrixUser','@pair-ready:o0.test',
       'roomId','!o0private:o0.test','profileDigest',repeat('a',64)));
   end if;
   retired:=now()-interval '31 days';
   update atum_private.company_private_cos_pairs set state=pair_state,
     retired_at=case when pair_state in ('retired','purged') then retired end,
     purge_at=case when pair_state in ('retired','purged') then retired+interval '30 days' end,
     purged_at=case when pair_state='purged' then now() end where membership_incarnation=j.membership_incarnation;
   if pair_state='purged' then
     insert into atum_private.company_private_cos_purge_receipts(membership_incarnation,company,member,home,
       erase_epoch,retired_at,purge_at,purged_at,controller)
     values(j.membership_incarnation,company_id,member_id,j.home,1,retired,retired+interval '30 days',now(),controller_id);
   end if;
 end loop;
 -- Other preparing pairs cover the remaining identity stages simultaneously.
 for job_state in select unnest(array['desired','provisioned']) loop
   member_id:=(atum.matrix_resolve_principal('https://o0.test','job-'||job_state)->>'principal')::uuid;
   insert into atum_private.company_memberships(company,member,role,state,invited_by,accepted_at,admission_epoch)
   values(company_id,member_id,'member','active',person,now(),1);
   perform atum.company_private_cos_ensure(member_id,company_id,jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),'action','ensure','trigger','dm_open'));
   update atum_private.company_private_cos_identity_jobs set state=job_state,issuer='https://o0.test',
    mas_user=job_state,matrix_user='@'||job_state||':o0.test' where company=company_id and member=member_id;
 end loop;
 -- Unbound and erased/tombstone shape: no invented erased principal enum.
 a:=gen_random_uuid(); insert into atum.principals(id,kind) values(a,'agent');
 insert into public.o0_expected_info values('I_UNBOUND_PRINCIPAL','info',null,a);
 insert into atum.principals(kind,state) values('agent','suspended');
 -- A paused CoS in a second company; a retired workspace in a third.
 company_id:=(atum.company_workspace_command_v11(person,'create',null,jsonb_build_object('requestId',gen_random_uuid(),'displayName','Paused fixture'))#>>'{company,id}')::uuid;
 perform atum.company_ai_assignment_work(controller_id,repeat('f',64),null);
 select * into strict j from atum_private.company_ai_identity_jobs where company=company_id;
 perform atum.company_ai_identity_bound(controller_id,repeat('f',64),company_id,j.agent,j.executor,'https://o0.test','paused','@paused:o0.test');
 update atum_private.company_ai_agents set state='paused',enabled=false where company=company_id;
 company_id:=(atum.company_workspace_command_v11(person,'create',null,jsonb_build_object('requestId',gen_random_uuid(),'displayName','Retired fixture'))#>>'{company,id}')::uuid;
 update atum_private.company_workspaces set retired_at=now() where principal=company_id;
end $$;
-- Funding, automation and edge records coexist with the identity graph.
do $$ declare person uuid; a uuid; company_id uuid; actor uuid; agent_id uuid; hold_id uuid;
 project_id uuid:=gen_random_uuid(); op jsonb; reservation_id uuid; begin
 select id into person from public.o0_people where name='owner';
 select principal into a from atum.assistants where owner_principal=person and is_default;
 select company,agent into company_id,agent_id from atum_private.company_ai_agents where enabled limit 1;
 select created_by into actor from atum_private.company_workspaces where principal=company_id;
 perform atum.company_operator_grant_promo('op:fixture',gen_random_uuid(),company_id,10000,'O0 synthetic operator grant');
 insert into atum_private.company_projects(id,company,display_name,created_by) values(project_id,company_id,'Fixture project',actor);
 for i in 1..2 loop
   hold_id:=(ledger._hold(company_id,10,'usage','o0:company-hold:'||i,atum_private.company_ledger_accounts(company_id))->>'hold')::uuid;
   insert into atum_private.company_funding_reservations(company,project,actor,request,audience_generation,funding_revision,ceiling,hold)
   values(company_id,project_id,actor,gen_random_uuid(),1,1,10,hold_id);
   if i=2 then perform ledger.settle_usage(hold_id,1,'o0:company-settle'); end if;
   hold_id:=(ledger.hold(person,10,'usage','o0:personal-hold:'||i)->>'hold')::uuid;
   insert into atum.cloud_admission_reservations(owner,agent,subject,idempotency_key,fingerprint,funding,wallet_hold,
     ceiling_micro_protons,compute_seconds,expires_at,compute_funding,subscription_fallback_reason)
   values(person,a,'{}','o0:reservation:'||i,'fixture','wallet',hold_id,10,1,now()+interval '1 hour','platform',
     case when i=2 then 'subscription_unavailable' end) returning id into reservation_id;
   if i=2 then
     perform ledger.settle_usage(hold_id,1,'o0:personal-settle');
     update atum.cloud_admission_reservations set state='settled',settled_at=now(),settled_model_micro_protons=1,
       settled_compute_seconds=1,settlement_key='o0:settle',settlement_fingerprint='fixture',settlement_result='{}' where id=reservation_id;
   end if;
 end loop;
 insert into atum_private.company_store_actions(company,request,actor,role,intent,action,agent)
 values(company_id,gen_random_uuid(),actor,'owner','{}','buy',agent_id);
 insert into atum_private.pet_companions(owner_principal,pet_key) values(person,'bundled:gigi');
 insert into atum_private.matrix_model_destination_state(owner,agent,revision,daily_protons)
 values(person,a,1,10) on conflict(owner,agent) do update set daily_protons=10;
end $$;

do $$ declare person uuid; company_id uuid; actor uuid; op jsonb; subject_id uuid:=gen_random_uuid();
 installation uuid:=gen_random_uuid(); proxy uuid:=gen_random_uuid(); begin
 select id into person from public.o0_people where name='owner';
 select company into company_id from atum_private.company_ai_agents where enabled limit 1;
 select created_by into actor from atum_private.company_workspaces where principal=company_id;
 perform atum.matrix_allowance_identity_bind(actor,'email',decode(repeat('43',32),'hex'));
 insert into atum_private.company_memberships(company,member,role,state,invited_by,accepted_at,admission_epoch)
 values(company_id,person,'member','active',actor,now(),1);
 perform ledger.topup(actor,1000000,'o0-member','o0:member-topup');
 perform atum.company_wallet_fund_from_member(actor,company_id,jsonb_build_object('schemaVersion',2,'requestId',gen_random_uuid(),'protons',1));
 for person in select id from public.o0_people where name in ('founder','admin') loop
   op:=ledger.grant_promo(person,100,'o0-allowance','o0:allowance:'||person);
   insert into ledger.allowance_claims(principal,kind,amount,state,granted_at,operation)
   values(person,case when person=(select id from public.o0_people where name='founder') then 'founding' else 'standard' end,
    100,'granted',now(),(op->>'operation')::uuid);
 end loop;
 select id into person from public.o0_people where name='owner';
 insert into atum.app_subjects(id,app_id,principal,subject_token)
 values(subject_id,'00000000-0000-4000-8000-000000000002',person,'ps_'||repeat('a',43));
 insert into atum.app_installations(id,app_id,principal,subject_id)
 values(installation,'00000000-0000-4000-8000-000000000002',person,subject_id);
 insert into atum.principals(id,kind) values(proxy,'app');
 insert into atum.matrix_agents(owner,principal,issuer,mas_user,matrix_user,app_id,installation_id)
 values(person,proxy,'https://o0.test','PROXY','@proxy:o0.test','00000000-0000-4000-8000-000000000002',installation);
 perform atum_private.ensure_principal_alias(proxy);
end $$;
-- A real company/private run and its canonical funding/admission lineage.
do $$ declare j atum_private.company_private_cos_identity_jobs; r jsonb; task_id uuid;
 event_id text; ceiling bigint; duration integer; holder uuid:=gen_random_uuid(); lease_token text:=repeat('e',64); seq bigint; begin
 select * into strict j from atum_private.company_private_cos_identity_jobs where state='bound';
 perform atum.company_funding_credit(j.company,100000000000,'o0-run-funds',gen_random_uuid());
 update atum_private.company_funding_policy set enabled=true,company_daily_limit_micro_protons=null,requester_daily_limit_micro_protons=null where company=j.company;
 insert into atum_private.company_private_cos_allowances(company,member,allowance_micro_protons,updated_by)
 values(j.company,j.member,1000000000000,j.member);
 insert into atum_private.company_ai_leases(executor,assignment_epoch,home_epoch,holder,token,generation,acquired_at,expires_at)
 values(j.executor,1,1,holder,lease_token,1,now(),now()+interval '1 hour');
 for i in 1..2 loop
  event_id:='$o0-private-'||i;
  r:=atum.company_private_cos_intake(j.controller,repeat('f',64),
    jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),'executorId',j.executor,
      'roomId','!o0private:o0.test','eventId',event_id),
    jsonb_build_object('schemaVersion',1,'companyId',j.company,'memberPrincipal',j.member,
      'membershipIncarnation',j.membership_incarnation,'membershipEpoch',1,'authorityEpoch',1,
      'contextEpoch',1,'homeGeneration',1,'roomId','!o0private:o0.test','eventId',event_id,
      'threadRootEventId',event_id,'senderPrincipal',j.member,'senderUserId','@member-ready:o0.test',
      'agentPrincipal',j.agent,'agentUserId','@pair-ready:o0.test','eventType','m.room.message',
      'messageType','m.text','original',true,'mentionedAgent',true,'observedStreamPosition',10,'factsStreamPosition',10));
  task_id:=(r->>'taskId')::uuid;
  update atum_private.company_ai_runs set state='claimed' where task=task_id;
  select least(p.task_limit,d.model_ceiling_micro_protons),least(p.compute_seconds,d.compute_seconds)
   into ceiling,duration from atum_private.company_funding_policy p join atum_private.cloud_dispatch_policy d on d.singleton
   where p.company=j.company;
  r:=atum.company_funding_reserve_v2(task_id,ceiling,duration);
  if r->>'state' is distinct from 'reserved' then raise exception 'O0 fixture funding refused: %',r; end if;
  if i=1 then
    select queue_seq into seq from atum_private.company_ai_runs where task=task_id;
    perform atum.company_private_cos_controller(j.controller,repeat('f',64),j.executor,'dispatched',
      jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),'taskId',task_id,'seq',seq,
      'membershipIncarnation',j.membership_incarnation,'authorityEpoch',1,'contextEpoch',1,
      'homeGeneration',1,'profileDigest',repeat('a',64),'holderId',holder,'homeEpoch',1,'leaseToken',lease_token));
  end if;
  if i=2 then
    perform atum.company_funding_settle_v2((r->>'reservationId')::uuid,'[]'::jsonb,0,'o0:company-run-settle');
  end if;
 end loop;
end $$;
