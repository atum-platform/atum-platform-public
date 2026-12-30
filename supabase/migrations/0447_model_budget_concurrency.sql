-- Elastic funded model concurrency. Admission policy and initial R stay unchanged.
begin;
set local lock_timeout='10s';
do $guard$
declare actual text;
begin
  select md5(prosrc) into actual from pg_proc where oid='atum.cloud_admission_model_reserve(uuid,text,text,bigint)'::regprocedure;
  if actual is distinct from '0da72e831d1792c4a9e414d824a56e4b' or to_regprocedure('atum_private.cloud_admission_model_reserve_pre_0447(uuid,text,text,bigint)') is not null then
    raise exception '0447 refused: model reserve predecessor drift (%)',actual;
  end if;
end $guard$;

create table atum_private.model_budget_growth_0447(
 reservation uuid not null references atum.cloud_admission_reservations(id),
 ordinal integer not null check(ordinal = 1),
 amount bigint not null check(amount>0),
 wallet_hold uuid references ledger.holds(id),
 primary key(reservation,ordinal)
);
alter table atum_private.model_budget_growth_0447 enable row level security;
revoke all on atum_private.model_budget_growth_0447 from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

do $guard$ begin
 if (select md5(prosrc) from pg_proc where oid='atum_private.company_funding_usage_0395(uuid,uuid)'::regprocedure) is distinct from 'e3095eeea480dbfdc44ddfe4bc788bff' then raise exception '0447 refused: company usage predecessor drift'; end if;
end $guard$;
alter function atum_private.company_funding_usage_0395(uuid,uuid) rename to company_funding_usage_0395_pre_0447;
revoke all on function atum_private.company_funding_usage_0395_pre_0447(uuid,uuid) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
create function atum_private.company_funding_usage_0395(p_company uuid,p_requester uuid)
returns table(company_used bigint,requester_used bigint)
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select coalesce(sum(case when h.state='open' then r.ceiling+coalesce((select sum(g.amount) from atum_private.model_budget_growth_0447 g where g.reservation=r.cloud_admission_reservation),0) else coalesce(r.charged,h.charged,0) end),0),
    coalesce(sum(case when r.requester=p_requester then
      case when h.state='open' then r.ceiling+coalesce((select sum(g.amount) from atum_private.model_budget_growth_0447 g where g.reservation=r.cloud_admission_reservation),0) else coalesce(r.charged,h.charged,0) end else 0 end),0)
  from atum_private.company_funding_reservations r join ledger.holds h on h.id=r.hold
  where r.scope_kind in ('company_channel','company_private_cos') and r.company=p_company
    and r.created_at>=current_date
$$;
revoke all on function atum_private.company_funding_usage_0395(uuid,uuid) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

-- One backing hold per reservation, topped up under the reservation and account locks.
-- Every increment is real money. There is no growth-event or concurrency ceiling.
create function atum_private.model_budget_top_up_0447(p_hold uuid,p_amount bigint,p_key text)
returns void language plpgsql set search_path=pg_catalog,pg_temp as $$
declare h ledger.holds; a ledger.principal_accounts; op uuid:=gen_random_uuid();
 promo bigint; earned bigint; paid bigint;
