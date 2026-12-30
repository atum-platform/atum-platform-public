-- P6 runtime control: device attach, receipts, grant consumption, settlement,
-- owner stop, execution lineage/fences, and bounded owner views.

create function atum.agent_receipt_effect_is_valid(target jsonb)
returns boolean language plpgsql immutable set search_path='' as $$
declare invalid_value boolean; too_deep boolean;
begin
  if target is null or jsonb_typeof(target)<>'object'
    or octet_length(atum.action_canonical_json(target))>8192 then return false; end if;
  select exists(
    select 1 from jsonb_path_query(target,'$.**') value
    where jsonb_typeof(value)='number' and (
      value::text!~'^-?[0-9]+$' or abs((value::text)::numeric)>9007199254740991
    )
  ) into invalid_value;
  with recursive nodes(value,depth) as (
    select target,0
    union all
    select child.value,nodes.depth+1 from nodes
    cross join lateral (
      select value from jsonb_array_elements(nodes.value) where jsonb_typeof(nodes.value)='array'
      union all
      select value from jsonb_each(nodes.value) where jsonb_typeof(nodes.value)='object'
    ) child where nodes.depth<=32
  ) select exists(select 1 from nodes where depth>32) into too_deep;
  return not invalid_value and not too_deep;
exception when others then return false;
end;
$$;

create table atum.agent_receipts (
  id uuid primary key default gen_random_uuid(),
  session_id uuid not null,
  user_id uuid not null,
  device_installation_id uuid not null,
  request_id uuid not null,
  session_lease_fence bigint not null check(session_lease_fence>0),
  sequence bigint not null check(sequence between 1 and 20000),
  receipt_key_digest bytea not null check(octet_length(receipt_key_digest)=32),
  receipt_request_fingerprint text not null check(receipt_request_fingerprint~'^[0-9a-f]{64}$'),
  operation text not null check(operation=trim(operation) and char_length(operation) between 1 and 160),
  outcome text not null check(outcome in ('succeeded','partial','failed','skipped')),
  detail text check(detail is null or char_length(detail) between 0 and 500),
  effect jsonb not null check(atum.agent_receipt_effect_is_valid(effect)),
  resource_refs jsonb not null default '[]'::jsonb check(
    jsonb_typeof(resource_refs)='array' and jsonb_array_length(resource_refs)<=16
      and pg_column_size(resource_refs)<=32768
  ),
  grant_id uuid references atum.agent_action_grants(id) on delete restrict,
  started_at timestamptz not null,
  completed_at timestamptz not null,
  recorded_at timestamptz not null default now(),
  post_termination boolean not null default false,
  unique(session_id,sequence),
  unique(session_id,receipt_key_digest),
  unique(id,session_id),
  constraint agent_receipts_session_owner_fk foreign key(session_id,user_id)
    references atum.agent_sessions(id,user_id) on delete restrict,
  constraint agent_receipts_session_device_fk foreign key(session_id,device_installation_id)
    references atum.agent_sessions(id,device_installation_id) on delete restrict,
  constraint agent_receipts_request_fk foreign key(request_id,session_id)
    references atum.agent_session_requests(id,session_id) on delete restrict,
  constraint agent_receipts_time_check check(completed_at>=started_at)
);
create unique index agent_receipts_grant_once_idx on atum.agent_receipts(grant_id) where grant_id is not null;
create index agent_receipts_session_sequence_idx on atum.agent_receipts(session_id,sequence);
alter table atum.agent_receipts enable row level security;
revoke all on atum.agent_receipts from public,anon,authenticated,service_role,atum_execution_request_authority;
create trigger agent_receipts_append_only before update or delete on atum.agent_receipts
  for each row execute function atum.guard_action_append_only();

alter table atum.agent_action_grants add constraint agent_action_grants_consumed_receipt_fk
  foreign key(consumed_receipt_id) references atum.agent_receipts(id) on delete restrict;
alter table atum.agent_action_grants add constraint agent_action_grants_consumed_receipt_shape_check
  check((state='consumed')=(consumed_receipt_id is not null));

alter table atum.action_executions add column agent_session_id uuid;
alter table atum.action_executions add constraint action_executions_agent_session_owner_fk
  foreign key(agent_session_id,user_id) references atum.agent_sessions(id,user_id) on delete restrict;
create index action_executions_agent_session_idx on atum.action_executions(agent_session_id)
  where agent_session_id is not null;

create function atum.stamp_agent_session_execution()
returns trigger language plpgsql security definer set search_path='' as $$
declare candidate_session_id uuid; candidate_count integer; session_entry atum.agent_sessions%rowtype;
begin
  new.agent_session_id:=null;
  begin
    select count(*)::integer,(array_agg(session_row.id order by session_row.id))[1]
      into candidate_count,candidate_session_id
    from atum.action_proposals proposal
    join atum.agent_session_requests request_entry on request_entry.message_id=proposal.source_message_id
    join atum.agent_sessions session_row on session_row.id=request_entry.session_id
      and session_row.user_id=new.user_id
    where proposal.id=new.proposal_id and atum.agent_session_is_live(session_row.id);
  exception when others then
    return new;
  end;
  if candidate_count<>1 then return new; end if;
  select * into session_entry from atum.agent_sessions where id=candidate_session_id;
  if session_entry.id is null then return new; end if;
  new.agent_session_id:=session_entry.id;
  begin
    insert into atum.agent_session_events(session_id,user_id,device_installation_id,event_type,details)
    values(session_entry.id,session_entry.user_id,session_entry.device_installation_id,'child_bound',
      jsonb_build_object('execution_id',new.id,'proposal_id',new.proposal_id));
  exception when others then
    new.agent_session_id:=null;
  end;
  return new;
end;
$$;

create trigger action_executions_agent_session_stamp
  before insert on atum.action_executions
  for each row execute function atum.stamp_agent_session_execution();

create function atum.guard_agent_session_binding()
returns trigger language plpgsql set search_path='' as $$
begin
  if new.agent_session_id is distinct from old.agent_session_id then
    raise exception 'agent_session_execution_binding_is_immutable' using errcode='22023';
  end if;
  return new;
end;
$$;

create trigger action_executions_agent_session_binding_guard
  before update on atum.action_executions
  for each row execute function atum.guard_agent_session_binding();

create function atum.guard_agent_session_execution_attempt()
returns trigger language plpgsql security definer set search_path='' as $$
begin
  if exists(
    select 1 from atum.action_executions execution
    where execution.id=new.execution_id and execution.agent_session_id is not null
      and not atum.agent_session_is_live(execution.agent_session_id)
  ) then raise exception 'lease_conflict' using errcode='40001'; end if;
  return new;
end;
$$;

create trigger action_execution_attempts_agent_session_guard
  before insert on atum.action_execution_attempts
  for each row execute function atum.guard_agent_session_execution_attempt();

create or replace function atum.require_device_lease(
  target_credential_digest bytea,target_execution_id uuid,target_boot_id text,target_lease_token uuid,
  target_lease_fence bigint,required_scope text,target_owner_user_ids uuid[]
)
returns uuid language plpgsql security definer set search_path='' as $$
declare installation_id uuid; attempt atum.action_execution_attempts%rowtype;
begin
  installation_id:=atum.resolve_device_installation(target_credential_digest,required_scope,target_owner_user_ids);
  if installation_id is null then raise exception 'device_unauthorized' using errcode='28000'; end if;
  select * into attempt from atum.action_execution_attempts where execution_id=target_execution_id
    and device_installation_id=installation_id and boot_id=target_boot_id and lease_token=target_lease_token
    and lease_fence=target_lease_fence for update;
  if attempt.id is null or attempt.state not in ('claimed','running','uncertain') or exists(
    select 1 from atum.action_executions execution
    where execution.id=target_execution_id and execution.agent_session_id is not null
      and not atum.agent_session_is_live(execution.agent_session_id)
  ) then raise exception 'lease_conflict' using errcode='40001'; end if;
  if attempt.lease_expires_at<=now() or exists(
    select 1 from atum.action_executions execution
    where execution.id=target_execution_id and (execution.approved_scope->>'expires_at')::timestamptz<=now()
  ) then raise exception 'reconciliation_required' using errcode='P0001'; end if;
  return attempt.id;
end;
$$;

create or replace function atum.claim_device_execution_transport_internal(
  target_credential_digest bytea,target_boot_id text,target_capabilities text[],
  target_client_version text,target_owner_user_ids uuid[]
)
returns jsonb language plpgsql security definer set search_path='' as $$
declare installation atum.device_installations%rowtype; execution atum.action_executions%rowtype;
  proposal atum.action_proposals%rowtype; attempt atum.action_execution_attempts%rowtype;
  lease uuid; source_message atum.messages%rowtype; wire_subject_id text; reconciling boolean:=false;
