-- IAP-2: Sandbox reconciliation after the 0570/0571 Apple forward port.
-- Shell submits freshly verified facts through apple_record_transaction_v12.
begin;
set local lock_timeout='5s';
set local statement_timeout='60s';

do $$ begin
  if to_regclass('atum_private.apple_refund_cycle_events') is null
    or to_regprocedure('atum.apple_refund_transaction(text,text,uuid)') is null
    or to_regprocedure('atum.apple_record_transaction_v12(text,text,uuid,jsonb,jsonb)') is null then
    raise exception '0576 requires the 0570/0571 Apple forward port';
  end if;
end $$;

-- Rotation stamp only. Nullable, no default: no table rewrite or backfill.
alter table atum_private.apple_transactions add column if not exists reconciliation_checked_at timestamptz;
create index if not exists apple_transactions_reconciliation
  on atum_private.apple_transactions(reconciliation_checked_at nulls first,updated_at,transaction_id)
  where environment='sandbox' and (state in ('received','needs_support')
    or support_reason='refund_reconciliation_required');

-- Claim up to p_limit flagged rows, least recently checked first, so long-lived
-- support rows cannot starve new ones. Allow app/webhook delivery to settle and
-- avoid immediately reclaiming rows checked by an overlapping operator or cron run.
create or replace function atum.apple_reconciliation_candidates(p_limit integer)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r jsonb; stamp timestamptz:=clock_timestamp();
begin
  if p_limit is null or p_limit not between 1 and 500 then raise exception 'apple_invalid'; end if;
  with claimed as (
    select t.environment,t.transaction_id,t.reconciliation_checked_at,t.updated_at
    from atum_private.apple_transactions t
    where t.environment='sandbox'
      and (t.state in ('received','needs_support') or t.support_reason='refund_reconciliation_required')
      and t.updated_at<stamp-interval '10 minutes'
      and (t.reconciliation_checked_at is null or t.reconciliation_checked_at<stamp-interval '10 minutes')
    order by t.reconciliation_checked_at nulls first,t.updated_at,t.transaction_id
    limit p_limit for update skip locked
  ), stamped as (
    -- One stamp per claim keeps the rotation order deterministic (ties fall back to updated_at).
    update atum_private.apple_transactions t set reconciliation_checked_at=stamp
    from claimed c where t.environment=c.environment and t.transaction_id=c.transaction_id
    returning t.environment,t.transaction_id,t.state,c.reconciliation_checked_at,c.updated_at
  )
  select coalesce(jsonb_agg(jsonb_build_object('environment',s.environment,'transactionId',s.transaction_id,
      'state',s.state) order by s.reconciliation_checked_at nulls first,s.updated_at,s.transaction_id),'[]'::jsonb)
    into r from stamped s;
  return r;
end $$;
revoke all on function atum.apple_reconciliation_candidates(integer) from public,anon,authenticated,service_role,ledger_service;
grant execute on function atum.apple_reconciliation_candidates(integer) to service_role;

-- Preserve 0571's locking, refund cycle and append-only ledger behavior. The
-- one new path fills an ambiguous same-date refund from fresh Sandbox facts.
create or replace function atum.apple_refund_transaction(p_environment text,p_transaction_id text,p_notification_uuid uuid)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare
  t atum_private.apple_transactions; n atum_private.apple_notifications;
  reversing boolean:=false; v_event_at timestamptz; facts jsonb;
  revocation_type text; percentage integer; fraction numeric; cycle_fraction numeric; cycle_size bigint;
  had_credit boolean; closed_cycle boolean:=false; reopened boolean;
  outstanding_total bigint; reinstated bigint:=0; refunded bigint:=0;
  target_paid bigint:=0; target_bonus bigint:=0; reason text;
