-- O0: additive operator read-model. No existing authority or money function changes.
begin;
create view atum_private.owner_model_owners as
select id owner, case kind when 'human' then 'person' else 'company' end owner_kind,
 state principal_state from atum.principals where kind in ('human','organization');

create view atum_private.owner_model_registry as
select owner_principal owner, principal agent, 'assistant'::text registry_source,
 case when is_default then 'main' else 'agent' end agent_role,
 status registry_state, status='active' registry_runnable, null::uuid member,
 null::uuid membership_incarnation from atum.assistants where principal is not null
union all
select company,agent,'company_ai','main',state,enabled,null::uuid,null::uuid
 from atum_private.company_ai_agents
union all
select j.company,j.agent,'private_pair','private',p.state,
 p.state in ('preparing','ready') and m.state='active'
 and m.admission_epoch=p.membership_epoch,
 p.member,p.membership_incarnation
 from atum_private.company_private_cos_pairs p
 join atum_private.company_private_cos_identity_jobs j using(membership_incarnation)
 join atum_private.company_memberships m on m.company=p.company and m.member=p.member;

-- A small dynamic reader keeps the view independent of the held native-home tables.
create function atum_private.owner_model_audience_homes(p_agent uuid) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare result jsonb;
begin
 if to_regclass('atum_private.company_agent_audiences') is null then return '[]'::jsonb; end if;
 execute $q$select coalesce(jsonb_agg(jsonb_build_object('home',a.home,'audience',a.audience_partition,
 'disclosureEpoch',a.disclosure_epoch,'generation',h.generation,'leaseEpoch',l.epoch,'leaseState',l.state)),'[]'::jsonb)
 from atum_private.company_agent_audiences a left join atum_private.company_agent_homes h on h.home=a.home
 left join atum_private.company_agent_home_leases l on l.home=a.home where a.agent=$1$q$ into result using p_agent;
 return result;
end $$;
revoke all on function atum_private.owner_model_audience_homes(uuid) from public,anon,authenticated;
grant execute on function atum_private.owner_model_audience_homes(uuid) to service_role;

create view atum_private.owner_model_agents as
select m.owner,m.principal agent,o.owner_kind,p.state principal_state,
 true identity_bound,(select state from atum_private.company_private_cos_identity_jobs j where j.agent=m.principal) identity_job_state,r.registry_source,r.agent_role,r.registry_state,
 coalesce(r.registry_runnable,false) registry_runnable,r.member,r.membership_incarnation,
 coalesce((select jsonb_agg(jsonb_build_object('kind',e.kind,'state',e.state,
 'executorState',x.state)) from atum_private.cloud_enrollments e
 join atum.matrix_executors x on x.id=e.executor where e.agent=m.principal),'[]'::jsonb) enrollments,
 coalesce((select jsonb_agg(jsonb_build_object('home',h.home_id,'epoch',h.home_epoch,
 'generation',h.selected_generation)) from atum_private.agent_home_placements h
 where h.agent_principal=m.principal),'[]'::jsonb) || atum_private.owner_model_audience_homes(m.principal) homes,
 (select count(*) from atum.cloud_admission_reservations a where a.agent=m.principal and a.state='open') open_runs
from atum.matrix_agents m join atum.principals p on p.id=m.principal
left join atum_private.owner_model_owners o on o.owner=m.owner
left join atum_private.owner_model_registry r on r.agent=m.principal
where m.app_id is null and p.kind='agent';

