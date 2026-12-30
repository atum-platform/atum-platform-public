-- 0235: session rotation never takes a busy lease (reliability program R2, platform part).
--
-- The incident class.  Every 30 minutes each executor's session is re-issued.  atum.matrix_executor_begin
-- (0150) moves the executor to state 'rotating' and atum.matrix_executor_finish (0146) returns it to 'active'
-- with the new session about a second later.  The session issued before is still valid and unexpired for that
-- whole second, but every lease and selection path read `state = 'active'`, and all of an owner's executors
-- rotate in the same second.  In that second:
--   * 0219's cloud lease (the 0214 body, now atum_private.cloud_controller_lease_inner) answered
--     {held:false, reason:not_eligible}.  The controller withdraws its term on one held:false, and the turn
--     it was running died (2026-10-16 06:30Z; one of the two session-rotation lease losses among the
--     week's "couldn't confirm" notices).
--   * 0224's cloud lease wrapper skipped its policy gate for that executor, and 0224's destination function
--     returned null for it, so
--       - the policy gate deleted the holder's lease row (0224:346-353), busy or not;
--       - atum.matrix_execution_status (0228) deleted it the same way, and both Macs read status for every
--         agent every 30 seconds, so a read could end a running turn's term;
--       - the invocation guard refused a claim or dispatch as not_eligible.
--   * atum_private.matrix_executor_lease_selected (0168), the lease body shared by Macs and the cloud,
--     raised matrix_denied for a rotating executor.
-- And atum.cloud_entitlement ended an expired trial with an UPDATE, so every status read and every lease
-- renewal was a writer.
--
-- What changes (each body is its predecessor with the edit named; every other byte is unchanged):
--   1. One definition of "can serve": atum_private.matrix_executor_serving(state, session, expires, updated, at)
--      is true for an unexpired 'active' executor and for an unexpired 'rotating' one that still has the
--      session it is rotating and began rotating less than a minute ago.  Nothing else is eligible: creating,
--      revoking and revoked executors, an expired session, and a rotation stuck for over a minute.  A
--      rotation never extends the session (expires_at is untouched until finish), so a rotating executor is
--      eligible exactly until the session it already had would have ended anyway; the minute is the bound on
--      a rotation that has stopped being one.  A rotation is a begin and a finish about a second apart.  One
--      that never finishes (the shell died between them, or MAS's answer was unusable and the shell left it
--      pending for the operator) must not keep an idle executor as the desired destination, and its lease,
--      for the half hour its old session still lives while every claim it makes is refused: before this
--      migration such an executor was simply not eligible and the agent failed over.
--   2. That predicate replaces `state = 'active' and expires_at > now` in the destination function, the
--      execution inventory (so desired, status and the invocation guard agree), the 0224 cloud lease
--      wrapper's gate test, the cloud lease body (0214/0219) and the shared lease body (0168).
--      The invocation guard needs no edit: it asks the destination function and the inventory.
--   3. A busy holder's term is never deleted for a reason that can pass.  The policy gate now checks
--      busy BEFORE it deletes on a null destination (a session that expired mid-turn is such a reason);
--      the term then ends at its own expiry, at the holder's release, or when 0153's trigger fires for a
--      revoking or revoked executor.  A refusal for an expired session never deletes a busy holder's term.
--   4. Status and entitlement are reads.  matrix_execution_status writes nothing; the cleanup it did (a
--      lease whose holder has no destination) moves into the lease gate, behind the busy check, and runs
--      when ANOTHER executor of the agent asks for the lease.  cloud_entitlement writes nothing: an ended
--      trial is read as expired, and the end is recorded by the two write paths that already lock the
--      trial, admission (atum_private.cloud_admission_expire_owner now calls the new
--      atum_private.cloud_trial_expire_ended before cloud_admission_reserve reads entitlement, so
--      cloud_admission_reserve's own body is untouched) and atum.cloud_status.
--   5. Beyond the written scope, by the same rule: atum.matrix_participant_invocation (0146) lets a
--      rotating executor with its session complete or publish work it already holds.  A turn that ends in
--      the rotation second used to lose its outcome (matrix_denied rolled back the complete and the
--      reservation settlement).  It still takes no new work: claim and dispatch need an 'active' executor.
--   6. The calls a running turn makes during the rotation second.  The gateway checks the model grant on every
--      model request (atum.cloud_model_grant_check, no cache), and cloud file operations and the Store's model
--      binding check it too; the inner body asked for state = 'active', so a request in that second was
--      answered revoked and the turn died on a 401.  It now asks the same predicate (the grant remains bound to
--      the unexpired term, its dispatched invocation, its own expiry and the absence of a stop, so it admits no
--      new work).  The controller's room-cursor read/write (0219) and cloud file readiness (0163) used the
--      same test and take the same predicate.  Other controller reads that test state = 'active'
--      (cloud_controller_assistant behind the definition, soul, profile and routine reads, and
--      matrix_agent_identity) are left alone on purpose: they are read when a turn is set up (a claim needs an
--      'active' executor anyway) or on the controller's refresh timers, whose failures it already tolerates
--      (the routine and profile refreshes catch and retry); none is a call the running turn itself makes.
--      Not verified in the controller for the definition and identity reads, so recorded as follow-up.  Documented supersession of spec/cloud-execution/v1 section 6.3 rule 4 ("the executor and
--      enrollment are active"): a model, file or cursor request during a rotation is served on the
--      executor's unexpired session; the frozen pack is not edited.
--
-- Compatibility.  No request or response shape changes: the lease answers are the existing ones
-- (held, until, reason not_eligible, selection) and atum.matrix_execution_status and
-- atum.cloud_entitlement return exactly the same JSON shapes.  An agent without a saved policy keeps
-- the pre-0224 path, which now also serves a rotating executor.  Two documented supersessions, as 0209 and
-- 0214 did for the cloud lease: spec/cloud-answering/v1 lists atum_private.matrix_executor_lease_selected as
-- an unchanged function; this migration changes that one comparison and nothing else, and moves the pins in
-- supabase/tests/0179 and 0219 to the new bodies.  The frozen pack is not edited.
--
-- Lock order is unchanged.  The only new row lock is the lease row the gate's null-destination branch reads
-- with FOR UPDATE before it deletes it (the delete took the same lock); the stale-holder cleanup runs after
-- the gate's existing FOR UPDATE of that row.
--
-- Guard.  The migration refuses unless every body it replaces (thirteen) is exactly its predecessor, by md5 of
-- source (the hashes are those of production on 2026-10-17, read before this was written), and the two new
-- helpers do not exist.  A later lane that changes any of them rebases this migration onto its body.
-- Rollback: supabase/rollbacks/0235_rotation_safe_leases.down.sql restores every predecessor verbatim.
begin;
set local lock_timeout = '5s';

do $$
begin
  -- A missing function reads as null, which is distinct from every md5, so it refuses too.
  if md5((select prosrc from pg_proc where oid = to_regprocedure('atum.cloud_entitlement(uuid)')))
      is distinct from '1253966821a8609690763a29c6d035bf'
    or md5((select prosrc from pg_proc where oid = to_regprocedure('atum_private.cloud_admission_expire_owner(uuid,integer)')))
      is distinct from 'f816993686b92d36c2d5e7402bd0953e'
    or md5((select prosrc from pg_proc where oid = to_regprocedure('atum_private.matrix_execution_destination(uuid,uuid,uuid)')))
      is distinct from '7aac3ada02db775e0a43047277aa4eac'
    or md5((select prosrc from pg_proc where oid = to_regprocedure('atum_private.matrix_execution_inventory(uuid,uuid)')))
      is distinct from '39a090dc2d5abe468f92a1079e60482d'
    or md5((select prosrc from pg_proc where oid = to_regprocedure('atum_private.matrix_execution_policy_lease_gate(uuid,uuid,uuid,jsonb,jsonb)')))
      is distinct from '22fe05cf6d5bbbdd037b16d408082520'
    or md5((select prosrc from pg_proc where oid = to_regprocedure('atum.cloud_controller_lease(uuid,jsonb)')))
      is distinct from '42a40764ffaecaf796c8655123bfb7c5'
    or md5((select prosrc from pg_proc where oid = to_regprocedure('atum.matrix_execution_status(uuid,uuid)')))
      is distinct from '52074673910feebf424427995c9241bb'
    or md5((select prosrc from pg_proc where oid = to_regprocedure('atum_private.cloud_controller_lease_inner(uuid,jsonb)')))
      is distinct from 'a0a7ced681929f6ba7126f91ea8c7225'
    or md5((select prosrc from pg_proc where oid = to_regprocedure('atum_private.matrix_executor_lease_selected(uuid,jsonb,boolean,jsonb)')))
      is distinct from 'e9e1278714f4a936523693b32db95145'
    or md5((select prosrc from pg_proc where oid = to_regprocedure('atum.matrix_participant_invocation(uuid,jsonb,uuid,uuid)')))
      is distinct from 'ad765d515dd6853ff6afb4ef2293797d'
    or md5((select prosrc from pg_proc where oid = to_regprocedure('atum_private.cloud_model_grant_check_pre_0226(text,uuid,text)')))
      is distinct from '3c89ae8a14294f881d52d325d93a1b3e'
    or md5((select prosrc from pg_proc where oid = to_regprocedure('atum.cloud_controller_room_cursors(uuid,text,uuid,jsonb)')))
      is distinct from 'd685d82537c6f9e41bdf56db7b0f2c17'
    or md5((select prosrc from pg_proc where oid = to_regprocedure('atum.cloud_file_status(uuid)')))
      is distinct from 'ab008025831037b592760db7b33f5726' then
    raise exception '0235 refused: a body it replaces is not its reviewed predecessor';
  end if;
  if to_regprocedure('atum_private.matrix_executor_serving(text,text,timestamptz,timestamptz,timestamptz)') is not null
    or to_regprocedure('atum_private.cloud_trial_expire_ended(uuid)') is not null then
    raise exception '0235 refused: its helper functions already exist';
  end if;
end $$;

-- The one definition of "this executor's session can serve".  Pure: a function of the row, not a lookup.
create function atum_private.matrix_executor_serving(p_state text, p_session text, p_expires timestamptz, p_updated timestamptz, p_at timestamptz)
returns boolean language sql stable set search_path = pg_catalog, pg_temp as $$
  -- A rotation takes about a second (begin to finish, one MAS call with a 5 s timeout).  Past a minute it is
  -- not a rotation, it is a stuck one (the process died between begin and finish, or the response was unusable
  -- and the shell left it for the operator): that executor stops serving, so an idle holder is not kept as the
  -- desired destination while every claim it makes is refused.  begin sets updated_at and nothing else
  -- touches a rotating row until finish or revoke.
  select coalesce((p_state = 'active'
      or (p_state = 'rotating' and p_session is not null and p_updated > p_at - interval '60 seconds'))
    and p_expires is not null and p_expires > p_at, false);
$$;

-- Records the end of the owner's current trial when it has passed.  It is cloud_entitlement's former
-- UPDATE, with the guard of the 0183 hold in front: it takes the trial row first, as
-- cloud_admission_reserve does a few statements later, so an end or a decline another session is
-- committing is waited for, not raced, before admission reads entitlement.
create function atum_private.cloud_trial_expire_ended(p_owner uuid) returns integer
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_count integer;
begin
  perform 1 from atum.cloud_trials where owner = p_owner and state in ('preparing', 'active')
    order by offer_version desc limit 1 for update;
  update atum.cloud_trials t set state = 'expired', updated_at = clock_timestamp()
    where t.owner = p_owner and t.state = 'active' and t.ends_at <= clock_timestamp()
      and t.offer_version = (select max(c.offer_version) from atum.cloud_trials c
        where c.owner = p_owner and c.state in ('preparing', 'active'));
  get diagnostics v_count = row_count;
  return v_count;
end $$;

-- 1. cloud_entitlement is a read (0158's body; the trial's end is read, not written).
create or replace function atum.cloud_entitlement(p_owner uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_trial atum.cloud_trials; v_paid timestamptz; v_ended boolean := false;
begin
  perform atum_private.cloud_owner(p_owner);
  select * into v_trial from atum.cloud_trials where owner = p_owner and state in ('preparing', 'active')
    order by offer_version desc limit 1;
  if found then
    if v_trial.state = 'active' and v_trial.ends_at <= clock_timestamp() then
      -- 0235: a trial past its end is read as expired and nothing is written.  Admission
      -- (cloud_admission_expire_owner) and cloud_status record the end.
      v_ended := true;
    else
      return jsonb_build_object('effective', 'trial');
    end if;
  end if;
  select paid_through into v_paid from atum.cloud_paid_access where owner = p_owner and paid_through > clock_timestamp();
  if found then return jsonb_build_object('effective', 'paid', 'paidThrough', floor(extract(epoch from v_paid) * 1000)); end if;
  if v_ended or exists(select 1 from atum.cloud_trials where owner = p_owner and state = 'expired') then
    return jsonb_build_object('effective', 'none', 'reason', 'trial_expired');
  end if;
  if exists(select 1 from atum.cloud_trials where owner = p_owner) then
    return jsonb_build_object('effective', 'none', 'reason', 'trial_not_accepted');
  end if;
  if exists(select 1 from atum.cloud_paid_access where owner = p_owner) then
    return jsonb_build_object('effective', 'none', 'reason', 'paid_lapsed');
  end if;
  return jsonb_build_object('effective', 'none', 'reason', 'no_offer');
end $$;

-- 2. Admission records the trial's end before it reads entitlement (0158's body plus one statement).
create or replace function atum_private.cloud_admission_expire_owner(p_owner uuid, p_limit integer default 100) returns integer
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_id uuid; v_count integer := 0;
begin
  -- 0235: cloud_entitlement no longer ends a trial; the admission that is about to read it does.
  perform atum_private.cloud_trial_expire_ended(p_owner);
  for v_id in select id from atum.cloud_admission_reservations
    where owner = p_owner and state = 'open' and expires_at <= clock_timestamp()
    order by expires_at limit least(greatest(coalesce(p_limit, 100), 1), 1000) for update skip locked
  loop
    if atum_private.cloud_admission_expire_one(v_id) then v_count := v_count + 1; end if;
  end loop;
  return v_count;
end $$;

-- 3. The destination of a rotating executor with its session (0224's body; the last condition).
create or replace function atum_private.matrix_execution_destination(
  p_owner uuid,p_agent uuid,p_executor uuid
) returns text
language sql security definer set search_path=pg_catalog,pg_temp as $$
  select case
    when x.kind='cloud' and exists(
      select 1 from atum_private.cloud_enrollments e
      where e.owner=p_owner and e.agent=p_agent and e.executor=x.id and e.kind='cloud'
        and e.state not in ('revoking','revoked')
    ) then 'cloud'
    when x.kind='local' then (
      select 'mac:'||d.device_service_id::text
      from atum_private.device_services d
      where d.owner_principal=p_owner and d.state='active'
        and d.matrix_device_id=x.host_device
      order by d.created_at,d.device_service_id limit 1
    )
  end
  from atum.matrix_executors x
  where x.id=p_executor and x.owner=p_owner and x.agent=p_agent
    and atum_private.matrix_executor_serving(x.state,x.session_id,x.expires_at,x.updated_at,clock_timestamp());
$$;

-- 4. The inventory agrees (0224's body; the state-and-expiry tests).
create or replace function atum_private.matrix_execution_inventory(p_owner uuid,p_agent uuid)
returns table(
  destination text,executor uuid,eligible boolean,stable boolean,activity text,
  observed_at timestamptz,unavailable_state text,unavailable_reason text
)
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_now timestamptz:=clock_timestamp(); c record; d record;
  l atum_private.matrix_executor_leases; access jsonb;
begin
  select * into l from atum_private.matrix_executor_leases
    where agent=p_agent and owner=p_owner and expires_at>v_now;
  access:=atum.cloud_entitlement(p_owner);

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
  destination:='cloud'; executor:=c.executor;
  eligible:=c.executor is not null and c.enrollment_state='active' and c.trust='trusted'
    and coalesce(c.controller_active,false) and atum_private.matrix_executor_serving(c.executor_state,c.session_id,c.expires_at,c.executor_updated,v_now)
    and c.attempted_at>v_now-interval '60 seconds'
    and access->>'effective'<>'none'
    and atum_private.cloud_consent_current(p_owner,'cloud',c.disclosure_version)
    and exists(select 1 from atum_private.cloud_runtime_revisions r
      where r.active and r.revision=c.readiness->>'runtimeRevision'
        and r.capabilities=c.readiness->'capabilities'
        and r.definition_revision=(c.readiness->>'definitionRevision')::integer);
  stable:=coalesce(eligible,false);
  activity:=case when l.executor=c.executor and atum_private.matrix_cloud_holder_busy(p_agent,c.executor,l.token)
    then 'working' when exists(select 1 from atum.matrix_invocations mi
      where mi.agent=p_agent and mi.executor=c.executor and mi.expires_at>v_now
        and (mi.state in ('claimed','dispatched') or mi.state='completed' and mi.published_event is null))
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
    else 'upgrade_required' end;
  return next;

  for d in
    select ds.device_service_id,ds.created_at,x.id executor,x.state executor_state,x.session_id,x.expires_at,
      x.updated_at executor_updated,t.attempted_at
    from atum_private.device_services ds
    left join lateral (
      select lx.* from atum.matrix_executors lx
      where lx.owner=p_owner and lx.agent=p_agent and lx.kind='local'
        and lx.host_device=ds.matrix_device_id
      order by atum_private.matrix_executor_serving(lx.state,lx.session_id,lx.expires_at,lx.updated_at,v_now) desc,lx.updated_at desc,lx.id limit 1
    ) x on true
    left join atum_private.matrix_lease_attempts t on t.executor=x.id
    where ds.owner_principal=p_owner and ds.state='active'
    order by ds.created_at,ds.device_service_id
  loop
    destination:='mac:'||d.device_service_id::text; executor:=d.executor;
    eligible:=d.executor is not null and atum_private.matrix_executor_serving(d.executor_state,d.session_id,d.expires_at,d.executor_updated,v_now)
      and d.attempted_at>v_now-interval '60 seconds';
    stable:=coalesce(eligible,false);
    activity:=case when l.executor=d.executor and atum_private.matrix_cloud_holder_busy(p_agent,d.executor,l.token)
      then 'working' when exists(select 1 from atum.matrix_invocations mi
        where mi.agent=p_agent and mi.executor=d.executor and mi.expires_at>v_now
          and (mi.state in ('claimed','dispatched') or mi.state='completed' and mi.published_event is null))
      then 'busy' else 'idle' end;
    observed_at:=least(v_now,coalesce(d.attempted_at,d.created_at,v_now));
    unavailable_state:='offline';
    unavailable_reason:=case when d.executor is not null and (not atum_private.matrix_executor_serving(d.executor_state,d.session_id,d.expires_at,d.executor_updated,v_now)
      or d.attempted_at is not null) then 'stale' else 'not_present' end;
    return next;
  end loop;
end $$;

-- 5. The lease gate: busy before delete, and the stale-holder cleanup status used to do (0224's body).
create or replace function atum_private.matrix_execution_policy_lease_gate(
  p_owner uuid,p_agent uuid,p_executor uuid,p_input jsonb,p_readiness jsonb
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare p atum_private.matrix_execution_policies; l atum_private.matrix_executor_leases;
  desired record; destination text; v_now timestamptz:=clock_timestamp(); generation bigint;
  snapshot jsonb; projected_disabled text[]; all_disabled boolean;
begin
  select * into p from atum_private.matrix_execution_policies
    where owner=p_owner and agent=p_agent;
  if not found then return null; end if;
  if p_input->>'operation'='release' then return null; end if;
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

-- 6. The cloud lease wrapper sends a rotating executor through the gate (0224's body; one test).
create or replace function atum.cloud_controller_lease(p_controller uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments; ex uuid; gated jsonb; policy_saved boolean:=false;
begin
  if p_input is not null and jsonb_typeof(p_input)='object'
      and coalesce(p_input->>'executorId','') ~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$' then
    ex:=(p_input->>'executorId')::uuid;
    select * into e from atum_private.cloud_enrollments
      where executor=ex and controller=p_controller and kind='cloud';
    if found and atum_private.cloud_owner_serial(e.owner) then
      select exists(select 1 from atum_private.matrix_execution_policies p
        where p.owner=e.owner and p.agent=e.agent) into policy_saved;
      if policy_saved then
        perform pg_advisory_xact_lock_shared(hashtextextended('atum.answering:'||e.agent::text,0));
      end if;
    end if;
    if found and e.state='active' and e.trust='trusted'
        and exists(select 1 from atum.matrix_executors x where x.id=e.executor and x.owner=e.owner
          and x.agent=e.agent and x.kind='cloud' and atum_private.matrix_executor_serving(x.state,x.session_id,x.expires_at,x.updated_at,clock_timestamp()))
        and policy_saved
        and p_input->>'operation'='acquire' and p_input->'protocol'='3'::jsonb
        and jsonb_typeof(p_input->'readiness')='object'
        and coalesce(p_input->'readiness'->>'runtimeRevision','') ~ '^[a-f0-9]{10,64}$'
        and jsonb_typeof(p_input->'readiness'->'capabilities')='array'
        and coalesce(p_input->'readiness'->>'definitionRevision','') ~ '^[1-9][0-9]*$'
        and (not (p_input->'readiness' ? 'agentConversation') or p_input->'readiness'->'agentConversation'='true'::jsonb)
        and not exists(select 1 from jsonb_object_keys(p_input->'readiness') k
          where k not in ('runtimeRevision','capabilities','definitionRevision','agentConversation'))
        and (not (p_input ? 'leaseToken') or coalesce(p_input->>'leaseToken','') ~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$')
        and not exists(select 1 from jsonb_object_keys(p_input) k
          where k not in ('operation','executorId','protocol','readiness','leaseToken')) then
      gated:=atum_private.matrix_execution_policy_lease_gate(e.owner,e.agent,e.executor,p_input,p_input->'readiness');
      if gated is not null then return gated; end if;
    end if;
  end if;
  return atum_private.cloud_controller_lease_pre_0224(p_controller,p_input);
end $$;

-- 7. Status is a read (0228's body without its two lease deletes).
create or replace function atum.matrix_execution_status(p_owner uuid,p_agent uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare policy jsonb; l atum_private.matrix_executor_leases; desired record; i record;
  v_now timestamptz:=clock_timestamp(); current_destination text; desired_destination text;
  state text; destinations jsonb:='{}'::jsonb; disabled text[]; busy boolean:=false;
  entry jsonb;
begin
  policy:=atum_private.matrix_execution_policy_snapshot(p_owner,p_agent);
  select coalesce(array_agg(value),array[]::text[]) into disabled
    from jsonb_array_elements_text(policy->'disabled');
  select * into l from atum_private.matrix_executor_leases
    where owner=p_owner and agent=p_agent and expires_at>v_now;
  if found then
    current_destination:=atum_private.matrix_execution_destination(p_owner,p_agent,l.executor);
    -- 0235: a read.  A lease whose holder has no destination is reported as no current holder;
    -- removing the row is the lease path's job (matrix_execution_policy_lease_gate), behind its busy check.
    if current_destination is not null then
      busy:=atum_private.matrix_cloud_holder_busy(p_agent,l.executor,l.token);
    end if;
  end if;
  if current_destination is not null and busy then desired_destination:=current_destination;
  else select d.destination into desired_destination from atum_private.matrix_execution_desired(p_owner,p_agent) d; end if;
  if current_destination is not null and desired_destination is null and not busy then
    if cardinality(disabled)=jsonb_array_length(policy->'order') or current_destination=any(disabled) then
      -- 0235: reported as released; the holder's next renewal (owner_disabled) or its expiry removes the row.
      current_destination:=null;
    else
      -- An enabled holder whose eligibility just went stale keeps its finite
      -- existing term; it is still the only authority until renewal/expiry.
      desired_destination:=current_destination;
    end if;
  end if;
  if current_destination is not null then
    state:=case when desired_destination is not null and desired_destination<>current_destination then 'yielding' else 'working' end;
  elsif cardinality(disabled)=jsonb_array_length(policy->'order') then state:='paused';
  elsif desired_destination is not null then state:='idle';
  else state:='unavailable'; end if;

  for i in select * from atum_private.matrix_execution_inventory(p_owner,p_agent) loop
    if i.destination=current_destination then
      entry:=case when state='yielding'
        then jsonb_build_object('state','yielding','reason','higher_priority','observedAt',floor(extract(epoch from i.observed_at)*1000))
        else jsonb_build_object('state','working','observedAt',floor(extract(epoch from i.observed_at)*1000)) end;
    elsif i.destination=any(disabled) then
      entry:=jsonb_build_object('state','disabled','reason','owner_disabled','observedAt',floor(extract(epoch from i.observed_at)*1000));
    elsif i.eligible and i.stable then
      entry:=jsonb_build_object('state',case when i.activity='busy' then 'busy' else 'ready' end,
        'observedAt',floor(extract(epoch from i.observed_at)*1000))
        || case when i.activity='busy' then '{"reason":"busy"}'::jsonb else '{}'::jsonb end;
    else
      entry:=jsonb_build_object('state',i.unavailable_state,'reason',i.unavailable_reason,
        'observedAt',floor(extract(epoch from i.observed_at)*1000));
    end if;
    destinations:=destinations||jsonb_build_object(i.destination,entry);
  end loop;
  -- The inventory owns its own clock sample. Take the envelope clock only after
  -- every observation has been materialized; the frozen contract rejects a
  -- destination observation from the future.
  v_now:=clock_timestamp();
  return jsonb_build_object('profile','atum.execution-status/1','agentPrincipal',p_agent,
    'policyRevision',(policy->>'revision')::bigint,'asOf',floor(extract(epoch from v_now)*1000),
    'state',state,'current',current_destination,'desired',desired_destination,
    'order',policy->'order','disabled',policy->'disabled','destinations',destinations);
end $$;

-- 8. The cloud lease body serves a rotating executor (0214 body as moved by 0219; one test).
create or replace function atum_private.cloud_controller_lease_inner(p_controller uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments; x atum.matrix_executors; r jsonb; access jsonb; old_token uuid; new_token uuid;
  v_generation bigint; readiness jsonb:=p_input->'readiness';
begin
  if p_input is null or jsonb_typeof(p_input)<>'object' or p_input->'protocol'<>'3'::jsonb
    or p_input->>'operation' not in ('acquire','release')
    or coalesce(p_input->>'executorId','') !~ '^[0-9a-fA-F-]{36}$'
    or (p_input->>'operation'='acquire' and (readiness is null or jsonb_typeof(readiness)<>'object'
      or coalesce(readiness->>'runtimeRevision','') !~ '^[a-f0-9]{10,64}$'
      or jsonb_typeof(readiness->'capabilities')<>'array' or coalesce((readiness->>'definitionRevision')::integer,0)<1
      or (readiness ? 'agentConversation' and readiness->'agentConversation' is distinct from 'true'::jsonb)
      or exists(select 1 from jsonb_object_keys(readiness) k where k not in ('runtimeRevision','capabilities','definitionRevision','agentConversation'))))
    or (p_input->>'operation'='release' and coalesce(p_input->>'leaseToken','') !~ '^[0-9a-fA-F-]{36}$')
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('operation','executorId','protocol','readiness','leaseToken'))
  then raise exception 'matrix_invalid'; end if;
  if not atum_private.cloud_owner_serial((select owner from atum_private.cloud_enrollments where executor=(p_input->>'executorId')::uuid and controller=p_controller)) then return jsonb_build_object('held',false,'reason','not_eligible'); end if;
  select * into e from atum_private.cloud_enrollments where executor=(p_input->>'executorId')::uuid and controller=p_controller for update;
  if not found or e.kind<>'cloud' or e.state<>'active' or e.trust<>'trusted' then return jsonb_build_object('held',false,'reason','not_eligible'); end if;
  -- 0214: one writer per answering mode. A cloud term exists only for an agent that answers in the cloud.
  if p_input->>'operation'='acquire' and not exists(select 1 from atum.matrix_agents m where m.principal=e.agent and m.answering_mode='cloud') then
    delete from atum_private.matrix_executor_leases l where l.agent=e.agent and l.executor=e.executor;
    delete from atum_private.cloud_file_lease_attestations a where a.agent=e.agent and a.executor=e.executor;
    return jsonb_build_object('held',false,'reason','local_answering');
  end if;
  access:=atum.cloud_entitlement(e.owner);
  if access->>'effective'='none' then return jsonb_build_object('held',false,'reason',coalesce(access->>'reason','entitlement_required')); end if;
  if not atum_private.cloud_consent_current(e.owner,e.kind,e.disclosure_version) then return jsonb_build_object('held',false,'reason','consent_required'); end if;
  if p_input->>'operation'='acquire' and not exists(select 1 from atum_private.cloud_runtime_revisions v
      where v.active and v.revision=readiness->>'runtimeRevision' and v.capabilities=readiness->'capabilities'
        and v.definition_revision=(readiness->>'definitionRevision')::integer)
  then return jsonb_build_object('held',false,'reason','upgrade_required'); end if;
  select * into x from atum.matrix_executors where id=e.executor for share;
  if not atum_private.matrix_executor_serving(x.state,x.session_id,x.expires_at,x.updated_at,clock_timestamp()) then return jsonb_build_object('held',false,'reason','not_eligible'); end if;
  select token into old_token from atum_private.matrix_executor_leases where agent=e.agent for share;
  r:=atum_private.matrix_executor_lease_selected(e.owner,jsonb_strip_nulls(jsonb_build_object('operation',p_input->>'operation','executorId',e.executor,'protocol',2,'leaseToken',p_input->>'leaseToken')),true,readiness);
  if p_input->>'operation'='release' then
    if not exists(select 1 from atum_private.matrix_executor_leases l where l.agent=e.agent and l.executor=e.executor
        and l.token=(p_input->>'leaseToken')::uuid) then
      delete from atum_private.cloud_file_lease_attestations a where a.agent=e.agent and a.executor=e.executor
        and a.lease_token=(p_input->>'leaseToken')::uuid;
    end if;
    return r;
  end if;
  if r->>'held'<>'true' then return r; end if;
  new_token:=(r->>'leaseToken')::uuid;
  insert into atum_private.cloud_file_lease_attestations(agent,executor,lease_token,runtime_revision,definition_revision,capabilities)
    values(e.agent,e.executor,new_token,readiness->>'runtimeRevision',(readiness->>'definitionRevision')::integer,readiness->'capabilities')
    on conflict(agent) do update set executor=excluded.executor,lease_token=excluded.lease_token,runtime_revision=excluded.runtime_revision,
      definition_revision=excluded.definition_revision,capabilities=excluded.capabilities,attested_at=clock_timestamp();
  return r;
end $$;

-- 9. The shared lease body serves a rotating executor (0168's body; one test).
create or replace function atum_private.matrix_executor_lease_selected(p_owner uuid,p_input jsonb,p_cloud boolean,p_readiness jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum.matrix_executors; a atum.matrix_agents; l atum_private.matrix_executor_leases;
  op text:=p_input->>'operation'; ex uuid; v_now timestamptz; v2 boolean:=p_input->'protocol'='2'::jsonb;
  enabled boolean; preferred record; sender text; old_token uuid; v_generation bigint; yielding boolean:=false; reason text;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object' or op is null or op not in ('acquire','release')
    or coalesce(p_input->>'executorId','') !~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
    or (p_input ? 'protocol' and not coalesce(v2,false))
    or (p_input ? 'leaseToken' and (not coalesce(v2,false) or coalesce(p_input->>'leaseToken','') !~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'))
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('operation','executorId','protocol','leaseToken'))
    then raise exception 'matrix_invalid'; end if;
  ex:=(p_input->>'executorId')::uuid;
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  -- Serialize first activation with all acquisition and invocation admission.
  select m.* into a from atum.matrix_executors x join atum.matrix_agents m on m.principal=x.agent and m.owner=x.owner
    join atum.assistants s on s.principal=m.principal and s.owner_principal=m.owner and s.status='active'
    where x.id=ex and x.owner=p_owner and m.app_id is null for update of m;
  if not found then raise exception 'matrix_denied'; end if;
  perform 1 from atum.principals where id=a.principal and kind='agent' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  select * into e from atum.matrix_executors where id=ex and owner=p_owner for share;
  v_now:=clock_timestamp();
  if not found or not atum_private.matrix_executor_serving(e.state,e.session_id,e.expires_at,e.updated_at,v_now) or e.agent<>a.principal or (p_cloud and e.kind<>'cloud') or (op='acquire' and not p_cloud and e.kind<>'local'
      and exists(select 1 from atum_private.matrix_lease_selection_policy s where s.enabled))
    then raise exception 'matrix_denied'; end if;
  select * into l from atum_private.matrix_executor_leases where agent=a.principal for update;

  if not coalesce(v2,false) and a.answering_boundary is not null then
    return jsonb_build_object('held',false,'reason','upgrade_required');
  end if;
  if op='release' then
    delete from atum_private.matrix_executor_leases where agent=a.principal and executor=ex
      and (not coalesce(v2,false) or token::text=p_input->>'leaseToken');
    return jsonb_build_object('held',false);
  end if;
  if v2 and a.answering_boundary is null then
    -- Old local-only dispatches cannot be recovered. Do not scan before their
    -- final lease has expired, and do not allow an old client to renew it.
    a.answering_boundary:=greatest(v_now,l.expires_at);
    update atum.matrix_agents set answering_boundary=a.answering_boundary where principal=a.principal;
  end if;
  if v2 and a.answering_boundary>v_now then
    return jsonb_build_object('held',false,'until',floor(extract(epoch from a.answering_boundary)*1000));
  end if;
  if v2 and p_input ? 'leaseToken' and (l.token is null or l.token::text<>p_input->>'leaseToken' or l.executor<>ex or l.expires_at<=v_now) then
    return jsonb_build_object('held',false,'reason','stale_term');
  end if;
  select null::uuid as executor,null::timestamptz as until_at,1::bigint as eligible_count into preferred;
  select s.enabled into enabled from atum_private.matrix_lease_selection_policy s where singleton;
  if coalesce(v2,false) and (p_cloud or e.kind='local') then
    insert into atum_private.matrix_lease_attempts(executor,owner,agent,attempted_at,readiness)
      values(ex,p_owner,a.principal,v_now,p_readiness)
      on conflict(executor) do update set attempted_at=excluded.attempted_at,readiness=excluded.readiness;
  end if;
  if enabled and v2 then
    select sender_device into sender from atum_private.matrix_answering_preferences where agent=a.principal and owner=p_owner;
    select * into preferred from atum_private.matrix_preferred_executor(p_owner,a.principal,sender);
    if (l.executor is null or l.expires_at<=v_now) and preferred.executor is distinct from ex then
      return jsonb_build_object('held',false,'until',floor(extract(epoch from coalesce(preferred.until_at,v_now+interval '60 seconds'))*1000))
        || case when p_cloud then jsonb_build_object('reason','not_preferred') else '{}'::jsonb end;
    end if;
    yielding:=p_cloud and l.executor=ex and l.expires_at>v_now and preferred.executor is distinct from ex
      and not atum_private.matrix_cloud_holder_busy(a.principal,ex,l.token);
  end if;
  old_token:=l.token;
  if l.executor is not null and l.executor<>ex and l.expires_at>v_now then
    return jsonb_build_object('held',false,'until',floor(extract(epoch from l.expires_at)*1000));
  end if;
  insert into atum_private.matrix_executor_leases as current_lease(agent,owner,executor,device,acquired_at,expires_at)
    values(a.principal,p_owner,ex,e.device,v_now,least(e.expires_at,v_now+interval '90 seconds'))
    on conflict(agent) do update set owner=excluded.owner,executor=excluded.executor,device=excluded.device,
      acquired_at=case when current_lease.executor=ex and current_lease.expires_at>v_now then current_lease.acquired_at else v_now end,
      token=case when current_lease.executor=ex and current_lease.expires_at>v_now then current_lease.token else gen_random_uuid() end,
      expires_at=excluded.expires_at returning * into l;
  reason:=case when old_token=l.token then 'holder_retained'
    when coalesce(preferred.eligible_count,1)=1 then 'only_eligible'
    when e.host_device=sender or (p_cloud and not exists(select 1 from atum.matrix_executors sx
      where sx.owner=p_owner and sx.agent=a.principal and sx.kind='local' and sx.host_device=sender))
      then 'preferred_surface' else 'fallback' end;
  if old_token is distinct from l.token then
    insert into atum_private.cloud_lease_generations(agent,generation,selection_reason) values(a.principal,1,reason)
      on conflict(agent) do update set generation=atum_private.cloud_lease_generations.generation+1,selection_reason=excluded.selection_reason
      returning generation into v_generation;
  else
    select generation into v_generation from atum_private.cloud_lease_generations where agent=a.principal;
  end if;
  return jsonb_build_object('held',true,'executorId',ex,'acquiredAt',floor(extract(epoch from l.acquired_at)*1000),
    'expiresAt',floor(extract(epoch from l.expires_at)*1000)) || case when v2 then
    jsonb_build_object('leaseToken',l.token,'boundary',ceil(extract(epoch from a.answering_boundary)*1000)) else '{}'::jsonb end || case when p_cloud then jsonb_build_object('selection',jsonb_build_object(
      'generation',coalesce(v_generation,1),'reason',reason,'yield',coalesce(yielding,false))) else '{}'::jsonb end;
end $$;

-- 10. A rotating executor records the outcome of work it holds (0146's body; one test).
create or replace function atum.matrix_participant_invocation(p_owner uuid,p_input jsonb,p_app uuid,p_version uuid) returns jsonb
language plpgsql security invoker set search_path = pg_catalog, pg_temp as $$
declare e atum.matrix_executors; a atum.matrix_agents; i atum.matrix_invocations;
  op text:=p_input->>'operation'; rid text:=p_input->>'roomId'; eid text:=p_input->>'eventId';
  h text:=p_input->>'requestHash'; sender text:=p_input->>'senderDevice'; ex uuid; c jsonb;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object' or op is null or op not in ('claim','dispatch','complete','published')
    or rid is null or rid !~ '^!.+' or length(rid)>1024 or eid is null or eid !~ '^\$.+' or length(eid)>1024
    or h is null or h !~ '^[a-f0-9]{64}$' or sender is null or length(sender) not between 1 and 255
    or p_input->>'executorId' is null
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in
      ('operation','roomId','eventId','requestHash','senderDevice','executorId','invocationId','publishedEvent'))
    then raise exception 'matrix_invalid'; end if;
  ex:=(p_input->>'executorId')::uuid;
  if p_app is not null then
    c:=atum.matrix_app_proxy_context(p_owner,p_app);
    if c is null or p_version is null or c->>'appVersionId'<>p_version::text then raise exception 'matrix_denied'; end if;
  end if;
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  if p_app is null then
    select m.* into a from atum.matrix_executors x join atum.matrix_agents m on m.principal=x.agent and m.owner=x.owner
      join atum.assistants s on s.principal=m.principal and s.owner_principal=m.owner and s.status='active'
      where x.id=ex and x.owner=p_owner and m.app_id is null for share of m;
  else
    select * into a from atum.matrix_agents where owner=p_owner and app_id=p_app for share;
  end if;
  if not found then raise exception 'matrix_denied'; end if;
  if p_app is not null and a.installation_id::text is distinct from c->>'installationId'
    then raise exception 'matrix_denied'; end if;
  perform 1 from atum.principals where id=a.principal and kind=case when p_app is null then 'agent' else 'app' end and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  select * into e from atum.matrix_executors where id=ex and owner=p_owner for share;
  -- 0235: an executor whose session is being rotated may still record the outcome of work it
  -- already holds (complete, published); it takes no new work (claim, dispatch) until finish.
  if not found or (e.state<>'active' and not (e.state='rotating' and op in ('complete','published')
      and atum_private.matrix_executor_serving(e.state,e.session_id,e.expires_at,e.updated_at,clock_timestamp())))
    or e.expires_at<=clock_timestamp() or e.expires_at is null then raise exception 'matrix_denied'; end if;
  if e.agent<>a.principal
    or (p_app is not null and (e.app_version::text is distinct from c->>'appVersionId'
      or e.link_epoch::text is distinct from c->>'linkEpoch')) then raise exception 'matrix_denied'; end if;
  insert into atum.matrix_invocations(room,event,agent,owner,executor,request_hash,sender_device,agent_device,fence,state,expires_at,app_version,link_epoch)
    select rid,eid,a.principal,p_owner,ex,h,sender,e.device,gen_random_uuid(),'claimed',least(e.expires_at,clock_timestamp()+interval '120 seconds'),e.app_version,e.link_epoch
    where op='claim' on conflict do nothing;
  select * into i from atum.matrix_invocations where room=rid and event=eid and agent=a.principal for update;
  if not found or i.owner<>p_owner or i.request_hash<>h
    or i.app_version is distinct from e.app_version or i.link_epoch is distinct from e.link_epoch then raise exception 'matrix_denied'; end if;
  if op='claim' and i.state='claimed' and i.expires_at<=clock_timestamp() then
    update atum.matrix_invocations set executor=ex,sender_device=sender,agent_device=e.device,
      fence=gen_random_uuid(),expires_at=least(e.expires_at,clock_timestamp()+interval '120 seconds')
      where room=rid and event=eid and agent=a.principal returning * into i;
  end if;
  if i.executor<>ex or i.sender_device<>sender or i.agent_device<>e.device or
    (op<>'claim' and (p_input->>'invocationId' is null or p_input->>'invocationId'<>i.fence::text)) then raise exception 'matrix_denied'; end if;
  if op='dispatch' then
    if i.state<>'claimed' or i.expires_at<=clock_timestamp() then raise exception 'matrix_denied'; end if;
    update atum.matrix_invocations set state='dispatched' where room=rid and event=eid and agent=a.principal;
  elsif op='complete' then
    if i.state not in ('dispatched','completed') then raise exception 'matrix_denied'; end if;
    update atum.matrix_invocations set state='completed',transaction_id=coalesce(transaction_id,gen_random_uuid())
      where room=rid and event=eid and agent=a.principal;
  elsif op='published' then
    if i.state<>'completed' or i.transaction_id is null or p_input->>'publishedEvent' is null
      or p_input->>'publishedEvent' !~ '^\$.+' or length(p_input->>'publishedEvent')>1024
      or (i.published_event is not null and i.published_event<>p_input->>'publishedEvent') then raise exception 'matrix_denied'; end if;
    update atum.matrix_invocations set published_event=p_input->>'publishedEvent' where room=rid and event=eid and agent=a.principal;
  end if;
  select * into i from atum.matrix_invocations where room=rid and event=eid and agent=a.principal;
  return jsonb_strip_nulls(jsonb_build_object('invocationId',i.fence,'state',i.state,'expiresAt',floor(extract(epoch from i.expires_at)*1000),
    'owner',p_owner,'payer',p_owner,'capability',case when p_app is null then 'local-hermes-turn' else 'app-turn' end,'executorId',ex,'agentPrincipal',a.principal,
    'agentDevice',e.device,'roomId',rid,'eventId',eid,'requestHash',h,'senderDevice',sender,
    'transactionId',i.transaction_id,'publishedEvent',i.published_event)) ||
    case when p_app is null then '{}'::jsonb else jsonb_build_object('appId',p_app,
      'installationId',a.installation_id,'appVersionId',i.app_version,'linkEpoch',i.link_epoch) end;
end $$;

-- 11. A running turn's model and file calls survive the rotation second (0159's body, renamed by 0226 to
-- atum_private.cloud_model_grant_check_pre_0226; the executor select only).  The gateway calls
-- atum.cloud_model_grant_check on every model request with no cache, the controller's file calls and the Store's
-- model binding go through it too, and its inner body asked for state = 'active': a request made while the
-- executor rotates was answered {state:'revoked'} (a 401 the runtime does not retry) and ended the turn the
-- lease fix above had just kept alive.  The grant stays bound to the unexpired term, its dispatched invocation
-- and its own expiry, so a rotating executor takes no new work here; it also now needs an unexpired session,
-- which a rotating or active executor has had since its last rotation by construction.
create or replace function atum_private.cloud_model_grant_check_pre_0226(p_token_digest text,p_controller uuid,p_credential_digest text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare g atum_private.cloud_model_grants; e atum_private.cloud_enrollments; x atum.matrix_executors;
  l atum_private.matrix_executor_leases; i atum.matrix_invocations; c atum_private.cloud_controllers;
  k atum_private.cloud_controller_credentials; owner_row atum.principals; agent_row atum.principals; assistant_row atum.assistants; access jsonb;
begin
  if p_token_digest !~ '^[a-f0-9]{64}$' or p_credential_digest !~ '^[a-f0-9]{64}$' then return jsonb_build_object('state','revoked'); end if;
  -- Read the immutable grant owner only to acquire the per-owner fence. Every authority
  -- mutation takes that fence before a DA row; its shared principal lock also precedes
  -- executor locks, matching 0153 suspension.
  select * into g from atum_private.cloud_model_grants where token_digest=p_token_digest and controller=p_controller;
  if not found or not atum_private.cloud_owner_serial(g.owner) then return jsonb_build_object('state','revoked'); end if;
  -- These locks deliberately live until the caller's transaction finishes its CM model
  -- reservation. The owner fence serializes stop/revoke with this check; credential
  -- retirement takes only its own credential row.
  select * into c from atum_private.cloud_controllers where id=p_controller and active and retired_at is null for share;
  select * into k from atum_private.cloud_controller_credentials where controller=p_controller and retired_at is null
    and atum_private.cloud_digest_equal(digest,p_credential_digest) for share;
  if c.id is null or k.digest is null then return jsonb_build_object('state','revoked'); end if;
  select * into g from atum_private.cloud_model_grants where token_digest=p_token_digest and controller=p_controller for share;
  if not found or g.stopped_at is not null or g.expires_at<=clock_timestamp() then return jsonb_build_object('state','revoked'); end if;
  select * into e from atum_private.cloud_enrollments where id=g.enrollment and state='active' and trust='trusted' for share;
  select * into x from atum.matrix_executors where id=g.executor and atum_private.matrix_executor_serving(state,session_id,expires_at,updated_at,clock_timestamp()) for share;
  select * into owner_row from atum.principals where id=g.owner and state='active' for share;
  select * into agent_row from atum.principals where id=g.agent and state='active' for share;
  select * into assistant_row from atum.assistants where principal=g.agent and owner_principal=g.owner and status='active' for share;
  access:=atum.cloud_entitlement(g.owner);
  if e.id is null or x.id is null or owner_row.id is null or agent_row.id is null or assistant_row.principal is null
    or access->>'effective'='none' or not atum_private.cloud_consent_current(e.owner,e.kind,e.disclosure_version)
  then return jsonb_build_object('state','revoked'); end if;
  select * into l from atum_private.matrix_executor_leases where agent=g.agent and executor=g.executor
    and token=g.lease_token and expires_at>clock_timestamp() for share;
  select * into i from atum.matrix_invocations where fence=g.invocation and state='dispatched' and lease_token=g.lease_token for share;
  if l.agent is null or i.fence is null or exists(select 1 from atum_private.cloud_invocation_stops s where s.invocation=g.invocation)
  then return jsonb_build_object('state','revoked'); end if;
  return jsonb_build_object('state','active','owner',g.owner,'agentPrincipal',g.agent,'reservationId',g.reservation,'funding',g.funding,
    'aliases',g.aliases,'ceilingMicroProtons',g.ceiling_micro_protons,'expiresAt',floor(extract(epoch from g.expires_at)*1000));
end $$;

-- 12. The controller's room cursors answer during a rotation (0219's body; the executor test only).  The
-- controller flushes its cursors every tick, so the rotation second used to fail one write with matrix_denied.
create or replace function atum.cloud_controller_room_cursors(p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments; x atum.matrix_executors; item jsonb; v_now timestamptz:=clock_timestamp();
begin
  if p_input is null or jsonb_typeof(p_input)<>'object' or p_input->>'operation' not in ('read','write')
    or p_input->>'executorId' is distinct from p_executor::text
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('operation','executorId','cursors'))
    or (p_input->>'operation'='read' and p_input ? 'cursors')
    or (p_input->>'operation'='write' and (not (p_input ? 'cursors') or jsonb_typeof(p_input->'cursors')<>'array'
      or jsonb_array_length(p_input->'cursors')>100)) then
    raise exception 'matrix_invalid';
  end if;
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest) then raise exception 'matrix_denied'; end if;
  select * into e from atum_private.cloud_enrollments where controller=p_controller and executor=p_executor for share;
  select * into x from atum.matrix_executors where id=p_executor and owner=e.owner for share;
  if not found or e.kind<>'cloud' or e.state<>'active' or e.trust<>'trusted' or e.agent is null
    or not atum_private.matrix_executor_serving(x.state,x.session_id,x.expires_at,x.updated_at,v_now) then raise exception 'matrix_denied'; end if;

  if p_input->>'operation'='read' then
    return jsonb_build_object('profile','atum.cloud-room-cursors/1','cursors',coalesce((
      select jsonb_agg(jsonb_build_object('roomId',c.room,'cursor',c.cursor) order by c.room)
      from (select room,cursor from atum_private.cloud_room_cursors
        where owner=e.owner and agent=e.agent order by updated_at desc,room limit 1000) c),'[]'::jsonb));
  end if;
  if (select count(*)<>count(distinct value->>'roomId') from jsonb_array_elements(p_input->'cursors')) then
    raise exception 'matrix_invalid';
  end if;
  for item in select value from jsonb_array_elements(p_input->'cursors') loop
    if jsonb_typeof(item)<>'object' or exists(select 1 from jsonb_object_keys(item) k where k not in ('roomId','cursor'))
      or not (item ?& array['roomId','cursor']) or octet_length(coalesce(item->>'roomId','')) not between 2 and 1024
      or coalesce(item->>'roomId','') !~ '^![!-~]+$'
      or jsonb_typeof(item->'cursor')<>'number' or coalesce(item->>'cursor','') !~ '^(0|[1-9][0-9]{0,15})$'
      or (item->>'cursor')::numeric>9007199254740991 then raise exception 'matrix_invalid'; end if;
    insert into atum_private.cloud_room_cursors(agent,owner,room,cursor,updated_at)
      values(e.agent,e.owner,item->>'roomId',(item->>'cursor')::bigint,v_now)
      on conflict(agent,room) do update set cursor=excluded.cursor,updated_at=excluded.updated_at
        where atum_private.cloud_room_cursors.cursor<excluded.cursor;
  end loop;
  return jsonb_build_object('profile','atum.cloud-room-cursors/1','saved',true);
end $$;

-- 13. File readiness does not flicker during a rotation (0163's body; the executor join only).
create or replace function atum.cloud_file_status(p_owner uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare agents jsonb;
begin
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  select coalesce(jsonb_agg(jsonb_build_object('agentPrincipal',m.principal,'available',
    exists(select 1
      from atum_private.cloud_enrollments e
      join atum.matrix_executors x on x.id=e.executor
        and atum_private.matrix_executor_serving(x.state,x.session_id,x.expires_at,x.updated_at,clock_timestamp())
      join atum_private.matrix_executor_leases l on l.agent=e.agent and l.executor=e.executor and l.expires_at>clock_timestamp()
      join atum_private.cloud_file_lease_attestations t on t.agent=e.agent and t.executor=e.executor and t.lease_token=l.token
      join atum_private.cloud_runtime_revisions v on v.active and v.revision=t.runtime_revision
        and v.definition_revision=t.definition_revision and v.capabilities=t.capabilities
      where e.owner=p_owner and e.agent=m.principal and e.kind='cloud' and e.state='active' and e.trust='trusted'
        and t.capabilities @> '["files"]'::jsonb
        and exists(select 1 from atum_private.drive_mappings d where d.principal=p_owner and d.state='active')
        and (atum.cloud_entitlement(p_owner)->>'effective')<>'none'
        and atum_private.cloud_consent_current(p_owner,e.kind,e.disclosure_version)
    )) order by m.principal),'[]'::jsonb) into agents
  from atum.matrix_agents m
    join atum.principals p on p.id=m.principal and p.kind='agent' and p.state='active'
    join atum.assistants a on a.principal=m.principal and a.owner_principal=m.owner and a.status='active'
  where m.owner=p_owner and m.app_id is null;
  return jsonb_build_object('agents',agents);
end $$;

revoke all on function atum_private.cloud_trial_expire_ended(uuid),
  atum_private.cloud_admission_expire_owner(uuid,integer),
  atum_private.matrix_execution_destination(uuid,uuid,uuid),
  atum_private.matrix_execution_inventory(uuid,uuid),
  atum_private.matrix_execution_policy_lease_gate(uuid,uuid,uuid,jsonb,jsonb),
  atum_private.cloud_controller_lease_inner(uuid,jsonb),
  atum_private.matrix_executor_lease_selected(uuid,jsonb,boolean,jsonb)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function atum.cloud_entitlement(uuid),atum.matrix_execution_status(uuid,uuid),
  atum.cloud_controller_lease(uuid,jsonb),atum.matrix_participant_invocation(uuid,jsonb,uuid,uuid)
  from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.cloud_entitlement(uuid),atum.matrix_execution_status(uuid,uuid),
  atum.cloud_controller_lease(uuid,jsonb),atum.matrix_participant_invocation(uuid,jsonb,uuid,uuid)
  to service_role;
-- The serving predicate is pure (its five arguments in, one boolean out; it reads no table), and
-- atum.matrix_participant_invocation is SECURITY INVOKER: the Shell calls it as service_role, so
-- service_role must be able to execute the predicate it now calls. Nothing else may.
revoke all on function atum_private.matrix_executor_serving(text,text,timestamptz,timestamptz,timestamptz)
  from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum_private.matrix_executor_serving(text,text,timestamptz,timestamptz,timestamptz)
  to service_role;

commit;
