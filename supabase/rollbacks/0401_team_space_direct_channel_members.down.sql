-- Restore the previous API surface. Existing active memberships remain valid.
begin;
set local lock_timeout = '5s';
drop function atum.company_channel_command_v15(uuid,uuid,uuid,jsonb);
drop table atum_private.company_channel_v15_requests;
commit;
