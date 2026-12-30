-- People's Matrix user IDs for the alias directory, behind per-owner limits (public launch
-- G4-18a and G4-14; the desktop's add-a-friend, new-group and invite searches, G1-17u).
--
-- atum.alias_lookup (0154) returns a Matrix user ID only for agents and app proxies, read
-- from atum.matrix_agents. Nothing recorded a person's own Matrix user ID, so a person found
-- by their @handle came back with "matrixUser": null and could not be messaged.
--
-- A person's Matrix user ID is MAS's username for their account on the homeserver: for new
-- people the opaque @user-<32 hex> (deploy/chat/signup.py), for older accounts whatever
-- localpart MAS holds. The platform never derives it. The shell reads it from MAS's admin
-- API for the MAS-resolved owner (their verified issuer and subject, never a value a client
-- sent) and records it here the first time that person signs in or uses the directory;
-- an operator backfill records people who have not been back since
-- (scripts/matrix-authority/human-matrix-users-backfill.mjs).
--
-- The native directory reads through two owner-bound entry points. Each counts against the
-- signed-in owner before it answers (30 in ten minutes and 200 a day, separately for
-- lookups and for availability checks), so handles cannot be harvested into Matrix IDs; a
-- refusal is SQLSTATE PT429 with the seconds to wait in DETAIL (0150's convention), which
-- the shell answers as 429 with Retry-After. The bounded lookup is 0154's lookup with one
-- addition: an assigned handle whose holder is a live person carries that person's recorded
-- ID (null until it is recorded), exactly where it carries an agent's. A handle that is
-- free, held, reserved, quarantined, or whose holder is suspended still reveals nothing.
-- 0154's own functions are unchanged, so a person's ID is never answered unbounded.
--
-- Tables (atum_private, reached only through the functions below):
--   human_matrix_users           one row per person: their MAS identity and Matrix user ID.
--                                Written once. A Matrix ID never changes, so a different
--                                value for the same person is refused, never overwritten.
-- Functions (atum, service_role only):
--   matrix_human_user_recorded   whether a person's ID is recorded (asked before any MAS read)
--   matrix_human_user_record     records it, idempotently, for an active person's own identity
--   matrix_human_users_pending   one issuer's active people still unrecorded, for the backfill
--   alias_directory_check        0154's alias_check, within the owner's check budget
--   alias_directory_lookup       0154's alias_lookup, within the owner's lookup budget, with a
--                                person's recorded ID as their matrixUser
-- Function (atum_private, internal):
--   alias_directory_bound        the per-owner directory limits, on atum.check_rate_limit
-- Nothing else changes. Rollback: supabase/rollbacks/0177_human_matrix_users.down.sql.
--
-- Functions name pg_temp last; an empty search_path still searches the caller's temporary
-- schema first for type names (0142 explains).
begin;

create table atum_private.human_matrix_users (
  principal uuid primary key references atum.principals (id),
  issuer text not null,
  mas_user text not null check (mas_user ~ '^[0-9A-Za-z]{1,64}$'),
  -- The grammar the shell accepts from MAS (matrix-authority.ts, userMatrixId).
  matrix_user text not null check (length(matrix_user) <= 1024
    and matrix_user ~ '^@[a-z0-9._=/-]{1,255}:[A-Za-z0-9.-]{1,253}(:[0-9]{1,5})?$'),
  recorded_at timestamptz not null default now(),
  unique (issuer, mas_user),
  unique (matrix_user),
  foreign key (issuer, mas_user) references atum.principal_identities (issuer, subject)
);
alter table atum_private.human_matrix_users enable row level security;
revoke all on atum_private.human_matrix_users from public, anon, authenticated, service_role;

create function atum.matrix_human_user_recorded(p_owner uuid) returns boolean
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select exists (select 1 from atum_private.human_matrix_users where principal = p_owner)
$$;

-- p_mas_user and p_issuer are the owner's own MAS identity, as resolved by
-- matrix_resolve_principal; p_matrix_user is what MAS's admin API holds for it. The person
-- must be active and the identity theirs; an agent's MAS account is never a person's.
create function atum.matrix_human_user_record(p_owner uuid, p_issuer text, p_mas_user text, p_matrix_user text)
returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare h atum_private.human_matrix_users;
begin
  if p_owner is null or p_issuer is null or length(p_issuer) not between 1 and 2048
    or p_mas_user is null or p_mas_user !~ '^[0-9A-Za-z]{1,64}$'
    or p_matrix_user is null or length(p_matrix_user) > 1024
    or p_matrix_user !~ '^@[a-z0-9._=/-]{1,255}:[A-Za-z0-9.-]{1,253}(:[0-9]{1,5})?$' then
    raise exception 'matrix_invalid';
  end if;
  -- The identity lock of 0132, taken before the person's row as principal resolution does.
  perform pg_advisory_xact_lock(hashtextextended(jsonb_build_array(p_issuer, p_mas_user)::text, 132));
  perform 1 from atum.principal_identities i join atum.principals p on p.id = i.principal
    where i.issuer = p_issuer and i.subject = p_mas_user and i.principal = p_owner
      and p.kind = 'human' and p.state = 'active'
    for share of p;
  if not found or exists (select 1 from atum.matrix_agents m where m.issuer = p_issuer and m.mas_user = p_mas_user) then
    raise exception 'matrix_denied';
  end if;
  select * into h from atum_private.human_matrix_users where principal = p_owner;
  if found then
    if h.issuer <> p_issuer or h.mas_user <> p_mas_user or h.matrix_user <> p_matrix_user then
      raise exception 'matrix_conflict' using errcode = 'PT409';
    end if;
    return jsonb_build_object('matrixUser', h.matrix_user, 'replayed', true);
  end if;
  -- One recording per Matrix ID at a time: someone else recording the same ID concurrently
  -- waits here, then finds it below (PT409) instead of meeting the unique index.
  perform pg_advisory_xact_lock(hashtextextended('human-matrix-user:' || p_matrix_user, 177));
  -- Another account's Matrix ID is never recorded as this person's.
  if exists (select 1 from atum_private.human_matrix_users where matrix_user = p_matrix_user)
    or exists (select 1 from atum.matrix_agents where matrix_user = p_matrix_user)
    or exists (select 1 from atum_private.company_room_services where matrix_user = p_matrix_user) then
    raise exception 'matrix_conflict' using errcode = 'PT409';
  end if;
  -- The two locks serialize every writer of this table; any unique violation left is the
  -- same refusal, never a different error.
  begin
    insert into atum_private.human_matrix_users (principal, issuer, mas_user, matrix_user)
      values (p_owner, p_issuer, p_mas_user, p_matrix_user) returning * into h;
  exception when unique_violation then
    raise exception 'matrix_conflict' using errcode = 'PT409';
  end;
  return jsonb_build_object('matrixUser', h.matrix_user, 'replayed', false);
end $$;

-- The operator backfill's work list: one issuer's active people with no recorded ID, in
-- principal order after p_after. Their MAS subjects go only to the operator's script.
create function atum.matrix_human_users_pending(p_issuer text, p_after uuid, p_limit int) returns jsonb
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
begin
  if p_issuer is null or length(p_issuer) not between 1 and 2048 or p_limit is null or p_limit not between 1 and 500 then
    raise exception 'matrix_invalid';
  end if;
  return (select coalesce(jsonb_agg(jsonb_build_object('principal', x.principal, 'masUser', x.subject)
      order by x.principal), '[]'::jsonb)
    from (select i.principal, i.subject from atum.principal_identities i join atum.principals p on p.id = i.principal
      where i.issuer = p_issuer and p.kind = 'human' and p.state = 'active'
        and (p_after is null or i.principal > p_after)
        and not exists (select 1 from atum_private.human_matrix_users h where h.principal = i.principal)
        and not exists (select 1 from atum.matrix_agents m where m.issuer = i.issuer and m.mas_user = i.subject)
      order by i.principal limit p_limit) x);
end $$;

-- ── Per-owner directory limits (G4-14) ─────────────────────────────────────────────────
-- Sized so a person never meets them: the desktop asks only when someone presses Find or
-- Check, never per keystroke. Lookups and checks have separate budgets, so choosing a
-- handle never stops anyone finding people. On the existing atum.check_rate_limit (0008,
-- 0023), as 0150's owner bounds are. A refused request changes nothing (the refusal rolls
-- back its transaction), so the client waits out Retry-After and asks again.
create function atum_private.alias_directory_bound(p_owner uuid, p_action text) returns void
language plpgsql security invoker set search_path = pg_catalog, pg_temp as $$
declare
  bound record;
  verdict record;
  known boolean := false;
  retry integer := 0;
