-- Self-work slice A, lane P: the Work grant carry, the revocation/agent-change sync and the agent enrollment
-- (contract spec/work-route/v1: work.grant.carry, work.sync.pull/page/ack, work.mac.event, work.agent.enrollment).
-- Builds on 0523. No Cloudflare call, no edge change, no migration of an existing table, no replacement of an
-- existing function (0427 pins device_service_json's source; this file adds, never replaces).
--
-- Design (the reasons are in docs/session-logs/2026-11-21-work-route-platform.md):
--  * The Mac MINTS the grant and carries it here. The Shell seals it (AES-256-GCM, the provider custody key) before
--    it reaches SQL; this file stores ciphertext only, one live grant per (Mac, agent), and never returns it to a
--    caller other than the agent's own live runtime credential (agent_runtime_work_enrollments).
--  * The sync is a gap-free per-Mac change log. Platform-made changes (an agent added or removed, a device revoked)
--    are made visible to the Mac by DIFFING the entitled set against what the Mac was last told, under one lock,
--    on every pull and every this-Mac change. So there is no trigger on a foreign table, no change can be missed,
--    and the platform adds no delay of its own: a change committed before a pull is in that pull.
--  * "Fresh" on the Mac means a durable application of a current sequence: the platform never lowers a sequence,
--    answers a Mac that is ahead of the head with a page whose head is behind it (the contract's regression), and
--    refuses a route epoch that is behind the one it holds.
--  * A revocation is a PERSISTED cutoff, never a diff that can lapse (fix round 2026-11-21): the moment an assistant stops being
--    eligible (suspended, retired, deleted, owner suspended) or the device's native key rotates (enrollment_epoch moves in
--    place, 0180), the removal is written to the log, the grants are dropped and the agent's `closed_generation` is raised to
--    the highest generation the platform knew. Reactivation never erases it: a new grant needs a generation above
--    `closed_generation`, a Mac that durably applied the cutoff (`applied_seq >= cutoff_seq`) and a fresh `agent_added`.
--  * Mac events are ordered by (route epoch, the Mac's own claimed time) kept on the route, and an agent's closes by
--    `closed_generation`; a delayed or replayed open can never undo a later close, whatever the grant rows say.
-- Rollback: supabase/rollbacks/0524_work_route_sync.down.sql (keeps the sequence numbers AND the change log; refuses while 0526 is installed).
begin;
-- Finite waits on the locks the foreign keys and the triggers on device_services, principals, assistants and matrix_agents take.
set local lock_timeout='5s';

-- A re-apply after a rollback finds the log the rollback KEPT (work_sync_changes_kept, below the rollback file) and takes it back as it was: the
-- sequence numbers kept on work_routes then continue it with no gap, so a Mac that had not pulled the last changes still reads them.
alter table if exists atum_private.work_sync_changes_kept rename to work_sync_changes;
create table if not exists atum_private.work_sync_changes (
  device_service_id uuid not null references atum_private.device_services(device_service_id) on delete cascade,
  seq bigint not null check (seq >= 1),
  kind text not null check (kind in ('agent_added','agent_removed','device_revoked')),
  agent_principal uuid,
  scope text check (scope in ('owner','this_mac')),
  made_at timestamptz not null default clock_timestamp(),
  -- Server clock when an ack first covered this change: made_at to acked_at is the measured sync delay (U37).
  acked_at timestamptz,
  primary key (device_service_id, seq),
  check ((kind = 'device_revoked') = (agent_principal is null)),
  check ((kind = 'agent_removed') = (scope is not null))
);
create unique index if not exists work_sync_changes_revoked on atum_private.work_sync_changes(device_service_id) where kind = 'device_revoked';

-- What the Mac was last told (announced), what the owner removed from this Mac (excluded), and the highest agent
-- generation the Mac reported (forward only; a grant carried for an older one is stale).
create table atum_private.work_agent_state (
  device_service_id uuid not null references atum_private.device_services(device_service_id) on delete cascade,
  agent_principal uuid not null,
  announced boolean not null default false,
  excluded boolean not null default false,
  generation integer not null default 0 check (generation >= 0),
  -- The platform's last cutoff of this agent on this Mac: the log sequence of its agent_removed, and the highest generation
  -- the platform knew then (or the Mac reported closing). A grant must beat the generation and be carried only after the Mac
  -- durably applied the sequence. Independent of any grant row: deleting a grant never forgets a close.
  cutoff_seq bigint not null default 0 check (cutoff_seq >= 0),
  closed_generation integer not null default 0 check (closed_generation >= 0),
  primary key (device_service_id, agent_principal)
);
create index work_agent_state_agent on atum_private.work_agent_state(agent_principal) where announced;

create table atum_private.work_grants (
  device_service_id uuid not null references atum_private.device_services(device_service_id) on delete cascade,
  agent_principal uuid not null,
  sealed text not null check (sealed ~ '^v1[.][A-Za-z0-9_-]{16}[.][A-Za-z0-9_-]{22}[.][A-Za-z0-9_-]{16,255}$'),
  key_version integer not null check (key_version >= 1),
  agent_generation integer not null check (agent_generation >= 1),
  route_epoch integer not null check (route_epoch >= 1),
  minted_ms bigint not null check (minted_ms >= 0),
  expires_ms bigint not null,
  stored_at timestamptz not null default clock_timestamp(),
  primary key (device_service_id, agent_principal),
  check (expires_ms >= minted_ms and expires_ms <= minted_ms + 2592000000)
);

-- The Mac's own events (work.mac.event), kept as a log for the platform's view of a route.
create table atum_private.work_mac_events (
  id bigint generated always as identity primary key,
  device_service_id uuid not null references atum_private.device_services(device_service_id) on delete cascade,
  kind text not null check (kind in ('route_closed','route_opened','agent_closed','agent_opened')),
  route_epoch integer not null check (route_epoch >= 1),
  agent_principal uuid,
  agent_generation integer check (agent_generation >= 1),
  at_claimed bigint not null check (at_claimed >= 0),
  recorded_at timestamptz not null default clock_timestamp(),
  -- false = a delayed or replayed event the order rules refused (kept for the platform's view of the route, never applied).
  applied boolean not null default true,
  check ((kind in ('agent_closed','agent_opened')) = (agent_principal is not null and agent_generation is not null)),
  check ((kind in ('route_closed','route_opened')) = (agent_principal is null and agent_generation is null))
);
create index work_mac_events_device on atum_private.work_mac_events(device_service_id, id);

-- A re-apply after a rollback (the rollback keeps every sequence number, so none is ever reused): a route that already carries sync
-- state is closed until its Mac reports it open again, in order, after this point.
update atum_private.work_routes set route_state='closed',updated_at=clock_timestamp() where route_state<>'closed' and (head_seq>0 or applied_seq>0);

alter table atum_private.work_sync_changes enable row level security;
alter table atum_private.work_agent_state enable row level security;
alter table atum_private.work_grants enable row level security;
alter table atum_private.work_mac_events enable row level security;
revoke all on atum_private.work_sync_changes,atum_private.work_agent_state,atum_private.work_grants,atum_private.work_mac_events
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

-- The agents a Mac may be told about: the owner's active assistants (the same predicate as the native Mac key
-- registry, 0514). Capped at the contract's entitled_agents_max (256), in a stable order.
create function atum_private.work_entitled(p_owner uuid) returns setof uuid language sql stable security definer
set search_path=pg_catalog,pg_temp as $$
  select a.principal from atum.matrix_agents a
    join atum.principals p on p.id=a.principal
    join atum.assistants s on s.principal=a.principal and s.owner_principal=a.owner and s.status='active'
  where a.owner=p_owner and a.app_id is null and p.kind='agent' and p.state='active'
  order by a.principal limit 256
$$;

-- The same predicate for one agent, read fresh (the enrollment read checks it on every call), with the owner active too.
create function atum_private.work_agent_eligible(p_owner uuid,p_agent uuid) returns boolean language sql stable security definer
set search_path=pg_catalog,pg_temp as $$
  select exists(select 1 from atum.matrix_agents a
      join atum.principals p on p.id=a.principal
      join atum.assistants s on s.principal=a.principal and s.owner_principal=a.owner and s.status='active'
    where a.owner=p_owner and a.principal=p_agent and a.app_id is null and p.kind='agent' and p.state='active')
    and exists(select 1 from atum.principals h where h.id=p_owner and h.kind='human' and h.state='active')
$$;

-- The next log sequence of a Mac (the caller holds the route row `for update`).
create function atum_private.work_next_seq(p_device uuid) returns bigint language sql security definer
set search_path=pg_catalog,pg_temp as $$
  update atum_private.work_routes set head_seq=head_seq+1,updated_at=clock_timestamp() where device_service_id=p_device returning head_seq
$$;

-- The platform withdraws one agent from one Mac: its grants go, and if the Mac was told about it the removal is written to the
-- log and remembered on the agent's state (cutoff_seq, closed_generation). Idempotent; caller holds the route row lock.
create function atum_private.work_cutoff_agent(p_device uuid,p_agent uuid,p_scope text) returns void language plpgsql security definer
set search_path=pg_catalog,pg_temp as $$
declare s atum_private.work_agent_state; v_seq bigint;
begin
  delete from atum_private.work_grants where device_service_id=p_device and agent_principal=p_agent;
  select * into s from atum_private.work_agent_state where device_service_id=p_device and agent_principal=p_agent for update;
  if not found or not s.announced then return; end if; -- the Mac was never told about it: nothing to cut off
  v_seq:=atum_private.work_next_seq(p_device);
  insert into atum_private.work_sync_changes(device_service_id,seq,kind,agent_principal,scope) values (p_device,v_seq,'agent_removed',p_agent,p_scope);
  update atum_private.work_agent_state set announced=false,cutoff_seq=v_seq,closed_generation=greatest(closed_generation,generation)
    where device_service_id=p_device and agent_principal=p_agent;
end $$;

-- One owner's agent stopped being eligible: cut it off on every Mac of the owner, now, in the transaction that made it
-- ineligible (so a suspension that is undone before the next pull still leaves its removal in the log).
create function atum_private.work_agent_withdraw(p_owner uuid,p_agent uuid) returns void language plpgsql security definer
set search_path=pg_catalog,pg_temp as $$
declare r record;
begin
  for r in select w.device_service_id from atum_private.work_routes w join atum_private.device_services d on d.device_service_id=w.device_service_id
      where d.owner_principal=p_owner order by w.device_service_id loop
    perform 1 from atum_private.work_routes where device_service_id=r.device_service_id for update;
    perform atum_private.work_cutoff_agent(r.device_service_id,p_agent,'owner');
  end loop;
end $$;

-- The owner stopped being active: every announced agent is cut off on every Mac.
create function atum_private.work_owner_withdraw(p_owner uuid) returns void language plpgsql security definer
set search_path=pg_catalog,pg_temp as $$
declare r record; a record;
begin
  for r in select w.device_service_id from atum_private.work_routes w join atum_private.device_services d on d.device_service_id=w.device_service_id
      where d.owner_principal=p_owner order by w.device_service_id loop
    perform 1 from atum_private.work_routes where device_service_id=r.device_service_id for update;
    for a in select agent_principal from atum_private.work_agent_state where device_service_id=r.device_service_id and announced order by agent_principal loop
      perform atum_private.work_cutoff_agent(r.device_service_id,a.agent_principal,'owner');
    end loop;
  end loop;
end $$;

-- The device's native key rotated (enrollment_epoch moved in place): every grant is withdrawn, every announced agent is cut off, and the
-- route stays closed until the Mac has durably applied the cutoff, enrolls again at the new epoch and reports the route open.
create function atum_private.work_route_cutoff(p_device uuid) returns void language plpgsql security definer
set search_path=pg_catalog,pg_temp as $$
declare a record;
begin
  perform 1 from atum_private.work_routes where device_service_id=p_device for update;
  if not found then return; end if;
  for a in select agent_principal from atum_private.work_agent_state where device_service_id=p_device and announced order by agent_principal loop
    perform atum_private.work_cutoff_agent(p_device,a.agent_principal,'owner');
  end loop;
  delete from atum_private.work_grants where device_service_id=p_device;
  update atum_private.work_routes set route_state='closed',reopen_barrier_seq=head_seq,updated_at=clock_timestamp() where device_service_id=p_device;
end $$;

-- Bring the Mac's change log level with the platform (caller holds the owner's device-services lock). Changes made through the
-- triggers below are already in the log; this diff is the net for everything else, and the first announcement of an agent.
create function atum_private.work_sync_refresh(p_device uuid) returns void language plpgsql security definer
set search_path=pg_catalog,pg_temp as $$
declare d atum_private.device_services; w atum_private.work_routes; v_want uuid[]; v_seq bigint; r record;
begin
  select * into d from atum_private.device_services where device_service_id=p_device;
  if not found then return; end if;
  select * into w from atum_private.work_routes where device_service_id=p_device for update;
  if not found then return; end if;
  if d.state='revoked' then
    -- Once, and the route is gone: the Mac closes everything on a device revocation (scope route).
    if not exists(select 1 from atum_private.work_sync_changes where device_service_id=p_device and kind='device_revoked') then
      v_seq:=atum_private.work_next_seq(p_device);
      insert into atum_private.work_sync_changes(device_service_id,seq,kind) values (p_device,v_seq,'device_revoked');
    end if;
    update atum_private.work_agent_state set announced=false where device_service_id=p_device and announced;
    delete from atum_private.work_grants where device_service_id=p_device;
    update atum_private.work_routes set route_state='closed',updated_at=clock_timestamp() where device_service_id=p_device and route_state<>'closed';
    return;
  end if;
  -- Until the person accepted the Work screen on this Mac (D9), and while the route is bound to an older native enrollment epoch
  -- (a key rotation not yet followed by the Mac's new enrollment), the platform tells it about no agent.
  if w.grant_accepted_ms is null or w.enrollment_epoch<>d.enrollment_epoch then v_want:='{}'::uuid[];
  else
    select coalesce(array_agg(e order by e),'{}'::uuid[]) into v_want from atum_private.work_entitled(d.owner_principal) e
      where not exists(select 1 from atum_private.work_agent_state s where s.device_service_id=p_device and s.agent_principal=e and s.excluded);
  end if;
  for r in select x from unnest(v_want) x
      where not exists(select 1 from atum_private.work_agent_state s where s.device_service_id=p_device and s.agent_principal=x and s.announced) order by x loop
    v_seq:=atum_private.work_next_seq(p_device);
    insert into atum_private.work_agent_state(device_service_id,agent_principal,announced) values (p_device,r.x,true)
      on conflict (device_service_id,agent_principal) do update set announced=true;
    insert into atum_private.work_sync_changes(device_service_id,seq,kind,agent_principal) values (p_device,v_seq,'agent_added',r.x);
  end loop;
  for r in select s.agent_principal,s.excluded from atum_private.work_agent_state s
      where s.device_service_id=p_device and s.announced and not (s.agent_principal = any(v_want)) order by s.agent_principal loop
    perform atum_private.work_cutoff_agent(p_device,r.agent_principal,case when r.excluded then 'this_mac' else 'owner' end);
  end loop;
end $$;

-- SQL withdrawal that survives a Shell crash, as 0513 does for the route: a revoked device holds no grant, and a native key
-- rotation (0180 moves enrollment_epoch in place) writes the cutoff and closes the route.
create function atum_private.work_route_withdraw() returns trigger language plpgsql security definer
set search_path=pg_catalog,pg_temp as $$
begin
  if new.state='revoked' then
    delete from atum_private.work_grants where device_service_id=new.device_service_id;
    update atum_private.work_routes set route_state='closed',updated_at=clock_timestamp() where device_service_id=new.device_service_id and route_state<>'closed';
  elsif new.enrollment_epoch is distinct from old.enrollment_epoch then
    perform atum_private.work_route_cutoff(new.device_service_id);
  end if;
  return null;
end $$;
create trigger work_route_withdraw after update of state,enrollment_epoch on atum_private.device_services
  for each row when (old.state is distinct from new.state or old.enrollment_epoch is distinct from new.enrollment_epoch)
  execute function atum_private.work_route_withdraw();

-- Eligibility changes persist their cutoff in the transaction that makes them (the foreign tables are the same ones 0512 and 0153 hook).
create function atum_private.work_assistant_withdrawn() returns trigger language plpgsql security definer
set search_path=pg_catalog,pg_temp as $$
begin
  if tg_op='DELETE' then perform atum_private.work_agent_withdraw(old.owner_principal,old.principal); return null; end if;
  perform atum_private.work_agent_withdraw(new.owner_principal,new.principal);
  return null;
end $$;
create trigger work_assistant_withdrawn after update of status on atum.assistants
  for each row when (old.status is distinct from new.status and new.status<>'active') execute function atum_private.work_assistant_withdrawn();
create trigger work_assistant_deleted after delete on atum.assistants
  for each row execute function atum_private.work_assistant_withdrawn();
create function atum_private.work_principal_withdrawn() returns trigger language plpgsql security definer
set search_path=pg_catalog,pg_temp as $$
declare v_owner uuid;
begin
  if new.kind='human' then perform atum_private.work_owner_withdraw(new.id);
  elsif new.kind='agent' then
    select owner into v_owner from atum.matrix_agents where principal=new.id;
    if v_owner is not null then perform atum_private.work_agent_withdraw(v_owner,new.id); end if;
  end if;
  return null;
end $$;
create trigger work_principal_withdrawn after update of state on atum.principals
  for each row when (old.state is distinct from new.state and new.state<>'active') execute function atum_private.work_principal_withdrawn();
create function atum_private.work_agent_unbound() returns trigger language plpgsql security definer
set search_path=pg_catalog,pg_temp as $$
begin
  perform atum_private.work_agent_withdraw(old.owner,old.principal);
  return null;
end $$;
create trigger work_agent_unbound after delete on atum.matrix_agents
  for each row execute function atum_private.work_agent_unbound();

create function atum_private.work_uuid_ok(p text) returns boolean language sql immutable set search_path=pg_catalog,pg_temp as $$
  select coalesce(p,'') ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
$$;

-- A route epoch only moves forward; a grant minted at an older epoch is dead on the Mac (the gate refuses it as
-- revoked), so the platform drops it the moment it learns of a newer one (and the enrollment read below also
-- refuses an older-epoch grant outright).
create function atum_private.work_epoch_advance(p_device uuid,p_epoch integer) returns void language plpgsql security definer
set search_path=pg_catalog,pg_temp as $$
begin
  update atum_private.work_routes set route_epoch=p_epoch,updated_at=clock_timestamp() where device_service_id=p_device and route_epoch<p_epoch;
  delete from atum_private.work_grants where device_service_id=p_device and route_epoch<p_epoch;
end $$;

-- work.sync.pull -> work.sync.page
create function atum.device_service_work_sync_pull(p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare d atum_private.device_services; w atum_private.work_routes; v_applied bigint; v_epoch integer; v_changes jsonb; v_last bigint; v_has boolean;
  v_entitled jsonb;
begin
  if p_input is null or jsonb_typeof(p_input) is distinct from 'object' or p_input->>'operation' is distinct from 'work_sync_pull'
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('operation','deviceServiceId','accountId','appliedSeq','routeEpoch'))
    or not atum_private.work_uuid_ok(p_input->>'deviceServiceId') or coalesce(p_input->>'accountId','') is distinct from p_owner::text
    or jsonb_typeof(p_input->'appliedSeq') is distinct from 'number' or coalesce(p_input->>'appliedSeq','') !~ '^[0-9]{1,15}$'
    or jsonb_typeof(p_input->'routeEpoch') is distinct from 'number' or coalesce(p_input->>'routeEpoch','') !~ '^[1-9][0-9]{0,8}$'
  then raise exception 'matrix_invalid' using detail='invalid'; end if;
  v_applied:=(p_input->>'appliedSeq')::bigint; v_epoch:=(p_input->>'routeEpoch')::integer;
  perform pg_advisory_xact_lock(hashtextextended('atum.device-services:'||p_owner::text,0));
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  -- A revoked device may still pull: its page carries device_revoked (and an empty entitled list).
  select * into d from atum_private.device_services where device_service_id=(p_input->>'deviceServiceId')::uuid and owner_principal=p_owner for update;
  if not found then raise exception 'matrix_not_found'; end if;
  select * into w from atum_private.work_routes where device_service_id=d.device_service_id for update;
  if not found then raise exception 'matrix_not_found' using detail='not_enrolled'; end if;
  if v_epoch<w.route_epoch then raise exception 'matrix_conflict' using errcode='PT409',detail='stale_epoch'; end if;
  perform atum_private.work_epoch_advance(d.device_service_id,v_epoch);
  perform atum_private.work_sync_refresh(d.device_service_id);
  select * into w from atum_private.work_routes where device_service_id=d.device_service_id;
  with page as (select seq,kind,agent_principal,scope,made_at from atum_private.work_sync_changes
      where device_service_id=d.device_service_id and seq>v_applied order by seq limit 256)
  select coalesce(jsonb_agg(jsonb_build_object('seq',seq,'kind',kind,'at',floor(extract(epoch from made_at)*1000))
      || case when agent_principal is null then '{}'::jsonb else jsonb_build_object('agentPrincipal',agent_principal) end
      || case when scope is null then '{}'::jsonb else jsonb_build_object('scope',scope) end order by seq),'[]'::jsonb), max(seq)
    into v_changes,v_last from page;
  v_has:=v_last is not null and exists(select 1 from atum_private.work_sync_changes where device_service_id=d.device_service_id and seq>v_last);
  select coalesce(jsonb_agg(agent_principal order by agent_principal),'[]'::jsonb) into v_entitled
    from atum_private.work_agent_state where device_service_id=d.device_service_id and announced;
  return jsonb_build_object('deviceServiceId',d.device_service_id,'accountId',p_owner,'issuedAt',floor(extract(epoch from clock_timestamp())*1000),
    -- A Mac ahead of the head gets a page whose head is behind its applied sequence: the contract's regression, never a lowered sequence.
    'fromSeq',least(v_applied,w.head_seq),'headSeq',w.head_seq,'entitled',v_entitled,'changes',v_changes,'hasMore',coalesce(v_has,false));
end $$;

-- work.sync.ack: the Mac acknowledges AFTER the cutoff is durable (applied) and reports settled only when every row
-- in scope is stopped or settled. Both only move forward.
create function atum.device_service_work_sync_ack(p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare d atum_private.device_services; w atum_private.work_routes; v_applied bigint; v_settled bigint; v_epoch integer; v_now_ms bigint:=floor(extract(epoch from clock_timestamp())*1000);
begin
  if p_input is null or jsonb_typeof(p_input) is distinct from 'object' or p_input->>'operation' is distinct from 'work_sync_ack'
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('operation','deviceServiceId','accountId','appliedSeq','settledSeq','routeEpoch','appliedAt'))
    or not atum_private.work_uuid_ok(p_input->>'deviceServiceId') or coalesce(p_input->>'accountId','') is distinct from p_owner::text
    or jsonb_typeof(p_input->'appliedSeq') is distinct from 'number' or coalesce(p_input->>'appliedSeq','') !~ '^[0-9]{1,15}$'
    or jsonb_typeof(p_input->'settledSeq') is distinct from 'number' or coalesce(p_input->>'settledSeq','') !~ '^[0-9]{1,15}$'
    or jsonb_typeof(p_input->'routeEpoch') is distinct from 'number' or coalesce(p_input->>'routeEpoch','') !~ '^[1-9][0-9]{0,8}$'
    or jsonb_typeof(p_input->'appliedAt') is distinct from 'number' or coalesce(p_input->>'appliedAt','') !~ '^[0-9]{1,15}$'
  then raise exception 'matrix_invalid' using detail='invalid'; end if;
  v_applied:=(p_input->>'appliedSeq')::bigint; v_settled:=(p_input->>'settledSeq')::bigint; v_epoch:=(p_input->>'routeEpoch')::integer;
  if v_settled>v_applied then raise exception 'matrix_invalid' using detail='invalid'; end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.device-services:'||p_owner::text,0));
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  select * into d from atum_private.device_services where device_service_id=(p_input->>'deviceServiceId')::uuid and owner_principal=p_owner for update;
  if not found then raise exception 'matrix_not_found'; end if;
  select * into w from atum_private.work_routes where device_service_id=d.device_service_id for update;
  if not found then raise exception 'matrix_not_found' using detail='not_enrolled'; end if;
  if v_epoch<w.route_epoch then raise exception 'matrix_conflict' using errcode='PT409',detail='stale_epoch'; end if;
  if v_applied>w.head_seq then raise exception 'matrix_conflict' using errcode='PT409',detail='ahead_of_head'; end if;
  perform atum_private.work_epoch_advance(d.device_service_id,v_epoch);
  update atum_private.work_sync_changes set acked_at=clock_timestamp() where device_service_id=d.device_service_id and seq<=v_applied and acked_at is null;
  update atum_private.work_routes set applied_seq=greatest(applied_seq,v_applied),
    settled_seq=greatest(settled_seq,least(v_settled,greatest(applied_seq,v_applied))),acked_at=clock_timestamp(),updated_at=clock_timestamp()
    where device_service_id=d.device_service_id returning * into w;
  return jsonb_build_object('deviceServiceId',d.device_service_id,'appliedSeq',w.applied_seq,'settledSeq',w.settled_seq,'headSeq',w.head_seq);
end $$;

-- work.mac.event: what the Mac itself did (route closed or opened, an agent's counter moved).
-- ORDER (fix round 2026-11-21): a route event is ordered by (route epoch, the Mac's own claimed time `at`), kept on the route
-- itself; an event older than the last applied one is a delayed or replayed message and changes nothing (it is logged with
-- applied=false and answered like any other, so the Mac may clear it). At equal order a close beats an open. A close also
-- withdraws every grant; a reopen after a platform-made closure (key rotation) is held until the Mac durably applied the cutoff.
-- An agent's close is ordered by generation: closed_generation only moves forward, and an open at or below it is a replay.
create function atum.device_service_work_mac_event(p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare d atum_private.device_services; w atum_private.work_routes; s atum_private.work_agent_state; v_kind text; v_epoch integer; v_agent uuid; v_gen integer; v_agent_event boolean;
  v_at bigint; v_applied boolean:=true; v_now_ms bigint:=floor(extract(epoch from clock_timestamp())*1000);
begin
  if p_input is null or jsonb_typeof(p_input) is distinct from 'object' or p_input->>'operation' is distinct from 'work_mac_event'
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('operation','deviceServiceId','accountId','kind','routeEpoch','at','agentPrincipal','agentGeneration'))
    or not atum_private.work_uuid_ok(p_input->>'deviceServiceId') or coalesce(p_input->>'accountId','') is distinct from p_owner::text
    or coalesce(p_input->>'kind','') not in ('route_closed','route_opened','agent_closed','agent_opened')
    or jsonb_typeof(p_input->'routeEpoch') is distinct from 'number' or coalesce(p_input->>'routeEpoch','') !~ '^[1-9][0-9]{0,8}$'
    or jsonb_typeof(p_input->'at') is distinct from 'number' or coalesce(p_input->>'at','') !~ '^[0-9]{1,15}$'
  then raise exception 'matrix_invalid' using detail='invalid'; end if;
  v_kind:=p_input->>'kind'; v_epoch:=(p_input->>'routeEpoch')::integer; v_at:=(p_input->>'at')::bigint; v_agent_event:=v_kind in ('agent_closed','agent_opened');
  -- An event time from the future (beyond the contract's 60 s of skew) would pin the order and shut out every honest event after it.
  if v_at>v_now_ms+60000 then raise exception 'matrix_invalid' using detail='invalid'; end if;
  if v_agent_event then
    if not atum_private.work_uuid_ok(p_input->>'agentPrincipal') or jsonb_typeof(p_input->'agentGeneration') is distinct from 'number'
      or coalesce(p_input->>'agentGeneration','') !~ '^[1-9][0-9]{0,8}$' then raise exception 'matrix_invalid' using detail='invalid'; end if;
    v_agent:=(p_input->>'agentPrincipal')::uuid; v_gen:=(p_input->>'agentGeneration')::integer;
  elsif p_input ? 'agentPrincipal' or p_input ? 'agentGeneration' then raise exception 'matrix_invalid' using detail='invalid'; end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.device-services:'||p_owner::text,0));
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  select * into d from atum_private.device_services where device_service_id=(p_input->>'deviceServiceId')::uuid and owner_principal=p_owner for update;
  if not found then raise exception 'matrix_not_found'; end if;
  -- A revoked device may still report that it closed; it can never report that it opened.
  if d.state='revoked' and v_kind in ('route_opened','agent_opened') then raise exception 'matrix_denied' using detail='revoked'; end if;
  select * into w from atum_private.work_routes where device_service_id=d.device_service_id for update;
  if not found then raise exception 'matrix_not_found' using detail='not_enrolled'; end if;
  if v_epoch<w.route_epoch then raise exception 'matrix_conflict' using errcode='PT409',detail='stale_epoch'; end if;
  if v_agent_event then
    -- The Mac may only name an agent the platform knows for this Mac (bounded state, no free-form keys).
    if not exists(select 1 from atum_private.work_agent_state where device_service_id=d.device_service_id and agent_principal=v_agent)
      and not exists(select 1 from atum_private.work_entitled(p_owner) e where e=v_agent) then raise exception 'matrix_denied' using detail='not_eligible'; end if;
    select * into s from atum_private.work_agent_state where device_service_id=d.device_service_id and agent_principal=v_agent for update;
    if v_kind='agent_closed' then
      -- `agentGeneration` of an agent close is the last RETIRED generation (the Mac cut it off and moved to the next one): grants up to it are
      -- dead and no carry at or below it is ever valid again. The next generation is the agent's own and stays carriable, so a close that
      -- arrives after the replacement was carried deletes only what it retired.
      insert into atum_private.work_agent_state(device_service_id,agent_principal,generation,closed_generation) values (d.device_service_id,v_agent,v_gen,v_gen)
        on conflict (device_service_id,agent_principal) do update set generation=greatest(work_agent_state.generation,excluded.generation),
          closed_generation=greatest(work_agent_state.closed_generation,excluded.closed_generation);
      delete from atum_private.work_grants where device_service_id=d.device_service_id and agent_principal=v_agent and agent_generation<=v_gen;
    elsif found and v_gen<=s.closed_generation then
      v_applied:=false; -- an open at or below a close: a delayed or replayed message
    else
      insert into atum_private.work_agent_state(device_service_id,agent_principal,generation) values (d.device_service_id,v_agent,v_gen)
        on conflict (device_service_id,agent_principal) do update set generation=greatest(work_agent_state.generation,excluded.generation);
      delete from atum_private.work_grants where device_service_id=d.device_service_id and agent_principal=v_agent and agent_generation<v_gen;
    end if;
  elsif v_kind='route_opened' and (w.enrollment_epoch<>d.enrollment_epoch or w.reopen_barrier_seq>w.applied_seq) then
    v_applied:=false; -- held closed: the native key rotated and the Mac has not yet applied the cutoff and enrolled again
  elsif (v_epoch,v_at)<(w.event_epoch,w.event_at) then
    v_applied:=false; -- older than the last applied route event
  elsif (v_epoch,v_at)=(w.event_epoch,w.event_at) and v_kind='route_opened' and w.route_state='closed' then
    v_applied:=false; -- at equal order a close beats an open
  end if;
  -- A refused event the Mac sends again (a reopen held until its ack and enrollment are in) is the same message: it is logged once.
  if v_applied or not exists(select 1 from atum_private.work_mac_events x where x.device_service_id=d.device_service_id and x.kind=v_kind and x.route_epoch=v_epoch
      and x.at_claimed=v_at and x.agent_principal is not distinct from v_agent and x.agent_generation is not distinct from v_gen and not x.applied) then
    insert into atum_private.work_mac_events(device_service_id,kind,route_epoch,agent_principal,agent_generation,at_claimed,applied)
      values (d.device_service_id,v_kind,v_epoch,v_agent,v_gen,v_at,v_applied);
  end if;
  perform atum_private.work_epoch_advance(d.device_service_id,v_epoch);
  if v_applied and not v_agent_event then
    if v_kind='route_closed' then delete from atum_private.work_grants where device_service_id=d.device_service_id; end if;
    update atum_private.work_routes set route_state=case v_kind when 'route_closed' then 'closed' else 'open' end,event_epoch=v_epoch,event_at=v_at
      where device_service_id=d.device_service_id;
  end if;
  update atum_private.work_routes set updated_at=clock_timestamp() where device_service_id=d.device_service_id returning * into w;
  return jsonb_build_object('deviceServiceId',d.device_service_id,'routeEpoch',w.route_epoch,'routeState',w.route_state);
end $$;

-- work.grant.carry: the Mac-minted bearer arrives ALREADY SEALED by the Shell (p_sealed). One live grant per
-- (Mac, agent); a re-mint replaces it; an older or stale carry never does.
create function atum.device_service_work_grant_carry(p_owner uuid,p_input jsonb,p_sealed text,p_key_version integer) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare d atum_private.device_services; w atum_private.work_routes; s atum_private.work_agent_state; g atum_private.work_grants;
  v_epoch integer; v_agent uuid; v_gen integer; v_minted bigint; v_expires bigint; v_now_ms bigint:=floor(extract(epoch from clock_timestamp())*1000); v_gate jsonb;
begin
  if p_input is null or jsonb_typeof(p_input) is distinct from 'object' or p_input->>'operation' is distinct from 'work_grant_carry'
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('operation','deviceServiceId','gateId','agentPrincipal','agentGeneration','mintedAt','expiresAt'))
    or not atum_private.work_uuid_ok(p_input->>'deviceServiceId') or not atum_private.work_uuid_ok(p_input->>'agentPrincipal')
    or jsonb_typeof(p_input->'gateId') is distinct from 'object'
    or jsonb_typeof(p_input->'agentGeneration') is distinct from 'number' or coalesce(p_input->>'agentGeneration','') !~ '^[1-9][0-9]{0,8}$'
    or jsonb_typeof(p_input->'mintedAt') is distinct from 'number' or coalesce(p_input->>'mintedAt','') !~ '^[0-9]{1,15}$'
    or jsonb_typeof(p_input->'expiresAt') is distinct from 'number' or coalesce(p_input->>'expiresAt','') !~ '^[0-9]{1,15}$'
    or p_sealed is null or p_sealed !~ '^v1[.][A-Za-z0-9_-]{16}[.][A-Za-z0-9_-]{22}[.][A-Za-z0-9_-]{16,255}$' or p_key_version is null or p_key_version<1
  then raise exception 'matrix_invalid' using detail='invalid'; end if;
  v_gate:=p_input->'gateId';
  if exists(select 1 from jsonb_object_keys(v_gate) k where k not in ('deviceServiceId','accountId','routeEpoch'))
    or coalesce(v_gate->>'deviceServiceId','') is distinct from p_input->>'deviceServiceId' or coalesce(v_gate->>'accountId','') is distinct from p_owner::text
    or jsonb_typeof(v_gate->'routeEpoch') is distinct from 'number' or coalesce(v_gate->>'routeEpoch','') !~ '^[1-9][0-9]{0,8}$'
  then raise exception 'matrix_invalid' using detail='invalid'; end if;
  v_epoch:=(v_gate->>'routeEpoch')::integer; v_agent:=(p_input->>'agentPrincipal')::uuid; v_gen:=(p_input->>'agentGeneration')::integer;
  v_minted:=(p_input->>'mintedAt')::bigint; v_expires:=(p_input->>'expiresAt')::bigint;
  -- The window of the contract's grant: not minted in the future (60 s skew), not expired, at most 30 days long.
  if v_expires<v_minted or v_expires>v_minted+2592000000 or v_minted>v_now_ms+60000 or v_expires<=v_now_ms then raise exception 'matrix_invalid' using detail='invalid'; end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.device-services:'||p_owner::text,0));
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  select * into d from atum_private.device_services where device_service_id=(p_input->>'deviceServiceId')::uuid and owner_principal=p_owner for update;
  if not found then raise exception 'matrix_not_found'; end if;
  if d.state<>'active' then raise exception 'matrix_denied' using detail='revoked'; end if;
  select * into w from atum_private.work_routes where device_service_id=d.device_service_id for update;
  if not found then raise exception 'matrix_not_found' using detail='not_enrolled'; end if;
  -- Work authority is bound to the native enrollment epoch: after a key rotation nothing is carried until the Mac enrolls again.
  if w.enrollment_epoch<>d.enrollment_epoch then raise exception 'matrix_conflict' using errcode='PT409',detail='stale_enrollment'; end if;
  if w.route_state<>'open' or w.reopen_barrier_seq>w.applied_seq then raise exception 'matrix_denied' using detail='route_closed'; end if;
  if v_epoch<w.route_epoch then raise exception 'matrix_conflict' using errcode='PT409',detail='stale_epoch'; end if;
  -- Level the log first, so "entitled" is judged on the platform's current view, then require it.
  perform atum_private.work_sync_refresh(d.device_service_id);
  select * into s from atum_private.work_agent_state where device_service_id=d.device_service_id and agent_principal=v_agent;
  if not found or not s.announced or s.excluded then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  -- A cutoff is applied by the Mac before any later grant: a grant carried while the removal is still unapplied (or after a
  -- suspension that was undone before the Mac pulled) is refused, and so is any generation at or below a close.
  if s.cutoff_seq>w.applied_seq then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  if v_gen<=s.closed_generation or v_gen<s.generation then raise exception 'matrix_conflict' using errcode='PT409',detail='stale_generation'; end if;
  select * into g from atum_private.work_grants where device_service_id=d.device_service_id and agent_principal=v_agent;
  if found and (g.agent_generation>v_gen or (g.agent_generation=v_gen and g.minted_ms>v_minted)) then
    raise exception 'matrix_conflict' using errcode='PT409',detail='stale_grant'; end if;
  insert into atum_private.work_grants(device_service_id,agent_principal,sealed,key_version,agent_generation,route_epoch,minted_ms,expires_ms)
    values (d.device_service_id,v_agent,p_sealed,p_key_version,v_gen,v_epoch,v_minted,v_expires)
    on conflict (device_service_id,agent_principal) do update set sealed=excluded.sealed,key_version=excluded.key_version,
      agent_generation=excluded.agent_generation,route_epoch=excluded.route_epoch,minted_ms=excluded.minted_ms,expires_ms=excluded.expires_ms,stored_at=clock_timestamp();
  update atum_private.work_agent_state set generation=greatest(generation,v_gen) where device_service_id=d.device_service_id and agent_principal=v_agent;
  perform atum_private.work_epoch_advance(d.device_service_id,v_epoch);
  return jsonb_build_object('deviceServiceId',d.device_service_id,'agentPrincipal',v_agent,'agentGeneration',v_gen,'expiresAt',v_expires);
end $$;

-- The owner removes an assistant from THIS Mac's Work (agent_removed, scope this_mac) or adds it back.
create function atum.device_service_work_agent_set(p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare d atum_private.device_services; w atum_private.work_routes; v_agent uuid; v_remove boolean;
begin
  if p_input is null or jsonb_typeof(p_input) is distinct from 'object' or p_input->>'operation' not in ('work_agent_remove','work_agent_add')
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('operation','deviceServiceId','agentPrincipal'))
    or not atum_private.work_uuid_ok(p_input->>'deviceServiceId') or not atum_private.work_uuid_ok(p_input->>'agentPrincipal')
  then raise exception 'matrix_invalid' using detail='invalid'; end if;
  v_agent:=(p_input->>'agentPrincipal')::uuid; v_remove:=p_input->>'operation'='work_agent_remove';
  perform pg_advisory_xact_lock(hashtextextended('atum.device-services:'||p_owner::text,0));
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  select * into d from atum_private.device_services where device_service_id=(p_input->>'deviceServiceId')::uuid and owner_principal=p_owner for update;
  if not found then raise exception 'matrix_not_found'; end if;
  if d.state<>'active' then raise exception 'matrix_denied' using detail='revoked'; end if;
  select * into w from atum_private.work_routes where device_service_id=d.device_service_id for update;
  if not found then raise exception 'matrix_not_found' using detail='not_enrolled'; end if;
  if not exists(select 1 from atum_private.work_entitled(p_owner) e where e=v_agent)
    and not exists(select 1 from atum_private.work_agent_state where device_service_id=d.device_service_id and agent_principal=v_agent) then
    raise exception 'matrix_denied' using detail='not_eligible'; end if;
  insert into atum_private.work_agent_state(device_service_id,agent_principal,excluded) values (d.device_service_id,v_agent,v_remove)
    on conflict (device_service_id,agent_principal) do update set excluded=v_remove;
  perform atum_private.work_sync_refresh(d.device_service_id);
  select * into w from atum_private.work_routes where device_service_id=d.device_service_id;
  return jsonb_build_object('deviceServiceId',d.device_service_id,'agentPrincipal',v_agent,'excluded',v_remove,'headSeq',w.head_seq);
end $$;

-- work.agent.enrollment, platform to agent: authorized by the agent's own LIVE runtime credential (the same bearer
-- and the same check as the Matrix token and the Google broker, 0479). Returns the SEALED grants; the Shell opens
-- them in memory (host-work.ts) and never logs them. Only an announced, non-excluded agent on an open route whose
-- grant has not expired, on a Mac whose facts are complete.
create function atum.agent_runtime_work_enrollments(p_credential text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare binding jsonb; v_owner uuid; v_agent uuid; v_now_ms bigint:=floor(extract(epoch from clock_timestamp())*1000);
begin
  binding:=atum.agent_runtime_credential_check(p_credential);
  if binding->>'desired'<>'running' or binding->>'state'<>'active' then raise exception 'runtime_stale'; end if;
  v_owner:=(binding->>'owner')::uuid; v_agent:=(binding->>'agent')::uuid;
  return jsonb_build_object('owner',v_owner,'agent',v_agent,'enrollments',coalesce((
    select jsonb_agg(jsonb_build_object('deviceServiceId',d.device_service_id,'accountId',d.owner_principal,'routeEpoch',w.route_epoch,
      'work',atum_private.work_facts(d.device_service_id),'agentGeneration',g.agent_generation,'mintedAt',g.minted_ms,'expiresAt',g.expires_ms,
      'sealedGrant',g.sealed,'keyVersion',g.key_version) order by d.created_at,d.device_service_id)
    from atum_private.device_services d
      join atum_private.work_routes w on w.device_service_id=d.device_service_id
      join atum_private.work_agent_state s on s.device_service_id=d.device_service_id and s.agent_principal=v_agent and s.announced and not s.excluded
      join atum_private.work_grants g on g.device_service_id=d.device_service_id and g.agent_principal=v_agent
    where d.owner_principal=v_owner and d.state='active' and w.route_state='open' and g.expires_ms>v_now_ms
      -- Judged fresh on every read, never on what an earlier pull announced: the agent is eligible now, the route is bound to the
      -- native enrollment epoch, and the Mac durably applied every cutoff before the grant that is being handed out.
      and atum_private.work_agent_eligible(v_owner,v_agent)
      and w.enrollment_epoch=d.enrollment_epoch and w.reopen_barrier_seq<=w.applied_seq and s.cutoff_seq<=w.applied_seq
      and g.agent_generation>=s.generation and g.agent_generation>s.closed_generation and g.route_epoch>=w.route_epoch
      and atum_private.work_facts(d.device_service_id) is not null),'[]'::jsonb));
end $$;

-- The measured sync delay (U37), operator and tests only: made_at to the first ack that covered the change.
create function atum_private.work_sync_delay_ms(p_device uuid) returns jsonb language sql stable security definer
set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object('acked',count(acked_at),'pending',count(*) filter (where acked_at is null),
    'maxMs',coalesce(floor(max(extract(epoch from acked_at-made_at))*1000),0))
  from atum_private.work_sync_changes where device_service_id=p_device
$$;

revoke all on function atum_private.work_epoch_advance(uuid,integer),atum_private.work_entitled(uuid),atum_private.work_sync_refresh(uuid),atum_private.work_route_withdraw(),
  atum_private.work_uuid_ok(text),atum_private.work_sync_delay_ms(uuid),atum_private.work_agent_eligible(uuid,uuid),atum_private.work_next_seq(uuid),
  atum_private.work_cutoff_agent(uuid,uuid,text),atum_private.work_agent_withdraw(uuid,uuid),atum_private.work_owner_withdraw(uuid),atum_private.work_route_cutoff(uuid),
  atum_private.work_assistant_withdrawn(),atum_private.work_principal_withdrawn(),atum_private.work_agent_unbound()
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function atum.device_service_work_sync_pull(uuid,jsonb),atum.device_service_work_sync_ack(uuid,jsonb),
  atum.device_service_work_mac_event(uuid,jsonb),atum.device_service_work_grant_carry(uuid,jsonb,text,integer),
  atum.device_service_work_agent_set(uuid,jsonb),atum.agent_runtime_work_enrollments(text)
  from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.device_service_work_sync_pull(uuid,jsonb),atum.device_service_work_sync_ack(uuid,jsonb),
  atum.device_service_work_mac_event(uuid,jsonb),atum.device_service_work_grant_carry(uuid,jsonb,text,integer),
  atum.device_service_work_agent_set(uuid,jsonb),atum.agent_runtime_work_enrollments(text) to service_role;
commit;
