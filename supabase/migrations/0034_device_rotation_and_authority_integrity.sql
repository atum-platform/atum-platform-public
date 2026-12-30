-- Round-3 server remediation. Credential successors remain random while a
-- short-lived, server-held pending record makes lost-response retries
-- idempotent. Rotated credentials retain only in-flight authority, pairing
-- miss accounting is source-global, device capabilities follow the owner's
-- active app installations, and the signing authority receives exact bytes.

alter table atum.device_credentials
  add column pending_rotation_key_digest bytea check (
    pending_rotation_key_digest is null or octet_length(pending_rotation_key_digest)=32
  ),
  add column pending_credential_digest bytea check (
    pending_credential_digest is null or octet_length(pending_credential_digest)=32
  ),
  add column pending_credential_envelope text check (
    pending_credential_envelope is null or octet_length(pending_credential_envelope) between 1 and 1024
  ),
  add constraint device_credentials_pending_rotation_complete check (
    (pending_rotation_key_digest is null and pending_credential_digest is null and pending_credential_envelope is null)
    or (pending_rotation_key_digest is not null and pending_credential_digest is not null and pending_credential_envelope is not null)
  );

-- This table holds only a one-minute abuse window, so discard the old
-- per-owner partitioning while changing it to one five-attempt source budget.
truncate table atum.device_pairing_exchange_attempts;
alter table atum.device_pairing_exchange_attempts
  drop constraint device_pairing_exchange_attempts_pkey,
  drop column user_id,
  add primary key (source_digest);

create or replace function atum.exchange_device_pairing_transport_internal(
  target_code_digest bytea,target_nonce_digest bytea,target_credential_digest bytea,
  target_device_name text,target_client_version text,target_device_model text,target_os_version text,
  target_source_digest bytea,target_owner_user_ids uuid[]
)
returns jsonb language plpgsql security definer set search_path='' as $$
declare pairing atum.device_pairings%rowtype; installation atum.device_installations%rowtype; credential atum.device_credentials%rowtype;
  rotating boolean:=false; prior_installation_state text; source_failures integer;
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
    insert into atum.device_pairing_exchange_attempts(source_digest,failed_attempts)
      values(target_source_digest,1)
      on conflict(source_digest) do update set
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
    where source_digest=target_source_digest and window_started_at>now()-interval '60 seconds' for update;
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
    update atum.device_credentials set state='rotated',rotated_at=now(),
      pending_rotation_key_digest=null,pending_credential_digest=null,pending_credential_envelope=null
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

drop function atum.rotate_device_credential(bytea,bytea,uuid[]);
create function atum.rotate_device_credential(
  target_credential_digest bytea,target_idempotency_key_digest bytea,target_new_credential_digest bytea,
  target_new_credential_envelope text,target_owner_user_ids uuid[]
)
returns jsonb language plpgsql security definer set search_path='' as $$
declare current_credential atum.device_credentials%rowtype; active_credential atum.device_credentials%rowtype;
  installation atum.device_installations%rowtype; rotated_time timestamptz:=now();
