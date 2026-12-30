-- Forward-only remediation for the device transport trust root. Pairing misses
-- must persist even though the exchange is rejected, credential rotation is a
-- first-class server operation, and provider receipt identity/timestamps stay
-- server-owned.

-- The isolated staging ledger records 0030 even though its
-- device_installations.capabilities column is absent. Restore that exact
-- server-owned transport state before any 0032 function can depend on the
-- installation row type. Clean lineages already have the column, so this is an
-- idempotent no-op there.
alter table atum.device_installations
  add column if not exists capabilities text[] not null default array[]::text[];

alter table atum.device_installations
  alter column capabilities set default array[]::text[],
  alter column capabilities set not null;

do $$
begin
  if exists (
    select 1
    from pg_constraint
    where conrelid = 'atum.device_installations'::regclass
      and conname = 'device_installations_capabilities_check'
      and pg_get_constraintdef(oid) <> 'CHECK ((cardinality(capabilities) <= 256))'
  ) then
    raise exception 'device_installations_capabilities_check has an unexpected definition'
      using errcode = '55000';
  end if;

  if not exists (
    select 1
    from pg_constraint
    where conrelid = 'atum.device_installations'::regclass
      and conname = 'device_installations_capabilities_check'
  ) then
    alter table atum.device_installations
      add constraint device_installations_capabilities_check
      check (cardinality(capabilities) <= 256) not valid;
  end if;

  alter table atum.device_installations
    validate constraint device_installations_capabilities_check;
end;
$$;

alter table atum.device_pairings
  add column failed_attempts integer not null default 0 check (failed_attempts between 0 and 5);

create table atum.device_pairing_exchange_attempts (
  user_id uuid not null references auth.users(id) on delete cascade,
  source_digest bytea not null check (octet_length(source_digest)=32),
  failed_attempts integer not null check (failed_attempts between 1 and 5),
  window_started_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  primary key (user_id,source_digest)
);
alter table atum.device_pairing_exchange_attempts enable row level security;
revoke all on atum.device_pairing_exchange_attempts from public,anon,authenticated,service_role;

drop function atum.exchange_device_pairing(bytea,bytea,bytea,text,text,text,text,uuid[]);

create or replace function atum.exchange_device_pairing(
  target_code_digest bytea,target_nonce_digest bytea,target_credential_digest bytea,
  target_device_name text,target_client_version text,target_device_model text,target_os_version text,
  target_source_digest bytea,target_owner_user_ids uuid[]
)
returns jsonb language plpgsql security definer set search_path='' as $$
declare pairing atum.device_pairings%rowtype; installation atum.device_installations%rowtype; credential atum.device_credentials%rowtype;
  rotating boolean:=false; prior_installation_state text; source_failures integer; attempt_owner_id uuid;
