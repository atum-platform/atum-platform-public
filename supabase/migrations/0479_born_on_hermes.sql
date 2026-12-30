-- Fresh agents only. No legacy backfill or controller identity is manufactured.
begin;
create table atum_private.agent_runtime_placement_hosts (
 computer uuid primary key references atum_private.agent_runtime_hosts(computer),
 capacity integer not null check(capacity>=0), enabled boolean not null default false,
 image text not null check(length(image)>0), home_root text not null check(home_root like '/%'),
 credential_binding text not null check(length(credential_binding)>0)
);
create table atum_private.agent_runtime_placements (
 agent uuid primary key references atum_private.agent_runtime(agent),
 owner uuid not null references atum.principals(id),
 computer uuid not null references atum_private.agent_runtime_placement_hosts(computer),
 disclosure_basis text not null default 'service_policy' check(disclosure_basis='service_policy'),
 disclosure_version integer not null check(disclosure_version>0),
 state text not null default 'preparing' check(state in ('preparing','active','revoked')),
 room_id text, session_id text, sealed_session text, session_expires_at timestamptz,
 claim uuid, claim_until timestamptz,
 created_at timestamptz not null default clock_timestamp()
);
alter table atum_private.agent_runtime_placement_hosts enable row level security;
alter table atum_private.agent_runtime_placements enable row level security;
revoke all on atum_private.agent_runtime_placement_hosts,atum_private.agent_runtime_placements from public,anon,authenticated,service_role;
create function atum_private.agent_runtime_enrolled(p_owner uuid,p_agent uuid) returns boolean
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
 select exists(select 1 from atum_private.cloud_enrollments e where e.owner=p_owner and e.agent=p_agent
 and e.kind='cloud' and e.state='active' and e.trust='trusted')
 or exists(select 1 from atum_private.agent_runtime_placements e where e.owner=p_owner and e.agent=p_agent
 and e.state='active' and e.disclosure_basis='service_policy')
$$;
revoke all on function atum_private.agent_runtime_enrolled(uuid,uuid) from public,anon,authenticated,service_role;
-- Preserve exact assembled predecessors, including 0466's receipt projection wrappers.
create table atum_private.born_hermes_predecessors(signature text primary key,definition text not null);
revoke all on atum_private.born_hermes_predecessors from public,anon,authenticated,service_role;
do $$ declare f record; body text; changed text; begin
 for f in select p.oid,p.oid::regprocedure::text signature from pg_proc p join pg_namespace n on n.oid=p.pronamespace
 where (n.nspname in ('atum','atum_private')) and p.proname in
 ('agent_runtime_snapshot','ratelimit_pre_agent_runtime_snapshot','ratelimit_pre_host_snapshot','agent_runtime_guard','agent_roster_runtime') loop
 body:=pg_get_functiondef(f.oid);
 changed:=regexp_replace(body,'exists\(select 1 from atum_private.cloud_enrollments e where e.owner=r.owner and e.agent=r.agent\s+and e.kind=''cloud'' and e.state=''active'' and e.trust=''trusted''\)',
 'atum_private.agent_runtime_enrolled(r.owner,r.agent)','g');
 changed:=replace(changed,'exists(select 1 from atum_private.cloud_enrollments where owner=p_owner and agent=p_agent and kind=''cloud'' and state=''active'' and trust=''trusted'')','atum_private.agent_runtime_enrolled(p_owner,p_agent)');
 if changed<>body then
 insert into atum_private.born_hermes_predecessors values(f.signature,body); execute changed;
 end if;
 end loop;
 if (select count(*) from atum_private.born_hermes_predecessors)<>5 then raise exception '0479 enrollment predecessor drift'; end if;
end $$;
do $$ declare body text; begin
 select pg_get_functiondef('atum.matrix_agents_projection(uuid)'::regprocedure) into body;
 insert into atum_private.born_hermes_predecessors values('atum.matrix_agents_projection(uuid)',body);
 execute replace(body,'FUNCTION atum.matrix_agents_projection(', 'FUNCTION atum_private.born_hermes_pre_projection(');