begin
  if octet_length(target_credential_digest)<>32 or octet_length(target_idempotency_key_digest)<>32
     or octet_length(target_new_credential_digest)<>32 or target_credential_digest=target_new_credential_digest
     or target_new_credential_envelope is null or octet_length(target_new_credential_envelope) not between 1 and 1024 then
    raise exception 'invalid_credential_rotation' using errcode='22023';
  end if;
  update atum.device_credentials set
    pending_rotation_key_digest=null,pending_credential_digest=null,pending_credential_envelope=null
    where installation_id=(select candidate.installation_id from atum.device_credentials candidate
        where candidate.credential_digest=target_credential_digest limit 1)
      and pending_rotation_key_digest is not null
      and state='rotated' and rotated_at<=rotated_time-interval '5 minutes';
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
    if current_credential.pending_rotation_key_digest is null then
      raise exception 'device_unauthorized' using errcode='28000';
    end if;
    if current_credential.pending_rotation_key_digest=target_idempotency_key_digest
       and current_credential.pending_credential_digest=active_credential.credential_digest then
      return jsonb_build_object('installation_id',installation.id,'credential_expires_at',active_credential.expires_at,
        'rotated_grace_expires_at',current_credential.rotated_at+interval '5 minutes','replayed',true,
        'pending_credential_digest',current_credential.pending_credential_digest,
        'credential_envelope',current_credential.pending_credential_envelope);
    end if;
    update atum.device_credentials set state='revoked',revoked_at=rotated_time
      where installation_id=installation.id and state in ('active','rotated');
    update atum.device_installations set state='revoked',revoked_at=rotated_time,updated_at=rotated_time
      where id=installation.id;
    delete from atum.device_presence where installation_id=installation.id;
    insert into atum.device_audit_events(installation_id,user_id,event_type,details)
      values(installation.id,installation.user_id,'revoked',jsonb_build_object('reason','credential_rotation_conflict'));
    return jsonb_build_object('error','credential_rotation_conflict');
  end if;
  update atum.device_credentials set state='rotated',rotated_at=rotated_time,
    pending_rotation_key_digest=target_idempotency_key_digest,
    pending_credential_digest=target_new_credential_digest,
    pending_credential_envelope=target_new_credential_envelope
    where id=current_credential.id returning * into current_credential;
  insert into atum.device_credentials(installation_id,credential_digest,expires_at)
    values(installation.id,target_new_credential_digest,
      least(rotated_time+interval '7 days',installation.paired_at+interval '30 days')) returning * into active_credential;
  insert into atum.device_audit_events(installation_id,user_id,event_type)
    values(installation.id,installation.user_id,'credential_rotated');
  return jsonb_build_object('installation_id',installation.id,'credential_expires_at',active_credential.expires_at,
    'rotated_grace_expires_at',rotated_time+interval '5 minutes','replayed',false,
    'pending_credential_digest',current_credential.pending_credential_digest,
    'credential_envelope',current_credential.pending_credential_envelope);
end; $$;

create or replace function atum.record_device_heartbeat(
  target_credential_digest bytea,target_boot_id text,target_presence text,target_client_version text,
  target_sent_at timestamptz,target_active_execution_id uuid,target_owner_user_ids uuid[]
)
returns jsonb language plpgsql security definer set search_path='' as $$
declare resolved_installation_id uuid; accepted timestamptz:=now(); credential_expiry timestamptz; presented_credential_state text;
begin
  resolved_installation_id:=atum.resolve_device_installation(target_credential_digest,'heartbeat',target_owner_user_ids);
  if resolved_installation_id is null then raise exception 'device_unauthorized' using errcode='28000'; end if;
  update atum.device_credentials set
    pending_rotation_key_digest=null,pending_credential_digest=null,pending_credential_envelope=null
    where installation_id=resolved_installation_id and pending_rotation_key_digest is not null
      and state='rotated' and rotated_at<=accepted-interval '5 minutes';
  if target_presence not in ('online','running','partial','uncertain') or char_length(target_boot_id) not between 1 and 200 then
    raise exception 'invalid_heartbeat' using errcode='22023';
  end if;
  if target_active_execution_id is not null and not exists(
    select 1 from atum.action_execution_attempts attempt where attempt.execution_id=target_active_execution_id
      and attempt.device_installation_id=resolved_installation_id and attempt.state in ('claimed','running','uncertain')
  ) then raise exception 'invalid_active_execution' using errcode='22023'; end if;
  insert into atum.device_presence(installation_id,boot_id,presence,client_version,active_execution_id,client_sent_at,last_heartbeat_at,expires_at)
    values(resolved_installation_id,target_boot_id,target_presence,target_client_version,target_active_execution_id,target_sent_at,accepted,accepted+interval '75 seconds')
    on conflict(installation_id) do update set boot_id=excluded.boot_id,presence=excluded.presence,client_version=excluded.client_version,
      active_execution_id=excluded.active_execution_id,client_sent_at=excluded.client_sent_at,last_heartbeat_at=excluded.last_heartbeat_at,expires_at=excluded.expires_at;
  update atum.device_installations set state='online',last_seen_at=accepted,client_version=target_client_version,updated_at=accepted where id=resolved_installation_id;
  select expires_at into credential_expiry from atum.device_credentials where installation_id=resolved_installation_id and state='active';
  select state into presented_credential_state from atum.device_credentials where credential_digest=target_credential_digest;
  insert into atum.device_audit_events(installation_id,event_type,details) values(resolved_installation_id,'heartbeat',jsonb_build_object('presence',target_presence));
  return jsonb_build_object('accepted_at',accepted,'next_heartbeat_seconds',30,'credential_state',
    case when presented_credential_state='rotated' or credential_expiry<accepted+interval '24 hours' then 'rotate' else 'active' end);
