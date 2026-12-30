-- Compare every replaced body and effective ACL with the actual replayed history.
do $$ begin
  if exists (
    select 1 from public.fp_predecessors_before b
    left join pg_proc p on p.oid=to_regprocedure(b.signature)
    where p.prosrc is distinct from b.body or b.acl is distinct from
      (select jsonb_agg(to_jsonb(a) order by grantee,privilege_type)
       from aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a)
  ) then raise exception '0442 rollback body/ACL drift'; end if;
end $$;
select 'COMPANY_AGENT_ALL_PREDECESSORS_ROLLBACK_OK';
