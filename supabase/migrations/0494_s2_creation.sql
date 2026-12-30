-- Fresh hires share the existing default eligibility and history fences.
begin;
-- 0493's rename kept atum_host_bridge's grant on the predecessor, which bridge-login.sql refuses
-- (only its wanted list may be bridge-executable). Production was fixed by hand on 2026-11-16; match it.
do $$ begin
 if exists(select 1 from pg_roles where rolname='atum_host_bridge')
    and to_regprocedure('atum.host_model_selection_pre_0493(uuid,uuid,text,uuid,uuid,bigint)') is not null then
  execute 'revoke all on function atum.host_model_selection_pre_0493(uuid,uuid,text,uuid,uuid,bigint) from atum_host_bridge';
 end if;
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
    where a.owner_principal=p_owner and a.principal=p_agent and a.status='active'
    order by a.created_at,a.id limit 1;
  if not found or v_assistant.principal<>p_agent
    then return jsonb_build_object('eligible',false,'reason','not_agent'); end if;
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


-- agent_runtime.runtime is the committed G12 authority (0455 finish copies
-- target_runtime into runtime). A completed rollback is controller/active/running
-- even when an old Hermes placement survives. Do not fence on placement history,
-- desired, or target_runtime: stopped/preparing Hermes must remain fenced.
-- Extend current assembled bodies, including company and sweep successors.
do $$ declare body text; changed text; f record; guarded integer:=0; begin
 select pg_get_functiondef('atum.cloud_controller_assignments(uuid,text,bigint)'::regprocedure) into body;
 changed:=replace(body,'where e.kind in (',
   'where not exists(select 1 from atum_private.agent_runtime native where native.agent=e.agent and native.runtime=''hermes'') and e.kind in (');
 -- Production holds 0449 and carries the out-of-band owner_reader migrations (2026-10-08), so its
 -- assignments body reads `where e.controller=p_controller and e.kind in ('cloud','owner_reader')`.
 if changed=body and position('where e.kind in (' in body)=0 then
  changed:=replace(body,'where e.controller=p_controller and e.kind in (',
   'where not exists(select 1 from atum_private.agent_runtime native where native.agent=e.agent and native.runtime=''hermes'') and e.controller=p_controller and e.kind in (');
 end if;
 -- Held-history replay without those out-of-band migrations: anchor on the bare controller predicate.
 if changed=body and position('where e.kind in (' in body)=0 and position('where e.controller=p_controller and e.kind in (' in body)=0 then
  changed:=replace(body,'where e.controller=p_controller and (p_after is null',
   'where not exists(select 1 from atum_private.agent_runtime native where native.agent=e.agent and native.runtime=''hermes'') and e.controller=p_controller and (p_after is null');
 end if;
 if changed=body then raise exception '0494 assignments predecessor drift'; end if;
 execute changed;
 for f in select p.oid from pg_proc p join pg_namespace n on n.oid=p.pronamespace
 where n.nspname='atum' and p.proname in ('cloud_controller_agent',
 'cloud_controller_occurrence','cloud_controller_agent_sweep','cloud_controller_agent_sweep_v2',
 'cloud_controller_agent_job_fire','cloud_controller_agent_jobs','cloud_controller_agent_routines',
 'cloud_controller_agent_routine_inventory','cloud_controller_agent_lifecycle_room') loop
 body:=pg_get_functiondef(f.oid);
 changed:=regexp_replace(body,'(?in)^begin[ \t]*$', $guard$begin
 if not atum_private.cloud_controller_current(p_controller,p_credential_digest) then raise exception 'matrix_denied'; end if;
 if exists(select 1 from atum_private.cloud_enrollments e join atum_private.agent_runtime r on r.agent=e.agent
   where e.executor=p_executor and r.runtime='hermes') then raise exception 'runtime_fenced' using errcode='55000',detail='0494 legacy execution fence'; end if;
 $guard$);
 if changed=body then raise exception '0494 controller predecessor drift'; end if;
 execute changed;
 guarded:=guarded+1;
 end loop;
 if guarded<>9 then raise exception '0494 expected 9 controller entry points, found %',guarded; end if;