end; $$;

create or replace function atum.resolve_device_installation(target_credential_digest bytea,required_scope text,target_owner_user_ids uuid[])
returns uuid language sql stable security definer set search_path='' as $$
  select installation.id from atum.device_credentials credential
  join atum.device_installations installation on installation.id=credential.installation_id
  where credential.credential_digest=target_credential_digest
    and (credential.state='active' or (
      credential.state='rotated' and credential.rotated_at>now()-interval '5 minutes'
        and required_scope in ('heartbeat','renew','progress','settle')
    ))
    and credential.expires_at>now() and required_scope=any(credential.scopes)
    and installation.user_id=any(coalesce(target_owner_user_ids,array[]::uuid[]))
    and installation.state in ('paired','online')
    and now()<installation.paired_at+interval '30 days';
$$;

create or replace function atum.claim_device_execution_transport_internal(
  target_credential_digest bytea,target_boot_id text,target_capabilities text[],target_client_version text,target_owner_user_ids uuid[]
)
returns jsonb language plpgsql security definer set search_path='' as $$
declare installation atum.device_installations%rowtype; execution atum.action_executions%rowtype; proposal atum.action_proposals%rowtype;
  attempt atum.action_execution_attempts%rowtype; lease uuid; source_message atum.messages%rowtype;
  wire_subject_id text; reconciling boolean:=false;
