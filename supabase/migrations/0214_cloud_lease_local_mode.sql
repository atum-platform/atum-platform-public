-- A cloud executor no longer holds the lease of an agent that answers `local`.
--
-- The bug class: two writers for one mode. 0179 made `answering_mode` the single switch for
-- where an agent answers (contract spec/cloud-answering/v1) and fenced the five LOCAL entry
-- points, so a Mac cannot lease, claim or begin for an agent that answers `cloud`. It left
-- atum.cloud_controller_lease unchanged on purpose (the C0 blast-radius rule), so nothing stops
-- the mirror case: the cloud controller holding the lease of a `local` agent. The desktop's
-- move to the cloud creates and trusts the cloud enrollment first and switches the mode last;
-- a move that stops in between leaves a `local` agent with an active trusted cloud enrollment,
-- and its controller acquires the lease and renews it every few seconds for as long as the
-- enrollment lives. Every Mac of the owner then sees the lease held elsewhere and stays
-- silent, while the cloud copy cannot answer either (its queue takes only `cloud` agents,
-- 0182). Seen in production on 2026-10-10: the owner's default assistant, `local`, with its
-- lease held by a kind='cloud' executor since 2026-10-09 14:39Z.
--
-- The fix mirrors 0179's local fences on the cloud side: one writer per mode.
--   * atum.cloud_controller_lease is 0209's body plus one guard, placed right after the
--     enrollment is loaded and validated: an `acquire` for an agent whose answering_mode is not
--     `cloud` deletes any lease row this cloud executor holds for that agent (so a Mac can take
--     it at once, without waiting up to 90 s for expiry), deletes this executor's matching
--     cloud_file_lease_attestations row (as the release branch does for a released term), and
--     returns {held:false, reason:'local_answering'}. The cloud controller
--     (atum-app packages/cloud-controller/src/provider/lease.ts) treats any held:false with a
--     [a-z_]{1,64} reason as a refusal: it logs it once and withdraws its term. The shell's
--     controller route passes the answer through unchanged.
--   * `release` is unchanged, and so is every answer for an agent that answers `cloud`.
--   * No new lock. The guard reads answering_mode after the owner serial (0159) this function
--     already takes first, and atum.matrix_agent_set_answering_mode takes that same owner serial
--     before it writes the mode, so the read sees either the mode before a switch that waits on
--     this transaction or the mode after a switch that committed. Taking 0179's answering
--     advisory lock here would invert the switch's order (advisory, then owner serial).
--   * Switching to `cloud` still needs the active trusted enrollment and then releases every
--     lease (0179); the controller's next acquire succeeds. Switching to `local` releases the
--     cloud holder's lease (0179), and from now on the controller cannot take it back.
--
-- Known consequence: device-service/1.1 home migration (Phase A, synthetic test agents only,
-- disabled in production) commits the cloud home under a cloud term BEFORE the Mac switches
-- the mode, so its commit is now refused (`commit_failed`, the Mac restores its writers).
-- Activating Phase A needs its own narrow exemption first.
--
-- Contract: spec/cloud-answering/v1 is a frozen, pinned pack and is not edited here; its
-- `unchanged_functions` list was already superseded for this function by 0209. The pinned
-- prosrc md5 in supabase/tests/0179_cloud_answering_mode.test.sql moves to this body.
-- Grants are 0209's. Rollback: supabase/rollbacks/0214_cloud_lease_local_mode.down.sql.
begin;

