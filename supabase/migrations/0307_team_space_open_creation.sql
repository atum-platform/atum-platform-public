-- 0307: Team Space company creation is open to every active person (owner decision, 2026-10-25).
--
-- Decision (owner, 2026-10-25, public launch): "open Team Space company creation to every account". 0248 closed creation
-- behind atum_private.company_creation_allowlist, a pilot gate that held exactly one owner row in production, so every other
-- person who opened Team Space (the surface is visible to every 0.20.17 desktop) got `company_creation_closed`.
--
-- What changes: atum_private.company_admitted(p_actor) answers true for any ACTIVE HUMAN principal that has a sign-in identity,
-- exactly the actor atum_private.company_actor (0166) already requires of every company command. An agent, an app, an
-- organization, a deleted or unknown principal is NOT admitted. It is the only function body this migration touches; it is read
-- by the create gate in atum.company_workspace_command_v11 (0248:404) and by the advisory `canCreate` of the list answer
-- (0248:264). A replayed create is still answered before admission is evaluated, as 0248 designed.
--
-- What does not change (all inside the command, untouched): the per-person limits of ten companies created and a hundred
-- memberships (`matrix_company_limit`, 429), the invite budget (10 failed lookups per 10 minutes, 50 per day), the admin-first
-- invitation rules, and every membership/offboarding rule of 0248, 0276-0279 and 0286. The allowlist table stays, empty or not:
-- nothing reads it any more, so existing rows are harmless and the rollback below turns the pilot gate back on with them.
--
-- The guard refuses anything but 0248's reviewed body (md5 of its source), so a later lane that changed it must rebase here.
-- Rollback: supabase/rollbacks/0307_team_space_open_creation.down.sql.
begin;
set local lock_timeout = '5s';

do $$
begin
  if to_regprocedure('atum_private.company_admitted(uuid)') is null
    or md5((select prosrc from pg_proc where oid = to_regprocedure('atum_private.company_admitted(uuid)')))
      is distinct from '554173803050501754ace13456c25dc1' then
    raise exception '0307 refused: company_admitted is not 0248''s reviewed body';
  end if;
end $$;

create or replace function atum_private.company_admitted(p_actor uuid) returns boolean
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select exists (
    select 1 from atum.principals p
      join atum.principal_identities i on i.principal=p.id
     where p.id=p_actor and p.kind='human' and p.state='active')
$$;

-- A marker the test suites read to tell the open gate from the pilot gate (0248 asserts the closed one before this).
comment on function atum_private.company_admitted(uuid) is
  '0307: any active human with a sign-in identity; the pilot allowlist (0248) is no longer read';

commit;
