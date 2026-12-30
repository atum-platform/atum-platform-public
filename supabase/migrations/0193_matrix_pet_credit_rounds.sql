-- 0193: a paid hatch credit can always be designed with.
--
-- Defect (live since 0171): atum.matrix_pet_draft_reserve applied the free subsidy's
-- switch, its 3-rounds-per-person-per-UTC-day limit and its platform-wide daily_limit to
-- everyone.  A person who had paid for a hatch credit (pet/hatch-first or pet/hatch) could
-- therefore not draft at all while the subsidy was disabled or the day's global cap was
-- spent: charged for something we could not deliver.
--
-- Change:
-- 1. The Shell, which already asks the Store for fresh signed projections (the same signed
--    Store request matrix_pet_access relies on for p_assets), passes the person's usable
--    hatch credit to atum.matrix_pet_rounds_left(p_owner, p_credit) whenever it reads the
--    pet catalog.  The Store reads that credit in one query (one snapshot, no lock):
--    settled, completed, unreversed purchase; active entitlement; consumed_at null; no
--    completed publication.  This records the proof (atum_private.matrix_pet_hatch_credits)
--    for 30 minutes; a fresh projection without the credit withdraws it at once.  The
--    desktop reads the catalog when the pet panel opens and after every draft, so a person
--    who is drafting keeps the proof fresh.
-- 2. atum.matrix_pet_draft_reserve (same signature, so the gateway is unchanged) still
--    tries the free subsidy first, exactly as before and under the same 'pet-subsidy-day'
--    lock.  Only when no free round is available does it fund the new round from a freshly
--    proven credit, outside the free per-person and global caps and whatever the subsidy
--    switch says.  Credit rounds never count against the free caps.
-- 3. Each credit has a lifetime budget of credit_round_budget rounds (10), counted from the
--    rounds that carry its credit_entitlement_id, whatever day they were drafted on.  A
--    credit is consumed only when a pet is published (Marketplace finishPetPublication), so
--    without this budget a holder who never published would draft without limit.  A credit
--    consumed or reversed after a proof can at most spend the rest of its budget within
--    the proof's 30 minutes.  calls <= 2 per round and the reserved ceiling still apply.
-- 4. atum.matrix_pet_rounds_left(p_owner) keeps its integer contract for the deployed
--    Shell and now counts free rounds only.  The new two-argument form reports free and
--    credit rounds separately, from the same helpers reserve uses, so the two agree.
--
-- No money moves: drafts are platform-paid and nothing here touches a wallet.
-- Merge order: 0190 and 0191 are the Store's (operator refunds #459, desktop checkout
-- retirement #463) and 0192 is the assistant name rules; this migration is applied after
-- them.  The guard below refuses to run over a reserve or rounds_left that is not 0171's /
-- 0189's body, so a lane that changes either below 0193 must rebase onto it.
begin;
set local lock_timeout = '5s';
do $$
begin
  if md5((select prosrc from pg_proc where oid = to_regprocedure('atum.matrix_pet_draft_reserve(uuid,uuid,bigint)')))
      is distinct from '89e4251b814353ef57ddd419c1b7fc39'
    or md5((select prosrc from pg_proc where oid = to_regprocedure('atum.matrix_pet_rounds_left(uuid)')))
      is distinct from '4e0060f39f53bf1ceb2a86f647ee02ea' then
    raise exception '0193 refused: matrix_pet_draft_reserve / matrix_pet_rounds_left are not 0171''s / 0189''s bodies';
  end if;
end $$;

alter table atum_private.matrix_pet_subsidy_policy
  add column credit_round_budget integer not null default 10 check (credit_round_budget between 1 and 100);

-- One row per hatch credit ever proven.  proven_at is the last fresh Store projection that
-- showed it usable for this owner, null once a fresh projection no longer does.  A credit id
-- is bound to the first owner it was proven for.
create table atum_private.matrix_pet_hatch_credits (
  credit_entitlement_id uuid primary key,
  owner uuid not null references atum.principals(id),
  item_id text not null check (item_id in ('pet/hatch-first','pet/hatch')),
  proven_at timestamptz,
  first_proven_at timestamptz not null default now()
);
create index matrix_pet_hatch_credits_owner on atum_private.matrix_pet_hatch_credits(owner,proven_at desc);
alter table atum_private.matrix_pet_hatch_credits enable row level security;
revoke all on atum_private.matrix_pet_hatch_credits from public,anon,authenticated,service_role,ledger_service;

