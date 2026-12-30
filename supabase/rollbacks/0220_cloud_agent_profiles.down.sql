-- Rollback for 0220. Canonical profile changes already written remain
-- ordinary assistant/definition state and are intentionally not reverted.
begin;

drop function atum.cloud_controller_agent_profiles(uuid,uuid,text,jsonb);
drop function atum.matrix_agent_profiles(uuid,uuid,jsonb);
drop function atum_private.agent_profiles(uuid,uuid,jsonb,uuid,boolean);
drop function atum_private.cloud_agent_profile(jsonb);

commit;
