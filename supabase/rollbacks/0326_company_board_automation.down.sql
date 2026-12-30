begin;
set local lock_timeout='10s';

drop trigger if exists company_board_reminders_card_change on atum_private.company_board_cards;
drop trigger if exists company_board_checkpoint_channel_insert on atum_private.company_channels;
drop function if exists atum.company_board_reminder_commit(uuid,text,jsonb);
drop function if exists atum.company_board_reminders(uuid,text,uuid);
drop function if exists atum_private.company_board_reminders_sync();
drop function if exists atum_private.company_board_reminder_permitted_at(jsonb,timestamptz);
drop function if exists atum_private.company_board_overdue_at(jsonb,timestamptz);
drop function if exists atum.company_board_evidence(uuid,text,jsonb,jsonb);
drop function if exists atum_private.company_board_verified_event_valid(jsonb,jsonb);
drop function if exists atum.company_board_work(uuid,text,uuid,uuid);
drop function if exists atum_private.company_board_work_item_current(uuid,uuid,uuid);
drop function if exists atum_private.company_board_reminder_recipients_current(uuid,uuid,jsonb);
drop function if exists atum_private.company_board_ai_binding(uuid);
drop function if exists atum_private.company_board_checkpoint_ensure();
drop table atum_private.company_board_reminder_occurrences;
drop table atum_private.company_board_evidence_requests;
drop table atum_private.company_board_channel_checkpoints;

commit;