begin
  if octet_length(target_code_digest)<>32 or octet_length(target_nonce_digest)<>32 or octet_length(target_credential_digest)<>32
     or octet_length(target_source_digest)<>32
     or char_length(trim(target_device_name)) not between 1 and 100 or char_length(target_client_version) not between 1 and 100
     or target_client_version ~ '[[:space:]]' then raise exception 'invalid_pairing_exchange' using errcode='22023'; end if;
  select * into pairing from atum.device_pairings
    where code_digest=target_code_digest and user_id=any(coalesce(target_owner_user_ids,array[]::uuid[])) and state='issued'
    order by issued_at desc limit 1 for update;
  if pairing.id is null then
    select * into pairing from atum.device_pairings
      where code_digest=target_code_digest and user_id=any(coalesce(target_owner_user_ids,array[]::uuid[]))
      order by issued_at desc limit 1 for update;
  end if;
  if pairing.id is null then
    -- The keyed code digest is uniformly distributed and opaque to callers.
    -- Partition an unknown miss to exactly one configured owner so a request
    -- never consumes every owner's attempt budget deployment-wide.
    select owner_id into attempt_owner_id
      from unnest(coalesce(target_owner_user_ids,array[]::uuid[])) owner_id
      order by sha256(target_code_digest||uuid_send(owner_id)) limit 1;
    insert into atum.device_pairing_exchange_attempts(user_id,source_digest,failed_attempts)
      select attempt_owner_id,target_source_digest,1 where attempt_owner_id is not null
      on conflict(user_id,source_digest) do update set
        failed_attempts=case
          when atum.device_pairing_exchange_attempts.window_started_at<=now()-interval '60 seconds' then 1
          else least(atum.device_pairing_exchange_attempts.failed_attempts+1,5) end,
        window_started_at=case
          when atum.device_pairing_exchange_attempts.window_started_at<=now()-interval '60 seconds' then now()
          else atum.device_pairing_exchange_attempts.window_started_at end,
        updated_at=now();
    return jsonb_build_object('error','pairing_not_found');
  end if;
  select failed_attempts into source_failures from atum.device_pairing_exchange_attempts
    where user_id=pairing.user_id and source_digest=target_source_digest
      and window_started_at>now()-interval '60 seconds' for update;
  if coalesce(source_failures,0)>=5 then return jsonb_build_object('error','pairing_not_found'); end if;
  if pairing.state='exchanged' then raise exception 'pairing_consumed' using errcode='23505'; end if;
  if pairing.state<>'issued' or pairing.expires_at<=now() then
    if pairing.state='issued' then update atum.device_pairings set state='expired' where id=pairing.id; end if;
    raise exception 'pairing_expired' using errcode='22023';
  end if;
  select * into installation from atum.device_installations
    where user_id=pairing.user_id and installation_nonce_digest=target_nonce_digest for update;
  if installation.id is null then
    insert into atum.device_installations(user_id,pairing_id,installation_nonce_digest,display_name,device_model,os_version,client_version)
      values(pairing.user_id,pairing.id,target_nonce_digest,trim(target_device_name),nullif(trim(target_device_model),''),nullif(trim(target_os_version),''),target_client_version)
      returning * into installation;
  else
    prior_installation_state:=installation.state;
    update atum.device_credentials set state='rotated',rotated_at=now()
      where installation_id=installation.id and state='active';
    rotating:=found;
    if prior_installation_state not in ('paired','online','revoked','unpaired') then
      raise exception 'device_state_invalid' using errcode='42501';
    end if;
    update atum.device_installations set pairing_id=pairing.id,display_name=trim(target_device_name),
      device_model=nullif(trim(target_device_model),''),os_version=nullif(trim(target_os_version),''),
      client_version=target_client_version,state='paired',paired_at=now(),last_seen_at=null,
      revoked_at=null,unpaired_at=null,updated_at=now()
      where id=installation.id returning * into installation;
    delete from atum.device_presence where installation_id=installation.id;
  end if;
  insert into atum.device_credentials(installation_id,credential_digest,expires_at)
    values(installation.id,target_credential_digest,least(now()+interval '7 days',installation.paired_at+interval '30 days')) returning * into credential;
  update atum.device_pairings set state='exchanged',exchanged_at=now(),installation_id=installation.id where id=pairing.id;
  insert into atum.device_audit_events(installation_id,pairing_id,user_id,event_type,details)
    values(installation.id,pairing.id,pairing.user_id,'pairing_exchanged',
      case when prior_installation_state in ('revoked','unpaired')
        then jsonb_build_object('reactivated_from',prior_installation_state) else '{}'::jsonb end);
  if rotating then
    insert into atum.device_audit_events(installation_id,pairing_id,user_id,event_type)
      values(installation.id,pairing.id,pairing.user_id,'credential_rotated');
  end if;
  return jsonb_build_object('installation_id',installation.id,'credential_expires_at',credential.expires_at,'heartbeat_interval_seconds',30);
end; $$;

create function atum.rotate_device_credential(
  target_credential_digest bytea,target_new_credential_digest bytea,target_owner_user_ids uuid[]
)
returns jsonb language plpgsql security definer set search_path='' as $$
declare current_credential atum.device_credentials%rowtype; active_credential atum.device_credentials%rowtype;
  installation atum.device_installations%rowtype; rotated_time timestamptz:=now();
