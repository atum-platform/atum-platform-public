-- Automatic answering uses the existing invocation ledger, never a second queue.
-- A UUID term token fences stale sessions, including delete/recreate (no ABA).
alter table atum_private.matrix_executor_leases add column token uuid not null default gen_random_uuid();
alter table atum.matrix_agents add column answering_boundary timestamptz;
alter table atum.matrix_invocations add column admission text check (admission in ('automatic','interactive'));
alter table atum.matrix_invocations add column lease_token uuid;

create or replace function atum.matrix_executor_lease(p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum.matrix_executors; a atum.matrix_agents; l atum_private.matrix_executor_leases;
  op text:=p_input->>'operation'; ex uuid; v_now timestamptz; v2 boolean:=p_input->'protocol'='2'::jsonb;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object' or op is null or op not in ('acquire','release')
    or coalesce(p_input->>'executorId','') !~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
    or (p_input ? 'protocol' and not coalesce(v2,false))
    or (p_input ? 'leaseToken' and (not coalesce(v2,false) or coalesce(p_input->>'leaseToken','') !~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'))
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('operation','executorId','protocol','leaseToken'))
    then raise exception 'matrix_invalid'; end if;
  ex:=(p_input->>'executorId')::uuid;
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  -- Serialize first activation with all acquisition and invocation admission.
  select m.* into a from atum.matrix_executors x join atum.matrix_agents m on m.principal=x.agent and m.owner=x.owner
    join atum.assistants s on s.principal=m.principal and s.owner_principal=m.owner and s.status='active'
    where x.id=ex and x.owner=p_owner and m.app_id is null for update of m;
  if not found then raise exception 'matrix_denied'; end if;
  perform 1 from atum.principals where id=a.principal and kind='agent' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  select * into e from atum.matrix_executors where id=ex and owner=p_owner for share;
  v_now:=clock_timestamp();
  if not found or e.state<>'active' or e.expires_at is null or e.expires_at<=v_now or e.agent<>a.principal
    then raise exception 'matrix_denied'; end if;
  select * into l from atum_private.matrix_executor_leases where agent=a.principal for update;

  if not coalesce(v2,false) and a.answering_boundary is not null then
    return jsonb_build_object('held',false,'reason','upgrade_required');
  end if;
  if op='release' then
    delete from atum_private.matrix_executor_leases where agent=a.principal and executor=ex
      and (not coalesce(v2,false) or token::text=p_input->>'leaseToken');
    return jsonb_build_object('held',false);
  end if;
  if v2 and a.answering_boundary is null then
    -- Old local-only dispatches cannot be recovered. Do not scan before their
    -- final lease has expired, and do not allow an old client to renew it.
    a.answering_boundary:=greatest(v_now,l.expires_at);
    update atum.matrix_agents set answering_boundary=a.answering_boundary where principal=a.principal;
  end if;
  if v2 and a.answering_boundary>v_now then
    return jsonb_build_object('held',false,'until',floor(extract(epoch from a.answering_boundary)*1000));
  end if;
  if v2 and p_input ? 'leaseToken' and (l.token is null or l.token::text<>p_input->>'leaseToken' or l.executor<>ex or l.expires_at<=v_now) then
    return jsonb_build_object('held',false,'reason','stale_term');
  end if;
  if l.executor is not null and l.executor<>ex and l.expires_at>v_now then
    return jsonb_build_object('held',false,'until',floor(extract(epoch from l.expires_at)*1000));
  end if;
  insert into atum_private.matrix_executor_leases as current_lease(agent,owner,executor,device,acquired_at,expires_at)
    values(a.principal,p_owner,ex,e.device,v_now,least(e.expires_at,v_now+interval '90 seconds'))
    on conflict(agent) do update set owner=excluded.owner,executor=excluded.executor,device=excluded.device,
      acquired_at=case when current_lease.executor=ex and current_lease.expires_at>v_now then current_lease.acquired_at else v_now end,
      token=case when current_lease.executor=ex and current_lease.expires_at>v_now then current_lease.token else gen_random_uuid() end,
      expires_at=excluded.expires_at returning * into l;
  return jsonb_build_object('held',true,'executorId',ex,'acquiredAt',floor(extract(epoch from l.acquired_at)*1000),
    'expiresAt',floor(extract(epoch from l.expires_at)*1000)) || case when v2 then
    jsonb_build_object('leaseToken',l.token,'boundary',ceil(extract(epoch from a.answering_boundary)*1000)) else '{}'::jsonb end;
end $$;

-- Keep the mature participant state machine. This local-only entry point adds
-- term/admission fencing; app proxies still use their existing entry point.
create or replace function atum.matrix_invocation(p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum.matrix_agents; l atum_private.matrix_executor_leases; i atum.matrix_invocations;
  op text:=p_input->>'operation'; mode text:=p_input->>'admission'; ex uuid; result jsonb;
  mutation boolean:=op in ('claim','dispatch'); automatic boolean:=mode='automatic';
begin
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or (p_input ? 'protocol' and p_input->'protocol' is distinct from '2'::jsonb)
    or (p_input ? 'admission' and (mode is null or mode not in ('automatic','interactive') or p_input->'protocol' is distinct from '2'::jsonb))
    or (p_input ? 'protocol' and not p_input ? 'admission')
    or (p_input ? 'leaseToken' and (not coalesce(automatic,false) or coalesce(p_input->>'leaseToken','') !~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'))
    then raise exception 'matrix_invalid'; end if;
  ex:=(p_input->>'executorId')::uuid;
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  select m.* into a from atum.matrix_executors x join atum.matrix_agents m on m.principal=x.agent and m.owner=x.owner
    where x.id=ex and x.owner=p_owner and m.app_id is null for update of m;
  if not found then raise exception 'matrix_denied'; end if;
  if mutation and a.answering_boundary is not null and p_input->'protocol' is distinct from '2'::jsonb
    then raise exception 'matrix_denied'; end if;
  if automatic and mutation then
    select * into l from atum_private.matrix_executor_leases where agent=a.principal for update;
    if a.answering_boundary is null or a.answering_boundary>clock_timestamp() or l.executor is distinct from ex
      or l.token::text is distinct from p_input->>'leaseToken' or l.expires_at<=clock_timestamp()
      then raise exception 'matrix_denied'; end if;
  end if;
  -- Locking the existing row also prevents a claimed automatic event being
  -- switched to interactive authority, or vice versa, during takeover.
  select * into i from atum.matrix_invocations where agent=a.principal and room=p_input->>'roomId' and event=p_input->>'eventId' for update;
  if found and mutation and i.admission is not null and i.admission is distinct from mode then
    raise exception 'matrix_denied';
  end if;
  result:=atum.matrix_participant_invocation(p_owner,p_input-'protocol'-'admission'-'leaseToken',null,null);
  if automatic and mutation and l.expires_at<=clock_timestamp() then raise exception 'matrix_denied'; end if;
  if op='claim' and result->>'state'='claimed' and mode is not null then
    update atum.matrix_invocations set admission=mode,lease_token=case when automatic then l.token else null end
      where agent=a.principal and room=p_input->>'roomId' and event=p_input->>'eventId';
  elsif op='dispatch' and automatic and i.lease_token is distinct from l.token then
    raise exception 'matrix_denied';
  end if;
  if op='dispatch' and automatic then
    -- The lease's loss signal bounds liveness; the durable dispatched record
    -- prevents replay forever. Do not regress long Hermes turns to a 90s cap.
    update atum.matrix_invocations set expires_at=least(
      (select expires_at from atum.matrix_executors where id=ex),clock_timestamp()+interval '30 minutes')
      where agent=a.principal and room=p_input->>'roomId' and event=p_input->>'eventId'
      returning * into i;
    result:=result||jsonb_build_object('expiresAt',floor(extract(epoch from i.expires_at)*1000));
  end if;
  return result;
end $$;
revoke all on function atum.matrix_invocation(uuid,jsonb),atum.matrix_executor_lease(uuid,jsonb) from public,anon,authenticated;
grant execute on function atum.matrix_invocation(uuid,jsonb),atum.matrix_executor_lease(uuid,jsonb) to service_role;
