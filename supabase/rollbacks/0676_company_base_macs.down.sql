-- Paired rollback for 0676_company_base_macs.sql.
-- Refuses while any active Company Base Mac or live (issued or redeemed) turn grant exists,
-- or while an unexpired possession-proof nonce could still be replayed.
-- Drops only 0676's own triggers, functions, and tables without CASCADE.
begin;
set local lock_timeout = '5s';

do $guard$
begin
  if pg_catalog.to_regclass('atum_private.company_base_macs') is null
    or pg_catalog.to_regclass('atum_private.company_base_mac_tombstones') is null
    or pg_catalog.to_regclass('atum_private.company_base_mac_nonces') is null
    or pg_catalog.to_regclass('atum_private.company_base_mac_grants') is null then
    raise exception '0676 rollback refused: 0676 is not installed';
  end if;
end $guard$;

lock table
  atum_private.company_base_macs,
  atum_private.company_base_mac_tombstones,
  atum_private.company_base_mac_nonces,
  atum_private.company_base_mac_grants
in access exclusive mode;

do $rows$
begin
  if exists (select 1 from atum_private.company_base_macs where state = 'active') then
    raise exception '0676 rollback refused: active company base macs exist';
  end if;
  if exists (
    select 1 from atum_private.company_base_mac_grants
    where state in ('issued', 'redeemed') and expires_at > pg_catalog.clock_timestamp()
  ) then
    raise exception '0676 rollback refused: live base mac grants exist';
  end if;
  if exists (
    select 1 from atum_private.company_base_mac_grants g
    join atum_private.company_turns t on t.id = g.turn_id
    where t.state in ('open', 'closing') or t.disposition in ('pending', 'reply', 'notice')
  ) then
    raise exception '0676 rollback refused: unsettled base mac turns exist';
  end if;
  if exists (
    select 1 from atum_private.company_base_mac_nonces
    where expires_at > pg_catalog.clock_timestamp()
  ) then
    raise exception '0676 rollback refused: unexpired possession proof nonces exist';
  end if;
end $rows$;

drop trigger company_base_mac_guard_wallet on atum_private.company_turn_calls;
drop trigger z_company_base_mac_before_principal_delete on atum.principals;
drop trigger z_company_base_mac_on_principal_delete on atum.principals;
drop trigger z_company_base_mac_on_device_delete on atum_private.device_services;
drop trigger z_company_base_mac_on_device_update on atum_private.device_services;
drop trigger z_company_base_mac_on_workspace_change on atum_private.company_workspaces;
drop trigger z_company_base_mac_on_membership_change on atum_private.company_memberships;

drop function
  atum.company_base_mac_grant_check(uuid, uuid, bigint, integer),
  atum.company_base_mac_grant_revoke(uuid, uuid, text),
  atum.company_base_mac_grant_redeem(text, uuid, uuid, uuid, bigint, uuid, bigint, text, text, integer),
  atum.company_base_mac_grant_mint(uuid, uuid, uuid, bigint, text, text, text, integer, uuid, integer),
  atum.company_base_mac_heartbeat(uuid, uuid, uuid, integer, bigint, text),
  atum.company_base_mac_clear(uuid, uuid, bigint),
  atum.company_base_mac_set(uuid, uuid, jsonb, jsonb, text, text, integer),
  atum.company_base_mac_status(uuid, uuid, integer),
  atum_private.company_base_mac_on_principal_delete(),
  atum_private.company_base_mac_on_device_change(),
  atum_private.company_base_mac_on_workspace_change(),
  atum_private.company_base_mac_on_membership_change(),
  atum_private.company_base_mac_revoke_internal(uuid, text, uuid),
  atum_private.company_base_mac_status_json(uuid, atum_private.company_base_macs, integer),
  atum_private.company_base_mac_role(uuid, uuid, boolean),
  atum_private.company_base_mac_turn_allowed(uuid, uuid, uuid, uuid, bigint, uuid),
  atum_private.company_base_mac_guard_wallet(),
  atum_private.company_base_mac_ts(timestamptz);

drop table atum_private.company_base_mac_grants;
drop table atum_private.company_base_mac_nonces;
drop table atum_private.company_base_mac_tombstones;
drop table atum_private.company_base_macs;

notify pgrst, 'reload schema';
commit;
