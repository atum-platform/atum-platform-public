-- 0238: F1 hardening, platform half (reliability program R5) and the R3 billing credit.
--
-- Plan of record: atum-app docs/plans/2026-10-17-reliability-first-program.md, R5 "F1 hardening"
-- (stability hysteresis, a real off switch, entitlement lapse, destination-null deletion of a busy
-- term, the server watchdog of rule 5) and R3's "Billing" line.  Production is at 0235 on
-- 2026-10-17 (0231/0232 held; 0236 = R7 cloud health and 0237 = R3 requeue are separate open
-- PRs and are reserved, not required).  Every body this migration replaces is production's
-- exactly (md5 pinned below, read from production on 2026-10-17), and every function it does not
-- name is untouched.
--
-- (a) Stability hysteresis.  0224 made a destination "stable" the moment it was "eligible" (a lease
--     attempt in the last 60 s), so a higher-ranked Mac that woke for one DarkWake attempt was
--     desired at once and the idle holder was told to yield; the mini and the MacBook on battery bounced
--     one agent's lease about 50 times in a night.  A destination now has to be eligible CONTINUOUSLY for
--     dwell_minutes (5) before it outranks a healthy holder: matrix_lease_attempts.eligible_since is the
--     start of the destination's current streak of ELIGIBLE attempts (each within the 60 s eligibility window of
--     the one before; a trigger keeps it, so no lease path changes).  An attempt that finds its destination
--     ineligible (a watchdog hold, an entitlement lapse, consent, a runtime revision) ends the streak
--     (eligible_since is null until the next eligible attempt), so a destination that was held out comes back
--     with no dwell credit for the time it was out.  matrix_execution_desired skips a candidate that has not
--     dwelled while the holder is healthy.
--     It never delays an agent that has no healthy holder: a Mac that wakes to an agent nobody serves takes it on
--     its first attempt.  A busy holder was never preempted (the gate returns for it before it acts on who is
--     desired) and still is not.  dwell_minutes = 0 restores the old behaviour without a rollback.
--     A second cause of the same flapping is fixed with it: the inventory called a completed turn that was never
--     published "busy" whatever its outcome, while matrix_cloud_holder_busy (0168) does not count a turn with
--     nothing left to publish (failed, stopped, uncertain).  After any such turn an idle first-ranked cloud holder
--     therefore looked busy for up to 30 minutes, was not desired, and was told to yield to a lower-ranked Mac.
--     The inventory now asks the holder predicate's question.
-- (b) A real off switch.  atum.matrix_execution_policy_off(owner, agent, {requestId, expectedRevision})
--     deletes the agent's saved policy and returns it to the legacy 'local' answering path (idempotent by
--     request, fenced by revision, refused with queue_busy while a cloud turn is in flight, exactly as the
--     legacy cloud-to-local switch is).  "In flight" means a LIVE cloud term's turn: a busy cloud holder, or a
--     queue item taken under the cloud term that holds the agent now.  A 'taken' row left behind by a term that
--     is gone (a watchdog stop, a lost lease, a crash) is not in flight (nothing can commit it); the
--     controller abandons it through the ordinary stale list if cloud is ever enabled again.  The legacy atum.matrix_agent_set_answering_mode still refuses a
--     policy-backed agent (upgrade_required): there is one writer at a time.  And answering_mode is no
--     longer forced to 'cloud' by every policy write: it follows the policy, 'cloud' while the cloud
--     destination is enabled (the legacy cloud entry points must stay open for a fallback), 'local' once
--     the owner has turned cloud off.  A flip to 'local' waits for a busy cloud turn and is completed by the
--     next lease attempt (matrix_policy_answering_sync).  In production all five policies have cloud enabled,
--     so nothing flips when this applies.
-- (c) Entitlement lapse.  When cloud is an agent's FIRST enabled destination, the agent has a live cloud
--     enrollment and the owner's access has lapsed (trial_expired or paid_lapsed), the agent was silently
--     routed to the next eligible Mac.  It is now held for the remedy instead: the Macs are not eligible
--     (status: degraded / entitlement_required), the Mac's lease answer is {held:false, reason:
--     entitlement_required} and the cloud controller's is the specific reason it already understands
--     (trial_expired / paid_lapsed).  An owner who never had cloud (no_offer, trial_not_accepted) or whose
--     agent is not cloud-first is not held.  A busy holder keeps its term, as everywhere.
-- (d) Destination-null deletion of a busy term: already fixed by 0235 (the gate checks busy before it deletes;
--     status is a read).  Nothing is changed here; supabase/tests/0238 proves it again for the Mac-holder case.
-- (e) Server watchdog (plan rule 5).  atum.cloud_watchdog_run() is called every minute by pg_cron (installed in
--     production; the same mechanism as atum-cloud-admission-expiry).  For an agent with a saved policy whose
--     CLOUD holder has held its term for at least stall_minutes (3) it stops the term and holds that
--     destination out of contention for hold_minutes (10) when
--       queued_untaken   the holder is idle and an owner message has been takeable, untaken, for stall_minutes.
--                        Takeable is counted from the LATEST of the message, the term, and the moment the holder
--                        last became idle (its last settled outcome, or the last item it committed or published):
--                        a message that only waited behind the previous turn is not stalled;
--       take_stalled     the holder took a message and has not dispatched it for stall_minutes;
--       dispatch_stalled the holder's dispatched turn has made no model call at all for stall_minutes.
--     and another enabled destination is eligible and idle to take over.  A dispatch_stalled stop also ENDS the
--     turn: it settles the reservation as an 'uncertain' completion (0 Protons, 0 compute seconds, exactly what the
--     controller's own abandon of that item records), records the outcome and completes the invocation, so the
--     agent is not locked out of admission for the reservation's 30 minutes and is not charged for a turn the
--     platform stopped.  It never touches a term younger than stall_minutes, a busy holder whose turn is making
--     progress, or the only destination; it writes no message content (a counted event per stop: agent,
--     destination, closed reason, seconds waited).  A hold stands only while another enabled destination is
--     eligible: if that destination goes away (a Mac sleeps) the held one competes again at once instead of
--     leaving the agent unserved for the rest of hold_minutes.  What the server cannot see is not judged: mid-turn
--     silence after the first model call (long tools), and any Mac-held turn (no model-call record exists for
--     them).  Gated: watchdog_enabled is false until the operator turns it on; p_dry_run reports what it would stop and
--     changes nothing (not even the retention deletes).
-- (f) Billing (R3).  A turn that ends without a delivered answer releases its reservation instead of charging it:
--     for failed and uncertain the settlement charges 0 Protons and 0 compute seconds (the whole ceiling and compute
--     go back to the trial grant or the wallet hold), and the reservation records the outcome it was settled under
--     (settled_outcome).  A stopped turn is NOT released (owner decision 2026-10-17, "charge for what's used before
--     stop"; spec/cloud-execution/v1 section 6.1: Stop blocks new model calls, not accounting for costs already
--     incurred): it settles on its receipts and measured compute like an answered turn, and an unbilled call is
--     accounted at its reserved maximum.  An answered turn settles exactly as before.  The two places a turn
--     completes (the invocation body 0222 and cloud_occurrence_complete 0181) pass their outcome to
--     atum_private.cloud_admission_settle_outcome (0217's settle plus the outcome).  The outcome is part of the
--     settlement's replay fingerprint: on the TURN path a repeated completion with the same arguments replays, one with
--     a different outcome is a request_conflict (and the completion answers with the outcome that was recorded).  The
--     scheduled-OCCURRENCE path differs on purpose: cloud_occurrence_complete returns the occurrence's recorded
--     completion before it reaches the settlement, so a repeated occurrence completion always REPLAYS (answering with the
--     recorded outcome, whatever the repeat names) and is never a conflict; that keeps the abandon of a stale occurrence
--     item from wedging.  The release is not taken on the controller's word alone when the platform already knows an
--     answer reached the room: if the turn's invocation (or occurrence) has a published answer at the moment of the
--     settlement, the turn settles on its usage whatever outcome was reported (atum_private.cloud_answer_published: an
--     outbox row of kind 'answer' in state 'published' for it, or, in the older flow that writes no outbox row, the
--     invocation's published_event).  The model-call rows are marked charged only by a charged settlement: a released turn
--     leaves them as the gateway recorded them.  The expiry close (0158) is unchanged: a reservation that expires without
--     a completion is still charged conservatively, because nothing says the turn did not run.  Turns an earlier build
--     already charged are NOT credited here (owner decision 2026-10-17: no refund to the owner's account); the release
--     path is the mechanism for every other user from the moment 0238 applies.
--
-- Guard.  The migration refuses unless every body it replaces (six) and the two it relies on (the 0217
-- settle it copies, the 0234 close it calls) are exactly production's, and none of its objects exist.  A later
-- lane that changes any of them rebases this migration onto its body.
-- Rollback: supabase/rollbacks/0238_r5_platform_hardening.down.sql restores the six bodies verbatim.  It keeps
-- two audit artifacts (matrix_watchdog_events and cloud_admission_reservations.settled_outcome); the up
-- migration accepts them already present.
begin;
set local lock_timeout = '5s';

do $$
begin
  -- A missing function reads as null, which is distinct from every md5, so it refuses too.
  if md5((select prosrc from pg_proc where oid = to_regprocedure('atum_private.matrix_execution_inventory(uuid,uuid)')))
      is distinct from '6bbd02ebc9172e12562a7906d379fc78'
    or md5((select prosrc from pg_proc where oid = to_regprocedure('atum_private.matrix_execution_desired(uuid,uuid)')))
      is distinct from '9f4e454a44b4253912597828690a3d38'
    or md5((select prosrc from pg_proc where oid = to_regprocedure('atum_private.matrix_execution_policy_lease_gate(uuid,uuid,uuid,jsonb,jsonb)')))
      is distinct from 'e893a9678cf2a8ebccad30cc3a6215ed'
    or md5((select prosrc from pg_proc where oid = to_regprocedure('atum.matrix_execution_policy_write(uuid,uuid,jsonb)')))
      is distinct from 'e5969667f99c343aecc5d23b0cbe1621'
    or md5((select prosrc from pg_proc where oid = to_regprocedure('atum.cloud_controller_invocation_pre_0224(uuid,jsonb)')))
      is distinct from 'd3f8b91a14756c07cf68d81507a259fe'
    or md5((select prosrc from pg_proc where oid = to_regprocedure('atum_private.cloud_occurrence_complete(uuid,uuid,text,integer)')))
      is distinct from 'b5cebfd1e16465faf5e6e5b1f3eba755'
    or md5((select prosrc from pg_proc where oid = to_regprocedure('atum.cloud_admission_settle(uuid,text,jsonb,integer)')))
      is distinct from 'ce6416f7d0621e067184631cd97f3275'
    or md5((select prosrc from pg_proc where oid = to_regprocedure('atum_private.cloud_admission_close(atum.cloud_admission_reservations,text,text,bigint,integer)')))
      is distinct from 'aba2dcf81f6293f77ce8c238cec62f8a' then
    raise exception '0238 refused: a body it replaces or relies on is not its reviewed predecessor';
  end if;
  if to_regclass('atum_private.matrix_failover_policy') is not null
    or to_regclass('atum_private.matrix_watchdog_holds') is not null
    or to_regprocedure('atum.cloud_watchdog_run(boolean)') is not null
    or to_regprocedure('atum.matrix_execution_policy_off(uuid,uuid,jsonb)') is not null
    or to_regprocedure('atum_private.cloud_admission_settle_outcome(uuid,text,jsonb,integer,text)') is not null
    or to_regprocedure('atum_private.cloud_watchdog_release_turn(uuid,uuid)') is not null
    or to_regprocedure('atum_private.cloud_holder_idle_since(uuid,uuid,uuid)') is not null
    or to_regprocedure('atum_private.matrix_cloud_turn_in_flight(uuid,timestamptz)') is not null
    or to_regprocedure('atum_private.cloud_answer_published(uuid)') is not null
    or to_regclass('atum_private.cloud_agent_outbox_agent_recent') is not null
    or exists(select 1 from information_schema.columns where table_schema = 'atum_private'
      and table_name = 'matrix_lease_attempts' and column_name = 'eligible_since') then
    raise exception '0238 refused: its objects already exist';
  end if;
end $$;

-- ── Tables ────────────────────────────────────────────────────────────────────────────

-- One row of tuning.  Everything defaults to the plan's numbers; the watchdog starts off.
create table atum_private.matrix_failover_policy (
  singleton boolean primary key default true check (singleton),
  watchdog_enabled boolean not null default false,
  stall_minutes integer not null default 3 check (stall_minutes between 1 and 60),
  hold_minutes integer not null default 10 check (hold_minutes between 1 and 240),
  dwell_minutes integer not null default 5 check (dwell_minutes between 0 and 60),
  max_agents_per_run integer not null default 20 check (max_agents_per_run between 1 and 200),
  updated_at timestamptz not null default clock_timestamp()
);
insert into atum_private.matrix_failover_policy(singleton) values (true);

-- A destination the watchdog took out of contention.  Keyed by the logical destination, which survives
-- executor and controller replacement.
create table atum_private.matrix_watchdog_holds (
  agent uuid not null references atum.principals(id) on delete cascade,
  destination text not null check (destination ~ '^(cloud|mac:[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})$'),
  held_until timestamptz not null,
  reason text not null check (reason in ('queued_untaken', 'take_stalled', 'dispatch_stalled')),
  created_at timestamptz not null default clock_timestamp(),
  primary key (agent, destination)
);

-- One row per stop.  No room, event, sender or text: the agent, the destination, a closed reason and seconds.
create table if not exists atum_private.matrix_watchdog_events (
  id bigint generated always as identity primary key,
  at timestamptz not null default clock_timestamp(),
  owner uuid not null references atum.principals(id) on delete cascade,
  agent uuid not null references atum.principals(id) on delete cascade,
  destination text not null check (destination ~ '^(cloud|mac:[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})$'),
  reason text not null check (reason in ('queued_untaken', 'take_stalled', 'dispatch_stalled')),
  waiting_seconds integer not null check (waiting_seconds >= 0)
);
create index if not exists matrix_watchdog_events_at on atum_private.matrix_watchdog_events(at);
create index if not exists matrix_watchdog_events_agent on atum_private.matrix_watchdog_events(agent, at desc);

alter table atum_private.matrix_failover_policy enable row level security;
alter table atum_private.matrix_watchdog_holds enable row level security;
alter table atum_private.matrix_watchdog_events enable row level security;
revoke all on atum_private.matrix_failover_policy, atum_private.matrix_watchdog_holds, atum_private.matrix_watchdog_events
  from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;

-- The watchdog reads the agent's newest outbox rows every minute (when its holder last became idle); the existing
-- index is partial (committed rows only), so this one makes that read bounded however long the table grows.
create index cloud_agent_outbox_agent_recent on atum_private.cloud_agent_outbox(agent_principal, created_at desc);

-- The outcome a reservation was settled under (null: not a completion, or settled before 0238).
alter table atum.cloud_admission_reservations
  add column if not exists settled_outcome text check (settled_outcome in ('answered', 'stopped', 'failed', 'uncertain'));

-- (a) The start of a destination's current streak of ELIGIBLE lease attempts; null when its last attempt found it
-- ineligible (the lease gate writes that).  Existing rows start their streak now (nobody has dwelled yet; the
-- holder is unaffected).
alter table atum_private.matrix_lease_attempts add column eligible_since timestamptz;
update atum_private.matrix_lease_attempts set eligible_since = attempted_at;

create function atum_private.matrix_lease_attempts_streak() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  if tg_op = 'INSERT' then
    new.eligible_since := new.attempted_at;
  elsif new.attempted_at is distinct from old.attempted_at then
    -- The streak goes on while each attempt arrives within the 60 s eligibility window of the one before
    -- (the window matrix_execution_inventory uses) and the one before found the destination eligible; any
    -- longer gap, a clock that went back, or an ineligible predecessor (eligible_since null) starts a new one.
    new.eligible_since := case
      when old.eligible_since is not null and old.attempted_at is not null and new.attempted_at > old.attempted_at
        and new.attempted_at - old.attempted_at <= interval '60 seconds'
      then least(old.eligible_since, new.attempted_at)
      else new.attempted_at end;
  end if;
  return new;
end $$;
create trigger matrix_lease_attempts_streak before insert or update on atum_private.matrix_lease_attempts
  for each row execute function atum_private.matrix_lease_attempts_streak();

-- ── Helpers ───────────────────────────────────────────────────────────────────────────

-- Has this destination's executor been eligible continuously for the dwell time?  (dwell_minutes = 0 asks for no dwell
-- at all: a fresh attempt is enough, whatever ended or started its streak.)
create function atum_private.matrix_execution_dwelled(p_executor uuid, p_at timestamptz) returns boolean
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select coalesce((select t.attempted_at > p_at - interval '60 seconds'
      and case when f.dwell_minutes = 0 then true
        else t.eligible_since is not null and t.eligible_since <= p_at - make_interval(mins => f.dwell_minutes) end
    from atum_private.matrix_lease_attempts t, atum_private.matrix_failover_policy f
    where t.executor = p_executor and f.singleton), false);
$$;

-- Does the watchdog's hold on this destination exist right now?  (Whether it STANDS is the inventory's decision:
-- a hold only applies while another enabled destination is eligible to take over.)
create function atum_private.matrix_watchdog_held(p_agent uuid, p_destination text, p_at timestamptz) returns boolean
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select exists(select 1 from atum_private.matrix_watchdog_holds h
    where h.agent = p_agent and h.destination = p_destination and h.held_until > p_at);
$$;

-- Is cloud the first ENABLED destination of the agent's saved policy, among the destinations that exist?
create function atum_private.matrix_policy_cloud_first(p_owner uuid, p_agent uuid) returns boolean
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select coalesce((
    select u.d = 'cloud'
    from atum_private.matrix_execution_policies p, unnest(p.destination_order) with ordinality u(d, o)
    where p.owner = p_owner and p.agent = p_agent and not (u.d = any (p.disabled))
      and (u.d = 'cloud' or exists(select 1 from atum_private.device_services ds
        where ds.owner_principal = p_owner and ds.state = 'active' and 'mac:' || ds.device_service_id::text = u.d))
    order by u.o limit 1), false);
$$;

-- The reason an agent is held for a remedy, or null.  A cloud agent (a live cloud enrollment, cloud first)
-- whose owner's access lapsed.  An owner who never had cloud access is not held.
create function atum_private.matrix_execution_lapse(p_owner uuid, p_agent uuid, p_access jsonb, p_cloud_enrolled boolean)
returns text language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select case when coalesce(p_cloud_enrolled, false) and p_access->>'effective' = 'none'
      and p_access->>'reason' in ('trial_expired', 'paid_lapsed')
      and atum_private.matrix_policy_cloud_first(p_owner, p_agent)
    then p_access->>'reason' end;
$$;

-- (f) The closed list of outcomes whose turn is RELEASED (0 Protons, 0 compute seconds) because the platform ended it
-- with nothing to show for it: a failed turn, and an uncertain one (the controller could not confirm an answer
-- reached the room).  'answered' is the delivery.  'stopped' is deliberately not here: the owner chose to end that
-- turn, and what it already spent is still spent (owner decision 2026-10-17; spec/cloud-execution/v1 6.1).  An
-- outcome not listed here is charged as before until it is classified.
create function atum_private.cloud_outcome_undelivered(p_outcome text) returns boolean
language sql immutable set search_path = pg_catalog, pg_temp as $$
  select coalesce(p_outcome in ('failed', 'uncertain'), false);
$$;

-- (f) Did an answer reach the room for this reservation's turn?  Two proofs, and only these: (1) the Agent Home flow's outbox row
-- of kind 'answer' in state 'published' for the invocation (invocation_id) or the occurrence (occurrence_id); (2) the older flow,
-- which writes no outbox row for the turn at all, the invocation's own published_event.  A published failure notice (kind
-- 'status') or file is not an answer, and when a turn has any outbox row the invocation's published_event (which a published
-- status row sets too) proves nothing by itself.  Today's entry points publish after the completion ('published' needs a completed
-- invocation), so at the settlement this is false for every turn the controller drives in the normal order; it is the rule's
-- own check, and the operator's monitor (runbook) asks it of settled reservations to find a turn released and then answered.
create function atum_private.cloud_answer_published(p_reservation uuid) returns boolean
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select exists(
    select 1
    from atum_private.cloud_model_grants g
      join atum.matrix_invocations i on i.fence = g.invocation
    where g.reservation = p_reservation
      and (exists(select 1 from atum_private.cloud_agent_outbox b
            where b.agent_principal = i.agent and b.kind = 'answer' and b.state = 'published'
              and (b.invocation_id = g.invocation or b.occurrence_id = g.invocation))
        or (i.published_event is not null
            and not exists(select 1 from atum_private.cloud_agent_outbox b
              where b.agent_principal = i.agent and (b.invocation_id = g.invocation or b.occurrence_id = g.invocation)))));
