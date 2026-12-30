-- Conditional fresh company placement. Existing history requires an exporter; never invent one.
begin;
create function atum_private.company_fresh_empty(p_company uuid,p_agent uuid) returns void
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare used boolean;
begin
 if not exists(select 1 from atum_private.company_ai_agents a join atum_private.cloud_enrollments e
 on e.agent=a.agent and e.owner=a.company and e.executor=a.executor
 join atum_private.company_workspaces w on w.principal=a.company
 where a.company=p_company and a.agent=p_agent and a.state='ready' and w.retired_at is null
 and e.kind='company_ai' and e.state='active' and e.trust='trusted') then raise exception 'company_fresh_denied'; end if;
 -- Includes terminal history: a fresh home must not silently discard even completed conversations.
 if exists(select 1 from atum_private.company_ai_runs where agent=p_agent)
 or exists(select 1 from atum_private.cloud_agent_home where agent_principal=p_agent)
 or exists(select 1 from atum_private.cloud_agent_home_history where agent_principal=p_agent)
 or exists(select 1 from atum_private.agent_home_checkpoints where agent_principal=p_agent and state<>'genesis')
 or exists(select 1 from atum_private.agent_home_placements where agent_principal=p_agent and selected_generation>1)

 or exists(select 1 from atum_private.cloud_agent_queue where agent_principal=p_agent)
 or exists(select 1 from atum_private.cloud_agent_outbox where agent_principal=p_agent)
 or exists(select 1 from atum.matrix_invocations where agent=p_agent)
 or exists(select 1 from atum_private.cloud_occurrences where agent=p_agent)
 then raise exception 'company_fresh_history_requires_export'; end if;
 if exists(select 1 from atum_private.company_ai_leases l join atum_private.company_ai_agents a
 on a.executor=l.executor where a.agent=p_agent and l.expires_at>clock_timestamp())

 or exists(select 1 from atum_private.matrix_executor_leases where agent=p_agent and expires_at>clock_timestamp())
 then raise exception 'company_fresh_busy'; end if;
 -- 0442 is held in production; inspect its native homes only when installed.
 if to_regclass('atum_private.company_agent_homes') is not null then
 execute 'select exists(select 1 from atum_private.company_agent_homes where agent=$1 and generation>0)' into used using p_agent;
 if used then raise exception 'company_fresh_history_requires_export'; end if;
 execute 'select exists(select 1 from atum_private.company_agent_home_leases l join atum_private.company_agent_homes h on h.home=l.home where h.agent=$1 and l.state=''held'' and l.expires_at>clock_timestamp())' into used using p_agent;
 if used then raise exception 'company_fresh_busy'; end if;
 end if;
end $$;
revoke all on function atum_private.company_fresh_empty(uuid,uuid) from public,anon,authenticated,service_role;

-- Read-only early refusal uses exactly the same eligibility/history/lease verdict.
create function atum.company_runtime_fresh_check(p_company uuid,p_agent uuid) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
begin
 perform atum_private.company_fresh_empty(p_company,p_agent);
 return jsonb_build_object('fresh',true);
end $$;
revoke all on function atum.company_runtime_fresh_check(uuid,uuid) from public,anon,authenticated;
grant execute on function atum.company_runtime_fresh_check(uuid,uuid) to service_role;

-- Caller first uses native configure and imports the genuine rate-limit preparation receipt.
create function atum.company_runtime_fresh_begin(p_company uuid,p_agent uuid,p_generation bigint) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.agent_runtime;
begin
 if not atum_private.agent_runtime_owner_serial(p_company) then raise exception 'company_fresh_denied'; end if;
 perform pg_advisory_xact_lock(hashtextextended('atum.answering:'||p_agent::text,0));
 select * into strict r from atum_private.agent_runtime where owner=p_company and agent=p_agent for update;
 if r.runtime<>'controller' or r.state<>'active' or r.manifest is not null then raise exception 'company_fresh_already_placed'; end if;
 if not exists(select 1 from atum_private.agent_runtime_hosts where computer=r.computer and incarnation=r.incarnation)
 then raise exception 'runtime_host_denied'; end if;
 perform atum_private.company_fresh_empty(p_company,p_agent);
 return atum.agent_runtime_begin(p_company,p_agent,p_generation,'hermes',r.computer);
