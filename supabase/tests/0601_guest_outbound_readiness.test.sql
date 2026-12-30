\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(41);

-- Privilege & SECURITY DEFINER invariants (client-trust boundary).
select ok(not has_function_privilege('anon', 'atum.guest_contact_record_intro(uuid,uuid,uuid,text)', 'execute'),
  'anon cannot record guest intro');
select ok(not has_function_privilege('authenticated', 'atum.guest_contact_record_intro(uuid,uuid,uuid,text)', 'execute'),
  'authenticated cannot record guest intro');
select ok(has_function_privilege('service_role', 'atum.guest_contact_record_intro(uuid,uuid,uuid,text)', 'execute'),
  'service_role can record guest intro');

select ok(not has_function_privilege('anon', 'atum.guest_contact_bind_intro(uuid,uuid,text,text,bigint)', 'execute'),
  'anon cannot bind guest intro');
select ok(not has_function_privilege('authenticated', 'atum.guest_contact_bind_intro(uuid,uuid,text,text,bigint)', 'execute'),
  'authenticated cannot bind guest intro');
select ok(has_function_privilege('service_role', 'atum.guest_contact_bind_intro(uuid,uuid,text,text,bigint)', 'execute'),
  'service_role can bind guest intro');

select ok(not has_function_privilege('anon', 'atum.guest_contact_lock_for_turn(uuid,uuid,text,text)', 'execute'),
  'anon cannot lock guest contact for turn');
select ok(not has_function_privilege('authenticated', 'atum.guest_contact_lock_for_turn(uuid,uuid,text,text)', 'execute'),
  'authenticated cannot lock guest contact for turn');
select ok(has_function_privilege('service_role', 'atum.guest_contact_lock_for_turn(uuid,uuid,text,text)', 'execute'),
  'service_role can lock guest contact for turn');

select ok(not has_function_privilege('anon', 'atum.matrix_agent_owner_attribution(uuid,text[])', 'execute'),
  'anon cannot query assistant attribution');
select ok(not has_function_privilege('authenticated', 'atum.matrix_agent_owner_attribution(uuid,text[])', 'execute'),
  'authenticated cannot query assistant attribution');
select ok(has_function_privilege('service_role', 'atum.matrix_agent_owner_attribution(uuid,text[])', 'execute'),
  'service_role can query assistant attribution');

select ok(not has_function_privilege('service_role', 'atum.guest_pre_0601_host_account(uuid,uuid,text,uuid,uuid,bigint)', 'execute'),
  'wrapped host account predecessor is not directly executable by service_role');
select ok((select prosecdef from pg_proc where oid = 'atum.agent_runtime_host_account(uuid,uuid,text,uuid,uuid,bigint)'::regprocedure),
  'agent_runtime_host_account retains SECURITY DEFINER');
select is((select proconfig from pg_proc where oid = 'atum.agent_runtime_host_account(uuid,uuid,text,uuid,uuid,bigint)'::regprocedure),
  array['search_path=pg_catalog, pg_temp'],
  'agent_runtime_host_account retains restricted search_path');
select ok(not has_table_privilege('authenticated', 'atum_private.guest_contacts', 'update')
  and not has_table_privilege('anon', 'atum_private.guest_contacts', 'update'),
  'client roles cannot directly write intro columns on guest_contacts');

-- Seed Alice (owner + active hermes agent), Bob (guest), Charlie (stranger).
select set_config('t.issuer', 'https://auth.atumplatform.com/', true);
select set_config('t.alice_mxid', '@alice0601:atumplatform.com', true);
select set_config('t.bob_mxid', '@bob0601:atumplatform.com', true);
select set_config('t.charlie_mxid', '@charlie0601:atumplatform.com', true);
select set_config('t.agent_mxid', '@agent-0601abcdef0123456789:atumplatform.com', true);

select set_config('t.alice', atum.matrix_resolve_principal(current_setting('t.issuer'), 'Alice0601')->>'principal', true);
select set_config('t.bob', atum.matrix_resolve_principal(current_setting('t.issuer'), 'Bob0601')->>'principal', true);
select set_config('t.charlie', atum.matrix_resolve_principal(current_setting('t.issuer'), 'Charlie0601')->>'principal', true);
select set_config('t.agent', atum.matrix_assign_agent(current_setting('t.alice')::uuid, current_setting('t.issuer'),
  'AliceAgent0601', current_setting('t.agent_mxid'))::text, true);

select atum.matrix_human_user_record(current_setting('t.alice')::uuid, current_setting('t.issuer'), 'Alice0601', current_setting('t.alice_mxid'));
select atum.matrix_human_user_record(current_setting('t.bob')::uuid, current_setting('t.issuer'), 'Bob0601', current_setting('t.bob_mxid'));
select atum.matrix_human_user_record(current_setting('t.charlie')::uuid, current_setting('t.issuer'), 'Charlie0601', current_setting('t.charlie_mxid'));

