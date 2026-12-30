-- O1 platform expansion. Native equivalents: 0220 profiles, 0192 definition CAS,
-- 0314 create/billing, 0285 room authority, 0182 durable queue.
-- Charging deliberately has no activation control in this slice.
begin;
set local lock_timeout='10s';
do $$ begin
 if md5((select prosrc from pg_proc where oid=to_regprocedure(
   'atum_private.agent_profiles(uuid,uuid,jsonb,uuid,boolean)'))) is distinct from
   '68629901075a583c84acc039df6cc4fd' then raise exception '0446 profile predecessor drift';end if;
 execute replace(pg_get_functiondef('atum_private.agent_profiles(uuid,uuid,jsonb,uuid,boolean)'::regprocedure),
   'FUNCTION atum_private.agent_profiles(', 'FUNCTION atum_private.agent_profiles_pre_0446(');
end $$;
revoke all on function atum_private.agent_profiles_pre_0446(uuid,uuid,jsonb,uuid,boolean)
 from public,anon,authenticated,service_role;

-- Preserve the reviewed 0314 implementation once, including on reapply.
do $$ begin
 if to_regprocedure('atum_private.agent_management_pre_0446_finish(uuid,uuid,text,text,text)') is null then
  if md5((select prosrc from pg_proc where oid='atum.matrix_agent_create_finish(uuid,uuid,text,text,text)'::regprocedure))
   is distinct from '074d1913badd1872730f9ef44275c249' then raise exception '0446 finish predecessor drift';end if;
  execute replace(pg_get_functiondef('atum.matrix_agent_create_finish(uuid,uuid,text,text,text)'::regprocedure),
   'FUNCTION atum.matrix_agent_create_finish(', 'FUNCTION atum_private.agent_management_pre_0446_finish(');
 end if;
end $$;
revoke all on function atum_private.agent_management_pre_0446_finish(uuid,uuid,text,text,text)
 from public,anon,authenticated,service_role;

create table if not exists atum_private.agent_management_policy(
 singleton boolean primary key default true check(singleton), enabled boolean not null default true,
 charging_enabled boolean not null default false check(not charging_enabled)
);
insert into atum_private.agent_management_policy default values on conflict(singleton) do update set enabled=true;
-- Shared records contain no origin, run, room, home, or transport identifiers.
create table if not exists atum_private.agent_management_proposals(
 id uuid primary key default gen_random_uuid(), owner uuid not null references atum.principals(id),
 owner_kind text not null check(owner_kind in ('person','company')), requester uuid not null references atum.principals(id),
 visibility text not null check(visibility in ('requester','company')),
 operation text not null check(operation in ('create','propose_hire','propose_retire')),
 intent jsonb not null, quote jsonb, request_id uuid not null,
 created_at timestamptz not null default clock_timestamp(), expires_at timestamptz not null,
 state text not null default 'pending' check(state in ('pending','consumed','void','expired')),
 unique(owner,request_id), check(expires_at=created_at+interval '24 hours')
);
create unique index if not exists agent_management_proposal_open on atum_private.agent_management_proposals
  (owner,visibility,requester,operation,
  (case when operation='create' then lower(btrim(intent->>'displayName'))
   else coalesce(intent->>'target',intent->>'offerId') end)) where state='pending';
create table if not exists atum_private.agent_management_actions(
 owner uuid not null references atum.principals(id), request_id uuid not null,
 proposal_id uuid not null unique references atum_private.agent_management_proposals(id),
 quote jsonb not null, definition_digest text not null check(definition_digest ~ '^[a-f0-9]{64}$'),
 confirmed_by uuid not null references atum.principals(id), confirmed_at timestamptz not null,
 expires_at timestamptz not null, state text not null default 'authorised'
   check(state in ('authorised','awaiting_funds','finished','terms_changed','expired')),
 charged_micro_protons bigint, agent_principal uuid references atum.principals(id),
 primary key(owner,request_id), check(expires_at=confirmed_at+interval '24 hours'),
 check(case when state='finished' then charged_micro_protons is not null and agent_principal is not null
   else charged_micro_protons is null and agent_principal is null end),
 check(charged_micro_protons is null or charged_micro_protons=0 or
   charged_micro_protons=(quote->>'amountMicroProtons')::bigint)
);
create table if not exists atum_private.agent_management_log(
 id uuid primary key default gen_random_uuid(), owner uuid not null references atum.principals(id),
 person uuid not null references atum.principals(id), operation text not null,
 target uuid references atum.principals(id), request_id uuid, before_value jsonb, after_value jsonb,
 confirmed_by uuid references atum.principals(id), charged_micro_protons bigint,
 created_at timestamptz not null default clock_timestamp()
);
-- Only this private, separately protected table knows where a request originated.
create table if not exists atum_private.agent_management_origins(
 id uuid primary key default gen_random_uuid(), person uuid not null references atum.principals(id),
 owner uuid not null references atum.principals(id), agent uuid not null references atum.principals(id),
 run_id uuid, request_id uuid, proposal_id uuid references atum_private.agent_management_proposals(id),
 log_id uuid references atum_private.agent_management_log(id), refusal text,
 created_at timestamptz not null default clock_timestamp()
);
create table if not exists atum_private.agent_management_creates(
 owner uuid not null references atum.principals(id), request_id uuid not null,
 definition jsonb not null check(atum_private.valid_assistant_definition(definition)),
 created_at timestamptz not null default clock_timestamp(), primary key(owner,request_id),
 foreign key(owner,request_id) references atum_private.matrix_agent_create_requests(owner,request)
);
-- Tool selection is a next-session overlay, separate from portable schema_version 1.
create table if not exists atum_private.agent_management_tools(
 assistant_id uuid primary key references atum.assistants(id), tools jsonb not null,
 revision bigint not null check(revision>=1), check(jsonb_typeof(tools)='array' and jsonb_array_length(tools)<=128)
);
do $$ declare t text;begin
 foreach t in array array['policy','proposals','actions','log','origins','creates','tools'] loop
  execute format('alter table atum_private.%I enable row level security','agent_management_'||t);
  execute format('revoke all on atum_private.%I from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress','agent_management_'||t);
 end loop;
