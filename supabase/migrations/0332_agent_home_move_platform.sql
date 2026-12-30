-- 0332: cloud→Mac export admits the 2.4 executor fence; the Mac→cloud commit advances DA's
-- cloud home pointer with the imported generation; a Mac→cloud request without a cloud pointer
-- is refused before the Mac drains; and a cloud→Mac commit re-checks the Mac import receipt.
--
-- Evidence (controller lane `feat/controller-agent-home-24`, 2026-10-27):
-- 1. The frozen `atum.agent-home/2.4` export message carries the executor lease fence
--    (ownerUserId/agentPrincipal/homeId/homeEpoch/executorTerm/leaseId/
--    leaseExpiresAtPlatform) and deliberately no `operation`; the move's drain operation
--    is the platform's own record. `agent_home_cloud_export_admit` (0302) passed that
--    fence to `agent_home_authority_admit(...,'checkpoint',...)` (0300), which requires an
--    exact eight-key operation-bearing fence, so every real cloud export answered
--    `wrong_operation` and the route could not sign it (503 `binding_invalid`). The
--    controller drained and checkpointed, then aborted with `drain_failed`; no data moved.
-- 2. `agent_home_move_commit` (0302) flips `agent_home_placements` to cloud for a
--    Mac-sourced move but never advances `atum_private.cloud_agent_home`, so DA's
--    `agent.home.request` kept serving the last cloud generation while the controller
--    had already imported the Mac's portable generation. The next cloud turn would load
--    stale state.
-- 3. Because (2) refused the commit only at the end, a Mac→cloud request from an agent
--    with no `cloud_agent_home` row still drained the Mac before failing
--    `cloud_pointer_missing`. The request is now refused before the drain.
-- 4. A cloud→Mac commit trusted that some Mac import receipt row existed; the receipt's
--    lineage was only checked at admission. The commit now re-runs the full equality.
--
-- The rule.
-- * `agent_home_cloud_export_admit` binds the move's recorded `drain_operation_kind` /
--   `drain_operation_id` when the signed export fence carries no operation. The existing
--   checks already prove this is the active cloud move, at this placement's home epoch,
--   generation and manifest, and `agent_home_authority_admit` still proves the fence is
--   the current executor's live lease term (same executor). An explicit operation in the
--   fence is passed through unchanged, so the pre-2.4 shape keeps working.
-- * For a 2.4 Mac→cloud commit, the signed `home.archive.import-receipt` is required. Its
--   lineage must equal the staged import and the committed source checkpoint, and the
--   commit advances `cloud_agent_home` (inserting the outgoing row into
--   `cloud_agent_home_history` first) in the same transaction as the placement flip. The
--   imported generation, parent generation, manifest key and manifest sha come from the
--   receipt/checkpoint; the cloud runtime's image/config digests and byte size stay as
--   the last cloud pointer recorded (an import does not change the cloud runtime). A
--   missing receipt, a mismatched lineage, a missing cloud pointer or a non-advancing
--   generation refuses the commit before any placement or pointer mutation, so the Mac
--   home stays authoritative.
-- * A cloud→Mac commit re-checks the Mac's signed import receipt against the staged import and
--   the committed source checkpoint (the same full-lineage equality the Mac→cloud direction
--   uses). `agent_home_archive_import_receipt_admit` already binds the receipt to the staged
--   import; this is defense in depth at the commit seam, so a stored receipt can never commit a
--   different generation. A mismatch refuses before any placement mutation.
-- * `agent_home_owner_move_request` refuses a Mac→cloud request when DA has no
--   `cloud_agent_home` row (`cloud_pointer_missing`). The commit would refuse such a move with
--   the same reason, so refusing at request time avoids draining the Mac for a doomed move.
--   The Mac home stays authoritative and the owner can cancel or choose another target.
--
-- Guards. Replaces THREE bodies, production's exactly (md5 from pg_proc.prosrc):
--   atum.agent_home_cloud_export_admit(uuid,uuid,jsonb,boolean) = 79e81d554b009716f41529f08d71f095
--   atum.agent_home_move_commit(uuid,uuid,jsonb)                = 3ba62f2ea5282514715cebf8f7fbfe30
--   atum.agent_home_owner_move_request(uuid,uuid,jsonb)         = 44077b1c4055c6c3d26605de51756d3e
--   (all 0302). The apply refuses on any other body, so a second apply refuses too.
-- Depends on 0280, 0284, 0300 and 0302. It does not use 0074, 0173, 0190-0193, 0202,
-- 0231, 0232, 0254, 0261 or 0272.
-- Rollback: supabase/rollbacks/0332_agent_home_move_platform.down.sql restores all three
-- 0302 bodies; pointer rows already advanced stay (they name real imported generations).
begin;
set local lock_timeout = '10s';

