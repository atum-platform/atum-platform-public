-- W3 trusted platform-only receipts, renewable exclusion and alert ledger.
begin;
create table atum_private.host_start_receipts (
 computer uuid not null, incarnation uuid not null, owner uuid not null,
 agent uuid not null, request_key uuid not null, generation bigint not null,
 audience text not null, response jsonb, expires_at timestamptz not null,
 primary key(computer,incarnation,owner,agent,request_key)
);
create table atum_private.host_runtime_leases (
 agent uuid primary key references atum_private.agent_runtime(agent),
 lease_id uuid not null, computer uuid not null, incarnation uuid not null,
 generation bigint not null, expires_at timestamptz not null
);
create table atum_private.host_alerts (
 agent uuid not null references atum_private.agent_runtime(agent), owner uuid not null,
 code text not null check(code ~ '^[a-z][a-z0-9_]{0,63}$'), since timestamptz not null,
 resolved boolean not null default false, updated_at timestamptz not null default clock_timestamp(),
 primary key(agent,code,since)
);
alter table atum_private.host_start_receipts enable row level security;
alter table atum_private.host_runtime_leases enable row level security;
alter table atum_private.host_alerts enable row level security;
revoke all on atum_private.host_start_receipts,atum_private.host_runtime_leases,atum_private.host_alerts from public,anon,authenticated,service_role;

-- Native G12 observation and guard. Shared answering lock is acquired before
-- any receipt/lease tuple. Eligibility stays in G12 rather than Python.
create function atum_private.host_bridge_binding(p_computer uuid,p_incarnation uuid,p_digest text,p_owner uuid,p_agent uuid)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r jsonb;
begin
 select value into r from jsonb_array_elements(atum.agent_runtime_host_snapshot(p_computer,p_incarnation,p_digest))
 where value->>'owner'=p_owner::text and value->>'agent'=p_agent::text;
 if r is null then raise exception 'runtime_binding_invalid'; end if;
 return r;
end $$;
create function atum.host_bridge_start(p_computer uuid,p_incarnation uuid,p_digest text,p_owner uuid,p_agent uuid,p_audience text,p_generation bigint,p_key uuid)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r jsonb; receipt atum_private.host_start_receipts; result jsonb;
begin
 r:=atum_private.host_bridge_binding(p_computer,p_incarnation,p_digest,p_owner,p_agent);
 -- Same lock domain as G12 start; per-agent exclusive receipt lock serializes
 -- concurrent retries across service workers without a Python lock/cache.
 perform pg_advisory_xact_lock_shared(hashtextextended('atum.answering:'||p_agent::text,0));
 perform pg_advisory_xact_lock(hashtextextended('atum.host-start:'||p_agent::text,0));
 select * into receipt from atum_private.host_start_receipts
 where computer=p_computer and incarnation=p_incarnation and owner=p_owner and agent=p_agent and request_key=p_key;
 if found then
   if receipt.generation is distinct from p_generation or receipt.audience is distinct from p_audience then raise exception 'idempotency_conflict'; end if;
   if receipt.expires_at<=clock_timestamp() or receipt.response is null then raise exception 'attempt_expired'; end if;
   perform atum.agent_runtime_credential_check(receipt.response->>'credential');
   return receipt.response;
 end if;
 if p_key is null then raise exception 'runtime_invalid'; end if;
 if exists(select 1 from atum_private.host_runtime_leases l join atum_private.agent_runtime_hosts h
   on h.computer=l.computer and h.incarnation=l.incarnation
   where l.agent=p_agent and l.generation=p_generation and l.expires_at>clock_timestamp()) then raise exception 'runtime_busy'; end if;
 result:=atum.agent_runtime_start(p_computer,p_incarnation,p_digest,p_agent,p_audience,p_generation);
 perform atum.agent_runtime_credential_check(result->>'credential');
 if result->'binding'->>'owner' is distinct from p_owner::text then raise exception 'runtime_binding_invalid'; end if;
 -- Scrub old secret responses while preserving expired request tombstones.
 update atum_private.host_start_receipts set response=null where expires_at<=clock_timestamp() and response is not null;
 insert into atum_private.host_start_receipts values(p_computer,p_incarnation,p_owner,p_agent,p_key,p_generation,p_audience,result,(result->>'expires_at')::timestamptz);
 return result;
end $$;

