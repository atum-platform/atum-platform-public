begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(57);
\ir ../../scripts/cloud-file-test-fixture.sql

create function pg_temp.err(p_sql text) returns text language plpgsql as $$
declare v_state text; v_msg text; v_detail text;
begin execute p_sql; return 'no error';
exception when others then
  get stacked diagnostics v_state=returned_sqlstate,v_msg=message_text,v_detail=pg_exception_detail;
  return v_state||':'||v_msg||coalesce(':'||nullif(v_detail,''),'');
end $$;

create function pg_temp.activity() returns jsonb language sql as $$
  select jsonb_build_object('lastOwnerEvent',jsonb_build_object('eventId','$sources-owner:test',
      'at',floor(extract(epoch from transaction_timestamp()-interval '12 minutes')*1000)::bigint),
    'lastDialogueAt',floor(extract(epoch from transaction_timestamp()-interval '11 minutes')*1000)::bigint,
    'busy',false,'pendingWork',false,'pendingApproval',false,'typing',false)
$$;

create function pg_temp.binding(p_revision bigint default 19) returns jsonb language sql as $$
  select jsonb_build_object('connectionRef','future:owner','scopeRef','future:scope',
    'descriptorRevision',7,'authorityRevision',p_revision)
$$;

create function pg_temp.admission(p_revision bigint default 19,p_digest text default repeat('a',64))
returns jsonb language sql as $$
  select jsonb_build_object('profile','atum.agent-sources/1','snapshotRevision',31,
    'snapshotDigest',p_digest,'sources',jsonb_build_array(jsonb_build_object(
      'descriptor',jsonb_build_object('id','plugin:future:source','kind','future.kind',
        'connectionRef','future:owner','optOutGate',null,'revision',7,'scopeRef','future:scope',
        'readCapabilities',jsonb_build_array(jsonb_build_object(
          'operationRef','future.read','backgroundSafe',true)),
        'scan',jsonb_build_object('operationRef','future.read','cursorSemantics','opaque-v1'),
        'provenanceTags',jsonb_build_array('future-derived'),'policyTags',jsonb_build_array('owner-only')),
      'binding',pg_temp.binding(p_revision))))
$$;

create function pg_temp.gates(p_google boolean,p_team_spaces boolean) returns jsonb language sql as $$
  select jsonb_build_object('google',p_google,'folders',true,'messages',true,'browser',true,
    'location',true,'team_spaces',p_team_spaces)
$$;

create function pg_temp.write_gates(p_expected bigint,p_google boolean,p_team_spaces boolean,p_request uuid,p_set boolean default false)
returns jsonb language sql as $$
  select atum.agent_source_gates_write(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
    jsonb_build_object('profile','atum.agent-source-gates/1','requestId',p_request,
      'expectedRevision',p_expected,'gates',pg_temp.gates(p_google,p_team_spaces)) ||
    -- 0427 intentionally makes v1 narrow-only; Settings re-enable uses explicit v2 set.
    case when p_set and to_regprocedure('atum.agent_source_gates_read_v2(uuid,uuid)') is not null
      then '{"profile":"atum.agent-source-gates/2","mode":"set"}'::jsonb else '{}'::jsonb end)
$$;

create function pg_temp.team_admission(p_gate_revision bigint,p_digest text) returns jsonb language sql as $$
  select jsonb_build_object('profile','atum.agent-sources/1','snapshotRevision',41,
    'snapshotDigest',p_digest,'sources',jsonb_build_array(jsonb_build_object(
      'descriptor',jsonb_build_object('id','atum_chats','kind','matrix.chats',
        'connectionRef','matrix:'||current_setting('f.owner'),'optOutGate','team_spaces','revision',1,
        'scopeRef','matrix-owner:'||current_setting('f.owner'),
        'readCapabilities',jsonb_build_array(jsonb_build_object(
          'operationRef','matrix.list_chats','backgroundSafe',true)),
        'scan',jsonb_build_object('operationRef','matrix.list_chats','cursorSemantics','opaque-v1'),
        'provenanceTags',jsonb_build_array('matrix-derived'),'policyTags',jsonb_build_array('owner-only')),
      'binding',jsonb_build_object('connectionRef','matrix:'||current_setting('f.owner'),
        'scopeRef','matrix-owner:'||current_setting('f.owner'),'descriptorRevision',1,
        'authorityRevision',atum_private.agent_source_gate_bound_revision(1,p_gate_revision)))))
