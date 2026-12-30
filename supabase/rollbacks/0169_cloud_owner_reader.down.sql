-- Operational rollback disables the reader authority without erasing owner bindings,
-- sessions, disclosure evidence, or revocation fences that are needed for recovery.
begin;
update atum_private.cloud_disclosures set active=false where kind='owner_reader';
commit;
