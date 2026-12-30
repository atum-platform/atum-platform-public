-- Rollback 0670: restore exact pre-0670 bodies of all nine host runtime functions
-- (byte-for-byte identical md5(prosrc), language, volatility, security definer,
-- search_path, owner, and ACLs) and drop atum_private.agent_runtime_moving_deadline_idx.
-- Refuses any body other than 0670's or the exact pre-0670 predecessor's, and
-- refuses an unexpectedly altered partial index definition.
begin;
set local lock_timeout = '5s';

do $guard$
declare
  v record;
  v_idxdef text;
begin
  for v in select * from (values
    ('atum.agent_runtime_start(uuid,uuid,text,uuid,text,bigint)', '438562899f171bc69eb52d3dc0c1082a', '77f81791c3bc53cc2540f7e652f1ec5f'),
    ('atum.agent_runtime_credential_renew(text)', '6dd3333cff927dc8128a21e8def1bb7d', '7b44c9931111218eac57a5a0935d9777'),
    ('atum.host_payment_authority(uuid,uuid,text,uuid,uuid,bigint)', '0ccea61256c3c346500ab816e71bd30f', '34673c17712d570e5bef4df5ebff456e'),
    ('atum_private.host_bridge_binding(uuid,uuid,text,uuid,uuid)', 'e22023d1167863bea642e41eeef68967', '557ef4f90c6d8ded2e586da7acf68ad2'),
    ('atum.s2_personal_host_account(uuid,uuid,text,uuid,uuid,bigint)', '69356813c975c7746c14536073ecad91', 'ab6565d80ca6b3cce7eb7a9a24c8041a'),
    ('atum.company_pre_0543_host_account(uuid,uuid,text,uuid,uuid,bigint)', 'f65fc7895884d215641bb6fea05a65e8', '261dbca1a052a831373a27a539ca1f62'),
    ('atum.guest_pre_0601_host_account(uuid,uuid,text,uuid,uuid,bigint)', '9cb88c7b722bafbf1dfb4c39a82856c8', '0231074efb5330daf5f8c16317171fbc'),
    ('atum_private.ratelimit_pre_host_snapshot(uuid,uuid,text)', 'd37bf573d466986118bf047f227ed686', 'a1cfc169f0c60113767e693879beb359'),
    ('atum.agent_runtime_host_enrollments()', '35e22718e051371cc81a3c9326bf6582', '4a1c04033532764f23062888672f6114')
  ) t(sig, pred, next) loop
    if (select md5(prosrc) from pg_proc where oid = v.sig::regprocedure) is distinct from v.next
       and (select md5(prosrc) from pg_proc where oid = v.sig::regprocedure) is distinct from v.pred
    then
      raise exception '0670 rollback refused: % is not the 0670 or predecessor body', v.sig;
    end if;
  end loop;

  if to_regclass('atum_private.agent_runtime_moving_deadline_idx') is not null then
    select pg_get_indexdef('atum_private.agent_runtime_moving_deadline_idx'::regclass) into v_idxdef;
    if v_idxdef is distinct from $idx$CREATE INDEX agent_runtime_moving_deadline_idx ON atum_private.agent_runtime USING btree (moving_deadline) WHERE (state = 'moving'::text)$idx$ then
      raise exception '0670 rollback refused: unexpected agent_runtime_moving_deadline_idx definition: %', v_idxdef;
    end if;
  end if;
end $guard$;

