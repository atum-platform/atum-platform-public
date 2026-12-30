-- Closed-beta entry gate for the production cutover.
--
-- `0047`-`0049` established account membership, but a membership is created
-- `active` for anyone who authenticates with a verified identifier. That is
-- identity deduplication plus a suspend switch, not an entry gate: it cannot
-- keep a stranger who found the production URL out of the product.
--
-- This adds the missing gate as a separate, runtime-toggleable concern, using
-- the same shape as `account_membership_data_access_allowed`: a private
-- singleton flag, a definer-rights predicate that answers only about the
-- calling user, and no caller-selected argument.
--
-- Bootstrapping is deliberate. `enforced` ships `false`, so the founder signs
-- in to a fresh production database normally and mints invites. Flipping
-- `enforced` to `true` then closes the door behind them: having minted an
-- invite is itself a grant, so the founder does not need an allowlist row and
-- cannot lock themselves out by enabling the gate.

create table atum_private.beta_access_settings (
  singleton boolean primary key default true check (singleton),
  enforced boolean not null default false,
  updated_at timestamptz not null default now()
);

insert into atum_private.beta_access_settings (singleton, enforced)
values (true, false);

create trigger beta_access_settings_set_updated_at
  before update on atum_private.beta_access_settings
  for each row execute function atum.set_updated_at();

alter table atum_private.beta_access_settings enable row level security;
revoke all on atum_private.beta_access_settings
  from public, anon, authenticated, service_role;

-- An explicit operator allowlist for accounts that must reach the product
-- without an invite edge: the founder on a rebuilt database, a support account,
-- or a device-test account. It is deliberately not writable from the product.
create table atum_private.beta_access_allowlist (
  user_id uuid primary key references auth.users (id) on delete cascade,
  note text not null check (char_length(trim(note)) between 1 and 200),
  created_at timestamptz not null default now()
);

alter table atum_private.beta_access_allowlist enable row level security;
revoke all on atum_private.beta_access_allowlist
  from public, anon, authenticated, service_role;

-- Three ways to hold access, checked against the calling user only:
--   1. the gate is not enforced;
--   2. an explicit operator allowlist row;
--   3. an invite edge in either direction -- the account minted an invite, or
--      redeemed one. Redemption already creates the mutual contact rows and the
--      direct conversation, so an invited friend lands connected.
create function atum.has_beta_access()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce((
    select not settings.enforced or (
      (select auth.uid()) is not null and (
        exists (
          select 1
          from atum_private.beta_access_allowlist allowed
          where allowed.user_id = (select auth.uid())
        )
        or exists (
          select 1
          from atum.invites invite
          where invite.inviter_user_id = (select auth.uid())
        )
        or exists (
          select 1
          from atum.invite_redemptions redemption
          where redemption.redeemer_user_id = (select auth.uid())
        )
      )
    )
    from atum_private.beta_access_settings settings
    where settings.singleton
  ), false);
$$;

revoke all on function atum.has_beta_access()
  from public, anon, authenticated, service_role;
grant execute on function atum.has_beta_access() to authenticated;
