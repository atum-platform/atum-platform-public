-- 0398: a successful routine rotation must not demote a healthy company CoS.
-- The public CompanyAIView derives readiness independently, so the old write
-- made the stored row disagree with the ready state the Shell returned.
begin;
create or replace function atum.company_ai_controller(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_resource text,p_input jsonb
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum_private.company_ai_agents; h atum_private.agent_home_placements;
  l atum_private.company_ai_leases; c atum_private.company_ai_custody;
  x atum.matrix_executors; enrollment atum_private.cloud_enrollments;
  session_op atum_private.company_ai_session_operations;
  holder uuid; token text; v_assignment_epoch bigint; v_home_epoch bigint; v_store_generation bigint;
  now_at timestamptz:=clock_timestamp(); generation_value bigint;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or octet_length(p_input::text)>16790000
    or not atum_private.cloud_controller_current(p_controller,p_credential_digest) then
    raise exception 'matrix_denied';
  end if;
  select agent_row.* into a from atum_private.company_ai_agents agent_row
    join atum_private.cloud_enrollments e on e.executor=agent_row.executor
      and e.controller=p_controller and e.kind='company_ai'
    where agent_row.executor=p_executor for update of agent_row;
  if not found then raise exception 'matrix_denied'; end if;
  select * into h from atum_private.agent_home_placements
    where owner_principal=a.company and agent_principal=a.agent and state='active' for share;
  select * into x from atum.matrix_executors where id=p_executor for update;
  select * into enrollment from atum_private.cloud_enrollments where executor=p_executor for update;
  if p_resource='plan' then
    if p_input<>'{}'::jsonb then raise exception 'matrix_invalid'; end if;
    return atum_private.company_ai_binding_private(a);
  end if;
  if p_resource='lease' then
    if p_input->>'schemaVersion'<>'1' or p_input->>'operation' not in ('acquire','renew','release')
      or atum_private.json_int(p_input->'assignmentEpoch',1,9007199254740991) is null
      or atum_private.json_int(p_input->'homeEpoch',1,9007199254740991) is null
      or not atum_private.json_uuid(p_input->'holderId')
      or not atum_private.json_keys_exact(p_input,
        case when p_input->>'operation'='acquire'
          then array['schemaVersion','operation','assignmentEpoch','homeEpoch','holderId']
          else array['schemaVersion','operation','assignmentEpoch','homeEpoch','holderId','leaseToken'] end)
      or p_input->>'operation'<>'acquire' and (length(p_input->>'leaseToken') not between 32 and 512
        or p_input->>'leaseToken' !~ '^[A-Za-z0-9_-]+$') then raise exception 'matrix_invalid'; end if;
    v_assignment_epoch:=(p_input->>'assignmentEpoch')::bigint;
    v_home_epoch:=(p_input->>'homeEpoch')::bigint;holder:=(p_input->>'holderId')::uuid;
    if not a.enabled or a.assignment_epoch<>v_assignment_epoch or h.home_epoch<>v_home_epoch then raise exception 'matrix_denied'; end if;
    select * into l from atum_private.company_ai_leases where executor=p_executor for update;
    if p_input->>'operation'='acquire' then
      if found and l.expires_at>now_at then
        if l.holder=holder then
          return jsonb_build_object('schemaVersion',1,'state','held','executorId',p_executor,
            'holderId',l.holder,'leaseToken',l.token,'leaseGeneration',l.generation,
            'assignmentEpoch',l.assignment_epoch,'homeEpoch',l.home_epoch,
            'acquiredAtMs',floor(extract(epoch from l.acquired_at)*1000),
            'expiresAtMs',floor(extract(epoch from l.expires_at)*1000));
        end if;
        return jsonb_build_object('schemaVersion',1,'state','free',
          'assignmentEpoch',a.assignment_epoch,'homeEpoch',h.home_epoch);
      end if;
      insert into atum_private.cloud_lease_generations(agent,generation,selection_reason)
        values(a.agent,1,'only_eligible') on conflict(agent) do update
          set generation=atum_private.cloud_lease_generations.generation+1,
            selection_reason='only_eligible' returning generation into generation_value;
      insert into atum_private.company_ai_leases(
        executor,assignment_epoch,home_epoch,holder,token,generation,acquired_at,expires_at
      ) values(p_executor,v_assignment_epoch,v_home_epoch,holder,
        replace(gen_random_uuid()::text,'-','')||replace(gen_random_uuid()::text,'-',''),
        generation_value,now_at,now_at+interval '90 seconds')
      on conflict(executor) do update set assignment_epoch=excluded.assignment_epoch,
        home_epoch=excluded.home_epoch,holder=excluded.holder,token=excluded.token,
        generation=excluded.generation,acquired_at=excluded.acquired_at,expires_at=excluded.expires_at
      returning * into l;
    else
      token:=p_input->>'leaseToken';
      if not found or l.assignment_epoch<>v_assignment_epoch or l.home_epoch<>v_home_epoch
        or l.holder<>holder or l.token<>token or l.expires_at<=now_at then raise exception 'matrix_denied'; end if;
      if p_input->>'operation'='release' then
        delete from atum_private.company_ai_leases where executor=p_executor;
        return jsonb_build_object('schemaVersion',1,'state','free',
          'assignmentEpoch',a.assignment_epoch,'homeEpoch',h.home_epoch);
      end if;
      update atum_private.company_ai_leases set expires_at=now_at+interval '90 seconds'
        where executor=p_executor returning * into l;
    end if;
    return jsonb_build_object('schemaVersion',1,'state','held','executorId',p_executor,
      'holderId',l.holder,'leaseToken',l.token,'leaseGeneration',l.generation,
      'assignmentEpoch',l.assignment_epoch,'homeEpoch',l.home_epoch,
      'acquiredAtMs',floor(extract(epoch from l.acquired_at)*1000),
      'expiresAtMs',floor(extract(epoch from l.expires_at)*1000));
  end if;
  if p_resource in ('session_begin','custody') then
    if atum_private.json_int(p_input->'assignmentEpoch',1,9007199254740991) is null
      or atum_private.json_int(p_input->'homeEpoch',1,9007199254740991) is null
      or atum_private.json_int(p_input->'storeGeneration',1,9007199254740991) is null
      or not atum_private.json_uuid(p_input->'holderId')
      or length(p_input->>'leaseToken') not between 32 and 512
      or p_input->>'leaseToken' !~ '^[A-Za-z0-9_-]+$' then raise exception 'matrix_invalid'; end if;
    v_assignment_epoch:=(p_input->>'assignmentEpoch')::bigint;v_home_epoch:=(p_input->>'homeEpoch')::bigint;
    v_store_generation:=(p_input->>'storeGeneration')::bigint;holder:=(p_input->>'holderId')::uuid;token:=p_input->>'leaseToken';
    perform atum_private.company_ai_assert_term(p_controller,p_credential_digest,p_executor,
      v_assignment_epoch,v_home_epoch,holder,token);
    if v_store_generation<>1 then raise exception 'matrix_denied'; end if;
  end if;
  if p_resource='session_begin' then
    if p_input->>'schemaVersion'<>'1' or p_input->>'operation' not in ('create','rotate')
      or not atum_private.json_keys_exact(p_input,array['schemaVersion','operation','assignmentEpoch',
        'homeEpoch','holderId','leaseToken','storeGeneration']) then raise exception 'matrix_invalid'; end if;
    select * into session_op from atum_private.company_ai_session_operations
      where executor=p_executor and state='pending' for update;
    if found then
      if (session_op.action,session_op.assignment_epoch,session_op.home_epoch,session_op.store_generation)
        is distinct from ((p_input->>'operation'),v_assignment_epoch,v_home_epoch,v_store_generation) then
        raise exception 'matrix_request_conflict' using errcode='PT409';
      end if;
      return atum_private.company_ai_binding_private(a)||jsonb_build_object(
        'operationId',session_op.operation,'action',session_op.action,'providerAllowed',false);
    end if;
    if p_input->>'operation'='create' and x.state<>'creating'
      or p_input->>'operation'='rotate' and (x.state<>'active' or x.expires_at<=now_at) then
      raise exception 'matrix_denied';
    end if;
    insert into atum_private.company_ai_session_operations(
      executor,action,assignment_epoch,home_epoch,store_generation
    ) values(p_executor,p_input->>'operation',v_assignment_epoch,v_home_epoch,v_store_generation)
    returning * into session_op;
    update atum.matrix_executors set state=case when session_op.action='create' then 'creating' else 'rotating' end,
      operation_id=session_op.operation,updated_at=now_at where id=p_executor;
    return atum_private.company_ai_binding_private(a)||jsonb_build_object(
      'operationId',session_op.operation,'action',session_op.action,'providerAllowed',true);
  elsif p_resource='session_commit' then
    if not atum_private.json_uuid(p_input->'operationId')
      or p_input->>'sessionId' !~ '^[A-Za-z0-9]{1,255}$'
      or jsonb_typeof(p_input->'expiresAt')<>'string'
      or atum_private.json_int(p_input->'assignmentEpoch',1,9007199254740991) is null
      or atum_private.json_int(p_input->'homeEpoch',1,9007199254740991) is null
      or atum_private.json_int(p_input->'storeGeneration',1,9007199254740991) is null
      or not atum_private.json_uuid(p_input->'holderId')
      or length(p_input->>'leaseToken') not between 32 and 512
      or p_input->>'leaseToken' !~ '^[A-Za-z0-9_-]+$' then raise exception 'matrix_invalid'; end if;
    v_assignment_epoch:=(p_input->>'assignmentEpoch')::bigint;v_home_epoch:=(p_input->>'homeEpoch')::bigint;
    v_store_generation:=(p_input->>'storeGeneration')::bigint;holder:=(p_input->>'holderId')::uuid;token:=p_input->>'leaseToken';
    perform atum_private.company_ai_assert_term(p_controller,p_credential_digest,p_executor,
      v_assignment_epoch,v_home_epoch,holder,token);
    select * into session_op from atum_private.company_ai_session_operations
      where operation=(p_input->>'operationId')::uuid and executor=p_executor for update;
    if not found then raise exception 'matrix_denied'; end if;
    if (session_op.assignment_epoch,session_op.home_epoch,session_op.store_generation)
      is distinct from (v_assignment_epoch,v_home_epoch,v_store_generation) then raise exception 'matrix_denied'; end if;
    if session_op.state='committed' then
      if session_op.session_id=p_input->>'sessionId'
        and session_op.expires_at=(p_input->>'expiresAt')::timestamptz then
        return jsonb_build_object('schemaVersion',1,'committed',true);
      end if;
      raise exception 'matrix_request_conflict' using errcode='PT409';
    end if;
    if session_op.state<>'pending' or (p_input->>'expiresAt')::timestamptz<=now_at
      or (p_input->>'expiresAt')::timestamptz>now_at+interval '1 hour 5 seconds' then raise exception 'matrix_denied'; end if;
    update atum.matrix_executors set state='active',session_id=p_input->>'sessionId',
      expires_at=(p_input->>'expiresAt')::timestamptz,updated_at=now_at where id=p_executor;
    update atum_private.company_ai_session_operations set state='committed',session_id=p_input->>'sessionId',
      expires_at=(p_input->>'expiresAt')::timestamptz,updated_at=now_at where operation=session_op.operation;
    update atum_private.cloud_enrollments set state=case when trust='trusted' then 'active' else 'awaiting_trust' end
      where executor=p_executor;
    update atum_private.company_ai_agents agent_row set state=case
      when agent_row.state='attention' then 'attention'
      when session_op.action='rotate' and enrollment.trust='trusted'
        and exists(select 1 from atum_private.company_ai_custody custody
          where custody.executor=p_executor
            and custody.assignment_epoch=v_assignment_epoch
            and custody.home_epoch=v_home_epoch
            and custody.store_generation=v_store_generation)
        and exists(select 1 from atum_private.company_ai_leases lease
          where lease.executor=p_executor
            and lease.assignment_epoch=v_assignment_epoch
            and lease.home_epoch=v_home_epoch
            and lease.expires_at>clock_timestamp())
        then 'ready'
      else 'preparing'
    end where agent_row.executor=p_executor;
    return jsonb_build_object('schemaVersion',1,'committed',true);
  elsif p_resource='session_abandon' then
    if not atum_private.json_uuid(p_input->'operationId') or not p_input ?& array['sessionId','expiresAt'] then
      raise exception 'matrix_invalid'; end if;
    select * into session_op from atum_private.company_ai_session_operations
      where operation=(p_input->>'operationId')::uuid and executor=p_executor for update;
    if not found or session_op.state not in ('pending','uncertain') then raise exception 'matrix_denied'; end if;
    update atum_private.company_ai_session_operations set state='uncertain',
      session_id=case when p_input->'sessionId'='null'::jsonb then null else p_input->>'sessionId' end,
      expires_at=case when p_input->'expiresAt'='null'::jsonb then null else (p_input->>'expiresAt')::timestamptz end,
      updated_at=now_at where operation=session_op.operation;
    update atum.matrix_executors set state='revoking',session_id=coalesce(p_input->>'sessionId',session_id),
      expires_at=case when p_input->'expiresAt'='null'::jsonb then expires_at else (p_input->>'expiresAt')::timestamptz end,
      updated_at=now_at where id=p_executor;
    update atum_private.cloud_enrollments set state='revoking',trust='recovery_needed' where executor=p_executor;
    update atum_private.company_ai_agents set state='attention' where executor=p_executor;
    delete from atum_private.company_ai_leases where executor=p_executor;
    return jsonb_build_object('schemaVersion',1,'abandoned',true);
  elsif p_resource='session_revoked' then
    if p_input->>'sessionId' !~ '^[A-Za-z0-9]{1,255}$' then raise exception 'matrix_invalid'; end if;
    update atum.matrix_executors set state='revoked',expires_at=null,updated_at=now_at
      where id=p_executor and state='revoking' and session_id=p_input->>'sessionId';
    if not found then raise exception 'matrix_denied'; end if;
    update atum_private.company_ai_session_operations set state='revoked',updated_at=now_at
      where executor=p_executor and state='uncertain' and session_id=p_input->>'sessionId';
    update atum_private.cloud_enrollments set state='revoked',trust='recovery_needed' where executor=p_executor;
    return jsonb_build_object('schemaVersion',1,'revoked',true);
  elsif p_resource='custody' then
    if p_input->>'schemaVersion'<>'1' or p_input->>'operation' not in ('get','put')
      or not atum_private.json_keys_exact(p_input,
        case when p_input->>'operation'='get' then array['schemaVersion','operation','assignmentEpoch','homeEpoch',
          'holderId','leaseToken','storeGeneration'] else array['schemaVersion','operation','assignmentEpoch','homeEpoch',
          'holderId','leaseToken','storeGeneration','expectedGeneration','sealedCiphertext'] end)
      or p_input->>'operation'='put' and (atum_private.json_int(p_input->'expectedGeneration',0,9007199254740991) is null
        or jsonb_typeof(p_input->'sealedCiphertext')<>'string'
        or length(p_input->>'sealedCiphertext') not between 1 and 16777216) then raise exception 'matrix_invalid'; end if;
    select * into c from atum_private.company_ai_custody where executor=p_executor
      and assignment_epoch=v_assignment_epoch and home_epoch=v_home_epoch for update;
    if p_input->>'operation'='put' then
      if found and c.sealed_ciphertext<>p_input->>'sealedCiphertext' then
        raise exception 'matrix_request_conflict' using errcode='PT409';
      end if;
      if not found and (p_input->>'expectedGeneration')::bigint<>0 then
        raise exception 'matrix_request_conflict' using errcode='PT409';
      end if;
      if not found then
        insert into atum_private.company_ai_custody(
          executor,assignment_epoch,home_epoch,store_generation,generation,sealed_ciphertext
        ) values(p_executor,v_assignment_epoch,v_home_epoch,v_store_generation,1,p_input->>'sealedCiphertext')
        returning * into c;
      end if;
      if x.state='active' and x.expires_at>now_at then
        update atum_private.cloud_enrollments set trust='trusted',state='active' where executor=p_executor;
        update atum_private.company_ai_agents set state='ready'
          where executor=p_executor and state<>'attention';
      end if;
    end if;
    if c.executor is null then
      return jsonb_build_object('schemaVersion',1,'state','empty','executorId',p_executor,
        'assignmentEpoch',v_assignment_epoch,'homeEpoch',v_home_epoch,'storeGeneration',v_store_generation,
        'custodyGeneration',0,'sealedCiphertext',null);
    end if;
    return jsonb_build_object('schemaVersion',1,'state','published','executorId',p_executor,
      'assignmentEpoch',v_assignment_epoch,'homeEpoch',v_home_epoch,'storeGeneration',v_store_generation,
      'custodyGeneration',c.generation,'sealedCiphertext',c.sealed_ciphertext);
  end if;
  raise exception 'matrix_invalid';
end $$;

-- CREATE OR REPLACE preserves the 0321 owner and closed EXECUTE grants.
commit;
