-- Company funding from a member's own wallet (CO-OPUS slice S4b, owner decision D2
-- 2026-11-02: "yes allow owners AND admins to fund company from their own proton wallets").
--
-- One entry point, atum.company_wallet_fund_from_member(actor, company, input), called by
-- the Shell route POST /api/matrix/v1/companies/{id}/wallet/fund (spec/company-funding/v2.1):
--   * authority first: the actor must be the active owner or an active admin of a live
--     company (company_role_v13), checked before any money lock or balance read, and
--     checked again under the workspace lock;
--   * exact replay by requestId (same actor, company and amount); any other reuse conflicts;
--   * one ledger operation (kind company_member_transfer) moves the amount from the actor's
--     promo bucket first, then paid, into the company's matching buckets. Earned Protons
--     (marketplace sales) are never moved. Nothing is minted: the actor's buckets fall by
--     exactly what the company's rise;
--   * lock order is 0390's: workspace row FOR SHARE (the lock retirement and the last
--     member's leave take FOR UPDATE), then the company principal (the credit helper),
--     then the four ledger accounts in one ledger._lock call (id order);
--   * a receipt row (ledger.company_member_transfers) records actor, role, company, amount
--     and the per-bucket split; the person's wallet history shows the transfer.
-- A transfer is final: ledger.reverse does not accept this kind, and no route undoes it.
--
-- Rollback: supabase/rollbacks/0392_company_member_fund.down.sql (refused once any
-- transfer exists).
begin;
set local lock_timeout='10s';