$$;

create function pg_temp.empty_admission(p_digest text) returns jsonb language sql as $$
  select jsonb_build_object('profile','atum.agent-sources/1','snapshotRevision',42,
    'snapshotDigest',p_digest,'sources','[]'::jsonb)
$$;

create function pg_temp.scan(p_cursor text default 'opaque:future:new',p_revision bigint default 19,
  p_digest text default repeat('a',64),p_status text default 'ok') returns jsonb language sql as $$
  select jsonb_build_object('digest',repeat('f',64),'sourceSnapshotDigest',p_digest,
    'cursorDeltas',case when p_cursor is null then '{}'::jsonb
      else jsonb_build_object('plugin:future:source',p_cursor) end,
    'sources',jsonb_build_array(jsonb_build_object('sourceId','plugin:future:source',
      'binding',pg_temp.binding(p_revision),'status',p_status,'evidenceIds','[]'::jsonb,
      'provenanceTags',jsonb_build_array('future-derived'),'policyTags',jsonb_build_array('owner-only'))))
$$;

create function pg_temp.v2(p_input jsonb,p_admission jsonb default pg_temp.admission()) returns jsonb
language sql security definer as $$
  select atum.cloud_controller_agent_sweep_v2(
    '16100000-0000-4000-8000-000000000001',repeat('c',64),
    current_setting('f.executor')::uuid,p_input,p_admission,
    (atum.agent_source_gates_read(current_setting('f.owner')::uuid,
      current_setting('f.agent')::uuid)->>'revision')::bigint)
$$;
-- Exercise the same service-role boundary as Shell/controller RPCs. Only this
-- temporary test adapter changes identity; product functions remain untouched.
alter function pg_temp.v2(jsonb,jsonb) owner to service_role;


select atum.cloud_controller_invocation('16100000-0000-4000-8000-000000000001',jsonb_build_object(
  'operation','complete','executorId',current_setting('f.executor'),'protocol',3,'admission','automatic',
  'leaseToken',(select r->>'leaseToken' from fl),'roomId','!files:test','eventId','$files',
  'requestHash',repeat('a',64),'senderDevice','OWNER','invocationId',current_setting('f.invocation'),
  'outcome','answered','usage',jsonb_build_object('computeSeconds',1)));
update ledger.cloud_trial_grants set compute_total=10000 where owner=current_setting('f.owner')::uuid;
select set_config('s.assistant',(select id::text from atum.assistants
  where owner_principal=current_setting('f.owner')::uuid and principal=current_setting('f.agent')::uuid),true);
select set_config('s.owner_zone',(select name from pg_timezone_names
  where extract(hour from clock_timestamp() at time zone name)::integer between 10 and 18
  order by (name like 'Etc/%') desc,name limit 1),true);
select atum.owner_time_zone_report(current_setting('f.owner')::uuid,current_setting('s.owner_zone'));
select atum_private.canonical_room_record(current_setting('f.owner')::uuid,null,
  current_setting('f.agent')::uuid,'!sources:authority.test');
update atum_private.agent_sweep_policy set mode='all',managed_call_ceiling_micro_protons=100,
  google_call_ceiling_micro_protons=200;
select atum_private.agent_sweep_ensure_v11(current_setting('f.owner')::uuid,current_setting('s.assistant')::uuid);
select atum_private.agent_home_ensure(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid);
update atum_private.agent_sweep_state set next_due_at=clock_timestamp()-interval '1 second',
  source_cursors=jsonb_build_object('google_drive','opaque:drive:keep',
    'plugin:future:source','opaque:future:old'),
  source_cursor_bindings=jsonb_build_object('google_drive',jsonb_build_object(
    'connectionRef','google:test','scopeRef','google:test','descriptorRevision',3,'authorityRevision',4),
    'plugin:future:source',pg_temp.binding())
  where agent=current_setting('f.agent')::uuid;

