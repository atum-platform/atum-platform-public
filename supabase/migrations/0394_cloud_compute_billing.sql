-- 0394: at-cost cloud slot-seconds on the existing admission settlement (COST-PT P3).
--
-- One reservation holds model ceiling plus compute ceiling and one settle_usage
-- operation closes it with model actual plus measured compute. Trial seconds,
-- compute credits and valid paid access remain covered and receive a zero-charge
-- usage line. Company lineage uses only the company wallet. The emergency switch
-- defaults on and freezes its value into each admission; it is not a launch gate.
--
-- Deployed rate basis (2026-11-02): m7i-flex.xlarge $174.762/month + 100 GiB
-- gp3 $9.600 + IPv4 $3.650 = $188.012 over 730 h and three deployed task
-- slots: 188,012,000 micro-USD / 7,884,000 slot-seconds, markup 10,000 bps.
-- Idle capacity is Atum's cost; the user pays only measured slot-seconds.
--
-- Rollback: supabase/rollbacks/0394_cloud_compute_billing.down.sql. It refuses
-- after a P3 reservation or compute usage line exists, so money evidence is never
-- dropped or reinterpreted.
begin;
set local lock_timeout = '10s';

do $preflight$
begin
  if to_regclass('ledger.usage_rates') is null or to_regclass('ledger.usage_lines') is null
    or to_regprocedure('ledger._usage_price(bigint,ledger.usage_rates)') is null then
    raise exception '0394 refused: apply 0393 usage billing first';
  end if;
  if to_regclass('atum_private.cloud_compute_billing_settings') is not null
    or to_regclass('atum_private.cloud_compute_billing_predecessors') is not null
    or to_regprocedure('atum_private.cloud_compute_record(atum.cloud_admission_reservations,integer,uuid,jsonb)') is not null
    or exists(select 1 from ledger.usage_rates where category='cloud_compute')
    or exists(select 1 from pg_attribute where attrelid='atum.cloud_admission_reservations'::regclass
      and attname in ('compute_billing_version','compute_rate_revision','compute_ceiling_micro_protons') and not attisdropped)
  then raise exception '0394 apply refused: already applied or partial state';end if;
  if to_regprocedure('atum.cloud_entitlement(uuid)') is null
    or to_regprocedure('atum_private.agent_hire_pre_cloud_admission_reserve(uuid,uuid,jsonb,text,bigint,integer)') is null
    or to_regprocedure('atum_private.cloud_admission_close(atum.cloud_admission_reservations,text,text,bigint,integer)') is null
    or to_regprocedure('atum.company_funding_reserve_v2(uuid,bigint,integer)') is null
    or to_regprocedure('atum_private.cloud_requeue_credit(uuid)') is null
    or to_regprocedure('atum_private.company_ai_complete_0323(uuid,uuid,uuid,uuid,text,integer)') is null then
    raise exception '0394 refused: reviewed cloud and company settlement seams are missing';end if;
  -- Existing deployment authority: every allowed controller build registers its
  -- immutable runtime revision and exact readiness capability array before use.
  -- A clean bootstrap with no controller/runtime may replay migrations; any live
  -- or staged controller environment must explicitly advertise P3 compatibility.
  if (exists(select 1 from atum_private.cloud_controllers where active and retired_at is null)
      or exists(select 1 from atum_private.cloud_runtime_revisions where active))
    and not exists(select 1 from atum_private.cloud_runtime_revisions
      where active and capabilities @> '["atum.cloud-compute-billing/1"]'::jsonb) then
    raise exception '0394 refused: no active controller runtime advertises atum.cloud-compute-billing/1';end if;
end $preflight$;

create table atum_private.cloud_compute_billing_predecessors(
  object_name text primary key,
  definition text not null
);
alter table atum_private.cloud_compute_billing_predecessors enable row level security;
revoke all on atum_private.cloud_compute_billing_predecessors from public,anon,authenticated,service_role,ledger_service;

insert into atum_private.cloud_compute_billing_predecessors(object_name,definition)
select signature,pg_get_functiondef(signature::regprocedure) from unnest(array[
  'atum.cloud_entitlement(uuid)',
  'atum_private.agent_hire_pre_cloud_admission_reserve(uuid,uuid,jsonb,text,bigint,integer)',
  'atum_private.cloud_admission_releasable(uuid,text,uuid)',
  'atum_private.cloud_admission_wallet_waits(uuid,bigint,integer)',
  'atum.company_funding_reserve_v2(uuid,bigint,integer)',
  'atum_private.company_funding_close_0323(atum.cloud_admission_reservations,text,text,bigint,integer)',
  'atum_private.cloud_admission_close(atum.cloud_admission_reservations,text,text,bigint,integer)',
  'atum_private.cloud_requeue_credit(uuid)',
  'atum_private.company_ai_complete_0323(uuid,uuid,uuid,uuid,text,integer)'
]) signature;
insert into atum_private.cloud_compute_billing_predecessors values
  ('atum.cloud_admission_reservations.compute_funding',(
    select pg_get_constraintdef(oid) from pg_constraint where conrelid='atum.cloud_admission_reservations'::regclass
      and conname='cloud_admission_reservations_compute_funding_check')),
  ('atum_private.company_funding_reservations.shape',(
    select pg_get_constraintdef(oid) from pg_constraint where conrelid='atum_private.company_funding_reservations'::regclass
      and conname='company_funding_reservations_shape_0323'));

