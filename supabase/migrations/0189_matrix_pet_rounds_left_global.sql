-- 0189: the pet-hatch rounds a person is told they have also respect the platform-wide
-- safety cap.
--
-- 0171 enforces two limits when a new subsidized draft round is reserved
-- (atum.matrix_pet_draft_reserve): at most 3 rounds per person per UTC day, and at most
-- matrix_pet_subsidy_policy.daily_limit rounds per UTC day across everyone. But
-- atum.matrix_pet_rounds_left only reported the per-person allowance. Once the global cap
-- was spent, the catalog still told every person "3 rounds left" and the next draft was
-- refused (gateway 429 atum_pet_daily_limit), which the desktop could only report as a
-- generic "try again" failure.
--
-- rounds_left now returns the smaller of the two allowances, so the desktop can say
-- honestly that free designs are not available before anyone tries. The reserve function,
-- both caps and their values are unchanged; reserve stays the only authority (rounds_left
-- is advisory and can race it). No money moves here: drafts are platform-paid and the
-- customer is charged only when a finished pet is published.
begin;

create or replace function atum.matrix_pet_rounds_left(p_owner uuid) returns integer
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare
  policy atum_private.matrix_pet_subsidy_policy;
  today timestamptz:=date_trunc('day',now() at time zone 'UTC') at time zone 'UTC';
  personal integer;
  everyone integer;
begin
  perform atum_private.matrix_pet_owner(p_owner);
  select * into policy from atum_private.matrix_pet_subsidy_policy where singleton;
  if not found or not policy.enabled then return 0; end if;
  select count(*)::integer into personal from atum_private.matrix_pet_draft_rounds
    where owner=p_owner and created_at>=today;
  select count(*)::integer into everyone from atum_private.matrix_pet_draft_rounds
    where created_at>=today;
  return greatest(0,least(3-personal,policy.daily_limit-everyone));
end $$;

-- create or replace keeps 0171's grants; restate them so the boundary is explicit here.
revoke all on function atum.matrix_pet_rounds_left(uuid) from public,anon,authenticated;
grant execute on function atum.matrix_pet_rounds_left(uuid) to service_role;

commit;
