-- Self-work slice A, settlement amendment (owner 2026-11-21): atum.work-route/1.1 (spec/work-route/v1.1).
-- After a revocation the Mac queues one content-free report per settled request (work.mac.settlements). This file lets
-- the platform receive it, idempotently and scoped to the Mac (device + account + route epoch), and lets the agent's
-- credential stager read ITS OWN recent reports with the live runtime credential it already uses for the enrollment read
-- (work.agent.settlements). Builds on 0523/0524. No Cloudflare call, no existing table or function is changed; 0525 is
-- taken by the Team Space branch (unmerged), so this is 0526.
--
-- Design:
--  * Content-free by construction: the table has no thread, text, owner-event or call column. The request id is the one
--    correlation the platform learns (an opaque random id the platform's own agent chose).
--  * Idempotent on (Mac, agent, request id): a repeat changes nothing and is acknowledged, so the Mac can clear its queue
--    on any 2xx. A report for an agent never named to this Mac is IGNORED (counted, not stored): one bad row never blocks
--    the rest of a batch. A message that does not match the contract is refused whole.
--  * A revoked device may report: a stop is exactly the report that matters when a device is revoked.
--  * The Mac's current routeEpoch is stale-checked like every Work operation, and no report may carry an admit epoch above it.
--  * Bounded: at most 64 reports per call. Retention is 30 days, defined explicitly (fix round 2026-11-21): rows older than that are
--    dropped FIRST on the next report from that Mac, and a report whose settledAt is already older than the retention is EXPIRED:
--    it is not stored and is counted in `ignored`, so the Mac clears it (a lost response retried across the boundary gets
--    `ignored`, never an `accepted` that the same call then prunes). accepted + ignored always equals the number submitted.
-- Rollback: supabase/rollbacks/0526_work_route_settlements.down.sql.
begin;
-- Finite wait on the lock the foreign key to device_services takes.
set local lock_timeout='5s';

create table atum_private.work_settlements (
  device_service_id uuid not null references atum_private.device_services(device_service_id) on delete cascade,
  agent_principal uuid not null,
  request_id text not null check (request_id ~ '^[A-Za-z0-9_-]{22,64}$'),
  route_epoch_at_admit integer not null check (route_epoch_at_admit >= 1),
  agent_generation_at_admit integer not null check (agent_generation_at_admit >= 1),
  scope text not null check (scope in ('route','agent')),
  outcome text not null check (outcome in ('stopped','never_sent','nothing_started')),
  revocation_id bigint not null check (revocation_id >= 1),
  settled_ms bigint not null check (settled_ms >= 0),
  received_at timestamptz not null default clock_timestamp(),
  primary key (device_service_id, agent_principal, request_id)
);
create index work_settlements_agent on atum_private.work_settlements(agent_principal, request_id);
alter table atum_private.work_settlements enable row level security;
revoke all on atum_private.work_settlements from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

-- work.mac.settlements -> work.mac.settlements.reply
create function atum.device_service_work_mac_settlements(p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare d atum_private.device_services; w atum_private.work_routes; v_epoch integer; r jsonb; v_accepted integer:=0; v_ignored integer:=0; v_now_ms bigint:=floor(extract(epoch from clock_timestamp())*1000);
begin
  if p_input is null or jsonb_typeof(p_input) is distinct from 'object' or p_input->>'operation' is distinct from 'work_mac_settlements'
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('operation','deviceServiceId','accountId','routeEpoch','reports'))
    or not atum_private.work_uuid_ok(p_input->>'deviceServiceId') or coalesce(p_input->>'accountId','') is distinct from p_owner::text
    or jsonb_typeof(p_input->'routeEpoch') is distinct from 'number' or coalesce(p_input->>'routeEpoch','') !~ '^[1-9][0-9]{0,8}$'
    or (case when jsonb_typeof(p_input->'reports')='array' then jsonb_array_length(p_input->'reports') else -1 end) not between 1 and 64
  then raise exception 'matrix_invalid' using detail='invalid'; end if;
  v_epoch:=(p_input->>'routeEpoch')::integer;
  -- Every report is validated before anything is written: one malformed report refuses the whole message.
  for r in select e from jsonb_array_elements(p_input->'reports') e loop
    if jsonb_typeof(r) is distinct from 'object'
      or exists(select 1 from jsonb_object_keys(r) k where k not in ('agentPrincipal','requestId','routeEpochAtAdmit','agentGenerationAtAdmit','scope','outcome','revocationId','settledAt'))
      or not atum_private.work_uuid_ok(r->>'agentPrincipal')
      or jsonb_typeof(r->'requestId') is distinct from 'string' or coalesce(r->>'requestId','') !~ '^[A-Za-z0-9_-]{22,64}$'
      or jsonb_typeof(r->'routeEpochAtAdmit') is distinct from 'number' or coalesce(r->>'routeEpochAtAdmit','') !~ '^[1-9][0-9]{0,8}$'
      or jsonb_typeof(r->'agentGenerationAtAdmit') is distinct from 'number' or coalesce(r->>'agentGenerationAtAdmit','') !~ '^[1-9][0-9]{0,8}$'
      or coalesce(r->>'scope','') not in ('route','agent') or jsonb_typeof(r->'scope') is distinct from 'string'
      or coalesce(r->>'outcome','') not in ('stopped','never_sent','nothing_started') or jsonb_typeof(r->'outcome') is distinct from 'string'
      or jsonb_typeof(r->'revocationId') is distinct from 'number' or coalesce(r->>'revocationId','') !~ '^[1-9][0-9]{0,14}$'
      or jsonb_typeof(r->'settledAt') is distinct from 'number' or coalesce(r->>'settledAt','') !~ '^[0-9]{1,15}$'
      or (case when coalesce(r->>'routeEpochAtAdmit','') ~ '^[1-9][0-9]{0,8}$' then (r->>'routeEpochAtAdmit')::integer else 0 end)>v_epoch
    then raise exception 'matrix_invalid' using detail='invalid'; end if;
  end loop;
  perform pg_advisory_xact_lock(hashtextextended('atum.device-services:'||p_owner::text,0));
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  -- A revoked device may still report (and must be able to): no state check beyond ownership.
  select * into d from atum_private.device_services where device_service_id=(p_input->>'deviceServiceId')::uuid and owner_principal=p_owner for update;
  if not found then raise exception 'matrix_not_found'; end if;
  select * into w from atum_private.work_routes where device_service_id=d.device_service_id for update;
  if not found then raise exception 'matrix_not_found' using detail='not_enrolled'; end if;
  if v_epoch<w.route_epoch then raise exception 'matrix_conflict' using errcode='PT409',detail='stale_epoch'; end if;
  perform atum_private.work_epoch_advance(d.device_service_id,v_epoch);
  -- Retention first: nothing stored by this call is pruned by it.
  delete from atum_private.work_settlements where device_service_id=d.device_service_id and received_at<clock_timestamp()-interval '30 days';
  for r in select e from jsonb_array_elements(p_input->'reports') e loop
    -- Expired: older than the retention by its own settlement time. Not stored; counted, so the Mac may clear it.
    if (r->>'settledAt')::bigint<v_now_ms-2592000000 then v_ignored:=v_ignored+1; continue; end if;
    -- Only an agent the platform has named to this Mac (agent_added, or a Mac event for an eligible agent) has a state row.
    if not exists(select 1 from atum_private.work_agent_state where device_service_id=d.device_service_id and agent_principal=(r->>'agentPrincipal')::uuid) then
      v_ignored:=v_ignored+1; continue;
    end if;
    insert into atum_private.work_settlements(device_service_id,agent_principal,request_id,route_epoch_at_admit,agent_generation_at_admit,scope,outcome,revocation_id,settled_ms)
      values (d.device_service_id,(r->>'agentPrincipal')::uuid,r->>'requestId',(r->>'routeEpochAtAdmit')::integer,(r->>'agentGenerationAtAdmit')::integer,
        r->>'scope',r->>'outcome',(r->>'revocationId')::bigint,(r->>'settledAt')::bigint)
      on conflict (device_service_id,agent_principal,request_id) do nothing;
    v_accepted:=v_accepted+1; -- stored now, or already known: either way the Mac may clear it
  end loop;
  update atum_private.work_routes set updated_at=clock_timestamp() where device_service_id=d.device_service_id;
  if v_accepted+v_ignored<>jsonb_array_length(p_input->'reports') then raise exception 'matrix_invalid' using detail='invalid'; end if;
  return jsonb_build_object('deviceServiceId',d.device_service_id,'accepted',v_accepted,'ignored',v_ignored);
end $$;

-- work.agent.settlements: authorized by the agent's own LIVE runtime credential (the same bearer and check as
-- agent_runtime_work_enrollments, and read the same way by the host that stages the agent's credentials). The read names
-- nothing: only reports for THAT agent on THAT owner's Macs, newest first, at most 64, none older than the retention.
-- Revoked devices are included on purpose: that is where the stops are. Absence is never a stop.
create function atum.agent_runtime_work_settlements(p_credential text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare binding jsonb; v_owner uuid; v_agent uuid;
begin
  binding:=atum.agent_runtime_credential_check(p_credential);
  if binding->>'desired'<>'running' or binding->>'state'<>'active' then raise exception 'runtime_stale'; end if;
  v_owner:=(binding->>'owner')::uuid; v_agent:=(binding->>'agent')::uuid;
  return jsonb_build_object('owner',v_owner,'agent',v_agent,'settlements',coalesce((
    select jsonb_agg(jsonb_build_object('deviceServiceId',r.device_service_id,'requestId',r.request_id,'scope',r.scope,'outcome',r.outcome,
      'routeEpochAtAdmit',r.route_epoch_at_admit,'agentGenerationAtAdmit',r.agent_generation_at_admit,'settledAt',r.settled_ms)
      order by r.settled_ms desc,r.request_id,r.device_service_id)
    from (select s.* from atum_private.work_settlements s
        join atum_private.device_services d on d.device_service_id=s.device_service_id and d.owner_principal=v_owner
      where s.agent_principal=v_agent and s.received_at>=clock_timestamp()-interval '30 days'
      order by s.settled_ms desc,s.request_id,s.device_service_id limit 64) r),'[]'::jsonb));
end $$;

revoke all on function atum.device_service_work_mac_settlements(uuid,jsonb),atum.agent_runtime_work_settlements(text)
  from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.device_service_work_mac_settlements(uuid,jsonb),atum.agent_runtime_work_settlements(text) to service_role;
commit;
