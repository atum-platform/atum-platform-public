-- DR-3 PRE-MOVE contract. Snapshot-only: no reconciliation, token minting or fencing.
begin;
create function atum_private.pre_move_accounts(p_owner uuid,p_agent uuid) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare gates jsonb; rows jsonb; evidence jsonb;
begin
 -- This existing pure reader checks active human/agent/assistant and exact Matrix ownership.
 gates:=atum_private.agent_source_gates_snapshot(p_owner,p_agent);
 select coalesce(jsonb_agg(row order by reference),'[]'::jsonb),
        coalesce(jsonb_agg(proof order by reference),'[]'::jsonb) into rows,evidence
 from (
  select 'google:'||p_owner::text reference,
   jsonb_build_object('reference','google:'||p_owner::text,
    'eligible',c.state='ready' and coalesce((gates#>>'{gates,google}')::boolean,false),
    'reconnect',c.state='attention') row,
   jsonb_build_object('row',c.xmin::text,'revision',c.revision,'state',c.state,
    'scopesValid',atum_private.google_scopes_valid(c.scopes)) proof
  from atum_private.google_connections c where c.owner=p_owner
  union all
  -- 0290 permits every active owned personal agent; 0335 subscriptions are account-wide.
  select c.provider||':'||c.connection_id::text,
   jsonb_build_object('reference',c.provider||':'||c.connection_id::text,
    'eligible',c.state='connected' and c.oauth_health<>'reconnect',
    'reconnect',c.state='connected' and c.oauth_health='reconnect'),
   jsonb_build_object('row',c.xmin::text,'revision',c.revision,'state',c.state,
    'health',c.oauth_health,'expiresAt',c.token_expires_at)
  from atum_private.provider_connections c where c.owner=p_owner
  union all
  select 'chatgpt_relay:'||p_owner::text,
   jsonb_build_object('reference','chatgpt_relay:'||p_owner::text,
    'eligible',r.state='enabled','reconnect',atum.chatgpt_carry_status(p_owner)='pending'),
   jsonb_build_object('row',r.xmin::text,'revision',r.revision,'state',r.state,
    'migratedAt',r.migrated_at,'carry',atum.chatgpt_carry_status(p_owner))
  from atum_private.chatgpt_relays r where r.owner=p_owner
 ) connections;
 return jsonb_build_object('owner',p_owner,'agent',p_agent,'complete',true,'value',rows,
  'revision',encode(extensions.digest(convert_to(jsonb_build_object(
   'contract',1,'owner',p_owner,'agent',p_agent,'gates',gates,'rows',rows,'evidence',evidence)::text,'utf8'),'sha256'),'hex'));
end $$;

create function atum_private.pre_move_behaviours(p_owner uuid,p_agent uuid) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare p atum_private.agent_sweep_policy; a atum.assistants; s atum_private.agent_sweep_state; f atum_private.first_run_google;
 gates jsonb; accounts jsonb; routines jsonb; seeds jsonb:='{}'; tombstones jsonb:='[]';
 optouts jsonb:='[]'; sources jsonb; delivered jsonb; learning jsonb; value jsonb; proof jsonb;
 item record; key text; state text; complete boolean:=true; room text; zone text; findings jsonb; context jsonb; delivery_window jsonb;
begin
 gates:=atum_private.agent_source_gates_snapshot(p_owner,p_agent);
 accounts:=atum_private.pre_move_accounts(p_owner,p_agent);
 select * into strict a from atum.assistants where owner_principal=p_owner and principal=p_agent and status='active';
 select * into p from atum_private.agent_sweep_policy where singleton;
 select * into s from atum_private.agent_sweep_state where owner=p_owner and agent=p_agent;
 select * into f from atum_private.first_run_google where owner=p_owner;
 select room_id into room from atum_private.canonical_rooms where owner=p_owner and agent=p_agent;
 select z.zone into zone from atum_private.owner_time_zones z where z.owner=p_owner;
 -- Absent facts are explicit null/false; only unreadable identities make evidence incomplete.
 for item in select seed.seed_key,seed.routine,r.enabled,r.revision,r.instruction
  from atum_private.agent_routine_seeds seed left join atum_private.agent_routines r
   on r.id=seed.routine and r.owner=p_owner and r.agent=p_agent and r.assistant=a.id
  where seed.agent=p_agent order by seed.seed_key loop
  key:=case item.seed_key when 'hoi_tham' then 'morning-brief' when 'weekly_roundup' then 'weekly-roundup' end;
  if key is null then complete:=false; continue; end if;
  state:=case when item.enabled is null then 'deleted' when not item.enabled then 'disabled' else 'installed' end;
  seeds:=seeds||jsonb_build_object(key,jsonb_build_object('id',item.routine,'version',1,'state',state,
   'instructionVersion',case when item.instruction is null then null else 'sha256:'||encode(extensions.digest(convert_to(item.instruction,'utf8'),'sha256'),'hex') end));
  if state in ('deleted','disabled') then optouts:=optouts||jsonb_build_array(jsonb_build_object('key',key,'state',state)); end if;
  if state='deleted' then tombstones:=tombstones||to_jsonb(key); end if;
 end loop;
 for item in select seed_key from atum_private.agent_routine_seed_settings x
  where x.agent=p_agent and not x.enabled and not exists(select 1 from atum_private.agent_routine_seeds y where y.agent=p_agent and y.seed_key=x.seed_key) loop
  key:=case item.seed_key when 'hoi_tham' then 'morning-brief' when 'weekly_roundup' then 'weekly-roundup' end;
  if key is null then complete:=false; else
   optouts:=optouts||jsonb_build_array(jsonb_build_object('key',key,'state','disabled'));
  end if;
 end loop;
 if s.agent is not null and not s.enabled then
  optouts:=optouts||'[{"key":"followup-sweep","state":"disabled"}]'::jsonb;
 end if;
 select coalesce(jsonb_agg(atum_private.agent_routine_json(r)||
  case when seed.seed_key is not null then jsonb_build_object('seedKey',case seed.seed_key
   when 'hoi_tham' then 'morning-brief' when 'weekly_roundup' then 'weekly-roundup' else seed.seed_key end,
   'instructionVersion','sha256:'||encode(extensions.digest(convert_to(r.instruction,'utf8'),'sha256'),'hex'))
   when f.routine=r.id and f.assistant=a.id then '{"seedKey":"first-learning"}'::jsonb
   else '{"owner":true}'::jsonb end order by r.id),'[]'::jsonb) into routines
 from atum_private.agent_routines r left join atum_private.agent_routine_seeds seed on seed.agent=r.agent and seed.routine=r.id
 where r.owner=p_owner and r.agent=p_agent and r.assistant=a.id;
 select coalesce(jsonb_agg(distinct o.sweep_warmup_index order by o.sweep_warmup_index),'[]'::jsonb) into delivered
 from atum_private.cloud_occurrences o where o.owner=p_owner and o.agent=p_agent
  and o.kind='warmup_nudge' and o.published_event is not null and o.sweep_warmup_index between 1 and 4;
 learning:=jsonb_build_object('state',case when f.owner is null or f.assistant<>a.id then 'not_started'
  when f.state='cancelled' then 'cancelled'
  when exists(select 1 from atum_private.cloud_occurrences o where o.owner=p_owner
   and o.schedule_id=atum_private.agent_routine_schedule_id(f.routine) and o.state='completed') then 'done'
  else 'admitted' end);
 if f.routine is not null and f.assistant=a.id then
  seeds:=seeds||jsonb_build_object('first-learning',jsonb_build_object('id',f.routine,'version',1,'state','installed'));
 end if;
 if f.owner is not null then
  learning:=learning||jsonb_build_object('accountReceipt',jsonb_build_object('owner',f.owner,
   'assistant',f.assistant,'routine',f.routine,'googleRevision',f.google_revision),'admittedAt',f.created_at);
 end if;
 -- Retained stores are references, never copied credentials or a claim of portability.
 -- Unknown historical bindings remain explicit inaccessible evidence.
 with stores as (
 select b.key,b.value,coalesce(case
   when b.key in ('google_mail','google_calendar','google_drive') then b.value->>'connectionRef'='google:'||p_owner::text and exists(select 1 from jsonb_array_elements(accounts->'value') c
    where c->>'reference'='google:'||p_owner::text and (c->>'eligible')::boolean)
   when b.key in ('atum_chats','conversation') or b.key ~ '^app:[0-9a-f-]{36}:[a-z0-9][a-z0-9._:-]*$' then room is not null and b.value->>'connectionRef'='matrix:'||p_owner::text
   when b.key in ('mac_browser_history','mac_files','mac_location','mac_messages') then coalesce((gates->'gates'->>(case b.key when 'mac_files' then 'folders' when 'mac_messages' then 'messages' when 'mac_location' then 'location' else 'browser' end))::boolean,false) and exists(
    select 1 from atum_private.agent_home_placements h join atum_private.device_services d
     on d.device_service_id=h.location_device_service_id and d.owner_principal=p_owner and d.state='active'
    where h.owner_principal=p_owner and h.agent_principal=p_agent and h.state='active' and h.location_kind='mac'
     and b.value->>'connectionRef'='device:'||d.device_service_id::text
     and b.value->>'scopeRef'='home:'||h.home_id::text
     and not exists(select 1 from atum_private.agent_home_tombstones t where t.home_id=h.home_id))
   when b.key='memory' then exists(select 1 from atum_private.agent_home_placements h
    where h.owner_principal=p_owner and h.agent_principal=p_agent and h.state='active'
     and b.value->>'connectionRef'='home:'||h.home_id::text
     and not exists(select 1 from atum_private.agent_home_tombstones t where t.home_id=h.home_id))
   else false end,false) accessible
 from jsonb_each(
  jsonb_build_object('atum_chats',jsonb_build_object('connectionRef','matrix:'||p_owner::text,'scopeRef','matrix-owner:'||p_owner::text))
  ||case when exists(select 1 from atum_private.google_connections gc where gc.owner=p_owner and gc.state='ready') then
    jsonb_build_object('google_mail',jsonb_build_object('connectionRef','google:'||p_owner::text,'scopeRef','google:'||p_owner::text),
     'google_calendar',jsonb_build_object('connectionRef','google:'||p_owner::text,'scopeRef','google:'||p_owner::text),
     'google_drive',jsonb_build_object('connectionRef','google:'||p_owner::text,'scopeRef','google:'||p_owner::text)) else '{}'::jsonb end
  ||coalesce((select jsonb_build_object('memory',jsonb_build_object('connectionRef','home:'||h.home_id::text,'scopeRef','home:'||h.home_id::text))
    from atum_private.agent_home_placements h where h.owner_principal=p_owner and h.agent_principal=p_agent),'{}'::jsonb)
  ||coalesce(s.source_cursor_bindings,'{}'::jsonb)) b
 )
 select coalesce(jsonb_agg(jsonb_build_object('id',b.key,'reference',b.value->>'scopeRef',
  'portable',false,'retainedAccessible',b.accessible)||case when b.accessible then '{}'::jsonb else
   jsonb_build_object('reason',case
    when b.key in ('google_mail','google_calendar','google_drive') and exists(
     select 1 from atum_private.google_connections c where c.owner=p_owner and c.state<>'ready') then 'owner_disconnected'
    when not coalesce((gates->'gates'->>(case b.key
     when 'google_mail' then 'google' when 'google_calendar' then 'google' when 'google_drive' then 'google'
     when 'mac_files' then 'folders' when 'mac_messages' then 'messages'
     when 'mac_location' then 'location' when 'mac_browser_history' then 'browser' end))::boolean,true) then 'gate_off'
    when b.key in ('memory','mac_browser_history','mac_files','mac_location','mac_messages') and (
     exists(select 1 from atum_private.agent_home_placements h
      where h.owner_principal=p_owner and h.agent_principal=p_agent and (
       h.state<>'active' or b.value->>'scopeRef' is distinct from 'home:'||h.home_id::text
       or exists(select 1 from atum_private.agent_home_tombstones t where t.home_id=h.home_id)
       or (b.key='memory' and b.value->>'connectionRef' is distinct from 'home:'||h.home_id::text)
       or (b.key<>'memory' and (h.location_kind<>'mac'
        or b.value->>'connectionRef' is distinct from 'device:'||h.location_device_service_id::text
        or not exists(select 1 from atum_private.device_services d where d.device_service_id=h.location_device_service_id
         and d.owner_principal=p_owner and d.state='active')))))
     or (b.key<>'memory' and not exists(select 1 from atum_private.agent_home_placements h
       where h.owner_principal=p_owner and h.agent_principal=p_agent)
      and exists(select 1 from atum.matrix_agents m where m.owner=p_owner and m.principal=p_agent and m.answering_mode='cloud'))
    ) then 'placement_changed'
    else 'unknown' end) end order by b.key),'[]'::jsonb) into sources from stores b;

 select coalesce(jsonb_agg(jsonb_build_object('hash',finding.finding_hash,'state',finding.state,'event',finding.published_event) order by finding.finding_hash),'[]'::jsonb)
 into findings from atum_private.agent_sweep_findings finding where finding.owner=p_owner and finding.agent=p_agent
  and finding.expires_at>now();
 context:=jsonb_build_object('followup-sweep',jsonb_build_object('sourceFrontier',coalesce(s.source_cursors,'{}'), 'recentFindings',findings),
  'quiet-suggestion',jsonb_build_object('recentSuggestions',coalesce((
   select jsonb_agg(x order by x->>'hash') from jsonb_array_elements(findings) x
   where x->>'state' in ('sent','uncertain')),'[]'::jsonb)));
 for item in select seed.seed_key,seed.routine from atum_private.agent_routine_seeds seed
  where seed.agent=p_agent and seed.seed_key in ('hoi_tham','weekly_roundup') loop
  select jsonb_build_object('occurrenceId',o.id,'scheduledAt',o.occurrence_at_ms,'coverage',o.coverage,'publishedEvent',o.published_event)
   into delivery_window from atum_private.cloud_occurrences o where o.owner=p_owner and o.agent=p_agent
    and o.schedule_id=atum_private.agent_routine_schedule_id(item.routine)
    and o.state='completed' and o.outcome='answered' and o.published_event is not null
   order by o.occurrence_at_ms desc,o.id limit 1;
  if delivery_window is not null then context:=context||jsonb_build_object(case item.seed_key when 'hoi_tham' then 'morning-brief' else 'weekly-roundup' end,
   jsonb_build_object('lastDeliveredWindow',delivery_window)); end if;
 end loop;
 -- Explicit safe fields plus MVCC row identities: detects updates even when legacy writers
 -- don't advance their revision/timestamp. No secret-bearing table is serialized wholesale.
 proof:=jsonb_build_object('accounts',accounts->>'revision','gates',gates,'assistant',to_jsonb(a),
  'sweepPolicy',to_jsonb(p),'sweep',to_jsonb(s),'firstLearning',to_jsonb(f),'routines',routines,'findings',findings,
  'seeds',(select coalesce(jsonb_agg(to_jsonb(x) order by x.seed_key),'[]'::jsonb) from atum_private.agent_routine_seeds x where x.agent=p_agent),
  'homes',(select coalesce(jsonb_agg(jsonb_build_object('id',h.home_id,'epoch',h.home_epoch,'row',h.xmin::text,
    'tombstoned',exists(select 1 from atum_private.agent_home_tombstones t where t.home_id=h.home_id)) order by h.home_id),'[]'::jsonb)
    from atum_private.agent_home_placements h where h.owner_principal=p_owner and h.agent_principal=p_agent),
  'room',(select c.xmin::text from atum_private.canonical_rooms c where c.owner=p_owner and c.agent=p_agent),
  'zone',(select z.xmin::text from atum_private.owner_time_zones z where z.owner=p_owner),
  'settings',(select coalesce(jsonb_agg(to_jsonb(x) order by x.seed_key,x.agent),'[]'::jsonb) from atum_private.agent_routine_seed_settings x where x.agent=p_agent or x.agent is null),
  'warmupReceipts',(select coalesce(jsonb_agg(to_jsonb(w) order by w.idx),'[]'::jsonb) from (
    select distinct on (o.sweep_warmup_index) o.sweep_warmup_index idx,o.id,o.published_event
    from atum_private.cloud_occurrences o where o.owner=p_owner and o.agent=p_agent
     and o.kind='warmup_nudge' and o.published_event is not null and o.sweep_warmup_index between 1 and 4
    order by o.sweep_warmup_index,o.occurrence_at_ms desc,o.id) w),
  'learningReceipt',(select jsonb_build_object('id',o.id,'event',o.published_event) from atum_private.cloud_occurrences o
    where o.owner=p_owner and o.schedule_id=atum_private.agent_routine_schedule_id(f.routine) and o.state='completed'
    order by o.occurrence_at_ms desc,o.id limit 1),
  'occurrences',(select coalesce(jsonb_agg(jsonb_build_object('id',o.id,'schedule',o.schedule_id,'scheduledAt',o.occurrence_at_ms,
      'definition',o.definition_digest,'kind',o.kind) order by o.id),'[]'::jsonb)
    from atum_private.cloud_occurrences o where o.owner=p_owner and o.agent=p_agent and o.state not in ('completed','skipped')));
 value:=jsonb_build_object('version',1,'inventoryComplete',complete,'isMain',a.is_default,'eligible',coalesce(s.agent is not null and s.enabled and
    (p.mode='all' or (p.mode='owner_canary' and p.canary_owner=p_owner and p.canary_expires_at>now())),false),
  'ownerRoom',room,'activatedAt',a.created_at,'homeTimezone',zone,'nativeNotify',true,
  'seedReceipt',jsonb_build_object('version',1,'seeds',seeds,'tombstones',tombstones),
  'firstLearning',learning,'warmup',jsonb_build_object('deliveredIndices',delivered),
  'state',context,
  'sourceStores',sources,'legacyOptOuts',optouts,
  'legacySourceReceipt',encode(extensions.digest(convert_to(proof::text,'utf8'),'sha256'),'hex'),
  'routineInventory',routines);
 return jsonb_build_object('owner',p_owner,'agent',p_agent,'complete',complete,'value',value,
  'revision',encode(extensions.digest(convert_to(jsonb_build_object('contract',1,'proof',proof,'value',value)::text,'utf8'),'sha256'),'hex'));
end $$;
-- Match 0230 agent_routine_json and 0469 mac_jobs_manifest: database-owner query
-- transport only, NOT the public cutover RPC's service_role grant.
revoke all on function atum_private.pre_move_accounts(uuid,uuid),atum_private.pre_move_behaviours(uuid,uuid)
 from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
commit;
