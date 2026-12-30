-- Company starter allowance: 20,000 promotional Protons for the first company
-- created by one verified human identity. The Shell sends only a server-derived,
-- HMAC-protected identity key; raw email addresses and Google subjects never enter
-- this database. Company creation itself remains owned by the existing workspace
-- functions. An AFTER INSERT trigger captures every path and grants atomically when
-- the identity is already bound. Existing companies and pre-binding creates are
-- deterministic candidates completed by the same bind/backfill path.
begin;
set local lock_timeout='10s';

do $preflight$
begin
  if to_regclass('ledger.company_starter_claims') is not null
    or to_regprocedure('atum.matrix_allowance_identity_bind(uuid,text,bytea)') is not null then
    raise exception '0360 apply refused: already applied or partial state';
  end if;
  if to_regclass('ledger.allowance_policy') is null
    or to_regclass('atum_private.company_workspaces') is null
    or to_regprocedure('atum_private.company_funding_grant_promo(uuid,bigint,text,text)') is null
    or to_regprocedure('atum.company_workspace_command_v11(uuid,text,uuid,jsonb)') is null then
    raise exception '0360 refused: apply allowance, company workspace and company funding authorities first';
  end if;
end
$preflight$;

-- One operator-owned setting is the only source of the amount. Units are
-- micro-Protons; 20,000 Protons = 20,000 * 1,000,000.
alter table ledger.allowance_policy
  add column company_starter_amount bigint not null default 20000 * 1000000::bigint
    check(company_starter_amount > 0);

-- A principal may be a second account for an already-seen identity, so the
-- identity key is deliberately non-unique here. The claim below is unique by
-- that key and is the money fence.
create table ledger.allowance_identity_bindings (
  principal uuid primary key references atum.principals(id),
  identity_kind text not null check(identity_kind in ('email','google')),
  identity_key bytea not null check(octet_length(identity_key)=32),
  bound_at timestamptz not null default clock_timestamp()
);
create index allowance_identity_bindings_key_idx
  on ledger.allowance_identity_bindings(identity_key,principal);

-- Candidates are append-only facts about company creation. They let the
-- migration backfill and a later verified-identity bind use exactly the same
-- deterministic first-company rule.
create table ledger.company_starter_candidates (
  company uuid primary key references atum_private.company_workspaces(principal) on delete cascade,
  creator uuid not null references atum.principals(id),
  company_created_at timestamptz not null
);
create index company_starter_candidates_creator_idx
  on ledger.company_starter_candidates(creator,company_created_at,company);

create table ledger.company_starter_claims (
  identity_key bytea primary key check(octet_length(identity_key)=32),
  principal uuid not null references atum.principals(id),
  -- No FK: a claim is a permanent money fence for its identity and outlives a
  -- deleted company, so deleting a company can never re-open the grant.
  company uuid not null unique,
  amount bigint not null check(amount>0),
  operation uuid not null unique references ledger.operations(id),
  granted_at timestamptz not null default clock_timestamp()
);

alter table ledger.allowance_identity_bindings enable row level security;
alter table ledger.company_starter_candidates enable row level security;
alter table ledger.company_starter_claims enable row level security;
revoke all on ledger.allowance_identity_bindings,ledger.company_starter_candidates,
  ledger.company_starter_claims from public,anon,authenticated,service_role,ledger_service;

create function atum_private.company_starter_grant_for_identity(p_identity_key bytea)
returns boolean language plpgsql set search_path=pg_catalog,pg_temp as $$
declare
  v_candidate record;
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
  select c.company,c.creator into v_candidate
  from ledger.company_starter_candidates c
  join ledger.allowance_identity_bindings b on b.principal=c.creator
  where b.identity_key=p_identity_key
  order by c.company_created_at,c.company
  limit 1;
  if not found then return false;end if;
  select company_starter_amount into strict v_amount from ledger.allowance_policy where singleton;
  v_result:=atum_private.company_funding_grant_promo(
    v_candidate.company,v_amount,'company_starter',
    'company-starter:'||encode(p_identity_key,'hex'));
  insert into ledger.company_starter_claims(identity_key,principal,company,amount,operation)
  values(p_identity_key,v_candidate.creator,v_candidate.company,v_amount,
    (v_result->>'operation')::uuid);
  return true;
