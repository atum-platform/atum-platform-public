-- Activation-readiness guard for the dark account-membership foundation.
-- Supabase Auth deletion is allowed only after Atum's canonical retirement
-- path has released app identities and verified-identifier claims.

create function atum_private.guard_auth_user_delete()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  membership_status text;
begin
  select membership.status into membership_status
  from atum.account_memberships membership
  where membership.user_id = old.id
  for key share;

  if membership_status is not null and membership_status <> 'deleted' then
    raise exception 'account_membership_retirement_required' using errcode = '55000';
  end if;

  return old;
end;
$$;

revoke all on function atum_private.guard_auth_user_delete()
  from public, anon, authenticated, service_role;

create trigger auth_users_require_account_membership_retirement
  before delete on auth.users
  for each row execute function atum_private.guard_auth_user_delete();
