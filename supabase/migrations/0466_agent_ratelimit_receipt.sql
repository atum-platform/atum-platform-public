-- MAS/Synapse authority stays on the chat host. No hosted calls in SQL.
begin;
alter table atum_private.agent_runtime add column ratelimit_override_receipt jsonb;
comment on column atum_private.agent_runtime.ratelimit_override_receipt is
 'Platform operator receipt after exact Synapse {messages_per_second:0,burst_count:0} read-back AND transient admin cleanup. Never host-writable.';

create function atum_private.agent_ratelimit_verified(p_agent uuid) returns boolean
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
 select coalesce((select r.ratelimit_override_receipt->>'matrix_user'=a.matrix_user
   and r.ratelimit_override_receipt->'override'='{"messages_per_second":0,"burst_count":0}'::jsonb
   and r.ratelimit_override_receipt->>'cleanup'='complete'
   from atum_private.agent_runtime r join atum.matrix_agents a on a.principal=r.agent and a.owner=r.owner
   where r.agent=p_agent),false)
$$;
revoke all on function atum_private.agent_ratelimit_verified(uuid) from public,anon,authenticated,service_role;

-- Operator-only exports/imports use the SAME libpq custody as app-bot registration.
-- No EXECUTE grant to service_role: W3 cannot forge preparation, even with a host bearer.
create function atum.agent_ratelimit_plan(p_agent uuid default null) returns jsonb
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
 select coalesce(jsonb_agg(jsonb_build_object('owner',r.owner,'agent',r.agent,
   'generation',r.generation,'matrix_user',a.matrix_user) order by r.agent),'[]'::jsonb)
 from atum_private.agent_runtime r join atum.matrix_agents a on a.principal=r.agent and a.owner=r.owner
 where (p_agent is null or r.agent=p_agent) and a.app_id is null
   and a.issuer='https://auth.atumplatform.com/'
   and a.matrix_user ~ '^@agent-[0-9a-f]{20}:atumplatform[.]com$'
   and (p_agent is not null or not atum_private.agent_ratelimit_verified(r.agent))
$$;
create function atum.agent_ratelimit_record(p_owner uuid,p_agent uuid,p_generation bigint,p_matrix_user text)
returns void language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 perform pg_advisory_xact_lock_shared(hashtextextended('atum.answering:'||p_agent::text,0));
 -- Serialize concurrent receipt imports before taking the verification snapshot,
 -- so an identical replay never replaces the first successful verified_at.
 perform 1 from atum_private.agent_runtime where owner=p_owner and agent=p_agent and generation=p_generation for update;
 if not found then raise exception 'runtime_ratelimit_stale'; end if;
 -- Generation and current canonical mapping are compared at import time, not
 -- trusted from a host's plan or a caller-supplied mxid. Stale imports retry.
 update atum_private.agent_runtime r set ratelimit_override_receipt=jsonb_build_object(
   'matrix_user',p_matrix_user,'override',jsonb_build_object('messages_per_second',0,'burst_count',0),
   'cleanup','complete','verified_at',clock_timestamp())
 where r.owner=p_owner and r.agent=p_agent and r.generation=p_generation
   and exists(select 1 from atum.matrix_agents a where a.owner=p_owner and a.principal=p_agent and a.app_id is null
     and a.issuer='https://auth.atumplatform.com/' and a.matrix_user=p_matrix_user
     and a.matrix_user ~ '^@agent-[0-9a-f]{20}:atumplatform[.]com$')
   and not atum_private.agent_ratelimit_verified(r.agent);
 if not found and not exists(select 1 from atum_private.agent_runtime r join atum.matrix_agents a on a.principal=r.agent
   where r.owner=p_owner and r.agent=p_agent and r.generation=p_generation and a.owner=p_owner
   and a.matrix_user=p_matrix_user and atum_private.agent_ratelimit_verified(p_agent))
 then raise exception 'runtime_ratelimit_stale'; end if;
end $$;
revoke all on function atum.agent_ratelimit_plan(uuid),atum.agent_ratelimit_record(uuid,uuid,bigint,text)
 from public,anon,authenticated,service_role;

