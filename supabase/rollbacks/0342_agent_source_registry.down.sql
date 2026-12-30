-- Guarded rollback for 0342. Outstanding /2 work must be drained or fenced first. The open cursor
-- maps and completed occurrence snapshots are preserved in one private recovery table so reapply
-- restores unknown/Drive state without overwriting newer five-key legacy writes.
begin;
set local lock_timeout='10s';

do $guard$
begin
  if to_regprocedure('atum.cloud_controller_agent_sweep_v2(uuid,text,uuid,jsonb,jsonb,bigint)') is null
    or to_regprocedure('atum.matrix_agent_sweep_executor_v2(uuid,uuid,jsonb,text,boolean,jsonb,bigint)') is null
    or to_regprocedure('atum.agent_source_gates_read(uuid,uuid)') is null
    or to_regprocedure('atum.agent_source_gates_write(uuid,uuid,jsonb)') is null
    or to_regclass('atum_private.agent_source_gates') is null
    or to_regprocedure('atum_private.agent_sweep_settle_legacy_0342(uuid,uuid,text,jsonb)') is null
  then raise exception 'unsafe_0342_rollback_missing_current_objects'; end if;
  if md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum_private.agent_sweep_settle(uuid,uuid,text,jsonb)'))) is distinct from '72f4fb79bbc5f670d6b983264eb2fdbe'
    or md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum.cloud_controller_agent_sweep_v2(uuid,text,uuid,jsonb,jsonb,bigint)'))) is distinct from '47bb2457ff6bfd79c4107c00d959b603'
    or md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum.matrix_agent_sweep_executor_v2(uuid,uuid,jsonb,text,boolean,jsonb,bigint)'))) is distinct from '896325c1de1946cef2e7993bbbcdaa30'
  then raise exception 'unsafe_0342_rollback_current_bodies_changed'; end if;
  if exists(select 1 from atum_private.cloud_occurrences
      where sweep_protocol_profile='atum.agent-sweep/2' and state in ('claimed','dispatched'))
  then raise exception 'unsafe_0342_rollback_live_v2_occurrence'; end if;
end
$guard$;

create table atum_private.agent_source_rollback_0342 (
  agent uuid primary key references atum.principals(id) on delete cascade,
  source_cursors jsonb not null,
  source_cursor_bindings jsonb not null,
  occurrences jsonb not null
);
alter table atum_private.agent_source_rollback_0342 enable row level security;
revoke all on atum_private.agent_source_rollback_0342
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
insert into atum_private.agent_source_rollback_0342(agent,source_cursors,source_cursor_bindings,occurrences)
select s.agent,s.source_cursors,s.source_cursor_bindings,coalesce((select jsonb_agg(jsonb_build_object(
    'occurrenceId',o.id,'admittedSources',o.sweep_admitted_sources,
    'snapshotRevision',o.sweep_source_snapshot_revision,'snapshotDigest',o.sweep_source_snapshot_digest,
    'gateRevision',o.sweep_source_gate_revision)
    order by o.created_at,o.id) from atum_private.cloud_occurrences o
    where o.agent=s.agent and o.sweep_protocol_profile='atum.agent-sweep/2'),'[]'::jsonb)
from atum_private.agent_sweep_state s;

create table atum_private.agent_source_gate_rollback_0342 (
  owner uuid primary key,
  revision bigint not null,
  gates jsonb not null,
  last_request uuid not null,
  last_request_hash text not null,
  updated_at timestamptz not null
);
alter table atum_private.agent_source_gate_rollback_0342 enable row level security;
revoke all on atum_private.agent_source_gate_rollback_0342
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
insert into atum_private.agent_source_gate_rollback_0342
  select owner,revision,gates,last_request,last_request_hash,updated_at
  from atum_private.agent_source_gates;

alter table atum_private.cloud_occurrences drop constraint cloud_occurrences_source_snapshot_check;
update atum_private.cloud_occurrences set sweep_protocol_profile='atum.agent-sweep/1.1',
  sweep_admitted_sources=null,sweep_source_snapshot_revision=null,sweep_source_snapshot_digest=null,
  sweep_source_gate_revision=null
  where sweep_protocol_profile='atum.agent-sweep/2';
