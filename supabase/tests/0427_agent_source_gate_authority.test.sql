begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
select set_config('f.owner',atum.matrix_resolve_principal('https://authority.test/','0427-OWNER')->>'principal',true);
select set_config('f.agent',atum.matrix_assign_agent(current_setting('f.owner')::uuid,'https://authority.test/',
  'gate-agent','@gate-agent:authority.test')::text,true);
select set_config('f.other',atum.matrix_resolve_principal('https://authority.test/','0427-OTHER')->>'principal',true);
select set_config('f.other_agent',atum.matrix_assign_agent(current_setting('f.other')::uuid,'https://authority.test/',
  'other-agent','@other-agent:authority.test')::text,true);
create function pg_temp.write(p_profile text,p_mode text,p_gates jsonb,p_merge uuid default null,
  p_expected bigint default null,p_request uuid default gen_random_uuid()) returns jsonb language sql as $$
  select atum.agent_source_gates_write(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
    jsonb_build_object('profile',p_profile,'requestId',p_request,'expectedRevision',coalesce(p_expected,
      (atum.agent_source_gates_read(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid)->>'revision')::bigint),
      'gates',p_gates)||case when p_mode is null then '{}'::jsonb else jsonb_build_object('mode',p_mode) end||
      case when p_merge is null then '{}'::jsonb else jsonb_build_object('mergeId',p_merge) end)
$$;
create function pg_temp.authority(p_revision bigint default null) returns jsonb language sql as $$
  select atum.agent_source_gate_authority_read(current_setting('f.owner')::uuid,
    current_setting('f.agent')::uuid,'messages',p_revision)
