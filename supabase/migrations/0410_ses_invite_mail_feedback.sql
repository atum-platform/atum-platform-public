-- 0410: SES bounce / complaint feedback for Team Space invitation mail (the 0408 outbox).
--
-- SES (not this database) owns suppression: with the account-level suppression list on for BOUNCE and
-- COMPLAINT, an address that hard-bounced or complained is never mailed again (infra/aws/ses-invites,
-- docs/operations/team-space-invite-mail.md). What SES cannot do is tell the outbox. This records the
-- per-message feedback SES publishes (via SNS to the Shell) on the row that holds the provider message id,
-- idempotently, without touching the row's delivery state:
--
--   * `state` stays `sent` ("provider accepted; not inbox delivery"): the status read (wire schema 10) and
--     its closed failure codes are unchanged, so this adds no new oracle and no contract change. A later
--     contract bump may surface it to the inviter; until then it is operator/audit data.
--   * Only a kind and a time are stored. The recipient address never reaches this table from feedback (the
--     Shell reads the message id and kind from the signed SNS event and discards the rest).
--   * Precedence complaint > permanent bounce > transient bounce. A weaker or repeated event is a
--     `duplicate` no-op, so SNS redelivery, retries and out-of-order events cannot change a row twice.
--
-- Race: SES can publish a (simulated or real) bounce before `finish` has stored `provider_message_id`.
-- An id with no row is answered `unmatched`; the Shell then asks SNS to redeliver while the message is
-- young and acknowledges it once it is old (a send whose outcome was lost, `failed/unconfirmed`, has no id).
--
-- Lock order: this function takes only the outbox row (like `finish`), never a company/subject lock, so it
-- cannot invert the authority order documented in 0408.
begin;
set local lock_timeout='10s';

do $$ begin
  if to_regclass('atum_private.company_email_invitation_outbox') is null
    or to_regprocedure('atum.company_email_invitation_deliver_finish(uuid,uuid,jsonb)') is null then
    raise exception '0410 requires the 0408 invitation delivery state';
  end if;
end $$;

alter table atum_private.company_email_invitation_outbox
  add column feedback_kind text,
  add column feedback_at timestamptz,
  add constraint company_email_outbox_feedback_kind
    check(feedback_kind in ('bounce_transient','bounce_permanent','complaint')),
  add constraint company_email_outbox_feedback_pair check((feedback_kind is null)=(feedback_at is null)),
  add constraint company_email_outbox_feedback_sent check(feedback_kind is null or provider_message_id is not null);

-- The lookup key of every feedback event. SES message ids are unique per account; a partial unique index
-- also stops two rows ever claiming one provider id.
create unique index company_email_outbox_provider_message
  on atum_private.company_email_invitation_outbox(provider_message_id) where provider_message_id is not null;

create function atum.company_email_invitation_feedback_record(p_message_id text,p_kind text,p_at timestamptz)
returns text language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_row atum_private.company_email_invitation_outbox; v_rank integer; v_old integer;
begin
  if p_message_id is null or p_message_id !~ '^[A-Za-z0-9._=+-]{1,128}$'
    or p_kind is null or p_kind not in ('bounce_transient','bounce_permanent','complaint') then
    raise exception 'matrix_invalid';
  end if;
  select * into v_row from atum_private.company_email_invitation_outbox
    where provider_message_id=p_message_id for update;
  if not found then return 'unmatched'; end if;
  v_rank:=case p_kind when 'complaint' then 3 when 'bounce_permanent' then 2 else 1 end;
  v_old:=case v_row.feedback_kind when 'complaint' then 3 when 'bounce_permanent' then 2
    when 'bounce_transient' then 1 else 0 end;
  if v_rank<=v_old then return 'duplicate'; end if;
  update atum_private.company_email_invitation_outbox
    set feedback_kind=p_kind,
      -- A provider timestamp from the future (clock skew, a replayed or hostile value) is clamped.
      feedback_at=least(coalesce(p_at,clock_timestamp()),clock_timestamp()),
      updated_at=clock_timestamp()
    where id=v_row.id;
  return 'recorded';
end $$;

revoke all on function atum.company_email_invitation_feedback_record(text,text,timestamptz)
  from public,anon,authenticated;
grant execute on function atum.company_email_invitation_feedback_record(text,text,timestamptz) to service_role;

commit;
