begin;

create extension if not exists pgtap with schema extensions;
select plan(100);

select has_table('atum', 'app_subjects', 'pairwise subjects use the canonical table');
select has_table('atum', 'app_installations', 'installations use the canonical table');
select has_table('atum', 'app_account_links', 'account links use the canonical table');
select has_table('atum', 'app_identity_bridge_windows', 'legacy bridges use one bounded window table');
select has_table('atum', 'app_identity_events', 'identity transitions use one event source');
select ok(to_regclass('atum.memory_app_principals') is null, 'parallel memory principal registry is absent');
select ok(to_regclass('atum.app_link_requests') is null, 'pre-link request ceremony remains deferred');
select ok(to_regclass('atum.app_lifecycle_deliveries') is null, 'R3 creates no delivery ledger');
select is((select count(*)::integer from atum.app_subjects), 0, 'migration seeds no subjects');
select is((select count(*)::integer from atum.app_installations), 0, 'migration seeds no installations');
select is((select count(*)::integer from atum.app_account_links), 0, 'migration seeds no links');
select is((select count(*)::integer from atum.app_identity_bridge_windows), 0, 'migration opens no bridge');
select is((select count(*)::integer from atum.app_identity_events), 0, 'migration seeds no identity events');
select is((select count(*)::integer from atum.specialist_turn_jobs where identity_installation_id is not null or identity_subject_id is not null), 0, 'migration populates no job identity pins');
select is((select count(*)::integer from atum.app_versions), 0, 'migration fabricates no app versions');
select is((select count(*)::integer from atum.apps where status = 'active' and active_version_id is null), 5, 'five apps remain on the unversioned compatibility bridge');

select ok((select relrowsecurity from pg_class where oid = 'atum.app_subjects'::regclass), 'subjects have RLS enabled');
select ok((select relrowsecurity from pg_class where oid = 'atum.app_installations'::regclass), 'installations have RLS enabled');
select ok(not has_table_privilege('authenticated', 'atum.app_subjects', 'SELECT'), 'browser cannot inspect pairwise subjects');
select ok(not has_table_privilege('service_role', 'atum.app_subjects', 'INSERT'), 'runtime cannot directly create pairwise subjects');
select ok(not has_table_privilege('service_role', 'atum.app_subjects', 'SELECT'), 'dormant runtime cannot enumerate pairwise subjects');
select ok(not has_function_privilege('service_role', 'atum.resolve_or_create_app_installation(uuid,uuid)', 'EXECUTE'), 'resolver remains private until the membership fence exists');
select ok(not has_function_privilege('service_role', 'atum.establish_app_account_link(uuid,uuid,uuid,text,uuid,text,text)', 'EXECUTE'), 'link mutation remains private until the membership fence exists');
select ok(not has_function_privilege('service_role', 'atum.open_app_identity_bridge_window(uuid,timestamptz,text)', 'EXECUTE'), 'bridge opening remains private');
select ok(not has_function_privilege('service_role', 'atum.close_app_identity_bridge_window(uuid,text,text)', 'EXECUTE'), 'bridge closing remains private');
select ok(not has_function_privilege('service_role', 'atum.grandfather_app_account_link(uuid,uuid,text,text)', 'EXECUTE'), 'grandfathering remains private');
select ok(not has_function_privilege('service_role', 'atum.unlink_app_account(uuid,uuid,text,text)', 'EXECUTE'), 'unlink remains private');
select ok(not has_function_privilege('service_role', 'atum.revoke_app_installation(uuid,uuid,text,text)', 'EXECUTE'), 'revocation remains private');
select ok(not has_function_privilege('service_role', 'atum.merge_app_identity_subjects(uuid,uuid,uuid,text,text)', 'EXECUTE'), 'merge remains private');
select ok(not has_function_privilege('service_role', 'atum.delete_app_identity(uuid,uuid,text,text)', 'EXECUTE'), 'app-scoped retirement remains private');
select ok(not has_function_privilege('service_role', 'atum.delete_all_app_identities(uuid,text,text)', 'EXECUTE'), 'account-wide retirement remains private');
select is(
  (select count(*)::integer from pg_proc procedure
   join pg_namespace namespace on namespace.oid = procedure.pronamespace
   where namespace.nspname = 'atum' and procedure.prosecdef
     and procedure.proname in (
       'resolve_or_create_app_installation', 'establish_app_account_link',
       'open_app_identity_bridge_window', 'close_app_identity_bridge_window',
       'grandfather_app_account_link', 'unlink_app_account',
       'revoke_app_installation', 'merge_app_identity_subjects',
       'delete_app_identity', 'delete_all_app_identities'
     )),
  10, 'all fenced mutation RPCs use definer rights without table grants'
);
select ok(not exists (select 1 from pg_trigger where tgrelid = 'auth.users'::regclass and not tgisinternal and tgname like '%identity%'), 'R3 installs no auth.users identity trigger');
select ok(not has_table_privilege('anon', 'atum.app_account_links', 'SELECT'), 'anonymous clients cannot inspect account links');
select ok(not has_table_privilege('authenticated', 'atum.app_identity_events', 'SELECT'), 'browser cannot inspect identity events');
select ok(not has_table_privilege('authenticated', 'atum.app_identity_bridge_windows', 'UPDATE'), 'browser cannot mutate bridge windows');
select ok(not has_table_privilege('service_role', 'atum.app_installations', 'SELECT'), 'dormant runtime cannot enumerate installations');
select ok(not has_table_privilege('service_role', 'atum.app_account_links', 'SELECT'), 'dormant runtime cannot enumerate account links');
select ok(not has_table_privilege('service_role', 'atum.app_identity_bridge_windows', 'SELECT'), 'dormant runtime cannot enumerate bridge cohorts');
select ok(not has_table_privilege('service_role', 'atum.app_identity_events', 'SELECT'), 'dormant runtime cannot enumerate identity receipts');

