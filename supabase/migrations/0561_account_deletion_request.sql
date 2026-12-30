-- Account deletion D1, forward port of 0452 to the 0558 schema.
-- Request, atomic principal fence and receipt only. Existing aggregate erasure
-- stays intact in both the full and production-held histories.
begin;
set local lock_timeout='5s';

do $guard$
declare v_check text; v_resolve text;
begin
  if to_regclass('atum_private.account_deletion_requests') is not null then
    raise exception '0561 refused: account deletion is already installed';
  end if;
  select pg_get_constraintdef(c.oid) into v_check from pg_constraint c
    where c.conrelid='atum.principals'::regclass and c.conname='principals_state_check';
  if v_check is distinct from $c$CHECK ((state = ANY (ARRAY['active'::text, 'suspended'::text])))$c$ then
    raise exception '0561 refused: unexpected atum.principals state constraint %', v_check;
  end if;
  select prosrc into v_resolve from pg_proc where oid=to_regprocedure('atum.matrix_resolve_principal(text,text)');
  if v_resolve is null or position($p$if v_state<>'active' or v_kind<>'human' then raise exception 'matrix_denied'$p$ in v_resolve)=0 then
    raise exception '0561 refused: matrix_resolve_principal no longer refuses every non-active principal';
  end if;
  if to_regprocedure('atum_private.operator_erase_account_provider_location_state(uuid)') is null
    or to_regprocedure('atum_private.fence_suspended_principal_executors()') is null
    or to_regprocedure('atum.drive_ingress_subject_check(text,text)') is null
    or not exists (select 1 from pg_trigger
      where tgrelid='atum.principals'::regclass and tgname='drive_mount_principal_fence' and tgenabled='O') then
    raise exception '0561 refused: an account erasure or fence predecessor is missing';
  end if;
end $guard$;

-- ── The principal states and their guard ────────────────────────────────────────────────
alter table atum.principals drop constraint principals_state_check,
  add constraint principals_state_check check (state in ('active','suspended','deleting','deleted')) not valid;
alter table atum.principals validate constraint principals_state_check;

-- Fencing withdraws executors exactly as a suspension does (0153): no turn runs for a
-- principal whose deletion has been accepted.
create trigger principals_deleting_matrix_executors after update of state on atum.principals
  for each row when (new.state='deleting' and old.state is distinct from new.state)
  execute function atum_private.fence_suspended_principal_executors();

