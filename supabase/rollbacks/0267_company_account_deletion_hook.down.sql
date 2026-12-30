-- 0267 rollback: remove the account-deletion entry point and restore 0248's
-- atum.company_member_revoke byte for byte by renaming the frozen predecessor object
-- back. Refuses a tampered body, a partial 0267 state, and a state where a 0267 account
-- deletion is still revoking (its ban witness is pending); a repeated rollback is a no-op.
-- No channel, room or message is touched.
-- Forward migration: supabase/migrations/0267_company_account_deletion_hook.sql.
begin;
set local lock_timeout = '10s';

do $rollback$
declare actual text;
begin
  if to_regprocedure('atum.company_account_deletion(uuid,uuid)') is null
    and to_regprocedure('atum.company_member_revoke_pre_0267(text,uuid,uuid,uuid,uuid,jsonb)') is null then
    select md5(prosrc) into actual from pg_proc
      where oid='atum.company_member_revoke(text,uuid,uuid,uuid,uuid,jsonb)'::regprocedure;
    if actual is distinct from 'bf9e6838a073b6461556f9aee13e0fbd' then
      raise exception 'unsafe_0267_rollback: rolled-back core changed (%)',coalesce(actual,'missing');
    end if;
    return;
  end if;
  if to_regprocedure('atum.company_account_deletion(uuid,uuid)') is null
    or to_regprocedure('atum.company_member_revoke_pre_0267(text,uuid,uuid,uuid,uuid,jsonb)') is null then
    raise exception 'unsafe_0267_rollback: partial 0267 state';
  end if;
  select md5(prosrc) into actual from pg_proc
    where oid='atum.company_member_revoke(text,uuid,uuid,uuid,uuid,jsonb)'::regprocedure;
  if actual is distinct from '81f93d36b7eb2188f7a4e9a32ceed97c' then
    raise exception 'unsafe_0267_rollback: current body changed (%)',coalesce(actual,'missing');
  end if;
  select md5(prosrc) into actual from pg_proc
    where oid='atum.company_account_deletion(uuid,uuid)'::regprocedure;
  if actual is distinct from '4947f3c03fe80f597c631aa053655049' then
    raise exception 'unsafe_0267_rollback: entry point changed (%)',coalesce(actual,'missing');
  end if;
  select md5(prosrc) into actual from pg_proc
    where oid='atum.company_member_revoke_pre_0267(text,uuid,uuid,uuid,uuid,jsonb)'::regprocedure;
  if actual is distinct from 'bf9e6838a073b6461556f9aee13e0fbd' then
    raise exception 'unsafe_0267_rollback: predecessor body changed (%)',coalesce(actual,'missing');
  end if;
  if exists(select 1 from atum_private.company_revocations r
      join atum_private.company_memberships m
        on m.company=r.company and m.member=r.member
      where r.entry='account-deletion' and m.state='revoking') then
    raise exception '0267 rollback refused: an account deletion is still revoking';
  end if;

  execute 'drop function atum.company_account_deletion(uuid,uuid)';
  execute 'drop function atum.company_member_revoke(text,uuid,uuid,uuid,uuid,jsonb)';
  execute 'alter function atum.company_member_revoke_pre_0267(text,uuid,uuid,uuid,uuid,jsonb)
    rename to company_member_revoke';
  execute 'revoke all on function atum.company_member_revoke(text,uuid,uuid,uuid,uuid,jsonb)
    from public,anon,authenticated,service_role';
  execute 'grant execute on function atum.company_member_revoke(text,uuid,uuid,uuid,uuid,jsonb)
    to service_role';
end
$rollback$;

commit;
