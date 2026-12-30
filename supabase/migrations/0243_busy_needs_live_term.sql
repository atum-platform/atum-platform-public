-- 0243: a turn stamped with a lease term makes its executor busy only while that term is live (reliability program R8, cases c2 and c3).
--
-- Evidence.  atum-app PR #605 (branch fix/r3-cloud-no-dup-no-stuck-no-drop, issue #603 items 1 to 3) replayed R8's c2-graceful-restart and
-- c3-da-egress-cut cases against real SQL through 0239 and found that 0238's atum_private.matrix_execution_inventory marks an executor BUSY
-- while any invocation of its own is unexpired and not completed, whether or not the executor still holds a live lease term (its
-- second `activity` arm; the first, 'working', is the holder's own term and is right).  After a controller restart or a lost term
-- (a graceful release, a lease that ran out, a cut egress) the executor's next acquire therefore met `activity <> 'idle'` in
-- matrix_execution_desired, desired was empty, and the lease gate answered `not_preferred` until the old invocation expired: 600 s on the
-- H2 rig, 1,800 s in production (a dispatched automatic turn is given 30 minutes, 0168).  Nobody else could take the stale queue item
-- meanwhile (it stays 'taken'), so a restart cost the agent up to half an hour of silence.  The same stale invocation also made a
-- destination look busy to the watchdog's "is another destination idle" test and to the status view ('busy' instead of 'ready').
--
-- The rule.  0238 (b) already says it for the off switch: a turn is in flight only under a LIVE term, because nothing can commit it
-- otherwise (the controller abandons it through the ordinary stale list).  The inventory now says the same.  There are two kinds of
-- in-flight invocation (0168):
--   * stamped (admission 'automatic', lease_token = the term): the claim stamps it and a dispatch must name the same live term.  While
--     the term is live it is the holder's own work and the first arm, 'working' (matrix_cloud_holder_busy), counts it; once the term is
--     gone it cannot go on under it, and what becomes of the item is the new term's controller's to settle (abandon, put back or adopt:
--     0182, 0239), so it is not activity.  The second arm no longer counts it.
--   * unstamped (admission 'interactive', lease_token null): the owner talking to a Mac directly.  It is not tied to a term, it is really
--     running on its executor, and the second arm keeps counting it, whoever holds the term (supabase/tests/0224 pins that: "a non-holder
--     with live work is busy rather than ready").
-- So the second arm gains one condition, `mi.lease_token is null`, in the cloud and in the Mac loop.  Nothing else changes: a busy
-- holder is still 'working', never preempted and still desired; the lease gate, matrix_execution_desired, matrix_execution_status and the
-- watchdog keep their 0238 bodies and simply read the corrected inventory.
--
-- Why not the one-line change proposed with the evidence ("an invocation is activity only when its executor holds a live term").  Run on
-- a real PostgreSQL replay through 0241 before this body was written, it fails two ways.  (1) It lets the acquire through and then
-- answers the very next renewal `selection.yield = true, reason = higher_priority`, every renewal, for the rest of the old invocation's life:
-- a new term is a new token (the lease row keeps its token only while the same executor renews an unexpired lease, 0235), so after the
-- acquire that follows a lost term the executor DOES hold a live term, the old term's invocation is still unexpired and counted, the
-- executor is not "desired" because its inventory says busy, and the gate asks it to yield to nobody (the renewal assertions of sections
-- A and B of supabase/tests/0243 fail on that variant).  (2) It stops counting an interactive turn of an executor that does not hold the
-- term, which supabase/tests/0224 pins ("a non-holder with live work is busy rather than ready"; it fails on that variant too).  A dead
-- term's turn is not activity of the live term; an interactive turn is activity of its executor.
--
-- What this does not do.  It does not abandon, requeue or complete the stale queue item or its invocation (the controller does, through
-- the abandon and the 0239 requeue; PR #605's controller-side workaround becomes unnecessary for this cause and is harmless), and it does
-- not shorten any expiry.  Invocation expiry (a dispatched automatic turn lives 30 minutes) still bounds a turn whose executor keeps its
-- term.
--
-- Guard.  Replaces ONE body, production's exactly: atum_private.matrix_execution_inventory(uuid,uuid), md5 ffdff58ae63037d7163a5d34546ffcd0
-- (the body 0238 installs: docs/operations/2026-10-17-r5-platform-hardening.md step 1; 0236 to 0239 are applied in production).  It
-- refuses on any other body, so a second apply refuses too, and it checks the new body's md5 before it commits.  A later lane that
-- changes the inventory rebases this migration onto its body.  No object is added; the function's privileges are those it has
-- (create or replace keeps them: no API role executes it, neither service_role, authenticated, anon, ledger_service nor atum_drive_ingress).
-- Rollback: supabase/rollbacks/0243_busy_needs_live_term.down.sql restores 0238's body byte for byte, with its own guard.  It goes
-- BEFORE the rollback of 0238 (0238's rollback refuses while the inventory is not its own body).
-- Runbook: docs/operations/2026-10-18-0243-busy-needs-live-term.md.
begin;
set local lock_timeout = '5s';

do $guard$
begin
  -- A missing function reads as null, which is distinct from every md5, so it refuses too.
  if md5((select prosrc from pg_proc where oid = to_regprocedure('atum_private.matrix_execution_inventory(uuid,uuid)')))
      is distinct from 'ffdff58ae63037d7163a5d34546ffcd0' then
    raise exception '0243 refused: atum_private.matrix_execution_inventory is not the reviewed 0238 body';
  end if;
end $guard$;

-- atum_private.matrix_execution_inventory (0238): old md5 ffdff58ae63037d7163a5d34546ffcd0, new md5 b5f2ee758c78649ad7c5a7744fc882ee.  The edits are the two `activity`
-- arms marked 0243; the rest is 0238's text.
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
    then 'working'
    -- 0243 (R8 c2/c3): a turn stamped with a lease term belongs to that term: while the term is live it is the holder's own work
    -- (counted above), and once the term is gone it cannot go on under it (the new term's controller abandons, puts back or adopts
    -- the item), so it is not activity.  What is not tied to a term (an interactive admission, lease_token null) is in flight on its
    -- executor whoever holds the term.
    when exists(select 1 from atum.matrix_invocations mi
      where mi.agent=p_agent and mi.executor=c.executor and mi.expires_at>v_now and mi.lease_token is null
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
      then 'working'
      -- 0243 (R8 c2/c3): the same rule for a Mac.
      when exists(select 1 from atum.matrix_invocations mi
        where mi.agent=p_agent and mi.executor=d.executor and mi.expires_at>v_now and mi.lease_token is null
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

do $post$
begin
  if md5((select prosrc from pg_proc where oid = to_regprocedure('atum_private.matrix_execution_inventory(uuid,uuid)')))
      is distinct from 'b5f2ee758c78649ad7c5a7744fc882ee' then
    raise exception '0243 internal: atum_private.matrix_execution_inventory is not the reviewed body';
  end if;
end $post$;

-- Privileges are those of the function replaced (create or replace keeps them): no API role (service_role, authenticated, anon,
-- ledger_service, atum_drive_ingress) executes the inventory.
commit;
