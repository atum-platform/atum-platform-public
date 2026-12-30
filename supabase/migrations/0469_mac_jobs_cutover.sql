-- MAC-JOBS-NATIVE-CONVERSION: extend native runtime, arm and occurrence authority.
-- No wallet/admission writer is replaced. Service-only coordinator RPCs; no owner route.
begin;
set local lock_timeout='10s';
do $$ begin
 if (select md5(prosrc) from pg_proc where oid='atum_private.agent_job_arm_reconcile(text)'::regprocedure) is distinct from '6a00e58b1673381d507646afca0c261c' then raise exception '0469 predecessor mismatch: atum_private.agent_job_arm_reconcile(text)'; end if;
 if (select md5(prosrc) from pg_proc where oid='atum_private.mac_job_publication_expire(integer)'::regprocedure) is distinct from 'b2e18a308bcf25692fd0c8663ef8a7e3' then raise exception '0469 predecessor mismatch: atum_private.mac_job_publication_expire(integer)'; end if;
end $$;
alter table atum_private.agent_runtime
 add column mac_jobs_generation bigint not null default 0 check(mac_jobs_generation between 0 and 9007199254740990),
 add column mac_jobs_closed boolean not null default false,
 add column mac_jobs_export jsonb;
alter table atum_private.cloud_occurrences add column mac_expiry_receipt uuid;

-- Every admission edge takes the same owner lock BEFORE reading the fence. Final
-- export closes publication writes too. Terminal settlement remains live while draining.
create function atum_private.mac_jobs_write_guard() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.agent_runtime; v_agent uuid; v_owner uuid;
begin
 if tg_table_name='agent_home_publication_outbox' then
  if new.operation_kind<>'job' then return new; end if;
  select agent,owner into v_agent,v_owner from atum_private.cloud_occurrences where id=new.operation_id;
 else v_agent:=new.agent; v_owner:=new.owner; end if;
 if tg_table_name='cloud_occurrences' and not exists(select 1 from atum_private.agent_jobs
  where agent=v_agent and job_id=to_jsonb(new)->>'schedule_id') then return new; end if;
 perform atum_private.cloud_owner_serial(v_owner);
 select * into r from atum_private.agent_runtime where agent=v_agent;
 if r.mac_jobs_export is not null then raise exception 'mac_jobs_export_frozen' using errcode='55000'; end if;
 if r.mac_jobs_closed and
  (tg_table_name='agent_job_arms' and to_jsonb(new)->>'state' in ('armed','claimed')
   or tg_table_name='cloud_occurrences' and (tg_op='INSERT' or to_jsonb(new)->>'state'='claimed')) then
  raise exception 'mac_jobs_fenced' using errcode='55000';
 end if;
 return new;
end $$;
create trigger mac_jobs_arm_guard before insert or update on atum_private.agent_job_arms
 for each row execute function atum_private.mac_jobs_write_guard();
create trigger mac_jobs_occurrence_guard before insert or update on atum_private.cloud_occurrences
 for each row execute function atum_private.mac_jobs_write_guard();
create trigger mac_jobs_projection_guard before insert or update on atum_private.agent_jobs
 for each row execute function atum_private.mac_jobs_write_guard();
create trigger mac_jobs_publication_guard before insert or update on atum_private.agent_home_publication_outbox
 for each row execute function atum_private.mac_jobs_write_guard();

alter function atum_private.agent_job_arm_reconcile(text) rename to agent_job_arm_reconcile_pre_0469;
create function atum_private.agent_job_arm_reconcile(p_job text) returns void
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare j atum_private.agent_jobs;
begin
 select * into j from atum_private.agent_jobs where job_id=p_job;
 if not found then return; end if;
 perform atum_private.cloud_owner_serial(j.owner);
 if exists(select 1 from atum_private.agent_runtime where agent=j.agent and mac_jobs_closed) then return; end if;
 perform atum_private.agent_job_arm_reconcile_pre_0469(p_job);
end $$;

