-- Public handles for people the caller already knows, in one bounded batch (owner request
-- 2026-11-05: "handle names to show below display names - everywhere including search ...
-- when we already know who it is, only need display name, otherwise include handle").
--
-- The directory answers handle -> holder (0154, 0177). A client that holds a contact's Matrix
-- ID but has never searched for that person has no way to ask the reverse: which public
-- handle does this Matrix user have. This adds that single reverse read, and only for
-- people the signed-in owner is already tied to, so it cannot be used to walk the directory:
--
--   * the owner themself and the owner's own assistants (matrix_agents.owner), and
--   * people who are active members of a company the owner is an active member of.
--
-- Nothing here reads a Matrix room. People who merely share a Matrix room with the owner are
-- confirmed by the Shell against Synapse (spec/public-handles/v1.1); this function reports,
-- for every requested ID, the handle it would reveal and whether the SQL-known relationships
-- already allow it (`linked`). The Shell is the only caller and withholds the handle of any
-- person who is neither `linked` nor in a room with the owner. A requested ID that is not
-- recorded, whose holder is not a live principal, or that holds no assigned handle answers
-- `handle: null`: unknown, suspended and handle-less people are indistinguishable.
--
-- Bounded like its siblings (0177): up to 50 distinct Matrix IDs per request, each in the
-- grammar 0177 stores and the 255-byte Matrix limit; per-owner budgets of 30 requests in ten
-- minutes and 300 a day on atum.check_rate_limit; a spent budget is SQLSTATE PT429 with the
-- seconds to wait in DETAIL (0150's convention), answered by the Shell as 429 Retry-After.
--
-- Functions (atum, service_role only):
--   alias_directory_contacts   {caller, contacts:[{matrixUser, handle, linked}]} in request order
-- Function (atum_private, internal):
--   alias_contacts_bound       the per-owner budgets
-- No table changes. Rollback: supabase/rollbacks/0405_alias_directory_contacts.down.sql.
--
-- Functions name pg_temp last; an empty search_path still searches the caller's temporary
-- schema first for type names (0142 explains).
begin;

create function atum_private.alias_contacts_bound(p_owner uuid) returns void
language plpgsql security invoker set search_path = pg_catalog, pg_temp as $$
declare
  bound record;
  verdict record;
  retry integer := 0;
begin
  if p_owner is null then raise exception 'alias_invalid' using errcode = '22023'; end if;
  for bound in select b.window_seconds, b.limit_count from (values (600, 30), (86400, 300))
      as b(window_seconds, limit_count)
  loop
    select * into verdict from atum.check_rate_limit(
      'alias-directory-contacts-' || bound.window_seconds::text || ':' || p_owner::text,
      bound.limit_count, bound.window_seconds);
    if not verdict.allowed then retry := greatest(retry, verdict.retry_after_seconds); end if;
  end loop;
  if retry > 0 then
    raise exception 'alias_rate_limited' using errcode = 'PT429', detail = retry::text;
  end if;
end $$;

create function atum.alias_directory_contacts(p_owner uuid, p_matrix_users text[]) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_caller text;
begin
  -- Input first: a malformed request spends no budget and reads nothing.
  if p_owner is null or p_matrix_users is null or cardinality(p_matrix_users) not between 1 and 50
    or array_ndims(p_matrix_users) <> 1
    or exists (select 1 from unnest(p_matrix_users) u
      where u is null or length(u) > 255
        or u !~ '^@[a-z0-9._=/-]{1,255}:[A-Za-z0-9.-]{1,253}(:[0-9]{1,5})?$')
    or (select count(distinct u) from unnest(p_matrix_users) u) <> cardinality(p_matrix_users) then
    raise exception 'alias_invalid' using errcode = '22023';
  end if;
  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active';
  if not found then raise exception 'alias_denied' using errcode = '42501'; end if;
  perform atum_private.alias_contacts_bound(p_owner);

  select u.matrix_user into v_caller from atum_private.human_matrix_users u
    join atum.principal_identities i on i.principal = u.principal and i.issuer = u.issuer and i.subject = u.mas_user
    where u.principal = p_owner;

  return jsonb_build_object(
    'caller', to_jsonb(v_caller),
    'contacts', (
      select jsonb_agg(jsonb_build_object(
          'matrixUser', r.matrix_user,
          'handle', to_jsonb(r.handle),
          'linked', r.linked) order by r.ord)
      from (
        select req.matrix_user, req.ord, t.handle,
          coalesce(t.principal is not null and (
            t.principal = p_owner
            or t.agent_owner = p_owner
            or exists (select 1 from atum_private.company_memberships mine
              join atum_private.company_memberships theirs on theirs.company = mine.company
              where mine.member = p_owner and mine.state = 'active'
                and theirs.member = t.principal and theirs.state = 'active')), false) as linked
        from unnest(p_matrix_users) with ordinality as req(matrix_user, ord)
        left join lateral (
          -- The holder of this Matrix ID, a person (0177) or an agent or app proxy (0132),
          -- and only when that principal is live and holds an assigned handle (0154).
          select p.id as principal, a.handle, c.agent_owner
          from (
            select u.principal, null::uuid as agent_owner from atum_private.human_matrix_users u
              join atum.principal_identities i on i.principal = u.principal and i.issuer = u.issuer and i.subject = u.mas_user
              where u.matrix_user = req.matrix_user
            union all
            select m.principal, m.owner from atum.matrix_agents m where m.matrix_user = req.matrix_user
          ) c
          join atum.principals p on p.id = c.principal
          left join atum_private.aliases a on a.principal = p.id and a.state = 'assigned'
            and atum_private.alias_principal_live(p)
        ) t on true
      ) r
    )
  );
end $$;

revoke all on function atum_private.alias_contacts_bound(uuid) from public, anon, authenticated, service_role;
revoke all on function atum.alias_directory_contacts(uuid, text[]) from public, anon, authenticated;
grant execute on function atum.alias_directory_contacts(uuid, text[]) to service_role;

commit;
