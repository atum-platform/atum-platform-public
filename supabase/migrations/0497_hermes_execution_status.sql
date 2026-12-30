-- Hermes compatibility projection; legacy policy mutations are unsupported for Hermes.
begin;
do $$ begin
 if (select md5(prosrc) from pg_proc where oid='atum.matrix_execution_status(uuid,uuid)'::regprocedure) is distinct from '86e2d36355366eae62b13d686307148e' then
  raise exception '0497 predecessor drift: atum.matrix_execution_status(uuid,uuid)';
 end if;
end $$;
do $$ begin
 if (select md5(prosrc) from pg_proc where oid='atum.matrix_execution_policy_read(uuid,uuid)'::regprocedure) is distinct from '54ee08277c0a6d9b33d2b11f3d382169' then
  raise exception '0497 predecessor drift: atum.matrix_execution_policy_read(uuid,uuid)';
 end if;
end $$;
do $$ declare definition text; begin
 definition:=pg_get_functiondef('atum.matrix_execution_status(uuid,uuid)'::regprocedure);
 execute replace(definition,'FUNCTION atum.matrix_execution_status(',
   'FUNCTION atum_private.hermes_pre_execution_status(');
end $$;
revoke all on function atum_private.hermes_pre_execution_status(uuid,uuid) from public,anon,authenticated,service_role;

create or replace function atum.matrix_execution_policy_read(p_owner uuid,p_agent uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare policy jsonb;
begin
 -- Preserve the existing active-owner/agent authorization and saved revision.
 policy:=atum_private.matrix_execution_policy_snapshot(p_owner,p_agent);
 if exists(select 1 from atum_private.agent_runtime
   where owner=p_owner and agent=p_agent and runtime='hermes') then
  return policy||jsonb_build_object('order',jsonb_build_array('cloud'),'disabled','[]'::jsonb);
 end if;
 return policy;
end $$;

create or replace function atum.matrix_execution_status(p_owner uuid,p_agent uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.agent_runtime; policy jsonb; entry jsonb;
 v_now timestamptz; stamp bigint; state text; current_destination text; desired_destination text;
begin
 policy:=atum.matrix_execution_policy_read(p_owner,p_agent);
 select * into r from atum_private.agent_runtime where owner=p_owner and agent=p_agent and runtime='hermes';
 if not found then return atum_private.hermes_pre_execution_status(p_owner,p_agent); end if;
 v_now:=clock_timestamp(); stamp:=floor(extract(epoch from v_now)*1000)::bigint;
 -- A running intent is readiness, never evidence of a live process or an active turn.
 -- Only the generation/incarnation-bound renewable host lease proves current work.
 -- Preparing is provisioning, not missing consent. Use 0479 columns only;
 -- active enrollment still delegates to the company-aware helper from S2's 0495.
 if exists(select 1 from atum_private.agent_runtime_placements e
   where e.owner=p_owner and e.agent=p_agent and e.computer=r.computer
     and e.state='preparing' and e.disclosure_basis='service_policy') then
  state:='unavailable'; entry:=jsonb_build_object('state','offline','reason','not_present');
 elsif not atum_private.agent_runtime_enrolled(p_owner,p_agent) then
  state:='unavailable'; entry:=jsonb_build_object('state','degraded','reason','consent_required');
 elsif not exists(select 1 from atum_private.agent_runtime_hosts h
   where h.computer=r.computer and h.incarnation=r.incarnation) then
  state:='unavailable'; entry:=jsonb_build_object('state','offline','reason','stale');
 elsif r.state<>'active' or r.desired<>'running' then
  state:='unavailable'; entry:=jsonb_build_object('state','offline','reason','locked');
 elsif exists(select 1 from atum_private.host_runtime_leases l where l.agent=r.agent
   and l.computer=r.computer and l.incarnation=r.incarnation and l.generation=r.generation and l.expires_at>v_now) then
  state:='working'; current_destination:='cloud'; desired_destination:='cloud';
  entry:=jsonb_build_object('state','working');
 else
  state:='idle'; desired_destination:='cloud'; entry:=jsonb_build_object('state','ready');
 end if;
 return jsonb_build_object('profile','atum.execution-status/1','agentPrincipal',p_agent,
  'policyRevision',policy->'revision','asOf',stamp,'state',state,
  'current',current_destination,'desired',desired_destination,
  'order',policy->'order','disabled',policy->'disabled',
  'destinations',jsonb_build_object('cloud',entry||jsonb_build_object('observedAt',stamp)));
end $$;
-- Extend both existing mutation paths after validation, owner serialization and
-- active-agent authorization, before replay or any policy/legacy-runtime mutation.
-- Keep 0425's cloud-only/legacy branches and their ACLs intact.
do $guard$
declare signature text; definition text; marker text :=
  E'    where m.owner=p_owner and m.principal=p_agent and m.app_id is null for update of m;\n  if not found then raise exception ''matrix_not_found''; end if;';
  refusal text := $body$
  if exists(select 1 from atum_private.agent_runtime
    where owner=p_owner and agent=p_agent and runtime='hermes') then
    return jsonb_build_object('_executionPolicyError',jsonb_build_object(
      'reason','inventory_changed','revision',coalesce((select revision
        from atum_private.matrix_execution_policies where owner=p_owner and agent=p_agent),0)));
  end if;
$body$;
begin
 foreach signature in array array['atum.matrix_execution_policy_write(uuid,uuid,jsonb)',
   'atum.matrix_execution_policy_off(uuid,uuid,jsonb)'] loop
  definition:=pg_get_functiondef(signature::regprocedure);
  if (length(definition)-length(replace(definition,marker,'')))/length(marker)<>1 then
   raise exception '0497 predecessor authorization marker drift: %',signature;
  end if;
  execute replace(definition,marker,marker||refusal);
 end loop;
 -- The existing cloud-only switch recreates these functions in both flag modes.
 -- Patch its four embedded definitions too, so a later flag change retains the refusal.
 definition:=pg_get_functiondef('atum_private.agent_home_cloud_only_set(boolean,text)'::regprocedure);
 if (length(definition)-length(replace(definition,marker,'')))/length(marker)<>4 then
  raise exception '0497 predecessor drift: cloud-only policy definitions';
 end if;
 execute replace(definition,marker,marker||refusal);
end $guard$;
commit;