begin
 select * into h from ledger.holds where id=p_hold for update;
 if h.state is distinct from 'open' or p_amount<=0 then perform ledger._fail('ledger_invalid_argument'); end if;
 if (select kind from atum.principals where id=h.principal)='organization' then
   a:=atum_private.company_ledger_accounts(h.principal);
 else a:=ledger._accounts(h.principal); end if;
 perform ledger._lock(ledger._ids(a));
 if (select sum(balance) from ledger.pgledger_accounts where id in (a.promo,a.earned,a.paid))<p_amount then
   perform ledger._fail('ledger_insufficient_protons'); end if;
 select least(p_amount,balance)::bigint into promo from ledger.pgledger_accounts where id=a.promo;
 select least(p_amount-promo,balance)::bigint into earned from ledger.pgledger_accounts where id=a.earned;
 paid:=p_amount-promo-earned;
 perform ledger._move(op,'hold',h.id::text,array[
   ledger._tr(a.promo,a.held_promo,promo),ledger._tr(a.earned,a.held_earned,earned),ledger._tr(a.paid,a.held_paid,paid)]);
 perform ledger._record(op,'hold',p_key,ledger._fingerprint(jsonb_build_array('growth',h.id,p_amount,h.amount)),
   h.principal,h.id::text,jsonb_build_object('hold',h.id,'amount',p_amount,'previousAmount',h.amount,
     'breakdown',jsonb_build_object('promo',promo,'earned',earned,'paid',paid)));
 update ledger.holds set amount=amount+p_amount,from_promo=from_promo+promo,
   from_earned=from_earned+earned,from_paid=from_paid+paid where id=h.id;
end $$;
revoke all on function atum_private.model_budget_top_up_0447(uuid,bigint,text) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

do $guard$ begin
 if (select md5(prosrc) from pg_proc where oid='atum_private.cloud_admission_releasable(uuid,text,uuid)'::regprocedure)
   is distinct from '895a11b02dd61de0a869d88da505096a' then raise exception '0447 refused: releasability predecessor drift'; end if;
end $guard$;
alter function atum_private.cloud_admission_releasable(uuid,text,uuid) rename to cloud_admission_releasable_pre_0447;
revoke all on function atum_private.cloud_admission_releasable_pre_0447(uuid,text,uuid) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
create function atum_private.cloud_admission_releasable(p_owner uuid,p_funding text,p_grant uuid)
returns bigint language sql stable security definer set search_path=pg_catalog,pg_temp as $$
 select atum_private.cloud_admission_releasable_pre_0447(p_owner,p_funding,p_grant)
   +coalesce(sum(h.amount),0)::bigint
 from atum.cloud_admission_reservations r
 join atum_private.model_budget_growth_0447 g on g.reservation=r.id
 join ledger.holds h on h.id=g.wallet_hold and h.state='open'
 where r.owner=p_owner and r.state='open' and r.funding=p_funding
   and r.trial_grant is not distinct from p_grant and r.funding<>'trial'
$$;
revoke all on function atum_private.cloud_admission_releasable(uuid,text,uuid) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

-- Settle the original hold and each additive hold through the native ledger.
-- The original operation remains the compute usage-line anchor.
create function atum_private.model_budget_settle_0447(p_hold uuid,p_amount bigint,p_key text)
returns jsonb language plpgsql set search_path=pg_catalog,pg_temp as $$
declare r uuid; h ledger.holds; g record; result jsonb; part jsonb; remaining bigint:=p_amount; released bigint;
begin
 select id into r from atum.cloud_admission_reservations where wallet_hold=p_hold;
 select * into h from ledger.holds where id=p_hold;
 result:=ledger.settle_usage(p_hold,least(remaining,h.amount),p_key);
 remaining:=greatest(remaining-h.amount,0); released:=(result->>'released')::bigint;
 for g in select * from atum_private.model_budget_growth_0447 where reservation=r order by ordinal loop
   part:=ledger.settle_usage(g.wallet_hold,least(remaining,g.amount),p_key||':growth:'||g.ordinal);
   remaining:=greatest(remaining-g.amount,0); released:=released+(part->>'released')::bigint;
 end loop;
 if remaining<>0 then perform atum_private.cloud_fail('cloud_invalid'); end if;
 return result||jsonb_build_object('charged',p_amount,'released',released);
end $$;
revoke all on function atum_private.model_budget_settle_0447(uuid,bigint,text) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
do $guard$
begin
 if (select md5(prosrc) from pg_proc where oid='atum_private.cloud_admission_close(atum.cloud_admission_reservations,text,text,bigint,integer)'::regprocedure) is distinct from '8968d870194778a0479cdc9be34cb197' then
 raise exception '0447 refused: cloud_admission_close predecessor drift'; end if;
