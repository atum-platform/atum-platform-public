-- Seeded people for 0435's owner console reports. Synthetic names and addresses only; never
-- production data. Builds on the real cloud fixture (a MAS-resolved owner with an accepted
-- trial, a trusted cloud enrollment and one dispatched cloud turn) and adds:
--   f.owner  "Linh Trần" @linh: handle, display name, pinned Google email, Protons, three more
--            cloud turns (answered, failed, a meeting follow-up), a Mac, a Team Space she
--            created and a top-up order (with payment details that must never surface).
--   p.paid   "Bảo Nguyễn" @bao: signed up 40 days ago, paid access through next month, idle.
--   p.expired "Chi Lê": trial expired 3 days ago, one Mac turn 2 days ago, invited to Linh's
--            Team Space and joined.
--   p.suspended: suspended human with nothing else.
--   an agent and an app principal: never listed as people.
\ir ../../../scripts/cloud-file-test-fixture.sql

select set_config('p.paid', '43500000-0000-4000-8000-000000000002', true);
select set_config('p.expired', '43500000-0000-4000-8000-000000000003', true);
select set_config('p.suspended', '43500000-0000-4000-8000-000000000004', true);
select set_config('p.company', '43500000-0000-4000-8000-00000000c001', true);
select set_config('p.app', '43500000-0000-4000-8000-00000000a001', true);

insert into atum.principals(id, kind, state, created_at) values
  (current_setting('p.paid')::uuid, 'human', 'active', now() - interval '40 days'),
  (current_setting('p.expired')::uuid, 'human', 'active', now() - interval '10 days'),
  (current_setting('p.suspended')::uuid, 'human', 'suspended', now() - interval '20 days'),
  (current_setting('p.company')::uuid, 'organization', 'active', now() - interval '5 days'),
  (current_setting('p.app')::uuid, 'app', 'active', now() - interval '1 day');
insert into atum.principal_identities(issuer, subject, principal) values
  ('https://authority.test/', '01JDRVCMPNXQ7R8S9T0V2W3PAD', current_setting('p.paid')::uuid),
  ('https://authority.test/', '01JDRVCMPNXQ7R8S9T0V2W3EXP', current_setting('p.expired')::uuid),
  ('https://authority.test/', '01JDRVCMPNXQ7R8S9T0V2W3SUS', current_setting('p.suspended')::uuid);
insert into atum_private.human_matrix_users(principal, issuer, mas_user, matrix_user) values
  (current_setting('f.owner')::uuid, 'https://authority.test/', '01JDRVCMPNXQ7R8S9T0V2W3X4Y', '@user-0a1b:authority.test'),
  (current_setting('p.paid')::uuid, 'https://authority.test/', '01JDRVCMPNXQ7R8S9T0V2W3PAD', '@user-0c2d:authority.test');
insert into atum_private.aliases(handle, state, principal, generation, policy_version) values
  ('linh', 'assigned', current_setting('f.owner')::uuid, 1, 1),
  ('bao', 'assigned', current_setting('p.paid')::uuid, 1, 1);
insert into atum_private.alias_events(handle, action, to_state, generation, principal, actor_principal, request, policy_version)
  values ('linh', 'claim', 'assigned', 1, current_setting($$f.owner$$)::uuid, current_setting($$f.owner$$)::uuid, gen_random_uuid(), 1);
insert into atum_private.principal_handle_names(principal, display_name, source) values
  (current_setting('f.owner')::uuid, 'Linh Trần', 'matrix_profile'),
  (current_setting('p.paid')::uuid, 'Bảo Nguyễn', 'matrix_profile'),
  (current_setting('p.expired')::uuid, 'Chi Lê', 'matrix_profile');

-- Linh: pinned Google account, Protons, more turns, a Mac, a Team Space, a top-up order.
insert into atum_private.google_connections(owner, revision, state, refresh_ciphertext, key_version, scopes,
    connected_at, google_sub, google_email)
  select current_setting('f.owner')::uuid, 1, 'ready',
    'v1.AAAAAAAAAAAAAAAA.BBBBBBBBBBBBBBBBBBBBBB.' || repeat('SECRETREFRESH', 3), 1,
    (select array_agg(x) from unnest(array['openid','https://www.googleapis.com/auth/userinfo.email',
      'https://www.googleapis.com/auth/gmail.readonly','https://www.googleapis.com/auth/gmail.send',
      'https://www.googleapis.com/auth/calendar.calendarlist.readonly','https://www.googleapis.com/auth/calendar.events',
      'https://www.googleapis.com/auth/drive.readonly','https://www.googleapis.com/auth/gmail.modify',
      'https://www.googleapis.com/auth/calendar','https://www.googleapis.com/auth/drive',
      'https://www.googleapis.com/auth/contacts.readonly','https://www.googleapis.com/auth/spreadsheets',
      'https://www.googleapis.com/auth/documents']) x),
    now() - interval '2 hours', 'google-sub-linh', 'linh.google@example.test';
select ledger.topup(current_setting('f.owner')::uuid, 100000000000, 'admin-people:topup:1', 'admin-people-topup-1');
insert into atum.matrix_invocations(room, event, agent, owner, executor, request_hash, sender_device, agent_device,
    fence, state, expires_at, created_at, group_mode, group_origin, group_depth, group_parent)
select v.room, v.event, current_setting('f.agent')::uuid, current_setting('f.owner')::uuid,
  current_setting('f.executor')::uuid, repeat('b', 64), 'OWNER', 'ATUM_AGENT', v.fence::uuid, 'completed',
  now() + interval '1 hour', v.at, v.mode, v.origin, v.depth, v.parent