end $$;
revoke all on function atum_private.born_hermes_pre_projection(uuid) from public,anon,authenticated,service_role;
create or replace function atum.matrix_agents_projection(p_owner uuid) returns jsonb
language sql security definer set search_path=pg_catalog,pg_temp as $$
 select coalesce(jsonb_agg(item || case when p.room_id is not null then jsonb_build_object('roomId',p.room_id) else '{}'::jsonb end order by ord),'[]'::jsonb)
 from jsonb_array_elements(atum_private.born_hermes_pre_projection(p_owner)) with ordinality a(item,ord)
 left join atum_private.agent_runtime_placements p on p.owner=p_owner and p.agent=(item->>'principal')::uuid and p.state<>'revoked'
$$;
create function atum.agent_runtime_provision(p_owner uuid,p_agent uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare h atum_private.agent_runtime_placement_hosts; inc uuid; disclosure integer; a atum.matrix_agents; runtime_row atum_private.agent_runtime;
begin
 if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
 perform pg_advisory_xact_lock(hashtextextended('atum.answering:'||p_agent::text,0));
 select * into a from atum.matrix_agents where owner=p_owner and principal=p_agent and app_id is null;
 if not found or not exists(select 1 from atum.principals where id=p_agent and state='active') then raise exception 'matrix_denied'; end if;
 if exists(select 1 from atum_private.agent_runtime_placements where agent=p_agent and owner=p_owner and state<>'revoked') then
 return jsonb_build_object('state','placed','runtime',atum.agent_runtime_read(p_owner,p_agent)); end if;
 -- History means handover, never fresh provisioning, even if old work is terminal.
 if exists(select 1 from atum_private.agent_runtime where agent=p_agent)
 or exists(select 1 from atum.matrix_executors where agent=p_agent)
 or exists(select 1 from atum_private.cloud_enrollments where agent=p_agent)
 or exists(select 1 from atum_private.cloud_agent_queue where agent_principal=p_agent)
 or exists(select 1 from atum_private.cloud_agent_outbox where agent_principal=p_agent)
 or exists(select 1 from atum.matrix_invocations where agent=p_agent)
 or exists(select 1 from atum_private.cloud_occurrences where agent=p_agent)
 or exists(select 1 from atum_private.agent_routines where agent=p_agent)
 then return jsonb_build_object('state','legacy'); end if;
 select version into disclosure from atum_private.cloud_disclosures where kind='cloud' and active order by version desc limit 1;
 if disclosure is null then raise exception 'consent_required'; end if;
 -- Serialize admission across owners, then count in a fresh statement.
 perform pg_advisory_xact_lock(hashtextextended('atum.hermes-placement',0));
 select ph.* into h from atum_private.agent_runtime_placement_hosts ph
 join atum_private.agent_runtime_hosts rh using(computer)
 where ph.enabled and (select count(*) from atum_private.agent_runtime r where r.computer=ph.computer and r.runtime='hermes')<ph.capacity
 order by (select count(*) from atum_private.agent_runtime r where r.computer=ph.computer and r.runtime='hermes'),ph.computer
 limit 1 for update of ph;
 if not found then return jsonb_build_object('state','capacity'); end if;
 select incarnation into inc from atum_private.agent_runtime_hosts where computer=h.computer for share;
 insert into atum_private.agent_runtime(agent,owner,runtime,generation,desired,computer,incarnation,image,home_root,credential_binding)
 values(p_agent,p_owner,'hermes',1,'stopped',h.computer,inc,h.image,h.home_root||'/'||p_owner::text||'/'||p_agent::text,h.credential_binding) returning * into runtime_row;
 insert into atum_private.agent_runtime_placements(agent,owner,computer,disclosure_version) values(p_agent,p_owner,h.computer,disclosure);
 return jsonb_build_object('state','placed','runtime',atum.agent_runtime_read(p_owner,p_agent));
end $$;
-- A short durable lease serializes external MAS/room work across Shell processes.
create function atum.agent_runtime_signup_claim(p_owner uuid,p_agent uuid,p_claim uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.agent_runtime_placements; a atum.matrix_agents;
begin
 if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
 select * into strict e from atum_private.agent_runtime_placements where owner=p_owner and agent=p_agent for update;
 if e.state='revoked' then raise exception 'matrix_denied'; end if;
 if e.claim_until>clock_timestamp() and e.claim is distinct from p_claim then return jsonb_build_object('state','busy'); end if;
 update atum_private.agent_runtime_placements set claim=p_claim,claim_until=clock_timestamp()+interval '2 minutes' where agent=p_agent;
 select * into strict a from atum.matrix_agents where owner=p_owner and principal=p_agent;
 return jsonb_build_object('state',e.state,'roomId',e.room_id,'sessionId',e.session_id,'sealedSession',e.sealed_session,
 'sessionExpiresAt',e.session_expires_at,'masUser',a.mas_user,'matrixUser',a.matrix_user,'deviceId','ATUM_HERMES_'||replace(p_agent::text,'-',''));
end $$;
create function atum.agent_runtime_signup_store(p_owner uuid,p_agent uuid,p_claim uuid,p_room text,p_session text,p_sealed text,p_expires timestamptz) returns void
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 if p_room !~ '^![^[:space:]]+:[^[:space:]]+$' or p_session !~ '^[A-Za-z0-9]{1,64}$'
 or p_sealed !~ '^v1[.][A-Za-z0-9_-]+[.][A-Za-z0-9_-]+[.][A-Za-z0-9_-]+$' or p_expires<=clock_timestamp()
 or p_room is null or p_session is null or p_sealed is null or p_expires is null then raise exception 'matrix_invalid'; end if;
 if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
 update atum_private.agent_runtime_placements set room_id=p_room,session_id=p_session,sealed_session=p_sealed,session_expires_at=p_expires
 where owner=p_owner and agent=p_agent and claim=p_claim and claim_until>clock_timestamp() and state<>'revoked' and (room_id is null or room_id=p_room);
 if not found then raise exception 'runtime_stale'; end if;
end $$;
create function atum.agent_runtime_signup_finish(p_owner uuid,p_agent uuid,p_claim uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
 perform pg_advisory_xact_lock(hashtextextended('atum.answering:'||p_agent::text,0));
 -- Preserve 0466's actual preparation requirement for fresh INSERT admission too.
 -- The platform preparation lane records the receipt; Shell/host cannot forge it.
 if not atum_private.agent_ratelimit_verified(p_agent) then
 update atum_private.agent_runtime_placements set claim=null,claim_until=null where owner=p_owner and agent=p_agent and claim=p_claim;
 return jsonb_build_object('state','preparing'); end if;
 -- K1 owns creation/sealing. Never activate on a merely queued provisioning request.
 if not exists(select 1 from atum_private.hermes_usage_keys k where payer=p_owner and (state->>'final')::boolean is not true and nullif(to_jsonb(k)->>'sealed_key','') is not null) then
 update atum_private.agent_runtime_placements set claim=null,claim_until=null where owner=p_owner and agent=p_agent and claim=p_claim;
 return jsonb_build_object('state','preparing'); end if;
 update atum_private.agent_runtime_placements set state='active',claim=null,claim_until=null
 where owner=p_owner and agent=p_agent and claim=p_claim and claim_until>clock_timestamp() and room_id is not null and sealed_session is not null and session_expires_at>clock_timestamp();
 if not found then raise exception 'runtime_stale'; end if;
 update atum_private.agent_runtime set desired='running' where owner=p_owner and agent=p_agent and runtime='hermes' and state='active';
 return jsonb_build_object('state','cloud');
end $$;
-- Custody read only for the exact live process epoch; stopped/draining agents cannot pull.
create function atum.agent_runtime_matrix_session(p_credential text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare binding jsonb; e atum_private.agent_runtime_placements; identity atum.principal_identities;
begin
 binding:=atum.agent_runtime_credential_check(p_credential);
 if binding->>'desired'<>'running' or binding->>'state'<>'active' then raise exception 'runtime_stale'; end if;
 select * into strict e from atum_private.agent_runtime_placements
 where agent=(binding->>'agent')::uuid and owner=(binding->>'owner')::uuid and computer=(binding->>'computer')::uuid
 and state='active';
 select * into strict identity from atum.principal_identities where principal=e.owner;
 return jsonb_build_object('issuer',identity.issuer,'subject',identity.subject,'owner',e.owner,'agent',e.agent,'sealedSession',e.sealed_session,'expiresAt',e.session_expires_at);
end $$;
do $$ declare f regprocedure; begin
 for f in select p.oid::regprocedure from pg_proc p join pg_namespace n on n.oid=p.pronamespace where n.nspname='atum' and p.proname in
 ('agent_runtime_provision','agent_runtime_signup_claim','agent_runtime_signup_store','agent_runtime_signup_finish','agent_runtime_matrix_session') loop
 execute format('revoke all on function %s from public,anon,authenticated',f);
 execute format('grant execute on function %s to service_role',f);
 end loop;
end $$;
commit;