-- Existing non-host projections must not grow when a private column is added.
-- Keep exact callable predecessors for rollback, following 0464's native pattern.
do $$
declare name text; definition text; replacement text;
begin
 foreach name in array array['agent_runtime_read','agent_runtime_snapshot','agent_runtime_configure',
   'agent_runtime_begin','agent_runtime_finish','agent_runtime_abort','agent_runtime_start'] loop
   select pg_get_functiondef(p.oid) into strict definition from pg_proc p join pg_namespace n on n.oid=p.pronamespace
     where n.nspname='atum' and p.proname=name;
   if position('to_jsonb(r)' in definition)=0 then raise exception '0466 unexpected projection: %',name; end if;
   execute replace(definition,'FUNCTION atum.'||name||'(', 'FUNCTION atum_private.ratelimit_pre_'||name||'(');
   replacement:=replace(definition,'to_jsonb(r)', '(to_jsonb(r)-''ratelimit_override_receipt'')');
   execute replacement;
 end loop;
end $$;
do $$ declare definition text; begin
 select pg_get_functiondef('atum.host_bridge_stop(uuid,uuid,text,uuid,uuid,bigint)'::regprocedure) into definition;
 if position('to_jsonb(agent_runtime.*)' in definition)=0 then raise exception '0466 unexpected stop projection'; end if;
 execute replace(definition,'FUNCTION atum.host_bridge_stop(', 'FUNCTION atum_private.ratelimit_pre_host_bridge_stop(');
 execute replace(definition,'to_jsonb(agent_runtime.*)', '(to_jsonb(agent_runtime.*)-''ratelimit_override_receipt'')');
end $$;
revoke all on function atum_private.ratelimit_pre_host_bridge_stop(uuid,uuid,text,uuid,uuid,bigint)
 from public,anon,authenticated,service_role;
do $$ declare f regprocedure; begin
 for f in select p.oid::regprocedure from pg_proc p join pg_namespace n on n.oid=p.pronamespace
 where n.nspname='atum_private' and p.proname like 'ratelimit_pre_agent_runtime_%' loop
   execute format('revoke all on function %s from public,anon,authenticated,service_role',f);
 end loop;
end $$;

-- One additive boolean on the authenticated host snapshot ONLY. No raw receipt,
-- MAS identity, admin credential or operator information reaches the agent host.
alter function atum.agent_runtime_host_snapshot(uuid,uuid,text) rename to ratelimit_pre_host_snapshot;
alter function atum.ratelimit_pre_host_snapshot(uuid,uuid,text) set schema atum_private;
revoke all on function atum_private.ratelimit_pre_host_snapshot(uuid,uuid,text) from public,anon,authenticated,service_role;
create function atum.agent_runtime_host_snapshot(p_computer uuid,p_incarnation uuid,p_digest text)
returns jsonb language sql security definer set search_path=pg_catalog,pg_temp as $$
 select coalesce(jsonb_agg((row-'ratelimit_override_receipt')||jsonb_build_object(
   'ratelimit_override_applied',atum_private.agent_ratelimit_verified((row->>'agent')::uuid)) order by row->>'agent'),'[]'::jsonb)
 from jsonb_array_elements(atum_private.ratelimit_pre_host_snapshot(p_computer,p_incarnation,p_digest)) row
$$;
revoke all on function atum.agent_runtime_host_snapshot(uuid,uuid,text) from public,anon,authenticated;
grant execute on function atum.agent_runtime_host_snapshot(uuid,uuid,text) to service_role;

-- Enrollment sequence: configure -> operator preparation/import -> begin/finish.
-- Existing Hermes rows are NOT stopped by this migration; backfill records their
-- hand-applied overrides before enabling the private supervisor's alerting reader.
create function atum_private.agent_ratelimit_cutover_gate() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  -- Only grant-authority transitions require a receipt. Abort and global expiry
  -- remove authority and MUST remain possible, including Hermes relocations;
  -- expiry is called by every host snapshot and process start.
  if ((new.target_runtime='hermes' and old.target_runtime is null)
    or (old.state='moving' and new.state='active' and new.runtime='hermes' and new.desired='running'))
   and not atum_private.agent_ratelimit_verified(old.agent)
 then raise exception 'runtime_ratelimit_pending'; end if;
 return new;
end $$;
revoke all on function atum_private.agent_ratelimit_cutover_gate() from public,anon,authenticated,service_role;
create trigger agent_ratelimit_cutover_gate before update of target_runtime,runtime on atum_private.agent_runtime
 for each row execute function atum_private.agent_ratelimit_cutover_gate();
commit;
