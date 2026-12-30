-- 0251: the line-up is open on cloud for every funding source (owner 2026-10-20: "Nhật Thực should be available
-- to all", on Mac and in the cloud, trial included; Nguyệt Thực stays the default; the trial pot bounds the cost).
--
-- What this changes: ONE data row. `cloud_dispatch_policy.aliases` moves from ["default"] to
-- ["default","nguyet-thuc","nhat-thuc"]. That row is the only gate in front of a named alias:
--   * matrix_model_eligibility (0226) refuses any alias the row does not name, for the 1.1 write, the 1.3 cloud
--     write (0249) and grant resolution alike, so a client could never pick what dispatch refuses;
--   * matrix_model_apply_grant (0226) mints the agent's chosen alias/effort into the grant from the same
--     snapshot, whatever funds the turn (trial, paid access, wallet): the funding source is never an input.
-- No wire value changes, so there is no contract change. `atum.cloud-first-use/1` `trial.terms.modelAliases` stays
-- exactly ["default"] and `cloud_trial_offers.model_alias` stays 'default': in the trial offer "default" is the
-- neutral alias for "the model the agent is set to", the alias dispatch has always been asked for, and admission
-- (atum.cloud_admission_reserve / cloud_admission_model_reserve) never compares an offer's alias with the grant's.
-- The model grant on the wire already names the single alias it covers (cloud-execution 1.10).
--
-- Hold sizing: a turn's hold is `cloud_dispatch_policy.model_ceiling_micro_protons` for every alias; the grant's
-- maxTurnMicroProtons is least(catalogue max_turn, that ceiling) (0226/0242 snapshot), and the gateway refuses a
-- call whose ceiling exceeds either. So a turn can never spend more than its hold, provided the hold is at least the
-- largest max_turn of an alias it may run. This migration refuses unless that holds for the whole line-up:
-- production's 20,000,000,000 micro-Protons ceiling covers Nhật Thực's 19,626,624,000 (98.1%).
--
-- Order: apply ONLY after the controller that accepts line-up (1.10) grants is deployed, otherwise a cloud turn
-- whose agent chose Nhật Thực is refused by the controller. Then the Shell flag. See ORDER.md.
-- Source-only until the owner authorizes the apply. Rollback: supabase/rollbacks/0251_lineup_open_cloud.down.sql.
begin;

do $$
declare dispatch atum_private.cloud_dispatch_policy; largest bigint;
begin
  if not exists(select 1 from atum_private.matrix_model_policy
      where singleton and active
        and policy_digest='489e82bcce6008fd0cae824623b3e323bf7a8820a18e34bf8bab815f7999d7a0')
    or (select count(*) from atum_private.matrix_model_catalog
      where alias in ('nguyet-thuc','nhat-thuc') and active)<>2 then
    raise exception '0251 refused: 0242 (managed model line-up) must be applied first';
  end if;
  if to_regclass('atum_private.matrix_model_destination_state') is null
    or to_regprocedure('atum.matrix_model_destination_write(uuid,uuid,jsonb)') is null then
    raise exception '0251 refused: 0249 (model destination choice) must be applied first';
  end if;

  -- A source-only fresh replay has no operational dispatch row; the runtime stays policy-disabled there and this
  -- migration has nothing to widen. When a row exists it must be the Default-only fence (or already this result).
  select * into dispatch from atum_private.cloud_dispatch_policy where singleton;
  if found then
    if dispatch.aliases not in ('["default"]'::jsonb,'["default","nguyet-thuc","nhat-thuc"]'::jsonb) then
      raise exception '0251 refused: dispatch aliases are neither ["default"] nor the line-up (%)',dispatch.aliases;
    end if;
    select max(max_turn_micro_protons) into largest from atum_private.matrix_model_catalog where active;
    if dispatch.model_ceiling_micro_protons<largest then
      raise exception '0251 refused: the per-turn hold % is below the line-up largest turn %',
        dispatch.model_ceiling_micro_protons,largest;
    end if;
  end if;
end $$;

update atum_private.cloud_dispatch_policy
  set aliases='["default","nguyet-thuc","nhat-thuc"]'::jsonb,updated_at=clock_timestamp()
  where singleton and aliases<>'["default","nguyet-thuc","nhat-thuc"]'::jsonb;

do $$ begin
  if exists(select 1 from atum_private.cloud_dispatch_policy
      where not (singleton and aliases='["default","nguyet-thuc","nhat-thuc"]'::jsonb)
        or model_ceiling_micro_protons<(select max(max_turn_micro_protons) from atum_private.matrix_model_catalog where active))
  then raise exception '0251: dispatch result invalid'; end if;
end $$;

commit;