update atum.assistants set display_name = 'Atom0601' where principal = current_setting('t.agent')::uuid;
insert into atum_private.assistant_definitions(assistant_id, definition)
select id, '{"schema_version":1,"model_alias":"nguyet-thuc","soul":"Helpful","reasoning":null,"skills":[]}'::jsonb
  from atum.assistants where principal = current_setting('t.agent')::uuid
on conflict (assistant_id) do nothing;

insert into atum_private.cloud_disclosures(kind, version, active) values ('cloud', 999, true) on conflict do nothing;
insert into atum_private.agent_runtime_hosts values (
  '06010000-0000-4000-8000-000000000001',
  '06010000-0000-4000-8000-000000000002',
  repeat('a', 64)
);
insert into atum_private.agent_runtime_placement_hosts(computer, capacity, enabled, image, home_root, credential_binding)
values ('06010000-0000-4000-8000-000000000001', 2, true, 'image:test', '/owners', 'binding');
select atum.agent_runtime_provision(current_setting('t.alice')::uuid, current_setting('t.agent')::uuid);
update atum_private.agent_runtime_placements set state = 'active', room_id = '!owner0601:atumplatform.com'
 where owner = current_setting('t.alice')::uuid;

-- 1. ownerDisplayName projection on agent_runtime_host_account (handle/localpart fallback -> display_name override).
delete from atum_private.principal_handle_names where principal = current_setting('t.alice')::uuid;
update atum_private.aliases set state = 'available', principal = null where principal = current_setting('t.alice')::uuid;
select is(
  atum.agent_runtime_host_account(
    '06010000-0000-4000-8000-000000000001', '06010000-0000-4000-8000-000000000002', repeat('a', 64),
    current_setting('t.alice')::uuid, current_setting('t.agent')::uuid, 1
  )->>'ownerDisplayName',
  'alice0601',
  'host account falls back to ownerUserId localpart when no display name or handle exists'
);

insert into atum_private.principal_handle_names(principal, display_name, source)
values (current_setting('t.alice')::uuid, 'Alice Nguyen', 'matrix_profile');
select is(
  atum.agent_runtime_host_account(
    '06010000-0000-4000-8000-000000000001', '06010000-0000-4000-8000-000000000002', repeat('a', 64),
    current_setting('t.alice')::uuid, current_setting('t.agent')::uuid, 1
  )->>'ownerDisplayName',
  'Alice Nguyen',
  'host account projects ownerDisplayName from principal_handle_names'
);

-- 2. guest_intro_context & guest_contact_record_intro (owner + agent fence).
select is(
  atum.guest_intro_context(current_setting('t.alice')::uuid, current_setting('t.agent')::uuid, current_setting('t.bob_mxid'))->>'ownerDisplayName',
  'Alice Nguyen',
  'guest_intro_context resolves ownerDisplayName for active hermes agent'
);
select throws_ok(
  format('select atum.guest_intro_context(%L::uuid, %L::uuid, %L)',
    current_setting('t.bob'), current_setting('t.agent'), current_setting('t.charlie_mxid')),
  'P0001', 'matrix_denied',
  'foreign owner cannot read guest_intro_context'
);

select set_config('t.bound_first', (
  atum.guest_contact_bind_intro(current_setting('t.alice')::uuid, current_setting('t.agent')::uuid,
    current_setting('t.bob_mxid'), '!guest0601:atumplatform.com', 2000000)
)::text, true);
select set_config('t.contact_id', current_setting('t.bound_first')::jsonb->>'id', true);
select is((current_setting('t.bound_first')::jsonb->>'revision')::bigint, 1::bigint,
  'guest_contact_bind_intro first insert starts at revision 1');

insert into atum_private.hermes_usage_keys(key_hash, payer, agent, audience_type, audience_scope_id, state, purpose)
values (repeat('6', 64), current_setting('t.alice')::uuid, current_setting('t.agent')::uuid, 'guest',
  current_setting('t.contact_id')::uuid, '{"final":false}', 'chat');
insert into atum_private.hermes_cap_outbox(key_hash, payer, audience_type, audience_scope_id, revision, delivered)
values (repeat('6', 64), current_setting('t.alice')::uuid, 'guest', current_setting('t.contact_id')::uuid, 1, 0);

select is(
  (atum.guest_contact_bind_intro(current_setting('t.alice')::uuid, current_setting('t.agent')::uuid,
    current_setting('t.bob_mxid'), '!guest0601:atumplatform.com', 2000000)->>'revision')::bigint,
  1::bigint,
  'exact retry of guest_contact_bind_intro keeps revision unchanged'
);
select is(
  (select revision from atum_private.hermes_cap_outbox where key_hash = repeat('6', 64)),
  1::bigint,
  'exact retry of guest_contact_bind_intro does not bump hermes_cap_outbox'
);