from (values
  ('!dm:test', '$answered', '43500000-0000-4000-8000-0000000f0001', now() - interval '1 day', null, null, null::smallint, null),
  ('!dm:test', '$failed', '43500000-0000-4000-8000-0000000f0002', now() - interval '3 days', null, null, null, null),
  ('!meet:test', '$meet-follow', '43500000-0000-4000-8000-0000000f0003', now() - interval '3 days', 'meeting', '$meet-root', 1::smallint, '$meet-root')
) as v(room, event, fence, at, mode, origin, depth, parent);
insert into atum_private.cloud_invocation_outcomes(invocation, outcome, compute_seconds, settled_at) values
  ('43500000-0000-4000-8000-0000000f0001', 'answered', 12, now() - interval '1 day' + interval '42 seconds'),
  ('43500000-0000-4000-8000-0000000f0002', 'failed', 3, now() - interval '3 days' + interval '9 seconds');
insert into atum_private.device_services(device_service_id, owner_principal, display_name, platform, os_version,
    identity_key_spki, identity_key_id, approval_key_spki, approval_key_id, matrix_user_id, matrix_device_id,
    matrix_fingerprint, enrollment_epoch, scopes, pinned_controller_keys, state, created_at)
values ('43500000-0000-4000-8000-0000000d0001', current_setting('f.owner')::uuid, 'Linh’s MacBook Air', 'macos', '26.6.2',
  decode(repeat('31', 91), 'hex'), atum_private.key_id(decode(repeat('31', 91), 'hex')),
  decode(repeat('32', 91), 'hex'), atum_private.key_id(decode(repeat('32', 91), 'hex')),
  '@user-0a1b:authority.test', 'LINHMAC', 'aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho', 1,
  array['terminal'], array['test-controller'], 'active', now() - interval '6 days');
insert into atum_private.company_workspaces(principal, issuer, display_name, created_by, owner, onboarding_locale, created_at)
  values (current_setting('p.company')::uuid, 'https://authority.test/', 'Hoa Sen Studio',
    current_setting('f.owner')::uuid, current_setting('f.owner')::uuid, 'vi', now() - interval '5 days');
insert into atum_private.company_memberships(company, member, role, state, invited_by, created_at, accepted_at) values
  (current_setting('p.company')::uuid, current_setting('f.owner')::uuid, 'admin', 'active',
    current_setting('f.owner')::uuid, now() - interval '5 days', now() - interval '5 days'),
  (current_setting('p.company')::uuid, current_setting('p.expired')::uuid, 'member', 'active',
    current_setting('f.owner')::uuid, now() - interval '4 days', now() - interval '2 days');
insert into atum_private.matrix_proton_topup_orders(owner, idempotency_key, pack_id, amount_vnd, paid_micro_protons,
    bonus_micro_protons, checkout_origin, payee_principal, purchased_by, status, created_at, paid_at,
    checkout_url, payment_qr_code, payment_bank_bin, payment_account_number, payment_account_name, payment_description)
values (current_setting('f.owner')::uuid, gen_random_uuid(), 'protons-100k', 95000, 95000000000, 5000000000, 'https://account.atumplatform.com',
  current_setting('f.owner')::uuid, current_setting('f.owner')::uuid, 'paid', now() - interval '2 days', now() - interval '2 days',
  'https://pay.example.test/SECRET-CHECKOUT', 'SECRET-QR', '970422', '0001112223', 'SECRET ACCOUNT NAME', 'SECRET DESC');

-- Bảo: paid access through next month, nothing recent.
insert into atum.cloud_paid_access(owner, paid_through) values (current_setting('p.paid')::uuid, now() + interval '30 days');

-- Chi: trial expired, one Mac turn two days ago (no cloud outcome).
insert into atum.cloud_trials(owner, offer_version, state, starts_at, ends_at, accepted_at)
  values (current_setting('p.expired')::uuid, 161, 'expired', now() - interval '10 days', now() - interval '3 days',
    now() - interval '10 days');
insert into atum.principals(id, kind, created_at) values ('43500000-0000-4000-8000-0000000a0003', 'agent', now() - interval '10 days');
insert into atum.matrix_agents(owner, principal, issuer, mas_user, matrix_user)
  values (current_setting('p.expired')::uuid, '43500000-0000-4000-8000-0000000a0003', 'https://authority.test/',
    'chi-agent', '@chi-agent:authority.test');
-- Assigning the agent creates its assistant row; name and date it like a real one.
update atum.assistants set display_name = 'Mây', created_at = now() - interval '10 days'
  where principal = '43500000-0000-4000-8000-0000000a0003';
insert into atum.matrix_executors(id, owner, device, operation_id, state, agent, created_at)
  values ('43500000-0000-4000-8000-0000000e0003', current_setting('p.expired')::uuid, 'CHIMAC', gen_random_uuid(),
    'active', '43500000-0000-4000-8000-0000000a0003', now() - interval '10 days');
insert into atum.matrix_invocations(room, event, agent, owner, executor, request_hash, sender_device, agent_device,
    fence, state, expires_at, created_at)
values ('!chi:test', '$mac-turn', '43500000-0000-4000-8000-0000000a0003', current_setting('p.expired')::uuid,
  '43500000-0000-4000-8000-0000000e0003', repeat('d', 64), 'CHIPHONE', 'CHIMAC',
  '43500000-0000-4000-8000-0000000f0004', 'completed', now() + interval '1 hour', now() - interval '2 days');
