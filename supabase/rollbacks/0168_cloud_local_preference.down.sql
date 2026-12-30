-- Operational rollback: disable selection, preserve durable host bindings,
-- attempt observations, generations and term fences. Do not recreate old terms
-- or erase a committed preference/claim history. Installed native clients can
-- continue sending their frozen optional field.
begin;
update atum_private.matrix_lease_selection_policy set enabled=false where singleton;
commit;
