-- Self-work slice B, lane P: the plan fact (gate 4a / G9) and the opt-in consent record (gate 4b-2) of the Work route
-- (contract spec/work-route/v1.2, atum.work-route/1.2; plan 2026-11-21-self-work §10.2, §10.3).
-- Builds on 0523/0524. Adds; replaces no existing function (the 1.2 pull and ack WRAP the 0524 ones, so the 0524 messages are untouched).
--
-- Design (the reasons are in docs/session-logs/2026-11-22-work-subscriptions-platform.md):
--  * The FACT is a boolean and a time per (Mac, provider): "Codex (a ChatGPT plan) is connected on this Mac". The Mac reports it with
--    the owner's session. No token, login, e-mail or plan name exists in any column here, and no function takes one. It moves forward
--    only by the Mac's own observed time, and a connected fact older than a day reads as `stale` (stale is never connected).
--  * The CONSENT is one record per account and plan (Codex only, 4b-1). No record means off, and a revoke leaves nothing of the scope.
--    It names assistants and Macs (never "all"), has a flag for scheduled use, carries a revision and the time it was granted. The
--    effective scope is read live, so an assistant that stops being entitled or a Mac that is revoked drops out without a write.
--  * Revocation propagation uses the EXISTING account sync, not a new channel: a pull that says contract 1.2 is answered with the
--    usual page plus a state snapshot of THIS Mac's slice, and the ack reports the revision the Mac applied. A pull that does not say
--    1.2 is answered by the 0524 function untouched (no key a 1.1 reader does not know).
--  * Every function is a security definer with a fixed search_path, callable by service_role only (the Shell passes the signed-in
--    owner; the host read authenticates the agent's own live runtime credential). Tables are RLS-closed to every client role.
-- Rollback: supabase/rollbacks/0529_work_subscriptions.down.sql (drops everything this file adds; consent then reads off everywhere).
begin;
-- Finite waits on the locks the foreign keys to principals and device_services take: a stuck holder fails the migration, never the table.
set local lock_timeout='5s';

create table atum_private.work_subscription_facts (
  device_service_id uuid not null references atum_private.device_services(device_service_id) on delete cascade,
  provider text not null check (provider in ('codex')),
  state text not null check (state in ('connected','disconnected')),
  -- The Mac's own clock: the order of reports. recorded_at is the platform's clock and is what a freshness read judges.
  observed_ms bigint not null check (observed_ms >= 0),
  recorded_at timestamptz not null default clock_timestamp(),
  primary key (device_service_id, provider)
);

-- A CHECK cannot hold a subquery, so the set rule is a function: no null, no duplicate, between p_min and p_max members.
create function atum_private.work_uuid_set_ok(p uuid[],p_min integer,p_max integer) returns boolean language sql immutable
set search_path=pg_catalog,pg_temp as $$
  select p is not null and cardinality(p) between p_min and p_max and array_position(p,null) is null and cardinality(p)=(select count(distinct x) from unnest(p) x)
$$;

create table atum_private.work_consents (
  owner uuid not null references atum.principals(id) on delete cascade,
  provider text not null check (provider in ('codex')),
  state text not null check (state in ('on','off')),
  agents uuid[] not null default '{}',
  devices uuid[] not null default '{}',
  also_when_scheduled boolean not null default false,
  revision bigint not null check (revision between 1 and 9007199254740991),
  granted_at timestamptz,
  revoked_at timestamptz,
  updated_at timestamptz not null default clock_timestamp(),
  primary key (owner, provider),
  -- ON names at least one assistant and one Mac, never a null or a duplicate, and was granted at a time; OFF holds nothing of the scope.
  check (state <> 'on' or (granted_at is not null and revoked_at is null
    and atum_private.work_uuid_set_ok(agents,1,256) and atum_private.work_uuid_set_ok(devices,1,32))),
  check (state <> 'off' or (revoked_at is not null and atum_private.work_uuid_set_ok(agents,0,0) and atum_private.work_uuid_set_ok(devices,0,0) and not also_when_scheduled))
);

-- The record of what the owner granted and revoked, and when (content-free: assistants and Macs by id, nothing else).
create table atum_private.work_consent_events (
  id bigint generated always as identity primary key,
  owner uuid not null references atum.principals(id) on delete cascade,
  provider text not null check (provider in ('codex')),
  kind text not null check (kind in ('grant','revoke')),
  revision bigint not null check (revision >= 1),
  agents uuid[] not null default '{}',
  devices uuid[] not null default '{}',
  also_when_scheduled boolean not null default false,
  at timestamptz not null default clock_timestamp()
);
create index work_consent_events_owner on atum_private.work_consent_events(owner, id);

-- The revision each Mac durably applied (its ack), forward only.
create table atum_private.work_consent_delivery (
  device_service_id uuid primary key references atum_private.device_services(device_service_id) on delete cascade,
  applied_revision bigint not null default 0 check (applied_revision >= 0),
  applied_at timestamptz not null default clock_timestamp()
);

alter table atum_private.work_subscription_facts enable row level security;
alter table atum_private.work_consents enable row level security;
alter table atum_private.work_consent_events enable row level security;
alter table atum_private.work_consent_delivery enable row level security;
revoke all on atum_private.work_subscription_facts,atum_private.work_consents,atum_private.work_consent_events,atum_private.work_consent_delivery
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

-- ----- reads shared by the owner read, the pull snapshot and the agent read

-- The contract's consent_record for one owner: default off at revision 0 when nothing was ever recorded.
create function atum_private.work_consent_record(p_owner uuid) returns jsonb language sql stable security definer
set search_path=pg_catalog,pg_temp as $$
  select coalesce((select jsonb_build_object('provider',c.provider,'state',c.state,'agents',to_jsonb(c.agents),'devices',to_jsonb(c.devices),
      'alsoWhenScheduled',c.also_when_scheduled,'revision',c.revision)
      || case when c.granted_at is null then '{}'::jsonb else jsonb_build_object('grantedAt',floor(extract(epoch from c.granted_at)*1000)::bigint) end
      || case when c.revoked_at is null then '{}'::jsonb else jsonb_build_object('revokedAt',floor(extract(epoch from c.revoked_at)*1000)::bigint) end
    from atum_private.work_consents c where c.owner=p_owner and c.provider='codex'),
    jsonb_build_object('provider','codex','state','off','agents','[]'::jsonb,'devices','[]'::jsonb,'alsoWhenScheduled',false,'revision',0))
$$;

-- A Mac's plan fact as the account reads it. Absent = no row (never evidence of a login); stale = a connected report older than a day.
create function atum_private.work_subscription_status(p_device uuid) returns text language sql stable security definer
set search_path=pg_catalog,pg_temp as $$
  select case when f.state='disconnected' then 'disconnected'
    when f.recorded_at < clock_timestamp() - interval '86400 seconds' then 'stale' else 'connected' end
  from atum_private.work_subscription_facts f
    join atum_private.device_services d on d.device_service_id=f.device_service_id and d.state='active'
    join atum_private.work_routes w on w.device_service_id=f.device_service_id and w.enrollment_epoch=d.enrollment_epoch
  where f.device_service_id=p_device and f.provider='codex'
$$;

-- Does the consent, today, name this assistant on this Mac? Entitlement, eligibility and the owner's per-Mac removal are judged now.
create function atum_private.work_consent_covers(p_owner uuid,p_device uuid,p_agent uuid) returns boolean language sql stable security definer
set search_path=pg_catalog,pg_temp as $$
  select exists(select 1 from atum_private.work_consents c
      join atum_private.device_services d on d.device_service_id=p_device and d.owner_principal=p_owner and d.state='active'
      join atum_private.work_routes w on w.device_service_id=d.device_service_id and w.enrollment_epoch=d.enrollment_epoch
      join atum_private.work_agent_state s on s.device_service_id=d.device_service_id and s.agent_principal=p_agent and s.announced and not s.excluded
    where c.owner=p_owner and c.provider='codex' and c.state='on' and p_agent=any(c.agents) and p_device=any(c.devices)
      and atum_private.work_agent_eligible(p_owner,p_agent))
$$;

-- This Mac's slice of the record (work.consent.snapshot): the assistants named for THIS Mac that the Mac has been told about, or none.
create function atum_private.work_consent_snapshot(p_owner uuid,p_device uuid) returns jsonb language sql stable security definer
set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object('provider','codex','state',coalesce(c.state,'off'),'revision',coalesce(c.revision,0),
      'agents',coalesce((select jsonb_agg(a order by a) from unnest(c.agents) a where atum_private.work_consent_covers(p_owner,p_device,a)),'[]'::jsonb),
      'alsoWhenScheduled',coalesce(c.also_when_scheduled,false))
    || case when c.granted_at is null then '{}'::jsonb else jsonb_build_object('grantedAt',floor(extract(epoch from c.granted_at)*1000)::bigint) end
  from (select 1) one left join atum_private.work_consents c on c.owner=p_owner and c.provider='codex'
$$;

-- ----- G9: the Mac reports the fact (work.mac.subscription)
create function atum.device_service_work_subscription_report(p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare d atum_private.device_services; w atum_private.work_routes; f atum_private.work_subscription_facts; v_epoch integer; v_observed bigint; v_state text;
  v_now_ms bigint:=floor(extract(epoch from clock_timestamp())*1000);
begin
  if p_input is null or jsonb_typeof(p_input) is distinct from 'object' or p_input->>'operation' is distinct from 'work_subscription_report'
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('operation','deviceServiceId','accountId','routeEpoch','provider','state','observedAt'))
    or not atum_private.work_uuid_ok(p_input->>'deviceServiceId') or coalesce(p_input->>'accountId','') is distinct from p_owner::text
    or jsonb_typeof(p_input->'provider') is distinct from 'string' or p_input->>'provider' is distinct from 'codex'
    or jsonb_typeof(p_input->'state') is distinct from 'string' or coalesce(p_input->>'state','') not in ('connected','disconnected')
    or jsonb_typeof(p_input->'routeEpoch') is distinct from 'number' or coalesce(p_input->>'routeEpoch','') !~ '^[1-9][0-9]{0,8}$'
    or jsonb_typeof(p_input->'observedAt') is distinct from 'number' or coalesce(p_input->>'observedAt','') !~ '^[0-9]{1,15}$'
  then raise exception 'matrix_invalid' using detail='invalid'; end if;
  v_epoch:=(p_input->>'routeEpoch')::integer; v_observed:=(p_input->>'observedAt')::bigint; v_state:=p_input->>'state';
  -- A report time from the future (beyond the contract's 60 s of skew) would pin the order and shut out every honest report after it.
  if v_observed>v_now_ms+60000 then raise exception 'matrix_invalid' using detail='invalid'; end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.device-services:'||p_owner::text,0));
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  select * into d from atum_private.device_services where device_service_id=(p_input->>'deviceServiceId')::uuid and owner_principal=p_owner for update;
  if not found then raise exception 'matrix_not_found'; end if;
  if d.state<>'active' then raise exception 'matrix_denied' using detail='revoked'; end if;
  select * into w from atum_private.work_routes where device_service_id=d.device_service_id for update;
  if not found then raise exception 'matrix_not_found' using detail='not_enrolled'; end if;
  if v_epoch<w.route_epoch then raise exception 'matrix_conflict' using errcode='PT409',detail='stale_epoch'; end if;
  -- After a key rotation nothing is recorded until the Mac enrolls again (the fact would describe a Mac the platform no longer trusts).
  if w.enrollment_epoch<>d.enrollment_epoch then raise exception 'matrix_conflict' using errcode='PT409',detail='stale_enrollment'; end if;
  select * into f from atum_private.work_subscription_facts where device_service_id=d.device_service_id and provider='codex' for update;
  -- Forward only by the Mac's own time: an older or equal report is acknowledged as recorded and changes nothing (a retried request).
  if not found then
    insert into atum_private.work_subscription_facts(device_service_id,provider,state,observed_ms) values (d.device_service_id,'codex',v_state,v_observed)
      returning * into f;
  elsif v_observed>f.observed_ms then
    update atum_private.work_subscription_facts set state=v_state,observed_ms=v_observed,recorded_at=clock_timestamp()
      where device_service_id=d.device_service_id and provider='codex' returning * into f;
  elsif v_observed=f.observed_ms and v_state is distinct from f.state and v_state='disconnected' then
    -- At equal time a disconnect beats a connect: the safe reading of a tie.
    update atum_private.work_subscription_facts set state=v_state,recorded_at=clock_timestamp()
      where device_service_id=d.device_service_id and provider='codex' returning * into f;
  end if;
  perform atum_private.work_epoch_advance(d.device_service_id,v_epoch);
  return jsonb_build_object('deviceServiceId',d.device_service_id,'provider','codex','state',f.state,'observedAt',f.observed_ms,
    'recordedAt',floor(extract(epoch from f.recorded_at)*1000)::bigint);
end $$;

-- ----- 4b-2: the owner's app sets and revokes the consent (work.consent.set / work.consent.revoke)
create function atum.device_service_work_consent_set(p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare c atum_private.work_consents; v_agents uuid[]; v_devices uuid[]; v_sched boolean; v_new_agents uuid[]; v_new_devices uuid[]; v_rev bigint;
  v_item jsonb;
begin
  if p_input is null or jsonb_typeof(p_input) is distinct from 'object' or p_input->>'operation' is distinct from 'work_consent_set'
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('operation','provider','agents','devices','alsoWhenScheduled'))
    or jsonb_typeof(p_input->'provider') is distinct from 'string' or p_input->>'provider' is distinct from 'codex'
    or jsonb_typeof(p_input->'agents') is distinct from 'array' or jsonb_array_length(p_input->'agents') not between 1 and 256
    or jsonb_typeof(p_input->'devices') is distinct from 'array' or jsonb_array_length(p_input->'devices') not between 1 and 32
    or jsonb_typeof(p_input->'alsoWhenScheduled') is distinct from 'boolean'
  then raise exception 'matrix_invalid' using detail='invalid'; end if;
  for v_item in select value from jsonb_array_elements(p_input->'agents') loop
    if jsonb_typeof(v_item) is distinct from 'string' or not atum_private.work_uuid_ok(v_item #>> '{}') then raise exception 'matrix_invalid' using detail='invalid'; end if;
  end loop;
  for v_item in select value from jsonb_array_elements(p_input->'devices') loop
    if jsonb_typeof(v_item) is distinct from 'string' or not atum_private.work_uuid_ok(v_item #>> '{}') then raise exception 'matrix_invalid' using detail='invalid'; end if;
  end loop;
  select array_agg(x::uuid order by x) into v_agents from jsonb_array_elements_text(p_input->'agents') x;
  select array_agg(x::uuid order by x) into v_devices from jsonb_array_elements_text(p_input->'devices') x;
  if cardinality(v_agents)<>(select count(distinct a) from unnest(v_agents) a) or cardinality(v_devices)<>(select count(distinct d) from unnest(v_devices) d)
  then raise exception 'matrix_invalid' using detail='invalid'; end if;
  v_sched:=(p_input->>'alsoWhenScheduled')::boolean;
  perform pg_advisory_xact_lock(hashtextextended('atum.device-services:'||p_owner::text,0));
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  -- Only the owner's own active, entitled assistants and active Macs with a Work route can be named: no foreign id, no stranger, no revoked Mac.
  if exists(select 1 from unnest(v_agents) a where not exists(select 1 from atum_private.work_entitled(p_owner) e where e=a))
    then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  if exists(select 1 from unnest(v_devices) x where not exists(select 1 from atum_private.device_services d join atum_private.work_routes w on w.device_service_id=d.device_service_id
      where d.device_service_id=x and d.owner_principal=p_owner and d.state='active'))
    then raise exception 'matrix_denied' using detail='unknown_device'; end if;
  select * into c from atum_private.work_consents where owner=p_owner and provider='codex' for update;
  -- The same scope again (a retried request) changes nothing: the record keeps the time it was granted.
  if found and c.state='on' and c.agents=v_agents and c.devices=v_devices and c.also_when_scheduled=v_sched then
    return atum_private.work_consent_record(p_owner);
  end if;
  v_rev:=coalesce(c.revision,0)+1;
  insert into atum_private.work_consents(owner,provider,state,agents,devices,also_when_scheduled,revision,granted_at,revoked_at)
    values (p_owner,'codex','on',v_agents,v_devices,v_sched,v_rev,clock_timestamp(),null)
    on conflict (owner,provider) do update set state='on',agents=excluded.agents,devices=excluded.devices,also_when_scheduled=excluded.also_when_scheduled,
      revision=excluded.revision,granted_at=excluded.granted_at,revoked_at=null,updated_at=clock_timestamp();
  insert into atum_private.work_consent_events(owner,provider,kind,revision,agents,devices,also_when_scheduled) values (p_owner,'codex','grant',v_rev,v_agents,v_devices,v_sched);
  return atum_private.work_consent_record(p_owner);
end $$;

create function atum.device_service_work_consent_revoke(p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare c atum_private.work_consents; v_rev bigint;
begin
  if p_input is null or jsonb_typeof(p_input) is distinct from 'object' or p_input->>'operation' is distinct from 'work_consent_revoke'
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('operation','provider'))
    or jsonb_typeof(p_input->'provider') is distinct from 'string' or p_input->>'provider' is distinct from 'codex'
  then raise exception 'matrix_invalid' using detail='invalid'; end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.device-services:'||p_owner::text,0));
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  select * into c from atum_private.work_consents where owner=p_owner and provider='codex' for update;
  -- Idempotent: nothing recorded, or already off, is the answer a revoke wants.
  if not found or c.state='off' then return atum_private.work_consent_record(p_owner); end if;
  v_rev:=c.revision+1;
  update atum_private.work_consents set state='off',agents='{}',devices='{}',also_when_scheduled=false,revision=v_rev,revoked_at=clock_timestamp(),updated_at=clock_timestamp()
    where owner=p_owner and provider='codex';
  insert into atum_private.work_consent_events(owner,provider,kind,revision) values (p_owner,'codex','revoke',v_rev);
  return atum_private.work_consent_record(p_owner);
end $$;

-- ----- the owner's read (work.subscription.state): the record, and the plan fact of each of the owner's Macs
create function atum.device_service_work_subscription_state(p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if p_input is null or jsonb_typeof(p_input) is distinct from 'object' or p_input->>'operation' is distinct from 'work_subscription_read'
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('operation')) then raise exception 'matrix_invalid' using detail='invalid'; end if;
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  return jsonb_build_object('issuedAt',floor(extract(epoch from clock_timestamp())*1000)::bigint,'consent',atum_private.work_consent_record(p_owner),
    'facts',coalesce((select jsonb_agg(jsonb_build_object('deviceServiceId',d.device_service_id,'provider','codex','status',st.status,'observedAt',f.observed_ms,'displayName',d.display_name)
        order by d.device_service_id)
      from atum_private.device_services d
        join atum_private.work_subscription_facts f on f.device_service_id=d.device_service_id and f.provider='codex'
        cross join lateral (select atum_private.work_subscription_status(d.device_service_id) status) st
      where d.owner_principal=p_owner and d.state='active' and st.status is not null),'[]'::jsonb));
end $$;

-- ----- revocation propagation inside the account sync (work.sync.pull / work.sync.ack with contract 1.2)
-- The 0524 pull answers exactly as before; this adds the snapshot of THIS Mac's slice, read after the same level-up under the same lock.
create function atum.device_service_work_sync_pull_12(p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_page jsonb; v_device uuid;
begin
  if p_input is null or jsonb_typeof(p_input) is distinct from 'object' or p_input->>'contract' is distinct from '1.2' then raise exception 'matrix_invalid' using detail='invalid'; end if;
  v_page:=atum.device_service_work_sync_pull(p_owner,p_input-'contract');
  v_device:=(p_input->>'deviceServiceId')::uuid;
  return v_page||jsonb_build_object('consent',atum_private.work_consent_snapshot(p_owner,v_device));
end $$;

-- The ack records the consent revision the Mac applied, forward only, and never above the platform's own. The whole call is one
-- transaction: a refused revision undoes the 0524 acknowledgement it wraps.
create function atum.device_service_work_sync_ack_12(p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_result jsonb; v_device uuid; v_rev bigint; v_head bigint;
begin
  if p_input is null or jsonb_typeof(p_input) is distinct from 'object' then raise exception 'matrix_invalid' using detail='invalid'; end if;
  if p_input ? 'consentRevision' and (jsonb_typeof(p_input->'consentRevision') is distinct from 'number' or coalesce(p_input->>'consentRevision','') !~ '^[0-9]{1,15}$')
    then raise exception 'matrix_invalid' using detail='invalid'; end if;
  v_result:=atum.device_service_work_sync_ack(p_owner,p_input-'consentRevision');
  if p_input ? 'consentRevision' then
    v_device:=(p_input->>'deviceServiceId')::uuid; v_rev:=(p_input->>'consentRevision')::bigint;
    select coalesce(c.revision,0) into v_head from (select 1) one left join atum_private.work_consents c on c.owner=p_owner and c.provider='codex';
    if v_rev>v_head then raise exception 'matrix_conflict' using errcode='PT409',detail='ahead_of_head'; end if;
    insert into atum_private.work_consent_delivery(device_service_id,applied_revision) values (v_device,v_rev)
      on conflict (device_service_id) do update set applied_revision=greatest(work_consent_delivery.applied_revision,excluded.applied_revision),applied_at=clock_timestamp();
  end if;
  return v_result;
end $$;

-- ----- the cloud's read (work.agent.subscriptions), authorized by the agent's own LIVE runtime credential, like the enrollment read.
-- One entry per Mac of the owner with a Work route; the read names nothing and returns only this agent's view.
create function atum.agent_runtime_work_subscriptions(p_credential text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare binding jsonb; v_owner uuid; v_agent uuid; c atum_private.work_consents;
begin
  binding:=atum.agent_runtime_credential_check(p_credential);
  if binding->>'desired'<>'running' or binding->>'state'<>'active' then raise exception 'runtime_stale'; end if;
  v_owner:=(binding->>'owner')::uuid; v_agent:=(binding->>'agent')::uuid;
  select * into c from atum_private.work_consents where owner=v_owner and provider='codex';
  return jsonb_build_object('owner',v_owner,'agent',v_agent,'subscriptions',coalesce((
    select jsonb_agg(jsonb_build_object('deviceServiceId',d.device_service_id,'provider','codex',
        'consented',atum_private.work_consent_covers(v_owner,d.device_service_id,v_agent),
        'alsoWhenScheduled',coalesce(c.also_when_scheduled,false) and atum_private.work_consent_covers(v_owner,d.device_service_id,v_agent),
        'connected',coalesce(atum_private.work_subscription_status(d.device_service_id)='connected',false),
        'consentRevision',coalesce(c.revision,0),'appliedRevision',coalesce(l.applied_revision,0))
      order by d.created_at,d.device_service_id)
    from atum_private.device_services d
      join atum_private.work_routes w on w.device_service_id=d.device_service_id and w.enrollment_epoch=d.enrollment_epoch
      left join atum_private.work_consent_delivery l on l.device_service_id=d.device_service_id
    where d.owner_principal=v_owner and d.state='active'
      and atum_private.work_agent_eligible(v_owner,v_agent)),'[]'::jsonb));
end $$;

revoke all on function atum_private.work_uuid_set_ok(uuid[],integer,integer),atum_private.work_consent_record(uuid),atum_private.work_subscription_status(uuid),atum_private.work_consent_covers(uuid,uuid,uuid),
  atum_private.work_consent_snapshot(uuid,uuid) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function atum.device_service_work_subscription_report(uuid,jsonb),atum.device_service_work_consent_set(uuid,jsonb),
  atum.device_service_work_consent_revoke(uuid,jsonb),atum.device_service_work_subscription_state(uuid,jsonb),
  atum.device_service_work_sync_pull_12(uuid,jsonb),atum.device_service_work_sync_ack_12(uuid,jsonb),atum.agent_runtime_work_subscriptions(text)
  from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.device_service_work_subscription_report(uuid,jsonb),atum.device_service_work_consent_set(uuid,jsonb),
  atum.device_service_work_consent_revoke(uuid,jsonb),atum.device_service_work_subscription_state(uuid,jsonb),
  atum.device_service_work_sync_pull_12(uuid,jsonb),atum.device_service_work_sync_ack_12(uuid,jsonb),atum.agent_runtime_work_subscriptions(text) to service_role;
commit;
