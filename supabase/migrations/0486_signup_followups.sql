-- Seed provenance is private server state. Ignore only original, unclaimed defaults;
-- revision/requests/timestamps retain edits, deletions, adoptions and manual runs as history.
-- Invocation/occurrence fences above remain unconditional (including terminal work).
begin;
create or replace function atum.agent_runtime_provision(p_owner uuid,p_agent uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare h atum_private.agent_runtime_placement_hosts; inc uuid; disclosure integer; a atum.matrix_agents; runtime_row atum_private.agent_runtime;
begin
 if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
 perform pg_advisory_xact_lock(hashtextextended('atum.answering:'||p_agent::text,0));
 select * into a from atum.matrix_agents where owner=p_owner and principal=p_agent and app_id is null;
 if not found or not exists(select 1 from atum.principals where id=p_agent and state='active') then raise exception 'matrix_denied'; end if;
 if exists(select 1 from atum_private.agent_runtime_placements where agent=p_agent and owner=p_owner and state<>'revoked') then
 return jsonb_build_object('state','placed','runtime',atum.agent_runtime_read(p_owner,p_agent)); end if;
 -- History means handover, never fresh provisioning, even if old work is terminal.
 if exists(select 1 from atum_private.agent_runtime where agent=p_agent)
 or exists(select 1 from atum.matrix_executors where agent=p_agent)
 or exists(select 1 from atum_private.cloud_enrollments where agent=p_agent)
 or exists(select 1 from atum_private.cloud_agent_queue where agent_principal=p_agent)
 or exists(select 1 from atum_private.cloud_agent_outbox where agent_principal=p_agent)
 or exists(select 1 from atum.matrix_invocations where agent=p_agent)
 or exists(select 1 from atum_private.cloud_occurrences where agent=p_agent)
 or exists(select 1 from atum_private.agent_routine_requests q
   join atum.assistants assistant on assistant.id=q.assistant where assistant.principal=p_agent)
 or exists(select 1 from atum_private.agent_routines r where r.agent=p_agent and not (
   r.revision=1 and r.manual_run_at is null and r.last_claimed_at is null
   and exists(select 1 from atum_private.agent_routine_seeds s
     where s.agent=r.agent and s.routine=r.id and s.seed_key in ('hoi_tham','weekly_roundup')
       and r.updated_at<=s.seeded_at)))
 then return jsonb_build_object('state','legacy'); end if;
 select version into disclosure from atum_private.cloud_disclosures where kind='cloud' and active order by version desc limit 1;
 if disclosure is null then raise exception 'consent_required'; end if;
 -- Serialize admission across owners, then count in a fresh statement.
 perform pg_advisory_xact_lock(hashtextextended('atum.hermes-placement',0));
 select ph.* into h from atum_private.agent_runtime_placement_hosts ph
 join atum_private.agent_runtime_hosts rh using(computer)
 where ph.enabled and (select count(*) from atum_private.agent_runtime r where r.computer=ph.computer and r.runtime='hermes')<ph.capacity
 order by (select count(*) from atum_private.agent_runtime r where r.computer=ph.computer and r.runtime='hermes'),ph.computer
 limit 1 for update of ph;
 if not found then return jsonb_build_object('state','capacity'); end if;
 select incarnation into inc from atum_private.agent_runtime_hosts where computer=h.computer for share;
 insert into atum_private.agent_runtime(agent,owner,runtime,generation,desired,computer,incarnation,image,home_root,credential_binding)
 values(p_agent,p_owner,'hermes',1,'stopped',h.computer,inc,h.image,h.home_root||'/'||p_owner::text||'/'||p_agent::text,h.credential_binding) returning * into runtime_row;
 insert into atum_private.agent_runtime_placements(agent,owner,computer,disclosure_version) values(p_agent,p_owner,h.computer,disclosure);
 return jsonb_build_object('state','placed','runtime',atum.agent_runtime_read(p_owner,p_agent));
end $$;
create or replace function atum.cloud_signup_eligible(p_owner uuid,p_agent uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_assistant atum.assistants; v_mode text;
begin
  if p_owner is null or p_agent is null then raise exception 'matrix_invalid'; end if;
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  select a.* into v_assistant from atum.assistants a
    join atum.matrix_agents m on m.owner=a.owner_principal and m.principal=a.principal and m.app_id is null
    join atum.principals p on p.id=a.principal and p.state='active'
    where a.owner_principal=p_owner and a.is_default and a.status='active'
    order by a.created_at,a.id limit 1;
  if not found or v_assistant.principal<>p_agent
    then return jsonb_build_object('eligible',false,'reason','not_default'); end if;
  select answering_mode into v_mode from atum.matrix_agents where owner=p_owner and principal=p_agent and app_id is null;
  if v_mode not in ('local','cloud') then return jsonb_build_object('eligible',false,'reason','not_local'); end if;
  -- Any executor, local or cloud, live or revoked, is history: the agent has been used, or the owner has chosen.
  if exists(select 1 from atum.matrix_executors x where x.owner=p_owner and x.agent=p_agent)
    then return jsonb_build_object('eligible',false,'reason','has_history'); end if;
  -- Independently fence live enrollment, even if its executor is absent.
  if exists(select 1 from atum_private.cloud_enrollments e where e.owner=p_owner and e.agent=p_agent
      and e.kind='cloud' and e.state not in ('revoking','revoked'))
    then return jsonb_build_object('eligible',false,'reason','has_history'); end if;
  -- A controller configuration alone is not use, but Hermes intent or a live
  -- placement fences controller admission even before external setup completes.
  if exists(select 1 from atum_private.agent_runtime where agent=p_agent and runtime='hermes')
    or exists(select 1 from atum_private.agent_runtime_placements where agent=p_agent and state<>'revoked')
    then return jsonb_build_object('eligible',false,'reason','has_history'); end if;
  return jsonb_build_object('eligible',true,'assistantId',v_assistant.id);
end $$;

commit;