$$;

-- (b) Is a cloud turn in flight for this agent?  Only a LIVE cloud term can have one: a busy holder (a claimed or
-- dispatched turn, or an answer not yet published), or a queue item taken under the term that holds the agent now.
-- A 'taken' row left by a term that no longer exists (a watchdog stop, a lost lease, a crash) is not in flight:
-- nothing can commit it, and the controller abandons it through the stale list when cloud next takes the agent.
create function atum_private.matrix_cloud_turn_in_flight(p_agent uuid, p_at timestamptz) returns boolean
language sql security definer set search_path = pg_catalog, pg_temp as $$
  select exists(select 1 from atum_private.matrix_executor_leases l
      join atum.matrix_executors x on x.id = l.executor and x.kind = 'cloud'
    where l.agent = p_agent and l.expires_at > p_at
      and (atum_private.matrix_cloud_holder_busy(p_agent, l.executor, l.token)
        or exists(select 1 from atum_private.cloud_agent_queue q
          where q.agent_principal = p_agent and q.state = 'taken'
            and q.taken_lease_token_hash = atum_private.lease_token_hash(l.token::text))));
$$;

-- (b) answering_mode follows the saved policy.  Caller holds the agent's answering lock (the policy write
-- holds it exclusively, the lease gate shared).
create function atum_private.matrix_policy_answering_sync(p_owner uuid, p_agent uuid) returns void
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare p atum_private.matrix_execution_policies; a atum.matrix_agents; target text; v_now timestamptz := clock_timestamp(); v_rows integer;
begin
  select * into p from atum_private.matrix_execution_policies where owner = p_owner and agent = p_agent;
  if not found then return; end if;
  select * into a from atum.matrix_agents where principal = p_agent and owner = p_owner and app_id is null;
  if not found then return; end if;
  target := case when 'cloud' = any (p.disabled) then 'local' else 'cloud' end;
  if target = a.answering_mode then return; end if;
  -- A cloud turn in flight keeps the cloud entry points open until it commits (the legacy cloud-to-local
  -- switch refuses the same way).  Only a live term's turn counts; a stale 'taken' row does not.
  if target = 'local' and atum_private.matrix_cloud_turn_in_flight(p_agent, v_now) then
    return;
  end if;
  update atum.matrix_agents set answering_mode = target, answering_mode_changed_at = v_now
    where principal = p_agent and answering_mode <> target;
  get diagnostics v_rows = row_count;
  if v_rows = 1 then
    insert into atum_private.matrix_answering_changes(owner, agent, from_mode, to_mode, revoked_executors, changed_at)
      values (p_owner, p_agent, a.answering_mode, target, 0, v_now);
  end if;
