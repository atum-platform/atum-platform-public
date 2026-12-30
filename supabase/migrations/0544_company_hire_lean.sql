-- Hold -> host ready -> Marketplace settlement -> paid entitlement sync.
-- No publication, financial transport, capability registry or MAS poller.
begin;
-- Different request keys can resolve the same canonical purchase.
alter table atum_private.company_store_actions drop constraint company_store_actions_purchase_key;
create table atum_private.company_agent_listings (
 offer_id text primary key, offer_version text not null, definition_revision text not null,
 audience text not null check(audience='company'), live boolean not null default false,
 display_name text not null, definition jsonb not null check(atum_private.valid_assistant_definition(definition)),
 skills jsonb not null check(jsonb_typeof(skills)='object'), model text not null
);
alter table atum_private.company_agent_listings enable row level security;
revoke all on atum_private.company_agent_listings from public,anon,authenticated,service_role,ledger_service;
-- A distinct company listing; the existing personal listing cannot enable sales.
insert into atum_private.company_agent_listings
-- Immutable dark placeholder. Real publication belongs in a new 0545 migration.
select seed.offer_id,seed.offer_version,seed.definition_revision,'company',false,'Researcher',definition,
 skills-'atum-weekly-digest',definition->>'model_alias'
from atum_private.open_agent_listings cross join
 (values('05440000-0000-4000-8000-000000000001','1','L4_UNPUBLISHED'))
 seed(offer_id,offer_version,definition_revision) where id='open/agents/researcher';

