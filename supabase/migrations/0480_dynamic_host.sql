-- A3. Platform-only discovery and live account facts. No credential ciphertext leaves these projections.
begin;
create function atum.agent_runtime_host_enrollments() returns jsonb
language sql security definer set search_path=pg_catalog,pg_temp as $$
 select coalesce(jsonb_agg(jsonb_build_object('computer',h.computer,'incarnation',h.incarnation,
 'digest',h.digest,'owners',coalesce((select jsonb_agg(distinct r.owner order by r.owner)
 from atum_private.agent_runtime r where r.computer=h.computer and r.incarnation=h.incarnation
 and r.runtime='hermes' and atum_private.agent_runtime_enrolled(r.owner,r.agent)
 and exists(select 1 from atum.principals p where p.id=r.owner and p.state='active' and p.kind='human')),'[]'::jsonb))
 order by h.computer),'[]'::jsonb) from atum_private.agent_runtime_hosts h
$$;
create function atum.agent_runtime_host_discovery(p_computer uuid,p_incarnation uuid,p_digest text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare rows jsonb;
begin
 rows:=atum.agent_runtime_host_snapshot(p_computer,p_incarnation,p_digest);
 return jsonb_build_object('owners',coalesce((select jsonb_agg(distinct value->'owner') from jsonb_array_elements(rows)),'[]'::jsonb),'bindings',rows);
end $$;
create function atum.agent_runtime_host_account(p_computer uuid,p_incarnation uuid,p_digest text,p_owner uuid,p_agent uuid,p_generation bigint)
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
 select jsonb_build_object('ownerPrincipal',p_owner,'agentPrincipal',p_agent,'mxid',m.matrix_user,'agentUserId',m.matrix_user,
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
revoke all on function atum.agent_runtime_host_enrollments(),atum.agent_runtime_host_discovery(uuid,uuid,text),atum.agent_runtime_host_account(uuid,uuid,text,uuid,uuid,bigint) from public,anon,authenticated;
grant execute on function atum.agent_runtime_host_enrollments(),atum.agent_runtime_host_discovery(uuid,uuid,text),atum.agent_runtime_host_account(uuid,uuid,text,uuid,uuid,bigint) to service_role;
commit;
