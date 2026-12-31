-- One explicit, short-lived, operator-approved encrypted owner DM. No user RPC,
-- no inferred provider rights, no changes to existing placement or send paths.
begin;
set local lock_timeout = '5s';

create table atum_private.personal_mac_turns (
  request_id uuid primary key,
  owner_id uuid not null,
  agent uuid not null,
  room text not null,
  event text not null,
  input_digest text not null check (input_digest ~ '^[0-9a-f]{64}$'),
  -- Deliberately independent of host, audience, lease, grant and invocation rotation.
  unique (agent,room,event),
  grant_id uuid not null unique default gen_random_uuid(),
  workspace_id uuid not null unique default gen_random_uuid(),
  document_id uuid not null unique default gen_random_uuid(),
  issued_at timestamptz not null default clock_timestamp(),
  expires_at timestamptz not null,
  stopped_at timestamptz,
  check (expires_at > issued_at and expires_at <= issued_at + interval '15 minutes'),
  -- Verified server selection, never the executor envelope. No bytes or secrets.
  approval jsonb not null,
  binding jsonb not null,
  launch text not null default 'not_started',
  document text not null default 'not_started',
  publish text not null default 'not_started',
  work_receipt jsonb,
  file_receipt jsonb,
  published_event text,
  check (array[launch,document,publish] <@ array['not_started','started','completed','failed_no_effect','unknown','refused']),
  check ((launch='completed')=(work_receipt is not null) and (document='not_started' or launch='completed')),
  check ((document='completed')=(file_receipt is not null) and (publish='not_started' or document='completed')),
  check ((publish='completed')=(published_event is not null))
);
alter table atum_private.personal_mac_turns enable row level security;
revoke all on atum_private.personal_mac_turns from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

