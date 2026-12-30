-- 0442: activate the frozen company-agent/1 native profile with authoritative
-- per-audience home leases and pointer commits. Requires 0432 and 0399.
-- Requires 0441 owner-language assignments as its exact predecessor.
-- Accepts both histories of held 0404, preserving its erasure wrapper when present.
-- 0436 is independent. No legacy rows are rewritten.
begin;
set local lock_timeout='10s';

do $$
begin
  if md5((select prosrc from pg_proc where oid=to_regprocedure('atum.cloud_controller_assignments(uuid,text,bigint)'))) is distinct from '52dd5a09ba27e4997feeaeee71e241e3' then raise exception '0442 predecessor drift: cloud_controller_assignments (apply 0441 first)';end if;
  -- 0404 is held in production but present in canonical sequential replay.
  -- Its public erasure wrapper stays intact; extend its exact private delegate.
  if to_regprocedure('atum_private.company_private_cos_controller_pre_0404(uuid,text,uuid,text,jsonb)') is not null then
    if md5((select prosrc from pg_proc where oid='atum.company_private_cos_controller(uuid,text,uuid,text,jsonb)'::regprocedure)) is distinct from 'abfe51a80d4d1110a380222cdca8d45c'
      or md5((select prosrc from pg_proc where oid='atum_private.company_private_cos_controller_pre_0404(uuid,text,uuid,text,jsonb)'::regprocedure)) is distinct from 'bc7c432a25c12b56b05924ad012968e7' then
      raise exception '0442 predecessor drift: company_private_cos_controller (0404 wrapper/delegate)';
    end if;
  elsif md5((select prosrc from pg_proc where oid=to_regprocedure('atum.company_private_cos_controller(uuid,text,uuid,text,jsonb)'))) is distinct from 'bc7c432a25c12b56b05924ad012968e7' then
    raise exception '0442 predecessor drift: company_private_cos_controller';
  end if;
  if md5((select prosrc from pg_proc where oid=to_regprocedure('atum.company_ai_agent(uuid,text,uuid,jsonb)'))) is distinct from '1c1c2005518f2264155d33eb86821095' then raise exception '0442 predecessor drift: company_ai_agent';end if;
  if md5((select prosrc from pg_proc where oid=to_regprocedure('atum.agent_home_erase(uuid,uuid,jsonb)'))) is distinct from '51c96ca6c7bad8aaf2c5b18afdac602f' then raise exception '0442 predecessor drift: agent_home_erase';end if;
  if md5((select prosrc from pg_proc where oid=to_regprocedure('atum.cloud_model_grant_check(text,uuid,text)'))) is distinct from '6d3185d148a37d025573c1d68e7a6a8c' then raise exception '0442 predecessor drift: cloud_model_grant_check';end if;
  if md5((select prosrc from pg_proc where oid=to_regprocedure('atum.matrix_store_cloud_model_binding(text,uuid,text)'))) is distinct from '75b2a73ed2d72dc52921516b006a06bc' then raise exception '0442 predecessor drift: matrix_store_cloud_model_binding';end if;
  if to_regclass('atum_private.company_ai_runs') is null
    or to_regclass('atum_private.company_private_cos_bindings') is null
    or to_regprocedure('atum.cloud_model_grant_check(text,uuid,text)') is null
    or to_regprocedure('atum.matrix_store_cloud_model_binding(text,uuid,text)') is null
    or not exists(select 1 from information_schema.columns
      where table_schema='atum_private' and table_name='company_ai_agents'
        and column_name='profile_revision') then
    raise exception '0442 predecessor missing: apply 0432 and retain 0399 grant authority';
  end if;
end $$;

-- Feed-level advertisement is returned even on an empty incremental poll. It
-- inherits the existing credential check; polling never admits or rotates tokens.
alter function atum.cloud_controller_assignments(uuid,text,bigint) rename to cloud_controller_assignments_pre_0442;
revoke all on function atum.cloud_controller_assignments_pre_0442(uuid,text,bigint)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
create or replace function atum.cloud_controller_assignments(
  p_controller uuid,p_credential_digest text,p_after bigint default null) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare result jsonb;
begin
  if p_after is not null and p_after<0 then raise exception 'matrix_invalid'; end if;
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest)
    then raise exception 'matrix_denied'; end if;
  select coalesce(jsonb_agg(item order by change_id),'[]'::jsonb) into result from (
    select e.change_id,jsonb_strip_nulls(jsonb_build_object(
      'changeId',e.change_id,'executorId',e.executor,'enrollmentId',e.id,
      'kind',e.kind,'ownerPrincipal',e.owner,'_ownerIssuer',coalesce(b.issuer,m.issuer),
      '_ownerMasUser',coalesce(b.subject,oi.subject),'agentPrincipal',e.agent,
      'agentUserId',m.matrix_user,'deviceId',x.device,'enrollmentState',e.state,
      'trust',e.trust,'disclosureVersion',e.disclosure_version,
      'ownerDevice',e.owner_device,'conversationBootstrap',
        case when lifecycle.request is not null and lifecycle.room_id is null then true end,
      'ownerTimeZone',(select z.zone from atum_private.owner_time_zones z where z.owner=e.owner),
      'ownerLocation',(select case when l.enabled and coalesce(l.city,l.region,l.country) is not null
          then jsonb_strip_nulls(jsonb_build_object('city',l.city,'region',l.region,'country',l.country))
        end from atum_private.owner_locations l where l.owner=e.owner),
      'ownerLanguage',(select g.language from atum_private.owner_languages g where g.owner=e.owner),
      'handoffUntil',case when e.handoff_until is null then null
        else floor(extract(epoch from e.handoff_until)*1000) end)) item
    from atum_private.cloud_enrollments e join atum.matrix_executors x on x.id=e.executor
      left join atum.matrix_agents m on m.principal=e.agent and m.owner=e.owner
      left join atum_private.cloud_owner_reader_bindings b on b.enrollment=e.id
      left join atum.principal_identities oi on oi.principal=e.owner and oi.issuer=m.issuer
      left join atum_private.mobile_agent_lifecycle_requests lifecycle on lifecycle.enrollment=e.id
    where e.controller=p_controller and (p_after is null or e.change_id>p_after)
      and (e.state<>'revoked' or e.updated_at>clock_timestamp()-interval '24 hours')
    order by e.change_id limit 100
  ) rows;
  return jsonb_build_object('assignments',result,
    'cursor','c'||coalesce((result->-1->>'changeId')::bigint,p_after,0),'pollAfterMs',5000,'companyAgentNative',jsonb_build_object('version',1));
end $$;
grant execute on function atum.cloud_controller_assignments(uuid,text,bigint) to service_role;
revoke all on function atum.cloud_controller_assignments(uuid,text,bigint) from public,anon,authenticated;

