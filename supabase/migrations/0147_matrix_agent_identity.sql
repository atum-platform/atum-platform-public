-- Permanent first initializer, NOT the expiring answering lease (0145).
-- Matrix owns signing and encrypted recovery. No keys live here.
create table atum_private.matrix_agent_initializers (
  agent uuid primary key references atum.matrix_agents(principal) on delete restrict,
  executor uuid not null references atum.matrix_executors(id) on delete restrict,
  created_at timestamptz not null default clock_timestamp()
);
alter table atum_private.matrix_agent_initializers enable row level security;
revoke all on atum_private.matrix_agent_initializers from public, anon, authenticated, service_role;

create function atum.matrix_agent_identity(p_owner uuid, p_executor uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare a atum.matrix_agents; e atum.matrix_executors; initializer uuid;
begin
  if p_owner is null or p_executor is null then raise exception 'matrix_invalid'; end if;
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  select m.* into a from atum.matrix_agents m join atum.matrix_executors x
    on x.agent=m.principal and x.owner=m.owner
    where x.id=p_executor and x.owner=p_owner and m.app_id is null for share of m;
  if not found then raise exception 'matrix_denied'; end if;
  perform 1 from atum.principals where id=a.principal and kind='agent' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  -- Retirement locks the assistant, then its executors. Preserve that order.
  perform 1 from atum.assistants where principal=a.principal and owner_principal=p_owner
    and status='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  select * into e from atum.matrix_executors where id=p_executor and owner=p_owner for share;
  if not found or e.agent<>a.principal or e.state<>'active' or e.expires_at is null
    or e.expires_at<=clock_timestamp() then raise exception 'matrix_denied'; end if;
  insert into atum_private.matrix_agent_initializers(agent,executor) values(a.principal,e.id)
    on conflict(agent) do nothing;
  select i.executor into initializer from atum_private.matrix_agent_initializers i where i.agent=a.principal;
  return jsonb_build_object('executorId',e.id,'agentPrincipal',a.principal,
    'userId',a.matrix_user,'deviceId',e.device,'initializer',initializer=e.id);
end $$;
revoke all on function atum.matrix_agent_identity(uuid,uuid) from public, anon, authenticated;
grant execute on function atum.matrix_agent_identity(uuid,uuid) to service_role;
