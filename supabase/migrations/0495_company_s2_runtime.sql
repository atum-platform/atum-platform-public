-- Connect G12 discovery/start to the existing company authority. No human enrollment.
begin;
-- Separate scope validity from process intent so stopped companies remain discoverable.
do $$ declare body text; changed text; begin
 select pg_get_functiondef('atum_private.company_host_agent_binding(uuid)'::regprocedure) into body;
 if position($scope$r.runtime<>'hermes' or r.state<>'active' or r.desired<>'running'$scope$ in body)=0 then raise exception '0495 scope predecessor drift'; end if;
 changed:=replace(body,'FUNCTION atum_private.company_host_agent_binding(', 'FUNCTION atum_private.company_runtime_scope(');
 changed:=replace(changed,$r$r.runtime<>'hermes' or r.state<>'active' or r.desired<>'running'$r$, $r$r.runtime<>'hermes' or r.state not in ('active','moving')$r$);
 if changed=body then raise exception '0495 company predecessor drift'; end if;
 execute changed;
end $$;
revoke all on function atum_private.company_runtime_scope(uuid) from public,anon,authenticated,service_role;
create function atum_private.company_runtime_eligible(p_owner uuid,p_agent uuid) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b jsonb;
begin
 b:=atum_private.company_runtime_scope(p_agent);
 return b->>'owner'=p_owner::text;
 exception when raise_exception then
 if sqlerrm='matrix_denied' then return false; end if;
 raise;
end $$;
revoke all on function atum_private.company_runtime_eligible(uuid,uuid) from public,anon,authenticated,service_role;
-- Preserve the personal enrollment predicate and add only the company authority path.
alter function atum_private.agent_runtime_enrolled(uuid,uuid) rename to s2_personal_enrolled;
create function atum_private.agent_runtime_enrolled(p_owner uuid,p_agent uuid) returns boolean
language sql security definer set search_path=pg_catalog,pg_temp as $$
 select atum_private.s2_personal_enrolled(p_owner,p_agent)
 or atum_private.company_runtime_eligible(p_owner,p_agent)
$$;
revoke all on function atum_private.agent_runtime_enrolled(uuid,uuid) from public,anon,authenticated,service_role;
-- G12 owner serialization only. Cloud human enrollment entry points retain their guard.
create function atum_private.agent_runtime_owner_serial(p_owner uuid) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 if atum_private.cloud_owner_serial(p_owner) then return true; end if;
 perform 1 from atum_private.company_workspaces w join atum.principals p on p.id=w.principal
 where w.principal=p_owner and w.retired_at is null and p.kind='organization' and p.state='active' for share of w,p;
 return found;
end $$;
revoke all on function atum_private.agent_runtime_owner_serial(uuid) from public,anon,authenticated,service_role;
do $$ declare f record; body text; changed text; rewritten integer:=0; begin
 for f in select p.oid from pg_proc p join pg_namespace n on n.oid=p.pronamespace
 where n.nspname in ('atum','atum_private') and p.proname in
 ('agent_runtime_configure','agent_runtime_begin','agent_runtime_finish','agent_runtime_abort',
 'agent_runtime_drained','agent_runtime_expire_moves','ratelimit_pre_agent_runtime_configure',
 'ratelimit_pre_agent_runtime_begin','ratelimit_pre_agent_runtime_finish','ratelimit_pre_agent_runtime_abort') loop
 body:=pg_get_functiondef(f.oid);
 changed:=replace(body,'atum_private.cloud_owner_serial(', 'atum_private.agent_runtime_owner_serial(');
 if changed<>body then execute changed; rewritten:=rewritten+1; end if;
 end loop;
 if rewritten<>10 then raise exception '0495 expected 10 owner rewrites, found %',rewritten; end if;
 rewritten:=0;
 -- Use current definitions, including 0466 receipt masking and 0479 enrollment changes.
 for f in select p.oid from pg_proc p join pg_namespace n on n.oid=p.pronamespace
 where n.nspname in ('atum','atum_private') and p.proname in
 ('agent_runtime_guard','ratelimit_pre_host_snapshot','ratelimit_pre_agent_runtime_snapshot',
 'agent_runtime_host_enrollments','agent_roster_runtime') loop
 body:=pg_get_functiondef(f.oid);
 changed:=replace(body,$r$exists(select 1 from atum.principals p where p.id=r.owner and p.kind='human' and p.state='active')$r$,
 $r$(exists(select 1 from atum.principals p where p.id=r.owner and p.kind='human' and p.state='active') or atum_private.company_runtime_eligible(r.owner,r.agent))$r$);
 changed:=replace(changed,$r$exists(select 1 from atum.principals p where p.id=r.owner and p.state='active' and p.kind='human')$r$,
 $r$(exists(select 1 from atum.principals p where p.id=r.owner and p.state='active' and p.kind='human') or atum_private.company_runtime_eligible(r.owner,r.agent))$r$);
 changed:=replace(changed,$r$exists(select 1 from atum.principals where id=p_owner and kind='human' and state='active')$r$,
 $r$(exists(select 1 from atum.principals where id=p_owner and kind='human' and state='active') or atum_private.company_runtime_eligible(p_owner,p_agent))$r$);
 if changed=body then raise exception '0495 projection predecessor drift: %',f.oid::regprocedure; end if;
 execute changed;
 rewritten:=rewritten+1;
 end loop;
 if rewritten<>5 then raise exception '0495 expected 5 projection rewrites, found %',rewritten; end if;
