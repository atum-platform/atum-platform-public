-- Disposable replay diagnostics: current call edges and execution identities.
select 'HELPER_CALLER '||p.oid::regprocedure::text||' <- '||c.oid::regprocedure::text||
  ' definer='||c.prosecdef||' owner='||pg_get_userbyid(c.proowner)
from pg_proc p join pg_namespace n on n.oid=p.pronamespace
join pg_proc c on c.prosrc ~ ('atum_private\.'||p.proname||'\s*\(')
join pg_namespace cn on cn.oid=c.pronamespace
where n.nspname='atum_private' and cn.nspname in ('atum','atum_private') and p.proname in (
'retire_private_advisory_owner_delete','private_advisory_context_text','bump_private_advisory_context',
'private_advisory_assert_owner','assert_private_advisory_roster','enforce_private_advisory_conversation_roster',
'enforce_private_advisory_member_roster','private_advisory_human_guard','reclaim_expired_private_advisory_leases',
'agent_sweep_suppress_offer','agent_sweep_settle_valid','agent_sweep_settle') order by p.proname,c.oid::regprocedure::text;

-- Check the whole catalog, not just the twelve intended objects.
do $$ begin
 if exists(
  select 1 from public.helper_0487_before b
  full join (select * from pg_proc where prokind='f') p using(oid)
  where b.definition is distinct from pg_get_functiondef(p.oid)
    or b.proowner is distinct from p.proowner
    or (select jsonb_agg(to_jsonb(a) order by grantee,grantor,privilege_type,is_grantable)
        from aclexplode(coalesce(b.proacl,acldefault('f',b.proowner))) a
        where a.grantee<>0 or b.oid not in (
          'atum_private.retire_private_advisory_owner_delete()'::regprocedure,
          'atum_private.private_advisory_context_text(text)'::regprocedure,
          'atum_private.bump_private_advisory_context()'::regprocedure,
          'atum_private.private_advisory_assert_owner(uuid,uuid)'::regprocedure,
          'atum_private.assert_private_advisory_roster(uuid)'::regprocedure,
          'atum_private.enforce_private_advisory_conversation_roster()'::regprocedure,
          'atum_private.enforce_private_advisory_member_roster()'::regprocedure,
          'atum_private.private_advisory_human_guard()'::regprocedure,
          'atum_private.reclaim_expired_private_advisory_leases()'::regprocedure,
          'atum_private.agent_sweep_suppress_offer(uuid,text)'::regprocedure,
          'atum_private.agent_sweep_settle_valid(jsonb)'::regprocedure,
          'atum_private.agent_sweep_settle(uuid,uuid,text,jsonb)'::regprocedure))
       is distinct from
       (select jsonb_agg(to_jsonb(a) order by grantee,grantor,privilege_type,is_grantable)
        from aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a)
 ) then raise exception '0487 changed more than twelve PUBLIC grants'; end if;
end $$;
select 'HELPER_0487_EXACT_FORWARD_OK only_twelve_public_execute_revokes';
