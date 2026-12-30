-- Drive identity authority (G8-03/G8-26).  This extends the Matrix principal
-- authority: an OpenCloud account is permanently bound to the already-resolved
-- human MAS issuer/subject.  It is not a second login or a client-writable
-- profile.  Graph provisioning and ingress use only the narrow service RPCs.
begin;

-- The public ingress holds only a short-lived JWT for this NOLOGIN role,
-- never the service_role credential used by the private provisioner.
-- Roles are cluster-wide. A second canonical replay into another database may
-- encounter this role even though none of that database's Drive DDL exists.
do $$
begin
  if not exists (select 1 from pg_roles where rolname = 'atum_drive_ingress') then
    create role atum_drive_ingress nologin noinherit;
  elsif exists (select 1 from pg_roles where rolname = 'atum_drive_ingress'
      and (rolcanlogin or rolinherit or rolsuper or rolbypassrls or rolcreaterole or rolcreatedb or rolreplication))
      or exists (select 1 from pg_auth_members m join pg_roles r on r.oid = m.member
        where r.rolname = 'atum_drive_ingress') then
    raise exception 'unsafe_existing_drive_ingress_role';
  end if;
end;
$$;
grant usage on schema atum to atum_drive_ingress;
grant atum_drive_ingress to authenticator;
-- Trigger execution never requires callers to hold EXECUTE on the trigger
-- function. Remove inherited PUBLIC grants so this role has exactly one RPC.
revoke execute on function atum.desktop_attachments_change_trigger(),
  atum.desktop_messages_change_trigger(),atum.desktop_reactions_change_trigger(),
  atum.set_updated_at(),atum.validate_message_references() from public;

create table atum_private.drive_mappings (
  principal uuid primary key references atum.principals(id) on delete restrict,
  issuer text not null check (length(issuer) between 9 and 2048 and issuer ~ '^https://'),
  subject text not null check (subject ~ '^[0-9A-HJKMNP-TV-Z]{26}$'),
  -- This is deliberately opaque service state.  It gives downstream private
  -- storage a stable key without making an OpenCloud Graph identifier a client
  -- identity or allowing a mapping to be reconstructed from a handle/email.
  storage_identity uuid not null default gen_random_uuid() unique,
  username text generated always as (subject) stored,
  opencloud_user_id text,
  personal_space_id text,
  state text not null default 'provisioning'
    check (state in ('provisioning','active','suspended','deleting','deleted')),
  provisioned_at timestamptz,
  updated_at timestamptz not null default clock_timestamp(),
  unique (issuer, subject),
  unique (opencloud_user_id),
  -- A pending mapping has not published any external identity.  Once Graph has
  -- published the account, suspension and the deletion tombstone retain the
  -- exact IDs: changing or clearing either would turn a restored/deleted
  -- account into a different storage owner.
  check (
    (state = 'provisioning' and opencloud_user_id is null and personal_space_id is null)
    or (state in ('active','suspended','deleting','deleted')
      and opencloud_user_id is not null and personal_space_id is not null)
  ),
  check (opencloud_user_id is null or opencloud_user_id ~ '^[A-Za-z0-9-]{1,255}$'),
  check (personal_space_id is null or (length(personal_space_id) between 1 and 512
    and personal_space_id ~ '^[!-~]+$'))
);
create index drive_mappings_subject_idx on atum_private.drive_mappings (issuer, subject);

-- Graph mutations cannot be part of the bearer-token request.  This private
-- outbox leaves an auditable, leasable instruction for the trusted provisioner
-- while the public account route can accurately return `provisioning`.
create table atum_private.drive_provision_outbox (
  id uuid primary key default gen_random_uuid(),
  principal uuid not null references atum_private.drive_mappings(principal) on delete restrict,
  action text not null check (action in ('provision','suspend','restore')),
  created_at timestamptz not null default clock_timestamp(),
  attempts integer not null default 0 check (attempts >= 0),
  next_attempt_at timestamptz not null default clock_timestamp(),
  leased_at timestamptz,
  lease_token uuid,
  lease_expires_at timestamptz,
  completed_at timestamptz,
  blocked_reason text,
  last_error_code text,
  check ((lease_token is null) = (lease_expires_at is null))
);
create index drive_provision_outbox_pending_idx on atum_private.drive_provision_outbox
  (next_attempt_at, id) where completed_at is null and blocked_reason is null;

