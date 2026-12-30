-- Image-only restart of an existing Hermes placement; no move/fence attestation.
begin;
set local lock_timeout='10s';
create table atum_private.host_upgrade_stops (
 agent uuid primary key references atum_private.agent_runtime(agent) on delete cascade,
 generation bigint not null, computer uuid not null, incarnation uuid not null
);
alter table atum_private.host_upgrade_stops enable row level security;
revoke all on atum_private.host_upgrade_stops from public,anon,authenticated,service_role;

create or replace function atum.host_bridge_stop(p_computer uuid,p_incarnation uuid,p_digest text,p_owner uuid,p_agent uuid,p_generation bigint)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.agent_runtime;
begin
 perform atum_private.host_bridge_binding(p_computer,p_incarnation,p_digest,p_owner,p_agent);
 perform pg_advisory_xact_lock_shared(hashtextextended('atum.answering:'||p_agent::text,0));
 perform pg_advisory_xact_lock(hashtextextended('atum.host-start:'||p_agent::text,0));
 select * into r from atum_private.agent_runtime where agent=p_agent for update;
 perform atum_private.host_bridge_binding(p_computer,p_incarnation,p_digest,p_owner,p_agent);
 if r.owner is distinct from p_owner or r.computer is distinct from p_computer
 or r.incarnation is distinct from p_incarnation or r.generation is distinct from p_generation then
 raise exception 'runtime_stale' using errcode='55000'; end if;
 -- A pre-existing platform stop cannot mint host restart authority.
 if r.desired='running' and r.state='active' and r.runtime='hermes' then
 insert into atum_private.host_upgrade_stops values(p_agent,p_generation,p_computer,p_incarnation)
 on conflict(agent) do update set generation=excluded.generation,computer=excluded.computer,incarnation=excluded.incarnation;
 end if;
 update atum_private.agent_runtime set desired='stopped',updated_at=clock_timestamp()
 where agent=p_agent returning * into r;
 return to_jsonb(r)-'ratelimit_override_receipt';
end $$;
create function atum.host_bridge_upgrade(p_computer uuid,p_incarnation uuid,p_digest text,
 p_owner uuid,p_agent uuid,p_generation bigint,p_image text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b jsonb; r atum_private.agent_runtime;
begin
 b:=atum_private.host_bridge_binding(p_computer,p_incarnation,p_digest,p_owner,p_agent);
 perform pg_advisory_xact_lock(hashtextextended('atum.answering:'||p_agent::text,0));
 perform pg_advisory_xact_lock(hashtextextended('atum.host-start:'||p_agent::text,0));
 select * into strict r from atum_private.agent_runtime where agent=p_agent for update;
 b:=atum_private.host_bridge_binding(p_computer,p_incarnation,p_digest,p_owner,p_agent);
 if r.owner is distinct from p_owner or r.computer is distinct from p_computer
   or r.incarnation is distinct from p_incarnation or r.generation is distinct from p_generation
   or r.generation is distinct from (b->>'generation')::bigint
   or r.runtime<>'hermes' or r.state<>'active' then raise exception 'runtime_stale'; end if;
 if r.desired<>'stopped' then raise exception 'runtime_not_drained'; end if;
 if not exists(select 1 from atum_private.host_upgrade_stops where agent=p_agent
 and generation=p_generation and computer=p_computer and incarnation=p_incarnation) then
 raise exception 'runtime_not_drained'; end if;
 -- Require an immutable release tag or digest; mutable latest tags are not a release.
 if p_image is null or p_image !~ '^atum/cloud-computer:([a-f0-9]{40}|[a-f0-9]{64})$'
   and p_image !~ '^atum/cloud-computer@sha256:[a-f0-9]{64}$'
   then raise exception 'runtime_invalid'; end if;
 if p_image=r.image then raise exception 'runtime_invalid'; end if;
 -- The existing transition trigger refuses ANY live host lease. Never delete it
 -- or accept caller-supplied fence evidence. Physical stop is confirmed by the
 -- authenticated host; normal lease expiry closes admission before replacement.
 update atum_private.agent_runtime set image=p_image,generation=generation+1,
   desired='running',updated_at=clock_timestamp() where agent=p_agent returning * into r;
 delete from atum_private.agent_runtime_credentials where agent=p_agent;
 delete from atum_private.host_upgrade_stops where agent=p_agent;
 return to_jsonb(r)-'ratelimit_override_receipt';
end $$;
revoke all on function atum.host_bridge_upgrade(uuid,uuid,text,uuid,uuid,bigint,text) from public,anon,authenticated;
grant execute on function atum.host_bridge_upgrade(uuid,uuid,text,uuid,uuid,bigint,text) to service_role;
do $$ begin
 if exists(select 1 from pg_roles where rolname='atum_host_bridge') then
 grant execute on function atum.host_bridge_upgrade(uuid,uuid,text,uuid,uuid,bigint,text) to atum_host_bridge;
 end if;
end $$;
commit;