end $$;

-- Immutable quote/intent/origin and append-only effect history.
create or replace function atum_private.agent_management_immutable() returns trigger
language plpgsql set search_path=pg_catalog,pg_temp as $$ begin
 if tg_op='DELETE' or tg_table_name in ('agent_management_log','agent_management_origins') then
  raise exception 'management_immutable';end if;
 if (to_jsonb(new)-array['state','agent_principal','charged_micro_protons']) is distinct from
    (to_jsonb(old)-array['state','agent_principal','charged_micro_protons']) then
  raise exception 'management_immutable';end if;
 if old.state in ('consumed','void','expired','finished','terms_changed') and new.state<>old.state then
  raise exception 'management_terminal';end if;
 return new;
end $$;
drop trigger if exists management_proposal_immutable on atum_private.agent_management_proposals;
create trigger management_proposal_immutable before update or delete on atum_private.agent_management_proposals
 for each row execute function atum_private.agent_management_immutable();
drop trigger if exists management_action_immutable on atum_private.agent_management_actions;
create trigger management_action_immutable before update or delete on atum_private.agent_management_actions
 for each row execute function atum_private.agent_management_immutable();
drop trigger if exists management_log_immutable on atum_private.agent_management_log;
create trigger management_log_immutable before update or delete on atum_private.agent_management_log
 for each row execute function atum_private.agent_management_immutable();

create or replace function atum_private.agent_management_price_guard() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$ begin
 -- Policy-row lock precedes all create/action locks. Legacy begins take the owner
 -- serial; their confirmed unbound rows are included even without an O1 action.
 if exists(select 1 from atum_private.agent_management_actions
   where state in ('authorised','awaiting_funds') and expires_at>clock_timestamp())
 or exists(select 1 from atum_private.matrix_agent_create_requests
   where hire_confirmed and agent is null) then raise exception 'hire_policy_busy';end if;
 if tg_op='DELETE' then return old;end if;return new;
end $$;
drop trigger if exists agent_management_price_guard on atum_private.agent_hire_policy;
create trigger agent_management_price_guard before update or delete on atum_private.agent_hire_policy
 for each row execute function atum_private.agent_management_price_guard();

create or replace function atum_private.agent_management_legacy_quote_lock() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$ begin
 if new.hire_confirmed and new.agent is null then
  perform 1 from atum_private.agent_hire_policy where singleton for share;
 end if;
 return new;
end $$;
drop trigger if exists agent_management_legacy_quote_lock on atum_private.matrix_agent_create_requests;
create trigger agent_management_legacy_quote_lock before insert or update of hire_confirmed on atum_private.matrix_agent_create_requests
 for each row execute function atum_private.agent_management_legacy_quote_lock();
revoke all on function atum_private.agent_management_legacy_quote_lock() from public,anon,authenticated,service_role;

create or replace function atum_private.agent_management_run(p_owner uuid,p_agent uuid,p_executor uuid,p_run uuid)
returns boolean language sql stable security definer set search_path=pg_catalog,pg_temp as $$
 select p_run is not null and (exists(
  select 1 from atum.matrix_invocations i
  join atum.matrix_executors executor on executor.id=i.executor and executor.state='active'
    and executor.expires_at>statement_timestamp()
  join atum_private.cloud_group_runs g on g.invocation=i.cloud_group_invocation
  where i.owner=p_owner and i.agent=p_agent and i.fence=p_run
   and (p_executor is null or i.executor=p_executor) and i.state='dispatched' and i.expires_at>statement_timestamp()
   and g.invocation_profile='full' and not g.tainted
   and not exists(select 1 from atum_private.cloud_invocation_stops stopped where stopped.invocation=i.fence)
   and not exists(select 1 from atum_private.cloud_turn_stops stopped
    where stopped.owner=i.owner and stopped.agent=i.agent and stopped.room=i.room and stopped.event=i.event)
   and (not exists(select 1 from atum_private.cloud_agent_queue q where q.invocation_id=p_run)
    or exists(select 1 from atum_private.cloud_agent_queue q where q.invocation_id=p_run
      and q.owner_principal=p_owner and q.agent_principal=p_agent and q.state='taken'
      and q.dispatched and q.source='matrix' and q.origin_kind='device'))
 ) or exists(
  select 1 from atum_private.cloud_occurrences o
  join atum_private.agent_jobs j on j.job_id=o.schedule_id and j.owner=o.owner and j.agent=o.agent
  join atum_private.agent_routines r on r.id=j.source_id and r.owner=o.owner and r.agent=o.agent
  join atum.matrix_executors executor on executor.id=o.executor and executor.state='active' and executor.expires_at>statement_timestamp()
  where not exists(select 1 from atum_private.cloud_turn_stops stopped
    where stopped.owner=o.owner and stopped.agent=o.agent and stopped.room=o.room and stopped.event='$atum-occurrence-'||o.id::text)
    and o.id=p_run and o.owner=p_owner and o.agent=p_agent and o.state='dispatched'
    and o.expires_at>statement_timestamp() and (p_executor is null or o.executor=p_executor)
    and j.source_kind='routine' and j.deleted_at is null
 ));