-- Take the native owner/home locks, then lock the rows behind the predicates.
-- A renewed lease may advance its expiry, never change the bound token or term.
create function atum_private.personal_mac_authority(o uuid, a uuid, r text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare p atum_private.agent_home_placements; d uuid; e record; v jsonb;
begin
  perform pg_advisory_xact_lock(hashtextextended('atum.device-services:'||o::text,0));
  perform pg_advisory_xact_lock_shared(hashtextextended('atum.answering:'||a::text,0));
  perform pg_advisory_xact_lock(hashtextextended('atum.agent-home:'||a::text,277));
  perform 1 from atum_private.agent_home_cloud_only_settings where singleton and not enabled for share;
  if not found then raise exception 'personal_disabled'; end if;
  select * into strict p from atum_private.agent_home_placements where owner_principal=o and agent_principal=a
    and state='active' and location_kind='mac' and active_move_id is null for update;
  d:=p.location_device_service_id;
  perform 1 from atum.principals where id in (o,a) for share;
  perform 1 from atum.assistants where principal=a and owner_principal=o for share;
  perform 1 from atum.matrix_agents where owner=o and principal=a for update;
  perform 1 from atum_private.matrix_executor_leases where owner=o and agent=a for update;
  perform 1 from atum_private.cloud_lease_generations where agent=a for share;
  perform 1 from atum_private.work_consents where owner=o for share;
  perform 1 from atum_private.work_account_consents where owner=o for share;
  if not atum_private.agent_home_owned(o,a) or atum_private.work_multimac_company_host(d)
    or atum_private.company_rollout_principal_held(o)
    or exists(select from atum_private.company_agents where agent=a)
    or exists(select from atum_private.company_agent_rooms where room_id=r)
    or exists(select from atum_private.company_channel_rooms where room=r)
    or exists(select from atum_private.company_conversation_rooms where room=r)
    or exists(select from atum_private.company_project_rooms where room=r)
    or exists(select from atum_private.matrix_group_room_policies where room=r)
    or exists(select from atum_private.peer_bot_rooms where room=r)
    or exists(select from atum_private.agent_home_tombstones where home_id=p.home_id)
    then raise exception 'personal_denied'; end if;
  perform atum_private.work_floor_guard(d,'open',null,null);
  select * into strict e from atum_private.agent_home_current_executor(o,a)
    where location_kind='mac' and device_service=d;

  -- A Work grant is necessary but insufficient. Pin its concrete issuance,
  -- the owner's model selection and consent revisions, not just their presence.
  select jsonb_build_object(
    'placement',atum_private.agent_home_placement_json(p),
    'executor',x.id,'executorTerm',e.executor_term,'leaseId',e.lease_id,
    'matrixSession',atum_private.key_id(convert_to(x.session_id,'UTF8')),
    'leaseExpiresAtPlatform',floor(extract(epoch from e.lease_expires)*1000),
    'ownerUserId',u.matrix_user,'agentUserId',m.matrix_user,'keyId',k.key_id,
    'enrollmentEpoch',s.enrollment_epoch,'routeEpoch',w.route_epoch,
    'environmentId',h.environment_id,'environmentKeySha256',atum_private.work_phone_env_key_id(h.environment_key_pem),
    'selection',c.work_selection,'revision',c.revision,'grantGeneration',g.agent_generation,
    'grantStoredAt',extract(epoch from g.stored_at)::text,
    'accountConsent',(select revision from atum_private.work_account_consents where owner=o),
    'planConsent',(select revision from atum_private.work_consents where owner=o and provider=f.provider)
  ) into strict v
  from atum_private.device_services s
  join atum_private.human_matrix_users u on u.principal=o and u.matrix_user=s.matrix_user_id
  join atum.matrix_agents m on m.owner=o and m.principal=a and m.app_id is null
  join atum.matrix_executors x on x.id=e.executor and x.agent=a and x.owner=o and x.kind='local'
    and x.state='active' and x.session_id is not null and s.matrix_device_id=x.host_device
  join atum_private.agent_home_mac_executor_keys k on k.device_service_id=d and k.status='active'
    and k.key_id=s.identity_key_id and k.public_key=s.identity_key_spki
  join atum_private.work_routes w on w.device_service_id=d and w.enrollment_epoch=s.enrollment_epoch
  join atum_private.work_agent_state t on t.device_service_id=d and t.agent_principal=a
  join atum_private.work_grants g on g.device_service_id=d and g.agent_principal=a and g.route_epoch=w.route_epoch
  join atum_private.work_phone_hosts h on h.device_service_id=d and h.owner_principal=o
    and h.route_epoch=w.route_epoch and h.enrollment_epoch=s.enrollment_epoch
  join atum_private.work_device_liveness l on l.device_service_id=d
    and l.route_epoch=w.route_epoch and l.enrollment_epoch=s.enrollment_epoch
  join atum_private.matrix_model_choices c on c.owner=o and c.agent=a
  join atum_private.work_subscription_facts f on f.device_service_id=d and f.provider=c.work_selection->>'plan'
  where s.device_service_id=d and s.owner_principal=o and s.state='active' and s.platform='macos'
    and w.route_state='open' and w.grant_epoch=w.route_epoch and w.reopen_barrier_seq<=w.applied_seq
    and t.announced and not t.excluded and t.cutoff_seq<=w.applied_seq
    and g.agent_generation>=t.generation and g.agent_generation>t.closed_generation
    and (c.work_selection->>'deviceServiceId' is null or c.work_selection->>'deviceServiceId'=d::text)
    and atum_private.work_consent_covers(o,d,a,f.provider)
    and atum_private.work_subscription_status(d,f.provider)='connected'
    and l.tunnel_state='online' and l.last_heartbeat_at<=clock_timestamp()
    and l.last_heartbeat_at>clock_timestamp()-interval '90 seconds'
    and h.issued_at_ms<=extract(epoch from clock_timestamp())*1000
    and h.expires_at_ms>extract(epoch from clock_timestamp())*1000
    and g.minted_ms<=extract(epoch from clock_timestamp())*1000
    and g.expires_ms>extract(epoch from clock_timestamp())*1000
  for share;
  return v;
end $$;

-- Privileged test provisioning only, after independent E2EE intake, isolation,
-- process possession, explicit unattended selection and seal verification.
-- Claim + dispatch + original grant/receipt are one transaction. Never adopt
-- somebody else's prior dispatch, even after loss of a local receipt.
create function atum_private.personal_mac_bind(o uuid,a uuid,approval jsonb)
returns uuid language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v jsonb; args jsonb; claim jsonb; old atum_private.personal_mac_turns; id uuid; issued timestamptz;
  r text:=approval->>'roomId'; ev text:=approval->>'eventId';
begin
  v:=atum_private.personal_mac_authority(o,a,r);
  if atum_private.json_keys_exact(approval,array['source','ownerUserId','agentUserId','roomId','eventId',
      'senderDevice','audienceRevision','inputDigest','deviceServiceId','host','accountEpoch','connectionId',
      'provider','isolated','providerBindingSha256','selection','workPrincipal','launchFingerprint',
      'matrixSession','expiresAt']) is not true
    or atum_private.json_keys_exact(approval->'host',array['profile','capability','environmentId',
      'environmentKeySha256','processGeneration']) is not true
    or approval#>>'{host,profile}' is distinct from 'atum.personal-admission/1'
    or approval#>>'{host,capability}' is distinct from 'encrypted_owner_dm_document'
    or atum_private.json_int(approval#>'{host,processGeneration}',1,9007199254740991) is null
    or atum_private.json_int(approval->'accountEpoch',1,9007199254740991) is null
    or atum_private.json_int(approval->'audienceRevision',1,9007199254740991) is null
    or atum_private.json_int(approval->'expiresAt',1,9007199254740991) is null
    or atum_private.json_uuid(approval->'connectionId') is not true
    or coalesce(approval->>'providerBindingSha256','') !~ '^[0-9a-f]{64}$'
    or coalesce(approval->>'launchFingerprint','') !~ '^[0-9a-f]{64}$'
    or length(coalesce(approval->>'workPrincipal','')) not between 1 and 255
    or approval->>'matrixSession' is distinct from v->>'matrixSession'
    or approval->>'source' is distinct from 'encrypted_owner_dm'
    or approval->>'provider' is distinct from 'approved_personal_unattended'
    or approval->'isolated' is distinct from 'true'::jsonb
    or approval->>'ownerUserId' is distinct from v->>'ownerUserId'
    or approval->>'agentUserId' is distinct from v->>'agentUserId'
    or approval->>'deviceServiceId' is distinct from v#>>'{placement,location,deviceServiceId}'
    or approval#>>'{host,environmentId}' is distinct from v->>'environmentId'
    or approval#>>'{host,environmentKeySha256}' is distinct from v->>'environmentKeySha256'
    or approval->'selection' is distinct from v->'selection'
    then raise exception 'personal_denied'; end if;
  select * into old from atum_private.personal_mac_turns t where t.agent=a and t.room=r and t.event=ev for update;
  if found then
    if old.owner_id<>o or old.approval<>personal_mac_bind.approval or old.binding<>v-'leaseExpiresAtPlatform'
      or old.stopped_at is not null or old.expires_at<=clock_timestamp() then raise exception 'personal_conflict'; end if;
    return old.request_id;
  end if;
  if exists(select from atum.matrix_invocations where agent=a and room=r and event=ev)
    then raise exception 'personal_conflict'; end if;
  args:=jsonb_build_object('protocol',2,'admission','automatic','executorId',v->'executor',
    'leaseToken',v->'leaseId','roomId',r,'eventId',ev,'requestHash',approval->'inputDigest',
    'senderDevice',approval->'senderDevice');
  claim:=atum.matrix_invocation(o,args||'{"operation":"claim"}'::jsonb);
  id:=(claim->>'invocationId')::uuid;
  if claim->>'state' is distinct from 'claimed' or claim->>'agentPrincipal' is distinct from a::text
    then raise exception 'personal_denied'; end if;
  if atum.matrix_invocation(o,args||jsonb_build_object('operation','dispatch','invocationId',id))->>'state'
    is distinct from 'dispatched' then raise exception 'personal_denied'; end if;
  -- One clock read for both ends. A second read after the column default would
  -- put the 15-minute cap past the table's own lifetime check and fail the bind.
  issued:=clock_timestamp();
  insert into atum_private.personal_mac_turns(request_id,owner_id,agent,room,event,input_digest,issued_at,expires_at,approval,binding)
    values(id,o,a,r,ev,approval->>'inputDigest',issued,least(to_timestamp((approval->>'expiresAt')::bigint/1000.0),
      issued+interval '15 minutes'),approval,v-'leaseExpiresAtPlatform');
  return id;
end $$;

-- Two calls in one transaction. Read locked facts, verify the full signed
-- envelope in Shell, then recheck clocks and consume the command and phase.
create function atum_private.personal_mac_check(o uuid,id uuid,envelope jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare t atum_private.personal_mac_turns; a uuid; r text; v jsonb; m jsonb:=envelope->'meta';
  c jsonb:=envelope->'check'; phase text:=c->>'phase'; expected jsonb; status text; kind text;
  d uuid; i atum.matrix_invocations;
begin
  select agent,room into strict a,r from atum_private.personal_mac_turns where request_id=id and owner_id=o;
  v:=atum_private.personal_mac_authority(o,a,r);
  select * into strict t from atum_private.personal_mac_turns where request_id=id and owner_id=o for update;
  select * into strict i from atum.matrix_invocations where agent=a and owner=o and room=r and event=t.event
    and fence=id and executor=(v->>'executor')::uuid and lease_token=(v->>'leaseId')::uuid
    and admission='automatic' and request_hash=t.input_digest and sender_device=t.approval->>'senderDevice'
    and requeues=0 and group_mode is null and task_id is null
    and app_version is null and cloud_group_invocation is null
    and ((state='dispatched' and published_event is null and transaction_id is null)
      or (state='completed' and t.publish='completed' and published_event=t.published_event
        and transaction_id::text=t.file_receipt->>'transactionId')) for share;
  if t.binding<>v-'leaseExpiresAtPlatform' or t.stopped_at is not null or t.issued_at>clock_timestamp()
    or least(t.expires_at,i.expires_at)<=clock_timestamp() then raise exception 'personal_stale'; end if;
  d:=(v#>>'{placement,location,deviceServiceId}')::uuid;
  if envelope is null then
    return jsonb_build_object('authority',v,'approval',t.approval,
      'key',atum.agent_home_mac_executor_key(o,d,v->>'keyId'),
      'nowPlatform',floor(extract(epoch from clock_timestamp())*1000),
      'grant',jsonb_build_object('grantId',t.grant_id,'documentId',t.document_id,'workspaceId',t.workspace_id,
        'issuedAt',floor(extract(epoch from t.issued_at)*1000),'expiresAt',floor(extract(epoch from t.expires_at)*1000)),
      'launch',t.launch,'document',t.document,'publish',t.publish,
      'work',t.work_receipt,'file',t.file_receipt);
  end if;
  kind:=case phase when 'launch' then 'work_admission' when 'document' then 'device_effect'
    when 'publish' then 'matrix_publication' end;
  if kind is null or m->>'signer' is distinct from 'mac_executor' or m->>'signerKeyId' is distinct from v->>'keyId'
    or m->>'deviceServiceId' is distinct from d::text or envelope->'host' is distinct from t.approval->'host'
    or envelope#>>'{fence,operation,id}' is distinct from id::text
    or envelope#>>'{fence,operation,kind}' is distinct from 'invocation'
    or atum.agent_home_authority_admit(o,a,kind,envelope->'fence',m->>'signerKeyId',true)->>'outcome'
        is distinct from 'accepted' then raise exception 'personal_stale'; end if;

  expected:=jsonb_build_object('profile','atum.personal-admission/1','requestId',id,'phase',phase,'inputDigest',t.input_digest);
  if phase<>'launch' then
    if t.work_receipt is null or (phase='publish' and t.file_receipt is null) then raise exception 'personal_conflict'; end if;
    expected:=expected||(t.work_receipt-array['principal','fingerprint']);
  end if;
  if expected is distinct from c then raise exception 'personal_conflict'; end if;
  if atum_private.agent_home_replay_admit(d,v->>'keyId',m-array['requestId','signer','signerKeyId','deviceServiceId','signature'])
     is distinct from 'accepted' then raise exception 'personal_replay'; end if;
  -- Check the clock again after any wait on native replay uniqueness.
  v:=atum_private.personal_mac_authority(o,a,r);
  if t.binding<>v-'leaseExpiresAtPlatform' or least(t.expires_at,i.expires_at)<=clock_timestamp()
    or least((m->>'expiresAt')::bigint,(v->>'leaseExpiresAtPlatform')::bigint)<=extract(epoch from clock_timestamp())*1000
    then raise exception 'personal_stale'; end if;
  status:=case phase when 'launch' then t.launch when 'document' then t.document else t.publish end;
  if status<>'not_started' then return '{"outcome":"lookup"}'; end if;
  update atum_private.personal_mac_turns set
    launch=case when phase='launch' then 'started' else launch end,
    document=case when phase='document' then 'started' else document end,
    publish=case when phase='publish' then 'started' else publish end
    where request_id=id;
  return '{"outcome":"admit"}';
end $$;

-- Trusted read-back only. Never reopen a phase. Stop and reconciliation must
-- still work after loss of a host, lease or grant. Completion of launch includes
-- the exact approval, completion of document includes the durable outbox intent.
create function atum_private.personal_mac_record(id uuid,phase text,result text,evidence jsonb)
returns void language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare t atum_private.personal_mac_turns; prior text;
begin
  select * into strict t from atum_private.personal_mac_turns where request_id=id for update;
  if phase='stop' then
    update atum_private.personal_mac_turns set stopped_at=coalesce(stopped_at,clock_timestamp()) where request_id=id;
    return;
  end if;
  prior:=case phase when 'launch' then t.launch when 'document' then t.document when 'publish' then t.publish end;
  if prior is null or prior not in ('started','unknown') or result is null
    or result not in ('completed','unknown','failed_no_effect','refused')
    or (result='completed')<>(evidence is not null) then raise exception 'personal_conflict'; end if;
  if result='completed' and (case phase
    when 'launch' then atum_private.json_keys_exact(evidence,array['principal','fingerprint','threadId','runId','documentSha256'])
      and evidence->>'principal'=t.approval->>'workPrincipal'
      and evidence->>'fingerprint'=t.approval->>'launchFingerprint'
      and evidence->>'threadId' ~ '^[A-Za-z0-9:._-]{1,200}$' and evidence->>'runId' ~ '^[A-Za-z0-9:._-]{1,200}$'
      and evidence->>'documentSha256' ~ '^[0-9a-f]{64}$'
    when 'document' then atum_private.json_keys_exact(evidence,array['documentId','documentSha256','outboxId','payloadSha256','matrixSession','transactionId'])
      and evidence->>'documentId'=t.document_id::text and evidence->>'documentSha256'=t.work_receipt->>'documentSha256'
      and evidence->>'payloadSha256' ~ '^[0-9a-f]{64}$' and evidence->>'matrixSession'=t.approval->>'matrixSession'
      and length(evidence->>'outboxId') between 1 and 255 and atum_private.json_uuid(evidence->'transactionId')
    when 'publish' then atum_private.json_keys_exact(evidence,array['eventId','transactionId'])
      and evidence->>'transactionId'=t.file_receipt->>'transactionId' and length(evidence->>'eventId')<=1024 and evidence->>'eventId' ~ '^\$[!-~]+$'
  end) is not true then raise exception 'personal_conflict'; end if;
  case phase
    when 'launch' then update atum_private.personal_mac_turns set launch=result,work_receipt=evidence where request_id=id;
    when 'document' then update atum_private.personal_mac_turns set document=result,file_receipt=evidence where request_id=id;
    when 'publish' then
      update atum_private.personal_mac_turns set publish=result,published_event=evidence->>'eventId' where request_id=id;
      -- Read-back of an already sent event, never a second send. Do not
      -- overwrite a newer invocation or invent a fresh transaction ID.
      if result='completed' then
        update atum.matrix_invocations set state='completed',transaction_id=(evidence->>'transactionId')::uuid,
          published_event=evidence->>'eventId'
          where fence=id and agent=t.agent and owner=t.owner_id and room=t.room and event=t.event
            and state='dispatched' and transaction_id is null and published_event is null;
      end if;
  end case;
end $$;

revoke all on function atum_private.personal_mac_authority(uuid,uuid,text),
  atum_private.personal_mac_bind(uuid,uuid,jsonb),atum_private.personal_mac_check(uuid,uuid,jsonb),
  atum_private.personal_mac_record(uuid,text,text,jsonb)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum_private.personal_mac_check(uuid,uuid,jsonb) to service_role;
commit;
