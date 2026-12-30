-- Restore the exact predecessor bodies without touching configured caps.
begin;
set local lock_timeout='5s';

do $migration$
declare target regprocedure; predecessor text; body text;
begin
  target:='atum.s2_company_turn(text,text,text,jsonb,text)'::regprocedure;
  select p.prosrc into strict predecessor from pg_proc p where p.oid=target;
  if md5(predecessor) not in ('66d1c0fa7d6b0134a2f8835da3bba923') then
    raise exception '0564 rollback successor drift: %',target;
  end if;
  body:=predecessor;
  body:=replace(body,$before$+ daily_budget/40500,policy.revision,daily_budget);$before$,$after$+ policy.task_limit/40500,policy.revision);$after$);
  body:=replace(body,$before$(payer,agent,room,event,source,amount,usage_ceiling,policy_revision,daily_budget_micro_protons)$before$,$after$(payer,agent,room,event,source,amount,usage_ceiling,policy_revision)$after$);
  body:=replace(body,$before$  daily_budget:=(policy.task_limit/40500)*40500;
  if daily_budget<=0 then return jsonb_build_object('state','policy_refused'); end if;
  if policy.company_daily_limit_micro_protons is not null or policy.requester_daily_limit_micro_protons is not null then
    select u.company_used,u.requester_used into company_used,requester_used
      from atum_private.company_funding_usage_0395(payer_id,member_id) u;
    if company_used>policy.company_daily_limit_micro_protons-daily_budget
      or requester_used>policy.requester_daily_limit_micro_protons-daily_budget then
      return jsonb_build_object('state','policy_refused');
    end if;
  end if;$before$,$after$  if policy.task_limit/40500<=0 then return jsonb_build_object('state','policy_refused'); end if;$after$);
  body:=replace(body,$before$  if policy.company is null or not policy.enabled then$before$,$after$  select * into policy from atum_private.company_funding_policy where company=payer_id for share;
  if not found or not policy.enabled then$after$);
  body:=replace(body,$before$  -- Use the company policy row to serialize with legacy reserve and growth.
  -- Policy precedes the wallet lock, matching the legacy lock order.
  select * into policy from atum_private.company_funding_policy where company=payer_id for update;
  perform atum_private.hermes_wallet_lock(payer_id);$before$,$after$  perform atum_private.hermes_wallet_lock(payer_id);$after$);
  body:=replace(body,$before$  company_used bigint; requester_used bigint; daily_budget bigint;
  price bigint; stamp text;$before$,$after$  price bigint; stamp text;$after$);
  execute replace(pg_get_functiondef(target),predecessor,body);

  target:='atum_private.company_funding_usage_0395(uuid,uuid)'::regprocedure;
  select p.prosrc into strict predecessor from pg_proc p where p.oid=target;
  if md5(predecessor) not in ('cba347cba915677b223e612dcf560e69') then
    raise exception '0564 rollback successor drift: %',target;
  end if;
  body:=predecessor;
  body:=replace(body,$before$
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
$before$,$after$
  select coalesce(sum(case when h.state='open' then r.ceiling+coalesce((select sum(g.amount) from atum_private.model_budget_growth_0447 g where g.reservation=r.cloud_admission_reservation),0) else coalesce(r.charged,h.charged,0) end),0),
    coalesce(sum(case when r.requester=p_requester then
      case when h.state='open' then r.ceiling+coalesce((select sum(g.amount) from atum_private.model_budget_growth_0447 g where g.reservation=r.cloud_admission_reservation),0) else coalesce(r.charged,h.charged,0) end else 0 end),0)
  from atum_private.company_funding_reservations r join ledger.holds h on h.id=r.hold
  where r.scope_kind in ('company_channel','company_private_cos','native_turn') and r.company=p_company
    and r.created_at>=current_date
$after$);
  execute replace(pg_get_functiondef(target),predecessor,body);

  target:='atum.cloud_admission_model_reserve(uuid,text,text,bigint)'::regprocedure;
  select p.prosrc into strict predecessor from pg_proc p where p.oid=target;
  if md5(predecessor) not in ('be1219becd2572aa080d2058e75cc72f') then
    raise exception '0564 rollback successor drift: %',target;
  end if;
  body:=predecessor;
  body:=replace(body,$before$requester_used::numeric+needed>$before$,$after$requester_used+needed>$after$);
  body:=replace(body,$before$company_used::numeric+needed>$before$,$after$company_used+needed>$after$);
  body:=replace(body,$before$policy.requester_daily_limit_micro_protons,policy.company_daily_limit_micro_protons);$before$,$after$policy.requester_daily_limit_micro_protons,policy.company_daily_limit_micro_protons,policy.task_limit+coalesce(r.compute_ceiling_micro_protons,0));$after$);
  execute replace(pg_get_functiondef(target),predecessor,body);

  target:='atum.company_funding_reserve_v2(uuid,bigint,integer)'::regprocedure;
  select p.prosrc into strict predecessor from pg_proc p where p.oid=target;
  if md5(predecessor) not in ('02b71b38a600ade63c5d06bef18d381c','51faf5a03dbd741bf962c9f9f59799ac') then
    raise exception '0564 rollback successor drift: %',target;
  end if;
  body:=predecessor;
  body:=replace(body,$before$requester_used::numeric+v_total_ceiling>$before$,$after$requester_used+v_total_ceiling>$after$);
  body:=replace(body,$before$company_used::numeric+v_total_ceiling>$before$,$after$company_used+v_total_ceiling>$after$);
  body:=replace(body,$before$policy.requester_daily_limit_micro_protons,policy.company_daily_limit_micro_protons);$before$,$after$policy.requester_daily_limit_micro_protons,policy.company_daily_limit_micro_protons,
      policy.task_limit+v_compute_ceiling);$after$);
  execute replace(pg_get_functiondef(target),predecessor,body);

  target:='atum_private.matrix_model_destination_snapshot_pre_0336(uuid,uuid)'::regprocedure;
  select p.prosrc into strict predecessor from pg_proc p where p.oid=target;
  if md5(predecessor) not in ('14ea4f99209a131cc2168304f6da136d') then
    raise exception '0564 rollback successor drift: %',target;
  end if;
  body:=predecessor;
  body:=replace(body,$before$used::numeric*100>=cap::numeric*80$before$,$after$used*100>=cap*80$after$);
  body:=replace(body,$before$cap:=coalesce(st.daily_protons,0);$before$,$after$cap:=coalesce(st.daily_protons,200000);$after$);
  execute replace(pg_get_functiondef(target),predecessor,body);

  target:='atum_private.matrix_model_daily_cap(uuid,uuid)'::regprocedure;
  select p.prosrc into strict predecessor from pg_proc p where p.oid=target;
  if md5(predecessor) not in ('6a89293afd61699aa495efaf05a696d1') then
    raise exception '0564 rollback successor drift: %',target;
  end if;
  body:=predecessor;
  body:=replace(body,$before$), 0)::bigint$before$,$after$), 200000)::bigint$after$);
  execute replace(pg_get_functiondef(target),predecessor,body);
end $migration$;

-- Retain admission accounting on rollback so reapply can still count these turns.
commit;
