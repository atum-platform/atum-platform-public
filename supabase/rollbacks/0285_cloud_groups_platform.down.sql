-- Roll back 0285 cloud-group/1 platform authority. Ignored reads and claims are
-- disposable; refuse only after an admitted invocation created durable evidence.
begin;
set local lock_timeout='10s';

do $guard$ begin
  if to_regclass('atum_private.cloud_group_rooms') is null then
    raise exception '0285 rollback refused: forward state missing';
  end if;
  if exists(select 1 from atum_private.cloud_group_runs) then
    raise exception '0285 rollback refused: admitted cloud-group evidence exists';
  end if;
end $guard$;

drop trigger cloud_group_invocation_link on atum.matrix_invocations;
alter table atum.matrix_invocations drop column cloud_group_invocation;
drop function atum.cloud_group_publish(uuid,uuid,text,jsonb,jsonb,bigint);
drop function atum.cloud_group_membership_unknown(uuid,uuid,text,jsonb);
drop function atum.cloud_group_fence(uuid,uuid,text,jsonb,jsonb);
drop function atum.cloud_group_claim(uuid,uuid,text,jsonb,jsonb,jsonb,bigint);
drop function atum.cloud_group_audience_observe(uuid,uuid,text,text,text,text,jsonb,bigint,bigint,text,text);
drop function atum.cloud_group_epoch_read(uuid,uuid,text,text,text);
drop function atum.cloud_group_classify(uuid,uuid,text,text,text,jsonb);
drop function atum_private.cloud_group_publish_candidate(jsonb,jsonb,text,bigint,bigint,bigint,bigint);
drop function atum_private.cloud_group_fence_candidate(jsonb,jsonb,text,bigint,bigint,bigint);
drop function atum_private.cloud_group_claim_candidate(jsonb,jsonb,jsonb,boolean,bigint,bigint);
drop function atum_private.cloud_group_binding(uuid,uuid,text,text);
drop function atum_private.cloud_group_capabilities(boolean);
drop function atum_private.cloud_group_profile(jsonb,boolean,jsonb);
drop function atum_private.cloud_group_capabilities_valid(jsonb);
drop function atum_private.cloud_group_members_valid(jsonb);
drop function atum_private.cloud_group_freshness(jsonb);
drop function atum_private.cloud_group_invocation_link();

drop table atum_private.cloud_group_decisions;
drop table atum_private.cloud_group_runs;
drop table atum_private.cloud_group_event_invocations;
drop table atum_private.cloud_group_membership_events;
drop table atum_private.cloud_group_rooms;
commit;