begin
  if octet_length(target_credential_digest)<>32 or octet_length(target_new_credential_digest)<>32
     or target_credential_digest=target_new_credential_digest then
    raise exception 'invalid_credential_rotation' using errcode='22023';
  end if;
  select credential.* into current_credential from atum.device_credentials credential
    join atum.device_installations candidate on candidate.id=credential.installation_id
    where credential.credential_digest=target_credential_digest
      and credential.expires_at>rotated_time
      and candidate.user_id=any(coalesce(target_owner_user_ids,array[]::uuid[]))
      and candidate.state in ('paired','online')
      and (credential.state='active' or (credential.state='rotated' and credential.rotated_at>rotated_time-interval '5 minutes'))
    for update of credential;
  if current_credential.id is null then raise exception 'device_unauthorized' using errcode='28000'; end if;
  select * into installation from atum.device_installations where id=current_credential.installation_id for update;
  select * into active_credential from atum.device_credentials
    where installation_id=installation.id and state='active' for update;
  if current_credential.state='rotated' then
    if active_credential.credential_digest=target_new_credential_digest then
      return jsonb_build_object('installation_id',installation.id,'credential_expires_at',active_credential.expires_at,
        'rotated_grace_expires_at',current_credential.rotated_at+interval '5 minutes','replayed',true);
    end if;
    raise exception 'credential_rotation_conflict' using errcode='23505';
  else
    update atum.device_credentials set state='rotated',rotated_at=rotated_time where id=current_credential.id;
  end if;
  insert into atum.device_credentials(installation_id,credential_digest,expires_at)
    values(installation.id,target_new_credential_digest,
      least(rotated_time+interval '7 days',installation.paired_at+interval '30 days')) returning * into active_credential;
  insert into atum.device_audit_events(installation_id,user_id,event_type)
    values(installation.id,installation.user_id,'credential_rotated');
  return jsonb_build_object('installation_id',installation.id,'credential_expires_at',active_credential.expires_at,
    'rotated_grace_expires_at',rotated_time+interval '5 minutes','replayed',false);
end; $$;

create or replace function atum.settle_device_execution(
  target_credential_digest bytea,target_execution_id uuid,target_boot_id text,target_lease_token uuid,target_lease_fence bigint,
  target_outcome text,target_message text,target_resource_refs jsonb,target_failure jsonb,target_completed_at timestamptz,target_fingerprint text,
  target_owner_user_ids uuid[]
)
returns jsonb language plpgsql security definer set search_path='' as $$
declare attempt_id uuid; authenticated_installation_id uuid; execution atum.action_executions%rowtype; proposal atum.action_proposals%rowtype; receipt atum.action_receipts%rowtype;
  terminal_state text; accepted_at timestamptz:=now(); bounded_completed_at timestamptz;