end $$;

-- (f) 0217's settle plus the outcome.  An undelivered outcome (failed, uncertain) closes the reservation at 0 Protons
-- and 0 compute seconds (the close releases the whole ceiling and the whole compute hold), unless an answer is already known
-- to have reached the room (atum_private.cloud_answer_published), in which case the turn settles as a delivered one.  A
-- delivered or stopped turn is 0217 exactly: the sum of the receipts (an unbilled call at its ceiling) and the measured
-- compute seconds, and only that settlement marks the turn's unbilled call rows charged.  A released turn leaves its
-- model-call rows as the gateway recorded them (a replay still matches: an unbilled row reads as its ceiling).  The outcome is part of the
-- settlement's fingerprint, so a repeat with the same arguments replays the recorded result and a repeat that names
-- a different outcome is a request_conflict, as any changed settlement argument is.  A reservation settled before
-- 0238 recorded no outcome (settled_outcome is null): its repeat is matched on the 0217 fingerprint, so a completion
-- retried across the deploy still replays.
create function atum_private.cloud_admission_settle_outcome(p_reservation uuid, p_key text, p_receipts jsonb,
  p_compute_seconds integer, p_outcome text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_res atum.cloud_admission_reservations;
  v_fp text; v_received jsonb; v_expected jsonb; v_charge bigint; v_expired_result jsonb; v_closed jsonb;
begin
  if p_reservation is null or p_key is null or length(p_key) not between 1 and 200 or p_receipts is null
    or jsonb_typeof(p_receipts) <> 'array' or p_compute_seconds is null or p_compute_seconds < 0
    or p_outcome is null or p_outcome not in ('answered', 'stopped', 'failed', 'uncertain') then perform atum_private.cloud_fail('cloud_invalid'); end if;
  perform pg_advisory_xact_lock(hashtextextended('cloud_settle:' || p_reservation::text || ':' || p_key, 0));
  select * into v_res from atum.cloud_admission_reservations where id = p_reservation for update;
  if not found then perform atum_private.cloud_fail('cloud_invalid'); end if;
  if v_res.state = 'open' and v_res.expires_at <= clock_timestamp() then
    perform atum_private.cloud_admission_expire_one(p_reservation);
    select settlement_result into v_expired_result from atum.cloud_admission_reservations where id = p_reservation;
    return v_expired_result;
  end if;
  select coalesce(jsonb_agg(jsonb_build_object('requestKey', request_key, 'chargedMicroProtons',
      coalesce(charged_micro_protons, ceiling_micro_protons)) order by request_key), '[]'::jsonb)
    into v_expected from atum.cloud_admission_model_calls where reservation = p_reservation;
  select coalesce(jsonb_agg(case
      when receipt->'chargedMicroProtons' = 'null'::jsonb and call_row.request_key is not null
        then jsonb_set(receipt, '{chargedMicroProtons}', to_jsonb(call_row.ceiling_micro_protons), false)
      else receipt end order by ordinal), '[]'::jsonb)
    into v_received
    from jsonb_array_elements(p_receipts) with ordinality as supplied(receipt, ordinal)
    left join atum.cloud_admission_model_calls call_row
      on call_row.reservation = p_reservation and call_row.request_key = receipt->>'requestKey';
  if v_res.state <> 'settled' and p_compute_seconds > v_res.compute_seconds then perform atum_private.cloud_fail('cloud_invalid'); end if;
  if v_received <> v_expected then perform atum_private.cloud_fail('cloud_request_conflict'); end if;
  v_fp := ledger._fingerprint(jsonb_build_array(v_received, p_compute_seconds, p_outcome));
  if v_res.state = 'settled' then
    if v_res.settlement_key <> p_key
      or (v_res.settled_outcome is not null and (v_res.settled_outcome <> p_outcome or v_res.settlement_fingerprint <> v_fp))
      or (v_res.settled_outcome is null
        and v_res.settlement_fingerprint <> ledger._fingerprint(jsonb_build_array(v_received, p_compute_seconds)))
    then perform atum_private.cloud_fail('cloud_request_conflict'); end if;
    return v_res.settlement_result;
  end if;
  if atum_private.cloud_outcome_undelivered(p_outcome) and not atum_private.cloud_answer_published(p_reservation) then
    -- Released: nothing is charged, and the call rows are not touched.
    v_closed := atum_private.cloud_admission_close(v_res, p_key, v_fp, 0, 0);
  else
    -- Charged: an unbilled call is accounted at its ceiling, and its row is marked so.
    update atum.cloud_admission_model_calls set charged_micro_protons = ceiling_micro_protons
      where reservation = p_reservation and charged_micro_protons is null;
    select coalesce(sum(charged_micro_protons), 0) into v_charge from atum.cloud_admission_model_calls where reservation = p_reservation;
    v_closed := atum_private.cloud_admission_close(v_res, p_key, v_fp, v_charge, p_compute_seconds);
  end if;
  update atum.cloud_admission_reservations set settled_outcome = p_outcome where id = p_reservation;
  return v_closed;
end $$;

-- (e) The watchdog stopped a dispatched turn that made no model call: the platform ends the turn, so the turn is
-- settled the way the controller's own abandon of that item settles it (outcome 'uncertain', which the abandon
-- operation always reports for a dispatched item, so that abandon replays this settlement instead of conflicting
-- with it).  The reservation closes at 0 Protons and 0 compute seconds under the completion's own key, the outcome is
-- recorded, and the invocation is completed so that neither a model grant (it needs a dispatched invocation) nor the
-- cloud destination's activity (a dispatched invocation reads as busy for its 30 minutes) outlives the stop.
-- Returns false, changing nothing, when the turn is no longer a stalled one: the reservation is not open, or a model
-- call has been allocated since the watchdog looked (the call takes the reservation's row lock, so this is exact).
create function atum_private.cloud_watchdog_release_turn(p_reservation uuid, p_invocation uuid) returns boolean
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_res atum.cloud_admission_reservations;
begin
  select * into v_res from atum.cloud_admission_reservations where id = p_reservation for update;
  if not found or v_res.state <> 'open' then return false; end if;
  if exists(select 1 from atum.cloud_admission_model_calls c where c.reservation = p_reservation) then return false; end if;
  perform atum_private.cloud_admission_settle_outcome(p_reservation, 'complete:' || p_invocation::text, '[]'::jsonb, 0, 'uncertain');
  insert into atum_private.cloud_invocation_outcomes(invocation, outcome, compute_seconds) values (p_invocation, 'uncertain', 0)
    on conflict (invocation) do nothing;
  update atum.matrix_invocations set state = 'completed', transaction_id = coalesce(transaction_id, gen_random_uuid())
    where fence = p_invocation and state = 'dispatched';
  return true;
end $$;

-- (e) When did this term's holder last become idle?  The latest of its last settled outcome, and the last items the
-- agent committed, abandoned or published (each writes the outbox; the newest five rows are enough, and the index added
-- above keeps this a bounded read for a function that runs every minute).  Null when none.  The watchdog counts a queued
-- message's wait from no earlier than this: a message that only waited behind the turn before it has not been takeable
-- until that turn ended.  PostgreSQL's GREATEST skips NULL arguments (it is NULL only when every argument is), so an
-- unpublished outbox row (published_at null) is dated by its created_at, and a missing outcome or outbox does not make the
-- other one null; with neither the result is null and the caller then counts from the message and the term alone.
create function atum_private.cloud_holder_idle_since(p_agent uuid, p_executor uuid, p_token uuid) returns timestamptz
language sql security definer set search_path = pg_catalog, pg_temp as $$
  select greatest(
    (select max(o.settled_at) from atum_private.cloud_invocation_outcomes o
      join atum.matrix_invocations i on i.fence = o.invocation
      where i.agent = p_agent and i.executor = p_executor and i.lease_token = p_token),
    (select max(greatest(b.created_at, b.published_at)) from (
      select x.created_at, x.published_at from atum_private.cloud_agent_outbox x
        where x.agent_principal = p_agent order by x.created_at desc limit 5) b));
$$;

-- ── Replaced bodies (each is its predecessor with the edit named) ────────────────────

-- (c)(e) The inventory: a lapsed cloud-first agent is held for its remedy (the Macs are degraded,
-- entitlement_required), and a destination the watchdog took out of contention is degraded, execution_failed -- but
-- only while another enabled destination is eligible to take over: a hold must not outlive the alternative it was
-- justified by.  The owner's Macs are read ONCE into v_macs and walked twice (a first pass for "is anyone else eligible", a
-- second to emit their rows), so the count and the rows are one reading: a lease attempt that commits between two reads of the
-- table cannot make them disagree.
create or replace function atum_private.matrix_execution_inventory(p_owner uuid,p_agent uuid)
returns table(
  destination text,executor uuid,eligible boolean,stable boolean,activity text,
  observed_at timestamptz,unavailable_state text,unavailable_reason text
)
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_now timestamptz:=clock_timestamp(); c record; d record;
  l atum_private.matrix_executor_leases; access jsonb;
  v_lapse text; v_held boolean; v_dheld boolean; v_base boolean;
  v_disabled text[]; v_cloud_base boolean; v_cloud_ok boolean; v_macs_ok integer:=0; v_macs jsonb;
