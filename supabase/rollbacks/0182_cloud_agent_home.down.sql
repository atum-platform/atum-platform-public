-- Rollback of 0182_cloud_agent_home. Drops the agent queue, home pointer and history, the
-- status outbox and the controller resource `agent`, and restores 0179's answering switch
-- (without the queue_busy check). Sealed home bytes and outbox bodies in S3 are untouched;
-- after a re-apply every agent starts again from home generation 0.
-- Roll back this before 0181, 0180 or 0179.
begin;
drop function atum.cloud_controller_agent(uuid,text,uuid,jsonb);
drop function atum_private.cloud_agent_home_write(uuid,uuid,jsonb,bigint,uuid);
drop function atum_private.cloud_agent_home_json(atum_private.cloud_agent_home);
drop function atum_private.cloud_agent_item_json(atum_private.cloud_agent_queue);
drop function atum_private.cloud_agent_outbox_ref_valid(jsonb,uuid,uuid);
drop function atum_private.cloud_agent_home_ref_valid(jsonb,uuid,uuid,bigint);
drop function atum_private.cloud_agent_origin_valid(jsonb);
drop function atum_private.lease_token_hash(text);
drop function atum_private.json_text(jsonb,text,integer);
drop function atum_private.json_uuid(jsonb);
drop function atum_private.json_int(jsonb,bigint,bigint);
drop function atum_private.json_keys_exact(jsonb,text[],text[]);
drop table atum_private.cloud_agent_outbox;
drop table atum_private.cloud_agent_home_history;
drop table atum_private.cloud_agent_home;
drop table atum_private.cloud_agent_queue;
create or replace function atum.matrix_agent_set_answering_mode(p_owner uuid,p_agent uuid,p_mode text,p_expected text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum.matrix_agents; v_now timestamptz; v_revoked integer:=0;
begin
  if p_owner is null or p_agent is null or p_mode is null or p_expected is null
    or p_mode not in ('local','cloud') or p_expected not in ('local','cloud') then raise exception 'matrix_invalid'; end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.answering:'||p_agent::text,0));
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  select m.* into a from atum.matrix_agents m where m.principal=p_agent and m.owner=p_owner and m.app_id is null for update;
  if not found then raise exception 'matrix_not_found'; end if;
  if not exists(select 1 from atum.assistants s join atum.principals p on p.id=s.principal and p.state='active'
      where s.principal=a.principal and s.owner_principal=p_owner and s.status='active') then
    raise exception 'matrix_denied' using detail='agent_inactive';
  end if;
  v_now:=clock_timestamp();
  if a.answering_mode<>p_mode then
    if a.answering_mode<>p_expected then raise exception 'matrix_conflict' using errcode='PT409',detail='answering_conflict'; end if;
    if p_mode='cloud' then
      if not exists(select 1 from atum_private.cloud_enrollments e where e.owner=p_owner and e.agent=p_agent
          and e.kind='cloud' and e.state='active' and e.trust='trusted') then
        raise exception 'matrix_denied' using detail='cloud_enrollment_required';
      end if;
      delete from atum_private.matrix_executor_leases where agent=p_agent;
      update atum.matrix_executors set state='revoking',expires_at=null,updated_at=v_now
        where agent=p_agent and owner=p_owner and kind='local' and state not in ('revoking','revoked');
      get diagnostics v_revoked=row_count;
    else
      delete from atum_private.matrix_executor_leases l using atum.matrix_executors x
        where l.agent=p_agent and x.id=l.executor and x.kind='cloud';
    end if;
    update atum.matrix_agents set answering_mode=p_mode,answering_mode_changed_at=v_now where principal=p_agent
      returning * into a;
    insert into atum_private.matrix_answering_changes(owner,agent,from_mode,to_mode,revoked_executors,changed_at)
      values(p_owner,p_agent,case when p_mode='cloud' then 'local' else 'cloud' end,p_mode,v_revoked,v_now);
  end if;
  return jsonb_build_object('agentPrincipal',a.principal,'mode',a.answering_mode,
    'changedAt',floor(extract(epoch from coalesce(a.answering_mode_changed_at,v_now))*1000),
    '_revocations',jsonb_build_object(
      'executors',coalesce((select jsonb_agg(id order by id) from (select x.id from atum.matrix_executors x
        where x.agent=p_agent and x.owner=p_owner and x.kind='local' and x.state='revoking' and x.session_id is not null
        order by x.id limit 8) batch),'[]'::jsonb),
      'knownPending',(select count(*) from atum.matrix_executors x
        where x.agent=p_agent and x.owner=p_owner and x.kind='local' and x.state='revoking' and x.session_id is not null)));
end $$;
commit;