begin
  select * into installation from atum.device_installations
    where id=atum.resolve_device_installation(target_credential_digest,'claim',target_owner_user_ids) for update;
  if installation.id is null then raise exception 'device_unauthorized' using errcode='28000'; end if;
  if char_length(target_boot_id) not between 1 and 200
    or char_length(target_client_version) not between 1 and 100
    or target_client_version~'[[:space:]]'
  then raise exception 'invalid_claim' using errcode='22023'; end if;
  select coalesce(array_agg(distinct capability.action_kind order by capability.action_kind),array[]::text[])
    into installation.capabilities
    from atum.app_version_action_capabilities capability
    join atum.app_versions version on version.id=capability.app_version_id and version.status='approved'
    join atum.apps app on app.id=capability.app_id and app.status='active' and app.active_version_id=version.id
    join atum.app_installations app_installation on app_installation.app_id=app.id
      and app_installation.user_id=installation.user_id and app_installation.status='active'
    where capability.executor_kind='device' and capability.policy_expires_at>now();
  update atum.device_installations set client_version=target_client_version,
    capabilities=installation.capabilities,updated_at=now() where id=installation.id;
  update atum.action_execution_attempts set state='uncertain'
    where device_installation_id=installation.id and state in ('claimed','running') and lease_expires_at<=now();
  update atum.action_executions current_execution set state='uncertain',updated_at=now()
    where current_execution.id in (
      select expired_attempt.execution_id from atum.action_execution_attempts expired_attempt
      where expired_attempt.device_installation_id=installation.id
        and expired_attempt.state='uncertain' and expired_attempt.lease_expires_at<=now()
    ) and current_execution.state in ('claimed','running');
  update atum.action_execution_attempts expired_attempt set state='cancelled'
    from atum.action_executions expired_execution,atum.action_proposals expired_proposal
    where expired_attempt.execution_id=expired_execution.id and expired_execution.proposal_id=expired_proposal.id
      and expired_execution.user_id=installation.user_id
      and expired_execution.state in ('claimed','running','uncertain')
      and expired_attempt.state in ('claimed','running','uncertain') and expired_proposal.expires_at<=now();
  update atum.action_executions expired_execution set state='interrupted',completed_at=now(),updated_at=now()
    from atum.action_proposals expired_proposal
    where expired_execution.proposal_id=expired_proposal.id and expired_execution.user_id=installation.user_id
      and expired_execution.state in ('queued','waiting','claimed','running','uncertain')
      and expired_proposal.expires_at<=now();
  select attempt_entry.* into attempt from atum.action_execution_attempts attempt_entry
  join atum.action_executions current_execution on current_execution.id=attempt_entry.execution_id
  join atum.action_proposals current_proposal on current_proposal.id=current_execution.proposal_id
  where attempt_entry.device_installation_id=installation.id and attempt_entry.boot_id=target_boot_id
    and attempt_entry.state in ('claimed','running','uncertain') and attempt_entry.lease_expires_at>now()
    and current_execution.state in ('claimed','running','uncertain') and current_proposal.expires_at>now()
    and (current_execution.agent_session_id is null
      or atum.agent_session_is_live(current_execution.agent_session_id))
  order by attempt_entry.claimed_at desc limit 1;
  if attempt.id is null then
    update atum.action_proposals set state='expired',decided_at=now(),updated_at=now()
      where user_id=installation.user_id and state='proposed' and expires_at<=now();
    select candidate.* into execution from atum.action_executions candidate
    join atum.action_proposals action on action.id=candidate.proposal_id
    join atum.app_installations identity on identity.id=candidate.identity_installation_id and identity.status='active'
    join atum.apps app on app.id=candidate.app_id and app.status='active'
      and app.active_version_id=candidate.app_version_id
    where candidate.user_id=installation.user_id and candidate.state='uncertain'
      and candidate.executor_kind='device'
      and (candidate.approved_scope->>'expires_at')::timestamptz>now()
      and action.kind=any(installation.capabilities) and candidate.execution_request_signature is not null
      and (candidate.agent_session_id is null or atum.agent_session_is_live(candidate.agent_session_id))
      and exists(select 1 from atum.action_execution_attempts prior_attempt
        where prior_attempt.execution_id=candidate.id and prior_attempt.device_installation_id=installation.id
          and prior_attempt.state='uncertain' and prior_attempt.lease_expires_at<=now())
    order by candidate.updated_at,candidate.id for update of candidate skip locked limit 1;
    if execution.id is not null then reconciling:=true; end if;
    if execution.id is null then
      select candidate.* into execution from atum.action_executions candidate
      join atum.action_proposals action on action.id=candidate.proposal_id
      join atum.app_installations identity on identity.id=candidate.identity_installation_id and identity.status='active'
      join atum.apps app on app.id=candidate.app_id and app.status='active'
        and app.active_version_id=candidate.app_version_id
      where candidate.user_id=installation.user_id and candidate.state in ('queued','waiting')
        and candidate.executor_kind='device'
        and (candidate.approved_scope->>'expires_at')::timestamptz>now()
        and action.kind=any(installation.capabilities) and candidate.execution_request_signature is not null
        and (candidate.agent_session_id is null or atum.agent_session_is_live(candidate.agent_session_id))
      order by candidate.queued_at,candidate.id for update of candidate skip locked limit 1;
    end if;
    if execution.id is null then return jsonb_build_object('result','none'); end if;
    lease:=gen_random_uuid();
    update atum.action_executions set state='claimed',device_name=installation.display_name,
      lease_fence=lease_fence+1,claimed_at=coalesce(claimed_at,now()),updated_at=now()
      where id=execution.id returning * into execution;
    insert into atum.action_execution_attempts(
      execution_id,lease_fence,device_installation_id,boot_id,lease_token,lease_expires_at
    ) values(
      execution.id,execution.lease_fence,installation.id,target_boot_id,lease,now()+interval '60 seconds'
    ) returning * into attempt;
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
    'lease_token',attempt.lease_token,'lease_fence',attempt.lease_fence,
    'lease_expires_at',attempt.lease_expires_at));
end;
$$;

create function atum.agent_grants_for_ack(target_session_id uuid)
returns jsonb language sql stable security definer set search_path='' as $$
  select coalesce(jsonb_agg(
    jsonb_build_object('grant_id',grant_entry.id,'state',grant_entry.state,'expires_at',grant_entry.expires_at)
      order by grant_entry.proposed_at,grant_entry.id
  ),'[]'::jsonb)
  from (select * from atum.agent_action_grants where session_id=target_session_id
    order by case when state in ('proposed','approved') then 0 else 1 end,
      proposed_at desc,id desc limit 64) grant_entry
$$;

create function atum.deliver_agent_session_requests(target_session_id uuid,target_lease_fence bigint)
returns jsonb language plpgsql security definer set search_path='' as $$
declare request_entry record; session_entry atum.agent_sessions%rowtype;
  delivered jsonb:='[]'::jsonb; delivery_time timestamptz:=now(); next_count integer;
begin
  select * into session_entry from atum.agent_sessions where id=target_session_id;
  for request_entry in
    select request_row.*,message.recalled_at is not null as is_recalled
    from atum.agent_session_requests request_row
    join atum.messages message on message.id=request_row.message_id
    where request_row.session_id=target_session_id and request_row.closed_at is null
      and (message.recalled_at is not null
        or request_row.acknowledged_lease_fence is distinct from target_lease_fence)
    order by request_row.sequence limit 20
    for update of request_row
  loop
    next_count:=request_entry.delivery_count+1;
    if request_entry.is_recalled then
      update atum.agent_session_requests set
        first_delivered_at=coalesce(first_delivered_at,delivery_time),delivery_count=next_count,
        closed_at=delivery_time,close_reason='recalled' where id=request_entry.id;
      insert into atum.agent_session_events(session_id,user_id,device_installation_id,event_type,details)
      values(session_entry.id,session_entry.user_id,session_entry.device_installation_id,'request_recalled',
        jsonb_build_object('request_id',request_entry.id,'sequence',request_entry.sequence));
      delivered:=delivered||jsonb_build_array(jsonb_build_object(
        'request_id',request_entry.id,'sequence',request_entry.sequence,'state','recalled',
        'conversation_id',request_entry.conversation_id,'message_id',request_entry.message_id,
        'requested_at',request_entry.requested_at,'locale',session_entry.locale,'delivery_count',next_count
      ));
    else
      update atum.agent_session_requests set
        first_delivered_at=coalesce(first_delivered_at,delivery_time),delivery_count=next_count
        where id=request_entry.id;
      insert into atum.agent_session_events(session_id,user_id,device_installation_id,event_type,details)
      values(session_entry.id,session_entry.user_id,session_entry.device_installation_id,
        case when request_entry.first_delivered_at is null then 'request_delivered' else 'request_redelivered' end,
        jsonb_build_object('request_id',request_entry.id,'sequence',request_entry.sequence,
          'lease_fence',target_lease_fence));
      delivered:=delivered||jsonb_build_array(jsonb_build_object(
        'request_id',request_entry.id,'sequence',request_entry.sequence,'state','pending',
        'conversation_id',request_entry.conversation_id,'message_id',request_entry.message_id,
        'requested_at',request_entry.requested_at,'locale',session_entry.locale,
        'delivery_count',next_count,'text',(select content from atum.messages where id=request_entry.message_id)
      ));
    end if;
  end loop;
  return delivered;
end;
$$;

create function atum.apply_agent_request_updates(
  target_session_id uuid,target_lease_fence bigint,target_acknowledged integer[],target_completed integer[]
)
returns void language plpgsql security definer set search_path='' as $$
declare target_sequence integer; session_entry atum.agent_sessions%rowtype; changed integer;
begin
  select * into session_entry from atum.agent_sessions where id=target_session_id;
  foreach target_sequence in array coalesce(target_acknowledged,array[]::integer[]) loop
    update atum.agent_session_requests set acknowledged_at=now(),acknowledged_lease_fence=target_lease_fence
    where session_id=target_session_id and sequence=target_sequence and closed_at is null
      and first_delivered_at is not null and (
        acknowledged_lease_fence is null or acknowledged_lease_fence<=target_lease_fence
      );
    get diagnostics changed=row_count;
    insert into atum.agent_session_events(session_id,user_id,device_installation_id,event_type,details)
    values(session_entry.id,session_entry.user_id,session_entry.device_installation_id,
      case when changed=1 then 'request_acknowledged' else 'request_ack_ignored' end,
      jsonb_build_object('sequence',target_sequence,'lease_fence',target_lease_fence));
  end loop;
  foreach target_sequence in array coalesce(target_completed,array[]::integer[]) loop
    update atum.agent_session_requests set closed_at=now(),close_reason='agent_completed'
    where session_id=target_session_id and sequence=target_sequence and closed_at is null;
    get diagnostics changed=row_count;
    if changed=1 then
      insert into atum.agent_session_events(session_id,user_id,device_installation_id,event_type,details)
      values(session_entry.id,session_entry.user_id,session_entry.device_installation_id,'request_closed',
        jsonb_build_object('sequence',target_sequence,'lease_fence',target_lease_fence));
    end if;
  end loop;
end;
$$;

create function atum.agent_attach_success(
  target_session_id uuid,target_lease_id uuid,target_replayed boolean,target_result text default 'ack'
)
returns jsonb language plpgsql security definer set search_path='' as $$
declare session_entry atum.agent_sessions%rowtype; lease_entry atum.agent_session_leases%rowtype;
  requests jsonb; accepted bigint; closed_through integer; open_count integer;