-- ── Tables ──────────────────────────────────────────────────────────────────────────────
create table atum_private.account_deletion_requests (
  id uuid primary key default gen_random_uuid(),
  -- One request per principal, ever: there is no cancel, so there is never a second.
  principal uuid not null unique references atum.principals(id),
  idempotency_key text not null check (idempotency_key ~ '^[A-Za-z0-9_-]{1,100}$'),
  body_digest text not null check (body_digest ~ '^[a-f0-9]{64}$'),
  recovery_bearer_hash text not null unique check (recovery_bearer_hash ~ '^[a-f0-9]{64}$'),
  mas_subject text,
  status_token_hash text not null check (status_token_hash ~ '^[a-f0-9]{64}$'),
  state text not null default 'fenced' check (state in ('fenced','in_progress','completed')),
  requested_at timestamptz not null default clock_timestamp(),
  completes_by timestamptz not null,
  -- The person sent an Apple authorization code. It is not exchanged in this slice; S7's
  -- operator records that no usable token was obtained (contract section 4, S7).
  apple_code_presented boolean not null,
  mas_lock_confirmed_at timestamptz,
  completed_at timestamptz,
  check (completes_by > requested_at and completes_by <= requested_at + interval '720 hours'),
  check ((state='fenced') = (mas_lock_confirmed_at is null)),
  check ((state='fenced') = (mas_subject is not null)),
  check ((state='completed') = (completed_at is not null))
);
create table atum_private.account_deletion_steps (
  request uuid not null references atum_private.account_deletion_requests(id),
  system text not null check (system in ('turns_and_cloud','apps_and_agents','drive','knowledge','storage',
    'commerce','apple_and_google','matrix','telemetry','principal')),
  ordinal smallint not null check (ordinal between 1 and 10),
  state text not null default 'pending' check (state in ('pending','running','done','failed','blocked')),
  attempts integer not null default 0 check (attempts >= 0),
  updated_at timestamptz not null default clock_timestamp(),
  primary key (request, system),
  unique (request, ordinal)
);
-- Content-free audit: an operator name, an event and an optional lower-case code. No text.
create table atum_private.account_deletion_events (
  id bigint generated always as identity primary key,
  request uuid not null references atum_private.account_deletion_requests(id),
  system text,
  event text not null check (event in ('fenced','mas_lock_confirmed','start','verified','error',
    'retry_with_backoff','needs_operator','operator_resolved','completed')),
  from_state text,
  to_state text not null,
  operator text check (operator is null or operator ~ '^[A-Za-z0-9._@:+-]{1,128}$'),
  note text check (note is null or note ~ '^[a-z0-9_]{1,64}$'),
  at timestamptz not null default clock_timestamp(),
  foreign key (request, system) references atum_private.account_deletion_steps(request, system)
);
create index account_deletion_events_request on atum_private.account_deletion_events(request, id);
-- The server hashes the nonce before issuing it to this table or submitting reauthentication facts.
create table atum_private.account_deletion_reauth_nonces (
  nonce_hash text primary key check (nonce_hash ~ '^[a-f0-9]{64}$'),
  principal uuid not null references atum.principals(id),
  issuer text not null check (length(issuer) between 1 and 2048),
  subject text not null check (length(subject) between 1 and 1024),
  client_id text not null check (length(client_id) between 1 and 1024),
  expires_at timestamptz not null,
  consumed_at timestamptz,
  created_at timestamptz not null default clock_timestamp()
);
create index account_deletion_reauth_nonces_principal on atum_private.account_deletion_reauth_nonces(principal, created_at);
-- A transition needs a matching server-owned receipt in the same transaction.
-- A session variable is insufficient because a SQL caller could set it.
create function atum_private.account_deletion_principal_guard() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if tg_op='INSERT' then
    if new.state in ('deleting','deleted') then
      raise exception 'account_deletion_state_denied' using errcode='23514';
    end if;
  elsif old.state is distinct from new.state and
        (old.state in ('deleting','deleted') or new.state in ('deleting','deleted')) then
    if not exists (
      select 1 from atum_private.account_deletion_requests r
      where r.principal=new.id and new.kind='human' and (
        (old.state='active' and new.state='deleting' and r.state='fenced')
        or (old.state='deleting' and new.state='deleted' and r.state='completed')
      )
    ) then
      raise exception 'account_deletion_state_denied' using errcode='23514';
    end if;
  end if;
  return new;
end $$;
create trigger principals_account_deletion_guard before insert or update of state on atum.principals
  for each row execute function atum_private.account_deletion_principal_guard();

alter table atum_private.account_deletion_requests enable row level security;
alter table atum_private.account_deletion_steps enable row level security;
alter table atum_private.account_deletion_events enable row level security;
alter table atum_private.account_deletion_reauth_nonces enable row level security;
revoke all on atum_private.account_deletion_requests, atum_private.account_deletion_steps,
  atum_private.account_deletion_events, atum_private.account_deletion_reauth_nonces
  from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;

-- ── Helpers ─────────────────────────────────────────────────────────────────────────────
create function atum_private.account_deletion_ms(p_at timestamptz) returns bigint
language sql immutable set search_path=pg_catalog,pg_temp as $$
  select floor(extract(epoch from p_at)*1000)::bigint
$$;

