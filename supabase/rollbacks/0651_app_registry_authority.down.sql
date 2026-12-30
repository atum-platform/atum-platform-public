-- Prepared rollback for 0651 (Plug-and-Play Wave B, Slice B1): removes the registry
-- functions, the eight registry tables and the role atum_app_registry_authority.
--
-- Refuses, changing nothing, when:
--   - 0651 is not applied (also what a second run meets);
--   - any registry table holds a row. Documents, approvals, withdrawals, evidence,
--     promotion records and registry actions are insert-only audit history; an operator who
--     really means to discard them exports and empties them deliberately first.
--
-- Kept on purpose: rows 0651's functions wrote to tables that predate it (atum.apps,
-- atum.app_versions, the 0318 look tables). With every registry table empty there are none
-- from a committed promotion; an icon approved through app_icon_approve stays approved.
--
-- B3 reports an unavailable metadata read for content-addressed icons after rollback.
-- Re-running
-- supabase/migrations/0651_app_registry_authority.sql afterwards re-applies 0651 cleanly.
begin;
set local lock_timeout = '5s';

do $$
declare
  t text;
  n bigint;
begin
  if to_regclass('atum_private.app_registration_documents') is null
    or to_regprocedure('atum.app_registry_resolve(text)') is null then
    raise exception '0651 rollback refused: 0651 is not applied';
  end if;
  -- Hold the same locks DROP needs before testing emptiness. Otherwise a writer
  -- can commit audit history after its table was counted and before DROP runs.
  lock table atum_private.app_registration_approval_withdrawals,
    atum_private.app_registration_approvals, atum_private.app_registration_documents,
    atum_private.app_attestation_evidence, atum_private.app_agent_sources,
    atum_private.app_catalog_placeholders, atum_private.app_promotion_records,
    atum_private.app_registry_actions in access exclusive mode;
  foreach t in array array[
    'app_registration_approval_withdrawals','app_registration_approvals','app_registration_documents',
    'app_attestation_evidence','app_agent_sources','app_catalog_placeholders','app_promotion_records',
    'app_registry_actions'] loop
    execute format('select count(*) from atum_private.%I', t) into n;
    if n > 0 then
      raise exception '0651 rollback refused: atum_private.% holds % row(s)', t, n;
    end if;
  end loop;
end $$;

drop function
  atum.app_registry_resolve(text),
  atum.app_registry_active(),
  atum.look_assets_exist(text[]),
  atum.app_agent_sources_read(),
  atum.app_catalog_placeholders_read(),
  atum.app_registry_reserve(text, uuid, text, text),
  atum.app_registry_document_put(text, uuid, text, text),
  atum.app_registry_document_get(text),
  atum.app_registry_draft_put(text, uuid, jsonb),
  atum.app_registry_version_read(uuid),
  atum.app_attestation_evidence_put(text, uuid, text, text),
  atum.app_attestation_evidence_get(text),
  atum.app_registry_approval_bind(text, uuid, text, text),
  atum.app_registry_approval_require_current(uuid, uuid, text),
  atum.app_registry_approval_withdraw(text, uuid, uuid, text),
  atum.app_icon_approve(text, uuid, uuid, jsonb),
  atum.look_pack_restore(text, uuid, uuid, integer, integer),
  atum.app_agent_sources_put(text, uuid, uuid, jsonb),
  atum.app_catalog_placeholders_put(text, jsonb),
  atum.app_promotion_record_append(text, uuid, text, uuid, text, jsonb),
  atum.app_promotion_record_read(uuid),
  atum.app_promotion_record_by_operation(uuid);

drop function
  atum_private.app_registry_projection(atum.apps),
  atum_private.app_registry_declarations(uuid, uuid),
  atum_private.app_registry_current_approval(uuid, uuid),
  atum_private.app_registry_statement(text),
  atum_private.app_registry_require_not_revoked(uuid),
  atum_private.app_registry_label(text),
  atum_private.app_registry_sha256(text),
  atum_private.app_registry_json_string(jsonb, text);

-- Dropping a table drops its triggers; the two trigger functions go after the tables.
drop table
  atum_private.app_registration_approval_withdrawals,
  atum_private.app_registration_approvals,
  atum_private.app_agent_sources,
  atum_private.app_catalog_placeholders,
  atum_private.app_promotion_records,
  atum_private.app_registry_actions,
  atum_private.app_attestation_evidence,
  atum_private.app_registration_documents;

drop function
  atum_private.app_registry_insert_only(),
  atum_private.app_promotion_unsigned_cannot_commit();

revoke usage on schema atum from atum_app_registry_authority;
-- Memberships granted to operator logins go with the role.
drop role atum_app_registry_authority;

commit;
