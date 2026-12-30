-- Account deletion D2 follow-up: ordinary private CoS purge for an accepted
-- deletion, without early-purge approvals.
--
-- 0572/0573 admit only approved erasure intents on the held lineage and 0575
-- returns no ordinary due controller work there. The owner closed early purge
-- for 1.0 (2026-12-01), so account_deletion_cos_approvals stays empty and the
-- departing member's pair never became claimable. 0395 also fixes the pair's
-- hold at retirement + 30 days while 0561 fixes the deletion deadline at
-- acceptance + 30 days; retirement always follows acceptance, so the ordinary
-- hold alone can never finish inside the contract.
--
-- This migration adds one scheduled path. A retired pair captured in an
-- accepted, MAS-confirmed request becomes due at
--   greatest(retired_at, least(purge_at, completes_by - 14 days)).
-- The 14-day margin covers the existing worker after it starts: the 8-day
-- expected backup expiry (0572 local_cleanup), the 24-hour storage settle and
-- reverify, the 1-6 hour backup inventory retries, controller purge and S10,
-- plus the runbook's 48-hour near-deadline escalation window and one failed
-- backup cycle. The pair keeps its retirement date and original 30-day hold
-- (purge_at). The purge receipt records the scheduling request separately
-- from an early-purge approval. account_deletion_cos_approvals and
-- account_deletion_operator_authorize_cos are unchanged and stay unused.
-- Retired pairs outside an accepted deletion keep their existing behavior on
-- both lineages.
begin;
set local lock_timeout='10s';

do $$ begin
  if to_regclass('atum_private.account_deletion_cos_approvals') is null
    or to_regprocedure('atum_private.account_deletion_cos_request(uuid,uuid)') is null
    or not exists(select 1 from pg_attribute where attrelid='atum_private.company_private_cos_purge_receipts'::regclass
      and attname='account_deletion_request' and not attisdropped)
    or not exists(select 1 from pg_constraint where conrelid='atum_private.company_private_cos_purge_receipts'::regclass
      and conname='company_private_cos_purge_due_or_approved') then
    raise exception '0586 requires the 0573 approval gate and the 0575 controller closeout';
  end if;
end $$;

-- One definition of the bound, used by SQL gates, the operator read and tests.
create function atum_private.account_deletion_cos_verification_margin() returns interval
language sql immutable set search_path=pg_catalog,pg_temp as $$ select interval '14 days' $$;

create function atum_private.account_deletion_cos_due_at(
  p_retired_at timestamptz,p_purge_at timestamptz,p_completes_by timestamptz) returns timestamptz
language sql immutable strict set search_path=pg_catalog,pg_temp as $$
  select greatest(p_retired_at,
    least(p_purge_at,p_completes_by-atum_private.account_deletion_cos_verification_margin()))
$$;

-- Mirrors 0573's account_deletion_cos_request fence (accepted request, MAS lock,
-- deleting human) and adds the acceptance-time scope and the bounded due time.
-- No approval row is read or written. The basis does not fence the pair state:
-- the 0395 purge core marks the pair 'purged' before it writes the receipt, so
-- the receipt reads the basis after the pair has left 'retired'. The due gate in
-- that same function has already required 'retired' under the pair row lock.
create function atum_private.account_deletion_cos_schedule_basis(p_pair uuid,p_member uuid) returns uuid
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select r.id from atum_private.company_private_cos_pairs cp
  join atum_private.account_deletion_requests r on r.principal=cp.member
  join atum_private.account_deletion_scopes s on s.request=r.id
  join atum.principals p on p.id=r.principal
  where cp.membership_incarnation=p_pair and cp.member=p_member
    and cp.membership_incarnation=any(s.private_pairs)
    and p.kind='human' and p.state='deleting'
    and r.state='in_progress' and r.mas_lock_confirmed_at is not null
    and atum_private.account_deletion_cos_due_at(cp.retired_at,cp.purge_at,r.completes_by)<=clock_timestamp()
$$;

