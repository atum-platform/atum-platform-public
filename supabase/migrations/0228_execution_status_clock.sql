-- H-F production hotfix: status observations are sampled inside the private
-- inventory helper after the outer function begins. Publish asOf only after
-- those observations exist, so every accepted status satisfies observedAt <= asOf.
begin;

do $$
begin
  if to_regprocedure('atum.matrix_execution_status(uuid,uuid)') is null
    or md5((select prosrc from pg_proc
      where oid=to_regprocedure('atum.matrix_execution_status(uuid,uuid)')))
      <> '92675166bb852d3784cbd9f7c259b8f9' then
    raise exception '0228: predecessor function body changed';
  end if;
end $$;

create or replace function atum.matrix_execution_status(p_owner uuid,p_agent uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare policy jsonb; l atum_private.matrix_executor_leases; desired record; i record;
  v_now timestamptz:=clock_timestamp(); current_destination text; desired_destination text;
  state text; destinations jsonb:='{}'::jsonb; disabled text[]; busy boolean:=false;
  entry jsonb;
begin
  policy:=atum_private.matrix_execution_policy_snapshot(p_owner,p_agent);
  select coalesce(array_agg(value),array[]::text[]) into disabled
    from jsonb_array_elements_text(policy->'disabled');
  select * into l from atum_private.matrix_executor_leases
    where owner=p_owner and agent=p_agent and expires_at>v_now;
  if found then
    current_destination:=atum_private.matrix_execution_destination(p_owner,p_agent,l.executor);
    if current_destination is null then
      delete from atum_private.matrix_executor_leases where agent=p_agent and token=l.token;
      delete from atum_private.cloud_file_lease_attestations where agent=p_agent and lease_token=l.token;
    else
      busy:=atum_private.matrix_cloud_holder_busy(p_agent,l.executor,l.token);
    end if;
  end if;
  if current_destination is not null and busy then desired_destination:=current_destination;
  else select d.destination into desired_destination from atum_private.matrix_execution_desired(p_owner,p_agent) d; end if;
  if current_destination is not null and desired_destination is null and not busy then
    if cardinality(disabled)=jsonb_array_length(policy->'order') or current_destination=any(disabled) then
      delete from atum_private.matrix_executor_leases where agent=p_agent and token=l.token;
      delete from atum_private.cloud_file_lease_attestations where agent=p_agent and lease_token=l.token;
      current_destination:=null;
    else
      -- An enabled holder whose eligibility just went stale keeps its finite
      -- existing term; it is still the only authority until renewal/expiry.
      desired_destination:=current_destination;
    end if;
  end if;
  if current_destination is not null then
    state:=case when desired_destination is not null and desired_destination<>current_destination then 'yielding' else 'working' end;
  elsif cardinality(disabled)=jsonb_array_length(policy->'order') then state:='paused';
  elsif desired_destination is not null then state:='idle';
  else state:='unavailable'; end if;

  for i in select * from atum_private.matrix_execution_inventory(p_owner,p_agent) loop
    if i.destination=current_destination then
      entry:=case when state='yielding'
        then jsonb_build_object('state','yielding','reason','higher_priority','observedAt',floor(extract(epoch from i.observed_at)*1000))
        else jsonb_build_object('state','working','observedAt',floor(extract(epoch from i.observed_at)*1000)) end;
    elsif i.destination=any(disabled) then
      entry:=jsonb_build_object('state','disabled','reason','owner_disabled','observedAt',floor(extract(epoch from i.observed_at)*1000));
    elsif i.eligible and i.stable then
      entry:=jsonb_build_object('state',case when i.activity='busy' then 'busy' else 'ready' end,
        'observedAt',floor(extract(epoch from i.observed_at)*1000))
        || case when i.activity='busy' then '{"reason":"busy"}'::jsonb else '{}'::jsonb end;
    else
      entry:=jsonb_build_object('state',i.unavailable_state,'reason',i.unavailable_reason,
        'observedAt',floor(extract(epoch from i.observed_at)*1000));
    end if;
    destinations:=destinations||jsonb_build_object(i.destination,entry);
  end loop;
  -- The inventory owns its own clock sample. Take the envelope clock only after
  -- every observation has been materialized; the frozen contract rejects a
  -- destination observation from the future.
  v_now:=clock_timestamp();
  return jsonb_build_object('profile','atum.execution-status/1','agentPrincipal',p_agent,
    'policyRevision',(policy->>'revision')::bigint,'asOf',floor(extract(epoch from v_now)*1000),
    'state',state,'current',current_destination,'desired',desired_destination,
    'order',policy->'order','disabled',policy->'disabled','destinations',destinations);
end $$;

revoke all on function atum.matrix_execution_status(uuid,uuid)
  from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.matrix_execution_status(uuid,uuid) to service_role;

commit;
