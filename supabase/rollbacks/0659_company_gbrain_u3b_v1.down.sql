-- Pre-activation rollback only. A live reset must never be discarded.
begin;
lock table atum_private.company_brain_instances in access exclusive mode;
do $$
begin
  if exists(select from atum_private.company_s2_markers where marker='b0')
    or exists(select from atum_private.company_brain_instances)
    or exists(select from atum_private.company_brain_context_resets)
    then raise exception 'brain_rollback_unsafe'; end if;
end $$;
drop trigger company_brain_policy_prelock on atum_private.company_s2_policy;
drop trigger company_brain_hold_restart on atum_private.company_runtime_cutovers;
drop trigger company_brain_on_access_change on atum_private.company_memberships;
drop function atum.host_company_brain(uuid,uuid,text,uuid,text,jsonb),
  atum.company_brain_provision(uuid,uuid), atum.company_brain_withdraw(uuid,text), atum.company_brain_status(uuid),
  atum.company_brain_scan_claim(), atum.company_brain_scan_guard(uuid,uuid),
  atum.company_brain_manifest_observe(uuid,uuid,boolean,jsonb,jsonb,boolean,text),
  atum.company_brain_read_check(uuid,uuid,bigint),
  atum_private.company_brain_restrict(uuid,text,bigint,jsonb,uuid),
  atum_private.company_brain_reset_readers(uuid,uuid[],uuid),
  atum_private.company_brain_reset_finish(uuid,uuid,bigint,jsonb),
  atum_private.company_brain_reset_evidence_ok(jsonb,uuid,bigint,uuid,timestamptz),
  atum_private.company_brain_on_access_change(), atum_private.company_brain_hold_restart(),
  atum_private.company_brain_policy_prelock();
drop table atum_private.company_brain_grants, atum_private.company_brain_files,
  atum_private.company_brain_instances, atum_private.company_brain_context_resets,
  atum_private.company_brain_restrictions, atum_private.company_brain_retrievals;
commit;