begin
  select * into session_entry from atum.agent_sessions where id=target_session_id;
  select * into lease_entry from atum.agent_session_leases where id=target_lease_id;
  requests:=atum.deliver_agent_session_requests(session_entry.id,lease_entry.lease_fence);
  select coalesce(max(sequence),0) into accepted from atum.agent_receipts where session_id=session_entry.id;
  select coalesce(
    (select min(sequence)-1 from atum.agent_session_requests
      where session_id=session_entry.id and closed_at is null),
    (select max(sequence) from atum.agent_session_requests where session_id=session_entry.id),0
  ) into closed_through;
  select count(*)::integer into open_count from atum.agent_session_requests
    where session_id=session_entry.id and closed_at is null;
  if target_result='claimed' then
    return jsonb_build_object('profile','atum.agent-session-attach/1','result','claimed','replayed',target_replayed,
      'session',jsonb_build_object(
        'session_id',session_entry.id,'session_state',session_entry.state,
        'session_lease_token',lease_entry.lease_token::text,'session_lease_fence',lease_entry.lease_fence,
        'lease_expires_at',lease_entry.lease_expires_at,'hard_expires_at',session_entry.hard_expires_at,
        'next_heartbeat_seconds',30,'locale',session_entry.locale,
        'origin_conversation_id',session_entry.conversation_id,'accepted_through_sequence',accepted,
        'closed_through_request_sequence',closed_through
      ),'requests',requests,'grants',atum.agent_grants_for_ack(session_entry.id));
  end if;
  return jsonb_build_object('profile','atum.agent-session-attach/1','status','ok',
    'session_id',session_entry.id,'session_state',session_entry.state,
    'accepted_through_sequence',accepted,'replayed',target_replayed,
    'lease_expires_at',lease_entry.lease_expires_at,'hard_expires_at',session_entry.hard_expires_at,
    'next_heartbeat_seconds',30,'grants',atum.agent_grants_for_ack(session_entry.id),
    'requests',requests,'closed_through_request_sequence',closed_through,'open_request_count',open_count);
end;
$$;

create function atum.claim_agent_session(
  target_credential_digest bytea,target_boot_id text,target_client_version text,
  target_claim_key_digest bytea,target_owner_user_ids uuid[]
)
returns jsonb language plpgsql security definer set search_path='' as $$
declare installation_id uuid; session_entry atum.agent_sessions%rowtype;
  lease_entry atum.agent_session_leases%rowtype; replayed boolean:=false; new_fence bigint;
begin
  installation_id:=atum.resolve_device_installation(target_credential_digest,'agent',target_owner_user_ids);
  if installation_id is null then raise exception 'device_unauthorized' using errcode='28000'; end if;
  if target_boot_id is null or char_length(target_boot_id) not between 1 and 200
    or target_client_version is null or char_length(target_client_version) not between 1 and 100
    or target_client_version~'[[:space:]]' or target_claim_key_digest is null
    or octet_length(target_claim_key_digest)<>32
  then raise exception 'invalid_payload' using errcode='22023'; end if;
  select * into session_entry from atum.agent_sessions
  where device_installation_id=installation_id and state in ('running','waiting_approval')
  order by opened_at desc limit 1 for update;
  if session_entry.id is null then return jsonb_build_object(
    'profile','atum.agent-session-attach/1','result','none','next_poll_seconds',5
  ); end if;
  if not atum.agent_session_is_live(session_entry.id) then
    session_entry:=atum.observe_agent_session(session_entry.id);
    return jsonb_build_object('profile','atum.agent-session-attach/1','status','session_not_live',
      'session_id',session_entry.id,'session_state',session_entry.state,
      'terminal_reason',session_entry.terminal_reason);
  end if;
  select * into lease_entry from atum.agent_session_leases
  where session_id=session_entry.id and boot_id=target_boot_id
    and claim_key_digest=target_claim_key_digest and state='active' and lease_expires_at>now()
  for update;
  if lease_entry.id is not null then
    replayed:=true;
    update atum.agent_session_leases set lease_expires_at=least(now()+interval '90 seconds',session_entry.hard_expires_at)
      where id=lease_entry.id returning * into lease_entry;
  else
    select case when exists(select 1 from atum.agent_session_leases where session_id=session_entry.id)
      then session_entry.lease_fence+1 else session_entry.lease_fence end into new_fence;
    update atum.agent_session_leases set state='superseded',closed_at=now()
      where session_id=session_entry.id and state='active';
    update atum.agent_sessions set lease_fence=new_fence,last_seen_at=now(),updated_at=now()
      where id=session_entry.id returning * into session_entry;
    insert into atum.agent_session_leases(
      session_id,device_installation_id,lease_fence,boot_id,client_version,
      claim_key_digest,lease_expires_at
    ) values(
      session_entry.id,installation_id,new_fence,target_boot_id,target_client_version,
      target_claim_key_digest,least(now()+interval '90 seconds',session_entry.hard_expires_at)
    ) returning * into lease_entry;
    insert into atum.agent_session_events(session_id,user_id,device_installation_id,event_type,details)
    values(session_entry.id,session_entry.user_id,installation_id,
      case when new_fence=1 then 'claimed' else 'fenced' end,
      jsonb_build_object('lease_fence',new_fence,'boot_id',target_boot_id));
  end if;
  update atum.device_installations set client_version=target_client_version,last_seen_at=now(),
    state='online',updated_at=now() where id=installation_id;
  return atum.agent_attach_success(session_entry.id,lease_entry.id,replayed,'claimed');
end;
$$;

create function atum.resolve_agent_session_lease_path(
  target_credential_digest bytea,target_boot_id text,target_lease_token uuid,target_lease_fence bigint,
  target_owner_user_ids uuid[],allow_closed boolean default false
)
returns uuid language plpgsql security definer set search_path='' as $$
declare installation_id uuid; lease_entry atum.agent_session_leases%rowtype;
begin
  installation_id:=atum.resolve_device_installation(target_credential_digest,'agent',target_owner_user_ids);
  if installation_id is null then raise exception 'device_unauthorized' using errcode='28000'; end if;
  select * into lease_entry from atum.agent_session_leases
  where device_installation_id=installation_id and boot_id=target_boot_id
    and lease_token=target_lease_token and lease_fence=target_lease_fence
    and (state='active' or (allow_closed and state='closed'))
  for update;
  if lease_entry.id is null then raise exception 'lease_conflict' using errcode='40001'; end if;
  return lease_entry.session_id;
end;
$$;

create function atum.heartbeat_agent_session(
  target_credential_digest bytea,target_session_id uuid,target_boot_id text,
  target_lease_token uuid,target_lease_fence bigint,
  target_sent_at timestamptz,target_acknowledged integer[],target_completed integer[],target_owner_user_ids uuid[]
)
returns jsonb language plpgsql security definer set search_path='' as $$
declare installation_id uuid; lease_entry atum.agent_session_leases%rowtype;
  session_entry atum.agent_sessions%rowtype; resolved_session_id uuid;
begin
  installation_id:=atum.resolve_device_installation(target_credential_digest,'agent',target_owner_user_ids);
  if installation_id is null then raise exception 'device_unauthorized' using errcode='28000'; end if;
  if target_sent_at is null or target_sent_at>now()+interval '5 minutes'
    or cardinality(coalesce(target_acknowledged,array[]::integer[]))>20
    or cardinality(coalesce(target_completed,array[]::integer[]))>20
  then raise exception 'invalid_payload' using errcode='22023'; end if;
  select * into lease_entry from atum.agent_session_leases
  where device_installation_id=installation_id and boot_id=target_boot_id
    and lease_token=target_lease_token and lease_fence=target_lease_fence
    and state in ('active','closed') for update;
  if lease_entry.id is null then raise exception 'lease_conflict' using errcode='40001'; end if;
  resolved_session_id:=lease_entry.session_id;
  if resolved_session_id<>target_session_id then
    raise exception 'lease_conflict' using errcode='40001';
  end if;
  select * into session_entry from atum.agent_sessions where id=lease_entry.session_id for update;
  if session_entry.state in ('completed','interrupted','expired','revoked','failed') then
    return jsonb_build_object('profile','atum.agent-session-attach/1','status','session_terminated',
      'session_id',session_entry.id,'session_state',session_entry.state,
      'terminal_reason',session_entry.terminal_reason);
  end if;
  if lease_entry.state<>'active' then raise exception 'lease_conflict' using errcode='40001'; end if;
  if not atum.agent_session_is_live(session_entry.id) then
    session_entry:=atum.observe_agent_session(session_entry.id);
    return jsonb_build_object('profile','atum.agent-session-attach/1','status','session_not_live',
      'session_id',session_entry.id,'session_state',session_entry.state,
      'terminal_reason',session_entry.terminal_reason);
  end if;
  perform atum.apply_agent_request_updates(session_entry.id,lease_entry.lease_fence,
    target_acknowledged,target_completed);
  update atum.agent_session_leases set
    lease_expires_at=least(now()+interval '90 seconds',session_entry.hard_expires_at)
    where id=lease_entry.id returning * into lease_entry;
  update atum.agent_sessions set last_seen_at=now(),updated_at=now() where id=session_entry.id;
  insert into atum.agent_session_events(session_id,user_id,device_installation_id,event_type,details)
  values(session_entry.id,session_entry.user_id,installation_id,'heartbeat',
    jsonb_build_object('lease_fence',lease_entry.lease_fence));
  return atum.agent_attach_success(session_entry.id,lease_entry.id,false,'ack');
end;
$$;

