-- Account deletion D2. Forward-port 0489 onto the 0561 request and fence.
-- Operator only. No SQL statement attests an upstream key disable or physical stop.
begin;
set local lock_timeout='10s';

do $$
declare role_name name;
begin
 foreach role_name in array array['account_deletion_operator','account_deletion_verifier','account_deletion_runner'] loop
   if not exists(select 1 from pg_roles where rolname=role_name) then
     execute format('create role %I nologin',role_name);
   elsif exists(select 1 from pg_roles where rolname=role_name
       and (rolcanlogin or rolsuper or rolbypassrls or rolcreaterole or rolcreatedb or rolreplication)) then
     raise exception 'account deletion requires an unprivileged NOLOGIN role: %',role_name;
   end if;
 end loop;
end $$;
grant usage on schema atum_private to account_deletion_operator,account_deletion_verifier,account_deletion_runner;

create table atum_private.account_deletion_handle_holds (
  handle text primary key references atum_private.aliases(handle),
  request uuid not null references atum_private.account_deletion_requests(id),
  release_after timestamptz not null
);

alter table atum_private.account_deletion_handle_holds enable row level security;
revoke all on atum_private.account_deletion_handle_holds
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

create function atum_private.account_deletion_hold_guard() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if old.state='quarantined' and new.state<>'quarantined' and exists(
      select 1 from atum_private.account_deletion_handle_holds h
      where h.handle=old.handle and h.release_after>clock_timestamp()) then
    raise exception 'alias_held_after_account_deletion' using errcode='PT409';
  end if;
  -- An expired hold is spent once the handle leaves quarantine: the handle-to-request link goes too.
  if old.state='quarantined' and new.state<>'quarantined' then
    delete from atum_private.account_deletion_handle_holds where handle=old.handle;
  end if;
  return new;
end $$;
create trigger aliases_account_deletion_hold before update of state on atum_private.aliases
  for each row execute function atum_private.account_deletion_hold_guard();

create function atum_private.account_deletion_valid_operator(p_operator text) returns void
language plpgsql immutable set search_path=pg_catalog,pg_temp as $$
begin
  if p_operator is null or p_operator !~ '^[A-Za-z0-9._@:+-]{1,128}$' or p_operator like 'migration:%' then
    raise exception 'account_deletion_invalid_operator' using errcode='22023';
  end if;
end $$;

create function atum_private.account_deletion_identity_digest(p_issuer text,p_subject text) returns bytea
language sql immutable strict set search_path=pg_catalog,pg_temp as $$
 select sha256(convert_to(jsonb_build_array(p_issuer,p_subject)::text,'UTF8'))
$$;

-- Capture at acceptance, before S1/S2 can destroy mappings. Private company pairs
-- are intentionally separate from personal ownership (never select created_by).
create table atum_private.account_deletion_scopes (
 request uuid primary key references atum_private.account_deletion_requests(id),
 mas_identity_digest bytea,
 agents uuid[] not null, assistants uuid[] not null, jobs text[] not null,
 private_pairs uuid[] not null,
 prepared_at timestamptz, shutdown_verified_at timestamptz, retired_at timestamptz,
 prepared_bindings jsonb, shutdown_bindings jsonb, shutdown_operator text,
 management_counts jsonb, private_erasure_proof jsonb,
 legacy_checked boolean not null default false, legacy_user uuid unique, legacy_membership uuid,
 legacy_approved_by name
);
-- Unforgeable by application roles, unlike a custom GUC. Exists only during an
-- operator call and is removed before return; transaction ID prevents reuse.
create table atum_private.account_deletion_erasure_context (
 request uuid primary key references atum_private.account_deletion_requests(id),
 principal uuid not null, transaction_id bigint not null
);
-- 0132 separates MAS from Supabase Auth. Only the identity custodian imports
-- confirmed cross-system links from migration evidence or dual fresh sign-in.
create table atum_private.account_deletion_legacy_identity_links (
 issuer text not null, subject text not null,
 auth_user uuid not null unique references auth.users(id) on delete cascade,
 primary key(issuer,subject),
 foreign key(issuer,subject) references atum.principal_identities(issuer,subject) on delete cascade
);
-- Exactly one request-bound finding: a verified pair, or explicit absence.
create table atum_private.account_deletion_legacy_bindings (
 request uuid primary key references atum_private.account_deletion_requests(id),
 principal uuid not null references atum.principals(id),
 auth_user uuid unique, membership uuid unique,
 verified_by name not null, verified_at timestamptz not null default clock_timestamp(),
 evidence_digest text not null check(evidence_digest ~ '^[0-9a-f]{64}$'),
 check ((auth_user is null) = (membership is null))
);
comment on column atum_private.account_deletion_legacy_bindings.evidence_digest is
 'SHA-256 of the restricted verification record identifying the request, principal, MAS issuer and subject, sources checked, and the exact Auth user and membership or explicit absence.';
-- Independently inventoried scopes for services whose account registry lives
-- outside this database. Scope is bound to the durable request.
create table atum_private.account_deletion_external_inventory (
 request uuid not null references atum_private.account_deletion_requests(id),
 system text not null check(system in ('knowledge','matrix','telemetry')),
 inventory jsonb not null check(jsonb_typeof(inventory)='object'),
 primary key(request,system)
);
create table atum_private.account_deletion_external_readback_scope (
 request uuid not null references atum_private.account_deletion_requests(id),
 system text not null check(system in ('drive','knowledge','storage','matrix','telemetry')),
 scope jsonb not null,
 primary key(request,system)
);
create table atum_private.account_deletion_group_dispositions (
 request uuid not null references atum_private.account_deletion_requests(id),
 room text not null, shared_state text not null check(shared_state in ('preserve','redact')),
 primary key(request,room)
);
create table atum_private.account_deletion_apple_revocation (
 request uuid primary key references atum_private.account_deletion_requests(id),
 encrypted_token text, outcome text check(outcome in
   ('apple_revoked','apple_not_linked','apple_no_code','apple_code_expired_or_refused')),
 check(outcome is null or encrypted_token is null)
);
alter table atum_private.account_deletion_requests
 add column external_replay_pending boolean not null default false,
 add column external_replay_generation uuid;
alter table atum_private.account_deletion_legacy_bindings enable row level security;
alter table atum_private.account_deletion_legacy_identity_links enable row level security;
alter table atum_private.account_deletion_external_inventory enable row level security;
alter table atum_private.account_deletion_external_readback_scope enable row level security;
alter table atum_private.account_deletion_group_dispositions enable row level security;
alter table atum_private.account_deletion_apple_revocation enable row level security;
revoke all on atum_private.account_deletion_legacy_bindings,atum_private.account_deletion_legacy_identity_links
 from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress,
 account_deletion_operator,account_deletion_verifier,account_deletion_runner;
revoke all on atum_private.account_deletion_external_inventory,
 atum_private.account_deletion_external_readback_scope,atum_private.account_deletion_group_dispositions,
 atum_private.account_deletion_apple_revocation
 from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
alter table atum_private.account_deletion_scopes enable row level security;
alter table atum_private.account_deletion_erasure_context enable row level security;
revoke all on atum_private.account_deletion_scopes,atum_private.account_deletion_erasure_context
 from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

create function atum_private.account_deletion_capture() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 insert into atum_private.account_deletion_scopes(request,mas_identity_digest,agents,assistants,jobs,private_pairs)
 values(new.id,
  (select atum_private.account_deletion_identity_digest(issuer,subject)
   from atum.principal_identities where principal=new.principal and subject=new.mas_subject),
  array(select principal from atum.matrix_agents where owner=new.principal and app_id is null
   union select principal from atum.assistants where owner_principal=new.principal and principal is not null
   union select agent from atum_private.agent_runtime where owner=new.principal),
  array(select id from atum.assistants where owner_principal=new.principal),
  array(select job_id from atum_private.agent_jobs where owner=new.principal),
  array(select membership_incarnation from atum_private.company_private_cos_pairs where member=new.principal));
 return new;
end $$;
create trigger account_deletion_capture after insert on atum_private.account_deletion_requests
 for each row execute function atum_private.account_deletion_capture();
-- Requests already accepted under 0561: capture all surviving mappings before
-- permitting cleanup. Operator must reconcile any earlier external cleanup.
insert into atum_private.account_deletion_scopes(request,mas_identity_digest,agents,assistants,jobs,private_pairs)
select r.id,
 (select atum_private.account_deletion_identity_digest(issuer,subject)
  from atum.principal_identities where principal=r.principal and (r.mas_subject is null or subject=r.mas_subject)),
 array(select principal from atum.matrix_agents where owner=r.principal and app_id is null
  union select principal from atum.assistants where owner_principal=r.principal and principal is not null
  union select agent from atum_private.agent_runtime where owner=r.principal),
 array(select id from atum.assistants where owner_principal=r.principal),
 array(select job_id from atum_private.agent_jobs where owner=r.principal),
 array(select membership_incarnation from atum_private.company_private_cos_pairs where member=r.principal)
from atum_private.account_deletion_requests r where r.state<>'completed';

create function atum_private.account_deletion_validate(p_request uuid,p_operator text) returns uuid
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.account_deletion_requests;
begin
 perform atum_private.account_deletion_valid_operator(p_operator);
 select * into r from atum_private.account_deletion_requests where id=p_request for update;
 if not found or r.state<>'in_progress' or r.mas_lock_confirmed_at is null
  or not exists(select 1 from atum.principals where id=r.principal and kind='human' and state='deleting') then
  raise exception 'account_deletion_operator_denied' using errcode='PT409';
 end if;
 -- Gateway provision can take the principal row lock while holding its owner lock.
 perform pg_advisory_xact_lock(hashtextextended('hermes.key:owner:'||r.principal::text,0));
 perform pg_advisory_xact_lock(hashtextextended('cloud-authority-owner:'||r.principal::text,159));
 return r.principal;
end $$;

create function atum_private.account_deletion_erasing(p_owner uuid) returns boolean
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
 select exists(select 1 from atum_private.account_deletion_erasure_context c
 join atum_private.account_deletion_requests r on r.id=c.request and r.principal=c.principal
 join atum.principals p on p.id=c.principal
 where c.principal=p_owner and c.transaction_id=txid_current()
 and p.state='deleting' and p.kind='human' and r.state='in_progress' and r.mas_lock_confirmed_at is not null)
$$;

-- The audit stays append-only except for de-identification inside S10.
-- Preserve the event ID, handle generation and state transition.
create or replace function atum_private.alias_guard() returns trigger
language plpgsql set search_path=pg_catalog,pg_temp as $$
begin
 if tg_table_name='alias_events' and tg_op='UPDATE' then
   if (to_jsonb(new)-array['principal','previous_principal','holder','actor_principal','actor_operator','request'])
       = (to_jsonb(old)-array['principal','previous_principal','holder','actor_principal','actor_operator','request'])
    and (new.principal is not distinct from old.principal or
         (new.principal is null and atum_private.account_deletion_erasing(old.principal)))
    and (new.previous_principal is not distinct from old.previous_principal or
         (new.previous_principal is null and atum_private.account_deletion_erasing(old.previous_principal)))
    and (new.holder is not distinct from old.holder or
         (new.holder is null and atum_private.account_deletion_erasing(old.holder)))
    and ((new.actor_principal is not distinct from old.actor_principal and
          new.actor_operator is not distinct from old.actor_operator and new.request=old.request)
         or (new.actor_principal is null and new.actor_operator='account-erasure'
             and atum_private.account_deletion_erasing(old.actor_principal)))
    and exists(select 1 from atum_private.account_deletion_erasure_context)
   then return new; end if;
 elsif tg_table_name='alias_policy_exceptions' and tg_op='DELETE' then
   if atum_private.account_deletion_erasing(old.principal) then return old;end if;
 elsif tg_table_name='aliases' and tg_op='UPDATE' then
   if new.handle=old.handle and new.generation>=old.generation then return new;end if;
 end if;
 raise exception 'alias_history_is_permanent' using errcode='42501';