$$;
select is(pg_temp.authority()->>'allowed','false','remote reads default off; absent row is not consent');
update atum_private.agent_source_remote_control set enabled=true;
select is(pg_temp.authority()->>'allowed','false','even enabled, absent account authority is off');
select is(pg_temp.write('atum.agent-source-gates/1',null,
  atum_private.agent_source_gate_default()||'{"messages":false}')#>>'{gates,messages}','false','legacy can narrow absent row');
select is(pg_temp.write('atum.agent-source-gates/1',null,
  atum_private.agent_source_gate_default())#>>'{gates,messages}','false','legacy cannot re-enable even legacy authority');
select is(pg_temp.write('atum.agent-source-gates/2','narrow',
  atum_private.agent_source_gate_default()||'{"browser":false}',
  '04270000-0000-4000-8000-000000000001')#>>'{gates,messages}','false','one-time merge preserves prior source opt-outs');
select is((select authority from atum_private.agent_source_gates where owner=current_setting('f.owner')::uuid),
  'account','new client establishes account authority');
select is(pg_temp.write('atum.agent-source-gates/2','set',atum_private.agent_source_gate_default())#>>'{gates,messages}',
  'true','explicit v2 set can enable');
select is(pg_temp.write('atum.agent-source-gates/2','narrow',
  atum_private.agent_source_gate_default()||'{"browser":false}',
  '04270000-0000-4000-8000-000000000001')#>>'{gates,browser}','true','same merge cannot undo later user set');
select is(pg_temp.write('atum.agent-source-gates/2','set',atum_private.agent_source_gate_default(),null,0)->>'error',
  'revision_conflict','stale set conflicts');
select is(pg_temp.authority()->>'allowed','true','initialized account allows fresh read');
create temporary table started as select (pg_temp.authority()->>'revision')::bigint revision;
select pg_temp.write('atum.agent-source-gates/2','set',atum_private.agent_source_gate_default()||'{"messages":false}');
select is(pg_temp.authority((select revision from started))->>'allowed','false','revocation mid-read drops release');
select pg_temp.write('atum.agent-source-gates/2','set',atum_private.agent_source_gate_default());
select is(pg_temp.authority((select revision from started))->>'allowed','false','off then on still drops stale result');
select is(pg_temp.authority()->>'allowed','true','new read after re-enable allowed');
select is(pg_temp.write('atum.agent-source-gates/1',null,
  atum_private.agent_source_gate_default()||'{"location":false}')#>>'{gates,location}','false','old Mac still narrows account row');
select is(pg_temp.write('atum.agent-source-gates/1',null,
  atum_private.agent_source_gate_default())#>>'{gates,location}','false','retrying old reconciler cannot widen account row');
select throws_ok(format('select atum.agent_source_gate_authority_read(%L,%L,%L)',
  current_setting('f.other'),current_setting('f.agent'),'messages'),'P0001','matrix_denied','account switch cannot read another account agent');
select is(atum.agent_source_gate_authority_read(current_setting('f.other')::uuid,
  current_setting('f.other_agent')::uuid,'messages')->>'allowed','false','new account does not inherit first account authority');
select set_config('f.owner_saved',current_setting('f.owner'),true);
select set_config('f.agent_saved',current_setting('f.agent'),true);
select set_config('f.owner',current_setting('f.other'),true);
select set_config('f.agent',current_setting('f.other_agent'),true);
select is(pg_temp.write('atum.agent-source-gates/2','narrow',
  atum_private.agent_source_gate_default()||'{"messages":false}',
  '04270000-0000-4000-8000-000000000001')#>>'{gates,messages}','false','same installation merges once independently per account');
select set_config('f.owner',current_setting('f.owner_saved'),true);
select set_config('f.agent',current_setting('f.agent_saved'),true);
select ok(not has_function_privilege('authenticated','atum.agent_source_gate_authority_read(uuid,uuid,text,bigint)','execute'),
  'authority RPC service-only');
select throws_ok($q$select pg_temp.write('bad',null,atum_private.agent_source_gate_default())$q$,
  'P0001','matrix_invalid','invalid profile refused');
select throws_ok($q$select pg_temp.write('atum.agent-source-gates/2','set',atum_private.agent_source_gate_default(),
  '04270000-0000-4000-8000-000000000009')$q$,'P0001','matrix_invalid','merge receipt only allowed on narrow');
select is(pg_temp.write('atum.agent-source-gates/2','narrow',atum_private.agent_source_gate_default(),
  '04270000-0000-4000-8000-000000000003',0)->>'error','revision_conflict','stale merge gets conflict');
select ok(not exists(select 1 from atum_private.agent_source_gate_merges
  where owner=current_setting('f.owner')::uuid and merge_id='04270000-0000-4000-8000-000000000003'),
  'failed CAS does not consume merge receipt');
select pg_temp.write('atum.agent-source-gates/2','set',atum_private.agent_source_gate_default(),null,null,
  '04270000-0000-4000-8000-000000000004');
select throws_ok($q$select pg_temp.write('atum.agent-source-gates/2','set',
  atum_private.agent_source_gate_default()||'{"messages":false}',null,null,
  '04270000-0000-4000-8000-000000000004')$q$,'PT409','matrix_conflict','request identity cannot change payload');
select throws_ok(format('select atum.agent_source_gates_write(%L,%L,%L::jsonb)',
  current_setting('f.owner'),current_setting('f.agent'),'{"profile":"atum.agent-source-gates/2"}'),
  'P0001','matrix_invalid','incomplete v2 request denied');
select is(atum.agent_source_gates_read(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid)->>'profile',
  'atum.agent-source-gates/1','read projection stays compatible with old Macs');

-- Round 3: true legacy transitions, trusted device context, and Q1 upgrade semantics.
create function pg_temp.device_write(p_device text,p_profile text,p_mode text,p_gates jsonb,
  p_merge uuid default null,p_expected bigint default null) returns jsonb language sql as $$
  select atum.agent_source_gates_write_device(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
    jsonb_build_object('profile',p_profile,'requestId',gen_random_uuid(),'expectedRevision',coalesce(p_expected,
      (atum.agent_source_gates_read(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid)->>'revision')::bigint),
      'gates',p_gates)||case when p_mode is null then '{}'::jsonb else jsonb_build_object('mode',p_mode) end||
      case when p_merge is null then '{}'::jsonb else jsonb_build_object('mergeId',p_merge) end,p_device)
$$;
create function pg_temp.read_v2() returns jsonb language sql as $$
  select atum.agent_source_gates_read_v2(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid)
$$;
select is(pg_temp.read_v2()->>'authority','account','v2 read exposes account authority to skip local imports');
select pg_temp.device_write('MAC_A','atum.agent-source-gates/1',null,
  atum_private.agent_source_gate_default()||'{"messages":false}');
select is(pg_temp.read_v2()#>>'{narrowingDevices,messages,0,deviceId}','MAC_A','legacy narrowing attributed to proven device');
select ok((pg_temp.read_v2()#>>'{narrowingDevices,messages,0,narrowedAt}')::bigint
  between floor(extract(epoch from transaction_timestamp())*1000)::bigint
    and floor(extract(epoch from clock_timestamp())*1000)::bigint,'narrowing time is server-derived');
select is(pg_temp.read_v2()#>'{narrowingDevices,browser}','[]'::jsonb,'unaffected source has no provenance');
create temporary table recorded_time as select pg_temp.read_v2()#>'{narrowingDevices,messages}' devices;
select pg_temp.device_write('MAC_B','atum.agent-source-gates/1',null,
  atum_private.agent_source_gate_default()||'{"messages":false}');
select is(pg_temp.read_v2()#>'{narrowingDevices,messages}',(select devices from recorded_time),
  'already-off legacy write neither attributes another Mac nor refreshes time');
select pg_temp.device_write('MAC_B','atum.agent-source-gates/1',null,
  atum_private.agent_source_gate_default()||'{"folders":false}');
select is(pg_temp.read_v2()#>>'{narrowingDevices,folders,0,deviceId}','MAC_B','different source records its actual narrowing device');
select pg_temp.device_write('MAC_A','atum.agent-source-gates/2','narrow',
  atum_private.agent_source_gate_default()||'{"browser":false}',
  '04270000-0000-4000-8000-000000000020');
select is(pg_temp.read_v2()#>>'{gates,browser}','true','first updated sync does not import local off switches into account authority');
select is(pg_temp.read_v2()#>'{narrowingDevices,messages}','[]'::jsonb,'upgrade clears its device narrowing record');
select is(pg_temp.read_v2()#>>'{narrowingDevices,folders,0,deviceId}','MAC_B','upgrade leaves other device record intact');
select ok(exists(select 1 from atum_private.agent_source_gate_merges where owner=current_setting('f.owner')::uuid
  and merge_id='04270000-0000-4000-8000-000000000020'),'skipped upgrade merge consumes receipt');
select pg_temp.write('atum.agent-source-gates/2','set',atum_private.agent_source_gate_default());
select ok(not exists(select 1 from atum_private.agent_source_gate_narrowings where owner=current_setting('f.owner')::uuid),
  'explicit Settings set clears every legacy explanation');
select pg_temp.device_write('MAC_A','atum.agent-source-gates/2','narrow',
  atum_private.agent_source_gate_default()||'{"messages":false}',
  '04270000-0000-4000-8000-000000000021');
select is(pg_temp.read_v2()#>>'{gates,messages}','true','Settings wins against upgraded Mac with a fresh mergeId too');
select pg_temp.write('atum.agent-source-gates/1',null,
  atum_private.agent_source_gate_default()||'{"google":false}');
select is(pg_temp.read_v2()#>'{narrowingDevices,google,0,deviceId}','null'::jsonb,'unchanged old caller is honestly unattributed');
select is(pg_temp.read_v2()#>'{narrowingDevices,google,0,deviceName}','null'::jsonb,'never invent a Mac name for OpenID-only caller');
select throws_ok(format('select atum.agent_source_gates_read_v2(%L,%L)',
  current_setting('f.other'),current_setting('f.agent')),'P0001','matrix_denied','v2 metadata cannot cross accounts');
select ok(not has_function_privilege('authenticated','atum.agent_source_gates_read_v2(uuid,uuid)','execute'),
  'v2 metadata RPC service-only');
select ok(not has_function_privilege('service_role','atum_private.agent_source_gates_write_0427(uuid,uuid,jsonb,text)','execute'),
  'private implementation not directly callable by API roles');
-- A legacy-authority device that already uploaded its opt-outs is an upgrade, not a fresh import.
update atum_private.agent_source_gates set authority='legacy' where owner=current_setting('f.owner')::uuid;
select pg_temp.device_write('MAC_C','atum.agent-source-gates/1',null,
  atum_private.agent_source_gate_default()||'{"location":false}');
select pg_temp.device_write('MAC_C','atum.agent-source-gates/2','narrow',
  atum_private.agent_source_gate_default()||'{"browser":false}',
  '04270000-0000-4000-8000-000000000022');
select is(pg_temp.read_v2()#>>'{gates,browser}','true','tracked upgrade skips new import even on legacy row');
select is(pg_temp.read_v2()#>'{narrowingDevices,location}','[]'::jsonb,'tracked legacy upgrade clears attribution');
select is(atum.agent_source_gates_read(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid)?'narrowingDevices',
  false,'v1 read remains byte-shape compatible');
select pg_temp.device_write('MAC_D','atum.agent-source-gates/1',null,
  atum_private.agent_source_gate_default()||'{"messages":false}');
select pg_temp.device_write('MAC_D','atum.agent-source-gates/2','narrow',
  atum_private.agent_source_gate_default(),
  '04270000-0000-4000-8000-000000000020');
select is(pg_temp.read_v2()#>'{narrowingDevices,messages}','[]'::jsonb,'upgraded device clears record even on completed merge replay');
select is(pg_temp.device_write('MAC_E','atum.agent-source-gates/1',null,
  atum_private.agent_source_gate_default()||'{"browser":false}',null,0)->>'error','revision_conflict',
  'stale attributed write still conflicts');
select is(pg_temp.read_v2()#>'{narrowingDevices,browser}','[]'::jsonb,'failed CAS creates no narrowing attribution');
select pg_temp.write('atum.agent-source-gates/2','set',atum_private.agent_source_gate_default());
select is(pg_temp.read_v2()#>'{narrowingDevices,google}','[]'::jsonb,'explicit Settings also clears unknown legacy record');
select * from finish();
commit;