select ok(atum.new_pairwise_subject_token() ~ '^ps_[A-Za-z0-9_-]{43}$', 'subject tokens are opaque base64url values');
select isnt(atum.new_pairwise_subject_token(), atum.new_pairwise_subject_token(), 'subject token entropy is not constant');
select ok(atum.new_pairwise_subject_token() !~ '^[0-9a-f-]{36}$', 'subject token is not a UUID on the wire');

insert into atum.apps (id, slug, display_name, verification_tier)
values ('27000000-0000-4000-8000-000000000010', 'r3-probe', 'R3 Probe', 'unverified');
insert into atum.app_versions (
  id, app_id, version, runtime_kind, protocol_version, config_digest,
  status, conformance_status, conformance_evidence_digest
) values (
  '27000000-0000-4000-8000-000000000011',
  '27000000-0000-4000-8000-000000000010',
  '3.0.0', 'internal', 2, repeat('2', 64),
  'approved', 'passed', repeat('3', 64)
);
update atum.apps
set active_version_id = '27000000-0000-4000-8000-000000000011', status = 'active'
where id = '27000000-0000-4000-8000-000000000010';
insert into atum.apps (id, slug, display_name, verification_tier)
values ('27000000-0000-4000-8000-000000000020', 'r3-probe-two', 'R3 Probe Two', 'unverified');
insert into atum.app_versions (
  id, app_id, version, runtime_kind, protocol_version, config_digest,
  status, conformance_status, conformance_evidence_digest
) values (
  '27000000-0000-4000-8000-000000000021',
  '27000000-0000-4000-8000-000000000020',
  '3.0.0', 'internal', 2, repeat('4', 64),
  'approved', 'passed', repeat('5', 64)
);
update atum.apps
set active_version_id = '27000000-0000-4000-8000-000000000021', status = 'active'
where id = '27000000-0000-4000-8000-000000000020';