-- Discovery, authorization and the due gate admit only a retired pair.
create function atum_private.account_deletion_cos_scheduled_request(p_pair uuid,p_member uuid) returns uuid
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select atum_private.account_deletion_cos_schedule_basis(cp.membership_incarnation,cp.member)
  from atum_private.company_private_cos_pairs cp
  where cp.membership_incarnation=p_pair and cp.member=p_member and cp.state='retired'
$$;

alter table atum_private.company_private_cos_purge_receipts
  add column account_deletion_scheduled_request uuid references atum_private.account_deletion_requests(id),
  drop constraint company_private_cos_purge_due_or_approved,
  add constraint company_private_cos_purge_due_approved_or_scheduled
    check(purged_at>=purge_at or account_deletion_request is not null or account_deletion_scheduled_request is not null),
  add constraint company_private_cos_purge_one_early_basis
    check(account_deletion_request is null or account_deletion_scheduled_request is null);

-- Extend the three 0573/0575 predicates on both lineages. Each marker must occur
-- exactly once; the original binding, isolation and verified-erasure checks stay.
do $schedule$
declare body text; marker text; replacement text;
  approved constant text:='atum_private.account_deletion_cos_request(p.membership_incarnation,p.member)';
  scheduled constant text:='atum_private.account_deletion_cos_scheduled_request(p.membership_incarnation,p.member)';
  -- The receipt is written after the pair is marked purged; see schedule_basis.
  scheduled_basis constant text:='atum_private.account_deletion_cos_schedule_basis(p.membership_incarnation,p.member)';
begin
  -- 0573 authorizer: held `or A is null`; fresh `or (p.purge_at>now and A is null)`.
  body:=pg_get_functiondef('atum_private.company_private_cos_erasure_authorize_one(uuid)'::regprocedure);
  marker:=approved||' is null';
  if length(body)-length(replace(body,marker,''))<>length(marker) then
    raise exception '0586 private CoS authorizer predecessor drift';
  end if;
  execute replace(body,marker,'('||approved||' is null and '||scheduled||' is null)');

  -- 0575 controller work discovery: held `(A is not null)`; fresh `(due or A is not null)`.
  body:=pg_get_functiondef('atum.company_private_cos_work(uuid,text,uuid)'::regprocedure);
  marker:=approved||' is not null) and j.controller=p_controller';
  if length(body)-length(replace(body,marker,''))<>length(marker) then
    raise exception '0586 CoS work predecessor drift';
  end if;
  execute replace(body,marker,approved||' is not null or '||scheduled||' is not null) and j.controller=p_controller');

  -- 0575 purge core: due check and receipt basis.
  body:=pg_get_functiondef('atum_private.company_private_cos_controller_pre_0404(uuid,text,uuid,text,jsonb)'::regprocedure);
  marker:=approved||' is null)';
  if length(body)-length(replace(body,marker,''))<>length(marker) then
    raise exception '0586 CoS purge predecessor drift';
  end if;
  body:=replace(body,marker,approved||' is null and '||scheduled||' is null)');
  marker:='erase_epoch,retired_at,purge_at,purged_at,controller,account_deletion_request)';
  if length(body)-length(replace(body,marker,''))<>length(marker) then
    raise exception '0586 CoS receipt columns drift';
  end if;
  body:=replace(body,marker,
    'erase_epoch,retired_at,purge_at,purged_at,controller,account_deletion_request,account_deletion_scheduled_request)');
  marker:='then '||approved||' end);';
  if length(body)-length(replace(body,marker,''))<>length(marker) then
    raise exception '0586 CoS receipt values drift';
  end if;
  execute replace(body,marker,'then '||approved||' end,
 case when p.purge_at>clock_timestamp() and '||approved||' is null
   then '||scheduled_basis||' end);');

  -- 0573 S10 closeout accepts the receipt scheduled by this same request.
  body:=pg_get_functiondef('atum_private.account_deletion_erase_principal(uuid,uuid,text)'::regprocedure);
  marker:='or pr.account_deletion_request=p_request)';
  if length(body)-length(replace(body,marker,''))<>length(marker) then
    raise exception '0586 S10 CoS receipt predecessor drift';
  end if;
  execute replace(body,marker,
    'or pr.account_deletion_request=p_request or pr.account_deletion_scheduled_request=p_request)');
