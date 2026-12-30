-- Wave W2 follow-up (Migration 0645): Contacts Reach Unblock + Block-Status Read.
-- Closes the wire gap against 0643 (REQ-CONTACTS-AUTO-SIGNUP-01 & REQ-AGENT-DEFAULT-REACHABILITY-01)
-- where atum.agent_contact_block shipped without an unblock RPC or a block-status read RPC.
--
-- Objects added:
--   - atum.agent_contact_unblock(uuid, uuid, text, boolean)
--   - atum.agent_contact_blocks_list(uuid, uuid)
--
-- Standing invariants preserved:
--   - Client-trust: SECURITY DEFINER, pinned search_path = pg_catalog, pg_temp, service_role only,
--     zero direct client table grants.
--   - 0643 §6.5 lock order: owner-visitor advisory lock -> owner/agent principals FOR SHARE ->
--     assistants FOR SHARE -> agent_runtime FOR SHARE -> policy locks in ascending agent order.
--   - 0610 parity: unblocking clears agent_stranger_blocks only; never auto-reopens blocked
--     stranger sessions and never fabricates or auto-enables guest_contacts grants.
--
-- Rollback:
--   supabase/rollbacks/0645_contacts_agent_reach_unblock_v1.down.sql
begin;
set local lock_timeout = '5s';

-- ── 1. Predecessor & re-apply guard ──────────────────────────────────────────

do $guard$
begin
  if to_regclass('atum_private.agent_stranger_blocks') is null
     or to_regprocedure('atum.agent_contact_block(uuid,uuid,text,boolean)') is null then
    raise exception '0645 predecessor missing: migration 0643 (contacts reach v1) is required';
  end if;

  if to_regprocedure('atum.agent_contact_unblock(uuid,uuid,text,boolean)') is not null
     or to_regprocedure('atum.agent_contact_blocks_list(uuid,uuid)') is not null then
    raise exception '0645 behavior already installed';
  end if;
end $guard$;

-- ── 2. New atum.agent_contact_unblock ────────────────────────────────────────
-- Removes per-assistant (agent = p_agent) or all-assistants (every row for owner+visitor,
-- including global agent is null and all per-agent rows) blocks in atum_private.agent_stranger_blocks.
-- When p_unblock_all_assistants = false and a global (agent is null) block still exists,
-- blocked stays true, unblocked is false, and blockedAllAssistants is reported honestly as true.
create function atum.agent_contact_unblock(
  p_owner uuid,
  p_agent uuid,
  p_visitor_mxid text,
  p_unblock_all_assistants boolean default false
) returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_unblock_all boolean := coalesce(p_unblock_all_assistants, false);
  v_visitor_principal uuid;
  v_lock_agent uuid;
  v_cleared integer := 0;
  v_still_blocked_all boolean := false;
  v_still_blocked boolean := false;
