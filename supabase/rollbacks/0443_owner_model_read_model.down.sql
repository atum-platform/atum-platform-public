-- O0 adds no product rows; stored diagnostics may be discarded on switch-off (§7.4).
begin;
select cron.unschedule(jobid) from cron.job where jobname='atum-owner-model-daily';
drop function if exists atum.owner_model_health();
drop function if exists atum_private.owner_model_check_record();
drop function if exists atum.owner_model_check();
drop table if exists atum_private.owner_model_check_results;
drop table if exists atum_private.owner_model_check_runs;
drop view if exists atum_private.owner_model_agents;
drop function if exists atum_private.owner_model_audience_homes(uuid);
drop view if exists atum_private.owner_model_registry;
drop view if exists atum_private.owner_model_owners;
commit;
