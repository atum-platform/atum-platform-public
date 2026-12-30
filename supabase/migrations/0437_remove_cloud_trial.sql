-- 0437: retire the cloud trial; every new personal turn uses the Proton wallet.
--
-- Owner ruling, 2026-11-10: "remove the cloud trial. Keep it simple: proton wallet,
-- starter grant, everything gets charged out of that budget". Historical offers,
-- trials, requests, grants and reservations remain queryable. This migration creates
-- no replacement allowance and moves no unused trial value into a wallet.
--
-- New behavior:
--   * no offer is enabled and no trial decision writes a row;
--   * active trials end at this migration's clock time;
--   * cloud status uses the existing `paid` wire value for automatic wallet access;
--   * personal admission always makes one wallet hold for model plus compute;
--   * company admission remains `company_wallet`, and compute can no longer fall
--     back to platform coverage through the old emergency switch;
--   * the old `atum-cloud-admission-expiry` cron registration is retired. The same
--     reservation-recovery function is retained under a wallet-named job so open
--     historical reservations and wallet holds still close safely.
--
-- The legacy trial/funding RPCs remain as read-only compatibility adapters for
-- installed 0.20.45/0.20.46 clients. They return a successful wallet-backed shape
-- and never create trial or funding-request history.
-- Rollback: supabase/rollbacks/0437_remove_cloud_trial.down.sql. The rollback restores
-- function bodies and the old cron name, but deliberately does not resurrect ended
-- trials, re-enable offers or undo automatic wallet funding.
begin;
set local lock_timeout='10s';

do $$
begin
  if md5((select prosrc from pg_proc where oid=to_regprocedure('atum.cloud_entitlement(uuid)')))
      is distinct from '7448abaf97960f3bde9b35a8655955e6'
    or md5((select prosrc from pg_proc where oid=to_regprocedure('atum.cloud_status(uuid)')))
      is distinct from 'dc37d1f1999a350d008bddb582c249d5'
    or md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum.cloud_trial_decide(uuid,uuid,text,integer,integer)')))
      is distinct from 'dfd7f694eafc2e7dd7b6eac1ba4b0896'
    or md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum.cloud_wallet_funding_set(uuid,uuid,boolean)')))
      is distinct from 'f8d037328cefb12f6add2e41ddd91b3f'
    or md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum_private.agent_hire_pre_cloud_admission_reserve(uuid,uuid,jsonb,text,bigint,integer)')))
      is distinct from '19857be287bf77f3e8d27d24be7ff990'
    or to_regprocedure('atum_private.matrix_preferred_executor(uuid,uuid,text)') is null then
    raise exception '0437 refused: cloud trial/wallet predecessors changed';
  end if;
  if exists(select 1 from pg_constraint where conrelid='atum_private.cloud_compute_billing_settings'::regclass
      and conname='cloud_compute_billing_settings_wallet_only_0437') then
    raise exception '0437 refused: wallet-only compute constraint already exists';
  end if;
end $$;

-- Preserve every historical row. Only the offer switch and the still-open trial clock move.
update atum.cloud_trial_offers set enabled=false where enabled;
update atum.cloud_trials
set state='expired', ends_at=least(ends_at,clock_timestamp()), updated_at=clock_timestamp()
where state='active';

-- Existing clients may still read this row. Future admission does not depend on it.
insert into atum.cloud_wallet_funding(owner,wallet_for_cloud,updated_at)
select id,true,clock_timestamp() from atum.principals where kind='human' and state='active'
on conflict(owner) do update set wallet_for_cloud=true,updated_at=excluded.updated_at
where not atum.cloud_wallet_funding.wallet_for_cloud;

-- Company reservations already use company_wallet. Make their compute half wallet-only too.
update atum_private.cloud_compute_billing_settings
set enabled=true,updated_at=clock_timestamp() where singleton and not enabled;
alter table atum_private.cloud_compute_billing_settings
  add constraint cloud_compute_billing_settings_wallet_only_0437 check(enabled);

