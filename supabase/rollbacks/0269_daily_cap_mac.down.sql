-- 0269 rollback: remove the Matrix Mac daily-cap hold and restore 0268's spend helper.
--
-- Restores `atum_private.matrix_model_daily_spend(uuid,date)` byte for byte from the 0268 text
-- (md5 ff566c7fe1787c19d8b2e83f647da3e0) and drops `atum.matrix_model_hold(uuid,uuid,bigint,text)`
-- and `atum_private.matrix_model_usage_attributions`.  The legacy 0268 attribution column
-- `atum.owner_managed_reservations.agent_principal` is not touched: it remains inert.
--
-- Refusals, all before any write:
--   * `unsafe_0269_rollback` for a partial state or a helper body that is not exactly the one this
--     migration wrote (tamper);
--   * `0269 rollback refused: attributed Mac holds exist` while any attribution row exists.
--     Dropping the helper and the attribution table while real Mac gateway spend is recorded would
--     silently return to the uncounted gap and lose the custody trail for open holds.  Finish or
--     settle/release the holds first; this file never deletes attribution rows to force a rollback.
--
-- Forward migration: supabase/migrations/0269_daily_cap_mac.sql.
begin;
-- Same bound as the up: a rollback racing a live Mac admission fails fast instead of waiting on DDL.
set local lock_timeout = '10s';

do $rollback$
declare
  v_table boolean := to_regclass('atum_private.matrix_model_usage_attributions') is not null;
  v_function boolean := to_regprocedure('atum.matrix_model_hold(uuid,uuid,bigint,text)') is not null;
  actual text;
begin
  if not v_table and not v_function then
    -- Already rolled back: the helper must be exactly 0268's body.
    select md5(prosrc) into actual from pg_proc
      where oid = 'atum_private.matrix_model_daily_spend(uuid,date)'::regprocedure;
    if actual is distinct from 'ff566c7fe1787c19d8b2e83f647da3e0' then
      raise exception 'unsafe_0269_rollback: rolled-back spend helper body changed (%)', coalesce(actual, 'missing');
    end if;
    return;
  end if;
  if v_table <> v_function then
    raise exception 'unsafe_0269_rollback: partial 0269 state';
  end if;
  select md5(prosrc) into actual from pg_proc
    where oid = 'atum_private.matrix_model_daily_spend(uuid,date)'::regprocedure;
  if actual is distinct from '964b9a963de0be0e5dbc4561dfa36282' then
    raise exception 'unsafe_0269_rollback: spend helper changed (%)', coalesce(actual, 'missing');
  end if;
  if exists (select 1 from atum_private.matrix_model_usage_attributions) then
    raise exception '0269 rollback refused: attributed Mac holds exist';
  end if;
end
$rollback$;

-- 0268's helper, verbatim.
create or replace function atum_private.matrix_model_daily_spend(p_agent uuid, p_day date)
returns jsonb language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_start timestamptz; v_end timestamptz;
  v_cloud_settled numeric; v_cloud_held numeric; v_mac_settled numeric; v_mac_held numeric;
  v_committed numeric;
begin
  if p_agent is null or p_day is null then raise exception 'matrix_invalid'; end if;
  v_start := p_day::timestamp at time zone 'Asia/Ho_Chi_Minh';
  v_end := (p_day + 1)::timestamp at time zone 'Asia/Ho_Chi_Minh';

  select coalesce(sum(coalesce(c.charged_micro_protons, 0)), 0),
         coalesce(sum(coalesce(c.charged_micro_protons, c.ceiling_micro_protons) - coalesce(c.charged_micro_protons, 0)), 0)
    into v_cloud_settled, v_cloud_held
  from atum.cloud_admission_model_calls c
  join atum.cloud_admission_reservations r on r.id = c.reservation
  where r.agent = p_agent and c.created_at >= v_start and c.created_at < v_end;

  -- Authorization time is the day key, matching the cloud call's created_at: an attempt authorized
  -- at 23:59:59.999 finishes in the old day; one at 00:00:00.000 belongs to the new day.
  select coalesce(sum(case when a.status = 'completed' then
             atum_private.proton_charge(
               case when r.provider = 'openrouter'
                 then ceil(coalesce(a.provider_cost_usd, 0) * 1000000)::bigint
                 else ((coalesce(a.prompt_cache_hit_tokens, 0) * r.rate_cache_hit_100_picodollars
                   + coalesce(a.prompt_cache_miss_tokens, 0) * r.rate_cache_miss_100_picodollars
                   + coalesce(a.completion_tokens, 0) * r.rate_output_100_picodollars) + 9999) / 10000 end,
               h.usd_vnd_rate, h.markup_bps) * 1000000
           else 0 end), 0),
         coalesce(sum(case when a.status = 'authorized' then
             atum_private.proton_charge(
               (((a.request_bytes::bigint + 4096) * r.rate_cache_miss_100_picodollars
                 + r.max_aggregate_output_tokens::bigint * r.rate_output_100_picodollars) + 9999) / 10000,
               h.usd_vnd_rate, h.markup_bps) * 1000000
           else 0 end), 0)
    into v_mac_settled, v_mac_held
  from atum.owner_managed_provider_attempts a
  join atum.owner_managed_reservations r on r.id = a.reservation_id
  join atum_private.proton_usage_holds h on h.reservation_id = r.id
  where r.agent_principal = p_agent and a.created_at >= v_start and a.created_at < v_end;

  v_committed := v_cloud_settled + v_cloud_held + v_mac_settled + v_mac_held;
  return jsonb_build_object(
    'day', to_char(p_day, 'YYYY-MM-DD'),
    'cloudSettledMicroProtons', v_cloud_settled,
    'cloudHeldMicroProtons', v_cloud_held,
    'macSettledMicroProtons', v_mac_settled,
    'macHeldMicroProtons', v_mac_held,
    'settledMicroProtons', v_cloud_settled + v_mac_settled,
    'heldMicroProtons', v_cloud_held + v_mac_held,
    'committedMicroProtons', v_committed,
    'usedProtons', ceil(v_committed / 1000000)::bigint);
end
$$;

drop function if exists atum.matrix_model_hold(uuid,uuid,bigint,text);
drop table if exists atum_private.matrix_model_usage_attributions;

commit;
