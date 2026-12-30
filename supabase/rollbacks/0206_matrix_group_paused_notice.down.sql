-- Operational rollback: stop the new native path/route first, then deny all RPCs.
-- Retain the function, schema and immutable reservations. Erasing pending device
-- bindings while an old publisher can retry would resurrect duplicate sends.
-- Re-enable only by an explicitly approved service_role EXECUTE grant after
-- native support and each pending Matrix effect have been reconciled.
begin;
revoke execute on function atum.matrix_group_notice(uuid,jsonb) from service_role;
commit;