end $guard$;
alter function atum_private.cloud_admission_close(atum.cloud_admission_reservations,text,text,bigint,integer) rename to cloud_admission_close_pre_0447;
revoke all on function atum_private.cloud_admission_close_pre_0447(atum.cloud_admission_reservations,text,text,bigint,integer) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
create or replace function atum_private.cloud_admission_close(
  p_res atum.cloud_admission_reservations,p_key text,p_fingerprint text,
  p_charge bigint,p_compute_seconds integer
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_compute bigint;v_total bigint;v_released bigint;v_op uuid:=gen_random_uuid();
  v_settle jsonb;v_result jsonb;
begin
  if p_res.funding='company_wallet' then
    return atum_private.company_funding_close_0323(p_res,p_key,p_fingerprint,p_charge,p_compute_seconds);end if;
  if p_res.compute_billing_version is null then
    return atum_private.cloud_admission_close_legacy_0447(p_res,p_key,p_fingerprint,p_charge,p_compute_seconds);end if;
  if p_res.compute_funding<>'wallet' then
    v_result:=atum_private.cloud_admission_close_legacy_0447(p_res,p_key,p_fingerprint,p_charge,p_compute_seconds);
    perform atum_private.cloud_compute_record(p_res,p_compute_seconds,null,null);
    return v_result;
  end if;
  if p_res.state<>'open' or p_charge<0 or p_charge>p_res.ceiling_micro_protons
    or p_compute_seconds<0 or p_compute_seconds>p_res.compute_seconds then
    perform atum_private.cloud_fail('cloud_invalid');end if;
  v_compute:=ledger._usage_price(p_compute_seconds,
    (select x from ledger.usage_rates x where x.revision=p_res.compute_rate_revision));
  v_total:=p_charge+v_compute;
  v_settle:=atum_private.model_budget_settle_0447(p_res.wallet_hold,v_total,'cloud-settle:'||p_res.id::text||':'||p_key);
  v_released:=(v_settle->>'released')::bigint;
  perform atum_private.cloud_compute_record(p_res,p_compute_seconds,(v_settle->>'operation')::uuid,v_settle);
  v_result:=jsonb_build_object('state','settled','reservationId',p_res.id,'funding',p_res.funding,
    'chargedMicroProtons',v_total,'releasedMicroProtons',v_released,'computeSeconds',p_compute_seconds);
  perform ledger._record(v_op,'cloud_admission_settle','cloud-settle:'||p_res.id::text||':'||p_key,
    p_fingerprint,p_res.owner,p_res.id::text,v_result||jsonb_build_object('fingerprint',p_fingerprint));
  update atum.cloud_admission_reservations set state='settled',settled_model_micro_protons=p_charge,
    settled_compute_seconds=p_compute_seconds,settled_at=clock_timestamp(),settlement_key=p_key,
    settlement_fingerprint=p_fingerprint,settlement_result=v_result where id=p_res.id;
  return v_result;
end $$;
do $guard$
begin
 if (select md5(prosrc) from pg_proc where oid='atum_private.company_funding_close_0323(atum.cloud_admission_reservations,text,text,bigint,integer)'::regprocedure) is distinct from 'a1b49c2ff24a401fd10806d972246504' then
 raise exception '0447 refused: company_funding_close_0323 predecessor drift'; end if;
end $guard$;
alter function atum_private.company_funding_close_0323(atum.cloud_admission_reservations,text,text,bigint,integer) rename to company_funding_close_0323_pre_0447;
revoke all on function atum_private.company_funding_close_0323_pre_0447(atum.cloud_admission_reservations,text,text,bigint,integer) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
create or replace function atum_private.company_funding_close_0323(
  p_cloud atum.cloud_admission_reservations,p_key text,p_fingerprint text,
  p_charge bigint,p_compute_seconds integer
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.company_funding_reservations;h ledger.holds;released bigint;cloud_result jsonb;
  v_compute bigint:=0;v_total bigint;v_settle jsonb;
begin
  select * into r from atum_private.company_funding_reservations
    where id=p_cloud.company_funding_reservation and cloud_admission_reservation=p_cloud.id for update;
  if not found or p_charge<0 or p_charge>p_cloud.ceiling_micro_protons
    or p_compute_seconds<0 or p_compute_seconds>r.compute_seconds then
    perform atum_private.cloud_fail('cloud_invalid');end if;
  select * into h from ledger.holds where id=r.hold for update;
  if p_cloud.compute_billing_version=1 and p_cloud.compute_funding='wallet' then
    v_compute:=ledger._usage_price(p_compute_seconds,
      (select x from ledger.usage_rates x where x.revision=p_cloud.compute_rate_revision));
  end if;
  v_total:=p_charge+v_compute;
  if v_total>r.ceiling+p_cloud.ceiling_micro_protons-r.model_ceiling then perform atum_private.cloud_fail('cloud_invalid');end if;
  if h.state='open' then
    v_settle:=atum_private.model_budget_settle_0447(r.hold,v_total,'company-ai-settle:'||r.id::text||':'||p_key);
  elsif coalesce(h.charged,0)<>v_total then perform atum_private.cloud_fail('cloud_request_conflict');
  else select result into v_settle from ledger.operations where id=h.closed_by;end if;
  released:=r.ceiling+p_cloud.ceiling_micro_protons-r.model_ceiling-v_total;
  if p_cloud.compute_billing_version=1 then
    perform atum_private.cloud_compute_record(p_cloud,p_compute_seconds,
      case when p_cloud.compute_funding='wallet' then (v_settle->>'operation')::uuid end,
      case when p_cloud.compute_funding='wallet' then v_settle end);
  end if;
  update atum_private.company_funding_reservations set charged=v_total,settlement_key=p_key,
    settlement_fingerprint=p_fingerprint where id=r.id;
  cloud_result:=jsonb_build_object('state','settled','reservationId',p_cloud.id,'funding','company_wallet',
    'chargedMicroProtons',v_total,'releasedMicroProtons',released,'computeSeconds',p_compute_seconds);
  update atum.cloud_admission_reservations set state='settled',settled_model_micro_protons=p_charge,
    settled_compute_seconds=p_compute_seconds,settled_at=clock_timestamp(),settlement_key=p_key,
    settlement_fingerprint=p_fingerprint,settlement_result=cloud_result where id=p_cloud.id;
  return cloud_result;
end $$;
do $guard$
begin
 if (select md5(prosrc) from pg_proc where oid='atum_private.cloud_requeue_credit(uuid)'::regprocedure) is distinct from 'aa6ad123e176877c0cf58111678ccb19' then
 raise exception '0447 refused: cloud_requeue_credit predecessor drift'; end if;
end $guard$;
alter function atum_private.cloud_requeue_credit(uuid) rename to cloud_requeue_credit_pre_0447;
revoke all on function atum_private.cloud_requeue_credit_pre_0447(uuid) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
create or replace function atum_private.cloud_requeue_credit(p_reservation uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare rs atum.cloud_admission_reservations;g ledger.cloud_trial_grants;v_key text;v_fp text;
  v_op uuid:=gen_random_uuid();v_growth record;v_settle uuid;v_none constant jsonb:='{"creditedMicroProtons":0,"creditedComputeSeconds":0}'::jsonb;
  v_result jsonb;v_micro bigint;v_settle_result jsonb;
begin
  select * into rs from atum.cloud_admission_reservations where id=p_reservation for update;
  if not found or rs.state<>'settled' or rs.settlement_key is distinct from 'expiry:'||rs.id::text
    or atum_private.cloud_answer_published(rs.id) then return v_none;end if;
  v_key:='cloud-credit:'||rs.id::text;
  v_fp:=ledger._fingerprint(jsonb_build_array('requeue-credit',rs.id,rs.settled_model_micro_protons,rs.settled_compute_seconds));
  v_result:=ledger._replay('cloud_admission_settle',v_key,v_fp);
  if v_result is not null then
    return jsonb_build_object('creditedMicroProtons',v_result->'creditedMicroProtons',
      'creditedComputeSeconds',v_result->'creditedComputeSeconds');end if;
  v_micro:=rs.settled_model_micro_protons;
  if rs.funding='trial' then
    select * into g from ledger.cloud_trial_grants where id=rs.trial_grant for update;
    perform ledger._lock(array[g.available_account,ledger._system('usage')]);
    perform ledger._move(v_op,'cloud_admission_settle',rs.id::text,
      array[ledger._tr(ledger._system('usage'),g.available_account,rs.settled_model_micro_protons)]);
    update ledger.cloud_trial_grants set compute_used=compute_used-rs.settled_compute_seconds where id=g.id;
  else
    -- Resolve the settlement from the reservation's own hold rather than one
    -- caller-specific idempotency-key spelling. Personal closes use
    -- cloud-settle:<admission>; company closes use company-ai-settle:<funding>.
    -- closed_by is the canonical one operation for either path.
    select o.id,o.result into v_settle,v_settle_result
    from ledger.holds h join ledger.operations o on o.id=h.closed_by
    where h.id=rs.wallet_hold and h.principal=rs.owner and h.state='settled'
      and o.kind='settle_usage' and o.principal=rs.owner and o.reference=h.id::text
      and (rs.funding<>'company_wallet' or exists(select 1
        from atum_private.company_funding_reservations f
        where f.id=rs.company_funding_reservation and f.cloud_admission_reservation=rs.id
          and f.company=rs.owner and f.hold=h.id));
    if v_settle is not null then
      v_micro:=(v_settle_result->>'charged')::bigint;
      if exists(select 1 from ledger.operations o where o.kind in ('reverse','claw_back') and o.reference=v_settle::text)
        then v_micro:=0;
      else perform ledger.reverse(v_settle,'a requeued turn that delivered nothing was charged by the expiry fence: released',
        'cloud-requeue',v_key);end if;
    elsif rs.settled_model_micro_protons>0 or rs.compute_funding='wallet' and rs.settled_compute_seconds>0 then
      raise exception 'cloud_requeue_credit: the settlement of % has no ledger operation',rs.id;
    end if;
    if rs.compute_funding='credits' then
      update atum.cloud_wallet_compute_credits set used_seconds=used_seconds-rs.settled_compute_seconds,
        updated_at=clock_timestamp() where owner=rs.owner;end if;
  end if;
  for v_growth in select h.closed_by,h.charged from atum_private.model_budget_growth_0447 growth_row
    join ledger.holds h on h.id=growth_row.wallet_hold where growth_row.reservation=rs.id and h.state='settled' loop
    if not exists(select 1 from ledger.operations where kind in ('reverse','claw_back') and reference=v_growth.closed_by::text) then
      perform ledger.reverse(v_growth.closed_by,'requeued undelivered growth','cloud-requeue',v_key||':growth:'||v_growth.closed_by);
      v_micro:=v_micro+v_growth.charged;
    end if;
  end loop;
  v_result:=jsonb_build_object('creditedMicroProtons',v_micro,'creditedComputeSeconds',rs.settled_compute_seconds);
  perform ledger._record(v_op,'cloud_admission_settle',v_key,v_fp,rs.owner,rs.id::text,
    v_result||jsonb_build_object('reservationId',rs.id,'funding',rs.funding,'fingerprint',v_fp));
  return v_result;
end $fn$;
do $guard$ begin
 if (select md5(prosrc) from pg_proc where oid='atum_private.cloud_admission_close_pre_0323(atum.cloud_admission_reservations,text,text,bigint,integer)'::regprocedure) is distinct from 'aba2dcf81f6293f77ce8c238cec62f8a' then raise exception '0447 refused: legacy close predecessor drift'; end if;
end $guard$;
create function atum_private.cloud_admission_close_legacy_0447(p_res atum.cloud_admission_reservations,p_key text,p_fingerprint text,p_charge bigint,p_compute_seconds integer) returns jsonb language plpgsql set search_path=pg_catalog,pg_temp as $$
declare v_grant ledger.cloud_trial_grants; v_credit atum.cloud_wallet_compute_credits;
  v_released bigint; v_op uuid := gen_random_uuid(); v_result jsonb;
begin
  if p_res.state <> 'open' or p_charge < 0 or p_charge > p_res.ceiling_micro_protons
    or p_compute_seconds < 0 or p_compute_seconds > p_res.compute_seconds then
    perform atum_private.cloud_fail('cloud_invalid');
  end if;
  v_released := p_res.ceiling_micro_protons - p_charge;
  if p_res.funding = 'trial' then
    select * into v_grant from ledger.cloud_trial_grants where id = p_res.trial_grant for update;
    perform ledger._lock(array[v_grant.available_account, v_grant.held_account, ledger._system('usage')]);
    perform ledger._move(v_op, 'cloud_admission_settle', p_res.id::text, array[
      ledger._tr(v_grant.held_account, ledger._system('usage'), p_charge),
      ledger._tr(v_grant.held_account, v_grant.available_account, v_released)]);
    update ledger.cloud_trial_grants set compute_held = compute_held - p_res.compute_seconds,
      compute_used = compute_used + p_compute_seconds where id = v_grant.id;
  else
    perform atum_private.model_budget_settle_0447(p_res.wallet_hold, p_charge, 'cloud-settle:' || p_res.id::text || ':' || p_key);
    if p_res.compute_funding = 'credits' then
      select * into v_credit from atum.cloud_wallet_compute_credits where owner = p_res.owner for update;
      update atum.cloud_wallet_compute_credits set held_seconds = held_seconds - p_res.compute_seconds,
        used_seconds = used_seconds + p_compute_seconds, updated_at = clock_timestamp() where owner = p_res.owner;
    end if;
  end if;
  v_result := jsonb_build_object('state', 'settled', 'reservationId', p_res.id, 'funding', p_res.funding,
    'chargedMicroProtons', p_charge, 'releasedMicroProtons', v_released, 'computeSeconds', p_compute_seconds);
  perform ledger._record(v_op, 'cloud_admission_settle', 'cloud-settle:' || p_res.id::text || ':' || p_key, p_fingerprint,
    p_res.owner, p_res.id::text, v_result || jsonb_build_object('fingerprint', p_fingerprint));
  update atum.cloud_admission_reservations set state = 'settled', settled_model_micro_protons = p_charge,
    settled_compute_seconds = p_compute_seconds, settled_at = clock_timestamp(), settlement_key = p_key,
    settlement_fingerprint = p_fingerprint, settlement_result = v_result where id = p_res.id;
  return v_result;
end $$;
revoke all on function atum_private.cloud_admission_close_legacy_0447(atum.cloud_admission_reservations,text,text,bigint,integer) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
alter function atum.cloud_admission_model_reserve(uuid,text,text,bigint) set schema atum_private;
alter function atum_private.cloud_admission_model_reserve(uuid,text,text,bigint) rename to cloud_admission_model_reserve_pre_0447;
revoke all on function atum_private.cloud_admission_model_reserve_pre_0447(uuid,text,text,bigint) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
create function atum.cloud_admission_model_reserve(p_reservation uuid,p_request_key text,p_alias text,p_ceiling bigint)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare result jsonb; r atum.cloud_admission_reservations; settled bigint; held bigint; classification text;
 base bigint; growth bigint; growth_hold uuid; needed bigint; h jsonb; g ledger.cloud_trial_grants;
 f atum_private.company_funding_reservations; policy atum_private.company_funding_policy;
 company_used bigint; requester_used bigint; member_limit bigint;
begin
 -- The per-call bound is the original R, also when a grown reservation would fit the call.
 -- Original R = ceiling - growth; both change in one transaction, so one statement reads them
 -- consistently. An existing request key keeps native replay/conflict behaviour.
 select r0.ceiling_micro_protons-coalesce((select sum(g0.amount) from atum_private.model_budget_growth_0447 g0 where g0.reservation=r0.id),0)
   into base from atum.cloud_admission_reservations r0 where r0.id=p_reservation;
 if base is not null and p_ceiling>base and not exists(select 1 from atum.cloud_admission_model_calls c0
     where c0.reservation=p_reservation and c0.request_key=p_request_key) then
   return jsonb_build_object('state','denied','reason','budget_exhausted','admission',jsonb_build_object(
     'classification','single_call_exceeds_slice','retryable',false,'reservationId',p_reservation,'requestedMicroProtons',p_ceiling));
 end if;
 -- Native validation, day -> reservation locks, expiry, replay and authority.
 result:=atum_private.cloud_admission_model_reserve_pre_0447(p_reservation,p_request_key,p_alias,p_ceiling);
 classification:=case when result->>'state'='reserved' then 'admitted' else result->>'reason' end;
 if result->>'reason'='budget_exhausted' then
   select * into r from atum.cloud_admission_reservations where id=p_reservation;
   select coalesce(sum(charged_micro_protons),0),
     coalesce(sum(ceiling_micro_protons) filter(where charged_micro_protons is null),0)
     into settled,held from atum.cloud_admission_model_calls where reservation=p_reservation;
   select coalesce(sum(amount),0) into growth from atum_private.model_budget_growth_0447 where reservation=p_reservation;
   select wallet_hold into growth_hold from atum_private.model_budget_growth_0447 where reservation=p_reservation;
   base:=r.ceiling_micro_protons-growth;
   needed:=p_ceiling+settled+held-r.ceiling_micro_protons;
   if p_ceiling>base then classification:='single_call_exceeds_slice';
   else
     -- Failure rolls back every funding mutation, while native row/day locks remain held.
     begin
       if r.funding='trial' then
         select * into g from ledger.cloud_trial_grants where id=r.trial_grant for update;
         perform ledger._lock(array[g.available_account,g.held_account]);
         if g.expires_at<=clock_timestamp() or (select balance from ledger.pgledger_accounts where id=g.available_account)<needed then
           raise exception 'growth_funding_exhausted'; end if;
         perform ledger._move(gen_random_uuid(),'cloud_admission_hold','growth:'||r.id||':'||growth,
           array[ledger._tr(g.available_account,g.held_account,needed)]);
       elsif r.funding='company_wallet' then
         select * into f from atum_private.company_funding_reservations where id=r.company_funding_reservation for update;
         select * into policy from atum_private.company_funding_policy where company=f.company for update;
         perform pg_advisory_xact_lock(hashtextextended('company-ai-daily:'||f.company::text||':'||current_date::text,323));
         perform pg_advisory_xact_lock(hashtextextended('company-ai-requester-daily:'||f.requester::text||':'||current_date::text,323));
         select u.company_used,u.requester_used into company_used,requester_used from atum_private.company_funding_usage_0395(f.company,f.requester) u;
         select allowance_micro_protons into member_limit from atum_private.company_private_cos_allowances where company=f.company and member=f.requester for share;
         member_limit:=coalesce(member_limit,policy.requester_daily_limit_micro_protons,policy.company_daily_limit_micro_protons,policy.task_limit+coalesce(r.compute_ceiling_micro_protons,0));
         if r.ceiling_micro_protons+needed>policy.task_limit or company_used+needed>policy.company_daily_limit_micro_protons
           or requester_used+needed>policy.requester_daily_limit_micro_protons
           or f.scope_kind='company_private_cos' and requester_used+needed>member_limit then
           raise exception 'growth_funding_exhausted'; end if;
         if growth_hold is null then
           h:=ledger._hold(r.owner,needed,'usage','cloud-growth:'||r.id,atum_private.company_ledger_accounts(r.owner));
         else perform atum_private.model_budget_top_up_0447(growth_hold,needed,'cloud-growth:'||r.id||':'||growth); end if;
       else
         if growth_hold is null then h:=ledger.hold(r.owner,needed,'usage','cloud-growth:'||r.id);
         else perform atum_private.model_budget_top_up_0447(growth_hold,needed,'cloud-growth:'||r.id||':'||growth); end if;
       end if;
       insert into atum_private.model_budget_growth_0447 values(r.id,1,needed,(h->>'hold')::uuid)
       on conflict(reservation,ordinal) do update set amount=model_budget_growth_0447.amount+excluded.amount;
       update atum.cloud_admission_reservations set ceiling_micro_protons=ceiling_micro_protons+needed where id=r.id;
       result:=atum_private.cloud_admission_model_reserve_pre_0447(p_reservation,p_request_key,p_alias,p_ceiling);
       if result->>'state'<>'reserved' then raise exception 'growth_admission_changed'; end if;
       classification:='admitted';
     exception when raise_exception then
       if sqlerrm in ('ledger_insufficient_protons','ledger_unknown_principal','growth_funding_exhausted') then
         -- Max power for agents: when the call fits the already-funded room once this turn's own
         -- in-flight calls settle, it waits (gateway bounded queue) instead of failing.
         classification:=case when held>0 and p_ceiling+settled<=r.ceiling_micro_protons
           then 'capacity_pending' else 'funding_exhausted' end;
       else raise; end if;
     end;
   end if;
   return result||jsonb_build_object('admission',jsonb_build_object(
     'classification',classification,'retryable',classification='capacity_pending','reservationId',p_reservation,
     'requestedMicroProtons',p_ceiling,'ceilingMicroProtons',(select ceiling_micro_protons from atum.cloud_admission_reservations where id=p_reservation),
     'settledMicroProtons',settled,'heldMicroProtons',held));
 end if;
 return result||jsonb_build_object('admission',jsonb_build_object('classification',classification,'retryable',false,'reservationId',p_reservation));
end $$;
revoke all on function atum.cloud_admission_model_reserve(uuid,text,text,bigint) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.cloud_admission_model_reserve(uuid,text,text,bigint) to service_role,ledger_service;
revoke all on function atum_private.cloud_admission_close(atum.cloud_admission_reservations,text,text,bigint,integer) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function atum_private.company_funding_close_0323(atum.cloud_admission_reservations,text,text,bigint,integer) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function atum_private.cloud_requeue_credit(uuid) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
do $guard$ begin
 if (select md5(prosrc) from pg_proc where oid='atum.company_funding_settle_v2(uuid,jsonb,integer,text)'::regprocedure) is distinct from '4c91708aef4e0242bc543b116f943ddb' then raise exception '0447 refused: company settle predecessor drift'; end if;
end $guard$;
alter function atum.company_funding_settle_v2(uuid,jsonb,integer,text) set schema atum_private;
alter function atum_private.company_funding_settle_v2(uuid,jsonb,integer,text) rename to company_funding_settle_v2_pre_0447;
revoke all on function atum_private.company_funding_settle_v2_pre_0447(uuid,jsonb,integer,text) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
create function atum.company_funding_settle_v2(p_reservation uuid,p_receipts jsonb,p_compute_seconds integer,p_key text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare result jsonb; growth bigint;
begin
 result:=atum_private.company_funding_settle_v2_pre_0447(p_reservation,p_receipts,p_compute_seconds,p_key);
 select coalesce(sum(g.amount),0) into growth from atum_private.model_budget_growth_0447 g
 join atum_private.company_funding_reservations r on r.cloud_admission_reservation=g.reservation where r.id=p_reservation;
 return result||jsonb_build_object('releasedMicroProtons',(result->>'releasedMicroProtons')::bigint+growth);
end $$;
revoke all on function atum.company_funding_settle_v2(uuid,jsonb,integer,text) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
commit;