select set_config('t.loser', (
  atum.guest_contact_bind_intro(current_setting('t.alice')::uuid, current_setting('t.agent')::uuid,
    current_setting('t.bob_mxid'), '!loser0601:atumplatform.com', 2000000)
)::text, true);
select ok(
  current_setting('t.loser')::jsonb->>'room' = '!guest0601:atumplatform.com'
  and (current_setting('t.loser')::jsonb->>'revision')::bigint = 1,
  'concurrent loser gets winning room and does not overwrite room or bump revision'
);

select throws_ok(
  format('select atum.guest_contact_bind_intro(%L::uuid, %L::uuid, %L, %L, 2000000)',
    current_setting('t.bob'), current_setting('t.agent'), current_setting('t.bob_mxid'), '!spoof0601:atumplatform.com'),
  'P0001', 'matrix_denied',
  'foreign owner cannot bind intro on another owner agent'
);

select set_config('t.recorded', (
  atum.guest_contact_record_intro(current_setting('t.alice')::uuid, current_setting('t.agent')::uuid,
    current_setting('t.contact_id')::uuid, '$intro_event_0601')
)::text, true);
select is(current_setting('t.recorded')::jsonb->>'intro_event', '$intro_event_0601',
  'guest_contact_record_intro records intro_event');
select ok((current_setting('t.recorded')::jsonb->>'intro_sent_at') is not null,
  'guest_contact_record_intro sets intro_sent_at');
select is(
  atum.guest_contact_record_intro(current_setting('t.alice')::uuid, current_setting('t.agent')::uuid,
    current_setting('t.contact_id')::uuid, '$intro_event_0601')->>'intro_sent_at',
  current_setting('t.recorded')::jsonb->>'intro_sent_at',
  'guest_contact_record_intro replay with same event preserves intro_sent_at'
);

-- Budget change on bound room bumps revision and outbox; disabled re-enable on a separate contact clears stale intro metadata.
select set_config('t.dave_first', (
  atum.guest_contact_bind_intro(current_setting('t.alice')::uuid, current_setting('t.agent')::uuid,
    '@dave0601:atumplatform.com', '!dave_a_0601:atumplatform.com', 1000000)
)::text, true);
insert into atum_private.hermes_usage_keys(key_hash, payer, agent, audience_type, audience_scope_id, state, purpose)
values (repeat('7', 64), current_setting('t.alice')::uuid, current_setting('t.agent')::uuid, 'guest',
  (current_setting('t.dave_first')::jsonb->>'id')::uuid, '{"final":false}', 'chat');
insert into atum_private.hermes_cap_outbox(key_hash, payer, audience_type, audience_scope_id, revision, delivered)
values (repeat('7', 64), current_setting('t.alice')::uuid, 'guest',
  (current_setting('t.dave_first')::jsonb->>'id')::uuid, 1, 0);
select set_config('t.dave_budget', (
  atum.guest_contact_bind_intro(current_setting('t.alice')::uuid, current_setting('t.agent')::uuid,
    '@dave0601:atumplatform.com', '!dave_a_0601:atumplatform.com', 3000000)
)::text, true);
select ok(
  (current_setting('t.dave_budget')::jsonb->>'revision')::bigint = 2
  and (select revision from atum_private.hermes_cap_outbox where key_hash = repeat('7', 64)) = 2,
  'budget change on bound room bumps guest_contacts revision and hermes_cap_outbox'
);
select atum.guest_contact_record_intro(current_setting('t.alice')::uuid, current_setting('t.agent')::uuid,
  (current_setting('t.dave_first')::jsonb->>'id')::uuid, '$dave_old_intro');
select atum.guest_contact_set(current_setting('t.alice')::uuid, current_setting('t.agent')::uuid,
  '@dave0601:atumplatform.com', '!dave_a_0601:atumplatform.com', false, 3000000);
select set_config('t.dave_reenabled', (
  atum.guest_contact_bind_intro(current_setting('t.alice')::uuid, current_setting('t.agent')::uuid,
    '@dave0601:atumplatform.com', '!dave_b_0601:atumplatform.com', 2500000)
)::text, true);
select ok(
  current_setting('t.dave_reenabled')::jsonb->>'room' = '!dave_b_0601:atumplatform.com'
  and (current_setting('t.dave_reenabled')::jsonb->>'enabled')::boolean = true
  and current_setting('t.dave_reenabled')::jsonb->>'intro_event' is null
  and current_setting('t.dave_reenabled')::jsonb->>'intro_sent_at' is null
  and (current_setting('t.dave_reenabled')::jsonb->>'revision')::bigint = 4,
  're-enabling disabled contact with a new room clears stale intro metadata and bumps revision'
);