end $$;

create function atum_private.company_starter_capture() returns trigger
language plpgsql set search_path=pg_catalog,pg_temp as $$
declare v_identity_key bytea;
begin
  perform 1 from atum.principals p
    join atum.principal_identities i on i.principal=p.id
    where p.id=new.created_by and p.kind='human' and p.state='active';
  if not found then return new;end if;
  insert into ledger.company_starter_candidates(company,creator,company_created_at)
  values(new.principal,new.created_by,new.created_at)
  on conflict(company) do nothing;
  select identity_key into v_identity_key from ledger.allowance_identity_bindings
    where principal=new.created_by;
  if v_identity_key is not null then
    -- The grant is a bonus: any failure leaves the candidate for a later bind and
    -- never aborts the company insert.
    begin
      perform atum_private.company_starter_grant_for_identity(v_identity_key);
    exception when others then
      raise log 'company_starter_grant_deferred: %', sqlstate;
    end;
  end if;
  return new;
end $$;
create trigger company_starter_capture
after insert on atum_private.company_workspaces
for each row execute function atum_private.company_starter_capture();

create function atum_private.company_starter_backfill() returns bigint
language plpgsql set search_path=pg_catalog,pg_temp as $$
declare v_inserted bigint;v_key bytea;
begin
  insert into ledger.company_starter_candidates(company,creator,company_created_at)
  select w.principal,w.created_by,w.created_at
  from atum_private.company_workspaces w
  join atum.principals p on p.id=w.created_by and p.kind='human' and p.state='active'
  join atum.principal_identities i on i.principal=p.id
  on conflict(company) do nothing;
  get diagnostics v_inserted=row_count;
  for v_key in select distinct identity_key from ledger.allowance_identity_bindings loop
    perform atum_private.company_starter_grant_for_identity(v_key);
  end loop;
  return v_inserted;
end $$;

create function atum.matrix_allowance_identity_status(p_owner uuid) returns boolean
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select exists(
    select 1 from ledger.allowance_identity_bindings b
    join atum.principals p on p.id=b.principal
    where b.principal=p_owner and p.kind='human' and p.state='active')
$$;

create function atum.matrix_allowance_identity_bind(
  p_owner uuid,p_identity_kind text,p_identity_key bytea
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_binding ledger.allowance_identity_bindings;
begin
  if p_identity_kind not in ('email','google') or p_identity_key is null
    or octet_length(p_identity_key)<>32 then raise exception 'matrix_invalid';end if;
  perform 1 from atum.principals p
    join atum.principal_identities i on i.principal=p.id
    where p.id=p_owner and p.kind='human' and p.state='active' for share of p;
  if not found then raise exception 'matrix_denied';end if;
  perform pg_advisory_xact_lock(hashtextextended('allowance-identity:'||p_owner::text,360));
  insert into ledger.allowance_identity_bindings(principal,identity_kind,identity_key)
  values(p_owner,p_identity_kind,p_identity_key)
  on conflict(principal) do nothing;
  select * into strict v_binding from ledger.allowance_identity_bindings where principal=p_owner;
  if (v_binding.identity_kind,v_binding.identity_key)
      is distinct from (p_identity_kind,p_identity_key) then
    raise exception 'matrix_identity_conflict' using errcode='PT409';
  end if;
  -- Candidates already exist (the trigger and this migration's backfill record
  -- them), so binding completes only this identity's grant. Exact repeats are
  -- harmless at both claim and ledger.
  perform atum_private.company_starter_grant_for_identity(p_identity_key);
  return jsonb_build_object('state','bound','kind',v_binding.identity_kind);
end $$;

revoke all on function atum_private.company_starter_grant_for_identity(bytea),
  atum_private.company_starter_capture(),atum_private.company_starter_backfill(),
  atum.matrix_allowance_identity_status(uuid),
  atum.matrix_allowance_identity_bind(uuid,text,bytea)
  from public,anon,authenticated,service_role,ledger_service;
grant execute on function atum.matrix_allowance_identity_status(uuid),
  atum.matrix_allowance_identity_bind(uuid,text,bytea) to service_role;

-- One-time source backfill. Rows without an identity binding stay as candidates
-- and complete through matrix_allowance_identity_bind on the next company call.
select atum_private.company_starter_backfill();

commit;