begin
  if p_environment is null or p_environment not in ('sandbox','production') or p_transaction_id is null
    or p_transaction_id !~ '^[0-9]{1,32}$' then raise exception 'apple_invalid'; end if;
  insert into atum_private.apple_transactions(environment,transaction_id)
    values(p_environment,p_transaction_id) on conflict do nothing;
  select * into strict t from atum_private.apple_transactions
    where environment=p_environment and transaction_id=p_transaction_id for update;
  if p_notification_uuid is not null then
    select * into n from atum_private.apple_notifications where notification_uuid=p_notification_uuid;
    if not found or (n.environment,n.transaction_id) is distinct from (p_environment,p_transaction_id)
      or n.notification_type not in ('REFUND','REFUND_REVERSED') or n.signed_date is null then raise exception 'apple_invalid'; end if;
    if exists(select 1 from atum_private.apple_refund_deliveries where notification_uuid=p_notification_uuid)
      then return jsonb_build_object('recorded',true); end if;
    reversing:=n.notification_type='REFUND_REVERSED';
    facts:=n.evidence->'transaction';
  else
    -- Daily reconciliation persists verified revocation facts through v12 first.
    facts:=t.verified_facts;
  end if;
  v_event_at:=case when reversing then n.signed_date
    else coalesce(to_timestamp((facts->>'revocationDate')::numeric/1000),n.signed_date) end;
  if v_event_at is null then raise exception 'apple_invalid'; end if;
  had_credit:=t.paid_operation is not null or t.sandbox_operation is not null;
  if t.state='orphaned' or (had_credit and t.owner is null) then return jsonb_build_object('recorded',true); end if;

  if reversing then
    if v_event_at<=t.reversal_event_at or exists(select 1 from atum_private.apple_account_tokens
      where environment=t.environment and app_account_token=t.app_account_token and tombstoned_at is not null) then
      return jsonb_build_object('recorded',true);
    end if;
    t.reversal_event_at:=v_event_at;
    delete from atum_private.apple_refund_cycle_events e
      where e.environment=p_environment and e.transaction_id=p_transaction_id and e.event_at<=v_event_at;
    closed_cycle:=found;
  else
    revocation_type:=facts->>'revocationType';
    if facts->>'revocationPercentage' is not null then
      if facts->>'revocationPercentage' !~ '^[0-9]{1,6}$' then raise exception 'apple_invalid'; end if;
      percentage:=(facts->>'revocationPercentage')::integer;
      if percentage>100000 then raise exception 'apple_invalid'; end if;
    end if;
    -- Only unambiguous signed amounts participate in the automatic debit.
    fraction:=case
      when (revocation_type is null or revocation_type='REFUND_FULL') and coalesce(percentage,100000)=100000 then 1
      when revocation_type='REFUND_PRORATED' and percentage between 1 and 99999 then percentage::numeric/100000
    end;
    if t.refund_event_at is null or v_event_at>t.refund_event_at then
      t.refund_event_at:=v_event_at;
      t.refund_revocation_type:=revocation_type;
      t.refund_revocation_percentage:=percentage;
    end if;
    if t.reversal_event_at is null or v_event_at>t.reversal_event_at then
      -- Fresh, explicitly typed Sandbox facts may fill an unresolved event.
      -- A duplicate notice or conflicting snapshot never overwrites a known fraction.
      insert into atum_private.apple_refund_cycle_events as e values(p_environment,p_transaction_id,v_event_at,fraction)
        on conflict (environment,transaction_id,event_at) do update set fraction=excluded.fraction
        where p_environment='sandbox' and p_notification_uuid is null
          and t.support_reason='refund_reconciliation_required' and e.fraction is null
          and revocation_type in ('REFUND_FULL','REFUND_PRORATED') and excluded.fraction is not null;
      if found and p_environment='sandbox' and p_notification_uuid is null
        and v_event_at=t.refund_event_at and revocation_type in ('REFUND_FULL','REFUND_PRORATED')
        and fraction is not null then
        t.refund_revocation_type:=revocation_type;
        t.refund_revocation_percentage:=percentage;
      end if;
    end if;
  end if;

  -- A smaller or ambiguous update in the same cycle cannot restore funds.
  -- Recompute the maximum from only the refunds after Apple's latest reversal.
  select count(*),max(e.fraction) into cycle_size,cycle_fraction
    from atum_private.apple_refund_cycle_events e
    where e.environment=p_environment and e.transaction_id=p_transaction_id;
  if had_credit and (closed_cycle or cycle_fraction is not null) then
    select coalesce(sum(o.amount),0) into outstanding_total
      from atum_private.apple_refund_outstanding(p_environment,p_transaction_id) o;
    target_paid:=floor(coalesce(t.paid_micro_protons,0)*coalesce(cycle_fraction,0))::bigint;
    target_bonus:=floor(coalesce(t.bonus_micro_protons,0)*coalesce(cycle_fraction,0))::bigint;
    reinstated:=case when closed_cycle then outstanding_total else 0 end;
    refunded:=target_paid+target_bonus-(outstanding_total-reinstated);
    if reinstated>0 or refunded<>0 then
      -- A delayed reversal and the new debit use one sorted union and one transaction.
      perform ledger._lock(array(select unnest(array[x.from_account_id,x.to_account_id])
        from ledger.pgledger_transfers x where x.metadata->>'operation' in
          (t.paid_operation::text,t.bonus_operation::text,t.sandbox_operation::text)));
      perform atum_private.apple_apply_refund_adjustment(t,true,null,reinstated);
      perform atum_private.apple_apply_refund_adjustment(t,false,cycle_fraction,refunded);
    end if;
  end if;

  reopened:=not had_credit and cycle_size=0 and (closed_cycle or
    (not reversing and v_event_at<=t.reversal_event_at and t.state='received'));
  reason:=case
    when reopened then 'reversal_redelivery_required'
    when had_credit and cycle_size>0 and (cycle_size>1 or target_paid+target_bonus=0) then 'refund_reconciliation_required'
    when t.support_reason in ('refund_reconciliation_required','reversal_redelivery_required') and cycle_size>0 then null
    else t.support_reason end;
  update atum_private.apple_transactions set state=case
      when cycle_size>0 then 'revoked' when reopened then 'received'
      when closed_cycle and had_credit then 'credited' else t.state end,
    refund_event_at=t.refund_event_at,reversal_event_at=t.reversal_event_at,
    revocation_date=case when cycle_size>0 then t.refund_event_at end,
    refund_count=t.refund_count+case when refunded>0 then 1 else 0 end,
    reinstate_count=t.reinstate_count+case when reinstated>0 then 1 else 0 end,
    refund_paid_micro_protons=case when had_credit then target_paid else t.refund_paid_micro_protons end,
    refund_bonus_micro_protons=case when had_credit then target_bonus else t.refund_bonus_micro_protons end,
    refund_revocation_type=t.refund_revocation_type,refund_revocation_percentage=t.refund_revocation_percentage,
    support_reason=reason,refund_shortfall_micro_protons=0,updated_at=clock_timestamp()
    where environment=p_environment and transaction_id=p_transaction_id;
  if p_notification_uuid is not null then
    insert into atum_private.apple_refund_deliveries(notification_uuid) values(p_notification_uuid) on conflict do nothing;
  end if;
  -- 0445 could retain a verified notice without consuming it. Drain pending
  -- legacy notices too, so upgrading cannot strand an already-delivered event.
  if reversing then
    for n in select x.* from atum_private.apple_notifications x
      where x.environment=p_environment and x.transaction_id=p_transaction_id and x.notification_type='REFUND'
        and coalesce(to_timestamp((x.evidence->'transaction'->>'revocationDate')::numeric/1000),x.signed_date)>v_event_at
        and not exists(select 1 from atum_private.apple_refund_deliveries d where d.notification_uuid=x.notification_uuid)
      order by coalesce(to_timestamp((x.evidence->'transaction'->>'revocationDate')::numeric/1000),x.signed_date),x.notification_uuid
    loop
      perform atum.apple_refund_transaction(p_environment,p_transaction_id,n.notification_uuid);
    end loop;
  else
    select x.* into n from atum_private.apple_notifications x
      where x.environment=p_environment and x.transaction_id=p_transaction_id and x.notification_type='REFUND_REVERSED'
        and x.signed_date>coalesce(t.reversal_event_at,'-infinity'::timestamptz)
        and not exists(select 1 from atum_private.apple_refund_deliveries d where d.notification_uuid=x.notification_uuid)
      order by x.signed_date desc,x.notification_uuid limit 1;
    if found then perform atum.apple_refund_transaction(p_environment,p_transaction_id,n.notification_uuid); end if;
  end if;
  return jsonb_build_object('recorded',true);
end $$;
commit;
