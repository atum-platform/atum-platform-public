begin;
create extension if not exists pgtap with schema extensions;
select plan(40);

select has_column('atum', 'handles', 'social_profile_id', 'handles carry opaque social profile ids');
select has_table('atum', 'social_pair_versions', 'social pair versions exist');
select has_table('atum', 'social_change_ledger', 'social replay ledger exists');
select has_table('atum', 'social_operations', 'social operation idempotency exists');
select ok(not has_table_privilege('authenticated', 'atum.social_change_ledger', 'SELECT'),
  'clients cannot read the social ledger directly');
select ok(not has_function_privilege('authenticated', 'atum.social_lookup(uuid,text)', 'EXECUTE'),
  'clients cannot supply their own lookup subject');
select ok(has_function_privilege('service_role', 'atum.social_mutate(uuid,uuid,uuid,text,uuid,text)', 'EXECUTE'),
  'hosted service can call the fenced social mutation RPC');
select ok((select bool_and(relrowsecurity) from pg_class where oid in (
  'atum.social_pair_versions'::regclass, 'atum.social_change_ledger'::regclass,
  'atum.social_operations'::regclass
)), 'every new social table has RLS enabled');
select ok(not has_table_privilege('anon', 'atum.social_pair_versions', 'SELECT')
  and not has_table_privilege('anon', 'atum.social_change_ledger', 'SELECT')
  and not has_table_privilege('anon', 'atum.social_operations', 'SELECT')
  and not has_function_privilege('anon', 'atum.social_sync(uuid,uuid,bigint,integer)', 'EXECUTE'),
  'anonymous callers have no table or RPC authority');

insert into auth.users(id,email,created_at,updated_at) values
('73000000-0000-4000-8000-000000000001','social-alice@example.test',now(),now()),
('73000000-0000-4000-8000-000000000002','social-bob@example.test',now(),now()),
('73000000-0000-4000-8000-000000000003','social-carol@example.test',now(),now());
insert into atum.account_memberships(id,user_id,status,email_verified) values
('73000000-0000-4000-8000-000000000011','73000000-0000-4000-8000-000000000001','active',true),
('73000000-0000-4000-8000-000000000012','73000000-0000-4000-8000-000000000002','active',true),
('73000000-0000-4000-8000-000000000013','73000000-0000-4000-8000-000000000003','active',true);
insert into atum.handles(user_id,social_profile_id,handle,display_name) values
('73000000-0000-4000-8000-000000000001','73000000-0000-4000-8000-000000000021','social-alice','Alice'),
('73000000-0000-4000-8000-000000000002','73000000-0000-4000-8000-000000000022','social-bob','Bob'),
('73000000-0000-4000-8000-000000000003','73000000-0000-4000-8000-000000000023','social-carol','Carol');

select is(
  atum.social_lookup('73000000-0000-4000-8000-000000000001','@social-bob')#>>'{projection,profile,profile_id}',
  '73000000-0000-4000-8000-000000000022',
  'safe lookup returns an opaque social profile id'
);
select is(
  atum.social_lookup('73000000-0000-4000-8000-000000000001','missing-person')->'projection',
  '{"availability":"unavailable","can_message":false,"direct_thread_id":null,"profile":null,"state":"unavailable","version":0}'::jsonb,
  'missing lookup has the neutral unavailable projection'
);
insert into atum.blocks(blocker_user_id,blocked_user_id) values
('73000000-0000-4000-8000-000000000002','73000000-0000-4000-8000-000000000001');
select is(
  atum.social_lookup('73000000-0000-4000-8000-000000000001','social-bob')->'projection',
  atum.social_lookup('73000000-0000-4000-8000-000000000001','missing-person')->'projection',
  'blocked-by-peer and missing lookup have identical neutral bytes'
);
delete from atum.blocks where blocker_user_id='73000000-0000-4000-8000-000000000002'
  and blocked_user_id='73000000-0000-4000-8000-000000000001';
select set_config('test.social_flow_start', coalesce((select max(change_id)::text
  from atum.social_change_ledger), '0'), true);

