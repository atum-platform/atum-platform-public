begin;
create table atum_private.owner_drains (
 owner uuid not null, request uuid not null, targets jsonb not null,
 state text not null default 'pending' check(state in ('pending','drained','failed','timed_out','cancelled')),
 resume_requested boolean not null default false,
 deadline_at timestamptz not null, created_at timestamptz not null default clock_timestamp(),
 primary key(owner,request)
);
create unique index owner_drains_one_active on atum_private.owner_drains(owner) where not resume_requested;
create table atum_private.owner_drain_hosts (
 owner uuid not null, request uuid not null, computer uuid not null, incarnation uuid not null,
 bindings jsonb not null, drain_state text not null default 'pending', resume_state text not null default 'pending',
 drain_reports jsonb not null default '{}', resume_reports jsonb not null default '{}',
 primary key(owner,request,computer,incarnation), foreign key(owner,request) references atum_private.owner_drains
);
alter table atum_private.owner_drains enable row level security;
alter table atum_private.owner_drain_hosts enable row level security;
revoke all on atum_private.owner_drains,atum_private.owner_drain_hosts from public,anon,authenticated,service_role;
create function atum.host_drain_status(p_owner uuid,p_request uuid,p_action text default 'status') returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.owner_drains;
begin
 if p_action not in ('status','resume','timeout') then raise exception 'runtime_invalid'; end if;
 perform pg_advisory_xact_lock(hashtextextended('atum.owner-drain:'||p_owner::text,0));
 if p_action in ('resume','timeout') then
  insert into atum_private.owner_drains(owner,request,targets,state,resume_requested,deadline_at)
  values(p_owner,p_request,'[]',case when p_action='resume' then 'cancelled' else 'timed_out' end,true,clock_timestamp()) on conflict do nothing;
 end if;
 select * into strict r from atum_private.owner_drains where owner=p_owner and request=p_request for update;
 if (not r.resume_requested and r.deadline_at<=clock_timestamp()) or (r.state='pending' and p_action='timeout') then
   update atum_private.owner_drains set state=case when state='pending' then 'timed_out' else state end,resume_requested=true where owner=p_owner and request=p_request;
 end if;
 if p_action='resume' then
   update atum_private.owner_drains set resume_requested=true,state=case when state='pending' then 'cancelled' else state end where owner=p_owner and request=p_request;
 end if;
 select * into r from atum_private.owner_drains where owner=p_owner and request=p_request;
 return jsonb_build_object('requestId',r.request,'state',r.state,'resume_requested',r.resume_requested,
   'deadline_at',r.deadline_at,'targets',r.targets,'hosts',coalesce((select jsonb_agg(jsonb_build_object(
     'computer',computer,'incarnation',incarnation,'drain_state',drain_state,'resume_state',resume_state,
     'drain_reports',drain_reports,'resume_reports',resume_reports)) from atum_private.owner_drain_hosts where owner=p_owner and request=p_request),'[]'));
end $$;
create function atum.host_drain_request(p_owner uuid,p_request uuid,p_targets jsonb,p_timeout_seconds integer) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare t jsonb;
begin
 if p_timeout_seconds not between 30 and 3600 or jsonb_typeof(p_targets)<>'array' or jsonb_array_length(p_targets)=0 then raise exception 'runtime_invalid'; end if;
 perform pg_advisory_xact_lock(hashtextextended('atum.owner-drain:'||p_owner::text,0));
 if exists(select 1 from atum_private.owner_drains where owner=p_owner and request=p_request) then return atum.host_drain_status(p_owner,p_request); end if;
 -- Expire an abandoned predecessor before accepting a fresh owner operation.
 perform atum.host_drain_status(owner,request) from atum_private.owner_drains where owner=p_owner and not resume_requested;
 insert into atum_private.owner_drains(owner,request,targets,deadline_at)
 values(p_owner,p_request,p_targets,clock_timestamp()+make_interval(secs=>p_timeout_seconds));
 for t in select value from jsonb_array_elements(p_targets) loop
  if t->>'owner' is distinct from p_owner::text or jsonb_typeof(t->'bindings')<>'array' then raise exception 'runtime_invalid'; end if;
  insert into atum_private.owner_drain_hosts(owner,request,computer,incarnation,bindings)
  values(p_owner,p_request,(t->>'computer')::uuid,(t->>'incarnation')::uuid,t->'bindings');
 end loop;
 return atum.host_drain_status(p_owner,p_request);
