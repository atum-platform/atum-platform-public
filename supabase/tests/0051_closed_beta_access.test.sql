begin;

create extension if not exists pgtap with schema extensions;
select plan(25);

-- Shape and authority ------------------------------------------------------

select has_function('atum', 'has_beta_access', array[]::text[],
  'the beta gate has no caller-selected account argument');
select ok((
  select procedure.prosecdef
  from pg_proc procedure
  join pg_namespace namespace on namespace.oid = procedure.pronamespace
  where namespace.nspname = 'atum' and procedure.proname = 'has_beta_access'
), 'the beta gate reads private settings with definer rights');
select ok((
  select procedure.proconfig @> array['search_path=""']
  from pg_proc procedure
  join pg_namespace namespace on namespace.oid = procedure.pronamespace
  where namespace.nspname = 'atum' and procedure.proname = 'has_beta_access'
), 'the beta gate pins an empty search path');
select ok(has_function_privilege('authenticated', 'atum.has_beta_access()', 'EXECUTE'),
  'authenticated callers can ask only for their own beta access');
select ok(not has_function_privilege('anon', 'atum.has_beta_access()', 'EXECUTE'),
  'anonymous callers cannot probe the beta gate');
select ok(not has_function_privilege('service_role', 'atum.has_beta_access()', 'EXECUTE'),
  'the service role does not answer beta access through the user predicate');

select has_table('atum_private', 'beta_access_settings', 'the gate flag is private');
select has_table('atum_private', 'beta_access_allowlist', 'the allowlist is private');
select ok((
  select relrowsecurity from pg_class
  join pg_namespace on pg_namespace.oid = pg_class.relnamespace
  where nspname = 'atum_private' and relname = 'beta_access_settings'
), 'the gate flag table enables row level security');
select ok((
  select relrowsecurity from pg_class
  join pg_namespace on pg_namespace.oid = pg_class.relnamespace
  where nspname = 'atum_private' and relname = 'beta_access_allowlist'
), 'the allowlist table enables row level security');
select ok(not has_table_privilege('authenticated', 'atum_private.beta_access_allowlist', 'INSERT'),
  'the product cannot grant itself beta access');
select ok(not has_table_privilege('authenticated', 'atum_private.beta_access_settings', 'UPDATE'),
  'the product cannot disable the beta gate');

-- Default posture ----------------------------------------------------------

select is((select enforced from atum_private.beta_access_settings), false,
  'the gate ships unenforced so a fresh database is reachable by its founder');
select is((select count(*) from atum_private.beta_access_settings), 1::bigint,
  'the gate flag is a singleton');

-- Behaviour ----------------------------------------------------------------

create temporary table beta_actors (label text primary key, user_id uuid not null);
insert into auth.users (id, instance_id, aud, role, email)
values
  (gen_random_uuid(), '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'founder@atum.test'),
  (gen_random_uuid(), '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'friend@atum.test'),
  (gen_random_uuid(), '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'stranger@atum.test'),
  (gen_random_uuid(), '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'support@atum.test');
insert into beta_actors (label, user_id)
select split_part(email, '@', 1), id from auth.users
where email in ('founder@atum.test', 'friend@atum.test', 'stranger@atum.test', 'support@atum.test');

create or replace function pg_temp.actor(label text) returns uuid
language sql stable as $$ select user_id from beta_actors where beta_actors.label = $1 $$;

create or replace function pg_temp.access_as(label text) returns boolean
language plpgsql as $$
declare result boolean;
begin
  perform set_config('request.jwt.claims',
    json_build_object('sub', pg_temp.actor(label), 'role', 'authenticated')::text, true);
  perform set_config('role', 'authenticated', true);
  select atum.has_beta_access() into result;
  perform set_config('role', 'postgres', true);
  return result;
end;
$$;

-- Unenforced: everyone is in, including an account with no invite edge at all.
select ok(pg_temp.access_as('stranger'), 'an unenforced gate admits any authenticated account');

-- The founder mints an invite while the gate is still open, which is the
-- documented bootstrap step before enforcement is switched on.
insert into atum.invites (inviter_user_id, token)
values (pg_temp.actor('founder'), repeat('f', 43));

update atum_private.beta_access_settings set enforced = true where singleton;

select ok(pg_temp.access_as('founder'),
  'enabling the gate does not lock out the account that minted the invites');
select ok(not pg_temp.access_as('stranger'),
  'an enforced gate refuses an account with no invite edge');
select ok(not pg_temp.access_as('friend'),
  'holding an invite link is not access until it is redeemed');

-- The friend redeems. Redemption is what converts a link into an entitlement.
-- `invite_redemptions.conversation_id` is NOT NULL, mirroring the real path:
-- `redeem_personal_invite` always lands the pair in a conversation.
insert into atum.conversations (user_id) values (pg_temp.actor('founder'));
insert into atum.invite_redemptions (invite_id, redeemer_user_id, conversation_id)
select invite.id, pg_temp.actor('friend'),
  (select id from atum.conversations where user_id = pg_temp.actor('founder') limit 1)
from atum.invites invite
where invite.inviter_user_id = pg_temp.actor('founder');

select ok(pg_temp.access_as('friend'), 'a redeemed invite grants access');
select ok(not pg_temp.access_as('stranger'),
  'one friend redeeming does not admit unrelated accounts');

-- Operator allowlist, for an account that must enter without an invite edge.
insert into atum_private.beta_access_allowlist (user_id, note)
values (pg_temp.actor('support'), 'support account for the closed beta');
select ok(pg_temp.access_as('support'), 'an operator allowlist row grants access');

-- The gate is reversible in both directions.
update atum_private.beta_access_settings set enforced = false where singleton;
select ok(pg_temp.access_as('stranger'), 'disabling the gate reopens the product');
update atum_private.beta_access_settings set enforced = true where singleton;
select ok(not pg_temp.access_as('stranger'), 're-enabling the gate closes it again');

-- Revoking access: removing the invite edge removes the entitlement, so a beta
-- tester can actually be removed rather than only suspended.
delete from atum.invite_redemptions where redeemer_user_id = pg_temp.actor('friend');
select ok(not pg_temp.access_as('friend'),
  'deleting the redemption revokes the friend''s access');

select ok((select updated_at from atum_private.beta_access_settings) is not null,
  'the gate flag records when it was last changed');

select * from finish();
rollback;
