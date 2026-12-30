-- The master assistant is Atum.
--
-- Two things were wrong with the default assistant's identity on the plane.
--
-- 1. NAME. The S1 backfill (0085) named every default row after whatever the
--    owner's `handles.assistant_name` happened to hold, falling back to the
--    generic "Trợ lý". Where that column had been filled from the account
--    handle, a person's own assistant showed up in their roster and chat
--    header as `some-handle-1234` — a slug, presented as the name of the one
--    assistant they never chose a name for. And "Atum" could not be used to
--    repair it, because the reserved-name check forbids it outright.
--
--    The reservation is right for an assistant a PERSON makes: nobody should
--    be able to make an assistant called Atum, Moon, or Andy and pass it off
--    as first-party. It is wrong for the default row, which IS Atum. So the
--    reservation is carved out for `is_default` only — in the table check, in
--    the mirrored `handles.assistant_name` check, and in the registration RPC.
--
-- 2. ADDRESS. Assistants are addressed by UUID (0088). A UUID is not something
--    a person can say, and the default assistant is the one every account has,
--    so it needs a stable name to be addressed BY that is unique per person.
--    `slug` supplies it: `<handle>-atum`, minted here and kept in step with
--    the owner's handle. Naming the account in the slug is what keeps two
--    people's Atum apart; naming the product in it is what makes it readable.
--
-- Additive: `slug` is nullable, nothing routes on it yet, and public
-- addressing by slug remains the later step it always was.

-- ── 1. The default assistant may be called Atum ─────────────────────────────

alter table atum.assistants drop constraint assistants_display_name_valid;
alter table atum.assistants add constraint assistants_display_name_valid check (
  char_length(btrim(display_name)) between 1 and 40
  and display_name !~ '[\x00-\x1F\x7F]'
  -- Every other reserved identity stays closed to everyone, default included.
  and lower(btrim(display_name)) not in ('moon', 'ben', 'andy', 'taylor', 'admin')
  -- The product's own name is available only to the row that IS the product.
  and (is_default or lower(btrim(display_name)) <> 'atum')
);

-- `handles.assistant_name` is a projection of the default assistant's name
-- (0085), so it has to accept exactly what the default row now accepts.
alter table atum.handles drop constraint handles_assistant_name_valid;
alter table atum.handles add constraint handles_assistant_name_valid check (
  assistant_name is null or (
    char_length(trim(assistant_name)) between 1 and 40
    and assistant_name !~ '[\n\r\t]'
    and lower(trim(assistant_name)) not in ('moon', 'ben', 'andy', 'taylor', 'admin')
  )
);

-- ── 2. A sayable address for the assistant every account has ────────────────

alter table atum.assistants add column slug text;

alter table atum.assistants add constraint assistants_slug_format check (
  slug is null or (slug = lower(slug) and slug ~ '^[a-z0-9][a-z0-9-]{2,63}$')
);

create unique index assistants_slug_key on atum.assistants (slug) where slug is not null;

/**
 * `<handle>-atum`, derived from the owner's handle. Handles are already
 * `^[a-z0-9][a-z0-9-]{2,31}$` and unique, so the derived slug is inside the
 * slug format and unique by construction.
 */
create function atum_private.default_assistant_slug(owner uuid)
returns text language sql stable security definer set search_path = '' as $$
  select h.handle || '-atum' from atum.handles h where h.user_id = owner;
$$;

-- Mint on registration, and follow the handle if the person changes it: an
-- address that still names last month's handle is a broken address.
create function atum_private.assistant_slug_for_default()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if new.is_default and new.slug is null then
    new.slug := atum_private.default_assistant_slug(new.owner_user_id);
  end if;

  return new;
end;
$$;

create trigger assistants_default_slug
  before insert or update of is_default, owner_user_id on atum.assistants
  for each row execute function atum_private.assistant_slug_for_default();

create function atum_private.assistant_slug_follows_handle()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  update atum.assistants
    set slug = new.handle || '-atum', updated_at = now()
    where owner_user_id = new.user_id and is_default
      and slug is distinct from new.handle || '-atum';

  return new;
end;
$$;

create trigger handles_rename_default_assistant_slug
  after update of handle on atum.handles
  for each row when (old.handle is distinct from new.handle)
  execute function atum_private.assistant_slug_follows_handle();

-- ── 3. Repair the rows the backfill misnamed ────────────────────────────────
--
-- Only rows the owner never deliberately named are touched. A person who has
-- named their assistant keeps that name: this repairs a placeholder, it does
-- not impose a product name over someone's choice.
--
-- "Never deliberately named" is the naming state machine's own answer (0007):
-- `done` means the owner answered the naming question (with a name, or by
-- deflecting it). Anything else is a placeholder. The one exception is a name
-- that is verbatim the owner's handle, which no person typed as an answer —
-- that is the corruption this migration exists to fix, and it is repaired even
-- when the state says `done`.

