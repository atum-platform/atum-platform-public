-- Local/hosted disposable DB only. Synthetic fixtures; no external effects.
-- Runs as supabase_admin in CI so dual-login legacy attestation
-- (account_deletion_verifier + account_deletion_operator) can execute real
-- atum_private.account_deletion_erase_principal against 0605 work_account_consents*
-- and 0602 peer_bot_rooms (P1-7).
\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select no_plan();

-- Create departing owner + surviving peer + both agents + active Hermes runtimes.
select set_config('w.del_owner', atum.matrix_resolve_principal('https://auth.atumplatform.com/', 'DelPeer605')->>'principal', true);
select set_config('w.peer_live', atum.matrix_resolve_principal('https://auth.atumplatform.com/', 'LivePeer605')->>'principal', true);
select set_config('w.del_agent', atum.matrix_assign_agent(current_setting('w.del_owner')::uuid, 'https://auth.atumplatform.com/',
  'DelAgent605', '@agent-60500000000000000001:atumplatform.com')::text, true);
select set_config('w.live_agent', atum.matrix_assign_agent(current_setting('w.peer_live')::uuid, 'https://auth.atumplatform.com/',
  'LiveAgent605', '@agent-60500000000000000002:atumplatform.com')::text, true);
select atum.matrix_human_user_record(current_setting('w.del_owner')::uuid, 'https://auth.atumplatform.com/', 'DelPeer605', '@departing605:atumplatform.com');
select atum.matrix_human_user_record(current_setting('w.peer_live')::uuid, 'https://auth.atumplatform.com/', 'LivePeer605', '@surviving605:atumplatform.com');
insert into atum_private.agent_runtime(agent, owner, runtime, computer, state, desired) values
  (current_setting('w.del_agent')::uuid, current_setting('w.del_owner')::uuid, 'hermes', gen_random_uuid(), 'active', 'running'),
  (current_setting('w.live_agent')::uuid, current_setting('w.peer_live')::uuid, 'hermes', gen_random_uuid(), 'active', 'running');

-- Give both owners account consent and create two peer-bot rooms (one as initiator, one as peer).
select atum.device_service_work_account_consent_set(
  current_setting('w.del_owner')::uuid,
  '{"operation":"work_account_consent_set","alsoWhenScheduled":true}'::jsonb);
select atum.device_service_work_account_consent_set(
  current_setting('w.peer_live')::uuid,
  '{"operation":"work_account_consent_set","alsoWhenScheduled":true}'::jsonb);

select atum.peer_bot_room_propose(
  current_setting('w.del_owner')::uuid, current_setting('w.del_agent')::uuid,
  '!pb-init-605:atumplatform.com', '@surviving605:atumplatform.com',
  '@agent-60500000000000000002:atumplatform.com', 20, 3::smallint, 'Departing initiator private scope', 'req-init-605');
select atum.peer_bot_room_accept(
  current_setting('w.peer_live')::uuid, current_setting('w.live_agent')::uuid,
  '!pb-init-605:atumplatform.com', 20, 'Surviving peer private scope');

select atum.peer_bot_room_propose(
  current_setting('w.peer_live')::uuid, current_setting('w.live_agent')::uuid,
  '!pb-peer-605:atumplatform.com', '@departing605:atumplatform.com',
  '@agent-60500000000000000001:atumplatform.com', 20, 3::smallint, 'Surviving initiator private scope', 'req-peer-605');
select atum.peer_bot_room_accept(
  current_setting('w.del_owner')::uuid, current_setting('w.del_agent')::uuid,
  '!pb-peer-605:atumplatform.com', 20, 'Departing peer private scope');

select set_config('w.pb_events_before', (
  select count(*)::text from atum_private.peer_bot_consent_events
  where room in ('!pb-init-605:atumplatform.com', '!pb-peer-605:atumplatform.com')
), true);

-- Run full D1/S10 account deletion sequence on w.del_owner, including dual-login legacy attestation.
select set_config('w.del_req', gen_random_uuid()::text, true);
insert into atum_private.account_deletion_requests(id, principal, idempotency_key, body_digest, recovery_bearer_hash,
  status_token_hash, mas_subject, completes_by, apple_code_presented)