create table atum_private.company_agent_audiences(
  scope_key text primary key check(length(scope_key) between 1 and 512),
  scope_kind text not null check(scope_kind in ('company_channel','company_private_cos')),
  company uuid not null,
  agent uuid not null references atum.principals(id),
  channel uuid,
  membership_incarnation uuid,
  room text not null check(room ~ '^![!-9;-~]{1,255}:[!-~]{1,255}$'),
  audience_partition uuid not null unique default gen_random_uuid(),
  disclosure_epoch bigint not null default 1 check(disclosure_epoch between 1 and 9007199254740991),
  home uuid not null unique default gen_random_uuid(),
  created_at timestamptz not null default clock_timestamp(),
  check((scope_kind='company_channel' and channel is not null and membership_incarnation is null)
    or (scope_kind='company_private_cos' and channel is null and membership_incarnation is not null)),
  unique(company,agent,channel),
  unique(company,agent,membership_incarnation),
  foreign key(company,channel) references atum_private.company_channels(company,id),
  foreign key(membership_incarnation) references atum_private.company_private_cos_pairs(membership_incarnation)
);

create table atum_private.company_agent_homes(
  home uuid primary key references atum_private.company_agent_audiences(home),
  company uuid not null,
  agent uuid not null references atum.principals(id),
  audience_partition uuid not null unique,
  disclosure_epoch bigint not null check(disclosure_epoch between 1 and 9007199254740991),
  generation bigint not null default 0 check(generation between 0 and 9007199254740991),
  manifest_key text,
  manifest_sha256 text,
  size_bytes bigint,
  image_digest text,
  config_digest text,
  quiesced boolean,
  parent_generation bigint,
  committed_at timestamptz,
  check((generation=0 and manifest_key is null and manifest_sha256 is null and size_bytes is null
      and image_digest is null and config_digest is null and quiesced is null
      and parent_generation is null and committed_at is null)
    or (generation>0 and length(manifest_key) between 1 and 512
      and manifest_sha256 ~ '^[a-f0-9]{64}$' and size_bytes between 0 and 2147483648
      and image_digest ~ '^sha256:[a-f0-9]{64}$' and config_digest ~ '^sha256:[a-f0-9]{64}$'
      and quiesced is not null and parent_generation=generation-1 and committed_at is not null)),
  foreign key(audience_partition) references atum_private.company_agent_audiences(audience_partition)
);

create table atum_private.company_agent_home_leases(
  home uuid primary key references atum_private.company_agent_homes(home),
  holder uuid not null,
  token text not null check(token ~ '^[A-Za-z0-9_-]{43}$'),
  epoch bigint not null check(epoch between 1 and 9007199254740991),
  state text not null check(state in ('held','released')),
  expires_at timestamptz not null,
  acquired_from_epoch bigint,
  acquired_from_generation bigint,
  acquired_from_sha256 text,
  updated_at timestamptz not null default clock_timestamp(),
  check((acquired_from_epoch is null and acquired_from_generation is null and acquired_from_sha256 is null)
    or (acquired_from_epoch between 1 and 9007199254740991
      and acquired_from_generation between 1 and 9007199254740991
      and acquired_from_sha256 ~ '^[a-f0-9]{64}$'))
);

create table atum_private.company_agent_native_tasks(
  task uuid primary key references atum_private.company_ai_runs(task),
  invocation uuid not null unique references atum.matrix_invocations(fence),
  executor uuid not null references atum.matrix_executors(id),
  profile text not null check(profile in ('atum.company-ai/2','atum.company-private-cos/2')),
  home uuid not null references atum_private.company_agent_homes(home),
  thread_root text not null check(thread_root ~ '^\$[!-~]+$' and length(thread_root)<=512),
  native_session uuid not null default gen_random_uuid(),
  session_committed boolean not null default false,
  committed_home jsonb,
  conversation_epoch bigint not null default 1 check(conversation_epoch between 1 and 9007199254740991),
  profile_digest text not null check(profile_digest ~ '^[a-f0-9]{64}$'),
  model_token text not null default translate(rtrim(encode(extensions.gen_random_bytes(32),'base64'),'='),'+/','-_'),
  lease_holder uuid not null,
  lease_token text not null,
  lease_epoch bigint not null,
  created_at timestamptz not null default clock_timestamp()
);

create table atum_private.company_agent_home_requests(
  request uuid primary key,
  home uuid not null references atum_private.company_agent_homes(home),
  task uuid not null,
  controller uuid not null,
  executor uuid not null,
  operation text not null check(operation in ('commit','renew')),
  input_digest text not null check(input_digest ~ '^[a-f0-9]{64}$'),
  result jsonb not null,
  created_at timestamptz not null default clock_timestamp()
);

alter table atum_private.company_agent_audiences enable row level security;
alter table atum_private.company_agent_homes enable row level security;
alter table atum_private.company_agent_home_leases enable row level security;
alter table atum_private.company_agent_native_tasks enable row level security;
alter table atum_private.company_agent_home_requests enable row level security;
revoke all on atum_private.company_agent_audiences,atum_private.company_agent_homes,
  atum_private.company_agent_home_leases,atum_private.company_agent_native_tasks,
  atum_private.company_agent_home_requests
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

create function atum_private.company_agent_token() returns text
language sql volatile security definer set search_path=pg_catalog,pg_temp as $$
  select translate(rtrim(encode(extensions.gen_random_bytes(32),'base64'),'='),'+/','-_')
$$;

create function atum_private.company_agent_home_projection(
  p_home atum_private.company_agent_homes,
  p_lease atum_private.company_agent_home_leases
) returns jsonb language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object(
    'schemaVersion',1,
    'home',jsonb_build_object('companyId',p_home.company,'agentPrincipal',p_home.agent,
      'audiencePartitionId',p_home.audience_partition,'homeId',p_home.home,
      'disclosureEpoch',p_home.disclosure_epoch,'generation',p_home.generation),
    'pointer',case when p_home.generation=0 then jsonb_build_object('schemaVersion',1,'state','empty',
      'home',jsonb_build_object('companyId',p_home.company,'agentPrincipal',p_home.agent,
        'audiencePartitionId',p_home.audience_partition,'homeId',p_home.home,
        'disclosureEpoch',p_home.disclosure_epoch,'generation',0),'manifest',null)
      else jsonb_build_object('schemaVersion',1,'state','committed',
        'home',jsonb_build_object('companyId',p_home.company,'agentPrincipal',p_home.agent,
          'audiencePartitionId',p_home.audience_partition,'homeId',p_home.home,
          'disclosureEpoch',p_home.disclosure_epoch,'generation',p_home.generation),
        'manifest',jsonb_build_object('key',p_home.manifest_key,'sha256',p_home.manifest_sha256,
          'committedAtMs',floor(extract(epoch from p_home.committed_at)*1000)::bigint,
          'sizeBytes',p_home.size_bytes,'imageDigest',p_home.image_digest,
          'configDigest',p_home.config_digest,'quiesced',p_home.quiesced,
          'parentGeneration',p_home.parent_generation)) end,
    'lease',jsonb_build_object('homeId',p_lease.home,'holderId',p_lease.holder,
      'leaseToken',p_lease.token,'leaseGeneration',p_lease.epoch,
      'expiresAtMs',floor(extract(epoch from p_lease.expires_at)*1000)::bigint),
    'authority',jsonb_build_object('epoch',p_lease.epoch,'holderId',p_lease.holder,'state',p_lease.state,
      'acquiredFrom',case when p_lease.acquired_from_epoch is null then null else jsonb_build_object(
        'epoch',p_lease.acquired_from_epoch,'generation',p_lease.acquired_from_generation,
        'manifestSha256',p_lease.acquired_from_sha256) end))
