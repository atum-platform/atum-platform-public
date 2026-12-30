-- Company funding C5 first-project slice. Reuses the vendored pgledger and
-- existing holds/settlement; personal eligibility and wallet contracts stay human-only.
begin;

create function ledger._create_accounts(p_principal uuid) returns ledger.principal_accounts
language plpgsql set search_path = pg_catalog, pg_temp as $$
declare
  a ledger.principal_accounts;
  prefix text := 'principal:' || p_principal::text || ':';
begin
  select * into a from ledger.principal_accounts where principal = p_principal;
  if found then return a; end if;
  perform pg_advisory_xact_lock(hashtextextended('ledger.accounts:' || p_principal::text, 0));
  select * into a from ledger.principal_accounts where principal = p_principal;
  if found then return a; end if;
  insert into ledger.principal_accounts (principal, paid, earned, promo, held_paid, held_earned, held_promo)
  values (p_principal,
    (select id from ledger.pgledger_create_account(prefix || 'paid', 'PROTON_MICRO', false, true)),
    (select id from ledger.pgledger_create_account(prefix || 'earned', 'PROTON_MICRO', false, true)),
    (select id from ledger.pgledger_create_account(prefix || 'promo', 'PROTON_MICRO', false, true)),
    (select id from ledger.pgledger_create_account(prefix || 'held_paid', 'PROTON_MICRO', false, true)),
    (select id from ledger.pgledger_create_account(prefix || 'held_earned', 'PROTON_MICRO', false, true)),
    (select id from ledger.pgledger_create_account(prefix || 'held_promo', 'PROTON_MICRO', false, true)))
  returning * into a;
  return a;
end $$;

create or replace function ledger._accounts(p_principal uuid) returns ledger.principal_accounts
language plpgsql set search_path = pg_catalog, pg_temp as $$
begin
  if p_principal is null or not exists (
    select 1 from atum.principals where id = p_principal and kind = 'human' and state = 'active'
  ) then
    perform ledger._fail('ledger_unknown_principal');
  end if;
  return ledger._create_accounts(p_principal);
end $$;

create function ledger._topup(p_principal uuid, p_amount bigint, p_reference text, p_key text, p_accounts ledger.principal_accounts)
returns jsonb language plpgsql set search_path = pg_catalog, pg_temp as $$
declare
  fp text := ledger._fingerprint(jsonb_build_array('topup', p_principal, p_amount, p_reference));
  op uuid := gen_random_uuid();
  a ledger.principal_accounts;
  r jsonb;
begin
  if p_amount is null or p_amount <= 0 or p_reference is null or length(p_reference) not between 1 and 200 then
    perform ledger._fail('ledger_invalid_argument');
  end if;
  r := ledger._replay('topup', p_key, fp);
  if r is not null then return r; end if;
  if p_accounts.principal is distinct from p_principal then
    perform ledger._fail('ledger_unknown_principal');
  end if;
  a := ledger._existing(p_principal);
  if a is distinct from p_accounts then perform ledger._fail('ledger_unknown_principal'); end if;
  perform pg_advisory_xact_lock(hashtextextended('ledger.topup:' || p_reference, 0));
  if exists (select 1 from ledger.operations where kind = 'topup' and reference = p_reference) then
    perform ledger._fail('ledger_duplicate_reference');
  end if;
  perform ledger._lock(array[ledger._system('topup'), a.paid]);
  perform ledger._move(op, 'topup', p_reference, array[ledger._tr(ledger._system('topup'), a.paid, p_amount)]);
  r := jsonb_build_object('operation', op, 'kind', 'topup', 'principal', p_principal, 'amount', p_amount,
    'reference', p_reference, 'balances', ledger._balances(p_principal));
  return ledger._record(op, 'topup', p_key, fp, p_principal, p_reference, r);
end $$;

