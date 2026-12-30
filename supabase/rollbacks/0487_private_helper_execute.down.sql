-- Restore exactly the PUBLIC EXECUTE removed by 0487; no other ACL changes.
begin;
grant execute on function
  atum_private.retire_private_advisory_owner_delete(),
  atum_private.private_advisory_context_text(text),
  atum_private.bump_private_advisory_context(),
  atum_private.private_advisory_assert_owner(uuid,uuid),
  atum_private.assert_private_advisory_roster(uuid),
  atum_private.enforce_private_advisory_conversation_roster(),
  atum_private.enforce_private_advisory_member_roster(),
  atum_private.private_advisory_human_guard(),
  atum_private.reclaim_expired_private_advisory_leases(),
  atum_private.agent_sweep_suppress_offer(uuid,text),
  atum_private.agent_sweep_settle_valid(jsonb),
  atum_private.agent_sweep_settle(uuid,uuid,text,jsonb)
  to public;
commit;
