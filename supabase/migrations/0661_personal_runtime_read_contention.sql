-- Same private signatures and ACLs. No change to mutation, handover or bearer fences.
begin;
set local lock_timeout = '5s';

create or replace function atum_private.agent_hire_pre_agents_projection(p_owner uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare a atum.assistants; result jsonb := '[]'; tombstones jsonb; item jsonb; binding atum.matrix_agents;
begin
  perform 1 from atum.principals p join atum.principal_identities i on i.principal=p.id
    where p.id=p_owner and p.kind='human' and p.state='active' for share of p;
  if not found then raise exception 'matrix_denied'; end if;
  select coalesce(jsonb_agg(atum_private.assistant_owner_projection(s)
      || jsonb_build_object('principal',s.principal,'matrixUser',m.matrix_user)
      order by s.created_at,s.id),'[]'::jsonb)
    into tombstones
    from atum.assistants s join atum.matrix_agents m on m.principal=s.principal
      and m.owner=p_owner and m.app_id is null
    where s.owner_principal=p_owner and s.status='retired' and not s.is_default;
  for a in select s.* from atum.assistants s join atum.principals p on p.id=s.principal and p.state='active'
    where s.owner_principal=p_owner and s.status='active' order by s.is_default desc,s.created_at,s.id loop
    -- The owner/identity check above already holds the owner FOR SHARE.
    -- Match matrix_owned_assistant's principal and active membership checks
    -- in the same order, but let bootstrap and other roster readers coexist.
    perform 1 from atum.principals where id=a.principal and kind='agent' and state='active' for share;
    if not found then raise exception 'matrix_denied'; end if;
    select s.* into a from atum.assistants s
      where s.id=a.id and s.principal=a.principal and s.owner_principal=p_owner and s.status='active' for share;
    if not found then raise exception 'matrix_not_found'; end if;
    select * into binding from atum.matrix_agents where principal=a.principal and owner=p_owner;
    item := atum_private.assistant_owner_projection(a)
      || jsonb_build_object('principal',a.principal,'matrixUser',binding.matrix_user,
        'agentPrincipal',a.principal,'answering',coalesce(binding.answering_mode,'local'),
        'answeringChangedAt',case when binding.answering_mode_changed_at is null then null
          else floor(extract(epoch from binding.answering_mode_changed_at)*1000) end,
        'roomId',(select r.room_id from atum_private.canonical_rooms r where r.owner=p_owner and r.agent=a.principal));
    if a.is_default then item := item || jsonb_build_object('retired_agents',tombstones); end if;
    result := result || jsonb_build_array(item);
  end loop;
  return result;
end $$;

create or replace function atum_private.company_runtime_eligible(p_owner uuid,p_agent uuid) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b jsonb;
begin
  -- All company bindings require an organization. Avoid the answering lock,
  -- runtime row lock and exception subtransaction for every personal agent
  -- on a shared host, including when a different agent is changing placement.
  if exists (select 1 from atum.principals where id=p_owner and kind='human') then
    return false;
  end if;
  begin
    b:=atum_private.company_runtime_scope(p_agent);
    return b->>'owner'=p_owner::text;
  exception when raise_exception then
    if sqlerrm='matrix_denied' then return false; end if;
    raise;
  end;
end $$;

commit;