alter table atum_private.cloud_occurrences drop constraint cloud_occurrences_sweep_protocol_check;
alter table atum_private.cloud_occurrences add constraint cloud_occurrences_sweep_protocol_check check(
  (kind not in ('followup_sweep','warmup_nudge') and sweep_protocol_profile is null)
  or (kind in ('followup_sweep','warmup_nudge')
    and sweep_protocol_profile in ('atum.agent-sweep/1','atum.agent-sweep/1.1')));

drop function atum.cloud_controller_agent_sweep_v2(uuid,text,uuid,jsonb,jsonb,bigint),
  atum.matrix_agent_sweep_executor_v2(uuid,uuid,jsonb,text,boolean,jsonb,bigint),
  atum.agent_source_authority_snapshot(uuid,uuid),
  atum.agent_source_gates_read(uuid,uuid),atum.agent_source_gates_write(uuid,uuid,jsonb),
  atum_private.agent_sweep_claim_v2(uuid,uuid,uuid,uuid,text,uuid,timestamptz,jsonb,jsonb,boolean,jsonb,bigint),
  atum_private.agent_sweep_cloud_dispatch_v2(uuid,text,uuid,jsonb),
  atum_private.agent_sweep_native_dispatch_v2(uuid,uuid,jsonb,text,boolean),
  atum_private.agent_sweep_cloud_release_v2(uuid,text,uuid,jsonb),
  atum_private.agent_sweep_release_v2(uuid,uuid,text,uuid,jsonb),
  atum_private.agent_sweep_settle_v2(uuid,uuid,text,jsonb),
  atum_private.agent_sweep_response_v2(jsonb,text,integer,timestamptz,timestamptz),
  atum_private.agent_sweep_release_valid_v2(jsonb),
  atum_private.agent_sweep_snapshot_matches(uuid,uuid,uuid,jsonb,bigint),
  atum_private.agent_sweep_claim_projection_v2(jsonb,jsonb,uuid,uuid),
  atum_private.agent_sweep_settlement_fixture_valid(jsonb),
  atum_private.agent_sweep_claim_fixture_valid(jsonb),
  atum_private.agent_sweep_legacy_fixture_valid(jsonb),
  atum_private.agent_sweep_settle_v2_valid(jsonb,jsonb,jsonb),
  atum_private.agent_sweep_scan_v2_valid(jsonb,jsonb),
  atum_private.agent_sweep_v2_legacy_scan(jsonb,jsonb),
  atum_private.agent_sweep_admitted_binding_deltas(jsonb,jsonb);

drop function atum_private.agent_sweep_settle(uuid,uuid,text,jsonb);
alter function atum_private.agent_sweep_settle_legacy_0342(uuid,uuid,text,jsonb)
  rename to agent_sweep_settle;

alter table atum_private.agent_sweep_state
  drop constraint agent_sweep_state_source_binding_keys_check,
  drop constraint agent_sweep_state_source_bindings_check,
  drop constraint agent_sweep_state_source_cursors_check,
  drop column source_cursor_bindings,
  drop column source_cursors;
alter table atum_private.cloud_occurrences
  drop column sweep_source_gate_revision,
  drop column sweep_source_snapshot_digest,
  drop column sweep_source_snapshot_revision,
  drop column sweep_admitted_sources;

drop function atum_private.agent_sweep_legacy_bindings(uuid,uuid),
  atum_private.agent_sweep_legacy_projection(jsonb),
  atum_private.agent_sweep_binding_patch(jsonb,jsonb),
  atum_private.agent_sweep_cursor_patch(jsonb,jsonb),
  atum_private.agent_source_admission_snapshot_valid(jsonb),
  atum_private.agent_source_descriptor_valid(jsonb),
  atum_private.agent_source_tags_valid(jsonb),
  atum_private.agent_source_map_keys_match(jsonb,jsonb),
  atum_private.agent_source_binding_map_valid(jsonb),
  atum_private.agent_source_binding_valid(jsonb),
  atum_private.agent_source_cursor_map_valid(jsonb),
  atum_private.agent_source_json_bytes(jsonb),
  atum_private.agent_source_id_valid(text);

drop function atum_private.agent_source_gates_snapshot(uuid,uuid);
drop table atum_private.agent_source_gates;
drop function atum_private.agent_source_gate_bound_revision(bigint,bigint),
  atum_private.agent_source_gate_default(),atum_private.agent_source_gate_map_valid(jsonb);

commit;
