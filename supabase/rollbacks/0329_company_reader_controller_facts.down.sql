-- Rollback for 0329. The v1/v4 contracts and 0320-0326 surfaces remain.
begin;
set local lock_timeout='10s';

drop function if exists atum.company_board_reminder_commit_v11(uuid,text,jsonb);
drop function if exists atum.company_board_reminders_v11(uuid,text,uuid);
drop function if exists atum_private.company_board_reminder_claim_token(uuid,bigint,uuid);
drop function if exists atum_private.company_board_reminder_recipients_audience_v11(uuid,uuid,jsonb);
alter table atum_private.company_board_reminder_occurrences
  drop constraint if exists company_board_reminder_claim_shape,
  drop column if exists claimed_at,
  drop column if exists claim_expires_at,
  drop column if exists claim_generation,
  drop column if exists claim_controller;

drop function if exists atum.company_project_reader_checkpoint_record_v41(uuid,text,uuid,jsonb);
drop function if exists atum.company_project_reader_checkpoint_read_v41(uuid,text,uuid,jsonb);
drop function if exists atum.company_project_reader_checkpoint_source_v41(uuid,text,uuid,jsonb);
drop function if exists atum.company_project_reader_snapshot_v41(uuid,text,uuid,jsonb);
drop function if exists atum_private.company_project_reader_binding_v41(uuid,text,uuid,jsonb,text[]);
drop table if exists atum_private.company_project_reader_source_checkpoints;

commit;
