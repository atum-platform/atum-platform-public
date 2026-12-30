-- P1b: completing a turn closes any already-allocated, still-unbilled model call at the
-- ceiling it held. This is the normal-completion equivalent of 0158's expiry fence.
--
-- Apply only after 0216_cloud_execution_status_active.sql. Rollback:
-- supabase/rollbacks/0217_cloud_admission_settlement.down.sql.
begin;

do $$
begin
  if md5((select prosrc from pg_proc where oid =
      to_regprocedure('atum.cloud_admission_settle(uuid,text,jsonb,integer)')))
      is distinct from 'fb7c253c3a5f5d9180eeec92c3da61d7' then
    raise exception '0217 refused: cloud_admission_settle is not 0158''s reviewed body';
  end if;
end $$;

create or replace function atum.cloud_admission_settle(p_reservation uuid, p_key text, p_receipts jsonb, p_compute_seconds integer)
returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_res atum.cloud_admission_reservations;
  v_fp text; v_received jsonb; v_expected jsonb; v_charge bigint; v_expired_result jsonb;
begin
  if p_reservation is null or p_key is null or length(p_key) not between 1 and 200 or p_receipts is null
    or jsonb_typeof(p_receipts) <> 'array' or p_compute_seconds is null or p_compute_seconds < 0 then perform atum_private.cloud_fail('cloud_invalid'); end if;
  perform pg_advisory_xact_lock(hashtextextended('cloud_settle:' || p_reservation::text || ':' || p_key, 0));
  select * into v_res from atum.cloud_admission_reservations where id = p_reservation for update;
  if not found then perform atum_private.cloud_fail('cloud_invalid'); end if;
  if v_res.state = 'open' and v_res.expires_at <= clock_timestamp() then
    perform atum_private.cloud_admission_expire_one(p_reservation);
    -- This caller crossed the deadline while it held the row. Commit the
    -- conservative close rather than raising and rolling it back; later calls
    -- see the durable expiry key and reject a different completion key.
    select settlement_result into v_expired_result from atum.cloud_admission_reservations where id = p_reservation;
    return v_expired_result;
  end if;
  select coalesce(jsonb_agg(jsonb_build_object('requestKey', request_key, 'chargedMicroProtons',
      coalesce(charged_micro_protons, ceiling_micro_protons)) order by request_key), '[]'::jsonb)
    into v_expected from atum.cloud_admission_model_calls where reservation = p_reservation;
  -- DA's wrappers may retry the exact pre-close body after this function has written the
  -- ceiling. Canonicalize only explicit null charges, preserving every other field and
  -- array position so malformed, missing, duplicate or reordered receipts still conflict.
  select coalesce(jsonb_agg(case
      when receipt->'chargedMicroProtons' = 'null'::jsonb and call_row.request_key is not null
        then jsonb_set(receipt, '{chargedMicroProtons}', to_jsonb(call_row.ceiling_micro_protons), false)
      else receipt end order by ordinal), '[]'::jsonb)
    into v_received
    from jsonb_array_elements(p_receipts) with ordinality as supplied(receipt, ordinal)
    left join atum.cloud_admission_model_calls call_row
      on call_row.reservation = p_reservation and call_row.request_key = receipt->>'requestKey';
  if v_res.state <> 'settled' and p_compute_seconds > v_res.compute_seconds then perform atum_private.cloud_fail('cloud_invalid'); end if;
  if v_received <> v_expected then perform atum_private.cloud_fail('cloud_request_conflict'); end if;
  v_fp := ledger._fingerprint(jsonb_build_array(v_received, p_compute_seconds));
  if v_res.state = 'settled' then
    if v_res.settlement_key <> p_key or v_res.settlement_fingerprint <> v_fp then perform atum_private.cloud_fail('cloud_request_conflict'); end if;
    return v_res.settlement_result;
  end if;
  update atum.cloud_admission_model_calls set charged_micro_protons = ceiling_micro_protons
    where reservation = p_reservation and charged_micro_protons is null;
  select coalesce(sum(charged_micro_protons), 0) into v_charge from atum.cloud_admission_model_calls where reservation = p_reservation;
  return atum_private.cloud_admission_close(v_res, p_key, v_fp, v_charge, p_compute_seconds);
end $$;

commit;