do $guard$
begin
  if to_regclass('atum_private.agent_home_moves') is null
    or to_regclass('atum_private.cloud_agent_home') is null
    or to_regclass('atum_private.cloud_agent_home_history') is null
    or to_regclass('atum_private.agent_home_archive_pipeline_messages') is null
    or to_regprocedure('atum.agent_home_authority_admit(uuid,uuid,text,jsonb,text,boolean)') is null
    or to_regprocedure('atum.agent_home_archive_import_receipt_read(uuid,uuid,uuid)') is null then
    raise exception '0332 refused: 0280, 0284, 0300 and 0302 must be applied first';
  end if;
  if md5((select prosrc from pg_proc
      where oid=to_regprocedure('atum.agent_home_cloud_export_admit(uuid,uuid,jsonb,boolean)')))
      is distinct from '79e81d554b009716f41529f08d71f095' then
    raise exception '0332 refused: atum.agent_home_cloud_export_admit is not the reviewed 0302 body';
  end if;
  if md5((select prosrc from pg_proc
      where oid=to_regprocedure('atum.agent_home_move_commit(uuid,uuid,jsonb)')))
      is distinct from '3ba62f2ea5282514715cebf8f7fbfe30' then
    raise exception '0332 refused: atum.agent_home_move_commit is not the reviewed 0302 body';
  end if;
  if md5((select prosrc from pg_proc
      where oid=to_regprocedure('atum.agent_home_owner_move_request(uuid,uuid,jsonb)')))
      is distinct from '44077b1c4055c6c3d26605de51756d3e' then
    raise exception '0332 refused: atum.agent_home_owner_move_request is not the reviewed 0302 body';
  end if;
end $guard$;

