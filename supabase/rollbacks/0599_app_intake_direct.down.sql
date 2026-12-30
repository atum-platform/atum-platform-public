-- Roll back after withdrawing any direct-intake registrations and Shell callers.
begin;
drop function atum.prune_app_intake_sessions();
drop function atum.app_bot_intake_redeem(uuid, uuid, uuid, text, text, uuid, integer, uuid, text);
drop function atum.app_bot_intake_provider(uuid, uuid, uuid, text, text, text, boolean);
drop function atum.app_bot_intake_issue(uuid, uuid, uuid, text, text, uuid, text);
drop function atum.app_bot_intake_setup(uuid, uuid, uuid, text);
drop function atum_private.app_intake_current(uuid, uuid, uuid, text);
drop function atum_private.app_intake_link(uuid, uuid, uuid, text);
drop function atum_private.app_intake_binding(atum_private.app_intake_sessions);
drop function atum_private.app_intake_random();
drop table atum_private.app_intake_sessions;
commit;
