-- Member-authorized app disconnect wrapper. The underlying identity mutation
-- remains private; the service runtime receives only this fixed-reason,
-- server-idempotent entrypoint and must bind target_user_id to its actor.

create function atum.member_disconnect_app_account(
  target_user_id uuid,
  target_app_id uuid
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  target_installation atum.app_installations%rowtype;
  target_link atum.app_account_links%rowtype;
  authoritative_link_count integer;
  transition_result boolean;
  stable_idempotency_key text;
begin
  if target_user_id is null or target_app_id is null then
    return pg_catalog.jsonb_build_object(
      'state', 'unavailable',
      'reason', 'invalid_target'
    );
  end if;

  -- Serialize the membership check, authority read, server-owned replay key,
  -- and transition with every other identity mutation for this app/member.
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(
    'atum.identity:' || target_app_id::text || ':' || target_user_id::text, 0
  ));

  if not exists (
    select 1
    from atum.account_memberships membership
    where membership.user_id = target_user_id
      and membership.status = 'active'
  ) then
    return pg_catalog.jsonb_build_object(
      'state', 'unavailable',
      'reason', 'membership_inactive'
    );
  end if;

  select * into target_installation
  from atum.app_installations installation
  where installation.app_id = target_app_id
    and installation.user_id = target_user_id
    and installation.status in ('active', 'revoked')
  for update;

  if target_installation.id is null then
    if exists (
      select 1 from atum.app_installations installation
      where installation.app_id = target_app_id
        and installation.user_id = target_user_id
    ) or exists (
      select 1 from atum.app_subjects subject
      where subject.app_id = target_app_id
        and subject.user_id = target_user_id
    ) then
      return pg_catalog.jsonb_build_object(
        'state', 'unavailable',
        'reason', 'identity_inconsistent'
      );
    end if;
    return pg_catalog.jsonb_build_object('state', 'never_linked');
  end if;

  select count(*)::integer into authoritative_link_count
  from atum.app_account_links link
  where link.installation_id = target_installation.id
    and link.authority_state in ('provisional', 'active');

  if authoritative_link_count > 1 then
    return pg_catalog.jsonb_build_object(
      'state', 'unavailable',
      'reason', 'multiple_authoritative_links'
    );
  end if;

  if authoritative_link_count = 0 then
    if exists (
      select 1 from atum.app_account_links link
      where link.installation_id = target_installation.id
        and link.authority_state = 'unlinked'
    ) then
      return pg_catalog.jsonb_build_object('state', 'unlinked');
    end if;
    if target_installation.link_epoch = 0 and not exists (
      select 1 from atum.app_account_links link
      where link.installation_id = target_installation.id
    ) then
      return pg_catalog.jsonb_build_object('state', 'never_linked');
    end if;
    return pg_catalog.jsonb_build_object(
      'state', 'unavailable',
      'reason', 'identity_inconsistent'
    );
  end if;

  select * into target_link
  from atum.app_account_links link
  where link.installation_id = target_installation.id
    and link.authority_state in ('provisional', 'active')
  for update;

  stable_idempotency_key := 'member-disconnect:'
    || target_installation.id::text
    || ':'
    || target_installation.link_epoch::text;
  if target_link.authority_state = 'provisional' then
    stable_idempotency_key := stable_idempotency_key
      || ':provisional:' || target_link.id::text;
  end if;

  transition_result := atum.unlink_app_account(
    target_app_id,
    target_user_id,
    'member_disconnected',
    stable_idempotency_key
  );

  if not transition_result or exists (
    select 1 from atum.app_account_links link
    where link.installation_id = target_installation.id
      and link.authority_state in ('provisional', 'active')
  ) then
    return pg_catalog.jsonb_build_object(
      'state', 'unavailable',
      'reason', 'authority_transition_failed'
    );
  end if;

  -- Return a fixed public state. Re-resolving here could misreport a committed
  -- withdrawal if the app is disabled concurrently, and could expose identity
  -- material if an invariant is broken.
  return pg_catalog.jsonb_build_object('state', 'unlinked');
end;
$$;

revoke all on function atum.member_disconnect_app_account(uuid,uuid)
  from public, anon, authenticated, service_role;
grant execute on function atum.member_disconnect_app_account(uuid,uuid)
  to service_role;
