-- One answering executor per assistant (atum-app docs/plans/2026-09-26-chat-speed-parity.md).
--
-- matrix_invocation (0132, 0139) records every reply on the platform: claim and dispatch
-- before Hermes runs, complete and published after. That costs four platform round trips
-- per reply. An assistant is answered by one registered executor at a time, so an
-- executor may instead take this lease once per session:
--   * acquire: granted when the lease is free, lapsed or already this executor's. It
--     lasts 90 seconds, or less when the executor's own registration ends sooner, and
--     the holder renews it with the same call about every 30 seconds.
--   * release: the holder gives it up (sign-out, quit).
-- While it holds the lease the executor keeps the exactly-once record locally, with the
-- same fields and transitions as matrix_invocation, and it only executes messages sent
-- after acquiredAt. A takeover therefore never re-runs work another executor dispatched
-- before it crashed. matrix_invocation stays for executors that do not use the lease.
-- Local assistants only; app proxies keep their per-invocation authority.

create table atum_private.matrix_executor_leases (
  agent uuid primary key references atum.principals (id) on delete cascade,
  owner uuid not null references atum.principals (id) on delete cascade,
  executor uuid not null references atum.matrix_executors (id) on delete cascade,
  device text not null,
  acquired_at timestamptz not null,
  expires_at timestamptz not null
);
alter table atum_private.matrix_executor_leases enable row level security;
revoke all on atum_private.matrix_executor_leases from public, anon, authenticated, service_role;

-- pg_temp last: an empty search_path would still search the caller's temporary schema
-- first for type names (0142 explains).
create function atum.matrix_executor_lease(p_owner uuid, p_input jsonb) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  e atum.matrix_executors;
  a atum.matrix_agents;
  l atum_private.matrix_executor_leases;
  op text := p_input->>'operation';
  ex uuid;
  v_now timestamptz := clock_timestamp();
begin
  if p_input is null or jsonb_typeof(p_input) <> 'object' or op is null or op not in ('acquire', 'release')
    or coalesce(p_input->>'executorId', '') !~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
    or exists (select 1 from jsonb_object_keys(p_input) k where k not in ('operation', 'executorId'))
  then
    raise exception 'matrix_invalid';
  end if;
  ex := (p_input->>'executorId')::uuid;

  -- The same checks as matrix_participant_invocation for a local assistant.
  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  select * into a from atum.matrix_agents where owner = p_owner and app_id is null for share;
  if not found then raise exception 'matrix_denied'; end if;
  perform 1 from atum.principals where id = a.principal and kind = 'agent' and state = 'active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  select * into e from atum.matrix_executors where id = ex and owner = p_owner for share;
  if not found or e.state <> 'active' or e.expires_at is null or e.expires_at <= v_now or e.agent is not null then
    raise exception 'matrix_denied';
  end if;

  if op = 'release' then
    delete from atum_private.matrix_executor_leases where agent = a.principal and executor = ex;
    return jsonb_build_object('held', false);
  end if;

  -- One statement decides: two executors acquiring at once cannot both hold the lease.
  insert into atum_private.matrix_executor_leases as held_lease (agent, owner, executor, device, acquired_at, expires_at)
    values (a.principal, p_owner, ex, e.device, v_now, least(e.expires_at, v_now + interval '90 seconds'))
    on conflict (agent) do update set
      owner = excluded.owner, executor = excluded.executor, device = excluded.device,
      acquired_at = case when held_lease.executor = excluded.executor then held_lease.acquired_at else excluded.acquired_at end,
      expires_at = excluded.expires_at
    where held_lease.executor = excluded.executor or held_lease.expires_at <= v_now
    returning * into l;

  if not found then
    select * into l from atum_private.matrix_executor_leases where agent = a.principal;
    return jsonb_build_object('held', false, 'until', floor(extract(epoch from l.expires_at) * 1000));
  end if;

  return jsonb_build_object('held', true, 'executorId', ex,
    'acquiredAt', floor(extract(epoch from l.acquired_at) * 1000),
    'expiresAt', floor(extract(epoch from l.expires_at) * 1000));
end $$;

revoke all on function atum.matrix_executor_lease(uuid, jsonb) from public, anon, authenticated;
grant execute on function atum.matrix_executor_lease(uuid, jsonb) to service_role;
