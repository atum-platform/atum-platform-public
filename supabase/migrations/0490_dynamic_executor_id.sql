-- Preserve the native controller/device-hub executor binding (0473).
-- This is a read-only projection, not a new S2 executor or Matrix session.
-- Fresh placements without cloud enrollment intentionally project JSON null.
begin;
create or replace function atum.agent_runtime_host_account(p_computer uuid,p_incarnation uuid,p_digest text,p_owner uuid,p_agent uuid,p_generation bigint)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r jsonb; result jsonb; owner_language text := 'vi';
begin
 select value into r from jsonb_array_elements(atum.agent_runtime_host_snapshot(p_computer,p_incarnation,p_digest))
 where value->>'owner'=p_owner::text and value->>'agent'=p_agent::text and (value->>'generation')::bigint=p_generation;
 if r is null then raise exception 'runtime_binding_invalid'; end if;
 -- 0441 is held in production. Read it only when installed; retain its default otherwise.
 if to_regclass('atum_private.owner_languages') is not null then
   execute 'select language from atum_private.owner_languages where owner=$1'
     into owner_language using p_owner;
 end if;
 select jsonb_build_object('ownerPrincipal',p_owner,'agentPrincipal',p_agent,'executorId',e.executor,'mxid',m.matrix_user,'agentUserId',m.matrix_user,
 'ownerUserId',(select matrix_user from atum_private.human_matrix_users where principal=p_owner),
 'ownerRoom',coalesce(p.room_id,(select room_id from atum_private.mobile_agent_lifecycle_requests where owner=p_owner and agent=p_agent and room_id is not null limit 1)),
 'isMain',a.is_default,'isNew',p.agent is not null,'activatedAt',coalesce(p.created_at,e.created_at,a.created_at),
 'ownerTimeZone',coalesce(z.zone,'Asia/Ho_Chi_Minh'),'ownerLanguage',coalesce(owner_language,'vi'),
 'googleConnected',exists(select 1 from atum_private.google_connections g where g.owner=p_owner and g.state='ready'),
 'firstLearningAdmitted',exists(select 1 from atum_private.first_run_google f where f.owner=p_owner and f.assistant=a.id and f.state='admitted'),
 'model',d.definition->>'model_alias','persona',d.definition->>'soul','privateInstructions','',
 'matrixSession',p.agent is not null)
 into result from atum.matrix_agents m join atum.assistants a on a.owner_principal=m.owner and a.principal=m.principal
 join atum_private.assistant_definitions d on d.assistant_id=a.id
 left join atum_private.agent_runtime_placements p on p.owner=m.owner and p.agent=m.principal and p.state='active'
 left join atum_private.cloud_enrollments e on e.owner=m.owner and e.agent=m.principal and e.kind='cloud' and e.state='active' and e.trust='trusted'
 left join atum_private.owner_time_zones z on z.owner=m.owner
 where m.owner=p_owner and m.principal=p_agent and a.status='active';
 if result is null then raise exception 'runtime_binding_invalid'; end if;
 return result;
end $$;
-- CREATE OR REPLACE retains 0480's service_role-only EXECUTE grants.
commit;