create or replace function ledger.topup(p_principal uuid, p_amount bigint, p_reference text, p_key text)
returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  fp text := ledger._fingerprint(jsonb_build_array('topup', p_principal, p_amount, p_reference));
  r jsonb;
begin
  if p_amount is null or p_amount <= 0 or p_reference is null or length(p_reference) not between 1 and 200 then
    perform ledger._fail('ledger_invalid_argument');
  end if;
  r := ledger._replay('topup', p_key, fp);
  if r is not null then return r; end if;
  return ledger._topup(p_principal, p_amount, p_reference, p_key, ledger._accounts(p_principal));
end $$;

create function ledger._hold(p_principal uuid, p_amount bigint, p_purpose text, p_key text, p_accounts ledger.principal_accounts)
returns jsonb language plpgsql set search_path = pg_catalog, pg_temp as $$
declare
  fp text := ledger._fingerprint(jsonb_build_array('hold', p_principal, p_amount, p_purpose));
  op uuid := gen_random_uuid();
  hold_id uuid := gen_random_uuid();
  a ledger.principal_accounts;
  r jsonb;
  b_promo bigint; b_earned bigint; b_paid bigint;
  f_promo bigint; f_earned bigint; f_paid bigint; rest bigint;
begin
  if p_amount is null or p_amount <= 0 or p_purpose is null or p_purpose not in ('usage', 'purchase') then
    perform ledger._fail('ledger_invalid_argument');
  end if;
  r := ledger._replay('hold', p_key, fp);
  if r is not null then return r; end if;
  if p_accounts.principal is distinct from p_principal then
    perform ledger._fail('ledger_unknown_principal');
  end if;
  a := ledger._existing(p_principal);
  if a is distinct from p_accounts then perform ledger._fail('ledger_unknown_principal'); end if;
  perform ledger._lock(ledger._ids(a));
  select balance into b_promo from ledger.pgledger_accounts where id = a.promo;
  select balance into b_earned from ledger.pgledger_accounts where id = a.earned;
  select balance into b_paid from ledger.pgledger_accounts where id = a.paid;
  if b_promo + b_earned + b_paid < p_amount then perform ledger._fail('ledger_insufficient_protons'); end if;
  -- Spend order: promo, then earned, then paid.
  f_promo := least(p_amount, b_promo);
  rest := p_amount - f_promo;
  f_earned := least(rest, b_earned);
  f_paid := rest - f_earned;
  perform ledger._move(op, 'hold', hold_id::text, array[
    ledger._tr(a.promo, a.held_promo, f_promo),
    ledger._tr(a.earned, a.held_earned, f_earned),
    ledger._tr(a.paid, a.held_paid, f_paid)]);
  r := jsonb_build_object('operation', op, 'kind', 'hold', 'hold', hold_id, 'principal', p_principal,
    'purpose', p_purpose, 'amount', p_amount,
    'breakdown', jsonb_build_object('promo', f_promo, 'earned', f_earned, 'paid', f_paid),
    'balances', ledger._balances(p_principal));
  perform ledger._record(op, 'hold', p_key, fp, p_principal, hold_id::text, r);
  insert into ledger.holds (id, principal, purpose, amount, from_promo, from_earned, from_paid, opened_by)
  values (hold_id, p_principal, p_purpose, p_amount, f_promo, f_earned, f_paid, op);
  return r;
end $$;

create or replace function ledger.hold(p_principal uuid, p_amount bigint, p_purpose text, p_key text)
returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  fp text := ledger._fingerprint(jsonb_build_array('hold', p_principal, p_amount, p_purpose));
  r jsonb;
begin
  if p_amount is null or p_amount <= 0 or p_purpose is null or p_purpose not in ('usage', 'purchase') then
    perform ledger._fail('ledger_invalid_argument');
  end if;
  r := ledger._replay('hold', p_key, fp);
  if r is not null then return r; end if;
  return ledger._hold(p_principal, p_amount, p_purpose, p_key, ledger._accounts(p_principal));
