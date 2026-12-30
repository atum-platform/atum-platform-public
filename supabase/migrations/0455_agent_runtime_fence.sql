-- G12 lifecycle fence. No backfill: absent rows retain the controller path.
begin;
create table atum_private.agent_runtime (
 agent uuid primary key references atum.principals(id),
 owner uuid not null references atum.principals(id),
 runtime text not null default 'controller' check(runtime in ('controller','hermes')),
 generation bigint not null default 0 check(generation between 0 and 9007199254740990),
 state text not null default 'active' check(state in ('active','moving')),
 audience text not null default 'owner' check(audience='owner'),
 desired text not null default 'running' check(desired in ('running','draining','stopped')),
 incarnation uuid,
 image text,
 home_root text,
 credential_binding text,
 moving_deadline timestamptz,
 computer uuid,
 handover uuid,
 target_runtime text check(target_runtime in ('controller','hermes')),
 target_computer uuid,
 manifest jsonb,
 updated_at timestamptz not null default clock_timestamp(),
 check((state='moving')=(handover is not null and target_runtime is not null)),
 check(runtime<>'hermes' or computer is not null)
);
alter table atum_private.agent_runtime enable row level security;
revoke all on atum_private.agent_runtime from public,anon,authenticated,service_role;

-- Sibling RPC projection: no cursor/cache semantics or change to assignments.
create function atum.agent_runtime_read(p_owner uuid,p_agent uuid) returns jsonb
language sql security definer set search_path=pg_catalog,pg_temp as $$
 select coalesce((select to_jsonb(r) from atum_private.agent_runtime r
 where r.owner=p_owner and r.agent=p_agent),
 case when exists(select 1 from atum.matrix_agents where owner=p_owner and principal=p_agent)
 then jsonb_build_object('owner',p_owner,'agent',p_agent,'runtime','controller','generation',0,'state','active') end)
$$;

create function atum.agent_runtime_snapshot(p_owner uuid,p_computer uuid) returns jsonb
language sql security definer set search_path=pg_catalog,pg_temp as $$
 select coalesce(jsonb_agg(to_jsonb(r) order by r.agent),'[]'::jsonb)
 from atum_private.agent_runtime r where r.owner=p_owner and r.computer=p_computer
 and r.runtime='hermes'
 and exists(select 1 from atum.principals p where p.id=r.owner and p.kind='human' and p.state='active')
 and exists(select 1 from atum_private.cloud_enrollments e where e.owner=r.owner and e.agent=r.agent
 and e.kind='cloud' and e.state='active' and e.trust='trusted')
$$;
revoke all on function atum.agent_runtime_snapshot(uuid,uuid) from public,anon,authenticated;
grant execute on function atum.agent_runtime_snapshot(uuid,uuid) to service_role;

-- Short authority check only. Never hold this transaction across Docker or HTTP.
-- Start and per-request authority use the generation-bound credential RPC below.
create function atum.agent_runtime_guard(p_owner uuid,p_agent uuid,p_runtime text,p_generation bigint,p_computer uuid)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r jsonb;
begin
 perform pg_advisory_xact_lock_shared(hashtextextended('cloud-authority-owner:'||p_owner::text,159));
 if not exists(select 1 from atum.principals where id=p_owner and kind='human' and state='active') then raise exception 'matrix_denied'; end if;
 perform pg_advisory_xact_lock_shared(hashtextextended('atum.answering:'||p_agent::text,0));
 r:=atum.agent_runtime_read(p_owner,p_agent);
 if r is null or (r->>'moving_deadline')::timestamptz<=clock_timestamp() or (r->>'state'<>'active' and not (p_runtime='hermes' and r->>'desired'='draining')) or r->>'runtime' is distinct from p_runtime
 or r->>'desired'='stopped'
 or (r->>'generation')::bigint is distinct from p_generation
 or (p_runtime='hermes' and (r->>'computer')::uuid is distinct from p_computer) then
 raise exception 'runtime_stale' using errcode='55000'; end if;
 if p_runtime='hermes' and (r->>'desired'='stopped' or not exists(select 1 from atum_private.cloud_enrollments where owner=p_owner and agent=p_agent and kind='cloud' and state='active' and trust='trusted')) then raise exception 'runtime_ineligible'; end if;
 return r;
