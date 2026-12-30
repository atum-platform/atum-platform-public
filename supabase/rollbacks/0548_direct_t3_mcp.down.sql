-- Restore the predecessor schemas and grants. Deleted callback sessions and direct credentials are discarded.
begin;
set local lock_timeout = '5s';

drop trigger work_t3_mcp_device_revoked on atum_private.device_services;
drop function atum_private.work_t3_mcp_device_revoked();
drop function atum.device_service_work_t3_mcp_set(uuid, uuid, text, text, integer, bigint),
  atum.device_service_work_t3_mcp_clear(uuid, uuid), atum.agent_runtime_t3_mcp_servers(text);
drop function atum_private.work_t3_mcp_lock_device(uuid, uuid);
drop table atum_private.device_service_work_t3_mcp;

create table atum_private.host_native_t3_sessions (
 state_hash text primary key check(state_hash ~ '^[a-f0-9]{64}$'),
 session jsonb not null check(jsonb_typeof(session)='object'), consumed_at timestamptz,
 expires_at timestamptz not null default (clock_timestamp()+interval '10 minutes')
);
alter table atum_private.host_native_t3_sessions enable row level security;
revoke all on atum_private.host_native_t3_sessions from public,anon,authenticated,service_role;
create function atum.host_native_t3_session_put(p_hash text,p_session jsonb) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 if p_hash is null or p_hash !~ '^[a-f0-9]{64}$' or p_session is null or jsonb_typeof(p_session)<>'object'
  or (select array_agg(k order by k) from jsonb_object_keys(p_session) k) is distinct from array['agent','mac','owner','session_id']
  or exists(select 1 from jsonb_each(p_session) where jsonb_typeof(value)<>'string' or length(value#>>'{}') not between 1 and 512)
 then raise exception 'invalid_native_session'; end if;
 perform (p_session->>'owner')::uuid; perform (p_session->>'agent')::uuid;
 delete from atum_private.host_native_t3_sessions where expires_at<clock_timestamp();
 insert into atum_private.host_native_t3_sessions(state_hash,session) values(p_hash,p_session)
 on conflict(state_hash) do nothing;
 -- A repeat poll may return the same session; it never extends the original TTL.
 return exists(select 1 from atum_private.host_native_t3_sessions where state_hash=p_hash and session=p_session and consumed_at is null);
end $$;
create function atum.host_native_t3_session_take(p_hash text) returns jsonb
language sql security definer set search_path=pg_catalog,pg_temp as $$
 update atum_private.host_native_t3_sessions set consumed_at=clock_timestamp()
 where state_hash=p_hash and expires_at>clock_timestamp() and consumed_at is null returning session;
$$;
revoke all on function atum.host_native_t3_session_put(text,jsonb),atum.host_native_t3_session_take(text) from public,anon,authenticated;
grant execute on function atum.host_native_t3_session_put(text,jsonb),atum.host_native_t3_session_take(text) to service_role;

create function atum.agent_runtime_native_work_enrollments(p_credential text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b jsonb; deadline timestamptz;
begin
 b:=atum.agent_runtime_credential_check(p_credential);
 if b->>'desired'<>'running' or b->>'state'<>'active' then raise exception 'runtime_stale'; end if;
 select expires_at into strict deadline from atum_private.agent_runtime_credentials
 where digest=encode(sha256(convert_to(p_credential,'UTF8')),'hex');
 return jsonb_build_object('enrollments',coalesce((
  select jsonb_agg(jsonb_build_object(
   'agentPrincipal',b->>'agent','gateId',jsonb_build_object('accountId',d.owner_principal,'deviceServiceId',d.device_service_id),
   'agentGeneration','native:'||d.enrollment_epoch||':'||(b->>'generation')||':'||coalesce(s.generation,0)||':'||coalesce(s.closed_generation,0),
   'expiresAt',floor(extract(epoch from least(deadline,f.recorded_at+interval '1 day'))*1000)::bigint,
   'provider',f.provider,'consentRevision',f.observed_ms,'appliedRevision',f.observed_ms,
   'consented',true,'connected',true,'alsoWhenScheduled',true) order by d.device_service_id,f.provider)
  from atum_private.device_services d
   join atum_private.work_routes w on w.device_service_id=d.device_service_id
   join atum_private.work_subscription_facts f on f.device_service_id=d.device_service_id
   left join atum_private.work_agent_state s on s.device_service_id=d.device_service_id and s.agent_principal=(b->>'agent')::uuid
  where d.owner_principal=(b->>'owner')::uuid and d.state='active'
   and atum_private.work_agent_eligible(d.owner_principal,(b->>'agent')::uuid)
   -- 0540: connecting a plan consents eligible assistants and schedules; the Mac switch opts out.
   and not coalesce(s.excluded,false) and f.observed_ms>0
   and atum_private.work_subscription_status(d.device_service_id,f.provider)='connected'
   and w.route_state<>'closed'), '[]'::jsonb));
end $$;
revoke all on function atum.agent_runtime_native_work_enrollments(text) from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.agent_runtime_native_work_enrollments(text) to service_role;

commit;