select has_column('atum_private','agent_sweep_state','source_cursors',
  '0342 adds bounded cursor state to the existing sweep row');
select has_column('atum_private','agent_sweep_state','source_cursor_bindings',
  '0342 binds every stored cursor to current authority');
select has_column('atum_private','cloud_occurrences','sweep_admitted_sources',
  '0342 pins the admitted source snapshot on each v2 occurrence');
select has_column('atum_private','cloud_occurrences','sweep_source_snapshot_digest',
  '0342 pins the admitted source digest on each v2 occurrence');
select has_column('atum_private','cloud_occurrences','sweep_source_gate_revision',
  '0342 pins the live owner gate revision on each v2 occurrence');
select ok(has_function_privilege('service_role','atum.agent_source_authority_snapshot(uuid,uuid)','EXECUTE')
  and not has_function_privilege('authenticated','atum.agent_source_authority_snapshot(uuid,uuid)','EXECUTE')
  and has_function_privilege('service_role','atum.agent_source_gates_read(uuid,uuid)','EXECUTE')
  and has_function_privilege('service_role','atum.agent_source_gates_write(uuid,uuid,jsonb)','EXECUTE')
  and not has_function_privilege('authenticated','atum.agent_source_gates_write(uuid,uuid,jsonb)','EXECUTE')
  and has_function_privilege('service_role','atum.cloud_controller_agent_sweep_v2(uuid,text,uuid,jsonb,jsonb,bigint)','EXECUTE')
  and not has_function_privilege('anon','atum.cloud_controller_agent_sweep_v2(uuid,text,uuid,jsonb,jsonb,bigint)','EXECUTE'),
  'discovery and v2 execution stay service-only');
select ok(not has_function_privilege('service_role','atum_private.agent_sweep_cursor_patch(jsonb,jsonb)','EXECUTE')
  and not has_function_privilege('service_role','atum_private.agent_sweep_settle_v2(uuid,uuid,text,jsonb)','EXECUTE')
  and not has_table_privilege('service_role','atum_private.agent_source_gates','SELECT'),
  'generic cursor mutation and inner settlement remain private');

select ok(atum_private.agent_source_admission_snapshot_valid(pg_temp.admission()),
  'the open unknown-source admission shape is accepted');
select ok(not atum_private.agent_source_admission_snapshot_valid(
  jsonb_set(pg_temp.admission(),'{sources,0,descriptor,id}','"__proto__"'::jsonb,false)),
  'prototype-reserved source IDs are rejected');
select ok(not atum_private.agent_source_cursor_map_valid((select jsonb_object_agg('source:'||n,'c')
  from generate_series(1,65) n)),'a 65-entry cursor map is rejected explicitly');
select ok(not atum_private.agent_source_cursor_map_valid(jsonb_build_object('future',repeat('x',2049))),
  'a 2,049-byte cursor is rejected');
select ok(atum_private.agent_source_cursor_map_valid(jsonb_build_object(
  'plugin:future:source','opaque:future')),'an unknown well-formed source cursor is accepted');
select is(atum_private.agent_sweep_cursor_patch(
  '{"google_drive":"drive-old","plugin:old":"old"}'::jsonb,
  '{"plugin:future:source":"future-new"}'::jsonb)->>'plugin:old','old',
  'generic cursor patching preserves unmentioned unknown keys');
select is(atum_private.agent_sweep_cursor_patch(
  '{"google_drive":"drive-old"}'::jsonb,'{"plugin:future:source":"future-new"}'::jsonb)
  ->>'google_drive','drive-old','generic cursor patching preserves an independent Drive cursor');
select is((select array_agg(key order by key) from jsonb_object_keys(
  atum_private.agent_sweep_legacy_projection('{"google_mail":"mail","google_drive":"drive","plugin:x":"x"}'::jsonb)) key),
  array['atumChats','conversation','googleCalendar','googleMail','memory']::text[],
  'the legacy projection has exactly the frozen five keys');
