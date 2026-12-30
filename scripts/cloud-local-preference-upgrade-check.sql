-- Raise on a broken populated upgrade; no server policy activation occurs.
do $$
declare b public.preference_upgrade_before; r jsonb;
begin
  select * into b from public.preference_upgrade_before;
  if exists(select 1 from atum.matrix_executors where id='16700000-0000-4000-8000-0000000000aa' and host_device is not null)
    then raise exception 'upgrade fabricated a host binding'; end if;
  r:=atum.matrix_executor_lease(b.owner,jsonb_build_object('operation','acquire',
    'executorId','16700000-0000-4000-8000-0000000000aa','protocol',2,'leaseToken',b.lease->>'leaseToken'));
  if r->>'held'<>'true' or r->>'leaseToken'<>b.lease->>'leaseToken' or r->>'acquiredAt'<>b.lease->>'acquiredAt'
    then raise exception 'upgrade replaced a healthy protocol-2 term'; end if;
  perform atum.matrix_local_executor_begin(b.owner,'16700000-0000-4000-8000-0000000000aa','enroll',b.agent,'NEW-DEVICE');
  if exists(select 1 from atum.matrix_executors where id='16700000-0000-4000-8000-0000000000aa' and host_device is not null)
    then raise exception 'rotation rebound a legacy executor'; end if;
  if exists(select 1 from atum_private.matrix_lease_selection_policy where enabled)
    then raise exception 'upgrade activated rollout'; end if;
end $$;
select 'CLOUD_LOCAL_PREFERENCE_POPULATED_UPGRADE_OK healthy_term legacy_binding disabled_policy';