create table atum_private.cloud_compute_billing_settings(
  singleton boolean primary key default true check(singleton),
  enabled boolean not null default true,
  updated_at timestamptz not null default clock_timestamp()
);
insert into atum_private.cloud_compute_billing_settings(singleton,enabled) values(true,true);
alter table atum_private.cloud_compute_billing_settings enable row level security;
revoke all on atum_private.cloud_compute_billing_settings from public,anon,authenticated,service_role,ledger_service;

-- Initial publication is part of the migration and is intentionally historical so an
-- admission made in the same activation window has a rate. Later revisions use 0393's
-- forward-only publication trigger and can change the rational row without code.
alter table ledger.usage_rates disable trigger usage_rate_guard;
insert into ledger.usage_rates(revision,category,unit,supplier_micro_usd,per_units,usd_vnd_rate,
  markup_bps,effective_from,basis)
select 'cloud_compute@20261102.1','cloud_compute','slot_second',188012000,7884000,
  usd_vnd_rate,10000,'2026-11-02T00:00:00+07:00'::timestamptz,
  'm7i-flex.xlarge $174.762/mo + 100 GiB gp3 $9.600 + IPv4 $3.650 = $188.012/mo; 730h x deployed taskSlots=3'
from atum_private.proton_commercial_settings where singleton;
alter table ledger.usage_rates enable trigger usage_rate_guard;

alter table atum.cloud_admission_reservations
  drop constraint cloud_admission_reservations_compute_funding_check,
  add column compute_billing_version smallint,
  add column compute_rate_revision text references ledger.usage_rates(revision),
  add column compute_ceiling_micro_protons bigint,
  add constraint cloud_admission_reservations_compute_funding_0394
    check(compute_funding in ('trial','credits','paid','wallet','platform')
      and ((funding='trial')=(compute_funding='trial'))),
  add constraint cloud_admission_reservations_compute_billing_0394 check(
    (compute_billing_version is null and compute_rate_revision is null and compute_ceiling_micro_protons is null)
    or (compute_billing_version=1 and compute_rate_revision is not null
      and compute_ceiling_micro_protons between 1 and 9007199254740991));

alter table atum_private.company_funding_reservations
  drop constraint company_funding_reservations_shape_0323,
  add constraint company_funding_reservations_shape_0394 check(
    (scope_kind='legacy_project' and project is not null and actor is not null and request is not null
      and audience_generation is not null and requester is null and channel is null and task is null
      and cloud_admission_reservation is null)
    or
    (scope_kind='company_channel' and actor is null and request is null and audience_generation is null
      and requester is not null and requester_membership_epoch is not null and channel is not null
      and channel_admission_generation is not null and task is not null and agent is not null
      and authority_generation is not null and channel_generation is not null and source_generation is not null
      and publication_scope_digest is not null and cloud_admission_reservation is not null
      and model_ceiling<=ceiling));