select ok(not atum_private.agent_sweep_legacy_projection(
  '{"google_drive":"drive","plugin:x":"x"}'::jsonb) ? 'googleDrive',
  'Drive and unknown IDs never widen the legacy wire');

create temporary table authority as select atum.agent_source_authority_snapshot(
  current_setting('f.owner')::uuid,current_setting('f.agent')::uuid) r;
select is((select r->>'profile' from authority),'atum.agent-source-authorities/1',
  'private discovery returns its closed authority profile');
select is((select x->>'availability' from authority,lateral jsonb_array_elements(r->'authorities') x
  where x->>'resolver'='matrix_owner'),'available','the live owner Matrix grant is projected ON');
select is((select x->>'availability' from authority,lateral jsonb_array_elements(r->'authorities') x
  where x->>'resolver'='google_owner'),'not_configured','an absent Google grant stays explicit');
select is((select x->>'availability' from authority,lateral jsonb_array_elements(r->'authorities') x
  where x->>'resolver'='agent_home'),'available','the assigned active home is projected ON');
select is((select x->>'availability' from authority,lateral jsonb_array_elements(r->'authorities') x
  where x->>'resolver'='mac_home'),'not_configured','a cloud home does not invent Mac source reachability');
select ok((select r::text !~* 'refresh|ciphertext|token|secret' from authority),
  'the authority projection carries no credential material');
select is(pg_temp.err(format('select atum.agent_source_authority_snapshot(%L,%L)',
  gen_random_uuid(),current_setting('f.agent'))),'P0001:matrix_denied:not_eligible',
  'request-supplied ownership cannot discover another source set');
select is((select (snapshot->>'revision')||':'||(snapshot#>>'{gates,google}')||':'||
    (snapshot#>>'{gates,team_spaces}') from (select atum.agent_source_gates_read(
      current_setting('f.owner')::uuid,current_setting('f.agent')::uuid) snapshot) value),
  '0:true:true','source gates default ON without an enrollment row');