create function atum.mac_jobs_cutover_fence(p_owner uuid,p_agent uuid,p_generation bigint,p_closed boolean)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.agent_runtime;
begin
 if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
 select * into r from atum_private.agent_runtime where agent=p_agent and owner=p_owner for update;
 if not found then raise exception 'runtime_unregistered'; end if;
 if p_closed is null or p_generation is distinct from r.mac_jobs_generation then raise exception 'runtime_stale'; end if;
 if p_closed<>r.mac_jobs_closed then
  if not p_closed and (r.runtime<>'controller' or r.state<>'active' or r.desired<>'running') then raise exception 'runtime_stale'; end if;
  if not p_closed and r.mac_jobs_export is null then raise exception 'mac_jobs_not_drained'; end if;
  update atum_private.agent_runtime set mac_jobs_closed=p_closed,
   mac_jobs_generation=mac_jobs_generation+1,mac_jobs_export=null where agent=p_agent returning * into r;
 end if;
 -- Only never-claimed arms can be cancelled automatically. Claimed work must be
 -- completed by its original authority; no timeout is evidence it never ran.
 if p_closed then
  update atum_private.agent_job_arms set state='cancelled',updated_at=clock_timestamp()
   where agent=p_agent and (state='armed' or state='fired' and occurrence is null and terminal_outcome='daily_cap');
 elsif r.mac_jobs_generation<>p_generation then
  -- Reverse is only allowed after verified terminal drain. Fresh generations
  -- fence old claimed arm identities; occurrence uniqueness fences fired slots.
  update atum_private.agent_jobs j set execution_generation=greatest(j.execution_generation,
   coalesce((select max(a.execution_generation) from atum_private.agent_job_arms a where a.agent=p_agent),0))+1
   where j.agent=p_agent and j.execution_generation>0;
  perform atum_private.agent_job_arm_reconcile(job_id) from atum_private.agent_jobs where agent=p_agent and deleted_at is null;
 end if;
 return jsonb_build_object('generation',r.mac_jobs_generation,'closed',r.mac_jobs_closed);
end $$;

create or replace function atum_private.mac_job_publication_expire(p_limit integer default 100) returns integer language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare candidate record; v_count integer:=0; v_now timestamptz:=clock_timestamp();
begin
  if p_limit is null or p_limit not between 1 and 1000 then
    perform atum_private.cloud_fail('cloud_invalid');
  end if;
  for candidate in
    select occurrence.id
    from atum_private.cloud_occurrences occurrence
    join atum.matrix_executors executor on executor.id=occurrence.executor and executor.kind='local'
    join atum_private.cloud_invocation_outcomes settlement on settlement.invocation=occurrence.id
      and settlement.outcome='answered' and settlement.settled_at<=v_now-interval '25 hours'
    where occurrence.kind='scheduled'
      and occurrence.placement_authority is not null
      and occurrence.state='completed' and occurrence.outcome='answered'
      and occurrence.published_event is null and occurrence.expires_at<=v_now
      -- Never rewrite a typed receipt (0353 stores it once; a different one conflicts).
      and occurrence.outcome_stage is null
      and occurrence.delivery_disposition is distinct from 'silent'
      -- Native sweeps already stage this outbox before completion. Keep the same
      -- exclusion for any future scheduled producer that adopts that atomic model.
      and not exists(select 1 from atum_private.agent_home_publication_outbox publication
        where publication.operation_kind='job' and publication.operation_id=occurrence.id)
    order by occurrence.expires_at,occurrence.id
    limit p_limit for update of occurrence skip locked
  loop
    -- Preserve the original compute settlement time and financial settlement. The
    -- uncertainty is about delivery, not whether the completed work consumed funds.
    update atum_private.cloud_invocation_outcomes
      set outcome='uncertain'
      where invocation=candidate.id and outcome='answered';
    update atum_private.cloud_occurrences set
      mac_expiry_receipt=coalesce(mac_expiry_receipt,gen_random_uuid()),outcome='uncertain',outcome_stage='delivery',outcome_code='delivery_failed',
      outcome_retryable=false,outcome_disposition='uncertain',sweep_failure_code=null,
      updated_at=v_now
      where id=candidate.id and state='completed' and outcome='answered'
        and published_event is null and outcome_stage is null;
    if found then v_count:=v_count+1; end if;
  end loop;
  return v_count;
