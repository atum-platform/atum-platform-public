-- Rollback of 0217_cloud_admission_settlement.sql. Run once, in one transaction:
--   psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -1 -f supabase/rollbacks/0217_cloud_admission_settlement.down.sql
--
-- This restores 0158's reviewed normal-settlement body. It does not and cannot undo
-- reservations already settled at an allocated call's ceiling; those closes are immutable.
-- Roll the P1a controller back first so no newly enabled review can race this older rule.
begin;

do $$
begin
  if md5((select prosrc from pg_proc where oid =
      to_regprocedure('atum.cloud_admission_settle(uuid,text,jsonb,integer)')))
      is distinct from 'ce6416f7d0621e067184631cd97f3275' then
    raise exception '0217 rollback refused: cloud_admission_settle is not 0217''s body';
  end if;
end $$;

create or replace function atum.cloud_admission_settle(p_reservation uuid, p_key text, p_receipts jsonb, p_compute_seconds integer)
returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_res atum.cloud_admission_reservations;
  v_fp text := ledger._fingerprint(jsonb_build_array(p_receipts, p_compute_seconds));
  v_expected jsonb; v_charge bigint; v_expired_result jsonb;
begin
  if p_reservation is null or p_key is null or length(p_key) not between 1 and 200 or p_receipts is null
    or jsonb_typeof(p_receipts) <> 'array' or p_compute_seconds is null or p_compute_seconds < 0 then perform atum_private.cloud_fail('cloud_invalid'); end if;
  perform pg_advisory_xact_lock(hashtextextended('cloud_settle:' || p_reservation::text || ':' || p_key, 0));
  select * into v_res from atum.cloud_admission_reservations where id = p_reservation for update;
  if not found then perform atum_private.cloud_fail('cloud_invalid'); end if;
  if v_res.state = 'settled' then
    if v_res.settlement_key <> p_key or v_res.settlement_fingerprint <> v_fp then perform atum_private.cloud_fail('cloud_request_conflict'); end if;
    return v_res.settlement_result;
  end if;
  if v_res.expires_at <= clock_timestamp() then
    perform atum_private.cloud_admission_expire_one(p_reservation);
    -- This caller crossed the deadline while it held the row.  Commit the
    -- conservative close rather than raising and rolling it back; later calls
    -- see the durable expiry key and reject a different completion key.
    select settlement_result into v_expired_result from atum.cloud_admission_reservations where id = p_reservation;
    return v_expired_result;
  end if;
  if p_compute_seconds > v_res.compute_seconds then perform atum_private.cloud_fail('cloud_invalid'); end if;
  select coalesce(jsonb_agg(jsonb_build_object('requestKey', request_key, 'chargedMicroProtons', charged_micro_protons) order by request_key), '[]'::jsonb)
    into v_expected from atum.cloud_admission_model_calls where reservation = p_reservation;
  if exists(select 1 from atum.cloud_admission_model_calls where reservation = p_reservation and charged_micro_protons is null)
    or p_receipts <> v_expected then perform atum_private.cloud_fail('cloud_request_conflict'); end if;
  select coalesce(sum(charged_micro_protons), 0) into v_charge from atum.cloud_admission_model_calls where reservation = p_reservation;
  return atum_private.cloud_admission_close(v_res, p_key, v_fp, v_charge, p_compute_seconds);
end $$;

commit;
