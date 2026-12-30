-- Company funding go-live (CO-OPUS slice S4, owner decisions D1 2026-11-02).
--
-- 1. The 0360 first-company starter grant now lands on the identity's earliest
--    company that is still live (not retired, organization active). A retired
--    company cannot use Protons, so it no longer swallows the one grant. The
--    grant takes the workspace row lock retirement takes and re-checks
--    liveness under it, so a concurrent retirement can never end funded with
--    the identity's claim spent. The claim stays the once-per-identity money fence.
-- 2. A deferred identity bind is recorded (closed reason codes only, no
--    identity, address, token or provider payload) so operators can see why a
--    person has no binding instead of reading Shell logs.
-- 3. Three operator-only entry points, called by
--    scripts/matrix-authority/company-funding-operator.mjs (dry run by default):
--    - company_operator_retire: fence the Company AI through the existing
--      owner configure path, then retire a single-member company through the
--      existing leave/revoke core. No data is deleted.
--    - company_operator_grant_promo / _reverse: an owner-approved promotional
--      grant into a company wallet with its own ledger reason
--      ('company_owner_grant', distinct from 'company_starter'), a receipt row,
--      idempotent request replay, a per-grant cap, and reversal through
--      ledger.reverse, refused once anything has left the wallet since the
--      grant (spend or hold), not only when the balance is short.
--    - company_operator_funding_plan: the read-only plan both print first.
-- 4. The last live member leaving retires a company (0248). That leave is now
--    refused with company_wallet_not_empty while the wallet holds any balance or
--    open hold, so Protons (and the identity's one starter claim) can never be
--    stranded in a retired wallet by the app. A successor wrapper over the
--    0267/0276/0277/0286 chain; no earlier body is replaced.
-- The owner-or-admin personal-to-company transfer (D2) is a later slice; it is
-- not here.
--
-- Rollback: supabase/rollbacks/0390_company_starter_operator_grants.down.sql
-- (refused once any operator grant or retirement receipt exists).
begin;
set local lock_timeout='10s';

do $preflight$
begin
  if to_regclass('ledger.company_operator_grants') is not null
    or to_regprocedure('atum.company_operator_grant_promo(text,uuid,uuid,bigint,text)') is not null then
    raise exception '0390 apply refused: already applied or partial state';
  end if;
  if to_regclass('ledger.company_starter_claims') is null
    or to_regprocedure('atum_private.company_starter_grant_for_identity(bytea)') is null
    or to_regprocedure('atum_private.company_funding_grant_promo(uuid,bigint,text,text)') is null
    or to_regprocedure('atum_private.company_wallet_balances_v2(uuid)') is null
    or to_regprocedure('atum.company_ai_configure(uuid,uuid,jsonb)') is null
    or to_regprocedure('atum.company_member_revoke(text,uuid,uuid,uuid,uuid,jsonb)') is null
    or to_regprocedure('ledger.reverse(uuid,text,text,text)') is null then
    raise exception '0390 refused: apply 0143, 0248, 0321, 0322 and 0360 first';
  end if;
  -- The one replaced body must be exactly 0360's, so a drifted production copy
  -- is never silently overwritten.
  if (select md5(prosrc) from pg_proc
      where oid='atum_private.company_starter_grant_for_identity(bytea)'::regprocedure)
    <> 'd8ff64c5039c1dd4d9a4162711ecd02d' then
    raise exception '0390 refused: company_starter_grant_for_identity differs from 0360';
  end if;
  if to_regprocedure('atum.company_member_revoke_pre_0390(text,uuid,uuid,uuid,uuid,jsonb)') is not null
    or (select md5(prosrc) from pg_proc
      where oid='atum.company_member_revoke(text,uuid,uuid,uuid,uuid,jsonb)'::regprocedure)
    <> 'a7a39090252b58675008ecf298bfa73a' then
    raise exception '0390 refused: company_member_revoke is not the 0286 wrapper';
  end if;
end
$preflight$;

-- ── 1. Starter grant: earliest live company ────────────────────────────────────
-- The one selection rule, shared by the grant and the operator plan: an
-- identity's candidates across every account bound to it, oldest first, live
-- companies only. Before an identity binds, the plan can only predict from the
-- creator's own candidates (p_identity_key null): that prediction is provisional.
create function atum_private.company_starter_live_candidates(p_identity_key bytea,p_creator uuid)
returns table(company uuid,creator uuid,company_created_at timestamptz)
language sql stable set search_path=pg_catalog,pg_temp as $$
  select c.company,c.creator,c.company_created_at
  from ledger.company_starter_candidates c
  join atum_private.company_workspaces w on w.principal=c.company and w.retired_at is null
  join atum.principals o on o.id=c.company and o.kind='organization' and o.state='active'
  where case when p_identity_key is not null
    then c.creator in (select b.principal from ledger.allowance_identity_bindings b
      where b.identity_key=p_identity_key)
    else c.creator=p_creator end
  order by c.company_created_at,c.company
$$;

create or replace function atum_private.company_starter_grant_for_identity(p_identity_key bytea)
returns boolean language plpgsql set search_path=pg_catalog,pg_temp as $$
declare
  v_candidate record;
  v_company uuid;
  v_creator uuid;
  v_amount bigint;
  v_result jsonb;
begin
  if p_identity_key is null or octet_length(p_identity_key)<>32 then
    raise exception 'matrix_invalid';
  end if;
  perform pg_advisory_xact_lock(hashtextextended(
    'company-starter:'||encode(p_identity_key,'hex'),360));
  if exists(select 1 from ledger.company_starter_claims where identity_key=p_identity_key) then
    return false;
  end if;
  -- Retirement locks the workspace row FOR UPDATE before it reads the wallet
  -- (company_operator_retire, company_member_revoke). Take the same row lock
  -- here and re-check liveness on the locked version: a retirement that commits
  -- first makes this candidate fail the re-check (the next live one is tried),
  -- and a grant that locks first makes the retirement see a funded wallet.
  for v_candidate in select * from atum_private.company_starter_live_candidates(p_identity_key,null) loop
    perform 1 from atum_private.company_workspaces w join atum.principals o on o.id=w.principal
      where w.principal=v_candidate.company and w.retired_at is null
        and o.kind='organization' and o.state='active'
      for share of w;
    if found then
      v_company:=v_candidate.company; v_creator:=v_candidate.creator;
      exit;
    end if;
  end loop;
  if v_company is null then return false;end if;
  select company_starter_amount into strict v_amount from ledger.allowance_policy where singleton;
  v_result:=atum_private.company_funding_grant_promo(
    v_company,v_amount,'company_starter',
    'company-starter:'||encode(p_identity_key,'hex'));
  insert into ledger.company_starter_claims(identity_key,principal,company,amount,operation)
  values(p_identity_key,v_creator,v_company,v_amount,(v_result->>'operation')::uuid);
  return true;
end $$;

-- ── 2. Deferred identity binds, observable ─────────────────────────────────────
-- One row per person whose bind last deferred. Closed codes only: the Shell's
-- unavailable reason, and the MAS phase/kind it recorded (e.g. admin:http_404).
create table ledger.allowance_identity_deferrals (
  principal uuid primary key references atum.principals(id),
  reason text not null check(reason ~ '^[a-z][a-z0-9_]{2,40}$'),
  detail text not null check(detail ~ '^[a-z][a-z0-9_]{0,31}(:[a-z0-9_]{1,31})?$'),
  first_at timestamptz not null default clock_timestamp(),
  last_at timestamptz not null default clock_timestamp(),
  recorded bigint not null default 1 check(recorded>0)
);
alter table ledger.allowance_identity_deferrals enable row level security;
revoke all on ledger.allowance_identity_deferrals
  from public,anon,authenticated,service_role,ledger_service;

-- Best effort and throttled: the same reason is rewritten at most every ten
-- minutes per person, so a company list polled every minute costs one upsert
-- every ten. Returns whether a row was written.
-- Its only possible wait is the person's own deferral row (a concurrent record):
-- lock_timeout bounds that server-side, so a record the Shell has given up on
-- (it waits 250 ms and aborts the request) cannot linger or land much later.
create function atum.matrix_allowance_identity_deferred(
  p_owner uuid,p_reason text,p_detail text
) returns boolean language plpgsql security definer set search_path=pg_catalog,pg_temp
  set lock_timeout='200ms' as $$
declare v_written boolean:=false;
begin
  if p_owner is null or p_reason is null or p_reason !~ '^[a-z][a-z0-9_]{2,40}$'
    or p_detail is null or p_detail !~ '^[a-z][a-z0-9_]{0,31}(:[a-z0-9_]{1,31})?$' then
    raise exception 'matrix_invalid';
  end if;
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active';
  if not found then raise exception 'matrix_denied';end if;
  insert into ledger.allowance_identity_deferrals as d(principal,reason,detail)
  values(p_owner,p_reason,p_detail)
  on conflict(principal) do update set
    reason=excluded.reason,detail=excluded.detail,last_at=clock_timestamp(),recorded=d.recorded+1
  where (d.reason,d.detail) is distinct from (excluded.reason,excluded.detail)
    or d.last_at<clock_timestamp()-interval '10 minutes'
  returning true into v_written;
  return coalesce(v_written,false);
end $$;

-- ── 3. Operator receipts ───────────────────────────────────────────────────────
create table ledger.company_operator_grants (
  request uuid primary key,
  operator text not null check(operator ~ '^[A-Za-z0-9._@:+-]{1,128}$' and operator not like 'migration:%'),
  company uuid not null references atum.principals(id),
  amount bigint not null check(amount>0 and amount<=100000*1000000::bigint),
  note text not null check(length(btrim(note)) between 1 and 200),
  operation uuid not null unique references ledger.operations(id),
  granted_at timestamptz not null default clock_timestamp(),
  reversal_operation uuid unique references ledger.operations(id),
  reversal_note text check(reversal_note is null or length(btrim(reversal_note)) between 1 and 200),
  reversed_at timestamptz,
  check((reversal_operation is null)=(reversed_at is null)
    and (reversal_operation is null)=(reversal_note is null))
);
create index company_operator_grants_company_idx on ledger.company_operator_grants(company,granted_at);

create table atum_private.company_operator_retirements (
  request uuid primary key,
  operator text not null check(operator ~ '^[A-Za-z0-9._@:+-]{1,128}$' and operator not like 'migration:%'),
  company uuid not null unique references atum_private.company_workspaces(principal),
  owner uuid not null references atum.principals(id),
  note text not null check(length(btrim(note)) between 1 and 200),
  ai_fenced boolean not null,
  result jsonb not null,
  retired_at timestamptz not null default clock_timestamp()
);
alter table ledger.company_operator_grants enable row level security;
alter table atum_private.company_operator_retirements enable row level security;
revoke all on ledger.company_operator_grants,atum_private.company_operator_retirements
  from public,anon,authenticated,service_role,ledger_service;

create function atum_private.company_operator_args(p_operator text,p_request uuid,p_note text)
returns void language plpgsql immutable set search_path=pg_catalog,pg_temp as $$
begin
  if p_operator is null or p_operator !~ '^[A-Za-z0-9._@:+-]{1,128}$' or p_operator like 'migration:%'
    or p_request is null or p_note is null or length(btrim(p_note)) not between 1 and 200 then
    raise exception 'matrix_invalid';
  end if;
end $$;

-- ── Plan (read only) ───────────────────────────────────────────────────────────
create function atum.company_operator_funding_plan(p_company uuid) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare w atum_private.company_workspaces; o atum.principals; v_target uuid; v_claim ledger.company_starter_claims;
  v_key bytea;
begin
  if p_company is null then raise exception 'matrix_invalid';end if;
  select * into w from atum_private.company_workspaces where principal=p_company;
  if not found then return jsonb_build_object('company',p_company,'exists',false);end if;
  select * into o from atum.principals where id=p_company;
  select identity_key into v_key from ledger.allowance_identity_bindings where principal=w.created_by;
  if v_key is not null then
    select * into v_claim from ledger.company_starter_claims where identity_key=v_key;
  end if;
  -- The same selection the grant makes. Unbound: predicted from the creator's own
  -- candidates only, so marked provisional (another account sharing the identity
  -- could own an older live company).
  if v_claim.company is null then
    select c.company into v_target from atum_private.company_starter_live_candidates(v_key,w.created_by) c limit 1;
  end if;
  return jsonb_build_object(
    'company',p_company,'exists',true,'kind',o.kind,'state',o.state,
    'retired',w.retired_at is not null,'owner',w.owner,'creator',w.created_by,
    'members',coalesce((select jsonb_object_agg(state,n) from (
      select state,count(*) n from atum_private.company_memberships
      where company=p_company group by state) s),'{}'::jsonb),
    'companyAI',(select jsonb_build_object('enabled',a.enabled,'state',a.state,'revision',a.revision)
      from atum_private.company_ai_agents a where a.company=p_company),
    'ledgerAccounts',exists(select 1 from ledger.principal_accounts where principal=p_company),
    'balances',atum_private.company_wallet_balances_v2(p_company),
    'starter',jsonb_build_object(
      'candidate',exists(select 1 from ledger.company_starter_candidates where company=p_company),
      'creatorBound',v_key is not null,
      'claimed',v_claim.company is not null,
      'claimCompany',v_claim.company,
      'claimedByThisCompany',coalesce(v_claim.company=p_company,false),
      'target',v_target,
      'targetIsThisCompany',coalesce(v_target=p_company,false),
      'provisional',v_key is null),
    'ownerGrants',coalesce((select jsonb_agg(jsonb_build_object(
        'request',g.request,'amount',g.amount,'operation',g.operation,
        'reversed',g.reversal_operation is not null) order by g.granted_at)
      from ledger.company_operator_grants g where g.company=p_company),'[]'::jsonb),
    'retirement',(select jsonb_build_object('request',r.request,'aiFenced',r.ai_fenced)
      from atum_private.company_operator_retirements r where r.company=p_company));
end $$;

-- ── Retire (fence the Company AI, then the existing leave path) ────────────────
create function atum.company_operator_retire(
  p_operator text,p_request uuid,p_company uuid,p_note text
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare w atum_private.company_workspaces; prior atum_private.company_operator_retirements;
  a atum_private.company_ai_agents; v_fenced boolean:=false; v_result jsonb; v_balances jsonb;
begin
  perform atum_private.company_operator_args(p_operator,p_request,p_note);
  if p_company is null then raise exception 'matrix_invalid';end if;
  perform pg_advisory_xact_lock(hashtextextended('company-operator-retire:'||p_company::text,390));
  select * into prior from atum_private.company_operator_retirements where request=p_request;
  if found then
    if prior.company<>p_company or prior.operator<>p_operator or prior.note<>btrim(p_note) then
      raise exception 'matrix_request_conflict' using errcode='PT409';
    end if;
    return prior.result||jsonb_build_object('replayed',true);
  end if;
  if exists(select 1 from atum_private.company_operator_retirements where company=p_company) then
    raise exception 'matrix_request_conflict' using errcode='PT409';
  end if;
  select * into w from atum_private.company_workspaces where principal=p_company for update;
  if not found then raise exception 'matrix_not_found';end if;
  if w.retired_at is not null then raise exception 'company_already_retired';end if;
  -- Only a company whose sole live member is its owner is retired here; leave
  -- would otherwise hand the company to others or be refused as last admin.
  if exists(select 1 from atum_private.company_memberships where company=p_company
      and member<>w.owner and state in ('active','invited','revoking'))
    or not exists(select 1 from atum_private.company_memberships where company=p_company
      and member=w.owner and state='active') then
    raise exception 'company_has_other_members';
  end if;
  -- Protons are never stranded in a retired wallet.
  v_balances:=atum_private.company_wallet_balances_v2(p_company);
  if (v_balances->>'available')::bigint<>0 or (v_balances->>'held')::bigint<>0 then
    raise exception 'company_wallet_not_empty';
  end if;
  select * into a from atum_private.company_ai_agents where company=p_company;
  if found and a.enabled then
    perform atum.company_ai_configure(w.owner,p_company,jsonb_build_object(
      'schemaVersion',1,'requestId',p_request,'expectedRevision',a.revision,'enabled',false));
    v_fenced:=true;
  end if;
  v_result:=atum.company_member_revoke('leave',w.owner,p_company,w.owner,p_request,'{}'::jsonb);
  if coalesce((v_result->>'retired')::boolean,false) is not true then
    raise exception 'company_retire_incomplete';
  end if;
  v_result:=jsonb_build_object('company',p_company,'request',p_request,'retired',true,
    'aiFenced',v_fenced,'ownerMembership',v_result->>'outcome',
    'authorityGeneration',(v_result->>'authorityGeneration')::bigint);
  insert into atum_private.company_operator_retirements(request,operator,company,owner,note,ai_fenced,result)
    values(p_request,p_operator,p_company,w.owner,btrim(p_note),v_fenced,v_result);
  return v_result||jsonb_build_object('replayed',false);
end $$;

-- ── Owner-approved promotional grant and its reversal ──────────────────────────
create function atum.company_operator_grant_promo(
  p_operator text,p_request uuid,p_company uuid,p_amount bigint,p_note text
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare prior ledger.company_operator_grants; v_result jsonb;
begin
  perform atum_private.company_operator_args(p_operator,p_request,p_note);
  if p_company is null or p_amount is null or p_amount<=0 or p_amount>100000*1000000::bigint then
    raise exception 'matrix_invalid';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('company-operator-grant:'||p_request::text,390));
  select * into prior from ledger.company_operator_grants where request=p_request;
  if found then
    if (prior.company,prior.amount,prior.operator,prior.note)
        is distinct from (p_company,p_amount,p_operator,btrim(p_note)) then
      raise exception 'matrix_request_conflict' using errcode='PT409';
    end if;
    return jsonb_build_object('request',p_request,'company',p_company,'amount',p_amount,
      'reason','company_owner_grant','operation',prior.operation,
      'reversed',prior.reversal_operation is not null,
      'balances',atum_private.company_wallet_balances_v2(p_company),'replayed',true);
  end if;
  -- Live companies only: a retired or suspended company cannot spend a grant.
  perform 1 from atum_private.company_workspaces w join atum.principals o on o.id=w.principal
    where w.principal=p_company and w.retired_at is null and o.kind='organization' and o.state='active'
    for share of w,o;
  if not found then raise exception 'matrix_denied';end if;
  v_result:=atum_private.company_funding_grant_promo(p_company,p_amount,'company_owner_grant',
    'company-owner-grant:'||p_request::text);
  insert into ledger.company_operator_grants(request,operator,company,amount,note,operation)
    values(p_request,p_operator,p_company,p_amount,btrim(p_note),(v_result->>'operation')::uuid);
  return jsonb_build_object('request',p_request,'company',p_company,'amount',p_amount,
    'reason','company_owner_grant','operation',(v_result->>'operation')::uuid,'reversed',false,
    'balances',atum_private.company_wallet_balances_v2(p_company),'replayed',false);
end $$;

create function atum.company_operator_grant_reverse(
  p_operator text,p_request uuid,p_note text
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare g ledger.company_operator_grants; v_result jsonb; a ledger.principal_accounts; v_version bigint;
begin
  perform atum_private.company_operator_args(p_operator,p_request,p_note);
  perform pg_advisory_xact_lock(hashtextextended('company-operator-grant:'||p_request::text,390));
  select * into g from ledger.company_operator_grants where request=p_request for update;
  if not found then raise exception 'matrix_not_found';end if;
  if g.reversal_operation is not null then
    return jsonb_build_object('request',p_request,'company',g.company,'amount',g.amount,
      'operation',g.reversal_operation,'balances',atum_private.company_wallet_balances_v2(g.company),
      'replayed',true);
  end if;
  -- The grant's credit sits in the company's promo bucket. Within a bucket
  -- Protons are fungible, so "none of this grant was spent or held" is enforced
  -- as: the promo account has had no outflow (a charge, a purchase, a hold for a running
  -- answer) after the grant's own entry, by the account's monotonic version.
  -- Both accounts the reversal moves between (system:promo and the company's
  -- promo) are locked first, through ledger._lock's id order, the canonical order
  -- every grant and reversal uses, so this cannot deadlock with a concurrent
  -- grant and no hold can slip in between the check and the reversal.
  -- ledger.reverse also needs the full amount available. A refilled balance
  -- does not make a spent grant reversible.
  select * into strict a from ledger.principal_accounts where principal=g.company;
  perform ledger._lock(array[ledger._system('promo'),a.promo]);
  select max(e.account_version) into strict v_version from ledger.pgledger_entries e
    join ledger.pgledger_transfers t on t.id=e.transfer_id
    where e.account_id=a.promo and t.metadata->>'operation'=g.operation::text;
  if exists(select 1 from ledger.pgledger_entries e
      where e.account_id=a.promo and e.account_version>v_version and e.amount<0) then
    raise exception 'company_grant_spent';
  end if;
  v_result:=ledger.reverse(g.operation,'company_owner_grant reversed: '||btrim(p_note),p_operator,
    'company-owner-grant-reverse:'||p_request::text);
  update ledger.company_operator_grants set reversal_operation=(v_result->>'operation')::uuid,
    reversal_note=btrim(p_note),reversed_at=clock_timestamp() where request=p_request;
  return jsonb_build_object('request',p_request,'company',g.company,'amount',g.amount,
    'operation',(v_result->>'operation')::uuid,
    'balances',atum_private.company_wallet_balances_v2(g.company),'replayed',false);
end $$;

-- ── 4. Retirement boundary: no leave strands a funded wallet ────────────────────
alter function atum.company_member_revoke(text,uuid,uuid,uuid,uuid,jsonb)
  rename to company_member_revoke_pre_0390;
create function atum.company_member_revoke(
  p_entry text,p_caller uuid,p_company uuid,p_member uuid,p_request uuid,p_input jsonb
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_retired boolean; v_balances jsonb;
begin
  -- Only a self-leave by the company's last active member retires it (0248);
  -- removing someone else never does, and account deletion keeps its own
  -- protocol (spec/account-deletion/v1). The workspace row is locked first, as
  -- every revocation and the starter grant lock it, so a concurrent credit
  -- either lands before this read or waits for the leave.
  if p_entry='leave' and p_caller is not null and p_caller=p_member and p_company is not null then
    select retired_at is not null into v_retired from atum_private.company_workspaces
      where principal=p_company for update;
    if found and not v_retired
      and exists(select 1 from atum_private.company_memberships
        where company=p_company and member=p_member and state='active')
      and not exists(select 1 from atum_private.company_memberships
        where company=p_company and member<>p_member and state='active') then
      v_balances:=atum_private.company_wallet_balances_v2(p_company);
      if (v_balances->>'available')::bigint<>0 or (v_balances->>'held')::bigint<>0 then
        raise exception 'company_wallet_not_empty' using errcode='PT409';
      end if;
    end if;
  end if;
  return atum.company_member_revoke_pre_0390(p_entry,p_caller,p_company,p_member,p_request,p_input);
end $$;
revoke all on function atum.company_member_revoke_pre_0390(text,uuid,uuid,uuid,uuid,jsonb),
  atum.company_member_revoke(text,uuid,uuid,uuid,uuid,jsonb)
  from public,anon,authenticated,service_role,ledger_service;
grant execute on function atum.company_member_revoke(text,uuid,uuid,uuid,uuid,jsonb) to service_role;

revoke all on function
  atum_private.company_starter_grant_for_identity(bytea),
  atum_private.company_starter_live_candidates(bytea,uuid),
  atum_private.company_operator_args(text,uuid,text),
  atum.matrix_allowance_identity_deferred(uuid,text,text),
  atum.company_operator_funding_plan(uuid),
  atum.company_operator_retire(text,uuid,uuid,text),
  atum.company_operator_grant_promo(text,uuid,uuid,bigint,text),
  atum.company_operator_grant_reverse(text,uuid,text)
  from public,anon,authenticated,service_role,ledger_service;
grant execute on function
  atum.matrix_allowance_identity_deferred(uuid,text,text),
  atum.company_operator_funding_plan(uuid),
  atum.company_operator_retire(text,uuid,uuid,text),
  atum.company_operator_grant_promo(text,uuid,uuid,bigint,text),
  atum.company_operator_grant_reverse(text,uuid,text)
  to service_role;

commit;