-- A round funded by a credit names it; free rounds keep null.
alter table atum_private.matrix_pet_draft_rounds
  add column credit_entitlement_id uuid references atum_private.matrix_pet_hatch_credits(credit_entitlement_id);
create index matrix_pet_draft_credit on atum_private.matrix_pet_draft_rounds(credit_entitlement_id)
  where credit_entitlement_id is not null;

-- Free rounds left today: 0171's caps, counting free rounds only.  Shared by reserve and
-- both rounds_left forms so they cannot disagree.
create function atum_private.matrix_pet_free_rounds_left(p_owner uuid) returns integer
language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare
  policy atum_private.matrix_pet_subsidy_policy;
  today timestamptz:=date_trunc('day',now() at time zone 'UTC') at time zone 'UTC';
  personal integer;
  everyone integer;
begin
  select * into policy from atum_private.matrix_pet_subsidy_policy where singleton;
  if not found or not policy.enabled then return 0; end if;
  select count(*)::integer into personal from atum_private.matrix_pet_draft_rounds
    where owner=p_owner and created_at>=today and credit_entitlement_id is null;
  select count(*)::integer into everyone from atum_private.matrix_pet_draft_rounds
    where created_at>=today and credit_entitlement_id is null;
  return greatest(0,least(3-personal,policy.daily_limit-everyone));
end $$;

-- The owner's credit proven within the last 30 minutes, if any.
create function atum_private.matrix_pet_open_credit(p_owner uuid) returns uuid
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select h.credit_entitlement_id from atum_private.matrix_pet_hatch_credits h
    where h.owner=p_owner and h.proven_at>now()-interval '30 minutes'
    order by h.proven_at desc limit 1 $$;

-- What is left of a credit's lifetime budget (0 for no credit).
create function atum_private.matrix_pet_credit_rounds_left(p_credit uuid) returns integer
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select case when p_credit is null then 0 else greatest(0,
    (select credit_round_budget from atum_private.matrix_pet_subsidy_policy where singleton)
    -(select count(*)::integer from atum_private.matrix_pet_draft_rounds where credit_entitlement_id=p_credit)) end $$;

create or replace function atum.matrix_pet_draft_reserve(p_owner uuid,p_operation uuid,p_ceiling bigint) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.matrix_pet_draft_rounds; c uuid; credit uuid; enabled boolean;
begin
  perform atum_private.matrix_pet_owner(p_owner);
  if p_operation is null or p_ceiling is null or p_ceiling not between 1 and 10000000000 then raise exception 'matrix_invalid'; end if;
  -- One lock order for every reserve: the subsidy day, the round, then the credit.
  perform pg_advisory_xact_lock(hashtextextended('pet-subsidy-day',170));
  select coalesce((select p.enabled from atum_private.matrix_pet_subsidy_policy p where p.singleton),false) into enabled;
  select * into r from atum_private.matrix_pet_draft_rounds where operation=p_operation for update;
  if not found then
    if atum_private.matrix_pet_free_rounds_left(p_owner)>0 then
      insert into atum_private.matrix_pet_draft_rounds(operation,owner) values(p_operation,p_owner) returning * into r;
    else
      credit:=atum_private.matrix_pet_open_credit(p_owner);
      if credit is not null then
        -- Re-read under the row lock: a fresh projection may have just withdrawn it.
        perform 1 from atum_private.matrix_pet_hatch_credits
          where credit_entitlement_id=credit and owner=p_owner and proven_at>now()-interval '30 minutes' for update;
        if not found then credit:=null; end if;
      end if;
      if credit is not null and atum_private.matrix_pet_credit_rounds_left(credit)>0 then
        insert into atum_private.matrix_pet_draft_rounds(operation,owner,credit_entitlement_id)
          values(p_operation,p_owner,credit) returning * into r;
      elsif not enabled then raise exception 'pet_unavailable' using errcode='42501';
      else raise exception 'pet_daily_limit' using errcode='PT429';
      end if;
    end if;
  elsif r.credit_entitlement_id is null and not enabled then
    -- A free round stops with the subsidy, as before; a credit round does not.
    raise exception 'pet_unavailable' using errcode='42501';
  end if;
  if r.owner<>p_owner or r.expires_at<=now() or r.calls>=2 or r.reserved+p_ceiling>20000000000 then
    raise exception 'pet_draft_denied' using errcode='42501'; end if;
  update atum_private.matrix_pet_draft_rounds set calls=calls+1,reserved=reserved+p_ceiling where operation=p_operation;
  insert into atum_private.matrix_pet_draft_calls(operation,ceiling) values(p_operation,p_ceiling) returning reservation into c;
  return jsonb_build_object('reservation',c,'expiresAt',r.expires_at);