select is(
  atum.social_mutate(
    '73000000-0000-4000-8000-000000000001','73000000-0000-4000-8000-000000000011',
    '73000000-0000-4000-8000-000000000022','request','73000000-0000-4000-8000-000000000031',repeat('a',64)
  )#>>'{projection,state}',
  'outgoing_pending', 'request projects outgoing pending to the sender'
);
select is(
  atum.social_projection('73000000-0000-4000-8000-000000000002','73000000-0000-4000-8000-000000000001')->>'state',
  'incoming_pending', 'the peer projects the same request as incoming pending'
);
select is(
  atum.social_mutate(
    '73000000-0000-4000-8000-000000000001','73000000-0000-4000-8000-000000000011',
    '73000000-0000-4000-8000-000000000022','request','73000000-0000-4000-8000-000000000031',repeat('a',64)
  )->>'replayed',
  'true', 'same operation id and fingerprint replays'
);
select throws_ok(
  $$select atum.social_mutate(
    '73000000-0000-4000-8000-000000000001','73000000-0000-4000-8000-000000000011',
    '73000000-0000-4000-8000-000000000022','request','73000000-0000-4000-8000-000000000031',repeat('b',64)
  )$$, '23505', 'idempotency_conflict', 'operation id rejects a different request'
);

select set_config('test.social_accept', atum.social_mutate(
  '73000000-0000-4000-8000-000000000002','73000000-0000-4000-8000-000000000012',
  '73000000-0000-4000-8000-000000000021','accept','73000000-0000-4000-8000-000000000032',repeat('c',64)
)::text, true);
select is((current_setting('test.social_accept')::jsonb#>>'{projection,state}'), 'connected',
  'accept connects the pair');
select is((current_setting('test.social_accept')::jsonb#>>'{projection,can_message}')::boolean, true,
  'accepted direct thread is messageable');
select isnt(current_setting('test.social_accept')::jsonb#>>'{projection,direct_thread_id}', null,
  'accept returns the direct-thread identity');
select is((
  select count(*)::integer
  from atum.conversation_participants alice
  join atum.conversation_participants bob on bob.conversation_id=alice.conversation_id
  where alice.user_id='73000000-0000-4000-8000-000000000001'
    and bob.user_id='73000000-0000-4000-8000-000000000002'
), 1, 'the unordered pair has exactly one direct thread');

select is(
  atum.social_sync(
    '73000000-0000-4000-8000-000000000001','73000000-0000-4000-8000-000000000011',0,100
  )->>'account_epoch',
  '73000000-0000-4000-8000-000000000011', 'restart sync is account-epoch bound'
);
select ok(jsonb_array_length(atum.social_sync(
  '73000000-0000-4000-8000-000000000001','73000000-0000-4000-8000-000000000011',0,100
)->'changes') > 0, 'restart sync replays social projections');
select throws_ok(
  $$select atum.social_sync(
    '73000000-0000-4000-8000-000000000001','73000000-0000-4000-8000-000000000099',0,100
  )$$, '42501', 'account_epoch_mismatch', 'stale account epoch is fenced'
);

select set_config('test.social_block', atum.social_mutate(
  '73000000-0000-4000-8000-000000000001','73000000-0000-4000-8000-000000000011',
  '73000000-0000-4000-8000-000000000022','block','73000000-0000-4000-8000-000000000033',repeat('d',64)
)::text, true);
select is(current_setting('test.social_block')::jsonb#>>'{projection,state}', 'blocked_by_me',
  'block acknowledgement is authoritative');
select is((current_setting('test.social_block')::jsonb#>>'{projection,can_message}')::boolean, false,
  'block acknowledgement disables messaging before return');
select is((select count(*)::integer from atum.contacts where
  (owner_user_id='73000000-0000-4000-8000-000000000001' and contact_user_id='73000000-0000-4000-8000-000000000002') or
  (owner_user_id='73000000-0000-4000-8000-000000000002' and contact_user_id='73000000-0000-4000-8000-000000000001')), 0,
  'block ends pending or connected relationship rows');
select throws_ok(
  $$select atum.ensure_direct_conversation(
    '73000000-0000-4000-8000-000000000001','73000000-0000-4000-8000-000000000002'
  )$$, 'P0001', 'interaction_blocked', 'existing send/open authority remains block-safe'
);

select set_config('test.social_unblock', atum.social_mutate(
  '73000000-0000-4000-8000-000000000001','73000000-0000-4000-8000-000000000011',
  '73000000-0000-4000-8000-000000000022','unblock','73000000-0000-4000-8000-000000000034',repeat('e',64)
)::text, true);
select is(current_setting('test.social_unblock')::jsonb#>>'{projection,state}', 'none',
  'unblock does not reconnect');
select is((current_setting('test.social_unblock')::jsonb#>>'{projection,can_message}')::boolean, false,
  'unblocked none state is not messageable');
select is(current_setting('test.social_unblock')::jsonb#>>'{projection,direct_thread_id}',
  current_setting('test.social_accept')::jsonb#>>'{projection,direct_thread_id}',
  'block and unblock retain the stable history thread identity');

select is(atum.social_mutate(
  '73000000-0000-4000-8000-000000000003','73000000-0000-4000-8000-000000000013',
  '73000000-0000-4000-8000-000000000022','request','73000000-0000-4000-8000-000000000035',repeat('f',64)
)#>>'{projection,state}', 'outgoing_pending', 'second pair can request');
select is(atum.social_mutate(
  '73000000-0000-4000-8000-000000000002','73000000-0000-4000-8000-000000000012',
  '73000000-0000-4000-8000-000000000023','decline','73000000-0000-4000-8000-000000000036',repeat('1',64)
)#>>'{projection,state}', 'none', 'decline removes only the incoming request');
select is((select count(*)::integer from atum.contacts where owner_user_id='73000000-0000-4000-8000-000000000003'
  and contact_user_id='73000000-0000-4000-8000-000000000002'), 0, 'declined request is removed');
select ok((select max(version) >= 1 from atum.social_pair_versions), 'pair projections carry monotonic versions');
select is(jsonb_path_query_array(atum.social_sync(
  '73000000-0000-4000-8000-000000000001','73000000-0000-4000-8000-000000000011',
  current_setting('test.social_flow_start')::bigint,100
), '$.changes[*].projection.state'),
  '["outgoing_pending","connected","blocked_by_me","none"]'::jsonb,
  'restart sync replays the exact committed social transition sequence');
select is(atum.social_sync(
  '73000000-0000-4000-8000-000000000001','73000000-0000-4000-8000-000000000011',
  current_setting('test.social_flow_start')::bigint,100
)->>'next_cursor', (select max(change_id)::text from atum.social_change_ledger
  where user_id='73000000-0000-4000-8000-000000000001'),
  'restart sync cursor is the actor latest committed change');
insert into atum.contacts(owner_user_id,contact_user_id) values
('73000000-0000-4000-8000-000000000001','73000000-0000-4000-8000-000000000002'),
('73000000-0000-4000-8000-000000000002','73000000-0000-4000-8000-000000000001');
select set_config('test.legacy_block', atum.set_conversation_block(
  '73000000-0000-4000-8000-000000000001',
  (current_setting('test.social_accept')::jsonb#>>'{projection,direct_thread_id}')::uuid,true
)::text, true);
select set_config('test.legacy_unblock', atum.set_conversation_block(
  '73000000-0000-4000-8000-000000000001',
  (current_setting('test.social_accept')::jsonb#>>'{projection,direct_thread_id}')::uuid,false
)::text, true);
select is((select count(*)::integer from atum.contacts where
  (owner_user_id='73000000-0000-4000-8000-000000000001' and contact_user_id='73000000-0000-4000-8000-000000000002') or
  (owner_user_id='73000000-0000-4000-8000-000000000002' and contact_user_id='73000000-0000-4000-8000-000000000001')), 0,
  'legacy safety block also ends relationship rows');
select is(atum.social_projection(
  '73000000-0000-4000-8000-000000000001','73000000-0000-4000-8000-000000000002'
)->>'state', 'none', 'legacy safety unblock does not reconnect');
update atum.account_memberships set status='suspended', suspended_at=now(),
  suspension_reason='social fixture inactive'
where id='73000000-0000-4000-8000-000000000013';
select is(
  atum.social_lookup('73000000-0000-4000-8000-000000000001','social-carol')->'projection',
  atum.social_lookup('73000000-0000-4000-8000-000000000001','missing-person')->'projection',
  'inactive-account and missing lookup have identical neutral bytes'
);

select atum.retire_account_membership(
  '73000000-0000-4000-8000-000000000003',
  'social contract account-deletion regression',
  's7-social-account-delete'
);
insert into atum.contacts(owner_user_id, contact_user_id) values
('73000000-0000-4000-8000-000000000001','73000000-0000-4000-8000-000000000003');
select lives_ok(
  $$delete from auth.users where id = '73000000-0000-4000-8000-000000000003'$$,
  'account deletion cascades derived social state without recreating FK-owned rows'
);

select * from finish();
rollback;