end $$;

-- Preserve every ordinary 0446 write restriction. DELETE is the sole exception,
-- for personal records owned by the matching accepted/deleting human, plus
-- requester-private proposals (never shared company history).
create or replace function atum_private.agent_management_immutable() returns trigger
language plpgsql set search_path=pg_catalog,pg_temp as $$ begin
 -- This invoker trigger runs inside the database-owner SECURITY DEFINER eraser,
 -- whose effective role can execute the revoked helper. Ordinary DML callers
 -- cannot invoke it or forge its private transaction context. Changing the eraser
 -- to SECURITY INVOKER or moving helper ownership/revoking owner access breaks
 -- this path; granting helper/context access to application roles breaks the fence.
 if tg_op='DELETE' and (atum_private.account_deletion_erasing(old.owner)
  or (tg_table_name='agent_management_proposals' and to_jsonb(old)->>'visibility'='requester'
   and atum_private.account_deletion_erasing((to_jsonb(old)->>'requester')::uuid))) then return old; end if;
 if tg_op='DELETE' or tg_table_name in ('agent_management_log','agent_management_origins') then
  raise exception 'management_immutable';end if;
 if (to_jsonb(new)-array['state','agent_principal','charged_micro_protons']) is distinct from
    (to_jsonb(old)-array['state','agent_principal','charged_micro_protons']) then
  raise exception 'management_immutable';end if;
 if old.state in ('consumed','void','expired','finished','terms_changed') and new.state<>old.state then
  raise exception 'management_terminal';end if;
 return new;
end $$;

-- Keep the ordinary guard byte-for-byte; inject only a closed, non-admitting
-- UPDATE path for cleanup triggers (home publication and assistant retirement).
-- Replacing the existing function preserves the four triggers' function OID.
do $$ declare body text; marker text:=' perform atum_private.cloud_owner_serial(v_owner);'; begin
 body:=pg_get_functiondef('atum_private.mac_jobs_write_guard()'::regprocedure);
 if position(marker in body)=0 then raise exception '0489 mac jobs predecessor drift';end if;
 body:=replace(body,marker,$guard$
 if atum_private.account_deletion_erasing(v_owner) then
  if tg_op<>'UPDATE' or not exists(select 1 from atum_private.account_deletion_scopes s
    join atum_private.account_deletion_erasure_context c on c.request=s.request
    where v_agent=any(s.agents) and c.principal=v_owner)
    or exists(select 1 from atum_private.agent_runtime rt where rt.agent=v_agent
      and (rt.owner<>v_owner or rt.desired<>'stopped' or not rt.mac_jobs_closed or rt.mac_jobs_export is not null))
    or (tg_table_name='agent_job_arms' and to_jsonb(new)->>'state' in ('armed','claimed'))
    or (tg_table_name='cloud_occurrences' and
      (to_jsonb(new)->>'state' in ('claimed','dispatched') and to_jsonb(new)->>'state' is distinct from to_jsonb(old)->>'state'))
    or (tg_table_name='agent_home_publication_outbox' and to_jsonb(new)->>'state'<>'refused') then
   raise exception 'account_deletion_work_denied' using errcode='55000';
  end if;
  return new;
 end if;
 if not atum_private.cloud_owner_serial(v_owner) and exists(
  select 1 from atum.principals where id=v_owner and state in ('deleting','deleted')
 ) then
  raise exception 'account_deletion_work_denied' using errcode='55000';
 end if;$guard$);
 execute body;
end $$;

-- Reuse the existing local unlink and durable partner withdrawal path.
create trigger principals_deleting_app_connections after update of state on atum.principals
for each row when (new.kind='human' and new.state='deleting' and old.state is distinct from new.state)
execute function atum_private.suspend_principal_app_connections();

-- Only the database owner can open this gate for one request and pair.
-- The normal 30-day deadline stays on the membership row.
create table atum_private.account_deletion_cos_approvals (
  request uuid not null references atum_private.account_deletion_requests(id),
  pair uuid primary key references atum_private.company_private_cos_pairs(membership_incarnation),
  approval text not null check (approval ~ '^[A-Za-z0-9_.-]{1,100}$'),
  operator text not null,
  approved_at timestamptz not null default clock_timestamp()
);
alter table atum_private.account_deletion_cos_approvals enable row level security;
revoke all on atum_private.account_deletion_cos_approvals
 from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

create function atum_private.account_deletion_cos_request(p_pair uuid,p_member uuid) returns uuid
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
 select a.request from atum_private.account_deletion_cos_approvals a
 join atum_private.account_deletion_requests r on r.id=a.request and r.principal=p_member
 join atum.principals p on p.id=r.principal and p.state='deleting'
 where a.pair=p_pair and r.state='in_progress' and r.mas_lock_confirmed_at is not null
$$;
revoke all on function atum_private.account_deletion_cos_request(uuid,uuid)
 from public,anon,authenticated,ledger_service,service_role,atum_drive_ingress;

-- Keep all original binding/isolation checks. On the held history, only
-- explicitly approved intents can start. The fresh history also admits
-- ordinary due retirements as it did before D2.
do $gate$
declare body text; marker text; predicate text;
begin
 body:=pg_get_functiondef('atum_private.company_private_cos_erasure_authorize_one(uuid)'::regprocedure);
 marker:='or true /* 0566 held: approval required */';
 if position(marker in body)>0 then
   predicate:='or atum_private.account_deletion_cos_request(p.membership_incarnation,p.member) is null';
 else
   marker:='or p.purge_at>clock_timestamp()';
   predicate:='or (p.purge_at>clock_timestamp() and atum_private.account_deletion_cos_request(p.membership_incarnation,p.member) is null)';
 end if;
 if length(body)-length(replace(body,marker,''))<>length(marker) then
   raise exception '0567 private CoS authorizer predecessor drift';
 end if;
 execute replace(body,marker,predicate);
end $gate$;