begin
  if p_owner is null then raise exception 'alias_invalid' using errcode = '22023'; end if;
  for bound in select b.window_seconds, b.limit_count from (values
      ('lookup', 600, 30), ('lookup', 86400, 200),
      ('check', 600, 30), ('check', 86400, 200)) as b(action, window_seconds, limit_count)
    where b.action = p_action
  loop
    known := true;
    select * into verdict from atum.check_rate_limit(
      'alias-directory-' || p_action || '-' || bound.window_seconds::text || ':' || p_owner::text,
      bound.limit_count, bound.window_seconds);
    if not verdict.allowed then retry := greatest(retry, verdict.retry_after_seconds); end if;
  end loop;
  if not known then raise exception 'alias_invalid' using errcode = '22023'; end if;
  if retry > 0 then
    raise exception 'alias_rate_limited' using errcode = 'PT429', detail = retry::text;
  end if;
end $$;

-- A signed-in owner's availability check: 0154's alias_check, within their check budget.
create function atum.alias_directory_check(p_owner uuid, p_handle text, p_kind text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  perform atum_private.alias_directory_bound(p_owner, 'check');
  return atum.alias_check(p_handle, p_kind);
end $$;

-- A signed-in owner's lookup: 0154's alias_lookup, within their lookup budget, with one
-- addition. An assigned handle held by a live person (0154 answers it in full only then)
-- carries that person's recorded Matrix ID, read through their own identity row, or null
-- until it is recorded. Every other answer, and every agent's and app proxy's ID, is
-- 0154's unchanged.
create function atum.alias_directory_lookup(p_owner uuid, p_handle text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare r jsonb;
begin
  perform atum_private.alias_directory_bound(p_owner, 'lookup');
  r := atum.alias_lookup(p_handle);
  if r->>'state' = 'assigned' and r->>'kind' = 'human' then
    r := jsonb_set(r, '{matrixUser}', coalesce(to_jsonb((select u.matrix_user from atum_private.human_matrix_users u
      join atum.principal_identities i on i.principal = u.principal and i.issuer = u.issuer and i.subject = u.mas_user
      where u.principal = (r->>'principal')::uuid)), 'null'::jsonb));
  end if;
  return r;
end $$;

revoke all on function atum_private.alias_directory_bound(uuid, text) from public, anon, authenticated, service_role;
revoke all on function atum.matrix_human_user_recorded(uuid), atum.matrix_human_user_record(uuid, text, text, text),
  atum.matrix_human_users_pending(text, uuid, int), atum.alias_directory_check(uuid, text, text),
  atum.alias_directory_lookup(uuid, text)
  from public, anon, authenticated;
grant execute on function atum.matrix_human_user_recorded(uuid), atum.matrix_human_user_record(uuid, text, text, text),
  atum.matrix_human_users_pending(text, uuid, int), atum.alias_directory_check(uuid, text, text),
  atum.alias_directory_lookup(uuid, text)
  to service_role;

commit;