create or replace function atum.cloud_controller_lease(p_controller uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments; x atum.matrix_executors; r jsonb; access jsonb; old_token uuid; new_token uuid;
  v_generation bigint; readiness jsonb:=p_input->'readiness';
begin
  if p_input is null or jsonb_typeof(p_input)<>'object' or p_input->'protocol'<>'3'::jsonb
    or p_input->>'operation' not in ('acquire','release')
    or coalesce(p_input->>'executorId','') !~ '^[0-9a-fA-F-]{36}$'
    or (p_input->>'operation'='acquire' and (readiness is null or jsonb_typeof(readiness)<>'object'
      or coalesce(readiness->>'runtimeRevision','') !~ '^[a-f0-9]{10,64}$'
      or jsonb_typeof(readiness->'capabilities')<>'array' or coalesce((readiness->>'definitionRevision')::integer,0)<1
      or (readiness ? 'agentConversation' and readiness->'agentConversation' is distinct from 'true'::jsonb)
      or exists(select 1 from jsonb_object_keys(readiness) k where k not in ('runtimeRevision','capabilities','definitionRevision','agentConversation'))))
    or (p_input->>'operation'='release' and coalesce(p_input->>'leaseToken','') !~ '^[0-9a-fA-F-]{36}$')
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('operation','executorId','protocol','readiness','leaseToken'))
  then raise exception 'matrix_invalid'; end if;
  if not atum_private.cloud_owner_serial((select owner from atum_private.cloud_enrollments where executor=(p_input->>'executorId')::uuid and controller=p_controller)) then return jsonb_build_object('held',false,'reason','not_eligible'); end if;
  select * into e from atum_private.cloud_enrollments where executor=(p_input->>'executorId')::uuid and controller=p_controller for update;
  if not found or e.kind<>'cloud' or e.state<>'active' or e.trust<>'trusted' then return jsonb_build_object('held',false,'reason','not_eligible'); end if;
  -- 0214: one writer per answering mode. A cloud term exists only for an agent that answers in the cloud.
  if p_input->>'operation'='acquire' and not exists(select 1 from atum.matrix_agents m where m.principal=e.agent and m.answering_mode='cloud') then
    delete from atum_private.matrix_executor_leases l where l.agent=e.agent and l.executor=e.executor;
    delete from atum_private.cloud_file_lease_attestations a where a.agent=e.agent and a.executor=e.executor;
    return jsonb_build_object('held',false,'reason','local_answering');
  end if;
  access:=atum.cloud_entitlement(e.owner);
  if access->>'effective'='none' then return jsonb_build_object('held',false,'reason',coalesce(access->>'reason','entitlement_required')); end if;
  if not atum_private.cloud_consent_current(e.owner,e.kind,e.disclosure_version) then return jsonb_build_object('held',false,'reason','consent_required'); end if;
  if p_input->>'operation'='acquire' and not exists(select 1 from atum_private.cloud_runtime_revisions v
      where v.active and v.revision=readiness->>'runtimeRevision' and v.capabilities=readiness->'capabilities'
        and v.definition_revision=(readiness->>'definitionRevision')::integer)
  then return jsonb_build_object('held',false,'reason','upgrade_required'); end if;
  select * into x from atum.matrix_executors where id=e.executor for share;
  if x.state<>'active' or x.expires_at<=clock_timestamp() then return jsonb_build_object('held',false,'reason','not_eligible'); end if;
  select token into old_token from atum_private.matrix_executor_leases where agent=e.agent for share;
  r:=atum_private.matrix_executor_lease_selected(e.owner,jsonb_strip_nulls(jsonb_build_object('operation',p_input->>'operation','executorId',e.executor,'protocol',2,'leaseToken',p_input->>'leaseToken')),true,readiness);
  if p_input->>'operation'='release' then
    if not exists(select 1 from atum_private.matrix_executor_leases l where l.agent=e.agent and l.executor=e.executor
        and l.token=(p_input->>'leaseToken')::uuid) then
      delete from atum_private.cloud_file_lease_attestations a where a.agent=e.agent and a.executor=e.executor
        and a.lease_token=(p_input->>'leaseToken')::uuid;
    end if;
    return r;
  end if;
  if r->>'held'<>'true' then return r; end if;
  new_token:=(r->>'leaseToken')::uuid;
  insert into atum_private.cloud_file_lease_attestations(agent,executor,lease_token,runtime_revision,definition_revision,capabilities)
    values(e.agent,e.executor,new_token,readiness->>'runtimeRevision',(readiness->>'definitionRevision')::integer,readiness->'capabilities')
    on conflict(agent) do update set executor=excluded.executor,lease_token=excluded.lease_token,runtime_revision=excluded.runtime_revision,
      definition_revision=excluded.definition_revision,capabilities=excluded.capabilities,attested_at=clock_timestamp();
  return r;
end $$;

revoke all on function atum.cloud_controller_lease(uuid,jsonb) from public,anon,authenticated;
grant execute on function atum.cloud_controller_lease(uuid,jsonb) to service_role;

commit;
