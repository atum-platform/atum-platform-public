-- Team Space T1: one globally shared, fenced SDK room manager and one immutable
-- Matrix room attempt per logical company channel. This manager has no model,
-- transcript, wallet, tool, generic-send, CoS or employee-device capability.
begin;

create table atum_private.company_channel_manager (
  singleton boolean primary key default true check (singleton),
  executor uuid not null unique default gen_random_uuid(),
  principal uuid not null unique references atum.principals(id),
  controller uuid not null references atum_private.cloud_controllers(id),
  issuer text not null,
  mas_user text not null check (mas_user ~ '^[A-Za-z0-9]{1,64}$'),
  matrix_user text not null unique check (matrix_user ~ '^@[!-9;-~]{1,255}:[!-~]{1,255}$'),
  device text not null unique default upper('ATUM_TEAM_MANAGER_'||gen_random_uuid()::text),
  assignment_epoch bigint not null default 1 check (assignment_epoch > 0),
  assignment_state text not null default 'active'
    check (assignment_state in ('active','draining','released')),
  session_state text not null default 'creating'
    check (session_state in ('creating','rotating','active','revoking','revoked')),
  session_operation uuid,
  session_action text check (session_action in ('create','rotate')),
  last_session_operation uuid,
  last_session_expires timestamptz,
  session_id text unique check (session_id ~ '^[A-Za-z0-9]{1,255}$'),
  session_expires timestamptz,
  store_generation bigint not null default 1 check (store_generation > 0),
  trust text not null default 'pending'
    check (trust in ('pending','active','recovery_needed')),
  lease_holder uuid,
  lease_token text check (
    lease_token is null or length(lease_token) between 32 and 512
      and lease_token ~ '^[A-Za-z0-9_-]+$'
  ),
  lease_generation bigint not null default 0 check (lease_generation >= 0),
  lease_acquired timestamptz,
  lease_expires timestamptz,
  check ((session_operation is null)=(session_action is null)),
  check ((lease_holder is null)=(lease_token is null)),
  check ((lease_holder is null)=(lease_acquired is null)),
  check ((lease_holder is null)=(lease_expires is null))
);

create table atum_private.company_channel_manager_custody (
  assignment_epoch bigint primary key check (assignment_epoch > 0),
  generation bigint not null check (generation > 0),
  sealed text not null check (
    length(sealed) between 64 and 8192 and sealed ~ '^[A-Za-z0-9_-]+$'
  ),
  created_at timestamptz not null default clock_timestamp()
);

create table atum_private.company_channel_rooms (
  company uuid not null,
  channel uuid not null,
  attempt uuid not null unique default gen_random_uuid(),
  create_attempted boolean not null default false,
  room text unique check (room is null or room ~ '^![!-9;-~]{1,255}:[!-~]{1,255}$'),
  room_digest text check (room_digest is null or room_digest ~ '^[a-f0-9]{64}$'),
  policy_witness text check (policy_witness is null or policy_witness ~ '^[a-f0-9]{64}$'),
  reconciled_authority_generation bigint not null default 0
    check (reconciled_authority_generation >= 0),
  reconciled_channel_generation bigint not null default 0
    check (reconciled_channel_generation >= 0),
  reconciled_manager_epoch bigint not null default 0
    check (reconciled_manager_epoch >= 0),
  reconciled_channel_state text
    check (reconciled_channel_state is null or reconciled_channel_state in ('active','archived')),
  reconciled_members uuid[] not null default '{}',
  reconciled_exclusions uuid[] not null default '{}',
  failure_reason text,
  updated_at timestamptz not null default clock_timestamp(),
  primary key (company,channel),
  foreign key (company,channel) references atum_private.company_channels(company,id),
  check (room is null or create_attempted),
  check ((room is null)=(room_digest is null)),
  check ((reconciled_authority_generation=0)=(reconciled_channel_generation=0)),
  check ((reconciled_authority_generation=0)=(reconciled_manager_epoch=0)),
  check ((reconciled_authority_generation=0)=(reconciled_channel_state is null))
);
create index company_channel_rooms_pending_idx
  on atum_private.company_channel_rooms(
    reconciled_authority_generation,reconciled_channel_generation,company,channel
  );

alter table atum_private.company_channel_manager enable row level security;
alter table atum_private.company_channel_manager_custody enable row level security;
alter table atum_private.company_channel_rooms enable row level security;
revoke all on atum_private.company_channel_manager,
  atum_private.company_channel_manager_custody,
  atum_private.company_channel_rooms
  from public,anon,authenticated,service_role,ledger_service;

insert into atum_private.company_channel_rooms(company,channel)
  select company,id from atum_private.company_channels
  on conflict (company,channel) do nothing;

create function atum_private.company_channel_room_enqueue() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  insert into atum_private.company_channel_rooms(company,channel)
    values(new.company,new.id) on conflict do nothing;
  insert into atum_private.company_member_removal_channels(company,member,channel)
    select new.company,m.member,new.id
    from atum_private.company_memberships m
    where m.company=new.company and m.state='revoking'
    on conflict (company,member,channel) do nothing;
  return new;
end $$;
create trigger company_channel_room_enqueue
after insert on atum_private.company_channels
for each row execute function atum_private.company_channel_room_enqueue();

create function atum_private.company_channel_manager_human_guard() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  perform pg_advisory_xact_lock(
    hashtextextended('human-matrix-user:'||new.matrix_user,177)
  );
  if exists (
    select 1 from atum_private.company_channel_manager m
    where m.matrix_user=new.matrix_user
      or (m.issuer=new.issuer and m.mas_user=new.mas_user)
  ) then
    raise exception 'matrix_conflict' using errcode='PT409';
  end if;
  return new;
end $$;
create trigger company_channel_manager_human_guard
before insert or update on atum_private.human_matrix_users
for each row execute function atum_private.company_channel_manager_human_guard();

create function atum_private.company_channel_manager_agent_guard() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  perform pg_advisory_xact_lock(
    hashtextextended('human-matrix-user:'||new.matrix_user,177)
  );
  if exists (
    select 1 from atum_private.company_channel_manager m
    where m.issuer=new.issuer
      and (m.mas_user=new.mas_user or m.matrix_user=new.matrix_user)
  ) then
    raise exception 'matrix_conflict' using errcode='PT409';
  end if;
  return new;
end $$;
create trigger company_channel_manager_agent_guard
before insert or update on atum.matrix_agents
for each row execute function atum_private.company_channel_manager_agent_guard();

