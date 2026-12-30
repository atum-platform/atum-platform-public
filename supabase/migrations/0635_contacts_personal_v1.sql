-- REQ-CONTACT-MANAGEMENT-01 Wave P1: Personal Contacts v1 (atum.contacts/1).
-- Private owner-scoped contact books and personal contacts, book-fenced saves,
-- typed CAS conflicts carrying present state, client-trust invariant, unified
-- lock order, and bidirectional S10 account-deletion erasure.
-- Rollback: supabase/rollbacks/0635_contacts_personal_v1.down.sql.
begin;
set local lock_timeout = '5s';

-- ── 1. Tables & access boundaries ────────────────────────────────────────────

create table atum_private.personal_contact_books (
  owner uuid primary key references atum.principals(id) on delete cascade,
  revision bigint not null default 0 check (revision between 0 and 9007199254740991)
);

create table atum_private.personal_contacts (
  id uuid primary key default gen_random_uuid(),
  owner uuid not null references atum.principals(id) on delete cascade,
  subject uuid not null references atum.principals(id) on delete cascade,
  alias text check (alias is null or length(alias) between 1 and 120),
  relationship text check (relationship is null or length(relationship) between 1 and 64),
  note text check (note is null or (length(note) between 1 and 1000 and octet_length(note) <= 4000)),
  revision bigint not null default 1 check (revision between 1 and 9007199254740991),
  updated_via text not null check (updated_via in ('desktop', 'ios')),
  created_at timestamptz not null default clock_timestamp(),
  updated_at timestamptz not null default clock_timestamp(),
  unique (owner, subject),
  check (owner <> subject)
);

create index personal_contacts_subject_idx on atum_private.personal_contacts(subject);

alter table atum_private.personal_contact_books enable row level security;
alter table atum_private.personal_contacts enable row level security;
revoke all on atum_private.personal_contact_books, atum_private.personal_contacts
  from public, anon, authenticated, service_role;

-- ── 2. Private helpers & server-owned column guard ───────────────────────────

