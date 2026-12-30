-- LUNA-MOVE-MINI-BROKEN: restore the desktop owner-policy grant contract.
do $guard$
begin
  if (select md5(prosrc) from pg_proc where oid='atum.matrix_executor_lease(uuid,jsonb)'::regprocedure)
      is distinct from '5ed49cbbdc07d191282805681d486d4f' then
    raise exception '0423 forward refused: executor lease body differs from audited state';
  end if;
end $guard$;

CREATE OR REPLACE FUNCTION atum.matrix_executor_lease(p_owner uuid, p_input jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
declare ex uuid; v_agent uuid; gated jsonb; r jsonb; home_destination text;
begin
  if p_input is not null and jsonb_typeof(p_input)='object'
      and coalesce(p_input->>'executorId','') ~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$' then
    ex:=(p_input->>'executorId')::uuid;
    select x.agent into v_agent from atum.matrix_executors x where x.id=ex and x.owner=p_owner;
    if v_agent is not null then
      home_destination:=atum_private.agent_home_execution_destination(p_owner,v_agent);
      if home_destination is not null then
        perform pg_advisory_xact_lock_shared(hashtextextended('atum.answering:'||v_agent::text,0));
        if p_input->>'operation'='release' and not exists(select 1 from atum_private.matrix_executor_leases l
            where l.owner=p_owner and l.agent=v_agent and l.executor=ex) then
          return jsonb_build_object('held',false);
        end if;
        if p_input->>'operation'='acquire' and not (p_input ? 'protocol') then
          return jsonb_build_object('held',false,'reason','upgrade_required');
        end if;
        if p_input->>'operation'='acquire' and p_input->'protocol'='2'::jsonb
            and (not (p_input ? 'leaseToken') or coalesce(p_input->>'leaseToken','') ~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$')
            and not exists(select 1 from jsonb_object_keys(p_input) k
              where k not in ('operation','executorId','protocol','leaseToken')) then
          gated:=atum_private.matrix_execution_policy_lease_gate(p_owner,v_agent,ex,p_input,null);
          if gated is not null then return gated; end if;
        end if;
      end if;
    end if;
  end if;
  r:=atum_private.matrix_executor_lease_pre_0302(p_owner,p_input);
  if r->>'held'='true' and home_destination is not null then
    r:=r||jsonb_build_object('selection',jsonb_build_object('generation',
      coalesce((select generation from atum_private.cloud_lease_generations where agent=v_agent),1),
      'reason','owner_policy','yield',false));
  end if;
  return r;
end $function$
