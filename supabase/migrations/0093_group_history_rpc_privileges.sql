-- 0087 recreates the three history RPCs even when 0074 is held out.
-- CREATE OR REPLACE preserves existing ACLs, but newly created functions inherit
-- PUBLIC EXECUTE. Reassert 0074's intended ACLs independently of its rollout.
revoke all on function atum.desktop_emit_p2p_history_change(
  text, uuid, uuid, bigint, text, jsonb, uuid, bigint, timestamptz, boolean
) from public, anon, authenticated, service_role;
revoke all on function atum.desktop_backfill_p2p_history(integer)
  from public, anon, authenticated;
grant execute on function atum.desktop_backfill_p2p_history(integer) to service_role;
revoke all on function atum.desktop_p2p_history_sync_v1(uuid, uuid, uuid, integer)
  from public, anon, authenticated;
grant execute on function atum.desktop_p2p_history_sync_v1(uuid, uuid, uuid, integer)
  to service_role;
