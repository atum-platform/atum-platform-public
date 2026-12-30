-- Rollback of 0154_alias_directory.sql. Run once, in one transaction:
--   psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -1 -f supabase/rollbacks/0154_alias_directory.down.sql
-- It removes the alias directory, its naming policy and its functions. Nothing else
-- depends on them (0154 changed no existing table or function). It refuses once the
-- directory has any history beyond the migration's own three holds: aliases are
-- permanent tombstones with generations that must never restart, so a directory in use
-- is exported and a forward fix written instead.

do $$ begin
  if exists (select 1 from atum_private.alias_events where actor_operator is distinct from 'migration:0154')
    or exists (select 1 from atum_private.alias_policy_versions where approved_at is not null) then
    raise exception '0154 rollback refused: the alias directory has been used; export it and fix forward';
  end if;
end $$;

drop function atum.alias_policy_approve(text, int);
drop function atum.alias_operator_release(text, text, bigint, text, uuid);
drop function atum.alias_operator_quarantine(text, text, bigint, text, uuid);
drop function atum.alias_operator_assign(text, text, uuid, bigint, text, boolean, uuid);
drop function atum.alias_operator_hold(text, text, uuid, text, uuid);
drop function atum.alias_operator_reserve(text, text, text, uuid);
drop function atum.alias_claim(uuid, uuid, text, uuid);
drop function atum.alias_of(uuid);
drop function atum.alias_lookup(text);
drop function atum.alias_check(text, text);
drop function atum_private.alias_target(uuid);
drop function atum_private.alias_principal_live(atum.principals);
drop function atum_private.alias_valid_operator(text, text, uuid);
drop function atum_private.alias_lock(text);
drop function atum_private.alias_replay(uuid, text, uuid, text, text, uuid);
drop function atum_private.alias_request_lock(text, uuid);
drop function atum_private.alias_result(atum_private.aliases);
drop function atum_private.alias_policy_version();
drop table atum_private.alias_policy_exceptions;
drop table atum_private.alias_events;
drop table atum_private.aliases;
drop function atum_private.alias_guard();
drop function atum_private.alias_refusal(text, text, int, boolean);
drop function atum_private.alias_reserved_root(text, int);
drop function atum_private.alias_normalize(text);
drop table atum_private.alias_reserved_roots;
drop table atum_private.alias_policy_versions;