create function atum.company_hire_begin(p_actor uuid,p_company uuid,p_offer text,p_request uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare h atum_private.company_agent_hires; l atum_private.company_agent_listings; c uuid; a uuid; w atum_private.company_workspaces;
begin
 perform atum.company_store_authorize(p_actor,p_company,true);
 if p_request is null or p_offer is null then raise exception 'matrix_invalid'; end if;
 perform pg_advisory_xact_lock(hashtextextended('company-offer:'||p_company||':'||p_offer,544));
 if not exists(select 1 from atum_private.company_hire_policy where enabled and company=p_company) then raise exception 'matrix_denied'; end if;
 select * into w from atum_private.company_workspaces where principal=p_company for share;
 select * into h from atum_private.company_agent_hires where company=p_company and (request=p_request or p_request=any(request_keys));
 if found and h.offer_id<>p_offer then raise exception 'matrix_conflict'; end if;
 select * into l from atum_private.company_agent_listings where offer_id=p_offer and audience='company' and live for share;
 if not found then raise exception 'matrix_denied'; end if;
 select ch.id into c from atum_private.company_channels ch join atum_private.company_channel_rooms cr
 on cr.company=ch.company and cr.channel=ch.id
 where ch.company=p_company and ch.state='active' and ch.visibility='public' and cr.room is not null
 order by ch.created_at,ch.id limit 1 for share of ch,cr;
 if c is null then raise exception 'matrix_denied'; end if;
 -- Missing Platform sync is not proof of nonpayment: settlement may already
 -- be committed (or in flight). Only a terminal, uncharged ledger release can
 -- retire preparation. Store audit receipts supply the canonical purchase key,
 -- so this needs no dependency on Marketplace's separately installed schema.
 -- Missing receipts/holds fail closed. ledger._open_hold serializes release
 -- with settlement, and a released hold can never subsequently settle.
 with abandoned as (
 update atum_private.company_agent_hires candidate set state='ended'
 where candidate.company=p_company and candidate.offer_id=p_offer and candidate.state='preparing' and candidate.purchase is null
 and candidate.created_at+interval '30 minutes'<=clock_timestamp()
 and (candidate.executor is null or (exists(select 1 from atum_private.company_store_actions a
  where a.company=candidate.company and a.agent=candidate.agent and a.purchase is not null)
 and not exists(select 1 from atum_private.company_store_actions a
  where a.company=candidate.company and a.agent=candidate.agent and (a.result is null or
   (a.purchase is not null and not exists(
    select 1 from ledger.operations o join ledger.holds held on held.opened_by=o.id
    where o.kind='hold' and o.idempotency_key='store:'||a.purchase::text||':hold'
    and held.principal=candidate.company and held.purpose='purchase'
    and held.state='released' and held.charged is null))))))
 returning candidate.agent
 ), stopped as (
 update atum_private.agent_runtime set desired='stopped',generation=generation+1
 where agent in (select agent from abandoned)
 )
 delete from atum_private.agent_runtime_credentials where agent in (select agent from abandoned);
 if exists(select 1 from atum_private.company_agent_hires where company=p_company
 and (request=p_request or p_request=any(request_keys)) and state='ended') then raise exception 'matrix_denied'; end if;
 -- The active-offer row serializes different idempotency keys before any hold.
 select * into h from atum_private.company_agent_hires where company=p_company and offer_id=p_offer
 and state<>'ended' for update;
 if not found then
  insert into atum.principals(kind,state) values('agent','active') returning id into a;
  insert into atum_private.company_agent_hires(company,request,username,agent,offer_id,offer_version,definition_revision,
    state,authority_generation,revision,definition,skills,model)
  values(p_company,p_request,'agent-'||substr(replace(gen_random_uuid()::text,'-',''),1,20),a,p_offer,l.offer_version,l.definition_revision,
    'preparing',w.generation,1,l.definition,l.skills,l.model) returning * into h;
  insert into atum_private.company_agent_admissions values(h.id,p_company,c,1,true);
 end if;
 update atum_private.company_agent_hires set request_keys=array_append(request_keys,p_request) where id=h.id and not p_request=any(request_keys);
 if exists(select 1 from atum.matrix_agents where principal=h.agent and owner=p_company) then
  return jsonb_build_object('state','bound','agentId',h.agent); end if;
 return jsonb_build_object('state','create','username',h.username,'displayName',l.display_name);
end $$;

create function atum.company_hire_bound(p_company uuid,p_request uuid,p_issuer text,p_mas_user text,p_matrix_user text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare h atum_private.company_agent_hires; w atum_private.company_workspaces; controller_id uuid; x uuid;
begin
 -- Shell uses the canonical request on retry. A second key may resolve the
 -- same username; resolve its sole active hire without creating another identity.
 select * into h from atum_private.company_agent_hires where company=p_company and (request=p_request or p_request=any(request_keys));
 if not found then raise exception 'matrix_denied'; end if;
 perform pg_advisory_xact_lock(hashtextextended('atum.answering:'||h.agent::text,0));
 select * into h from atum_private.company_agent_hires where id=h.id for update;
 select * into w from atum_private.company_workspaces where principal=p_company and retired_at is null for share;
 if not found or w.issuer is distinct from p_issuer or h.state<>'preparing'
 or h.created_at+interval '30 minutes'<=clock_timestamp()
 or not exists(select 1 from atum_private.company_hire_policy where enabled and company=p_company)
 or not exists(select 1 from atum.principals where id=p_company and state='active')
 or p_mas_user is null or p_mas_user !~ '^[A-Za-z0-9]{1,64}$'
 or p_matrix_user is null or p_matrix_user !~ '^@[!-9;-~]{1,255}:[!-~]{1,255}$' then raise exception 'matrix_denied'; end if;
 if h.executor is not null then
  if not exists(select 1 from atum.matrix_agents where principal=h.agent and owner=p_company and issuer=p_issuer and mas_user=p_mas_user and matrix_user=p_matrix_user)
  then raise exception 'matrix_conflict'; end if;
  return jsonb_build_object('agent',jsonb_build_object('id',h.agent),'agentId',h.agent); end if;
 perform pg_advisory_xact_lock(hashtextextended(jsonb_build_array(p_issuer,p_mas_user)::text,132));
 perform pg_advisory_xact_lock(hashtextextended('human-matrix-user:'||p_matrix_user,177));
 if exists(select 1 from atum.principal_identities where issuer=p_issuer and subject=p_mas_user)
 or exists(select 1 from atum_private.human_matrix_users where matrix_user=p_matrix_user or (issuer=p_issuer and mas_user=p_mas_user))
 or exists(select 1 from atum.matrix_agents where matrix_user=p_matrix_user or (issuer=p_issuer and mas_user=p_mas_user))
 or exists(select 1 from atum_private.company_channel_manager where matrix_user=p_matrix_user or (issuer=p_issuer and mas_user=p_mas_user))
 or exists(select 1 from atum_private.company_project_readers where matrix_user=p_matrix_user or (issuer=p_issuer and mas_user=p_mas_user)) then raise exception 'matrix_denied'; end if;
 select controller into controller_id from atum_private.cloud_enrollments where owner=p_company and kind='company_ai' and state='active' and trust='trusted' order by created_at limit 1;
 if controller_id is null then raise exception 'matrix_denied'; end if;
 insert into atum.matrix_agents(owner,principal,issuer,mas_user,matrix_user) values(p_company,h.agent,p_issuer,p_mas_user,p_matrix_user);
 delete from atum.assistants where owner_principal=p_company and principal=h.agent;
 update atum.matrix_agents set answering_mode='cloud',answering_mode_changed_at=clock_timestamp() where principal=h.agent;
 x:=gen_random_uuid();
 insert into atum.matrix_executors(id,owner,device,operation_id,state,agent,kind)
 values(x,p_company,'COMPANY_AGENT_'||x::text,gen_random_uuid(),'creating',h.agent,'company_agent');
 insert into atum_private.cloud_enrollments(owner,agent,kind,executor,controller,request_id,request_hash,disclosure_version,state)
 values(p_company,h.agent,'company_agent',x,controller_id,h.request,ledger._fingerprint(jsonb_build_array(p_company,h.agent,x,'company_agent')),1,'provisioning');
 insert into atum_private.cloud_lease_generations(agent,generation,selection_reason) values(h.agent,1,'only_eligible');
 insert into atum_private.agent_home_policies(agent_principal,owner_principal,fallback_order)
 values(h.agent,p_company,jsonb_build_array(jsonb_build_object('destination',atum_private.agent_home_location('cloud',null),'enabled',true)));
 insert into atum_private.agent_home_placements(home_id,owner_principal,agent_principal,location_kind,home_epoch,placement_revision,selected_generation,rollback_floor_generation)
 values(h.home,p_company,h.agent,'cloud',1,1,1,1);
 insert into atum_private.agent_home_checkpoints(checkpoint_id,home_id,owner_principal,agent_principal,generation,parent_generation,producing_home_epoch,expected_placement_revision,manifest_sha256,upload_verified,state,committed_at)
 values(gen_random_uuid(),h.home,p_company,h.agent,1,null,1,1,repeat('0',64),true,'genesis',clock_timestamp());
 update atum_private.company_agent_hires set executor=x where id=h.id;
 insert into atum_private.s2_company_turn_tariffs(agent,room,micro_protons)
 select h.agent,cr.room,0 from atum_private.company_agent_admissions ad join atum_private.company_channel_rooms cr on cr.company=ad.company and cr.channel=ad.channel where ad.hire=h.id;
 return jsonb_build_object('agent',jsonb_build_object('id',h.agent),'agentId',h.agent);
end $$;

create function atum.company_hire_host_ready(p_computer uuid,p_incarnation uuid,p_digest text,p_owner uuid,p_agent uuid,p_generation bigint) returns void
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b jsonb;
begin
 perform pg_advisory_xact_lock(hashtextextended('atum.answering:'||p_agent::text,0));
 b:=atum.agent_runtime_host_account(p_computer,p_incarnation,p_digest,p_owner,p_agent,p_generation);
 if b->>'companyRole' is distinct from 'company-agent' then raise exception 'matrix_denied'; end if;
 update atum_private.company_agent_hires set host_ready=jsonb_build_object('computer',p_computer,'incarnation',p_incarnation,'generation',p_generation)
 where agent=p_agent and company=p_owner and state='preparing' and created_at+interval '30 minutes'>clock_timestamp();
 if not found then raise exception 'matrix_denied'; end if;
end $$;

create function atum.company_hire_ready(p_company uuid,p_agent uuid) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare h atum_private.company_agent_hires; r atum_private.agent_runtime;
begin
 select * into h from atum_private.company_agent_hires where company=p_company and agent=p_agent;
 if not found then return null; end if;
 if h.host_ready is null then return false; end if;
 perform atum_private.company_agent_prepare_scope(p_agent,p_ignore_window := h.host_ready is not null);
 if not exists(select 1 from atum_private.company_hire_policy where company=p_company and enabled) then return false; end if;
 select * into r from atum_private.agent_runtime where agent=p_agent;
 return coalesce(r.owner=p_company and r.state='active' and r.desired='running' and h.host_ready is not null,false);
 exception when raise_exception then if sqlerrm='matrix_denied' then return false; end if; raise;
end $$;

create function atum.company_hire_sync(p_company uuid,p_agent uuid,p_purchase uuid,p_entitlement uuid,p_paid_through timestamptz,p_ended boolean) returns void
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare h atum_private.company_agent_hires;
begin
 perform pg_advisory_xact_lock(hashtextextended('atum.answering:'||p_agent::text,0));
 select * into h from atum_private.company_agent_hires where company=p_company and agent=p_agent for update;
 if not found then return; end if;
 if h.state='ended' then return; end if;
 if p_purchase is null or p_entitlement is null or p_paid_through is null or p_ended is null then raise exception 'matrix_invalid'; end if;
 -- A renewal has a new purchase but retains the same entitlement.
 if h.entitlement is not null and h.entitlement<>p_entitlement then raise exception 'matrix_conflict'; end if;
 if h.paid_through_at is not null and p_paid_through<h.paid_through_at and not p_ended then return; end if;
 -- Settlement is durable; runtime moves must not strand a paid hire.
 if not p_ended and h.state='preparing' and h.host_ready is null
 then raise exception 'matrix_denied'; end if;
 update atum_private.company_agent_hires set purchase=p_purchase,entitlement=p_entitlement,
 paid_through_at=case when p_ended then least(coalesce(paid_through_at,p_paid_through),p_paid_through) else p_paid_through end,
 state=case when p_ended then 'ended' else 'ready' end where id=h.id;
 -- Access remains independently fenced by company_agent_prepare_scope.
 if p_ended then
  update atum_private.agent_runtime set desired='stopped',generation=generation+1 where agent=p_agent;
  delete from atum_private.agent_runtime_credentials where agent=p_agent;
 end if;
end $$;

create function atum.company_hire_released(p_company uuid,p_agent uuid,p_purchase uuid) returns void
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 perform pg_advisory_xact_lock(hashtextextended('atum.answering:'||p_agent::text,0));
 if not exists(select 1 from ledger.operations o join ledger.holds h on h.opened_by=o.id
 where o.kind='hold' and o.idempotency_key='store:'||p_purchase::text||':hold'
 and h.principal=p_company and h.purpose='purchase' and h.state='released' and h.charged is null)
 then raise exception 'matrix_denied'; end if;
 update atum_private.company_agent_hires set state='ended'
 where company=p_company and agent=p_agent and state='preparing' and purchase is null;
 if found then
  update atum_private.agent_runtime set desired='stopped',generation=generation+1 where agent=p_agent;
  delete from atum_private.agent_runtime_credentials where agent=p_agent;
 end if;
end $$;
create function atum.company_hire_enabled(p_company uuid,p_agent uuid) returns boolean
language sql security definer set search_path=pg_catalog,pg_temp as $$
 select case when exists(select 1 from atum_private.company_agent_hires where company=p_company and agent=p_agent)
 then exists(select 1 from atum_private.company_hire_policy where company=p_company and enabled) else null end
$$;
revoke all on function atum.company_hire_released(uuid,uuid,uuid),atum.company_hire_enabled(uuid,uuid) from public,anon,authenticated,service_role;
grant execute on function atum.company_hire_released(uuid,uuid,uuid),atum.company_hire_enabled(uuid,uuid) to ledger_service;

create or replace function atum_private.company_store_target(p_company uuid,p_intent jsonb) returns uuid
language sql set search_path=pg_catalog,pg_temp as $$
 select h.agent from atum_private.company_agent_hires h
 join atum_private.company_agent_listings l on l.offer_id=h.offer_id and l.offer_version=h.offer_version and l.definition_revision=h.definition_revision
 where h.company=p_company and h.offer_id=p_intent->>'offerId' and (p_intent->>'offerVersion')::bigint in (l.offer_version::bigint*2-1,l.offer_version::bigint*2)
 and l.audience='company' and l.live and exists(select 1 from atum_private.company_hire_policy where enabled and company=p_company)
 -- A retained preparing hire must remain addressable for Store recovery.
 -- Runtime preparation/readiness still enforce their independent time fence.
 and h.state in ('ready','ending','preparing')
 and exists(select 1 from atum.matrix_agents m where m.principal=h.agent and m.owner=h.company)
 and (p_intent->'target' ? 'hire' or p_intent#>>'{target,agentId}'=h.agent::text)
$$;
create or replace function atum.company_store_runtime(p_actor uuid,p_company uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 perform atum.company_store_authorize(p_actor,p_company,false);
 return jsonb_build_object('kinds',case when exists(select 1 from atum_private.company_hire_policy where enabled and company=p_company)
 and exists(select 1 from atum_private.company_agent_listings where live and audience='company')
 and exists(select 1 from atum_private.company_channels ch join atum_private.company_channel_rooms cr on cr.company=ch.company and cr.channel=ch.id
 where ch.company=p_company and ch.state='active' and ch.visibility='public' and cr.room is not null)
 then '["agent"]'::jsonb else '[]'::jsonb end,
 'agents',coalesce((select jsonb_agg(jsonb_build_object('agentId',h.agent,'matrixUserId',(select matrix_user from atum.matrix_agents where principal=h.agent),'name',l.display_name,'avatar',null,'itemId','agent/researcher','state',h.state,'renewAt',to_char(h.paid_through_at at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS.MS"Z"')))
 from atum_private.company_agent_hires h join atum_private.company_agent_listings l on l.offer_id=h.offer_id
 where h.company=p_company and h.executor is not null and (h.state in ('ready','ending') or (h.state='preparing' and h.created_at+interval '30 minutes'>clock_timestamp()))),'[]'::jsonb));
end $$;
revoke all on function atum.company_hire_begin(uuid,uuid,text,uuid),atum.company_hire_bound(uuid,uuid,text,text,text),
 atum.company_hire_host_ready(uuid,uuid,text,uuid,uuid,bigint),atum.company_hire_ready(uuid,uuid),
 atum.company_hire_sync(uuid,uuid,uuid,uuid,timestamptz,boolean) from public,anon,authenticated,service_role,ledger_service;
grant execute on function atum.company_hire_begin(uuid,uuid,text,uuid),atum.company_hire_bound(uuid,uuid,text,text,text),
 atum.company_hire_host_ready(uuid,uuid,text,uuid,uuid,bigint) to service_role;
grant execute on function atum.company_hire_ready(uuid,uuid),atum.company_hire_sync(uuid,uuid,uuid,uuid,timestamptz,boolean) to ledger_service;
do $$ begin
 if exists(select 1 from pg_roles where rolname='atum_host_bridge') then
 grant execute on function atum.company_hire_host_ready(uuid,uuid,text,uuid,uuid,bigint) to atum_host_bridge;
 end if;
end $$;
-- Reuse the existing Matrix runtime pull; MAS bytes remain in Shell.
alter function atum.agent_runtime_matrix_session(text) rename to company_pre_0544_matrix_session;
revoke all on function atum.company_pre_0544_matrix_session(text) from public,anon,authenticated,service_role;
create function atum.agent_runtime_matrix_session(p_credential text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b jsonb; scope jsonb; result jsonb;
begin
 b:=atum.agent_runtime_credential_check(p_credential);
 if not exists(select 1 from atum_private.company_agent_hires where agent=(b->>'agent')::uuid) then
 return atum.company_pre_0544_matrix_session(p_credential); end if;
 if b->>'desired'<>'running' or b->>'state'<>'active' then raise exception 'runtime_stale'; end if;
 scope:=atum_private.company_agent_prepare_scope((b->>'agent')::uuid,false);
 select jsonb_build_object('companyRole','company-agent','owner',m.owner,'agent',m.principal,
 'masUser',m.mas_user,'deviceId','ATUM_HERMES_'||replace(m.principal::text,'-','')) into result
 from atum.matrix_agents m where m.owner=(b->>'owner')::uuid and m.principal=(b->>'agent')::uuid;
 if result is null then raise exception 'matrix_denied'; end if;
 return result;
end $$;
revoke all on function atum.agent_runtime_matrix_session(text) from public,anon,authenticated;
grant execute on function atum.agent_runtime_matrix_session(text) to service_role;
notify pgrst,'reload schema';
commit;