end $$;
create function atum.host_drain_poll(p_computer uuid,p_incarnation uuid,p_digest text,p_owner uuid) returns jsonb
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
create function atum.host_drain_ack(p_computer uuid,p_incarnation uuid,p_digest text,p_owner uuid,p_request uuid,p_phase text,p_agents jsonb,p_overall text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare h atum_private.owner_drain_hosts; r atum_private.owner_drains; a jsonb; b jsonb; reports jsonb; stale boolean:=false;
begin
 perform atum.agent_runtime_host_snapshot(p_computer,p_incarnation,p_digest);
 perform atum.host_drain_status(p_owner,p_request);
 select * into strict r from atum_private.owner_drains where owner=p_owner and request=p_request for update;
 select * into strict h from atum_private.owner_drain_hosts where owner=p_owner and request=p_request and computer=p_computer and incarnation=p_incarnation for update;
 if p_phase not in ('drain','resume') or jsonb_typeof(p_agents)<>'array'
 or (p_phase='drain' and p_overall not in ('pending','drained','failed'))
 or (p_phase='resume' and p_overall not in ('pending','resumed','failed')) then raise exception 'runtime_invalid'; end if;
 if p_phase='resume' and not r.resume_requested then raise exception 'runtime_invalid'; end if;
 reports:=case when p_phase='drain' then h.drain_reports else h.resume_reports end;
 for a in select value from jsonb_array_elements(p_agents) loop
  select value into b from jsonb_array_elements(h.bindings) where value->>'agent'=a->>'agent' and value->'generation'=a->'generation';
  if b is null or (select count(*) from jsonb_object_keys(a))<>3 or a->>'state' is null
    or (p_phase='drain' and a->>'state' not in ('pending','drained','failed','stale'))
    or (p_phase='resume' and a->>'state' not in ('pending','resumed','failed','stale')) then raise exception 'runtime_binding_invalid'; end if;
  if p_phase='drain' and a->>'state'='drained' and not exists(select 1 from atum_private.agent_runtime
    where owner=p_owner and agent=(a->>'agent')::uuid and generation=(a->>'generation')::bigint
    and computer=p_computer and incarnation=p_incarnation and runtime='hermes' and state='active') then stale:=true; end if;
  if a->>'state' in ('failed','stale') then stale:=true; end if;
  -- Completed per-agent acknowledgements never regress on a delayed retry.
  if coalesce(reports->(a->>'agent')->>'state','') not in ('drained','resumed','stale') then reports:=reports||jsonb_build_object(a->>'agent',a); end if;
 end loop;
 if p_overall in ('drained','resumed') and exists(select 1 from jsonb_array_elements(h.bindings) e
   where coalesce(reports->(e->>'agent')->>'state','') not in (p_overall,case when p_phase='resume' then 'stale' else p_overall end)) then raise exception 'runtime_invalid'; end if;
 if p_phase='drain' then
  update atum_private.owner_drain_hosts set drain_reports=reports,drain_state=case when drain_state='drained' then drain_state else p_overall end
  where owner=p_owner and request=p_request and computer=p_computer and incarnation=p_incarnation;
  if stale or p_overall='failed' then
   update atum_private.owner_drains set state=case when state='pending' then 'failed' else state end,resume_requested=true where owner=p_owner and request=p_request;
  elsif r.state='pending' and not exists(select 1 from atum_private.owner_drain_hosts where owner=p_owner and request=p_request and drain_state<>'drained') then
   update atum_private.owner_drains set state='drained' where owner=p_owner and request=p_request;
  end if;
 else
  update atum_private.owner_drain_hosts set resume_reports=reports,resume_state=case when resume_state='resumed' then resume_state else p_overall end
  where owner=p_owner and request=p_request and computer=p_computer and incarnation=p_incarnation;
 end if;
 return atum.host_drain_status(p_owner,p_request);
end $$;
revoke all on function atum.host_drain_request(uuid,uuid,jsonb,integer),atum.host_drain_status(uuid,uuid,text),atum.host_drain_poll(uuid,uuid,text,uuid),atum.host_drain_ack(uuid,uuid,text,uuid,uuid,text,jsonb,text) from public,anon,authenticated;
grant execute on function atum.host_drain_request(uuid,uuid,jsonb,integer),atum.host_drain_status(uuid,uuid,text),atum.host_drain_poll(uuid,uuid,text,uuid),atum.host_drain_ack(uuid,uuid,text,uuid,uuid,text,jsonb,text) to service_role;
commit;
