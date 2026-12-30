-- Roll back negotiated company-board/1.1 authority only while it is unused.
-- The frozen /1 functions were never replaced and need no body restoration.
begin;
set local lock_timeout='10s';

do $guard$
begin
  if to_regclass('atum_private.company_board_requests_v11') is null
    or to_regclass('atum_private.company_board_evidence_v11_requests') is null
    or to_regclass('atum_private.company_board_notification_occurrences') is null
    or not exists(select 1 from information_schema.columns
      where table_schema='atum_private' and table_name='company_board_cards' and column_name='priority')
    or not exists(select 1 from pg_trigger where tgrelid='atum_private.company_board_events'::regclass
      and tgname='company_board_notifications_enqueue_v11' and not tgisinternal)
  then raise exception '0351 rollback refused: migration is absent or partial'; end if;
  if exists(
    select 1 from (values
      ('atum.company_board_activity_v11(uuid,uuid,jsonb)','4fea5a45aa4a0f30207cbfb5b30fe05c'),
      ('atum.company_board_card_read_v11(uuid,uuid,uuid)','d0faf49abe1d4219167be75c6152e18b'),
      ('atum.company_board_command_v11(uuid,uuid,jsonb)','9b3a35e4e90dadafbe1aaaff62ff977f'),
      ('atum.company_board_evidence_v11(uuid,text,jsonb,jsonb)','479d25d3c4246fc5509acff6a1d3ef58'),
      ('atum.company_board_list_v11(uuid,uuid,jsonb)','709d4991aa2e3ed8d635e371f533600e'),
      ('atum.company_board_notification_commit_v11(uuid,text,jsonb)','6908f48547ab939c5db0b11d134b9348'),
      ('atum.company_board_notifications_v11(uuid,text,uuid)','96f0ba5e45f1d6f6e2838b375ece6e79'),
      ('atum.company_board_search_v11(uuid,uuid,jsonb)','1c7cf9a0b25343c56a769004fa6f844b'),
      ('atum_private.company_board_activity_event_document_v11(uuid,atum_private.company_board_cards,atum_private.company_board_events)','9fc61e11a4eaa16a8c7159fbd19be1eb'),
      ('atum_private.company_board_actor_valid_v11(jsonb)','f51bd58e53571500825e9d545adaf1ae'),
      ('atum_private.company_board_attachments_current_v11(uuid,atum_private.company_board_cards,jsonb)','57b39d43112227238b46d7ffc6ee7cad'),
      ('atum_private.company_board_attachments_valid_v11(jsonb)','771430bc65354259f47b82ae4e0c8b77'),
      ('atum_private.company_board_card_document_v11(uuid,uuid,uuid)','ace44d78b1c0a47fb233acbce6c96069'),
      ('atum_private.company_board_checklist_apply_v11(jsonb,jsonb,jsonb,timestamptz)','a3f0c52d55bda7d57789546ce19e5fe9'),
      ('atum_private.company_board_checklist_from_draft_v11(jsonb)','5f4db9a652243c118eb9376b06dc7520'),
      ('atum_private.company_board_checklist_text_v11(jsonb)','59c6e345cbf635ce9f097d8487e2c639'),
      ('atum_private.company_board_checklist_valid_v11(jsonb)','18ccabcdb571b9b2b0127b6e67e06974'),
      ('atum_private.company_board_conflict_v11(uuid,uuid,uuid,bigint)','8d3514709236c4e37919138a536a1ae8'),
      ('atum_private.company_board_current_field_v11(atum_private.company_board_cards,text)','368da177a07dca08170bff6c99048011'),
      ('atum_private.company_board_event_sources_v11(atum_private.company_board_events)','a2cce5ad65e3c2514fb1bc0d120c9536'),
      ('atum_private.company_board_extension_provenance_valid_v11(jsonb)','2f762fc5a3cac66e8173f04e5cd97fae'),
      ('atum_private.company_board_file_current_v11(uuid,atum_private.company_board_cards,jsonb)','e99d57b9659a8fda1ca83cda99d19d8f'),
      ('atum_private.company_board_file_ref_valid_v11(jsonb)','075710be65a254e0da1d07b3948b9520'),
      ('atum_private.company_board_notification_add_v11(atum_private.company_board_events,atum_private.company_board_cards,uuid,text,jsonb,jsonb)','1a99cfd2d562a96f145921abd9e45170'),
      ('atum_private.company_board_notification_claim_token_v11(uuid,bigint,uuid)','269eb933c4a5ce1e06752e0b3d60bfa4'),
      ('atum_private.company_board_notification_current_v11(atum_private.company_board_notification_occurrences)','2ddaabcb0790ca8b50f2924887270208'),
      ('atum_private.company_board_notifications_enqueue_v11()','d448df82a855ff266ee948a4cc7137f1'),
      ('atum_private.company_board_search_sync_v11()','8ebff5e2fef8c2bb2984af76b3b873e1'),
      ('atum_private.company_board_undo_availability_v11(uuid,atum_private.company_board_cards,atum_private.company_board_events)','8a96797de7758ff96d5bbec68b59f0dd')
    ) expected(signature,body_md5)
    left join pg_proc p on p.oid=to_regprocedure(expected.signature)
    where p.oid is null or md5(p.prosrc)<>expected.body_md5
  ) then raise exception '0351 rollback refused: successor function body changed'; end if;
  if exists(select 1 from atum_private.company_board_requests_v11)
    or exists(select 1 from atum_private.company_board_evidence_v11_requests)
    or exists(select 1 from atum_private.company_board_notification_occurrences)
    or exists(select 1 from atum_private.company_board_cards
      where priority<>'normal' or checklist<>'[]'::jsonb or attachments<>'[]'::jsonb)
    or exists(select 1 from atum_private.company_board_events e
      where e.operation in ('checklist','attachment') or exists(
        select 1 from jsonb_array_elements(e.changes) change
        where change->>'field' in ('priority','checklist','attachments')))
  then raise exception '0351 rollback refused: durable 1.1 board or attention state exists'; end if;