begin
  authenticated_installation_id:=atum.resolve_device_installation(target_credential_digest,'settle',target_owner_user_ids);
  if authenticated_installation_id is null then raise exception 'device_unauthorized' using errcode='28000'; end if;
  select id into attempt_id from atum.action_execution_attempts where execution_id=target_execution_id
    and device_installation_id=authenticated_installation_id and boot_id=target_boot_id
    and lease_token=target_lease_token and lease_fence=target_lease_fence for update;
  if attempt_id is null then raise exception 'lease_conflict' using errcode='40001'; end if;
  select * into receipt from atum.action_receipts where execution_id=target_execution_id;
  if receipt.id is not null then
    if receipt.settlement_fingerprint<>target_fingerprint then raise exception 'settlement_idempotency_conflict' using errcode='23505'; end if;
    return jsonb_build_object('execution_id',target_execution_id,'receipt_id',receipt.id,'authoritative_state',receipt.outcome,'replayed',true);
  end if;
  attempt_id:=atum.require_device_lease(target_credential_digest,target_execution_id,target_boot_id,target_lease_token,target_lease_fence,'settle',target_owner_user_ids);
  if target_outcome not in ('succeeded','partial','failed','cancelled') or target_fingerprint !~ '^[0-9a-f]{64}$'
     or jsonb_typeof(target_resource_refs)<>'array' or jsonb_array_length(target_resource_refs)>16
     or (target_outcome='failed')<>(target_failure is not null)
     or target_completed_at<now()-interval '5 minutes' or target_completed_at>now()+interval '5 minutes'
     then raise exception 'invalid_settlement' using errcode='22023'; end if;
  select * into execution from atum.action_executions where id=target_execution_id for update;
  select * into proposal from atum.action_proposals where id=execution.proposal_id;
  bounded_completed_at:=least(greatest(target_completed_at,execution.approved_at),accepted_at);
  terminal_state:=target_outcome;
  insert into atum.action_receipts(execution_id,proposal_id,app_id,app_version_id,identity_subject_id,request_fingerprint,scope_fingerprint,
    settlement_fingerprint,outcome,message,resource_refs,failure,completed_at)
    values(execution.id,proposal.id,execution.app_id,execution.app_version_id,execution.identity_subject_id,proposal.request_fingerprint,proposal.scope_fingerprint,
      target_fingerprint,target_outcome,trim(target_message),target_resource_refs,target_failure,bounded_completed_at) returning * into receipt;
  update atum.action_executions set state=terminal_state,completed_at=bounded_completed_at,updated_at=accepted_at where id=execution.id;
  update atum.action_execution_attempts set state='settled',settled_at=now() where id=attempt_id;
  insert into atum.action_audit_events(proposal_id,execution_id,user_id,app_id,event_type,details)
    values(proposal.id,execution.id,proposal.user_id,proposal.app_id,'settled',jsonb_build_object('outcome',target_outcome,'receipt_id',receipt.id));
  if target_outcome='failed' then
    insert into atum.messages(conversation_id,sender_type,sender_id,content,metadata) values(
      proposal.conversation_id,'assistant','assistant',
      case when proposal.locale like 'en%' then
        'I couldn''t finish this. I kept the scope unchanged and recorded the cause for you to review or retry.'
      else 'Mình chưa làm xong việc này. Mình đã giữ nguyên phạm vi và ghi lại nguyên nhân để bạn xem hoặc thử lại.' end,
      jsonb_build_object('copy_key','failure.owner_message','proposal_id',proposal.id,'execution_id',execution.id,
        'outcome_message',target_failure->>'outcome_message','action_failure',true));
  end if;
  return jsonb_build_object('execution_id',execution.id,'receipt_id',receipt.id,'authoritative_state',terminal_state,'replayed',false);
end; $$;

create or replace function atum.settle_provider_action_execution(
  target_user_id uuid,target_execution_id uuid,target_response jsonb,target_settlement_fingerprint text
)
returns jsonb language plpgsql security definer set search_path='' as $$
declare execution atum.action_executions%rowtype; proposal atum.action_proposals%rowtype; existing atum.action_receipts%rowtype;
  receipt_payload jsonb; result_payload jsonb; terminal_state text; wire_subject_id text; created atum.action_receipts%rowtype;
  accepted_at timestamptz:=now(); bounded_started_at timestamptz; bounded_completed_at timestamptz;