end $$;

create function atum_private.company_ledger_accounts(p_company uuid) returns ledger.principal_accounts
language plpgsql set search_path=pg_catalog,pg_temp as $$
begin
  perform 1 from atum.principals p join atum_private.company_workspaces c on c.principal=p.id
    where p.id=p_company and p.kind='organization' and p.state='active' for share of p;
  if not found then raise exception 'matrix_denied'; end if;
  return ledger._create_accounts(p_company);
end $$;

create table atum_private.company_funding_policy (
  company uuid primary key references atum_private.company_workspaces(principal),
  enabled boolean not null,
  task_limit bigint not null check(task_limit between 1 and 9007199254740991),
  revision bigint not null default 1 check(revision>0)
);
create table atum_private.company_funding_changes (
  actor uuid not null references atum.principals(id),
  request uuid not null,
  company uuid not null references atum_private.company_workspaces(principal),
  enabled boolean not null,
  task_limit bigint not null,
  primary key(actor,request)
);
-- Attribution is an operational record, never a company-admin turn/history view.
-- The ledger hold owns the financial lifecycle; this row owns its immutable audience.
create table atum_private.company_funding_reservations (
  id uuid primary key default gen_random_uuid(),
  company uuid not null,
  project uuid not null,
  actor uuid not null references atum.principals(id),
  request uuid not null,
  audience_generation bigint not null,
  funding_revision bigint not null,
  ceiling bigint not null check(ceiling between 1 and 9007199254740991),
  hold uuid not null unique references ledger.holds(id),
  foreign key(company,project) references atum_private.company_projects(company,id),
  unique(actor,request)
);
alter table atum_private.company_funding_policy enable row level security;
alter table atum_private.company_funding_changes enable row level security;
alter table atum_private.company_funding_reservations enable row level security;
revoke all on atum_private.company_funding_policy,atum_private.company_funding_changes,
  atum_private.company_funding_reservations from public,anon,authenticated,service_role,ledger_service;