end $$;
-- Organization account facts derive from native company stores and the live binding.
-- The company profile readers come from 0442, which production holds: call them only when installed
-- (dynamic execution, so this function never references a missing function), else null.
create function atum_private.s2_company_profile(p_member uuid,p_owner uuid,p_company boolean) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v jsonb;
begin
 if p_company and to_regprocedure('atum.company_ai_profile_read(uuid,uuid)') is not null then
  execute 'select atum.company_ai_profile_read($1,$2)' into v using p_member,p_owner;
 elsif not p_company and to_regprocedure('atum.company_private_cos_profile_read(uuid,uuid)') is not null then
  execute 'select atum.company_private_cos_profile_read($1,$2)' into v using p_member,p_owner;
 end if;
 return v;
end $$;
revoke all on function atum_private.s2_company_profile(uuid,uuid,boolean) from public,anon,authenticated,service_role;
alter function atum.agent_runtime_host_account(uuid,uuid,text,uuid,uuid,bigint) rename to s2_personal_host_account;
revoke all on function atum.s2_personal_host_account(uuid,uuid,text,uuid,uuid,bigint) from public,anon,authenticated,service_role;
-- The rename keeps atum_host_bridge's grant; bridge-login.sql allows only its wanted list.
do $$ begin
 if exists(select 1 from pg_roles where rolname='atum_host_bridge') then
  execute 'revoke all on function atum.s2_personal_host_account(uuid,uuid,text,uuid,uuid,bigint) from atum_host_bridge';
 end if;
end $$;
create function atum.agent_runtime_host_account(p_computer uuid,p_incarnation uuid,p_digest text,p_owner uuid,p_agent uuid,p_generation bigint)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b jsonb; result jsonb;
begin
 if exists(select 1 from atum.principals where id=p_owner and kind='human') then
 return atum.s2_personal_host_account(p_computer,p_incarnation,p_digest,p_owner,p_agent,p_generation); end if;
 if not exists(select 1 from jsonb_array_elements(atum.agent_runtime_host_snapshot(p_computer,p_incarnation,p_digest)) r
 where r->>'owner'=p_owner::text and r->>'agent'=p_agent::text and (r->>'generation')::bigint=p_generation)
 then raise exception 'runtime_binding_invalid'; end if;
 b:=atum_private.company_host_agent_binding(p_agent);
 select jsonb_build_object('ownerPrincipal',p_owner,'agentPrincipal',p_agent,'executorId',e.executor,
 'mxid',m.matrix_user,'agentUserId',m.matrix_user,'ownerUserId',null,'ownerRoom',pb.room,
 'isMain',false,'isNew',false,'activatedAt',e.created_at,'ownerTimeZone','Asia/Ho_Chi_Minh','ownerLanguage','vi',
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
end $$;
revoke all on function atum.agent_runtime_host_account(uuid,uuid,text,uuid,uuid,bigint) from public,anon,authenticated;
grant execute on function atum.agent_runtime_host_account(uuid,uuid,text,uuid,uuid,bigint) to service_role;
-- Keep the bridge's existing access to the replaced account RPC (bridge-login.sql would re-grant it).
do $$ begin
 if exists(select 1 from pg_roles where rolname='atum_host_bridge') then
  execute 'grant execute on function atum.agent_runtime_host_account(uuid,uuid,text,uuid,uuid,bigint) to atum_host_bridge';
 end if;
end $$;
notify pgrst,'reload schema';
commit;