-- Session-scoped and dropped explicitly at the end: `on commit drop` would
-- take the table with the CREATE statement's own commit under a runner that
-- does not wrap the whole file in one transaction.
create temporary table default_assistant_repair on commit preserve rows as
select a.id as assistant_id, h.user_id, h.assistant_naming_state as prior_state
from atum.assistants a
join atum.handles h on h.user_id = a.owner_user_id
where a.is_default
  and (
    -- Never named on either side: no answer recorded, and no name to lose.
    -- A row that carries a name is left alone even when the state machine
    -- says the question was never answered — the name is evidence enough,
    -- and this migration must not throw one away.
    (h.assistant_naming_state is distinct from 'done'
      and nullif(btrim(h.assistant_name), '') is null)
    -- A default row with no name at all, or still on the legacy placeholder.
    or nullif(btrim(a.display_name), '') is null
    or btrim(a.display_name) = 'Trợ lý'
    -- The corruption itself, repaired whatever the state machine says.
    or lower(btrim(a.display_name)) = lower(h.handle)
  );

update atum.assistants a
  set display_name = 'Atum',
      slug = coalesce(a.slug, atum_private.default_assistant_slug(a.owner_user_id)),
      lifecycle_revision = a.lifecycle_revision + 1,
      updated_at = now()
  from default_assistant_repair r
  where a.id = r.assistant_id and a.display_name is distinct from 'Atum';

-- The name write above fired `assistants_mirror_to_handle`, which records a
-- name as an ANSWER (`assistant_naming_state = 'done'`). Giving a placeholder
-- the product's name is not the owner answering the naming question, so both
-- mirrored columns are put back exactly as they were. Otherwise this migration
-- would silently cancel the naming prompt for every account it touched.
--
-- `assistant_name` is CLEARED rather than restored, and that is the whole
-- point: the two columns mirror each other, so a display name copied from the
-- account handle is the same corruption sitting in both. Writing the prior
-- value back would fire `handles_mirror_to_assistant` — a top-level statement,
-- so the `pg_trigger_depth()` guard does not apply — and push the handle
-- straight back over the name just repaired. NULL is what "no name chosen"
-- has always looked like here (the 0085 backfill reads
-- `coalesce(assistant_name, 'Trợ lý')`), and the reverse mirror ignores a NULL,
-- so the repair holds on both sides.
update atum.handles h
  set assistant_name = null, assistant_naming_state = r.prior_state
  from default_assistant_repair r
  where h.user_id = r.user_id
    and (h.assistant_name is not null or h.assistant_naming_state is distinct from r.prior_state);

-- Every remaining default row — including the ones that keep a chosen name —
-- still needs its address.
update atum.assistants a
  set slug = atum_private.default_assistant_slug(a.owner_user_id), updated_at = now()
  where a.is_default and a.slug is null;

drop table default_assistant_repair;

-- ── 3b. The product name is a placeholder, not an answer ────────────────────
--
-- The name mirror (0085) records any default-assistant name as the owner's
-- ANSWER to the naming question, with one carve-out: registering the "Trợ lý"
-- placeholder is not a choice. "Atum" is now that placeholder, so it needs the
-- same carve-out — otherwise the first device to register after this migration
-- would silently mark naming complete and no account would ever be asked what
-- to call its assistant again.

create or replace function atum_private.assistant_mirror_to_handle()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if pg_trigger_depth() > 1 or not new.is_default then
    return new;
  end if;
  update atum.handles
    set assistant_name = new.display_name, assistant_naming_state = 'done'
    where user_id = new.owner_user_id
      -- Registering a placeholder is not a naming choice. Preserve both the
      -- unprompted greeting and an explicit deferral (done + NULL). Both
      -- placeholders count: the legacy one and the product name that replaced
      -- it.
      and not (assistant_name is null and new.display_name in ('Trợ lý', 'Atum'))
      and assistant_name is distinct from new.display_name;
  return new;
end;
$$;

-- ── 4. Registration accepts the product name for the default row ────────────

create or replace function atum.desktop_register_assistant(
  target_user_id uuid,
  target_identity_id uuid,
  new_display_name text,
  new_avatar text,
  as_default boolean,
  new_lifecycle_revision integer
)
returns jsonb
language plpgsql
security definer
set search_path = ''
set timezone = 'UTC'
as $$
declare
  requested_name text := btrim(new_display_name);
  requested_avatar text := coalesce(btrim(new_avatar), '');
  existing atum.assistants%rowtype;
  outcome text := 'registered';
