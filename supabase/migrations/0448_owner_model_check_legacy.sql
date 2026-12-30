-- O0 follow-up: retain the depended-on 0443 body for exact rollback.
-- Matches the private predecessor convention used by 0444 native dispatch.
begin;
do $$
begin
 if md5((select prosrc from pg_proc where oid=to_regprocedure('atum.owner_model_check()')))
   is distinct from '15be20106e0d1534e2e63b2467cd6feb' then
   raise exception '0448 owner_model_check predecessor drift';
 end if;
end $$;
alter function atum.owner_model_check() set schema atum_private;
alter function atum_private.owner_model_check() rename to owner_model_check_pre_0448;
revoke all on function atum_private.owner_model_check_pre_0448()
 from public,anon,authenticated,service_role;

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
 where s.status='active' and s.owner_principal is not null
 group by s.owner_principal having count(*) filter(where s.is_default)<>1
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
 select 'I_LEGACY_ASSISTANT','info',a.owner_principal,a.principal from atum.assistants a
 where a.status='active' and a.owner_principal is null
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

revoke all on function atum.owner_model_check() from public,anon,authenticated;
grant execute on function atum.owner_model_check() to service_role;
commit;