alter function atum.cloud_entitlement(uuid) rename to cloud_entitlement_pre_0437;
create function atum.cloud_entitlement(p_owner uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  perform atum_private.cloud_owner(p_owner);
  return jsonb_build_object('effective','paid');
end $$;

alter function atum.cloud_status(uuid) rename to cloud_status_pre_0437;
create function atum.cloud_status(p_owner uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_wallet jsonb;
begin
  perform atum_private.cloud_owner(p_owner);
  v_wallet:=ledger._balances(p_owner);
  v_wallet:=jsonb_build_object(
    'availableMicroProtons',v_wallet->'available',
    'usableForCloud',true);
  return jsonb_build_object(
    'asOf',floor(extract(epoch from clock_timestamp())*1000),
    'access',jsonb_build_object('effective','paid'),
    'trial',null,
    'funding',jsonb_build_object(
      'trialModel',null,'compute',null,'storage',null,'wallet',v_wallet));
end $$;

-- 0168's local-first preference selector deliberately used the read-only cloud
-- entitlement shape. Keep that authority boundary, but let wallet-backed access
-- satisfy it now that trial/paid-access rows no longer control new admission.
alter function atum_private.matrix_preferred_executor(uuid,uuid,text)
  rename to matrix_preferred_executor_pre_0437;
create function atum_private.matrix_preferred_executor(
  p_owner uuid,p_agent uuid,p_sender text
) returns table(executor uuid,until_at timestamptz,eligible_count bigint)
language sql security definer set search_path=pg_catalog,pg_temp as $$
  with eligible as (
    select x.id,x.kind,x.host_device,t.attempted_at,
      least(x.expires_at,t.attempted_at+interval '60 seconds') until_at
    from atum_private.matrix_lease_attempts t
      join atum.matrix_executors x on x.id=t.executor
    where t.owner=p_owner and t.agent=p_agent and x.owner=p_owner and x.agent=p_agent
      and x.state='active' and x.expires_at>clock_timestamp()
      and t.attempted_at>clock_timestamp()-interval '60 seconds'
      and (x.kind='local' or (x.kind='cloud' and exists(
        select 1 from atum_private.cloud_enrollments e
          join atum_private.cloud_controllers c on c.id=e.controller and c.active
          join atum_private.cloud_runtime_revisions v on v.active
            and v.revision=t.readiness->>'runtimeRevision'
            and v.capabilities=t.readiness->'capabilities'
            and v.definition_revision=(t.readiness->>'definitionRevision')::integer
        where e.executor=x.id and e.owner=p_owner and e.agent=p_agent
          and e.kind='cloud' and e.state='active' and e.trust='trusted'
          and atum_private.cloud_consent_current(e.owner,e.kind,e.disclosure_version)
          and (atum.cloud_entitlement(p_owner)->>'effective') in ('trial','paid')
      )))
  ) select id,until_at,count(*) over() from eligible
    order by case when kind='local' and host_device=p_sender then 0
      when kind='cloud' then 1 else 2 end,
      attempted_at desc,id limit 1;
$$;

alter function atum.cloud_trial_decide(uuid,uuid,text,integer,integer)
  rename to cloud_trial_decide_pre_0437;
create function atum.cloud_trial_decide(
  p_owner uuid,p_request_id uuid,p_operation text,p_offer_version integer,
  p_disclosure_version integer default null
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if p_request_id is null or p_operation not in ('accept','decline') or p_offer_version is null
    or p_offer_version<1
    or (p_operation='accept' and p_disclosure_version is null)
    or (p_operation='decline' and p_disclosure_version is not null) then
    perform atum_private.cloud_fail('cloud_invalid');
  end if;
  perform atum_private.cloud_owner(p_owner);
  if p_operation='accept' then
    -- Old clients reached the starter grant through this step. Claim the existing
    -- allowance policy exactly once; this is not trial conversion or a new grant.
    perform atum.matrix_starter_grant(p_owner);
  end if;
  -- `active` is the only old acceptance result that proceeds without another
  -- consent wall. `funding=wallet` makes the compatibility meaning explicit.
  return jsonb_build_object('trial',jsonb_build_object(
    'status',case when p_operation='accept' then 'active' else 'declined' end,
    'offerVersion',p_offer_version,'startableNow',false,'funding','wallet'));
end $$;

alter function atum.cloud_wallet_funding_set(uuid,uuid,boolean)
  rename to cloud_wallet_funding_set_pre_0437;
create function atum.cloud_wallet_funding_set(
  p_owner uuid,p_request_id uuid,p_wallet_for_cloud boolean
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if p_request_id is null or p_wallet_for_cloud is null then
    perform atum_private.cloud_fail('cloud_invalid');
  end if;
  perform atum_private.cloud_owner(p_owner);
  return jsonb_build_object('wallet',jsonb_build_object('walletForCloud',true));
end $$;

alter function atum_private.agent_hire_pre_cloud_admission_reserve(
  uuid,uuid,jsonb,text,bigint,integer)
  rename to cloud_admission_reserve_pre_0437;
create function atum_private.agent_hire_pre_cloud_admission_reserve(
  p_owner uuid,p_agent uuid,p_subject jsonb,p_key text,p_ceiling bigint,p_compute_seconds integer
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare
  v_fp text:=ledger._fingerprint(jsonb_build_array(p_owner,p_agent,p_subject,p_ceiling,p_compute_seconds));
  v_existing atum.cloud_admission_reservations;v_denied atum.cloud_admission_denials;
  v_hold jsonb;v_id uuid;v_open_count integer;v_concurrent integer;v_deadline timestamptz;
  v_day date;v_cap_refusal jsonb;v_rate ledger.usage_rates;
  v_compute_ceiling bigint;v_hold_ceiling bigint;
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
      'ceilingMicroProtons',v_existing.ceiling_micro_protons,'computeSeconds',v_existing.compute_seconds,
      'firstAdmission',false);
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
  v_hold_ceiling:=p_ceiling+v_compute_ceiling;
  perform atum_private.cloud_owner(p_owner);
  perform pg_advisory_xact_lock(hashtextextended('cloud_admission_owner:'||p_owner::text,0));
  perform atum_private.cloud_admission_expire_owner(p_owner,100);
  perform 1 from atum.matrix_agents where owner=p_owner and principal=p_agent;
  if not found then perform atum_private.cloud_fail('cloud_denied');end if;

  -- Preserve 0433's subscription exemption for attended turns. Everything that
  -- reaches managed inference still uses the ordinary daily cap and this wallet.
  if (p_subject->>'kind'='turn'
    and exists(select 1 from atum_private.matrix_chatgpt_model_choices where owner=p_owner and agent=p_agent
      union all select 1 from atum_private.matrix_subscription_model_choices where owner=p_owner and agent=p_agent)
    and not exists(select 1 from atum_private.cloud_agent_queue q where q.agent_principal=p_agent
      and q.room_id=p_subject->>'roomId' and q.event_id=p_subject->>'eventId' and q.origin_kind='schedule')
    and atum_private.matrix_model_grant_resolve(p_owner,p_agent)->>'state'='active') is not true then
    v_cap_refusal:=atum_private.matrix_model_daily_cap_refusal(p_owner,p_agent,v_day);
  end if;
  if v_cap_refusal is not null then return v_cap_refusal;end if;

  -- The disabled historical offer remains the established capacity setting, but
  -- never funds or starts a trial. A clean installation without an offer is one slot.
  select concurrent_tasks into v_concurrent from atum.cloud_trial_offers
    order by version desc limit 1;
  v_concurrent:=coalesce(v_concurrent,1);
  select count(*) into v_open_count from atum.cloud_admission_reservations
    where owner=p_owner and agent=p_agent and state='open' and expires_at>clock_timestamp();
  if v_open_count>=v_concurrent then return atum_private.cloud_admission_refused(p_key,v_fp,true);end if;
  v_deadline:=clock_timestamp()+make_interval(secs=>p_compute_seconds);
  begin
    v_hold:=ledger.hold(p_owner,v_hold_ceiling,'usage','cloud-admission:'||p_key);
  exception when raise_exception then
    if sqlerrm in ('ledger_insufficient_protons','ledger_unknown_principal') then
      return atum_private.cloud_admission_refused(p_key,v_fp,
        exists(select 1 from atum.cloud_admission_reservations where owner=p_owner and state='open' and funding='wallet')
        and (ledger._balances(p_owner)->>'available')::bigint
          +atum_private.cloud_admission_releasable(p_owner,'wallet',null)>=v_hold_ceiling);
    end if;raise;
  end;
  insert into atum.cloud_admission_reservations(
    owner,agent,subject,idempotency_key,fingerprint,funding,wallet_hold,
    ceiling_micro_protons,compute_seconds,expires_at,compute_funding,compute_billing_version,
    compute_rate_revision,compute_ceiling_micro_protons)
  values(p_owner,p_agent,p_subject,p_key,v_fp,'wallet',(v_hold->>'hold')::uuid,
    p_ceiling,p_compute_seconds,v_deadline,'wallet',1,v_rate.revision,v_compute_ceiling)
  returning id into v_id;
  return jsonb_build_object('state','reserved','reservationId',v_id,'funding','wallet',
    'ceilingMicroProtons',p_ceiling,'computeSeconds',p_compute_seconds,'firstAdmission',false);
end $$;

revoke all on function atum.cloud_entitlement(uuid),atum.cloud_status(uuid),
  atum.cloud_trial_decide(uuid,uuid,text,integer,integer),
  atum.cloud_wallet_funding_set(uuid,uuid,boolean)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.cloud_entitlement(uuid),atum.cloud_status(uuid),
  atum.cloud_trial_decide(uuid,uuid,text,integer,integer),
  atum.cloud_wallet_funding_set(uuid,uuid,boolean) to service_role;
revoke all on function atum.cloud_entitlement_pre_0437(uuid),
  atum.cloud_status_pre_0437(uuid),
  atum.cloud_trial_decide_pre_0437(uuid,uuid,text,integer,integer),
  atum.cloud_wallet_funding_set_pre_0437(uuid,uuid,boolean)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function atum_private.agent_hire_pre_cloud_admission_reserve(
  uuid,uuid,jsonb,text,bigint,integer)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function atum_private.cloud_admission_reserve_pre_0437(
  uuid,uuid,jsonb,text,bigint,integer)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function atum_private.matrix_preferred_executor(uuid,uuid,text),
  atum_private.matrix_preferred_executor_pre_0437(uuid,uuid,text)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

-- Stop the legacy registration without abandoning financial recovery.
do $$ declare v_job bigint;
begin
  if to_regclass('cron.job') is not null and to_regprocedure('cron.schedule(text,text,text)') is not null then
    for v_job in select jobid from cron.job
      where jobname in ('atum-cloud-admission-expiry','atum-cloud-wallet-admission-expiry')
    loop perform cron.unschedule(v_job);end loop;
    perform cron.schedule('atum-cloud-wallet-admission-expiry','* * * * *',
      'select atum.cloud_admission_expire(100)');
  end if;
end $$;

notify pgrst,'reload schema';
commit;