select throws_ok(
  format('select atum.guest_contact_record_intro(%L::uuid, %L::uuid, %L::uuid, %L)',
    current_setting('t.bob'), current_setting('t.agent'), current_setting('t.contact_id'), '$spoof'),
  'P0001', 'matrix_denied',
  'foreign owner cannot record intro on another owner contact'
);
select throws_ok(
  format('select atum.guest_contact_record_intro(%L::uuid, %L::uuid, %L::uuid, %L)',
    current_setting('t.alice'), current_setting('t.agent'), current_setting('t.contact_id'), 'not-an-event'),
  '22023', 'matrix_invalid',
  'malformed event id is refused'
);

-- 3. Zero-enumeration matrix_agent_owner_attribution.
select is(
  atum.matrix_agent_owner_attribution(current_setting('t.alice')::uuid, array[current_setting('t.agent_mxid')])
    ->current_setting('t.agent_mxid'),
  jsonb_build_object(
    'ownerMxid', current_setting('t.alice_mxid'),
    'ownerDisplayName', 'Alice Nguyen',
    'assistantDisplayName', 'Atom0601',
    'kind', 'assistant'
  ),
  'owner sees verified attribution for own assistant'
);

select is(
  atum.matrix_agent_owner_attribution(current_setting('t.bob')::uuid, array[current_setting('t.agent_mxid')])
    ->current_setting('t.agent_mxid'),
  jsonb_build_object(
    'ownerMxid', current_setting('t.alice_mxid'),
    'ownerDisplayName', 'Alice Nguyen',
    'assistantDisplayName', 'Atom0601',
    'kind', 'assistant'
  ),
  'guest contact sees verified attribution for assistant that invited them'
);

select is(
  atum.matrix_agent_owner_attribution(current_setting('t.charlie')::uuid, array[current_setting('t.agent_mxid')]),
  '{}'::jsonb,
  'stranger without guest_contacts row cannot enumerate another owner assistant'
);

-- Suspended owner / suspended agent / retired assistant / foreign domain all omitted.
update atum.principals set state = 'suspended' where id = current_setting('t.alice')::uuid;
select is(
  atum.matrix_agent_owner_attribution(current_setting('t.bob')::uuid, array[current_setting('t.agent_mxid')]),
  '{}'::jsonb,
  'suspended owner assistant is omitted from attribution'
);
update atum.principals set state = 'active' where id = current_setting('t.alice')::uuid;

update atum.principals set state = 'suspended' where id = current_setting('t.agent')::uuid;
select is(
  atum.matrix_agent_owner_attribution(current_setting('t.bob')::uuid, array[current_setting('t.agent_mxid')]),
  '{}'::jsonb,
  'suspended agent is omitted from attribution'
);
update atum.principals set state = 'active' where id = current_setting('t.agent')::uuid;

-- guest_contact_lock_for_turn returns enabled row for matching owner/agent/sender/room and omits foreign owner.
select ok(
  exists (
    select 1 from atum.guest_contact_lock_for_turn(
      current_setting('t.alice')::uuid, current_setting('t.agent')::uuid,
      current_setting('t.bob_mxid'), '!guest0601:atumplatform.com'
    ) r where r.id = current_setting('t.contact_id')::uuid and r.revision = 1
  ) and not exists (
    select 1 from atum.guest_contact_lock_for_turn(
      current_setting('t.bob')::uuid, current_setting('t.agent')::uuid,
      current_setting('t.bob_mxid'), '!guest0601:atumplatform.com'
    )
  ),
  'guest_contact_lock_for_turn locks enabled owner contact and refuses foreign owner'
);

-- Input validation rejects empty or non-agent arrays.
select throws_ok(
  format('select atum.matrix_agent_owner_attribution(%L::uuid, array[]::text[])', current_setting('t.bob')),
  '22023', 'matrix_invalid',
  'empty mxid array is refused'
);
select throws_ok(
  format('select atum.matrix_agent_owner_attribution(%L::uuid, array[%L])', current_setting('t.bob'), '@alice0601:atumplatform.com'),
  '22023', 'matrix_invalid',
  'human mxid is refused by attribution lookup'
);

-- Assistant retirement is terminal (0229); test it last with no un-retire attempt.
update atum.assistants set is_default = false, status = 'retired' where principal = current_setting('t.agent')::uuid;
select is(
  atum.matrix_agent_owner_attribution(current_setting('t.bob')::uuid, array[current_setting('t.agent_mxid')]),
  '{}'::jsonb,
  'retired assistant is omitted from attribution'
);

select * from finish();
rollback;
