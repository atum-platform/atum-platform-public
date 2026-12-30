-- 0339: follow-up sweep claim fairness for first-run, source polling and recovery.
--
-- `lastDialogueAt` is nullable by contract. Migration 0316 treated null as recent owner activity,
-- so a new personal agent could lose every first sweep and every 0328 warm-up nudge forever. It
-- also checked model-judgment backoff before admitting the source poll, even though source polling
-- is the bounded evidence path that decides whether a model judgment is needed. Finally, the
-- activity checks ran before canonical-room resolution, masking a missing main room as
-- `owner_active` instead of the explicit protocol-compatible `home_unavailable` reason that the
-- controller records as its rate-limited `no_main_room` skip.
--
-- Replace only the 0316 base claim. The 0328 v1.1 wrapper delegates to it, so normal and warm-up
-- claims receive the same repair without a second scheduler. Expired occurrence recovery, budgets,
-- quiet-hour publication, owner/policy gates, leases and all dispatch/settlement fences are unchanged.
-- Rollback: supabase/rollbacks/0339_agent_sweep_claim_fairness.down.sql.
begin;
set local lock_timeout='10s';

do $guard$
begin
  if to_regprocedure(
      'atum_private.agent_sweep_claim(uuid,uuid,uuid,uuid,text,uuid,timestamptz,jsonb,jsonb,boolean)')
      is null
    or to_regprocedure(
      'atum_private.agent_sweep_claim_v11(uuid,uuid,uuid,uuid,text,uuid,timestamptz,jsonb,jsonb,boolean)')
      is null
  then raise exception '0339 refused: 0316 and 0328 sweep claims must be applied first'; end if;
  if md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum_private.agent_sweep_claim(uuid,uuid,uuid,uuid,text,uuid,timestamptz,jsonb,jsonb,boolean)')))
      is distinct from 'b4d83edff9e486dc461bb2f25e936204'
  then raise exception '0339 refused: predecessor agent_sweep_claim body changed'; end if;
end
$guard$;

create or replace function atum_private.agent_sweep_claim(
  p_owner uuid,p_agent uuid,p_assistant uuid,p_executor uuid,p_execution_home text,
  p_lease_token uuid,p_lease_expires timestamptz,p_authority jsonb,p_input jsonb,p_queue boolean)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare s atum_private.agent_sweep_state; p atum_private.agent_sweep_policy;
  o atum_private.cloud_occurrences; prior atum_private.cloud_occurrences;
  v_now timestamptz:=clock_timestamp(); v_zone text; v_room text;
  v_hash text; v_request uuid; v_at bigint; v_expiry timestamptz;
  v_owner_event text; v_owner_event_at bigint;