begin
  select * into l from atum_private.matrix_executor_leases
    where agent=p_agent and owner=p_owner and expires_at>v_now;
  access:=atum.cloud_entitlement(p_owner);
  v_disabled:=coalesce((select pl.disabled from atum_private.matrix_execution_policies pl
    where pl.owner=p_owner and pl.agent=p_agent),array[]::text[]);

  select e.executor,e.state enrollment_state,e.trust,e.disclosure_version,e.updated_at,
      x.state executor_state,x.session_id,x.expires_at,x.updated_at executor_updated,c0.active controller_active,
      t.attempted_at,t.readiness,p.seen_at
    into c
    from atum_private.cloud_enrollments e
    left join atum.matrix_executors x on x.id=e.executor and x.owner=e.owner and x.agent=e.agent
    left join atum_private.cloud_controllers c0 on c0.id=e.controller
    left join atum_private.matrix_lease_attempts t on t.executor=e.executor
    left join atum_private.cloud_presence p on p.agent=e.agent and p.owner=e.owner
    where e.owner=p_owner and e.agent=p_agent and e.kind='cloud'
      and e.state not in ('revoking','revoked')
    order by e.updated_at desc,e.id limit 1;
  -- 0238 (R5 c): the owner's cloud access lapsed while cloud is this agent's first enabled destination.
  v_lapse:=atum_private.matrix_execution_lapse(p_owner,p_agent,access,c.executor is not null);
  -- 0238 (R5 e): the owner's active Macs, read once.
  select coalesce(jsonb_agg(to_jsonb(m) order by m.ord),'[]'::jsonb) into v_macs from (
    select ds.device_service_id,ds.created_at,x.id executor,x.state executor_state,x.session_id,x.expires_at,
      x.updated_at executor_updated,t.attempted_at,
      row_number() over (order by ds.created_at,ds.device_service_id) ord
    from atum_private.device_services ds
    left join lateral (
      select lx.* from atum.matrix_executors lx
      where lx.owner=p_owner and lx.agent=p_agent and lx.kind='local'
        and lx.host_device=ds.matrix_device_id
      order by atum_private.matrix_executor_serving(lx.state,lx.session_id,lx.expires_at,lx.updated_at,v_now) desc,lx.updated_at desc,lx.id limit 1
    ) x on true
    left join atum_private.matrix_lease_attempts t on t.executor=x.id
    where ds.owner_principal=p_owner and ds.state='active') m;
  -- 0238 (R5 e): how many Macs are eligible right now, enabled and not themselves held out.  A hold is only a
  -- hold while there is such an alternative.
  for d in select r.* from jsonb_to_recordset(v_macs) as r(device_service_id uuid,created_at timestamptz,executor uuid,executor_state text,
      session_id text,expires_at timestamptz,executor_updated timestamptz,attempted_at timestamptz,ord bigint) order by r.ord loop
    if d.executor is not null and atum_private.matrix_executor_serving(d.executor_state,d.session_id,d.expires_at,d.executor_updated,v_now)
        and d.attempted_at>v_now-interval '60 seconds' and v_lapse is null
        and not ('mac:'||d.device_service_id::text=any(v_disabled))
        and not atum_private.matrix_watchdog_held(p_agent,'mac:'||d.device_service_id::text,v_now) then
      v_macs_ok:=v_macs_ok+1;
    end if;
  end loop;

  destination:='cloud'; executor:=c.executor;
  v_cloud_base:=coalesce(c.executor is not null and c.enrollment_state='active' and c.trust='trusted'
    and coalesce(c.controller_active,false) and atum_private.matrix_executor_serving(c.executor_state,c.session_id,c.expires_at,c.executor_updated,v_now)
    and c.attempted_at>v_now-interval '60 seconds'
    and access->>'effective'<>'none'
    and atum_private.cloud_consent_current(p_owner,'cloud',c.disclosure_version)
    and exists(select 1 from atum_private.cloud_runtime_revisions r
      where r.active and r.revision=c.readiness->>'runtimeRevision'
        and r.capabilities=c.readiness->'capabilities'
        and r.definition_revision=(c.readiness->>'definitionRevision')::integer),false);
  v_held:=atum_private.matrix_watchdog_held(p_agent,'cloud',v_now);
  -- The cloud is another Mac's alternative only if it is eligible, enabled and not itself held out.
  v_cloud_ok:=v_cloud_base and not v_held and not ('cloud'=any(v_disabled));
  v_held:=v_held and v_macs_ok>0;
  eligible:=v_cloud_base and not v_held;
  stable:=coalesce(eligible,false);
  activity:=case when l.executor=c.executor and atum_private.matrix_cloud_holder_busy(p_agent,c.executor,l.token)
    then 'working' when exists(select 1 from atum.matrix_invocations mi
      where mi.agent=p_agent and mi.executor=c.executor and mi.expires_at>v_now
        and (mi.state in ('claimed','dispatched') or mi.state='completed' and mi.published_event is null
          and not exists(select 1 from atum_private.cloud_invocation_outcomes o where o.invocation=mi.fence and o.outcome<>'answered')))
    then 'busy' else 'idle' end;
  observed_at:=least(v_now,coalesce(c.attempted_at,c.seen_at,c.updated_at,v_now));
  unavailable_state:=case when c.executor is null then 'offline' else 'degraded' end;
  unavailable_reason:=case
    when c.executor is null then 'not_present'
    when c.enrollment_state<>'active' or c.trust<>'trusted' then 'consent_required'
    when not coalesce(c.controller_active,false) or not atum_private.matrix_executor_serving(c.executor_state,c.session_id,c.expires_at,c.executor_updated,v_now)
      or c.attempted_at is null or c.attempted_at<=v_now-interval '60 seconds' then 'server_down'
    when access->>'effective'='none' and access->>'reason' in ('entitlement_required','consent_required')
      then access->>'reason'
    when access->>'effective'='none' then 'entitlement_required'
    when not atum_private.cloud_consent_current(p_owner,'cloud',c.disclosure_version) then 'consent_required'
    when v_held then 'execution_failed'
    else 'upgrade_required' end;
  return next;

  for d in select r.* from jsonb_to_recordset(v_macs) as r(device_service_id uuid,created_at timestamptz,executor uuid,executor_state text,
      session_id text,expires_at timestamptz,executor_updated timestamptz,attempted_at timestamptz,ord bigint) order by r.ord loop
    destination:='mac:'||d.device_service_id::text; executor:=d.executor;
    v_base:=d.executor is not null and atum_private.matrix_executor_serving(d.executor_state,d.session_id,d.expires_at,d.executor_updated,v_now)
      and d.attempted_at>v_now-interval '60 seconds';
    -- A Mac the watchdog held (the watchdog holds only the cloud today) stands only while some other destination is eligible.
    v_dheld:=atum_private.matrix_watchdog_held(p_agent,destination,v_now) and (v_cloud_ok or v_macs_ok>0);
    -- 0238 (R5 c, e): a lapsed cloud-first agent is held for its remedy; a destination the watchdog held is out.
    eligible:=v_base and not v_dheld and v_lapse is null;
    stable:=coalesce(eligible,false);
    activity:=case when l.executor=d.executor and atum_private.matrix_cloud_holder_busy(p_agent,d.executor,l.token)
      then 'working' when exists(select 1 from atum.matrix_invocations mi
        where mi.agent=p_agent and mi.executor=d.executor and mi.expires_at>v_now
          and (mi.state in ('claimed','dispatched') or mi.state='completed' and mi.published_event is null
          and not exists(select 1 from atum_private.cloud_invocation_outcomes o where o.invocation=mi.fence and o.outcome<>'answered')))
      then 'busy' else 'idle' end;
    observed_at:=least(v_now,coalesce(d.attempted_at,d.created_at,v_now));
    unavailable_state:=case when coalesce(v_base,false) and (v_dheld or v_lapse is not null) then 'degraded' else 'offline' end;
    unavailable_reason:=case when coalesce(v_base,false) and v_lapse is not null then 'entitlement_required'
      when coalesce(v_base,false) and v_dheld then 'execution_failed'
      when d.executor is not null and (not atum_private.matrix_executor_serving(d.executor_state,d.session_id,d.expires_at,d.executor_updated,v_now)
      or d.attempted_at is not null) then 'stale' else 'not_present' end;
    return next;
  end loop;
