begin;
-- Extend the reviewed outer hire wrapper. Preserve its predecessor for rollback.
do $$
declare v_hash text; v_definition text;
begin
 select md5(prosrc),pg_get_functiondef(oid) into v_hash,v_definition
 from pg_proc where oid='atum.matrix_agents_projection(uuid)'::regprocedure;
 if v_hash <> '1c139ede025b8d6fcf3cc5e0602a2c26' then raise exception '0464 refused unreviewed roster predecessor %',v_hash; end if;
 execute replace(v_definition,'FUNCTION atum.matrix_agents_projection(',
   'FUNCTION atum_private.agent_runtime_pre_agents_projection(');
end $$;
revoke all on function atum_private.agent_runtime_pre_agents_projection(uuid) from public,anon,authenticated,service_role;

-- Same eligibility predicate as agent_runtime_snapshot. Routing survives stopped intent.
create function atum_private.agent_roster_runtime(p_owner uuid,p_agent uuid) returns text
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
 select case when r.runtime='hermes'
 and exists(select 1 from atum.principals p where p.id=r.owner and p.kind='human' and p.state='active')
 and exists(select 1 from atum_private.cloud_enrollments e where e.owner=r.owner and e.agent=r.agent
   and e.kind='cloud' and e.state='active' and e.trust='trusted') then 'hermes' end
 from atum_private.agent_runtime r where r.owner=p_owner and r.agent=p_agent
$$;
revoke all on function atum_private.agent_roster_runtime(uuid,uuid) from public,anon,authenticated,service_role;

-- Fail before publication if an already-cut-over eligible cohort stores local.
-- No backfill or silent override of an owner's stored intent.
do $$ begin
 if exists(select 1 from atum_private.agent_runtime r join atum.matrix_agents m
   on m.principal=r.agent and m.owner=r.owner
   where atum_private.agent_roster_runtime(r.owner,r.agent)='hermes' and m.answering_mode='local') then
  raise exception '0464 precondition failed: eligible Hermes agent stores local';
 end if;
end $$;

-- 0455 configure/begin/finish already hold the exclusive answering lock BEFORE
-- runtime tuple locks. Persist cloud at the cutover row boundary, in that same
-- transaction. Configure alone leaves controller answering intent untouched.
create function atum_private.agent_runtime_cloud_answering() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 if new.runtime='hermes' then
  update atum.matrix_agents set answering_mode='cloud',answering_mode_changed_at=clock_timestamp()
   where owner=new.owner and principal=new.agent and answering_mode is distinct from 'cloud';
 end if;
 return new;
end $$;
create trigger agent_runtime_cloud_answering before insert or update of runtime on atum_private.agent_runtime
 for each row execute function atum_private.agent_runtime_cloud_answering();
revoke all on function atum_private.agent_runtime_cloud_answering() from public,anon,authenticated,service_role;

-- Cover policy and compatibility writers as well as the public answering RPC.
-- The existing cloud_answering refusal is already typed by Matrix authority.
create function atum_private.agent_runtime_answering_guard() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 if new.answering_mode='local' and exists(select 1 from atum_private.agent_runtime r
   where r.agent=new.principal and r.runtime='hermes') then
  raise exception 'matrix_denied' using detail='cloud_answering';
 end if;
 return new;
end $$;
create trigger agent_runtime_answering_guard before insert or update of answering_mode on atum.matrix_agents
 for each row execute function atum_private.agent_runtime_answering_guard();
revoke all on function atum_private.agent_runtime_answering_guard() from public,anon,authenticated,service_role;

-- The policy-backed setter can refuse before any row update. Keep the same
-- typed Hermes refusal there too, before the legacy upgrade_required branch.
do $$
declare v_hash text; v_definition text;
begin
 select md5(prosrc),pg_get_functiondef(oid) into v_hash,v_definition
 from pg_proc where oid='atum.matrix_agent_set_answering_mode(uuid,uuid,text,text)'::regprocedure;
 if v_hash <> 'd58e31a6df36fa6b97f712f6f60bad5d' then raise exception '0464 refused unreviewed answering predecessor %',v_hash; end if;
 execute replace(v_definition,'FUNCTION atum.matrix_agent_set_answering_mode(',
   'FUNCTION atum_private.agent_runtime_pre_answering_mode(');
end $$;
revoke all on function atum_private.agent_runtime_pre_answering_mode(uuid,uuid,text,text) from public,anon,authenticated,service_role;
create or replace function atum.matrix_agent_set_answering_mode(p_owner uuid,p_agent uuid,p_mode text,p_expected text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
 perform pg_advisory_xact_lock(hashtextextended('atum.answering:'||p_agent::text,0));
 if p_mode='local' and exists(select 1 from atum_private.agent_runtime r
   where r.owner=p_owner and r.agent=p_agent and r.runtime='hermes') then
  raise exception 'matrix_denied' using detail='cloud_answering';
 end if;
 return atum_private.agent_runtime_pre_answering_mode(p_owner,p_agent,p_mode,p_expected);
end $$;

create or replace function atum.matrix_agents_projection(p_owner uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare result jsonb; item jsonb; output jsonb := '[]'::jsonb; v_assistant uuid; v_runtime text;
begin
  result := atum_private.agent_hire_pre_agents_projection(p_owner);
  for item in select value from jsonb_array_elements(result) loop
    select id into v_assistant from atum.assistants
      where owner_principal=p_owner and principal=(item->>'principal')::uuid;
    v_runtime := atum_private.agent_roster_runtime(p_owner,(item->>'principal')::uuid);
    output := output || jsonb_build_array(item || jsonb_build_object(
      'hire',atum_private.agent_seat_projection(v_assistant))
       || case when v_runtime is null then '{}'::jsonb else jsonb_build_object('runtime',v_runtime) end);
  end loop;
  return output;
end $$;
commit;
