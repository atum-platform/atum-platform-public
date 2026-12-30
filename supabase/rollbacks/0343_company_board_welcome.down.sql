-- Roll back 0343's seeding behavior and private welcome marker. The three
-- ordinary cards and their append-only create events are durable user-visible
-- receipts and are intentionally preserved. A later reapply recognizes their
-- deterministic ids and restores the marker without duplicating them. The
-- parent-owned cascade repair also remains: without it those retained receipts
-- would make a later whole-company teardown impossible.
begin;
set local lock_timeout='10s';

do $guard$
begin
  if not exists(select 1 from information_schema.columns
      where table_schema='atum_private' and table_name='company_board_cards'
        and column_name='welcome' and data_type='boolean' and is_nullable='NO')
    or to_regprocedure('atum_private.company_board_card_document_pre_0343(uuid,uuid,uuid)') is null
    or to_regprocedure('atum_private.company_board_command_pre_0343(uuid,uuid,jsonb)') is null
    or not exists(select 1 from pg_trigger
      where tgrelid='atum_private.company_boards'::regclass
        and tgname='company_board_welcome_seed' and not tgisinternal) then
    raise exception '0343 rollback refused: migration is absent or partial';
  end if;
  if md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum_private.company_board_welcome_locale(uuid)')))
        is distinct from '04c82432c9037ed612cecf92c23ab8af'
    or md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum_private.company_board_welcome_copy(text,text)')))
        is distinct from '542cc3acecf7aac8146f304cacde064b'
    or md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum_private.company_board_card_document(uuid,uuid,uuid)')))
        is distinct from 'bdd8be34712f9d2272fb5448ed2ad1e4'
    or md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum_private.company_board_welcome_archive(uuid,uuid,jsonb)')))
        is distinct from '934af7003b2ecee9605303a3784c3d9a'
    or md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum.company_board_command(uuid,uuid,jsonb)')))
        is distinct from 'a8f21d92882c0c88d6f9efa59420d546'
    or md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum_private.company_board_welcome_seed(uuid)')))
        is distinct from '839408237ba7faed65ceef3d3cbe5b76'
    or md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum_private.company_board_welcome_seed_trigger()')))
        is distinct from '14418b1e04cff44a8dff6cf1c71b529c'
    or md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum_private.company_board_append_only()')))
        is distinct from '066dc6b7114200c22bc22fb4a42425ce'
    or md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum_private.company_board_card_document_pre_0343(uuid,uuid,uuid)')))
        is distinct from 'bf1674691e66798b7061ed9bce80e89d'
    or md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum_private.company_board_command_pre_0343(uuid,uuid,jsonb)')))
        is distinct from '86649957a009c62221e6ce7d9c559c05' then
    raise exception '0343 rollback refused: successor or predecessor bodies changed';
  end if;
  if (select count(*) from pg_constraint where conname=any(array[
      'company_board_cards_company_board_fkey',
      'company_board_card_members_company_card_fkey',
      'company_board_evidence_company_card_fkey',
      'company_board_events_company_board_fkey',
      'company_board_events_company_card_fkey',
      'company_board_requests_company_card_fkey',
      'company_board_suppressions_company_card_fkey',
      'company_board_suppressions_event_fkey',
      'company_board_channel_checkpoints_company_board_fkey',
      'company_board_evidence_requests_company_board_fkey',
      'company_board_evidence_requests_company_card_fkey',
      'company_board_reminder_occurrences_company_board_fkey',
      'company_board_reminder_occurrences_company_card_fkey']) and confdeltype='c')<>13 then
    raise exception '0343 rollback refused: board teardown cascade changed';
  end if;
end
$guard$;

drop trigger company_board_welcome_seed on atum_private.company_boards;
drop function atum_private.company_board_welcome_seed_trigger();
drop function atum_private.company_board_welcome_seed(uuid);

drop function atum.company_board_command(uuid,uuid,jsonb);
drop function atum_private.company_board_welcome_archive(uuid,uuid,jsonb);
alter function atum_private.company_board_command_pre_0343(uuid,uuid,jsonb)
  set schema atum;
alter function atum.company_board_command_pre_0343(uuid,uuid,jsonb)
  rename to company_board_command;

drop function atum_private.company_board_card_document(uuid,uuid,uuid);
alter function atum_private.company_board_card_document_pre_0343(uuid,uuid,uuid)
  rename to company_board_card_document;

drop function atum_private.company_board_welcome_copy(text,text);
drop function atum_private.company_board_welcome_locale(uuid);
alter table atum_private.company_board_cards drop column welcome;

revoke all on function atum_private.company_board_card_document(uuid,uuid,uuid),
  atum.company_board_command(uuid,uuid,jsonb)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.company_board_command(uuid,uuid,jsonb) to service_role;

commit;