-- Wallet opt-in is now paid cloud access in the existing wire vocabulary. Trial and
-- time-bounded paid access retain precedence; this adds no new result shape for old clients.
create or replace function atum.cloud_entitlement(p_owner uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_trial atum.cloud_trials;v_paid timestamptz;v_ended boolean:=false;
begin
  perform atum_private.cloud_owner(p_owner);
  select * into v_trial from atum.cloud_trials where owner=p_owner and state in ('preparing','active')
    order by offer_version desc limit 1;
  if found then
    if v_trial.state='active' and v_trial.ends_at<=clock_timestamp() then v_ended:=true;
    else return jsonb_build_object('effective','trial');end if;
  end if;
  select paid_through into v_paid from atum.cloud_paid_access
    where owner=p_owner and paid_through>clock_timestamp();
  if found then return jsonb_build_object('effective','paid','paidThrough',floor(extract(epoch from v_paid)*1000));end if;
  if exists(select 1 from atum.cloud_wallet_funding where owner=p_owner and wallet_for_cloud) then
    return jsonb_build_object('effective','paid');
  end if;
  if v_ended or exists(select 1 from atum.cloud_trials where owner=p_owner and state='expired') then
    return jsonb_build_object('effective','none','reason','trial_expired');end if;
  if exists(select 1 from atum.cloud_trials where owner=p_owner) then
    return jsonb_build_object('effective','none','reason','trial_not_accepted');end if;
  if exists(select 1 from atum.cloud_paid_access where owner=p_owner) then
    return jsonb_build_object('effective','none','reason','paid_lapsed');end if;
  return jsonb_build_object('effective','none','reason','no_offer');
end $$;

-- 0268's personal admission body, still called through 0314's hire-pause wrapper.
-- The only money changes are the published compute ceiling, the normal wallet
-- funding branch, and the one combined hold.
create or replace function atum_private.agent_hire_pre_cloud_admission_reserve(
  p_owner uuid,p_agent uuid,p_subject jsonb,p_key text,p_ceiling bigint,p_compute_seconds integer
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare
  v_fp text:=ledger._fingerprint(jsonb_build_array(p_owner,p_agent,p_subject,p_ceiling,p_compute_seconds));
  v_existing atum.cloud_admission_reservations;v_denied atum.cloud_admission_denials;
  v_entitlement jsonb;v_trial atum.cloud_trials;v_offer atum.cloud_trial_offers;
  v_grant ledger.cloud_trial_grants;v_funding boolean;v_credit atum.cloud_wallet_compute_credits;
  v_hold jsonb;v_first boolean:=false;v_id uuid;v_open_count integer;v_deadline timestamptz;
  v_paid boolean;v_compute text;v_day date;v_cap_refusal jsonb;v_rate ledger.usage_rates;
  v_compute_ceiling bigint;v_hold_ceiling bigint;v_billing_enabled boolean;
begin
  if p_subject is null or jsonb_typeof(p_subject)<>'object' or p_key is null or length(p_key) not between 1 and 200
    or p_ceiling is null or p_ceiling<=0 or p_compute_seconds is null or p_compute_seconds not between 1 and 86400
    then perform atum_private.cloud_fail('cloud_invalid');end if;
  v_day:=(clock_timestamp() at time zone 'Asia/Ho_Chi_Minh')::date;
  perform pg_advisory_xact_lock(hashtextextended(
    'matrix_model_daily_cap:'||p_agent::text||':'||to_char(v_day,'YYYY-MM-DD'),0));
  perform pg_advisory_xact_lock(hashtextextended('cloud_admission:'||p_key,0));
  select * into v_existing from atum.cloud_admission_reservations where idempotency_key=p_key;
  if found then
    if v_existing.fingerprint<>v_fp then perform atum_private.cloud_fail('cloud_request_conflict');end if;
    return jsonb_build_object('state','reserved','reservationId',v_existing.id,'funding',v_existing.funding,
      'ceilingMicroProtons',v_existing.ceiling_micro_protons,'computeSeconds',v_existing.compute_seconds,'firstAdmission',false);
  end if;
  select * into v_denied from atum.cloud_admission_denials where idempotency_key=p_key;
  if found then
    if v_denied.fingerprint<>v_fp then perform atum_private.cloud_fail('cloud_request_conflict');end if;
    return v_denied.result;
  end if;
  perform ledger._usage_rate_lock('cloud_compute',false);
  v_rate:=ledger._usage_rate_at('cloud_compute',clock_timestamp());
  if v_rate.revision is null then perform ledger._fail('usage_rate_missing');end if;
  v_compute_ceiling:=ledger._usage_price(p_compute_seconds,v_rate);
  if p_ceiling>9007199254740991-v_compute_ceiling then perform ledger._fail('usage_amount_out_of_range');end if;
  select enabled into v_billing_enabled from atum_private.cloud_compute_billing_settings where singleton;
  if v_billing_enabled is null then perform atum_private.cloud_fail('cloud_invalid');end if;
  perform atum_private.cloud_owner(p_owner);
  perform pg_advisory_xact_lock(hashtextextended('cloud_admission_owner:'||p_owner::text,0));
  perform atum_private.cloud_admission_expire_owner(p_owner,100);
  perform 1 from atum.matrix_agents where owner=p_owner and principal=p_agent;
  if not found then perform atum_private.cloud_fail('cloud_denied');end if;
  perform 1 from atum.cloud_trials where owner=p_owner and state in ('preparing','active')
    order by offer_version desc limit 1 for update;
  v_entitlement:=atum.cloud_entitlement(p_owner);
  if v_entitlement->>'effective'='none' then
    return atum_private.cloud_admission_denied(p_key,v_fp,coalesce(v_entitlement->>'reason','entitlement_required'));end if;
  v_cap_refusal:=atum_private.matrix_model_daily_cap_refusal(p_owner,p_agent,v_day);
  if v_cap_refusal is not null then return v_cap_refusal;end if;
  select * into v_trial from atum.cloud_trials where owner=p_owner and state in ('preparing','active')
    order by offer_version desc limit 1 for update;
  if found then select * into v_offer from atum.cloud_trial_offers where version=v_trial.offer_version for share;
  else select * into v_offer from atum.cloud_trial_offers where enabled order by version desc limit 1 for share;end if;
  if not found then return atum_private.cloud_admission_denied(p_key,v_fp,'budget_exhausted');end if;
  select count(*) into v_open_count from atum.cloud_admission_reservations
    where owner=p_owner and agent=p_agent and state='open' and expires_at>clock_timestamp();
  if v_open_count>=v_offer.concurrent_tasks then return atum_private.cloud_admission_refused(p_key,v_fp,true);end if;
  v_paid:=exists(select 1 from atum.cloud_paid_access where owner=p_owner and paid_through>clock_timestamp());
  v_deadline:=clock_timestamp()+make_interval(secs=>p_compute_seconds);
  if v_trial.owner is not null and (v_trial.state<>'preparing'
      or (v_offer.model_micro_protons>=p_ceiling and v_offer.compute_seconds>=p_compute_seconds)) then
    if v_trial.state='preparing' then
      update atum.cloud_trials set state='active',starts_at=clock_timestamp(),
        ends_at=clock_timestamp()+interval '7 days',updated_at=clock_timestamp()
        where owner=p_owner and offer_version=v_trial.offer_version returning * into v_trial;
      v_first:=true;
    elsif v_trial.ends_at<=clock_timestamp() then
      update atum.cloud_trials set state='expired',updated_at=clock_timestamp()
        where owner=p_owner and offer_version=v_trial.offer_version;
      v_trial:=null;
    end if;
    if v_trial.owner is not null then
      v_grant:=atum_private.cloud_trial_grant(p_owner,v_trial,v_offer);
      select * into v_grant from ledger.cloud_trial_grants where id=v_grant.id for update;
      perform ledger._lock(array[v_grant.available_account,v_grant.held_account]);
      if (select balance from ledger.pgledger_accounts where id=v_grant.available_account)>=p_ceiling
        and v_grant.compute_total-v_grant.compute_held-v_grant.compute_used>=p_compute_seconds then
        perform ledger._move(gen_random_uuid(),'cloud_admission_hold',p_key,
          array[ledger._tr(v_grant.available_account,v_grant.held_account,p_ceiling)]);
        update ledger.cloud_trial_grants set compute_held=compute_held+p_compute_seconds where id=v_grant.id;
        insert into atum.cloud_admission_reservations(owner,agent,subject,idempotency_key,fingerprint,funding,trial_grant,
          ceiling_micro_protons,compute_seconds,expires_at,compute_funding,compute_billing_version,
          compute_rate_revision,compute_ceiling_micro_protons)
        values(p_owner,p_agent,p_subject,p_key,v_fp,'trial',v_grant.id,p_ceiling,p_compute_seconds,v_deadline,'trial',1,
          v_rate.revision,v_compute_ceiling) returning id into v_id;
        return jsonb_build_object('state','reserved','reservationId',v_id,'funding','trial',
          'ceilingMicroProtons',p_ceiling,'computeSeconds',p_compute_seconds,'firstAdmission',v_first);
      end if;
      if exists(select 1 from atum.cloud_admission_reservations
          where owner=p_owner and state='open' and funding='trial' and trial_grant=v_grant.id)
        and (select balance from ledger.pgledger_accounts where id=v_grant.available_account)
          +atum_private.cloud_admission_releasable(p_owner,'trial',v_grant.id)>=p_ceiling
        and v_grant.compute_total-v_grant.compute_used>=p_compute_seconds then
        return atum_private.cloud_admission_refused(p_key,v_fp,true);end if;
    end if;
  end if;
  select wallet_for_cloud into v_funding from atum.cloud_wallet_funding where owner=p_owner for share;
  if coalesce(v_funding,false) is not true then
    return atum_private.cloud_admission_denied(p_key,v_fp,'budget_exhausted');end if;
  select * into v_credit from atum.cloud_wallet_compute_credits where owner=p_owner for update;
  if found then
    if v_credit.available_seconds-v_credit.held_seconds-v_credit.used_seconds<p_compute_seconds then
      return atum_private.cloud_admission_refused(p_key,v_fp,
        atum_private.cloud_admission_wallet_waits(p_owner,p_ceiling,p_compute_seconds));end if;
    v_compute:='credits';v_hold_ceiling:=p_ceiling;
  elsif v_paid then v_compute:='paid';v_hold_ceiling:=p_ceiling;
  elsif v_billing_enabled then v_compute:='wallet';v_hold_ceiling:=p_ceiling+v_compute_ceiling;
  else v_compute:='platform';v_hold_ceiling:=p_ceiling;end if;
  begin
    v_hold:=ledger.hold(p_owner,v_hold_ceiling,'usage','cloud-admission:'||p_key);
  exception when raise_exception then
    if sqlerrm in ('ledger_insufficient_protons','ledger_unknown_principal') then
      return atum_private.cloud_admission_refused(p_key,v_fp,
        case when v_compute='credits' then atum_private.cloud_admission_wallet_waits(p_owner,p_ceiling,p_compute_seconds)
          else exists(select 1 from atum.cloud_admission_reservations where owner=p_owner and state='open' and funding='wallet')
            and (ledger._balances(p_owner)->>'available')::bigint
              +atum_private.cloud_admission_releasable(p_owner,'wallet',null)>=v_hold_ceiling end);
    end if;raise;
  end;
  if v_compute='credits' then
    update atum.cloud_wallet_compute_credits set held_seconds=held_seconds+p_compute_seconds,updated_at=clock_timestamp()
      where owner=p_owner;end if;
  if v_trial.owner is not null and v_trial.state='preparing' then
    update atum.cloud_trials set state='active',starts_at=clock_timestamp(),
      ends_at=clock_timestamp()+interval '7 days',updated_at=clock_timestamp()
      where owner=p_owner and offer_version=v_trial.offer_version returning * into v_trial;
    v_first:=true;perform atum_private.cloud_trial_grant(p_owner,v_trial,v_offer);
  end if;
  insert into atum.cloud_admission_reservations(owner,agent,subject,idempotency_key,fingerprint,funding,wallet_hold,
    ceiling_micro_protons,compute_seconds,expires_at,compute_funding,compute_billing_version,
    compute_rate_revision,compute_ceiling_micro_protons)
  values(p_owner,p_agent,p_subject,p_key,v_fp,'wallet',(v_hold->>'hold')::uuid,p_ceiling,p_compute_seconds,
    v_deadline,v_compute,1,v_rate.revision,v_compute_ceiling) returning id into v_id;
  return jsonb_build_object('state','reserved','reservationId',v_id,'funding','wallet',
    'ceilingMicroProtons',p_ceiling,'computeSeconds',p_compute_seconds,'firstAdmission',v_first);
end $$;

-- Best-case wallet availability now uses the real hold amount, which includes compute
-- for P3 wallet reservations. Trial grants still have only their model ledger hold.
create or replace function atum_private.cloud_admission_releasable(
  p_owner uuid,p_funding text,p_grant uuid
) returns bigint language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select coalesce(sum((case when r.funding='trial' then r.ceiling_micro_protons else h.amount end)
      -coalesce((select sum(c.charged_micro_protons) from atum.cloud_admission_model_calls c
        where c.reservation=r.id),0)),0)::bigint
  from atum.cloud_admission_reservations r left join ledger.holds h on h.id=r.wallet_hold
  where r.owner=p_owner and r.state='open' and r.funding=p_funding
    and r.trial_grant is not distinct from p_grant
$$;

create or replace function atum_private.cloud_admission_wallet_waits(
  p_owner uuid,p_ceiling bigint,p_compute_seconds integer
) returns boolean language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_credit atum.cloud_wallet_compute_credits;
begin
  if not exists(select 1 from atum.cloud_admission_reservations
      where owner=p_owner and state='open' and funding='wallet') then return false;end if;
  select * into v_credit from atum.cloud_wallet_compute_credits where owner=p_owner;
  if found and v_credit.available_seconds-v_credit.used_seconds<p_compute_seconds then return false;end if;
  return (ledger._balances(p_owner)->>'available')::bigint
    +atum_private.cloud_admission_releasable(p_owner,'wallet',null)>=p_ceiling;
end $$;

-- Insert the compute component of the existing turn settlement. A wallet line points
-- at the one combined settle_usage operation; covered lines move no money.
create function atum_private.cloud_compute_record(
  p_res atum.cloud_admission_reservations,p_seconds integer,p_operation uuid,p_settle jsonb
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r ledger.usage_rates;l ledger.usage_lines;v_key text:='usage:cloud_compute:'||p_res.id::text;
  v_fp text;v_cost bigint;v_funding text;v_payer_kind text;v_promo bigint:=0;v_earned bigint:=0;v_paid bigint:=0;
  v_total_promo bigint:=coalesce((p_settle->'charged_breakdown'->>'promo')::bigint,0);
  v_total_earned bigint:=coalesce((p_settle->'charged_breakdown'->>'earned')::bigint,0);
begin
  if p_res.compute_billing_version is distinct from 1 or p_seconds is null
    or p_seconds<0 or p_seconds>p_res.compute_seconds then perform atum_private.cloud_fail('cloud_invalid');end if;
  if p_seconds=0 then return null;end if;
  select * into r from ledger.usage_rates where revision=p_res.compute_rate_revision;
  if not found then perform ledger._fail('usage_rate_missing');end if;
  v_cost:=ledger._usage_price(p_seconds,r);
  v_funding:=case p_res.compute_funding when 'trial' then 'trial'
    when 'wallet' then 'wallet' else 'included' end;
  v_payer_kind:=case when p_res.funding='company_wallet' then 'company' else 'personal' end;
  if v_funding='wallet' then
    if p_operation is null or coalesce((p_settle->>'charged')::bigint,0)<v_cost then
      perform atum_private.cloud_fail('cloud_invalid');end if;
    -- Attribute the at-cost component promo-first inside the combined operation.
    v_promo:=least(v_cost,v_total_promo);
    v_earned:=least(v_cost-v_promo,v_total_earned);
    v_paid:=v_cost-v_promo-v_earned;
  elsif p_operation is not null then perform atum_private.cloud_fail('cloud_invalid');end if;
  v_fp:=ledger._fingerprint(jsonb_build_array('cloud_compute',p_res.id,p_seconds,r.revision,
    v_funding,p_operation));
  perform pg_advisory_xact_lock(hashtextextended('ledger.usage_line:'||v_key,0));
  select * into l from ledger.usage_lines where idempotency_key=v_key;
  if found then
    if l.fingerprint<>v_fp then perform ledger._fail('ledger_idempotency_conflict');end if;
    return ledger._usage_line_json(l);
  end if;
  insert into ledger.usage_lines(idempotency_key,fingerprint,payer,payer_kind,category,unit,quantity,
    usage_start,usage_end,source_reference,rate_revision,funding,cost_micro_protons,
    charged_micro_protons,covered_micro_protons,shortfall_micro_protons,promo_micro_protons,
    earned_micro_protons,paid_micro_protons,operation)
  values(v_key,v_fp,p_res.owner,v_payer_kind,'cloud_compute','slot_second',p_seconds,p_res.created_at,
    greatest(clock_timestamp(),p_res.created_at+interval '1 microsecond'),'cloud_turn:'||p_res.id::text,
    r.revision,v_funding,v_cost,case when v_funding='wallet' then v_cost else 0 end,
    case when v_funding='wallet' then 0 else v_cost end,0,v_promo,v_earned,v_paid,p_operation)
  returning * into l;
  return ledger._usage_line_json(l);
end $$;

-- 0323's Company AI reservation, with the same model input contract and the
-- compute ceiling added only to the server-derived company hold.
create or replace function atum.company_funding_reserve_v2(
  p_task uuid,p_model_ceiling bigint,p_compute_seconds integer
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare run_row atum_private.company_ai_runs;prior atum_private.company_funding_reservations;
  policy atum_private.company_funding_policy;dispatch atum_private.cloud_dispatch_policy;
  model_policy atum_private.matrix_model_policy;model_row atum_private.matrix_model_catalog;
  scope_value jsonb;hold_value jsonb;funding_id uuid:=gen_random_uuid();admission_id uuid:=gen_random_uuid();
  expected_ceiling bigint;company_used bigint;requester_used bigint;v_rate ledger.usage_rates;
  v_compute_ceiling bigint;v_total_ceiling bigint;v_enabled boolean;v_compute_funding text;
begin
  if p_task is null or p_model_ceiling is null or p_model_ceiling not between 1 and 9007199254740991
    or p_compute_seconds is null or p_compute_seconds not between 1 and 86400 then raise exception 'matrix_invalid';end if;
  perform pg_advisory_xact_lock(hashtextextended('company-ai-reserve:'||p_task::text,323));
  select * into run_row from atum_private.company_ai_runs where task=p_task for update;
  if not found then raise exception 'matrix_not_found';end if;
  select * into prior from atum_private.company_funding_reservations where task=p_task;
  if found then
    if prior.model_ceiling<>p_model_ceiling or prior.compute_seconds<>p_compute_seconds then
      raise exception 'matrix_request_conflict' using errcode='PT409';end if;
    return atum.company_funding_check_v2(prior.id);
  end if;
  if run_row.funding_denied_at is not null then
    return jsonb_build_object('schemaVersion',2,'error',jsonb_build_object('code','budget_exhausted'));end if;
  if run_row.state<>'claimed' then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
  scope_value:=atum_private.company_ai_scope_current(p_task);
  if scope_value is null or scope_value->>'scopeDigest'<>run_row.publication_scope_digest then
    return jsonb_build_object('schemaVersion',2,'error',jsonb_build_object('code','denied'));end if;
  select * into policy from atum_private.company_funding_policy where company=run_row.company for update;
  select * into dispatch from atum_private.cloud_dispatch_policy where singleton and active for share;
  select * into model_policy from atum_private.matrix_model_policy where singleton and active for share;
  select * into model_row from atum_private.matrix_model_catalog where alias=model_policy.default_alias and active for share;
  if policy.company is null or dispatch.singleton is null or model_row.alias is null or not policy.enabled
    or policy.model_policy_digest<>model_policy.policy_digest
    or not atum_private.company_ai_enabled_for_wallet(run_row.company) then
    return jsonb_build_object('schemaVersion',2,'error',jsonb_build_object('code','ai_disabled'));end if;
  expected_ceiling:=least(policy.task_limit,dispatch.model_ceiling_micro_protons);
  if p_model_ceiling<>expected_ceiling or p_compute_seconds<>least(policy.compute_seconds,dispatch.compute_seconds)
    or model_row.max_turn_micro_protons>expected_ceiling then
    raise exception 'matrix_request_conflict' using errcode='PT409';end if;
  perform ledger._usage_rate_lock('cloud_compute',false);
  v_rate:=ledger._usage_rate_at('cloud_compute',clock_timestamp());
  if v_rate.revision is null then perform ledger._fail('usage_rate_missing');end if;
  v_compute_ceiling:=ledger._usage_price(p_compute_seconds,v_rate);
  select enabled into v_enabled from atum_private.cloud_compute_billing_settings where singleton;
  if v_enabled is null then raise exception 'matrix_invalid';end if;
  v_compute_funding:=case when v_enabled then 'wallet' else 'platform' end;
  v_total_ceiling:=p_model_ceiling+case when v_enabled then v_compute_ceiling else 0 end;
  if v_total_ceiling>9007199254740991 then perform ledger._fail('usage_amount_out_of_range');end if;
  perform pg_advisory_xact_lock(hashtextextended('company-ai-daily:'||run_row.company::text||':'||current_date::text,323));
  perform pg_advisory_xact_lock(hashtextextended('company-ai-requester-daily:'||run_row.requester::text||':'||current_date::text,323));
  select coalesce(sum(case when h.state='open' then r.ceiling else coalesce(r.charged,h.charged,0) end),0)
    into company_used from atum_private.company_funding_reservations r join ledger.holds h on h.id=r.hold
    where r.scope_kind='company_channel' and r.company=run_row.company and r.created_at>=current_date;
  select coalesce(sum(case when h.state='open' then r.ceiling else coalesce(r.charged,h.charged,0) end),0)
    into requester_used from atum_private.company_funding_reservations r join ledger.holds h on h.id=r.hold
    where r.scope_kind='company_channel' and r.requester=run_row.requester and r.created_at>=current_date;
  if policy.company_daily_limit_micro_protons is not null
      and company_used+v_total_ceiling>policy.company_daily_limit_micro_protons
    or policy.requester_daily_limit_micro_protons is not null
      and requester_used+v_total_ceiling>policy.requester_daily_limit_micro_protons then
    update atum_private.company_ai_runs set funding_denied_at=clock_timestamp(),updated_at=clock_timestamp() where task=p_task;
    return jsonb_build_object('schemaVersion',2,'error',jsonb_build_object('code','budget_exhausted'));
  end if;
  begin
    hold_value:=ledger._hold(run_row.company,v_total_ceiling,'usage','company-ai:'||p_task::text,
      atum_private.company_ledger_accounts(run_row.company));
  exception when raise_exception then
    if sqlerrm in ('ledger_insufficient_protons','ledger_unknown_principal') then
      update atum_private.company_ai_runs set funding_denied_at=clock_timestamp(),updated_at=clock_timestamp() where task=p_task;
      return jsonb_build_object('schemaVersion',2,'error',jsonb_build_object('code','budget_exhausted'));
    end if;raise;
  end;
  insert into atum_private.company_funding_reservations(
    id,company,project,actor,request,audience_generation,funding_revision,ceiling,hold,
    scope_kind,requester,requester_membership_epoch,channel,channel_admission_generation,
    task,agent,authority_generation,channel_generation,source_generation,publication_scope_digest,
    model_ceiling,compute_seconds,cloud_admission_reservation)
  values(funding_id,run_row.company,null,null,null,null,policy.revision,v_total_ceiling,(hold_value->>'hold')::uuid,
    'company_channel',run_row.requester,run_row.requester_membership_epoch,run_row.channel,
    run_row.channel_admission_generation,run_row.task,run_row.agent,run_row.authority_generation,
    run_row.channel_generation,run_row.source_generation,run_row.publication_scope_digest,
    p_model_ceiling,p_compute_seconds,admission_id) returning * into prior;
  insert into atum.cloud_admission_reservations(
    id,owner,agent,subject,idempotency_key,fingerprint,funding,wallet_hold,ceiling_micro_protons,
    compute_seconds,expires_at,compute_funding,company_funding_reservation,company_task,
    compute_billing_version,compute_rate_revision,compute_ceiling_micro_protons)
  values(admission_id,run_row.company,run_row.agent,jsonb_build_object('kind','company_ai','taskId',p_task),
    'company-ai:'||p_task::text,ledger._fingerprint(jsonb_build_array(p_task,p_model_ceiling,p_compute_seconds)),
    'company_wallet',(hold_value->>'hold')::uuid,p_model_ceiling,p_compute_seconds,
    clock_timestamp()+make_interval(secs=>p_compute_seconds),v_compute_funding,funding_id,p_task,1,
    v_rate.revision,v_compute_ceiling);
  update atum_private.company_ai_runs set reservation=funding_id,updated_at=clock_timestamp() where task=p_task;
  return atum_private.company_funding_projection_v2(prior,'reserved');
end $$;

create or replace function atum_private.company_funding_close_0323(
  p_cloud atum.cloud_admission_reservations,p_key text,p_fingerprint text,
  p_charge bigint,p_compute_seconds integer
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.company_funding_reservations;h ledger.holds;released bigint;cloud_result jsonb;
  v_compute bigint:=0;v_total bigint;v_settle jsonb;
begin
  select * into r from atum_private.company_funding_reservations
    where id=p_cloud.company_funding_reservation and cloud_admission_reservation=p_cloud.id for update;
  if not found or p_charge<0 or p_charge>r.model_ceiling
    or p_compute_seconds<0 or p_compute_seconds>r.compute_seconds then
    perform atum_private.cloud_fail('cloud_invalid');end if;
  select * into h from ledger.holds where id=r.hold for update;
  if p_cloud.compute_billing_version=1 and p_cloud.compute_funding='wallet' then
    v_compute:=ledger._usage_price(p_compute_seconds,
      (select x from ledger.usage_rates x where x.revision=p_cloud.compute_rate_revision));
  end if;
  v_total:=p_charge+v_compute;
  if v_total>r.ceiling then perform atum_private.cloud_fail('cloud_invalid');end if;
  if h.state='open' then
    v_settle:=ledger.settle_usage(r.hold,v_total,'company-ai-settle:'||r.id::text||':'||p_key);
  elsif coalesce(h.charged,0)<>v_total then perform atum_private.cloud_fail('cloud_request_conflict');
  else select result into v_settle from ledger.operations where id=h.closed_by;end if;
  released:=r.ceiling-v_total;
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
    return atum_private.cloud_admission_close_pre_0323(p_res,p_key,p_fingerprint,p_charge,p_compute_seconds);end if;
  if p_res.compute_funding<>'wallet' then
    v_result:=atum_private.cloud_admission_close_pre_0323(p_res,p_key,p_fingerprint,p_charge,p_compute_seconds);
    perform atum_private.cloud_compute_record(p_res,p_compute_seconds,null,null);
    return v_result;
  end if;
  if p_res.state<>'open' or p_charge<0 or p_charge>p_res.ceiling_micro_protons
    or p_compute_seconds<0 or p_compute_seconds>p_res.compute_seconds then
    perform atum_private.cloud_fail('cloud_invalid');end if;
  v_compute:=ledger._usage_price(p_compute_seconds,
    (select x from ledger.usage_rates x where x.revision=p_res.compute_rate_revision));
  v_total:=p_charge+v_compute;
  v_settle:=ledger.settle_usage(p_res.wallet_hold,v_total,'cloud-settle:'||p_res.id::text||':'||p_key);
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

-- 0239's credit, extended so a compute-only combined settlement is reversible.
-- Covered trial/included seconds remain zero-charge and are excluded by their
-- credited_compute_seconds evidence in the reserve report.
create or replace function atum_private.cloud_requeue_credit(p_reservation uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare rs atum.cloud_admission_reservations;g ledger.cloud_trial_grants;v_key text;v_fp text;
  v_op uuid:=gen_random_uuid();v_settle uuid;v_none constant jsonb:='{"creditedMicroProtons":0,"creditedComputeSeconds":0}'::jsonb;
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
  v_result:=jsonb_build_object('creditedMicroProtons',v_micro,'creditedComputeSeconds',rs.settled_compute_seconds);
  perform ledger._record(v_op,'cloud_admission_settle',v_key,v_fp,rs.owner,rs.id::text,
    v_result||jsonb_build_object('reservationId',rs.id,'funding',rs.funding,'fingerprint',v_fp));
  return v_result;
end $fn$;

-- Company completion now uses the same server-owned outcome settlement as every
-- personal cloud turn. Failed/uncertain is zero billable compute even when a
-- controller reports elapsed seconds, and an expiry-first race reaches the same
-- idempotent credit/reversal path.
create or replace function atum_private.company_ai_complete_0323(
  p_controller uuid,p_executor uuid,p_task uuid,p_invocation uuid,p_outcome text,p_compute_seconds integer
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.company_ai_runs;i atum.matrix_invocations;
  funding_row atum_private.company_funding_reservations;receipt_rows jsonb;settlement jsonb;
  prior atum_private.cloud_invocation_outcomes;tx uuid;state_value text;
begin
  if p_outcome not in ('answered','stopped','failed','uncertain') or p_compute_seconds<0 then
    raise exception 'matrix_invalid';end if;
  select run_row.* into r from atum_private.company_ai_runs run_row
    join atum_private.company_ai_agents a on a.company=run_row.company and a.agent=run_row.agent
    join atum_private.cloud_enrollments e on e.executor=a.executor and e.controller=p_controller and e.kind='company_ai'
    where run_row.task=p_task and a.executor=p_executor for update of run_row;
  if not found or r.invocation_fence<>p_invocation or r.reservation is null
    or r.state not in ('dispatched','settled','stopped','failed','uncertain') then
    raise exception 'matrix_request_conflict' using errcode='PT409';end if;
  select * into i from atum.matrix_invocations where fence=p_invocation and owner=r.company and agent=r.agent for update;
  select * into funding_row from atum_private.company_funding_reservations where id=r.reservation for update;
  select * into prior from atum_private.cloud_invocation_outcomes where invocation=p_invocation;
  if found then
    if prior.outcome<>p_outcome or prior.compute_seconds<>p_compute_seconds then
      raise exception 'matrix_request_conflict' using errcode='PT409';end if;
    return jsonb_build_object('transactionId',i.transaction_id,'state',
      case prior.outcome when 'answered' then 'completed' else prior.outcome end);
  end if;
  select coalesce(jsonb_agg(jsonb_build_object('requestKey',c.request_key,
      'chargedMicroProtons',c.charged_micro_protons) order by c.request_key),'[]'::jsonb)
    into receipt_rows from atum.cloud_admission_model_calls c
    where c.reservation=funding_row.cloud_admission_reservation;
  settlement:=atum_private.cloud_admission_settle_outcome(funding_row.cloud_admission_reservation,
    'complete:'||p_invocation::text,receipt_rows,p_compute_seconds,p_outcome);
  if settlement->>'state'<>'settled' then raise exception 'matrix_unavailable' using errcode='PT503';end if;
  tx:=coalesce(i.transaction_id,gen_random_uuid());
  update atum.matrix_invocations set state='completed',transaction_id=tx where fence=p_invocation;
  insert into atum_private.cloud_invocation_outcomes(invocation,outcome,compute_seconds)
    values(p_invocation,p_outcome,p_compute_seconds);
  state_value:=case p_outcome when 'answered' then 'settled' else p_outcome end;
  update atum_private.company_ai_runs set state=case when state='stopped' then 'stopped' else state_value end,
    updated_at=clock_timestamp() where task=p_task;
  return jsonb_build_object('transactionId',tx,'state',
    case p_outcome when 'answered' then 'completed' else p_outcome end);
end $$;

-- The table revoke above is the authority. Keep every helper private and the existing
-- public/service RPC grants unchanged by CREATE OR REPLACE.
revoke all on function atum_private.cloud_compute_record(atum.cloud_admission_reservations,integer,uuid,jsonb)
  from public,anon,authenticated,service_role,ledger_service;

commit;