alter table atum_private.drive_provision_outbox enable row level security;
revoke all on atum_private.drive_provision_outbox from public, anon, authenticated, service_role;

alter table atum_private.drive_mappings enable row level security;
revoke all on atum_private.drive_mappings from public, anon, authenticated, service_role;

-- The one service-only entry point that turns a verified MAS subject into a
-- pending Drive mapping.  It deliberately never calls matrix_resolve_principal:
-- ingress/provisioning must not mint a human identity merely because a bearer
-- token made it this far.
create function atum.drive_mapping_provision_begin(p_issuer text, p_subject text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_principal uuid; v_mapping atum_private.drive_mappings;
begin
  if p_issuer is null or length(p_issuer) not between 9 and 2048 or p_issuer !~ '^https://'
    or p_subject is null or p_subject !~ '^[0-9A-HJKMNP-TV-Z]{26}$' then
    raise exception 'matrix_invalid';
  end if;
  perform pg_advisory_xact_lock(hashtextextended(jsonb_build_array(p_issuer,p_subject)::text,160));
  select i.principal into v_principal
    from atum.principal_identities i join atum.principals p on p.id=i.principal
    where i.issuer=p_issuer and i.subject=p_subject and p.kind='human' and p.state='active'
      and not exists (select 1 from atum.matrix_agents a where a.issuer=p_issuer and a.mas_user=p_subject)
    for share of p;
  if v_principal is null then raise exception 'matrix_denied'; end if;

  select * into v_mapping from atum_private.drive_mappings where principal=v_principal for update;
  if not found then
    insert into atum_private.drive_mappings(principal,issuer,subject)
      values(v_principal,p_issuer,p_subject) returning * into v_mapping;
    insert into atum_private.drive_provision_outbox(principal,action) values(v_principal,'provision');
  elsif v_mapping.issuer<>p_issuer or v_mapping.subject<>p_subject then
    raise exception 'matrix_conflict';
  elsif v_mapping.state in ('deleting','deleted') then
    raise exception 'matrix_denied';
  end if;
  return jsonb_build_object('principal',v_mapping.principal,'issuer',v_mapping.issuer,
    'subject',v_mapping.subject,'username',v_mapping.username,'storageIdentity',v_mapping.storage_identity,
    'state',v_mapping.state);
end $$;

-- The provisioner reads and leases its work exclusively through these narrow
-- RPCs. Only one live Graph lease per principal is allowed. Pinned upstream
-- operations are reconciled by the worker before an event is completed.
create function atum.drive_provision_claim() returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_event atum_private.drive_provision_outbox; v_mapping atum_private.drive_mappings;
  v_principal atum.principals;
begin
  select * into v_event from atum_private.drive_provision_outbox
    where completed_at is null and blocked_reason is null and next_attempt_at <= clock_timestamp()
      and (lease_expires_at is null or lease_expires_at <= clock_timestamp())
    order by created_at,id for update skip locked limit 1;
  if not found then return null; end if;
  if not pg_try_advisory_xact_lock(hashtextextended(v_event.principal::text,1601))
    then return null; end if;
  if exists(select 1 from atum_private.drive_provision_outbox
    where principal=v_event.principal and id<>v_event.id and completed_at is null
      and lease_expires_at>clock_timestamp()) then return null; end if;
  update atum_private.drive_provision_outbox set lease_token=gen_random_uuid(),leased_at=clock_timestamp(),
      -- Exceeds the worker's bounded cumulative Graph/CS3/RPC deadlines.
      lease_expires_at=clock_timestamp()+interval '180 seconds',attempts=attempts+1
    where id=v_event.id returning * into v_event;
  select * into v_mapping from atum_private.drive_mappings where principal=v_event.principal;
  select * into v_principal from atum.principals where id=v_event.principal;
  return jsonb_build_object('id',v_event.id,'leaseToken',v_event.lease_token,'action',v_event.action,
    'principalKind',v_principal.kind,'principalState',v_principal.state,
    'principal',v_mapping.principal,'issuer',v_mapping.issuer,'subject',v_mapping.subject,
    'username',v_mapping.username,'storageIdentity',v_mapping.storage_identity,'mappingState',v_mapping.state,
    'opencloudUserId',v_mapping.opencloud_user_id,'personalSpaceId',v_mapping.personal_space_id);
end $$;

-- Re-read the live principal immediately before each private Graph/CS3 call.
-- A claim snapshot cannot authorize later calls after suspension or lease loss.
create function atum.drive_provision_guard(p_id uuid, p_lease_token uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_event atum_private.drive_provision_outbox; v_principal atum.principals;
  v_mapping atum_private.drive_mappings;
begin
  select * into v_event from atum_private.drive_provision_outbox
    where id=p_id and lease_token=p_lease_token and completed_at is null
      and blocked_reason is null and lease_expires_at>clock_timestamp()+interval '30 seconds';
  if not found then return null; end if;
  select * into v_principal from atum.principals where id=v_event.principal for share;
  select * into v_mapping from atum_private.drive_mappings where principal=v_event.principal;
  return jsonb_build_object('principalKind',v_principal.kind,'principalState',v_principal.state,
    'boundAsAgent',exists(select 1 from atum.matrix_agents a where a.issuer=v_mapping.issuer and a.mas_user=v_mapping.subject),
    'mappingState',v_mapping.state,'issuer',v_mapping.issuer,'subject',v_mapping.subject,
    'username',v_mapping.username,'opencloudUserId',v_mapping.opencloud_user_id,
    'personalSpaceId',v_mapping.personal_space_id);
end $$;

create function atum.drive_provision_settle(
  p_id uuid, p_lease_token uuid, p_result text, p_error_code text default null
) returns boolean
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_event atum_private.drive_provision_outbox;
begin
  if p_result not in ('complete','retry','blocked') or p_id is null or p_lease_token is null
    or (p_error_code is not null and (length(p_error_code) not between 1 and 128 or p_error_code !~ '^[a-z0-9_]+$'))
    then raise exception 'matrix_invalid'; end if;
  select * into v_event from atum_private.drive_provision_outbox where id=p_id for update;
  if not found or v_event.lease_token is distinct from p_lease_token or v_event.lease_expires_at <= clock_timestamp()
    then return false; end if;
  if p_result='complete' then
    update atum_private.drive_provision_outbox set completed_at=clock_timestamp(),lease_token=null,lease_expires_at=null,
      last_error_code=null where id=p_id;
  elsif p_result='blocked' then
    update atum_private.drive_provision_outbox set blocked_reason=coalesce(p_error_code,'upstream_operation_unverified'),
      lease_token=null,lease_expires_at=null,last_error_code=coalesce(p_error_code,'upstream_operation_unverified') where id=p_id;
  else
    update atum_private.drive_provision_outbox set lease_token=null,lease_expires_at=null,
      next_attempt_at=clock_timestamp()+least(interval '1 hour', interval '5 seconds' * power(2,least(attempts,9))),
      last_error_code=coalesce(p_error_code,'graph_unavailable') where id=p_id;
  end if;
  return true;
end $$;

-- Only the trusted Graph provisioner may publish an OpenCloud user/space.  A
-- retry is harmless only if it names exactly the same opaque external IDs.
create function atum.drive_mapping_provision_finish(
  p_principal uuid, p_opencloud_user_id text, p_personal_space_id text
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_mapping atum_private.drive_mappings; v_active boolean;
begin
  if p_principal is null or p_opencloud_user_id is null or p_opencloud_user_id !~ '^[A-Za-z0-9-]{1,255}$'
    or p_personal_space_id is null or length(p_personal_space_id) not between 1 and 512
    or p_personal_space_id !~ '^[!-~]+$' then raise exception 'matrix_invalid'; end if;
  select * into v_mapping from atum_private.drive_mappings where principal=p_principal for update;
  if not found or v_mapping.state in ('deleting','deleted') then raise exception 'matrix_denied'; end if;
  if v_mapping.state='active' then
    if v_mapping.opencloud_user_id<>p_opencloud_user_id or v_mapping.personal_space_id<>p_personal_space_id
      then raise exception 'matrix_conflict'; end if;
    return jsonb_build_object('state','active','principal',v_mapping.principal,
      'opencloudUserId',v_mapping.opencloud_user_id,'personalSpaceId',v_mapping.personal_space_id);
  end if;
  select state='active' into v_active from atum.principals where id=p_principal and kind='human' for share;
  if not coalesce(v_active,false) then
    -- Suspension during a provider call never publishes a usable mapping.  The
    -- caller reconciles the external Graph result through the durable pending row.
    return jsonb_build_object('state',v_mapping.state,'principal',v_mapping.principal);
  end if;
  if v_mapping.state <> 'provisioning' then raise exception 'matrix_denied'; end if;
  update atum_private.drive_mappings set opencloud_user_id=p_opencloud_user_id,
    personal_space_id=p_personal_space_id,state='active',provisioned_at=clock_timestamp(),updated_at=clock_timestamp()
    where principal=p_principal returning * into v_mapping;
  return jsonb_build_object('state',v_mapping.state,'principal',v_mapping.principal,
    'opencloudUserId',v_mapping.opencloud_user_id,'personalSpaceId',v_mapping.personal_space_id);
end $$;

-- A service-only record read for the Graph worker and owner-route composition.
-- It returns no token or machine credential, and never derives a mapping.
create function atum.drive_mapping_read(p_issuer text, p_subject text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_mapping atum_private.drive_mappings;
begin
  if p_issuer is null or p_subject is null then raise exception 'matrix_invalid'; end if;
  select * into v_mapping from atum_private.drive_mappings
    where issuer=p_issuer and subject=p_subject;
  if not found then raise exception 'matrix_denied'; end if;
  return jsonb_strip_nulls(jsonb_build_object('principal',v_mapping.principal,'issuer',v_mapping.issuer,
    'subject',v_mapping.subject,'username',v_mapping.username,'storageIdentity',v_mapping.storage_identity,
    'opencloudUserId',v_mapping.opencloud_user_id,'personalSpaceId',v_mapping.personal_space_id,
    'state',v_mapping.state));
end $$;

-- The ingress invokes this after *every* live MAS introspection.  It contains
-- the subject-to-principal and mapping checks in one SQL read, so a route cannot
-- accidentally treat an agent/app MAS subject or an unprovisioned human as a
-- Drive account.  This function has no positive cache and never creates rows.
create function atum.drive_ingress_subject_check(p_issuer text, p_subject text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_principal atum.principals; v_mapping atum_private.drive_mappings; v_bound boolean;
begin
  if p_issuer is null or length(p_issuer) not between 9 and 2048 or p_issuer !~ '^https://'
    or p_subject is null or p_subject !~ '^[0-9A-HJKMNP-TV-Z]{26}$' then raise exception 'matrix_invalid'; end if;
  select p.* into v_principal from atum.principal_identities i join atum.principals p on p.id=i.principal
    where i.issuer=p_issuer and i.subject=p_subject for share of p;
  select exists(select 1 from atum.matrix_agents a where a.issuer=p_issuer and a.mas_user=p_subject) into v_bound;
  if v_principal.id is null then
    return jsonb_build_object('known',false,'boundAsAgent',v_bound);
  end if;
  select * into v_mapping from atum_private.drive_mappings where principal=v_principal.id;
  return jsonb_build_object('known',true,'principal',v_principal.id,'kind',v_principal.kind,
    'state',v_principal.state,'boundAsAgent',v_bound,'mappingState',coalesce(v_mapping.state,'absent'),
    'personalSpaceId',v_mapping.personal_space_id);
end $$;

-- Principal state is the authoritative immediate fence.  External OpenCloud
-- disable/restore is deliberately out-of-transaction; the ingress observes this
-- mapping state first, so a delayed Graph delivery never authorizes a request.
create function atum_private.fence_drive_mapping_principal_state() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  if new.state='suspended' then
    update atum_private.drive_mappings set state='suspended',updated_at=clock_timestamp()
      where principal=new.id and state='active';
    insert into atum_private.drive_provision_outbox(principal,action)
      select principal,'suspend' from atum_private.drive_mappings where principal=new.id and state='suspended';
  elsif old.state='suspended' and new.state='active' then
    update atum_private.drive_mappings set state='active',updated_at=clock_timestamp()
      where principal=new.id and state='suspended';
    insert into atum_private.drive_provision_outbox(principal,action)
      select principal,'restore' from atum_private.drive_mappings where principal=new.id and state='active';
  end if;
  return new;
end $$;
create trigger principals_drive_mapping_state after update of state on atum.principals
  for each row when (old.state is distinct from new.state)
execute function atum_private.fence_drive_mapping_principal_state();

-- There is no caller-controlled remap path.  An external identifier can be
-- published once, from the pending state, then the immutable owner tuple is
-- retained through suspension and the deletion tombstone.
create function atum_private.fence_drive_mapping_immutable() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  if new.principal is distinct from old.principal or new.issuer is distinct from old.issuer
    or new.subject is distinct from old.subject or new.storage_identity is distinct from old.storage_identity
    then raise exception 'matrix_conflict'; end if;
  -- Generated columns are computed after BEFORE triggers. `username` is
  -- derived solely from the immutable subject, so it needs no separate write
  -- comparison here.
  if old.state='provisioning' and old.opencloud_user_id is null and old.personal_space_id is null
    and new.state='active' and new.opencloud_user_id is not null and new.personal_space_id is not null then
    return new;
  end if;
  if old.opencloud_user_id is not null and new.opencloud_user_id is distinct from old.opencloud_user_id
    or old.personal_space_id is not null and new.personal_space_id is distinct from old.personal_space_id
    then raise exception 'matrix_conflict'; end if;
  if old.state <> 'provisioning' and (new.opencloud_user_id is distinct from old.opencloud_user_id
    or new.personal_space_id is distinct from old.personal_space_id) then raise exception 'matrix_conflict'; end if;
  if old.state='provisioning' and (new.opencloud_user_id is distinct from old.opencloud_user_id
    or new.personal_space_id is distinct from old.personal_space_id)
    and not (new.state='active' and new.opencloud_user_id is not null and new.personal_space_id is not null)
    then raise exception 'matrix_conflict'; end if;
  return new;
end $$;
create trigger drive_mappings_immutable before update on atum_private.drive_mappings
  for each row execute function atum_private.fence_drive_mapping_immutable();

revoke all on function atum_private.fence_drive_mapping_principal_state() from public, anon, authenticated, service_role;
revoke all on function atum_private.fence_drive_mapping_immutable() from public, anon, authenticated, service_role;
revoke all on function atum.drive_mapping_provision_begin(text,text),
  atum.drive_mapping_provision_finish(uuid,text,text),atum.drive_mapping_read(text,text),
  atum.drive_ingress_subject_check(text,text),atum.drive_provision_claim(),
  atum.drive_provision_guard(uuid,uuid),
  atum.drive_provision_settle(uuid,uuid,text,text) from public, anon, authenticated;
grant execute on function atum.drive_mapping_provision_begin(text,text),
  atum.drive_mapping_provision_finish(uuid,text,text),atum.drive_mapping_read(text,text),
  atum.drive_ingress_subject_check(text,text),atum.drive_provision_claim(),
  atum.drive_provision_guard(uuid,uuid),
  atum.drive_provision_settle(uuid,uuid,text,text) to service_role;
grant execute on function atum.drive_ingress_subject_check(text,text) to atum_drive_ingress;

commit;