end $$;

-- (a) The first enabled, eligible, stable, idle destination in the projected saved order; a candidate that
-- has not been eligible for the dwell time does not outrank a healthy holder.  One inventory evaluation.
create or replace function atum_private.matrix_execution_desired(p_owner uuid,p_agent uuid)
returns table(destination text,executor uuid)
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare s jsonb; disabled text[]; v_now timestamptz:=clock_timestamp(); l atum_private.matrix_executor_leases; holder text;
begin
  s:=atum_private.matrix_execution_policy_snapshot(p_owner,p_agent);
  select coalesce(array_agg(value),array[]::text[]) into disabled
    from jsonb_array_elements_text(s->'disabled');
  -- 0238 (R5 a): who holds the term now, so that a candidate which has only just become eligible does not
  -- outrank a healthy holder.  With no healthy holder the first eligible destination wins at once.
  select * into l from atum_private.matrix_executor_leases
    where agent=p_agent and owner=p_owner and expires_at>v_now;
  if found then holder:=atum_private.matrix_execution_destination(p_owner,p_agent,l.executor); end if;
  return query
  with inv as materialized (select * from atum_private.matrix_execution_inventory(p_owner,p_agent)),
  steady as (select exists(select 1 from inv h where h.destination=holder and h.eligible and h.executor=l.executor) as healthy)
  select i.destination,i.executor
  from jsonb_array_elements_text(s->'order') with ordinality o(item,ord)
  join inv i on i.destination=o.item
  where not (o.item=any(disabled)) and i.eligible and i.stable and i.activity='idle' and i.executor is not null
    and (not (select st.healthy from steady st) or i.destination=holder
      or atum_private.matrix_execution_dwelled(i.executor,v_now))
  order by o.ord limit 1;
end $$;

