-- Wave W1 (Migration C / 0640): Track 1A Contact Auto-Connect on Invitation Acceptance.
-- Plan: plan-contacts-discovery-and-reachability-v1-20261213.md (§2.1, §4.1–§4.5, §10.3, §12, §18; Astra R3 SHIP).
--
-- Two-layer design (§4.5, §12):
--   Data layer (preserved across standard down -> re-up so invite-origin provenance & removal
--   markers never revert to 'manual' or lose never-resurrect evidence):
--     - atum_private.personal_contacts.origin ('manual' | 'invite', default 'manual')
--     - widened atum_private.personal_contacts.updated_via check ('desktop' | 'ios' | 'server')
--     - recreated atum_private.contacts_guard_update() fencing origin (only invite -> manual
--       and only from atum.contact_keep)
--     - atum_private.personal_contact_removals (owner, subject, removed_at) + RLS + empty grants
--     - AFTER DELETE trigger recording owner-direction removals & AFTER INSERT (origin = 'manual')
--       trigger clearing the marker on explicit manual save
--     - replaced atum_private.contacts_erase_principal(uuid) deleting removal markers after
--       deleting contacts (under sorted book locks, never creating deleted owners' books)
--   Behavior layer (dropped by standard down; re-installed cleanly on re-up):
--     - atum_private.contacts_auto_add_pair(uuid, uuid)
--     - atum.contact_invitation_peek(uuid, text)
--     - atum.contact_invitation_accept_connect(uuid, text, boolean, text)
--     - atum.contact_keep(uuid, uuid, bigint, text)
--
-- Rollbacks:
--   Standard (behavior-only): supabase/rollbacks/0640_contact_auto_connect_on_invite_v1.down.sql
--   Data drop (provenance):   supabase/rollbacks/0640_contact_auto_connect_on_invite_v1.data-drop.sql
begin;
set local lock_timeout = '5s';

-- ── 1. Predecessor & re-apply guard ──────────────────────────────────────────

do $guard$
declare
  v_has_origin boolean;
  v_has_removals boolean;
  v_guard_md5 text;
  v_erase_md5 text;
  c_0635_guard_md5 constant text := 'd51603e679f5726e928f1dca095680e5';
  c_0635_erase_md5 constant text := '742d66781784f912c83e0ca71373f740';
  c_0640_guard_md5 constant text := '1acb2bef52f3d68a4d8439229d68855e';
  c_0640_erase_md5 constant text := '07c7357ace3abab1c1ce7bbcfa1b8415';
begin
  if to_regclass('atum_private.personal_contacts') is null
     or to_regclass('atum_private.personal_contact_books') is null
     or to_regclass('atum_private.contact_invitations') is null
     or to_regprocedure('atum.contact_invitation_accept(uuid,text)') is null then
    raise exception '0640 predecessor missing';
  end if;

  if to_regprocedure('atum.contact_invitation_peek(uuid,text)') is not null
     or to_regprocedure('atum.contact_invitation_accept_connect(uuid,text,boolean,text)') is not null
     or to_regprocedure('atum.contact_keep(uuid,uuid,bigint,text)') is not null
     or to_regprocedure('atum_private.contacts_auto_add_pair(uuid,uuid)') is not null then
    raise exception '0640 behavior already installed';
  end if;

  select exists (
    select 1
      from pg_catalog.pg_attribute
     where attrelid = 'atum_private.personal_contacts'::regclass
       and attname = 'origin'
       and not attisdropped
  ) into v_has_origin;

  v_has_removals := to_regclass('atum_private.personal_contact_removals') is not null;

  select md5(prosrc) into v_guard_md5
    from pg_catalog.pg_proc
   where oid = to_regprocedure('atum_private.contacts_guard_update()');

  select md5(prosrc) into v_erase_md5
    from pg_catalog.pg_proc
   where oid = to_regprocedure('atum_private.contacts_erase_principal(uuid)');

  if not v_has_origin and not v_has_removals then
    -- Fresh install atop 0635.
    if v_guard_md5 is distinct from c_0635_guard_md5 then
      raise exception '0640 predecessor drift on atum_private.contacts_guard_update() (expected %, got %)',
        c_0635_guard_md5, coalesce(v_guard_md5, '<missing>');
    end if;
    if v_erase_md5 is distinct from c_0635_erase_md5 then
      raise exception '0640 predecessor drift on atum_private.contacts_erase_principal(uuid) (expected %, got %)',
        c_0635_erase_md5, coalesce(v_erase_md5, '<missing>');
    end if;
  elsif v_has_origin and v_has_removals then
    -- Re-apply after standard behavior-only down (provenance layer intact).
    if v_guard_md5 is distinct from c_0640_guard_md5 then
      raise exception '0640 re-apply drift on atum_private.contacts_guard_update() (expected %, got %)',
        c_0640_guard_md5, coalesce(v_guard_md5, '<missing>');
    end if;
    if v_erase_md5 is distinct from c_0640_erase_md5 then
      raise exception '0640 re-apply drift on atum_private.contacts_erase_principal(uuid) (expected %, got %)',
        c_0640_erase_md5, coalesce(v_erase_md5, '<missing>');
    end if;
  else
    raise exception '0640 partial data layer drift (origin=%, removals=%)', v_has_origin, v_has_removals;
  end if;
end $guard$;

-- ── 2. Data layer (idempotent across standard down -> re-up) ─────────────────

alter table atum_private.personal_contacts
  add column if not exists origin text not null default 'manual';

do $constraints$
begin
  if not exists (
    select 1
      from pg_catalog.pg_constraint
     where conrelid = 'atum_private.personal_contacts'::regclass
       and conname = 'personal_contacts_origin_check'
  ) then
    alter table atum_private.personal_contacts
      add constraint personal_contacts_origin_check
      check (origin in ('manual', 'invite'));
  end if;

  if not exists (
    select 1
      from pg_catalog.pg_constraint
     where conrelid = 'atum_private.personal_contacts'::regclass
       and conname = 'personal_contacts_updated_via_check'
       and pg_get_constraintdef(oid) like '%server%'
  ) then
    alter table atum_private.personal_contacts
      drop constraint if exists personal_contacts_updated_via_check;
    alter table atum_private.personal_contacts
      add constraint personal_contacts_updated_via_check
      check (updated_via in ('desktop', 'ios', 'server'));
  end if;
end $constraints$;

create table if not exists atum_private.personal_contact_removals (
  owner uuid not null references atum.principals(id) on delete cascade,
  subject uuid not null references atum.principals(id) on delete cascade,
  removed_at timestamptz not null default clock_timestamp(),
  primary key (owner, subject),
  check (owner <> subject)
);

create index if not exists personal_contact_removals_subject_idx
  on atum_private.personal_contact_removals(subject);

alter table atum_private.personal_contact_removals enable row level security;
revoke all on atum_private.personal_contact_removals
  from public, anon, authenticated, service_role;

-- Recreated server-owned column guard: origin is immutable except invite -> manual from contact_keep.
create or replace function atum_private.contacts_guard_update() returns trigger
language plpgsql set search_path = pg_catalog, pg_temp as $$
begin
  if new.id is distinct from old.id
     or new.owner is distinct from old.owner
     or new.subject is distinct from old.subject
     or new.created_at is distinct from old.created_at then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;
  if new.origin is distinct from old.origin then
    if old.origin <> 'invite'
       or new.origin <> 'manual'
       or current_setting('atum.contact_origin_writer', true) is distinct from 'contact_keep' then
      raise exception 'matrix_invalid' using errcode = '22023';
    end if;
  end if;
  if old.revision >= 9007199254740991 then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;
  new.revision := old.revision + 1;
  new.updated_at := clock_timestamp();
  return new;
end $$;

-- Owner-direction removal marker triggers (§4.3).
create or replace function atum_private.contacts_record_removal() returns trigger
language plpgsql set search_path = pg_catalog, pg_temp as $$
begin
  insert into atum_private.personal_contact_removals (owner, subject, removed_at)
  values (old.owner, old.subject, clock_timestamp())
  on conflict (owner, subject) do update
    set removed_at = excluded.removed_at;
  return old;
end $$;

create or replace trigger personal_contacts_record_removal
  after delete on atum_private.personal_contacts
  for each row execute function atum_private.contacts_record_removal();

create or replace function atum_private.contacts_clear_removal_on_manual_save() returns trigger
language plpgsql set search_path = pg_catalog, pg_temp as $$
begin
  delete from atum_private.personal_contact_removals
  where owner = new.owner and subject = new.subject;
  return new;
end $$;

create or replace trigger personal_contacts_clear_removal_on_manual
  after insert on atum_private.personal_contacts
  for each row when (new.origin = 'manual')
  execute function atum_private.contacts_clear_removal_on_manual_save();

-- S10 erasure replacement: locks affected existing books in owner-id order, deletes contacts
-- (whose AFTER DELETE trigger writes markers), then explicitly deletes all removal markers
-- where owner = p_principal or subject = p_principal (since principals stay as deleted rows).
create or replace function atum_private.contacts_erase_principal(p_principal uuid) returns void
language plpgsql set search_path = pg_catalog, pg_temp as $$
declare
  v_owners uuid[];
  v_bumped uuid[];
begin
  if p_principal is null then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  -- Global lock order (§4.3): no principal lock; lock ONLY existing books FOR UPDATE in
  -- owner-id order (never INSERT books during erasure so concurrent dual-S10 erasures
  -- cannot recreate a deleted owner's book), then delete contacts, markers, and bump surviving books.
  select array_agg(o order by o) into v_owners
  from (
    select p_principal as o
    union
    select c.owner as o from atum_private.personal_contacts c where c.subject = p_principal
    union
    select r.owner as o from atum_private.personal_contact_removals r where r.subject = p_principal
  ) affected;

  perform 1
  from atum_private.personal_contact_books
  where owner = any(v_owners)
  order by owner
  for update;

  with deleted as (
    delete from atum_private.personal_contacts
    where owner = p_principal or subject = p_principal
    returning owner
  )
  select array_agg(distinct owner order by owner) into v_bumped
  from deleted
  where owner <> p_principal;

  delete from atum_private.personal_contact_removals
  where owner = p_principal or subject = p_principal;

  if v_bumped is not null and array_length(v_bumped, 1) > 0 then
    update atum_private.personal_contact_books
    set revision = revision + 1
    where owner = any(v_bumped);
  end if;

  delete from atum_private.personal_contact_books where owner = p_principal;
  delete from atum.rate_limits where bucket like 'contacts:' || p_principal::text || ':%';
end $$;

-- ── 3. Behavior layer (dropped by standard down) ─────────────────────────────

-- Auto-add both directions under sorted principal (share nowait) & book (update) locks.
-- Skips any direction with a removal marker, an existing contact, a subject failing the
-- active human + MAS identity join, or a book already at the 500 cap. Never charges rate buckets.
create function atum_private.contacts_auto_add_pair(p_a uuid, p_b uuid) returns void
language plpgsql set search_path = pg_catalog, pg_temp as $$
declare
  v_first uuid;
  v_second uuid;
  v_pair record;
  v_book_rev bigint;
  v_count bigint;
begin
  if p_a is null or p_b is null or p_a = p_b then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  v_first := least(p_a, p_b);
  v_second := greatest(p_a, p_b);

  -- Lock order (§4.3): principals (share, nowait, ascending id) -> books (update, ascending owner)
  -- -> contacts -> markers.
  perform 1
  from atum.principals
  where id in (v_first, v_second)
  order by id
  for share nowait;

  if (
    select count(*)
    from atum.principals
    where id in (v_first, v_second)
      and kind = 'human'
      and state = 'active'
  ) <> 2 then
    return;
  end if;

  insert into atum_private.personal_contact_books (owner, revision)
  values (v_first, 0), (v_second, 0)
  on conflict (owner) do nothing;

  perform 1
  from atum_private.personal_contact_books
  where owner in (v_first, v_second)
  order by owner
  for update;

  for v_pair in
    select v_first as owner_id, v_second as subject_id
    union all
    select v_second as owner_id, v_first as subject_id
  loop
    if exists (
      select 1
      from atum_private.personal_contact_removals r
      where r.owner = v_pair.owner_id and r.subject = v_pair.subject_id
    ) then
      continue;
    end if;

    if exists (
      select 1
      from atum_private.personal_contacts c
      where c.owner = v_pair.owner_id and c.subject = v_pair.subject_id
    ) then
      continue;
    end if;

    if not exists (
      select 1
      from atum.principals p
      join atum_private.human_matrix_users u on u.principal = p.id
      join atum.principal_identities i
        on i.principal = u.principal and i.issuer = u.issuer and i.subject = u.mas_user
      where p.id = v_pair.subject_id
        and p.kind = 'human'
        and p.state = 'active'
    ) then
      continue;
    end if;

    select count(*) into v_count
    from atum_private.personal_contacts
    where owner = v_pair.owner_id;
    if v_count >= 500 then
      continue;
    end if;

    select revision into strict v_book_rev
    from atum_private.personal_contact_books
    where owner = v_pair.owner_id;
    if v_book_rev >= 9007199254740991 then
      continue;
    end if;

    insert into atum_private.personal_contacts (
      owner, subject, alias, relationship, note, updated_via, origin
    )
    values (v_pair.owner_id, v_pair.subject_id, null, null, null, 'server', 'invite');

    update atum_private.personal_contact_books
    set revision = revision + 1
    where owner = v_pair.owner_id;
  end loop;
end $$;

-- Service-only, read-only, non-consuming peek (§4.2). Never writes, never locks FOR UPDATE.
create function atum.contact_invitation_peek(p_actor uuid, p_token_digest text) returns jsonb
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_inviter uuid;
  v_inviter_mxid text;
  v_actor_mxid text;
begin
  if p_actor is null or p_token_digest is null or p_token_digest !~ '^[0-9a-f]{64}$' then
    raise exception 'contact_invitation_invalid' using errcode = '22023';
  end if;

  select i.inviter into v_inviter
  from atum_private.contact_invitations i
  where i.token_digest = p_token_digest
    and i.claimed_by is null
    and i.claimed_at is null
    and i.terminal_at is null
    and i.expires_at > clock_timestamp();

  if not found or v_inviter = p_actor then
    return jsonb_build_object('schemaVersion', 1, 'state', 'none');
  end if;

  select u.matrix_user into v_inviter_mxid
  from atum.principals p
  join atum_private.human_matrix_users u on u.principal = p.id
  join atum.principal_identities pi
    on pi.principal = u.principal and pi.issuer = u.issuer and pi.subject = u.mas_user
  where p.id = v_inviter
    and p.kind = 'human'
    and p.state = 'active';

  if v_inviter_mxid is null then
    return jsonb_build_object('schemaVersion', 1, 'state', 'none');
  end if;

  select u.matrix_user into v_actor_mxid
  from atum.principals p
  join atum_private.human_matrix_users u on u.principal = p.id
  join atum.principal_identities pi
    on pi.principal = u.principal and pi.issuer = u.issuer and pi.subject = u.mas_user
  where p.id = p_actor
    and p.kind = 'human'
    and p.state = 'active';

  if v_actor_mxid is null then
    return jsonb_build_object('schemaVersion', 1, 'state', 'none');
  end if;

  return jsonb_build_object(
    'schemaVersion', 1,
    'state', 'claimable',
    'inviterMatrixUser', v_inviter_mxid,
    'actorMatrixUser', v_actor_mxid
  );
end $$;

-- Service-only accept wrapper (§4.2). Calls atum.contact_invitation_accept unchanged and
-- auto-connects both directions (OD-3 constant) only on a fresh claim whose inviterMatrixUser
-- matches p_expected_inviter and p_connect is true.
create function atum.contact_invitation_accept_connect(
  p_actor uuid,
  p_token_digest text,
  p_connect boolean,
  p_expected_inviter text
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  c_add_both_directions constant boolean := true;
  v_answer jsonb;
  v_inviter uuid;
begin
  if p_actor is null
     or p_token_digest is null
     or p_token_digest !~ '^[0-9a-f]{64}$'
     or p_connect is null
     or (p_expected_inviter is not null and length(p_expected_inviter) > 1024) then
    raise exception 'contact_invitation_invalid' using errcode = '22023';
  end if;

  v_answer := atum.contact_invitation_accept(p_actor, p_token_digest);

  if p_connect is true
     and v_answer->>'state' = 'accepted'
     and (v_answer->>'replayed')::boolean is false
     and p_expected_inviter is not null
     and (v_answer->>'inviterMatrixUser') = p_expected_inviter then
    select i.inviter into v_inviter
    from atum_private.contact_invitations i
    where i.token_digest = p_token_digest
      and i.claimed_by = p_actor;

    if v_inviter is not null and v_inviter <> p_actor and c_add_both_directions then
      perform atum_private.contacts_auto_add_pair(v_inviter, p_actor);
    end if;
  end if;

  return v_answer;
end $$;

-- Service-only Keep RPC (§4.3): promotes an invite-origin contact to manual, CAS-fenced by
-- expected contact revision. Re-keeping an already-manual row returns a no-op conflict.
create function atum.contact_keep(
  p_owner uuid,
  p_contact_id uuid,
  p_expected_revision bigint,
  p_via text
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_book_rev bigint;
  v_row atum_private.personal_contacts;
begin
  if p_owner is null
     or p_contact_id is null
     or p_expected_revision is null
     or p_expected_revision < 1
     or p_expected_revision > 9007199254740991
     or p_via is null
     or p_via not in ('desktop', 'ios') then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  -- Step 1: lock owner principal FOR SHARE NOWAIT (active human only).
  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active' for share nowait;
  if not found then
    raise exception 'matrix_denied' using errcode = '42501';
  end if;

  perform atum_private.contacts_rate_limit(p_owner, false);

  -- Step 2: lock owner's book FOR UPDATE.
  select revision into v_book_rev
  from atum_private.personal_contact_books
  where owner = p_owner
  for update;
  if not found then
    return jsonb_build_object('outcome', 'not_found');
  end if;

  -- Step 3: lock contact row FOR UPDATE, verify CAS revision and invite origin.
  select * into v_row
  from atum_private.personal_contacts
  where id = p_contact_id and owner = p_owner
  for update;
  if not found then
    return jsonb_build_object('outcome', 'not_found');
  end if;

  if v_row.revision <> p_expected_revision or v_row.origin <> 'invite' then
    return jsonb_build_object(
      'outcome', 'conflict',
      'scope', 'contact',
      'current', atum_private.contacts_row_json(v_row) || jsonb_build_object('origin', v_row.origin),
      'bookRevision', v_book_rev
    );
  end if;

  if v_book_rev >= 9007199254740991 then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  perform set_config('atum.contact_origin_writer', 'contact_keep', true);
  update atum_private.personal_contacts
  set
    origin = 'manual',
    updated_via = p_via
  where id = p_contact_id and owner = p_owner
  returning * into v_row;
  perform set_config('atum.contact_origin_writer', '', true);

  delete from atum_private.personal_contact_removals
  where owner = p_owner and subject = v_row.subject;

  update atum_private.personal_contact_books
  set revision = revision + 1
  where owner = p_owner
  returning revision into v_book_rev;

  return jsonb_build_object(
    'outcome', 'ok',
    'bookRevision', v_book_rev,
    'contact', atum_private.contacts_row_json(v_row) || jsonb_build_object('origin', v_row.origin)
  );
end $$;

-- ── 4. Least-privilege function ACLs ─────────────────────────────────────────

revoke all on function
  atum_private.contacts_guard_update(),
  atum_private.contacts_record_removal(),
  atum_private.contacts_clear_removal_on_manual_save(),
  atum_private.contacts_erase_principal(uuid),
  atum_private.contacts_auto_add_pair(uuid, uuid)
  from public, anon, authenticated, service_role;

revoke all on function
  atum.contact_invitation_peek(uuid, text),
  atum.contact_invitation_accept_connect(uuid, text, boolean, text),
  atum.contact_keep(uuid, uuid, bigint, text)
  from public, anon, authenticated, service_role;

grant execute on function
  atum.contact_invitation_peek(uuid, text),
  atum.contact_invitation_accept_connect(uuid, text, boolean, text),
  atum.contact_keep(uuid, uuid, bigint, text)
  to service_role;

notify pgrst, 'reload schema';
commit;
