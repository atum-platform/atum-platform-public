-- Owner 2026-11-10: subscriptions are additive only; core behavior must never depend on them.
-- Existing managed reservation, pricing, daily-cap and gateway checks remain authoritative.
begin;
set local lock_timeout='10s';
alter table atum.cloud_admission_reservations add column if not exists subscription_fallback_reason text
  check(subscription_fallback_reason in ('unattended','subscription_unavailable','subscription_grant_invalid',
    'subscription_refused','subscription_timeout','subscription_rate_limited'));

do $$ begin
  if md5((select prosrc from pg_proc where oid=to_regprocedure(
    'atum_private.matrix_model_apply_grant(jsonb,uuid)'))) is distinct from '9907ec8fea119c48613e04f6c234c165' then
    raise exception '0433 model apply predecessor changed';
  end if;
end $$;
alter function atum_private.matrix_model_apply_grant(jsonb,uuid) rename to matrix_model_apply_grant_pre_0433;

-- Resolve the retained Atum choice directly, without editing the saved subscription choice.
create function atum_private.matrix_model_apply_managed_fallback(p_result jsonb,p_invocation uuid,p_reason text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare g atum_private.cloud_model_grants; resolved jsonb; model jsonb; google_state text;
begin
  select * into strict g from atum_private.cloud_model_grants where invocation=p_invocation for update;
  perform pg_advisory_xact_lock_shared(hashtextextended('atum.model-choice:'||g.agent::text,0));
  resolved:=atum_private.matrix_model_choice_snapshot(g.owner,g.agent)->'grant';
  if resolved->>'state' is distinct from 'active' then
    raise exception 'matrix_denied' using detail=coalesce(resolved->>'reason','model_unavailable');
  end if;
  update atum_private.cloud_model_grants set model_source='atum',subscription_model=null,
    subscription_connection_revision=null,relay_device_service_id=null,relay_revision=null,
    aliases=jsonb_build_array(resolved->>'alias'),model_alias=resolved->>'alias',model_choice=resolved->>'model',
    model_effort=resolved->>'effort',model_policy_digest=resolved->>'policyDigest',
    model_context_tokens=(resolved->>'contextBudget')::integer,model_output_tokens=(resolved->>'outputBudget')::integer,
    model_max_turn_micro_protons=least((resolved->>'maxTurnMicroProtons')::bigint,g.ceiling_micro_protons)
    where invocation=p_invocation;
  model:=jsonb_build_object('token',p_result#>>'{grants,model,token}','expiresAt',floor(extract(epoch from g.expires_at)*1000),
    'aliases',jsonb_build_array(resolved->>'alias'),'alias',resolved->>'alias','model',resolved->>'model',
    'effort',resolved->>'effort','policyDigest',resolved->>'policyDigest',
    'contextBudget',(resolved->>'contextBudget')::integer,'outputBudget',(resolved->>'outputBudget')::integer,
    'maxTurnMicroProtons',least((resolved->>'maxTurnMicroProtons')::bigint,g.ceiling_micro_protons),
    'funding',g.funding,'ceilingMicroProtons',g.ceiling_micro_protons);
  -- Keep the existing Google restricted route, including its live latch checks.
  google_state:=atum_private.google_route_state(g.owner,g.agent);
  if google_state<>'none' then
    perform atum_private.google_protect_grant(p_invocation,g.owner,g.agent);
    model:=(model-'effort'-'policyDigest')||jsonb_build_object('aliases',jsonb_build_array('google-protected'),
      'alias','google-protected','model','google-protected','googlePolicy','limited_use_v1','latchState',google_state,
      'contextBudget',1032192,'outputBudget',16384,'maxTurnMicroProtons',least(17040015360,g.ceiling_micro_protons));
  end if;
  update atum.cloud_admission_reservations set subscription_fallback_reason=p_reason where id=g.reservation and state='open';
  if not found then raise exception 'matrix_denied' using detail='wrong_state'; end if;
  return jsonb_set(p_result,'{grants,model}',model,false);
end $$;

create function atum_private.matrix_model_apply_grant(p_result jsonb,p_invocation uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare g atum_private.cloud_model_grants; unattended boolean; resolved jsonb;
begin
  select * into strict g from atum_private.cloud_model_grants where invocation=p_invocation for update;
  if exists(select 1 from atum_private.matrix_chatgpt_model_choices where owner=g.owner and agent=g.agent)
    or exists(select 1 from atum_private.matrix_subscription_model_choices where owner=g.owner and agent=g.agent) then
    unattended:=exists(select 1 from atum_private.cloud_occurrences where id=p_invocation)
      or exists(select 1 from atum_private.cloud_agent_queue q join atum.matrix_invocations i on i.fence=p_invocation
        where q.agent_principal=g.agent and q.room_id=i.room and q.event_id=i.event and q.origin_kind='schedule');
    if unattended then return atum_private.matrix_model_apply_managed_fallback(p_result,p_invocation,'unattended'); end if;
    resolved:=atum_private.matrix_model_grant_resolve(g.owner,g.agent);
    if resolved->>'state' is distinct from 'active' then
      return atum_private.matrix_model_apply_managed_fallback(p_result,p_invocation,'subscription_unavailable');
    end if;
  end if;
  return atum_private.matrix_model_apply_grant_pre_0433(p_result,p_invocation);
end $$;

-- Exactly one exchange per invocation. Rotate the random token: the old subscription token
-- never becomes valid at the managed gateway. All effects retain the original reservation.
create function atum.cloud_controller_model_fallback(p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare g atum_private.cloud_model_grants; token text; result jsonb; b atum.cloud_admission_reservations; owner_id uuid; resolved jsonb;
begin
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest) then raise exception 'matrix_denied'; end if;
  if p_input is null or jsonb_typeof(p_input)<>'object' or
    (select array_agg(k order by k) from jsonb_object_keys(p_input) k) <> array['executorId','invocationId','leaseToken','reason','token'] or
    p_input->>'executorId' is distinct from p_executor::text or coalesce(p_input->>'token','') !~ '^[A-Za-z0-9_-]{43}$' or
    coalesce(p_input->>'reason','') not in ('subscription_unavailable','subscription_grant_invalid','subscription_refused','subscription_timeout','subscription_rate_limited')
    then raise exception 'matrix_invalid'; end if;
  select owner into owner_id from atum_private.cloud_model_grants where invocation=(p_input->>'invocationId')::uuid;
  if owner_id is null or not atum_private.cloud_owner_serial(owner_id) then raise exception 'matrix_denied'; end if;
  select * into g from atum_private.cloud_model_grants where invocation=(p_input->>'invocationId')::uuid
    and controller=p_controller and executor=p_executor and lease_token=(p_input->>'leaseToken')::uuid for update;
  if not found or g.model_source not in ('chatgpt_plan','opencode_go') or g.expires_at<=clock_timestamp()
    or not atum_private.cloud_digest_equal(g.token_digest,encode(extensions.digest(p_input->>'token','sha256'),'hex')) then
    raise exception 'matrix_denied' using detail='wrong_state'; end if;
  select * into strict b from atum.cloud_admission_reservations where id=g.reservation for update;
  if b.state<>'open' or b.subscription_fallback_reason is not null then raise exception 'matrix_denied' using detail='wrong_state'; end if;
  if g.stopped_at is not null then
    resolved:=atum_private.matrix_model_grant_resolve(g.owner,g.agent);
    if resolved->>'state'='active' and
      ((g.model_source='chatgpt_plan' and resolved->>'source'='chatgpt_plan'
        and (resolved->>'relayRevision')::bigint=g.relay_revision)
      or (g.model_source='opencode_go' and resolved->>'source'='opencode_go'
        and (resolved->>'connectionRevision')::bigint=g.subscription_connection_revision)) then
      raise exception 'matrix_denied' using detail='wrong_state';
    end if;
  end if;
  token:=replace(translate(encode(extensions.gen_random_bytes(32),'base64'),'+/','-_'),'=','');
  -- Connection disable stops subscription tokens too. Rotate that token and recheck the
  -- actual turn Stop/enrollment/lease ledgers below; subscription revocation alone is not a turn Stop.
  update atum_private.cloud_model_grants set token_digest=encode(extensions.digest(token,'sha256'),'hex'),stopped_at=null where invocation=g.invocation;
  result:=jsonb_build_object('invocationId',g.invocation,'state','dispatched','expiresAt',floor(extract(epoch from g.expires_at)*1000),
    'grants',jsonb_build_object('model',jsonb_build_object('token',token)),
    'budget',jsonb_build_object('reservationId',b.id,'funding',b.funding,'ceilingMicroProtons',b.ceiling_micro_protons,
      'computeSeconds',b.compute_seconds,'firstAdmission',false));
  result:=atum_private.matrix_model_apply_managed_fallback(result,g.invocation,p_input->>'reason');
  -- Native live check includes lease/Stop/access/Google/policy; gateway will check again per call.
  if atum.cloud_model_grant_check(encode(extensions.digest(token,'sha256'),'hex'),p_controller,p_credential_digest)->>'state' is distinct from 'active' then
    raise exception 'matrix_denied' using detail='stale_term'; end if;
  return result;
end $$;
revoke all on function atum_private.matrix_model_apply_managed_fallback(jsonb,uuid,text),
  atum_private.matrix_model_apply_grant(jsonb,uuid),atum_private.matrix_model_apply_grant_pre_0433(jsonb,uuid),
  atum.cloud_controller_model_fallback(uuid,text,uuid,jsonb) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.cloud_controller_model_fallback(uuid,text,uuid,jsonb) to service_role;
-- Preserve the current compute-billing admission body and all its funding controls.
do $$ begin
  if md5((select prosrc from pg_proc where oid=to_regprocedure(
    'atum_private.agent_hire_pre_cloud_admission_reserve(uuid,uuid,jsonb,text,bigint,integer)'))) is distinct from 'e332fbc4bbb65c74866ff3dd611527a5' then
    raise exception '0433 admission predecessor changed';
  end if;
end $$;
alter function atum_private.agent_hire_pre_cloud_admission_reserve(uuid,uuid,jsonb,text,bigint,integer)
 rename to subscription_admission_pre_0433;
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
  -- Free interactive subscription inference is exempt; scheduled turns and every
  -- managed inference still use the ordinary cap (including after an exchange).
  if (p_subject->>'kind'='turn'
    and exists(select 1 from atum_private.matrix_chatgpt_model_choices where owner=p_owner and agent=p_agent
      union all select 1 from atum_private.matrix_subscription_model_choices where owner=p_owner and agent=p_agent)
    and not exists(select 1 from atum_private.cloud_agent_queue q where q.agent_principal=p_agent
      and q.room_id=p_subject->>'roomId' and q.event_id=p_subject->>'eventId' and q.origin_kind='schedule')
    and atum_private.matrix_model_grant_resolve(p_owner,p_agent)->>'state'='active') is not true then
    v_cap_refusal:=atum_private.matrix_model_daily_cap_refusal(p_owner,p_agent,v_day);
  end if;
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
revoke all on function atum_private.agent_hire_pre_cloud_admission_reserve(uuid,uuid,jsonb,text,bigint,integer),
 atum_private.subscription_admission_pre_0433(uuid,uuid,jsonb,text,bigint,integer)
 from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
commit;
