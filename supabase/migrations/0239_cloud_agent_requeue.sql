-- 0239: a dispatched cloud turn can be put back in the queue, and the next holder resumes it (reliability program R3, cloud half).
--
-- A cloud turn that is dispatched and then ends without an answer (a controller restart, a lost host, a Hermes failure) used to stay
-- `taken` and `dispatched` until the next term abandoned it with "couldn't confirm": nobody could run it again. The controller
-- (atum-app `fix/r3-cloud-resume`, packages/cloud-controller) now decides, from what the spent run is known to have done, to put the
-- message back silently, put it back with the facts, or tell the owner once. It needs four things of the platform
-- (docs/session-logs/2026-10-17-r3-cloud-resume.md, "The platform request"), contract atum.agent-home/1.3:
--
--   1. `requeue` on POST .../cloud/controller/agent: {executorId, operation:'requeue', seq, leaseToken, leaseGeneration,
--      invocationId | occurrenceId, effect: none|read_only|side_effect_possible, tools[<=12 names]} -> {seq, state:'queued', attempt}.
--      The caller needs the agent's current lease and generation (the writer fence of commit and abandon) but the item may have been
--      taken by ANY earlier term: a stale item is the main use. The item must be `taken` and `dispatched` for exactly that invocation or
--      occurrence; at most two requeues per message; refused (409 wrong_state) after the owner's Stop. The spent run's reservation is
--      settled in the same transaction as the abandon of a dispatched item settles it (outcome `uncertain`, no compute: 0238 releases
--      it, unless an answer was published, which is charged), its model grant is deleted (the token can never be used again), no
--      outbox row and no transaction id are minted. The ledger row goes `dispatched -> claimed` under a NEW fence with a lapsed claim
--      and its admission and lease token cleared (an occurrence goes `dispatched -> claimed`, keeps its ID, and whichever term takes the
--      item next may dispatch it: that dispatch no longer insists on the claiming term's lease token, and a put-back occurrence is a
--      resumed run, never a missed start); the queue item goes `taken -> queued`, keeps its seq, and its enqueued_at restarts. A repeat
--      of an applied requeue is answered with what was recorded.
--   2. `resume: {attempt, effect, tools}` on every response about the message from the next claim on, on `recover`, and on the
--      occurrence's responses. The invocation route already returns it from the participant function (0237); this migration adds it to
--      `recover` and to the occurrence JSON, and admits the next dispatch under a reservation key of its own attempt.
--   3. `commit` by the current term of an earlier term's DISPATCHED item of the same invocation or occurrence (adopt): the answer an old
--      term produced just before a restart is delivered, not lost. The item is re-stamped to the current term.
--   4. `release` of an earlier term's UNDISPATCHED item, whoever took it.
--
-- The watchdog (0238) may already have ended a stalled turn as `uncertain` with no answer. Such a turn (ledger `completed`, outcome
-- `uncertain`, no outbox row, no published event) can be requeued too; that is how the stop of a stalled turn becomes a resume.
--
-- Bodies replaced (production's byte for byte once 0236-0238 are applied; md5 pinned below, checked before and after):
--   atum_private.cloud_admission_settle_outcome (0238): an undelivered end that meets the expiry fence is credited back (see below);
--   atum.cloud_controller_agent (0182): the operation, its fences, the two relaxations;
--   atum.cloud_controller_invocation_pre_0224 (0222 as 0238 left it): the reservation key of a requeued attempt, and the lease the
--     completion of a put-back item's run must name (below);
--   atum_private.cloud_controller_occurrence_pre_0226 (0215): the same key for an occurrence, two conditions of its dispatch, and the
--     refusal of `complete` for a put-back occurrence (below);
--   atum_private.cloud_occurrence_json (0181) and atum.cloud_controller_invocation_result (0159): `resume`.
-- New: atum_private.cloud_requeues (what was settled and why, one row per requeue; no content), `requeues` on the queue and occurrence
-- rows, `resume_effect` / `resume_tools` on the occurrence row, and atum_private.cloud_requeue_credit (the credit below, which the
-- settlement of any undelivered end calls as well as `requeue`).
--
-- Three things an independent verifier found (2026-10-17), all fixed inside this migration:
--   * The occurrences route's `complete` carries no lease and an occurrence keeps its ID across a requeue, so a zombie holding the
--     controller's credential could complete the NEW run of a put-back occurrence as `failed` (releasing its money) and the current
--     term's answer would then go out free. That route now refuses `complete` for an occurrence with requeues > 0 unless it is only a
--     replay (already completed). The controller completes a put-back occurrence through the agent home's `commit`, which the lease token,
--     the lease generation and the queue item fence.
--   * A spent reservation that is past its deadline when the requeue lands is closed by the expiry fence (0158), which charges every
--     unbilled call at its ceiling and the whole compute hold (1,800 s in production's policy): either the settle inside `requeue` takes
--     that branch or a sweeper already did. The owner would pay for the failed run and again for its re-run. `requeue` now credits back,
--     once and through the ledger's own primitives, exactly what that fence settlement charged (never for a turn whose answer was
--     published), and the log row records it (credited_*). A release (0238) and a measured settlement are untouched.
--   * The same expiry fence charged every OTHER undelivered turn whose end arrived late. 0238's atum_private.cloud_admission_settle_outcome
--     takes its expiry branch before it looks at the outcome, so a turn that ended `failed` or `uncertain` (a completion, or the abandon of
--     a dispatched item, which reports `uncertain`) after the reservation's deadline was closed by the fence and charged, and one a sweeper
--     (every minute in production) had already closed conflicted on the fence's key: the completion was refused, the item stayed stuck,
--     and the owner stayed charged. The settlement now credits an undelivered end back in all three states (open inside the deadline:
--     0238's release, unchanged; open past it: the fence's close, then the credit; already closed by the fence: the credit), once, never
--     for a published answer, under any key. `answered` and `stopped` ends are untouched. The credit is the same helper as the requeue's.
--
-- Muse Spark 1.3's review of 2026-10-18 (DO NOT SHIP), fixed inside this migration (session log, "Muse review round"):
--   * BLOCKER. A put-back message keeps its ledger row under a NEW fence that `recover` hands to anyone holding the controller's credential
--     and the executor ID, and the invocations route's `complete` is fenced by that fence alone. A process of an earlier term (a zombie)
--     could end the NEW run as `failed`, releasing its money, so the current term's commit was refused (`cloud_request_conflict`), its
--     answer lost and the queue item left `taken` and `dispatched` for good (counting toward the live caps). Now `complete` on that route
--     for a put-back message that is not completed yet needs the agent's CURRENT lease (this executor's, unexpired); the agent home's
--     `commit` and `abandon` complete through the same function with the lease they have already proved, so they are unchanged, and a
--     replay of a completed turn is answered as before. (The occurrences route's `complete` has no lease to name: it refuses, above.)
--   * A repeat of a requeue returned the recorded result whatever the item had done since (a stale attempt 1 / `queued` after a second
--     requeue or after the answer). It does only while the item is where that requeue left it (queued or taken again, not dispatched, on that
--     attempt), for messages as for occurrences; an obsolete retry meets the ordinary guards (409 `not_taken` / `wrong_state`).
--   * The guard accepted two participant bodies (0237 leaves `0c901979...` over the 0146 body and `cfe6f279...` over 0235's); this
--     migration sits on 0235-0238, so only the second is accepted.
--   * Not changed, finding rejected: the trial branch of the credit has no reversal to honour (below).
--
-- Muse Spark 1.3's follow-up review of 2026-10-18 (DO NOT SHIP, one blocker), fixed inside this migration:
--   * BLOCKER. The same zombie against a put-back OCCURRENCE. An occurrence keeps its ID and its next dispatch inserts a NEW ledger row
--     keyed by that ID (known to every earlier term, no `recover` needed) with no `requeues` of its own: the count lives on the occurrence.
--     The lease guard above looked at the ledger row alone, so the invocations route's `complete` ended that run as `failed` for a caller
--     with no lease or an old one, and the current term's commit then conflicted (answer lost, queue item stranded). The guard now asks
--     both places that keep the count, the ledger row and the occurrence the row is keyed by, so a put-back item's run is fenced whichever
--     way its row was made. A never-put-back run, a replay of a completed one and the agent home's commit / abandon are unchanged.
--
-- Rollback: supabase/rollbacks/0239_cloud_agent_requeue.down.sql (refuses while a requeued message awaits its next dispatch; restores
-- 0238's settlement byte for byte).
-- Runbook: docs/operations/2026-10-17-r3-cloud-platform-ops.md.
begin;
set local lock_timeout = '10s';

do $guard$
begin
  if to_regclass('atum_private.cloud_requeues') is not null
    or exists(select 1 from pg_attribute where attrelid='atum_private.cloud_agent_queue'::regclass and attname='requeues' and not attisdropped)
    or exists(select 1 from pg_attribute where attrelid='atum_private.cloud_occurrences'::regclass
      and attname in ('requeues','resume_effect','resume_tools') and not attisdropped)
  then raise exception '0239 refused: the cloud requeue objects already exist'; end if;
  -- 0237 (the Mac requeue ledger) put the counters and the resume facts on the invocation row and made the participant function return
  -- them on every grant. The cloud's claim, dispatch and recover rely on both.
  if (select count(*) from pg_attribute where attrelid='atum.matrix_invocations'::regclass
      and attname in ('requeues','resume_effect','resume_tools') and not attisdropped) <> 3
  then raise exception '0239 refused: 0237 (the requeue ledger) is not applied'; end if;
  -- 0237 accepts two bodies because it is written for databases with and without 0235 (rotation-safe leases): `0c901979...` is what it
  -- leaves over the 0146 body (no 0235), `cfe6f279...` what it leaves over 0235's. 0239 is written on top of 0235-0238 (the runbook
  -- applies 0236, 0237, 0238 and then this, in a lineage where 0235 is already in), so only the 0235-based body can be here; a database
  -- holding the other one is not the state this migration was reviewed against and is refused.
  if md5((select prosrc from pg_proc where oid=to_regprocedure('atum.matrix_participant_invocation(uuid,jsonb,uuid,uuid)'))) is distinct from 'cfe6f279b071248adc44b9410191ea9f'
  then raise exception '0239 refused: atum.matrix_participant_invocation is not the reviewed 0237 body over 0235'; end if;
  -- 0238 (R5): the settlement that releases an undelivered turn, and the answer test it uses.
  if md5((select prosrc from pg_proc where oid=to_regprocedure('atum_private.cloud_admission_settle_outcome(uuid,text,jsonb,integer,text)'))) is distinct from '6062677acd9b2ded83cd1b5f1196b85f'
    or to_regprocedure('atum_private.cloud_answer_published(uuid)') is null
  then raise exception '0239 refused: 0238 (the settlement outcome) is not applied or changed after review'; end if;
  if md5((select prosrc from pg_proc where oid=to_regprocedure('atum.cloud_controller_agent(uuid,text,uuid,jsonb)'))) is distinct from 'a48df2b8124246050a5af098fc9a9aea'
  then raise exception '0239 apply refused: atum.cloud_controller_agent changed after review'; end if;
  if md5((select prosrc from pg_proc where oid=to_regprocedure('atum.cloud_controller_invocation_pre_0224(uuid,jsonb)'))) is distinct from '1943420434d37931ef12e5dcd995f5a3'
  then raise exception '0239 apply refused: atum.cloud_controller_invocation_pre_0224 changed after review'; end if;
  if md5((select prosrc from pg_proc where oid=to_regprocedure('atum_private.cloud_controller_occurrence_pre_0226(uuid,text,uuid,jsonb)'))) is distinct from '239281e5d108422354d6aacee9a62085'
  then raise exception '0239 apply refused: atum_private.cloud_controller_occurrence_pre_0226 changed after review'; end if;
  if md5((select prosrc from pg_proc where oid=to_regprocedure('atum_private.cloud_occurrence_json(atum_private.cloud_occurrences)'))) is distinct from '48b741f74bf4551dfb0f553cd7f171c3'
  then raise exception '0239 apply refused: atum_private.cloud_occurrence_json changed after review'; end if;
  if md5((select prosrc from pg_proc where oid=to_regprocedure('atum.cloud_controller_invocation_result(uuid,uuid,text,text,text,text)'))) is distinct from '579d836a1042cb6d4fd70b73e8fd42bb'
  then raise exception '0239 apply refused: atum.cloud_controller_invocation_result changed after review'; end if;
end $guard$;

-- ── The counters, and the log ─────────────────────────────────────────────────────────────────────
alter table atum_private.cloud_agent_queue
  add column requeues smallint not null default 0 check (requeues between 0 and 2);
alter table atum_private.cloud_occurrences
  add column requeues smallint not null default 0 check (requeues between 0 and 2),
  add column resume_effect text check (resume_effect in ('none','read_only','side_effect_possible')),
  add column resume_tools text[] not null default '{}' check (cardinality(resume_tools) <= 12),
  add constraint cloud_occurrence_resume_shape check (
    (requeues=0 and resume_effect is null and cardinality(resume_tools)=0) or (requeues>0 and resume_effect is not null));

-- One row per requeue: the facts the controller gave, and the money the spent run's reservation settled at (what an undelivered turn
-- cost, for audit and for the next lane that wants to count it). Ids, counts and tool NAMES only; never content. Private like the queue
-- it describes.
create table atum_private.cloud_requeues (
  id uuid primary key default gen_random_uuid(),
  owner uuid not null references atum.principals(id) on delete restrict,
  agent uuid not null references atum.principals(id) on delete restrict,
  queue_seq bigint not null,
  source text not null check (source in ('matrix','occurrence','followup')),
  room text not null,
  event text not null,
  spent_id uuid not null,
  attempt smallint not null check (attempt between 1 and 2),
  effect text not null check (effect in ('none','read_only','side_effect_possible')),
  tools text[] not null default '{}' check (cardinality(tools) <= 12),
  reservation uuid not null references atum.cloud_admission_reservations(id),
  settled_micro_protons bigint check (settled_micro_protons >= 0),
  settled_compute_seconds integer check (settled_compute_seconds >= 0),
  settled_outcome text check (settled_outcome in ('answered','stopped','failed','uncertain')),
  -- What was given back when the reservation had been closed by the expiry fence (which charges the unbilled calls at their ceilings and
  -- the whole compute hold): settled_* minus credited_* is what the spent run cost, nothing for a run that delivered nothing. The credit
  -- is one ledger operation per reservation, so this is the credit recorded for it, whether the requeue made it or the settlement of the
  -- turn's end did before (the ledger operation `cloud-credit:<reservation>` is the record that covers every path).
  credited_micro_protons bigint not null default 0 check (credited_micro_protons >= 0),
  credited_compute_seconds integer not null default 0 check (credited_compute_seconds >= 0),
  ended_by_server boolean not null default false,
  enqueued_at timestamptz not null,
  requeued_at timestamptz not null default clock_timestamp(),
  unique (agent, queue_seq, attempt),
  unique (reservation)
);
create index cloud_requeues_spent on atum_private.cloud_requeues(agent, queue_seq, spent_id);
create index cloud_requeues_recent on atum_private.cloud_requeues(requeued_at);
alter table atum_private.cloud_requeues enable row level security;
revoke all on atum_private.cloud_requeues from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;

-- ── The credit ────────────────────────────────────────────────────────────────────────────────────
-- A reservation whose deadline has passed is closed by the expiry fence (0158): every unbilled call at its ceiling and the whole
-- compute hold. A turn that ended without an answer (put back by `requeue`, completed `failed` or `uncertain`, or abandoned while
-- dispatched, which reports `uncertain`) delivered nothing, and 0238 releases such a turn; but when its deadline had already passed
-- (the policy's compute window is 1,800 s in production, and a restart that follows an outage lasts longer), the settlement took the
-- expiry branch, or a sweeper (production runs the expiry job every minute, and every admission of the owner runs it) closed it
-- before the end arrived, and nothing gave the money back: the owner paid for the failed run and, for a requeue, again for the
-- re-run. This undoes exactly that settlement, once. It is called by `requeue` and by atum_private.cloud_admission_settle_outcome
-- (below) for every undelivered end, so the name is the first caller's:
--   * only a settlement whose key is the fence's own (`expiry:<reservation>`); a release, a measured settlement and an answer stay;
--   * never when an answer for the turn reached the room (atum_private.cloud_answer_published, which needs the model grant: the caller
--     runs it before deleting the grant);
--   * trial funding: the charged Protons go from the system usage account back to the grant's available account (the move the close made,
--     inverted) and its compute_used goes down by the compute the fence consumed (an operator cannot have reversed that settlement first:
--     ledger.reverse and ledger.claw_back refuse a cloud_admission_settle operation, 0190, so unlike the wallet's settle_usage there is
--     no reversal to check for; the suite pins that, and a ledger that made it reversible would have to teach this the wallet's test);
--     wallet funding: ledger.reverse inverts the settle_usage
--     the close made (what left the hold returns to the buckets it came from) and, for credit seconds, used_seconds goes down; paid
--     access has no seconds pool;
--   * idempotent: one ledger operation of kind cloud_admission_settle under the key cloud-credit:<reservation> (a repeat moves nothing
--     and answers with the credit recorded), and the log row names the reservation uniquely.
-- The reservation row keeps what the fence settled; the credit is the ledger operation (which covers every path) and, when a requeue
-- was involved, the log's credited_* columns.
create function atum_private.cloud_requeue_credit(p_reservation uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare rs atum.cloud_admission_reservations; g ledger.cloud_trial_grants; v_key text; v_fp text; v_op uuid:=gen_random_uuid(); v_settle uuid;
  v_none constant jsonb:='{"creditedMicroProtons":0,"creditedComputeSeconds":0}'::jsonb; v_result jsonb; v_micro bigint;
begin
  select * into rs from atum.cloud_admission_reservations where id=p_reservation for update;
  if not found or rs.state<>'settled' or rs.settlement_key is distinct from 'expiry:'||rs.id::text
    or atum_private.cloud_answer_published(rs.id) then return v_none; end if;
  v_key:='cloud-credit:'||rs.id::text;
  v_fp:=ledger._fingerprint(jsonb_build_array('requeue-credit',rs.id,rs.settled_model_micro_protons,rs.settled_compute_seconds));
  v_result:=ledger._replay('cloud_admission_settle',v_key,v_fp);
  if v_result is not null then
    return jsonb_build_object('creditedMicroProtons',v_result->'creditedMicroProtons','creditedComputeSeconds',v_result->'creditedComputeSeconds');
  end if;
  v_micro:=rs.settled_model_micro_protons;
  if rs.funding='trial' then
    select * into g from ledger.cloud_trial_grants where id=rs.trial_grant for update;
    perform ledger._lock(array[g.available_account,ledger._system('usage')]);
    perform ledger._move(v_op,'cloud_admission_settle',rs.id::text,
      array[ledger._tr(ledger._system('usage'),g.available_account,rs.settled_model_micro_protons)]);
    update ledger.cloud_trial_grants set compute_used=compute_used-rs.settled_compute_seconds where id=g.id;
  else
    if rs.settled_model_micro_protons>0 then
      select o.id into v_settle from ledger.operations o
        where o.kind='settle_usage' and o.idempotency_key='cloud-settle:'||rs.id::text||':'||rs.settlement_key;
      if v_settle is null then raise exception 'cloud_requeue_credit: the settlement of % has no ledger operation',rs.id; end if;
      -- An operator may already have reversed it; then only the seconds are left to give back.
      if exists(select 1 from ledger.operations o where o.kind in ('reverse','claw_back') and o.reference=v_settle::text) then v_micro:=0;
      else perform ledger.reverse(v_settle,'a requeued turn that delivered nothing was charged by the expiry fence: released','cloud-requeue',v_key);
      end if;
    end if;
    if rs.compute_funding='credits' then
      update atum.cloud_wallet_compute_credits set used_seconds=used_seconds-rs.settled_compute_seconds,updated_at=clock_timestamp() where owner=rs.owner;
    end if;
  end if;
  v_result:=jsonb_build_object('creditedMicroProtons',v_micro,'creditedComputeSeconds',rs.settled_compute_seconds);
  perform ledger._record(v_op,'cloud_admission_settle',v_key,v_fp,rs.owner,rs.id::text,
    v_result||jsonb_build_object('reservationId',rs.id,'funding',rs.funding,'fingerprint',v_fp));
  return v_result;
end $fn$;
revoke all on function atum_private.cloud_requeue_credit(uuid) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

-- ── The settlement ────────────────────────────────────────────────────────────────────────────────
-- atum_private.cloud_admission_settle_outcome (0238): old md5 6062677acd9b2ded83cd1b5f1196b85f, new md5 026d6643888c58f7dd35e91b76aed672.
-- 0238 takes the expiry branch BEFORE it looks at the outcome: a turn that ended `failed` or `uncertain` (a completion, or the abandon of
-- a dispatched item, which reports `uncertain`) after the reservation's deadline was closed by the expiry fence (every unbilled call at
-- its ceiling, the whole compute hold), and one a sweeper had already closed conflicted on the fence's key and stayed charged. Either
-- way an undelivered turn was charged, against the rule (every user's undelivered turn is free). The two changes, each one line of
-- logic: after the fence's own close, and when the reservation is found closed by the fence, an undelivered outcome calls the credit
-- above. `stopped` and `answered` are untouched (they keep the fence's conservative close); an open reservation inside its deadline is
-- released by 0238's own branch; a published answer is never credited (the credit asks).
create or replace function atum_private.cloud_admission_settle_outcome(p_reservation uuid, p_key text, p_receipts jsonb,
  p_compute_seconds integer, p_outcome text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $fn$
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
    -- 0239: the fence charged conservatively, which is right for a turn nobody ended and wrong for one that ended without an answer
    -- (failed, uncertain): that turn is free (the rule above), whatever the clock said when its end arrived.  The credit undoes the
    -- fence's settlement once and never when an answer reached the room.  An answered or stopped turn stays as the fence closed it.
    if atum_private.cloud_outcome_undelivered(p_outcome) then perform atum_private.cloud_requeue_credit(p_reservation); end if;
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
    -- 0239: a sweeper (or an admission of the owner) closed the reservation with the expiry fence before this turn's end arrived.  The
    -- end of an undelivered turn credits that settlement back, once (the credit is one ledger operation, so a repeat moves nothing),
    -- under whatever key the end names; an answered or stopped end is a different settlement and conflicts below, as before.
    if v_res.settlement_key = 'expiry:' || v_res.id::text and atum_private.cloud_outcome_undelivered(p_outcome) then
      perform atum_private.cloud_requeue_credit(p_reservation);
      return v_res.settlement_result;
    end if;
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
end $fn$;

-- ── The bodies ────────────────────────────────────────────────────────────────────────────────────
-- atum.cloud_controller_agent (0182): old md5 a48df2b8124246050a5af098fc9a9aea, new md5 11c503fd027e00e6c46ec175050bd41f
create or replace function atum.cloud_controller_agent(p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare op text:=p_input->>'operation'; e atum_private.cloud_enrollments; a atum.matrix_agents; l atum_private.matrix_executor_leases;
  q atum_private.cloud_agent_queue; h atum_private.cloud_agent_home; ob atum_private.cloud_agent_outbox; i atum.matrix_invocations;
  o atum_private.cloud_occurrences; v_gen bigint; v_hash text; v_now timestamptz:=clock_timestamp(); v_ok boolean; v_origin jsonb:=p_input->'origin';
  v_seqs jsonb; v_stale jsonb; v_stale_items jsonb; r jsonb; v_tx uuid; v_home bigint; v_outcome text; v_compute integer; v_room text; v_event text; v_detail text;
  rq atum_private.cloud_requeues; rs atum.cloud_admission_reservations; v_target text; v_res uuid; v_receipts jsonb; v_ended boolean; v_credit jsonb;
begin
  -- 1. The exact shape of each operation (spec/agent-home/v1 messages).
  if p_input is null or jsonb_typeof(p_input) is distinct from 'object' or op is null
    or p_input->>'executorId' is distinct from p_executor::text then raise exception 'matrix_invalid' using detail='invalid'; end if;
  v_ok:=case op
    when 'enqueue' then case p_input->>'source'
      when 'matrix' then atum_private.json_keys_exact(p_input,array['executorId','operation','source','roomId','eventId','requestHash','hashVersion','senderDevice','origin'])
        and atum_private.json_text(p_input->'senderDevice','^[!-~]+$',255)
      when 'followup' then atum_private.json_keys_exact(p_input,array['executorId','operation','source','roomId','eventId','requestHash','hashVersion',
          'parentInvocationId','waitDeviceServiceId','origin'],array['senderDevice'])
        and atum_private.json_uuid(p_input->'parentInvocationId') and atum_private.json_uuid(p_input->'waitDeviceServiceId')
        and (not p_input ? 'senderDevice' or atum_private.json_text(p_input->'senderDevice','^[!-~]+$',255))
      when 'occurrence' then atum_private.json_keys_exact(p_input,array['executorId','operation','source','occurrenceId','origin'],array['roomId'])
        and atum_private.json_uuid(p_input->'occurrenceId') and v_origin->>'kind'='schedule'
        and (not p_input ? 'roomId' or atum_private.json_text(p_input->'roomId','^![!-~]+$',1024))
      else false end
      and (p_input->>'source'='occurrence' or (atum_private.json_text(p_input->'roomId','^![!-~]+$',1024)
        and atum_private.json_text(p_input->'eventId','^\$[!-~]+$',1024) and atum_private.json_text(p_input->'requestHash','^[a-f0-9]{64}$',64)
        and atum_private.json_int(p_input->'hashVersion',2,2) is not null))
      and atum_private.cloud_agent_origin_valid(v_origin)
    when 'receipt' then atum_private.json_keys_exact(p_input,array['executorId','operation','seq','originReceiptEvent'])
      and atum_private.json_int(p_input->'seq',1,9007199254740991) is not null and atum_private.json_text(p_input->'originReceiptEvent','^\$[!-~]+$',1024)
    when 'wake' then atum_private.json_keys_exact(p_input,array['executorId','operation','deviceServiceId']) and atum_private.json_uuid(p_input->'deviceServiceId')
    when 'take' then atum_private.json_keys_exact(p_input,array['executorId','operation','leaseToken']) and atum_private.json_uuid(p_input->'leaseToken')
    when 'dispatched' then atum_private.json_keys_exact(p_input,array['executorId','operation','seq','leaseToken','invocationId'])
      and atum_private.json_int(p_input->'seq',1,9007199254740991) is not null and atum_private.json_uuid(p_input->'leaseToken') and atum_private.json_uuid(p_input->'invocationId')
    when 'release' then atum_private.json_keys_exact(p_input,array['executorId','operation','seq','leaseToken'])
      and atum_private.json_int(p_input->'seq',1,9007199254740991) is not null and atum_private.json_uuid(p_input->'leaseToken')
    when 'commit' then atum_private.json_keys_exact(p_input,array['executorId','operation','seq','leaseToken','leaseGeneration','outcome','usage','expectedGeneration','outbox',
        case when p_input ? 'occurrenceId' then 'occurrenceId' else 'invocationId' end],array['home'])
      and atum_private.json_int(p_input->'seq',1,9007199254740991) is not null and atum_private.json_uuid(p_input->'leaseToken')
      and atum_private.json_int(p_input->'leaseGeneration',1,9007199254740991) is not null
      and atum_private.json_uuid(coalesce(p_input->'invocationId',p_input->'occurrenceId'))
      and p_input->>'outcome' in ('answered','stopped','failed','uncertain')
      and atum_private.json_keys_exact(p_input->'usage',array['computeSeconds']) and atum_private.json_int(p_input->'usage'->'computeSeconds',0,86400) is not null
      and atum_private.json_int(p_input->'expectedGeneration',0,9007199254740990) is not null
      and jsonb_typeof(p_input->'outbox')='object' and (not p_input ? 'home' or jsonb_typeof(p_input->'home')='object')
    when 'learn' then atum_private.json_keys_exact(p_input,array['executorId','operation','leaseToken','leaseGeneration','expectedGeneration','home'])
      and atum_private.json_uuid(p_input->'leaseToken') and atum_private.json_int(p_input->'leaseGeneration',1,9007199254740991) is not null
      and atum_private.json_int(p_input->'expectedGeneration',0,9007199254740990) is not null and jsonb_typeof(p_input->'home')='object'
    when 'abandon' then atum_private.json_keys_exact(p_input,array['executorId','operation','seq','leaseToken','leaseGeneration','reason','outbox'])
      and atum_private.json_int(p_input->'seq',1,9007199254740991) is not null and atum_private.json_uuid(p_input->'leaseToken')
      and atum_private.json_int(p_input->'leaseGeneration',1,9007199254740991) is not null
      and p_input->>'reason' in ('stale','unfunded','trial_expired','unverified_origin','unsupported','failed') and jsonb_typeof(p_input->'outbox')='object'
    -- 0239 (atum.agent-home/1.3): a dispatched item goes back in the queue with proof of what its run did. Names only: at most 12 tool
    -- names, never arguments or content. Exactly one of invocationId (a message) and occurrenceId (a schedule's occurrence).
    when 'requeue' then atum_private.json_keys_exact(p_input,array['executorId','operation','seq','leaseToken','leaseGeneration','effect','tools',
        case when p_input ? 'occurrenceId' then 'occurrenceId' else 'invocationId' end])
      and atum_private.json_int(p_input->'seq',1,9007199254740991) is not null and atum_private.json_uuid(p_input->'leaseToken')
      and atum_private.json_int(p_input->'leaseGeneration',1,9007199254740991) is not null
      and atum_private.json_uuid(coalesce(p_input->'invocationId',p_input->'occurrenceId'))
      and p_input->>'effect' in ('none','read_only','side_effect_possible')
      and case when jsonb_typeof(p_input->'tools')='array' then jsonb_array_length(p_input->'tools')<=12
        and not exists(select 1 from jsonb_array_elements(p_input->'tools') t where jsonb_typeof(t)<>'string' or (t#>>'{}') !~ '^[A-Za-z0-9_.:/-]{1,64}$')
        else false end
    when 'outbox' then atum_private.json_keys_exact(p_input,array['executorId','operation','leaseToken']) and atum_private.json_uuid(p_input->'leaseToken')
    when 'published' then atum_private.json_keys_exact(p_input,array['executorId','operation','outboxId','publishedEvent'])
      and atum_private.json_uuid(p_input->'outboxId') and atum_private.json_text(p_input->'publishedEvent','^\$[!-~]+$',1024)
    when 'home' then atum_private.json_keys_exact(p_input,array['executorId','operation'])
    else false end;
  if v_ok is not true then raise exception 'matrix_invalid' using detail='invalid'; end if;

  -- 2. The controller, then the owner serial before any row lock, then the trusted enrollment.
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest) then raise exception 'matrix_denied'; end if;
  if not atum_private.cloud_owner_serial((select owner from atum_private.cloud_enrollments where executor=p_executor and controller=p_controller))
    then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  select * into e from atum_private.cloud_enrollments where executor=p_executor and controller=p_controller for update;
  if not found or e.kind<>'cloud' or e.state<>'active' or e.trust<>'trusted' then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  select * into a from atum.matrix_agents where principal=e.agent and owner=e.owner and app_id is null;
  if not found then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  if (op='commit' and not atum_private.cloud_agent_outbox_ref_valid(p_input->'outbox',e.owner,e.agent))
    or (op='abandon' and not atum_private.cloud_agent_outbox_ref_valid(p_input->'outbox',e.owner,e.agent))
    or (op='commit' and p_input ? 'home' and not atum_private.cloud_agent_home_ref_valid(p_input->'home',e.owner,e.agent,(p_input->>'expectedGeneration')::bigint+1))
    or (op='learn' and not atum_private.cloud_agent_home_ref_valid(p_input->'home',e.owner,e.agent,(p_input->>'expectedGeneration')::bigint+1))
  then raise exception 'matrix_invalid' using detail='invalid'; end if;

  -- 3. Operations that need no lease.
  if op='home' then
    select * into h from atum_private.cloud_agent_home where agent_principal=e.agent;
    return atum_private.cloud_agent_home_json(h);
  end if;
  if op='published' then
    select * into ob from atum_private.cloud_agent_outbox where outbox_id=(p_input->>'outboxId')::uuid and agent_principal=e.agent for update;
    if not found then raise exception 'matrix_not_found'; end if;
    if ob.state='published' then
      if ob.published_event<>p_input->>'publishedEvent' then raise exception 'matrix_conflict' using errcode='PT409',detail='wrong_state'; end if;
      return '{"ok":true}'::jsonb;
    end if;
    update atum_private.cloud_agent_outbox set state='published',published_event=p_input->>'publishedEvent',published_at=v_now where outbox_id=ob.outbox_id;
    -- The ledger's own record of the turn's publication, as the invocation `published` makes it.
    update atum.matrix_invocations set published_event=p_input->>'publishedEvent'
      where fence=coalesce(ob.invocation_id,ob.occurrence_id) and agent=e.agent and state='completed' and published_event is null;
    update atum_private.cloud_occurrences set published_event=p_input->>'publishedEvent',updated_at=v_now
      where id=ob.occurrence_id and agent=e.agent and state='completed' and published_event is null;
    return '{"ok":true}'::jsonb;
  end if;
  if op='receipt' then
    select * into q from atum_private.cloud_agent_queue where agent_principal=e.agent and seq=(p_input->>'seq')::bigint for update;
    if not found then raise exception 'matrix_not_found'; end if;
    if q.origin_kind<>'device' then raise exception 'matrix_conflict' using errcode='PT409',detail='wrong_state'; end if;
    if q.origin_receipt_event is not null and q.origin_receipt_event<>p_input->>'originReceiptEvent' then
      raise exception 'matrix_conflict' using errcode='PT409',detail='wrong_state';
    end if;
    update atum_private.cloud_agent_queue set origin_receipt_event=p_input->>'originReceiptEvent' where agent_principal=e.agent and seq=q.seq;
    return '{"ok":true}'::jsonb;
  end if;
  if op in ('enqueue','wake') then
    -- Only an agent that answers in the cloud has a cloud queue (0179).
    if a.answering_mode<>'cloud' then raise exception 'matrix_denied' using detail='not_eligible'; end if;
    if op='wake' then
      if not exists(select 1 from atum_private.device_services d where d.device_service_id=(p_input->>'deviceServiceId')::uuid and d.owner_principal=e.owner)
        then raise exception 'matrix_not_found'; end if;
      with woken as (update atum_private.cloud_agent_queue set state='queued'
          where agent_principal=e.agent and state='waiting_device' and wait_device_service=(p_input->>'deviceServiceId')::uuid returning seq)
        select coalesce(jsonb_agg(seq order by seq),'[]'::jsonb) into v_seqs from woken;
      return jsonb_build_object('woken',v_seqs);
    end if;
    -- An idempotent repeat returns the item it made; a different request under its key is invalid.
    select * into q from atum_private.cloud_agent_queue where agent_principal=e.agent and source=p_input->>'source' and case p_input->>'source'
      when 'matrix' then room_id=p_input->>'roomId' and event_id=p_input->>'eventId'
      when 'occurrence' then occurrence_id=(p_input->>'occurrenceId')::uuid
      else parent_invocation=(p_input->>'parentInvocationId')::uuid and wait_device_service=(p_input->>'waitDeviceServiceId')::uuid end;
    if found then
      if q.request_hash is distinct from p_input->>'requestHash' or (q.source='followup' and (q.room_id<>p_input->>'roomId' or q.event_id<>p_input->>'eventId'))
        then raise exception 'matrix_invalid' using detail='invalid'; end if;
      return jsonb_build_object('seq',q.seq,'state',q.state,'duplicate',true);
    end if;
    if (select count(*) from atum_private.cloud_agent_queue where agent_principal=e.agent and state in ('queued','waiting_device','taken'))>=100
      or (select count(*) from atum_private.cloud_agent_queue where owner_principal=e.owner and state in ('queued','waiting_device','taken'))>=200
    then raise exception 'matrix_conflict' using errcode='PT409',detail='queue_full'; end if;
    -- A device origin names one of this owner's registered device services (0180).
    if v_origin->>'kind'='device' and not exists(select 1 from atum_private.device_services d
        where d.device_service_id=(v_origin->>'deviceServiceId')::uuid and d.owner_principal=e.owner)
      then raise exception 'matrix_invalid' using detail='invalid'; end if;
    if p_input->>'source'='occurrence' then
      select * into o from atum_private.cloud_occurrences where agent=e.agent and id=(p_input->>'occurrenceId')::uuid;
      if not found then raise exception 'matrix_invalid' using detail='invalid'; end if;
      if o.state not in ('claimed','dispatched') then raise exception 'matrix_conflict' using errcode='PT409',detail='wrong_state'; end if;
      if p_input ? 'roomId' and p_input->>'roomId'<>o.room then raise exception 'matrix_invalid' using detail='invalid'; end if;
    elsif p_input->>'source'='followup' then
      if not exists(select 1 from atum_private.device_services d where d.device_service_id=(p_input->>'waitDeviceServiceId')::uuid
          and d.owner_principal=e.owner and d.state='active')
        or not exists(select 1 from atum.matrix_invocations x where x.fence=(p_input->>'parentInvocationId')::uuid and x.agent=e.agent and x.owner=e.owner)
      then raise exception 'matrix_invalid' using detail='invalid'; end if;
    end if;
    insert into atum_private.cloud_agent_queue(owner_principal,agent_principal,source,room_id,event_id,occurrence_id,parent_invocation,wait_device_service,
        request_hash,origin_kind,origin_device_service,origin_assertion_hash,sender_device,state)
      values(e.owner,e.agent,p_input->>'source',coalesce(p_input->>'roomId',o.room),p_input->>'eventId',(p_input->>'occurrenceId')::uuid,
        (p_input->>'parentInvocationId')::uuid,(p_input->>'waitDeviceServiceId')::uuid,p_input->>'requestHash',v_origin->>'kind',
        (v_origin->>'deviceServiceId')::uuid,v_origin->>'assertionHash',p_input->>'senderDevice',
        case when p_input->>'source'='followup' then 'waiting_device' else 'queued' end)
      returning * into q;
    return jsonb_build_object('seq',q.seq,'state',q.state,'duplicate',false);
  end if;

  -- 4. Idempotent repeats of a terminal commit or abandon return what was recorded.
  if op in ('commit','abandon') then
    select ob2.* into ob from atum_private.cloud_agent_outbox ob2 where ob2.outbox_id=(p_input->'outbox'->>'outboxId')::uuid;
    if found then
      if ob.agent_principal<>e.agent or ob.queue_seq is distinct from (p_input->>'seq')::bigint then
        raise exception 'matrix_conflict' using errcode='PT409',detail='wrong_state';
      end if;
      select * into q from atum_private.cloud_agent_queue where agent_principal=e.agent and seq=ob.queue_seq;
      if op='commit' then return jsonb_build_object('transactionId',ob.transaction_id,'homeGeneration',ob.home_generation); end if;
      return jsonb_build_object('transactionId',ob.transaction_id,'state',q.state,'outcome',case when q.state='done' then 'uncertain' end);
    end if;
  end if;

  -- 5. The writer fence: the current lease term, and for writes its generation.
  select * into l from atum_private.matrix_executor_leases where agent=e.agent for share;
  select g.generation into v_gen from atum_private.cloud_lease_generations g where g.agent=e.agent;
  if l.executor is distinct from e.executor or l.token::text is distinct from p_input->>'leaseToken' or l.expires_at<=v_now
    or (op in ('commit','learn','abandon','requeue') and v_gen is distinct from (p_input->>'leaseGeneration')::bigint)
  then raise exception 'matrix_denied' using detail='stale_term'; end if;
  v_hash:=atum_private.lease_token_hash(p_input->>'leaseToken');

  if op='outbox' then
    select coalesce(jsonb_agg(jsonb_build_object('outboxId',x.outbox_id,'kind',x.kind,'statusCode',x.status_code,'bodySha256',x.body_sha256,'bodyKey',x.body_key,
        'transactionId',x.transaction_id,'queueSeq',x.queue_seq,'invocationId',x.invocation_id,'occurrenceId',x.occurrence_id,'roomId',x.room_id,
        'eventId',x.event_id,'createdAt',floor(extract(epoch from x.created_at)*1000)) order by x.created_at,x.outbox_id),'[]'::jsonb) into r
      from (select * from atum_private.cloud_agent_outbox where agent_principal=e.agent and state='committed' order by created_at,outbox_id limit 100) x;
    return jsonb_build_object('rows',r);
  end if;
  if op='learn' then
    select * into h from atum_private.cloud_agent_home where agent_principal=e.agent for update;
    if coalesce(h.generation,0)<>(p_input->>'expectedGeneration')::bigint then raise exception 'matrix_conflict' using errcode='PT409',detail='stale_generation'; end if;
    return jsonb_build_object('homeGeneration',atum_private.cloud_agent_home_write(e.owner,e.agent,p_input->'home',v_gen,null));
  end if;
  if op='take' then
    if a.answering_mode<>'cloud' then raise exception 'matrix_denied' using detail='not_eligible'; end if;
    -- Both lists come from the same ordered rows. Keep old consumers' seq list while
    -- giving 1.1 consumers the identities needed to publish and abandon every stale turn.
    select coalesce(jsonb_agg(seq order by seq),'[]'::jsonb),
      coalesce(jsonb_agg(jsonb_strip_nulls(jsonb_build_object('seq',seq,'source',source,
        'takenLeaseGeneration',taken_lease_generation,'dispatched',dispatched,'roomId',room_id,'eventId',event_id,
        'occurrenceId',occurrence_id,'parentInvocationId',parent_invocation,'waitDeviceServiceId',wait_device_service,
        'invocationId',invocation_id)) order by seq),'[]'::jsonb)
      into v_stale,v_stale_items from (select * from atum_private.cloud_agent_queue
        where agent_principal=e.agent and state='taken' and (taken_lease_generation<>v_gen or taken_lease_token_hash<>v_hash)
        order by seq limit 100) s;
    -- One turn at a time per agent (S1): the current term's taken item comes back first.
    select * into q from atum_private.cloud_agent_queue where agent_principal=e.agent and state='taken'
      and taken_lease_generation=v_gen and taken_lease_token_hash=v_hash order by seq limit 1 for update;
    if not found then
      select * into q from atum_private.cloud_agent_queue where agent_principal=e.agent and state='queued' order by seq limit 1 for update;
      if found then
        update atum_private.cloud_agent_queue set state='taken',taken_lease_generation=v_gen,taken_lease_token_hash=v_hash,taken_at=v_now
          where agent_principal=e.agent and seq=q.seq returning * into q;
      end if;
    end if;
    return jsonb_build_object('item',case when q.seq is null then null else atum_private.cloud_agent_item_json(q) end,'stale',v_stale,'staleItems',v_stale_items);
  end if;

  -- 6. Operations on one item.
  select * into q from atum_private.cloud_agent_queue where agent_principal=e.agent and seq=(p_input->>'seq')::bigint for update;
  if not found then raise exception 'matrix_not_found'; end if;
  -- 0239: a repeat of a requeue that was applied (the answer was lost) is answered with what was recorded, but only while the item is
  -- still where that requeue left it: queued (or taken again, not yet dispatched) and on the attempt the requeue made. Once the item
  -- has run again, been put back again or finished, the repeat is an obsolete retry and meets the ordinary guards below (409
  -- not_taken / wrong_state) instead of a stale `queued`. (An occurrence keeps its ID across runs; a message's spent fence is dead
  -- after its requeue, so for both the test is the item's state and attempt, never the identifier alone.)
  if op='requeue' then
    v_target:=coalesce(p_input->>'invocationId',p_input->>'occurrenceId');
    select * into rq from atum_private.cloud_requeues r where r.agent=e.agent and r.queue_seq=q.seq and r.spent_id=v_target::uuid
        and not q.dispatched and q.state in ('queued','taken') and r.attempt=q.requeues
      order by r.attempt desc limit 1;
    if found then return jsonb_build_object('seq',q.seq,'state','queued','attempt',rq.attempt); end if;
  end if;
  if q.state in ('queued','waiting_device') then raise exception 'matrix_conflict' using errcode='PT409',detail='not_taken'; end if;
  if q.state<>'taken' then raise exception 'matrix_conflict' using errcode='PT409',detail='wrong_state'; end if;
  if op in ('dispatched','release','commit') and (q.taken_lease_generation<>v_gen or q.taken_lease_token_hash<>v_hash) then
    if op='release' and not q.dispatched then
      -- 0239: an item an earlier term took and never dispatched goes back to the queue whoever took it (the current term holds the
      -- lease, so nothing of the earlier term can still be in flight): a restart between take and dispatch no longer drops the message.
      null;
    elsif op='commit' and q.dispatched and (q.source='occurrence')=(p_input ? 'occurrenceId')
        and coalesce(p_input->>'invocationId',p_input->>'occurrenceId')=coalesce(q.invocation_id,q.occurrence_id)::text then
      -- 0239: the current term commits the answer of an earlier term's dispatched item (the same invocation or occurrence). Step 5 already
      -- proved the caller holds the agent's lease now and the old term's lease row is gone, so only one term can ever commit it. The item
      -- is re-stamped to this term.
      update atum_private.cloud_agent_queue set taken_lease_generation=v_gen,taken_lease_token_hash=v_hash
        where agent_principal=e.agent and seq=q.seq returning * into q;
    else
      raise exception 'matrix_denied' using detail='stale_term';
    end if;
  end if;
  if op='requeue' then
    -- 0239. Any term of this agent may put back an item (a stale one is the main use), but only a dispatched one, only for the
    -- invocation or occurrence the item names, at most twice, and never after the owner's Stop.
    if not q.dispatched or v_target is distinct from coalesce(q.invocation_id,q.occurrence_id)::text
      or (q.source='occurrence') <> (p_input ? 'occurrenceId') or q.requeues>=2 then
      raise exception 'matrix_conflict' using errcode='PT409',detail='wrong_state';
    end if;
    if q.source='occurrence' then
      select * into o from atum_private.cloud_occurrences where agent=e.agent and id=q.occurrence_id for update;
      if not found or o.state<>'dispatched' or o.requeues>=2 then raise exception 'matrix_conflict' using errcode='PT409',detail='wrong_state'; end if;
      v_res:=o.reservation;
    end if;
    select * into i from atum.matrix_invocations x where x.agent=e.agent and x.owner=e.owner
      and x.fence=case when q.source='occurrence' then q.occurrence_id else q.invocation_id end for update;
    if not found then raise exception 'matrix_conflict' using errcode='PT409',detail='wrong_state'; end if;
    -- The spent run is still dispatched, or the server's watchdog (0238) ended it as uncertain with no answer and no outbox row.
    -- Anything else (an answer, a notice, a published event) is a finished turn, not a lost one.
    v_ended:=i.state='completed';
    if i.state not in ('dispatched','completed') or i.requeues>=2 or i.published_event is not null
      or (v_ended and (exists(select 1 from atum_private.cloud_agent_outbox b where b.agent_principal=e.agent
            and (b.invocation_id=i.fence or b.occurrence_id=i.fence))
          or not exists(select 1 from atum_private.cloud_invocation_outcomes c where c.invocation=i.fence and c.outcome='uncertain')))
    then raise exception 'matrix_conflict' using errcode='PT409',detail='wrong_state'; end if;
    -- The owner's Stop is the owner's last word: recorded for this turn (or its room and event), the message is not run again.
    if exists(select 1 from atum_private.cloud_invocation_stops s where s.invocation=i.fence)
      or exists(select 1 from atum_private.cloud_turn_stops s where s.owner=e.owner and s.agent=e.agent and s.room=i.room and s.event=i.event)
    then raise exception 'matrix_conflict' using errcode='PT409',detail='wrong_state'; end if;
    if q.source<>'occurrence' then
      select g.reservation into v_res from atum_private.cloud_model_grants g where g.invocation=i.fence for update;
    end if;
    if v_res is null then raise exception 'matrix_conflict' using errcode='PT409',detail='wrong_state'; end if;
    -- Money, exactly as the abandon of a dispatched item settles it: the spent run's reservation is settled as `uncertain` with no
    -- compute under the completion's own key, so (0238) it is released, unless an answer was published for it, which is then charged.
    -- The reservation row is locked first (every model call takes that lock), so a call in flight is waited for, never missed.
    -- A reservation already closed stays as it was settled; the one close that is undone is the expiry fence's (below).
    select * into rs from atum.cloud_admission_reservations where id=v_res for update;
    if not found then raise exception 'matrix_conflict' using errcode='PT409',detail='wrong_state'; end if;
    if rs.state='open' then
      select coalesce(jsonb_agg(jsonb_build_object('requestKey',request_key,'chargedMicroProtons',charged_micro_protons) order by request_key),'[]'::jsonb)
        into v_receipts from atum.cloud_admission_model_calls where reservation=v_res;
      perform atum_private.cloud_admission_settle_outcome(v_res,'complete:'||i.fence::text,v_receipts,0,'uncertain');
      select * into rs from atum.cloud_admission_reservations where id=v_res;
    end if;
    -- A reservation past its deadline is closed by the expiry fence (0158), which charges conservatively: an unbilled call at its
    -- ceiling and the whole compute hold. That is the settlement here when the deadline had passed before this requeue, whether the
    -- settle just above took the expiry branch or a sweeper had already closed it. A turn that is put back delivered nothing, so
    -- 0238's rule (an undelivered turn costs nothing) must hold for it too: what the fence charged is credited back, once, and logged.
    -- (The grant still exists here, which the published-answer test needs; an answer that reached the room is never credited.)
    v_credit:=atum_private.cloud_requeue_credit(v_res);
    -- The spent run's authority dies with it: its model grant (the token can never be used again) and the dependents of its fence.
    delete from atum_private.cloud_model_grants where invocation=i.fence;
    update atum_private.cloud_file_grants set invocation=null where invocation=i.fence;
    delete from atum_private.cloud_invocation_outcomes where invocation=i.fence;
    insert into atum_private.cloud_requeues(owner,agent,queue_seq,source,room,event,spent_id,attempt,effect,tools,reservation,
        settled_micro_protons,settled_compute_seconds,settled_outcome,credited_micro_protons,credited_compute_seconds,ended_by_server,enqueued_at,requeued_at)
      values(e.owner,e.agent,q.seq,q.source,i.room,i.event,i.fence,q.requeues+1,p_input->>'effect',array(select x.t from jsonb_array_elements_text(p_input->'tools') with ordinality x(t,n) order by x.n),
        v_res,rs.settled_model_micro_protons,rs.settled_compute_seconds,rs.settled_outcome,(v_credit->>'creditedMicroProtons')::bigint,(v_credit->>'creditedComputeSeconds')::integer,
        v_ended,q.enqueued_at,v_now);
    if q.source='occurrence' then
      -- The occurrence keeps its ID. Its ledger row goes (the next dispatch inserts it again) and it is claimed again by the caller's term.
      delete from atum.matrix_invocations where fence=o.id and agent=e.agent;
      update atum_private.cloud_occurrences set state='claimed',reservation=null,lease_token=(p_input->>'leaseToken')::uuid,
          expires_at=v_now+interval '120 seconds',requeues=requeues+1,resume_effect=p_input->>'effect',
          resume_tools=array(select x.t from jsonb_array_elements_text(p_input->'tools') with ordinality x(t,n) order by x.n),updated_at=v_now
        where id=o.id;
    else
      -- A new fence, a claim that has already lapsed (the next claim of this executor renews it), and the facts of the spent run.
      update atum.matrix_invocations set state='claimed',fence=gen_random_uuid(),expires_at=v_now,transaction_id=null,
          requeues=requeues+1,resume_effect=p_input->>'effect',resume_tools=array(select x.t from jsonb_array_elements_text(p_input->'tools') with ordinality x(t,n) order by x.n),
          admission=null,lease_token=null
        where room=i.room and event=i.event and agent=i.agent;
    end if;
    -- It keeps its seq, so it runs before later messages. enqueued_at restarts: the server's watchdog and the cloud health counts
    -- judge a queued message by how long it has waited since it was queued, and this one has just been.
    update atum_private.cloud_agent_queue set state='queued',taken_lease_generation=null,taken_lease_token_hash=null,taken_at=null,
        invocation_id=null,dispatched=false,requeues=q.requeues+1,enqueued_at=v_now
      where agent_principal=e.agent and seq=q.seq;
    return jsonb_build_object('seq',q.seq,'state','queued','attempt',q.requeues+1);
  end if;
  if op='dispatched' then
    if q.dispatched then
      if q.invocation_id<>(p_input->>'invocationId')::uuid then raise exception 'matrix_conflict' using errcode='PT409',detail='already_dispatched'; end if;
      return '{"ok":true}'::jsonb;
    end if;
    select * into i from atum.matrix_invocations x where x.fence=(p_input->>'invocationId')::uuid and x.agent=e.agent and x.owner=e.owner
      and x.state in ('dispatched','completed');
    if not found or (q.source='matrix' and (i.room<>q.room_id or i.event<>q.event_id))
      or (q.source='occurrence' and i.fence<>q.occurrence_id) then raise exception 'matrix_invalid' using detail='invalid'; end if;
    update atum_private.cloud_agent_queue set dispatched=true,invocation_id=i.fence where agent_principal=e.agent and seq=q.seq;
    return '{"ok":true}'::jsonb;
  end if;
  if op='release' then
    if q.dispatched then raise exception 'matrix_conflict' using errcode='PT409',detail='already_dispatched'; end if;
    update atum_private.cloud_agent_queue set state='queued',taken_lease_generation=null,taken_lease_token_hash=null,taken_at=null
      where agent_principal=e.agent and seq=q.seq;
    return '{"ok":true}'::jsonb;
  end if;
  if op='commit' then
    -- A turn that was never dispatched has no reservation to complete: abandon it instead.
    if not q.dispatched then raise exception 'matrix_conflict' using errcode='PT409',detail='wrong_state'; end if;
    if (q.source='occurrence') <> (p_input ? 'occurrenceId')
      or coalesce(p_input->>'invocationId',p_input->>'occurrenceId')<>coalesce(q.invocation_id,q.occurrence_id)::text
    then raise exception 'matrix_invalid' using detail='invalid'; end if;
    v_outcome:=p_input->>'outcome'; v_compute:=(p_input->'usage'->>'computeSeconds')::integer;
  else
    v_outcome:='uncertain'; v_compute:=0;
  end if;
  select * into h from atum_private.cloud_agent_home where agent_principal=e.agent for update;
  if op='commit' and coalesce(h.generation,0)<>(p_input->>'expectedGeneration')::bigint then
    raise exception 'matrix_conflict' using errcode='PT409',detail='stale_generation';
  end if;
  if q.dispatched then
    if q.source='occurrence' then select room into v_room from atum_private.cloud_occurrences where id=q.occurrence_id;
    else v_room:=q.room_id; v_event:=q.event_id; end if;
    -- The invocation ledger's own completion, in this transaction: funding settles and the
    -- transaction_id is minted where every other completion mints it.
    begin
      if q.source='occurrence' then
        r:=atum_private.cloud_occurrence_complete(e.agent,q.occurrence_id,v_outcome,v_compute);
      else
        select * into i from atum.matrix_invocations x where x.fence=q.invocation_id and x.agent=e.agent;
        r:=atum.cloud_controller_invocation(p_controller,jsonb_build_object('operation','complete','executorId',e.executor,'protocol',3,
          'admission','automatic','leaseToken',p_input->>'leaseToken','roomId',i.room,'eventId',i.event,'requestHash',i.request_hash,
          'senderDevice',i.sender_device,'invocationId',i.fence,'outcome',v_outcome,'usage',jsonb_build_object('computeSeconds',v_compute)));
      end if;
      v_tx:=(r->>'transactionId')::uuid;
    exception when raise_exception then
      -- An abandon still reaches the owner when the ledger refuses the completion because
      -- access ended mid-turn: the reservation then expires on its own (0158) and the
      -- invocation lapses with its claim. A commit, or any other refusal, stays an error.
      get stacked diagnostics v_detail=pg_exception_detail;
      if op<>'abandon' or coalesce(v_detail,'') not in ('entitlement_required','trial_expired','trial_not_accepted','paid_lapsed','no_offer','consent_required')
        then raise; end if;
      v_tx:=gen_random_uuid();
    end;
    if v_tx is null then raise exception 'matrix_denied' using detail='wrong_state'; end if;
  else
    v_tx:=gen_random_uuid(); v_room:=q.room_id; v_event:=q.event_id;
  end if;
  v_home:=case when op='commit' and p_input ? 'home'
    then atum_private.cloud_agent_home_write(e.owner,e.agent,p_input->'home',v_gen,q.invocation_id) else coalesce(h.generation,0) end;
  insert into atum_private.cloud_agent_outbox(outbox_id,owner_principal,agent_principal,queue_seq,invocation_id,occurrence_id,kind,status_code,body_sha256,
      body_key,transaction_id,home_generation,lease_generation,room_id,event_id,state,created_at)
    values((p_input->'outbox'->>'outboxId')::uuid,e.owner,e.agent,q.seq,case when q.source<>'occurrence' then q.invocation_id end,q.occurrence_id,
      p_input->'outbox'->>'kind',p_input->'outbox'->>'statusCode',p_input->'outbox'->>'bodySha256',p_input->'outbox'->>'bodyKey',v_tx,v_home,v_gen,
      v_room,v_event,'committed',v_now);
  update atum_private.cloud_agent_queue set state=case when q.dispatched then 'done' else 'dropped' end,
      terminal_reason=case when op='commit' then v_outcome else p_input->>'reason' end
    where agent_principal=e.agent and seq=q.seq;
  if op='commit' then return jsonb_build_object('transactionId',v_tx,'homeGeneration',v_home); end if;
  return jsonb_build_object('transactionId',v_tx,'state',case when q.dispatched then 'done' else 'dropped' end,
    'outcome',case when q.dispatched then 'uncertain' end);
end $fn$;

-- atum.cloud_controller_invocation_pre_0224 (0222, as 0238 left it): old md5 1943420434d37931ef12e5dcd995f5a3, new md5 bde041b2c260695521671d5c927b162c
create or replace function atum.cloud_controller_invocation_pre_0224(p_controller uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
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
  -- 0239 (Muse review of 2026-10-18, twice): a put-back item's NEW run must not be completable by a process of an earlier term.
  --   * A message that was put back keeps its ledger row under a NEW fence, which `recover` hands to anyone holding the controller's
  --     credential and the executor ID, and `complete` on this route is fenced by that fence alone (the participant function checks no
  --     lease for it). A process of an earlier term could therefore end the NEW run as `failed`, releasing its money; the current term's
  --     commit would then be refused (`cloud_request_conflict`) and its answer lost, with the queue item left `taken` and `dispatched`
  --     for good. The ledger row says so itself: its `requeues` is above zero.
  --   * A put-back OCCURRENCE keeps its ID, and its next dispatch inserts a NEW ledger row keyed by that ID, which every earlier term
  --     knows (no `recover` needed). That row carries no `requeues` of its own: the count lives on the occurrence. The same zombie
  --     therefore completed the new run through this route (room, `$atum-occurrence-<id>`, the definition's digest, ATUM_SCHEDULE).
  -- So the test is "this run belongs to an item that was put back", asked of both places that keep the count: the ledger row (a message)
  -- and the occurrence the row is keyed by. Whichever way the row was made, `complete` for such a run that is not completed yet needs the
  -- agent's CURRENT lease: the token this executor holds now, unexpired. That is exactly what the agent home's `commit` and `abandon`
  -- (which complete a message through this function) have proved at their step 5, so they pass unchanged; a put-back occurrence is
  -- completed by `commit` / `abandon`, which call atum_private.cloud_occurrence_complete directly and do not pass through here. An earlier
  -- term's process, whose lease row is gone, and a caller that names no lease are refused. A replay (already completed) is answered as before,
  -- and a run that was never put back is unchanged. The occurrences route has no lease to name, so it refuses outright
  -- (atum_private.cloud_controller_occurrence_pre_0226). Only `complete` needs the lease: `published` on a run that is still dispatched is
  -- refused by the participant function (it needs a completed row with a transaction), and after the completion it only records the
  -- event the room already has; it moves no money.
  if p_input->>'operation'='complete' and exists(select 1 from atum.matrix_invocations x where x.owner=e.owner and x.agent=e.agent
        and x.room=p_input->>'roomId' and x.event=p_input->>'eventId' and x.fence::text=p_input->>'invocationId' and x.state<>'completed'
        and (x.requeues>0 or exists(select 1 from atum_private.cloud_occurrences pb where pb.agent=x.agent and pb.id=x.fence and pb.requeues>0))) then
    perform 1 from atum_private.matrix_executor_leases ls where ls.agent=e.agent and ls.executor=e.executor
      and ls.token::text=p_input->>'leaseToken' and ls.expires_at>clock_timestamp() for share;
    if not found then raise exception 'matrix_denied' using detail='stale_term'; end if;
  end if;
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
  -- 0239: a message put back in the queue (agent `requeue`) is admitted again under a key of its own attempt: the spent run's
  -- reservation is settled, and an idempotent reserve under the old key would hand that closed reservation back.
  key:=case when task_call then 'agent-task:'||(effective_input->'task'->>'task_id')||':'||e.agent::text
    else 'turn:'||(p_input->>'roomId')||':'||(p_input->>'eventId')||':'||e.agent::text end
    ||coalesce(':r'||(r->'resume'->>'attempt'),'');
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
end $fn$;

-- atum_private.cloud_controller_occurrence_pre_0226 (0215): old md5 239281e5d108422354d6aacee9a62085, new md5 bdfab451ddae693c6879fb870a854506
create or replace function atum_private.cloud_controller_occurrence_pre_0226(p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare op text:=p_input->>'operation'; e atum_private.cloud_enrollments; x atum.matrix_executors; o atum_private.cloud_occurrences;
  l atum_private.matrix_executor_leases; access jsonb; policy atum_private.cloud_dispatch_policy; b jsonb; raw bytea; token text;
  v_now timestamptz:=clock_timestamp(); v_at bigint; v_window integer; v_skip text; v_expiry timestamptz; v_keys text[];
begin
  if p_input is null or jsonb_typeof(p_input) is distinct from 'object' or op is null
    or op not in ('claim','dispatch','complete','published') then raise exception 'matrix_invalid' using detail='invalid'; end if;
  v_keys:=case op when 'claim' then array['operation','executorId','protocol','leaseToken','scheduleId','occurrenceAt','definitionDigest','catchupWindowMs','roomId']
    when 'dispatch' then array['operation','executorId','protocol','leaseToken','occurrenceId']
    when 'complete' then array['operation','executorId','protocol','occurrenceId','outcome','usage']
    else array['operation','executorId','protocol','occurrenceId','publishedEvent'] end;
  if (select array_agg(k order by k) from jsonb_object_keys(p_input) k) is distinct from (select array_agg(k order by k) from unnest(v_keys) k)
    or p_input->'protocol' is distinct from '3'::jsonb or p_input->>'executorId' is distinct from p_executor::text
    or (op in ('claim','dispatch') and coalesce(p_input->>'leaseToken','') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$')
    or (op<>'claim' and coalesce(p_input->>'occurrenceId','') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$')
  then raise exception 'matrix_invalid' using detail='invalid'; end if;
  if op='claim' and (coalesce(p_input->>'scheduleId','') !~ '^[A-Za-z0-9_-]{1,64}$' or coalesce(p_input->>'definitionDigest','') !~ '^[a-f0-9]{64}$'
      or jsonb_typeof(p_input->'occurrenceAt') is distinct from 'number' or coalesce(p_input->>'occurrenceAt','') !~ '^[0-9]{1,16}$'
      or jsonb_typeof(p_input->'catchupWindowMs') is distinct from 'number' or coalesce(p_input->>'catchupWindowMs','') !~ '^[0-9]{6,7}$'
      or coalesce(p_input->>'roomId','') !~ '^![!-~]+$' or length(p_input->>'roomId')>1024) then raise exception 'matrix_invalid' using detail='invalid'; end if;
  if op='claim' then
    v_at:=(p_input->>'occurrenceAt')::bigint; v_window:=(p_input->>'catchupWindowMs')::integer;
    if v_at>9007199254740991 or v_window not between 120000 and 7200000 then raise exception 'matrix_invalid' using detail='invalid'; end if;
  end if;
  if op='complete' and (p_input->>'outcome' is null or p_input->>'outcome' not in ('answered','stopped','failed','uncertain')
      or jsonb_typeof(p_input->'usage') is distinct from 'object' or (select array_agg(k) from jsonb_object_keys(p_input->'usage') k) is distinct from array['computeSeconds']
      or jsonb_typeof(p_input->'usage'->'computeSeconds') is distinct from 'number' or coalesce(p_input->'usage'->>'computeSeconds','') !~ '^[0-9]{1,5}$'
      or (p_input->'usage'->>'computeSeconds')::integer>86400) then raise exception 'matrix_invalid' using detail='invalid'; end if;
  if op='published' and (coalesce(p_input->>'publishedEvent','') !~ '^\$[!-~]+$' or length(p_input->>'publishedEvent')>1024)
    then raise exception 'matrix_invalid' using detail='invalid'; end if;
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest) then raise exception 'matrix_denied'; end if;
  if not atum_private.cloud_owner_serial((select owner from atum_private.cloud_enrollments where executor=p_executor and controller=p_controller))
    then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  select * into e from atum_private.cloud_enrollments where executor=p_executor and controller=p_controller for update;
  if not found or e.kind<>'cloud' then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  if op in ('complete','published') then
    if op='complete' then
      -- 0239: this route carries no lease and an occurrence keeps its ID across a requeue, so a process of an earlier term (or anyone
      -- holding the controller's credential and the executor ID) could complete the NEW run of a put-back occurrence, release its money
      -- (`failed`) and let the current term's answer go out free. The controller completes a put-back occurrence only through the agent
      -- home's `commit`, which the lease generation, the lease token and the queue item fence. Only a replay (already completed) is
      -- answered here.
      if exists(select 1 from atum_private.cloud_occurrences pb where pb.agent=e.agent and pb.id=(p_input->>'occurrenceId')::uuid
          and pb.requeues>0 and pb.state<>'completed') then
        raise exception 'matrix_denied' using detail='wrong_state';
      end if;
      return atum_private.cloud_occurrence_complete(e.agent,(p_input->>'occurrenceId')::uuid,p_input->>'outcome',(p_input->'usage'->>'computeSeconds')::integer);
    end if;
    select * into o from atum_private.cloud_occurrences where agent=e.agent and id=(p_input->>'occurrenceId')::uuid for update;
    if not found then raise exception 'matrix_not_found'; end if;
    if o.state<>'completed' or (o.published_event is not null and o.published_event<>p_input->>'publishedEvent') then
      raise exception 'matrix_denied' using detail='wrong_state';
    end if;
    update atum.matrix_invocations set published_event=p_input->>'publishedEvent' where fence=o.id and agent=o.agent;
    update atum_private.cloud_occurrences set published_event=p_input->>'publishedEvent',updated_at=v_now where id=o.id returning * into o;
    return atum_private.cloud_occurrence_json(o);
  end if;
  if op='dispatch' then
    select * into o from atum_private.cloud_occurrences where agent=e.agent and id=(p_input->>'occurrenceId')::uuid for update;
    if not found then raise exception 'matrix_not_found'; end if;
    -- A revoked enrollment records its claimed occurrence as skipped, never as work.
    if e.state in ('revoking','revoked') and o.state='claimed' then
      update atum_private.cloud_occurrences set state='skipped',skip_reason='revoked',updated_at=v_now where id=o.id returning * into o;
      return atum_private.cloud_occurrence_json(o);
    end if;
  end if;
  if e.state<>'active' or e.trust<>'trusted' then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  select * into x from atum.matrix_executors where id=e.executor for share;
  select * into l from atum_private.matrix_executor_leases where agent=e.agent for share;
  if x.state<>'active' or x.expires_at is null or x.expires_at<=v_now or l.executor is distinct from e.executor
    or l.token::text is distinct from p_input->>'leaseToken' or l.expires_at<=v_now then raise exception 'matrix_denied' using detail='stale_term'; end if;
  if op='claim' then
    if v_at>floor(extract(epoch from v_now)*1000)+60000 then raise exception 'matrix_denied' using detail='wrong_state'; end if;
    select * into o from atum_private.cloud_occurrences where agent=e.agent and schedule_id=p_input->>'scheduleId' and occurrence_at_ms=v_at for update;
    if not found then
      insert into atum_private.cloud_occurrences(owner,agent,executor,schedule_id,occurrence_at_ms,definition_digest,catchup_window_ms,room,state,skip_reason,lease_token,expires_at)
        values(e.owner,e.agent,e.executor,p_input->>'scheduleId',v_at,p_input->>'definitionDigest',v_window,p_input->>'roomId',
          case when floor(extract(epoch from v_now)*1000)>v_at+v_window then 'skipped' else 'claimed' end,
          case when floor(extract(epoch from v_now)*1000)>v_at+v_window then 'missed' end,
          case when floor(extract(epoch from v_now)*1000)>v_at+v_window then null else (p_input->>'leaseToken')::uuid end,
          case when floor(extract(epoch from v_now)*1000)>v_at+v_window then to_timestamp((v_at+v_window)/1000.0)
            else least(x.expires_at,v_now+interval '120 seconds') end)
        returning * into o;
      return atum_private.cloud_occurrence_json(o);
    end if;
    if o.definition_digest<>p_input->>'definitionDigest' or o.catchup_window_ms<>v_window or o.room<>p_input->>'roomId' then
      raise exception 'matrix_conflict' using errcode='PT409',detail='request_conflict';
    end if;
    if o.state='claimed' and o.lease_token::text is distinct from p_input->>'leaseToken' then
      if o.expires_at>v_now then raise exception 'matrix_denied' using detail='wrong_state'; end if;
      if floor(extract(epoch from v_now)*1000)<=o.occurrence_at_ms+o.catchup_window_ms then
        update atum_private.cloud_occurrences set executor=e.executor,lease_token=(p_input->>'leaseToken')::uuid,
          expires_at=least(x.expires_at,v_now+interval '120 seconds'),updated_at=v_now where id=o.id returning * into o;
      end if;
    end if;
    return atum_private.cloud_occurrence_json(o);
  end if;
  -- Dispatch.
  if o.state='dispatched' then raise exception 'matrix_denied' using detail='already_dispatched'; end if;
  -- 0239: an occurrence that was put back (requeue) belongs to no term's claim: whichever term holds the agent's lease now (checked
  -- above) and takes the item may dispatch it, so a restart between the requeue and the next dispatch does not strand it.
  if o.state<>'claimed' or (o.lease_token::text is distinct from p_input->>'leaseToken' and o.requeues=0) then
    raise exception 'matrix_denied' using detail='wrong_state';
  end if;
  -- 0215: this term's own claim outlives its 120 s while the term holds the lease (no other term
  -- can claim it meanwhile), so a run that waited on busy still starts inside its catch-up
  -- window.  Past the window it is missed (§9 rule 2), never replayed.
  -- 0239: a put-back occurrence is a run that began inside its window being resumed, not a start that was missed.
  if o.requeues=0 and o.expires_at<=v_now and floor(extract(epoch from v_now)*1000)>o.occurrence_at_ms+o.catchup_window_ms then
    update atum_private.cloud_occurrences set state='skipped',skip_reason='missed',updated_at=v_now where id=o.id returning * into o;
    return atum_private.cloud_occurrence_json(o);
  end if;
  access:=atum.cloud_entitlement(e.owner);
  if exists(select 1 from atum_private.cloud_turn_stops s where s.owner=e.owner and s.agent=e.agent and s.room=o.room
      and s.event='$atum-occurrence-'||o.id::text) then v_skip:='stopped';
  elsif access->>'effective'='none' or not atum_private.cloud_consent_current(e.owner,e.kind,e.disclosure_version) then v_skip:='access_ended';
  else
    select * into policy from atum_private.cloud_dispatch_policy where singleton and active for share;
    if not found then v_skip:='capacity_unavailable';
    else
      b:=atum.cloud_admission_reserve(e.owner,e.agent,jsonb_build_object('kind','occurrence','occurrenceId',o.id,'scheduleId',o.schedule_id),
        'occurrence:'||o.id::text||case when o.requeues>0 then ':r'||o.requeues else '' end,policy.model_ceiling_micro_protons,policy.compute_seconds);
      -- 0215: a busy admission (the agent's own running work, or funds held by the owner's other
      -- open reservations) is a wait, not a skip: rolled back, the occurrence stays claimed.
      if b->>'reason'='busy' then raise exception 'matrix_denied' using detail='busy'; end if;
      if b->>'state' is distinct from 'reserved' then v_skip:='unfunded'; end if;
    end if;
  end if;
  if v_skip is not null then
    update atum_private.cloud_occurrences set state='skipped',skip_reason=v_skip,updated_at=v_now where id=o.id returning * into o;
    return atum_private.cloud_occurrence_json(o);
  end if;
  v_expiry:=least(x.expires_at,v_now+interval '30 minutes');
  insert into atum.matrix_invocations(room,event,agent,owner,executor,request_hash,sender_device,agent_device,fence,state,expires_at,admission,lease_token)
    values(o.room,'$atum-occurrence-'||o.id::text,e.agent,e.owner,e.executor,o.definition_digest,'ATUM_SCHEDULE',x.device,o.id,'dispatched',v_expiry,'automatic',l.token);
  raw:=extensions.gen_random_bytes(32);
  token:=replace(translate(encode(raw,'base64'),'+/','-_'),'=','');
  insert into atum_private.cloud_model_grants(token_digest,owner,agent,enrollment,executor,controller,invocation,reservation,lease_token,aliases,ceiling_micro_protons,funding,expires_at)
    values(encode(extensions.digest(token,'sha256'),'hex'),e.owner,e.agent,e.id,e.executor,e.controller,o.id,(b->>'reservationId')::uuid,l.token,
      policy.aliases,(b->>'ceilingMicroProtons')::bigint,b->>'funding',v_expiry);
  update atum_private.cloud_occurrences set state='dispatched',reservation=(b->>'reservationId')::uuid,expires_at=v_expiry,updated_at=v_now
    where id=o.id returning * into o;
  return atum_private.cloud_occurrence_json(o) || jsonb_build_object(
    'grants',jsonb_build_object('model',jsonb_build_object('token',token,'expiresAt',floor(extract(epoch from v_expiry)*1000),'aliases',policy.aliases,
      'ceilingMicroProtons',(b->>'ceilingMicroProtons')::bigint,'funding',b->>'funding')),
    'budget',jsonb_build_object('reservationId',b->>'reservationId','funding',b->>'funding','ceilingMicroProtons',(b->>'ceilingMicroProtons')::bigint,
      'computeSeconds',(b->>'computeSeconds')::integer,'firstAdmission',(b->>'firstAdmission')::boolean));
end $fn$;

-- atum_private.cloud_occurrence_json (0181): old md5 48b741f74bf4551dfb0f553cd7f171c3, new md5 4469cfc2f4c063bbd407e61bae3d0577
create or replace function atum_private.cloud_occurrence_json(o atum_private.cloud_occurrences) returns jsonb
language sql stable security definer set search_path=pg_catalog,pg_temp as $fn$
  select jsonb_strip_nulls(jsonb_build_object('occurrenceId',o.id,'state',o.state,'scheduleId',o.schedule_id,
    'occurrenceAt',o.occurrence_at_ms,'agentPrincipal',o.agent,'executorId',o.executor,'roomId',o.room,
    'expiresAt',floor(extract(epoch from o.expires_at)*1000),'skipReason',o.skip_reason,'transactionId',o.transaction_id,
    'publishedEvent',o.published_event,'outcome',o.outcome,
    'resume',case when o.requeues>0 then jsonb_build_object('attempt',o.requeues,'effect',o.resume_effect,'tools',to_jsonb(o.resume_tools)) end))
$fn$;

-- atum.cloud_controller_invocation_result (0159): old md5 579d836a1042cb6d4fd70b73e8fd42bb, new md5 846173ac456215c86cba356b2997bfcc
create or replace function atum.cloud_controller_invocation_result(p_controller uuid,p_executor uuid,p_credential_digest text,p_room text,p_event text,p_request_hash text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare i atum.matrix_invocations; e atum_private.cloud_enrollments;
begin
  if p_room !~ '^!.+' or p_event !~ '^\$.+' or p_request_hash !~ '^[a-f0-9]{64}$'
    or not atum_private.cloud_controller_current(p_controller,p_credential_digest) then raise exception 'matrix_denied'; end if;
  select * into e from atum_private.cloud_enrollments where executor=p_executor and controller=p_controller for share;
  if not found then raise exception 'matrix_denied'; end if;
  select * into i from atum.matrix_invocations where owner=e.owner and agent=e.agent and executor=e.executor and room=p_room and event=p_event and request_hash=p_request_hash;
  if not found then return jsonb_build_object('state','unknown'); end if;
  return jsonb_build_object('state',case when exists(select 1 from atum_private.cloud_invocation_stops s where s.invocation=i.fence)
    then 'stop_requested' else i.state end,'invocationId',i.fence,'expiresAt',floor(extract(epoch from i.expires_at)*1000))
    -- 0239: a message that was put back in the queue says what its spent runs are known to have done.
    ||case when i.requeues>0 then jsonb_build_object('resume',jsonb_build_object('attempt',i.requeues,'effect',i.resume_effect,'tools',to_jsonb(i.resume_tools)))
      else '{}'::jsonb end;
end $fn$;

do $post$
begin
  if md5((select prosrc from pg_proc where oid=to_regprocedure('atum_private.cloud_admission_settle_outcome(uuid,text,jsonb,integer,text)'))) is distinct from '026d6643888c58f7dd35e91b76aed672'
  then raise exception '0239 internal: atum_private.cloud_admission_settle_outcome is not the reviewed body'; end if;
  if md5((select prosrc from pg_proc where oid=to_regprocedure('atum.cloud_controller_agent(uuid,text,uuid,jsonb)'))) is distinct from '11c503fd027e00e6c46ec175050bd41f'
  then raise exception '0239 internal: atum.cloud_controller_agent is not the reviewed body'; end if;
  if md5((select prosrc from pg_proc where oid=to_regprocedure('atum.cloud_controller_invocation_pre_0224(uuid,jsonb)'))) is distinct from 'bde041b2c260695521671d5c927b162c'
  then raise exception '0239 internal: atum.cloud_controller_invocation_pre_0224 is not the reviewed body'; end if;
  if md5((select prosrc from pg_proc where oid=to_regprocedure('atum_private.cloud_controller_occurrence_pre_0226(uuid,text,uuid,jsonb)'))) is distinct from 'bdfab451ddae693c6879fb870a854506'
  then raise exception '0239 internal: atum_private.cloud_controller_occurrence_pre_0226 is not the reviewed body'; end if;
  if md5((select prosrc from pg_proc where oid=to_regprocedure('atum_private.cloud_occurrence_json(atum_private.cloud_occurrences)'))) is distinct from '4469cfc2f4c063bbd407e61bae3d0577'
  then raise exception '0239 internal: atum_private.cloud_occurrence_json is not the reviewed body'; end if;
  if md5((select prosrc from pg_proc where oid=to_regprocedure('atum.cloud_controller_invocation_result(uuid,uuid,text,text,text,text)'))) is distinct from '846173ac456215c86cba356b2997bfcc'
  then raise exception '0239 internal: atum.cloud_controller_invocation_result is not the reviewed body'; end if;
end $post$;

-- Grants are those of the functions replaced (create or replace keeps them): the agent and invocation routes stay service_role's.
commit;
