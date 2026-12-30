-- P6 owner requests and uncatalogued, signed single-use grants. Device claim,
-- consumption, receipts, settlement, and stop arrive in 0041 because their
-- success envelopes depend on the receipt ledger allocated there.

create function atum.agent_grant_effect_is_valid(target jsonb,target_measured boolean)
returns boolean language plpgsql immutable set search_path='' as $$
declare item jsonb; path_entry jsonb;
begin
  if target is null or jsonb_typeof(target)<>'object'
     or exists(select 1 from jsonb_object_keys(target) key_name
               where key_name not in ('statement','items','paths')) then return false; end if;
  if target ? 'statement' and (
    jsonb_typeof(target->'statement')<>'string'
    or char_length(target->>'statement')>500
  ) then return false; end if;
  if target ? 'items' then
    if jsonb_typeof(target->'items')<>'array' or jsonb_array_length(target->'items')>12 then return false; end if;
    for item in select value from jsonb_array_elements(target->'items') loop
      if jsonb_typeof(item)<>'object'
         or (select array_agg(key_name order by key_name) from jsonb_object_keys(item) key_name)
            is distinct from array['label','value']::text[]
         or jsonb_typeof(item->'label')<>'string' or char_length(item->>'label') not between 1 and 40
         or jsonb_typeof(item->'value')<>'string' or char_length(item->>'value') not between 1 and 120
      then return false; end if;
    end loop;
  end if;
  if target ? 'paths' then
    if jsonb_typeof(target->'paths')<>'array' or jsonb_array_length(target->'paths')>32 then return false; end if;
    for path_entry in select value from jsonb_array_elements(target->'paths') loop
      if jsonb_typeof(path_entry)<>'string' or char_length(path_entry#>>'{}') not between 1 and 1024
      then return false; end if;
    end loop;
  end if;
  if target_measured and coalesce(jsonb_array_length(target->'items'),0)
      +coalesce(jsonb_array_length(target->'paths'),0)=0 then return false; end if;
  return true;
exception when others then return false;
end;
$$;

create table atum.agent_session_requests (
  id uuid primary key default gen_random_uuid(),
  session_id uuid not null references atum.agent_sessions(id) on delete restrict,
  user_id uuid not null references auth.users(id) on delete cascade,
  message_id uuid not null references atum.messages(id) on delete restrict,
  conversation_id uuid not null references atum.conversations(id) on delete cascade,
  sequence integer not null check (sequence>=1),
  requested_at timestamptz not null default now(),
  first_delivered_at timestamptz,
  acknowledged_at timestamptz,
  acknowledged_lease_fence bigint,
  closed_at timestamptz,
  close_reason text constraint agent_session_requests_close_reason_value_check
    check (close_reason in ('agent_completed','recalled','session_terminated')),
  delivery_count integer not null default 0 check (delivery_count>=0),
  unique(session_id,sequence),
  unique(session_id,message_id),
  unique(id,session_id),
  constraint agent_session_requests_session_owner_fk foreign key(session_id,user_id)
    references atum.agent_sessions(id,user_id) on delete restrict,
  constraint agent_session_requests_close_shape_check
    check ((closed_at is null)=(close_reason is null)),
  constraint agent_session_requests_ack_shape_check
    check ((acknowledged_at is null)=(acknowledged_lease_fence is null)),
  constraint agent_session_requests_delivery_shape_check
    check (acknowledged_at is null or first_delivered_at is not null)
);
create index agent_session_requests_open_sequence_idx
  on atum.agent_session_requests(session_id,sequence) where closed_at is null;

alter table atum.agent_sessions add constraint agent_sessions_current_request_fk
  foreign key(current_request_id,id)
  references atum.agent_session_requests(id,session_id) on delete restrict;

create table atum.agent_action_grants (
  id uuid primary key default gen_random_uuid(),
  session_id uuid not null,
  request_id uuid not null,
  user_id uuid not null,
  device_installation_id uuid not null,
  session_lease_fence bigint not null check (session_lease_fence>0),
  proposal_key_digest bytea not null check (octet_length(proposal_key_digest)=32),
  label text not null check (label=trim(label) and char_length(label) between 1 and 160),
  command text not null check (octet_length(command) between 1 and 65536),
  command_medium text not null check (
    command_medium=trim(command_medium) and char_length(command_medium) between 1 and 40
  ),
  effect jsonb not null check (pg_column_size(effect)<=8192),
  effect_measured boolean not null,
  claimed_domain text check (
    claimed_domain is null or (claimed_domain=trim(claimed_domain) and char_length(claimed_domain) between 1 and 40)
  ),
  reversible boolean not null,
  cancellable boolean not null,
  request_fingerprint text not null check (request_fingerprint~'^[0-9a-f]{64}$'),
  state text not null default 'proposed'
    constraint agent_action_grants_state_value_check
    check (state in ('proposed','approved','declined','expired','cancelled','revoked','consumed')),
  proposed_at timestamptz not null default now(),
  expires_at timestamptz not null,
  decided_at timestamptz,
  approved_at timestamptz,
  consumed_at timestamptz,
  consumed_receipt_id uuid,
  grant_request jsonb,
  grant_request_canonical text,
  grant_request_key_id text references atum.execution_request_signing_keys(key_id) on delete restrict,
  grant_request_signature text,
  unique(session_id,proposal_key_digest),
  unique(id,session_id),
  constraint agent_action_grants_session_owner_fk foreign key(session_id,user_id)
    references atum.agent_sessions(id,user_id) on delete restrict,
  constraint agent_action_grants_session_device_fk foreign key(session_id,device_installation_id)
    references atum.agent_sessions(id,device_installation_id) on delete restrict,
  constraint agent_action_grants_request_fk foreign key(request_id,session_id)
    references atum.agent_session_requests(id,session_id) on delete restrict,
  constraint agent_action_grants_expiry_check check (expires_at>proposed_at),
  constraint agent_action_grants_decision_shape_check check ((state='proposed')=(decided_at is null)),
  constraint agent_action_grants_approval_shape_check check (
    (approved_at is null or state in ('approved','expired','consumed','revoked'))
    and (state not in ('approved','consumed','revoked') or approved_at is not null)
  ),
  constraint agent_action_grants_consumption_shape_check check (
    (consumed_at is not null)=(state='consumed')
  ),
  constraint agent_action_grants_request_object_check check (
    grant_request is null or (jsonb_typeof(grant_request)='object' and pg_column_size(grant_request)<=131072)
  ),
  constraint agent_action_grants_request_state_check check (
    grant_request is null or state in ('approved','expired','consumed','revoked')
  ),
  constraint agent_action_grants_signature_shape_check check (
    (grant_request_key_id is null and grant_request_signature is null and grant_request_canonical is null)
    or (grant_request_key_id is not null and grant_request_signature~'^[A-Za-z0-9_-]{86}$'
      and grant_request_canonical is not null
      and octet_length(grant_request_canonical) between 1 and 131072)
  ),
  constraint agent_action_grants_signature_request_check check (
    grant_request_signature is null or grant_request is not null
  ),
  constraint agent_action_grants_effect_shape_check check (
    atum.agent_grant_effect_is_valid(effect,effect_measured)
  )
);
create index agent_action_grants_session_time_idx
  on atum.agent_action_grants(session_id,proposed_at,id);
create index agent_action_grants_signing_idx
  on atum.agent_action_grants(proposed_at,id)
  where state='approved' and grant_request is not null and grant_request_signature is null;

alter table atum.agent_session_requests enable row level security;
alter table atum.agent_action_grants enable row level security;
revoke all on atum.agent_session_requests,atum.agent_action_grants
  from public,anon,authenticated,service_role,atum_execution_request_authority;

create function atum.guard_agent_session_request_immutable()
returns trigger language plpgsql set search_path='' as $$
begin
  if row(new.session_id,new.user_id,new.message_id,new.conversation_id,new.sequence,new.requested_at)
     is distinct from row(old.session_id,old.user_id,old.message_id,old.conversation_id,old.sequence,old.requested_at)
  then raise exception 'agent_session_request_identity_is_immutable' using errcode='22023'; end if;
  if old.first_delivered_at is not null and new.first_delivered_at is distinct from old.first_delivered_at
  then raise exception 'agent_session_request_first_delivery_is_immutable' using errcode='22023'; end if;
  if new.delivery_count<old.delivery_count
  then raise exception 'agent_session_request_delivery_count_cannot_regress' using errcode='22023'; end if;
  if old.acknowledged_at is not null and (
    new.acknowledged_at is null or new.acknowledged_at<old.acknowledged_at
    or new.acknowledged_lease_fence<old.acknowledged_lease_fence
  ) then raise exception 'agent_session_request_ack_cannot_regress' using errcode='22023'; end if;
  if old.closed_at is not null and row(new.closed_at,new.close_reason)
     is distinct from row(old.closed_at,old.close_reason)
  then raise exception 'agent_session_request_close_is_immutable' using errcode='22023'; end if;
  return new;
end;
$$;
create trigger agent_session_requests_immutable before update on atum.agent_session_requests
  for each row execute function atum.guard_agent_session_request_immutable();

create function atum.guard_agent_action_grant_immutable()
returns trigger language plpgsql set search_path='' as $$
begin
  if row(new.session_id,new.request_id,new.user_id,new.device_installation_id,
         new.session_lease_fence,new.proposal_key_digest,new.proposed_at,new.expires_at,new.request_fingerprint)
     is distinct from
     row(old.session_id,old.request_id,old.user_id,old.device_installation_id,
         old.session_lease_fence,old.proposal_key_digest,old.proposed_at,old.expires_at,old.request_fingerprint)
  then raise exception 'agent_grant_authority_is_immutable' using errcode='22023'; end if;
  if old.approved_at is not null and row(new.label,new.command,new.command_medium,new.effect,
       new.effect_measured,new.claimed_domain,new.reversible,new.cancellable,new.approved_at)
     is distinct from row(old.label,old.command,old.command_medium,old.effect,
       old.effect_measured,old.claimed_domain,old.reversible,old.cancellable,old.approved_at)
  then raise exception 'agent_grant_approval_is_immutable' using errcode='22023'; end if;
  if old.grant_request is not null and new.grant_request is distinct from old.grant_request
  then raise exception 'agent_grant_request_is_immutable' using errcode='22023'; end if;
  if old.grant_request_signature is not null and
     row(new.grant_request_key_id,new.grant_request_canonical,new.grant_request_signature)
     is distinct from row(old.grant_request_key_id,old.grant_request_canonical,old.grant_request_signature)
  then raise exception 'agent_grant_signature_is_immutable' using errcode='22023'; end if;
  if old.state in ('declined','expired','cancelled','revoked','consumed') and new.state<>old.state
  then raise exception 'agent_grant_terminal_state_is_immutable' using errcode='22023'; end if;
  return new;
end;
$$;
create trigger agent_action_grants_immutable before update on atum.agent_action_grants
  for each row execute function atum.guard_agent_action_grant_immutable();

create function atum.open_or_join_agent_session(
  target_user_id uuid,target_device_installation_id uuid,target_origin_message_id uuid,
  target_locale text default 'vi-VN'
)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
  installation atum.device_installations%rowtype; owner_message atum.messages%rowtype;
  session_entry atum.agent_sessions%rowtype; request_entry atum.agent_session_requests%rowtype;
  credential_expiry timestamptz; next_sequence integer; joined boolean:=true;
  rate_allowed boolean; rate_remaining integer; retry_after integer;
begin
  if target_user_id is null or target_locale is null or char_length(target_locale) not between 2 and 35
  then raise exception 'invalid_payload' using errcode='22023'; end if;
  select * into installation from atum.device_installations
  where id=target_device_installation_id and user_id=target_user_id and state in ('paired','online');
  if installation.id is null then return null; end if;
  select max(expires_at) into credential_expiry from atum.device_credentials
  where installation_id=installation.id and state='active';
  if credential_expiry is null or credential_expiry<=now()
  then raise exception 'credential_expired' using errcode='22023'; end if;
  select * into owner_message from atum.messages
  where id=target_origin_message_id and sender_type='user' and sender_id=target_user_id::text
    and recalled_at is null;
  if owner_message.id is null or octet_length(owner_message.content) not between 1 and 16384
  then raise exception 'invalid_payload' using errcode='22023'; end if;
  if not exists(select 1 from atum.conversations conversation
    where conversation.id=owner_message.conversation_id and conversation.user_id=target_user_id)
  then raise exception 'invalid_payload' using errcode='22023'; end if;

  select allowed,remaining,retry_after_seconds into rate_allowed,rate_remaining,retry_after
  from atum.check_rate_limit('agent-open:'||target_user_id::text,60,300);
  if not rate_allowed then return jsonb_build_object(
    'status','rate_limited','retry_after_seconds',retry_after
  ); end if;

  select * into session_entry from atum.agent_sessions
  where device_installation_id=installation.id and state in ('running','waiting_approval')
  for update;
  if session_entry.id is not null then
    session_entry:=atum.observe_agent_session(session_entry.id);
    if session_entry.state not in ('running','waiting_approval') then session_entry:=null; end if;
  end if;
  if session_entry.id is null then
    joined:=false;
    insert into atum.agent_sessions(
      user_id,device_installation_id,conversation_id,origin_message_id,locale,hard_expires_at
    ) values(
      target_user_id,installation.id,owner_message.conversation_id,owner_message.id,target_locale,
      least(now()+interval '8 hours',credential_expiry)
    ) returning * into session_entry;
  end if;

  select * into request_entry from atum.agent_session_requests
  where session_id=session_entry.id and message_id=owner_message.id;
  if request_entry.id is null then
    select coalesce(max(sequence),0)+1 into next_sequence
    from atum.agent_session_requests where session_id=session_entry.id;
    insert into atum.agent_session_requests(
      session_id,user_id,message_id,conversation_id,sequence
    ) values(
      session_entry.id,target_user_id,owner_message.id,owner_message.conversation_id,next_sequence
    ) returning * into request_entry;
    update atum.agent_sessions set current_request_id=request_entry.id,updated_at=now()
      where id=session_entry.id returning * into session_entry;
    insert into atum.agent_session_events(
      session_id,user_id,device_installation_id,event_type,details
    ) values(
      session_entry.id,target_user_id,installation.id,case when joined then 'joined' else 'opened' end,
      jsonb_build_object('request_id',request_entry.id,'request_sequence',request_entry.sequence)
    );
  end if;
  return jsonb_build_object(
    'status','ok','session_id',session_entry.id,'request_id',request_entry.id,
    'request_sequence',request_entry.sequence,'joined',joined,
    'session_state',session_entry.state,'hard_expires_at',session_entry.hard_expires_at
  );
end;
$$;

create function atum.propose_agent_grant(
  target_session_id uuid,target_request_id uuid,target_session_lease_fence bigint,
  target_proposal_key_digest bytea,target_label text,target_command text,target_command_medium text,
  target_effect jsonb,target_effect_measured boolean,target_claimed_domain text,
  target_reversible boolean,target_cancellable boolean,target_requested_expires_in_seconds integer default 600
)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
  session_entry atum.agent_sessions%rowtype; existing atum.agent_action_grants%rowtype;
  created atum.agent_action_grants%rowtype; request_entry atum.agent_session_requests%rowtype;
  fingerprint text; payload jsonb; rate_allowed boolean; rate_remaining integer; retry_after integer;
begin
  if target_session_lease_fence is null or target_session_lease_fence<=0
    or target_proposal_key_digest is null or octet_length(target_proposal_key_digest)<>32
    or target_label is null or target_label<>trim(target_label) or char_length(target_label) not between 1 and 160
    or target_command is null or octet_length(target_command) not between 1 and 65536
    or target_command_medium is null or target_command_medium<>trim(target_command_medium)
      or char_length(target_command_medium) not between 1 and 40
    or target_effect_measured is null
    or not atum.agent_grant_effect_is_valid(target_effect,target_effect_measured)
    or (target_claimed_domain is not null and (target_claimed_domain<>trim(target_claimed_domain)
      or char_length(target_claimed_domain) not between 1 and 40))
    or target_reversible is null or target_cancellable is null
    or target_requested_expires_in_seconds is null
    or target_requested_expires_in_seconds not between 1 and 600
  then raise exception 'invalid_payload' using errcode='22023'; end if;
  select * into session_entry from atum.agent_sessions where id=target_session_id for update;
  if session_entry.id is null then
    return jsonb_build_object('status','session_terminated','terminal_reason','not_found');
  end if;
  if session_entry.state in ('completed','interrupted','expired','revoked','failed') then
    return jsonb_build_object('status','session_terminated','session_state',session_entry.state,
      'terminal_reason',session_entry.terminal_reason);
  end if;
  if not atum.agent_session_is_live(session_entry.id) then
    session_entry:=atum.observe_agent_session(session_entry.id);
    return jsonb_build_object('status','session_not_live','session_state',session_entry.state,
      'terminal_reason',session_entry.terminal_reason);
  end if;
  if target_session_lease_fence is distinct from session_entry.lease_fence then
    return jsonb_build_object('status','session_not_live','session_state',session_entry.state);
  end if;
  select * into request_entry from atum.agent_session_requests
  where id=coalesce(target_request_id,session_entry.current_request_id) and session_id=session_entry.id;
  if request_entry.id is null then
    if target_request_id is not null then
      raise exception 'request_not_in_session' using errcode='22023';
    end if;
    raise exception 'invalid_payload' using errcode='22023';
  end if;
  payload:=jsonb_strip_nulls(jsonb_build_object(
    'request_id',request_entry.id,'label',target_label,'command',target_command,
    'command_medium',target_command_medium,'effect',target_effect,
    'effect_measured',target_effect_measured,'claimed_domain',target_claimed_domain,
    'reversible',target_reversible,'cancellable',target_cancellable,
    'requested_expires_in_seconds',target_requested_expires_in_seconds
  ));
  fingerprint:=encode(sha256(convert_to(atum.action_canonical_json(payload),'UTF8')),'hex');
  select * into existing from atum.agent_action_grants
  where session_id=session_entry.id and proposal_key_digest=target_proposal_key_digest;
  if existing.id is not null then
    if existing.request_fingerprint<>fingerprint then
      raise exception 'agent_grant_idempotency_conflict' using errcode='23505';
    end if;
    return jsonb_build_object('status','ok','grant_id',existing.id,'state',existing.state,
      'expires_at',existing.expires_at,'replayed',true);
  end if;
  select allowed,remaining,retry_after_seconds into rate_allowed,rate_remaining,retry_after
  from atum.check_rate_limit('agent-grant:'||session_entry.id::text,20,300);
  if not rate_allowed then return jsonb_build_object(
    'status','rate_limited','retry_after_seconds',retry_after
  ); end if;
  insert into atum.agent_action_grants(
    session_id,request_id,user_id,device_installation_id,session_lease_fence,
    proposal_key_digest,label,command,command_medium,effect,effect_measured,claimed_domain,
    reversible,cancellable,request_fingerprint,expires_at
  ) values(
    session_entry.id,request_entry.id,session_entry.user_id,session_entry.device_installation_id,
    session_entry.lease_fence,target_proposal_key_digest,target_label,target_command,
    target_command_medium,target_effect,target_effect_measured,target_claimed_domain,
    target_reversible,target_cancellable,fingerprint,
    least(now()+make_interval(secs=>target_requested_expires_in_seconds),
      now()+interval '10 minutes',session_entry.hard_expires_at)
  ) returning * into created;
  update atum.agent_sessions set state='waiting_approval',updated_at=now()
    where id=session_entry.id;
  insert into atum.agent_session_events(session_id,user_id,device_installation_id,event_type,details)
  values(session_entry.id,session_entry.user_id,session_entry.device_installation_id,'proposed',
    jsonb_build_object('grant_id',created.id,'request_id',created.request_id));
  return jsonb_build_object('status','ok','grant_id',created.id,'state',created.state,
    'expires_at',created.expires_at,'replayed',false);
end;
$$;

create function atum.build_agent_grant_request(target_grant_id uuid)
returns jsonb language sql stable security definer set search_path='' as $$
  select jsonb_strip_nulls(jsonb_build_object(
    'protocol',0,'grant_id',grant_entry.id,'session_id',grant_entry.session_id,
    'request_id',grant_entry.request_id,'session_lease_fence',grant_entry.session_lease_fence,
    'subject',jsonb_build_object('installation_id',grant_entry.device_installation_id),
    'command',grant_entry.command,'command_medium',grant_entry.command_medium,
    'effect',grant_entry.effect,'effect_measured',grant_entry.effect_measured,
    'reversible',grant_entry.reversible,'cancellable',grant_entry.cancellable,
    'claimed_domain',grant_entry.claimed_domain,'approved_at',grant_entry.approved_at,
    'expires_at',grant_entry.expires_at,'request_fingerprint',grant_entry.request_fingerprint
  ))
  from atum.agent_action_grants grant_entry
  where grant_entry.id=target_grant_id and grant_entry.state='approved'
    and grant_entry.approved_at is not null
$$;

create function atum.approve_agent_grant(
  target_user_id uuid,target_grant_id uuid,target_decision text
)
returns jsonb language plpgsql security definer set search_path='' as $$
declare grant_entry atum.agent_action_grants%rowtype; session_entry atum.agent_sessions%rowtype;
  built_request jsonb; decision_time timestamptz:=now();
begin
  if target_decision not in ('approve','decline')
  then raise exception 'invalid_payload' using errcode='22023'; end if;
  select * into grant_entry from atum.agent_action_grants
  where id=target_grant_id and user_id=target_user_id for update;
  if grant_entry.id is null then return null; end if;
  if grant_entry.state<>'proposed' then
    return jsonb_build_object('status','ok','grant_id',grant_entry.id,'state',grant_entry.state,
      'expires_at',grant_entry.expires_at);
  end if;
  select * into session_entry from atum.agent_sessions where id=grant_entry.session_id for update;
  if session_entry.state in ('completed','interrupted','expired','revoked','failed') then
    update atum.agent_action_grants set state='expired',decided_at=decision_time where id=grant_entry.id;
    return jsonb_build_object('status','session_terminated','session_state',session_entry.state,
      'terminal_reason',session_entry.terminal_reason);
  end if;
  if not atum.agent_session_is_live(session_entry.id) then
    session_entry:=atum.observe_agent_session(session_entry.id);
    update atum.agent_action_grants set state='expired',decided_at=decision_time where id=grant_entry.id;
    return jsonb_build_object('status','session_not_live','session_state',session_entry.state,
      'terminal_reason',session_entry.terminal_reason);
  end if;
  if grant_entry.expires_at<=decision_time or grant_entry.session_lease_fence<>session_entry.lease_fence then
    update atum.agent_action_grants set state='expired',decided_at=decision_time where id=grant_entry.id;
    insert into atum.agent_session_events(session_id,user_id,device_installation_id,event_type,details)
    values(session_entry.id,session_entry.user_id,session_entry.device_installation_id,'grant_expired',
      jsonb_build_object('grant_id',grant_entry.id));
    return jsonb_build_object('status','grant_expired','session_state',session_entry.state);
  end if;
  if target_decision='decline' then
    update atum.agent_action_grants set state='declined',decided_at=decision_time
      where id=grant_entry.id returning * into grant_entry;
    insert into atum.agent_session_events(session_id,user_id,device_installation_id,event_type,details)
    values(session_entry.id,session_entry.user_id,session_entry.device_installation_id,'declined',
      jsonb_build_object('grant_id',grant_entry.id));
  else
    update atum.agent_action_grants set
      state='approved',decided_at=decision_time,approved_at=decision_time
      where id=grant_entry.id returning * into grant_entry;
    built_request:=atum.build_agent_grant_request(grant_entry.id);
    if built_request is null then raise exception 'agent_grant_request_unavailable' using errcode='55000'; end if;
    update atum.agent_action_grants set grant_request=built_request
      where id=grant_entry.id returning * into grant_entry;
    insert into atum.agent_session_events(session_id,user_id,device_installation_id,event_type,details)
    values(session_entry.id,session_entry.user_id,session_entry.device_installation_id,'approved',
      jsonb_build_object('grant_id',grant_entry.id));
  end if;
  if not exists(select 1 from atum.agent_action_grants
    where session_id=session_entry.id and state='proposed') then
    update atum.agent_sessions set state='running',updated_at=now() where id=session_entry.id;
  end if;
  return jsonb_build_object('status','ok','grant_id',grant_entry.id,'state',grant_entry.state,
    'expires_at',grant_entry.expires_at);
end;
$$;

create function atum.get_next_agent_grant_for_signing(target_key_id text)
returns uuid language plpgsql security definer set search_path='' as $$
declare grant_id uuid;
begin
  if not exists(select 1 from atum.execution_request_signing_keys
    where key_id=target_key_id and state='active')
  then raise exception 'unknown_execution_request_key' using errcode='22023'; end if;
  select id into grant_id from atum.agent_action_grants
  where state='approved' and expires_at>now()
    and grant_request is not null and grant_request_signature is null
  order by proposed_at,id for update skip locked limit 1;
  return grant_id;
end;
$$;

create function atum.get_agent_grant_for_signing(target_grant_id uuid,target_key_id text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare grant_entry atum.agent_action_grants%rowtype;
begin
  select * into grant_entry from atum.agent_action_grants where id=target_grant_id for update;
  if grant_entry.id is null or grant_entry.state<>'approved' or grant_entry.expires_at<=now()
    or grant_entry.grant_request is null
  then raise exception 'grant_not_signable' using errcode='22023'; end if;
  if not exists(select 1 from atum.execution_request_signing_keys
    where key_id=target_key_id and state='active')
  then raise exception 'unknown_execution_request_key' using errcode='22023'; end if;
  return jsonb_build_object('grant_id',grant_entry.id,'key_id',target_key_id,
    'canonical_grant_request',atum.action_canonical_json(grant_entry.grant_request));
end;
$$;

create function atum.store_agent_grant_signature(
  target_grant_id uuid,target_key_id text,target_canonical_grant_request text,target_signature text
)
returns boolean language plpgsql security definer set search_path='' as $$
declare grant_entry atum.agent_action_grants%rowtype; decoded bytea;
begin
  select * into grant_entry from atum.agent_action_grants where id=target_grant_id for update;
  if grant_entry.id is null or grant_entry.state<>'approved' or grant_entry.expires_at<=now()
    or grant_entry.grant_request is null
  then raise exception 'grant_not_signable' using errcode='22023'; end if;
  if not exists(select 1 from atum.execution_request_signing_keys
    where key_id=target_key_id and state='active')
  then raise exception 'unknown_execution_request_key' using errcode='22023'; end if;
  if target_canonical_grant_request is null
    or target_canonical_grant_request<>atum.action_canonical_json(grant_entry.grant_request)
  then raise exception 'grant_not_signable' using errcode='22023'; end if;
  if target_signature is null or target_signature!~'^[A-Za-z0-9_-]{86}$'
  then raise exception 'grant_not_signable' using errcode='22023'; end if;
  begin decoded:=decode(translate(target_signature,'-_','+/')||'==','base64');
  exception when others then raise exception 'grant_not_signable' using errcode='22023'; end;
  if octet_length(decoded)<>64
    or rtrim(translate(replace(encode(decoded,'base64'),E'\n',''),'+/','-_'),'=')<>target_signature
  then raise exception 'grant_not_signable' using errcode='22023'; end if;
  if grant_entry.grant_request_signature is not null then
    if grant_entry.grant_request_key_id=target_key_id
      and grant_entry.grant_request_signature=target_signature
      and grant_entry.grant_request_canonical=target_canonical_grant_request then return true; end if;
    raise exception 'grant_signature_conflict' using errcode='23505';
  end if;
  update atum.agent_action_grants set
    grant_request_key_id=target_key_id,grant_request_canonical=target_canonical_grant_request,
    grant_request_signature=target_signature where id=grant_entry.id;
  insert into atum.agent_session_events(session_id,user_id,device_installation_id,event_type,details)
  values(grant_entry.session_id,grant_entry.user_id,grant_entry.device_installation_id,'signed',
    jsonb_build_object('grant_id',grant_entry.id,'key_id',target_key_id));
  return true;
end;
$$;

revoke all on function atum.agent_grant_effect_is_valid(jsonb,boolean)
  from public,anon,authenticated,service_role,atum_execution_request_authority;
revoke all on function atum.guard_agent_session_request_immutable()
  from public,anon,authenticated,service_role,atum_execution_request_authority;
revoke all on function atum.guard_agent_action_grant_immutable()
  from public,anon,authenticated,service_role,atum_execution_request_authority;
revoke all on function atum.build_agent_grant_request(uuid)
  from public,anon,authenticated,service_role,atum_execution_request_authority;
revoke all on function atum.open_or_join_agent_session(uuid,uuid,uuid,text)
  from public,anon,authenticated,service_role,atum_execution_request_authority;
revoke all on function atum.propose_agent_grant(uuid,uuid,bigint,bytea,text,text,text,jsonb,boolean,text,boolean,boolean,integer)
  from public,anon,authenticated,service_role,atum_execution_request_authority;
revoke all on function atum.approve_agent_grant(uuid,uuid,text)
  from public,anon,authenticated,service_role,atum_execution_request_authority;
revoke all on function atum.get_next_agent_grant_for_signing(text)
  from public,anon,authenticated,service_role,atum_execution_request_authority;
revoke all on function atum.get_agent_grant_for_signing(uuid,text)
  from public,anon,authenticated,service_role,atum_execution_request_authority;
revoke all on function atum.store_agent_grant_signature(uuid,text,text,text)
  from public,anon,authenticated,service_role,atum_execution_request_authority;

grant execute on function atum.open_or_join_agent_session(uuid,uuid,uuid,text) to service_role;
grant execute on function atum.propose_agent_grant(uuid,uuid,bigint,bytea,text,text,text,jsonb,boolean,text,boolean,boolean,integer) to service_role;
grant execute on function atum.approve_agent_grant(uuid,uuid,text) to service_role;
grant execute on function atum.get_next_agent_grant_for_signing(text) to atum_execution_request_authority;
grant execute on function atum.get_agent_grant_for_signing(uuid,text) to atum_execution_request_authority;
grant execute on function atum.store_agent_grant_signature(uuid,text,text,text) to atum_execution_request_authority;
