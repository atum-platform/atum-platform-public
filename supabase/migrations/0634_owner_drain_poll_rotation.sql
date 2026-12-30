-- S1b (resume queue R3, 2026-12-13): bounded rotating paging for atum.host_drain_poll.
--
-- Replaces only atum.host_drain_poll from 0463 and adds one private cursor table
-- (atum_private.owner_drain_cursors). The page stays at most 32 rows in chronological
-- order (tie-broken by request UUID) and the 8-key JSON reply shape is unchanged.
--
--   Owed work: the active drain, and every released request not confirmed `resumed`
--   at or after the newest (created_at, request) tuple this host has acknowledged
--   anything for (Astra R3 tuple-marker polish, preventing equal-microsecond ties
--   from starving newer work).
--   Older receipts: released, unconfirmed, strictly before that (created_at, request)
--   marker. The host has finished them locally.
--
-- Owed work takes least(owed_n, 32 - least(older_n, 4)) slots, oldest first. Older
-- receipts take the remaining slots (at least 4). When a host queue has 32 or fewer
-- unresolved rows, every row fits, zero cursor rows are written, and the reply matches
-- 0463's rows. When older receipts do not fit, each poll lists the next ones after
-- the stored cursor in (created_at, request) order, wrapping, and stores the last one
-- listed. Every older receipt is listed at least once in any ceil(older_n / slots)
-- consecutive polls, worst case ceil(older_n / 4).
--
-- host_drain_ack (0633), host_drain_status, host_drain_request, owner_drains, and
-- owner_drain_hosts are untouched. No drain row is written or repaired. Sends nothing,
-- grants no authority, changes no wire field. `create or replace` preserves every
-- existing ACL, including the operator-provisioned atum_host_bridge grant
-- (deploy/activation/bridge-login.sql).
--
-- The guard refuses unless the installed body is exactly 0463's (or already 0634's),
-- so a concurrent lane's replacement is never silently overwritten.
begin;
set local lock_timeout = '5s';

do $guard$
declare v_md5 text;
begin
  select md5(prosrc) into v_md5 from pg_catalog.pg_proc
  where oid = to_regprocedure('atum.host_drain_poll(uuid,uuid,text,uuid)');
  if v_md5 is null or v_md5 not in ('5b26f9a9b9f309967b3f51efade16865','2f61826f8bbbd7512829f2241778784e') then
    raise exception '0634 refused: atum.host_drain_poll is not the 0463 body (md5 %)', v_md5;
  end if;
end $guard$;

-- One row per host queue, written only while that queue's older receipts are rotating.
-- Cascading from owner_drains ensures account deletion (0573:1122-1123) erases cursor rows
-- without introducing an owner_drain_hosts lock cycle during guarded rollback.
create table if not exists atum_private.owner_drain_cursors (
 owner uuid not null, computer uuid not null, incarnation uuid not null,
 after_created_at timestamptz not null, after_request uuid not null,
 primary key(owner,computer,incarnation),
 constraint owner_drain_cursors_drain_fkey
   foreign key(owner,after_request)
   references atum_private.owner_drains(owner,request)
   on delete cascade
);
do $fk$
begin
  if not exists (
    select 1 from pg_catalog.pg_constraint
    where conrelid = 'atum_private.owner_drain_cursors'::regclass
      and conname = 'owner_drain_cursors_drain_fkey'
  ) then
    alter table atum_private.owner_drain_cursors
      add constraint owner_drain_cursors_drain_fkey
      foreign key(owner,after_request)
      references atum_private.owner_drains(owner,request)
      on delete cascade;
  end if;
end $fk$;
create index if not exists owner_drain_cursors_drain_idx
 on atum_private.owner_drain_cursors(owner,after_request);
alter table atum_private.owner_drain_cursors enable row level security;
revoke all on atum_private.owner_drain_cursors from public,anon,authenticated,service_role;

create or replace function atum.host_drain_poll(p_computer uuid,p_incarnation uuid,p_digest text,p_owner uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r record; result jsonb:='[]'; status jsonb;
begin
 perform atum.agent_runtime_host_snapshot(p_computer,p_incarnation,p_digest);
 perform pg_advisory_xact_lock(hashtextextended('atum.owner-drain:'||p_owner::text,0));
 -- One statement, one snapshot, at most 32 rows.
 for r in with q as materialized (
   select d.request,h.bindings,d.created_at,d.resume_requested,h.resume_state,
     (h.drain_state<>'pending' or h.resume_state<>'pending' or h.drain_reports<>'{}' or h.resume_reports<>'{}') as acked
   from atum_private.owner_drains d join atum_private.owner_drain_hosts h using(owner,request)
 where d.owner=p_owner and h.computer=p_computer and h.incarnation=p_incarnation),
  -- Newest (created_at, request) this host has acknowledged anything for. The poller works
  -- oldest first and leaves a request only on a final reply, so it holds no unfinished work older.
  m as (select created_at as mark_at,request as mark_req from q where acked order by created_at desc,request desc limit 1),
  u as (select q.request,q.bindings,q.created_at,
     (not q.resume_requested or m.mark_at is null or (q.created_at,q.request)>=(m.mark_at,m.mark_req)) as owed
   from q left join m on true where not q.resume_requested or q.resume_state<>'resumed'),
  n as (select count(*) filter (where owed) as owed_n,count(*) filter (where not owed) as older_n from u),
  -- Owed work takes every slot the older receipts cannot use. Older receipts keep at least four.
  s as (select least(owed_n,32-least(older_n,4)) as owed_take,older_n from n),
  o as (select u.request,u.bindings,u.created_at,row_number() over (order by u.created_at,u.request)-1 as pos from u where not u.owed),
  c as (select count(*) as start from o join atum_private.owner_drain_cursors k
     on k.owner=p_owner and k.computer=p_computer and k.incarnation=p_incarnation
     and (o.created_at,o.request)<=(k.after_created_at,k.after_request)),
  -- When the older receipts do not fit, list the next ones after the stored cursor, wrapping.
  w as (select o.request,o.bindings,o.created_at,32-s.owed_take as slots,s.older_n>32-s.owed_take as rotating,
     case when s.older_n<=32-s.owed_take then o.pos else ((o.pos-c.start)%s.older_n+s.older_n)%s.older_n end as turn
   from o cross join c cross join s),
  moved as (insert into atum_private.owner_drain_cursors(owner,computer,incarnation,after_created_at,after_request)
   select p_owner,p_computer,p_incarnation,w.created_at,w.request from w where w.rotating and w.turn=w.slots-1
   on conflict(owner,computer,incarnation) do update set after_created_at=excluded.after_created_at,after_request=excluded.after_request)
  select p.request,p.bindings from (
   (select u.request,u.bindings,u.created_at from u where u.owed order by u.created_at,u.request limit (select owed_take from s))
   union all
   (select w.request,w.bindings,w.created_at from w where w.turn<w.slots)) p
  order by p.created_at,p.request loop
  status:=atum.host_drain_status(p_owner,r.request);
  result:=result||jsonb_build_array(jsonb_build_object('owner',p_owner,'requestId',r.request,
    'state',status->'state','resume_requested',status->'resume_requested','deadline_at',status->'deadline_at',
    'computer',p_computer,'incarnation',p_incarnation,'bindings',r.bindings));
 end loop;
 return result;
end $$;
revoke all on function atum.host_drain_poll(uuid,uuid,text,uuid) from public,anon,authenticated;
grant execute on function atum.host_drain_poll(uuid,uuid,text,uuid) to service_role;
commit;