insert into auth.users (id, email, created_at, updated_at) values
  ('27000000-0000-4000-8000-000000000001', 'r3-one@example.test', now(), now()),
  ('27000000-0000-4000-8000-000000000002', 'r3-two@example.test', now(), now()),
  ('27000000-0000-4000-8000-000000000003', 'r3-three@example.test', now(), now()),
  ('27000000-0000-4000-8000-000000000004', 'r3-four@example.test', now(), now()),
  ('27000000-0000-4000-8000-000000000005', 'r3-five@example.test', now(), now()),
  ('27000000-0000-4000-8000-000000000006', 'r3-six@example.test', now(), now());
-- Enroll these synthetic Atum users before specialist admission (no app link is created).
update auth.users set email_confirmed_at = now() where id = '27000000-0000-4000-8000-000000000002';
select atum.ensure_account_membership(id, extensions.digest(id::text, 'sha256'), null, 1)
from auth.users where id = '27000000-0000-4000-8000-000000000002';

select throws_ok(
  $$select atum.unlink_app_account('27000000-0000-4000-8000-000000000010',null,'reason','r3-null-unlink-user')$$,
  '22023', 'invalid_unlink_reason', 'unlink rejects a null identity input'
);
select throws_ok(
  $$select atum.unlink_app_account('27000000-0000-4000-8000-000000000010','27000000-0000-4000-8000-000000000001','reason',null)$$,
  '22023', 'invalid_unlink_reason', 'unlink rejects a null idempotency key'
);
select throws_ok(
  $$select atum.revoke_app_installation(null,'27000000-0000-4000-8000-000000000001','reason','r3-null-revoke-app')$$,
  '22023', 'invalid_installation_revocation_reason', 'revocation rejects a null identity input'
);
select throws_ok(
  $$select atum.revoke_app_installation('27000000-0000-4000-8000-000000000010','27000000-0000-4000-8000-000000000001','reason',null)$$,
  '22023', 'invalid_installation_revocation_reason', 'revocation rejects a null idempotency key'
);

select set_config('test.r3_install_one', (select installation_id::text from atum.resolve_or_create_app_installation('27000000-0000-4000-8000-000000000010', '27000000-0000-4000-8000-000000000001')), true);
select set_config('test.r3_subject_one', (select app_subject_id::text from atum.resolve_or_create_app_installation('27000000-0000-4000-8000-000000000010', '27000000-0000-4000-8000-000000000001')), true);
select set_config('test.r3_token_one', (select subject_token from atum.resolve_or_create_app_installation('27000000-0000-4000-8000-000000000010', '27000000-0000-4000-8000-000000000001')), true);
select is((select count(*)::integer from atum.app_installations where user_id = '27000000-0000-4000-8000-000000000001'), 1, 'installation resolution is idempotent');
select is((select count(*)::integer from atum.app_subjects where user_id = '27000000-0000-4000-8000-000000000001'), 1, 'subject resolution is idempotent');
select set_config('test.r3_token_cross_app', (select subject_token from atum.resolve_or_create_app_installation('27000000-0000-4000-8000-000000000020', '27000000-0000-4000-8000-000000000001')), true);
select isnt(current_setting('test.r3_token_cross_app'), current_setting('test.r3_token_one'), 'the same user receives distinct pairwise subjects in different apps');

select set_config('test.r3_link_one', (
  atum.establish_app_account_link(
    '27000000-0000-4000-8000-000000000010',
    '27000000-0000-4000-8000-000000000001',
    current_setting('test.r3_install_one')::uuid,
    current_setting('test.r3_token_one'),
    '27000000-0000-4000-8000-000000000011',
    repeat('A', 43), 'r3-link-one'
  ) ->> 'link_id'
), true);
select is(
  atum.establish_app_account_link(
    '27000000-0000-4000-8000-000000000010',
    '27000000-0000-4000-8000-000000000001',
    current_setting('test.r3_install_one')::uuid,
    current_setting('test.r3_token_one'),
    '27000000-0000-4000-8000-000000000011',
    repeat('A', 43), 'r3-link-one'
  ) ->> 'link_id',
  current_setting('test.r3_link_one'),
  'explicit link replay returns the original link'
);
select is((select count(*)::integer from atum.app_identity_events where idempotency_key = 'r3-link-one'), 1, 'link replay appends no duplicate event');