revoke all on function atum.agent_receipt_effect_is_valid(jsonb) from public,anon,authenticated,service_role,atum_execution_request_authority;
revoke all on function atum.agent_grants_for_ack(uuid) from public,anon,authenticated,service_role,atum_execution_request_authority;
revoke all on function atum.deliver_agent_session_requests(uuid,bigint) from public,anon,authenticated,service_role,atum_execution_request_authority;
revoke all on function atum.apply_agent_request_updates(uuid,bigint,integer[],integer[]) from public,anon,authenticated,service_role,atum_execution_request_authority;
revoke all on function atum.agent_attach_success(uuid,uuid,boolean,text) from public,anon,authenticated,service_role,atum_execution_request_authority;
revoke all on function atum.claim_agent_session(bytea,text,text,bytea,uuid[]) from public,anon,authenticated,service_role,atum_execution_request_authority;
revoke all on function atum.resolve_agent_session_lease_path(bytea,text,uuid,bigint,uuid[],boolean) from public,anon,authenticated,service_role,atum_execution_request_authority;
revoke all on function atum.heartbeat_agent_session(bytea,uuid,text,uuid,bigint,timestamptz,integer[],integer[],uuid[]) from public,anon,authenticated,service_role,atum_execution_request_authority;
grant execute on function atum.claim_agent_session(bytea,text,text,bytea,uuid[]) to service_role;
grant execute on function atum.heartbeat_agent_session(bytea,uuid,text,uuid,bigint,timestamptz,integer[],integer[],uuid[]) to service_role;

create function atum.check_agent_receipt_budget(target_session_id uuid,receipt_weight integer)
returns table(allowed boolean,remaining integer,retry_after_seconds integer)
language plpgsql security definer set search_path='' as $$
declare observed_at timestamptz:=clock_timestamp(); current_window timestamptz; next_count integer;
begin
  if target_session_id is null or receipt_weight not between 1 and 32
  then raise exception 'invalid_payload' using errcode='22023'; end if;
  current_window:=to_timestamp(floor(extract(epoch from observed_at)/300)*300);
  insert into atum.rate_limits as rate_limit(bucket,window_start,count)
  values('agent-receipt:'||target_session_id::text,current_window,receipt_weight)
  on conflict(bucket,window_start) do update set count=rate_limit.count+receipt_weight
  returning count into next_count;
  delete from atum.rate_limits as expired
    where expired.window_start<observed_at-interval '1 day';
  return query select next_count<=600,greatest(600-next_count,0),
    greatest(1,ceil(extract(epoch from current_window+interval '5 minutes'-observed_at))::integer);
end;
$$;

create function atum.require_agent_session_lease(
  target_credential_digest bytea,target_session_id uuid,target_boot_id text,target_lease_token uuid,
  target_lease_fence bigint,target_owner_user_ids uuid[],allow_reconciliation boolean default false
)
returns jsonb language plpgsql security definer set search_path='' as $$
declare installation_id uuid; lease_entry atum.agent_session_leases%rowtype;
  session_entry atum.agent_sessions%rowtype;
begin
  installation_id:=atum.resolve_device_installation(target_credential_digest,'agent',target_owner_user_ids);
  if installation_id is null then raise exception 'device_unauthorized' using errcode='28000'; end if;
  select * into lease_entry from atum.agent_session_leases
  where session_id=target_session_id and device_installation_id=installation_id
    and boot_id=target_boot_id and lease_token=target_lease_token and lease_fence=target_lease_fence
  for update;
  if lease_entry.id is null or lease_entry.state not in ('active','closed')
  then raise exception 'lease_conflict' using errcode='40001'; end if;
  select * into session_entry from atum.agent_sessions where id=lease_entry.session_id for update;
  if session_entry.state in ('completed','interrupted','expired','revoked','failed') then
    if allow_reconciliation and lease_entry.state='closed'
      and atum.agent_session_accepts_reconciliation(session_entry.id) then
      return jsonb_build_object('status','ok','session_id',session_entry.id,'lease_id',lease_entry.id,
        'installation_id',installation_id,'post_termination',true);
    end if;
    return jsonb_build_object('status','session_terminated','session_id',session_entry.id,
      'session_state',session_entry.state,'terminal_reason',session_entry.terminal_reason);
  end if;
  if lease_entry.state<>'active' then raise exception 'lease_conflict' using errcode='40001'; end if;
  return jsonb_build_object('status','ok','session_id',session_entry.id,'lease_id',lease_entry.id,
    'installation_id',installation_id,'post_termination',false);
end;
$$;

create function atum.agent_session_refusal(
  target_session_id uuid,target_status text,target_retry_after_seconds integer default null
)
returns jsonb language sql security definer set search_path='' as $$
  select jsonb_strip_nulls(jsonb_build_object(
    'profile','atum.agent-session/1','status',target_status,
    'session_id',session_entry.id,'session_state',session_entry.state,
    'terminal_reason',session_entry.terminal_reason,
    'accepted_through_sequence',coalesce((select max(sequence) from atum.agent_receipts
      where session_id=session_entry.id),0),
    'retry_after_seconds',target_retry_after_seconds
  ))
  from atum.agent_sessions session_entry where session_entry.id=target_session_id
$$;

create function atum.propose_agent_grant(
  target_credential_digest bytea,target_session_id uuid,target_boot_id text,target_lease_token uuid,
  target_session_lease_fence bigint,target_request_id uuid,target_proposal_key_digest bytea,
  target_label text,target_command text,target_command_medium text,target_effect jsonb,
  target_effect_measured boolean,target_claimed_domain text,target_reversible boolean,
  target_cancellable boolean,target_requested_expires_in_seconds integer,target_owner_user_ids uuid[]
)
returns jsonb language plpgsql security definer set search_path='' as $$
declare resolved_session_id uuid; result jsonb;
begin
  resolved_session_id:=atum.resolve_agent_session_lease_path(
    target_credential_digest,target_boot_id,target_lease_token,target_session_lease_fence,
    target_owner_user_ids,true
  );
  if resolved_session_id<>target_session_id then
    raise exception 'invalid_payload' using errcode='22023';
  end if;
  result:=atum.propose_agent_grant(
    target_session_id,target_request_id,target_session_lease_fence,target_proposal_key_digest,
    target_label,target_command,target_command_medium,target_effect,target_effect_measured,
    target_claimed_domain,target_reversible,target_cancellable,target_requested_expires_in_seconds
  );
  if result->>'status' in ('session_not_live','session_terminated') then
    return atum.agent_session_refusal(target_session_id,result->>'status');
  end if;
  if result->>'status'='rate_limited' then
    return atum.agent_session_refusal(
      target_session_id,'rate_limited',(result->>'retry_after_seconds')::integer
    );
  end if;
  return result;
end;
$$;

create function atum.agent_session_v4_ack(target_session_id uuid,target_lease_id uuid,target_replayed boolean)
returns jsonb language sql security definer set search_path='' as $$
  select jsonb_build_object('profile','atum.agent-session/1','status','ok',
    'session_id',session_entry.id,'session_state',session_entry.state,
    'accepted_through_sequence',coalesce((select max(sequence) from atum.agent_receipts
      where session_id=session_entry.id),0),'replayed',target_replayed,
    'lease_expires_at',lease_entry.lease_expires_at,'hard_expires_at',session_entry.hard_expires_at,
    'next_heartbeat_seconds',30,'grants',atum.agent_grants_for_ack(session_entry.id))
  from atum.agent_sessions session_entry join atum.agent_session_leases lease_entry
    on lease_entry.id=target_lease_id where session_entry.id=target_session_id
$$;

create function atum.agent_receipt_request_fingerprint(target_receipt jsonb)
returns text language plpgsql immutable set search_path='' as $$
declare normalized jsonb; started timestamptz; completed timestamptz;
begin
  started:=(target_receipt->>'started_at')::timestamptz;
  completed:=(target_receipt->>'completed_at')::timestamptz;
  normalized:=jsonb_strip_nulls(jsonb_build_object(
    'sequence',target_receipt->'sequence','request_id',target_receipt->'request_id',
    'operation',target_receipt->'operation','outcome',target_receipt->'outcome',
    'detail',target_receipt->'detail','effect',target_receipt->'effect',
    'resource_refs',target_receipt->'resource_refs','grant_id',target_receipt->'grant_id',
    'started_at',started,'completed_at',completed
  ));
  return encode(sha256(convert_to(atum.action_canonical_json(normalized),'UTF8')),'hex');
exception when others then raise exception 'invalid_payload' using errcode='22023';
end;
$$;

create function atum.consume_agent_grant(
  target_credential_digest bytea,target_session_id uuid,target_boot_id text,target_lease_token uuid,
  target_lease_fence bigint,target_grant_id uuid,target_receipt_id uuid,target_owner_user_ids uuid[]
)
returns jsonb language plpgsql security definer set search_path='' as $$
declare authority jsonb; session_entry atum.agent_sessions%rowtype;
  grant_entry atum.agent_action_grants%rowtype; receipt_entry atum.agent_receipts%rowtype;
begin
  authority:=atum.require_agent_session_lease(target_credential_digest,target_session_id,target_boot_id,
    target_lease_token,target_lease_fence,target_owner_user_ids,false);
  if authority->>'status'<>'ok' then
    return atum.agent_session_refusal(target_session_id,authority->>'status');
  end if;
  select * into session_entry from atum.agent_sessions where id=target_session_id for update;
  select * into receipt_entry from atum.agent_receipts
    where id=target_receipt_id and session_id=session_entry.id
      and device_installation_id=(authority->>'installation_id')::uuid
      and session_lease_fence=target_lease_fence and grant_id=target_grant_id;
  if receipt_entry.id is null then raise exception 'invalid_payload' using errcode='22023'; end if;
  select * into grant_entry from atum.agent_action_grants where id=target_grant_id for update;
  if grant_entry.id is null or grant_entry.session_id<>session_entry.id
    or grant_entry.device_installation_id<>(authority->>'installation_id')::uuid
    or grant_entry.session_lease_fence<>target_lease_fence
  then raise exception 'invalid_payload' using errcode='22023'; end if;
  if grant_entry.state='consumed' then
    if grant_entry.consumed_receipt_id=receipt_entry.id then
      return jsonb_build_object('status','ok','grant_id',grant_entry.id,
        'receipt_id',receipt_entry.id,'replayed',true);
    end if;
    raise exception 'agent_grant_idempotency_conflict' using errcode='23505';
  end if;
  if grant_entry.grant_request_signature is null then
    raise exception 'grant_unsigned' using errcode='22023';
  end if;
  if not atum.agent_session_is_live(session_entry.id) then
    session_entry:=atum.observe_agent_session(session_entry.id);
    return atum.agent_session_refusal(session_entry.id,'session_not_live');
  end if;
  if grant_entry.state='expired' or grant_entry.expires_at<=now() then
    update atum.agent_action_grants set state='expired',decided_at=coalesce(decided_at,now())
      where id=grant_entry.id and state='approved';
    return atum.agent_session_refusal(session_entry.id,'grant_expired');
  end if;
  if grant_entry.state<>'approved' then raise exception 'invalid_payload' using errcode='22023'; end if;
  update atum.agent_action_grants set state='consumed',consumed_at=now(),consumed_receipt_id=receipt_entry.id
    where id=grant_entry.id returning * into grant_entry;
  insert into atum.agent_session_events(session_id,user_id,device_installation_id,event_type,details)
  values(session_entry.id,session_entry.user_id,session_entry.device_installation_id,'consumed',
    jsonb_build_object('grant_id',grant_entry.id,'receipt_id',receipt_entry.id));
  return jsonb_build_object('status','ok','grant_id',grant_entry.id,
    'receipt_id',receipt_entry.id,'replayed',false);
