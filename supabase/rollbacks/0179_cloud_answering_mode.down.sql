-- Rollback of 0179_cloud_answering_mode. Restores the five local entry points' previous
-- bodies byte for byte (0168 for the lease, the invocation and the local begin; 0139 and
-- 0146 for the two other begins), 0157's roster projection, and drops the answering mode.
-- Roll back 0182 (the agent home, which redefines the switch) first.
--
-- An agent switched to `cloud` keeps its revoked local executors: after this rollback a Mac
-- must enroll again before it answers. Nothing here re-creates a lease or an executor.
begin;
do $$ begin
  if to_regclass('atum_private.cloud_agent_queue') is not null then
    raise exception '0179 rollback: roll back 0182_cloud_agent_home first';
  end if;
end $$;

create or replace function atum.matrix_executor_lease(p_owner uuid,p_input jsonb) returns jsonb
language sql security definer set search_path=pg_catalog,pg_temp as $$
  select atum_private.matrix_executor_lease_selected(p_owner,p_input,false,null);
$$;
create or replace function atum.matrix_invocation(p_owner uuid,p_input jsonb) returns jsonb
language sql security definer set search_path=pg_catalog,pg_temp as $$
  select atum_private.matrix_invocation_selected(p_owner,p_input,false);
$$;
create or replace function atum.matrix_executor_begin(p_owner uuid,p_executor uuid,p_action text)
returns jsonb language sql security invoker set search_path='' as $$
  select atum.matrix_participant_executor_begin(p_owner,p_executor,p_action,null,null);
$$;
create or replace function atum.matrix_agent_executor_begin(p_owner uuid,p_agent uuid,p_executor uuid,p_action text)
returns jsonb language sql security invoker set search_path = pg_catalog, pg_temp as $$
  select atum_private.matrix_executor_begin(p_owner,p_executor,p_action,null,null,p_agent);
$$;
create or replace function atum.matrix_local_executor_begin(p_owner uuid,p_executor uuid,p_action text,p_agent uuid,p_host_device text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r jsonb;
begin
  if p_action<>'enroll' or p_action is null or p_host_device is null or p_host_device !~ '^[!-~]{1,255}$'
    then raise exception 'matrix_invalid'; end if;
  if exists(select 1 from atum.matrix_executors where id=p_executor and kind<>'local') then raise exception 'matrix_denied'; end if;
  r:=atum_private.matrix_executor_begin(p_owner,p_executor,p_action,null,null,p_agent);
  if r->>'action'='create' then
    update atum.matrix_executors set host_device=p_host_device where id=p_executor and owner=p_owner and kind='local';
  end if;
  return r;
end $$;

create or replace function atum.matrix_agents_projection(p_owner uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare a atum.assistants; result jsonb := '[]'; tombstones jsonb; item jsonb;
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
    a := atum_private.matrix_owned_assistant(p_owner,a.id);
    item := atum_private.assistant_owner_projection(a)
      || jsonb_build_object('principal',a.principal,'matrixUser',
        (select matrix_user from atum.matrix_agents where principal=a.principal and owner=p_owner));
    if a.is_default then item := item || jsonb_build_object('retired_agents',tombstones); end if;
    result := result || jsonb_build_array(item);
  end loop;
  return result;
end $$;
revoke all on function atum.matrix_agents_projection(uuid) from public,anon,authenticated;
grant execute on function atum.matrix_agents_projection(uuid) to service_role;

drop function atum.matrix_agent_set_answering_mode(uuid,uuid,text,text);
drop function atum_private.matrix_local_executor_begin_inner(uuid,uuid,text,uuid,text);
drop function atum_private.matrix_answering_fenced(uuid);
drop function atum_private.matrix_answering_begin_agent(uuid,uuid,uuid);
drop function atum_private.matrix_answering_executor_agent(uuid,text);
drop table atum_private.matrix_answering_changes;
alter table atum.matrix_agents drop column answering_mode_changed_at;
alter table atum.matrix_agents drop column answering_mode;
commit;