$$;

create function atum.company_agent_native_dispatch(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_task uuid,p_holder uuid
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.company_ai_runs;g atum_private.cloud_model_grants;
  a atum_private.company_agent_audiences;h atum_private.company_agent_homes;
  l atum_private.company_agent_home_leases;n atum_private.company_agent_native_tasks;
  room_value text;scope_value text;profile_value text;profile_digest_value text;token_value text;from_epoch bigint;
  from_generation bigint;from_sha text;now_value timestamptz:=clock_timestamp();
begin
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest) then
    raise exception 'matrix_denied' using errcode='42501';end if;
  select * into r from atum_private.company_ai_runs where task=p_task and private_executor is not distinct from
    case when scope_kind='company_private_cos' then p_executor else private_executor end for update;
  if not found or r.state<>'dispatched' then raise exception 'matrix_denied' using errcode='42501';end if;
  select * into g from atum_private.cloud_model_grants where company_task=p_task and controller=p_controller
    and executor=p_executor and funding='company_wallet' and stopped_at is null and expires_at>now_value for share;
  if not found or g.invocation<>r.invocation_fence or p_holder is null
    or atum_private.cloud_model_grant_check_pre_0442(g.token_digest,p_controller,p_credential_digest)->>'state' is distinct from 'active' then raise exception 'matrix_denied' using errcode='42501';end if;
  if r.scope_kind='company_channel' then
    select room into room_value from atum_private.company_channel_rooms
      where company=r.company and channel=r.channel and room is not null
        and reconciled_channel_state='active';
    if room_value is null then raise exception 'matrix_unavailable' using errcode='PT503';end if;
    scope_value:='channel:'||r.company::text||':'||r.agent::text||':'||r.channel::text;
    profile_value:='atum.company-ai/2';
    insert into atum_private.company_agent_audiences(scope_key,scope_kind,company,agent,channel,room)
      values(scope_value,'company_channel',r.company,r.agent,r.channel,room_value)
      on conflict(scope_key) do update set room=excluded.room returning * into a;
  elsif r.scope_kind='company_private_cos' then
    room_value:=r.private_room;
    scope_value:='private:'||r.company::text||':'||r.agent::text||':'||r.membership_incarnation::text;
    profile_value:='atum.company-private-cos/2';
    insert into atum_private.company_agent_audiences(scope_key,scope_kind,company,agent,membership_incarnation,room,home)
      values(scope_value,'company_private_cos',r.company,r.agent,r.membership_incarnation,room_value,
        (select home from atum_private.company_private_cos_bindings where membership_incarnation=r.membership_incarnation))
      on conflict(scope_key) do update set room=excluded.room returning * into a;
  else raise exception 'matrix_denied' using errcode='42501';end if;
  if a.home is null then raise exception 'matrix_unavailable' using errcode='PT503';end if;
  insert into atum_private.company_agent_homes(home,company,agent,audience_partition,disclosure_epoch)
    values(a.home,a.company,a.agent,a.audience_partition,a.disclosure_epoch)
    on conflict(home) do nothing;
  select * into h from atum_private.company_agent_homes where home=a.home for update;
  profile_digest_value:=encode(extensions.digest(jsonb_build_array(profile_value,'peer','conversation_epoch',
    g.model_alias,g.model_choice,g.model_effort,g.model_policy_digest,g.model_context_tokens,g.model_output_tokens)::text,'sha256'),'hex');
  if exists(select 1 from atum_private.company_agent_native_tasks
    where home=h.home and thread_root=r.thread_root and profile_digest<>profile_digest_value) then
    raise exception 'company_agent_native_conflict' using errcode='PT409';end if;
  select * into l from atum_private.company_agent_home_leases where home=h.home for update;
  now_value:=clock_timestamp();
  if found and l.state='held' and l.expires_at>now_value and l.holder<>p_holder then
    raise exception 'company_agent_home_busy' using errcode='PT409';end if;
  if not found then
    token_value:=atum_private.company_agent_token();
    insert into atum_private.company_agent_home_leases(home,holder,token,epoch,state,expires_at)
      values(h.home,p_holder,token_value,1,'held',now_value+interval '2 minutes') returning * into l;
  elsif l.state='held' and l.expires_at>now_value and l.holder=p_holder then
    update atum_private.company_agent_home_leases set expires_at=now_value+interval '2 minutes',updated_at=now_value
      where home=h.home returning * into l;
  else
    from_epoch:=case when l.state='released' then l.epoch else null end;
    from_generation:=case when l.state='released' then h.generation else null end;
    from_sha:=case when l.state='released' then h.manifest_sha256 else null end;
    token_value:=atum_private.company_agent_token();
    update atum_private.company_agent_home_leases set holder=p_holder,token=token_value,epoch=epoch+1,
      state='held',expires_at=now_value+interval '2 minutes',acquired_from_epoch=from_epoch,
      acquired_from_generation=from_generation,acquired_from_sha256=from_sha,updated_at=now_value
      where home=h.home returning * into l;
  end if;
  insert into atum_private.company_agent_native_tasks(task,invocation,executor,profile,home,thread_root,profile_digest,
      native_session,lease_holder,lease_token,lease_epoch)
    values(r.task,r.invocation_fence,p_executor,profile_value,h.home,r.thread_root,
      profile_digest_value,
      coalesce((select native_session from atum_private.company_agent_native_tasks
        where home=h.home and thread_root=r.thread_root order by created_at desc limit 1),gen_random_uuid()),
      l.holder,l.token,l.epoch)
    on conflict(task) do update set executor=excluded.executor,
      session_committed=case when company_agent_native_tasks.lease_epoch=excluded.lease_epoch
        then company_agent_native_tasks.session_committed else false end,
      committed_home=case when company_agent_native_tasks.lease_epoch=excluded.lease_epoch
        then company_agent_native_tasks.committed_home else null end,
      lease_holder=excluded.lease_holder,
      lease_token=excluded.lease_token,lease_epoch=excluded.lease_epoch,
      model_token=case when company_agent_native_tasks.lease_epoch=excluded.lease_epoch
        then company_agent_native_tasks.model_token else excluded.model_token end
    returning * into n;
  if n.profile<>profile_value or n.profile_digest<>profile_digest_value or n.home<>h.home or n.thread_root<>r.thread_root then
    raise exception 'company_agent_native_conflict' using errcode='PT409';end if;
  update atum_private.cloud_model_grants set token_digest=encode(extensions.digest(n.model_token,'sha256'),'hex')
    where token_digest=g.token_digest;
  return jsonb_build_object('schemaVersion',2,'state','dispatched','profile',profile_value,
    'modelToken',n.model_token,'taskId',n.task,'invocationId',n.invocation,
    'grant',atum.cloud_model_grant_check(encode(extensions.digest(n.model_token,'sha256'),'hex'),p_controller,p_credential_digest),
    'binding',jsonb_build_object('schemaVersion',1,'profile','atum.company-agent/1',
      'owner',jsonb_build_object('kind','company','companyId',r.company),'agentPrincipal',r.agent,
      'executorId',p_executor,'assignmentEpoch',r.assignment_epoch,'authorityGeneration',r.authority_generation,
      'audience',case when r.scope_kind='company_channel' then jsonb_build_object('kind','channel',
        'companyId',r.company,'channelId',r.channel,'roomId',room_value,
        'audiencePartitionId',a.audience_partition,'disclosureEpoch',a.disclosure_epoch)
        else jsonb_build_object('kind','private_pair','companyId',r.company,'memberPrincipal',r.requester,
          'membershipIncarnation',r.membership_incarnation,'roomId',room_value,
          'audiencePartitionId',a.audience_partition,'disclosureEpoch',a.disclosure_epoch) end,
      'home',jsonb_build_object('companyId',r.company,'agentPrincipal',r.agent,
        'audiencePartitionId',a.audience_partition,'homeId',h.home,
        'disclosureEpoch',a.disclosure_epoch,'generation',h.generation),
      'capability',jsonb_build_object('profile','atum.company-agent/1','runtime','cloud_agent',
        'toolProfile','peer','promptSchemaSnapshot','conversation_epoch','deltaStreaming',false)),
    'lease',(atum_private.company_agent_home_projection(h,l))->'lease',
    'authority',(atum_private.company_agent_home_projection(h,l))->'authority',
    'pointer',(atum_private.company_agent_home_projection(h,l))->'pointer',
    'session',jsonb_build_object('homeId',h.home,'threadRootEventId',r.thread_root,
      'nativeSessionId',n.native_session,'conversationEpoch',n.conversation_epoch,'profileDigest',n.profile_digest),
    'sessionCommitted',n.session_committed);