CREATE OR REPLACE FUNCTION atum.agent_runtime_start(p_computer uuid, p_incarnation uuid, p_digest text, p_agent uuid, p_audience text, p_generation bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
declare r atum_private.agent_runtime; token text; deadline timestamptz;
begin
 perform atum.agent_runtime_host_snapshot(p_computer,p_incarnation,p_digest);
 select * into strict r from atum_private.agent_runtime where agent=p_agent;
 perform atum.agent_runtime_guard(r.owner,p_agent,'hermes',p_generation,p_computer);
 if r.state<>'active' or r.desired<>'running' or r.incarnation is distinct from p_incarnation or p_audience is distinct from r.audience then raise exception 'runtime_stale'; end if;
 token:=gen_random_uuid()::text||gen_random_uuid()::text;
 deadline:=clock_timestamp()+interval '60 seconds';
 -- A fresh process start revokes the previous process bearer, even at the same epoch.
 delete from atum_private.agent_runtime_credentials where agent=p_agent or expires_at<=clock_timestamp();
 insert into atum_private.agent_runtime_credentials values(encode(sha256(convert_to(token,'UTF8')),'hex'),p_agent,p_generation,p_computer,p_incarnation,p_audience,deadline);
 return jsonb_build_object('credential',token,'expires_at',deadline,'binding',(to_jsonb(r)-'ratelimit_override_receipt'));
end $function$;
revoke all on function atum.agent_runtime_start(uuid, uuid, text, uuid, text, bigint)
  from public, anon, authenticated;
grant execute on function atum.agent_runtime_start(uuid, uuid, text, uuid, text, bigint)
  to service_role;

CREATE OR REPLACE FUNCTION atum.agent_runtime_credential_renew(p_credential text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
declare r jsonb; deadline timestamptz;
begin
 r:=atum.agent_runtime_credential_check(p_credential);
 deadline:=case when r->>'desired'='draining' then (r->>'moving_deadline')::timestamptz
 else clock_timestamp()+interval '60 seconds' end;
 update atum_private.agent_runtime_credentials set expires_at=deadline
 where digest=encode(sha256(convert_to(p_credential,'UTF8')),'hex') and expires_at>clock_timestamp();
 if not found then raise exception 'runtime_credential_denied'; end if;
 return jsonb_build_object('expires_at',deadline,'binding',r);
end $function$;
revoke all on function atum.agent_runtime_credential_renew(text)
  from public, anon, authenticated;
grant execute on function atum.agent_runtime_credential_renew(text)
  to service_role;

CREATE OR REPLACE FUNCTION atum.host_payment_authority(p_computer uuid, p_incarnation uuid, p_digest text, p_owner uuid, p_agent uuid, p_generation bigint)
 RETURNS jsonb
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
  select atum_private.host_payment_authority_core(
    p_computer, p_incarnation, p_digest, p_owner, p_agent, p_generation
  )
$function$;
revoke all on function atum.host_payment_authority(uuid, uuid, text, uuid, uuid, bigint)
  from public, anon, authenticated;
grant execute on function atum.host_payment_authority(uuid, uuid, text, uuid, uuid, bigint)
  to service_role;

CREATE OR REPLACE FUNCTION atum_private.host_bridge_binding(p_computer uuid, p_incarnation uuid, p_digest text, p_owner uuid, p_agent uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
declare r jsonb;
begin
 select value into r from jsonb_array_elements(atum.agent_runtime_host_snapshot(p_computer,p_incarnation,p_digest))
 where value->>'owner'=p_owner::text and value->>'agent'=p_agent::text;
 if r is null then raise exception 'runtime_binding_invalid'; end if;
 return r;
end $function$;
revoke all on function atum_private.host_bridge_binding(uuid, uuid, text, uuid, uuid)
  from public, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION atum.s2_personal_host_account(p_computer uuid, p_incarnation uuid, p_digest text, p_owner uuid, p_agent uuid, p_generation bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
declare r jsonb; result jsonb; owner_language text := 'en';
begin
 select value into r from jsonb_array_elements(atum.agent_runtime_host_snapshot(p_computer,p_incarnation,p_digest))
 where value->>'owner'=p_owner::text and value->>'agent'=p_agent::text and (value->>'generation')::bigint=p_generation;
 if r is null then raise exception 'runtime_binding_invalid'; end if;
 -- 0441 is held in production. Read it only when installed; use English without an owner preference.
 if to_regclass('atum_private.owner_languages') is not null then
   execute 'select language from atum_private.owner_languages where owner=$1'
     into owner_language using p_owner;
 end if;
 select jsonb_build_object('ownerPrincipal',p_owner,'agentPrincipal',p_agent,'executorId',e.executor,'mxid',m.matrix_user,'agentUserId',m.matrix_user,
 'ownerUserId',(select matrix_user from atum_private.human_matrix_users where principal=p_owner),
 'ownerRoom',coalesce(p.room_id,(select room_id from atum_private.mobile_agent_lifecycle_requests where owner=p_owner and agent=p_agent and room_id is not null limit 1)),
 'isMain',a.is_default,'isNew',p.agent is not null,'activatedAt',coalesce(p.created_at,e.created_at,a.created_at),
 'ownerTimeZone',coalesce(z.zone,'Asia/Ho_Chi_Minh'),'ownerLanguage',coalesce(owner_language,'en'),
 'googleConnected',exists(select 1 from atum_private.google_connections g where g.owner=p_owner and g.state='ready'),
 'firstLearningAdmitted',exists(select 1 from atum_private.first_run_google f where f.owner=p_owner and f.assistant=a.id and f.state='admitted'),
 'model',d.definition->>'model_alias','persona',d.definition->>'soul','listingSkills',coalesce((select h.skills from atum_private.open_agent_hires h
 join atum_private.matrix_agent_create_requests q on q.owner=h.owner and q.request=h.request
 where h.owner=p_owner and q.agent=p_agent),'{}'::jsonb),'definitionRevision',a.definition_revision,'identityRevision',a.identity_revision,'privateInstructions','',
 'matrixSession',p.agent is not null)
 into result from atum.matrix_agents m join atum.assistants a on a.owner_principal=m.owner and a.principal=m.principal
 join atum_private.assistant_definitions d on d.assistant_id=a.id
 left join atum_private.agent_runtime_placements p on p.owner=m.owner and p.agent=m.principal and p.state='active'
 left join atum_private.cloud_enrollments e on e.owner=m.owner and e.agent=m.principal and e.kind='cloud' and e.state='active' and e.trust='trusted'
 left join atum_private.owner_time_zones z on z.owner=m.owner
 where m.owner=p_owner and m.principal=p_agent and a.status='active';
 if result is null then raise exception 'runtime_binding_invalid'; end if;
 return result;
end $function$;
revoke all on function atum.s2_personal_host_account(uuid, uuid, text, uuid, uuid, bigint)
  from public, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION atum.company_pre_0543_host_account(p_computer uuid, p_incarnation uuid, p_digest text, p_owner uuid, p_agent uuid, p_generation bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
declare b jsonb; result jsonb; owner_language text := 'en';
begin
 if exists(select 1 from atum.principals where id=p_owner and kind='human') then
 return atum.s2_personal_host_account(p_computer,p_incarnation,p_digest,p_owner,p_agent,p_generation); end if;
 if not exists(select 1 from jsonb_array_elements(atum.agent_runtime_host_snapshot(p_computer,p_incarnation,p_digest)) r
 where r->>'owner'=p_owner::text and r->>'agent'=p_agent::text and (r->>'generation')::bigint=p_generation)
 then raise exception 'runtime_binding_invalid'; end if;
 b:=atum_private.company_host_agent_binding(p_agent);
 -- 0441 is held in production; do not bind its optional table at CREATE time.
 if to_regclass('atum_private.owner_languages') is not null then
   execute 'select coalesce(
     (select language from atum_private.owner_languages where owner=$1),
     (select l.language from atum_private.company_workspaces w
       join atum_private.owner_languages l on l.owner=w.owner
       where w.principal=$1 and w.retired_at is null),
     ''en'')'
     into owner_language using p_owner;
 end if;
 select jsonb_build_object('ownerPrincipal',p_owner,'agentPrincipal',p_agent,'executorId',e.executor,
 'mxid',m.matrix_user,'agentUserId',m.matrix_user,'ownerUserId',null,'ownerRoom',pb.room,
 'isMain',false,'isNew',false,'activatedAt',e.created_at,'ownerTimeZone','Asia/Ho_Chi_Minh','ownerLanguage',coalesce(owner_language,'en'),
 'googleConnected',false,'firstLearningAdmitted',false,'model',null,
 'persona',null,'privateInstructions','','matrixSession',false,'companyBinding',b,
 'companyProfile',atum_private.s2_company_profile((b->>'memberPrincipal')::uuid,p_owner,
 b#>>'{audience,kind}' is not distinct from 'company'))
 into result from atum.matrix_agents m join atum_private.cloud_enrollments e on e.owner=m.owner and e.agent=m.principal
 left join atum_private.company_private_cos_bindings pb on pb.company=m.owner and pb.agent=m.principal
 where m.owner=p_owner and m.principal=p_agent and e.kind in ('company_ai','company_private_cos')
 and e.state='active' and e.trust='trusted';
 if result is null then raise exception 'runtime_binding_invalid'; end if;
 return result;
end $function$;
revoke all on function atum.company_pre_0543_host_account(uuid, uuid, text, uuid, uuid, bigint)
  from public, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION atum.guest_pre_0601_host_account(p_computer uuid, p_incarnation uuid, p_digest text, p_owner uuid, p_agent uuid, p_generation bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
declare b jsonb; result jsonb;
begin
 if not exists(select 1 from atum_private.cloud_enrollments where agent=p_agent and kind='company_agent') then
 return atum.company_pre_0543_host_account(p_computer,p_incarnation,p_digest,p_owner,p_agent,p_generation); end if;
 -- p_digest authenticates the host via the existing snapshot, NOT an image hash.
 if not exists(select 1 from jsonb_array_elements(atum.agent_runtime_host_snapshot(p_computer,p_incarnation,p_digest)) r
 where r->>'owner'=p_owner::text and r->>'agent'=p_agent::text and (r->>'generation')::bigint=p_generation)
 then raise exception 'runtime_binding_invalid'; end if;
 b:=atum_private.company_agent_prepare_scope(p_agent,false);
 if (b->>'owner',b->>'computer',b->>'incarnation',(b->>'generation')::bigint)
 is distinct from (p_owner::text,p_computer::text,p_incarnation::text,p_generation) then raise exception 'runtime_binding_invalid'; end if;
 select jsonb_build_object('ownerPrincipal',p_owner,'agentPrincipal',p_agent,'executorId',h.executor,
 'mxid',m.matrix_user,'agentUserId',m.matrix_user,'ownerUserId',null,'ownerRoom',cr.room,
 'isMain',false,'isNew',false,'ownerTimeZone','Asia/Ho_Chi_Minh','ownerLanguage','vi',
 'googleConnected',false,'firstLearningAdmitted',false,'model',h.model,
 'persona',h.definition->>'soul','privateInstructions','','listingSkills',h.skills,
 'matrixSession',false,'companyBinding',b,'companyRole','company-agent') into result
 from atum_private.company_agent_hires h
 join atum.matrix_agents m on m.owner=h.company and m.principal=h.agent
 join atum_private.company_channel_rooms cr on cr.company=h.company and cr.channel=(b->>'channelId')::uuid
 where h.id=(b->>'hireId')::uuid;
 if result is null then raise exception 'runtime_binding_invalid'; end if;
 return result;
end $function$;
revoke all on function atum.guest_pre_0601_host_account(uuid, uuid, text, uuid, uuid, bigint)
  from public, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION atum_private.ratelimit_pre_host_snapshot(p_computer uuid, p_incarnation uuid, p_digest text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
declare result jsonb;
begin
 if not exists(select 1 from atum_private.agent_runtime_hosts where computer=p_computer and incarnation=p_incarnation and digest=p_digest) then raise exception 'runtime_host_denied'; end if;
 perform atum.agent_runtime_expire_moves();
 select coalesce(jsonb_agg(to_jsonb(r) order by r.agent),'[]'::jsonb) into result from atum_private.agent_runtime r
 where r.computer=p_computer and r.incarnation=p_incarnation and r.runtime='hermes'
 and (exists(select 1 from atum.principals p where p.id=r.owner and p.kind='human' and p.state='active') or atum_private.company_runtime_eligible(r.owner,r.agent))
 and atum_private.agent_runtime_enrolled(r.owner,r.agent);
 return result;
end $function$;
revoke all on function atum_private.ratelimit_pre_host_snapshot(uuid, uuid, text)
  from public, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION atum.agent_runtime_host_enrollments()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
begin
 return (select coalesce(jsonb_agg(jsonb_build_object('computer',h.computer,'incarnation',h.incarnation,
 'digest',h.digest,'owners',coalesce((select jsonb_agg(distinct r.owner order by r.owner)
 from atum_private.agent_runtime r where r.computer=h.computer and r.incarnation=h.incarnation
 and r.runtime='hermes' and atum_private.agent_runtime_enrolled(r.owner,r.agent)
 and (exists(select 1 from atum.principals p where p.id=r.owner and p.state='active' and p.kind='human') or atum_private.company_runtime_eligible(r.owner,r.agent))),'[]'::jsonb))
 order by h.computer),'[]'::jsonb) from atum_private.agent_runtime_hosts h);
end $function$;
revoke all on function atum.agent_runtime_host_enrollments()
  from public, anon, authenticated;
grant execute on function atum.agent_runtime_host_enrollments()
  to service_role;

drop index if exists atum_private.agent_runtime_moving_deadline_idx;

do $$
declare
  v record;
begin
  for v in select * from (values
    ('atum.agent_runtime_start(uuid,uuid,text,uuid,text,bigint)', '438562899f171bc69eb52d3dc0c1082a'),
    ('atum.agent_runtime_credential_renew(text)', '6dd3333cff927dc8128a21e8def1bb7d'),
    ('atum.host_payment_authority(uuid,uuid,text,uuid,uuid,bigint)', '0ccea61256c3c346500ab816e71bd30f'),
    ('atum_private.host_bridge_binding(uuid,uuid,text,uuid,uuid)', 'e22023d1167863bea642e41eeef68967'),
    ('atum.s2_personal_host_account(uuid,uuid,text,uuid,uuid,bigint)', '69356813c975c7746c14536073ecad91'),
    ('atum.company_pre_0543_host_account(uuid,uuid,text,uuid,uuid,bigint)', 'f65fc7895884d215641bb6fea05a65e8'),
    ('atum.guest_pre_0601_host_account(uuid,uuid,text,uuid,uuid,bigint)', '9cb88c7b722bafbf1dfb4c39a82856c8'),
    ('atum_private.ratelimit_pre_host_snapshot(uuid,uuid,text)', 'd37bf573d466986118bf047f227ed686'),
    ('atum.agent_runtime_host_enrollments()', '35e22718e051371cc81a3c9326bf6582')
  ) t(sig, pred) loop
    if (select md5(prosrc) from pg_proc where oid = v.sig::regprocedure) is distinct from v.pred then
      raise exception '0670 rollback post-check failed: % md5 mismatch', v.sig;
    end if;
  end loop;
  if to_regclass('atum_private.agent_runtime_moving_deadline_idx') is not null then
    raise exception '0670 rollback post-check failed: agent_runtime_moving_deadline_idx still exists';
  end if;
end $$;

commit;