do $preflight$
declare v_definition text; v_kinds text[];
begin
  if to_regclass('ledger.company_member_transfers') is not null
    or to_regprocedure('atum.company_wallet_fund_from_member(uuid,uuid,jsonb)') is not null
    or to_regclass('atum_private.company_member_fund_predecessors') is not null then
    raise exception '0392 apply refused: already applied or partial state';
  end if;
  if to_regclass('ledger.company_operator_grants') is null
    or to_regprocedure('atum_private.company_role_v13(uuid,uuid)') is null
    or to_regprocedure('atum_private.company_ledger_accounts_for_credit(uuid)') is null
    or to_regprocedure('atum.company_wallet_v2(uuid,uuid)') is null
    or to_regprocedure('atum.matrix_wallet_history(uuid,integer,timestamptz,uuid)') is null then
    raise exception '0392 refused: apply 0277, 0314, 0322 and 0390 first';
  end if;
  -- The one replaced body must be exactly 0314's (read from production).
  if (select md5(prosrc) from pg_proc
      where oid='atum.matrix_wallet_history(uuid,integer,timestamptz,uuid)'::regprocedure)
    <> '7fb16e2cead3a4c21e5766e271bc1cf5' then
    raise exception '0392 refused: matrix_wallet_history differs from 0314';
  end if;
  select pg_get_constraintdef(oid) into v_definition from pg_constraint
    where conname='operations_kind_check' and conrelid='ledger.operations'::regclass;
  select array_agg(m[1] order by m[1]) into v_kinds
    from regexp_matches(coalesce(v_definition,''),'''([a-z_]+)''::text','g') m;
  if v_kinds is distinct from array['agent_hire','agent_hire_renewal','cloud_admission_settle',
      'cloud_trial_grant','grant_promo','hold','release','reverse','settle_purchase','settle_usage','topup']::text[]
    and v_kinds is distinct from array['agent_hire','agent_hire_renewal','claw_back','cloud_admission_settle',
      'cloud_trial_grant','grant_promo','hold','release','reverse','settle_purchase','settle_usage','topup']::text[] then
    raise exception '0392 refused: ledger.operations kinds are not a reviewed post-0314 set';
  end if;
end
$preflight$;

-- ── Predecessors, for the rollback ─────────────────────────────────────────────
create table atum_private.company_member_fund_predecessors (
  object_name text primary key check(object_name in (
    'ledger.operations.operations_kind_check',
    'atum.matrix_wallet_history(uuid,integer,timestamptz,uuid)')),
  definition text not null,
  prosrc_md5 text
);
alter table atum_private.company_member_fund_predecessors enable row level security;
revoke all on atum_private.company_member_fund_predecessors
  from public,anon,authenticated,service_role,ledger_service;
insert into atum_private.company_member_fund_predecessors(object_name,definition,prosrc_md5)
select 'ledger.operations.operations_kind_check',pg_get_constraintdef(oid),null from pg_constraint
  where conname='operations_kind_check' and conrelid='ledger.operations'::regclass
union all
select 'atum.matrix_wallet_history(uuid,integer,timestamptz,uuid)',pg_get_functiondef(oid),md5(prosrc)
  from pg_proc where oid='atum.matrix_wallet_history(uuid,integer,timestamptz,uuid)'::regprocedure;

-- ── Ledger kind ────────────────────────────────────────────────────────────────
-- A transfer between two principals is neither revenue (topup) nor a grant, so the
-- owner's money report (grouped by kind) shows it on its own line.
do $kind$
declare v_definition text;
begin
  select definition into strict v_definition from atum_private.company_member_fund_predecessors
    where object_name='ledger.operations.operations_kind_check';
  alter table ledger.operations drop constraint operations_kind_check;
  execute 'alter table ledger.operations add constraint operations_kind_check '
    || regexp_replace(v_definition,'\]\)\)\)$',', ''company_member_transfer''::text])))');
end
$kind$;

-- ── Receipts ───────────────────────────────────────────────────────────────────
create table ledger.company_member_transfers (
  request uuid primary key,
  actor uuid not null references atum.principals(id),
  role text not null check(role in ('owner','admin')),
  company uuid not null references atum.principals(id),
  amount bigint not null check(amount between 1000000 and 1000000000000 and amount%1000000=0),
  from_promo bigint not null check(from_promo>=0),
  from_paid bigint not null check(from_paid>=0),
  operation uuid not null unique references ledger.operations(id),
  created_at timestamptz not null default clock_timestamp(),
  check(from_promo+from_paid=amount),
  check(actor<>company)
);
create index company_member_transfers_company_idx on ledger.company_member_transfers(company,created_at);
create index company_member_transfers_actor_idx on ledger.company_member_transfers(actor,created_at);
alter table ledger.company_member_transfers enable row level security;
revoke all on ledger.company_member_transfers from public,anon,authenticated,service_role,ledger_service;

-- The wire answer: the transfer itself plus the company wallet as the actor now sees it.
create function atum_private.company_member_transfer_projection(t ledger.company_member_transfers)
returns jsonb language sql stable set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object('schemaVersion',2,'companyId',t.company,'requestId',t.request,
    'protons',t.amount/1000000,'amountMicroProtons',t.amount,
    'fromPromoMicroProtons',t.from_promo,'fromPaidMicroProtons',t.from_paid,
    'wallet',atum.company_wallet_v2(t.actor,t.company))
$$;

-- ── The transfer ───────────────────────────────────────────────────────────────
create function atum.company_wallet_fund_from_member(p_actor uuid,p_company uuid,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare
  v_request uuid; v_amount bigint; v_role text; v_key text; v_fp text;
  prior ledger.company_member_transfers; t ledger.company_member_transfers;
  a ledger.principal_accounts; c ledger.principal_accounts;
  b_promo bigint; b_paid bigint; f_promo bigint; f_paid bigint;
  op uuid:=gen_random_uuid(); r jsonb;
begin
  -- Shape. Whole Protons only, 1 to 1,000,000 per transfer; the client names no
  -- bucket, payer, actor or company in the body.
  if p_actor is null or p_company is null or p_input is null or jsonb_typeof(p_input)<>'object'
    or jsonb_typeof(p_input->'schemaVersion') is distinct from 'number' or p_input->>'schemaVersion'<>'2'
    or jsonb_typeof(p_input->'requestId') is distinct from 'string'
    or p_input->>'requestId' !~ '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'
    or jsonb_typeof(p_input->'protons') is distinct from 'number'
    or p_input->>'protons' !~ '^[1-9][0-9]{0,6}$'
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('schemaVersion','requestId','protons')) then
    raise exception 'matrix_invalid';
  end if;
  v_amount:=(p_input->>'protons')::bigint;
  if v_amount>1000000 then raise exception 'matrix_invalid';end if;
  v_amount:=v_amount*1000000;
  v_request:=(p_input->>'requestId')::uuid;

  -- Authority before any money lock or balance read: the active owner or an active
  -- admin of a live company. Members, outsiders and retired companies: matrix_denied.
  v_role:=atum_private.company_role_v13(p_actor,p_company);
  if v_role not in ('owner','admin') then raise exception 'matrix_denied';end if;

  -- One request at a time; an exact repeat returns the recorded transfer.
  v_key:='company-member-transfer:'||v_request::text;
  perform pg_advisory_xact_lock(hashtextextended(v_key,392));
  select * into prior from ledger.company_member_transfers where request=v_request;
  if found then
    if (prior.actor,prior.company,prior.amount) is distinct from (p_actor,p_company,v_amount) then
      raise exception 'matrix_request_conflict' using errcode='PT409';
    end if;
    return atum_private.company_member_transfer_projection(prior);
  end if;

  -- The workspace row lock retirement and the last member's leave take FOR UPDATE
  -- (0390). Liveness and the role are re-read under it: a leave, removal or retirement
  -- that commits first refuses this transfer; one that waits sees the funded wallet.
  perform 1 from atum_private.company_workspaces w join atum.principals o on o.id=w.principal
    where w.principal=p_company and w.retired_at is null and o.kind='organization' and o.state='active'
    for share of w;
  if not found then raise exception 'matrix_denied';end if;
  v_role:=atum_private.company_role_v13(p_actor,p_company);
  if v_role not in ('owner','admin') then raise exception 'matrix_denied';end if;

  select * into a from ledger.principal_accounts where principal=p_actor;
  if not found then perform ledger._fail('ledger_insufficient_protons');end if;
  c:=atum_private.company_ledger_accounts_for_credit(p_company);
  perform ledger._lock(array[a.promo,a.paid,c.promo,c.paid]);
  select balance into strict b_promo from ledger.pgledger_accounts where id=a.promo;
  select balance into strict b_paid from ledger.pgledger_accounts where id=a.paid;
  if b_promo+b_paid<v_amount then perform ledger._fail('ledger_insufficient_protons');end if;
  -- Promo first, then paid; each lands in the company's bucket of the same kind.
  f_promo:=least(v_amount,b_promo);
  f_paid:=v_amount-f_promo;
  perform ledger._move(op,'company_member_transfer',p_company::text,array[
    ledger._tr(a.promo,c.promo,f_promo),
    ledger._tr(a.paid,c.paid,f_paid)]);
  v_fp:=ledger._fingerprint(jsonb_build_array('company_member_transfer',p_actor,p_company,v_amount));
  r:=jsonb_build_object('operation',op,'kind','company_member_transfer','principal',p_actor,
    'company',p_company,'role',v_role,'amount',v_amount,
    'breakdown',jsonb_build_object('promo',f_promo,'paid',f_paid),
    'balances',ledger._balances(p_actor));
  perform ledger._record(op,'company_member_transfer',v_key,v_fp,p_actor,p_company::text,r);
  insert into ledger.company_member_transfers(request,actor,role,company,amount,from_promo,from_paid,operation)
    values(v_request,p_actor,v_role,p_company,v_amount,f_promo,f_paid,op)
    returning * into t;
  return atum_private.company_member_transfer_projection(t);
end $$;

-- ── The person's wallet history shows the transfer ─────────────────────────────
-- 0314's body plus one kind: company_member_transfer is listed as company_transfer
-- (a negative amount; the reference is the company id).
create or replace function atum.matrix_wallet_history(p_owner uuid,p_limit integer,p_before_at timestamptz,p_before_id uuid)
returns jsonb language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare a ledger.principal_accounts; result jsonb;
begin
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active';
  if not found then raise exception 'matrix_denied'; end if;
  if p_limit is null or p_limit not between 1 and 101 or (p_before_at is null)<>(p_before_id is null) then raise exception 'matrix_invalid'; end if;
  select * into a from ledger.principal_accounts where principal=p_owner;
  if not found then return '[]'::jsonb; end if;
  with holds as (
    select h.id,h.created_at at,h.purpose kind,case h.state when 'open' then 'pending' when 'settled' then 'charged' else 'released' end status,
      case h.state when 'open' then -h.amount when 'settled' then -h.charged else 0 end amount,
      case when h.purpose='purchase' and h.state='settled' then c.reference end reference,h.closed_at
    from ledger.holds h left join ledger.operations c on c.id=h.closed_by where h.principal=p_owner
      and (p_before_at is null or (h.created_at,h.id)<(p_before_at,p_before_id))
  ), moved as (
    select (t.metadata->>'operation')::uuid id,max(e.created_at) at,
      case t.metadata->>'kind' when 'topup' then 'topup' when 'grant_promo' then 'grant'
        when 'settle_purchase' then 'sale' when 'agent_hire' then 'agent_hire'
        when 'agent_hire_renewal' then 'agent_hire_renewal'
        when 'company_member_transfer' then 'company_transfer' else 'reversal' end kind,
      'completed' status,sum(e.amount)::bigint amount,max(t.metadata->>'reference') reference,null::timestamptz closed_at
    from ledger.pgledger_entries e join ledger.pgledger_transfers t on t.id=e.transfer_id
    where e.account_id in(a.paid,a.earned,a.promo) and t.metadata->>'kind' in
      ('topup','grant_promo','settle_purchase','reverse','agent_hire','agent_hire_renewal','company_member_transfer')
    group by t.metadata->>'operation',t.metadata->>'kind'
  ), activity as (select * from holds union all select * from moved where p_before_at is null or (at,id)<(p_before_at,p_before_id))
  select coalesce(jsonb_agg(jsonb_build_object('id',x.id,'at',x.at,'kind',x.kind,'status',x.status,
    'amount',x.amount,'reference',x.reference,'closed_at',x.closed_at) order by x.at desc,x.id desc),'[]'::jsonb)
    into result from(select * from activity order by at desc,id desc limit p_limit)x;
  return result;
end $$;

revoke all on function
  atum_private.company_member_transfer_projection(ledger.company_member_transfers),
  atum.company_wallet_fund_from_member(uuid,uuid,jsonb)
  from public,anon,authenticated,service_role,ledger_service;
grant execute on function atum.company_wallet_fund_from_member(uuid,uuid,jsonb) to service_role;
-- create or replace keeps matrix_wallet_history's established grants (0151: service_role only).

commit;