begin
  select * into installation from atum.device_installations where id=atum.resolve_device_installation(target_credential_digest,'claim',target_owner_user_ids) for update;
  if installation.id is null then raise exception 'device_unauthorized' using errcode='28000'; end if;
  if char_length(target_boot_id) not between 1 and 200
     or char_length(target_client_version) not between 1 and 100 or target_client_version ~ '[[:space:]]'
    then raise exception 'invalid_claim' using errcode='22023'; end if;
  select coalesce(array_agg(distinct capability.action_kind order by capability.action_kind),array[]::text[])
    into installation.capabilities
    from atum.app_version_action_capabilities capability
    join atum.app_versions version on version.id=capability.app_version_id and version.status='approved'
    join atum.apps app on app.id=capability.app_id and app.status='active' and app.active_version_id=version.id
    join atum.app_installations app_installation on app_installation.app_id=app.id
      and app_installation.user_id=installation.user_id and app_installation.status='active'
    where capability.executor_kind='device' and capability.policy_expires_at>now();
  update atum.device_installations set client_version=target_client_version,capabilities=installation.capabilities,updated_at=now() where id=installation.id;
  update atum.action_execution_attempts set state='uncertain'
    where device_installation_id=installation.id and state in ('claimed','running') and lease_expires_at<=now();
  update atum.action_executions current_execution set state='uncertain',updated_at=now()
    where current_execution.id in (
      select expired_attempt.execution_id from atum.action_execution_attempts expired_attempt
      where expired_attempt.device_installation_id=installation.id and expired_attempt.state='uncertain' and expired_attempt.lease_expires_at<=now()
    ) and current_execution.state in ('claimed','running');
  update atum.action_execution_attempts expired_attempt set state='cancelled'
    from atum.action_executions expired_execution,atum.action_proposals expired_proposal
    where expired_attempt.execution_id=expired_execution.id and expired_execution.proposal_id=expired_proposal.id
      and expired_execution.user_id=installation.user_id and expired_execution.state in ('claimed','running','uncertain')
      and expired_attempt.state in ('claimed','running','uncertain') and expired_proposal.expires_at<=now();
  update atum.action_executions expired_execution set state='interrupted',completed_at=now(),updated_at=now()
    from atum.action_proposals expired_proposal
    where expired_execution.proposal_id=expired_proposal.id and expired_execution.user_id=installation.user_id
      and expired_execution.state in ('queued','waiting','claimed','running','uncertain') and expired_proposal.expires_at<=now();
  select attempt_entry.* into attempt from atum.action_execution_attempts attempt_entry
  join atum.action_executions current_execution on current_execution.id=attempt_entry.execution_id
  join atum.action_proposals current_proposal on current_proposal.id=current_execution.proposal_id
  where attempt_entry.device_installation_id=installation.id and attempt_entry.boot_id=target_boot_id
    and attempt_entry.state in ('claimed','running','uncertain') and attempt_entry.lease_expires_at>now()
    and current_execution.state in ('claimed','running','uncertain') and current_proposal.expires_at>now()
    order by attempt_entry.claimed_at desc limit 1;
  if attempt.id is null then
    update atum.action_proposals set state='expired',decided_at=now(),updated_at=now()
      where user_id=installation.user_id and state='proposed' and expires_at<=now();
    select candidate.* into execution from atum.action_executions candidate
    join atum.action_proposals action on action.id=candidate.proposal_id
    join atum.app_installations identity on identity.id=candidate.identity_installation_id and identity.status='active'
    join atum.apps app on app.id=candidate.app_id and app.status='active' and app.active_version_id=candidate.app_version_id
    where candidate.user_id=installation.user_id and candidate.state='uncertain' and candidate.executor_kind='device'
      and (candidate.approved_scope->>'expires_at')::timestamptz>now() and action.kind=any(installation.capabilities)
      and candidate.execution_request_signature is not null
      and exists(select 1 from atum.action_execution_attempts prior_attempt
        where prior_attempt.execution_id=candidate.id and prior_attempt.device_installation_id=installation.id
          and prior_attempt.state='uncertain' and prior_attempt.lease_expires_at<=now())
    order by candidate.updated_at,candidate.id for update of candidate skip locked limit 1;
    if execution.id is not null then reconciling:=true; end if;
    if execution.id is null then
      select candidate.* into execution from atum.action_executions candidate
      join atum.action_proposals action on action.id=candidate.proposal_id
      join atum.app_installations identity on identity.id=candidate.identity_installation_id and identity.status='active'
      join atum.apps app on app.id=candidate.app_id and app.status='active' and app.active_version_id=candidate.app_version_id
      where candidate.user_id=installation.user_id and candidate.state in ('queued','waiting') and candidate.executor_kind='device'
        and (candidate.approved_scope->>'expires_at')::timestamptz>now() and action.kind=any(installation.capabilities)
        and candidate.execution_request_signature is not null
      order by candidate.queued_at,candidate.id for update of candidate skip locked limit 1;
    end if;
    if execution.id is null then return jsonb_build_object('result','none'); end if;
    lease:=gen_random_uuid();
    update atum.action_executions set state='claimed',device_name=installation.display_name,
      lease_fence=lease_fence+1,claimed_at=coalesce(claimed_at,now()),updated_at=now()
      where id=execution.id returning * into execution;
    insert into atum.action_execution_attempts(execution_id,lease_fence,device_installation_id,boot_id,lease_token,lease_expires_at)
      values(execution.id,execution.lease_fence,installation.id,target_boot_id,lease,now()+interval '60 seconds') returning * into attempt;
    insert into atum.action_audit_events(proposal_id,execution_id,user_id,app_id,event_type,details)
      values(execution.proposal_id,execution.id,execution.user_id,execution.app_id,'claimed',jsonb_build_object(
        'lease_fence',execution.lease_fence,'reason',case when reconciling then 'reconciliation' else 'queued' end));
  else
    select * into execution from atum.action_executions where id=attempt.execution_id;
  end if;
  select * into proposal from atum.action_proposals where id=execution.proposal_id;
  select subject.subject_token into wire_subject_id from atum.app_subjects subject
    where subject.id=proposal.identity_subject_id and subject.status='active' and subject.is_primary;
  if wire_subject_id is null then raise exception 'device_unauthorized' using errcode='28000'; end if;
  select * into source_message from atum.messages where id=proposal.source_message_id;
  return jsonb_build_object('result','claimed','execution',jsonb_build_object(
    'execution_id',execution.id,'proposal_id',proposal.id,'conversation_id',proposal.conversation_id,
    'source_message_id',proposal.source_message_id,'request_text',source_message.content,'locale',proposal.locale,
    'bounded_turn_context',proposal.bounded_turn_context,'owner_memory',proposal.owner_memory,
    'execution_request',jsonb_build_object(
      'protocol',0,'proposal_id',proposal.id,'execution_id',execution.id,'action_id',proposal.action_id,
      'app_id',proposal.app_id,'app_version_id',proposal.app_version_id,
      'subject',jsonb_build_object('subject_id',wire_subject_id,'installation_id',proposal.identity_installation_id),
      'params',proposal.params,'approved_at',proposal.approved_at,'scope',proposal.approved_scope,
      'request_fingerprint',proposal.request_fingerprint
    ),'scope_fingerprint',proposal.scope_fingerprint,
    'lease_token',attempt.lease_token,'lease_fence',attempt.lease_fence,'lease_expires_at',attempt.lease_expires_at));
