-- Audit leads (2026-11-06):
--   invites/redeem_personal_invite/existing-conversation-not-mode-filtered
--   invites/redeem_personal_invite/no-block-check
begin;

create extension if not exists pgtap with schema extensions;
select plan(19);

-- Inviter B (named person), redeemer A, plain bystander C.
insert into auth.users(id,email,created_at,updated_at) values
('41400000-0000-4000-8000-000000000001','inv-a@example.test',now(),now()),
('41400000-0000-4000-8000-000000000002','inv-b@example.test',now(),now()),
('41400000-0000-4000-8000-000000000003','inv-c@example.test',now(),now());
insert into atum.account_memberships(id,user_id,status,email_verified) values
('41400000-0000-4000-8000-000000000011','41400000-0000-4000-8000-000000000001','active',true),
('41400000-0000-4000-8000-000000000012','41400000-0000-4000-8000-000000000002','active',true),
('41400000-0000-4000-8000-000000000013','41400000-0000-4000-8000-000000000003','active',true);
insert into atum.handles(user_id,social_profile_id,handle,display_name) values
('41400000-0000-4000-8000-000000000001','41400000-0000-4000-8000-000000000021','inv-a','Redeemer A'),
('41400000-0000-4000-8000-000000000002','41400000-0000-4000-8000-000000000022','inv-b','Inviter B'),
('41400000-0000-4000-8000-000000000003','41400000-0000-4000-8000-000000000023','inv-c','Bystander C');

