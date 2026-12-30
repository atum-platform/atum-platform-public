-- Rollback of 0410: feedback is audit data only, so dropping it loses no delivery state.
begin;
set local lock_timeout='10s';
drop function if exists atum.company_email_invitation_feedback_record(text,text,timestamptz);
drop index if exists atum_private.company_email_outbox_provider_message;
alter table atum_private.company_email_invitation_outbox
  drop constraint if exists company_email_outbox_feedback_sent,
  drop constraint if exists company_email_outbox_feedback_pair,
  drop constraint if exists company_email_outbox_feedback_kind,
  drop column if exists feedback_at,
  drop column if exists feedback_kind;
commit;