end;
$$;

create function atum.revoke_agent_session_children(
  target_session_id uuid,target_reason text,target_completed_at timestamptz
)
returns integer language plpgsql security definer set search_path='' as $$
declare execution_entry atum.action_executions%rowtype; proposal_entry atum.action_proposals%rowtype;
  revoked_count integer:=0; outcome_message text; settlement_fingerprint text;
begin
  for execution_entry in
    select * from atum.action_executions
    where agent_session_id=target_session_id
      and state in ('queued','waiting','claimed','running','uncertain')
    order by queued_at,id for update
  loop
    select * into proposal_entry from atum.action_proposals where id=execution_entry.proposal_id;
    outcome_message:=case when proposal_entry.locale like 'en%'
      then 'This execution stopped because its agent session authority ended.'
      else 'Tác vụ này đã dừng vì quyền của phiên tác nhân đã kết thúc.' end;
    settlement_fingerprint:=encode(sha256(convert_to(
      execution_entry.id::text||':'||target_reason,'UTF8')),'hex');
    update atum.action_execution_attempts set state='revoked'
      where execution_id=execution_entry.id and state in ('claimed','running','uncertain');
    insert into atum.action_receipts(
      execution_id,proposal_id,app_id,app_version_id,identity_subject_id,
      request_fingerprint,scope_fingerprint,settlement_fingerprint,outcome,message,
      resource_refs,failure,completed_at
    ) values(
      execution_entry.id,proposal_entry.id,execution_entry.app_id,execution_entry.app_version_id,
      execution_entry.identity_subject_id,execution_entry.request_fingerprint,
      execution_entry.scope_fingerprint,settlement_fingerprint,'failed',outcome_message,'[]'::jsonb,
      jsonb_build_object('code','session_terminated','outcome_message',outcome_message,
        'copy_key','execution.agent_session_terminated','retryable',false),target_completed_at
    ) on conflict(execution_id) do nothing;
    update atum.action_executions set state='revoked',completed_at=target_completed_at,updated_at=target_completed_at
      where id=execution_entry.id;
    insert into atum.action_audit_events(proposal_id,execution_id,user_id,app_id,event_type,details)
    values(proposal_entry.id,execution_entry.id,execution_entry.user_id,execution_entry.app_id,'revoked',
      jsonb_build_object('reason',target_reason,'agent_session_id',target_session_id));
    insert into atum.agent_session_events(session_id,user_id,device_installation_id,event_type,details)
    select session_entry.id,session_entry.user_id,session_entry.device_installation_id,'child_revoked',
      jsonb_build_object('execution_id',execution_entry.id,'reason',target_reason)
    from atum.agent_sessions session_entry where session_entry.id=target_session_id;
    revoked_count:=revoked_count+1;
  end loop;
  return revoked_count;
end;
$$;

create or replace function atum.observe_agent_session(target_session_id uuid)
returns atum.agent_sessions language plpgsql security definer set search_path='' as $$
declare
  session_entry atum.agent_sessions%rowtype;
  reason text;
  observed_at timestamptz:=now();
begin
  select * into session_entry from atum.agent_sessions
  where id=target_session_id for update;
  if session_entry.id is null
     or session_entry.state in ('completed','interrupted','expired','revoked','failed') then
    return session_entry;
  end if;

  if session_entry.hard_expires_at<=observed_at then
    reason:='hard_expiry';
  elsif not exists (
    select 1 from atum.agent_session_leases any_lease
    where any_lease.session_id=session_entry.id
  ) then
    if session_entry.opened_at<=observed_at-interval '90 seconds' then
      reason:='claim_window_expired';
    else
      return session_entry;
    end if;
  elsif not exists (
    select 1 from atum.agent_session_leases live_lease
    where live_lease.session_id=session_entry.id
      and live_lease.state='active' and live_lease.lease_expires_at>observed_at
  ) then
    reason:='lease_expired';
  else
    return session_entry;
  end if;

  update atum.agent_sessions set
    state='expired',terminal_reason=reason,terminated_at=observed_at,updated_at=observed_at
  where id=session_entry.id returning * into session_entry;
  update atum.agent_session_leases set state='closed',closed_at=observed_at
  where session_id=session_entry.id and state='active';
  update atum.agent_session_requests set closed_at=observed_at,close_reason='session_terminated'
    where session_id=session_entry.id and closed_at is null;
  update atum.agent_action_grants set state=case when state='proposed' then 'cancelled' else 'revoked' end,
    decided_at=coalesce(decided_at,observed_at)
    where session_id=session_entry.id and state in ('proposed','approved');
  perform atum.revoke_agent_session_children(session_entry.id,reason,observed_at);
  insert into atum.agent_session_events(
    session_id,user_id,device_installation_id,event_type,details
  ) values(
    session_entry.id,session_entry.user_id,session_entry.device_installation_id,
    'expired',jsonb_build_object('reason',reason,'observed',true)
  );
  return session_entry;
end;
$$;

create function atum.get_agent_grant_delivery(
  target_credential_digest bytea,target_grant_id uuid,target_boot_id text,target_lease_token uuid,
  target_lease_fence bigint,target_owner_user_ids uuid[]
)
returns jsonb language plpgsql security definer set search_path='' as $$
declare resolved_session_id uuid; session_entry atum.agent_sessions%rowtype;
  grant_entry atum.agent_action_grants%rowtype; encoded_canonical text;
begin
  resolved_session_id:=atum.resolve_agent_session_lease_path(
    target_credential_digest,target_boot_id,target_lease_token,target_lease_fence,
    target_owner_user_ids,false
  );
  select * into session_entry from atum.agent_sessions
    where id=resolved_session_id for update;
  if session_entry.id is null then raise exception 'invalid_payload' using errcode='22023'; end if;
  if not atum.agent_session_is_live(session_entry.id) then
    session_entry:=atum.observe_agent_session(session_entry.id);
    return atum.agent_session_refusal(session_entry.id,'session_not_live');
  end if;
  select * into grant_entry from atum.agent_action_grants
    where id=target_grant_id and session_id=resolved_session_id for update;
  if grant_entry.id is null then raise exception 'invalid_payload' using errcode='22023'; end if;
  if grant_entry.state='expired' or grant_entry.expires_at<=now() then
    update atum.agent_action_grants set state='expired',decided_at=coalesce(decided_at,now())
      where id=grant_entry.id and state='approved';
    return atum.agent_session_refusal(session_entry.id,'grant_expired');
  end if;
  if grant_entry.state<>'approved' then raise exception 'invalid_payload' using errcode='22023'; end if;
  if grant_entry.grant_request_canonical is null or grant_entry.grant_request_key_id is null
    or grant_entry.grant_request_signature is null
  then raise exception 'grant_unsigned' using errcode='55000'; end if;
  encoded_canonical:=translate(rtrim(replace(replace(
    encode(convert_to(grant_entry.grant_request_canonical,'UTF8'),'base64'),
    E'\n',''),E'\r',''),'='),'+/','-_');
  return jsonb_build_object(
    'profile','atum.agent-grant-delivery/1',
    'grant_id',grant_entry.id,
    'grant_request_canonical_base64url',encoded_canonical,
    'grant_request_key_id',grant_entry.grant_request_key_id,
    'grant_request_signature',grant_entry.grant_request_signature
  );
end;
$$;

create function atum.record_agent_receipts(
  target_credential_digest bytea,target_session_id uuid,target_boot_id text,target_lease_token uuid,
  target_lease_fence bigint,target_receipts jsonb,target_owner_user_ids uuid[]
)
returns jsonb language plpgsql security definer set search_path='' as $$
declare authority jsonb; session_entry atum.agent_sessions%rowtype; lease_entry atum.agent_session_leases%rowtype;
  receipt_entry jsonb; existing atum.agent_receipts%rowtype; grant_entry atum.agent_action_grants%rowtype;
  request_entry atum.agent_session_requests%rowtype; receipt_id uuid; digest bytea; fingerprint text;
  receipt_sequence bigint;
  expected_sequence bigint; first_sequence bigint; last_sequence bigint; existing_count integer:=0;
  entry_index integer:=0; expired_grant_ids uuid[]:=array[]::uuid[];
  batch_count integer; budget_allowed boolean; budget_remaining integer; retry_after integer;
  started timestamptz; completed timestamptz; upper_bound timestamptz; post_terminal boolean;
  consume_result jsonb; resolved_session_id uuid;
