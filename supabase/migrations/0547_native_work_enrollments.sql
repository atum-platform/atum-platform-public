-- Native T3 authority uses device enrollment and connection consent, never Access.
-- T3's OAuth approval on the Mac is Mac-side consent, replacing legacy D9 Work-screen
-- acceptance: native admission intentionally does not require announced / cutoff_seq.
-- Current enrollment epoch and an open Mac route still fence native authority.
begin;
set local lock_timeout='5s';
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