end $$;
-- Terminalize retired work, including uncertain sends, and erase its payload.
create function atum_private.s2_retire_publications(p_outbox uuid) returns void
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
begin
 with retired as (
 update atum_private.agent_home_publication_outbox o
 set state=case when o.state='sending' then 'uncertain' else 'refused' end,
 refusal_reason=case when o.state='sending' then 'effect_unknown' else 'stale_authority' end,
 lease_token=null,lease_owner=null,lease_expires_at=null,updated_at=clock_timestamp()
 where o.outbox_id=p_outbox
 and o.state in ('queued','admitted','sending')
 and exists(select 1 from atum_private.agent_runtime r where r.agent=o.agent_principal and r.runtime='hermes')
 returning o.outbox_id)
 delete from atum_private.agent_home_publication_payloads where outbox_id in (select outbox_id from retired);
exception when sqlstate '55000' then
 -- A forward Mac cutover retains the immutable export. Leave that row intact.
 if sqlerrm<>'mac_jobs_export_frozen' then raise; end if;
end $fn$;
revoke all on function atum_private.s2_retire_publications(uuid) from public,anon,authenticated,service_role;

-- Committed cutovers in either direction advance the existing assignment cursor.
create function atum_private.s2_runtime_assignment_change() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare publication uuid;
begin
 if new.runtime='hermes' then
  for publication in select outbox_id from atum_private.agent_home_publication_outbox
   where agent_principal=new.agent and state in ('queued','admitted','sending') order by outbox_id
  loop
   perform atum_private.s2_retire_publications(publication);
  end loop;
 end if;
 update atum_private.cloud_enrollments set updated_at=clock_timestamp() where agent=new.agent;
 return new;
end $fn$;
revoke all on function atum_private.s2_runtime_assignment_change() from public,anon,authenticated,service_role;
create trigger s2_runtime_assignment_change after update of runtime on atum_private.agent_runtime
 for each row when (old.runtime is distinct from new.runtime)
 execute function atum_private.s2_runtime_assignment_change();

-- Avoid acquiring a signup lease for an already usable placement.
do $$ declare body text; changed text; begin
 select pg_get_functiondef('atum.agent_runtime_signup_claim(uuid,uuid,uuid)'::regprocedure) into body;
 changed:=replace(body,$old$ if e.state='revoked' then$old$,$new$
 if e.state='active' and e.room_id is not null and e.session_id is not null
 and e.sealed_session is not null and e.session_expires_at>clock_timestamp()+interval '5 minutes'
 and exists(select 1 from atum_private.agent_runtime r where r.agent=p_agent and r.runtime='hermes' and r.state='active')
 then return jsonb_build_object('state','cloud'); end if;
 if e.state='revoked' then$new$);
 if changed=body then raise exception '0494 signup claim predecessor drift'; end if;
 execute changed;
end $$;
-- Keep legacy publication and scheduled-sweep discovery off the native cohort.
do $$ declare body text; changed text; begin
 select pg_get_functiondef('atum_private.agent_home_publication_claim_pre_0316(text,integer,integer)'::regprocedure) into body;
 changed:=replace(body,'where exists(',
 $guard$where not exists(select 1 from atum_private.agent_runtime native
 where native.agent=placement.agent_principal and native.runtime='hermes') and exists($guard$);
 if changed=body then raise exception '0494 publication predecessor drift'; end if;
 execute changed;
 select pg_get_functiondef('atum.agent_home_publication_claim_one(uuid,text,integer)'::regprocedure) into body;
 changed:=regexp_replace(body,'(?in)^begin[ \t]*$', $guard$begin
 perform atum_private.s2_retire_publications(p_outbox);
 if exists(select 1 from atum_private.agent_home_publication_outbox o join atum_private.agent_runtime r
 on r.agent=o.agent_principal where o.outbox_id=p_outbox and r.runtime='hermes')
 then return jsonb_build_object('rows','[]'::jsonb); end if;
 $guard$);
 if changed=body then raise exception '0494 publication one predecessor drift'; end if;
 execute changed;
 select pg_get_functiondef('atum_private.agent_sweep_expire_pending()'::regprocedure) into body;
 changed:=replace(body,$old$where state='pending' and ($old$,
 $new$where not exists(select 1 from atum_private.agent_runtime native
 where native.agent=agent_sweep_findings.agent and native.runtime='hermes') and state='pending' and ($new$);
 if changed=body then raise exception '0494 sweep expiry predecessor drift'; end if;
 execute changed;
 select pg_get_functiondef('atum.agent_sweep_pending_publications(integer)'::regprocedure) into body;
 changed:=replace(body,$r$where publication.operation_kind='job'$r$, $r$where not exists(select 1 from atum_private.agent_runtime native where native.agent=publication.agent_principal and native.runtime='hermes') and publication.operation_kind='job'$r$);
 if changed=body then raise exception '0494 pending sweep predecessor drift'; end if;
 execute changed;
end $$;
commit;