end $fn$;
-- STABLE gives every subquery the same command snapshot. A digest identifies the
-- complete bytes, not merely a maximum revision that could miss progress changes.
create function atum_private.mac_jobs_manifest(p_owner uuid,p_agent uuid,p_generation bigint)
returns jsonb language sql stable security definer set search_path=pg_catalog,pg_temp as $$
 with jobs as materialized (
  select j.*,d.native_definition,d.atum_extension,
   atum_private.agent_job_managed_json(j,d)||jsonb_build_object('clockState',j.clock_state,
    'runtime',case when j.deleted_at is not null then atum_private.agent_job_runtime_json(j)||'{"state":"deleted"}'::jsonb else atum_private.agent_job_runtime_json(j) end,
    'progress',jsonb_build_object('repeat',jsonb_build_object('times',d.native_definition#>'{repeat,times}',
     'completed',(select count(*) from atum_private.cloud_occurrences o where o.agent=j.agent and o.schedule_id=j.job_id and o.state='completed')),
     'lastRunAt',(select max(occurrence_at_ms) from atum_private.cloud_occurrences o where o.agent=j.agent and o.schedule_id=j.job_id and o.state='completed'),
     'lastStatus',(select case when outcome='answered' then 'ok' else 'error' end from atum_private.cloud_occurrences o
       where o.agent=j.agent and o.schedule_id=j.job_id and o.state='completed' order by occurrence_at_ms desc limit 1)))
    ||case when j.source_kind='sweep' then '{"behaviourKey":"followup-sweep"}'::jsonb else '{}'::jsonb end as row
  from atum_private.agent_jobs j join atum_private.agent_job_definitions d
   using(job_id,definition_revision,definition_digest)
  where j.agent=p_agent and j.owner=p_owner
 ), occurrences as materialized (
  select o.*,s.settled_at,
   o.state in ('completed','skipped') and (o.reservation is null or exists(
    select 1 from atum.cloud_admission_reservations r where r.id=o.reservation and r.state='settled' and (r.wallet_hold is null or exists(select 1 from ledger.holds h where h.id=r.wallet_hold and h.state<>'open'))))
    and (o.state='skipped' or s.invocation is not null) as closed
  from atum_private.cloud_occurrences o left join atum_private.cloud_invocation_outcomes s on s.invocation=o.id
  where o.agent=p_agent and o.schedule_id in (select job_id from jobs)
 ), publications as materialized (
  select o.id,jsonb_strip_nulls(jsonb_build_object('occurrenceId',o.id,
   'state',case when o.published_event is not null then 'delivered'
    when o.delivery_disposition='silent' then 'silent'
    when o.mac_expiry_receipt is not null and o.outcome='uncertain' then 'expired_uncertain' else 'pending' end,
   'receipt',case when o.published_event is not null then 'event:'||o.published_event
    when o.delivery_disposition='silent' then 'silent:'||o.id::text
    when o.mac_expiry_receipt is not null then '0387:'||o.mac_expiry_receipt::text end,
   'publishedEvent',o.published_event,'expiryReceipt',o.mac_expiry_receipt,'transactionId',o.transaction_id)) as row
  from occurrences o where o.outcome in ('answered','uncertain') or o.published_event is not null
 ), manifest as (
 select jsonb_build_object('version',1,'inventoryComplete',true,'agentId',p_agent,
  'ownerRoom',(select room_id from atum_private.canonical_rooms where owner=p_owner and agent=p_agent),
  'jobs',coalesce((select jsonb_agg(row order by job_id) from jobs),'[]'::jsonb),
  'drain',jsonb_build_object('receipt','mac-drain:'||p_agent::text||':'||p_generation,
   'admissionClosed',coalesce((select mac_jobs_closed from atum_private.agent_runtime where agent=p_agent),false),
   'publishersClosed',not exists(select 1 from publications where row->>'state'='pending')
    and not exists(select 1 from occurrences where not closed)
    and not exists(select 1 from atum_private.agent_home_publication_outbox b
     where b.operation_kind='job' and b.operation_id in(select id from occurrences) and b.state<>'published'),
   'arms',coalesce((select jsonb_agg(jsonb_strip_nulls(jsonb_build_object('armId',a.id,'jobId',a.job_id,
    'occurrenceAt',a.occurrence_at_ms,'state',a.state,'receipt',case when a.state in ('fired','cancelled') then 'arm:'||a.id::text end,
    'occurrenceId',a.occurrence)) order by a.id) from atum_private.agent_job_arms a where a.agent=p_agent),'[]'::jsonb),
   'occurrences',coalesce((select jsonb_agg(jsonb_strip_nulls(jsonb_build_object('occurrenceId',o.id,'scheduleId',o.schedule_id,
    'occurrenceAt',o.occurrence_at_ms,'state',o.state,'outcome',o.outcome,'holdsClosed',o.closed,
    'settlementReceipt',case when closed then 'settlement:'||o.id::text end,
    'publishedEvent',o.published_event,'deliveryDisposition',o.delivery_disposition,
    'settledAt',floor(extract(epoch from o.settled_at)*1000),'expiresAt',floor(extract(epoch from o.expires_at)*1000))) order by o.id) from occurrences o),'[]'::jsonb),
   'publications',coalesce((select jsonb_agg(row order by id) from publications),'[]'::jsonb))) as row
 ) select row||jsonb_build_object('sourceReceipt','mac-export:'||p_generation||':'||
   encode(extensions.digest(convert_to(row::text,'UTF8'),'sha256'),'hex')) from manifest