end $$;

create function atum.company_runtime_fresh_finish(p_company uuid,p_agent uuid,p_generation bigint,p_handover uuid,p_fence jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.agent_runtime; manifest jsonb;
begin
 if not atum_private.agent_runtime_owner_serial(p_company) then raise exception 'company_fresh_denied'; end if;
 perform pg_advisory_xact_lock(hashtextextended('atum.answering:'||p_agent::text,0));
 select * into strict r from atum_private.agent_runtime where owner=p_company and agent=p_agent for update;
 if r.runtime<>'controller' or r.target_runtime is distinct from 'hermes' or r.manifest is not null then raise exception 'company_fresh_already_placed'; end if;
 perform atum_private.company_fresh_empty(p_company,p_agent);
 -- Actual stop/revoke/empty-directory evidence belongs to the trusted operator, never fabricated in SQL.
 if coalesce(p_fence->>'evidenceId','')='' or p_fence->>'freshHomeVerified' is distinct from 'true'
 or p_fence->>'legacyHomeEmptyVerified' is distinct from 'true'
 or p_fence->>'oldMasSessionRevokeReadbackVerified' is distinct from 'true'
 then raise exception 'company_fresh_evidence_required'; end if;
 manifest:=jsonb_build_object('version',1,'roomFrontiers','[]'::jsonb,'acceptedUnanswered','[]'::jsonb,
 'deliveryObligations','[]'::jsonb,'schedules','[]'::jsonb,'syncToken',null,'homeGeneration',0,
 'senderId',r.credential_binding,'matrixDeviceId',null,'placementMode','fresh','exported',false,
 'receipt','fresh, nothing exported');
 return atum.agent_runtime_finish(p_company,p_agent,p_generation,p_handover,manifest,p_fence);
end $$;
revoke all on function atum.company_runtime_fresh_begin(uuid,uuid,bigint),
 atum.company_runtime_fresh_finish(uuid,uuid,bigint,uuid,jsonb) from public,anon,authenticated;
grant execute on function atum.company_runtime_fresh_begin(uuid,uuid,bigint),
 atum.company_runtime_fresh_finish(uuid,uuid,bigint,uuid,jsonb) to service_role;

-- Company /1 uses its own lease/custody, not matrix_executor_begin. Cover that native entry point
-- plus /2 home and dispatch. Serialize BEFORE reading the runtime so begin cannot race a writer.
do $$ declare f record; body text; changed text; begin
 for f in select p.oid from pg_proc p join pg_namespace n on n.oid=p.pronamespace
 where n.nspname='atum' and p.proname in ('company_ai_controller','company_ai_invocation','company_ai_intake','company_agent_home','company_agent_native_dispatch') loop
 body:=pg_get_functiondef(f.oid);
 changed:=regexp_replace(body,'(?in)^begin[ \t]*$', $guard$begin
 perform pg_advisory_xact_lock_shared(hashtextextended('atum.answering:'||fence_executor.agent::text,0))
 from atum.matrix_executors fence_executor where fence_executor.id=p_executor;
 if exists(select 1 from atum.matrix_executors fence_executor join atum_private.agent_runtime fence_runtime on fence_runtime.agent=fence_executor.agent
 where fence_executor.id=p_executor and (fence_runtime.runtime='hermes' or fence_runtime.state='moving' or fence_runtime.desired<>'running'))
 then raise exception 'runtime_fenced' using errcode='55000'; end if;
 $guard$);
 if changed=body then raise exception '0532 company fence predecessor drift'; end if;
 if (select proname from pg_proc where oid=f.oid)='company_ai_intake' then
 changed:=replace(changed,'fence_executor.id=p_executor','fence_executor.id=(p_input->>''executorId'')::uuid');
 end if;
 execute changed;
 end loop;
end $$;
notify pgrst,'reload schema';
commit;
