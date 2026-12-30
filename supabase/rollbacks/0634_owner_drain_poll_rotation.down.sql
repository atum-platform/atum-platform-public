-- Restore 0463's atum.host_drain_poll body verbatim and drop owner_drain_cursors (S1b rollback).
--
-- The 0463 page lists only the oldest 32 unresolved rows of a host queue. 0634 lets a
-- host start work that sits beyond row 32. Restoring 0463 while such work is still
-- held would hide its release from the host for good, and the host's durable owner
-- latch would never clear. So this refuses while any row beyond row 32 on an enrolled
-- incarnation is an active drain, or a released request with no resume-phase report
-- (resume_state = 'pending' and resume_reports = '{}'). A resume-phase report proves
-- the host has seen the release and dropped the latch. Refusal aborts the transaction:
-- 0634 stays installed until those releases finish.
--
-- An incarnation that is no longer enrolled cannot poll, so no page can release it
-- and it does not hold the rollback. An enrolled host that is merely offline does.
--
-- Lock order is enrolment (share), owner_drains (access exclusive), then cursor table
-- (access exclusive). This matches host_drain_poll and 0573 erasure (owner_drains before
-- owner_drain_cursors), avoids upgrading owner_drains during DROP TABLE (which drops the
-- ON DELETE CASCADE FK trigger on owner_drains), and never takes a conflicting lock on
-- owner_drain_hosts, preventing deadlocks with host_drain_request, host_drain_ack, and 0573.
--
-- `create or replace` preserves every existing ACL, including the operator-provisioned
-- atum_host_bridge grant (deploy/activation/bridge-login.sql). The guard refuses unless
-- the installed body is 0634's (or already 0463's).
begin;
set local lock_timeout = '5s';

do $guard$
declare v_md5 text; v_requests bigint; v_queues bigint;
begin
  select md5(prosrc) into v_md5 from pg_catalog.pg_proc
  where oid = to_regprocedure('atum.host_drain_poll(uuid,uuid,text,uuid)');
  if v_md5 is null or v_md5 not in ('2f61826f8bbbd7512829f2241778784e','5b26f9a9b9f309967b3f51efade16865') then
    raise exception '0634 rollback refused: atum.host_drain_poll is not the 0634 body (md5 %)', v_md5;
  end if;
  lock table atum_private.agent_runtime_hosts in share mode;
  lock table atum_private.owner_drains in access exclusive mode;
  if to_regclass('atum_private.owner_drain_cursors') is not null then
    lock table atum_private.owner_drain_cursors in access exclusive mode;
  end if;
  select count(*),count(distinct (q.owner,q.computer,q.incarnation)) into v_requests,v_queues
  from (select h.owner,h.computer,h.incarnation,d.resume_requested,h.resume_state,h.resume_reports,
          -- Rows at or before this one in 0463's order. Counting peers keeps a created_at tie on the safe side.
          count(*) over (partition by h.owner,h.computer,h.incarnation order by d.created_at) as place
        from atum_private.owner_drain_hosts h join atum_private.owner_drains d using(owner,request)
        where not d.resume_requested or h.resume_state<>'resumed') q
  join atum_private.agent_runtime_hosts e on e.computer=q.computer and e.incarnation=q.incarnation
  where q.place>32 and (not q.resume_requested or (q.resume_state='pending' and q.resume_reports='{}'));
  if v_requests>0 then
    raise exception '0634 rollback refused: % request(s) on % enrolled host queue(s) would leave the 0463 page before the host has seen their release', v_requests, v_queues;
  end if;
end $guard$;

create or replace function atum.host_drain_poll(p_computer uuid,p_incarnation uuid,p_digest text,p_owner uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r record; result jsonb:='[]'; status jsonb;
begin
 perform atum.agent_runtime_host_snapshot(p_computer,p_incarnation,p_digest);
 for r in select d.request,h.bindings from atum_private.owner_drains d join atum_private.owner_drain_hosts h using(owner,request)
 where d.owner=p_owner and h.computer=p_computer and h.incarnation=p_incarnation
 and (not d.resume_requested or h.resume_state<>'resumed') order by d.created_at limit 32 loop
  status:=atum.host_drain_status(p_owner,r.request);
  result:=result||jsonb_build_array(jsonb_build_object('owner',p_owner,'requestId',r.request,
    'state',status->'state','resume_requested',status->'resume_requested','deadline_at',status->'deadline_at',
    'computer',p_computer,'incarnation',p_incarnation,'bindings',r.bindings));
 end loop;
 return result;
end $$;
revoke all on function atum.host_drain_poll(uuid,uuid,text,uuid) from public,anon,authenticated;
grant execute on function atum.host_drain_poll(uuid,uuid,text,uuid) to service_role;
drop table if exists atum_private.owner_drain_cursors;
commit;
