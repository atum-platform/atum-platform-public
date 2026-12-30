-- P6 agent-session foundations. The owner opens a session in 0040; a paired
-- device attaches a lease in 0041. This migration establishes only the
-- server-owned state, liveness predicates, audit evidence, and device scope
-- that those later authority functions require.

alter table atum.device_credentials
  alter column scopes set default array['heartbeat','claim','renew','progress','settle','agent']::text[];

update atum.device_credentials
set scopes = array_append(scopes, 'agent')
where state in ('active','rotated') and not ('agent' = any(scopes));

create table atum.agent_sessions (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  device_installation_id uuid not null references atum.device_installations(id) on delete restrict,
  conversation_id uuid not null references atum.conversations(id) on delete cascade,
  origin_message_id uuid not null references atum.messages(id) on delete restrict,
  current_request_id uuid,
  authority_kind text not null default 'owner' check (authority_kind = 'owner'),
  locale text not null default 'vi-VN' check (char_length(locale) between 2 and 35),
  state text not null default 'running' check (state in (
    'running','waiting_approval','completed','interrupted','expired','revoked','failed'
  )),
  terminal_reason text constraint agent_sessions_terminal_reason_value_check check (terminal_reason in (
    'agent_reported_complete','agent_reported_failure','agent_reported_interrupt',
    'host_gone','boot_changed','lease_expired','hard_expiry','claim_window_expired',
    'receipt_budget_exhausted','owner_stopped','device_revoked','credential_revoked','superseded'
  )),
  lease_fence bigint not null default 1 check (lease_fence > 0),
  hard_expires_at timestamptz not null,
  opened_at timestamptz not null default now(),
  last_seen_at timestamptz not null default now(),
  terminated_at timestamptz,
  updated_at timestamptz not null default now(),
  unique (id,user_id),
  unique (id,device_installation_id),
  constraint agent_sessions_device_owner_fk foreign key (device_installation_id,user_id)
    references atum.device_installations(id,user_id) on delete restrict,
  constraint agent_sessions_terminal_state_check check (
    (state in ('completed','interrupted','expired','revoked','failed')) = (terminated_at is not null)
  ),
  constraint agent_sessions_terminal_reason_check check (
    (terminated_at is not null) = (terminal_reason is not null)
  ),
  constraint agent_sessions_hard_expiry_check check (hard_expires_at>opened_at)
);

create unique index agent_sessions_one_live_per_installation_idx
  on atum.agent_sessions(device_installation_id)
  where state in ('running','waiting_approval');
create index agent_sessions_owner_time_idx
  on atum.agent_sessions(user_id,updated_at desc,id desc);
create index agent_sessions_live_expiry_idx
  on atum.agent_sessions(hard_expires_at,id)
  where state in ('running','waiting_approval');

create table atum.agent_session_leases (
  id uuid primary key default gen_random_uuid(),
  session_id uuid not null references atum.agent_sessions(id) on delete restrict,
  device_installation_id uuid not null,
  lease_fence bigint not null check (lease_fence > 0),
  boot_id text not null check (char_length(boot_id) between 1 and 200),
  client_version text not null check (
    char_length(client_version) between 1 and 100 and client_version !~ '[[:space:]]'
  ),
  lease_token uuid not null unique default gen_random_uuid(),
  claim_key_digest bytea not null check (octet_length(claim_key_digest)=32),
  lease_expires_at timestamptz not null,
  state text not null default 'active'
    constraint agent_session_leases_state_value_check
    check (state in ('active','superseded','closed')),
  claimed_at timestamptz not null default now(),
  closed_at timestamptz,
  unique (session_id,lease_fence),
  unique (session_id,boot_id,claim_key_digest),
  constraint agent_session_leases_session_device_fk
    foreign key (session_id,device_installation_id)
    references atum.agent_sessions(id,device_installation_id) on delete restrict,
  constraint agent_session_leases_expiry_check check (lease_expires_at > claimed_at),
  constraint agent_session_leases_state_check check ((state='active')=(closed_at is null))
);

create unique index agent_session_leases_one_active_idx
  on atum.agent_session_leases(session_id) where state='active';
create index agent_session_leases_expiry_idx
  on atum.agent_session_leases(lease_expires_at,session_id) where state='active';

create table atum.agent_session_events (
  id uuid primary key default gen_random_uuid(),
  session_id uuid not null references atum.agent_sessions(id) on delete restrict,
  user_id uuid not null references auth.users(id) on delete cascade,
  device_installation_id uuid references atum.device_installations(id) on delete restrict,
  event_type text not null check (event_type in (
    'opened','joined','claimed','claim_none','heartbeat','fenced',
    'request_delivered','request_redelivered','request_acknowledged','request_closed',
    'request_recalled','request_ack_ignored','proposed','approved','signed','declined',
    'grant_expired','grant_revoked','consumed','reported','stopped','expired',
    'interrupted','failed','completed','child_bound','child_revoked',
    'post_termination_report','budget_exhausted','observed'
  )),
  details jsonb not null default '{}'::jsonb
    check (jsonb_typeof(details)='object' and pg_column_size(details)<=4096),
  occurred_at timestamptz not null default now(),
  constraint agent_session_events_session_owner_fk foreign key (session_id,user_id)
    references atum.agent_sessions(id,user_id) on delete restrict
);