end $schedule$;

-- Deadline signals for the queue monitor. Each input the schedule depends on
-- has its own deadline, so a missed step cannot silently use up the 14-day
-- margin before the backup check would notice:
--   mas_confirmation   the request is not MAS-confirmed by completes_by - margin;
--   retirement         the pair is not retired by completes_by - margin
--                      (either one keeps the pair from ever becoming due);
--   local_cleanup      no controller local cleanup within 1 day of due_at, so
--                      the 8-day backup expiry has not started;
--   backup_verification the worker's own backup_health='overdue';
--   purge_confirmation the pair is not purged by verify_by
--                      (completes_by - margin/2 = 7 days), leaving time for S10.
-- A purged pair raises nothing. Pure, so the gates are testable with literals.
create function atum_private.account_deletion_cos_overdue(
  p_completes_by timestamptz,p_confirmed_at timestamptz,p_retired_at timestamptz,p_purge_at timestamptz,
  p_local_cleanup_at timestamptz,p_backup_health text,p_purged_at timestamptz,p_at timestamptz) returns text[]
language sql immutable set search_path=pg_catalog,pg_temp as $$
  select case when p_purged_at is not null then '{}'::text[] else array_remove(array[
    case when p_confirmed_at is null and p_at>=p_completes_by-x.m then 'mas_confirmation' end,
    case when p_retired_at is null and p_at>=p_completes_by-x.m then 'retirement' end,
    case when p_local_cleanup_at is null and p_at>=atum_private.account_deletion_cos_due_at(
      p_retired_at,p_purge_at,p_completes_by)+interval '1 day' then 'local_cleanup' end,
    case when p_backup_health is not distinct from 'overdue' then 'backup_verification' end,
    case when p_at>=p_completes_by-x.m/2 then 'purge_confirmation' end],null) end
  from (select atum_private.account_deletion_cos_verification_margin() m) x
$$;

-- Operator read for the queue monitor: each captured pair, its hold, the
-- bounded due time, verify_by and the overdue signals above. Alert on any
-- non-empty `overdue`.
create function atum_private.account_deletion_operator_cos_schedule(p_request uuid)
returns table(pair uuid,state text,retired_at timestamptz,hold_until timestamptz,
  due_at timestamptz,verify_by timestamptz,purged_at timestamptz,
  local_cleanup_at timestamptz,backup_health text,overdue text[])
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select cp.membership_incarnation,cp.state,cp.retired_at,cp.purge_at,
    atum_private.account_deletion_cos_due_at(cp.retired_at,cp.purge_at,r.completes_by),
    r.completes_by-atum_private.account_deletion_cos_verification_margin()/2,
    cp.purged_at,i.local_cleanup_at,i.backup_health,
    atum_private.account_deletion_cos_overdue(r.completes_by,r.mas_lock_confirmed_at,cp.retired_at,cp.purge_at,
      i.local_cleanup_at,i.backup_health,cp.purged_at,clock_timestamp())
  from atum_private.account_deletion_requests r
  join atum_private.account_deletion_scopes s on s.request=r.id
  join atum_private.company_private_cos_pairs cp on cp.membership_incarnation=any(s.private_pairs)
  left join atum_private.company_private_cos_erasure_intents i on i.membership_incarnation=cp.membership_incarnation
  where r.id=p_request
  order by cp.membership_incarnation
$$;

revoke all on function atum_private.account_deletion_cos_verification_margin(),
  atum_private.account_deletion_cos_due_at(timestamptz,timestamptz,timestamptz),
  atum_private.account_deletion_cos_schedule_basis(uuid,uuid),
  atum_private.account_deletion_cos_scheduled_request(uuid,uuid),
  atum_private.account_deletion_cos_overdue(timestamptz,timestamptz,timestamptz,timestamptz,timestamptz,text,timestamptz,timestamptz),
  atum_private.account_deletion_operator_cos_schedule(uuid)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum_private.account_deletion_operator_cos_schedule(uuid) to account_deletion_operator;
commit;