create function atum_private.account_deletion_operator_company(p_request uuid,p_operator text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare p uuid;
begin
 p:=atum_private.account_deletion_validate(p_request,p_operator);
 return atum.company_account_deletion(p,p_request);
end $$;

create function atum_private.account_deletion_operator_authorize_cos(
 p_request uuid,p_operator text,p_pair uuid,p_approval text
) returns uuid
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare p uuid; i atum_private.company_private_cos_erasure_intents;
begin
 p:=atum_private.account_deletion_validate(p_request,p_operator);
 if not exists(select 1 from atum_private.account_deletion_scopes s
   join atum_private.company_private_cos_pairs cp on cp.membership_incarnation=p_pair
   where s.request=p_request and p_pair=any(s.private_pairs) and cp.member=p and cp.state='retired') then
   raise exception 'account_deletion_private_cos_scope_denied' using errcode='PT409';
 end if;
 insert into atum_private.account_deletion_cos_approvals(request,pair,approval,operator)
 values(p_request,p_pair,p_approval,p_operator) on conflict(pair) do nothing;
 i:=atum_private.company_private_cos_erasure_authorize_one(p_pair);
 return i.erasure_id;
end $$;

create function atum_private.account_deletion_contact_guard() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 if tg_op='INSERT' or (new.claimed_by is not null and new.claimed_by is distinct from old.claimed_by) then
   -- The accept RPC already locks an invitation; NOWAIT avoids inverting the
   -- principal then invitation order used to fence and cancel on deletion.
   perform 1 from atum.principals where id=new.inviter and kind='human' and state='active' for share nowait;
   if not found then raise exception 'matrix_denied' using errcode='42501';end if;
   if new.claimed_by is not null then
     perform 1 from atum.principals where id=new.claimed_by and kind='human' and state='active' for share nowait;
     if not found then raise exception 'matrix_denied' using errcode='42501';end if;
   end if;
 end if;
 return new;
end $$;
create trigger account_deletion_contact_guard before insert or update of claimed_by on atum_private.contact_invitations
 for each row execute function atum_private.account_deletion_contact_guard();

create function atum_private.account_deletion_fence_contact_invitations() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 update atum_private.contact_invitations set terminal_at=clock_timestamp()
   where inviter=new.id and terminal_at is null;
 update atum_private.contact_invitation_outbox o set state='cancelled',recipient_ciphertext=null,
   token_ciphertext=null,lease_owner=null,lease_until=null,updated_at=clock_timestamp()
   from atum_private.contact_invitations i where i.id=o.invitation and i.inviter=new.id and o.state='queued';
 return new;
end $$;
create trigger principals_deleting_contact_invitations after update of state on atum.principals
 for each row when (new.state='deleting' and old.state is distinct from new.state)
 execute function atum_private.account_deletion_fence_contact_invitations();

-- RPC replays return without a row write, so the trigger above alone cannot
-- guard a previously-issued invitation. Keep the existing 0558 lifecycle.
do $active_owner$
declare body text; marker text;
begin
 body:=pg_get_functiondef('atum.contact_invitation_create(uuid,uuid,bytea,integer,text,bytea,bytea,text)'::regprocedure);
 marker:='perform 1 from atum.principals where id=p_actor for update;';
 if position(marker in body)=0 then raise exception '0567 contact create predecessor drift';end if;
 execute replace(body,marker,$check$
 perform 1 from atum.principals where id=p_actor and kind='human' and state='active' for update;
 $check$);
 body:=pg_get_functiondef('atum.contact_invitation_accept(uuid,text)'::regprocedure);
 marker:= 'if not found or (v_row.claimed_by is not null and v_row.claimed_by<>p_actor) then';
 if position(marker in body)=0 then raise exception '0567 contact accept predecessor drift';end if;
 execute replace(body,marker,$check$
 if not found or (v_row.claimed_by is not null and v_row.claimed_by<>p_actor)
   or not exists(select 1 from atum.principals where id=p_actor and kind='human' and state='active')
   or not exists(select 1 from atum.principals where id=v_row.inviter and kind='human' and state='active') then
 $check$);
end $active_owner$;

create function atum_private.account_deletion_runtime_write_guard() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_owner uuid;
begin
 if tg_table_name='agent_runtime' then
   if tg_op='UPDATE' and new.owner=old.owner and new.desired<>'running' then return new;end if;
   v_owner:=new.owner;
 else
   select owner into v_owner from atum_private.agent_runtime where agent=new.agent;
 end if;
 -- Avoid reversing existing runtime-first callbacks and the principal fence.
 perform 1 from atum.principals where id=v_owner and kind='human' for share nowait;
 if exists(select 1 from atum.principals where id=v_owner and state in ('deleting','deleted')) then
   raise exception 'account_deletion_runtime_denied' using errcode='42501';
 end if;
 return new;
end $$;
create trigger account_deletion_agent_runtime_write_guard before insert or update on atum_private.agent_runtime
 for each row execute function atum_private.account_deletion_runtime_write_guard();
create trigger account_deletion_runtime_credentials_write_guard before insert or update on atum_private.agent_runtime_credentials
 for each row execute function atum_private.account_deletion_runtime_write_guard();

-- Native Matrix groups live on Synapse. Apply the already-verified disposition
-- only to the departing person's budget policy; another owner's policy wins.
create function atum_private.account_deletion_operator_group(
 p_request uuid,p_operator text,p_room text,p_successor uuid,p_verified boolean
) returns void
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare p uuid; policy atum_private.matrix_group_room_policies;
begin
 p:=atum_private.account_deletion_validate(p_request,p_operator);
 if p_verified is not true or p_room is null or p_room !~ '^!.+' or p_successor=p then
   raise exception 'account_deletion_group_unverified' using errcode='PT409';
 end if;
 if p_successor is not null then
   insert into atum_private.account_deletion_group_dispositions values(p_request,p_room,'preserve')
     on conflict(request,room) do update set shared_state='preserve';
 end if;
 select * into policy from atum_private.matrix_group_room_policies where owner=p and room=p_room for update;
 if not found then return;end if;
 if p_successor is not null then
   perform 1 from atum.principals where id=p_successor and kind='human' and state='active' for share nowait;
   if not found then raise exception 'account_deletion_group_successor_inactive' using errcode='PT409';end if;
   insert into atum_private.matrix_group_room_policies(owner,room,daily_turns)
      values(p_successor,p_room,policy.daily_turns) on conflict(owner,room) do nothing;
 end if;
 delete from atum_private.matrix_group_room_policies where owner=p and room=p_room;
end $$;

-- Bind shutdown authority only: host stop/manifest bookkeeping may update the
-- row after prepare without changing the process generation or admission fence.
create function atum_private.account_deletion_runtime_bindings(p_request uuid) returns jsonb
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
 select coalesce(jsonb_agg(jsonb_build_object('agent',r.agent,'generation',r.generation,
  'computer',r.computer,'incarnation',r.incarnation,'runtime',r.runtime,'handover',r.handover,
  'bindingSha256',encode(sha256(convert_to(jsonb_build_object(
   'generation',r.generation,'state',r.state,'desired',r.desired,'runtime',r.runtime,
   'computer',r.computer,'incarnation',r.incarnation,'handover',r.handover,
   'credential_binding',r.credential_binding,'mac_jobs_generation',r.mac_jobs_generation,
   'mac_jobs_closed',r.mac_jobs_closed,
   'mac_jobs_export_null',r.mac_jobs_export is null)::text,'UTF8')),'hex'))
  order by r.agent),'[]'::jsonb)
 from atum_private.account_deletion_scopes s
 join atum_private.account_deletion_requests d on d.id=s.request
 join atum_private.agent_runtime r on r.owner=d.principal and r.agent=any(s.agents)
 where s.request=p_request
$$;

-- Call before external shutdown. desired=stopped fences gateway provisioning too.
-- Clearing the frozen export never reopens admission: closed remains true.
create function atum_private.account_deletion_operator_prepare(p_request uuid,p_operator text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare p uuid; bindings jsonb;
begin
 p:=atum_private.account_deletion_validate(p_request,p_operator);
 perform 1 from atum_private.agent_runtime where owner=p for update;
 perform 1 from atum_private.account_deletion_scopes where request=p_request for update;
 if not found then raise exception 'account_deletion_scope_missing';end if;
 update atum_private.agent_runtime set desired='stopped',mac_jobs_closed=true,mac_jobs_export=null,
  updated_at=clock_timestamp() where owner=p;
 update atum_private.agent_hire_seats set renewal_enabled=false where owner=p and renewal_enabled;
 -- Match 0159 and 0180 revocation states. A potentially minted MAS session
 -- keeps the enrollment revoking until exact external shutdown is attested.
 update atum_private.cloud_enrollments set state='revoking',updated_at=clock_timestamp()
   where owner=p and state not in ('revoking','revoked');
 update atum_private.cloud_model_grants set stopped_at=clock_timestamp() where owner=p and stopped_at is null;
 perform pg_advisory_xact_lock(hashtextextended('atum.device-services:'||p::text,0));
 update atum_private.device_services set state='revoked',revoked_at=clock_timestamp(),revoke_seq=revoke_seq+1
   where owner_principal=p and state='active';
 update atum_private.mac_routes set state='teardown_pending',updated_at=clock_timestamp()
   where owner=p and state not in ('deleted','teardown_pending');
 delete from atum_private.host_runtime_leases
   where agent in (select agent from atum_private.agent_runtime where owner=p);
 delete from atum_private.agent_runtime_credentials
   where agent in (select agent from atum_private.agent_runtime where owner=p);
 bindings:=atum_private.account_deletion_runtime_bindings(p_request);
 update atum_private.account_deletion_scopes set prepared_at=clock_timestamp(),prepared_bindings=bindings,
  shutdown_verified_at=null,shutdown_bindings=null,shutdown_operator=null,retired_at=null
  where request=p_request and prepared_bindings is distinct from bindings;
 return bindings;
end $$;

-- Operator attests real physical effects against the exact prepared bindings.
-- Booleans are evidence supplied by the trusted operator, never a SQL stop.
create function atum_private.account_deletion_operator_shutdown(p_request uuid,p_operator text,
 p_bindings jsonb,p_proof jsonb) returns void
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare p uuid; executor_binding record;
begin
 p:=atum_private.account_deletion_validate(p_request,p_operator);
 perform 1 from atum_private.agent_runtime where owner=p for update;
 if not exists(select 1 from atum_private.account_deletion_scopes where request=p_request
   and prepared_at is not null and prepared_bindings=p_bindings)
  or p_bindings is distinct from atum_private.account_deletion_runtime_bindings(p_request)
  or (p_proof @> '{"drained":true,"stopped":true,"credentialsRevoked":true,"storageFenced":true,"workspaceReconciled":true}'::jsonb) is not true then
  raise exception 'account_deletion_shutdown_unverified' using errcode='PT409';
 end if;
 for executor_binding in select id,session_id from atum.matrix_executors
    where owner=p and state='revoking' and session_id is not null for update loop
   perform atum.matrix_executor_revoked(p,executor_binding.id,executor_binding.session_id);
 end loop;
 update atum.matrix_executors set state='revoked',expires_at=null,updated_at=clock_timestamp()
   where owner=p and state='revoking' and session_id is null;
 update atum_private.cloud_enrollments e set state='revoked',updated_at=clock_timestamp()
   where e.owner=p and e.state='revoking'
     and exists(select 1 from atum.matrix_executors x where x.id=e.executor and x.owner=p and x.state='revoked');
 update atum_private.account_deletion_scopes set shutdown_verified_at=clock_timestamp(),
  shutdown_bindings=p_bindings,shutdown_operator=p_operator where request=p_request;
end $$;

-- Operator-compatible home cleanup: retains all existing physical erasure rules,
-- permits only refused publication updates while the account is fenced closed.
create function atum_private.account_deletion_operator_home_erase(p_request uuid,p_operator text,
 p_agent uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare p uuid; result jsonb;
begin
 p:=atum_private.account_deletion_validate(p_request,p_operator);
 perform 1 from atum_private.agent_runtime where owner=p for update;
 if not exists(select 1 from atum_private.account_deletion_scopes where request=p_request
  and p_agent=any(agents) and prepared_at is not null and shutdown_verified_at is not null
  and shutdown_bindings=atum_private.account_deletion_runtime_bindings(p_request)) then
  raise exception 'account_deletion_shutdown_unverified';end if;
 insert into atum_private.account_deletion_erasure_context values(p_request,p,txid_current());
 result:=atum.agent_home_erase(p,p_agent,p_input);
 delete from atum_private.account_deletion_erasure_context where request=p_request;
 return result;
end $$;

-- Billing takes a read lock to serialize its final enrollment check with
-- D1. The dedicated login needs this narrow authorization result, without
-- principal-table UPDATE privileges or new access to identity data.
-- Only the D1 principal fence is new. The runtime predicate stays the
-- pre-D2 enrollment predicate, so ordinary (including suspended) payers and
-- stopped or draining runtimes keep their existing enroll and rotate result.
-- Production can install this same predicate independently through 0594.
create or replace function atum_private.hermes_runtime_enrollment_allowed(p_owner uuid,p_agent uuid,p_purpose text)
returns boolean language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 perform 1 from atum.principals where id=p_owner and state not in ('deleting','deleted') for share;
 if not found then return false;end if;
 return exists(select 1 from atum_private.agent_runtime r
   where (r.agent=p_agent or p_purpose='video') and r.owner=p_owner
    and r.runtime='hermes' and r.state='active');
end $$;
revoke all on function atum_private.hermes_runtime_enrollment_allowed(uuid,uuid,text)
 from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum_private.hermes_runtime_enrollment_allowed(uuid,uuid,text) to service_role;
do $billing$
begin
 if exists(select 1 from pg_roles where rolname='atum_gateway_billing') then
   grant execute on function atum_private.hermes_runtime_enrollment_allowed(uuid,uuid,text) to atum_gateway_billing;
 end if;
end $billing$;

-- The trusted gateway sets this only after a current upstream disable readback
-- (or confirmed absence of a previously retired key).
alter table atum_private.hermes_usage_keys add column account_deletion_verified_at timestamptz;

-- S1/S2 eraser for the deleting owner, including the default assistant.
-- It runs only after actual shutdown and settlement; no active-owner RPC is used.
create function atum_private.account_deletion_operator_retire(p_request uuid,p_operator text) returns void
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare p uuid; s atum_private.account_deletion_scopes;
begin
 p:=atum_private.account_deletion_validate(p_request,p_operator);
 perform 1 from atum_private.agent_runtime where owner=p for update;
 select * into strict s from atum_private.account_deletion_scopes where request=p_request for update;
 if s.retired_at is not null and s.shutdown_bindings=atum_private.account_deletion_runtime_bindings(p_request) then return; end if;
 if s.shutdown_verified_at is null or s.shutdown_bindings is distinct from
  atum_private.account_deletion_runtime_bindings(p_request) then
  raise exception 'account_deletion_shutdown_unverified' using errcode='PT409';end if;
 if exists(select 1 from atum_private.agent_runtime where owner=p and
  (desired<>'stopped' or not mac_jobs_closed or mac_jobs_export is not null)) then
  raise exception 'account_deletion_shutdown_unverified' using errcode='PT409';end if;
 if exists(select 1 from ledger.holds where principal=p and state='open')
  or exists(select 1 from atum.cloud_admission_reservations where owner=p and state='open') then
  raise exception 'account_deletion_holds_unresolved' using errcode='PT409';end if;
 insert into atum_private.account_deletion_erasure_context values(p_request,p,txid_current());
 -- Do not call active-owner sweep RPCs. Physical shutdown/settlement is already
 -- verified; retire triggers can no longer dispatch or publish work.
 delete from atum_private.agent_sweep_findings where owner=p;
 delete from atum_private.agent_sweep_native_authorizations where owner=p;
 delete from atum_private.agent_sweep_setting_requests where assistant=any(s.assistants);
 delete from atum_private.agent_sweep_native_requests where device_service_id in
  (select device_service_id from atum_private.device_services where owner_principal=p);
 delete from atum_private.agent_sweep_state where owner=p;
 update atum.assistants set is_default=false,status='retired',display_name='Deleted assistant',avatar='',
  slug=null,title=null,
  mark_shape=atum_private.assistant_default_mark_shape(id),
  mark_color=atum_private.assistant_default_mark_color(id),
  lifecycle_revision=lifecycle_revision+1,updated_at=clock_timestamp()
  where id=any(s.assistants) and owner_principal=p and status<>'retired';
 update atum_private.account_deletion_scopes set retired_at=clock_timestamp() where request=p_request;
 delete from atum_private.account_deletion_erasure_context where request=p_request;
end $$;

-- Daily operator maintenance. Preserve the native two-day write budget and
-- thirty-day retired-key readback window; these are bounded operational logs.
create function atum_private.account_deletion_prune_billing() returns void
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 delete from atum_private.account_deletion_handle_holds where release_after<=clock_timestamp();
 delete from atum_private.hermes_key_writes w using atum_private.hermes_usage_keys k
 where w.key_hash=k.key_hash and k.state->'final'='true'::jsonb
  and k.state->'provider_disabled'='true'::jsonb and w.created_at<clock_timestamp()-interval '2 days';
 delete from atum_private.hermes_provision_writes w using atum.principals p
 where w.payer=p.id and p.state in ('deleting','deleted') and w.created_at<clock_timestamp()-interval '2 days';
 delete from atum_private.hermes_billing_pages b using atum_private.hermes_usage_keys k
 where b.key_hash=k.key_hash and k.state->'final'='true'::jsonb
  and k.state->'provider_disabled'='true'::jsonb and b.day<(clock_timestamp() at time zone 'UTC')::date-30;
 delete from atum_private.hermes_cap_outbox o using atum_private.hermes_usage_keys k
 where o.key_hash=k.key_hash and k.retired_at<clock_timestamp()-interval '30 days'
  and k.state->'final'='true'::jsonb and k.state->'provider_disabled'='true'::jsonb
  and k.state->>'write_state'='idle' and o.delivered>=o.revision;
end $$;

-- The trigger runs as the writing role. The attestation function writes as
-- owner, with the original verifier login preserved as session_user.
create function atum_private.account_deletion_legacy_binding_writer() returns trigger
language plpgsql set search_path=pg_catalog,pg_temp as $$
begin
 if pg_has_role(session_user,current_user,'MEMBER')
   or pg_has_role(session_user,'account_deletion_runner','MEMBER')
   or not pg_has_role(session_user,'account_deletion_verifier','MEMBER') then
   raise exception 'account_deletion_legacy_verifier_denied' using errcode='42501';
 end if;
 new.verified_by:=session_user;
 return new;
end $$;
create trigger account_deletion_legacy_binding_writer before insert or update
 on atum_private.account_deletion_legacy_bindings for each row
 execute function atum_private.account_deletion_legacy_binding_writer();

create function atum_private.account_deletion_check_legacy_link(
 p_request uuid,p_principal uuid,p_user uuid,p_membership uuid
) returns void language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare identity atum.principal_identities; linked_user uuid;
begin
 -- Lock the parent of the cross-system link, including for an absence verdict.
 select i.* into identity from atum.principal_identities i
 join atum_private.account_deletion_scopes s on s.request=p_request
   and s.mas_identity_digest=atum_private.account_deletion_identity_digest(i.issuer,i.subject)
 where i.principal=p_principal for update of i;
 if not found then
   raise exception 'account_deletion_legacy_binding_unverified' using errcode='PT409';
 end if;
 -- Match the membership lifecycle's lock order before locking its rows.
 if p_user is not null then
   perform pg_advisory_xact_lock(hashtextextended('atum.account-membership:'||p_user::text,0));
 end if;
 select l.auth_user into linked_user from atum_private.account_deletion_legacy_identity_links l
 where l.issuer=identity.issuer and l.subject=identity.subject for share;
 if linked_user is distinct from p_user or (p_user is null)<>(p_membership is null)
   or (p_user is not null and not exists(select 1 from atum.account_memberships m
     where m.id=p_membership and m.user_id=linked_user for share)) then
   raise exception 'account_deletion_legacy_principal_link_unverified' using errcode='PT409';
 end if;
end $$;

create function atum_private.account_deletion_attest_legacy(
 p_request uuid,p_principal uuid,p_user uuid,p_membership uuid,p_evidence_digest text
) returns void language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 if p_evidence_digest is null or p_evidence_digest !~ '^[0-9a-f]{64}$' then
   raise exception 'account_deletion_legacy_evidence_invalid' using errcode='22023';
 end if;
 if not exists(select 1 from atum_private.account_deletion_requests r
     where r.id=p_request and r.principal=p_principal and r.state='in_progress'
       and r.mas_lock_confirmed_at is not null for update) then
   raise exception 'account_deletion_legacy_binding_unverified' using errcode='PT409';
 end if;
 perform atum_private.account_deletion_check_legacy_link(p_request,p_principal,p_user,p_membership);
 insert into atum_private.account_deletion_legacy_bindings(request,principal,auth_user,membership,evidence_digest)
   values(p_request,p_principal,p_user,p_membership,p_evidence_digest) on conflict(request) do nothing;
 if not found and not exists(select 1 from atum_private.account_deletion_legacy_bindings b
   where b.request=p_request and b.verified_by=session_user and b.evidence_digest=p_evidence_digest
     and b.auth_user is not distinct from p_user and b.membership is not distinct from p_membership) then
   raise exception 'account_deletion_legacy_binding_conflict' using errcode='PT409';
 end if;
end $$;

create function atum_private.account_deletion_require_legacy(
 p_request uuid,p_principal uuid,p_user uuid,p_membership uuid,p_approver name
) returns void language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 if not exists(select 1 from atum_private.account_deletion_legacy_bindings b
   where b.request=p_request and b.principal=p_principal and b.verified_by<>p_approver
     and b.auth_user is not distinct from p_user and b.membership is not distinct from p_membership for share) then
   raise exception 'account_deletion_legacy_binding_unverified' using errcode='PT409';
 end if;
 perform atum_private.account_deletion_check_legacy_link(p_request,p_principal,p_user,p_membership);
end $$;

create function atum_private.account_deletion_operator_legacy(
 p_request uuid,p_operator text,p_user uuid,p_membership uuid
) returns void
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare p uuid;
begin
 p:=atum_private.account_deletion_validate(p_request,p_operator);
 perform atum_private.account_deletion_require_legacy(p_request,p,p_user,p_membership,session_user);
 update atum_private.account_deletion_scopes set legacy_checked=true,legacy_user=p_user,
   legacy_membership=p_membership,legacy_approved_by=coalesce(legacy_approved_by,session_user)
  where request=p_request and (not legacy_checked or
    (legacy_user is not distinct from p_user and legacy_membership is not distinct from p_membership));
 if not found then raise exception 'account_deletion_legacy_binding_conflict' using errcode='PT409';end if;
 if p_user is not null and not atum_private.suspend_account_membership(
   p_user,'account_deleted',p_request::text||':legacy'
 ) then raise exception 'account_deletion_legacy_binding_unverified' using errcode='PT409';end if;
end $$;

create function atum_private.account_deletion_erase_legacy(p_request uuid,p_principal uuid) returns void
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare s atum_private.account_deletion_scopes;
begin
 select * into strict s from atum_private.account_deletion_scopes where request=p_request for update;
 if not s.legacy_checked then raise exception 'account_deletion_legacy_binding_unverified' using errcode='PT409';end if;
 perform atum_private.account_deletion_require_legacy(
   p_request,p_principal,s.legacy_user,s.legacy_membership,s.legacy_approved_by);
 if s.legacy_user is null then
   delete from atum_private.account_deletion_legacy_bindings where request=p_request;
   return;
 end if;
 -- Storage API removes the actual objects/versions first. Check both
 -- legacy UUID ownership and current Storage owner_id without touching bytes.
 if exists(select 1 from storage.objects o where o.owner=s.legacy_user
   or to_jsonb(o)->>'owner_id'=s.legacy_user::text) then
   raise exception 'account_deletion_legacy_storage_not_empty' using errcode='PT409';
 end if;
 -- Delete only private history and sever attribution on other actors' rows.
 delete from atum.handle_change_events where subject_id=s.legacy_user;
 update atum.specialist_turn_jobs set mention_owner_user_id=null,mention_agent=null,mention_revision=null
  where mention_owner_user_id=s.legacy_user;
 -- 0049 owns the Auth delete, session cascades and its salted receipt.
 -- 0086's Auth trigger transfers or retires legacy groups under the roster lock.
 perform atum_private.operator_retire_and_delete_account_membership(
   s.legacy_user,s.legacy_membership,'account_deleted',p_request::text);
 if exists(select 1 from auth.users where id=s.legacy_user) then
   raise exception 'account_deletion_legacy_auth_remaining' using errcode='PT409';
 end if;
 if to_regclass('auth.sessions') is not null then
   perform 1 from auth.sessions where user_id=s.legacy_user;
   if found then raise exception 'account_deletion_legacy_auth_sessions_remaining' using errcode='PT409';end if;
 end if;
 update atum_private.account_deletion_scopes set legacy_user=null,legacy_membership=null where request=p_request;
 delete from atum_private.account_deletion_legacy_bindings where request=p_request;
end $$;

-- Prevent a retired MAS identity from creating a new principal after the
-- identity projection is physically removed. Store only the exact tuple digest.
create table atum_private.account_deletion_identity_tombstones (
 digest bytea primary key,
 request uuid not null references atum_private.account_deletion_requests(id)
);
alter table atum_private.account_deletion_identity_tombstones enable row level security;
revoke all on atum_private.account_deletion_identity_tombstones
 from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

create function atum_private.account_deletion_identity_fence() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 if exists(select 1 from atum_private.account_deletion_identity_tombstones
  where digest=atum_private.account_deletion_identity_digest(new.issuer,new.subject)) then
  raise exception 'matrix_denied' using errcode='42501';
 end if;
 return new;
end $$;
create trigger account_deletion_identity_fence before insert or update of issuer,subject on atum.principal_identities
 for each row execute function atum_private.account_deletion_identity_fence();

-- 0500's aggregate wrapper normally prunes all expired tokens. S10's owner
-- boundary must preserve another owner's rows even when they have expired.
do $drive$
declare body text; marker text:='where owner=p_owner or expires_at<=clock_timestamp()';
begin
 body:=pg_get_functiondef('atum_private.operator_erase_account_provider_location_state_pre_0504(uuid)'::regprocedure);
 if position(marker in body)=0 then raise exception '0567 Drive eraser predecessor drift';end if;
 execute replace(body,marker,'where owner=p_owner');
 body:=pg_get_functiondef('atum.drive_mount_token_revoke(uuid)'::regprocedure);
 marker:='where expires_at<=clock_timestamp()';
 if position(marker in body)=0 then raise exception '0567 Drive fence predecessor drift';end if;
 execute replace(body,marker,'where owner=p_owner and expires_at<=clock_timestamp()');
end $drive$;

create function atum_private.account_deletion_erase_principal_identity(p_request uuid, p_principal uuid, p_operator text) returns void
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum_private.aliases;
begin
  perform atum_private.account_deletion_erase_legacy(p_request,p_principal);
  insert into atum_private.account_deletion_identity_tombstones(digest,request)
    select atum_private.account_deletion_identity_digest(issuer,subject),p_request
    from atum.principal_identities where principal=p_principal
    on conflict(digest) do nothing;
  -- Provider connections, ChatGPT relay, location, time zone, language and the Apple account
  -- token tombstone (0337, 0439, 0441). It requires a non-active principal.
  perform atum_private.operator_erase_account_provider_location_state(p_principal);
  -- The installed full history already covers this call. A held-lineage IAP
  -- forward port may supply the same narrow seam independently of 0441.
  if to_regclass('atum_private.apple_account_tokens') is not null then
    if to_regprocedure('atum_private.apple_tombstone_account(uuid)') is null then
      raise exception 'account_deletion_apple_tombstone_unavailable';
    end if;
    perform atum_private.apple_tombstone_account(p_principal);
  end if;
  -- Quarantine the handle through 0154's audited path and hold it 30 days.
  for a in select * from atum_private.aliases where principal=p_principal and state='assigned' loop
    perform atum.alias_operator_quarantine(p_operator,a.handle,a.generation,'account_deleted',
      md5('account-deletion:'||p_request::text||':'||a.handle)::uuid);
    insert into atum_private.account_deletion_handle_holds(handle,request,release_after)
      values(a.handle,p_request,clock_timestamp()+interval '30 days')
      on conflict(handle) do update set request=excluded.request,release_after=excluded.release_after;
  end loop;
  -- The live handle remains quarantined; historical rotations no longer point
  -- back to the departing principal through the alias projection.
  update atum_private.alias_events set
    principal=case when principal=p_principal then null else principal end,
    previous_principal=case when previous_principal=p_principal then null else previous_principal end,
    holder=case when holder=p_principal then null else holder end,
    actor_operator=case when actor_principal=p_principal then 'account-erasure' else actor_operator end,
    actor_principal=case when actor_principal=p_principal then null else actor_principal end,
    request=case when actor_principal=p_principal then gen_random_uuid() else request end
    where p_principal in (principal,previous_principal,holder,actor_principal);
  delete from atum_private.alias_policy_exceptions where principal=p_principal;
  delete from atum_private.principal_handle_names where principal=p_principal;
  delete from atum_private.human_matrix_users where principal=p_principal;
  delete from atum.principal_identities where principal=p_principal;
  -- The nonces carry the plaintext MAS subject beside the principal: none may outlive S10, or the
  -- tombstone would keep a subject-to-principal link.
  delete from atum_private.account_deletion_reauth_nonces where principal=p_principal;
end $$;

create function atum_private.account_deletion_erase_principal(p_request uuid,p_principal uuid,p_operator text) returns void
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare p uuid; s atum_private.account_deletion_scopes; pair record; proof record; a uuid; t text;
 proposals_erased uuid[]; proposals_retained uuid[]; generations_covered boolean;
begin
 p:=atum_private.account_deletion_validate(p_request,p_operator);
 perform 1 from atum_private.agent_runtime where owner=p for update;
 if p is distinct from p_principal then raise exception 'account_deletion_operator_denied';end if;
 -- Lock private-company runtime bindings before their worker intent: a new
 -- generation must not reopen erasure between proof verification and deletion.
 perform 1 from atum_private.agent_runtime r join atum_private.company_private_cos_identity_jobs j
  on j.agent=r.agent where j.member=p for update of r;
 select * into strict s from atum_private.account_deletion_scopes where request=p_request for update;
 if exists(select 1 from atum.matrix_agents where principal=any(s.agents) and owner<>p)
   or exists(select 1 from atum_private.agent_runtime where agent=any(s.agents) and owner<>p) then
   raise exception 'account_deletion_personal_scope_changed' using errcode='PT409';
 end if;
 if exists(select 1 from atum_private.contact_invitation_outbox o
   join atum_private.contact_invitations i on i.id=o.invitation where i.inviter=p and o.state='sending') then
   raise exception 'account_deletion_contact_delivery_unresolved' using errcode='PT409';
 end if;
 if exists(select 1 from atum_private.account_deletion_steps where request=p_request
   and system<>'principal' and state<>'done') then raise exception 'account_deletion_principal_runs_last';end if;
 if s.prepared_at is null or s.shutdown_verified_at is null
  or s.shutdown_bindings is distinct from atum_private.account_deletion_runtime_bindings(p_request)
  or exists(select 1 from atum_private.agent_runtime where owner=p and
    (desired<>'stopped' or not mac_jobs_closed or mac_jobs_export is not null or not agent=any(s.agents))) then
  raise exception 'account_deletion_shutdown_unverified' using errcode='PT409';end if;
 -- Lock key rows against concurrent retirement/provision updates. The gateway
 -- retire(..., reason='account_deleted') records these facts after HTTP readback.
 perform 1 from atum_private.hermes_usage_keys where payer=p for update;
 if exists(select 1 from atum_private.hermes_usage_keys where payer=p and
   (state->'final' is distinct from 'true'::jsonb or state->'provider_disabled' is distinct from 'true'::jsonb
    or retired_at is null or state->>'write_state' is distinct from 'idle'
    or account_deletion_verified_at is null or account_deletion_verified_at <
       (select requested_at from atum_private.account_deletion_requests where id=p_request))) then
  raise exception 'account_deletion_keys_not_retired' using errcode='PT409';end if;
 if exists(select 1 from atum_private.hermes_usage_keys where payer=p and
   (coalesce(state->'hold','null'::jsonb)<>'null'::jsonb or coalesce(state->'gateway_holds','[]'::jsonb)<>'[]'::jsonb
    or coalesce((state->>'gateway')::bigint,0)<>0))
  or exists(select 1 from ledger.holds where principal=p and state='open')
  or exists(select 1 from atum.cloud_admission_reservations where owner=p and state='open')
  or exists(select 1 from atum_private.hermes_gateway_refills where payer=p and outcome is null) then
  raise exception 'account_deletion_holds_unresolved' using errcode='PT409';end if;
 if exists(select 1 from atum_private.cloud_enrollments where owner=p and state<>'revoked') then
  raise exception 'account_deletion_enrollments_unrevoked' using errcode='PT409';end if;
 if exists(select 1 from atum_private.cloud_workspace_tasks where owner_principal=p
   and state in ('open','staged','checking','unknown')) then
  raise exception 'account_deletion_workspace_unresolved' using errcode='PT409';end if;
 if exists(select 1 from atum_private.company_memberships where member=p and state in ('active','invited','revoking')) then
   raise exception 'account_deletion_company_membership_remaining' using errcode='PT409';
 end if;
 if exists(select 1 from atum_private.matrix_group_room_policies where owner=p) then
   raise exception 'account_deletion_group_unverified' using errcode='PT409';
 end if;
 if exists(select 1 from atum_private.drive_mappings where principal=p and state<>'deleted') then
   raise exception 'account_deletion_drive_tombstone_required' using errcode='PT409';
 end if;
 perform atum_private.account_deletion_assert_storage_empty(p,s.legacy_user);
 -- Check every current pair too: no stale capture can silently omit new private
 -- content. 0404/0470/0472 may be held: absent authority fails closed, never flags.
 if exists(select 1 from unnest(s.private_pairs) captured(id) where not exists(
  select 1 from atum_private.company_private_cos_pairs cp where cp.membership_incarnation=captured.id and cp.member=p)) then
  raise exception 'account_deletion_private_cos_incomplete' using errcode='PT409';end if;
 for pair in select * from atum_private.company_private_cos_pairs
   where member=p or membership_incarnation=any(s.private_pairs) for update loop
  if pair.member<>p or pair.state not in ('retired','purged') then
   raise exception 'account_deletion_private_cos_incomplete' using errcode='PT409';end if;
  if exists(select 1 from atum_private.company_private_cos_identity_jobs
    where membership_incarnation=pair.membership_incarnation) then
   if to_regclass('atum_private.company_private_cos_erasure_intents') is null then
    raise exception 'account_deletion_private_cos_incomplete' using errcode='PT409';end if;
   execute 'select state,verified_at,completion_receipt from atum_private.company_private_cos_erasure_intents where membership_incarnation=$1 for update'
    into proof using pair.membership_incarnation;
   if proof.state is distinct from 'verified_complete' or proof.verified_at is null or proof.completion_receipt is null
    or exists(select 1 from atum_private.company_private_cos_identity_jobs
      where membership_incarnation=pair.membership_incarnation and teardown_state<>'complete') then
    raise exception 'account_deletion_private_cos_incomplete' using errcode='PT409';end if;
   -- Runtime rows are already locked before the intent, matching 0470's record/
   -- reopen order. Check the independent history too; a stale completion flag
   -- must never erase a generation absent from the sealed, verified inventory.
   if to_regclass('atum_private.company_erasure_generations') is null then
    raise exception 'account_deletion_private_cos_incomplete' using errcode='PT409';end if;
   execute 'select not (i.native_required or exists(select 1 from atum_private.company_erasure_generations g
      where g.company=i.company and g.agent=i.agent)) or (
     i.native_inventory->''sealed''=''true''::jsonb
     and i.native_report->''verified''=''true''::jsonb
     and i.native_report->''inventoryRevision''=i.native_inventory->''revision''
     and i.native_report->''missingItems''=''[]''::jsonb
     and i.native_report->''unexpectedItems''=''[]''::jsonb
     and atum_private.company_erasure_unexpected(i.native_inventory,i.native_discoveries)=''[]''::jsonb
     and not exists(select 1 from atum_private.company_erasure_generations g
      where g.company=i.company and g.agent=i.agent and (g.home_ref is null or not exists(
       select 1 from jsonb_array_elements(i.native_inventory->''runtimes'') r
       where r#>>''{runtime,hostId}''=g.host::text
        and r#>>''{runtime,agentId}''=g.agent::text
        and r#>>''{runtime,runtimeGeneration}''=g.generation::text
        and r->''items'' @> jsonb_build_array(jsonb_build_object(''kind'',''home'',''ref'',g.home_ref))))))
    from atum_private.company_private_cos_erasure_intents i where membership_incarnation=$1'
    into generations_covered using pair.membership_incarnation;
   if generations_covered is not true then
    raise exception 'account_deletion_private_cos_incomplete' using errcode='PT409';end if;
  end if;
 end loop;
 -- Runtime state is the transition phase (active/moving), not process liveness:
 -- stopped means desired=stopped in the settled active phase, never moving.
 if exists(select 1 from atum_private.agent_runtime r
  join atum_private.company_private_cos_identity_jobs j on j.agent=r.agent
  join atum_private.company_private_cos_pairs cp using(membership_incarnation)
  where cp.member=p and (r.desired<>'stopped' or r.state<>'active')) then
  raise exception 'account_deletion_private_cos_not_stopped' using errcode='PT409';end if;
 if exists(select 1 from atum_private.company_private_cos_pairs cp
   join atum_private.company_private_cos_identity_jobs j using(membership_incarnation)
   where cp.member=p and not exists(
     select 1 from atum_private.company_private_cos_purge_receipts pr
     join atum_private.company_private_cos_erasure_intents i using(membership_incarnation)
     where pr.membership_incarnation=cp.membership_incarnation and cp.state='purged'
       and pr.company=cp.company and pr.member=cp.member
       and pr.home=j.home and pr.home=i.home and pr.erase_epoch=i.erase_epoch
       and pr.retired_at=cp.retired_at and pr.purge_at=cp.purge_at
       and pr.purged_at>=cp.purged_at and pr.purged_at>=i.verified_at
       and (pr.purged_at>=pr.purge_at or pr.account_deletion_request=p_request)
   )) then
   raise exception 'account_deletion_private_cos_controller_pending' using errcode='PT409';
 end if;
 perform atum_private.account_deletion_operator_retire(p_request,p_operator);
 -- Keep opaque proof/digests after physical verification, erase copied object
 -- inventories/discoveries/witness text. Verified native reports contain only
 -- revision/verified/empty discrepancy lists and witness IDs/digests; keep them.
 -- Never manufacture worker completion.
 if to_regclass('atum_private.company_private_cos_erasure_intents') is not null then
  execute 'select coalesce(jsonb_agg(jsonb_build_object(''erasure'',erasure_id,
    ''verifiedAt'',verified_at,''inventorySha256'',encode(sha256(convert_to(coalesce(native_inventory::text,''''),''UTF8'')),''hex''),
    ''reportSha256'',encode(sha256(convert_to(coalesce(native_report::text,''''),''UTF8'')),''hex''))),''[]''::jsonb)
    from atum_private.company_private_cos_erasure_intents where member=$1 and state=''verified_complete'''
    into s.private_erasure_proof using p;
  update atum_private.account_deletion_scopes set private_erasure_proof=s.private_erasure_proof where request=p_request;
  execute 'update atum_private.company_private_cos_erasure_intents set native_inventory=null,
    native_discoveries=''[]''::jsonb where member=$1 and state=''verified_complete''' using p;
  if to_regclass('atum_private.company_host_erasure_receipts') is not null then
   execute 'update atum_private.company_host_erasure_receipts set witness=''{}''::jsonb,canonical=''''
    where erasure in (select erasure_id from atum_private.company_private_cos_erasure_intents
     where member=$1 and state=''verified_complete'')' using p;
  end if;
 end if;
 insert into atum_private.account_deletion_erasure_context values(p_request,p,txid_current());
 -- Lock candidates before classifying references. 0446 logs reference proposals
 -- indirectly through origins (there is no log.proposal_id). Keep consumed
 -- company evidence and its company origins immutable, pending retention policy.
 perform 1 from atum_private.agent_management_proposals where owner=p
  or (requester=p and visibility='requester') for update;
 proposals_retained:=array(select q.id from atum_private.agent_management_proposals q
  where q.owner<>p and q.requester=p and q.visibility='requester' and (
   exists(select 1 from atum_private.agent_management_actions x where x.proposal_id=q.id and x.owner<>p)
   or exists(select 1 from atum_private.agent_management_origins x
    left join atum_private.agent_management_log l on l.id=x.log_id
    where x.proposal_id=q.id and (x.owner<>p or l.owner<>p))));
 proposals_erased:=array(select id from atum_private.agent_management_proposals where
  (owner=p or (requester=p and visibility='requester')) and not id=any(proposals_retained));
 -- Counts only: content-free conservative evidence pending quote/consent policy.
 update atum_private.account_deletion_scopes set management_counts=jsonb_build_object(
  'proposals',cardinality(proposals_erased),'proposalsRetained',cardinality(proposals_retained),
  'actions',(select count(*) from atum_private.agent_management_actions where owner=p),
  'logs',(select count(*) from atum_private.agent_management_log where owner=p)) where request=p_request;
 delete from atum_private.agent_management_origins where
  (owner=p or proposal_id=any(proposals_erased)
   or log_id in (select id from atum_private.agent_management_log where owner=p))
  and not (owner<>p and coalesce(proposal_id=any(proposals_retained),false));
 delete from atum_private.agent_management_actions where owner=p;
 delete from atum_private.agent_management_proposals where id=any(proposals_erased);
 delete from atum_private.agent_management_log where owner=p;
 delete from atum_private.agent_management_creates where owner=p;
 delete from atum_private.matrix_agent_create_requests where owner=p;
 delete from atum_private.agent_management_tools where assistant_id=any(s.assistants);
 -- Capture jobs at acceptance; include any surviving owner jobs for old requests.
 s.jobs:=s.jobs||array(select job_id from atum_private.agent_jobs where owner=p);
 delete from atum_private.agent_job_arms where job_id=any(s.jobs);
 delete from atum_private.agent_jobs where owner=p and job_id=any(s.jobs);
 delete from atum_private.agent_job_definitions where job_id=any(s.jobs);
 delete from atum_private.agent_routines where owner=p;
 delete from atum_private.agent_routine_requests where owner=p;
 delete from atum_private.agent_routine_inventory where owner=p;
 delete from atum_private.agent_routine_imports where owner=p;
 delete from atum_private.agent_routine_seeds where agent=any(s.agents);
 delete from atum_private.agent_routine_seed_settings where agent=any(s.agents);
 delete from atum_private.assistant_memory where assistant_id=any(s.assistants);
 delete from atum_private.assistant_skill_bundles where owner_principal=p;
 delete from atum_private.assistant_definitions where assistant_id=any(s.assistants);
 update atum.assistants set avatar_url=null,avatar_storage_path=null
  where owner_principal=p and id=any(s.assistants);
 delete from atum.assistant_avatar_uploads where owner_principal=p and assistant_id=any(s.assistants);
 delete from atum_private.account_preferences where owner_principal=p;
 foreach t in array array['matrix_pet_visits','first_run_google','matrix_execution_policy_requests',
  'matrix_execution_policies','matrix_model_choice_requests','matrix_model_choices',
  'matrix_model_destination_requests','matrix_model_destination_choices','matrix_model_destination_state',
  'mobile_agent_lifecycle_requests','canonical_rooms','cloud_room_cursors','cloud_access_episodes',
  'matrix_model_daily_notices'] loop
  execute format('delete from atum_private.%I where owner=$1',t) using p;
 end loop;
 delete from atum_private.cloud_workspace_artifacts where task_id in
  (select task_id from atum_private.cloud_workspace_tasks where owner_principal=p);
 delete from atum_private.cloud_workspace_tasks where owner_principal=p;
 delete from atum_private.cloud_workspace_grants where owner_principal=p;
 -- Tables after the donor's audit. Key by the actual owner or by an owned
 -- device/agent; a company actor or other person's claimed invite is shared.
 delete from atum_private.account_tool_connections where owner=p;
 delete from atum_private.chatgpt_work_home where owner=p;
 delete from atum_private.work_consents where owner=p;
 delete from atum_private.work_consent_events where owner=p;
 -- Device rows may be retained for settlement receipts. Clear their Work
 -- consent, access routes, grants, sync, subscriptions and direct T3 enrollment.
 delete from atum_private.work_consent_delivery where device_service_id in
  (select device_service_id from atum_private.device_services where owner_principal=p);
 delete from atum_private.work_subscription_facts where device_service_id in
  (select device_service_id from atum_private.device_services where owner_principal=p);
 delete from atum_private.work_grants where device_service_id in
  (select device_service_id from atum_private.device_services where owner_principal=p);
 delete from atum_private.work_sync_changes where device_service_id in
  (select device_service_id from atum_private.device_services where owner_principal=p);
 delete from atum_private.work_agent_state where device_service_id in
  (select device_service_id from atum_private.device_services where owner_principal=p);
 delete from atum_private.work_mac_events where device_service_id in
  (select device_service_id from atum_private.device_services where owner_principal=p);
 delete from atum_private.device_service_work_t3_mcp where device_service_id in
  (select device_service_id from atum_private.device_services where owner_principal=p);
 delete from atum_private.work_routes where device_service_id in
  (select device_service_id from atum_private.device_services where owner_principal=p);
 delete from atum_private.device_service_rotations where device_service_id in
  (select device_service_id from atum_private.device_services where owner_principal=p);
 -- Keep the revoked FK anchor for opaque work settlement receipts and home
 -- tombstones. The sentinel public keys and device identifiers grant no access.
 update atum_private.device_services set display_name='Deleted device',os_version='0',
  identity_key_spki=decode(repeat('00',91),'hex'),
  identity_key_id=atum_private.key_id(decode(repeat('00',91),'hex')),
  approval_key_spki=decode(repeat('00',91),'hex'),
  approval_key_id=atum_private.key_id(decode(repeat('00',91),'hex')),
  matrix_user_id='@deleted-'||device_service_id::text||':invalid',
  matrix_device_id=device_service_id::text,matrix_fingerprint=repeat('A',43),
  scopes=array['terminal'],pinned_controller_keys=array['erased'],rotated_at=null,
  fleet_controller=null,fleet_executor=null,fleet_connection=null,fleet_started_at=null,
  fleet_observed_at=null,fleet_connected=null,fleet_sources=null,
  ssh_host=null,ssh_user=null,ssh_host_key=null,ssh_epoch=null,ssh_state=null,ssh_updated_at=null
  where owner_principal=p and state='revoked';
 delete from atum_private.contact_invitation_outbox o using atum_private.contact_invitations i
  where o.invitation=i.id and i.inviter=p;
 delete from atum_private.contact_invitations where inviter=p;
 update atum_private.contact_invitations set claimed_by=null,claimed_at=null,
  terminal_at=coalesce(terminal_at,clock_timestamp()) where claimed_by=p;
 delete from atum_private.guest_events e using atum_private.guest_contacts c
  where e.contact=c.id and c.owner=p;
 delete from atum_private.guest_declines where agent=any(s.agents);
 delete from atum_private.guest_contacts where owner=p;
 -- S7 must already be done. No token is removed before upstream revocation.
 delete from atum_private.google_oauth_operations where owner=p;
 delete from atum_private.google_agent_latches where owner=p;
 delete from atum_private.google_connections where owner=p;
 delete from atum_private.cloud_model_grants where owner=p;
 update atum_private.cloud_enrollments set owner_device=null,session_attempted_at=null,handoff_until=null
  where owner=p;
 delete from atum.rate_limits where bucket like 'host-desk:'||p::text||':%';
 delete from atum_private.shell_connection_receipts where owner=p;
 delete from atum_private.shell_connection_polls where owner=p;
 delete from atum_private.shell_connection_mints where owner=p;
 delete from atum_private.owner_drain_hosts where owner=p;
 delete from atum_private.owner_drains where owner=p;
 delete from atum_private.hermes_owner_notices where owner=p;
 delete from atum_private.host_start_receipts where owner=p;
 delete from atum_private.host_alerts where owner=p;
 delete from atum_private.agent_runtime_placements where owner=p;
 -- A private CoS runtime belongs to the company, never the human. Only exact
 -- member/pair bindings with verified physical proof above enter this set.
 for a in select unnest(s.agents) union select j.agent
  from atum_private.company_private_cos_identity_jobs j
  join atum_private.company_private_cos_pairs cp using(membership_incarnation)
  where cp.member=p and cp.state in ('retired','purged') loop
  -- An owned, physically retired agent must also be terminal in the
  -- principal directory. This prevents deferred alias repair from treating
  -- a private agent as live after the departing member's alias is removed.
  update atum.principals set state='suspended' where id=a and kind='agent' and state='active';
  delete from atum_private.host_start_receipts where agent=a;
  delete from atum_private.agent_runtime_credentials where agent=a;
  delete from atum_private.agent_runtime_google_fences where agent=a;
  delete from atum_private.agent_runtime_placements where agent=a;
  delete from atum_private.host_runtime_leases where agent=a;
  delete from atum_private.host_alerts where agent=a;
  delete from atum_private.agent_runtime where agent=a;
 end loop;
 perform 1 from atum.matrix_executors where owner=p for update;
 if exists(select 1 from atum.matrix_executors where owner=p and state<>'revoked') then
   raise exception 'account_deletion_enrollments_unrevoked' using errcode='PT409';
 end if;
 delete from atum_private.matrix_executor_leases l using atum.matrix_executors e
   where l.executor=e.id and e.owner=p;
 update atum.matrix_executors set session_id=null,device=id::text,host_device=null where owner=p;
 -- Credentials/operational residue go; opaque financial parents and receipts stay.
 update atum_private.hermes_usage_keys set sealed_key=null where payer=p;
 -- Consumer hold operation payloads remain unchanged financial evidence.
 -- Retain minimal payer-risk code/time pending finance/security policy.
 perform atum_private.account_deletion_erase_principal_identity(p_request,p,p_operator);
 delete from atum_private.account_deletion_erasure_context where request=p_request;
 -- Erase captured associations after success; keep only timestamp/count proof.
 update atum_private.account_deletion_scopes set agents='{}',assistants='{}',jobs='{}',private_pairs='{}',
  prepared_bindings=null,shutdown_bindings=null,mas_identity_digest=null,legacy_approved_by=null where request=p_request;
end $$;

create function atum_private.account_deletion_external_request(p_request uuid,p_system text)
returns atum_private.account_deletion_requests
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.account_deletion_requests;
begin
 select * into r from atum_private.account_deletion_requests where id=p_request for update;
 if not found or r.mas_lock_confirmed_at is null
   or not ((r.state='in_progress' and exists(select 1 from atum.principals where id=r.principal and state='deleting'))
     or (r.state='completed' and r.external_replay_pending))
   or not exists(select 1 from atum_private.account_deletion_steps
     where request=p_request and system=p_system and state='running')
   or exists(select 1 from atum_private.account_deletion_steps where request=p_request
     and (ordinal<=2 or (p_system='matrix' and system='apple_and_google')) and state<>'done') then
   raise exception 'account_deletion_external_scope_denied' using errcode='PT409';
 end if;
 return r;
end $$;

create function atum_private.account_deletion_storage_scope(p_owner uuid,p_legacy uuid)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare prefixes jsonb; avatar_until timestamptz;
begin
 -- Completed reservations can still have a live signed URL. Leave them in
 -- place through expiry and settlement, with S1's independent writer fence.
 select max(expires_at)+interval '5 minutes' into avatar_until from (
   select expires_at from atum.assistant_avatar_uploads where owner_principal=p_owner or owner_user_id=p_legacy
   union all select expires_at from atum.avatar_uploads where user_id=p_legacy
 ) active_reservations;
 select jsonb_agg(jsonb_build_object('bucket',p.bucket,'prefix',p.path,'versioning',
   case when to_jsonb(b)->>'versioning_status' is null then 'legacy_unversioned'
        when lower(to_jsonb(b)->>'versioning_status')='disabled' then 'disabled' else 'versioned' end)
   order by p.bucket,p.path) into prefixes
 from (values ('assistant-skills','p/'||p_owner||'/'),('assistant-skills',p_owner||'/'),
   ('account-pets','p/'||p_owner||'/'),('account-pets',p_owner||'/'),
   ('atum-avatars-v1','assistants/principals/'||p_owner||'/'),
   ('assistant-skills',p_legacy||'/'),('account-pets',p_legacy||'/'),
   ('atum-avatars-v1','assistants/'||p_legacy||'/'),('atum-avatars-v1',p_legacy||'/')
 ) p(bucket,path) left join storage.buckets b on b.id=p.bucket where p.path is not null;
 return jsonb_build_object('legacyAuthId',p_legacy,'prefixes',prefixes,'writesFenced',true,
   'uploadsSettled',avatar_until is null or avatar_until<=clock_timestamp());
end $$;

create function atum_private.account_deletion_assert_storage_empty(p_owner uuid,p_legacy uuid)
returns void language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare scope jsonb:=atum_private.account_deletion_storage_scope(p_owner,p_legacy);
begin
 if scope->'uploadsSettled'='false'::jsonb then
   raise exception 'account_deletion_storage_uploads_unsettled' using errcode='PT409';
 end if;
 if exists(select 1 from jsonb_to_recordset(scope->'prefixes') p(bucket text,prefix text)
    join storage.objects o on o.bucket_id=p.bucket and starts_with(o.name,p.prefix)) then
   raise exception 'account_deletion_storage_objects_remaining' using errcode='PT409';
 end if;
end $$;

-- A never-leased provision has no native side effects. A claimed or
-- ambiguous provision must be reconciled with Graph before proceeding.
create function atum_private.account_deletion_drive_fence(p_owner uuid)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare m atum_private.drive_mappings;
begin
 select * into m from atum_private.drive_mappings where principal=p_owner for update;
 perform 1 from atum_private.drive_provision_outbox where principal=p_owner for update;
 if exists(select 1 from atum_private.drive_provision_outbox where principal=p_owner and
   (lease_expires_at>clock_timestamp() or (m.state='provisioning' and
    (attempts<>0 or leased_at is not null or completed_at is not null)))) then
   raise exception 'account_deletion_drive_provision_unresolved' using errcode='PT409';
 end if;
 delete from atum_private.drive_provision_outbox where principal=p_owner;
 if m.state='provisioning' then
   delete from atum_private.drive_mappings where principal=p_owner;
   m:=null;
 elsif m.state in ('active','suspended') then
   update atum_private.drive_mappings set state='deleting',updated_at=clock_timestamp()
     where principal=p_owner returning * into m;
 end if;
 update atum_private.drive_mount_tokens set revoked_at=clock_timestamp()
   where owner=p_owner and revoked_at is null;
 return jsonb_build_object('state',coalesce(m.state,'never_provisioned'),'username',m.username,
   'userId',m.opencloud_user_id,'spaceId',m.personal_space_id,'ingressFenced',true,
   'mountsRevoked',true,'grantsRevoked',true);
end $$;

create function atum_private.account_deletion_operator_external_scope(p_request uuid,p_system text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.account_deletion_requests; s atum_private.account_deletion_scopes;
  facts jsonb; bound_subject text; scoped_agents jsonb;
begin
 r:=atum_private.account_deletion_external_request(p_request,p_system);
 select * into strict s from atum_private.account_deletion_scopes where request=p_request for update;
 if r.state='completed' and p_system<>'drive' then
   select scope into facts from atum_private.account_deletion_external_readback_scope
     where request=p_request and system=p_system;
   if p_system='storage' and facts is not null then
     facts:=atum_private.account_deletion_storage_scope(r.principal,(facts->>'legacyAuthId')::uuid);
   end if;
 elsif p_system='drive' then
   facts:=jsonb_build_object('drive',atum_private.account_deletion_drive_fence(r.principal));
 elsif p_system='storage' then
   if not s.legacy_checked then raise exception 'account_deletion_legacy_binding_unverified' using errcode='PT409';end if;
   perform atum_private.account_deletion_require_legacy(
      r.id,r.principal,s.legacy_user,s.legacy_membership,s.legacy_approved_by);
   facts:=atum_private.account_deletion_storage_scope(r.principal,s.legacy_user);
 else
   select inventory into facts from atum_private.account_deletion_external_inventory
     where request=p_request and system=p_system;
   if p_system='matrix' and facts is not null then
     select subject into strict bound_subject from atum.principal_identities where principal=r.principal;
     select coalesce(jsonb_agg(jsonb_build_object('subject',mas_user,'userId',matrix_user)
       order by mas_user),'[]'::jsonb) into scoped_agents
       from atum.matrix_agents where owner=r.principal and app_id is null and principal=any(s.agents);
     facts:=jsonb_build_object('accounts',
       jsonb_build_array(jsonb_build_object('subject',bound_subject,'userId',facts->>'userId')) || scoped_agents,
       'sharedState',coalesce((select jsonb_object_agg(room,shared_state)
         from atum_private.account_deletion_group_dispositions where request=p_request),'{}'::jsonb));
   end if;
 end if;
 if facts is null or p_system not in ('drive','knowledge','storage','matrix','telemetry') then
   raise exception 'account_deletion_external_inventory_missing' using errcode='PT409';
 end if;
 insert into atum_private.account_deletion_external_readback_scope values(p_request,p_system,facts)
   on conflict(request,system) do update set scope=excluded.scope;
 return facts || jsonb_build_object('requestId',r.id,'principal',r.principal,'system',p_system);
end $$;

create function atum_private.account_deletion_operator_drive_tombstone(p_request uuid)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.account_deletion_requests; target jsonb; current_target jsonb;
begin
 r:=atum_private.account_deletion_external_request(p_request,'drive');
 select scope->'drive' into target from atum_private.account_deletion_external_readback_scope
   where request=p_request and system='drive';
 current_target:=atum_private.account_deletion_drive_fence(r.principal);
 if target is null or (target-'state') is distinct from (current_target-'state') then
   raise exception 'account_deletion_drive_scope_unverified' using errcode='PT409';
 end if;
 update atum_private.drive_mappings set state='deleted',updated_at=clock_timestamp()
   where principal=r.principal and state='deleting';
 delete from atum_private.drive_mount_tokens where owner=r.principal;
 return jsonb_build_object('state','deleted','projectionsEmpty',true,'mountsRevoked',true);
end $$;

-- Reuse the installed Google disconnect authority. Only these three
-- routines accept the transaction-scoped deletion operator context.
do $google$
declare f regprocedure; body text;
 marker text:='if not atum_private.cloud_owner_serial(p_owner)';
begin
 foreach f in array array['atum.google_connection_status(uuid)'::regprocedure,
   'atum.google_connection_disconnect_begin(uuid,jsonb)'::regprocedure,
   'atum.google_connection_disconnect_finish(uuid,uuid,text)'::regprocedure] loop
   body:=pg_get_functiondef(f);
   if position(marker in body)=0 then raise exception '0567 Google disconnect predecessor drift';end if;
   execute replace(body,marker,marker||' and not atum_private.account_deletion_erasing(p_owner)');
 end loop;
end $google$;

create function atum_private.account_deletion_operator_google(
 p_request uuid,p_operator text,p_operation uuid default null,p_outcome text default null
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare p uuid; revision bigint; result jsonb;
begin
 p:=atum_private.account_deletion_validate(p_request,p_operator);
 if not exists(select 1 from atum_private.account_deletion_steps where request=p_request
    and system='apple_and_google' and state='running') then
   raise exception 'account_deletion_provider_revocation_unverified' using errcode='PT409';
 end if;
 select g.revision into revision from atum_private.google_connections g
   where owner=p and refresh_ciphertext is not null for update;
 if not found then return null;end if;
 insert into atum_private.account_deletion_erasure_context values(p_request,p,txid_current());
 if p_operation is null and p_outcome is null then
   result:=atum.google_connection_disconnect_begin(p,jsonb_build_object(
     'profile','atum.google-connection/1','requestId',p_request,'expectedRevision',revision));
 else
   if not exists(select 1 from atum_private.google_connections where owner=p and disconnect_request=p_request) then
     raise exception 'account_deletion_provider_revocation_unverified' using errcode='PT409';
   end if;
   result:=atum.google_connection_disconnect_finish(p,p_operation,p_outcome);
 end if;
 delete from atum_private.account_deletion_erasure_context where request=p_request;
 return result;
end $$;

create function atum_private.account_deletion_operator_step(p_request uuid, p_system text, p_event text,
  p_operator text, p_note text default null) returns text
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.account_deletion_requests; s atum_private.account_deletion_steps;
 v_to text; v_replay_legacy uuid;
begin
  perform atum_private.account_deletion_valid_operator(p_operator);
  if p_note is not null and p_note !~ '^[a-z0-9_]{1,64}$' then
    raise exception 'account_deletion_invalid_note' using errcode='22023';
  end if;
  select * into r from atum_private.account_deletion_requests where id=p_request for update;
  if not found then raise exception 'account_deletion_unknown_request' using errcode='22023'; end if;
  if r.state='completed' and (not r.external_replay_pending or
    p_system not in ('drive','knowledge','storage','matrix','telemetry','principal')) then
    raise exception 'account_deletion_completed' using errcode='PT409';
  end if;
  if r.mas_lock_confirmed_at is null then raise exception 'account_deletion_mas_lock_unconfirmed' using errcode='PT409'; end if;
  select * into s from atum_private.account_deletion_steps where request=r.id and system=p_system for update;
  if not found then raise exception 'account_deletion_unknown_step' using errcode='22023'; end if;
  v_to:=case
    when p_event='start' and s.state='pending' then 'running'
    when p_event='verified' and s.state='running' then 'done'
    when p_event='error' and s.state='running' then 'failed'
    when p_event='retry_with_backoff' and s.state='failed' then 'running'
    when p_event='needs_operator' and s.state='running' then 'blocked'
    when p_event='operator_resolved' and s.state='blocked' then 'running' end;
  if v_to is null then raise exception 'account_deletion_transition_denied' using errcode='PT409'; end if;
  if v_to='done' and p_system in ('drive','knowledge','storage','matrix','telemetry') then
    perform atum_private.account_deletion_external_request(p_request,p_system);
    if p_note is distinct from 'external_readback' or not exists(
      select 1 from atum_private.account_deletion_external_readback_scope where request=p_request and system=p_system) then
      raise exception 'account_deletion_external_scope_denied' using errcode='PT409';
    end if;
  end if;
  if p_system='principal' and v_to='running' and exists(select 1 from atum_private.account_deletion_steps
      where request=r.id and system<>'principal' and state<>'done') then
    raise exception 'account_deletion_principal_runs_last' using errcode='PT409';
  end if;
  if v_to='done' and p_system in ('turns_and_cloud','apps_and_agents') then
    if p_system='turns_and_cloud' and exists(
      select 1 from atum_private.agent_home_placements h
      left join atum_private.agent_home_tombstones t using(home_id)
      where h.owner_principal=r.principal and (h.state<>'erased' or t.status is distinct from 'complete')
    ) then raise exception 'account_deletion_personal_home_unverified' using errcode='PT409';end if;
    if p_system='apps_and_agents' and (
      exists(select 1 from atum_private.company_memberships where member=r.principal and state in ('active','invited','revoking'))
      or exists(select 1 from atum_private.matrix_group_room_policies where owner=r.principal)
    ) then raise exception 'account_deletion_shared_departure_unverified' using errcode='PT409';end if;
    if not exists(select 1 from atum_private.account_deletion_scopes c where c.request=p_request
        and c.shutdown_verified_at is not null
        and c.shutdown_bindings=atum_private.account_deletion_runtime_bindings(p_request)
        and (p_system='turns_and_cloud' or c.retired_at is not null))
      or exists(select 1 from atum_private.cloud_enrollments where owner=r.principal and state<>'revoked')
      or exists(select 1 from atum.matrix_executors where owner=r.principal and state<>'revoked') then
      raise exception 'account_deletion_shutdown_unverified' using errcode='PT409';
    end if;
  end if;
  if p_system='apple_and_google' and v_to='done' then
    if exists(select 1 from atum_private.google_connections where owner=r.principal and refresh_ciphertext is not null)
     or not exists(select 1 from atum_private.account_deletion_apple_revocation
       where request=r.id and encrypted_token is null and outcome=p_note
         and (outcome not in ('apple_no_code','apple_not_linked') or not r.apple_code_presented)) then
      raise exception 'account_deletion_provider_revocation_unverified' using errcode='PT409';
    end if;
    if p_note='apple_not_linked' and to_regclass('atum_private.apple_account_tokens') is not null then
      if exists(select 1 from atum_private.apple_account_tokens
        where owner=r.principal and tombstoned_at is null) then
        raise exception 'account_deletion_provider_revocation_unverified' using errcode='PT409';
      end if;
    end if;
  end if;
  if p_system='commerce' and v_to='done' and (p_note is distinct from 'commerce_empty_verified'
    or (ledger._balances(r.principal)->>'available')::bigint<>0
    or jsonb_array_length(atum_private.account_deletion_blockers(r.principal))<>0
    or exists(select 1 from ledger.holds where principal=r.principal and state='open')) then
    -- TODO(D4): replace the empty-account proof with the commerce closeout receipt.
    raise exception 'account_deletion_commerce_d4_required' using errcode='PT409';
  end if;
  if p_system='storage' and v_to='done' then
    perform atum_private.account_deletion_assert_storage_empty(r.principal,
      coalesce((select legacy_user from atum_private.account_deletion_scopes where request=r.id),
       (select (scope->>'legacyAuthId')::uuid from atum_private.account_deletion_external_readback_scope
        where request=r.id and system='storage')));
  end if;
  if p_system='drive' and v_to='done' and exists(
    select 1 from atum_private.drive_mappings where principal=r.principal and state<>'deleted') then
    raise exception 'account_deletion_drive_tombstone_required' using errcode='PT409';
  end if;
  if p_system='principal' and v_to='done' then
    if r.state='completed' then
      select (scope->>'legacyAuthId')::uuid into v_replay_legacy
        from atum_private.account_deletion_external_readback_scope
        where request=r.id and system='storage' and scope ? 'legacyAuthId';
      if not found then raise exception 'account_deletion_external_scope_denied' using errcode='PT409';end if;
      perform atum_private.account_deletion_assert_storage_empty(r.principal,v_replay_legacy);
    else
      perform atum_private.account_deletion_erase_principal(r.id,r.principal,p_operator);
    end if;
  end if;
  update atum_private.account_deletion_steps set state=v_to,updated_at=clock_timestamp(),
      attempts=attempts+case when v_to='running' and p_event in ('start','retry_with_backoff') then 1 else 0 end
    where request=r.id and system=p_system;
  insert into atum_private.account_deletion_events(request,system,event,from_state,to_state,operator,note)
    values(r.id,p_system,p_event,s.state,v_to,p_operator,p_note);
  if r.external_replay_pending and not exists(select 1 from atum_private.account_deletion_steps
    where request=r.id and state<>'done') then
    update atum_private.account_deletion_requests set external_replay_pending=false where id=r.id;
  end if;
  if r.state<>'completed' and not exists(select 1 from atum_private.account_deletion_steps where request=r.id and state<>'done') then
    update atum_private.account_deletion_requests set state='completed',completed_at=clock_timestamp(),
      recovery_bearer_hash=encode(extensions.gen_random_bytes(32),'hex'),
      body_digest=encode(extensions.gen_random_bytes(32),'hex'),idempotency_key=gen_random_uuid()::text
      where id=r.id;
    update atum.principals set state='deleted' where id=r.principal;
    insert into atum_private.account_deletion_events(request,event,from_state,to_state,operator)
      values(r.id,'completed','in_progress','completed',p_operator);
  end if;
  return v_to;
end $$;

-- Explicit operator boundary for every new helper, including trigger functions.
do $$ declare f regprocedure;begin
 for f in select oid::regprocedure from pg_proc where pronamespace='atum_private'::regnamespace
 and proname in ('account_deletion_operator_step','account_deletion_valid_operator',
 'account_deletion_external_request','account_deletion_storage_scope','account_deletion_assert_storage_empty','account_deletion_drive_fence',
 'account_deletion_operator_external_scope','account_deletion_operator_drive_tombstone','account_deletion_operator_google',
 'account_deletion_legacy_binding_writer','account_deletion_check_legacy_link','account_deletion_require_legacy',
 'account_deletion_attest_legacy','account_deletion_operator_legacy','account_deletion_erase_legacy','account_deletion_identity_digest',
 'account_deletion_identity_fence','account_deletion_runtime_write_guard','account_deletion_operator_group','account_deletion_contact_guard','account_deletion_fence_contact_invitations',
 'account_deletion_hold_guard','account_deletion_operator_company','account_deletion_operator_authorize_cos',
 'account_deletion_prune_billing','account_deletion_capture','account_deletion_validate','account_deletion_erasing',
 'account_deletion_runtime_bindings','account_deletion_operator_prepare','account_deletion_operator_shutdown',
 'account_deletion_operator_home_erase','account_deletion_operator_retire','account_deletion_erase_principal','account_deletion_erase_principal_identity') loop
 execute format('revoke all on function %s from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress',f);
 end loop;
end $$;

grant execute on function atum_private.account_deletion_attest_legacy(uuid,uuid,uuid,uuid,text)
 to account_deletion_verifier;
grant execute on function atum_private.account_deletion_operator_queue(),
 atum_private.account_deletion_operator_step(uuid,text,text,text,text),
 atum_private.account_deletion_operator_legacy(uuid,text,uuid,uuid),
 atum_private.account_deletion_operator_prepare(uuid,text),
 atum_private.account_deletion_operator_shutdown(uuid,text,jsonb,jsonb),
 atum_private.account_deletion_operator_home_erase(uuid,text,uuid,jsonb),
 atum_private.account_deletion_operator_retire(uuid,text),
 atum_private.account_deletion_operator_company(uuid,text),
 atum_private.account_deletion_operator_group(uuid,text,text,uuid,boolean),
 atum_private.account_deletion_operator_authorize_cos(uuid,text,uuid,text),
 atum_private.account_deletion_runtime_bindings(uuid),
 atum_private.account_deletion_prune_billing()
 to account_deletion_operator;
commit;