begin
  if target_receipts is null or jsonb_typeof(target_receipts)<>'array'
    or jsonb_array_length(target_receipts) not between 1 and 32
  then raise exception 'invalid_payload' using errcode='22023'; end if;
  resolved_session_id:=atum.resolve_agent_session_lease_path(
    target_credential_digest,target_boot_id,target_lease_token,target_lease_fence,
    target_owner_user_ids,true
  );
  if resolved_session_id<>target_session_id then
    raise exception 'invalid_payload' using errcode='22023';
  end if;
  authority:=atum.require_agent_session_lease(target_credential_digest,target_session_id,target_boot_id,
    target_lease_token,target_lease_fence,target_owner_user_ids,true);
  if authority->>'status'<>'ok' then
    return atum.agent_session_refusal(target_session_id,authority->>'status');
  end if;
  post_terminal:=(authority->>'post_termination')::boolean;
  select * into session_entry from atum.agent_sessions where id=target_session_id for update;
  select * into lease_entry from atum.agent_session_leases where id=(authority->>'lease_id')::uuid;
  batch_count:=jsonb_array_length(target_receipts);
  begin
    first_sequence:=(target_receipts->0->>'sequence')::bigint;
    last_sequence:=(target_receipts->(batch_count-1)->>'sequence')::bigint;
  exception when others then raise exception 'invalid_payload' using errcode='22023'; end;
  if first_sequence<1 or last_sequence-first_sequence+1<>batch_count
  then raise exception 'sequence_conflict' using errcode='40001'; end if;

  for receipt_entry in select value from jsonb_array_elements(target_receipts) loop
    begin digest:=decode(receipt_entry->>'receipt_key_digest','hex');
      receipt_sequence:=(receipt_entry->>'sequence')::bigint;
      started:=(receipt_entry->>'started_at')::timestamptz;
      completed:=(receipt_entry->>'completed_at')::timestamptz;
    exception when others then raise exception 'invalid_payload' using errcode='22023'; end;
    if octet_length(digest)<>32 or receipt_sequence<>first_sequence+entry_index
      or receipt_entry->>'operation' is null
      or char_length(trim(receipt_entry->>'operation')) not between 1 and 160
      or receipt_entry->>'outcome' not in ('succeeded','partial','failed','skipped')
      or (receipt_entry ? 'detail' and (jsonb_typeof(receipt_entry->'detail')<>'string'
        or char_length(receipt_entry->>'detail')>500))
      or not atum.agent_receipt_effect_is_valid(coalesce(receipt_entry->'effect','{}'::jsonb))
      or jsonb_typeof(coalesce(receipt_entry->'resource_refs','[]'::jsonb))<>'array'
      or jsonb_array_length(coalesce(receipt_entry->'resource_refs','[]'::jsonb))>16
      or pg_column_size(coalesce(receipt_entry->'resource_refs','[]'::jsonb))>32768
      or completed<started
    then raise exception 'invalid_payload' using errcode='22023'; end if;
    entry_index:=entry_index+1;
    fingerprint:=atum.agent_receipt_request_fingerprint(receipt_entry);
    select * into existing from atum.agent_receipts
      where session_id=session_entry.id and receipt_key_digest=digest;
    if existing.id is not null then
      if existing.receipt_request_fingerprint<>fingerprint or existing.sequence<>(receipt_entry->>'sequence')::bigint
      then raise exception 'agent_receipt_idempotency_conflict' using errcode='23505'; end if;
      existing_count:=existing_count+1;
    end if;

  end loop;
  if existing_count=batch_count then
    return atum.agent_session_v4_ack(session_entry.id,lease_entry.id,true);
  elsif existing_count<>0 then
    raise exception 'agent_receipt_idempotency_conflict' using errcode='23505';
  end if;
  for receipt_entry in select value from jsonb_array_elements(target_receipts) loop
    if receipt_entry->>'request_id' is null then
      select * into request_entry from atum.agent_session_requests
        where id=session_entry.current_request_id and session_id=session_entry.id;
    else
      begin
        select * into request_entry from atum.agent_session_requests
          where id=(receipt_entry->>'request_id')::uuid and session_id=session_entry.id;
      exception when invalid_text_representation then
        raise exception 'invalid_payload' using errcode='22023';
      end;
      if request_entry.id is null then raise exception 'request_not_in_session' using errcode='22023'; end if;
    end if;
    if request_entry.id is null then raise exception 'invalid_payload' using errcode='22023'; end if;
    if post_terminal and receipt_entry->>'grant_id' is not null
    then raise exception 'invalid_payload' using errcode='22023'; end if;
    if receipt_entry->>'grant_id' is not null then
      begin
        select * into grant_entry from atum.agent_action_grants
          where id=(receipt_entry->>'grant_id')::uuid and session_id=session_entry.id for update;
      exception when invalid_text_representation then
        raise exception 'invalid_payload' using errcode='22023';
      end;
      if grant_entry.state='consumed' then
        raise exception 'agent_grant_idempotency_conflict' using errcode='23505';
      end if;
      if grant_entry.id is null
        or grant_entry.device_installation_id<>(authority->>'installation_id')::uuid
        or grant_entry.session_lease_fence<>lease_entry.lease_fence
        or grant_entry.state not in ('approved','expired')
      then raise exception 'invalid_payload' using errcode='22023'; end if;
      if grant_entry.state='expired' or grant_entry.expires_at<=now() then
        if not grant_entry.id=any(expired_grant_ids) then
          expired_grant_ids:=array_append(expired_grant_ids,grant_entry.id);
        end if;
      elsif grant_entry.grant_request_signature is null then
        raise exception 'grant_unsigned' using errcode='22023';
      end if;
    end if;
  end loop;
  select coalesce(max(sequence),0)+1 into expected_sequence from atum.agent_receipts
    where session_id=session_entry.id;
  if first_sequence<>expected_sequence then raise exception 'sequence_conflict' using errcode='40001'; end if;
  if not post_terminal and not atum.agent_session_is_live(session_entry.id) then
    session_entry:=atum.observe_agent_session(session_entry.id);
    return atum.agent_session_refusal(session_entry.id,'session_not_live');
  end if;
  if last_sequence>20000 then
    if not post_terminal then
      update atum.agent_sessions set state='interrupted',terminal_reason='receipt_budget_exhausted',
        terminated_at=now(),updated_at=now() where id=session_entry.id returning * into session_entry;
      update atum.agent_session_leases set state='closed',closed_at=now()
        where session_id=session_entry.id and state='active';
      update atum.agent_action_grants set state=case when state='proposed' then 'cancelled' else 'revoked' end,
        decided_at=coalesce(decided_at,now()) where session_id=session_entry.id and state in ('proposed','approved');
      perform atum.revoke_agent_session_children(
        session_entry.id,'receipt_budget_exhausted',session_entry.terminated_at
      );
      insert into atum.agent_session_events(session_id,user_id,device_installation_id,event_type,details)
      values(session_entry.id,session_entry.user_id,session_entry.device_installation_id,'budget_exhausted',
        jsonb_build_object('accepted_through_sequence',expected_sequence-1,'rejected_last_sequence',last_sequence));
    end if;
    return atum.agent_session_refusal(session_entry.id,'receipt_budget_exhausted');
  end if;
  if cardinality(expired_grant_ids)>0 then
    update atum.agent_action_grants set state='expired',decided_at=coalesce(decided_at,now())
      where id=any(expired_grant_ids) and state='approved';
    return atum.agent_session_refusal(session_entry.id,'grant_expired');
  end if;
  if not post_terminal then
    select allowed,remaining,retry_after_seconds into budget_allowed,budget_remaining,retry_after
      from atum.check_agent_receipt_budget(session_entry.id,batch_count);
    if not budget_allowed then
      return atum.agent_session_refusal(session_entry.id,'rate_limited',retry_after);
    end if;
  end if;
  upper_bound:=coalesce(session_entry.terminated_at,now());
  for receipt_entry in select value from jsonb_array_elements(target_receipts) loop
    digest:=decode(receipt_entry->>'receipt_key_digest','hex');
    fingerprint:=atum.agent_receipt_request_fingerprint(receipt_entry);
    if receipt_entry->>'request_id' is null then
      select * into request_entry from atum.agent_session_requests
        where id=session_entry.current_request_id and session_id=session_entry.id;
    else
      select * into request_entry from atum.agent_session_requests
        where id=(receipt_entry->>'request_id')::uuid and session_id=session_entry.id;
    end if;
    if receipt_entry->>'grant_id' is not null then
      select * into grant_entry from atum.agent_action_grants
        where id=(receipt_entry->>'grant_id')::uuid and session_id=session_entry.id for update;
    else grant_entry:=null; end if;
    started:=least(greatest((receipt_entry->>'started_at')::timestamptz,session_entry.opened_at),upper_bound);
    completed:=least(greatest((receipt_entry->>'completed_at')::timestamptz,started),upper_bound);
    insert into atum.agent_receipts(
      session_id,user_id,device_installation_id,request_id,session_lease_fence,sequence,
      receipt_key_digest,receipt_request_fingerprint,operation,outcome,detail,effect,resource_refs,
      grant_id,started_at,completed_at,post_termination
    ) values(
      session_entry.id,session_entry.user_id,session_entry.device_installation_id,request_entry.id,
      lease_entry.lease_fence,(receipt_entry->>'sequence')::bigint,digest,fingerprint,
      trim(receipt_entry->>'operation'),receipt_entry->>'outcome',receipt_entry->>'detail',
      coalesce(receipt_entry->'effect','{}'::jsonb),coalesce(receipt_entry->'resource_refs','[]'::jsonb),
      grant_entry.id,started,completed,post_terminal
    ) returning id into receipt_id;
    if grant_entry.id is not null then
      consume_result:=atum.consume_agent_grant(target_credential_digest,session_entry.id,target_boot_id,
        target_lease_token,target_lease_fence,grant_entry.id,receipt_id,target_owner_user_ids);
      if consume_result->>'status'<>'ok' then
        raise exception 'agent_grant_consumption_changed_after_validation' using errcode='40001';
      end if;
    end if;
  end loop;
  insert into atum.agent_session_events(session_id,user_id,device_installation_id,event_type,details)
  values(session_entry.id,session_entry.user_id,session_entry.device_installation_id,
    case when post_terminal then 'post_termination_report' else 'reported' end,
    jsonb_build_object('first_sequence',first_sequence,'last_sequence',last_sequence,'count',batch_count));
  if not post_terminal and last_sequence>19500 then
    update atum.agent_sessions set state='interrupted',terminal_reason='receipt_budget_exhausted',
      terminated_at=now(),updated_at=now() where id=session_entry.id returning * into session_entry;
    update atum.agent_session_leases set state='closed',closed_at=now()
      where session_id=session_entry.id and state='active';
    update atum.agent_action_grants set state=case when state='proposed' then 'cancelled' else 'revoked' end,
      decided_at=coalesce(decided_at,now()) where session_id=session_entry.id and state in ('proposed','approved');
    perform atum.revoke_agent_session_children(
      session_entry.id,'receipt_budget_exhausted',session_entry.terminated_at
    );
    insert into atum.agent_session_events(session_id,user_id,device_installation_id,event_type,details)
    values(session_entry.id,session_entry.user_id,session_entry.device_installation_id,'budget_exhausted',
      jsonb_build_object('accepted_through_sequence',last_sequence));
    return atum.agent_session_refusal(session_entry.id,'receipt_budget_exhausted');
  end if;
  return atum.agent_session_v4_ack(session_entry.id,lease_entry.id,false);