begin
  if target_user_id is null then
    raise exception 'authentication_required' using errcode = '42501';
  end if;
  if target_identity_id is null then
    raise exception 'identity_required' using errcode = '22023';
  end if;
  if requested_name is null
    or char_length(requested_name) < 1
    or char_length(requested_name) > 40
    or requested_name ~ '[\x00-\x1F\x7F]'
    or lower(requested_name) in ('moon', 'ben', 'andy', 'taylor', 'admin')
    -- Only the default row may carry the product's own name.
    or (not as_default and lower(requested_name) = 'atum') then
    raise exception 'invalid' using errcode = '22023';
  end if;
  if new_lifecycle_revision is null or new_lifecycle_revision < 1 then
    raise exception 'invalid_revision' using errcode = '22023';
  end if;
  if not exists (select 1 from atum.handles where user_id = target_user_id) then
    raise exception 'identity_not_found' using errcode = 'P0002';
  end if;

  if as_default then
    select * into existing from atum.assistants
      where owner_user_id = target_user_id and is_default for update;
    if not found then
      insert into atum.assistants (owner_user_id, identity_id, display_name, avatar, is_default, lifecycle_revision)
        select target_user_id, target_identity_id,
          coalesce(nullif(btrim(h.assistant_name), ''), requested_name),
          requested_avatar, true, new_lifecycle_revision
        from atum.handles h where h.user_id = target_user_id
        returning * into existing;
    elsif existing.identity_id is null then
      -- Claim identity without letting a stale first-device snapshot erase
      -- shell renames or regress the hosted revision.
      update atum.assistants
        set identity_id = target_identity_id,
            display_name = case when new_lifecycle_revision > existing.lifecycle_revision
              then requested_name else existing.display_name end,
            avatar = case when new_lifecycle_revision > existing.lifecycle_revision
              then requested_avatar else existing.avatar end,
            lifecycle_revision = greatest(existing.lifecycle_revision, new_lifecycle_revision),
            updated_at = now()
        where id = existing.id returning * into existing;
    elsif existing.identity_id <> target_identity_id then
      -- Another machine already holds the default's identity: the caller adopts it.
      outcome := 'adopt';
    elsif new_lifecycle_revision > existing.lifecycle_revision then
      update atum.assistants
        set display_name = requested_name, avatar = requested_avatar,
            lifecycle_revision = new_lifecycle_revision, updated_at = now()
        where id = existing.id returning * into existing;
    else
      outcome := 'stale';
    end if;
  else
    select * into existing from atum.assistants
      where owner_user_id = target_user_id and identity_id = target_identity_id for update;
    if not found then
      insert into atum.assistants (owner_user_id, identity_id, display_name, avatar, is_default, lifecycle_revision)
        values (target_user_id, target_identity_id, requested_name, requested_avatar, false, new_lifecycle_revision)
        returning * into existing;
    elsif existing.is_default then
      -- The identity is the owner's default; a non-default registration of it is a client error.
      raise exception 'identity_is_default' using errcode = '22023';
    elsif new_lifecycle_revision > existing.lifecycle_revision then
      update atum.assistants
        set display_name = requested_name, avatar = requested_avatar, status = 'active',
            lifecycle_revision = new_lifecycle_revision, updated_at = now()
        where id = existing.id returning * into existing;
    else
      outcome := 'stale';
    end if;
  end if;

  return jsonb_build_object(
    'outcome', outcome,
    'assistant', jsonb_build_object(
      'id', existing.id, 'identity_id', existing.identity_id, 'display_name', existing.display_name,
      'slug', existing.slug,
      'avatar', existing.avatar, 'avatar_url', existing.avatar_url, 'is_default', existing.is_default,
      'lifecycle_revision', existing.lifecycle_revision, 'status', existing.status)
  );
end;
$$;

-- ── 5. The slug travels with the projection the desktop reads ───────────────

create or replace function atum.desktop_assistants_projection(target_user_id uuid)
returns jsonb
language sql
security definer
stable
set search_path = ''
set timezone = 'UTC'
as $$
  select coalesce(jsonb_agg(jsonb_build_object(
    'id', a.id,
    'identity_id', a.identity_id,
    'display_name', a.display_name,
    'slug', a.slug,
    'avatar', a.avatar,
    'avatar_url', a.avatar_url,
    'is_default', a.is_default,
    'lifecycle_revision', a.lifecycle_revision,
    'status', a.status
  ) order by a.is_default desc, a.display_name), '[]'::jsonb)
  from atum.assistants a
  where a.owner_user_id = target_user_id;
$$;

revoke all on function atum_private.default_assistant_slug(uuid) from public, anon, authenticated, service_role;
revoke all on function atum_private.assistant_slug_for_default() from public, anon, authenticated, service_role;
revoke all on function atum_private.assistant_slug_follows_handle() from public, anon, authenticated, service_role;
