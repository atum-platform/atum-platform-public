-- Public handles can change (public launch G4-18b, spec/public-handles/v1), and the
-- alias policy reserves the names 0007 and 0069 already reserved.
--
-- Until now a person or one of their agents could claim a first handle in 0154's alias
-- directory, and nothing could change it afterwards: a second handle was refused with
-- alias_rename_unavailable "until G4-18b". So a typo in an agent's handle was permanent,
-- and the desktop could only show it. This adds the rename, under G4-18b's rules:
--
-- 1. atum.alias_rename(owner, target, from, handle, request). The same person and targets
--    as alias_claim (themselves, or one of their own agents that is not an app proxy), the
--    same naming policy (approved version, root families, agents end in _bot and people
--    never do), one directory for everyone, so no handle can ever equal a person's or
--    another agent's. `from` is the handle the person was shown: if the target holds
--    another one now, the rename is refused (alias_rename_conflict, PT409), never applied
--    to a handle nobody saw. Idempotent per owner and request, like a claim.
-- 2. One voluntary rename per principal per rolling 30 days, enforced here and not in a
--    client. A first claim is not a rename, so a claim can be corrected once at once. A
--    second rename inside the window is alias_rename_too_soon, SQLSTATE PT429, with the
--    seconds to wait in DETAIL (0150's convention; up to 30 days, which the Shell passes on
--    as Retry-After).
-- 3. The old handle is held for its owner for 30 days (held_unassigned, holder = the
--    person, held_until), so nobody can take a name the moment someone leaves it. During
--    the hold only that person can give it to themselves or one of their agents again;
--    afterwards it is free to anyone. A hold an operator placed (0154's alias_operator_hold,
--    the owner's bots of G4-18f) has no end. Support and anti-impersonation actions stay
--    0154's separate operator operations; quarantine, assignment and release of a held
--    name work unchanged and end its hold window.
-- 4. Audit: a rename writes one event on each name it changes (0154's rule that every
--    change to a name is an event on that name). Both are action 'rename' by the person.
--    The new name's event carries the client's request id; the old name's carries one
--    derived from it (md5 of 'alias-rename-release:' and the request), because 0154 allows
--    one event per actor and request.
-- 5. Checks agree with claims: a held name is available to its holder in the owner-bound
--    alias_directory_check (0177), so a person can be shown the name held for them; an
--    expired hold is available to everyone in both checks. alias_lookup is unchanged: a
--    held name, expired or not, answers "unavailable", which for finding someone means
--    exactly that nobody answers to it.
-- 6. Reserved names. 0007 refused Moon, Ben, Andy, Taylor, Atum and Admin as assistant
--    names, 0069 refused those and Trợ lý, mod, helpdesk, abuse, root, api and www as
--    legacy handles, and 0192 keeps Atum's own names off every assistant. 0154's v1 policy
--    left moon, ben, andy, taylor, troly, mod, helpdesk, abuse, root, api and www free, so
--    a person could have claimed @moon or an agent @ben_bot. They become service roots of
--    the current policy version, which must not yet be approved: the owner approves the
--    complete list once (AC7 of the everything-on ledger). If that version is already
--    approved, this migration stops and changes nothing; the roots then go in a new
--    version. The existing moon_bot and andy_bot assignments (Atum's app proxies) stay;
--    a future assignment of such a name is an operator's exact, audited exception.
--
-- The legacy atum.handles (0069's grammar has a hyphen and no underscore) is untouched,
-- and no agent alias can equal a legacy handle, since every agent alias ends in _bot.
-- Rollback: supabase/rollbacks/0208_alias_renames.down.sql.
--
-- Functions name pg_temp last; an empty search_path still searches the caller's
-- temporary schema first for type names (0142 explains).

-- ── 6. Reserved names (before anything else, so a refusal changes nothing) ─────────────
do $$
begin
  if (select approved_at from atum_private.alias_policy_versions
      where version = (select max(version) from atum_private.alias_policy_versions)) is not null then
    raise exception '0208: the current naming policy is already approved; add these roots in a new version'
      using errcode = '55000';
  end if;
end $$;

insert into atum_private.alias_reserved_roots (policy_version, root, category, reason)
select (select max(version) from atum_private.alias_policy_versions), root, 'service', reason from (values
  ('moon', 'Atum''s own names (0007, 0069, 0192)'), ('ben', 'Atum''s own names (0007, 0069, 0192)'),
  ('andy', 'Atum''s own names (0007, 0069, 0192)'), ('taylor', 'Atum''s own names (0007, 0069, 0192)'),
  ('troly', 'the assistant''s Vietnamese name, Trợ lý (0069)'),
  ('mod', 'moderation (0069)'), ('helpdesk', 'support (0069)'), ('abuse', 'abuse reports (0069)'),
  ('root', 'system accounts (0069)'), ('api', 'system accounts (0069)'), ('www', 'system accounts (0069)')
) as seed (root, reason)
on conflict (policy_version, root) do nothing;

-- ── 3. The hold window ─────────────────────────────────────────────────────────────────
alter table atum_private.aliases add column held_until timestamptz;
alter table atum_private.aliases add constraint aliases_held_until_only_held
  check (held_until is null or state = 'held_unassigned');

-- A name that leaves held_unassigned (claimed, assigned, released) ends its window, so
-- 0154's operator operations need no change.
create function atum_private.alias_hold_window() returns trigger
language plpgsql set search_path = pg_catalog, pg_temp as $$
begin
  if new.state <> 'held_unassigned' then new.held_until := null; end if;
  return new;
end $$;
create trigger aliases_hold_window before update on atum_private.aliases
  for each row execute function atum_private.alias_hold_window();

-- Whether a person may take this name now: it is free, it is held for them, or a rename's
-- hold on it has ended. With no person (an owner-less check), only the first and last.
create function atum_private.alias_open_to(a atum_private.aliases, p_owner uuid) returns boolean
language sql stable set search_path = pg_catalog, pg_temp as $$
  select coalesce(a.state = 'available' or (a.state = 'held_unassigned'
    and (a.holder = p_owner or a.held_until <= now())), false)
$$;

-- ── 4. The audit records renames ───────────────────────────────────────────────────────
alter table atum_private.alias_events drop constraint alias_events_action_check;
alter table atum_private.alias_events add constraint alias_events_action_check
  check (action in ('claim', 'reserve', 'hold', 'assign', 'quarantine', 'release', 'rename'));
-- The 30-day rule reads a principal's own renames.
create index alias_events_principal_renames on atum_private.alias_events (principal, created_at)
  where action = 'rename';

-- ── 5. Checks and claims honour the hold ──────────────────────────────────────────────
-- 0154's check for a person (p_owner) or for no one (null). Advisory only.
create function atum_private.alias_check_for(p_handle text, p_kind text, p_owner uuid) returns jsonb
language plpgsql stable set search_path = pg_catalog, pg_temp as $$
declare
  h text := atum_private.alias_normalize(p_handle);
  v_refusal text;
  a atum_private.aliases;
begin
  if h is null then return jsonb_build_object('handle', null, 'available', false, 'code', 'alias_invalid'); end if;
  v_refusal := atum_private.alias_refusal(h, p_kind, atum_private.alias_policy_version(), false);
  if v_refusal is null then
    select * into a from atum_private.aliases where handle = h;
    if found and not atum_private.alias_open_to(a, p_owner) then v_refusal := 'alias_unavailable'; end if;
  end if;
  return jsonb_build_object('handle', h, 'available', v_refusal is null, 'code', v_refusal);
end $$;

create or replace function atum.alias_check(p_handle text, p_kind text) returns jsonb
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select atum_private.alias_check_for(p_handle, p_kind, null)
$$;

-- 0177's owner-bound check, within the same budget, now answering for that person.
create or replace function atum.alias_directory_check(p_owner uuid, p_handle text, p_kind text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  perform atum_private.alias_directory_bound(p_owner, 'check');
  return atum_private.alias_check_for(p_handle, p_kind, p_owner);
end $$;

-- 0154's claim, unchanged except that an ended hold no longer blocks it.
create or replace function atum.alias_claim(p_owner uuid, p_target uuid, p_handle text, p_request uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  h text := atum_private.alias_normalize(p_handle);
  v_version int := atum_private.alias_policy_version();
  v_replay jsonb;
  v_refusal text;
  v_from text;
  v_holder uuid;
  t atum.principals;
  a atum_private.aliases;
begin
  if h is null or p_owner is null or p_target is null or p_request is null then
    raise exception 'alias_invalid' using errcode = '22023';
  end if;
  perform atum_private.alias_request_lock(p_owner::text, p_request);
  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active' for share;
  if not found then raise exception 'alias_denied' using errcode = '42501'; end if;
  if (select approved_at from atum_private.alias_policy_versions where version = v_version) is null then
    raise exception 'alias_claims_closed' using errcode = '42501';
  end if;
  t := atum_private.alias_target(p_target);
  if t.kind in ('app', 'organization') or (t.kind = 'human' and t.id <> p_owner)
    or (t.kind = 'agent' and not exists (select 1 from atum.matrix_agents m
      where m.principal = t.id and m.owner = p_owner and m.app_id is null)) then
    raise exception 'alias_denied' using errcode = '42501';
  end if;
  a := atum_private.alias_lock(h);
  perform pg_advisory_xact_lock(hashtextextended('alias-principal:' || t.id::text, 154));
  v_replay := atum_private.alias_replay(p_owner, null, p_request, 'claim', h, t.id);
  if v_replay is not null then return v_replay; end if;
  v_refusal := atum_private.alias_refusal(h, t.kind, v_version, false);
  if v_refusal is not null then
    raise exception '%', v_refusal using errcode = case when v_refusal = 'alias_reserved' then 'PT409' else '22023' end;
  end if;
  if not atum_private.alias_open_to(a, p_owner) then
    raise exception 'alias_unavailable' using errcode = 'PT409';
  end if;
  if exists (select 1 from atum_private.aliases where principal = t.id and state = 'assigned') then
    raise exception 'alias_rename_unavailable' using errcode = 'PT409';  -- a second handle is a rename
  end if;
  v_from := a.state;
  v_holder := a.holder;
  update atum_private.aliases set state = 'assigned', principal = t.id, holder = null,
      generation = generation + 1, policy_version = v_version, updated_at = now()
    where handle = h returning * into a;
  insert into atum_private.alias_events (handle, action, from_state, to_state, generation, principal,
      holder, actor_principal, request, policy_version)
    values (h, 'claim', v_from, 'assigned', a.generation, t.id, v_holder, p_owner, p_request, v_version);
  return atum_private.alias_result(a);
end $$;

-- ── 1–2. The rename ────────────────────────────────────────────────────────────────────
-- Lock order as a claim's (request, owner, target, new name's row, target's advisory lock),
-- then the old name's row. The old row is assigned, so it is never another change's new
-- name, and two renames cannot wait on each other.
create function atum.alias_rename(p_owner uuid, p_target uuid, p_from text, p_handle text, p_request uuid)
returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  h text := atum_private.alias_normalize(p_handle);
  v_old text := atum_private.alias_normalize(p_from);
  v_version int := atum_private.alias_policy_version();
  v_release uuid;
  v_refusal text;
  v_from text;
  v_holder uuid;
  v_last timestamptz;
  t atum.principals;
  a atum_private.aliases;
  o atum_private.aliases;
  e atum_private.alias_events;
begin
  if h is null or v_old is null or p_owner is null or p_target is null or p_request is null then
    raise exception 'alias_invalid' using errcode = '22023';
  end if;
  v_release := md5('alias-rename-release:' || p_request::text)::uuid;
  perform atum_private.alias_request_lock(p_owner::text, p_request);
  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active' for share;
  if not found then raise exception 'alias_denied' using errcode = '42501'; end if;
  if (select approved_at from atum_private.alias_policy_versions where version = v_version) is null then
    raise exception 'alias_claims_closed' using errcode = '42501';
  end if;
  t := atum_private.alias_target(p_target);
  if t.kind in ('app', 'organization') or (t.kind = 'human' and t.id <> p_owner)
    or (t.kind = 'agent' and not exists (select 1 from atum.matrix_agents m
      where m.principal = t.id and m.owner = p_owner and m.app_id is null)) then
    raise exception 'alias_denied' using errcode = '42501';
  end if;
  a := atum_private.alias_lock(h);
  perform pg_advisory_xact_lock(hashtextextended('alias-principal:' || t.id::text, 154));

  -- A request already applied returns what it returned then; the same request id for a
  -- different change is a conflict.
  select * into e from atum_private.alias_events where request = p_request and actor_principal = p_owner;
  if found then
    if e.action <> 'rename' or e.handle <> h or e.principal is distinct from t.id
      or not exists (select 1 from atum_private.alias_events r
        where r.request = v_release and r.actor_principal = p_owner and r.handle = v_old) then
      raise exception 'alias_request_conflict' using errcode = 'PT409';
    end if;
    return jsonb_build_object('handle', e.handle, 'state', e.to_state, 'principal', e.principal,
      'generation', e.generation, 'previous', v_old, 'replayed', true);
  end if;

  if h = v_old then raise exception 'alias_rename_same' using errcode = '22023'; end if;
  select * into o from atum_private.aliases where principal = t.id and state = 'assigned' for update;
  if not found or o.handle <> v_old then
    raise exception 'alias_rename_conflict' using errcode = 'PT409';
  end if;
  select max(created_at) into v_last from atum_private.alias_events
    where action = 'rename' and principal = t.id and to_state = 'assigned' and actor_principal is not null;
  if v_last > now() - interval '30 days' then
    raise exception 'alias_rename_too_soon' using errcode = 'PT429',
      detail = greatest(1, ceil(extract(epoch from (v_last + interval '30 days' - now()))))::bigint::text;
  end if;
  v_refusal := atum_private.alias_refusal(h, t.kind, v_version, false);
  if v_refusal is not null then
    raise exception '%', v_refusal using errcode = case when v_refusal = 'alias_reserved' then 'PT409' else '22023' end;
  end if;
  if not atum_private.alias_open_to(a, p_owner) then
    raise exception 'alias_unavailable' using errcode = 'PT409';
  end if;

  -- The old name first: one assigned handle per principal (0154's index) holds throughout.
  update atum_private.aliases set state = 'held_unassigned', principal = null, holder = p_owner,
      held_until = now() + interval '30 days', updated_at = now()
    where handle = o.handle;
  insert into atum_private.alias_events (handle, action, from_state, to_state, generation, previous_principal,
      holder, actor_principal, request, policy_version)
    values (o.handle, 'rename', 'assigned', 'held_unassigned', o.generation, t.id, p_owner, p_owner, v_release,
      v_version);
  v_from := a.state;
  v_holder := a.holder;
  update atum_private.aliases set state = 'assigned', principal = t.id, holder = null,
      generation = generation + 1, policy_version = v_version, updated_at = now()
    where handle = h returning * into a;
  insert into atum_private.alias_events (handle, action, from_state, to_state, generation, principal,
      holder, actor_principal, request, policy_version)
    values (h, 'rename', v_from, 'assigned', a.generation, t.id, v_holder, p_owner, p_request, v_version);
  return atum_private.alias_result(a) || jsonb_build_object('previous', o.handle);
end $$;

revoke all on function atum_private.alias_hold_window(), atum_private.alias_open_to(atum_private.aliases, uuid),
  atum_private.alias_check_for(text, text, uuid)
  from public, anon, authenticated, service_role;
revoke all on function atum.alias_rename(uuid, uuid, text, text, uuid) from public, anon, authenticated;
grant execute on function atum.alias_rename(uuid, uuid, text, text, uuid) to service_role;