-- (b)(c) The lease gate: answering_mode follows the policy, and a lapsed cloud agent is refused for its remedy.
create or replace function atum_private.matrix_execution_policy_lease_gate(
  p_owner uuid,p_agent uuid,p_executor uuid,p_input jsonb,p_readiness jsonb
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare p atum_private.matrix_execution_policies; l atum_private.matrix_executor_leases;
  desired record; destination text; v_now timestamptz:=clock_timestamp(); generation bigint;
  snapshot jsonb; projected_disabled text[]; all_disabled boolean; v_access jsonb; v_lapse text; v_dest text; v_eligible boolean;
begin
  select * into p from atum_private.matrix_execution_policies
    where owner=p_owner and agent=p_agent;
  if not found then return null; end if;
  if p_input->>'operation'='release' then return null; end if;
  -- 0238 (R5 b): answering_mode follows the saved policy; a flip to 'local' waits for a busy cloud turn.
  perform atum_private.matrix_policy_answering_sync(p_owner,p_agent);
  destination:=atum_private.matrix_execution_destination(p_owner,p_agent,p_executor);
  if destination is null then
    -- 0235: a busy holder keeps its term, whatever made its destination go away.  The term ends
    -- at its own expiry, by release, or when the withdrawn executor's trigger (0153) fires.
    select * into l from atum_private.matrix_executor_leases
      where owner=p_owner and agent=p_agent and expires_at>v_now for update;
    if l.executor=p_executor and atum_private.matrix_cloud_holder_busy(p_agent,p_executor,l.token) then
      return jsonb_build_object('held',false,'reason','not_eligible');
    end if;
    delete from atum_private.matrix_executor_leases
      where owner=p_owner and agent=p_agent and executor=p_executor;
    delete from atum_private.cloud_file_lease_attestations
      where agent=p_agent and executor=p_executor;
    return jsonb_build_object('held',false,'reason','not_eligible');
  end if;
  insert into atum_private.matrix_lease_attempts(executor,owner,agent,attempted_at,readiness)
    values(p_executor,p_owner,p_agent,v_now,p_readiness)
    on conflict(executor) do update set attempted_at=excluded.attempted_at,readiness=excluded.readiness;
  -- 0238 (R5 a): the streak the trigger just kept counts ELIGIBLE attempts.  An attempt that finds its destination
  -- ineligible (a watchdog hold, a lapse, consent, a runtime revision, a stale executor) ends it, so a destination
  -- that was out comes back with no dwell credit for the time it was out.
  v_dest:=destination;
  select i.eligible into v_eligible from atum_private.matrix_execution_inventory(p_owner,p_agent) i where i.destination=v_dest;
  if not coalesce(v_eligible,false) then
    update atum_private.matrix_lease_attempts set eligible_since=null where executor=p_executor;
  end if;
  select * into l from atum_private.matrix_executor_leases
    where owner=p_owner and agent=p_agent and expires_at>v_now for update;
  -- 0235: matrix_execution_status used to delete a lease whose holder had no destination left.
  -- That cleanup lives here, in a write path, and only for a holder that is not busy.
  if l.executor is not null and l.executor<>p_executor
      and atum_private.matrix_execution_destination(p_owner,p_agent,l.executor) is null
      and not atum_private.matrix_cloud_holder_busy(p_agent,l.executor,l.token) then
    delete from atum_private.matrix_executor_leases where agent=p_agent and token=l.token;
    delete from atum_private.cloud_file_lease_attestations where agent=p_agent and lease_token=l.token;
    l:=null;
  end if;
  snapshot:=atum_private.matrix_execution_policy_snapshot(p_owner,p_agent);
  select coalesce(array_agg(value),array[]::text[]) into projected_disabled
    from jsonb_array_elements_text(snapshot->'disabled');
  all_disabled:=cardinality(projected_disabled)=jsonb_array_length(snapshot->'order');
  select * into desired from atum_private.matrix_execution_desired(p_owner,p_agent);
  if l.executor=p_executor and atum_private.matrix_cloud_holder_busy(p_agent,p_executor,l.token) then
    return null;
  end if;
  -- 0238 (R5 c): a cloud agent whose owner's access lapsed is held for its remedy, not routed to a Mac.  The
  -- Macs are not eligible then (matrix_execution_inventory), so nothing is desired.  A busy holder returned above.
  v_access:=atum.cloud_entitlement(p_owner);
  v_lapse:=atum_private.matrix_execution_lapse(p_owner,p_agent,v_access,exists(select 1 from atum_private.cloud_enrollments e
    where e.owner=p_owner and e.agent=p_agent and e.kind='cloud' and e.state not in ('revoking','revoked')));
  if v_lapse is not null and desired.executor is null and not (destination=any(projected_disabled))
      and (l.executor is null or l.executor=p_executor) then
    if l.executor=p_executor then
      delete from atum_private.matrix_executor_leases where agent=p_agent and token=l.token;
      delete from atum_private.cloud_file_lease_attestations where agent=p_agent and lease_token=l.token;
    end if;
    return jsonb_build_object('held',false,'reason',case when destination='cloud' then v_lapse else 'entitlement_required' end);
  end if;
  if l.executor=p_executor and desired.executor is null
      and (all_disabled or destination=any(projected_disabled)) then
    delete from atum_private.matrix_executor_leases where agent=p_agent and token=l.token;
    delete from atum_private.cloud_file_lease_attestations where agent=p_agent and lease_token=l.token;
    return jsonb_build_object('held',false,'reason','owner_disabled');
  end if;
  if l.executor=p_executor and desired.executor is distinct from p_executor then
    select g.generation into generation from atum_private.cloud_lease_generations g where g.agent=p_agent;
    return jsonb_build_object('held',true,'executorId',p_executor,
      'acquiredAt',floor(extract(epoch from l.acquired_at)*1000),
      'expiresAt',floor(extract(epoch from l.expires_at)*1000),'leaseToken',l.token,
      'selection',jsonb_build_object('generation',coalesce(generation,1),'reason','higher_priority','yield',true));
  end if;
  if l.executor is not null and l.executor<>p_executor then
    return jsonb_build_object('held',false,'until',floor(extract(epoch from l.expires_at)*1000));
  end if;
  if destination is null or desired.executor is distinct from p_executor then
    return jsonb_build_object('held',false,'reason',case when destination=any(projected_disabled)
      then 'owner_disabled' else 'not_preferred' end);
  end if;
  return null;
end $$;

-- (b) A policy write derives answering_mode instead of forcing 'cloud'.
create or replace function atum.matrix_execution_policy_write(p_owner uuid,p_agent uuid,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum.matrix_agents; p atum_private.matrix_execution_policies;
  replay atum_private.matrix_execution_policy_requests; l atum_private.matrix_executor_leases;
  v_request_id uuid; expected_revision bigint; current_revision bigint:=0; next_revision bigint;
  request_hash text; v_order text[]; v_disabled text[]; v_inventory text[]; result jsonb;
  current_busy boolean:=false; v_now timestamptz:=clock_timestamp();
begin
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('requestId','expectedRevision','order','disabled'))
    or not (p_input ?& array['requestId','expectedRevision','order','disabled'])
    or coalesce(p_input->>'requestId','') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
    or jsonb_typeof(p_input->'expectedRevision')<>'number'
    or coalesce(p_input->>'expectedRevision','') !~ '^(0|[1-9][0-9]{0,15})$'
    or (p_input->>'expectedRevision')::numeric>9007199254740991
    or jsonb_typeof(p_input->'order')<>'array' or jsonb_typeof(p_input->'disabled')<>'array'
    or jsonb_array_length(p_input->'order') not between 1 and 65
    or jsonb_array_length(p_input->'disabled')>65
  then raise exception 'matrix_invalid' using detail='invalid'; end if;
  begin
    select array_agg(value order by ordinality) into v_order
      from jsonb_array_elements_text(p_input->'order') with ordinality;
    select coalesce(array_agg(value order by ordinality),array[]::text[]) into v_disabled
      from jsonb_array_elements_text(p_input->'disabled') with ordinality;
  exception when others then raise exception 'matrix_invalid' using detail='invalid'; end;
  if v_order is null or (select count(*)<>count(distinct x) from unnest(v_order) x)
    or (select count(*)<>count(distinct x) from unnest(v_disabled) x)
    or (select count(*) from unnest(v_order) x where x='cloud')<>1
    or exists(select 1 from unnest(v_order) x where x !~ '^(cloud|mac:[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})$')
    or exists(select 1 from unnest(v_disabled) x where not x=any(v_order))
  then raise exception 'matrix_invalid' using detail='invalid'; end if;
  v_request_id:=(p_input->>'requestId')::uuid;
  expected_revision:=(p_input->>'expectedRevision')::bigint;
  request_hash:=encode(extensions.digest(convert_to(p_input::text,'utf8'),'sha256'),'hex');

  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  perform pg_advisory_xact_lock(hashtextextended(
    'atum.execution-policy-request:'||p_owner::text||':'||v_request_id::text,0));
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.answering:'||p_agent::text,0));
  perform pg_advisory_xact_lock_shared(hashtextextended('atum.device-services:'||p_owner::text,0));
  select m.* into a from atum.matrix_agents m join atum.assistants s
    on s.principal=m.principal and s.owner_principal=m.owner and s.status='active'
    join atum.principals ap on ap.id=m.principal and ap.kind='agent' and ap.state='active'
    where m.owner=p_owner and m.principal=p_agent and m.app_id is null for update of m;
  if not found then raise exception 'matrix_not_found'; end if;
  select * into replay from atum_private.matrix_execution_policy_requests
    where owner=p_owner and request_id=v_request_id for update;
  if found then
    if replay.agent<>p_agent or replay.request_hash<>request_hash then
      return '{"_executionPolicyError":{"reason":"request_conflict"}}'::jsonb;
    end if;
    return replay.result;
  end if;
  select * into p from atum_private.matrix_execution_policies
    where owner=p_owner and agent=p_agent for update;
  if found then current_revision:=p.revision; end if;
  if expected_revision<>current_revision then
    return jsonb_build_object('_executionPolicyError',jsonb_build_object(
      'reason','revision_conflict','revision',current_revision));
  end if;
  select coalesce(array_agg(i.destination order by case when i.destination='cloud' then 0 else 1 end,
      i.destination),array['cloud']::text[]) into v_inventory
    from atum_private.matrix_execution_inventory(p_owner,p_agent) i;
  if cardinality(v_order)<>cardinality(v_inventory)
    or not v_order<@v_inventory or not v_inventory<@v_order then
    return jsonb_build_object('_executionPolicyError',jsonb_build_object(
      'reason','inventory_changed','revision',current_revision));
  end if;
  next_revision:=current_revision+1;
  insert into atum_private.matrix_execution_policies(agent,owner,revision,destination_order,disabled,
      legacy_answering_mode,updated_at)
    values(p_agent,p_owner,next_revision,v_order,v_disabled,a.answering_mode,v_now)
    on conflict(agent) do update set revision=excluded.revision,destination_order=excluded.destination_order,
      disabled=excluded.disabled,updated_at=excluded.updated_at
    returning * into p;
  -- Saved policy becomes the single writer. 0238: the compatibility field follows it: 'cloud' while the
  -- cloud destination is enabled (the legacy cloud entry points stay open for a fallback), 'local' once
  -- the owner has turned cloud off; a flip to 'local' waits for a busy cloud turn (the lease gate finishes
  -- it).  matrix_answering_fenced keeps local entry points open for policy-backed agents. No executor is
  -- revoked here.
  perform atum_private.matrix_policy_answering_sync(p_owner,p_agent);
  result:=jsonb_build_object('profile','atum.execution-policy/1','agentPrincipal',p_agent,
    'revision',next_revision,'source','saved','order',to_jsonb(v_order),'disabled',to_jsonb(v_disabled));
  insert into atum_private.matrix_execution_policy_requests(owner,request_id,agent,request_hash,result,created_at)
    values(p_owner,v_request_id,p_agent,request_hash,result,v_now);

  -- An all-disabled policy may drop only an idle term. A taken/dispatched turn
  -- keeps its exact term until completion, Stop or authority loss.
  select * into l from atum_private.matrix_executor_leases
    where owner=p_owner and agent=p_agent and expires_at>v_now for update;
  if found then
    current_busy:=atum_private.matrix_cloud_holder_busy(p_agent,l.executor,l.token);
    if not current_busy and cardinality(v_disabled)=cardinality(v_inventory) then
      delete from atum_private.matrix_executor_leases where agent=p_agent and token=l.token;
      delete from atum_private.cloud_file_lease_attestations where agent=p_agent and lease_token=l.token;
    end if;
  end if;
  return result;
end $$;

-- (f) A turn's completion passes its outcome to the settlement (0222's body; the settle call only).
create or replace function atum.cloud_controller_invocation_pre_0224(p_controller uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments; r jsonb; b jsonb; raw bytea; token text; token_digest text; key text; subject jsonb;
  grant_expiry timestamptz; access jsonb; policy atum_private.cloud_dispatch_policy; receipts jsonb; v_reservation uuid; v_invocation uuid;
  effective_input jsonb:=p_input; existing_task jsonb;
  task_call boolean:=p_input ? 'task'; capability text; v_outcome text;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object' or p_input->'protocol'<>'3'::jsonb
    or p_input->>'operation' not in ('claim','dispatch','complete','published')
    or coalesce(p_input->>'executorId','') !~ '^[0-9a-fA-F-]{36}$'
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in
      ('operation','executorId','roomId','eventId','requestHash','senderDevice','protocol','admission','leaseToken','invocationId','publishedEvent','outcome','usage','task'))
  then raise exception 'matrix_invalid'; end if;
  if p_input->>'operation'='complete' and (p_input->>'outcome' not in ('answered','stopped','failed','uncertain')
      or jsonb_typeof(p_input->'usage')<>'object' or coalesce((p_input->'usage'->>'computeSeconds')::integer,-1)<0
      or exists(select 1 from jsonb_object_keys(p_input->'usage') k where k<>'computeSeconds')) then raise exception 'matrix_invalid'; end if;
  if not atum_private.cloud_owner_serial((select owner from atum_private.cloud_enrollments where executor=(p_input->>'executorId')::uuid and controller=p_controller)) then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  select * into e from atum_private.cloud_enrollments where executor=(p_input->>'executorId')::uuid and controller=p_controller for update;
  if not found or e.kind<>'cloud' or e.state<>'active' or e.trust<>'trusted' then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  -- Agent Home commits a previously dispatched item by invocation id and does not
  -- duplicate the task envelope. Recover it only from that exact durable row; new
  -- claims and dispatches must still present the authenticated Matrix binding.
  if not task_call and p_input->>'operation' in ('complete','published') then
    select i.task_binding into existing_task from atum.matrix_invocations i
      where i.owner=e.owner and i.agent=e.agent and i.room=p_input->>'roomId'
        and i.event=p_input->>'eventId' and i.fence=(p_input->>'invocationId')::uuid;
    if existing_task is not null then
      effective_input:=p_input||jsonb_build_object('task',existing_task);
      task_call:=true;
    end if;
  end if;
  access:=atum.cloud_entitlement(e.owner);
  if access->>'effective'='none' then raise exception 'matrix_denied' using detail=coalesce(access->>'reason','entitlement_required'); end if;
  if not atum_private.cloud_consent_current(e.owner,e.kind,e.disclosure_version) then raise exception 'matrix_denied' using detail='consent_required'; end if;
  if p_input->>'operation' in ('claim','dispatch') and exists(select 1 from atum_private.cloud_turn_stops s
    where s.owner=e.owner and s.agent=e.agent and s.room=p_input->>'roomId' and s.event=p_input->>'eventId') then
    raise exception 'matrix_denied' using detail='stopped'; end if;
  if p_input->>'operation'='dispatch' then
    select * into policy from atum_private.cloud_dispatch_policy where singleton and active for share;
    if not found then raise exception 'matrix_denied' using detail='capacity_unavailable'; end if;
  end if;
  if task_call then
    r:=atum_private.matrix_agent_task_invocation(e.owner,(effective_input-'protocol'-'outcome'-'usage')||jsonb_build_object('protocol',2),true);
    capability:='agent-task';
  else
    r:=atum_private.matrix_invocation_selected(e.owner,(p_input-'protocol'-'outcome'-'usage')||jsonb_build_object('protocol',2),true);
    capability:='cloud-hermes-turn';
  end if;
  if r ? '_cloudError' then return r; end if;
  if p_input->>'operation'='complete' then
    v_invocation:=(r->>'invocationId')::uuid;
    select g.reservation into v_reservation from atum_private.cloud_model_grants g where g.invocation=v_invocation for update;
    if v_reservation is null then raise exception 'matrix_denied' using detail='reservation_missing'; end if;
    select coalesce(jsonb_agg(jsonb_build_object('requestKey',request_key,'chargedMicroProtons',charged_micro_protons) order by request_key),'[]'::jsonb)
      into receipts from atum.cloud_admission_model_calls where reservation=v_reservation;
    -- 0238 (R3 billing): a turn that ends without a delivered answer releases its reservation instead of charging it.
    perform atum_private.cloud_admission_settle_outcome(v_reservation,'complete:'||v_invocation::text,receipts,(p_input->'usage'->>'computeSeconds')::integer,p_input->>'outcome');
    insert into atum_private.cloud_invocation_outcomes(invocation,outcome,compute_seconds)
      values(v_invocation,p_input->>'outcome',(p_input->'usage'->>'computeSeconds')::integer)
      on conflict(invocation) do nothing;
    -- Answer with the outcome that was recorded (a repeat with another outcome never gets here: the settlement
    -- refuses it), not with what this call said.
    select o.outcome into v_outcome from atum_private.cloud_invocation_outcomes o where o.invocation=v_invocation;
    return (r-'capability') || jsonb_build_object('capability',capability,'outcome',v_outcome);
  end if;
  if p_input->>'operation'<>'dispatch' then return (r-'capability') || jsonb_build_object('capability',capability); end if;
  subject:=case when task_call then jsonb_build_object('kind','agent-task','taskId',effective_input->'task'->>'task_id')
    else jsonb_build_object('kind','turn','roomId',p_input->>'roomId','eventId',p_input->>'eventId') end;
  key:=case when task_call then 'agent-task:'||(effective_input->'task'->>'task_id')||':'||e.agent::text
    else 'turn:'||(p_input->>'roomId')||':'||(p_input->>'eventId')||':'||e.agent::text end;
  b:=atum.cloud_admission_reserve(e.owner,e.agent,subject,key,policy.model_ceiling_micro_protons,policy.compute_seconds);
  if b->>'state'<>'reserved' then raise exception 'matrix_denied' using detail=coalesce(b->>'reason','budget_exhausted'); end if;
  raw:=extensions.gen_random_bytes(32);
  token:=replace(translate(encode(raw,'base64'),'+/','-_'),'=','');
  token_digest:=encode(extensions.digest(token,'sha256'),'hex');
  grant_expiry:=to_timestamp((r->>'expiresAt')::bigint/1000.0);
  insert into atum_private.cloud_model_grants(token_digest,owner,agent,enrollment,executor,controller,invocation,reservation,lease_token,aliases,ceiling_micro_protons,funding,expires_at)
    values(token_digest,e.owner,e.agent,e.id,e.executor,e.controller,(r->>'invocationId')::uuid,(b->>'reservationId')::uuid,(p_input->>'leaseToken')::uuid,
      policy.aliases,(b->>'ceilingMicroProtons')::bigint,b->>'funding',grant_expiry);
  return (r-'capability') || jsonb_build_object('capability',capability,
    'grants',jsonb_build_object('model',jsonb_build_object('token',token,'expiresAt',(r->>'expiresAt')::bigint,'aliases',policy.aliases,
      'ceilingMicroProtons',(b->>'ceilingMicroProtons')::bigint,'funding',b->>'funding')),
    'budget',jsonb_build_object('reservationId',b->>'reservationId','funding',b->>'funding','ceilingMicroProtons',(b->>'ceilingMicroProtons')::bigint,
      'computeSeconds',(b->>'computeSeconds')::integer,'firstAdmission',(b->>'firstAdmission')::boolean));