create function atum.owner_model_check()
returns table(rule_code text,severity text,owner_principal uuid,agent_principal uuid)
language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
begin
 -- STABLE fixes one snapshot for the complete read. Caller must use the documented
 -- read-only REPEATABLE READ transaction; the daily runner sets it before calling.
 return query
 select 'V1','error',a.owner,a.agent from atum_private.owner_model_agents a where a.owner_kind is null
 union all
 select 'V2','error',m.owner,m.principal from atum.matrix_agents m
 join atum.principals p on p.id=m.principal
 where m.app_id is null and p.kind='agent' and p.state='active'
 and (exists(select 1 from atum_private.owner_model_registry r where r.agent=m.principal and r.registry_runnable)
   or exists(select 1 from atum_private.cloud_enrollments e where e.agent=m.principal and e.state='active'))
 and (select count(*) from atum_private.owner_model_registry r where r.agent=m.principal and r.registry_runnable)<>1
 union all
 select 'V3','error',a.owner,a.agent from atum_private.owner_model_agents a
 where (a.registry_source='assistant' and a.owner_kind is distinct from 'person')
 or (a.registry_source in ('company_ai','private_pair') and a.owner_kind is distinct from 'company')
 union all
 select 'V3','error',p.company,j.agent from atum_private.company_private_cos_pairs p
 left join atum_private.company_private_cos_identity_jobs j using(membership_incarnation)
 join atum_private.company_memberships m on m.company=p.company and m.member=p.member
 where (p.state in ('preparing','ready') and (m.state<>'active' or m.admission_epoch<>p.membership_epoch))
 or (p.state='purged' and not exists(select 1 from atum_private.company_private_cos_purge_receipts z
 where z.membership_incarnation=p.membership_incarnation))
 union all
 select 'V4','error',s.owner_principal,null::uuid from atum.assistants s
 where s.status='active' group by s.owner_principal having count(*) filter(where s.is_default)<>1
 union all
 select 'V5','error',h.owner_principal,h.agent_principal from atum_private.agent_home_placements h
 where not exists(select 1 from atum.matrix_agents m where m.owner=h.owner_principal and m.principal=h.agent_principal)
 union all
 select 'V5','error',e.owner,e.agent from atum_private.cloud_enrollments e where e.agent is not null
 and e.state not in ('revoked','revoking') and (not exists(select 1 from atum.matrix_agents m where m.owner=e.owner and m.principal=e.agent)
 or not exists(select 1 from atum_private.owner_model_registry r where r.agent=e.agent
 and e.kind=case r.registry_source when 'assistant' then 'cloud' when 'company_ai' then 'company_ai' else 'company_private_cos' end))
 union all
 select 'V6','error',a.owner,a.agent from atum.cloud_admission_reservations a
 left join atum.principals p on p.id=a.owner left join ledger.holds h on h.id=a.wallet_hold
 where not exists(select 1 from atum.matrix_agents m where m.owner=a.owner and m.principal=a.agent)
 or (a.funding='wallet' and (p.kind<>'human' or h.principal is distinct from a.owner))
 or (a.funding='company_wallet' and (p.kind<>'organization' or h.principal is distinct from a.owner
 or not exists(select 1 from atum_private.company_funding_reservations f
 join atum_private.company_ai_runs r on r.task=f.task
 where f.id=a.company_funding_reservation and f.cloud_admission_reservation=a.id
 and f.company=a.owner and r.company=a.owner and r.agent=a.agent
 and r.task=a.company_task and f.requester=r.requester and f.hold=a.wallet_hold)))
 union all
 select 'V6','error',g.owner,g.agent from atum_private.cloud_model_grants g
 left join atum.cloud_admission_reservations a on a.id=g.reservation
 left join atum.matrix_executors e on e.id=g.executor
 left join atum_private.cloud_enrollments n on n.id=g.enrollment
 left join atum_private.company_funding_reservations f on f.id=g.company_funding_reservation
 left join atum_private.company_ai_runs r on r.task=g.company_task
 where g.owner is distinct from a.owner or g.agent is distinct from a.agent
 or g.funding is distinct from a.funding
 or e.owner is distinct from g.owner or e.agent is distinct from g.agent
 or n.owner is distinct from g.owner or n.agent is distinct from g.agent
 or n.executor is distinct from g.executor or n.controller is distinct from g.controller
 or g.company_task is distinct from a.company_task
 or g.company_funding_reservation is distinct from a.company_funding_reservation
 or (g.funding='company_wallet' and (
 f.task is distinct from g.company_task or f.cloud_admission_reservation is distinct from g.reservation
 or f.company is distinct from g.owner or f.agent is distinct from g.agent
 or f.hold is distinct from a.wallet_hold or f.requester is distinct from r.requester
 or r.company is distinct from g.owner or r.agent is distinct from g.agent
 or r.reservation is distinct from f.id or r.invocation_fence is distinct from g.invocation))
 union all
 select 'V7','error',s.owner,a.principal from atum_private.agent_hire_seats s
 join atum.assistants a on a.id=s.assistant_id join atum.principals p on p.id=s.owner
 where p.kind<>'human' or a.owner_principal<>s.owner
 union all
 select 'V7','error',o.principal,null::uuid from ledger.operations o join atum.principals p on p.id=o.principal
 where p.kind='organization' and o.kind like 'agent_hire%'
 union all
 select 'V8','error',c.principal,null::uuid from ledger.allowance_claims c join atum.principals p on p.id=c.principal where p.kind<>'human'
 union all
 select 'V8','error',c.company,null::uuid from ledger.company_starter_claims c join atum.principals p on p.id=c.company where p.kind<>'organization'
 union all
 select 'V9','error',s.owner,s.agent from atum_private.agent_sweep_state s
 join atum.matrix_agents m on m.principal=s.agent join atum.principals p on p.id=m.owner where p.kind='organization'
 union all
 select 'V9','error',m.owner,s.agent from (
 select agent from atum_private.agent_routine_seeds union all
 select agent from atum_private.agent_routines union all
 select agent from atum_private.agent_jobs union all
 select agent from atum_private.matrix_model_destination_state) s
 join atum.matrix_agents m on m.principal=s.agent join atum.principals p on p.id=m.owner where p.kind='organization'
 union all
 select 'V14','error',case when p.kind in ('human','organization') then p.id else m.owner end,
 case when p.kind='agent' then p.id else null::uuid end
 from atum.principals p left join atum.matrix_agents m on m.principal=p.id
 where atum_private.alias_principal_live(p) and not exists(select 1 from atum_private.aliases a where a.principal=p.id and a.state='assigned')
 union all
 select 'V12','error',a.owner,a.agent from atum.cloud_admission_reservations a
 join ledger.holds h on h.id=a.wallet_hold where h.state='open' and a.expires_at<now()-interval '1 hour'
 union all
 select 'I_RETIRED_ASSISTANT','info',a.owner_principal,a.principal from atum.assistants a
 join atum.principals p on p.id=a.principal where a.status='retired' and p.state='active'
 union all
 select 'I_UNBOUND_PRINCIPAL','info',null::uuid,p.id from atum.principals p where p.kind='agent' and p.state='active'
 and not exists(select 1 from atum.matrix_agents m where m.principal=p.id)
 and not exists(select 1 from atum_private.company_private_cos_identity_jobs j where j.agent=p.id)
 and not exists(select 1 from atum_private.company_ai_identity_jobs j where j.agent=p.id);
 -- Optional capabilities are discovered by objects, never migration version strings.
 if to_regclass('atum_private.company_agent_audiences') is not null then
 return query execute $q$select 'V5'::text,'error'::text,a.company,a.agent
 from atum_private.company_agent_audiences a join atum_private.company_agent_homes h on h.home=a.home
 where h.company<>a.company or h.agent<>a.agent or h.audience_partition<>a.audience_partition
 or h.disclosure_epoch<>a.disclosure_epoch
 or not exists(select 1 from atum.matrix_agents m where m.owner=a.company and m.principal=a.agent)
 or (a.membership_incarnation is not null and not exists(select 1 from atum_private.company_private_cos_identity_jobs j
 where j.membership_incarnation=a.membership_incarnation and j.agent=a.agent))$q$;
 return query execute $q$select 'V5'::text,'error'::text,a.company,a.agent
 from atum_private.company_agent_audiences a join atum_private.company_agent_home_leases l on l.home=a.home
 left join atum_private.company_private_cos_pairs p on p.membership_incarnation=a.membership_incarnation
 where l.state='held' and (p.state in ('retired','purged') or not exists(
 select 1 from atum_private.owner_model_registry r where r.agent=a.agent and r.registry_runnable))$q$;
 end if;
 if to_regclass('atum_private.apple_transactions') is not null
 and to_regclass('atum_private.apple_sandbox_allowlist') is not null
 and to_regprocedure('ledger.grant_apple_sandbox(uuid,bigint,text,text)') is not null then
 return query execute $q$select 'V15'::text,'error'::text,o.principal,null::uuid
 from ledger.operations o left join atum.principals p on p.id=o.principal
 where o.reference ~ '^apple-(production|sandbox)(-bonus)?:'
 and (p.kind is distinct from 'human' or not exists(select 1 from atum_private.apple_transactions t
 where t.owner=o.principal and t.environment='production'
 and ((t.paid_operation=o.id and o.kind='topup' and o.reference='apple-production:'||t.transaction_id)
 or (t.bonus_operation=o.id and o.kind='grant_promo' and o.reference='apple-production:'||t.transaction_id)))
 and not exists(select 1 from atum_private.apple_transactions t
 where t.owner=o.principal and t.environment='sandbox'
 and to_jsonb(t)->>'sandbox_operation'=o.id::text and o.kind='grant_promo'
 and o.reference='apple-sandbox:'||t.transaction_id))$q$;
 end if;
