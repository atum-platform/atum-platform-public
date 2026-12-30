-- First sign-in provisioning (atum-app docs/plans/2026-09-26-parity-and-stitch.md, lane PL2).
--
-- A new person used to see an empty app: the default assistant only existed after an
-- operator created a passwordless MAS agent user over SSH and called
-- matrix_assign_agent. The platform now does that itself, on the person's own
-- authenticated request, and the client never names an identity:
--   1. matrix_agent_provision_begin reserves one random, unguessable MAS username per
--      owner (reused by every retry, so a crash between steps never makes two agents);
--   2. the platform creates that MAS user through its operator client;
--   3. matrix_agent_provision_finish binds only the reserved account, through the
--      unchanged matrix_assign_agent, whose trigger creates the default assistant.
-- matrix_starter_grant then gives the person their starter Protons once.
--
-- Each function names pg_temp last. An empty search_path still searches the caller's
-- temporary schema first for type names (0142 explains), which would let a caller's
-- own types run inside these owner-privileged functions.

create table atum_private.matrix_agent_reservations (
  owner uuid primary key references atum.principals (id) on delete restrict,
  username text not null unique check (username ~ '^agent-[0-9a-f]{20}$'),
  created_at timestamptz not null default now()
);
alter table atum_private.matrix_agent_reservations enable row level security;
revoke all on atum_private.matrix_agent_reservations from public, anon, authenticated, service_role;

create function atum.matrix_agent_provision_begin(p_owner uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  a atum.matrix_agents;
  v_username text;
begin
  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  select * into a from atum.matrix_agents where owner = p_owner and app_id is null;
  if found then
    return jsonb_build_object('state', 'bound', 'agentPrincipal', a.principal, 'matrixUser', a.matrix_user);
  end if;
  insert into atum_private.matrix_agent_reservations (owner, username)
    values (p_owner, 'agent-' || encode(extensions.gen_random_bytes(10), 'hex'))
    on conflict (owner) do nothing;
  select username into v_username from atum_private.matrix_agent_reservations where owner = p_owner;
  return jsonb_build_object('state', 'create', 'username', v_username);
end $$;

create function atum.matrix_agent_provision_finish(p_owner uuid, p_issuer text, p_mas_user text, p_matrix_user text)
returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_username text;
  v_agent uuid;
begin
  select username into v_username from atum_private.matrix_agent_reservations where owner = p_owner;
  -- Only the account reserved for this owner can be bound, whatever the caller passes.
  if not found or p_matrix_user is null or p_matrix_user not like '@' || v_username || ':%' then
    raise exception 'matrix_invalid';
  end if;
  v_agent := atum.matrix_assign_agent(p_owner, p_issuer, p_mas_user, p_matrix_user);
  return jsonb_build_object('state', 'bound', 'agentPrincipal', v_agent, 'matrixUser', p_matrix_user);
end $$;

-- 10,000 Protons into the promo bucket, once per person, as the old app's trial grant
-- (0109). The ledger key makes every repeat return the first grant. A daily ceiling on
-- new grants bounds abuse; a capped person gets theirs on a later sign-in.
create function atum.matrix_starter_grant(p_owner uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_key text := 'starter:' || p_owner::text;
  v_today integer;
  r jsonb;
begin
  if not exists (select 1 from ledger.operations where kind = 'grant_promo' and idempotency_key = v_key) then
    perform pg_advisory_xact_lock(hashtextextended('atum.matrix_starter_grant', 0));
    select count(*) into v_today from ledger.operations
      where kind = 'grant_promo' and idempotency_key like 'starter:%' and created_at >= date_trunc('day', now());
    if v_today >= 200 then return jsonb_build_object('state', 'deferred'); end if;
  end if;
  r := ledger.grant_promo(p_owner, 10000 * 1000000::bigint, 'starter', v_key);
  -- A replay returns the balances as of the first grant; the wallet reads live ones.
  return jsonb_build_object('state', 'granted', 'amount', r -> 'amount');
end $$;

revoke all on function atum.matrix_agent_provision_begin(uuid), atum.matrix_agent_provision_finish(uuid, text, text, text),
  atum.matrix_starter_grant(uuid) from public, anon, authenticated;
grant execute on function atum.matrix_agent_provision_begin(uuid), atum.matrix_agent_provision_finish(uuid, text, text, text),
  atum.matrix_starter_grant(uuid) to service_role;
