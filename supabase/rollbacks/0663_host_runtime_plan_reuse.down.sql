-- Restore the pre-0663 SQL-language bodies of the five host runtime read
-- functions, byte for byte (0479/0495/0466/0527/0480 lineage as installed
-- through 0662). Refuses any body other than 0663's or the predecessor's.
-- Grants are untouched by CREATE OR REPLACE. Reapply 0663 to restore plan reuse.
begin;
set local lock_timeout = '5s';
do $$
declare v record;
begin
  for v in select * from (values
    ('atum_private.s2_personal_enrolled(uuid,uuid)','4e5ffca6a3456e8d1bb1e87c4f167b1f','b35e38d6de7847d644181c65d82436ea'),
    ('atum_private.agent_runtime_enrolled(uuid,uuid)','7e149fb2fd4f387fc62e3ea4320b80da','a7447b28f70dba80be2131f376d05177'),
    ('atum_private.agent_ratelimit_verified(uuid)','0fdb8db276e1db7ff68cae6b83efd809','622b727791c19d5f125a0076066e6390'),
    ('atum.agent_runtime_host_snapshot(uuid,uuid,text)','f095d623b04eddcb14647ef5657601d1','578c03db0647b1c52290eb41f23851e6'),
    ('atum.agent_runtime_host_enrollments()','43a64677665c70e1388cc53c661e4740','35e22718e051371cc81a3c9326bf6582')
  ) t(sig,pred,next) loop
    if (select md5(prosrc) from pg_proc where oid=v.sig::regprocedure) is distinct from v.next
       and (select md5(prosrc) from pg_proc where oid=v.sig::regprocedure) is distinct from v.pred
    then raise exception '0663 rollback refused: % is not the 0663 or predecessor body', v.sig; end if;
  end loop;
end $$;
CREATE OR REPLACE FUNCTION atum_private.s2_personal_enrolled(p_owner uuid, p_agent uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
 select exists(select 1 from atum_private.cloud_enrollments e where e.owner=p_owner and e.agent=p_agent
 and e.kind='cloud' and e.state='active' and e.trust='trusted')
 or exists(select 1 from atum_private.agent_runtime_placements e where e.owner=p_owner and e.agent=p_agent
 and e.state='active' and e.disclosure_basis='service_policy')
$function$
;
CREATE OR REPLACE FUNCTION atum_private.agent_runtime_enrolled(p_owner uuid, p_agent uuid)
 RETURNS boolean
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
 select atum_private.s2_personal_enrolled(p_owner,p_agent)
 or atum_private.company_runtime_eligible(p_owner,p_agent)
$function$
;
CREATE OR REPLACE FUNCTION atum_private.agent_ratelimit_verified(p_agent uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
 select coalesce((select r.ratelimit_override_receipt->>'matrix_user'=a.matrix_user
   and r.ratelimit_override_receipt->'override'='{"messages_per_second":0,"burst_count":0}'::jsonb
   and r.ratelimit_override_receipt->>'cleanup'='complete'
   from atum_private.agent_runtime r join atum.matrix_agents a on a.principal=r.agent and a.owner=r.owner
   where r.agent=p_agent),false)
$function$
;
CREATE OR REPLACE FUNCTION atum.agent_runtime_host_snapshot(p_computer uuid, p_incarnation uuid, p_digest text)
 RETURNS jsonb
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
 select coalesce(jsonb_agg(atum_private.s2_native_runtime_scope((row-'ratelimit_override_receipt')||jsonb_build_object(
   'ratelimit_override_applied',atum_private.agent_ratelimit_verified((row->>'agent')::uuid))) order by row->>'agent'),'[]'::jsonb)
 from jsonb_array_elements(atum_private.ratelimit_pre_host_snapshot(p_computer,p_incarnation,p_digest)) row
$function$
;
CREATE OR REPLACE FUNCTION atum.agent_runtime_host_enrollments()
 RETURNS jsonb
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
 select coalesce(jsonb_agg(jsonb_build_object('computer',h.computer,'incarnation',h.incarnation,
 'digest',h.digest,'owners',coalesce((select jsonb_agg(distinct r.owner order by r.owner)
 from atum_private.agent_runtime r where r.computer=h.computer and r.incarnation=h.incarnation
 and r.runtime='hermes' and atum_private.agent_runtime_enrolled(r.owner,r.agent)
 and (exists(select 1 from atum.principals p where p.id=r.owner and p.state='active' and p.kind='human') or atum_private.company_runtime_eligible(r.owner,r.agent))),'[]'::jsonb))
 order by h.computer),'[]'::jsonb) from atum_private.agent_runtime_hosts h
$function$
;
commit;