end;
$$;

create function atum.settle_agent_session(
  target_credential_digest bytea,target_session_id uuid,target_boot_id text,target_lease_token uuid,
  target_lease_fence bigint,target_outcome text,target_message text,target_receipts jsonb,target_owner_user_ids uuid[]
)
returns jsonb language plpgsql security definer set search_path='' as $$
declare authority jsonb; report_result jsonb; session_entry atum.agent_sessions%rowtype;
  terminal_state text; reason text; resolved_session_id uuid;
begin
  if target_outcome not in ('completed','failed','interrupted') or target_message is null
    or char_length(target_message)>500
    or (target_receipts is not null and (jsonb_typeof(target_receipts)<>'array'
      or jsonb_array_length(target_receipts)>32))
  then raise exception 'invalid_payload' using errcode='22023'; end if;
  resolved_session_id:=atum.resolve_agent_session_lease_path(
    target_credential_digest,target_boot_id,target_lease_token,target_lease_fence,
    target_owner_user_ids,true
  );
  if resolved_session_id<>target_session_id then
    raise exception 'lease_conflict' using errcode='40001';
  end if;
  authority:=atum.require_agent_session_lease(target_credential_digest,target_session_id,target_boot_id,
    target_lease_token,target_lease_fence,target_owner_user_ids,false);
  if authority->>'status'<>'ok' then
    return atum.agent_session_refusal(target_session_id,authority->>'status');
  end if;
  select * into session_entry from atum.agent_sessions where id=target_session_id for update;
  if not atum.agent_session_is_live(session_entry.id) then
    session_entry:=atum.observe_agent_session(session_entry.id);
    return atum.agent_session_refusal(session_entry.id,'session_not_live');
  end if;
  if target_receipts is not null and jsonb_array_length(target_receipts)>0 then
    report_result:=atum.record_agent_receipts(target_credential_digest,target_session_id,target_boot_id,
      target_lease_token,target_lease_fence,target_receipts,target_owner_user_ids);
    if report_result->>'status'<>'ok' then return report_result; end if;
  end if;
  terminal_state:=case target_outcome when 'completed' then 'completed' when 'failed' then 'failed' else 'interrupted' end;
  reason:=case target_outcome when 'completed' then 'agent_reported_complete'
    when 'failed' then 'agent_reported_failure' else 'agent_reported_interrupt' end;
  update atum.agent_sessions set state=terminal_state,terminal_reason=reason,terminated_at=now(),updated_at=now()
    where id=target_session_id returning * into session_entry;
  update atum.agent_session_leases set state='closed',closed_at=now()
    where session_id=session_entry.id and state='active';
  update atum.agent_session_requests set closed_at=now(),close_reason='session_terminated'
    where session_id=session_entry.id and closed_at is null;
  update atum.agent_action_grants set state=case when state='proposed' then 'cancelled' else 'revoked' end,
    decided_at=coalesce(decided_at,now()) where session_id=session_entry.id and state in ('proposed','approved');
  perform atum.revoke_agent_session_children(session_entry.id,reason,session_entry.terminated_at);
  insert into atum.agent_session_events(session_id,user_id,device_installation_id,event_type,details)
  values(session_entry.id,session_entry.user_id,session_entry.device_installation_id,
    case target_outcome when 'completed' then 'completed' when 'failed' then 'failed' else 'interrupted' end,
    jsonb_build_object('message',target_message));
  return atum.agent_session_v4_ack(session_entry.id,(authority->>'lease_id')::uuid,false);
end;
$$;