create function atum_private.contacts_iso_utc(p_ts timestamptz) returns text
language sql immutable strict set search_path = pg_catalog, pg_temp as $$
  select case
    when floor(extract(milliseconds from p_ts))::int % 1000 = 0 then
      to_char(p_ts at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"')
    else
      to_char(p_ts at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"')
  end
$$;

create function atum_private.contacts_sanitize_text(p_value text, p_kind text) returns text
language plpgsql immutable set search_path = pg_catalog, pg_temp as $$
declare
  v_max integer;
  v_len integer;
  v_nonws constant text := E'[^ \u0001-\u001F\u007F-\u009F\u00A0\u061C\u1680\u2000-\u200A\u200E\u200F\u2028\u2029\u202A-\u202E\u202F\u205F\u2066-\u2069\u3000]';
begin
  if p_kind not in ('alias', 'relationship', 'note') then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;
  if p_value is null then
    return null;
  end if;

  -- Wire contract requires canonical NFC text (clients sanitize before submission).
  if normalize(p_value, NFC) <> p_value then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  v_len := length(p_value);

  if p_kind = 'note' then
    if v_len < 1 or v_len > 1000 or octet_length(p_value) > 4000 then
      raise exception 'matrix_invalid' using errcode = '22023';
    end if;
    if p_value !~ ('^' || v_nonws || '+(?:(?: |\n+)' || v_nonws || '+)*$') then
      raise exception 'matrix_invalid' using errcode = '22023';
    end if;
    return p_value;
  end if;

  v_max := case when p_kind = 'alias' then 120 else 64 end;
  if v_len < 1 or v_len > v_max then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;
  if p_value !~ ('^' || v_nonws || '+(?: ' || v_nonws || '+)*$') then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;
  return p_value;
end $$;

create function atum_private.contacts_row_json(p_contact atum_private.personal_contacts) returns jsonb
language sql stable set search_path = pg_catalog, pg_temp as $$
  select jsonb_build_object(
    'contactId', p_contact.id,
    'subject', jsonb_build_object(
      'matrixUser', u.matrix_user,
      'state', case
        when p.kind = 'human' and p.state = 'active' and i.principal is not null then 'active'
        else 'unavailable'
      end
    ),
    'alias', to_jsonb(p_contact.alias),
    'relationship', to_jsonb(p_contact.relationship),
    'note', to_jsonb(p_contact.note),
    'revision', p_contact.revision,
    'createdAt', atum_private.contacts_iso_utc(p_contact.created_at),
    'updatedAt', atum_private.contacts_iso_utc(p_contact.updated_at)
  )
  from atum.principals p
  join atum_private.human_matrix_users u on u.principal = p.id
  left join atum.principal_identities i
    on i.principal = u.principal and i.issuer = u.issuer and i.subject = u.mas_user
  where p.id = p_contact.subject
$$;

create function atum_private.contacts_rate_limit(p_owner uuid, p_is_create boolean) returns void
language plpgsql set search_path = pg_catalog, pg_temp as $$
declare
  v_write record;
  v_create record;
  v_retry integer := 0;
begin
  if p_owner is null then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;
  select * into v_write from atum.check_rate_limit('contacts:' || p_owner::text || ':write', 120, 3600);
  if not v_write.allowed then
    v_retry := greatest(v_retry, v_write.retry_after_seconds);
  end if;
  if p_is_create then
    select * into v_create from atum.check_rate_limit('contacts:' || p_owner::text || ':create', 60, 3600);
    if not v_create.allowed then
      v_retry := greatest(v_retry, v_create.retry_after_seconds);
    end if;
  end if;
  if v_retry > 0 then
    raise exception 'contacts_rate_limited' using errcode = 'PT429', detail = v_retry::text;
  end if;
end $$;

create function atum_private.contacts_guard_update() returns trigger
language plpgsql set search_path = pg_catalog, pg_temp as $$
begin
  if new.id is distinct from old.id
     or new.owner is distinct from old.owner
     or new.subject is distinct from old.subject
     or new.created_at is distinct from old.created_at then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;
  if old.revision >= 9007199254740991 then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;
  new.revision := old.revision + 1;
  new.updated_at := clock_timestamp();
  return new;
end $$;

create trigger personal_contacts_guard_update
  before update on atum_private.personal_contacts
  for each row execute function atum_private.contacts_guard_update();

-- ── 3. Bidirectional S10 account-deletion erasure ────────────────────────────

create function atum_private.contacts_erase_principal(p_principal uuid) returns void
language plpgsql set search_path = pg_catalog, pg_temp as $$
declare
  v_owners uuid[];
  v_bumped uuid[];
begin
  if p_principal is null then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  -- Global lock order (§2.3): no principal lock; lock ONLY existing books FOR UPDATE in
  -- owner-id order (never INSERT books during erasure so concurrent dual-S10 erasures
  -- cannot recreate a deleted owner's book), then delete contacts and bump surviving books.
  select array_agg(o order by o) into v_owners
  from (
    select p_principal as o
    union
    select c.owner as o from atum_private.personal_contacts c where c.subject = p_principal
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

  if v_bumped is not null and array_length(v_bumped, 1) > 0 then
    update atum_private.personal_contact_books
    set revision = revision + 1
    where owner = any(v_bumped);
  end if;

  delete from atum_private.personal_contact_books where owner = p_principal;
  delete from atum.rate_limits where bucket like 'contacts:' || p_principal::text || ':%';
end $$;

-- Register into 0573's deployed erasure chain right AFTER the guest_contacts marker
-- (keeping 0617's contiguous capture_erase_principal + guest_contacts sequence intact).
do $$
declare
  body text;
  marker text := 'delete from atum_private.guest_contacts where owner=p;';
  injection text := 'perform atum_private.contacts_erase_principal(p);';
begin
  body := pg_get_functiondef('atum_private.account_deletion_erase_principal(uuid,uuid,text)'::regprocedure);
  if position(injection in body) > 0 then
    raise exception '0635 account deletion erasure already registered';
  end if;
  if length(body) - length(replace(body, marker, '')) <> length(marker) then
    raise exception '0635 account deletion erasure predecessor drift';
  end if;
  execute replace(body, marker, marker || E'\n ' || injection);
end $$;

-- ── 4. Service-only RPCs (atum.*) ────────────────────────────────────────────

create function atum.contact_list(p_owner uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_book_rev bigint;
begin
  if p_owner is null then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;
  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active' for share nowait;
  if not found then
    raise exception 'matrix_denied' using errcode = '42501';
  end if;

  select coalesce((select revision from atum_private.personal_contact_books where owner = p_owner), 0)
  into v_book_rev;

  return jsonb_build_object(
    'outcome', 'ok',
    'bookRevision', v_book_rev,
    'contacts', coalesce((
      select jsonb_agg(atum_private.contacts_row_json(c) order by c.created_at asc, c.id asc)
      from (
        select *
        from atum_private.personal_contacts
        where owner = p_owner
        order by created_at asc, id asc
        limit 500
      ) c
    ), '[]'::jsonb)
  );
end $$;

create function atum.contact_read(p_owner uuid, p_contact_id uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_book_rev bigint;
  v_row atum_private.personal_contacts;
begin
  if p_owner is null or p_contact_id is null then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;
  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active' for share nowait;
  if not found then
    raise exception 'matrix_denied' using errcode = '42501';
  end if;

  select * into v_row
  from atum_private.personal_contacts
  where id = p_contact_id and owner = p_owner;
  if not found then
    return jsonb_build_object('outcome', 'not_found');
  end if;

  select coalesce((select revision from atum_private.personal_contact_books where owner = p_owner), 0)
  into v_book_rev;

  return jsonb_build_object(
    'outcome', 'ok',
    'bookRevision', v_book_rev,
    'contact', atum_private.contacts_row_json(v_row)
  );
end $$;

create function atum.contact_save(
  p_owner uuid,
  p_expected_book_revision bigint,
  p_subject_mxid text,
  p_alias text,
  p_relationship text,
  p_note text,
  p_via text
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_alias text;
  v_relationship text;
  v_note text;
  v_subject uuid;
  v_book_rev bigint;
  v_existing atum_private.personal_contacts;
  v_row atum_private.personal_contacts;
  v_count bigint;
begin
  if p_owner is null
     or p_expected_book_revision is null
     or p_expected_book_revision < 0
     or p_expected_book_revision > 9007199254740991
     or p_subject_mxid is null
     or length(p_subject_mxid) > 1024
     or p_subject_mxid !~ '^@[a-z0-9._=/-]{1,255}:[A-Za-z0-9.-]{1,253}(:[0-9]{1,5})?$'
     or p_via is null
     or p_via not in ('desktop', 'ios') then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  v_alias := atum_private.contacts_sanitize_text(p_alias, 'alias');
  v_relationship := atum_private.contacts_sanitize_text(p_relationship, 'relationship');
  v_note := atum_private.contacts_sanitize_text(p_note, 'note');

  -- Human-only MXID join (0424:274-276): never resolves agents, bots, or app proxies.
  select u.principal into v_subject
  from atum_private.human_matrix_users u
  join atum.principal_identities i
    on i.principal = u.principal and i.issuer = u.issuer and i.subject = u.mas_user
  where u.matrix_user = p_subject_mxid;

  -- Step 1 (global lock order): lock principals FOR SHARE NOWAIT in ascending id order.
  if v_subject is null or v_subject = p_owner then
    perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active' for share nowait;
    if not found then
      raise exception 'matrix_denied' using errcode = '42501';
    end if;
    perform atum_private.contacts_rate_limit(p_owner, true);
    return jsonb_build_object('outcome', 'subject_unavailable');
  end if;

  perform 1
  from atum.principals
  where id in (p_owner, v_subject)
  order by id
  for share nowait;

  if not exists (
    select 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active'
  ) then
    raise exception 'matrix_denied' using errcode = '42501';
  end if;

  perform atum_private.contacts_rate_limit(p_owner, true);

  if not exists (
    select 1 from atum.principals where id = v_subject and kind = 'human' and state = 'active'
  ) or not exists (
    select 1
    from atum_private.human_matrix_users u
    join atum.principal_identities i
      on i.principal = u.principal and i.issuer = u.issuer and i.subject = u.mas_user
    where u.principal = v_subject and u.matrix_user = p_subject_mxid
  ) then
    return jsonb_build_object('outcome', 'subject_unavailable');
  end if;

  -- Step 2: ensure owner book exists and lock FOR UPDATE.
  insert into atum_private.personal_contact_books (owner, revision)
  values (p_owner, 0)
  on conflict (owner) do nothing;

  select revision into strict v_book_rev
  from atum_private.personal_contact_books
  where owner = p_owner
  for update;

  -- Step 3: evaluate book CAS, duplicate subject, cap, and write under the book lock.
  select * into v_existing
  from atum_private.personal_contacts
  where owner = p_owner and subject = v_subject;

  if v_book_rev <> p_expected_book_revision then
    return jsonb_build_object(
      'outcome', 'conflict',
      'scope', 'book',
      'current', case when v_existing.id is not null then atum_private.contacts_row_json(v_existing) else null end,
      'bookRevision', v_book_rev
    );
  end if;

  if v_existing.id is not null then
    return jsonb_build_object(
      'outcome', 'conflict',
      'scope', 'contact',
      'current', atum_private.contacts_row_json(v_existing),
      'bookRevision', v_book_rev
    );
  end if;

  select count(*) into v_count
  from atum_private.personal_contacts
  where owner = p_owner;

  if v_count >= 500 then
    return jsonb_build_object(
      'outcome', 'limit_reached',
      'limit', 500,
      'bookRevision', v_book_rev
    );
  end if;

  if v_book_rev >= 9007199254740991 then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  insert into atum_private.personal_contacts (owner, subject, alias, relationship, note, updated_via)
  values (p_owner, v_subject, v_alias, v_relationship, v_note, p_via)
  returning * into v_row;

  update atum_private.personal_contact_books
  set revision = revision + 1
  where owner = p_owner
  returning revision into v_book_rev;

  return jsonb_build_object(
    'outcome', 'ok',
    'bookRevision', v_book_rev,
    'contact', atum_private.contacts_row_json(v_row)
  );
end $$;

create function atum.contact_update(
  p_owner uuid,
  p_contact_id uuid,
  p_expected_revision bigint,
  p_patch jsonb,
  p_via text
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_has_alias boolean := false;
  v_has_relationship boolean := false;
  v_has_note boolean := false;
  v_alias text := null;
  v_relationship text := null;
  v_note text := null;
  v_book_rev bigint;
  v_row atum_private.personal_contacts;
begin
  if p_owner is null
     or p_contact_id is null
     or p_expected_revision is null
     or p_expected_revision < 1
     or p_expected_revision > 9007199254740991
     or p_via is null
     or p_via not in ('desktop', 'ios')
     or p_patch is null
     or jsonb_typeof(p_patch) <> 'object' then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  if exists (select 1 from jsonb_object_keys(p_patch) k where k not in ('alias', 'relationship', 'note'))
     or not (p_patch ?| array['alias', 'relationship', 'note']) then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  if p_patch ? 'alias' then
    if jsonb_typeof(p_patch->'alias') not in ('string', 'null') then
      raise exception 'matrix_invalid' using errcode = '22023';
    end if;
    v_has_alias := true;
    v_alias := atum_private.contacts_sanitize_text(p_patch->>'alias', 'alias');
  end if;

  if p_patch ? 'relationship' then
    if jsonb_typeof(p_patch->'relationship') not in ('string', 'null') then
      raise exception 'matrix_invalid' using errcode = '22023';
    end if;
    v_has_relationship := true;
    v_relationship := atum_private.contacts_sanitize_text(p_patch->>'relationship', 'relationship');
  end if;

  if p_patch ? 'note' then
    if jsonb_typeof(p_patch->'note') not in ('string', 'null') then
      raise exception 'matrix_invalid' using errcode = '22023';
    end if;
    v_has_note := true;
    v_note := atum_private.contacts_sanitize_text(p_patch->>'note', 'note');
  end if;

  -- Step 1: lock owner principal only (edits still work on unavailable subjects).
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

  -- Step 3: lock contact row, verify CAS, update, bump book.
  select * into v_row
  from atum_private.personal_contacts
  where id = p_contact_id and owner = p_owner
  for update;
  if not found then
    return jsonb_build_object('outcome', 'not_found');
  end if;

  if v_row.revision <> p_expected_revision then
    return jsonb_build_object(
      'outcome', 'conflict',
      'scope', 'contact',
      'current', atum_private.contacts_row_json(v_row),
      'bookRevision', v_book_rev
    );
  end if;

  if v_book_rev >= 9007199254740991 then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  update atum_private.personal_contacts
  set
    alias = case when v_has_alias then v_alias else alias end,
    relationship = case when v_has_relationship then v_relationship else relationship end,
    note = case when v_has_note then v_note else note end,
    updated_via = p_via
  where id = p_contact_id and owner = p_owner
  returning * into v_row;

  update atum_private.personal_contact_books
  set revision = revision + 1
  where owner = p_owner
  returning revision into v_book_rev;

  return jsonb_build_object(
    'outcome', 'ok',
    'bookRevision', v_book_rev,
    'contact', atum_private.contacts_row_json(v_row)
  );
end $$;

create function atum.contact_remove(
  p_owner uuid,
  p_contact_id uuid,
  p_expected_revision bigint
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
     or p_expected_revision > 9007199254740991 then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  -- Step 1: lock owner principal only (removals still work on unavailable subjects).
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

  -- Step 3: lock contact row, verify CAS, hard delete, bump book.
  select * into v_row
  from atum_private.personal_contacts
  where id = p_contact_id and owner = p_owner
  for update;
  if not found then
    return jsonb_build_object('outcome', 'not_found');
  end if;

  if v_row.revision <> p_expected_revision then
    return jsonb_build_object(
      'outcome', 'conflict',
      'scope', 'contact',
      'current', atum_private.contacts_row_json(v_row),
      'bookRevision', v_book_rev
    );
  end if;

  if v_book_rev >= 9007199254740991 then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  delete from atum_private.personal_contacts
  where id = p_contact_id and owner = p_owner;

  update atum_private.personal_contact_books
  set revision = revision + 1
  where owner = p_owner
  returning revision into v_book_rev;

  return jsonb_build_object(
    'outcome', 'ok',
    'bookRevision', v_book_rev,
    'contactId', p_contact_id,
    'removed', true
  );
end $$;

-- ── 5. Function ACLs ─────────────────────────────────────────────────────────

revoke all on function
  atum_private.contacts_iso_utc(timestamptz),
  atum_private.contacts_sanitize_text(text, text),
  atum_private.contacts_row_json(atum_private.personal_contacts),
  atum_private.contacts_rate_limit(uuid, boolean),
  atum_private.contacts_guard_update(),
  atum_private.contacts_erase_principal(uuid)
  from public, anon, authenticated, service_role;

revoke all on function
  atum.contact_list(uuid),
  atum.contact_read(uuid, uuid),
  atum.contact_save(uuid, bigint, text, text, text, text, text),
  atum.contact_update(uuid, uuid, bigint, jsonb, text),
  atum.contact_remove(uuid, uuid, bigint)
  from public, anon, authenticated, service_role;

grant execute on function
  atum.contact_list(uuid),
  atum.contact_read(uuid, uuid),
  atum.contact_save(uuid, bigint, text, text, text, text, text),
  atum.contact_update(uuid, uuid, bigint, jsonb, text),
  atum.contact_remove(uuid, uuid, bigint)
  to service_role;

notify pgrst, 'reload schema';
commit;