end $$;

create function atum.agent_runtime_begin(p_owner uuid,p_agent uuid,p_generation bigint,p_target text,p_computer uuid)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.agent_runtime;
begin
 if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
 perform pg_advisory_xact_lock(hashtextextended('atum.answering:'||p_agent::text,0));
 if p_target is null or p_target not in ('controller','hermes') or (p_target='hermes' and p_computer is null)
 or not exists(select 1 from atum.matrix_agents where owner=p_owner and principal=p_agent and app_id is null) then
 raise exception 'runtime_invalid'; end if;
 if not exists(select 1 from atum_private.agent_runtime where agent=p_agent and owner=p_owner) then raise exception 'runtime_unregistered'; end if;
 select * into strict r from atum_private.agent_runtime where agent=p_agent and owner=p_owner for update;
 if r.state<>'active' or r.generation is distinct from p_generation then raise exception 'runtime_stale'; end if;
 if p_target='hermes' and (r.computer is distinct from p_computer or r.incarnation is null or r.image is null or r.credential_binding is null) then raise exception 'runtime_binding_invalid'; end if;
 update atum_private.agent_runtime set state='moving',generation=generation+case when runtime='controller' then 1 else 0 end,
 desired=case when runtime='hermes' then 'draining' else 'stopped' end, moving_deadline=clock_timestamp()+interval '30 minutes',handover=gen_random_uuid(),
 target_runtime=p_target,target_computer=p_computer,updated_at=clock_timestamp() where agent=p_agent returning * into r;
 return to_jsonb(r);
end $$;