$$;

create function atum.mac_jobs_cutover_export(p_owner uuid,p_agent uuid,p_generation bigint,p_freeze boolean default false)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.agent_runtime; result jsonb; v_occurrence atum_private.cloud_occurrences;
begin
 if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
 select * into r from atum_private.agent_runtime where owner=p_owner and agent=p_agent for update;
 if not found then raise exception 'runtime_unregistered'; end if;
 if p_generation is distinct from r.mac_jobs_generation then raise exception 'runtime_stale'; end if;
 if r.mac_jobs_export is not null then return r.mac_jobs_export; end if;
 if p_freeze and r.mac_jobs_closed then
  -- daily_cap fired receipts explicitly attest no occurrence/execution. Retain
  -- their outcome on the original row, but cancel the never-executed slot.
  update atum_private.agent_job_arms set state='cancelled',updated_at=clock_timestamp()
   where agent=p_agent and state='fired' and occurrence is null and terminal_outcome='daily_cap';
  -- Mac claims historically bypassed the routine after-claim adapter. Reuse
  -- that exact native progress reconciler for terminal slots before freezing;
  -- it is idempotent and never executes a model or admits a new occurrence.
  for v_occurrence in select * from atum_private.cloud_occurrences where agent=p_agent and state in ('completed','skipped') order by occurrence_at_ms loop
   perform atum_private.agent_routine_after_claim(jsonb_build_object('operation','claim',
    'scheduleId',v_occurrence.schedule_id,'occurrenceAt',v_occurrence.occurrence_at_ms,'definitionDigest',v_occurrence.definition_digest),
    atum_private.cloud_occurrence_json(v_occurrence));
  end loop;
 end if;
 result:=atum_private.mac_jobs_manifest(p_owner,p_agent,p_generation);
 if p_freeze then
  if not r.mac_jobs_closed or result->>'ownerRoom' is null or result#>>'{drain,publishersClosed}'<>'true'
   or exists(select 1 from jsonb_array_elements(result#>'{drain,arms}') a where a->>'state' not in ('cancelled','fired')
    or a->>'state'='fired' and not exists(select 1 from jsonb_array_elements(result#>'{drain,occurrences}') o where o->>'occurrenceId'=a->>'occurrenceId'))
  then raise exception 'mac_jobs_not_drained'; end if;
  update atum_private.agent_runtime set mac_jobs_export=result where agent=p_agent;
 end if;
 return result;
end $$;
-- Reverse edits must be applied while old admission is STILL closed. This CAS
-- invalidates the forward export, permits projection writes, and never re-arms.
-- Coordinator first drains/pauses native cron and returns G12 to controller.
create function atum.mac_jobs_cutover_reverse_begin(p_owner uuid,p_agent uuid,p_generation bigint)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.agent_runtime;
begin
 if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
 select * into r from atum_private.agent_runtime where owner=p_owner and agent=p_agent for update;
 if not found then raise exception 'runtime_unregistered'; end if;
 if p_generation is distinct from r.mac_jobs_generation or not r.mac_jobs_closed
  or r.mac_jobs_export is null or r.runtime<>'controller' or r.state<>'active' or r.desired<>'running'
 then raise exception 'runtime_stale'; end if;
 update atum_private.agent_runtime set mac_jobs_generation=mac_jobs_generation+1,mac_jobs_export=null
  where agent=p_agent returning * into r;
 return jsonb_build_object('generation',r.mac_jobs_generation,'closed',true);
end $$;
revoke all on function atum.mac_jobs_cutover_reverse_begin(uuid,uuid,bigint) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.mac_jobs_cutover_reverse_begin(uuid,uuid,bigint) to service_role;
revoke all on function atum_private.mac_jobs_write_guard(),atum_private.mac_jobs_manifest(uuid,uuid,bigint),
 atum_private.agent_job_arm_reconcile_pre_0469(text),atum_private.agent_job_arm_reconcile(text),
 atum.mac_jobs_cutover_fence(uuid,uuid,bigint,boolean),atum.mac_jobs_cutover_export(uuid,uuid,bigint,boolean)
 from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.mac_jobs_cutover_fence(uuid,uuid,bigint,boolean),
 atum.mac_jobs_cutover_export(uuid,uuid,bigint,boolean) to service_role;
commit;
