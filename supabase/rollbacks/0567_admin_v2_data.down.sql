begin;

drop trigger admin_mc_erase_activity on atum.principals;
drop function atum_private.admin_mc_erase_activity();

drop view atum_private.admin_mc_onboarding_answers;
drop view atum_private.admin_mc_signals;
drop view atum_private.admin_mc_outcomes;
alter view atum_private.admin_mc_legacy_outcomes rename to admin_mc_outcomes;
do $$
declare predecessor record;
begin
  for predecessor in select definition from atum_private.admin_mc_v2_predecessors loop
    execute predecessor.definition;
  end loop;
end
$$;

delete from atum_private.admin_incidents where kind='dashboard_mismatch';
alter table atum_private.admin_incidents drop constraint admin_incidents_kind_check;
alter table atum_private.admin_incidents add constraint admin_incidents_kind_check
  check (kind in ('turn_failures','signup_stall','app_failure_rate','topup_not_credited','assistant_crashloop'));

drop function atum.admin_mc_freshness(),atum.admin_mc_release_snapshot(),
  atum.admin_mc_reconciliation_snapshot(),atum.admin_mc_topups_ict(integer),
  atum.admin_mc_observe_installation(uuid,uuid,text,text,text,boolean),atum.admin_mc_synapse_scope(),
  atum.admin_mc_collect_synapse(timestamptz,timestamptz,jsonb,bigint),
  atum.admin_mc_collect_releases(timestamptz,timestamptz,text,jsonb),
  atum.admin_mc_collect_crash_free(timestamptz,timestamptz,jsonb),atum.admin_mc_reconcile(),
  atum.admin_mc_reconcile_downloads(timestamptz,timestamptz,bigint,boolean),
  atum.admin_mc_reconcile_synapse(timestamptz,timestamptz,bigint,bigint,bigint,bigint),atum.admin_mc_monitor_watermark(text);
drop function atum_private.admin_mc_turn_key(text,text),atum_private.admin_mc_usage(timestamptz,timestamptz),
  atum_private.admin_mc_protons(numeric,numeric,numeric),atum_private.admin_mc_has_answer(uuid),
  atum_private.admin_mc_source(text,text,interval),atum_private.admin_mc_record_check(text,numeric,numeric,text,numeric);
drop view atum_private.admin_mc_population;
drop table atum_private.admin_mc_installation_days,atum_private.admin_mc_installation_versions,atum_private.admin_mc_installations,
  atum_private.admin_mc_native_activity,atum_private.admin_mc_download_hours,
  atum_private.admin_mc_crash_free,atum_private.admin_mc_release_manifest,atum_private.admin_mc_watermarks,
  atum_private.admin_mc_checks,atum_private.admin_mc_v2_predecessors;
revoke usage on schema atum from atum_admin_activity_collector;
-- Keep the no-login group so the dedicated login can be reused after reapply.
commit;
