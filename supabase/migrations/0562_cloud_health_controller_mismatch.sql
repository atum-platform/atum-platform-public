begin;

-- Match 0494's committed runtime fence. Pending moves still have a controller
-- runtime, and a completed rollback returns the enrollment to controller checks.
do $migration$
declare
  definition text;
  updated_definition text;
  predecessor_hash text;
begin
  select pg_get_functiondef(p.oid), md5(p.prosrc)
    into strict definition, predecessor_hash
    from pg_proc p where p.oid = 'atum.cloud_health()'::regprocedure;
  if predecessor_hash <> 'e8f80928ab4d3f170be3efa4076e268b' then
    raise exception 'cloud_health predecessor drift';
  end if;

  updated_definition := replace(definition, $old$
  -- Enrollments that read active while their executor does not (a seat mismatch).
  select count(*) into v_not_active
    from atum_private.cloud_enrollments e
    left join atum.matrix_executors x on x.id = e.executor
    where e.kind = 'cloud' and e.state = 'active' and (x.id is null or x.state in ('revoking', 'revoked'));
$old$, $new$
  -- The active enrollment is still required by S2, which runs under Hermes authority.
  -- Only controller-backed enrollments depend on the Matrix executor lifecycle.
  select count(*) into v_not_active
    from atum_private.cloud_enrollments e
    left join atum.matrix_executors x on x.id = e.executor
    where e.kind = 'cloud' and e.state = 'active' and (x.id is null or x.state in ('revoking', 'revoked'))
      and not exists (
        select 1 from atum_private.agent_runtime r
        where r.agent = e.agent and r.runtime = 'hermes'
      );
$new$);
  if updated_definition = definition then
    raise exception 'cloud_health mismatch query not found';
  end if;
  execute updated_definition;
end;
$migration$;

commit;
