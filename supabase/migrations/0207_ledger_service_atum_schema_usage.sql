-- The gateway connects as ledger_service and calls the atum functions it was granted
-- (0159 atum.cloud_model_grant_check, cloud_admission_model_reserve, cloud_admission_charge,
-- and the Store/pet bindings). Execute without schema usage is unusable: every cloud model call
-- failed with "permission denied for schema atum" (production, 2026-10-08), so a cloud agent
-- could never answer. Usage only resolves names; ledger_service still has no table rights in
-- atum, and every function it executes is security definer.
grant usage on schema atum to ledger_service;