begin
  if p_owner is null or p_agent is null
     or p_visitor_mxid is null
     or p_visitor_mxid !~ '^@[^[:space:],]{1,255}:[^[:space:],]{1,255}$'
     or p_visitor_mxid ~* '^@(agent|app)-' then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  -- Verify owner owns active (non-retired, non-erased) assistant BEFORE resolving visitor_mxid
  -- so non-owners cannot probe whether a visitor MXID exists.
  if not exists (
    select 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active'
  ) or not exists (
    select 1 from atum.principals where id = p_agent and kind = 'agent' and state = 'active'
  ) or not exists (
    select 1 from atum.assistants where owner_principal = p_owner and principal = p_agent and status = 'active'
  ) or not exists (
    select 1 from atum_private.agent_runtime where owner = p_owner and agent = p_agent and runtime = 'hermes'
  ) then
    raise exception 'matrix_denied';
  end if;

  -- Resolve visitor principal through the human + MAS identity join (matching 0643 agent_contact_block),
  -- with fallback to existing block rows owned by p_owner so a live block can never become un-unblockable.
  select h.principal into v_visitor_principal
    from atum_private.human_matrix_users h
    join atum.principals p on p.id = h.principal
    join atum.principal_identities pi
      on pi.principal = h.principal and pi.issuer = h.issuer and pi.subject = h.mas_user
   where h.issuer = 'https://auth.atumplatform.com/'
     and h.matrix_user = p_visitor_mxid
     and p.kind = 'human'
   limit 1;

  if v_visitor_principal is null then
    select b.visitor_principal into v_visitor_principal
      from atum_private.agent_stranger_blocks b
     where b.owner = p_owner
       and b.visitor_mxid = p_visitor_mxid
     limit 1;
  end if;

  if v_visitor_principal is null then
    raise exception 'matrix_not_found';
  end if;
  if v_visitor_principal = p_owner then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  -- Lock 1 (§6.5): owner-visitor advisory lock in the exact order used by 0643 agent_contact_block.
  perform pg_advisory_xact_lock(
    hashtextextended('atum.owner-visitor:' || p_owner::text || ':' || v_visitor_principal::text, 0)
  );

  -- Locks 2-3 (§6.5): lifecycle fence against concurrent retirement or erasure.
  perform 1
    from atum.principals
   where id = p_owner and kind = 'human' and state = 'active'
     for share;
  if not found then
    raise exception 'matrix_denied';
  end if;

  perform 1
    from atum.principals
   where id = p_agent and kind = 'agent' and state = 'active'
     for share;
  if not found then
    raise exception 'matrix_denied';
  end if;

  perform 1
    from atum.assistants
   where owner_principal = p_owner and principal = p_agent and status = 'active'
     for share;
  if not found then
    raise exception 'matrix_denied';
  end if;

  perform 1
    from atum_private.agent_runtime
   where owner = p_owner and agent = p_agent and runtime = 'hermes'
     for share;
  if not found then
    raise exception 'matrix_denied';
  end if;

  -- Match 0643 agent_contact_block's policy lock set and order after the lifecycle fence.
  for v_lock_agent in
    select p_agent as ag
    union
    select gc.agent from atum_private.guest_contacts gc
     where v_unblock_all and gc.owner = p_owner and gc.mxid = p_visitor_mxid
    order by ag
  loop
    perform pg_advisory_xact_lock(
      hashtextextended('atum.agent-public-access:' || v_lock_agent::text, 0)
    );
  end loop;

  -- Clear matching block row(s) only; never mutate stranger_sessions or guest_contacts.
  if v_unblock_all then
    delete from atum_private.agent_stranger_blocks b
     where b.owner = p_owner
       and (b.visitor_principal = v_visitor_principal or b.visitor_mxid = p_visitor_mxid);
  else
    delete from atum_private.agent_stranger_blocks b
     where b.owner = p_owner
       and b.agent = p_agent
       and (b.visitor_principal = v_visitor_principal or b.visitor_mxid = p_visitor_mxid);
  end if;
  get diagnostics v_cleared = row_count;

  -- Report residual block status honestly (e.g. if a global agent is null block still applies).
  select exists (
    select 1 from atum_private.agent_stranger_blocks b
     where b.owner = p_owner
       and b.agent is null
       and (b.visitor_principal = v_visitor_principal or b.visitor_mxid = p_visitor_mxid)
  ) into v_still_blocked_all;

  select exists (
    select 1 from atum_private.agent_stranger_blocks b
     where b.owner = p_owner
       and (b.agent is null or b.agent = p_agent)
       and (b.visitor_principal = v_visitor_principal or b.visitor_mxid = p_visitor_mxid)
  ) into v_still_blocked;

  return jsonb_build_object(
    'blocked', v_still_blocked,
    'unblocked', not v_still_blocked,
    'visitorMxid', p_visitor_mxid,
    'blockedAllAssistants', v_still_blocked_all,
    'clearedRows', v_cleared
  );
end $$;

-- ── 3. New atum.agent_contact_blocks_list ────────────────────────────────────
-- Returns active blocked contact entries scoped strictly to p_owner affecting p_agent
-- (both per-assistant agent = p_agent and global agent is null rows).
create function atum.agent_contact_blocks_list(
  p_owner uuid,
  p_agent uuid
) returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_blocks jsonb;
begin
  if p_owner is null or p_agent is null then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  if not exists (
    select 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active'
  ) or not exists (
    select 1 from atum.principals where id = p_agent and kind = 'agent' and state = 'active'
  ) or not exists (
    select 1 from atum.assistants where owner_principal = p_owner and principal = p_agent and status = 'active'
  ) or not exists (
    select 1 from atum_private.agent_runtime where owner = p_owner and agent = p_agent and runtime = 'hermes'
  ) then
    raise exception 'matrix_denied';
  end if;

  select coalesce(
    jsonb_agg(
      jsonb_build_object(
        'visitorMxid', b.visitor_mxid,
        'visitorPrincipal', b.visitor_principal,
        'blockAllAssistants', (b.agent is null),
        'blockedAt', b.created_at
      )
      order by b.created_at desc, b.id asc
    ),
    '[]'::jsonb
  ) into v_blocks
  from atum_private.agent_stranger_blocks b
  where b.owner = p_owner
    and (b.agent is null or b.agent = p_agent);

  return jsonb_build_object('blocks', v_blocks);
end $$;

-- ── 4. Least-privilege ACLs (zero client/service table grant changes) ────────

revoke all on function
  atum.agent_contact_unblock(uuid, uuid, text, boolean),
  atum.agent_contact_blocks_list(uuid, uuid)
from public, anon, authenticated, service_role, atum_ratelimit_preparer, ledger_service, atum_drive_ingress;

grant execute on function
  atum.agent_contact_unblock(uuid, uuid, text, boolean),
  atum.agent_contact_blocks_list(uuid, uuid)
to service_role;

notify pgrst, 'reload schema';
commit;