select set_config('s.gates_off',gen_random_uuid()::text,true);
create temporary table gates_off as select pg_temp.write_gates(0,false,false,current_setting('s.gates_off')::uuid) r;
select is((select (r->>'revision')||':'||(r#>>'{gates,google}')||':'||(r#>>'{gates,team_spaces}') from gates_off),
  '1:false:false','one owner CAS disables Google and Team Space sources together');
select is((select (snapshot->>'gateRevision')||':'||(snapshot#>>'{gates,google}')||':'||
    (snapshot#>>'{gates,team_spaces}') from (select atum.agent_source_authority_snapshot(
      current_setting('f.owner')::uuid,current_setting('f.agent')::uuid) snapshot) value),
  '1:false:false','private discovery reads the live server-visible gate snapshot');
select is(pg_temp.write_gates(0,false,false,current_setting('s.gates_off')::uuid)::text,
  (select r::text from gates_off),'the same gate request replays exactly');
select is((pg_temp.write_gates(0,true,true,gen_random_uuid())#>>'{current,revision}'),'1',
  'a stale expected revision returns the frozen conflict body with current state');
select set_config('s.gates_on',gen_random_uuid()::text,true);
select is((pg_temp.write_gates(1,true,true,current_setting('s.gates_on')::uuid,true)->>'revision'),'2',
  're-enabling gates advances the authority revision before later claims');

insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,
    identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,matrix_user_id,matrix_device_id,
    matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state)
select '34200000-0000-4000-8000-000000000055',current_setting('f.owner')::uuid,'Source Mac','26.6.2',
  decode(repeat('11',91),'hex'),atum_private.key_id(decode(repeat('11',91),'hex')),
  decode(repeat('12',91),'hex'),atum_private.key_id(decode(repeat('12',91),'hex')),
  '@owner:authority.test','MAC-SOURCE',repeat('a',43),3,array['files','computer'],array['test-controller'],'active';
update atum_private.agent_home_placements set location_kind='mac',
  location_device_service_id='34200000-0000-4000-8000-000000000055'
  where owner_principal=current_setting('f.owner')::uuid and agent_principal=current_setting('f.agent')::uuid;
create temporary table mac_authority as select atum.agent_source_authority_snapshot(
  current_setting('f.owner')::uuid,current_setting('f.agent')::uuid) r;
select is((select (x->>'availability')||':'||(x->>'deviceServiceId')
  from mac_authority,lateral jsonb_array_elements(r->'authorities') x where x->>'resolver'='mac_home'),
  'available:34200000-0000-4000-8000-000000000055',
  'an active Mac home binds source authority to its exact enrolled device');
create temporary table mac_admission as
with authority as (select x from mac_authority,lateral jsonb_array_elements(r->'authorities') x
  where x->>'resolver'='mac_home'), sources as (
  select jsonb_agg(jsonb_build_object('descriptor',jsonb_build_object(
      'id',id,'kind',kind,'connectionRef',(select x->>'connectionRef' from authority),
      'optOutGate',gate,'revision',1,'scopeRef',(select x->>'scopeRef' from authority),
      'readCapabilities',jsonb_build_array(jsonb_build_object('operationRef',operation,'backgroundSafe',true)),
      'scan',jsonb_build_object('operationRef',operation,'cursorSemantics','opaque-v1'),
      'provenanceTags',jsonb_build_array('device-derived'),'policyTags',jsonb_build_array('owner-only')),
    'binding',jsonb_build_object('connectionRef',(select x->>'connectionRef' from authority),
      'scopeRef',(select x->>'scopeRef' from authority),'descriptorRevision',1,
      'authorityRevision',((select x->>'authorityRevision' from authority))::bigint)) order by id) value
  from (values
    ('mac_browser_history','mac.browser-history','browser','mac.list_browser_history'),
    ('mac_files','mac.files','folders','mac.list_recent_files'),
    ('mac_location','mac.location','location','mac.read_city_location'),
    ('mac_messages','mac.message-metadata','messages','mac.list_message_conversations')
  ) descriptor(id,kind,gate,operation))
select jsonb_build_object('profile','atum.agent-sources/1','snapshotRevision',51,
  'snapshotDigest',repeat('5',64),'sources',value) value from sources;
select ok((select atum_private.agent_source_admission_snapshot_valid(value) from mac_admission),
  'the four client-exported Mac descriptors pass the pinned SQL contract validator');
select is((select string_agg((source->'descriptor'->>'id')||':'||(source->'descriptor'->>'kind')||':'||
    (source->'descriptor'->'scan'->>'operationRef'),',' order by source->'descriptor'->>'id')
  from mac_admission,lateral jsonb_array_elements(value->'sources') source),
  'mac_browser_history:mac.browser-history:mac.list_browser_history,'||
  'mac_files:mac.files:mac.list_recent_files,'||
  'mac_location:mac.location:mac.read_city_location,'||
  'mac_messages:mac.message-metadata:mac.list_message_conversations',
  'Mac descriptor IDs, kinds and capabilities exactly match the native collector export');
update atum_private.agent_home_placements set location_kind='cloud',location_device_service_id=null
  where owner_principal=current_setting('f.owner')::uuid and agent_principal=current_setting('f.agent')::uuid;

select atum.app_bot_provision('source-registry-test','moon','https://mas.test','MOONBOT');
select atum_private.canonical_room_record(current_setting('f.owner')::uuid,
  '00000000-0000-4000-8000-000000000002',null,'!moon-source:authority.test');
select is((select x->>'integrationRef' from jsonb_array_elements((atum.agent_source_authority_snapshot(
  current_setting('f.owner')::uuid,current_setting('f.agent')::uuid))->'authorities') x
  where x->>'resolver'='matrix_owner_room'),'moon',
  'app-bot rooms use the same generic Matrix room authority row');

select set_config('s.claim',gen_random_uuid()::text,true);
create temporary table claimed as select pg_temp.v2(jsonb_build_object(
  'profile','atum.agent-sweep/2','operation','claim','requestId',current_setting('s.claim'),
  'leaseToken',(select r->>'leaseToken' from fl),'activity',pg_temp.activity())) r;
select is((select r->>'profile' from claimed),'atum.agent-sweep/2','the negotiated claim stays on v2');
select is((select r->>'decision' from claimed),'claimed','a due v2 source poll claims normally');
select is((select r#>>'{sourceCursors,plugin:future:source}' from claimed),'opaque:future:old',
  'an exact current binding reuses its opaque cursor');
select ok(not (select r->'sourceCursors' ? 'google_drive' from claimed),
  'a dormant unadmitted Drive cursor is not disclosed to the occurrence');
select is((select sweep_protocol_profile from atum_private.cloud_occurrences
  where id=(select (r->>'occurrenceId')::uuid from claimed)),'atum.agent-sweep/2',
  'the occurrence pins the negotiated profile');
select is((select sweep_source_snapshot_digest from atum_private.cloud_occurrences
  where id=(select (r->>'occurrenceId')::uuid from claimed)),repeat('a',64),
  'the occurrence pins the admitted snapshot digest');
select is((select sweep_source_gate_revision from atum_private.cloud_occurrences
  where id=(select (r->>'occurrenceId')::uuid from claimed)),2::bigint,
  'the occurrence pins the server gate revision used for admission');
select is(pg_temp.v2(jsonb_build_object('profile','atum.agent-sweep/2','operation','claim',
  'requestId',current_setting('s.claim'),'leaseToken',(select r->>'leaseToken' from fl),
  'activity',pg_temp.activity()))->>'occurrenceId',(select r->>'occurrenceId' from claimed),
  'v2 claim replay keeps the original occurrence and profile');

create temporary table taken as select atum.cloud_controller_agent(
  '16100000-0000-4000-8000-000000000001',repeat('c',64),current_setting('f.executor')::uuid,
  jsonb_build_object('executorId',current_setting('f.executor'),'operation','take',
    'leaseToken',(select r->>'leaseToken' from fl))) r;
create temporary table dispatched as select pg_temp.v2(jsonb_build_object(
  'profile','atum.agent-sweep/2','operation','dispatch',
  'occurrenceId',(select r->>'occurrenceId' from claimed),'leaseToken',(select r->>'leaseToken' from fl),
  'activity',pg_temp.activity())) r;
select is((select r->>'decision' from dispatched),'dispatched','v2 preserves the proven cloud dispatch path');
select is((select r->>'sourceSnapshotDigest' from dispatched),repeat('a',64),
  'dispatch cites the occurrence source snapshot');
select is(pg_temp.err(format($sql$select pg_temp.v2(%L::jsonb,%L::jsonb)$sql$,
  jsonb_build_object('profile','atum.agent-sweep/2','operation','settle',
    'occurrenceId',(select r->>'occurrenceId' from claimed),'leaseToken',(select r->>'leaseToken' from fl),
    'resultFingerprint',repeat('e',64),'usage',jsonb_build_object('computeSeconds',1,'modelAttempts',0,
      'inputTokens',0,'outputTokens',0,'modelMicroProtons',0),'scan',pg_temp.scan(null,18),
    'ownerEventWatermark',pg_temp.activity()->'lastOwnerEvent','commit',jsonb_build_object('kind','cloud',
      'queueSeq',(select (r#>>'{item,seq}')::bigint from taken),'expectedHomeGeneration',coalesce((select generation
        from atum_private.cloud_agent_home where agent_principal=current_setting('f.agent')::uuid),0)),
    'outcome','answered','disposition','silent','findingHashes','[]'::jsonb,'outbox',null)::text,
  pg_temp.admission()::text)),'P0001:matrix_invalid:invalid',
  'stale outcome bindings are rejected before cursor settlement');

create temporary table settled as select pg_temp.v2(jsonb_build_object(
  'profile','atum.agent-sweep/2','operation','settle',
  'occurrenceId',(select r->>'occurrenceId' from claimed),'leaseToken',(select r->>'leaseToken' from fl),
  'resultFingerprint',repeat('d',64),'usage',jsonb_build_object('computeSeconds',1,'modelAttempts',0,
    'inputTokens',0,'outputTokens',0,'modelMicroProtons',0),'scan',pg_temp.scan(),
  'ownerEventWatermark',pg_temp.activity()->'lastOwnerEvent','commit',jsonb_build_object('kind','cloud',
    'queueSeq',(select (r#>>'{item,seq}')::bigint from taken),'expectedHomeGeneration',coalesce((select generation
      from atum_private.cloud_agent_home where agent_principal=current_setting('f.agent')::uuid),0)),
  'outcome','answered','disposition','silent','findingHashes','[]'::jsonb,'outbox',null)) r;
select is((select r->>'profile' from settled),'atum.agent-sweep/2','settlement preserves the recorded profile');
select is((select r->>'state' from settled),'settled','v2 settles through the existing exactly-once ledger');
select is((select source_cursors->>'plugin:future:source' from atum_private.agent_sweep_state
  where agent=current_setting('f.agent')::uuid),'opaque:future:new','successful unknown-source cursor advances');
select is((select source_cursors->>'google_drive' from atum_private.agent_sweep_state
  where agent=current_setting('f.agent')::uuid),'opaque:drive:keep','unmentioned Drive state survives settlement');
select is((select array_agg(key order by key) from atum_private.agent_sweep_state,
  lateral jsonb_object_keys(source_watermarks) key where agent=current_setting('f.agent')::uuid),
  array['atumChats','conversation','googleCalendar','googleMail','memory']::text[],
  'v2 settlement keeps the exact legacy projection for old executors');
select is(pg_temp.v2(jsonb_build_object('profile','atum.agent-sweep/2','operation','settle',
  'occurrenceId',(select r->>'occurrenceId' from claimed),'leaseToken',(select r->>'leaseToken' from fl),
  'resultFingerprint',repeat('d',64),'usage',jsonb_build_object('computeSeconds',1,'modelAttempts',0,
    'inputTokens',0,'outputTokens',0,'modelMicroProtons',0),'scan',pg_temp.scan(),
  'ownerEventWatermark',pg_temp.activity()->'lastOwnerEvent','commit',jsonb_build_object('kind','cloud',
    'queueSeq',(select (r#>>'{item,seq}')::bigint from taken),'expectedHomeGeneration',coalesce((select generation
      from atum_private.cloud_agent_home where agent_principal=current_setting('f.agent')::uuid),0)),
  'outcome','answered','disposition','silent','findingHashes','[]'::jsonb,'outbox',null))::text,
  (select r::text from settled),'identical v2 settlement replays the stored receipt');

update atum_private.agent_sweep_state set next_due_at=clock_timestamp()-interval '1 second',
  source_cursors=source_cursors||jsonb_build_object('atum_chats','chat-before-gate'),
  source_cursor_bindings=source_cursor_bindings||jsonb_build_object('atum_chats',jsonb_build_object(
    'connectionRef','matrix:'||current_setting('f.owner'),'scopeRef','matrix-owner:'||current_setting('f.owner'),
    'descriptorRevision',1,'authorityRevision',atum_private.agent_source_gate_bound_revision(1,2)))
  where agent=current_setting('f.agent')::uuid;
create temporary table gated_claim as select pg_temp.v2(jsonb_build_object(
  'profile','atum.agent-sweep/2','operation','claim','requestId',gen_random_uuid(),
  'leaseToken',(select r->>'leaseToken' from fl),'activity',pg_temp.activity()),
  pg_temp.team_admission(2,repeat('b',64))) r;
select is((select r->'admittedSources'->'sources'->0->'descriptor'->>'id' from gated_claim),'atum_chats',
  'an enabled Team Space gate admits the aggregate chat descriptor');
create temporary table gated_take as select atum.cloud_controller_agent(
  '16100000-0000-4000-8000-000000000001',repeat('c',64),current_setting('f.executor')::uuid,
  jsonb_build_object('executorId',current_setting('f.executor'),'operation','take',
    'leaseToken',(select r->>'leaseToken' from fl))) r;
create temporary table gated_dispatch as select pg_temp.v2(jsonb_build_object(
  'profile','atum.agent-sweep/2','operation','dispatch','occurrenceId',(select r->>'occurrenceId' from gated_claim),
  'leaseToken',(select r->>'leaseToken' from fl),'activity',pg_temp.activity()),
  pg_temp.team_admission(2,repeat('b',64))) r;
select set_config('s.gates_midread',gen_random_uuid()::text,true);
select pg_temp.write_gates(2,true,false,current_setting('s.gates_midread')::uuid);
select is(pg_temp.err(format($sql$select pg_temp.v2(%L::jsonb,%L::jsonb)$sql$,
  jsonb_build_object('profile','atum.agent-sweep/2','operation','settle',
    'occurrenceId',(select r->>'occurrenceId' from gated_claim),'leaseToken',(select r->>'leaseToken' from fl),
    'resultFingerprint',repeat('9',64),'usage',jsonb_build_object('computeSeconds',0,'modelAttempts',0,
      'inputTokens',0,'outputTokens',0,'modelMicroProtons',0),'scan',jsonb_build_object(
      'digest',repeat('8',64),'sourceSnapshotDigest',repeat('c',64),'cursorDeltas','{}'::jsonb,'sources','[]'::jsonb),
    'ownerEventWatermark',pg_temp.activity()->'lastOwnerEvent','commit',jsonb_build_object('kind','cloud',
      'queueSeq',(select (r#>>'{item,seq}')::bigint from gated_take),'expectedHomeGeneration',coalesce((select generation
        from atum_private.cloud_agent_home where agent_principal=current_setting('f.agent')::uuid),0)),
    'outcome','answered','disposition','silent','findingHashes','[]'::jsonb,'outbox',null)::text,
  pg_temp.empty_admission(repeat('c',64))::text)),
  'P0001:matrix_denied:stale_authority','a gate flipped after claim refuses settlement before cursor advance');
select is((select source_cursors->>'atum_chats' from atum_private.agent_sweep_state
  where agent=current_setting('f.agent')::uuid),'chat-before-gate',
  'a refused stale-gate settlement retains the prior cursor bytes');
update atum_private.cloud_occurrences set expires_at=clock_timestamp()-interval '1 second'
  where id=(select (r->>'occurrenceId')::uuid from gated_claim);
select atum_private.agent_sweep_recover_expired(current_setting('f.agent')::uuid);
select set_config('s.gates_restored',gen_random_uuid()::text,true);
select is((pg_temp.write_gates(3,true,true,current_setting('s.gates_restored')::uuid,true)->>'revision')||':'||
    (atum_private.agent_source_gate_bound_revision(1,2)<>
      atum_private.agent_source_gate_bound_revision(1,4))::text,
  '4:true','re-enabling restores admission under a new binding fence');

update atum_private.agent_sweep_state set
  warmup_anchor_at=clock_timestamp()-interval '6 minutes',warmup_next_index=1,
  warmup_next_due_at=clock_timestamp()-interval '1 second',warmup_release_count=0,
  next_due_at=clock_timestamp()+interval '2 hours',next_judgment_at=null
  where agent=current_setting('f.agent')::uuid;
create temporary table warm_claim as select pg_temp.v2(jsonb_build_object(
  'profile','atum.agent-sweep/2','operation','claim','requestId',gen_random_uuid(),
  'leaseToken',(select r->>'leaseToken' from fl),'activity',pg_temp.activity())) r;
select is((select r->>'occurrenceKind' from warm_claim),'warmup_nudge',
  'v2 retains the existing warm-up claim cadence');
create temporary table warm_release as select pg_temp.v2(jsonb_build_object(
  'profile','atum.agent-sweep/2','operation','release','occurrenceId',(select r->>'occurrenceId' from warm_claim),
  'leaseToken',(select r->>'leaseToken' from fl),'reason','unusable_claim')) r;
select is((select (r->>'profile')||':'||(r->>'decision') from warm_release),
  'atum.agent-sweep/2:released','v2 release preserves the negotiated profile and retry decision');
select is((select sweep_protocol_profile from atum_private.cloud_occurrences
  where id=(select (r->>'occurrenceId')::uuid from warm_claim)),'atum.agent-sweep/2',
  'release never translates the recorded occurrence profile');

select * from finish();
rollback;