end $$;

create function atum.company_agent_home(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare n atum_private.company_agent_native_tasks;h atum_private.company_agent_homes;
  l atum_private.company_agent_home_leases;g atum_private.cloud_model_grants;prior atum_private.company_agent_home_requests;
  op text;request_id uuid;input_digest text;generation_value bigint;expected_value bigint;
  now_value timestamptz:=clock_timestamp();result_value jsonb;
begin
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest) then
    raise exception 'matrix_denied' using errcode='42501';end if;
  if (atum_private.json_keys_exact(p_input,array['schemaVersion','operation','taskId','leaseToken'],
       array['requestId','leaseGeneration','expectedGeneration','generation','manifestKey','manifestSha256',
       'sizeBytes','imageDigest','configDigest','nativeSessionId','profileDigest','quiesced','intent'])
    and p_input->'schemaVersion'='1'::jsonb and atum_private.json_uuid(p_input->'taskId')
    and atum_private.json_text(p_input->'leaseToken','^[A-Za-z0-9_-]{43}$',43)
    and p_input->>'operation' in ('read','renew','commit')) is not true then
    raise exception 'matrix_invalid' using errcode='22023';end if;
  op:=p_input->>'operation';
  if op<>'read' and (atum_private.json_uuid(p_input->'requestId')
    and atum_private.json_int(p_input->'leaseGeneration',1,9007199254740991) is not null) is not true then
    raise exception 'matrix_invalid' using errcode='22023';end if;
  if op='commit' and (atum_private.json_int(p_input->'expectedGeneration',0,9007199254740990) is not null
    and atum_private.json_int(p_input->'generation',1,9007199254740991) is not null
    and atum_private.json_text(p_input->'manifestKey','^.+$',512)
    and atum_private.json_text(p_input->'manifestSha256','^[a-f0-9]{64}$',64)
    and atum_private.json_int(p_input->'sizeBytes',0,2147483648) is not null
    and atum_private.json_text(p_input->'imageDigest','^sha256:[a-f0-9]{64}$',71)
    and atum_private.json_text(p_input->'configDigest','^sha256:[a-f0-9]{64}$',71)
    and atum_private.json_uuid(p_input->'nativeSessionId')
    and atum_private.json_text(p_input->'profileDigest','^[a-f0-9]{64}$',64)
    and jsonb_typeof(p_input->'quiesced')='boolean'
    and p_input->>'intent' in ('update','checkpoint','release')) is not true then
    raise exception 'matrix_invalid' using errcode='22023';end if;
  select * into n from atum_private.company_agent_native_tasks
    where task=(p_input->>'taskId')::uuid and executor=p_executor;
  if not found then raise exception 'matrix_denied' using errcode='42501';end if;
  -- Historical evidence is authenticated by its original coordinates, not today's lease.
  if op<>'read' then
    request_id:=(p_input->>'requestId')::uuid;
    input_digest:=encode(extensions.digest(convert_to(p_input::text,'UTF8'),'sha256'),'hex');
    select * into prior from atum_private.company_agent_home_requests where request=request_id;
    if found then
      if prior.task<>n.task or prior.controller<>p_controller or prior.executor<>p_executor
        or prior.operation<>op or prior.input_digest<>input_digest then
        raise exception 'company_agent_home_request_conflict' using errcode='PT409';end if;
      return prior.result;
    end if;
  end if;
  perform 1 from atum_private.company_ai_runs where task=n.task and state='dispatched' for update;
  if not found then
    if exists(select 1 from atum_private.company_ai_runs where task=n.task and (state='stopped' or stopped_at is not null)) then
      raise exception 'company_agent_task_stopped' using errcode='42501';end if;
    raise exception 'company_agent_home_fenced' using errcode='42501';end if;
  select * into g from atum_private.cloud_model_grants where company_task=n.task and executor=p_executor
    and controller=p_controller;
  if not found or atum_private.cloud_model_grant_check_pre_0442(g.token_digest,p_controller,p_credential_digest)->>'state'
    is distinct from 'active' then raise exception 'company_agent_home_fenced' using errcode='42501';end if;
  select * into h from atum_private.company_agent_homes where home=n.home for update;
  select * into l from atum_private.company_agent_home_leases where home=n.home for update;
  now_value:=clock_timestamp();
  if l.holder is distinct from n.lease_holder or l.token is distinct from n.lease_token
    or l.epoch is distinct from n.lease_epoch then
    raise exception 'company_agent_home_fenced' using errcode='42501';end if;
  if op='read' then
    if p_input->>'leaseToken' is distinct from l.token or l.state<>'held' or l.expires_at<=now_value then
      raise exception 'company_agent_home_fenced' using errcode='42501';end if;
    return atum_private.company_agent_home_projection(h,l);
  end if;
  if p_input->>'leaseToken' is distinct from l.token or (p_input->>'leaseGeneration')::bigint is distinct from l.epoch then
    raise exception 'company_agent_home_fenced' using errcode='42501';end if;
  request_id:=(p_input->>'requestId')::uuid;
  input_digest:=encode(extensions.digest(convert_to(p_input::text,'UTF8'),'sha256'),'hex');
  select * into prior from atum_private.company_agent_home_requests where request=request_id;
  if found then
    if prior.home<>h.home or prior.task<>n.task or prior.controller<>p_controller
      or prior.executor<>p_executor or prior.operation<>op or prior.input_digest<>input_digest then
      raise exception 'company_agent_home_request_conflict' using errcode='PT409';end if;
    return prior.result;
  end if;
  if l.state<>'held' or l.expires_at<=now_value or p_input->>'leaseToken' is distinct from l.token
    or (p_input->>'leaseGeneration')::bigint<>l.epoch then
    raise exception 'company_agent_home_fenced' using errcode='42501';end if;
  if op='renew' then
    update atum_private.company_agent_home_leases set expires_at=now_value+interval '2 minutes',updated_at=now_value
      where home=h.home returning * into l;
  elsif op='commit' then
    expected_value:=(p_input->>'expectedGeneration')::bigint;
    generation_value:=(p_input->>'generation')::bigint;
    if expected_value<>h.generation or generation_value<>expected_value+1
      or p_input->>'manifestSha256' !~ '^[a-f0-9]{64}$'
      or length(p_input->>'manifestKey') not between 1 and 512
      or (p_input->>'sizeBytes')::bigint not between 0 and 2147483648
      or p_input->>'imageDigest' !~ '^sha256:[a-f0-9]{64}$'
      or p_input->>'configDigest' !~ '^sha256:[a-f0-9]{64}$'
      or p_input->>'nativeSessionId' !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
      or (h.generation>0 and (p_input->>'imageDigest'<>h.image_digest or p_input->>'configDigest'<>h.config_digest))
      or p_input->>'nativeSessionId'<>n.native_session::text
      or p_input->>'profileDigest'<>n.profile_digest
      or p_input->>'intent' not in ('update','checkpoint','release')
      or (p_input->>'intent'='release' and (p_input->>'quiesced')::boolean is not true) then
      raise exception 'company_agent_home_generation_conflict' using errcode='PT409';end if;
    update atum_private.company_agent_homes set generation=generation_value,
      manifest_key=p_input->>'manifestKey',manifest_sha256=p_input->>'manifestSha256',
      size_bytes=(p_input->>'sizeBytes')::bigint,image_digest=p_input->>'imageDigest',
      config_digest=p_input->>'configDigest',quiesced=(p_input->>'quiesced')::boolean,
      parent_generation=expected_value,committed_at=now_value where home=h.home returning * into h;
    update atum_private.company_agent_native_tasks set native_session=(p_input->>'nativeSessionId')::uuid,
      session_committed=true,committed_home=jsonb_build_object(
        'pointer',atum_private.company_agent_home_projection(h,l)->'pointer',
        'session',jsonb_build_object('nativeSessionId',n.native_session,'conversationEpoch',n.conversation_epoch,
          'profileDigest',n.profile_digest),'released',p_input->>'intent'='release')
      where task=n.task returning * into n;
    if p_input->>'intent'='release' then
      update atum_private.company_agent_home_leases set state='released',expires_at=now_value,updated_at=now_value
        where home=h.home returning * into l;
    end if;
  else raise exception 'matrix_invalid' using errcode='22023';end if;
  result_value:=atum_private.company_agent_home_projection(h,l);
  insert into atum_private.company_agent_home_requests(request,home,task,controller,executor,operation,input_digest,result)
    values(request_id,h.home,n.task,p_controller,p_executor,op,input_digest,result_value);
  return result_value;