select set_config('test.r3_install_two', (select installation_id::text from atum.resolve_or_create_app_installation('27000000-0000-4000-8000-000000000010', '27000000-0000-4000-8000-000000000002')), true);
select set_config('test.r3_token_two', (select subject_token from atum.resolve_or_create_app_installation('27000000-0000-4000-8000-000000000010', '27000000-0000-4000-8000-000000000002')), true);
select throws_ok(
  format(
    'select atum.establish_app_account_link(%L::uuid,%L::uuid,%L::uuid,%L,%L::uuid,%L,%L)',
    '27000000-0000-4000-8000-000000000010', '27000000-0000-4000-8000-000000000002',
    current_setting('test.r3_install_two'), current_setting('test.r3_token_two'),
    '27000000-0000-4000-8000-000000000011', repeat('A', 43), 'r3-link-collision'
  ),
  '23505', 'external_account_already_linked', 'one external account cannot attach to two users'
);

insert into atum.conversations (id, user_id, specialist) values (
  '27000000-0000-4000-8000-000000000100',
  '27000000-0000-4000-8000-000000000002', 'r3-probe'
);
insert into atum.conversation_participants (
  conversation_id, participant_type, user_id, display_name
) values (
  '27000000-0000-4000-8000-000000000100', 'user',
  '27000000-0000-4000-8000-000000000002', 'R3 User'
);
insert into atum.conversation_participants (
  conversation_id, participant_type, specialist, display_name
) values (
  '27000000-0000-4000-8000-000000000100', 'specialist', 'r3-probe', 'R3 Probe'
);
insert into atum.messages (id, conversation_id, sender_type, sender_id, content)
values (
  '27000000-0000-4000-8000-000000000101',
  '27000000-0000-4000-8000-000000000100', 'user',
  '27000000-0000-4000-8000-000000000002', 'reserved identity pins'
);
select ok(
  (select identity_installation_id is null and identity_subject_id is null
   from atum.specialist_turn_jobs
   where source_message_id = '27000000-0000-4000-8000-000000000101'),
  'R3 leaves versioned job identity pins dormant'
);
select throws_ok(
  format(
    'update atum.specialist_turn_jobs set identity_installation_id = %L::uuid, identity_subject_id = (select subject_id from atum.app_installations where id = %L::uuid) where source_message_id = %L::uuid',
    current_setting('test.r3_install_two'), current_setting('test.r3_install_two'),
    '27000000-0000-4000-8000-000000000101'
  ),
  '22023', 'invocation_identity_is_immutable', 'reserved job identity pins cannot be backfilled'
);
select throws_ok(
  format(
    'insert into atum.specialist_turn_jobs (id,source_message_id,conversation_id,user_id,app_id,specialist,identity_installation_id,identity_subject_id) values (gen_random_uuid(),%L::uuid,%L::uuid,%L::uuid,%L::uuid,%L,%L::uuid,(select subject_id from atum.app_installations where id = %L::uuid))',
    '27000000-0000-4000-8000-000000000101',
    '27000000-0000-4000-8000-000000000100',
    '27000000-0000-4000-8000-000000000002',
    '27000000-0000-4000-8000-000000000010', 'r3-probe',
    current_setting('test.r3_install_two'), current_setting('test.r3_install_two')
  ),
  '22023', 'r3_identity_pins_are_reserved', 'INSERT cannot bypass dormant job identity pins'
);
select ok(
  atum.establish_app_account_link(
    '27000000-0000-4000-8000-000000000010',
    '27000000-0000-4000-8000-000000000002',
    current_setting('test.r3_install_two')::uuid,
    current_setting('test.r3_token_two'),
    '27000000-0000-4000-8000-000000000011',
    repeat('D', 43), 'r3-link-two'
  ) ->> 'link_id' is not null,
  'second user establishes independent explicit authority'
);