-- Evidence is supplied only by the trusted coordinator after actual host stop,
-- credential/key and disk fencing. SQL cannot observe a Docker/cloud stop.
create function atum.agent_runtime_finish(p_owner uuid,p_agent uuid,p_generation bigint,p_handover uuid,p_manifest jsonb,p_fence jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.agent_runtime; k text;
begin
 if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
 perform pg_advisory_xact_lock(hashtextextended('atum.answering:'||p_agent::text,0));
 select * into strict r from atum_private.agent_runtime where owner=p_owner and agent=p_agent for update;
 if r.moving_deadline<=clock_timestamp() then raise exception 'runtime_move_expired'; end if;
 if r.runtime='hermes' and r.desired<>'stopped' then raise exception 'runtime_not_drained'; end if;
 if r.state<>'moving' or r.generation is distinct from p_generation or r.handover is distinct from p_handover then raise exception 'runtime_stale'; end if;
 if p_fence is null or not (p_fence @> '{"drained":true,"stopped":true,"credentialsRevoked":true,"storageFenced":true}'::jsonb)
 then raise exception 'runtime_not_fenced'; end if;
 if jsonb_typeof(p_manifest) is distinct from 'object' or p_manifest->>'version' is distinct from '1' then raise exception 'runtime_manifest_invalid'; end if;
 foreach k in array array['roomFrontiers','acceptedUnanswered','deliveryObligations','schedules'] loop
 if jsonb_typeof(p_manifest->k) is distinct from 'array' then raise exception 'runtime_manifest_invalid: %',k; end if;
 end loop;
 if not (p_manifest ?& array['syncToken','homeGeneration','senderId','matrixDeviceId'])
 or jsonb_typeof(p_manifest->'homeGeneration') is distinct from 'number'
 or coalesce(p_manifest->>'senderId','')='' then raise exception 'runtime_manifest_invalid'; end if;
 if exists(select 1 from atum_private.cloud_agent_queue q where agent_principal=p_agent and state='taken' and exists(select 1 from atum_private.matrix_executor_leases l where l.agent=p_agent and l.expires_at>clock_timestamp()))
 or exists(select 1 from atum_private.matrix_executor_leases where agent=p_agent and expires_at>clock_timestamp())
 or exists(select 1 from atum_private.cloud_occurrences where agent=p_agent and state in ('claimed','dispatched') and expires_at>clock_timestamp())
 or exists(select 1 from atum.matrix_invocations where agent=p_agent and state in ('claimed','dispatched') and expires_at>clock_timestamp())
 then raise exception 'runtime_not_drained'; end if;
 if exists(select 1 from jsonb_array_elements(p_manifest->'acceptedUnanswered') e
 where not exists(select 1 from atum_private.cloud_agent_queue q where q.agent_principal=p_agent
 and q.state in ('queued','waiting_device','taken') and e->>'queueSeq'=q.seq::text and e->>'eventId'=q.event_id))
 or (select count(*) from jsonb_array_elements(p_manifest->'acceptedUnanswered')) <>
 (select count(distinct e->>'queueSeq') from jsonb_array_elements(p_manifest->'acceptedUnanswered') e)
 then raise exception 'runtime_manifest_stale'; end if;
 if true then
 -- Both directions retire the outgoing DB queue; a manifest is accepted once.
 -- A pending source/obligation cannot disappear when its old row is retired.
 if exists(select 1 from atum_private.cloud_agent_queue q where q.agent_principal=p_agent
   and q.state in ('queued','waiting_device','taken') and not exists(
    select 1 from jsonb_array_elements(p_manifest->'acceptedUnanswered') e
    where e->>'queueSeq'=q.seq::text))
 or exists(select 1 from atum_private.cloud_agent_outbox o where o.agent_principal=p_agent
   and o.state='committed' and not exists(
    select 1 from jsonb_array_elements(p_manifest->'deliveryObligations') e
    where e->>'transactionId'=o.transaction_id::text and e->>'confirmedNotSent'='true'))
 then raise exception 'runtime_manifest_incomplete'; end if;
 update atum_private.cloud_agent_queue set state='dropped',terminal_reason='runtime_superseded'
 where agent_principal=p_agent and state in ('queued','waiting_device','taken');
 update atum_private.cloud_agent_outbox set state='superseded' where agent_principal=p_agent and state='committed';
 -- Native suppression retains uncertain/sent dedupe and removes only pending offers.
 for k in select occurrence::text from atum_private.agent_sweep_findings where agent=p_agent and state='pending' loop
 perform atum_private.agent_sweep_suppress_offer(k::uuid,'runtime_superseded');
 end loop;
 delete from atum_private.agent_sweep_findings where agent=p_agent and state='pending';
 update atum_private.cloud_occurrences set state='skipped',skip_reason='stopped',updated_at=clock_timestamp()
 where agent=p_agent and state in ('claimed','dispatched') and expires_at<=clock_timestamp();
 update atum.matrix_invocations set state='completed',transaction_id=coalesce(transaction_id,gen_random_uuid())
 where agent=p_agent and state in ('claimed','dispatched') and expires_at<=clock_timestamp();
 update atum_private.agent_routines set enabled=false,manual_run_at=null where agent=p_agent;
 end if;
 update atum_private.agent_runtime set generation=generation+case when runtime='hermes' then 1 else 0 end,
 runtime=target_runtime,computer=target_computer,state='active',desired='running',moving_deadline=null,
 handover=null,target_runtime=null,target_computer=null,manifest=p_manifest||jsonb_build_object('fence',p_fence),updated_at=clock_timestamp()
 where agent=p_agent returning * into r;
 return to_jsonb(r);
end $$;

-- Abort never restores the previous epoch: the old process needs fresh authority.
create function atum.agent_runtime_abort(p_owner uuid,p_agent uuid,p_generation bigint,p_handover uuid)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.agent_runtime;
begin
 if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
 perform pg_advisory_xact_lock(hashtextextended('atum.answering:'||p_agent::text,0));
 update atum_private.agent_runtime set state='active',desired=case when runtime='hermes' then 'stopped' else 'running' end,moving_deadline=null,generation=generation+1,handover=null,target_runtime=null,target_computer=null,updated_at=clock_timestamp()
 where owner=p_owner and agent=p_agent and state='moving' and generation=p_generation and handover=p_handover returning * into r;
 if not found then raise exception 'runtime_stale'; end if;
 return to_jsonb(r);
end $$;

-- Retain obligation identities; never mark unsent data as published.
alter table atum_private.cloud_agent_outbox drop constraint cloud_agent_outbox_state_check;
alter table atum_private.cloud_agent_outbox add constraint cloud_agent_outbox_state_check check(state in ('committed','published','superseded'));

-- Row boundary gates cover every caller (including compatibility/private paths).
-- Drain completion remains possible while moving; new claims do not.
create function atum_private.agent_runtime_old_path_gate() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a uuid; r atum_private.agent_runtime; claim boolean:=false;
begin
 if tg_op='UPDATE' then
 if tg_table_name='cloud_agent_outbox' then
 if old.state='superseded' and new.state<>'superseded' then
 raise exception 'runtime_superseded' using errcode='55000'; end if; end if;
 if tg_table_name='cloud_agent_queue' then
 if old.terminal_reason='runtime_superseded' and (new.state<>'dropped' or new.terminal_reason is distinct from 'runtime_superseded') then
 raise exception 'runtime_superseded' using errcode='55000'; end if; end if;
 end if;
 if tg_table_name in ('cloud_agent_queue','cloud_agent_outbox') then a:=new.agent_principal; else a:=new.agent; end if;
 -- Statement trigger acquired answering locks BEFORE any tuple lock (0179).
 select * into r from atum_private.agent_runtime where agent=a;
 if not found then return new; end if;
 if tg_table_name='matrix_executor_leases' then
 -- Preserve an already-running term's heartbeat during bounded drain.
 claim:=tg_op='INSERT' or new.token is distinct from old.token
   or new.executor is distinct from old.executor or new.device is distinct from old.device
   or (new.expires_at>clock_timestamp() and (r.state='active' or old.expires_at<=clock_timestamp()));
 elsif tg_table_name='matrix_executors' then
 claim:=new.state in ('creating','rotating') or (new.state='active' and (tg_op='INSERT' or old.state is distinct from 'active' or new.session_id is distinct from old.session_id or new.device is distinct from old.device));
 elsif tg_table_name='matrix_invocations' then claim:=new.state in ('claimed','dispatched') and (tg_op='INSERT' or old.state is distinct from new.state or new.executor is distinct from old.executor or new.fence is distinct from old.fence);
 elsif tg_table_name='cloud_occurrences' then claim:=new.state in ('claimed','dispatched') and (tg_op='INSERT' or old.state is distinct from new.state or new.executor is distinct from old.executor or new.lease_token is distinct from old.lease_token);
 elsif tg_table_name='agent_routines' then claim:=(new.enabled and (tg_op='INSERT' or not old.enabled)) or (new.manual_run_at is not null and (tg_op='INSERT' or new.manual_run_at is distinct from old.manual_run_at));
 elsif tg_table_name='cloud_agent_queue' then claim:=new.state='taken' and (tg_op='INSERT' or old.state is distinct from 'taken' or new.taken_lease_generation is distinct from old.taken_lease_generation or new.taken_lease_token_hash is distinct from old.taken_lease_token_hash) or (r.runtime='hermes' and r.state='active' and new.state in ('queued','waiting_device'));
 elsif tg_table_name='cloud_agent_outbox' then claim:=(tg_op='INSERT' or new.state is distinct from old.state or new.transaction_id is distinct from old.transaction_id or new.lease_generation is distinct from old.lease_generation) and new.state<>'superseded' and (r.runtime='hermes' or r.state<>'moving');
 end if;
 if claim then
 -- A conflicting transition can skip a statement prelock for housekeeping, but
 -- actual claims must retry. Never acquire an answering lock after tuple locks.
 if not coalesce(current_setting('atum.runtime_prelocked',true),'[]')::jsonb ? a::text then
 raise exception 'runtime_retry' using errcode='40001'; end if;
 if not (r.state='active' and r.runtime='controller' and r.desired='running') then
 raise exception 'runtime_fenced' using errcode='55000'; end if;
 end if;
 return new;
end $$;
-- Registered cohort only; inert agents acquire no answering locks. Statement-level
-- prelock follows answering-before-row order. Never wait while a legacy RPC may
-- already own other row/owner locks: bookkeeping skips a contended cohort;
-- only an actual claim on that cohort retries (40001).
create function atum_private.agent_runtime_prelock() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a uuid; held jsonb:='[]';
begin
 for a in select agent from atum_private.agent_runtime order by agent loop
 if pg_try_advisory_xact_lock_shared(hashtextextended('atum.answering:'||a::text,0)) then
 held:=held||jsonb_build_array(a::text); end if;
 end loop;
 perform set_config('atum.runtime_prelocked',held::text,true);
 return null;
end $$;
do $$ declare t text; begin
 foreach t in array array['atum.matrix_executors','atum_private.matrix_executor_leases','atum.matrix_invocations','atum_private.cloud_agent_queue','atum_private.cloud_agent_outbox','atum_private.cloud_occurrences','atum_private.agent_routines'] loop
 execute format('create trigger agent_runtime_prelock before insert or update on %s for each statement execute function atum_private.agent_runtime_prelock()',t);
 end loop;
end $$;
revoke all on function atum_private.agent_runtime_prelock() from public,anon,authenticated,service_role;
create trigger agent_runtime_occurrence before insert or update on atum_private.cloud_occurrences for each row execute function atum_private.agent_runtime_old_path_gate();
create trigger agent_runtime_routine before insert or update on atum_private.agent_routines for each row execute function atum_private.agent_runtime_old_path_gate();
create trigger agent_runtime_executor before insert or update on atum.matrix_executors for each row execute function atum_private.agent_runtime_old_path_gate();
create trigger agent_runtime_lease before insert or update on atum_private.matrix_executor_leases for each row execute function atum_private.agent_runtime_old_path_gate();
create trigger agent_runtime_invocation before insert or update on atum.matrix_invocations for each row execute function atum_private.agent_runtime_old_path_gate();
create trigger agent_runtime_queue before insert or update on atum_private.cloud_agent_queue for each row execute function atum_private.agent_runtime_old_path_gate();
create trigger agent_runtime_outbox before insert or update on atum_private.cloud_agent_outbox for each row execute function atum_private.agent_runtime_old_path_gate();
revoke all on function atum.agent_runtime_read(uuid,uuid) from public,anon,authenticated;
grant execute on function atum.agent_runtime_read(uuid,uuid) to service_role;
revoke all on function atum.agent_runtime_guard(uuid,uuid,text,bigint,uuid) from public,anon,authenticated;
grant execute on function atum.agent_runtime_guard(uuid,uuid,text,bigint,uuid) to service_role;
revoke all on function atum.agent_runtime_begin(uuid,uuid,bigint,text,uuid) from public,anon,authenticated;
grant execute on function atum.agent_runtime_begin(uuid,uuid,bigint,text,uuid) to service_role;
revoke all on function atum.agent_runtime_finish(uuid,uuid,bigint,uuid,jsonb,jsonb) from public,anon,authenticated;
grant execute on function atum.agent_runtime_finish(uuid,uuid,bigint,uuid,jsonb,jsonb) to service_role;
revoke all on function atum.agent_runtime_abort(uuid,uuid,bigint,uuid) from public,anon,authenticated;
grant execute on function atum.agent_runtime_abort(uuid,uuid,bigint,uuid) to service_role;
revoke all on function atum_private.agent_runtime_old_path_gate() from public,anon,authenticated,service_role;
-- Host authentication follows the existing app-bot narrow-bridge digest pattern.
create table atum_private.agent_runtime_hosts (
 computer uuid primary key, incarnation uuid not null, digest text not null check(digest ~ '^[a-f0-9]{64}$')
);
create table atum_private.agent_runtime_credentials (
 digest text primary key, agent uuid not null references atum_private.agent_runtime(agent),
 generation bigint not null, computer uuid not null, incarnation uuid not null,
 audience text not null check(audience='owner'), expires_at timestamptz not null
);
alter table atum_private.agent_runtime_hosts enable row level security;
alter table atum_private.agent_runtime_credentials enable row level security;
revoke all on atum_private.agent_runtime_hosts,atum_private.agent_runtime_credentials from public,anon,authenticated,service_role;

create function atum.agent_runtime_configure(p_owner uuid,p_agent uuid,p_computer uuid,p_incarnation uuid,p_image text,p_home_root text,p_credential_binding text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.agent_runtime;
begin
 if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
 perform pg_advisory_xact_lock(hashtextextended('atum.answering:'||p_agent::text,0));
 if not exists(select 1 from atum.matrix_agents where owner=p_owner and principal=p_agent and app_id is null)
 or p_computer is null or p_incarnation is null or coalesce(p_image,'')='' or coalesce(p_home_root,'')='' or coalesce(p_credential_binding,'')='' then raise exception 'runtime_invalid'; end if;
 insert into atum_private.agent_runtime(agent,owner) values(p_agent,p_owner) on conflict do nothing;
 select * into strict r from atum_private.agent_runtime where agent=p_agent and owner=p_owner for update;
 if r.state<>'active' or (r.runtime='hermes' and r.desired<>'stopped') then raise exception 'runtime_busy'; end if;
 update atum_private.agent_runtime set computer=p_computer,incarnation=p_incarnation,image=p_image,home_root=p_home_root,credential_binding=p_credential_binding,
 generation=generation+case when runtime='hermes' then 1 else 0 end where agent=p_agent returning * into r;
 return to_jsonb(r);
end $$;
create function atum.agent_runtime_host_register(p_computer uuid,p_incarnation uuid,p_digest text)
returns void language sql security definer set search_path=pg_catalog,pg_temp as $$
 insert into atum_private.agent_runtime_hosts values(p_computer,p_incarnation,p_digest)
 on conflict(computer) do update set incarnation=excluded.incarnation,digest=excluded.digest
$$;
create function atum.agent_runtime_host_snapshot(p_computer uuid,p_incarnation uuid,p_digest text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare result jsonb;
begin
 if not exists(select 1 from atum_private.agent_runtime_hosts where computer=p_computer and incarnation=p_incarnation and digest=p_digest) then raise exception 'runtime_host_denied'; end if;
 perform atum.agent_runtime_expire_moves();
 select coalesce(jsonb_agg(to_jsonb(r) order by r.agent),'[]'::jsonb) into result from atum_private.agent_runtime r
 where r.computer=p_computer and r.incarnation=p_incarnation and r.runtime='hermes'
 and exists(select 1 from atum.principals p where p.id=r.owner and p.kind='human' and p.state='active')
 and exists(select 1 from atum_private.cloud_enrollments e where e.owner=r.owner and e.agent=r.agent and e.kind='cloud' and e.state='active' and e.trust='trusted');
 return result;
end $$;
create function atum.agent_runtime_start(p_computer uuid,p_incarnation uuid,p_digest text,p_agent uuid,p_audience text,p_generation bigint)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.agent_runtime; token text; deadline timestamptz;
begin
 perform atum.agent_runtime_host_snapshot(p_computer,p_incarnation,p_digest);
 select * into strict r from atum_private.agent_runtime where agent=p_agent;
 perform atum.agent_runtime_guard(r.owner,p_agent,'hermes',p_generation,p_computer);
 if r.state<>'active' or r.desired<>'running' or r.incarnation is distinct from p_incarnation or p_audience is distinct from r.audience then raise exception 'runtime_stale'; end if;
 token:=gen_random_uuid()::text||gen_random_uuid()::text;
 deadline:=clock_timestamp()+interval '60 seconds';
 -- A fresh process start revokes the previous process bearer, even at the same epoch.
 delete from atum_private.agent_runtime_credentials where agent=p_agent or expires_at<=clock_timestamp();
 insert into atum_private.agent_runtime_credentials values(encode(sha256(convert_to(token,'UTF8')),'hex'),p_agent,p_generation,p_computer,p_incarnation,p_audience,deadline);
 return jsonb_build_object('credential',token,'expires_at',deadline,'binding',to_jsonb(r));
end $$;
create function atum.agent_runtime_credential_check(p_credential text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare c atum_private.agent_runtime_credentials; r atum_private.agent_runtime; result jsonb;
begin
 select * into c from atum_private.agent_runtime_credentials where digest=encode(sha256(convert_to(p_credential,'UTF8')),'hex') and expires_at>clock_timestamp();
 if not found then raise exception 'runtime_credential_denied'; end if;
 select * into strict r from atum_private.agent_runtime where agent=c.agent;
 result:=atum.agent_runtime_guard(r.owner,c.agent,'hermes',c.generation,c.computer);
 if r.incarnation is distinct from c.incarnation or not exists(select 1 from atum_private.agent_runtime_hosts where computer=c.computer and incarnation=c.incarnation) then raise exception 'runtime_stale'; end if;
 return result;
end $$;
-- Continuation authority requires a still-valid existing bearer. It cannot
-- obtain process-start admission, alter the binding, or outlive a drain.
create function atum.agent_runtime_credential_renew(p_credential text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r jsonb; deadline timestamptz;
begin
 r:=atum.agent_runtime_credential_check(p_credential);
 deadline:=case when r->>'desired'='draining' then (r->>'moving_deadline')::timestamptz
 else clock_timestamp()+interval '60 seconds' end;
 update atum_private.agent_runtime_credentials set expires_at=deadline
 where digest=encode(sha256(convert_to(p_credential,'UTF8')),'hex') and expires_at>clock_timestamp();
 if not found then raise exception 'runtime_credential_denied'; end if;
 return jsonb_build_object('expires_at',deadline,'binding',r);
end $$;
create function atum.agent_runtime_drained(p_owner uuid,p_agent uuid,p_generation bigint,p_handover uuid)
returns void language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
 perform pg_advisory_xact_lock(hashtextextended('atum.answering:'||p_agent::text,0));
 update atum_private.agent_runtime set desired='stopped' where owner=p_owner and agent=p_agent and state='moving' and generation=p_generation and handover=p_handover;
 if not found then raise exception 'runtime_stale'; end if;
end $$;
create function atum.agent_runtime_expire_moves() returns integer
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r record; n integer:=0;
begin
 for r in select owner,agent from atum_private.agent_runtime where state='moving' and moving_deadline<=clock_timestamp() order by owner,agent loop
 -- Abandonment must work even for suspended owners; it only removes authority.
 perform atum_private.cloud_owner_serial(r.owner);
 perform pg_advisory_xact_lock(hashtextextended('atum.answering:'||r.agent::text,0));
 update atum_private.agent_runtime set state='active',desired='stopped',generation=generation+1,handover=null,target_runtime=null,target_computer=null,moving_deadline=null
 where agent=r.agent and state='moving' and moving_deadline<=clock_timestamp();
 if found then n:=n+1; end if;
 end loop;
 return n;
end $$;
-- These are narrow backend RPCs, never raw DB grants to customer hosts.
do $$ declare f regprocedure; begin
 for f in select p.oid::regprocedure from pg_proc p join pg_namespace n on n.oid=p.pronamespace
 where n.nspname='atum' and p.proname in ('agent_runtime_configure','agent_runtime_host_register','agent_runtime_host_snapshot','agent_runtime_start','agent_runtime_credential_check','agent_runtime_credential_renew','agent_runtime_drained','agent_runtime_expire_moves') loop
 execute format('revoke all on function %s from public,anon,authenticated',f);
 execute format('grant execute on function %s to service_role',f);
 end loop;
end $$;

commit;