begin
  if p_input is null or not atum_private.json_keys_exact(p_input,
      array['profile','operation','requestId','leaseToken','activity'])
    or p_input->>'profile'<>'atum.agent-sweep/1' or p_input->>'operation'<>'claim'
    or not atum_private.json_uuid(p_input->'requestId') or not atum_private.json_uuid(p_input->'leaseToken')
    or (p_input->>'leaseToken')::uuid<>p_lease_token
    or not atum_private.agent_sweep_activity_valid(p_input->'activity')
    or p_execution_home not in ('cloud','mac') or p_authority is null
  then raise exception 'matrix_invalid' using detail='invalid'; end if;
  v_request:=(p_input->>'requestId')::uuid;
  v_hash:=encode(extensions.digest(convert_to(p_input::text,'utf8'),'sha256'),'hex');
  select * into prior from atum_private.cloud_occurrences
    where agent=p_agent and kind='followup_sweep' and sweep_claim_request=v_request;
  if found then
    if prior.sweep_claim_fingerprint<>v_hash then
      raise exception 'matrix_conflict' using errcode='PT409',detail='request_conflict'; end if;
    if prior.state in ('claimed','dispatched') then
      select * into p from atum_private.agent_sweep_policy where singleton;
      return jsonb_build_object('profile','atum.agent-sweep/1','decision','claimed',
        'occurrenceId',prior.id,'occurrenceAt',prior.occurrence_at_ms,
        'expiresAt',floor(extract(epoch from prior.expires_at)*1000)::bigint,
        'settingsRevision',prior.sweep_settings_revision,'ownerTimeZone',
          (select zone from atum_private.owner_time_zones where owner=p_owner),
        'policy',atum_private.agent_sweep_policy_json(p),
        'sourceWatermarks',(select source_watermarks from atum_private.agent_sweep_state where agent=p_agent));
    end if;
    return atum_private.agent_sweep_defer('not_due',
      (select next_due_at from atum_private.agent_sweep_state where agent=p_agent));
  end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.agent-sweep-state:'||p_agent::text,316));
  perform atum_private.agent_sweep_recover_expired(p_agent);
  select * into s from atum_private.agent_sweep_state where agent=p_agent for update;
  if not found or s.owner<>p_owner or s.assistant<>p_assistant then raise exception 'matrix_denied'; end if;
  select * into p from atum_private.agent_sweep_policy where singleton for share;
  if p.mode='off' or p.mode='owner_canary' and (p.canary_owner<>p_owner or p.canary_expires_at<=v_now) then
    return atum_private.agent_sweep_defer('policy_off',v_now+interval '30 seconds'); end if;
  if not s.enabled then return atum_private.agent_sweep_defer('disabled',v_now+interval '10 minutes'); end if;
  if s.active_occurrence is not null then
    return atum_private.agent_sweep_defer('active_occurrence',v_now+interval '30 seconds'); end if;
  select zone into v_zone from atum_private.owner_time_zones where owner=p_owner;
  if v_zone is null then return atum_private.agent_sweep_defer('missing_time_zone',v_now+interval '5 minutes'); end if;
  -- Source polling continues outside the normal delivery window and during model-judgment backoff.
  -- The settle path admits quiet-hour publication only for harm_before_morning, while the runtime
  -- uses fresh evidence to decide whether this source poll needs a model call at all.
  if s.next_due_at>v_now then return atum_private.agent_sweep_defer('not_due',s.next_due_at); end if;
  -- Resolve this server-owned prerequisite before nullable activity. The controller already
  -- rate-limits the corresponding no_main_room diagnostic; no occurrence is fabricated here.
  select room_id into v_room from atum_private.canonical_rooms where owner=p_owner and agent=p_agent;
  if v_room is null then return atum_private.agent_sweep_defer('home_unavailable',v_now+interval '5 minutes'); end if;
  if (p_input->'activity'->>'busy')::boolean or (p_input->'activity'->>'typing')::boolean then
    return atum_private.agent_sweep_defer('busy',v_now+interval '30 seconds'); end if;
  if (p_input->'activity'->>'pendingWork')::boolean or (p_input->'activity'->>'pendingApproval')::boolean then
    return atum_private.agent_sweep_defer('pending_work',v_now+interval '1 minute'); end if;
  -- Null means this agent has never had dialogue. Only an actual future/recent timestamp is active.
  if p_input->'activity'->'lastDialogueAt'<>'null'::jsonb and (
      (p_input->'activity'->>'lastDialogueAt')::bigint>floor(extract(epoch from v_now)*1000)::bigint
      or (p_input->'activity'->>'lastDialogueAt')::bigint>
        floor(extract(epoch from v_now-interval '10 minutes')*1000)::bigint)
  then return atum_private.agent_sweep_defer('owner_active',v_now+interval '10 minutes'); end if;
  if exists(select 1 from atum.matrix_invocations where owner=p_owner and agent=p_agent
      and state in ('claimed','dispatched') and expires_at>v_now)
    or exists(select 1 from atum_private.cloud_agent_queue where agent_principal=p_agent
      and state in ('queued','waiting_device','taken')) then
    return atum_private.agent_sweep_defer('pending_work',v_now+interval '30 seconds');
  end if;
  if p_input->'activity'->'lastOwnerEvent'<>'null'::jsonb then
    v_owner_event:=p_input->'activity'->'lastOwnerEvent'->>'eventId';
    v_owner_event_at:=(p_input->'activity'->'lastOwnerEvent'->>'at')::bigint;
  end if;
  v_at:=floor(extract(epoch from s.next_due_at)*1000)::bigint;
  v_expiry:=least(p_lease_expires,v_now+interval '120 seconds');
  if v_expiry<=v_now then return atum_private.agent_sweep_defer('stale_lease',v_now+interval '30 seconds'); end if;
  insert into atum_private.cloud_occurrences(owner,agent,executor,schedule_id,occurrence_at_ms,
      definition_digest,catchup_window_ms,room,state,lease_token,expires_at,kind,execution_home,
      sweep_settings_revision,sweep_policy_version,sweep_claim_request,sweep_claim_fingerprint,
      sweep_claim_owner_event,sweep_claim_owner_event_at_ms,sweep_authority)
    values(p_owner,p_agent,p_executor,'sys_followup_sweep_v1',v_at,p.definition_digest,120000,v_room,
      'claimed',p_lease_token,v_expiry,'followup_sweep',p_execution_home,s.settings_revision,1,
      v_request,v_hash,v_owner_event,v_owner_event_at,p_authority)
    returning * into o;
  update atum_private.agent_sweep_state set active_occurrence=o.id,last_claimed_at=v_now,updated_at=v_now
    where agent=p_agent returning * into s;
  if p_queue then
    insert into atum_private.cloud_agent_queue(owner_principal,agent_principal,source,room_id,
      occurrence_id,origin_kind,state)
    values(p_owner,p_agent,'occurrence',v_room,o.id,'schedule','queued');
  end if;
  return jsonb_build_object('profile','atum.agent-sweep/1','decision','claimed','occurrenceId',o.id,
    'occurrenceAt',o.occurrence_at_ms,'expiresAt',floor(extract(epoch from o.expires_at)*1000)::bigint,
    'settingsRevision',s.settings_revision,'ownerTimeZone',v_zone,
    'policy',atum_private.agent_sweep_policy_json(p),'sourceWatermarks',s.source_watermarks);
end $$;

revoke all on function atum_private.agent_sweep_claim(
  uuid,uuid,uuid,uuid,text,uuid,timestamptz,jsonb,jsonb,boolean)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

commit;