end $$;

-- (f) A scheduled occurrence's completion likewise (0181's body; the settle call only).
create or replace function atum_private.cloud_occurrence_complete(p_agent uuid,p_occurrence uuid,p_outcome text,p_compute integer) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare o atum_private.cloud_occurrences; receipts jsonb; v_transaction uuid;
begin
  if p_outcome is null or p_outcome not in ('answered','stopped','failed','uncertain') or p_compute is null or p_compute not between 0 and 86400
    then raise exception 'matrix_invalid' using detail='invalid'; end if;
  select * into o from atum_private.cloud_occurrences where agent=p_agent and id=p_occurrence for update;
  if not found then raise exception 'matrix_not_found'; end if;
  if o.state='completed' then return atum_private.cloud_occurrence_json(o); end if;
  if o.state<>'dispatched' then raise exception 'matrix_denied' using detail='wrong_state'; end if;
  select coalesce(jsonb_agg(jsonb_build_object('requestKey',request_key,'chargedMicroProtons',charged_micro_protons) order by request_key),'[]'::jsonb)
    into receipts from atum.cloud_admission_model_calls where reservation=o.reservation;
  -- 0238 (R3 billing): as a turn's completion, the outcome decides whether the reservation is charged.
  perform atum_private.cloud_admission_settle_outcome(o.reservation,'complete:'||o.id::text,receipts,p_compute,p_outcome);
  insert into atum_private.cloud_invocation_outcomes(invocation,outcome,compute_seconds) values(o.id,p_outcome,p_compute)
    on conflict(invocation) do nothing;
  update atum.matrix_invocations set state='completed',transaction_id=coalesce(transaction_id,gen_random_uuid())
    where fence=o.id and agent=o.agent returning transaction_id into v_transaction;
  if v_transaction is null then raise exception 'matrix_denied' using detail='wrong_state'; end if;
  update atum_private.cloud_occurrences set state='completed',outcome=p_outcome,transaction_id=v_transaction,updated_at=clock_timestamp()
    where id=o.id returning * into o;
  return atum_private.cloud_occurrence_json(o);
end $$;

-- ── (b) The off switch ────────────────────────────────────────────────────────────────

create function atum.matrix_execution_policy_off(p_owner uuid,p_agent uuid,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum.matrix_agents; p atum_private.matrix_execution_policies; replay atum_private.matrix_execution_policy_requests;
  v_request_id uuid; expected_revision bigint; current_revision bigint:=0; request_hash text; result jsonb;
  v_now timestamptz:=clock_timestamp(); v_rows integer;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('requestId','expectedRevision'))
    or not (p_input ?& array['requestId','expectedRevision'])
    or coalesce(p_input->>'requestId','') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
    or jsonb_typeof(p_input->'expectedRevision')<>'number'
    or coalesce(p_input->>'expectedRevision','') !~ '^(0|[1-9][0-9]{0,15})$'
    or (p_input->>'expectedRevision')::numeric>9007199254740991
  then raise exception 'matrix_invalid' using detail='invalid'; end if;
  v_request_id:=(p_input->>'requestId')::uuid;
  expected_revision:=(p_input->>'expectedRevision')::bigint;
  request_hash:=encode(extensions.digest(convert_to(p_input::text,'utf8'),'sha256'),'hex');

  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  perform pg_advisory_xact_lock(hashtextextended(
    'atum.execution-policy-request:'||p_owner::text||':'||v_request_id::text,0));
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.answering:'||p_agent::text,0));
  select m.* into a from atum.matrix_agents m join atum.assistants s
    on s.principal=m.principal and s.owner_principal=m.owner and s.status='active'
    join atum.principals ap on ap.id=m.principal and ap.kind='agent' and ap.state='active'
    where m.owner=p_owner and m.principal=p_agent and m.app_id is null for update of m;
  if not found then raise exception 'matrix_not_found'; end if;
  select * into replay from atum_private.matrix_execution_policy_requests
    where owner=p_owner and request_id=v_request_id for update;
  if found then
    if replay.agent<>p_agent or replay.request_hash<>request_hash then
      return '{"_executionPolicyError":{"reason":"request_conflict"}}'::jsonb;
    end if;
    return replay.result;
  end if;
  select * into p from atum_private.matrix_execution_policies where owner=p_owner and agent=p_agent for update;
  if found then current_revision:=p.revision; end if;
  if expected_revision<>current_revision then
    return jsonb_build_object('_executionPolicyError',jsonb_build_object('reason','revision_conflict','revision',current_revision));
  end if;
  if found then
    -- A cloud turn in flight must commit first, as the legacy cloud-to-local switch requires.  Only a live cloud
    -- term's turn counts: a 'taken' row left by a term that is gone cannot be committed and must not freeze the agent.
    if atum_private.matrix_cloud_turn_in_flight(p_agent,v_now) then
      raise exception 'matrix_conflict' using errcode='PT409',detail='queue_busy';
    end if;
    delete from atum_private.matrix_execution_policies where owner=p_owner and agent=p_agent;
    delete from atum_private.matrix_watchdog_holds where agent=p_agent;
    -- The idle cloud term goes (the legacy path would refuse it as local_answering anyway); a Mac's term stays and
    -- the legacy local path serves it as it did before the policy.
    delete from atum_private.cloud_file_lease_attestations t using atum.matrix_executors x
      where t.agent=p_agent and x.id=t.executor and x.kind='cloud';
    delete from atum_private.matrix_executor_leases l using atum.matrix_executors x
      where l.agent=p_agent and x.id=l.executor and x.kind='cloud';
    update atum.matrix_agents set answering_mode='local',answering_mode_changed_at=v_now
      where principal=p_agent and answering_mode<>'local';
    get diagnostics v_rows=row_count;
    if v_rows=1 then
      insert into atum_private.matrix_answering_changes(owner,agent,from_mode,to_mode,revoked_executors,changed_at)
        values(p_owner,p_agent,'cloud','local',0,v_now);
    end if;
  end if;
  result:=atum_private.matrix_execution_policy_snapshot(p_owner,p_agent);
  insert into atum_private.matrix_execution_policy_requests(owner,request_id,agent,request_hash,result,created_at)
    values(p_owner,v_request_id,p_agent,request_hash,result,v_now);
  return result;
end $$;

-- ── (e) The watchdog ──────────────────────────────────────────────────────────────────

