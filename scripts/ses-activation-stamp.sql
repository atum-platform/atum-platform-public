-- Operator step of the SES activation (docs/operations/team-space-invite-mail.md, "Activation", step 7).
-- After scripts/ses-activation-probe.mjs has sent a simulator mail, this records that mail's SES MessageId on ONE
-- queued outbox row of a DISPOSABLE company, as if the sender had delivered it, so the real feedback path
-- (SES -> SNS -> Shell -> feedback_record) has a row to land on. The sender stays paused throughout: this never
-- sends, and the row stops being `queued`, so it can never be claimed.
--
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -v company=<uuid> -v outbox=<uuid> -v message=<MessageId> \
--        -f scripts/ses-activation-stamp.sql
--
-- Refuses (rolls back, changes nothing) unless the company's name starts with 'SES activation test', the row is
-- a still-queued, never-attempted email invite of that company, and the id has the SES MessageId shape.
\set ON_ERROR_STOP on
begin;
with stamped as (
  update atum_private.company_email_invitation_outbox o
    set state='sent',sent_at=clock_timestamp(),provider_message_id=:'message',
      recipient_ciphertext=null,token_ciphertext=null,lease_owner=null,lease_until=null,updated_at=clock_timestamp()
    where o.id=:'outbox'::uuid and o.state='queued' and o.kind='invite' and o.attempt_started_at is null
      and :'message' ~ '^[A-Za-z0-9._=+-]{1,128}$'
      and exists(select 1 from atum_private.company_invite_links l
        join atum_private.company_workspaces w on w.principal=l.company
        where l.id=o.invitation and l.company=:'company'::uuid and l.binding_kind='email'
          and w.display_name like 'SES activation test%')
    returning 1)
select (count(*)=1) as stamped_one from stamped \gset
\if :stamped_one
  commit;
  \echo stamped
\else
  rollback;
  do $$ begin raise exception 'ses-activation-stamp refused: nothing changed'; end $$;
\endif