begin
  select * into execution from atum.action_executions where id=target_execution_id and user_id=target_user_id for update;
  if execution.id is null then return null; end if;
  select * into proposal from atum.action_proposals where id=execution.proposal_id;
  select subject_token into wire_subject_id from atum.app_subjects where id=execution.identity_subject_id;
  select * into existing from atum.action_receipts where execution_id=execution.id;
  if existing.id is not null then
    if existing.settlement_fingerprint<>target_settlement_fingerprint then raise exception 'settlement_idempotency_conflict' using errcode='23505'; end if;
    return jsonb_build_object('execution_id',execution.id,'receipt_id',existing.id,'authoritative_state',existing.outcome,'replayed',true);
  end if;
  receipt_payload:=target_response->'receipt'; result_payload:=receipt_payload->'result';
  if execution.executor_kind<>'provider' or execution.state not in ('waiting','uncertain')
    or target_settlement_fingerprint !~ '^[0-9a-f]{64}$'
    or (target_response->>'protocol')::integer<>0
    or (receipt_payload->>'execution_id')::uuid<>execution.id or (receipt_payload->>'proposal_id')::uuid<>proposal.id
    or (receipt_payload->>'app_id')::uuid<>execution.app_id or (receipt_payload->>'app_version_id')::uuid<>execution.app_version_id
    or receipt_payload->>'request_fingerprint'<>execution.request_fingerprint
    or receipt_payload->>'scope_fingerprint'<>execution.scope_fingerprint
    or receipt_payload->>'subject_id'<>wire_subject_id
    or receipt_payload->>'action_id'<>proposal.action_id
    or jsonb_typeof(result_payload->'resource_refs')<>'array' then
    raise exception 'invalid_provider_settlement' using errcode='22023';
  end if;
  terminal_state:=receipt_payload->>'outcome';
  if terminal_state not in ('succeeded','partial','failed','cancelled') then raise exception 'invalid_provider_settlement' using errcode='22023'; end if;
  bounded_completed_at:=least(greatest((receipt_payload->>'completed_at')::timestamptz,execution.approved_at),accepted_at);
  bounded_started_at:=least(greatest((receipt_payload->>'started_at')::timestamptz,execution.approved_at),bounded_completed_at);
  insert into atum.action_receipts(
    execution_id,proposal_id,app_id,app_version_id,identity_subject_id,request_fingerprint,scope_fingerprint,
    settlement_fingerprint,outcome,message,resource_refs,failure,completed_at
  ) values(
    execution.id,proposal.id,execution.app_id,execution.app_version_id,
    execution.identity_subject_id,execution.request_fingerprint,execution.scope_fingerprint,target_settlement_fingerprint,
    terminal_state,result_payload->>'message',coalesce(result_payload->'resource_refs','[]'::jsonb),
    case when terminal_state='failed' then jsonb_build_object('code',result_payload->>'code','outcome_message',result_payload->>'message','retryable',false) else null end,
    bounded_completed_at
  ) returning * into created;
  update atum.action_executions set state=terminal_state,started_at=coalesce(started_at,bounded_started_at),
    completed_at=created.completed_at,updated_at=accepted_at where id=execution.id;
  if terminal_state='failed' then
    insert into atum.messages(conversation_id,sender_type,sender_id,content,metadata) values(
      proposal.conversation_id,'assistant','assistant',
      case when proposal.locale like 'en%' then 'I couldn''t finish this. I recorded the cause for review or retry.'
           else 'Mình chưa làm xong việc này. Mình đã ghi lại nguyên nhân để bạn xem hoặc thử lại.' end,
      jsonb_build_object('copy_key','failure.owner_message','proposal_id',proposal.id,'execution_id',execution.id,
        'outcome_message',result_payload->>'message','action_failure',true));
  end if;
  insert into atum.action_audit_events(proposal_id,execution_id,user_id,app_id,event_type,details)
    values(proposal.id,execution.id,proposal.user_id,proposal.app_id,'settled',jsonb_build_object('outcome',terminal_state,'receipt_id',created.id));
  return jsonb_build_object('execution_id',execution.id,'receipt_id',created.id,'authoritative_state',terminal_state,'replayed',false);
end; $$;

revoke all on function atum.exchange_device_pairing(bytea,bytea,bytea,text,text,text,text,bytea,uuid[]) from public,anon,authenticated,service_role;
revoke all on function atum.rotate_device_credential(bytea,bytea,uuid[]) from public,anon,authenticated,service_role;
revoke all on function atum.settle_device_execution(bytea,uuid,text,uuid,bigint,text,text,jsonb,jsonb,timestamptz,text,uuid[]) from public,anon,authenticated,service_role;
revoke all on function atum.settle_provider_action_execution(uuid,uuid,jsonb,text) from public,anon,authenticated,service_role;
grant execute on function atum.exchange_device_pairing(bytea,bytea,bytea,text,text,text,text,bytea,uuid[]) to service_role;
grant execute on function atum.rotate_device_credential(bytea,bytea,uuid[]) to service_role;
grant execute on function atum.settle_device_execution(bytea,uuid,text,uuid,bigint,text,text,jsonb,jsonb,timestamptz,text,uuid[]) to service_role;
grant execute on function atum.settle_provider_action_execution(uuid,uuid,jsonb,text) to service_role;