-- ---------------------------------------------------------------- lead 4
-- An anonymous provider room between A and B (the pair's only two-person conversation).
update atum.conversation_provider_settings set enabled = true where singleton;
update atum.conversation_provider_policies set status = 'enabled'
where app_id = '00000000-0000-4000-8000-000000000002' and policy_id = 'anonymous.match.v1';
insert into atum.app_service_credentials(id, app_id, direction, secret_hash, scopes) values
('41400000-0000-4000-8000-000000000031','00000000-0000-4000-8000-000000000002',
 'app_to_platform', repeat('d', 64), array['conversations.write']);
insert into atum.specialist_interest(user_id, specialist) values
('41400000-0000-4000-8000-000000000001','moon'),('41400000-0000-4000-8000-000000000002','moon');
select set_config('test.anon_room', result.result_conversation_id::text, true)
from atum.create_provider_anonymous_conversation(
  '00000000-0000-4000-8000-000000000002','41400000-0000-4000-8000-000000000031',
  'm414-anon','match.mutual','m414-anon',
  '41400000-0000-4000-8000-000000000001','41400000-0000-4000-8000-000000000002',
  'anonymous.match.v1', now(), repeat('6', 64)) result;
select is((select mode::text from atum.conversations where id = current_setting('test.anon_room')::uuid),
  'anonymous', 'fixture: the pair''s only two-person conversation is an anonymous room');

insert into atum.invites(inviter_user_id, token) values
('41400000-0000-4000-8000-000000000002', repeat('b', 43));
select set_config('test.r1_status', r.status, true),
       set_config('test.r1_conv', r.conversation_id::text, true)
from atum.redeem_personal_invite(repeat('b', 43), '41400000-0000-4000-8000-000000000001') r;
select is(current_setting('test.r1_status'), 'redeemed', 'A redeems B''s public invite');
select isnt(current_setting('test.r1_conv'), current_setting('test.anon_room'),
  'the anonymous room id is NOT returned as the invite conversation (no de-anonymisation)');
select is((select mode::text from atum.conversations where id = current_setting('test.r1_conv')::uuid),
  'normal', 'the returned conversation is a normal direct conversation');
select is((select kind::text from atum.conversations where id = current_setting('test.r1_conv')::uuid),
  'direct', 'the returned conversation is of kind direct');
select is((select count(*)::integer from atum.conversation_participants
  where conversation_id = current_setting('test.r1_conv')::uuid), 2,
  'the new normal conversation holds exactly the two members');

-- A redemption row that an earlier release recorded against the anonymous room must not
-- keep returning it: the already-redeemed shortcut heals to the normal direct conversation.
update atum.invite_redemptions set conversation_id = current_setting('test.anon_room')::uuid
where redeemer_user_id = '41400000-0000-4000-8000-000000000001';
select set_config('test.r2_conv', r.conversation_id::text, true)
from atum.redeem_personal_invite(repeat('b', 43), '41400000-0000-4000-8000-000000000001') r;
select is(current_setting('test.r2_conv'), current_setting('test.r1_conv'),
  'a legacy redemption row that points at the anonymous room heals to the normal conversation');
select is((select conversation_id::text from atum.invite_redemptions
  where redeemer_user_id = '41400000-0000-4000-8000-000000000001'), current_setting('test.r1_conv'),
  'and the stored redemption is corrected');
select is((select use_count from atum.invites where token = repeat('b', 43)), 1,
  'healing does not consume another use');

-- Existing legitimate behaviour: a second redeemer with an existing normal direct thread reuses it.
select set_config('test.c_conv', atum.ensure_direct_conversation(
  '41400000-0000-4000-8000-000000000003','41400000-0000-4000-8000-000000000002')::text, true);
select set_config('test.r3_conv', r.conversation_id::text, true)
from atum.redeem_personal_invite(repeat('b', 43), '41400000-0000-4000-8000-000000000003') r;
select is(current_setting('test.r3_conv'), current_setting('test.c_conv'),
  'an existing normal direct conversation is still reused');

-- ---------------------------------------------------------------- lead 5
-- D blocked by B; D holds an unredeemed B token.
insert into auth.users(id,email,created_at,updated_at) values
('41400000-0000-4000-8000-000000000004','inv-d@example.test',now(),now()),
('41400000-0000-4000-8000-000000000005','inv-e@example.test',now(),now());
insert into atum.account_memberships(id,user_id,status,email_verified) values
('41400000-0000-4000-8000-000000000014','41400000-0000-4000-8000-000000000004','active',true),
('41400000-0000-4000-8000-000000000015','41400000-0000-4000-8000-000000000005','active',true);
insert into atum.handles(user_id,social_profile_id,handle,display_name) values
('41400000-0000-4000-8000-000000000004','41400000-0000-4000-8000-000000000024','inv-d','Blocked D'),
('41400000-0000-4000-8000-000000000005','41400000-0000-4000-8000-000000000025','inv-e','Blocker E');
insert into atum.invites(inviter_user_id, token) values
('41400000-0000-4000-8000-000000000002', repeat('c', 43));
insert into atum.blocks(blocker_user_id, blocked_user_id) values
('41400000-0000-4000-8000-000000000002','41400000-0000-4000-8000-000000000004');

select set_config('test.d_status', r.status, true), set_config('test.d_conv', coalesce(r.conversation_id::text,''), true)
from atum.redeem_personal_invite(repeat('c', 43), '41400000-0000-4000-8000-000000000004') r;
select is(current_setting('test.d_status'), 'not_found',
  'a blocked redeemer gets the neutral not_found (the block is not revealed)');
select is(current_setting('test.d_conv'), '', 'and no conversation id');
select is((select count(*)::integer from atum.contacts
  where (owner_user_id,contact_user_id) in (
    ('41400000-0000-4000-8000-000000000002','41400000-0000-4000-8000-000000000004'),
    ('41400000-0000-4000-8000-000000000004','41400000-0000-4000-8000-000000000002'))), 0,
  'no contact rows are resurrected for a blocked pair');
select is((select count(*)::integer from atum.conversation_participants p
  where p.user_id = '41400000-0000-4000-8000-000000000004'), 0,
  'no conversation is created for a blocked pair');
select is((select count(*)::integer from atum.invite_redemptions
  where redeemer_user_id = '41400000-0000-4000-8000-000000000004'), 0,
  'no redemption is recorded and no use is consumed');
select is((select use_count from atum.invites where token = repeat('c', 43)), 0, 'invite use_count unchanged');

-- After the blocker unblocks, the contract state is still "none", not "connected".
delete from atum.blocks where blocker_user_id = '41400000-0000-4000-8000-000000000002'
  and blocked_user_id = '41400000-0000-4000-8000-000000000004';
select is(atum.social_projection('41400000-0000-4000-8000-000000000002','41400000-0000-4000-8000-000000000004')->>'state',
  'none', 'after unblock the pair is "none", not "connected"');

-- Reverse direction: the redeemer blocked the inviter.
insert into atum.invites(inviter_user_id, token) values
('41400000-0000-4000-8000-000000000002', repeat('d', 43));
insert into atum.blocks(blocker_user_id, blocked_user_id) values
('41400000-0000-4000-8000-000000000005','41400000-0000-4000-8000-000000000002');
select is((select r.status from atum.redeem_personal_invite(repeat('d', 43),
  '41400000-0000-4000-8000-000000000005') r), 'not_found',
  'a redeemer who blocked the inviter also cannot redeem');

-- Unblocked users are unaffected.
select is((select r.status from atum.redeem_personal_invite(repeat('c', 43),
  '41400000-0000-4000-8000-000000000004') r), 'redeemed',
  'once the block is gone the same token redeems normally');

select * from finish();
rollback;
