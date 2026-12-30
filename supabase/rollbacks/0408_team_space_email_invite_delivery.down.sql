-- Rollback for 0408. Delivery state is derived data: notices are dropped and every row that is
-- sent, failed, or already past the provider boundary returns to the 0367 'cancelled' state with
-- its ciphertext purged (so an old worker can never send it) and its failure_code cleared (the
-- new CHECK ties failure_code to state='failed', and it is still installed when rows are rewritten).
-- Before running: pause the sender (ATUM_COMPANY_INVITE_MAIL_PAUSED=true) and let in-flight sweeps end.
-- Queued invite rows that never reached the provider keep their ciphertext: the pre-0408 schema has
-- no sender, so they simply wait and expire with their invite.
begin;
set local lock_timeout='10s';

drop function atum.company_email_invitation_create(uuid,uuid,uuid,bytea,integer,text,uuid,text,bytea,bytea,text);
drop function atum_private.company_email_invitation_known_repeat(uuid,uuid,uuid,bytea,integer,text,text,bytea);
drop function atum_private.company_email_target_budget(bytea,integer);
alter function atum.company_email_invitation_create_pre_0408(uuid,uuid,uuid,bytea,integer,text,uuid,text,bytea,bytea,text)
  rename to company_email_invitation_create;
grant execute on function atum.company_email_invitation_create(uuid,uuid,uuid,bytea,integer,text,uuid,text,bytea,bytea,text)
  to service_role;

drop function atum.company_invite_link_landing(text);
drop function atum.company_email_invitation_status(uuid,uuid,uuid);
drop function atum.company_email_invitation_deliver_finish(uuid,uuid,jsonb);
drop function atum.company_email_invitation_deliver_begin(uuid,uuid);
drop function atum.company_email_invitation_deliver_claim(uuid,integer);
drop function atum_private.company_email_outbox_cancel(uuid);
drop function atum_private.company_email_outbox_fail(uuid,text);
drop function atum_private.company_email_invite_reconcile(integer);
drop function atum_private.company_email_outbox_live(text,uuid,uuid);

delete from atum_private.company_email_invitation_outbox where kind='notice';
update atum_private.company_email_invitation_outbox
  set state='cancelled',failure_code=null,recipient_ciphertext=null,token_ciphertext=null,updated_at=clock_timestamp()
  where state in ('sent','failed') or (state='queued' and attempt_started_at is not null);

drop index atum_private.company_email_invitation_outbox_due;
alter table atum_private.company_email_invitation_outbox
  drop constraint company_email_outbox_notice_unique,
  drop constraint company_email_outbox_failed,
  drop constraint company_email_outbox_sent,
  drop constraint company_email_outbox_subject,
  drop constraint company_email_outbox_token,
  drop constraint company_email_outbox_recipient,
  drop constraint company_email_outbox_state,
  drop column failure_code,
  drop column provider_message_id,
  drop column sent_at,
  drop column attempt_started_at,
  drop column lease_owner,
  drop column directory_invitation,
  drop column kind;
alter table atum_private.company_email_invitation_outbox alter column invitation set not null;
alter table atum_private.company_email_invitation_outbox
  add check(state in ('queued','cancelled')),
  add check((state='queued')=(recipient_ciphertext is not null and token_ciphertext is not null));

commit;