-- The contract's three blockers in display order. On the audit-shaped 0558
-- history Apple purchase authority is held. If present, use its real state.
create function atum_private.account_deletion_blockers(p_principal uuid) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare apple_pending boolean := false;
begin
  if to_regclass('atum_private.apple_transactions') is not null then
    select exists(select 1 from atum_private.apple_transactions t
      where t.owner=p_principal and t.state in ('received','needs_support')) into apple_pending;
  end if;
  return (select coalesce(jsonb_agg(code order by ord),'[]'::jsonb) from (
    -- The owner of a live company that still has other members (0277's predicate).
    select 1 ord,'company_owner_with_members' code where exists(
      select 1 from atum_private.company_workspaces w
      where w.owner=p_principal and w.retired_at is null and exists(
        select 1 from atum_private.company_memberships m
        where m.company=w.principal and m.member<>p_principal and m.state in ('active','revoking')))
    union all
    -- OPEN-5: creator earnings are the only seller balance (ledger.settle_purchase credits
    -- the seller's earned bucket). Any unpaid earned balance blocks: support settles it.
    select 2,'seller_payout_pending' where exists(
      select 1 from ledger.principal_accounts a join ledger.pgledger_accounts e on e.id in (a.earned,a.held_earned)
      where a.principal=p_principal and e.balance>0)
    union all
    -- A purchase not yet reconciled: an App Store transaction received or with support, or a
    -- payOS top-up still open (created in the last day; older ones are expired by the sweep).
    select 3,'purchase_reconciliation_pending' where apple_pending or exists(select 1 from atum_private.matrix_proton_topup_orders o
      where o.owner=p_principal and o.status in ('creating','pending')
        and o.created_at>clock_timestamp()-interval '1 day')
  ) b);
end $$;

-- Balance comes from the wallet ledger. The paid-balance hint is provisional
-- until D4 supplies the refund decision; the API stays disabled until then.
create function atum_private.account_deletion_protons(p_principal uuid) returns jsonb
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object('availableMicroProtons',greatest((b->>'available')::bigint,0),
    'refundEligible',(b->>'paid')::bigint>0)
  from (select ledger._balances(p_principal) b) x
$$;

-- The native onboarding /me call establishes the canonical human principal.
-- Deletion uses only that existing issuer/subject binding.
create function atum_private.account_deletion_principal(p_issuer text, p_subject text, out principal uuid, out state text)
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if p_issuer is null or length(p_issuer) not between 1 and 2048 or p_subject is null
    or length(p_subject) not between 1 and 1024 then raise exception 'matrix_invalid' using errcode='22023'; end if;
  select p.id,p.state into principal,state from atum.principal_identities i
    join atum.principals p on p.id=i.principal
    where i.issuer=p_issuer and i.subject=p_subject and p.kind='human' for no key update of p;
  -- 'deleting' is admitted so a lost 202 can be replayed (contract section 4).
  if principal is null or state not in ('active','deleting') then
    raise exception 'matrix_denied' using errcode='42501';
  end if;
end $$;

-- The existing company commands lock the workspace. Enforce the same fence at
-- the membership write so direct invites, share links and older callers agree.
create function atum_private.account_deletion_company_admission_guard() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_owner uuid;
begin
  if tg_op='UPDATE' and new.state=old.state then return new; end if;
  if new.state not in ('active','invited') then return new; end if;
  select owner into v_owner from atum_private.company_workspaces
    where principal=new.company for update;
  if exists(select 1 from atum.principals where id=v_owner and state in ('deleting','deleted')) then
    raise exception 'invitation_unavailable' using errcode='PT404';
  end if;
  return new;
end $$;

create trigger account_deletion_company_admission
  before insert or update of state on atum_private.company_memberships
  for each row execute function atum_private.account_deletion_company_admission_guard();

-- Serialize workspace creation or transfer to an owner with that person's
-- deletion, including workspaces the request could not have seen yet.
create function atum_private.account_deletion_company_owner_guard() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_state text;
begin
  if tg_op='UPDATE' and new.owner is not distinct from old.owner then return new; end if;
  select state into v_state from atum.principals where id=new.owner for share;
  if v_state in ('deleting','deleted') then
    raise exception 'owner_target_unavailable' using errcode='PT404';
  end if;
  return new;
end $$;

create trigger company_workspace_owner_deletion_guard
  before insert or update of owner on atum_private.company_workspaces
  for each row execute function atum_private.account_deletion_company_owner_guard();

-- ── Service RPCs (the Shell's two native routes and the public progress read) ─────────────
-- GET: the state, blockers, Protons and a fresh nonce. The Shell holds the nonce; only its hash
-- arrives here. At most five open nonces per principal; expired ones are pruned.
create function atum.account_deletion_status(p_issuer text, p_subject text, p_client text, p_nonce_hash text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare who record; r atum_private.account_deletion_requests; v_expires timestamptz; b jsonb;
begin
  if p_client is null or length(p_client) not between 1 and 1024
    or p_nonce_hash is null or p_nonce_hash !~ '^[a-f0-9]{64}$' then
    raise exception 'matrix_invalid' using errcode='22023';
  end if;
  select * into who from atum_private.account_deletion_principal(p_issuer,p_subject);
  delete from atum_private.account_deletion_reauth_nonces
    where principal=who.principal and expires_at<clock_timestamp()-interval '1 hour';
  delete from atum_private.account_deletion_reauth_nonces where nonce_hash in (
    select nonce_hash from atum_private.account_deletion_reauth_nonces
    where principal=who.principal and consumed_at is null and expires_at>=clock_timestamp()
    order by created_at desc offset 4);
  insert into atum_private.account_deletion_reauth_nonces(nonce_hash,principal,issuer,subject,client_id,expires_at)
    values(p_nonce_hash,who.principal,p_issuer,p_subject,p_client,clock_timestamp()+interval '10 minutes')
    returning expires_at into v_expires;
  select * into r from atum_private.account_deletion_requests where principal=who.principal;
  b:=case when r.id is null then atum_private.account_deletion_blockers(who.principal) else '[]'::jsonb end;
  return jsonb_build_object(
    'state',case when r.state='completed' then 'completed' when r.id is not null then 'in_progress'
      when jsonb_array_length(b)>0 then 'blocked' else 'none' end,
    'blockers',b,
    'protons',atum_private.account_deletion_protons(who.principal),
    'reauthNonceExpiresAt',atum_private.account_deletion_ms(v_expires));
end $$;

-- POST: contract section 3.3's order. 1 the key, 2 an existing request, 3 the
-- reauthentication facts, then the blockers, then the fence. Every refusal after the nonce
-- has been consumed returns normally, so the consumption commits with it.
-- p_reauth carries the signature result and only the claims checked here, with the nonce hashed.
-- The Shell verifies the JWS signature against MAS's JWKS; every fact is checked here.
-- Time is read only after the last lock is held (the principal, the request, the nonce): a call
-- queued behind another transaction never validates a nonce, auth_time or exp that expired while
-- it waited. The fence reads its own time once, for requested_at and completes_by alike.
create function atum.account_deletion_request(p_issuer text, p_subject text, p_client text, p_key text,
  p_digest text, p_status_token_hash text, p_apple_code boolean, p_reauth jsonb, p_bearer_hash text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare who record; r atum_private.account_deletion_requests; n atum_private.account_deletion_reauth_nonces;
  c jsonb; v_checked timestamptz; v_fenced timestamptz; v_epoch numeric; v_auth numeric; v_exp numeric; b jsonb;
begin
  if p_client is null or length(p_client) not between 1 and 1024
    or p_key is null or p_key !~ '^[A-Za-z0-9_-]{1,100}$'
    or p_digest is null or p_digest !~ '^[a-f0-9]{64}$'
    or p_status_token_hash is null or p_status_token_hash !~ '^[a-f0-9]{64}$'
    or p_bearer_hash is null or p_bearer_hash !~ '^[a-f0-9]{64}$'
    or p_apple_code is null or jsonb_typeof(p_reauth) is distinct from 'object'
    or coalesce(p_reauth->>'signature','') not in ('valid','invalid','unavailable') then
    raise exception 'matrix_invalid' using errcode='22023';
  end if;
  select * into who from atum_private.account_deletion_principal(p_issuer,p_subject);

  -- 1 and 2: the request is the only place a key is kept, so a refused attempt leaves none.
  select * into r from atum_private.account_deletion_requests where principal=who.principal for update;
  if found then
    if r.idempotency_key<>p_key then
      return jsonb_build_object('outcome','already_requested','requestId',r.id);
    end if;
    if r.body_digest<>p_digest then return jsonb_build_object('outcome','request_conflict'); end if;
    -- A replay issues a new status token whose hash replaces the old one (section 3.4).
    update atum_private.account_deletion_requests set status_token_hash=p_status_token_hash where id=r.id;
    return jsonb_build_object('outcome','replayed','requestId',r.id,
      'completesBy',atum_private.account_deletion_ms(r.completes_by),
      'masSubject',r.mas_subject,'lockConfirmed',r.mas_lock_confirmed_at is not null);
  end if;
  if who.state<>'active' then raise exception 'matrix_denied' using errcode='42501'; end if;

  -- 3: the reauthentication. 'unavailable' (JWKS unreachable) changes nothing: 503.
  if p_reauth->>'signature'='unavailable' then return jsonb_build_object('outcome','deletion_unavailable'); end if;
  c:=p_reauth->'claims';
  if p_reauth->>'signature'<>'valid' or jsonb_typeof(c) is distinct from 'object'
    or jsonb_typeof(c->'sub') is distinct from 'string' then
    return jsonb_build_object('outcome','reauth_required');
  end if;
  if c->>'sub'<>p_subject then return jsonb_build_object('outcome','reauth_subject_mismatch'); end if;
  if jsonb_typeof(c->'iss') is distinct from 'string' or c->>'iss'<>p_issuer
    or (c->'aud'=to_jsonb(p_client) or c->'aud'=jsonb_build_array(p_client)) is not true
    or (c ? 'azp' and c->'azp' is distinct from to_jsonb(p_client))
    or jsonb_typeof(c->'nonce_hash') is distinct from 'string' or c->>'nonce_hash' !~ '^[a-f0-9]{64}$'
    or jsonb_typeof(c->'auth_time') is distinct from 'number' or jsonb_typeof(c->'exp') is distinct from 'number' then
    return jsonb_build_object('outcome','reauth_required');
  end if;
  select * into n from atum_private.account_deletion_reauth_nonces
    where nonce_hash=c->>'nonce_hash'
      and principal=who.principal and issuer=p_issuer and subject=p_subject and client_id=p_client
    for update;
  -- Take every owned workspace lock before checking membership. If admission
  -- won one of these locks, the following statement sees the committed join.
  perform 1 from atum_private.company_workspaces
    where owner=who.principal and retired_at is null order by principal for update;
  -- Validate after all locks, so a wait cannot make an expired proof acceptable.
  v_checked:=clock_timestamp();
  v_epoch:=floor(extract(epoch from v_checked)); v_auth:=(c->>'auth_time')::numeric; v_exp:=(c->>'exp')::numeric;
  if n.nonce_hash is null or n.consumed_at is not null
    or v_checked>=n.expires_at
    or v_auth<>trunc(v_auth) or v_exp<>trunc(v_exp)
    or v_auth<=floor(extract(epoch from n.created_at))
    or v_auth<v_epoch-300 or v_auth>v_epoch+5
    or v_exp<=v_epoch then
    return jsonb_build_object('outcome','reauth_required');
  end if;
  update atum_private.account_deletion_reauth_nonces set consumed_at=v_checked where nonce_hash=n.nonce_hash;

  b:=atum_private.account_deletion_blockers(who.principal);
  if jsonb_array_length(b)>0 then return jsonb_build_object('outcome','deletion_blocked','blockers',b); end if;

  -- The fence: the principal becomes 'deleting', and the request and its steps are written,
  -- in this one transaction, before the Shell answers 202.
  -- The acceptance time: one read, so completes_by is exactly requested_at + 30 days.
  v_fenced:=clock_timestamp();
  insert into atum_private.account_deletion_requests(principal,idempotency_key,body_digest,status_token_hash,recovery_bearer_hash,mas_subject,
      requested_at,completes_by,apple_code_presented)
    values(who.principal,p_key,p_digest,p_status_token_hash,p_bearer_hash,p_subject,v_fenced,v_fenced+interval '720 hours',p_apple_code)
    returning * into r;
  -- The 0132 resolver and 0160 Drive ingress both re-read principal state.
  -- Existing 0500 triggers revoke issued Drive mounts on this transition.
  update atum.principals set state='deleting' where id=who.principal;
  insert into atum_private.account_deletion_steps(request,system,ordinal)
    select r.id,s,o from unnest(array['turns_and_cloud','apps_and_agents','drive','knowledge','storage',
      'commerce','apple_and_google','matrix','telemetry','principal']) with ordinality as t(s,o);
  insert into atum_private.account_deletion_events(request,event,to_state) values(r.id,'fenced','fenced');
  return jsonb_build_object('outcome','accepted','requestId',r.id,
    'completesBy',atum_private.account_deletion_ms(r.completes_by),'masSubject',r.mas_subject,'lockConfirmed',false);
end $$;

-- MAS has disabled the original domain bearer. It is now usable solely to
-- recover this receipt, with the original exact body, until the deadline.
create function atum.account_deletion_recover(p_bearer_hash text, p_key text, p_digest text, p_status_token_hash text)
returns jsonb language sql security definer set search_path=pg_catalog,pg_temp as $$
  update atum_private.account_deletion_requests r set status_token_hash=p_status_token_hash
    where r.recovery_bearer_hash=p_bearer_hash and r.idempotency_key=p_key and r.body_digest=p_digest
      and clock_timestamp()<r.completes_by
    returning jsonb_build_object('outcome','replayed','requestId',r.id,
      'completesBy',atum_private.account_deletion_ms(r.completes_by),
      'masSubject',r.mas_subject,'lockConfirmed',r.mas_lock_confirmed_at is not null)
$$;

create function atum.account_deletion_confirm_lock(p_request uuid, p_status_token_hash text) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if p_status_token_hash is null or p_status_token_hash !~ '^[a-f0-9]{64}$' then
    raise exception 'matrix_invalid' using errcode='22023';
  end if;
  update atum_private.account_deletion_requests
    set state='in_progress',mas_lock_confirmed_at=clock_timestamp(),mas_subject=null,status_token_hash=p_status_token_hash
    where id=p_request and state='fenced';
  if found then
    insert into atum_private.account_deletion_events(request,event,from_state,to_state)
      values(p_request,'mas_lock_confirmed','fenced','in_progress');
    return true;
  end if;
  -- Another concurrent POST may have finished fencing while this one
  -- waited. Publish this response's token at the end of its own wait.
  update atum_private.account_deletion_requests set status_token_hash=p_status_token_hash
    where id=p_request and mas_lock_confirmed_at is not null;
  return found;
end $$;

-- The public progress read. Null for an unknown request; the Shell compares the token hash in
-- constant time and answers 404 for either case.
create function atum.account_deletion_progress(p_request uuid) returns jsonb
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object('tokenHash',r.status_token_hash,
    'state',case when r.state='completed' then 'completed' else 'in_progress' end,
    'completesBy',atum_private.account_deletion_ms(r.completes_by),
    'steps',(select jsonb_agg(jsonb_build_object('system',s.system,'state',s.state) order by s.ordinal)
      from atum_private.account_deletion_steps s where s.request=r.id))
  from atum_private.account_deletion_requests r where r.id=p_request
$$;

-- Queue discovery for the trusted database operator. D2 and D3 own step
-- attestations and completion after actual erasure has been verified.
create function atum_private.account_deletion_operator_queue() returns table(
  request uuid, principal uuid, state text, requested_at timestamptz, completes_by timestamptz,
  mas_lock_confirmed boolean, steps jsonb)
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select r.id,r.principal,r.state,r.requested_at,r.completes_by,r.mas_lock_confirmed_at is not null,
    (select jsonb_object_agg(s.system,s.state) from atum_private.account_deletion_steps s where s.request=r.id)
  from atum_private.account_deletion_requests r where r.state<>'completed' order by r.completes_by,r.id
$$;

revoke all on function atum_private.account_deletion_principal_guard(),
  atum_private.account_deletion_company_admission_guard(), atum_private.account_deletion_company_owner_guard(),
  atum_private.account_deletion_ms(timestamptz), atum_private.account_deletion_blockers(uuid),
  atum_private.account_deletion_protons(uuid), atum_private.account_deletion_principal(text,text),
  atum_private.account_deletion_operator_queue()
  from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;
revoke all on function atum.account_deletion_status(text,text,text,text),
  atum.account_deletion_request(text,text,text,text,text,text,boolean,jsonb,text),
  atum.account_deletion_recover(text,text,text,text), atum.account_deletion_confirm_lock(uuid,text),
  atum.account_deletion_progress(uuid) from public, anon, authenticated, ledger_service, atum_drive_ingress;
grant execute on function atum.account_deletion_status(text,text,text,text),
  atum.account_deletion_request(text,text,text,text,text,text,boolean,jsonb,text),
  atum.account_deletion_recover(text,text,text,text), atum.account_deletion_confirm_lock(uuid,text),
  atum.account_deletion_progress(uuid) to service_role;

commit;