end; $$;

create or replace function atum.get_execution_request_for_signing(target_execution_id uuid,target_key_id text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare execution atum.action_executions%rowtype;
begin
  select * into execution from atum.action_executions where id=target_execution_id for update;
  if execution.id is null or execution.executor_kind<>'device' or execution.execution_request is null
    or execution.state not in ('queued','waiting') then raise exception 'execution_request_not_signable' using errcode='22023'; end if;
  if not exists(select 1 from atum.execution_request_signing_keys where key_id=target_key_id and state='active') then
    raise exception 'unknown_execution_request_key' using errcode='22023'; end if;
  return jsonb_build_object('execution_id',execution.id,'key_id',target_key_id,
    'canonical_execution_request',execution.execution_request::text);
end; $$;

create or replace function atum.store_execution_request_signature(
  target_execution_id uuid,target_key_id text,target_canonical_execution_request text,target_signature text
)
returns boolean language plpgsql security definer set search_path='' as $$
declare execution atum.action_executions%rowtype; decoded bytea;
begin
  select * into execution from atum.action_executions where id=target_execution_id for update;
  if execution.id is null or execution.executor_kind<>'device' or execution.execution_request is null
    or execution.state not in ('queued','waiting') then raise exception 'execution_request_not_signable' using errcode='22023'; end if;
  if not exists(select 1 from atum.execution_request_signing_keys where key_id=target_key_id and state='active') then
    raise exception 'unknown_execution_request_key' using errcode='22023'; end if;
  if target_canonical_execution_request is null or target_canonical_execution_request<>execution.execution_request::text then
    raise exception 'execution_request_mismatch' using errcode='22023'; end if;
  if target_signature is null or target_signature !~ '^[A-Za-z0-9_-]{86}$' then
    raise exception 'invalid_execution_request_signature' using errcode='22023'; end if;
  begin decoded:=decode(translate(target_signature,'-_','+/')||'==','base64');
  exception when others then raise exception 'invalid_execution_request_signature' using errcode='22023'; end;
  if octet_length(decoded)<>64 or rtrim(translate(replace(encode(decoded,'base64'),E'\n',''),'+/','-_'),'=')<>target_signature then
    raise exception 'invalid_execution_request_signature' using errcode='22023'; end if;
  if execution.execution_request_signature is not null then
    if execution.execution_request_key_id=target_key_id and execution.execution_request_signature=target_signature then return true; end if;
    raise exception 'execution_request_signature_conflict' using errcode='23505';
  end if;
  update atum.action_executions set execution_request_key_id=target_key_id,
    execution_request_canonical=target_canonical_execution_request,execution_request_signature=target_signature
    where id=execution.id;
  return true;
end; $$;

revoke all on function atum.exchange_device_pairing_transport_internal(bytea,bytea,bytea,text,text,text,text,bytea,uuid[])
  from public,anon,authenticated,service_role,atum_execution_request_authority;
revoke all on function atum.rotate_device_credential(bytea,bytea,bytea,text,uuid[])
  from public,anon,authenticated,service_role,atum_execution_request_authority;
revoke all on function atum.resolve_device_installation(bytea,text,uuid[])
  from public,anon,authenticated,service_role,atum_execution_request_authority;
revoke all on function atum.claim_device_execution_transport_internal(bytea,text,text[],text,uuid[])
  from public,anon,authenticated,service_role,atum_execution_request_authority;
revoke all on function atum.get_execution_request_for_signing(uuid,text)
  from public,anon,authenticated,service_role,atum_execution_request_authority;
revoke all on function atum.store_execution_request_signature(uuid,text,text,text)
  from public,anon,authenticated,service_role,atum_execution_request_authority;

grant execute on function atum.rotate_device_credential(bytea,bytea,bytea,text,uuid[]) to service_role;
grant execute on function atum.get_execution_request_for_signing(uuid,text) to atum_execution_request_authority;
grant execute on function atum.store_execution_request_signature(uuid,text,text,text) to atum_execution_request_authority;