end $$;

-- Preserve the complete existing live-check chain and only replace its final
-- projection when the task has explicitly entered the native authority seam.
alter function atum.cloud_model_grant_check(text,uuid,text) set schema atum_private;
alter function atum_private.cloud_model_grant_check(text,uuid,text) rename to cloud_model_grant_check_pre_0442;
revoke all on function atum_private.cloud_model_grant_check_pre_0442(text,uuid,text)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
create function atum.cloud_model_grant_check(
  p_token_digest text,p_controller uuid,p_credential_digest text
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare admitted jsonb;g atum_private.cloud_model_grants;f atum_private.company_funding_reservations;
  c atum.cloud_admission_reservations;
  n atum_private.company_agent_native_tasks;h atum_private.company_agent_homes;
  l atum_private.company_agent_home_leases;a atum_private.company_agent_audiences;
  started_ms bigint;expires_ms bigint;hard_ms bigint;
begin
  admitted:=atum_private.cloud_model_grant_check_pre_0442(p_token_digest,p_controller,p_credential_digest);
  if admitted->>'state'<>'active' or admitted->>'funding'<>'company_wallet' then return admitted;end if;
  select * into g from atum_private.cloud_model_grants where token_digest=p_token_digest and controller=p_controller;
  select * into n from atum_private.company_agent_native_tasks where task=g.company_task and executor=g.executor;
  if not found then return admitted;end if;
  select * into f from atum_private.company_funding_reservations where id=g.company_funding_reservation;
  select * into c from atum.cloud_admission_reservations where id=f.cloud_admission_reservation;
  select * into h from atum_private.company_agent_homes where home=n.home;
  select * into l from atum_private.company_agent_home_leases where home=n.home;
  select * into a from atum_private.company_agent_audiences where home=n.home;
  if l.state<>'held' or l.expires_at<=clock_timestamp() or h.home is null or a.home is null
    or l.holder is distinct from n.lease_holder or l.token is distinct from n.lease_token
    or l.epoch is distinct from n.lease_epoch then
    return jsonb_build_object('state','revoked');end if;
  started_ms:=floor(extract(epoch from f.created_at)*1000)::bigint;
  expires_ms:=floor(extract(epoch from least(c.expires_at,l.expires_at,g.expires_at,f.created_at+f.compute_seconds*interval '1 second'))*1000)::bigint;
  hard_ms:=least(expires_ms,started_ms+7200000)-5000;
  if hard_ms<=started_ms then return jsonb_build_object('state','revoked');end if;
  return jsonb_build_object('schemaVersion',2,'state','active','grantProfile',n.profile,
    'owner',admitted->'owner','payer',admitted->'payer','agentPrincipal',g.agent,'executorId',g.executor,
    'taskId',g.company_task,'invocationId',g.invocation,
    'audience',case when a.scope_kind='company_channel' then jsonb_build_object('kind','channel',
      'companyId',a.company,'channelId',a.channel,'roomId',a.room,
      'audiencePartitionId',a.audience_partition,'disclosureEpoch',a.disclosure_epoch)
      else jsonb_build_object('kind','private_pair','companyId',a.company,
        'memberPrincipal',(select requester from atum_private.company_ai_runs where task=g.company_task),
        'membershipIncarnation',a.membership_incarnation,'roomId',a.room,
        'audiencePartitionId',a.audience_partition,'disclosureEpoch',a.disclosure_epoch) end,
    'lease',jsonb_build_object('homeId',l.home,'holderId',l.holder,'leaseToken',l.token,
      'leaseGeneration',l.epoch,'expiresAtMs',floor(extract(epoch from l.expires_at)*1000)::bigint),
    'reservationId',admitted->'reservationId','funding','company_wallet',
    'slice',jsonb_build_object('fundingReservationId',f.id,
      'cloudAdmissionReservationId',(admitted->>'reservationId')::uuid,'payer',admitted->'payer',
      'ceilingMicroProtons',f.ceiling,'computeSeconds',f.compute_seconds,
      'startedAtMs',started_ms,'hardDeadlineMs',hard_ms,'expiresAtMs',expires_ms,
      'settlementMarginMs',5000,'maxRequests',1000,'maxConcurrent',8),
    'alias',admitted->>'alias','model',admitted->>'model','effort',admitted->>'effort',
    'policyDigest',admitted->>'policyDigest','contextBudget',(admitted->>'contextBudget')::bigint,
    'outputBudget',(admitted->>'outputBudget')::bigint,
    'maxTurnMicroProtons',(admitted->>'maxTurnMicroProtons')::bigint,'toolProfile','peer');
end $$;

alter function atum.matrix_store_cloud_model_binding(text,uuid,text) rename to matrix_store_cloud_model_binding_pre_0442;
revoke all on function atum.matrix_store_cloud_model_binding_pre_0442(text,uuid,text)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
create function atum.matrix_store_cloud_model_binding(
  p_token_digest text,p_controller uuid,p_credential_digest text
) returns jsonb language plpgsql security definer set search_path='' as $$
declare admitted jsonb;result jsonb;
begin
  begin admitted:=atum.cloud_model_grant_check(p_token_digest,p_controller,p_credential_digest);
  exception when sqlstate 'P0001' then
    if sqlerrm='matrix_denied' then raise exception 'matrix_denied' using errcode='42501';end if;raise;end;
  if admitted->>'state' is distinct from 'active' then raise exception 'matrix_denied' using errcode='42501';end if;
  if admitted->>'funding'='company_wallet' and admitted->>'grantProfile' in
      ('atum.company-ai/1','atum.company-private-cos/1','atum.company-ai/2','atum.company-private-cos/2') then
    return jsonb_build_object('kind','company_wallet');end if;
  select jsonb_build_object('owner',g.owner,'assistantId',s.id,'executorId',g.executor,'conversationId',i.room) into result
    from atum_private.cloud_model_grants g join atum.matrix_invocations i on i.fence=g.invocation
    join atum.assistants s on s.principal=g.agent and s.owner_principal=g.owner and s.status='active'
    where g.token_digest=p_token_digest and g.controller=p_controller and g.owner=(admitted->>'owner')::uuid;
  if result is null then raise exception 'matrix_denied' using errcode='42501';end if;return result;
end $$;

revoke all on function atum.company_agent_native_dispatch(uuid,text,uuid,uuid,uuid),
  atum.company_agent_home(uuid,text,uuid,jsonb),
  atum.cloud_model_grant_check(text,uuid,text),
  atum.matrix_store_cloud_model_binding(text,uuid,text)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.company_agent_native_dispatch(uuid,text,uuid,uuid,uuid),
  atum.company_agent_home(uuid,text,uuid,jsonb) to service_role;
grant execute on function atum.cloud_model_grant_check(text,uuid,text),
  atum.matrix_store_cloud_model_binding(text,uuid,text) to ledger_service;

revoke all on function atum_private.company_agent_token(),
  atum_private.company_agent_home_projection(atum_private.company_agent_homes,atum_private.company_agent_home_leases)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;


-- Extend the existing outbox records: the settlement transaction retains the exact
-- task's released native pointer/session even when the audience later advances.
alter table atum_private.company_ai_outbox_commits add column native_home jsonb;
alter table atum_private.agent_home_tombstones add column native_witness jsonb;
create function atum_private.company_agent_completion_home(p_task uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare n atum_private.company_agent_native_tasks;
begin
  select * into n from atum_private.company_agent_native_tasks where task=p_task;
  if not found then return null;end if;
  if not n.session_committed or n.committed_home->'released' is distinct from 'true'::jsonb
    or atum_private.company_ai_scope_current(p_task) is null then
    raise exception 'company_agent_home_fenced' using errcode='42501';end if;
  return n.committed_home;
end $$;
revoke all on function atum_private.company_agent_completion_home(uuid)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

-- Preserve the predecessor for guarded down; refuse unexpected seam drift.
do $patch$
declare
  wrapped boolean:=to_regprocedure('atum_private.company_private_cos_controller_pre_0404(uuid,text,uuid,text,jsonb)') is not null;
  target_name text; body text;
begin
  target_name:=case when wrapped then 'atum_private.company_private_cos_controller_pre_0404' else 'atum.company_private_cos_controller' end;
  body:=pg_get_functiondef((target_name||'(uuid,text,uuid,text,jsonb)')::regprocedure);
  if position($old$outbox_value jsonb;scope_value jsonb;$old$ in body)=0 then raise exception '0442 predecessor drift: atum.company_private_cos_controller seam';end if;
  body:=replace(body,$old$outbox_value jsonb;scope_value jsonb;$old$,$new$native_home jsonb;outbox_value jsonb;scope_value jsonb;$new$);
  if position($old$'leaseToken','leaseGeneration','outbox'] end)$old$ in body)=0 then raise exception '0442 predecessor drift: atum.company_private_cos_controller seam';end if;
  body:=replace(body,$old$'leaseToken','leaseGeneration','outbox'] end)$old$,$new$'leaseToken','leaseGeneration','outbox'] end,array['computeSeconds'])$new$);
  if position($old$    if p_resource='commit' then
      if run_row.private_home_commit$old$ in body)=0 then raise exception '0442 predecessor drift: atum.company_private_cos_controller seam';end if;
  body:=replace(body,$old$    if p_resource='commit' then
      if run_row.private_home_commit$old$,$new$    native_home:=atum_private.company_agent_completion_home(run_row.task);
    if p_resource='commit' and native_home is not null then raise exception 'company_agent_native_conflict' using errcode='PT409';end if;
    if p_resource='commit' then
      if run_row.private_home_commit$new$);
  if position($old$if run_row.private_home_commit is null or jsonb_typeof(outbox_value)$old$ in body)=0 then raise exception '0442 predecessor drift: atum.company_private_cos_controller seam';end if;
  body:=replace(body,$old$if run_row.private_home_commit is null or jsonb_typeof(outbox_value)$old$,$new$if (run_row.private_home_commit is null and native_home is null) or jsonb_typeof(outbox_value)$new$);
  if position($old$        select * into home_row from atum_private.cloud_agent_home
          where agent_principal=run_row.agent for share;
        if home_row.agent_principal is null then raise exception 'matrix_denied';end if;$old$ in body)=0 then raise exception '0442 predecessor drift: atum.company_private_cos_controller seam';end if;
  body:=replace(body,$old$        select * into home_row from atum_private.cloud_agent_home
          where agent_principal=run_row.agent for share;
        if home_row.agent_principal is null then raise exception 'matrix_denied';end if;$old$,$new$        if native_home is null then
          select * into home_row from atum_private.cloud_agent_home where agent_principal=run_row.agent for share;
          if home_row.agent_principal is null then raise exception 'matrix_denied';end if;
        else
          if atum_private.json_int(p_input->'computeSeconds',0,86400) is null then raise exception 'matrix_invalid';end if;
          perform atum_private.company_private_cos_complete_0395(p_controller,p_executor,run_row.task,
            'answered',(p_input->>'computeSeconds')::integer);
          home_row.generation:=(native_home#>>'{pointer,home,generation}')::bigint;
        end if;$new$);
  if position($old$task,outbox,scope_digest,correction_revision,publish_transaction)
        values$old$ in body)=0 then raise exception '0442 predecessor drift: atum.company_private_cos_controller seam';end if;
  body:=replace(body,$old$task,outbox,scope_digest,correction_revision,publish_transaction)
        values$old$,$new$task,outbox,scope_digest,correction_revision,publish_transaction,native_home)
        values$new$);
  if position($old$run_row.correction_revision,transaction_id);$old$ in body)=0 then raise exception '0442 predecessor drift: atum.company_private_cos_controller seam';end if;
  body:=replace(body,$old$run_row.correction_revision,transaction_id);$old$,$new$run_row.correction_revision,transaction_id,native_home);$new$);
  if position($old$'homeId','expectedPlacementRevision','locations','homeDeleted'])$old$ in body)=0 then raise exception '0442 predecessor drift: atum.company_private_cos_controller seam';end if;
  body:=replace(body,$old$'homeId','expectedPlacementRevision','locations','homeDeleted'])$old$,$new$'homeId','expectedPlacementRevision','locations','homeDeleted'],array['nativeWitness'])$new$);
  if position($old$'locations',p_input->'locations'));$old$ in body)=0 then raise exception '0442 predecessor drift: atum.company_private_cos_controller seam';end if;
  body:=replace(body,$old$'locations',p_input->'locations'));$old$,$new$'locations',p_input->'locations') || case when p_input ? 'nativeWitness' then jsonb_build_object('nativeWitness',p_input->'nativeWitness') else '{}'::jsonb end);$new$);
  if position($old$'homeId',j.home,'eraseEpoch',result_value->'eraseEpoch','status',result_value->'status');$old$ in body)=0 then raise exception '0442 predecessor drift: atum.company_private_cos_controller seam';end if;
  body:=replace(body,$old$'homeId',j.home,'eraseEpoch',result_value->'eraseEpoch','status',result_value->'status');$old$,$new$'homeId',j.home,'eraseEpoch',result_value->'eraseEpoch','status',result_value->'status',
      'nativeInventory',result_value->'nativeInventory');$new$);
  execute format('alter function %s(uuid,text,uuid,text,jsonb) rename to company_private_cos_controller_pre_0442',target_name);
  execute format('revoke all on function %I.company_private_cos_controller_pre_0442(uuid,text,uuid,text,jsonb) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress',
    case when wrapped then 'atum_private' else 'atum' end);
  body:=replace(body,$old$'homeCommitted',run_row.private_home_commit is not null,$old$,
    $new$'homeCommitted',(run_row.private_home_commit is not null or exists(select 1
      from atum_private.company_agent_native_tasks where task=run_row.task and session_committed)),$new$);
  execute body;
  if wrapped then
    revoke all on function atum_private.company_private_cos_controller_pre_0404(uuid,text,uuid,text,jsonb)
      from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
  end if;