create index agent_session_events_session_time_idx
  on atum.agent_session_events(session_id,occurred_at,id);

alter table atum.agent_sessions enable row level security;
alter table atum.agent_session_leases enable row level security;
alter table atum.agent_session_events enable row level security;
revoke all on atum.agent_sessions,atum.agent_session_leases,atum.agent_session_events
  from public,anon,authenticated,service_role;

create trigger agent_session_events_append_only
  before update or delete on atum.agent_session_events
  for each row execute function atum.guard_action_append_only();

create function atum.guard_agent_session_authority()
returns trigger language plpgsql set search_path='' as $$
begin
  if row(new.user_id,new.device_installation_id,new.conversation_id,new.origin_message_id,
         new.authority_kind,new.opened_at,new.hard_expires_at)
     is distinct from
     row(old.user_id,old.device_installation_id,old.conversation_id,old.origin_message_id,
         old.authority_kind,old.opened_at,old.hard_expires_at) then
    raise exception 'agent_session_authority_is_immutable' using errcode='22023';
  end if;
  if new.lease_fence < old.lease_fence then
    raise exception 'agent_session_fence_cannot_move_backward' using errcode='22023';
  end if;
  if old.state in ('completed','interrupted','expired','revoked','failed')
     and row(new.state,new.terminal_reason,new.terminated_at)
         is distinct from row(old.state,old.terminal_reason,old.terminated_at) then
    raise exception 'agent_session_terminal_state_is_immutable' using errcode='22023';
  end if;
  return new;
end;
$$;

create trigger agent_sessions_authority_guard
  before update on atum.agent_sessions
  for each row execute function atum.guard_agent_session_authority();

create function atum.agent_session_is_live(target_session_id uuid)
returns boolean language sql stable security definer set search_path='' as $$
  select coalesce((
    select session_entry.state in ('running','waiting_approval')
      and session_entry.hard_expires_at > now()
      and (
        exists (
          select 1 from atum.agent_session_leases lease_entry
          where lease_entry.session_id=session_entry.id
            and lease_entry.state='active' and lease_entry.lease_expires_at>now()
        )
        or (
          not exists (
            select 1 from atum.agent_session_leases any_lease
            where any_lease.session_id=session_entry.id
          )
          and session_entry.opened_at>now()-interval '90 seconds'
        )
      )
    from atum.agent_sessions session_entry where session_entry.id=target_session_id
  ),false);
$$;

create function atum.agent_session_accepts_reconciliation(target_session_id uuid)
returns boolean language sql stable security definer set search_path='' as $$
  select coalesce((
    select session_entry.state in ('completed','interrupted','expired','revoked','failed')
      and session_entry.terminated_at is not null
      and session_entry.terminated_at>now()-interval '5 minutes'
    from atum.agent_sessions session_entry where session_entry.id=target_session_id
  ),false);
$$;

create function atum.observe_agent_session(target_session_id uuid)
returns atum.agent_sessions language plpgsql security definer set search_path='' as $$
declare
  session_entry atum.agent_sessions%rowtype;
  reason text;
begin
  select * into session_entry from atum.agent_sessions
  where id=target_session_id for update;
  if session_entry.id is null
     or session_entry.state in ('completed','interrupted','expired','revoked','failed') then
    return session_entry;
  end if;

  if session_entry.hard_expires_at<=now() then
    reason:='hard_expiry';
  elsif not exists (
    select 1 from atum.agent_session_leases any_lease
    where any_lease.session_id=session_entry.id
  ) then
    if session_entry.opened_at<=now()-interval '90 seconds' then
      reason:='claim_window_expired';
    else
      return session_entry;
    end if;
  elsif not exists (
    select 1 from atum.agent_session_leases live_lease
    where live_lease.session_id=session_entry.id
      and live_lease.state='active' and live_lease.lease_expires_at>now()
  ) then
    reason:='lease_expired';
  else
    return session_entry;
  end if;

  update atum.agent_sessions set
    state='expired',terminal_reason=reason,terminated_at=now(),updated_at=now()
  where id=session_entry.id returning * into session_entry;
  update atum.agent_session_leases set state='closed',closed_at=now()
  where session_id=session_entry.id and state='active';
  insert into atum.agent_session_events(
    session_id,user_id,device_installation_id,event_type,details
  ) values(
    session_entry.id,session_entry.user_id,session_entry.device_installation_id,
    'expired',jsonb_build_object('reason',reason,'observed',true)
  );
  return session_entry;
end;
$$;

revoke all on function atum.guard_agent_session_authority() from public,anon,authenticated,service_role;
revoke all on function atum.agent_session_is_live(uuid) from public,anon,authenticated,service_role;
revoke all on function atum.agent_session_accepts_reconciliation(uuid) from public,anon,authenticated,service_role;
revoke all on function atum.observe_agent_session(uuid) from public,anon,authenticated,service_role;