end
$guard$;

drop trigger company_board_notifications_enqueue_v11 on atum_private.company_board_events;
drop trigger company_board_search_sync_v11 on atum_private.company_board_cards;

drop function atum.company_board_notification_commit_v11(uuid,text,jsonb);
drop function atum.company_board_notifications_v11(uuid,text,uuid);
drop function atum.company_board_evidence_v11(uuid,text,jsonb,jsonb);
drop function atum.company_board_activity_v11(uuid,uuid,jsonb);
drop function atum.company_board_command_v11(uuid,uuid,jsonb);
drop function atum.company_board_search_v11(uuid,uuid,jsonb);
drop function atum.company_board_list_v11(uuid,uuid,jsonb);
drop function atum.company_board_card_read_v11(uuid,uuid,uuid);

drop function atum_private.company_board_notification_claim_token_v11(uuid,bigint,uuid);
drop function atum_private.company_board_notification_current_v11(
  atum_private.company_board_notification_occurrences);
drop function atum_private.company_board_notifications_enqueue_v11();
drop function atum_private.company_board_notification_add_v11(
  atum_private.company_board_events,atum_private.company_board_cards,uuid,text,jsonb,jsonb);
drop function atum_private.company_board_event_sources_v11(atum_private.company_board_events);
drop table atum_private.company_board_notification_occurrences;
drop table atum_private.company_board_evidence_v11_requests;
drop table atum_private.company_board_requests_v11;

drop function atum_private.company_board_activity_event_document_v11(
  uuid,atum_private.company_board_cards,atum_private.company_board_events);
drop function atum_private.company_board_undo_availability_v11(
  uuid,atum_private.company_board_cards,atum_private.company_board_events);
drop function atum_private.company_board_conflict_v11(uuid,uuid,uuid,bigint);
drop function atum_private.company_board_current_field_v11(atum_private.company_board_cards,text);
drop function atum_private.company_board_attachments_current_v11(
  uuid,atum_private.company_board_cards,jsonb);
drop function atum_private.company_board_file_current_v11(uuid,atum_private.company_board_cards,jsonb);
drop function atum_private.company_board_checklist_apply_v11(jsonb,jsonb,jsonb,timestamptz);
drop function atum_private.company_board_checklist_from_draft_v11(jsonb);
drop function atum_private.company_board_card_document_v11(uuid,uuid,uuid);
drop function atum_private.company_board_search_sync_v11();

drop index atum_private.company_board_cards_search_v11_idx;
drop index atum_private.company_board_cards_priority_v11_idx;
alter table atum_private.company_board_cards
  drop constraint company_board_cards_extension_provenance_v11_check,
  drop constraint company_board_cards_attachments_v11_check,
  drop constraint company_board_cards_checklist_v11_check,
  drop column search_document,
  drop column extension_provenance,
  drop column attachments,
  drop column checklist,
  drop column priority;

alter table atum_private.company_board_events
  drop constraint company_board_events_operation_check,
  drop constraint company_board_events_changes_check,
  add constraint company_board_events_operation_check
    check(operation in ('create','patch','accept','archive','undo','derive','remind')),
  add constraint company_board_events_changes_check
    check(jsonb_typeof(changes)='array' and jsonb_array_length(changes) between 1 and 8);
alter table atum_private.company_board_requests
  drop constraint company_board_requests_operation_check,
  add constraint company_board_requests_operation_check
    check(operation in ('create','patch','accept','archive','undo'));

drop function atum_private.company_board_extension_provenance_valid_v11(jsonb);
drop function atum_private.company_board_checklist_text_v11(jsonb);
drop function atum_private.company_board_attachments_valid_v11(jsonb);
drop function atum_private.company_board_checklist_valid_v11(jsonb);
drop function atum_private.company_board_file_ref_valid_v11(jsonb);
drop function atum_private.company_board_actor_valid_v11(jsonb);

commit;