create function atum.host_bridge_lease(p_computer uuid,p_incarnation uuid,p_digest text,p_owner uuid,p_agent uuid,p_generation bigint,p_lease_id uuid,p_action text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r jsonb; held atum_private.host_runtime_leases; deadline timestamptz;
begin
 r:=atum_private.host_bridge_binding(p_computer,p_incarnation,p_digest,p_owner,p_agent);
 perform pg_advisory_xact_lock_shared(hashtextextended('atum.answering:'||p_agent::text,0));
 if r->>'incarnation' is distinct from p_incarnation::text then raise exception 'runtime_stale' using errcode='55000'; end if;
 perform pg_advisory_xact_lock(hashtextextended('atum.host-start:'||p_agent::text,0));
 if (r->>'generation')::bigint is distinct from p_generation then raise exception 'runtime_stale' using errcode='55000'; end if;
 if p_action is distinct from 'release' then
   r:=atum.agent_runtime_guard(p_owner,p_agent,'hermes',p_generation,p_computer);
 end if;
 select * into held from atum_private.host_runtime_leases where agent=p_agent for update;
 if p_lease_id is null or p_action not in ('acquire','renew','release') or p_action is null then raise exception 'runtime_invalid'; end if;
 if p_action='release' then
   delete from atum_private.host_runtime_leases where agent=p_agent and lease_id=p_lease_id
     and computer=p_computer and incarnation=p_incarnation and generation=p_generation;
   return jsonb_build_object('released',true);
 end if;
 if held.agent is not null and held.expires_at>clock_timestamp() and
   (held.lease_id<>p_lease_id or held.computer<>p_computer or held.incarnation<>p_incarnation or held.generation<>p_generation)
 then raise exception 'runtime_busy'; end if;
 if p_action='renew' and (held.agent is null or held.expires_at<=clock_timestamp() or held.lease_id<>p_lease_id
     or held.computer<>p_computer or held.incarnation<>p_incarnation or held.generation<>p_generation)
 then raise exception 'runtime_stale' using errcode='55000'; end if;
 deadline:=clock_timestamp()+interval '20 seconds';
 if r->>'state'<>'active' then raise exception 'runtime_stale' using errcode='55000'; end if;
 insert into atum_private.host_runtime_leases values(p_agent,p_lease_id,p_computer,p_incarnation,p_generation,deadline)
 on conflict(agent) do update set lease_id=excluded.lease_id,computer=excluded.computer,incarnation=excluded.incarnation,generation=excluded.generation,expires_at=excluded.expires_at;
 return jsonb_build_object('lease_id',p_lease_id,'expires_at',deadline,'binding',r);
end $$;

-- G12 exclusive transitions already take answering lock before the tuple.
-- Acquire shares that lock, so the durable exclusion cannot race a transition.
create function atum_private.host_bridge_transition_gate() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 if (new.generation,new.state,new.runtime,new.incarnation,new.computer,new.image,new.home_root,new.credential_binding)
 is distinct from (old.generation,old.state,old.runtime,old.incarnation,old.computer,old.image,old.home_root,old.credential_binding)
 and exists(select 1 from atum_private.host_runtime_leases l join atum_private.agent_runtime_hosts h
   on h.computer=l.computer and h.incarnation=l.incarnation
   where l.agent=old.agent and l.generation=old.generation and l.incarnation=old.incarnation
   and l.computer=old.computer and l.expires_at>clock_timestamp())
 then raise exception 'runtime_busy'; end if;
 return new;
end $$;
create trigger host_bridge_transition_gate before update on atum_private.agent_runtime
for each row execute function atum_private.host_bridge_transition_gate();

create function atum.host_bridge_stop(p_computer uuid,p_incarnation uuid,p_digest text,p_owner uuid,p_agent uuid,p_generation bigint)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r jsonb;
begin
 perform atum_private.host_bridge_binding(p_computer,p_incarnation,p_digest,p_owner,p_agent);
 perform pg_advisory_xact_lock_shared(hashtextextended('atum.answering:'||p_agent::text,0));
 perform pg_advisory_xact_lock(hashtextextended('atum.host-start:'||p_agent::text,0));
 update atum_private.agent_runtime set desired='stopped',updated_at=clock_timestamp()
 where agent=p_agent and owner=p_owner and computer=p_computer and incarnation=p_incarnation and generation=p_generation returning to_jsonb(agent_runtime.*) into r;
 if r is null then raise exception 'runtime_stale' using errcode='55000'; end if;
 return r;
end $$;
create function atum.host_alert_record(p_computer uuid,p_incarnation uuid,p_digest text,p_owner uuid,p_agent uuid,p_code text,p_since timestamptz,p_resolved boolean)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare result jsonb;
begin
 perform atum_private.host_bridge_binding(p_computer,p_incarnation,p_digest,p_owner,p_agent);
 if p_code is null or p_code !~ '^[a-z][a-z0-9_]{0,63}$' or p_since is null or not isfinite(p_since) or p_resolved is null then raise exception 'runtime_invalid'; end if;
 insert into atum_private.host_alerts(agent,owner,code,since,resolved) values(p_agent,p_owner,p_code,p_since,p_resolved)
 on conflict(agent,code,since) do update set resolved=host_alerts.resolved or excluded.resolved,
 updated_at=case when excluded.resolved and not host_alerts.resolved then clock_timestamp() else host_alerts.updated_at end
 returning to_jsonb(host_alerts.*) into result;
 return result;
end $$;
revoke all on function atum_private.host_bridge_binding(uuid,uuid,text,uuid,uuid),atum_private.host_bridge_transition_gate() from public,anon,authenticated,service_role;
do $$ declare f regprocedure; begin
 for f in select p.oid::regprocedure from pg_proc p join pg_namespace n on n.oid=p.pronamespace
 where n.nspname='atum' and p.proname in ('host_bridge_start','host_bridge_lease','host_bridge_stop','host_alert_record') loop
 execute format('revoke all on function %s from public,anon,authenticated',f);
 execute format('grant execute on function %s to service_role',f);
 end loop;
end $$;
commit;