$$;

-- New signature only. Legacy functions and all four old operations are unchanged.
create or replace function atum_private.agent_profiles(p_owner uuid,p_origin uuid,p_input jsonb,
 p_executor uuid,p_include_matrix_users boolean,p_run uuid)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum.assistants;t atum.assistants; op text:=p_input->>'operation';
 snapshot jsonb; definition jsonb; result jsonb; prior jsonb; req uuid; prop uuid; log_id uuid;
 now_at timestamptz:=clock_timestamp();quote jsonb; v_intent jsonb;
begin
 if op in ('list','read','update') then
  return atum_private.agent_profiles_pre_0446(p_owner,p_origin,p_input,p_executor,p_include_matrix_users);
 end if;
 if op is null or op not in ('create','set_model','set_skills','set_tools','propose_hire','propose_retire')
  or jsonb_typeof(p_input)<>'object' then return '{"error":"invalid"}';end if;
 if not (select enabled from atum_private.agent_management_policy where singleton) then return '{"error":"unavailable"}';end if;
 perform pg_advisory_xact_lock(hashtextextended('matrix-agent-create:'||p_owner::text,146));
 perform 1 from atum_private.agent_hire_policy where singleton for share;
 select * into a from atum.assistants where owner_principal=p_owner and principal=p_origin and status='active' for share;
 if not found or not a.is_default or not exists(select 1 from atum.principals where id=p_owner and kind='human' and state='active') then
  return '{"error":"denied"}';end if;
 if not atum_private.agent_management_run(p_owner,p_origin,p_executor,p_run) then
  insert into atum_private.agent_management_origins(person,owner,agent,run_id,refusal)
   values(p_owner,p_owner,p_origin,p_run,'run_denied');
  return '{"error":"run_denied"}';end if;
 if op='propose_hire' then
  if not atum_private.json_keys_exact(p_input,array['operation','requestId','offerId','offerVersion']) then return '{"error":"invalid"}';end if;
  req:=(p_input->>'requestId')::uuid;
  select jsonb_build_object('offerId',o.id,'offerVersion',o.version,'amountMicroProtons',o.price_protons*1000000,
   'billingInterval','month','policyVersion','store/1','renews',true) into quote
   from atum_private.catalog_offers o join atum_private.catalog_items i on i.kind=o.kind and i.id=o.item_id
   where o.id=(p_input->>'offerId')::uuid and o.version=(p_input->>'offerVersion')::integer
    and o.active and o.kind='agent' and i.state='listed';
  if not found then return '{"error":"unavailable"}';end if;
  v_intent:=p_input-array['operation','requestId'];
  update atum_private.agent_management_proposals set state='expired' where owner=p_owner and state='pending' and expires_at<=now_at;
  select id into prop from atum_private.agent_management_proposals where owner=p_owner and requester=p_owner
   and operation=op and state='pending' and agent_management_proposals.intent=v_intent;
  if prop is null then
   insert into atum_private.agent_management_proposals(owner,owner_kind,requester,visibility,operation,intent,quote,request_id,created_at,expires_at)
    values(p_owner,'person',p_owner,'requester',op,v_intent,quote,req,now_at,now_at+interval '24 hours') returning id into prop;
   insert into atum_private.agent_management_origins(person,owner,agent,run_id,proposal_id) values(p_owner,p_owner,p_origin,p_run,prop);
  end if;
  return jsonb_build_object('status','confirmation_required','proposalId',prop);
 end if;
 if op='create' then
  if not atum_private.json_keys_exact(p_input,array['operation','requestId','displayName','definition'])
   or not atum_private.valid_assistant_definition(p_input->'definition') then return '{"error":"invalid"}';end if;
  req:=(p_input->>'requestId')::uuid;
  select c.definition into prior from atum_private.agent_management_creates c where c.owner=p_owner and c.request_id=req;
  if found and prior is distinct from p_input->'definition' then return '{"error":"conflict"}';end if;
  if not found and (select count(*) from atum_private.agent_management_creates where owner=p_owner
    and created_at>=date_trunc('day',now_at at time zone 'UTC') at time zone 'UTC')>=5 then return '{"error":"quota"}';end if;
  v_intent:=jsonb_build_object('displayName',atum_private.assistant_name_accept(p_input->>'displayName',false),'definition',p_input->'definition');
  if exists(select 1 from atum_private.matrix_agent_create_requests where owner=p_owner and request=req and agent is not null) then
   return jsonb_build_object('status','provisioning','requestId',req,'creation',atum.matrix_agent_create_begin(p_owner,req,p_input->>'displayName',false));
  end if;
  if atum_private.agent_hire_required(p_owner) then
   update atum_private.agent_management_proposals set state='expired' where owner=p_owner and state='pending' and expires_at<=now_at;
   select id into prop from atum_private.agent_management_proposals where owner=p_owner and requester=p_owner
    and operation='create' and state='pending' and atum_private.assistant_name_key(agent_management_proposals.intent->>'displayName')=atum_private.assistant_name_key(v_intent->>'displayName');
   if prop is null then
    quote:=jsonb_build_object('amountMicroProtons',(select price_micro_protons from atum_private.agent_hire_policy where singleton),
      'periodDays',30,'policyVersion','0314/1','renews',true);
    insert into atum_private.agent_management_proposals(owner,owner_kind,requester,visibility,operation,intent,quote,request_id,created_at,expires_at)
     values(p_owner,'person',p_owner,'requester','create',v_intent,quote,req,now_at,now_at+interval '24 hours') returning id into prop;
    insert into atum_private.agent_management_origins(person,owner,agent,run_id,proposal_id) values(p_owner,p_owner,p_origin,p_run,prop);
   end if;
   return jsonb_build_object('status','confirmation_required','proposalId',prop);
  end if;
  result:=atum.matrix_agent_create_begin(p_owner,req,p_input->>'displayName',false);
  insert into atum_private.agent_management_creates(owner,request_id,definition) values(p_owner,req,p_input->'definition') on conflict do nothing;
  if not exists(select 1 from atum_private.agent_management_origins where owner=p_owner and request_id=req) then
   insert into atum_private.agent_management_origins(person,owner,agent,run_id,request_id) values(p_owner,p_owner,p_origin,p_run,req);
  end if;
  return jsonb_build_object('status','provisioning','requestId',req,'creation',result);
 end if;
 if not atum_private.json_keys_exact(p_input,array['operation','target','expectedDefinitionRevision','expectedIdentityRevision']||
   case op when 'set_model' then array['modelAlias'] when 'set_skills' then array['skills'] when 'set_tools' then array['tools'] else array['requestId'] end)
 then return '{"error":"invalid"}';end if;
 select * into t from atum.assistants where principal=(p_input->>'target')::uuid and owner_principal=p_owner and status='active' for update;
 if not found then return '{"error":"missing"}';end if;
 if t.definition_revision<>(p_input->>'expectedDefinitionRevision')::bigint or t.identity_revision<>(p_input->>'expectedIdentityRevision')::bigint
  then return '{"error":"conflict"}';end if;
 snapshot:=atum.matrix_read_agent_definition(p_owner,t.id); definition:=snapshot->'definition';prior:=definition;
 if op='propose_retire' then
  if t.is_default then return '{"error":"denied"}';end if;
  req:=(p_input->>'requestId')::uuid; v_intent:=p_input-array['operation','requestId'];
  update atum_private.agent_management_proposals set state='expired' where owner=p_owner and state='pending' and expires_at<=now_at;
  select id into prop from atum_private.agent_management_proposals where owner=p_owner and requester=p_owner
   and operation=op and state='pending' and intent->>'target'=v_intent->>'target';
  if prop is not null then return jsonb_build_object('status','confirmation_required','proposalId',prop);end if;
  insert into atum_private.agent_management_proposals(owner,owner_kind,requester,visibility,operation,intent,request_id,created_at,expires_at)
   values(p_owner,'person',p_owner,'requester',op,v_intent,req,now_at,now_at+interval '24 hours')
   on conflict(owner,request_id) do nothing;
  select id into prop from atum_private.agent_management_proposals where owner=p_owner and request_id=req and agent_management_proposals.intent=v_intent;
  if prop is null then return '{"error":"conflict"}';end if;
  insert into atum_private.agent_management_origins(person,owner,agent,run_id,proposal_id) values(p_owner,p_owner,p_origin,p_run,prop);
  return jsonb_build_object('status','confirmation_required','proposalId',prop);
 end if;
 if op='set_tools' then
  select x.tools into prior from atum_private.agent_management_tools x where assistant_id=t.id;
  if jsonb_typeof(p_input->'tools')<>'array' or jsonb_array_length(p_input->'tools')>128 or exists(
   select 1 from jsonb_array_elements(p_input->'tools') v where jsonb_typeof(v)<>'string' or v#>>'{}' !~ '^[a-z][a-z0-9_]{0,63}$') then return '{"error":"invalid"}';end if;
  insert into atum_private.agent_management_tools values(t.id,p_input->'tools',t.definition_revision+1)
   on conflict(assistant_id) do update set tools=excluded.tools,revision=excluded.revision;
  update atum.assistants set definition_revision=definition_revision+1 where id=t.id;
  result:=atum.matrix_read_agent_definition(p_owner,t.id);
 else
  definition:=definition||case op when 'set_model' then jsonb_build_object('model_alias',p_input->'modelAlias') else jsonb_build_object('skills',p_input->'skills') end;
  result:=atum.matrix_write_agent_definition(p_owner,t.id,t.definition_revision,t.identity_revision,t.display_name,t.avatar,definition);
 end if;
 insert into atum_private.agent_management_log(owner,person,operation,target,before_value,after_value)
  values(p_owner,p_owner,op,t.principal,
   jsonb_build_object('definitionRevision',t.definition_revision,'identityRevision',t.identity_revision,
    'value',case op when 'set_tools' then prior when 'set_model' then prior->'model_alias' else prior->'skills' end),
   jsonb_build_object('definitionRevision',result->'definition_revision','identityRevision',result->'identity_revision',
    'value',case op when 'set_tools' then p_input->'tools' when 'set_model' then definition->'model_alias' else definition->'skills' end)) returning id into log_id;
 insert into atum_private.agent_management_origins(person,owner,agent,run_id,log_id) values(p_owner,p_owner,p_origin,p_run,log_id);
 return jsonb_build_object('status','updated','effective',case when op='set_model' then 'next_turn' else 'next_session' end,
   'profile',atum_private.cloud_agent_profile(result));
exception when unique_violation then return '{"error":"conflict"}';
 when invalid_text_representation or invalid_parameter_value then return '{"error":"invalid"}';
 when sqlstate 'PT409' then return '{"error":"conflict"}';
end $$;

create or replace function atum.matrix_agent_profiles_v2(p_owner uuid,p_origin uuid,p_input jsonb,p_run uuid)
returns jsonb language sql security definer set search_path=pg_catalog,pg_temp as $$
 select atum_private.agent_profiles(p_owner,p_origin,p_input,null,false,p_run);
$$;
create or replace function atum.cloud_controller_agent_profiles_v2(p_controller uuid,p_executor uuid,p_credential_digest text,p_input jsonb,p_run uuid)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum.assistants;begin
 a:=atum_private.cloud_controller_assistant(p_controller,p_executor,p_credential_digest);
 return atum_private.agent_profiles(a.owner_principal,a.principal,p_input,p_executor,true,p_run);
end $$;

-- Reviewed paid-delivery implementation. It is unreachable while the constrained
-- charging switch is false; enabling requires a later reviewed migration.
create or replace function atum_private.agent_management_confirm(p_owner uuid,p_proposal uuid)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare p atum_private.agent_management_proposals;o atum_private.agent_management_origins;
 a atum_private.agent_management_actions;t atum.assistants;h atum_private.agent_home_placements;
 effect_id uuid;locations jsonb;q jsonb;r jsonb;now_at timestamptz;
begin
 if not (select enabled from atum_private.agent_management_policy where singleton) then
  return '{"error":"unavailable"}';end if;
 perform pg_advisory_xact_lock(hashtextextended('matrix-agent-create:'||p_owner::text,146));
 perform 1 from atum_private.agent_hire_policy where singleton for share;
 select * into p from atum_private.agent_management_proposals where id=p_proposal and owner=p_owner and requester=p_owner for update;
 if not found then return '{"error":"missing"}';end if;
 now_at:=clock_timestamp();
 if p.state='consumed' then
  select * into a from atum_private.agent_management_actions where owner=p_owner and request_id=p.request_id;
  if found then return jsonb_build_object('status',a.state,'requestId',a.request_id);end if;
  if p.operation='propose_retire' then return jsonb_build_object('status','retired','target',p.intent->'target');end if;
  return '{"error":"conflict"}';end if;
 if p.state<>'pending' then return '{"error":"conflict"}';end if;
 if p.expires_at<=now_at then
  update atum_private.agent_management_proposals set state='expired' where id=p.id;
  return '{"error":"expired"}';end if;
 select * into o from atum_private.agent_management_origins where proposal_id=p.id and person=p_owner order by created_at limit 1;
 if not found or not exists(select 1 from atum.assistants s join atum.principals human_owner on human_owner.id=s.owner_principal
  where s.principal=o.agent and s.owner_principal=p_owner and s.is_default and s.status='active' and human_owner.state='active') then
  update atum_private.agent_management_proposals set state='void' where id=p.id;
  return '{"error":"denied"}';end if;
 if p.operation='propose_retire' then
  select * into t from atum.assistants where owner_principal=p_owner and principal=(p.intent->>'target')::uuid for update;
  if not found or t.is_default or t.status<>'active'
   or t.definition_revision<>(p.intent->>'expectedDefinitionRevision')::bigint
   or t.identity_revision<>(p.intent->>'expectedIdentityRevision')::bigint then
   update atum_private.agent_management_proposals set state='void' where id=p.id;
   return '{"error":"terms_changed"}';end if;
  select * into h from atum_private.agent_home_placements where owner_principal=p_owner and agent_principal=t.principal for update;
  now_at:=clock_timestamp();
  if p.expires_at<=now_at then
   update atum_private.agent_management_proposals set state='expired' where id=p.id;
   return '{"error":"expired"}';end if;
  begin
   perform atum.matrix_agent_retire(p_owner,t.id);
  if h.state='active' then
   select jsonb_agg(v) into locations from (
    select jsonb_build_object('kind','cloud') v
    union select jsonb_build_object('kind','mac','deviceServiceId',location_device_service_id)
      from atum_private.agent_home_readiness where home_id=h.home_id and location_kind='mac'
    union select jsonb_build_object('kind','mac','deviceServiceId',h.location_device_service_id) where h.location_kind='mac'
   ) inventory;
   perform atum.agent_home_erase(p_owner,t.principal,jsonb_build_object('erasureId',p.request_id,'homeId',h.home_id,
     'expectedPlacementRevision',h.placement_revision,'locations',locations));
  end if;
  -- Retirement/home erase may acquire further native locks. Validate after
  -- them too, rolling back their writes if the card expired while waiting.
  now_at:=clock_timestamp();
  if p.expires_at<=now_at then raise exception 'management_proposal_expired';end if;
  exception when raise_exception then
   if sqlerrm<>'management_proposal_expired' then raise;end if;
   update atum_private.agent_management_proposals set state='expired' where id=p.id;
   return '{"error":"expired"}';
  end;
  insert into atum_private.agent_management_log(owner,person,operation,target,request_id,before_value,after_value,confirmed_by,charged_micro_protons)
   values(p_owner,p_owner,'retire',t.principal,p.request_id,
    jsonb_build_object('definitionRevision',t.definition_revision,'identityRevision',t.identity_revision),
    '{"status":"retired"}',p_owner,0) returning id into effect_id;
  insert into atum_private.agent_management_origins(person,owner,agent,run_id,proposal_id,log_id)
   values(p_owner,p_owner,o.agent,o.run_id,p.id,effect_id);
  update atum_private.agent_management_proposals set state='consumed' where id=p.id;
  return jsonb_build_object('status','retired','target',t.principal);
 end if;
 if p.operation<>'create' or not (select charging_enabled from atum_private.agent_management_policy where singleton)
  then return '{"error":"unavailable"}';end if;
 q:=jsonb_build_object('amountMicroProtons',(select price_micro_protons from atum_private.agent_hire_policy where singleton),
  'periodDays',30,'policyVersion','0314/1','renews',true);
 if p.quote is distinct from q or not atum_private.valid_assistant_definition(p.intent->'definition')
  or atum_private.matrix_assistant_name_taken(p_owner,null,p.intent->>'displayName') then
  update atum_private.agent_management_proposals set state='void' where id=p.id;
  return '{"error":"terms_changed"}';end if;
 if not exists(select 1 from atum_private.agent_management_creates where owner=p_owner and request_id=p.request_id)
  and (select count(*) from atum_private.agent_management_creates where owner=p_owner
    and created_at>=date_trunc('day',now_at at time zone 'UTC') at time zone 'UTC')>=5 then
  return '{"error":"quota"}';end if;
 -- A short-balance begin raises, rolling back this whole subtransaction. The
 -- proposal remains pending and no authorisation or reservation is committed.
 begin
  r:=atum.matrix_agent_create_begin(p_owner,p.request_id,p.intent->>'displayName',true);
  now_at:=clock_timestamp();
  if p.expires_at<=now_at then raise exception 'management_proposal_expired';end if;
  insert into atum_private.agent_management_creates(owner,request_id,definition)
   values(p_owner,p.request_id,p.intent->'definition') on conflict do nothing;
  insert into atum_private.agent_management_actions(owner,request_id,proposal_id,quote,definition_digest,confirmed_by,confirmed_at,expires_at)
   values(p_owner,p.request_id,p.id,p.quote,encode(extensions.digest((p.intent->'definition')::text,'sha256'),'hex'),
    p_owner,now_at,now_at+interval '24 hours');
  update atum_private.agent_management_proposals set state='consumed' where id=p.id;
 exception when raise_exception then
  if sqlerrm='management_proposal_expired' then
   update atum_private.agent_management_proposals set state='expired' where id=p.id;
   return '{"error":"expired"}';end if;
  if sqlerrm='ledger_insufficient_protons' then return '{"error":"awaiting_funds"}';end if;raise;
 end;
 return jsonb_build_object('status','authorised','requestId',p.request_id,'creation',r);
end $$;

create or replace function atum.agent_management_create_finish(p_owner uuid,p_request uuid,p_issuer text,p_mas_user text,p_matrix_user text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
<<finish_action>>
declare c atum_private.agent_management_creates;r atum_private.matrix_agent_create_requests;
 action atum_private.agent_management_actions;final_action atum_private.agent_management_actions;a atum.assistants;result jsonb;charged bigint;charge ledger.operations;
 definition_hash text;free_create boolean;effect_id uuid;v_proposal_id uuid;now_at timestamptz:=clock_timestamp();
begin
 perform pg_advisory_xact_lock(hashtextextended('matrix-agent-create:'||p_owner::text,146));
 perform 1 from atum_private.agent_hire_policy where singleton for share;
 select * into action from atum_private.agent_management_actions where owner=p_owner and request_id=p_request for update;
 free_create:=not found;
 if not free_create then
  if action.state='finished' then
   return jsonb_build_object('status','finished','creation',atum_private.agent_management_pre_0446_finish(p_owner,p_request,p_issuer,p_mas_user,p_matrix_user));
  end if;
  if action.expires_at<=clock_timestamp() and action.state in ('authorised','awaiting_funds') then
   update atum_private.agent_management_actions set state='expired' where owner=p_owner and request_id=p_request;
   update atum_private.matrix_agent_create_requests set hire_confirmed=false where owner=p_owner and request=p_request and agent is null;
   return '{"error":"expired"}';end if;
  if action.state not in ('authorised','awaiting_funds') then return jsonb_build_object('error',action.state);end if;
  if not (select charging_enabled from atum_private.agent_management_policy where singleton) then return '{"error":"unavailable"}';end if;
 end if;
 select * into c from atum_private.agent_management_creates where owner=p_owner and request_id=p_request for update;
 if not found then return '{"error":"missing"}';end if;
 select * into r from atum_private.matrix_agent_create_requests where owner=p_owner and request=p_request for update;
 if free_create and r.hire_confirmed then return '{"error":"unavailable"}';end if;
 if free_create and r.agent is not null and exists(select 1 from atum_private.agent_management_log
   where owner=p_owner and request_id=p_request and operation='create') then
  return jsonb_build_object('status','finished','creation',atum_private.agent_management_pre_0446_finish(p_owner,p_request,p_issuer,p_mas_user,p_matrix_user));end if;
 begin
  definition_hash:=encode(extensions.digest(c.definition::text,'sha256'),'hex');
  if not free_create and (definition_hash<>action.definition_digest or action.quote is distinct from
   jsonb_build_object('amountMicroProtons',(select price_micro_protons from atum_private.agent_hire_policy where singleton),
    'periodDays',30,'policyVersion','0314/1','renews',true)) then raise exception 'management_terms_changed';end if;
  result:=atum_private.agent_management_pre_0446_finish(p_owner,p_request,p_issuer,p_mas_user,p_matrix_user);
  select s.* into a from atum.assistants s join atum_private.matrix_agent_create_requests q on q.agent=s.principal
   where q.owner=p_owner and q.request=p_request;
  if a.principal is null then raise exception 'management_terms_changed';end if;
  perform atum.matrix_write_agent_definition(p_owner,a.id,a.definition_revision,a.identity_revision,a.display_name,a.avatar,c.definition);
  select * into charge from ledger.operations where kind='agent_hire' and idempotency_key='seat-hire:'||p_owner::text||':'||p_request::text;
  charged:=case when found then (charge.result->>'amount')::bigint else 0 end;
  if free_create and charged<>0 or not free_create and charged not in (0,(action.quote->>'amountMicroProtons')::bigint)
   or charge.id is not null and (charge.principal is distinct from p_owner or charge.reference is distinct from 'agent-seat:'||a.id::text||':1')
   or encode(extensions.digest((select d.definition::text from atum_private.assistant_definitions d where assistant_id=a.id),'sha256'),'hex')<>definition_hash
   then raise exception 'management_terms_changed';end if;
  -- Keep all success writes in this savepoint. Native binding, definition,
  -- ledger and audit writes can wait on locks after the entry-time check.
  if not free_create then
   update atum_private.agent_management_actions set state='finished',agent_principal=a.principal,charged_micro_protons=charged
    where owner=p_owner and request_id=p_request;
  end if;
  insert into atum_private.agent_management_log(owner,person,operation,target,request_id,after_value,confirmed_by,charged_micro_protons)
   values(p_owner,p_owner,'create',a.principal,p_request,jsonb_build_object('definitionDigest',definition_hash),action.confirmed_by,charged) returning id into effect_id;
  insert into atum_private.agent_management_origins(person,owner,agent,run_id,request_id,log_id)
   select person,owner,agent,run_id,p_request,effect_id from atum_private.agent_management_origins
   where owner=p_owner and (request_id=p_request or proposal_id=action.proposal_id) order by created_at limit 1;
  if not free_create then
   select * into final_action from atum_private.agent_management_actions
    where owner=p_owner and request_id=p_request;
   now_at:=clock_timestamp();
   if final_action.expires_at<=now_at then raise exception 'management_action_expired';end if;
   if final_action.state is distinct from 'finished'
    or (to_jsonb(final_action)-array['state','agent_principal','charged_micro_protons']) is distinct from
       (to_jsonb(action)-array['state','agent_principal','charged_micro_protons'])
    or final_action.agent_principal is distinct from a.principal
    or final_action.charged_micro_protons is distinct from charged
    or final_action.definition_digest is distinct from
       (select encode(extensions.digest(definition::text,'sha256'),'hex')
        from atum_private.agent_management_creates where owner=p_owner and request_id=p_request)
    or final_action.quote is distinct from jsonb_build_object(
       'amountMicroProtons',(select price_micro_protons from atum_private.agent_hire_policy where singleton),
       'periodDays',30,'policyVersion','0314/1','renews',true)
    or not (select charging_enabled from atum_private.agent_management_policy where singleton)
    then raise exception 'management_terms_changed';end if;
  end if;
 exception when sqlstate 'PT409' then
  if sqlerrm='hire_required' and free_create then
   insert into atum_private.agent_management_proposals(owner,owner_kind,requester,visibility,operation,intent,quote,request_id,created_at,expires_at)
    values(p_owner,'person',p_owner,'requester','create',jsonb_build_object('displayName',r.display_name,'definition',c.definition),
     jsonb_build_object('amountMicroProtons',(select price_micro_protons from atum_private.agent_hire_policy where singleton),
      'periodDays',30,'policyVersion','0314/1','renews',true),p_request,now_at,now_at+interval '24 hours')
    on conflict(owner,request_id) do nothing;
   select id into v_proposal_id from atum_private.agent_management_proposals where owner=p_owner and request_id=p_request;
   insert into atum_private.agent_management_origins(person,owner,agent,run_id,proposal_id)
    select x.person,x.owner,x.agent,x.run_id,finish_action.v_proposal_id from atum_private.agent_management_origins x
    where owner=p_owner and request_id=p_request order by created_at limit 1;
   return jsonb_build_object('status','confirmation_required','proposalId',v_proposal_id);
  end if;raise;
 when raise_exception then
  if sqlerrm='ledger_insufficient_protons' and not free_create then
   update atum_private.agent_management_actions set state='awaiting_funds' where owner=p_owner and request_id=p_request;
   return '{"error":"awaiting_funds"}';
  elsif sqlerrm='management_action_expired' and not free_create then
   update atum_private.agent_management_actions set state='expired' where owner=p_owner and request_id=p_request;
   update atum_private.matrix_agent_create_requests set hire_confirmed=false where owner=p_owner and request=p_request and agent is null;
   return '{"error":"expired"}';
  elsif sqlerrm='management_terms_changed' and not free_create then
   update atum_private.agent_management_actions set state='terms_changed' where owner=p_owner and request_id=p_request;
   update atum_private.matrix_agent_create_requests set hire_confirmed=false where owner=p_owner and request=p_request and agent is null;
   return '{"error":"terms_changed"}';end if;raise;
 end;
 return jsonb_build_object('status','finished','creation',result);
end $$;
-- Serialize before choosing the boundary so concurrent confirmation cannot
-- attach an O1 action after a legacy-only check. No caller-controlled bypass.
create or replace function atum.matrix_agent_create_finish(p_owner uuid,p_request uuid,p_issuer text,p_mas_user text,p_matrix_user text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 perform pg_advisory_xact_lock(hashtextextended('matrix-agent-create:'||p_owner::text,146));
 if exists(select 1 from atum_private.agent_management_creates where owner=p_owner and request_id=p_request)
  or exists(select 1 from atum_private.agent_management_actions where owner=p_owner and request_id=p_request)
  or exists(select 1 from atum_private.agent_management_proposals where owner=p_owner and request_id=p_request and operation='create') then
  return atum.agent_management_create_finish(p_owner,p_request,p_issuer,p_mas_user,p_matrix_user);
 end if;
 return atum_private.agent_management_pre_0446_finish(p_owner,p_request,p_issuer,p_mas_user,p_matrix_user);
end $$;

revoke all on function atum_private.agent_management_immutable(),atum_private.agent_management_price_guard(),
 atum_private.agent_management_run(uuid,uuid,uuid,uuid),atum_private.agent_profiles(uuid,uuid,jsonb,uuid,boolean,uuid),
 atum_private.agent_management_confirm(uuid,uuid) from public,anon,authenticated,service_role;
revoke all on function atum.matrix_agent_profiles_v2(uuid,uuid,jsonb,uuid),
 atum.cloud_controller_agent_profiles_v2(uuid,uuid,text,jsonb,uuid),atum.agent_management_create_finish(uuid,uuid,text,text,text)
 from public,anon,authenticated;
grant execute on function atum.matrix_agent_profiles_v2(uuid,uuid,jsonb,uuid),
 atum.cloud_controller_agent_profiles_v2(uuid,uuid,text,jsonb,uuid),atum.agent_management_create_finish(uuid,uuid,text,text,text) to service_role;
create or replace function atum.agent_management_expire(p_limit integer default 100)
returns integer language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum_private.agent_management_actions;n integer:=0;
begin
 if p_limit is null or p_limit not between 1 and 1000 then raise exception 'matrix_invalid';end if;
 for a in select * from atum_private.agent_management_actions where state in ('authorised','awaiting_funds')
   and expires_at<=clock_timestamp() order by owner,request_id limit p_limit loop
  perform pg_advisory_xact_lock(hashtextextended('matrix-agent-create:'||a.owner::text,146));
  update atum_private.agent_management_actions set state='expired' where owner=a.owner and request_id=a.request_id
    and state in ('authorised','awaiting_funds') and expires_at<=clock_timestamp();
  if found then
   update atum_private.matrix_agent_create_requests set hire_confirmed=false where owner=a.owner and request=a.request_id and agent is null;
   n:=n+1;
  end if;
 end loop;
 update atum_private.agent_management_proposals set state='expired' where id in
  (select id from atum_private.agent_management_proposals where state='pending' and expires_at<=clock_timestamp() limit p_limit);
 return n;
end $$;
revoke all on function atum.agent_management_expire(integer) from public,anon,authenticated;
grant execute on function atum.agent_management_expire(integer) to service_role;

-- Target hosts fetch this at session creation alongside the canonical definition.
create or replace function atum.agent_management_definition_settings(p_owner uuid,p_agent uuid)
returns jsonb language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare a atum.assistants;overlay atum_private.agent_management_tools;
begin
 select * into a from atum.assistants where owner_principal=p_owner and principal=p_agent and status='active';
 if not found then raise exception 'matrix_denied';end if;
 select * into overlay from atum_private.agent_management_tools where assistant_id=a.id;
 return jsonb_build_object('tools',overlay.tools,'definitionRevision',a.definition_revision,'effective','next_session');
end $$;
revoke all on function atum.agent_management_definition_settings(uuid,uuid) from public,anon,authenticated;
grant execute on function atum.agent_management_definition_settings(uuid,uuid) to service_role;

commit;