end $$;

-- The deployed Shell's contract: an integer, free rounds only.
create or replace function atum.matrix_pet_rounds_left(p_owner uuid) returns integer
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  perform atum_private.matrix_pet_owner(p_owner);
  return atum_private.matrix_pet_free_rounds_left(p_owner);
end $$;

-- p_credit is the Shell's fresh signed Store projection, {"credit": null} or
-- {"credit": {"entitlementId": <uuid>, "itemId": "pet/hatch-first"|"pet/hatch"}}.
-- SQL null means the Store could not be asked: nothing is recorded or withdrawn and the
-- answer uses the proof already on file.
create function atum.matrix_pet_rounds_left(p_owner uuid,p_credit jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare proof jsonb; id uuid; credit uuid;
begin
  perform atum_private.matrix_pet_owner(p_owner);
  if p_credit is not null then
    if jsonb_typeof(p_credit)<>'object'
      or (select array_agg(k order by k collate "C") from jsonb_object_keys(p_credit) k) is distinct from array['credit'] then
      raise exception 'matrix_invalid'; end if;
    proof:=p_credit->'credit';
    if jsonb_typeof(proof)='object' then
      if (select array_agg(k order by k collate "C") from jsonb_object_keys(proof) k) is distinct from array['entitlementId','itemId']
        or jsonb_typeof(proof->'entitlementId') is distinct from 'string'
        or coalesce(proof->>'entitlementId','')!~*'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
        or coalesce(proof->>'itemId','') not in ('pet/hatch-first','pet/hatch') then
        raise exception 'matrix_invalid'; end if;
      id:=(proof->>'entitlementId')::uuid;
    elsif jsonb_typeof(proof)<>'null' then raise exception 'matrix_invalid';
    end if;
    perform pg_advisory_xact_lock(hashtextextended('pet-credit-owner:'||p_owner::text,193));
    if id is not null then
      insert into atum_private.matrix_pet_hatch_credits(credit_entitlement_id,owner,item_id,proven_at)
        values(id,p_owner,proof->>'itemId',now())
        on conflict(credit_entitlement_id) do update set proven_at=now()
          where atum_private.matrix_pet_hatch_credits.owner=excluded.owner
            and atum_private.matrix_pet_hatch_credits.item_id=excluded.item_id;
      -- Another person's credit, or the same id under another item, is never a proof here.
      -- It is not an error either: this person simply has no usable credit on file.
      if not found then id:=null; end if;
    end if;
    update atum_private.matrix_pet_hatch_credits set proven_at=null
      where owner=p_owner and proven_at is not null and credit_entitlement_id is distinct from id;
  end if;
  credit:=atum_private.matrix_pet_open_credit(p_owner);
  return jsonb_build_object('free',atum_private.matrix_pet_free_rounds_left(p_owner),
    'credit',atum_private.matrix_pet_credit_rounds_left(credit),'creditEntitlementId',credit);
end $$;

revoke all on function atum_private.matrix_pet_free_rounds_left(uuid),atum_private.matrix_pet_open_credit(uuid),
  atum_private.matrix_pet_credit_rounds_left(uuid) from public,anon,authenticated,service_role,ledger_service;
-- create or replace keeps 0171's and 0189's grants; restate them so the boundary is explicit.
revoke all on function atum.matrix_pet_draft_reserve(uuid,uuid,bigint),atum.matrix_pet_rounds_left(uuid),
  atum.matrix_pet_rounds_left(uuid,jsonb) from public,anon,authenticated;
grant execute on function atum.matrix_pet_draft_reserve(uuid,uuid,bigint) to service_role,ledger_service;
grant execute on function atum.matrix_pet_rounds_left(uuid),atum.matrix_pet_rounds_left(uuid,jsonb) to service_role;

commit;
