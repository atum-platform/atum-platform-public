-- Rollback of 0193_matrix_pet_credit_rounds.sql.  Run once, in one transaction:
--   psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -1 -f supabase/rollbacks/0193_matrix_pet_credit_rounds.down.sql
-- It restores 0171's atum.matrix_pet_draft_reserve and 0189's atum.matrix_pet_rounds_left
-- verbatim, and with them the defect: a paid hatch credit cannot be drafted with while the
-- subsidy is disabled or its daily caps are spent.  Take pet/hatch* off sale first, and
-- roll the Shell back first where possible.  A Shell left on fix/hatch-credit-delivery
-- keeps working: when the two-argument rounds_left is gone it falls back to the
-- one-argument form (free rounds only) and logs atum_matrix_pet_credit_rounds_unavailable.
--
-- It refuses once any credit-funded round exists: those rows are the only record of how
-- much of each credit's lifetime budget is spent, and dropping them would let every credit
-- draft again from zero after a roll-forward.  Roll forward instead.
begin;
set local lock_timeout = '5s';
-- No reserve or proof may commit between the check and the drops.
lock table atum_private.matrix_pet_draft_rounds, atum_private.matrix_pet_hatch_credits in exclusive mode;
do $$
begin
  if exists(select 1 from atum_private.matrix_pet_draft_rounds where credit_entitlement_id is not null) then
    raise exception '0193 rollback refused: credit-funded draft rounds exist; roll forward';
  end if;
end $$;

create or replace function atum.matrix_pet_draft_reserve(p_owner uuid,p_operation uuid,p_ceiling bigint) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.matrix_pet_draft_rounds; c uuid; rounds integer; today timestamptz:=date_trunc('day',now() at time zone 'UTC') at time zone 'UTC';
begin
  perform atum_private.matrix_pet_owner(p_owner);
  if p_operation is null or p_ceiling is null or p_ceiling not between 1 and 10000000000 then raise exception 'matrix_invalid'; end if;
  perform pg_advisory_xact_lock(hashtextextended('pet-subsidy-day',170));
  if not (select enabled from atum_private.matrix_pet_subsidy_policy where singleton) then raise exception 'pet_unavailable' using errcode='42501'; end if;
  select * into r from atum_private.matrix_pet_draft_rounds where operation=p_operation for update;
  if not found then
    select count(*) into rounds from atum_private.matrix_pet_draft_rounds where owner=p_owner and created_at>=today;
    if rounds>=3 or (select count(*) from atum_private.matrix_pet_draft_rounds where created_at>=today)>=
      (select daily_limit from atum_private.matrix_pet_subsidy_policy where singleton) then raise exception 'pet_daily_limit' using errcode='PT429'; end if;
    insert into atum_private.matrix_pet_draft_rounds(operation,owner) values(p_operation,p_owner) returning * into r;
  end if;
  if r.owner<>p_owner or r.expires_at<=now() or r.calls>=2 or r.reserved+p_ceiling>20000000000 then
    raise exception 'pet_draft_denied' using errcode='42501'; end if;
  update atum_private.matrix_pet_draft_rounds set calls=calls+1,reserved=reserved+p_ceiling where operation=p_operation;
  insert into atum_private.matrix_pet_draft_calls(operation,ceiling) values(p_operation,p_ceiling) returning reservation into c;
  return jsonb_build_object('reservation',c,'expiresAt',r.expires_at);
end $$;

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

drop function atum.matrix_pet_rounds_left(uuid,jsonb);
drop function atum_private.matrix_pet_credit_rounds_left(uuid);
drop function atum_private.matrix_pet_open_credit(uuid);
drop function atum_private.matrix_pet_free_rounds_left(uuid);
drop index atum_private.matrix_pet_draft_credit;
alter table atum_private.matrix_pet_draft_rounds drop column credit_entitlement_id;
drop table atum_private.matrix_pet_hatch_credits;
alter table atum_private.matrix_pet_subsidy_policy drop column credit_round_budget;

revoke all on function atum.matrix_pet_draft_reserve(uuid,uuid,bigint),atum.matrix_pet_rounds_left(uuid) from public,anon,authenticated;
grant execute on function atum.matrix_pet_draft_reserve(uuid,uuid,bigint) to service_role,ledger_service;
grant execute on function atum.matrix_pet_rounds_left(uuid) to service_role;
commit;
