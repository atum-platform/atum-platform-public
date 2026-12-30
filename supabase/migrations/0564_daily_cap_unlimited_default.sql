-- DAILY-CAP-UNLIMITED-DEFAULT-1111: an unset daily model budget is unlimited.
-- Keep configured caps, usage, revision fences and function identities/ACLs.
begin;
set local lock_timeout='5s';

-- This private receipt field records authorized model budget, never a debit.
alter table atum_private.s2_company_turn_receipts
  add column if not exists daily_budget_micro_protons bigint check (daily_budget_micro_protons > 0);

do $migration$
declare target regprocedure; predecessor text; body text;
begin
  target:='atum_private.matrix_model_daily_cap(uuid,uuid)'::regprocedure;
  select p.prosrc into strict predecessor from pg_proc p where p.oid=target;
  if md5(predecessor) not in ('3e3d917f7f5906ac4b3e7d07b056a618') then
    raise exception '0564 predecessor drift: %',target;
  end if;
  body:=predecessor;
  body:=replace(body,$before$), 200000)::bigint$before$,$after$), 0)::bigint$after$);
  execute replace(pg_get_functiondef(target),predecessor,body);

  target:='atum_private.matrix_model_destination_snapshot_pre_0336(uuid,uuid)'::regprocedure;
  select p.prosrc into strict predecessor from pg_proc p where p.oid=target;
  if md5(predecessor) not in ('c4e02f35a4b6c764b17bcb6a7df6e79b') then
    raise exception '0564 predecessor drift: %',target;
  end if;
  body:=predecessor;
  body:=replace(body,$before$cap:=coalesce(st.daily_protons,200000);$before$,$after$cap:=coalesce(st.daily_protons,0);$after$);
  body:=replace(body,$before$used*100>=cap*80$before$,$after$used::numeric*100>=cap::numeric*80$after$);
  execute replace(pg_get_functiondef(target),predecessor,body);

  target:='atum.company_funding_reserve_v2(uuid,bigint,integer)'::regprocedure;
  select p.prosrc into strict predecessor from pg_proc p where p.oid=target;
  if md5(predecessor) not in ('9b9545a78c25c1f94435c60bcd3e0d81','ad452b9d33861ae379b41e498fa3d3e4') then
    raise exception '0564 predecessor drift: %',target;
  end if;
  body:=predecessor;
  body:=replace(body,$before$policy.requester_daily_limit_micro_protons,policy.company_daily_limit_micro_protons,
      policy.task_limit+v_compute_ceiling);$before$,$after$policy.requester_daily_limit_micro_protons,policy.company_daily_limit_micro_protons);$after$);
  body:=replace(body,$before$company_used+v_total_ceiling>$before$,$after$company_used::numeric+v_total_ceiling>$after$);
  body:=replace(body,$before$requester_used+v_total_ceiling>$before$,$after$requester_used::numeric+v_total_ceiling>$after$);
  execute replace(pg_get_functiondef(target),predecessor,body);

  target:='atum.cloud_admission_model_reserve(uuid,text,text,bigint)'::regprocedure;
  select p.prosrc into strict predecessor from pg_proc p where p.oid=target;
  if md5(predecessor) not in ('515649d9b41d103d7fa6870287b3c69e') then
    raise exception '0564 predecessor drift: %',target;
  end if;
  body:=predecessor;
  body:=replace(body,$before$policy.requester_daily_limit_micro_protons,policy.company_daily_limit_micro_protons,policy.task_limit+coalesce(r.compute_ceiling_micro_protons,0));$before$,$after$policy.requester_daily_limit_micro_protons,policy.company_daily_limit_micro_protons);$after$);
  body:=replace(body,$before$company_used+needed>$before$,$after$company_used::numeric+needed>$after$);
  body:=replace(body,$before$requester_used+needed>$before$,$after$requester_used::numeric+needed>$after$);
  execute replace(pg_get_functiondef(target),predecessor,body);

  target:='atum_private.company_funding_usage_0395(uuid,uuid)'::regprocedure;
  select p.prosrc into strict predecessor from pg_proc p where p.oid=target;
  if md5(predecessor) not in ('559432f7c576a5768054ac6671ac06bc') then
    raise exception '0564 predecessor drift: %',target;
  end if;
  body:=predecessor;
  body:=replace(body,$before$
  select coalesce(sum(case when h.state='open' then r.ceiling+coalesce((select sum(g.amount) from atum_private.model_budget_growth_0447 g where g.reservation=r.cloud_admission_reservation),0) else coalesce(r.charged,h.charged,0) end),0),
    coalesce(sum(case when r.requester=p_requester then
      case when h.state='open' then r.ceiling+coalesce((select sum(g.amount) from atum_private.model_budget_growth_0447 g where g.reservation=r.cloud_admission_reservation),0) else coalesce(r.charged,h.charged,0) end else 0 end),0)
  from atum_private.company_funding_reservations r join ledger.holds h on h.id=r.hold
  where r.scope_kind in ('company_channel','company_private_cos','native_turn') and r.company=p_company
    and r.created_at>=current_date
$before$,$after$
  with daily as (
    select r.requester, case when h.state='open' then r.ceiling+coalesce((
      select sum(g.amount) from atum_private.model_budget_growth_0447 g
      where g.reservation=r.cloud_admission_reservation),0) else coalesce(r.charged,h.charged,0) end amount
    from atum_private.company_funding_reservations r join ledger.holds h on h.id=r.hold
    where r.scope_kind in ('company_channel','company_private_cos','native_turn')
      and r.company=p_company and r.created_at>=current_date
    union all
    -- Native billing is cumulative per key. Charge daily budget capacity at the
    -- admitted turn ceiling until the daily window resets. Same-day receipts
    -- written before 0564 have only their cumulative upper bound available.
    select (t.source->>'memberPrincipal')::uuid,
      coalesce(t.daily_budget_micro_protons,t.usage_ceiling::numeric*40500)
    from atum_private.s2_company_turn_receipts t
    where t.payer=p_company and t.hold is null and t.opened_at>=current_date
  )
  select least(coalesce(sum(amount),0),9223372036854775807)::bigint,
    least(coalesce(sum(amount) filter (where requester=p_requester),0),9223372036854775807)::bigint
  from daily
$after$);
  execute replace(pg_get_functiondef(target),predecessor,body);

  target:='atum.s2_company_turn(text,text,text,jsonb,text)'::regprocedure;
  select p.prosrc into strict predecessor from pg_proc p where p.oid=target;
  if md5(predecessor) not in ('fd0e565532851984e0237429aaf62391') then
    raise exception '0564 predecessor drift: %',target;
  end if;
  body:=predecessor;
  body:=replace(body,$before$  price bigint; stamp text;$before$,$after$  company_used bigint; requester_used bigint; daily_budget bigint;
  price bigint; stamp text;$after$);
  body:=replace(body,$before$  perform atum_private.hermes_wallet_lock(payer_id);$before$,$after$  -- Use the company policy row to serialize with legacy reserve and growth.
  -- Policy precedes the wallet lock, matching the legacy lock order.
  select * into policy from atum_private.company_funding_policy where company=payer_id for update;
  perform atum_private.hermes_wallet_lock(payer_id);$after$);
  body:=replace(body,$before$  select * into policy from atum_private.company_funding_policy where company=payer_id for share;
  if not found or not policy.enabled then$before$,$after$  if policy.company is null or not policy.enabled then$after$);
  body:=replace(body,$before$  if policy.task_limit/40500<=0 then return jsonb_build_object('state','policy_refused'); end if;$before$,$after$  daily_budget:=(policy.task_limit/40500)*40500;
  if daily_budget<=0 then return jsonb_build_object('state','policy_refused'); end if;
  if policy.company_daily_limit_micro_protons is not null or policy.requester_daily_limit_micro_protons is not null then
    select u.company_used,u.requester_used into company_used,requester_used
      from atum_private.company_funding_usage_0395(payer_id,member_id) u;
    if company_used>policy.company_daily_limit_micro_protons-daily_budget
      or requester_used>policy.requester_daily_limit_micro_protons-daily_budget then
      return jsonb_build_object('state','policy_refused');
    end if;
  end if;$after$);
  body:=replace(body,$before$(payer,agent,room,event,source,amount,usage_ceiling,policy_revision)$before$,$after$(payer,agent,room,event,source,amount,usage_ceiling,policy_revision,daily_budget_micro_protons)$after$);
  body:=replace(body,$before$+ policy.task_limit/40500,policy.revision);$before$,$after$+ daily_budget/40500,policy.revision,daily_budget);$after$);
  execute replace(pg_get_functiondef(target),predecessor,body);
end $migration$;

commit;