create or replace function atum.agent_home_cloud_export_admit(
  p_owner uuid,p_agent uuid,p_input jsonb,p_signature_valid boolean
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements; m atum_private.agent_home_moves;
  prior atum_private.agent_home_archive_pipeline_messages; c atum_private.agent_home_checkpoints;
  admitted jsonb; v_hash text; v_replay text; payload jsonb; seed jsonb; v_fence jsonb;
begin
  if p_input is null or p_signature_valid is not true or p_input->'meta'->>'signer'<>'cloud_workload'
    or not atum_private.json_uuid(p_input->'moveId') then raise exception 'agent_home_invalid' using errcode='22023'; end if;
  v_hash:=atum_private.agent_home_owner_effect_hash(p_input);
  select * into prior from atum_private.agent_home_archive_pipeline_messages
    where move_id=(p_input->>'moveId')::uuid and kind='export';
  if found then
    if prior.effect_hash<>v_hash then raise exception 'agent_home_idempotency_conflict' using errcode='PT409'; end if;
    return jsonb_build_object('payload',prior.result,'signing',prior.result_meta,'replay',true);
  end if;
  select * into p from atum_private.agent_home_placements where owner_principal=p_owner and agent_principal=p_agent for update;
  select * into m from atum_private.agent_home_moves where move_id=(p_input->>'moveId')::uuid and home_id=p.home_id for update;
  select * into c from atum_private.agent_home_checkpoints where home_id=p.home_id and generation=p.selected_generation
    and state='committed' and upload_verified for share;
  if not found or p.active_move_id is distinct from m.move_id or m.source_kind<>'cloud'
    or m.status<>'ready_to_commit' or m.expected_home_epoch<>p.home_epoch
    or p_input->>'expectedActiveMoveId'<>m.move_id::text
    or p_input->'lineage'->>'ownerUserId' is distinct from
      (select matrix_user from atum_private.human_matrix_users where principal=p_owner)
    or p_input->'lineage'->>'agentPrincipal'<>p_agent::text
    or p_input->'lineage'->>'homeId'<>p.home_id::text
    or p_input->'lineage'->'source'<>atum_private.agent_home_location(m.source_kind,m.source_device_service_id)
    or (p_input->'lineage'->>'homeEpoch')::bigint<>p.home_epoch
    or (p_input->'lineage'->>'placementRevision')::bigint<>p.placement_revision
    or (p_input->'lineage'->>'generation')::bigint<>p.selected_generation
    or (p_input->'lineage'->>'parentGeneration')::bigint<>c.parent_generation
    or p_input->'lineage'->>'manifestSha256'<>c.manifest_sha256 then
    raise exception 'agent_home_stale_cas' using errcode='PT409'; end if;
  -- The 2.4 export fence carries only the executor lease facts. Bind this move's recorded
  -- drain operation so the shared authority check sees the exact operation it admitted at
  -- drain time; the checks above already fixed the active move, home epoch and generation,
  -- and the authority check below still requires the fence's live executor lease term.
  v_fence:=p_input->'fence';
  if v_fence is not null and jsonb_typeof(v_fence)='object' and not (v_fence ? 'operation') then
    if m.drain_operation_kind is null or m.drain_operation_id is null then
      return jsonb_build_object('refusal',jsonb_build_object('outcome','refused','reason','wrong_operation'));
    end if;
    v_fence:=v_fence||jsonb_build_object('operation',jsonb_build_object('kind',m.drain_operation_kind,
      'id',m.drain_operation_id));
  end if;
  admitted:=atum.agent_home_authority_admit(p_owner,p_agent,'checkpoint',v_fence,
    p_input->'meta'->>'signerKeyId',p_signature_valid);
  if admitted->>'outcome'<>'accepted' then return jsonb_build_object('refusal',admitted); end if;
  v_replay:=atum_private.agent_home_replay_admit(null,p_input->'meta'->>'signerKeyId',jsonb_build_object(
    'commandId',p_input->'meta'->'commandId','sequence',p_input->'meta'->'sequence',
    'issuedAt',p_input->'meta'->'issuedAt','expiresAt',p_input->'meta'->'expiresAt','nonce',p_input->'meta'->'nonce'));
  if v_replay<>'accepted' then raise exception 'agent_home_idempotency_conflict' using errcode='PT409'; end if;
  payload:=jsonb_build_object('moveId',m.move_id,'sourceArchiveSha256',p_input->>'sourceArchiveSha256',
    'lineage',p_input->'lineage','outcome','exported','reason',null);
  seed:=atum_private.agent_home_response_signing_seed(p_owner,p_agent,(p_input->'meta'->>'requestId')::uuid);
  insert into atum_private.agent_home_archive_pipeline_messages(move_id,kind,effect_hash,message,result,result_meta)
    values(m.move_id,'export',v_hash,p_input,payload,seed);
  return jsonb_build_object('payload',payload,'signing',seed,'replay',false);
end $fn$;

create or replace function atum.agent_home_move_commit(p_owner uuid,p_agent uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements; m atum_private.agent_home_moves; cp atum_private.agent_home_checkpoints;
  v_move uuid; v_key uuid; v_epoch bigint; v_revision bigint; v_failures jsonb; inventory jsonb; v_block text;
  v_import atum_private.agent_home_archive_pipeline_messages;
  v_receipt atum_private.agent_home_archive_pipeline_messages; h atum_private.cloud_agent_home;
  v_gen bigint; v_parent bigint; v_manifest text;
begin
  if p_input is null or not atum_private.json_keys_exact(p_input,
      array['moveId','idempotencyKey','expectedHomeEpoch','expectedPlacementRevision'])
    or not atum_private.json_uuid(p_input->'moveId') or not atum_private.json_uuid(p_input->'idempotencyKey')
    or atum_private.json_int(p_input->'expectedHomeEpoch',1,9007199254740991) is null
    or atum_private.json_int(p_input->'expectedPlacementRevision',1,9007199254740991) is null then
    raise exception 'agent_home_invalid' using errcode='22023'; end if;
  v_move:=(p_input->>'moveId')::uuid; v_key:=(p_input->>'idempotencyKey')::uuid;
  v_epoch:=(p_input->>'expectedHomeEpoch')::bigint; v_revision:=(p_input->>'expectedPlacementRevision')::bigint;
  select * into p from atum_private.agent_home_placements where owner_principal=p_owner and agent_principal=p_agent for update;
  select * into m from atum_private.agent_home_moves where move_id=v_move and home_id=p.home_id for update;
  if not found or m.idempotency_key<>v_key then raise exception 'agent_home_move_not_found' using errcode='PT409'; end if;
  if m.status='committed' then
    return jsonb_build_object('outcome','already_committed','homeEpoch',m.committed_home_epoch,
      'placementRevision',m.committed_placement_revision,'committedAtPlatform',floor(extract(epoch from m.committed_at)*1000));
  end if;
  if exists(select 1 from atum_private.agent_home_publication_outbox publication where publication.home_id=p.home_id
      and publication.home_epoch=p.home_epoch and publication.state in ('queued','admitted','sending')) then
    raise exception 'agent_home_publication_in_flight' using errcode='PT409'; end if;
  if p.state<>'active' or p.active_move_id is distinct from v_move or m.status<>'ready_to_commit'
    or p.home_epoch<>v_epoch or p.placement_revision<>v_revision or m.expected_home_epoch<>v_epoch
    or m.expected_placement_revision>v_revision then raise exception 'agent_home_stale_cas' using errcode='PT409'; end if;
  if m.owner_profile='atum.agent-home/2.4' then
    inventory:=atum_private.agent_home_feature_inventory(p_owner,p_agent,m.source_kind,m.source_device_service_id,
      m.target_kind,m.target_device_service_id);
    v_block:=atum_private.agent_home_preflight_block(p_owner,p_agent,p,m.target_kind,m.target_device_service_id,
      m.owner_chosen_model,m.owner_catalog_revision,false);
    if v_block is not null
      or array(select jsonb_array_elements_text(inventory->'featureLosses')) is distinct from m.owner_feature_losses
      or (inventory->>'conversationOverrideCount')::integer<>m.owner_conversation_override_count then
      update atum_private.agent_home_moves set status='aborted',abort_reason='target_unavailable',
        owner_failure_reason=case when v_block is null then 'preflight_stale' else 'target_unavailable' end,
        terminal_at=clock_timestamp() where move_id=m.move_id;
      update atum_private.agent_home_placements set active_move_id=null,updated_at=clock_timestamp() where home_id=p.home_id;
      return jsonb_build_object('outcome','refused','reason',case when v_block is null then 'feature_losses_changed' else v_block end);
    end if;
    if (m.source_kind='cloud' or m.target_kind='cloud') and (
        not exists(select 1 from atum_private.agent_home_archive_pipeline_messages x
          where x.move_id=m.move_id and x.kind='import')
        or not exists(select 1 from atum_private.agent_home_archive_pipeline_messages x
          where x.move_id=m.move_id and x.kind='import_receipt'
            and x.message->>'outcome' in ('imported','replay') and x.message->'reason'='null'::jsonb)
        or m.source_kind='cloud' and not exists(select 1 from atum_private.agent_home_archive_pipeline_messages x
          where x.move_id=m.move_id and x.kind='export')
        or m.source_kind='cloud' and not exists(select 1 from atum_private.agent_home_archive_pipeline_messages x
          where x.move_id=m.move_id and x.kind='conversion')) then
      return jsonb_build_object('outcome','refused','reason','archive_import_required');
    end if;
    if not m.owner_conversation_overrides_cleared then
      return jsonb_build_object('outcome','refused','reason','conversation_overrides_not_cleared');
    end if;
  end if;
  select * into cp from atum_private.agent_home_checkpoints where home_id=p.home_id
    and generation=m.checkpoint_generation and state='committed' and upload_verified for share;
  if not found or cp.generation<>p.selected_generation then raise exception 'agent_home_checkpoint_required' using errcode='PT409'; end if;
  -- Mac→cloud: the cloud pointer must name the generation the controller imported. Its
  -- receipt is the only signed record of that generation; refuse before any mutation when
  -- it is absent or does not match the staged import and the committed source checkpoint.
  if m.owner_profile='atum.agent-home/2.4' and m.target_kind='cloud' then
    select * into v_import from atum_private.agent_home_archive_pipeline_messages
      where move_id=m.move_id and kind='import';
    select * into v_receipt from atum_private.agent_home_archive_pipeline_messages
      where move_id=m.move_id and kind='import_receipt';
    v_gen:=atum_private.json_int(v_receipt.message->'lineage'->'generation',1,9007199254740991);
    v_parent:=atum_private.json_int(v_receipt.message->'lineage'->'parentGeneration',1,9007199254740991);
    v_manifest:=v_receipt.message->'lineage'->>'manifestSha256';
    if not found or v_import.message is null or v_receipt.message is null
      or v_receipt.message->'lineage' is distinct from v_import.message->'lineage'
      or v_receipt.message->>'outcome' not in ('imported','replay')
      or v_receipt.message->'reason' is distinct from 'null'::jsonb
      or v_receipt.message->'target' is distinct from jsonb_build_object('kind','cloud')
      or v_gen is null or v_parent is null or v_manifest is null
      or v_gen<>p.selected_generation or v_parent<>v_gen-1 or v_parent<>cp.parent_generation
      or v_manifest<>cp.manifest_sha256
      or atum_private.json_int(v_receipt.message->'lineage'->'homeEpoch',1,9007199254740991) is distinct from p.home_epoch
      or atum_private.json_int(v_receipt.message->'lineage'->'placementRevision',1,9007199254740991)
        is distinct from p.placement_revision
      or v_receipt.message->'lineage'->>'homeId' is distinct from p.home_id::text
      or v_receipt.message->'lineage'->>'agentPrincipal' is distinct from p_agent::text then
      return jsonb_build_object('outcome','refused','reason','archive_import_required');
    end if;
    select * into h from atum_private.cloud_agent_home
      where owner_principal=p_owner and agent_principal=p_agent for update;
    if not found then return jsonb_build_object('outcome','refused','reason','cloud_pointer_missing'); end if;
    if v_gen<=h.generation then return jsonb_build_object('outcome','refused','reason','stale_revision'); end if;
  end if;
  -- Cloud→Mac: mirror the Mac→cloud full-lineage equality for the Mac's signed import receipt.
  -- Admission already bound the receipt to the staged import; re-check the same facts against
  -- this placement and the committed source checkpoint before any mutation.
  if m.owner_profile='atum.agent-home/2.4' and m.source_kind='cloud' and m.target_kind='mac' then
    select * into v_import from atum_private.agent_home_archive_pipeline_messages
      where move_id=m.move_id and kind='import';
    select * into v_receipt from atum_private.agent_home_archive_pipeline_messages
      where move_id=m.move_id and kind='import_receipt';
    v_gen:=atum_private.json_int(v_receipt.message->'lineage'->'generation',1,9007199254740991);
    v_parent:=atum_private.json_int(v_receipt.message->'lineage'->'parentGeneration',1,9007199254740991);
    v_manifest:=v_receipt.message->'lineage'->>'manifestSha256';
    if v_import.message is null or v_receipt.message is null
      or v_receipt.message->'lineage' is distinct from v_import.message->'lineage'
      or v_receipt.message->>'outcome' not in ('imported','replay')
      or v_receipt.message->'reason' is distinct from 'null'::jsonb
      or v_receipt.message->'target' is distinct from
        jsonb_build_object('kind','mac','deviceServiceId',m.target_device_service_id)
      or v_receipt.message->'meta'->>'signer'<>'mac_executor'
      or v_receipt.message->'meta'->>'deviceServiceId' is distinct from m.target_device_service_id::text
      or v_gen is null or v_parent is null or v_manifest is null
      or v_gen<>p.selected_generation or v_gen<>cp.generation
      or v_parent<>v_gen-1 or v_parent<>cp.parent_generation
      or v_manifest<>cp.manifest_sha256
      or atum_private.json_int(v_receipt.message->'lineage'->'homeEpoch',1,9007199254740991) is distinct from p.home_epoch
      or atum_private.json_int(v_receipt.message->'lineage'->'placementRevision',1,9007199254740991)
        is distinct from p.placement_revision
      or v_receipt.message->'lineage'->>'homeId' is distinct from p.home_id::text
      or v_receipt.message->'lineage'->>'agentPrincipal' is distinct from p_agent::text
      or v_receipt.message->'lineage'->'source' is distinct from
        atum_private.agent_home_location(m.source_kind,m.source_device_service_id) then
      return jsonb_build_object('outcome','refused','reason','archive_import_required');
    end if;
  end if;
  if m.target_kind='mac' then
    perform 1 from atum_private.device_services where device_service_id=m.target_device_service_id
      and owner_principal=p_owner and state='active' for share;
  else
    perform 1 from atum_private.cloud_enrollments e join atum.matrix_executors x on x.id=e.executor
      where e.owner=p_owner and e.agent=p_agent and e.kind='cloud' and e.state='active' and e.trust='trusted'
        and x.state='active' and x.expires_at>clock_timestamp() for share of e,x;
  end if;
  if not found then raise exception 'agent_home_target_unavailable' using errcode='PT409'; end if;
  select coalesce(jsonb_agg(jsonb_build_object('outboxId',publication.outbox_id,'state',publication.state,
      'reason',publication.refusal_reason) order by publication.created_at,publication.outbox_id),'[]'::jsonb)
    into v_failures from atum_private.agent_home_publication_outbox publication
    where publication.home_id=p.home_id and publication.home_epoch=m.expected_home_epoch
      and publication.state in ('refused','uncertain','partial')
      and (publication.source_move_id=v_move or publication.updated_at>=m.requested_at);
  update atum_private.agent_home_checkpoints set state='failed',failure_reason='stale_epoch'
    where home_id=p.home_id and state='reserved';
  update atum_private.agent_home_placements set location_kind=m.target_kind,
    location_device_service_id=m.target_device_service_id,home_epoch=home_epoch+1,
    placement_revision=placement_revision+1,active_move_id=null,epoch_committed_at=clock_timestamp(),updated_at=clock_timestamp()
    where home_id=p.home_id returning * into p;
  -- Same transaction as the placement flip: keep the outgoing cloud pointer in history and
  -- advance it to the imported generation. The manifest key is the HomeStore's deterministic
  -- v1/<owner>/<agent>/generations/<n>.manifest layout; image/config digests and byte size
  -- remain the last cloud runtime's values because the import did not change them.
  if m.owner_profile='atum.agent-home/2.4' and m.target_kind='cloud' then
    insert into atum_private.cloud_agent_home_history select h.*
      on conflict(agent_principal,generation) do nothing;
    update atum_private.cloud_agent_home set generation=v_gen,
      manifest_key='v1/'||p_owner::text||'/'||p_agent::text||'/generations/'||v_gen::text||'.manifest',
      manifest_sha256=v_manifest,parent_generation=v_parent,quiesced=true,
      committed_invocation=null,committed_at=clock_timestamp()
      where agent_principal=p_agent and owner_principal=p_owner;
  end if;
  delete from atum_private.matrix_executor_leases l where l.agent=p_agent
    and not atum_private.agent_home_executor_matches(p_owner,p_agent,l.executor);
  update atum.matrix_agents set answering_mode=case when m.target_kind='cloud' then 'cloud' else 'local' end,
    answering_mode_changed_at=clock_timestamp() where owner=p_owner and principal=p_agent;
  update atum_private.agent_home_moves set status='committed',committed_home_epoch=p.home_epoch,
    committed_placement_revision=p.placement_revision,committed_at=clock_timestamp(),terminal_at=clock_timestamp()
    where move_id=m.move_id returning * into m;
  update atum_private.agent_home_publication_outbox set state='refused',refusal_reason='stale_authority',updated_at=clock_timestamp()
    where home_id=p.home_id and state in ('queued','admitted');
  if m.owner_chosen_model is not null then perform atum_private.agent_home_apply_choice(p_owner,p_agent,m.owner_chosen_model); end if;
  return jsonb_build_object('outcome','committed','homeEpoch',p.home_epoch,'placementRevision',p.placement_revision,
    'selectedGeneration',p.selected_generation,'rollbackFloorGeneration',p.rollback_floor_generation,
    'committedAtPlatform',floor(extract(epoch from m.committed_at)*1000),'placement',atum_private.agent_home_placement_json(p),
    'publicationFailures',v_failures);
end $fn$;

create or replace function atum.agent_home_owner_move_request(p_owner uuid,p_agent uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare p atum_private.agent_home_placements; m atum_private.agent_home_moves; active atum_private.agent_home_moves;
  pf atum_private.agent_home_owner_preflights; v_key uuid; v_move uuid; v_request uuid; v_hash text; replay jsonb;
  accepted jsonb; common jsonb; inventory jsonb; v_block text; result jsonb; v_target_kind text; v_target_device uuid;
  v_reason text; v_losses text[]; current_active uuid;
begin
  if p_input is null or not atum_private.json_uuid(p_input->'idempotencyKey')
    or not atum_private.json_uuid(p_input->'moveId') or not atum_private.json_uuid(p_input->'meta'->'requestId')
    or p_input->>'agentPrincipal'<>p_agent::text then raise exception 'agent_home_invalid' using errcode='22023'; end if;
  v_key:=(p_input->>'idempotencyKey')::uuid; v_move:=(p_input->>'moveId')::uuid;
  v_request:=(p_input->'meta'->>'requestId')::uuid;
  v_hash:=atum_private.agent_home_owner_effect_hash(p_input);
  replay:=atum_private.agent_home_owner_request_replay(p_owner,p_agent,'request',v_key,v_hash);
  if replay is not null then
    if replay ? '_conflict' then
      return atum_private.agent_home_owner_refusal(p_owner,p_agent,'request',v_request,v_move,'idempotency_conflict');
    end if;
    return replay||jsonb_build_object('_platformSequence',atum_private.agent_home_platform_sequence_next(p_owner,p_agent));
  end if;
  select * into p from atum_private.agent_home_placements where owner_principal=p_owner and agent_principal=p_agent for update;
  if not found then p:=atum_private.agent_home_ensure(p_owner,p_agent); end if;
  current_active:=p.active_move_id;
  if p.home_epoch<>(p_input->>'expectedHomeEpoch')::bigint then v_reason:='stale';
  elsif p.active_move_id is distinct from nullif(p_input->>'expectedActiveMoveId','')::uuid then
    v_reason:=case when nullif(p_input->>'expectedActiveMoveId','') is null and p.active_move_id is not null
      then 'another_move_in_progress' else 'stale' end;
  end if;
  if v_reason is null and exists(select 1 from atum_private.agent_home_moves existing
      where existing.move_id=v_move or existing.home_id=p.home_id and existing.idempotency_key=v_key) then
    v_reason:='idempotency_conflict';
  end if;
  if v_reason is not null then
    result:=atum_private.agent_home_owner_refusal(p_owner,p_agent,'request',v_request,v_move,v_reason)-'_platformSequence';
  else
    accepted:=p_input->'acceptedPreflight';
    select * into pf from atum_private.agent_home_owner_preflights where preflight_id=(accepted->>'preflightId')::uuid
      and owner_principal=p_owner and agent_principal=p_agent for share;
    if not found or pf.outcome<>'ready' then v_reason:='preflight_required';
    elsif clock_timestamp()>=pf.expires_at or (accepted->>'expiresAtPlatform')::bigint<=floor(extract(epoch from clock_timestamp())*1000) then
      v_reason:='preflight_expired';
    else
      common:=pf.result->'common'; v_target_kind:=p_input->'target'->>'kind';
      if v_target_kind='mac' then v_target_device:=(p_input->'target'->>'deviceServiceId')::uuid; end if;
      if common->'target'<>p_input->'target' or common->'chosenModel'<>accepted->'chosenModel'
        or (common->>'preflightRevision')::bigint<>(accepted->>'preflightRevision')::bigint
        or (common->>'expiresAtPlatform')::bigint<>(accepted->>'expiresAtPlatform')::bigint
        or (common->>'featureInventoryRevision')::bigint<>(accepted->>'featureInventoryRevision')::bigint
        or (common->>'catalogRevision')::bigint<>(accepted->>'catalogRevision')::bigint
        or common->'featureLosses'<>accepted->'featureLosses'
        or common->'checkpointLoss'<>accepted->'checkpointLoss'
        or common->'lastCheckpointAtPlatform' is distinct from accepted->'lastCheckpointAtPlatform'
        or common->'conversationOverrideCount'<>accepted->'conversationOverrideCount' then v_reason:='preflight_required';
      else
        inventory:=atum_private.agent_home_feature_inventory(p_owner,p_agent,p.location_kind,p.location_device_service_id,
          v_target_kind,v_target_device);
        v_block:=atum_private.agent_home_preflight_block(p_owner,p_agent,p,v_target_kind,v_target_device,
          accepted->'chosenModel',(accepted->>'catalogRevision')::bigint,true);
        if v_block='catalog_stale' then v_reason:='catalog_stale';
        elsif v_block='cloud_controller_version_unsupported' then v_reason:=v_block;
        elsif v_block in ('target_unavailable','connection_unavailable','unknown_export_class') then v_reason:='not_eligible';
        elsif v_block is not null then v_reason:='not_eligible';
        elsif (inventory->>'featureInventoryRevision')::bigint<>(accepted->>'featureInventoryRevision')::bigint
          or inventory->'featureLosses'<>accepted->'featureLosses'
          or inventory->'checkpointLoss'<>accepted->'checkpointLoss'
          or inventory->'lastCheckpointAtPlatform' is distinct from accepted->'lastCheckpointAtPlatform'
          or inventory->'conversationOverrideCount'<>accepted->'conversationOverrideCount' then v_reason:='feature_losses_changed';
        elsif accepted->'featureLosses' @> '["changes_since_last_checkpoint_lost"]'::jsonb
          and coalesce((p_input->>'acceptCheckpointLoss')::boolean,false) is not true then v_reason:='preflight_required';
        -- A Mac→cloud commit advances DA's cloud pointer, so an agent with no cloud pointer row
        -- cannot complete the move. Refuse at request time (before the Mac drains) instead of
        -- draining the Mac for a doomed move; the Mac home stays authoritative.
        elsif v_target_kind='cloud' and not exists(select 1 from atum_private.cloud_agent_home h
          where h.owner_principal=p_owner and h.agent_principal=p_agent) then v_reason:='cloud_pointer_missing';
        end if;
      end if;
    end if;
    if v_reason is not null then
      result:=atum_private.agent_home_owner_refusal(p_owner,p_agent,'request',v_request,v_move,v_reason)-'_platformSequence';
    else
      if current_active is not null then
        select * into active from atum_private.agent_home_moves where move_id=current_active for update;
        if active.status not in ('requested','draining') then
          result:=atum_private.agent_home_owner_refusal(p_owner,p_agent,'request',v_request,v_move,'another_move_in_progress')-'_platformSequence';
        else
          update atum_private.agent_home_moves set status='superseded',superseded_by=v_move,
            owner_failure_reason='superseded',terminal_at=clock_timestamp(),owner_progress_sequence=owner_progress_sequence+1
            where move_id=active.move_id;
        end if;
      end if;
      if result is null then
        v_target_kind:=p_input->'target'->>'kind';
        if v_target_kind='mac' then v_target_device:=(p_input->'target'->>'deviceServiceId')::uuid; end if;
        select array_agg(value order by value collate "C") into v_losses from jsonb_array_elements_text(accepted->'featureLosses');
        insert into atum_private.agent_home_moves(move_id,home_id,owner_principal,agent_principal,idempotency_key,intent,status,
          source_kind,source_device_service_id,target_kind,target_device_service_id,expected_home_epoch,expected_placement_revision,
          owner_profile,owner_preflight_id,owner_chosen_model,owner_catalog_revision,owner_feature_inventory_revision,
          owner_feature_losses,owner_accept_checkpoint_loss,owner_conversation_override_count,
          owner_conversation_overrides_cleared)
        values(v_move,p.home_id,p_owner,p_agent,v_key,'manual','requested',p.location_kind,p.location_device_service_id,
          v_target_kind,v_target_device,p.home_epoch,p.placement_revision,'atum.agent-home/2.4',pf.preflight_id,
          accepted->'chosenModel',(accepted->>'catalogRevision')::bigint,(accepted->>'featureInventoryRevision')::bigint,
          coalesce(v_losses,array[]::text[]),(p_input->>'acceptCheckpointLoss')::boolean,
          (accepted->>'conversationOverrideCount')::integer,
          (accepted->>'conversationOverrideCount')::integer=0) returning * into m;
        update atum_private.agent_home_placements set active_move_id=v_move,updated_at=clock_timestamp()
          where home_id=p.home_id;
        result:=jsonb_build_object('_kind','progress')||atum_private.agent_home_owner_progress_json(p_owner,p_agent,m);
      end if;
    end if;
  end if;
  insert into atum_private.agent_home_owner_requests(owner_principal,agent_principal,operation,idempotency_key,request_hash,result)
    values(p_owner,p_agent,'request',v_key,v_hash,result);
  return result||jsonb_build_object('_platformSequence',atum_private.agent_home_platform_sequence_next(p_owner,p_agent));
end $fn$;

do $check$
begin
  if md5((select prosrc from pg_proc
      where oid=to_regprocedure('atum.agent_home_cloud_export_admit(uuid,uuid,jsonb,boolean)')))
      is distinct from '9e06470d270149f0eed7db4a563bb4b1' then
    raise exception '0332 failed: the installed export body is not the reviewed one';
  end if;
  if md5((select prosrc from pg_proc
      where oid=to_regprocedure('atum.agent_home_move_commit(uuid,uuid,jsonb)')))
      is distinct from '64deb2244a19c423dfdf6302e22d9a9f' then
    raise exception '0332 failed: the installed commit body is not the reviewed one';
  end if;
  if md5((select prosrc from pg_proc
      where oid=to_regprocedure('atum.agent_home_owner_move_request(uuid,uuid,jsonb)')))
      is distinct from '4086be3230d1c80acbeb64bb04386945' then
    raise exception '0332 failed: the installed request body is not the reviewed one';
  end if;
end $check$;

commit;