create function atum.cloud_watchdog_run(p_dry_run boolean default false) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare pol atum_private.matrix_failover_policy; cand record; l atum_private.matrix_executor_leases;
  v_stall interval; v_reason text; v_waiting integer; v_busy boolean; v_dest text; v_alt boolean; v_disabled text[]; v_snap jsonb;
  v_idle timestamptz; v_res uuid; v_inv uuid;
  n_considered integer:=0; n_stopped integer:=0; n_would integer:=0; n_no_alt integer:=0; n_locked integer:=0; n_errors integer:=0;
  v_decisions jsonb:='[]'::jsonb;
begin
  select * into pol from atum_private.matrix_failover_policy where singleton;
  if not found or (not pol.watchdog_enabled and not coalesce(p_dry_run,false)) then
    return jsonb_build_object('profile','atum.watchdog/1','enabled',coalesce(pol.watchdog_enabled,false),'dryRun',false,
      'considered',0,'stopped',0,'wouldStop',0,'noAlternative',0,'skippedLocked',0,'errors',0);
  end if;
  -- A cron tick must never wait long on a lease path.
  perform set_config('lock_timeout','2s',true);
  v_stall:=make_interval(mins=>pol.stall_minutes);
  -- Retention.  A dry run changes nothing, so it does not run it.
  if not coalesce(p_dry_run,false) then
    delete from atum_private.matrix_watchdog_holds where held_until<clock_timestamp()-interval '1 day';
    delete from atum_private.matrix_watchdog_events where at<clock_timestamp()-interval '30 days';
  end if;
  for cand in
    select l0.agent,l0.owner,l0.token
    from atum_private.matrix_executor_leases l0
    join atum.matrix_executors x on x.id=l0.executor and x.kind='cloud'
    where l0.expires_at>clock_timestamp() and l0.acquired_at<=clock_timestamp()-v_stall
      and exists(select 1 from atum_private.matrix_execution_policies p where p.agent=l0.agent and p.owner=l0.owner)
    order by l0.acquired_at,l0.agent limit pol.max_agents_per_run
  loop
    n_considered:=n_considered+1;
    begin
      -- The lease paths take the owner serial, then the agent's answering lock; so does this, but it never waits
      -- for the answering lock (a lease call in flight means the agent is being served right now).
      if not atum_private.cloud_owner_serial(cand.owner) then continue; end if;
      if not pg_try_advisory_xact_lock(hashtextextended('atum.answering:'||cand.agent::text,0)) then
        n_locked:=n_locked+1; continue;
      end if;
      select * into l from atum_private.matrix_executor_leases
        where agent=cand.agent and token=cand.token and expires_at>clock_timestamp() for update;
      if not found then continue; end if;
      v_busy:=atum_private.matrix_cloud_holder_busy(l.agent,l.executor,l.token);
      v_reason:=null; v_waiting:=null; v_res:=null; v_inv:=null;
      if not v_busy then
        -- A message is takeable once the term holds the agent AND the holder is idle (the turn before it has
        -- ended); wait is counted from the latest of those, never from when it was merely queued.  v_idle is null for
        -- a holder that has settled nothing and committed nothing; GREATEST skips a NULL argument (it is NULL only when
        -- all are), so the wait is then counted from the message and the term.
        v_idle:=atum_private.cloud_holder_idle_since(l.agent,l.executor,l.token);
        select floor(extract(epoch from (clock_timestamp()-greatest(q.enqueued_at,l.acquired_at,v_idle))))::integer into v_waiting
          from atum_private.cloud_agent_queue q
          where q.agent_principal=l.agent and q.source='matrix' and q.state='queued'
            and greatest(q.enqueued_at,l.acquired_at,v_idle)<=clock_timestamp()-v_stall
          order by q.enqueued_at limit 1;
        if found then
          v_reason:='queued_untaken';
        else
          select floor(extract(epoch from (clock_timestamp()-q.taken_at)))::integer into v_waiting
            from atum_private.cloud_agent_queue q
            where q.agent_principal=l.agent and q.source='matrix' and q.state='taken' and not q.dispatched
              and q.taken_at>=l.acquired_at and q.taken_at<=clock_timestamp()-v_stall
            order by q.taken_at limit 1;
          if found then v_reason:='take_stalled'; end if;
        end if;
      else
        select floor(extract(epoch from (clock_timestamp()-greatest(r.created_at,l.acquired_at))))::integer,r.id,i.fence
          into v_waiting,v_res,v_inv
          from atum.matrix_invocations i
          join atum_private.cloud_model_grants g on g.invocation=i.fence
          join atum.cloud_admission_reservations r on r.id=g.reservation
          where i.agent=l.agent and i.executor=l.executor and i.lease_token=l.token and i.state='dispatched'
            and i.expires_at>clock_timestamp() and r.state='open'
            and greatest(r.created_at,l.acquired_at)<=clock_timestamp()-v_stall
            and not exists(select 1 from atum.cloud_admission_model_calls c where c.reservation=r.id)
          order by r.created_at limit 1;
        if found then v_reason:='dispatch_stalled'; end if;
      end if;
      if v_reason is null then continue; end if;
      v_dest:=atum_private.matrix_execution_destination(l.owner,l.agent,l.executor);
      if v_dest is null then continue; end if;
      v_snap:=atum_private.matrix_execution_policy_snapshot(l.owner,l.agent);
      select coalesce(array_agg(value),array[]::text[]) into v_disabled from jsonb_array_elements_text(v_snap->'disabled');
      -- The next destination: another enabled one that is eligible and idle right now.
      select exists(select 1 from atum_private.matrix_execution_inventory(l.owner,l.agent) i
        where i.destination<>v_dest and i.eligible and i.executor is not null and i.activity='idle'
          and not (i.destination=any(v_disabled))) into v_alt;
      if not v_alt then n_no_alt:=n_no_alt+1; continue; end if;
      if coalesce(p_dry_run,false) then
        n_would:=n_would+1;
        v_decisions:=v_decisions||jsonb_build_object('agent',l.agent,'destination',v_dest,'reason',v_reason,'waitingSeconds',v_waiting);
        continue;
      end if;
      -- A stalled dispatched turn ends with the stop: settle it (released, outcome 'uncertain') before the term goes.  If
      -- it has made a model call since the watchdog looked it is no longer stalled, and nothing is stopped.
      if v_reason='dispatch_stalled' and not atum_private.cloud_watchdog_release_turn(v_res,v_inv) then continue; end if;
      delete from atum_private.matrix_executor_leases where agent=l.agent and token=l.token;
      delete from atum_private.cloud_file_lease_attestations where agent=l.agent and lease_token=l.token;
      insert into atum_private.matrix_watchdog_holds(agent,destination,held_until,reason)
        values(l.agent,v_dest,clock_timestamp()+make_interval(mins=>pol.hold_minutes),v_reason)
        on conflict(agent,destination) do update set held_until=excluded.held_until,reason=excluded.reason,created_at=clock_timestamp();
      insert into atum_private.matrix_watchdog_events(owner,agent,destination,reason,waiting_seconds)
        values(l.owner,l.agent,v_dest,v_reason,greatest(coalesce(v_waiting,0),0));
      n_stopped:=n_stopped+1;
    exception
      when lock_not_available then n_locked:=n_locked+1;
      when others then
        n_errors:=n_errors+1;
        raise warning 'atum.cloud_watchdog_run: an agent was skipped (sqlstate %)',sqlstate;
    end;
  end loop;
  return jsonb_build_object('profile','atum.watchdog/1','enabled',pol.watchdog_enabled,'dryRun',coalesce(p_dry_run,false),
    'stallMinutes',pol.stall_minutes,'holdMinutes',pol.hold_minutes,'considered',n_considered,'stopped',n_stopped,
    'wouldStop',n_would,'noAlternative',n_no_alt,'skippedLocked',n_locked,'errors',n_errors)
    ||case when coalesce(p_dry_run,false) then jsonb_build_object('decisions',v_decisions) else '{}'::jsonb end;
end $$;

-- ── Grants ────────────────────────────────────────────────────────────────────────────

revoke all on function
  atum_private.matrix_lease_attempts_streak(),
  atum_private.matrix_execution_dwelled(uuid,timestamptz),
  atum_private.matrix_watchdog_held(uuid,text,timestamptz),
  atum_private.matrix_policy_cloud_first(uuid,uuid),
  atum_private.matrix_execution_lapse(uuid,uuid,jsonb,boolean),
  atum_private.cloud_outcome_undelivered(text),
  atum_private.matrix_cloud_turn_in_flight(uuid,timestamptz),
  atum_private.cloud_answer_published(uuid),
  atum_private.matrix_policy_answering_sync(uuid,uuid),
  atum_private.cloud_admission_settle_outcome(uuid,text,jsonb,integer,text),
  atum_private.cloud_watchdog_release_turn(uuid,uuid),
  atum_private.cloud_holder_idle_since(uuid,uuid,uuid)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
-- The replaced bodies keep the privileges they had (create or replace); only the new entry points are granted.
-- The off switch is the Shell's (and an operator's) call, so the service role may execute it.  The watchdog is
-- called by pg_cron (as the job's owner, postgres) and by an operator: no API role executes it.
revoke all on function atum.matrix_execution_policy_off(uuid,uuid,jsonb),atum.cloud_watchdog_run(boolean)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.matrix_execution_policy_off(uuid,uuid,jsonb) to service_role;

-- ── The schedule ──────────────────────────────────────────────────────────────────────
-- pg_cron is installed in production and runs atum-cloud-admission-expiry the same way.  The job is a no-op
-- until matrix_failover_policy.watchdog_enabled is set.  An environment without pg_cron keeps the function
-- for whatever runner it has.
do $$
declare v_job bigint;
begin
  if exists(select 1 from pg_extension where extname = 'pg_cron') then
    select jobid into v_job from cron.job where jobname = 'atum-cloud-watchdog' limit 1;
    if v_job is not null then perform cron.unschedule(v_job); end if;
    perform cron.schedule('atum-cloud-watchdog', '* * * * *', 'select atum.cloud_watchdog_run()');
  end if;
end $$;

commit;