end $patch$;

-- Preserve the predecessor for guarded down; refuse unexpected seam drift.
do $patch$
declare body text:=pg_get_functiondef('atum.company_ai_agent(uuid,text,uuid,jsonb)'::regprocedure);
begin
  if position($old$declare op text$old$ in body)=0 then raise exception '0442 predecessor drift: atum.company_ai_agent seam';end if;
  body:=replace(body,$old$declare op text$old$,$new$declare native_task atum_private.company_agent_native_tasks;native_home jsonb;op text$new$);
  -- Refuse native home writes before the predecessor's outbox retry shortcut too.
  if position($old$  if op in ('commit','abandon') then$old$ in body)=0 then raise exception '0442 predecessor drift: atum.company_ai_agent seam';end if;
  body:=replace(body,$old$  if op in ('commit','abandon') then$old$,$new$  if op='commit' then
    select * into native_task from atum_private.company_agent_native_tasks where task=r.task;
    if native_task.task is not null and p_input ? 'home' then
      raise exception 'company_agent_native_conflict' using errcode='PT409';end if;
  end if;
  if op in ('commit','abandon') then$new$);
  if position($old$    select * into h from atum_private.cloud_agent_home where agent_principal=a.agent for update;
    if coalesce(h.generation,0)<>(p_input->>'expectedGeneration')::bigint then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
    if p_input ? 'home' and$old$ in body)=0 then raise exception '0442 predecessor drift: atum.company_ai_agent seam';end if;
  body:=replace(body,$old$    select * into h from atum_private.cloud_agent_home where agent_principal=a.agent for update;
    if coalesce(h.generation,0)<>(p_input->>'expectedGeneration')::bigint then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
    if p_input ? 'home' and$old$,$new$    if native_task.task is null then
      select * into h from atum_private.cloud_agent_home where agent_principal=a.agent for update;
    else
      -- Only answers publish a released snapshot under current scope. Terminal
      -- status records the last task-committed native generation, or 0 if none;
      -- it neither requires release/scope nor grants any home-write authority.
      if p_input->>'outcome'='answered' then
        native_home:=atum_private.company_agent_completion_home(r.task);
      end if;
      h.generation:=coalesce((native_task.committed_home#>>'{pointer,home,generation}')::bigint,0);
    end if;
    if coalesce(h.generation,0)<>(p_input->>'expectedGeneration')::bigint then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
    if p_input ? 'home' and$new$);
  if position($old$insert into atum_private.company_ai_outbox_commits(task,outbox,scope_digest,correction_revision)
    values(r.task,ob.outbox_id,r.publication_scope_digest,r.correction_revision);$old$ in body)=0 then raise exception '0442 predecessor drift: atum.company_ai_agent seam';end if;
  body:=replace(body,$old$insert into atum_private.company_ai_outbox_commits(task,outbox,scope_digest,correction_revision)
    values(r.task,ob.outbox_id,r.publication_scope_digest,r.correction_revision);$old$,$new$insert into atum_private.company_ai_outbox_commits(task,outbox,scope_digest,correction_revision,native_home)
    values(r.task,ob.outbox_id,r.publication_scope_digest,r.correction_revision,native_home);$new$);
  alter function atum.company_ai_agent(uuid,text,uuid,jsonb) rename to company_ai_agent_pre_0442;
  revoke all on function atum.company_ai_agent_pre_0442(uuid,text,uuid,jsonb) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
  execute body;
end $patch$;

-- Retirement fences object-store credentials via the existing grant chain and
-- prevents native lease reuse. HomeStore must delete the entire partition,
-- including uncommitted digest candidates and every object version/local copy.
create function atum_private.company_agent_retire_0442() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if new.state in ('retired','purged') then
    update atum_private.company_agent_home_leases l set state='released',expires_at=clock_timestamp(),
      token=atum_private.company_agent_token(),epoch=epoch+1
      from atum_private.company_agent_audiences a
      where a.home=l.home and a.membership_incarnation=new.membership_incarnation;
  end if;
  return new;
end $$;
create trigger company_agent_retire_0442 after update of state on atum_private.company_private_cos_pairs
  for each row when (old.state is distinct from new.state) execute function atum_private.company_agent_retire_0442();
revoke all on function atum_private.company_agent_retire_0442()
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

alter function atum.agent_home_erase(uuid,uuid,jsonb) rename to agent_home_erase_pre_0442;
revoke all on function atum.agent_home_erase_pre_0442(uuid,uuid,jsonb)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
create function atum.agent_home_erase(p_owner uuid,p_agent uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum_private.company_agent_audiences; inventory jsonb; witness jsonb; result jsonb;
  member_id uuid; namespace_digest bytea; storage_agent uuid; storage_namespace jsonb;
begin
  select * into a from atum_private.company_agent_audiences
    where company=p_owner and agent=p_agent and home=(p_input->>'homeId')::uuid;
  if not found then return atum.agent_home_erase_pre_0442(p_owner,p_agent,p_input);end if;
  select member into member_id from atum_private.company_private_cos_pairs where membership_incarnation=a.membership_incarnation
    and state='retired' for update;
  if not found then raise exception 'matrix_denied' using errcode='42501';end if;
  perform 1 from atum_private.company_agent_homes where home=a.home for update;
  -- C2a companyAgentHomeNamespace(private): canonical JSON sorts these UUID
  -- keys in this order; SHA-256 first 16 bytes with UUID version 8 / RFC variant.
  namespace_digest:=extensions.digest('atum.company-agent-home/1:'||
    '{"agentPrincipal":'||to_json(a.agent::text)::text||',"company":'||to_json(a.company::text)::text||
    ',"homeId":'||to_json(a.home::text)::text||',"kind":"private","memberId":'||to_json(member_id::text)::text||
    ',"membershipIncarnation":'||to_json(a.membership_incarnation::text)::text||'}','sha256');
  namespace_digest:=set_byte(set_byte(namespace_digest,6,(get_byte(namespace_digest,6)&15)|128),
    8,(get_byte(namespace_digest,8)&63)|128);
  storage_agent:=encode(substring(namespace_digest from 1 for 16),'hex')::uuid;
  storage_namespace:=jsonb_build_object('owner',a.company,'agent',storage_agent,
    'objectPrefix','v1/'||a.company::text||'/'||storage_agent::text||'/',
    'cachePath',jsonb_build_array('company-agent','homes',storage_agent,'home-cache'));
  select jsonb_build_object('audiencePartitionId',a.audience_partition,'homeId',a.home,
    'storageNamespace',storage_namespace,
    'scope','entire_partition_all_candidates_versions_and_local_copies',
    'commits',coalesce((select jsonb_agg(jsonb_build_object('requestId',request,
      'pointer',receipts.result->'pointer') order by request) from atum_private.company_agent_home_requests receipts
      where home=a.home and operation='commit'),'[]'::jsonb)) into inventory;
  inventory:=inventory||jsonb_build_object('inventorySha256',encode(extensions.digest(inventory::text,'sha256'),'hex'));
  witness:=p_input->'nativeWitness';
  if witness is null then return jsonb_build_object('status','pending_native','nativeInventory',inventory);end if;
  if (atum_private.json_keys_exact(witness,array['audiencePartitionId','inventorySha256','storageNamespace',
      'allCandidatesDeleted','allVersionsDeleted','localCopiesDeleted','legacyDeleted','candidates'])
    and witness->'audiencePartitionId'=inventory->'audiencePartitionId'
    and witness->'inventorySha256'=inventory->'inventorySha256'
    and witness->'storageNamespace'=inventory->'storageNamespace'
    and witness->'allCandidatesDeleted'='true'::jsonb and witness->'allVersionsDeleted'='true'::jsonb
    and witness->'localCopiesDeleted'='true'::jsonb and witness->'legacyDeleted'='true'::jsonb) is not true then
    raise exception 'matrix_invalid' using errcode='22023';end if;
  -- HomeStore supplies a complete partition listing, including uncommitted
  -- candidates and provider version IDs. SQL verifies coverage of every known
  -- commit; the trusted host attests deletion of the listing and local copies.
  if jsonb_typeof(witness->'candidates') is distinct from 'array' then
    raise exception 'matrix_invalid' using errcode='22023';end if;
  if jsonb_array_length(witness->'candidates')>10000 or exists(
    select 1 from jsonb_array_elements(witness->'candidates') candidate
    where (atum_private.json_keys_exact(candidate,array['manifestKey','manifestSha256','versionIds'])
      and atum_private.json_text(candidate->'manifestKey','^.+$',512)
      and atum_private.json_text(candidate->'manifestSha256','^[a-f0-9]{64}$',64)
      and jsonb_typeof(candidate->'versionIds')='array') is not true) then
    raise exception 'matrix_invalid' using errcode='22023';end if;
  if exists(select 1 from jsonb_array_elements(witness->'candidates') candidate
    where jsonb_array_length(candidate->'versionIds')>1000 or exists(
      select 1 from jsonb_array_elements(candidate->'versionIds') version_id
      where atum_private.json_text(version_id,'^.+$',512) is not true))
    or exists(select 1 from jsonb_array_elements(inventory->'commits') committed
      where not exists(select 1 from jsonb_array_elements(witness->'candidates') candidate
        where candidate->'manifestKey'=committed#>'{pointer,manifest,key}'
          and candidate->'manifestSha256'=committed#>'{pointer,manifest,sha256}')) then
    raise exception 'matrix_invalid' using errcode='22023';end if;
  result:=atum.agent_home_erase_pre_0442(p_owner,p_agent,p_input-'nativeWitness');
  update atum_private.agent_home_tombstones set native_witness=(witness-'candidates')||jsonb_build_object(
    'candidateCount',jsonb_array_length(witness->'candidates'),
    'candidateInventorySha256',encode(extensions.digest((witness->'candidates')::text,'sha256'),'hex')) where home_id=a.home;
  if result->>'status'='complete' then
    -- Financial outbox/scope/settlement tombstones survive; session and object references do not.
    update atum_private.company_ai_outbox_commits set native_home=null
      where task in (select task from atum_private.company_agent_native_tasks where home=a.home);
    update atum_private.company_private_cos_controller_receipts receipts set result=receipts.result-'nativeInventory'
      where resource='erase' and executor in (select executor from atum_private.company_private_cos_identity_jobs
        where membership_incarnation=a.membership_incarnation);
    delete from atum_private.company_agent_home_requests where home=a.home;
    delete from atum_private.company_agent_native_tasks where home=a.home;
    delete from atum_private.company_agent_home_leases where home=a.home;
    delete from atum_private.company_agent_homes where home=a.home;
    delete from atum_private.company_agent_audiences where home=a.home;
  end if;
  return result;
end $$;
grant execute on function atum.company_private_cos_controller(uuid,text,uuid,text,jsonb),
  atum.company_ai_agent(uuid,text,uuid,jsonb),atum.agent_home_erase(uuid,uuid,jsonb) to service_role;
revoke all on function atum.company_private_cos_controller(uuid,text,uuid,text,jsonb),
  atum.company_ai_agent(uuid,text,uuid,jsonb),atum.agent_home_erase(uuid,uuid,jsonb) from public,anon,authenticated;

notify pgrst,'reload schema';
commit;
