-- Rollback of 0189_matrix_pet_rounds_left_global.sql.  Run once, in one transaction:
--   psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -1 -f supabase/rollbacks/0189_matrix_pet_rounds_left_global.down.sql
-- It restores 0171's atum.matrix_pet_rounds_left verbatim, and with it the gap: the count a
-- person is shown ignores the platform-wide daily_limit, so drafts are refused while the
-- catalog still reports rounds left.  No data changes; draft reservation is untouched.
begin;
create or replace function atum.matrix_pet_rounds_left(p_owner uuid) returns integer
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  perform atum_private.matrix_pet_owner(p_owner);
  if not (select enabled from atum_private.matrix_pet_subsidy_policy where singleton) then return 0; end if;
  return greatest(0,3-(select count(*)::integer from atum_private.matrix_pet_draft_rounds where owner=p_owner
    and created_at>=date_trunc('day',now() at time zone 'UTC') at time zone 'UTC'));
end $$;
revoke all on function atum.matrix_pet_rounds_left(uuid) from public,anon,authenticated;
grant execute on function atum.matrix_pet_rounds_left(uuid) to service_role;
commit;