select ok(atum.unlink_app_account('27000000-0000-4000-8000-000000000010', '27000000-0000-4000-8000-000000000001', 'user request', 'r3-unlink-one'), 'unlink succeeds');
select is((select status from atum.app_installations where id = current_setting('test.r3_install_one')::uuid), 'active', 'unlink does not uninstall');
select is((select authority_state from atum.app_account_links where id = current_setting('test.r3_link_one')::uuid), 'unlinked', 'unlink removes account authority');
select ok(atum.revoke_app_installation('27000000-0000-4000-8000-000000000010', '27000000-0000-4000-8000-000000000001', 'uninstall', 'r3-revoke-one'), 'revocation succeeds');
select is((select status from atum.app_installations where id = current_setting('test.r3_install_one')::uuid), 'revoked', 'uninstall revokes installation');
select is((select installation_id::text from atum.resolve_or_create_app_installation('27000000-0000-4000-8000-000000000010', '27000000-0000-4000-8000-000000000001')), current_setting('test.r3_install_one'), 'reinstall reactivates the same installation');

update atum.apps set status = 'disabled', disabled_reason = 'kill-switch-test'
where id = '27000000-0000-4000-8000-000000000020';
select throws_ok(
  $$select atum.open_app_identity_bridge_window('27000000-0000-4000-8000-000000000020',now() + interval '7 days','r3-disabled-bridge')$$,
  '55000', 'identity_bridge_app_is_not_active', 'disabled app cannot open a legacy bridge'
);
select throws_ok(
  $$select atum.grandfather_app_account_link('27000000-0000-4000-8000-000000000020','27000000-0000-4000-8000-000000000001',repeat('F',43),'r3-disabled-grandfather')$$,
  '55000', 'identity_bridge_app_is_not_active', 'disabled app cannot grandfather account authority'
);

select set_config('test.r3_install_three', (select installation_id::text from atum.resolve_or_create_app_installation('27000000-0000-4000-8000-000000000010', '27000000-0000-4000-8000-000000000003')), true);
select set_config('test.r3_install_five', (select installation_id::text from atum.resolve_or_create_app_installation('27000000-0000-4000-8000-000000000010', '27000000-0000-4000-8000-000000000005')), true);
select set_config('test.r3_bridge_closes_at', (now() + interval '7 days')::text, true);
select ok(atum.open_app_identity_bridge_window('27000000-0000-4000-8000-000000000010', current_setting('test.r3_bridge_closes_at')::timestamptz, 'r3-bridge-open') is not null, 'bounded bridge window opens explicitly');
select throws_ok(
  $$select atum.grandfather_app_account_link('27000000-0000-4000-8000-000000000010','27000000-0000-4000-8000-000000000004',repeat('C',43),'r3-grandfather-without-install')$$,
  '55000', 'bridge_identity_unavailable', 'grandfathering cannot mint platform membership'
);
select is((select count(*)::integer from atum.app_installations where user_id = '27000000-0000-4000-8000-000000000004'), 0, 'rejected grandfathering leaves no live installation');
select is(
  atum.grandfather_app_account_link('27000000-0000-4000-8000-000000000010', '27000000-0000-4000-8000-000000000003', repeat('B', 43), 'r3-grandfather-three') ->> 'authority_state',
  'provisional', 'legacy bridge creates provisional authority only'
);
select is(
  atum.grandfather_app_account_link('27000000-0000-4000-8000-000000000010', '27000000-0000-4000-8000-000000000005', repeat('E', 43), 'r3-grandfather-five') ->> 'authority_state',
  'provisional', 'a second legacy identity is grandfathered only after installation exists'
);
select ok(atum.unlink_app_account('27000000-0000-4000-8000-000000000010', '27000000-0000-4000-8000-000000000005', 'declined bridge', 'r3-unlink-five'), 'provisional grandfathering can be retracted');
select is((select authority_state from atum.app_account_links where installation_id = current_setting('test.r3_install_five')::uuid), 'unlinked', 'retracted provisional link is non-authorizing');
select throws_ok(
  $$select atum.merge_app_identity_subjects('27000000-0000-4000-8000-000000000010','27000000-0000-4000-8000-000000000003','27000000-0000-4000-8000-000000000002','conflict','r3-merge-link-conflict')$$,
  '23505', 'identity_merge_link_conflict', 'two linked identities remain a hard merge conflict'
);
select throws_ok(
  $$select atum.close_app_identity_bridge_window('27000000-0000-4000-8000-000000000010',null,'r3-bridge-null-close')$$,
  '22023', 'invalid_identity_bridge_close_reason', 'bridge close rejects a null reason'
);
select ok(atum.close_app_identity_bridge_window('27000000-0000-4000-8000-000000000010', 'migration complete', 'r3-bridge-close'), 'bridge closes explicitly');
select throws_ok(
  format('select atum.grandfather_app_account_link(%L::uuid,%L::uuid,%L,%L)',
    '27000000-0000-4000-8000-000000000010', '27000000-0000-4000-8000-000000000004', repeat('C', 43), 'r3-grandfather-four'),
  '55000', 'identity_bridge_is_closed', 'closed bridge rejects new grandfathering'
);
select throws_ok(
  format('select atum.open_app_identity_bridge_window(%L::uuid, %L::timestamptz, %L)',
    '27000000-0000-4000-8000-000000000010', current_setting('test.r3_bridge_closes_at'), 'r3-bridge-reopen'),
  '23505', 'identity_bridge_window_is_closed', 'closed bridge cannot reopen even with the identical deadline'
);