end $$;

create table atum_private.owner_model_check_runs(
 id uuid primary key default gen_random_uuid(),checked_at timestamptz not null default now(),
 violations integer not null,information integer not null);
create table atum_private.owner_model_check_results(
 run uuid not null references atum_private.owner_model_check_runs(id) on delete cascade,
 rule_code text not null,severity text not null,owner_principal uuid,agent_principal uuid);
alter table atum_private.owner_model_check_runs enable row level security;
alter table atum_private.owner_model_check_results enable row level security;
create function atum_private.owner_model_check_record() returns uuid
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_run uuid:=gen_random_uuid();v_errors integer;v_info integer;
begin
 insert into atum_private.owner_model_check_runs(id,violations,information) values(v_run,0,0);
 insert into atum_private.owner_model_check_results select v_run,c.* from atum.owner_model_check() c;
 select count(*) filter(where severity<>'info'),count(*) filter(where severity='info') into v_errors,v_info
 from atum_private.owner_model_check_results where run=v_run;
 update atum_private.owner_model_check_runs set violations=v_errors,information=v_info where id=v_run;
 delete from atum_private.owner_model_check_runs where checked_at<now()-interval '90 days';
 return v_run;
end $$;
-- Counts only: existing monitor can alert without access to any private pair.
create function atum.owner_model_health() returns jsonb
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
 select jsonb_build_object('profile','atum.owner-model-health/1','violations',violations,
 'stale',checked_at<now()-interval '26 hours') from atum_private.owner_model_check_runs order by checked_at desc limit 1
$$;
revoke all on atum_private.owner_model_owners,atum_private.owner_model_registry,atum_private.owner_model_agents,
 atum_private.owner_model_check_runs,atum_private.owner_model_check_results from public,anon,authenticated;
grant select on atum_private.owner_model_owners,atum_private.owner_model_registry,atum_private.owner_model_agents,
 atum_private.owner_model_check_runs,atum_private.owner_model_check_results to service_role;
revoke all on function atum.owner_model_check(),atum_private.owner_model_check_record(),atum.owner_model_health() from public,anon,authenticated;
grant execute on function atum.owner_model_check(),atum_private.owner_model_check_record(),atum.owner_model_health() to service_role;
grant execute on function atum.owner_model_health() to ledger_monitor;
select cron.schedule('atum-owner-model-daily','17 2 * * *',
 -- Set before the SELECT: statement_timeout starts at the command boundary,
 -- so setting it inside the function would not bound that function's scan.
 -- Errors abort the transaction, retaining the previous health timestamp.
 'begin isolation level repeatable read; set local statement_timeout=''2min''; set local lock_timeout=''5s''; select atum_private.owner_model_check_record(); commit;');
commit;