create function atum.stop_agent_session(target_user_id uuid,target_session_id uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
declare session_entry atum.agent_sessions%rowtype; stopped_at timestamptz:=now();
begin
  select * into session_entry from atum.agent_sessions
    where id=target_session_id and user_id=target_user_id for update;
  if session_entry.id is null then return null; end if;
  if session_entry.state in ('completed','interrupted','expired','revoked','failed') then
    return jsonb_build_object('status','ok','session_id',session_entry.id,'session_state',session_entry.state,
      'terminal_reason',session_entry.terminal_reason);
  end if;
  update atum.agent_sessions set state='revoked',terminal_reason='owner_stopped',
    terminated_at=stopped_at,updated_at=stopped_at where id=session_entry.id returning * into session_entry;
  update atum.agent_session_leases set state='closed',closed_at=stopped_at
    where session_id=session_entry.id and state='active';
  update atum.agent_session_requests set closed_at=stopped_at,close_reason='session_terminated'
    where session_id=session_entry.id and closed_at is null;
  update atum.agent_action_grants set state=case when state='proposed' then 'cancelled' else 'revoked' end,
    decided_at=coalesce(decided_at,stopped_at) where session_id=session_entry.id and state in ('proposed','approved');
  perform atum.revoke_agent_session_children(session_entry.id,'owner_stopped',stopped_at);
  insert into atum.agent_session_events(session_id,user_id,device_installation_id,event_type,details)
  values(session_entry.id,session_entry.user_id,session_entry.device_installation_id,'stopped','{}');
  return jsonb_build_object('status','ok','session_id',session_entry.id,'session_state',session_entry.state,
    'terminal_reason',session_entry.terminal_reason);
end;
$$;

create or replace function atum.revoke_device_installation(
  target_user_id uuid,target_installation_id uuid,target_reason text
)
returns jsonb language plpgsql security definer set search_path='' as $$
declare installation atum.device_installations%rowtype; revoked_time timestamptz:=now();
  session_entry atum.agent_sessions%rowtype;
begin
  select * into installation from atum.device_installations
    where id=target_installation_id and user_id=target_user_id for update;
  if installation.id is null then return null; end if;
  if installation.state not in ('revoked','unpaired') then
    select * into session_entry from atum.agent_sessions
      where device_installation_id=installation.id and state in ('running','waiting_approval') for update;
    if session_entry.id is not null then
      update atum.agent_sessions set state='revoked',terminal_reason='device_revoked',
        terminated_at=revoked_time,updated_at=revoked_time
        where id=session_entry.id returning * into session_entry;
      update atum.agent_session_leases set state='closed',closed_at=revoked_time
        where session_id=session_entry.id and state='active';
      update atum.agent_session_requests set closed_at=revoked_time,close_reason='session_terminated'
        where session_id=session_entry.id and closed_at is null;
      update atum.agent_action_grants
        set state=case when state='proposed' then 'cancelled' else 'revoked' end,
          decided_at=coalesce(decided_at,revoked_time)
        where session_id=session_entry.id and state in ('proposed','approved');
      perform atum.revoke_agent_session_children(session_entry.id,'device_revoked',revoked_time);
      insert into atum.agent_session_events(
        session_id,user_id,device_installation_id,event_type,details
      ) values(
        session_entry.id,session_entry.user_id,session_entry.device_installation_id,'stopped',
        jsonb_build_object('reason','device_revoked')
      );
    end if;
    update atum.device_installations set state='revoked',revoked_at=revoked_time,updated_at=revoked_time
      where id=installation.id;
    update atum.device_credentials set state='revoked',revoked_at=revoked_time
      where installation_id=installation.id and state in ('active','rotated');
    update atum.device_pairings set state='revoked',revoked_at=revoked_time
      where installation_id=installation.id and state='exchanged';
    update atum.action_execution_attempts set state='revoked'
      where device_installation_id=installation.id and state in ('claimed','running','uncertain');
    update atum.action_executions execution set state='revoked',completed_at=revoked_time,updated_at=revoked_time
      where execution.id in (
        select attempt.execution_id from atum.action_execution_attempts attempt
        where attempt.device_installation_id=installation.id
      ) and execution.state in ('claimed','running','uncertain');
    insert into atum.device_audit_events(installation_id,user_id,event_type,details)
    values(installation.id,target_user_id,'revoked',jsonb_build_object('reason',trim(target_reason)));
    insert into atum.action_audit_events(execution_id,user_id,event_type,details)
    select attempt.execution_id,target_user_id,'revoked',jsonb_build_object('reason','device_revoked')
    from atum.action_execution_attempts attempt
    join atum.action_executions execution on execution.id=attempt.execution_id
    where attempt.device_installation_id=installation.id
      and attempt.state='revoked' and execution.state='revoked';
  else
    revoked_time:=installation.revoked_at;
  end if;
  return jsonb_build_object('installation_id',installation.id,'state','revoked','revoked_at',revoked_time);
end;
$$;

create function atum.get_agent_session_view(target_user_id uuid,target_session_id uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
declare session_entry atum.agent_sessions%rowtype; result jsonb;
begin
  select * into session_entry from atum.agent_sessions
    where id=target_session_id and user_id=target_user_id for update;
  if session_entry.id is null then return null; end if;
  if session_entry.state in ('running','waiting_approval')
    and not atum.agent_session_is_live(session_entry.id) then
    session_entry:=atum.observe_agent_session(session_entry.id);
  end if;
  select jsonb_build_object(
    'session_id',session_entry.id,'session_state',session_entry.state,
    'terminal_reason',session_entry.terminal_reason,
    'copy_key','agent_session.'||coalesce(session_entry.terminal_reason,session_entry.state),
    'opened_at',session_entry.opened_at,'terminated_at',session_entry.terminated_at,
    'hard_expires_at',session_entry.hard_expires_at,'last_seen_at',session_entry.last_seen_at,
    'conversation_id',session_entry.conversation_id,'origin_message_id',session_entry.origin_message_id,
    'device',jsonb_build_object('installation_id',installation.id,'display_name',installation.display_name,
      'state',installation.state),
    'lease_expires_at',(select max(lease_expires_at) from atum.agent_session_leases
      where session_id=session_entry.id),
    'closed_through_request_sequence',coalesce((select min(sequence)-1 from atum.agent_session_requests
      where session_id=session_entry.id and closed_at is null),
      (select max(sequence) from atum.agent_session_requests where session_id=session_entry.id),0),
    'open_request_count',(select count(*) from atum.agent_session_requests
      where session_id=session_entry.id and closed_at is null),
    'requests',coalesce((select jsonb_agg(jsonb_build_object(
      'request_id',request_entry.id,'sequence',request_entry.sequence,'message_id',request_entry.message_id,
      'conversation_id',request_entry.conversation_id,'requested_at',request_entry.requested_at,
      'delivery_count',request_entry.delivery_count,'first_delivered_at',request_entry.first_delivered_at,
      'acknowledged_at',request_entry.acknowledged_at,
      'acknowledged_lease_fence',request_entry.acknowledged_lease_fence,
      'closed_at',request_entry.closed_at,'close_reason',request_entry.close_reason,
      'recalled_at',message.recalled_at
    ) order by request_entry.sequence) from atum.agent_session_requests request_entry
      join atum.messages message on message.id=request_entry.message_id
      where request_entry.session_id=session_entry.id),'[]'::jsonb),
    'grants',coalesce((select jsonb_agg(jsonb_build_object(
      'grant_id',grant_entry.id,'request_id',grant_entry.request_id,'state',grant_entry.state,
      'label',grant_entry.label,'command',grant_entry.command,'command_medium',grant_entry.command_medium,
      'effect',grant_entry.effect,'effect_measured',grant_entry.effect_measured,
      'claimed_domain',grant_entry.claimed_domain,'reversible',grant_entry.reversible,
      'cancellable',grant_entry.cancellable,'proposed_at',grant_entry.proposed_at,
      'expires_at',grant_entry.expires_at,'decided_at',grant_entry.decided_at,
      'approved_at',grant_entry.approved_at,'consumed_at',grant_entry.consumed_at
    ) order by grant_entry.proposed_at,grant_entry.id) from atum.agent_action_grants grant_entry
      where grant_entry.session_id=session_entry.id),'[]'::jsonb),
    'receipts',coalesce((select jsonb_agg(jsonb_build_object(
      'receipt_id',receipt_entry.id,'request_id',receipt_entry.request_id,'sequence',receipt_entry.sequence,
      'operation',receipt_entry.operation,'outcome',receipt_entry.outcome,'detail',receipt_entry.detail,
      'effect',receipt_entry.effect,'resource_refs',receipt_entry.resource_refs,'grant_id',receipt_entry.grant_id,
      'started_at',receipt_entry.started_at,'completed_at',receipt_entry.completed_at,
      'recorded_at',receipt_entry.recorded_at
    ) order by receipt_entry.sequence) from (select * from atum.agent_receipts
      where session_id=session_entry.id and not post_termination order by sequence desc limit 100) receipt_entry),'[]'::jsonb),
    'reconciliation_claims',coalesce((select jsonb_agg(jsonb_build_object(
      'receipt_id',receipt_entry.id,'request_id',receipt_entry.request_id,'sequence',receipt_entry.sequence,
      'operation',receipt_entry.operation,'outcome',receipt_entry.outcome,'detail',receipt_entry.detail,
      'effect',receipt_entry.effect,'resource_refs',receipt_entry.resource_refs,
      'started_at',receipt_entry.started_at,'completed_at',receipt_entry.completed_at,
      'recorded_at',receipt_entry.recorded_at,'post_termination',true
    ) order by receipt_entry.sequence) from (select * from atum.agent_receipts
      where session_id=session_entry.id and post_termination order by sequence desc limit 100) receipt_entry),'[]'::jsonb),
    'child_executions',coalesce((select jsonb_agg(jsonb_build_object(
      'execution_id',execution.id,'proposal_id',execution.proposal_id,'state',execution.state,
      'claimed_at',execution.claimed_at,'started_at',execution.started_at,
      'completed_at',execution.completed_at,'updated_at',execution.updated_at
    ) order by execution.queued_at,execution.id) from atum.action_executions execution
      where execution.agent_session_id=session_entry.id),'[]'::jsonb)
  ) into result
  from atum.device_installations installation where installation.id=session_entry.device_installation_id;
  return result;
end;
$$;

create function atum.list_agent_sessions(target_user_id uuid,target_limit integer default 20)
returns jsonb language plpgsql security definer set search_path='' as $$
declare target_id uuid; bounded_limit integer:=least(greatest(coalesce(target_limit,20),1),50); result jsonb;
begin
  for target_id in select id from atum.agent_sessions
    where user_id=target_user_id and state in ('running','waiting_approval')
    order by updated_at desc,id desc limit bounded_limit
  loop
    if not atum.agent_session_is_live(target_id) then perform atum.observe_agent_session(target_id); end if;
  end loop;
  select coalesce(jsonb_agg(jsonb_build_object(
    'session_id',session_entry.id,'session_state',session_entry.state,
    'terminal_reason',session_entry.terminal_reason,
    'copy_key','agent_session.'||coalesce(session_entry.terminal_reason,session_entry.state),
    'device_name',session_entry.device_name,'opened_at',session_entry.opened_at,
    'terminated_at',session_entry.terminated_at,'updated_at',session_entry.updated_at
  ) order by session_entry.updated_at desc,session_entry.id desc),'[]'::jsonb) into result
  from (select session_row.*,installation.display_name as device_name
    from atum.agent_sessions session_row
    join atum.device_installations installation on installation.id=session_row.device_installation_id
    where session_row.user_id=target_user_id
    order by session_row.updated_at desc,session_row.id desc
    limit bounded_limit) session_entry;
  return result;
end;
$$;

revoke all on function atum.check_agent_receipt_budget(uuid,integer) from public,anon,authenticated,service_role,atum_execution_request_authority;
revoke all on function atum.stamp_agent_session_execution() from public,anon,authenticated,service_role,atum_execution_request_authority;
revoke all on function atum.guard_agent_session_binding() from public,anon,authenticated,service_role,atum_execution_request_authority;
revoke all on function atum.guard_agent_session_execution_attempt() from public,anon,authenticated,service_role,atum_execution_request_authority;
revoke all on function atum.require_agent_session_lease(bytea,uuid,text,uuid,bigint,uuid[],boolean) from public,anon,authenticated,service_role,atum_execution_request_authority;
revoke all on function atum.agent_session_refusal(uuid,text,integer) from public,anon,authenticated,service_role,atum_execution_request_authority;
revoke all on function atum.propose_agent_grant(uuid,uuid,bigint,bytea,text,text,text,jsonb,boolean,text,boolean,boolean,integer) from public,anon,authenticated,service_role,atum_execution_request_authority;
revoke all on function atum.propose_agent_grant(bytea,uuid,text,uuid,bigint,uuid,bytea,text,text,text,jsonb,boolean,text,boolean,boolean,integer,uuid[]) from public,anon,authenticated,service_role,atum_execution_request_authority;
revoke all on function atum.agent_session_v4_ack(uuid,uuid,boolean) from public,anon,authenticated,service_role,atum_execution_request_authority;
revoke all on function atum.get_agent_grant_delivery(bytea,uuid,text,uuid,bigint,uuid[]) from public,anon,authenticated,service_role,atum_execution_request_authority;
revoke all on function atum.agent_receipt_request_fingerprint(jsonb) from public,anon,authenticated,service_role,atum_execution_request_authority;
revoke all on function atum.consume_agent_grant(bytea,uuid,text,uuid,bigint,uuid,uuid,uuid[]) from public,anon,authenticated,service_role,atum_execution_request_authority;
revoke all on function atum.record_agent_receipts(bytea,uuid,text,uuid,bigint,jsonb,uuid[]) from public,anon,authenticated,service_role,atum_execution_request_authority;
revoke all on function atum.revoke_agent_session_children(uuid,text,timestamptz) from public,anon,authenticated,service_role,atum_execution_request_authority;
revoke all on function atum.settle_agent_session(bytea,uuid,text,uuid,bigint,text,text,jsonb,uuid[]) from public,anon,authenticated,service_role,atum_execution_request_authority;
revoke all on function atum.stop_agent_session(uuid,uuid) from public,anon,authenticated,service_role,atum_execution_request_authority;
revoke all on function atum.get_agent_session_view(uuid,uuid) from public,anon,authenticated,service_role,atum_execution_request_authority;
revoke all on function atum.list_agent_sessions(uuid,integer) from public,anon,authenticated,service_role,atum_execution_request_authority;
grant execute on function atum.record_agent_receipts(bytea,uuid,text,uuid,bigint,jsonb,uuid[]) to service_role;
grant execute on function atum.propose_agent_grant(bytea,uuid,text,uuid,bigint,uuid,bytea,text,text,text,jsonb,boolean,text,boolean,boolean,integer,uuid[]) to service_role;
grant execute on function atum.get_agent_grant_delivery(bytea,uuid,text,uuid,bigint,uuid[]) to service_role;
grant execute on function atum.settle_agent_session(bytea,uuid,text,uuid,bigint,text,text,jsonb,uuid[]) to service_role;
grant execute on function atum.stop_agent_session(uuid,uuid) to service_role;
grant execute on function atum.get_agent_session_view(uuid,uuid) to service_role;
grant execute on function atum.list_agent_sessions(uuid,integer) to service_role;