select set_config('test.r3_install_four', (select installation_id::text from atum.resolve_or_create_app_installation('27000000-0000-4000-8000-000000000010', '27000000-0000-4000-8000-000000000004')), true);
select set_config('test.r3_subject_four', (select app_subject_id::text from atum.resolve_or_create_app_installation('27000000-0000-4000-8000-000000000010', '27000000-0000-4000-8000-000000000004')), true);
select is(
  atum.merge_app_identity_subjects(
    '27000000-0000-4000-8000-000000000010',
    '27000000-0000-4000-8000-000000000003',
    '27000000-0000-4000-8000-000000000004',
    'account merge', 'r3-merge-three-four'
  ) ->> 'outcome',
  'merged', 'linked source identity survives a merge over an unlinked target shadow'
);
select is((select status from atum.app_installations where id = current_setting('test.r3_install_four')::uuid), 'merged', 'losing installation becomes a terminal merge alias');
select is((select status from atum.app_subjects where id = current_setting('test.r3_subject_four')::uuid), 'merged_alias', 'losing subject becomes a terminal merge alias');
select is(
  atum.merge_app_identity_subjects(
    '27000000-0000-4000-8000-000000000010',
    '27000000-0000-4000-8000-000000000004',
    '27000000-0000-4000-8000-000000000006',
    'chained account merge', 'r3-merge-four-six'
  ) ->> 'outcome',
  'reassigned', 'merge into a user without identity reassigns the surviving pair'
);
select is(atum.delete_all_app_identities('27000000-0000-4000-8000-000000000004', 'retire chained merge residue', 'r3-delete-residue-four'), 1, 'account retirement sweeps chained-merge alias residue');
select is((select count(*)::integer from atum.app_subjects where user_id = '27000000-0000-4000-8000-000000000004'), 0, 'merged subject family releases every auth reference');
select ok((select superseded_by_subject_id is not null from atum.app_subjects where id = current_setting('test.r3_subject_four')::uuid), 'deleted alias preserves subject merge lineage');
select ok((select merged_into_installation_id is not null from atum.app_installations where id = current_setting('test.r3_install_four')::uuid), 'deleted alias preserves installation merge lineage');
delete from auth.users where id = '27000000-0000-4000-8000-000000000004';
select ok(not exists(select 1 from auth.users where id = '27000000-0000-4000-8000-000000000004'), 'merged auth account deletes after explicit identity retirement');

