-- Restore the exact 0246 eligibility body.
begin;
create or replace function atum.cloud_signup_eligible(p_owner uuid,p_agent uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_assistant atum.assistants; v_mode text;
begin
  if p_owner is null or p_agent is null then raise exception 'matrix_invalid'; end if;
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  select a.* into v_assistant from atum.assistants a
    join atum.matrix_agents m on m.owner=a.owner_principal and m.principal=a.principal and m.app_id is null
    join atum.principals p on p.id=a.principal and p.state='active'
    where a.owner_principal=p_owner and a.is_default and a.status='active'
    order by a.created_at,a.id limit 1;
  if not found or v_assistant.principal<>p_agent
    then return jsonb_build_object('eligible',false,'reason','not_default'); end if;
  select answering_mode into v_mode from atum.matrix_agents where owner=p_owner and principal=p_agent and app_id is null;
  if v_mode<>'local' then return jsonb_build_object('eligible',false,'reason','not_local'); end if;
  -- Any executor, local or cloud, live or revoked, is history: the agent has been used, or the owner has chosen.
  if exists(select 1 from atum.matrix_executors x where x.owner=p_owner and x.agent=p_agent)
    then return jsonb_build_object('eligible',false,'reason','has_history'); end if;
  return jsonb_build_object('eligible',true,'assistantId',v_assistant.id);
end $$;

revoke all on function atum.cloud_signup_eligible(uuid,uuid) from public,anon,authenticated;
grant execute on function atum.cloud_signup_eligible(uuid,uuid) to service_role;
commit;