create function atum.company_channel_manager_assign(
  p_controller uuid,p_credential_digest text,p_issuer text,
  p_mas_user text,p_matrix_user text
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare m atum_private.company_channel_manager; v_principal uuid;
begin
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest)
    or p_issuer is null or p_mas_user !~ '^[A-Za-z0-9]{1,64}$'
    or p_matrix_user !~ '^@[!-9;-~]{1,255}:[!-~]{1,255}$' then
    raise exception 'matrix_denied';
  end if;
  select * into m from atum_private.company_channel_manager
    where singleton for update;
  if found then
    if (m.controller,m.issuer,m.mas_user,m.matrix_user)
      is distinct from (p_controller,p_issuer,p_mas_user,p_matrix_user) then
      raise exception 'matrix_request_conflict' using errcode='PT409';
    end if;
    if m.assignment_state='released' then
      update atum_private.company_channel_manager
        set assignment_state='active',assignment_epoch=assignment_epoch+1,
          lease_holder=null,lease_token=null,lease_acquired=null,lease_expires=null
        where singleton returning * into m;
    end if;
  else
    perform pg_advisory_xact_lock(
      hashtextextended(jsonb_build_array(p_issuer,p_mas_user)::text,132)
    );
    perform pg_advisory_xact_lock(
      hashtextextended('human-matrix-user:'||p_matrix_user,177)
    );
    if exists (
        select 1 from atum.principal_identities
        where issuer=p_issuer and subject=p_mas_user
      ) or exists (
        select 1 from atum_private.human_matrix_users
        where issuer=p_issuer and matrix_user=p_matrix_user
      ) or exists (
        select 1 from atum.matrix_agents
        where issuer=p_issuer and (mas_user=p_mas_user or matrix_user=p_matrix_user)
      ) or exists (
        select 1 from atum_private.company_room_services
        where issuer=p_issuer and (mas_user=p_mas_user or matrix_user=p_matrix_user)
      ) then
      raise exception 'matrix_denied';
    end if;
    insert into atum.principals(kind) values('agent') returning id into v_principal;
    insert into atum.principal_identities(issuer,subject,principal)
      values(p_issuer,p_mas_user,v_principal);
    insert into atum_private.company_channel_manager(
      principal,controller,issuer,mas_user,matrix_user
    ) values(v_principal,p_controller,p_issuer,p_mas_user,p_matrix_user)
    returning * into m;
  end if;
  return jsonb_build_object(
    'schemaVersion',1,'executorId',m.executor,'managerPrincipal',m.principal,
    'assignmentEpoch',m.assignment_epoch
  );
end $$;

create function atum_private.company_channel_manager_projection(
  m atum_private.company_channel_manager
) returns jsonb
language sql security definer set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object(
    'schemaVersion',1,'executorId',m.executor,'managerPrincipal',m.principal,
    'managerUserId',m.matrix_user,'deviceId',m.device,
    'assignmentEpoch',m.assignment_epoch,'storeGeneration',m.store_generation,
    'custodyGeneration',coalesce((
      select c.generation
      from atum_private.company_channel_manager_custody c
      where c.assignment_epoch=m.assignment_epoch
    ),0),
    'sessionState',case when m.session_state in ('active','rotating') then 'active'
      when m.session_state in ('revoking','revoked') then 'recovery_needed'
      else 'absent' end,
    'trustState',m.trust,'role','shared_sdk_channel_room_manager',
    'capabilityProfile','team_space_channel_rooms_only'
  )
$$;

create function atum_private.company_channel_manager_assert_term(
  p_controller uuid,p_digest text,p_executor uuid,
  p_holder uuid,p_token text,p_epoch bigint
) returns atum_private.company_channel_manager
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare m atum_private.company_channel_manager;
begin
  if not atum_private.cloud_controller_current(p_controller,p_digest) then
    raise exception 'matrix_denied';
  end if;
  select * into m from atum_private.company_channel_manager
    where singleton and executor=p_executor for share;
  if not found or m.controller<>p_controller or m.assignment_state<>'active'
    or m.assignment_epoch<>p_epoch or m.lease_holder is distinct from p_holder
    or m.lease_token is distinct from p_token or m.lease_expires is null
    or m.lease_expires<=clock_timestamp() then
    raise exception 'matrix_denied';
  end if;
  return m;
end $$;

create function atum.company_channel_manager_assignment(
  p_controller uuid,p_credential_digest text
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare m atum_private.company_channel_manager;
begin
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest) then
    raise exception 'matrix_denied';
  end if;
  select * into m from atum_private.company_channel_manager
    where singleton and controller=p_controller
      and assignment_state in ('active','draining') for share;
  if not found then
    raise exception 'matrix_unavailable' using errcode='PT503';
  end if;
  return jsonb_build_object(
    'schemaVersion',1,'manager',atum_private.company_channel_manager_projection(m),
    '_issuer',m.issuer,'_masUser',m.mas_user,'_sessionId',m.session_id
  );
end $$;