select throws_ok(
  $$delete from auth.users where id = '27000000-0000-4000-8000-000000000001'$$,
  '23503', null, 'raw account deletion is fenced while active identity rows exist'
);
select ok(atum.delete_app_identity('27000000-0000-4000-8000-000000000010', '27000000-0000-4000-8000-000000000001', 'account deletion', 'r3-delete-one'), 'explicit identity deletion succeeds');
select is((select status from atum.app_subjects where id = current_setting('test.r3_subject_one')::uuid), 'deleted', 'subject becomes a terminal tombstone');
select ok((select user_id is null from atum.app_subjects where id = current_setting('test.r3_subject_one')::uuid), 'subject tombstone releases the auth user reference');
select set_config('test.r3_reinstall_one', (select installation_id::text from atum.resolve_or_create_app_installation('27000000-0000-4000-8000-000000000010', '27000000-0000-4000-8000-000000000001')), true);
select set_config('test.r3_retoken_one', (select subject_token from atum.resolve_or_create_app_installation('27000000-0000-4000-8000-000000000010', '27000000-0000-4000-8000-000000000001')), true);
select isnt(current_setting('test.r3_retoken_one'), current_setting('test.r3_token_one'), 'post-deletion reinstall mints a new pairwise subject');
select isnt(
  atum.establish_app_account_link(
    '27000000-0000-4000-8000-000000000010',
    '27000000-0000-4000-8000-000000000001',
    current_setting('test.r3_reinstall_one')::uuid,
    current_setting('test.r3_retoken_one'),
    '27000000-0000-4000-8000-000000000011',
    repeat('A', 43), 'r3-relink-one'
  ) ->> 'link_id',
  current_setting('test.r3_link_one'),
  'terminal deletion releases a deterministic external account reference'
);
select is(atum.delete_all_app_identities('27000000-0000-4000-8000-000000000001', 'account deletion retry cycle', 'r3-delete-all-one'), 2, 'account retirement explicitly retires identity in every app');
delete from auth.users where id = '27000000-0000-4000-8000-000000000001';
select ok(not exists(select 1 from auth.users where id = '27000000-0000-4000-8000-000000000001'), 'auth account can be deleted after explicit identity retirement');
select ok(exists(select 1 from atum.app_subjects where id = current_setting('test.r3_subject_one')::uuid), 'pairwise tombstone survives auth deletion');

select throws_ok(
  format('update atum.app_identity_events set details = %L::jsonb where idempotency_key = %L', '{}', 'r3-delete-one'),
  '22023', 'app_identity_events_are_append_only', 'identity events are append-only'
);
select throws_ok(
  $$delete from atum.app_identity_events where idempotency_key = 'r3-delete-one'$$,
  '22023', 'app_identity_events_are_append_only', 'identity events reject hard deletion'
);
select isnt(
  atum.record_app_identity_event('27000000-0000-4000-8000-000000000010',null,null,null,null,null,'bridge_opened','r3-cross-app-key','{}'::jsonb),
  atum.record_app_identity_event('27000000-0000-4000-8000-000000000020',null,null,null,null,null,'bridge_opened','r3-cross-app-key','{}'::jsonb),
  'idempotency keys are tenant-scoped per app'
);
select ok(exists(select 1 from pg_indexes where schemaname = 'atum' and indexname = 'app_identity_events_lifecycle_obligation_idx'), 'lifecycle obligations have a replay index');
select ok(exists(select 1 from pg_constraint where conrelid = 'atum.specialist_turn_jobs'::regclass and conname = 'specialist_turn_jobs_identity_binding_fk'), 'job identity pins use the installation-subject-app binding');

select * from finish();
rollback;