values (current_setting('w.del_req')::uuid, current_setting('w.del_owner')::uuid, 'erasure-605-pb',
  repeat('1', 64), repeat('2', 64), repeat('3', 64), 'DelPeer605', clock_timestamp() + interval '29 days', false);
update atum.principals set state = 'deleting' where id = current_setting('w.del_owner')::uuid;
select atum.account_deletion_confirm_lock(current_setting('w.del_req')::uuid, repeat('3', 64));
insert into atum_private.account_deletion_steps(request, system, ordinal, state)
select current_setting('w.del_req')::uuid, s, o, case when s = 'principal' then 'running' else 'done' end
from unnest(array['turns_and_cloud', 'apps_and_agents', 'drive', 'knowledge', 'storage', 'commerce',
  'apple_and_google', 'matrix', 'telemetry', 'principal']) with ordinality t(s, o);
delete from atum_private.matrix_group_room_policies where owner = current_setting('w.del_owner')::uuid;
select set_config('w.del_prep', atum_private.account_deletion_operator_prepare(
  current_setting('w.del_req')::uuid, 'ops.erasure.test')::text, true);
select atum_private.account_deletion_operator_shutdown(
  current_setting('w.del_req')::uuid, 'ops.erasure.test', current_setting('w.del_prep')::jsonb,
  '{"drained":true,"stopped":true,"credentialsRevoked":true,"storageFenced":true,"workspaceReconciled":true}');

set local session authorization account_deletion_verifier;
select atum_private.account_deletion_attest_legacy(
  current_setting('w.del_req')::uuid, current_setting('w.del_owner')::uuid, null, null, repeat('f', 64));
reset session authorization;
set local session authorization account_deletion_operator;
select atum_private.account_deletion_operator_legacy(
  current_setting('w.del_req')::uuid, 'ops.erasure.test', null, null);
reset session authorization;

select lives_ok($$select atum_private.account_deletion_erase_principal(
  current_setting('w.del_req')::uuid, current_setting('w.del_owner')::uuid, 'ops.erasure.test')$$,
  'P1-7: account_deletion_erase_principal succeeds on a peer-bot participant');
select is((select count(*)::int from atum_private.work_account_consents where owner = current_setting('w.del_owner')::uuid), 0,
  'P1-7: work_account_consents deleted for erased principal');
select is((select count(*)::int from atum_private.work_account_consent_events where owner = current_setting('w.del_owner')::uuid), 0,
  'P1-7: work_account_consent_events deleted for erased principal');
select is((select count(*)::int from atum_private.work_account_consents where owner = current_setting('w.peer_live')::uuid and state = 'on'), 1,
  'P1-7: surviving peer work_account_consents row remains untouched');
select ok((
  select initiator_state = 'revoked' and initiator_mxid is null and initiator_scope is null
    and peer_state = 'active' and peer_mxid = '@surviving605:atumplatform.com' and peer_scope = 'Surviving peer private scope'
    and revoked_at is not null and revoked_by = current_setting('w.del_owner')::uuid
  from atum_private.peer_bot_rooms where room = '!pb-init-605:atumplatform.com'
), 'P1-7: initiator erasure revokes initiator_state and nulls initiator_mxid/initiator_scope while preserving surviving peer');
select ok((
  select peer_state = 'revoked' and peer_mxid is null and peer_scope is null
    and initiator_state = 'active' and initiator_mxid = '@surviving605:atumplatform.com' and initiator_scope = 'Surviving initiator private scope'
    and revoked_at is not null and revoked_by = current_setting('w.del_owner')::uuid
  from atum_private.peer_bot_rooms where room = '!pb-peer-605:atumplatform.com'
), 'P1-7: peer erasure revokes peer_state and nulls peer_mxid/peer_scope while preserving surviving initiator');
select is((select count(*)::text from atum_private.peer_bot_consent_events
  where room in ('!pb-init-605:atumplatform.com', '!pb-peer-605:atumplatform.com')),
  current_setting('w.pb_events_before'),
  'P1-7: immutable peer_bot_consent_events rows remain completely untouched');

select * from finish();
rollback;