create function atum.company_channel_manager_controller(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare m atum_private.company_channel_manager; op text;
  now_at timestamptz:=clock_timestamp(); c atum_private.company_channel_manager_custody;
  holder uuid; token text; epoch bigint; store_generation bigint;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or octet_length(p_input::text)>12288
    or jsonb_typeof(p_input->'operation')<>'string'
    or not atum_private.cloud_controller_current(p_controller,p_credential_digest) then
    raise exception 'matrix_denied';
  end if;
  op:=p_input->>'operation';
  select * into m from atum_private.company_channel_manager
    where singleton and executor=p_executor and controller=p_controller for update;
  if not found then raise exception 'matrix_denied'; end if;
  if op='plan' then
    if (select count(*) from jsonb_object_keys(p_input))<>1 then
      raise exception 'matrix_invalid';
    end if;
    return jsonb_build_object(
      'schemaVersion',1,'manager',atum_private.company_channel_manager_projection(m),
      '_issuer',m.issuer,'_masUser',m.mas_user,'_sessionId',m.session_id
    );
  end if;

  if op='lease-acquire' then
    if (select count(*) from jsonb_object_keys(p_input))<>3
      or jsonb_typeof(p_input->'holderId')<>'string'
      or p_input->>'holderId' !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
      or jsonb_typeof(p_input->'assignmentEpoch')<>'number' then
      raise exception 'matrix_invalid';
    end if;
    holder:=(p_input->>'holderId')::uuid;
    epoch:=(p_input->>'assignmentEpoch')::bigint;
    if epoch<>m.assignment_epoch or m.assignment_state<>'active' then
      raise exception 'matrix_denied';
    end if;
    if m.lease_expires>now_at then
      return jsonb_build_object(
        'schemaVersion',1,'held',false,'assignmentEpoch',m.assignment_epoch
      );
    end if;
    update atum_private.company_channel_manager
      set lease_holder=holder,
        lease_token=replace(gen_random_uuid()::text,'-','')||replace(gen_random_uuid()::text,'-',''),
        lease_generation=lease_generation+1,lease_acquired=now_at,
        lease_expires=now_at+interval '90 seconds'
      where singleton returning * into m;
    return jsonb_build_object(
      'schemaVersion',1,'held',true,'executorId',m.executor,
      'holderId',m.lease_holder,'leaseToken',m.lease_token,
      'leaseGeneration',m.lease_generation,'assignmentEpoch',m.assignment_epoch,
      'acquiredAt',floor(extract(epoch from m.lease_acquired)*1000),
      'expiresAt',floor(extract(epoch from m.lease_expires)*1000)
    );
  end if;

  if op in ('session-abandon','session-revoked') then
    -- Cleanup of a known provider effect remains possible after the lease is
    -- withdrawn. The exact operation/session fence below is the authority.
    null;
  else
    if jsonb_typeof(p_input->'holderId')<>'string'
      or p_input->>'holderId' !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
      or jsonb_typeof(p_input->'leaseToken')<>'string'
      or length(p_input->>'leaseToken') not between 32 and 512
      or p_input->>'leaseToken' !~ '^[A-Za-z0-9_-]+$'
      or jsonb_typeof(p_input->'assignmentEpoch')<>'number' then
      raise exception 'matrix_invalid';
    end if;
    holder:=(p_input->>'holderId')::uuid;
    token:=p_input->>'leaseToken';
    epoch:=(p_input->>'assignmentEpoch')::bigint;
    perform atum_private.company_channel_manager_assert_term(
      p_controller,p_credential_digest,p_executor,holder,token,epoch
    );
  end if;

  if op='lease-release' then
    if (select count(*) from jsonb_object_keys(p_input))<>4 then
      raise exception 'matrix_invalid';
    end if;
    update atum_private.company_channel_manager
      set lease_holder=null,lease_token=null,lease_acquired=null,lease_expires=null
      where singleton;
    return jsonb_build_object(
      'schemaVersion',1,'held',false,'assignmentEpoch',m.assignment_epoch
    );
  elsif op='lease-renew' then
    if (select count(*) from jsonb_object_keys(p_input))<>4 then
      raise exception 'matrix_invalid';
    end if;
    update atum_private.company_channel_manager
      set lease_expires=now_at+interval '90 seconds'
      where singleton returning * into m;
    return jsonb_build_object(
      'schemaVersion',1,'held',true,'executorId',m.executor,
      'holderId',m.lease_holder,'leaseToken',m.lease_token,
      'leaseGeneration',m.lease_generation,'assignmentEpoch',m.assignment_epoch,
      'acquiredAt',floor(extract(epoch from m.lease_acquired)*1000),
      'expiresAt',floor(extract(epoch from m.lease_expires)*1000)
    );
  elsif op='session-begin' then
    if (select count(*) from jsonb_object_keys(p_input))<>6
      or p_input->>'action' not in ('create','rotate')
      or jsonb_typeof(p_input->'storeGeneration')<>'number' then
      raise exception 'matrix_invalid';
    end if;
    store_generation:=(p_input->>'storeGeneration')::bigint;
    if store_generation<>m.store_generation then raise exception 'matrix_denied'; end if;
    if m.session_operation is not null then
      if m.session_action<>p_input->>'action' then
        raise exception 'matrix_request_conflict' using errcode='PT409';
      end if;
      return jsonb_build_object(
        'schemaVersion',1,'sessionOperationId',m.session_operation,
        'action',m.session_action,'providerAllowed',false,
        'manager',atum_private.company_channel_manager_projection(m),
        '_issuer',m.issuer,'_masUser',m.mas_user,'_sessionId',m.session_id
      );
    end if;
    if (p_input->>'action'='create' and m.session_state<>'creating')
      or (p_input->>'action'='rotate' and m.session_state<>'active') then
      raise exception 'matrix_denied';
    end if;
    update atum_private.company_channel_manager
      set session_state=case when p_input->>'action'='create' then 'creating' else 'rotating' end,
        session_operation=gen_random_uuid(),session_action=p_input->>'action'
      where singleton returning * into m;
    return jsonb_build_object(
      'schemaVersion',1,'sessionOperationId',m.session_operation,
      'action',m.session_action,'providerAllowed',true,
      'manager',atum_private.company_channel_manager_projection(m),
      '_issuer',m.issuer,'_masUser',m.mas_user,'_sessionId',m.session_id
    );
  elsif op='session-commit' then
    if (select count(*) from jsonb_object_keys(p_input))<>8
      or jsonb_typeof(p_input->'operationId')<>'string'
      or p_input->>'operationId' !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
      or jsonb_typeof(p_input->'sessionId')<>'string'
      or p_input->>'sessionId' !~ '^[A-Za-z0-9]{1,255}$'
      or jsonb_typeof(p_input->'expiresAt')<>'string'
      or jsonb_typeof(p_input->'storeGeneration')<>'number' then
      raise exception 'matrix_invalid';
    end if;
    if (p_input->>'storeGeneration')::bigint<>m.store_generation then
      raise exception 'matrix_denied';
    end if;
    if m.session_operation is null then
      if m.last_session_operation::text=p_input->>'operationId'
        and m.session_id=p_input->>'sessionId'
        and m.last_session_expires=(p_input->>'expiresAt')::timestamptz then
        return jsonb_build_object('schemaVersion',1,'committed',true,'sessionState','active');
      end if;
      if m.last_session_operation::text=p_input->>'operationId' then
        raise exception 'matrix_request_conflict' using errcode='PT409';
      end if;
      raise exception 'matrix_denied';
    end if;
    if p_input->>'operationId'<>m.session_operation::text
      or (p_input->>'expiresAt')::timestamptz<=now_at
      or (p_input->>'expiresAt')::timestamptz>now_at+interval '1 hour 5 seconds' then
      raise exception 'matrix_denied';
    end if;
    update atum_private.company_channel_manager
      set session_state='active',session_id=p_input->>'sessionId',
        session_expires=(p_input->>'expiresAt')::timestamptz,
        last_session_operation=session_operation,
        last_session_expires=(p_input->>'expiresAt')::timestamptz,
        session_operation=null,session_action=null
      where singleton returning * into m;
    return jsonb_build_object('schemaVersion',1,'committed',true,'sessionState','active');
  elsif op='session-abandon' then
    if (select count(*) from jsonb_object_keys(p_input))<>4
      or jsonb_typeof(p_input->'operationId')<>'string'
      or p_input->>'operationId' !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
      or not p_input ?& array['sessionId','expiresAt'] then
      raise exception 'matrix_invalid';
    end if;
    if p_input->'sessionId'<>'null'::jsonb and (
      jsonb_typeof(p_input->'sessionId')<>'string'
      or p_input->>'sessionId' !~ '^[A-Za-z0-9]{1,255}$'
    ) then raise exception 'matrix_invalid'; end if;
    if p_input->'expiresAt'<>'null'::jsonb
      and jsonb_typeof(p_input->'expiresAt')<>'string' then
      raise exception 'matrix_invalid';
    end if;
    if m.session_operation is null then
      if m.session_state='revoking'
        and m.last_session_operation::text=p_input->>'operationId' then
        return jsonb_build_object('schemaVersion',1,'abandoned',true,'sessionState','revoking');
      end if;
      if m.session_state='active'
        and m.last_session_operation::text=p_input->>'operationId'
        and m.session_id is not distinct from nullif(p_input->>'sessionId','')
        and p_input->'expiresAt'<>'null'::jsonb
        and m.last_session_expires=(p_input->>'expiresAt')::timestamptz then
        update atum_private.company_channel_manager
          set session_state='revoking',trust='recovery_needed',
            lease_holder=null,lease_token=null,lease_acquired=null,lease_expires=null
          where singleton;
        return jsonb_build_object('schemaVersion',1,'abandoned',true,'sessionState','revoking');
      end if;
      raise exception 'matrix_denied';
    end if;
    if p_input->>'operationId'<>m.session_operation::text then
      raise exception 'matrix_denied';
    end if;
    update atum_private.company_channel_manager
      set session_state='revoking',trust='recovery_needed',
        last_session_operation=session_operation,session_operation=null,session_action=null,
        session_id=coalesce(nullif(p_input->>'sessionId',''),session_id),
        session_expires=case when p_input->'expiresAt'='null'::jsonb
          then session_expires else (p_input->>'expiresAt')::timestamptz end,
        lease_holder=null,lease_token=null,lease_acquired=null,lease_expires=null
      where singleton;
    return jsonb_build_object('schemaVersion',1,'abandoned',true,'sessionState','revoking');
  elsif op='session-revoked' then
    if (select count(*) from jsonb_object_keys(p_input))<>2
      or jsonb_typeof(p_input->'sessionId')<>'string'
      or p_input->>'sessionId' !~ '^[A-Za-z0-9]{1,255}$' then
      raise exception 'matrix_invalid';
    end if;
    if m.session_state<>'revoking'
      or m.session_id is distinct from p_input->>'sessionId' then
      raise exception 'matrix_denied';
    end if;
    update atum_private.company_channel_manager
      set session_state='revoked',session_operation=null,session_action=null,
        lease_holder=null,lease_token=null,lease_acquired=null,lease_expires=null
      where singleton;
    return jsonb_build_object('schemaVersion',1,'revoked',true,'sessionState','revoked');
  elsif op in ('custody-get','custody-put') then
    if jsonb_typeof(p_input->'storeGeneration')<>'number'
      or (p_input->>'storeGeneration')::bigint<>m.store_generation then
      raise exception 'matrix_denied';
    end if;
    if op='custody-get' then
      if (select count(*) from jsonb_object_keys(p_input))<>5 then
        raise exception 'matrix_invalid';
      end if;
    else
      if (select count(*) from jsonb_object_keys(p_input))<>7
        or jsonb_typeof(p_input->'expectedGeneration')<>'number'
        or jsonb_typeof(p_input->'sealed')<>'string'
        or length(p_input->>'sealed') not between 64 and 8192
        or p_input->>'sealed' !~ '^[A-Za-z0-9_-]+$' then
        raise exception 'matrix_invalid';
      end if;
    end if;
    select * into c from atum_private.company_channel_manager_custody
      where assignment_epoch=m.assignment_epoch for update;
    if op='custody-put' then
      if c.sealed is not null and c.sealed<>p_input->>'sealed' then
        raise exception 'matrix_request_conflict' using errcode='PT409';
      end if;
      if c.sealed is null and (p_input->>'expectedGeneration')::bigint<>0 then
        raise exception 'matrix_request_conflict' using errcode='PT409';
      end if;
      insert into atum_private.company_channel_manager_custody(
        assignment_epoch,generation,sealed
      ) values(m.assignment_epoch,1,p_input->>'sealed') on conflict do nothing;
      select * into c from atum_private.company_channel_manager_custody
        where assignment_epoch=m.assignment_epoch;
      if m.session_state='active' and m.session_expires>now_at then
        update atum_private.company_channel_manager
          set trust='active' where singleton returning * into m;
      end if;
    end if;
    return jsonb_build_object(
      'schemaVersion',1,'executorId',m.executor,
      'assignmentEpoch',m.assignment_epoch,'storeGeneration',m.store_generation,
      'generation',coalesce(c.generation,0),'sealed',c.sealed
    );
  end if;
  raise exception 'matrix_invalid';
end $$;

create function atum_private.company_channel_context(
  p_controller uuid,p_digest text,p_company uuid,p_channel uuid
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare w atum_private.company_workspaces; ch atum_private.company_channels;
  m atum_private.company_channel_manager; members jsonb; exclusions jsonb;
  member_count bigint; exclusion_count bigint;
begin
  if not atum_private.cloud_controller_current(p_controller,p_digest) then
    raise exception 'matrix_denied';
  end if;
  select * into w from atum_private.company_workspaces
    where principal=p_company for share;
  if not found then raise exception 'matrix_denied'; end if;
  perform 1 from atum.principals
    where id=p_company and kind='organization' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  select * into ch from atum_private.company_channels
    where company=p_company and id=p_channel for share;
  if not found then raise exception 'matrix_not_found'; end if;
  select * into m from atum_private.company_channel_manager
    where singleton and controller=p_controller and assignment_state='active' for share;
  if not found then raise exception 'matrix_unavailable' using errcode='PT503'; end if;

  perform 1 from atum_private.company_memberships cm
    join atum.principals h on h.id=cm.member
    where cm.company=p_company and cm.state='active'
      and h.kind='human' and h.state='active'
    order by h.id for share of h;
  select count(*) into member_count
    from atum_private.company_memberships cm
    join atum.principals h on h.id=cm.member
    where cm.company=p_company and cm.state='active'
      and h.kind='human' and h.state='active';
  select coalesce(jsonb_agg(
    jsonb_build_object('principal',q.principal,'masUser',q.mas_user,'userId',q.matrix_user)
    order by q.principal
  ),'[]'::jsonb) into members from (
    select cm.member principal,min(i.subject) mas_user,min(hu.matrix_user) matrix_user,
      count(*) identity_count
    from atum_private.company_memberships cm
    join atum.principals h on h.id=cm.member
    join atum.principal_identities i
      on i.principal=h.id and i.issuer=w.issuer
    join atum_private.human_matrix_users hu
      on hu.principal=h.id and hu.issuer=w.issuer and hu.mas_user=i.subject
    where cm.company=p_company and cm.state='active'
      and h.kind='human' and h.state='active'
    group by cm.member
    having count(*)=1
  ) q;
  if member_count>100
    or jsonb_array_length(members)<>member_count then
    raise exception 'matrix_unavailable' using errcode='PT503';
  end if;

  select count(*) into exclusion_count
    from atum_private.company_member_removal_channels r
    join atum_private.company_memberships cm
      on cm.company=r.company and cm.member=r.member
    where r.company=p_company and r.channel=p_channel
      and cm.state in ('revoking','removed');
  select coalesce(jsonb_agg(
    jsonb_build_object('principal',q.principal,'masUser',q.mas_user,'userId',q.matrix_user)
    order by q.principal
  ),'[]'::jsonb) into exclusions from (
    select r.member principal,min(i.subject) mas_user,min(hu.matrix_user) matrix_user,
      count(*) identity_count
    from atum_private.company_member_removal_channels r
    join atum_private.company_memberships cm
      on cm.company=r.company and cm.member=r.member
    join atum.principal_identities i
      on i.principal=r.member and i.issuer=w.issuer
    join atum_private.human_matrix_users hu
      on hu.principal=r.member and hu.issuer=w.issuer and hu.mas_user=i.subject
    where r.company=p_company and r.channel=p_channel
      and cm.state in ('revoking','removed')
    group by r.member
    having count(*)=1
  ) q;
  if exclusion_count>100 or jsonb_array_length(exclusions)<>exclusion_count then
    raise exception 'matrix_unavailable' using errcode='PT503';
  end if;
  return jsonb_build_object(
    'schemaVersion',1,'companyId',p_company,'channelId',p_channel,
    'companyGeneration',w.generation,'channelGeneration',ch.generation,
    'channelState',ch.state,'posting',case when ch.state='archived'
      then 'archived_read_only' else 'open' end,
    'displayName',ch.display_name,'issuer',w.issuer,
    'managerPrincipal',m.principal,'managerMasUser',m.mas_user,
    'managerUserId',m.matrix_user,'assignmentEpoch',m.assignment_epoch,
    'members',members,'exclusions',exclusions
  );
end $$;

create function atum_private.company_channel_room_plan(
  p_context jsonb,p_room atum_private.company_channel_rooms
) returns jsonb
language sql security definer set search_path=pg_catalog,pg_temp as $$
  select p_context || jsonb_build_object(
    'attemptId',p_room.attempt,
    'createState',case when p_room.room is not null then 'bound'
      when p_room.create_attempted then 'unknown' else 'new' end,
    'roomState',case
      when p_room.failure_reason is not null then 'failed'
      when p_room.room is null and not p_room.create_attempted then 'not_provisioned'
      when p_room.room is null then 'provisioning'
      when p_room.reconciled_authority_generation=(p_context->>'companyGeneration')::bigint
        and p_room.reconciled_channel_generation=(p_context->>'channelGeneration')::bigint
        and p_room.reconciled_manager_epoch=(p_context->>'assignmentEpoch')::bigint
        and p_room.reconciled_channel_state=p_context->>'channelState'
        and to_jsonb(p_room.reconciled_members)=coalesce((
          select jsonb_agg(e->'principal' order by e->>'principal')
          from jsonb_array_elements(p_context->'members') e
        ),'[]'::jsonb)
        and to_jsonb(p_room.reconciled_exclusions)=coalesce((
          select jsonb_agg(e->'principal' order by e->>'principal')
          from jsonb_array_elements(p_context->'exclusions') e
        ),'[]'::jsonb)
        then 'ready'
      else 'reconciling' end,
    'roomId',p_room.room,
    'reconciledAuthorityGeneration',p_room.reconciled_authority_generation,
    'reconciledChannelGeneration',p_room.reconciled_channel_generation,
    'reconciledManagerAssignmentEpoch',p_room.reconciled_manager_epoch,
    'reconciledChannelState',p_room.reconciled_channel_state
  )
$$;

create function atum.company_channel_work(
  p_controller uuid,p_credential_digest text,
  p_after_rank bigint default null,p_after_company uuid default null,
  p_after_channel uuid default null
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare m atum_private.company_channel_manager; items jsonb; next_cursor jsonb;
begin
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest)
    or ((p_after_rank is null)!=(p_after_company is null))
    or ((p_after_rank is null)!=(p_after_channel is null))
    or p_after_rank is not null and p_after_rank<1 then
    raise exception 'matrix_denied';
  end if;
  select * into m from atum_private.company_channel_manager
    where singleton and controller=p_controller and assignment_state='active'
    for share;
  if not found then raise exception 'matrix_unavailable' using errcode='PT503'; end if;
  -- Rank every immutable channel row before filtering `due`. Reconciled rows
  -- therefore leave the work set without renumbering the cursor's surviving
  -- tail; a later channel insert is picked up by the next scan from null.
  with candidates as (
    select r.company,r.channel,r.attempt,ch.state channel_state,r.room,
      r.reconciled_authority_generation,r.reconciled_channel_generation,
      r.reconciled_manager_epoch,r.reconciled_channel_state,
      r.reconciled_members,r.reconciled_exclusions,
      row_number() over(partition by r.company order by r.channel) company_rank,
      case when r.room is null and not r.create_attempted then 'create'
        when r.room is null then 'recover' else 'reconcile' end action,
      case when r.failure_reason is not null then 'failed'
        when r.room is null and not r.create_attempted then 'not_provisioned'
        when r.room is null then 'provisioning' else 'reconciling' end room_state,
      w.generation authority_generation,ch.generation channel_generation,
      coalesce((select array_agg(cm.member order by cm.member)
        from atum_private.company_memberships cm
        join atum.principals h on h.id=cm.member
        where cm.company=r.company and cm.state='active'
          and h.kind='human' and h.state='active'),'{}'::uuid[]) members,
      coalesce((select array_agg(x.member order by x.member)
        from atum_private.company_member_removal_channels x
        join atum_private.company_memberships cm
          on cm.company=x.company and cm.member=x.member
        where x.company=r.company and x.channel=r.channel
          and cm.state in ('revoking','removed')),'{}'::uuid[]) exclusions
    from atum_private.company_channel_rooms r
    join atum_private.company_channels ch
      on ch.company=r.company and ch.id=r.channel
    join atum_private.company_workspaces w on w.principal=r.company
    join atum.principals p
      on p.id=r.company and p.kind='organization' and p.state='active'
  ), due as (
    select * from candidates c where
      c.room is null
      or c.reconciled_authority_generation<>c.authority_generation
      or c.reconciled_channel_generation<>c.channel_generation
      or c.reconciled_manager_epoch<>m.assignment_epoch
      or c.reconciled_channel_state is distinct from c.channel_state
      or c.reconciled_members<>c.members
      or c.reconciled_exclusions<>c.exclusions
  ), paged as (
    select * from due
    where p_after_rank is null
      or (company_rank,company,channel)>(p_after_rank,p_after_company,p_after_channel)
    order by company_rank,company,channel limit 101
  ), first_page as (
    select * from paged order by company_rank,company,channel limit 100
  )
  select coalesce(jsonb_agg(jsonb_build_object(
    'companyId',company,'channelId',channel,'attemptId',attempt,
    'managerAssignmentEpoch',m.assignment_epoch,'roomState',room_state,
    'action',action
  ) order by company_rank,company,channel),'[]'::jsonb)
  into items from first_page;

  -- Re-run the bounded key query only to emit a cursor when a 101st row exists.
  -- This is the same stable all-channel rank used by the page above.
  with candidates as (
    select r.company,r.channel,
      row_number() over(partition by r.company order by r.channel) company_rank,
      w.generation authority_generation,ch.generation channel_generation,
      coalesce((select array_agg(cm.member order by cm.member)
        from atum_private.company_memberships cm
        join atum.principals h on h.id=cm.member
        where cm.company=r.company and cm.state='active'
          and h.kind='human' and h.state='active'),'{}'::uuid[]) members,
      coalesce((select array_agg(x.member order by x.member)
        from atum_private.company_member_removal_channels x
        join atum_private.company_memberships cm
          on cm.company=x.company and cm.member=x.member
        where x.company=r.company and x.channel=r.channel
          and cm.state in ('revoking','removed')),'{}'::uuid[]) exclusions,
      r.room,r.reconciled_authority_generation,r.reconciled_channel_generation,
      r.reconciled_manager_epoch,r.reconciled_channel_state,
      r.reconciled_members,r.reconciled_exclusions,ch.state channel_state
    from atum_private.company_channel_rooms r
    join atum_private.company_channels ch
      on ch.company=r.company and ch.id=r.channel
    join atum_private.company_workspaces w on w.principal=r.company
    join atum.principals p
      on p.id=r.company and p.kind='organization' and p.state='active'
  ), due as (
    select * from candidates c where
      c.room is null
      or c.reconciled_authority_generation<>c.authority_generation
      or c.reconciled_channel_generation<>c.channel_generation
      or c.reconciled_manager_epoch<>m.assignment_epoch
      or c.reconciled_channel_state is distinct from c.channel_state
      or c.reconciled_members<>c.members
      or c.reconciled_exclusions<>c.exclusions
  ), paged as (
    select * from due
    where p_after_rank is null
      or (company_rank,company,channel)>(p_after_rank,p_after_company,p_after_channel)
    order by company_rank,company,channel limit 101
  )
  select case when count(*)>100 then (
    select jsonb_build_object('rank',company_rank,'companyId',company,'channelId',channel)
    from paged order by company_rank,company,channel offset 99 limit 1
  ) else null end into next_cursor from paged;
  return jsonb_build_object(
    'schemaVersion',1,'managerAssignmentEpoch',m.assignment_epoch,
    'channels',items,'nextCursor',next_cursor
  );
end $$;

create function atum.company_channel_room_controller(
  p_controller uuid,p_credential_digest text,p_company uuid,p_channel uuid,
  p_input jsonb
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare context jsonb; r atum_private.company_channel_rooms; op text;
  expected_members jsonb; expected_exclusions jsonb; room_id text;
  target_state text; holder uuid; token text; epoch bigint;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or octet_length(p_input::text)>12288
    or jsonb_typeof(p_input->'operation')<>'string' then
    raise exception 'matrix_invalid';
  end if;
  op:=p_input->>'operation';
  perform 1 from atum_private.company_workspaces
    where principal=p_company for update;
  if not found then raise exception 'matrix_denied'; end if;
  context:=atum_private.company_channel_context(
    p_controller,p_credential_digest,p_company,p_channel
  );
  insert into atum_private.company_channel_rooms(company,channel)
    values(p_company,p_channel) on conflict do nothing;
  select * into r from atum_private.company_channel_rooms
    where company=p_company and channel=p_channel for update;
  if op='plan' then
    if (select count(*) from jsonb_object_keys(p_input))<>1 then
      raise exception 'matrix_invalid';
    end if;
    return atum_private.company_channel_room_plan(context,r);
  end if;
  if op='invalidate' then
    if (select count(*) from jsonb_object_keys(p_input))<>1 then
      raise exception 'matrix_invalid';
    end if;
    update atum_private.company_channel_rooms
      set reconciled_authority_generation=0,reconciled_channel_generation=0,
        reconciled_manager_epoch=0,reconciled_channel_state=null,
        reconciled_members='{}',reconciled_exclusions='{}',
        updated_at=clock_timestamp()
      where company=p_company and channel=p_channel returning * into r;
    return atum_private.company_channel_room_plan(context,r);
  end if;

  if jsonb_typeof(p_input->'holderId')<>'string'
    or p_input->>'holderId' !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or jsonb_typeof(p_input->'leaseToken')<>'string'
    or length(p_input->>'leaseToken') not between 32 and 512
    or p_input->>'leaseToken' !~ '^[A-Za-z0-9_-]+$'
    or jsonb_typeof(p_input->'managerAssignmentEpoch')<>'number' then
    raise exception 'matrix_invalid';
  end if;
  holder:=(p_input->>'holderId')::uuid;
  token:=p_input->>'leaseToken';
  epoch:=(p_input->>'managerAssignmentEpoch')::bigint;
  perform atum_private.company_channel_manager_assert_term(
    p_controller,p_credential_digest,
    (select executor from atum_private.company_channel_manager where singleton),
    holder,token,epoch
  );
  perform 1 from atum_private.company_channel_manager
    where singleton and trust='active' and session_state='active'
      and session_expires>clock_timestamp();
  if not found then raise exception 'matrix_denied'; end if;
  if epoch<>(context->>'assignmentEpoch')::bigint then
    raise exception 'matrix_denied';
  end if;
  if jsonb_typeof(p_input->'attemptId')<>'string'
    or p_input->>'attemptId'<>r.attempt::text
    or jsonb_typeof(p_input->'authorityGeneration')<>'number'
    or p_input->'authorityGeneration'<>context->'companyGeneration'
    or jsonb_typeof(p_input->'channelGeneration')<>'number'
    or p_input->'channelGeneration'<>context->'channelGeneration' then
    raise exception 'matrix_denied';
  end if;
  if op='begin-create' then
    if (select count(*) from jsonb_object_keys(p_input))<>7 then
      raise exception 'matrix_invalid';
    end if;
    if not r.create_attempted then
      update atum_private.company_channel_rooms
        set create_attempted=true,failure_reason=null,updated_at=clock_timestamp()
        where company=p_company and channel=p_channel returning * into r;
      update atum_private.company_member_removal_channels
        set effect_state='unknown',room=null,room_generation=null,banned_at=null
        where company=p_company and channel=p_channel;
      return jsonb_build_object(
        'schemaVersion',1,'attemptId',r.attempt,'createAllowed',true
      );
    end if;
    return jsonb_build_object(
      'schemaVersion',1,'attemptId',r.attempt,'createAllowed',false
    );
  end if;

  if op not in ('bind','reconciled')
    or jsonb_typeof(p_input->'roomId')<>'string'
    or p_input->>'roomId' !~ '^![!-9;-~]{1,255}:[!-~]{1,255}$'
    or not r.create_attempted then
    raise exception 'matrix_invalid';
  end if;
  room_id:=p_input->>'roomId';
  if r.room is not null and r.room<>room_id then
    raise exception 'matrix_request_conflict' using errcode='PT409';
  end if;
  if op='bind' then
    if (select count(*) from jsonb_object_keys(p_input))<>9
      or jsonb_typeof(p_input->'roomDigest')<>'string'
      or p_input->>'roomDigest' !~ '^[a-f0-9]{64}$' then
      raise exception 'matrix_invalid';
    end if;
    if r.room_digest is not null and r.room_digest<>p_input->>'roomDigest' then
      raise exception 'matrix_request_conflict' using errcode='PT409';
    end if;
    if r.room is null then
      update atum_private.company_channel_rooms
        set room=room_id,room_digest=p_input->>'roomDigest',
          failure_reason=null,updated_at=clock_timestamp()
        where company=p_company and channel=p_channel returning * into r;
    end if;
    update atum_private.company_member_removal_channels
      set effect_state='bound',room=room_id,
        room_generation=(context->>'channelGeneration')::bigint,banned_at=null
      where company=p_company and channel=p_channel;
    return atum_private.company_channel_room_plan(context,r);
  end if;

  if (select count(*) from jsonb_object_keys(p_input))<>12
    or jsonb_typeof(p_input->'memberPrincipals')<>'array'
    or jsonb_typeof(p_input->'excludedPrincipals')<>'array'
    or jsonb_typeof(p_input->'channelState')<>'string'
    or jsonb_typeof(p_input->'policyWitness')<>'string'
    or p_input->>'policyWitness' !~ '^[a-f0-9]{64}$'
    or p_input->>'channelState'<>context->>'channelState'
    or r.room is distinct from room_id then
    raise exception 'matrix_invalid';
  end if;
  expected_members:=coalesce((
    select jsonb_agg(e->'principal' order by e->>'principal')
    from jsonb_array_elements(context->'members') e
  ),'[]'::jsonb);
  expected_exclusions:=coalesce((
    select jsonb_agg(e->'principal' order by e->>'principal')
    from jsonb_array_elements(context->'exclusions') e
  ),'[]'::jsonb);
  if p_input->'memberPrincipals' is distinct from expected_members
    or p_input->'excludedPrincipals' is distinct from expected_exclusions then
    raise exception 'matrix_denied';
  end if;
  target_state:=case when context->>'channelState'='provisioning'
    then 'active' else context->>'channelState' end;
  if context->>'channelState'='provisioning' then
    update atum_private.company_channels set state='active'
      where company=p_company and id=p_channel and state='provisioning';
    context:=jsonb_set(jsonb_set(context,'{channelState}','"active"'::jsonb),
      '{posting}','"open"'::jsonb);
  end if;
  update atum_private.company_channel_rooms
    set reconciled_authority_generation=(context->>'companyGeneration')::bigint,
      reconciled_channel_generation=(context->>'channelGeneration')::bigint,
      reconciled_manager_epoch=epoch,reconciled_channel_state=target_state,
      reconciled_members=coalesce((select array_agg(value::uuid order by value::uuid)
        from jsonb_array_elements_text(expected_members)),'{}'::uuid[]),
      reconciled_exclusions=coalesce((select array_agg(value::uuid order by value::uuid)
        from jsonb_array_elements_text(expected_exclusions)),'{}'::uuid[]),
      policy_witness=p_input->>'policyWitness',failure_reason=null,
      updated_at=clock_timestamp()
    where company=p_company and channel=p_channel returning * into r;
  update atum_private.company_member_removal_channels x
    set effect_state='bound',room=room_id,
      room_generation=(context->>'channelGeneration')::bigint,
      banned_at=clock_timestamp()
    where x.company=p_company and x.channel=p_channel
      and exists (
        select 1 from jsonb_array_elements_text(expected_exclusions) e
        where e.value=x.member::text
      );
  return atum_private.company_channel_room_plan(context,r);
end $$;

create function atum.company_member_removal_complete(
  p_controller uuid,p_credential_digest text,p_company uuid,p_member uuid
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare generation_value bigint;
begin
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest) then
    raise exception 'matrix_denied';
  end if;
  select generation into generation_value from atum_private.company_workspaces
    where principal=p_company for update;
  if not found then raise exception 'matrix_denied'; end if;
  perform 1 from atum_private.company_memberships
    where company=p_company and member=p_member and state='revoking' for update;
  if not found then raise exception 'matrix_denied'; end if;
  insert into atum_private.company_member_removal_channels(company,member,channel)
    select p_company,p_member,c.id from atum_private.company_channels c
    where c.company=p_company
    on conflict (company,member,channel) do nothing;
  update atum_private.company_member_removal_channels x
    set effect_state=case when r.room is not null then 'bound'
      when r.create_attempted then 'unknown' else 'none' end,
      room=r.room,
      room_generation=case when r.room is null then null else c.generation end,
      banned_at=case
        when r.room is null then null
        when x.room is distinct from r.room or x.room_generation is distinct from c.generation
          then null else x.banned_at end
    from atum_private.company_channel_rooms r
    join atum_private.company_channels c
      on c.company=r.company and c.id=r.channel
    where x.company=p_company and x.member=p_member
      and r.company=x.company and r.channel=x.channel;
  if exists (
      select 1 from atum_private.company_project_members
      where company=p_company and member=p_member
    ) or exists (
      select 1 from atum_private.company_member_removal_channels
      where company=p_company and member=p_member
        and (effect_state='unknown' or effect_state='bound' and banned_at is null)
    ) then
    raise exception 'matrix_denied';
  end if;
  update atum_private.company_memberships
    set state='removed',accepted_at=null
    where company=p_company and member=p_member and state='revoking';
  update atum_private.company_workspaces
    set generation=generation+1 where principal=p_company
    returning generation into generation_value;
  return jsonb_build_object(
    'schemaVersion',1,'companyId',p_company,'memberPrincipal',p_member,
    'state','removed','authorityGeneration',generation_value
  );
end $$;

create or replace function atum_private.company_channel_projection(
  p_actor uuid,p_company uuid,p_channel uuid
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare ch atum_private.company_channels; w atum_private.company_workspaces;
  r atum_private.company_channel_rooms; m atum_private.company_channel_manager;
  member_principals jsonb; exclusion_principals jsonb; ready boolean:=false;
  room_state text:='not_provisioned';
begin
  perform atum_private.company_role(p_actor,p_company);
  select * into ch from atum_private.company_channels
    where company=p_company and id=p_channel;
  if not found then raise exception 'matrix_not_found'; end if;
  select * into w from atum_private.company_workspaces
    where principal=p_company;
  select coalesce(jsonb_agg(cm.member order by cm.member),'[]'::jsonb)
    into member_principals
    from atum_private.company_memberships cm
    join atum.principals h on h.id=cm.member
    where cm.company=p_company and cm.state='active'
      and h.kind='human' and h.state='active';
  select coalesce(jsonb_agg(x.member order by x.member),'[]'::jsonb)
    into exclusion_principals
    from atum_private.company_member_removal_channels x
    join atum_private.company_memberships cm
      on cm.company=x.company and cm.member=x.member
    where x.company=p_company and x.channel=p_channel
      and cm.state in ('revoking','removed');
  select * into r from atum_private.company_channel_rooms
    where company=p_company and channel=p_channel;
  select * into m from atum_private.company_channel_manager
    where singleton and assignment_state='active';
  if r.company is not null then
    ready:=r.room is not null and r.policy_witness is not null and m.singleton
      and ch.state in ('active','archived')
      and r.reconciled_authority_generation=w.generation
      and r.reconciled_channel_generation=ch.generation
      and r.reconciled_manager_epoch=m.assignment_epoch
      and r.reconciled_channel_state=ch.state
      and to_jsonb(r.reconciled_members)=member_principals
      and to_jsonb(r.reconciled_exclusions)=exclusion_principals;
    room_state:=case when ready then 'ready'
      when r.failure_reason is not null then 'failed'
      when r.room is not null then 'reconciling'
      when r.create_attempted then 'provisioning'
      else 'not_provisioned' end;
  end if;
  return jsonb_build_object(
    'schemaVersion',1,
    'channel',jsonb_build_object(
      'id',ch.id,'companyId',ch.company,'displayName',ch.display_name,
      'visibility',ch.visibility,'state',ch.state,'projectId',ch.project,
      'authorityGeneration',w.generation,'channelGeneration',ch.generation
    ),
    'memberPrincipals',member_principals,
    'room',jsonb_build_object(
      'state',room_state,'roomId',case when ready then r.room else null end
    )
  );
end $$;

revoke all on function atum.company_channel_manager_assign(uuid,text,text,text,text),
  atum.company_channel_manager_assignment(uuid,text),
  atum.company_channel_manager_controller(uuid,text,uuid,jsonb),
  atum.company_channel_work(uuid,text,bigint,uuid,uuid),
  atum.company_channel_room_controller(uuid,text,uuid,uuid,jsonb),
  atum.company_member_removal_complete(uuid,text,uuid,uuid),
  atum_private.company_channel_room_enqueue(),
  atum_private.company_channel_manager_human_guard(),
  atum_private.company_channel_manager_agent_guard(),
  atum_private.company_channel_manager_projection(atum_private.company_channel_manager),
  atum_private.company_channel_manager_assert_term(uuid,text,uuid,uuid,text,bigint),
  atum_private.company_channel_context(uuid,text,uuid,uuid),
  atum_private.company_channel_room_plan(jsonb,atum_private.company_channel_rooms),
  atum_private.company_channel_projection(uuid,uuid,uuid)
  from public,anon,authenticated,service_role;
grant execute on function atum.company_channel_manager_assign(uuid,text,text,text,text),
  atum.company_channel_manager_assignment(uuid,text),
  atum.company_channel_manager_controller(uuid,text,uuid,jsonb),
  atum.company_channel_work(uuid,text,bigint,uuid,uuid),
  atum.company_channel_room_controller(uuid,text,uuid,uuid,jsonb),
  atum.company_member_removal_complete(uuid,text,uuid,uuid)
  to service_role;

commit;