create function atum.company_wallet(p_actor uuid,p_company uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_policy atum_private.company_funding_policy;
begin
  perform atum_private.company_actor(p_actor);
  perform 1 from atum_private.company_workspaces where principal=p_company for share;
  if atum_private.company_role(p_actor,p_company)<>'admin' then raise exception 'matrix_denied'; end if;
  select * into v_policy from atum_private.company_funding_policy where company=p_company;
  return jsonb_build_object('schemaVersion',1,'companyId',p_company,'unit','micro_proton',
    'balances',ledger._balances(p_company),'checkoutOpen',false,
    'funding',jsonb_build_object('enabled',coalesce(v_policy.enabled,false),
      'taskLimit',v_policy.task_limit,'revision',coalesce(v_policy.revision,0)));
end $$;

create function atum.company_funding_configure(p_actor uuid,p_company uuid,p_request uuid,p_enabled boolean,p_task_limit bigint)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_prior atum_private.company_funding_changes;
begin
  if p_request is null or p_enabled is null or p_task_limit is null or p_task_limit not between 1 and 9007199254740991
    then raise exception 'matrix_invalid'; end if;
  perform atum_private.company_actor(p_actor);
  perform pg_advisory_xact_lock(hashtextextended('company-funding-actor:'||p_actor::text,167));
  perform 1 from atum_private.company_workspaces where principal=p_company for update;
  if atum_private.company_role(p_actor,p_company)<>'admin' then raise exception 'matrix_denied'; end if;
  select * into v_prior from atum_private.company_funding_changes where actor=p_actor and request=p_request;
  if found then
    if (v_prior.company,v_prior.enabled,v_prior.task_limit) is distinct from (p_company,p_enabled,p_task_limit)
      then raise exception 'matrix_request_conflict' using errcode='PT409'; end if;
  else
    insert into atum_private.company_funding_policy(company,enabled,task_limit) values(p_company,p_enabled,p_task_limit)
      on conflict(company) do update set enabled=excluded.enabled,task_limit=excluded.task_limit,
        revision=atum_private.company_funding_policy.revision+1;
    insert into atum_private.company_funding_changes values(p_actor,p_request,p_company,p_enabled,p_task_limit);
  end if;
  return atum.company_wallet(p_actor,p_company);
end $$;

-- Payment/operator authority only. No authenticated person can supply an amount,
-- payment reference or credit through the company HTTP surface.
create function atum.company_funding_credit(p_company uuid,p_amount bigint,p_reference text,p_request uuid)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_result jsonb;
begin
  if p_request is null then raise exception 'matrix_invalid'; end if;
  if p_amount is null or p_amount<=0 or p_reference is null or length(p_reference) not between 1 and 200
    then perform ledger._fail('ledger_invalid_argument'); end if;
  v_result := ledger._replay('topup','company-credit:'||p_request::text,
    ledger._fingerprint(jsonb_build_array('topup',p_company,p_amount,p_reference)));
  if v_result is not null then return v_result; end if;
  return ledger._topup(p_company,p_amount,p_reference,'company-credit:'||p_request::text,
    atum_private.company_ledger_accounts(p_company));
end $$;

create function atum_private.company_funding_projection(p_reservation atum_private.company_funding_reservations)
returns jsonb language sql set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object('schemaVersion',1,'reservationId',p_reservation.id,'companyId',p_reservation.company,
    'payer',p_reservation.company,'ceiling',p_reservation.ceiling,
    'state',case when h.state='open' then 'reserved' else 'closed' end,
    'charged',h.charged) from ledger.holds h where h.id=p_reservation.hold
$$;

-- Trusted invocation admission only, with an admin who is explicitly on the project.
-- Ordinary members, private CoS and schedules need subsequent spending entitlements.
create function atum.company_funding_reserve(p_actor uuid,p_company uuid,p_project uuid,p_generation bigint,p_request uuid,p_ceiling bigint)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_policy atum_private.company_funding_policy; v_prior atum_private.company_funding_reservations; v_hold jsonb; v_result jsonb;
begin
  if p_request is null or p_ceiling is null or p_ceiling not between 1 and 9007199254740991 then raise exception 'matrix_invalid'; end if;
  perform pg_advisory_xact_lock(hashtextextended('company-funding-request:'||p_actor::text||':'||p_request::text,167));
  select * into v_prior from atum_private.company_funding_reservations where actor=p_actor and request=p_request;
  if found then
    if (v_prior.company,v_prior.project,v_prior.audience_generation,v_prior.ceiling)
      is distinct from (p_company,p_project,p_generation,p_ceiling) then raise exception 'matrix_request_conflict' using errcode='PT409'; end if;
    -- Lost replies must remain recoverable after authority changes. Returning the
    -- immutable id does not admit work: only a current reserved result can do so.
    v_result := atum_private.company_funding_projection(v_prior);
    if v_result->>'state'='closed' then return v_result; end if;
    begin
      return atum.company_funding_check(v_prior.id);
    exception when raise_exception then
      if sqlerrm<>'matrix_denied' then raise; end if;
      v_result := atum_private.company_funding_projection(v_prior);
      return case when v_result->>'state'='reserved' then v_result || jsonb_build_object('state','revoked') else v_result end;
    end;
  end if;
  perform atum_private.company_actor(p_actor);
  perform 1 from atum_private.company_workspaces where principal=p_company for share;
  if atum_private.company_role(p_actor,p_company)<>'admin' then raise exception 'matrix_denied'; end if;
  perform atum.company_project_authority(p_actor,p_company,p_project,p_generation);
  select * into v_policy from atum_private.company_funding_policy where company=p_company;
  if not found or not v_policy.enabled or p_ceiling>v_policy.task_limit then raise exception 'matrix_denied'; end if;
  v_hold := ledger._hold(p_company,p_ceiling,'usage','company-reserve:'||p_actor::text||':'||p_request::text,
    atum_private.company_ledger_accounts(p_company));
  insert into atum_private.company_funding_reservations(company,project,actor,request,audience_generation,funding_revision,ceiling,hold)
    values(p_company,p_project,p_actor,p_request,p_generation,v_policy.revision,p_ceiling,(v_hold->>'hold')::uuid) returning * into v_prior;
  return atum_private.company_funding_projection(v_prior);
end $$;

-- Every execution/model admission must recheck this stored audience and policy;
-- the existence of a paid hold alone is never execution authority.
create function atum.company_funding_check(p_reservation uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_res atum_private.company_funding_reservations; v_policy atum_private.company_funding_policy;
begin
  select * into v_res from atum_private.company_funding_reservations where id=p_reservation;
  if not found then raise exception 'matrix_denied'; end if;
  perform atum_private.company_actor(v_res.actor);
  perform 1 from atum_private.company_workspaces where principal=v_res.company for share;
  if atum_private.company_role(v_res.actor,v_res.company)<>'admin' then raise exception 'matrix_denied'; end if;
  perform atum.company_project_authority(v_res.actor,v_res.company,v_res.project,v_res.audience_generation);
  select * into v_policy from atum_private.company_funding_policy where company=v_res.company;
  if not found or not v_policy.enabled or v_policy.revision<>v_res.funding_revision then raise exception 'matrix_denied'; end if;
  return atum_private.company_funding_projection(v_res);
end $$;

-- Trusted receipts/recovery can close existing work after membership or payer
-- suspension. They can only charge/release the already stored company hold.
create function atum.company_funding_settle(p_reservation uuid,p_charged bigint) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_res atum_private.company_funding_reservations; v_hold ledger.holds;
begin
  if p_charged is null or p_charged<0 then raise exception 'matrix_invalid'; end if;
  select * into v_res from atum_private.company_funding_reservations where id=p_reservation;
  if not found then raise exception 'matrix_denied'; end if;
  perform pg_advisory_xact_lock(hashtextextended('ledger.op:settle_usage:company-settle:'||v_res.id::text,0));
  select * into v_hold from ledger.holds where id=v_res.hold for update;
  if p_charged>v_res.ceiling then raise exception 'matrix_invalid'; end if;
  if v_hold.state='open' then
    perform ledger.settle_usage(v_res.hold,p_charged,'company-settle:'||v_res.id::text);
  elsif coalesce(v_hold.charged,0)<>p_charged then
    raise exception 'matrix_request_conflict' using errcode='PT409';
  end if;
  return atum_private.company_funding_projection(v_res);
end $$;

revoke all on function ledger._create_accounts(uuid),
  ledger._topup(uuid,bigint,text,text,ledger.principal_accounts),ledger._hold(uuid,bigint,text,text,ledger.principal_accounts),
  atum_private.company_ledger_accounts(uuid),atum_private.company_funding_projection(atum_private.company_funding_reservations),
  atum.company_wallet(uuid,uuid),atum.company_funding_configure(uuid,uuid,uuid,boolean,bigint),
  atum.company_funding_credit(uuid,bigint,text,uuid),atum.company_funding_reserve(uuid,uuid,uuid,bigint,uuid,bigint),
  atum.company_funding_check(uuid),atum.company_funding_settle(uuid,bigint)
  from public,anon,authenticated,service_role,ledger_service;
grant execute on function atum.company_wallet(uuid,uuid),atum.company_funding_configure(uuid,uuid,uuid,boolean,bigint),
  atum.company_funding_credit(uuid,bigint,text,uuid),atum.company_funding_reserve(uuid,uuid,uuid,bigint,uuid,bigint),
  atum.company_funding_check(uuid),atum.company_funding_settle(uuid,bigint) to service_role;
commit;
