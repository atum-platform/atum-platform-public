-- RD-9 Drive + Wave W1b (Migration 0644): Durable TUS Upload & Create Receipts pgTAP suite.
-- Covers:
--   1. Schema, RLS, SECURITY DEFINER, pinned search_path, Client-Trust, exact 7 C-order
--      atum_drive_ingress-only signatures (§5.2), S10 operator/runner ACLs, and S10
--      contiguous marker preservation across 0617/0635/0636/0641/0642/0643/0644.
--   2. Intent open / idempotent replay / key_reused / 128-intent cap / own-space check.
--   3. Single admission point (claim): 64-reservation cap, byte budget, provider remaining
--      quota, unique live leaf_key, and live_reservations startup snapshot ordering.
--   4. Forward-only state machine, versioned CAS, §5.3 races (two GETs vs finalize,
--      cancel vs finalize, sealed unknown upgrade to committed / refusal of failed),
--      and sweep/reap retention + S10 preservation.
--   5. Binding Amendment D: atomic unclaimed-intent invalidation vs delayed claim CAS.
--   6. Binding Amendment E & S10: Drive fence prerequisite, active-finalizer refusal,
--      equal-count wrong-scope digest rejection, stale earlier-generation restore receipt
--      rejection, unverified-row eraser refusal, full multi-phase erasure, untouched
--      bystander preservation, and post-erase refusal.
\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select no_plan();

-- ── 1. Schema, RLS, ACLs, exact 7 C-order signatures, and S10 markers ───────

select ok(
  (select relrowsecurity from pg_class where oid = 'atum_private.drive_write_operations'::regclass),
  'atum_private.drive_write_operations keeps RLS enabled'
);

select ok(
  not has_table_privilege('public', 'atum_private.drive_write_operations', 'SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('anon', 'atum_private.drive_write_operations', 'SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('authenticated', 'atum_private.drive_write_operations', 'SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('service_role', 'atum_private.drive_write_operations', 'SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('ledger_service', 'atum_private.drive_write_operations', 'SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('atum_drive_ingress', 'atum_private.drive_write_operations', 'SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('atum_ratelimit_preparer', 'atum_private.drive_write_operations', 'SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('account_deletion_operator', 'atum_private.drive_write_operations', 'SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('account_deletion_runner', 'atum_private.drive_write_operations', 'SELECT,INSERT,UPDATE,DELETE'),
  'no runtime, client, ingress, or operator role has direct table privileges on drive_write_operations'
);

-- Exact 7 RD-9 functions in C order (§5.2), granted ONLY to atum_drive_ingress.
select is(
  (
    select array_agg(p.oid::regprocedure::text order by p.oid::regprocedure::text collate "C")
      from pg_proc p
      join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'atum'
       and p.proname like 'drive_write_%'
  ),
  array[
    'atum.drive_write_advance(text,text,jsonb)',
    'atum.drive_write_claim(text,text,jsonb)',
    'atum.drive_write_live_reservations()',
    'atum.drive_write_open(text,text,jsonb)',
    'atum.drive_write_read(text,text,uuid)',
    'atum.drive_write_reap(integer)',
    'atum.drive_write_settle(text,text,jsonb)'
  ],
  'exact 7 RD-9 functions exist in C order with exact §5.2 signatures'
);

select ok(
  p.prosecdef
  and p.proconfig @> array['search_path=pg_catalog, pg_temp']
  and has_function_privilege('atum_drive_ingress', p.oid, 'EXECUTE')
  and not has_function_privilege('public', p.oid, 'EXECUTE')
  and not has_function_privilege('anon', p.oid, 'EXECUTE')
  and not has_function_privilege('authenticated', p.oid, 'EXECUTE')
  and not has_function_privilege('service_role', p.oid, 'EXECUTE')
  and not has_function_privilege('ledger_service', p.oid, 'EXECUTE')
  and not has_function_privilege('atum_ratelimit_preparer', p.oid, 'EXECUTE')
  and not has_function_privilege('account_deletion_operator', p.oid, 'EXECUTE')
  and not has_function_privilege('account_deletion_runner', p.oid, 'EXECUTE'),
  f || ' is SECURITY DEFINER, search_path-pinned, and granted ONLY to atum_drive_ingress'
)
from unnest(array[
  'atum.drive_write_advance(text,text,jsonb)',
  'atum.drive_write_claim(text,text,jsonb)',
  'atum.drive_write_live_reservations()',
  'atum.drive_write_open(text,text,jsonb)',
  'atum.drive_write_read(text,text,uuid)',
  'atum.drive_write_reap(integer)',
  'atum.drive_write_settle(text,text,jsonb)'
]) f
join pg_proc p on p.oid = to_regprocedure(f);

-- S10 operator functions: operator & runner ONLY (zero ingress / service_role / client grants).
select ok(
  p.prosecdef
  and p.proconfig @> array['search_path=pg_catalog, pg_temp']
  and has_function_privilege('account_deletion_operator', p.oid, 'EXECUTE')
  and has_function_privilege('account_deletion_runner', p.oid, 'EXECUTE')
  and not has_function_privilege('public', p.oid, 'EXECUTE')
  and not has_function_privilege('anon', p.oid, 'EXECUTE')
  and not has_function_privilege('authenticated', p.oid, 'EXECUTE')
  and not has_function_privilege('service_role', p.oid, 'EXECUTE')
  and not has_function_privilege('ledger_service', p.oid, 'EXECUTE')
  and not has_function_privilege('atum_drive_ingress', p.oid, 'EXECUTE')
  and not has_function_privilege('atum_ratelimit_preparer', p.oid, 'EXECUTE'),
  f || ' is SECURITY DEFINER, search_path-pinned, and operator/runner-only'
)
from unnest(array[
  'atum_private.account_deletion_operator_drive_write_scope(uuid)',
  'atum_private.account_deletion_operator_drive_write_attest(uuid,jsonb)'
]) f
join pg_proc p on p.oid = to_regprocedure(f);

-- Internal private helpers: pinned search_path, zero grants to any runtime role.
select ok(
  p.proconfig @> array['search_path=pg_catalog, pg_temp']
  and not has_function_privilege('public', p.oid, 'EXECUTE')
  and not has_function_privilege('anon', p.oid, 'EXECUTE')
  and not has_function_privilege('authenticated', p.oid, 'EXECUTE')
  and not has_function_privilege('service_role', p.oid, 'EXECUTE')
  and not has_function_privilege('ledger_service', p.oid, 'EXECUTE')
  and not has_function_privilege('atum_drive_ingress', p.oid, 'EXECUTE')
  and not has_function_privilege('atum_ratelimit_preparer', p.oid, 'EXECUTE')
  and not has_function_privilege('account_deletion_operator', p.oid, 'EXECUTE')
  and not has_function_privilege('account_deletion_runner', p.oid, 'EXECUTE'),
  f || ' has pinned search_path and zero runtime grants'
)
from unnest(array[
  'atum_private.drive_write_row_json(atum_private.drive_write_operations)',
  'atum_private.drive_write_fence_principal(text,text)',
  'atum_private.drive_write_is_personal_node(text,text)',
  'atum_private.drive_write_purge_scope_digest(uuid,text,text,text[])',
  'atum_private.drive_write_erase_principal(uuid)'
]) f
join pg_proc p on p.oid = to_regprocedure(f);

-- Dynamic Client-Trust execution refusal under anon, authenticated, service_role.
create function pg_temp.call_as(p_role name, p_sql text) returns text
language plpgsql as $$
begin
  execute format('set local role %I', p_role);
  execute p_sql;
  reset role;
  return 'ok';
exception when others then
  reset role;
  return sqlstate || ':' || sqlerrm;
end $$;

select ok(
  pg_temp.call_as('anon', $$select atum.drive_write_live_reservations()$$) like '42501:%',
  'anon cannot execute drive_write_live_reservations'
);
select ok(
  pg_temp.call_as('authenticated', $$select atum.drive_write_live_reservations()$$) like '42501:%',
  'authenticated cannot execute drive_write_live_reservations'
);
select ok(
  pg_temp.call_as('service_role', $$select atum.drive_write_live_reservations()$$) like '42501:%',
  'service_role cannot execute drive_write_live_reservations'
);
select ok(
  pg_temp.call_as('atum_drive_ingress', $$select count(*) from atum_private.drive_write_operations$$) like '42501:%',
  'atum_drive_ingress cannot directly query drive_write_operations'
);
select ok(
  pg_temp.call_as('atum_drive_ingress', $$select atum_private.account_deletion_operator_drive_write_scope(gen_random_uuid())$$) like '42501:%',
  'atum_drive_ingress cannot call S10 drive_write_scope'
);

-- Verify S10 contiguous markers are ALL preserved intact (0617/0635/0636/0641/0642/0643 + 0644).
select ok(
  position(
    'perform atum_private.contacts_erase_principal(p);' || E'\n perform atum_private.company_descriptions_erase_principal(p);'
    in pg_get_functiondef('atum_private.account_deletion_erase_principal(uuid,uuid,text)'::regprocedure)
  ) > 0,
  '0644 preserves 0635 -> 0636 contiguous marker'
);
select ok(
  position(
    'perform atum_private.company_descriptions_erase_principal(p);' || E'\n perform atum_private.work_phone_erase_principal(p);'
    in pg_get_functiondef('atum_private.account_deletion_erase_principal(uuid,uuid,text)'::regprocedure)
  ) > 0,
  '0644 preserves 0636 -> 0641 contiguous marker'
);
select ok(
  position(
    'perform atum_private.work_phone_erase_principal(p);' || E'\n perform atum_private.chat_memory_erase_principal(p);'
    in pg_get_functiondef('atum_private.account_deletion_erase_principal(uuid,uuid,text)'::regprocedure)
  ) > 0,
  '0644 preserves 0641 -> 0642 contiguous marker'
);
select ok(
  position(
    'perform atum_private.account_deletion_assert_storage_empty(p,s.legacy_user);' || E'\n perform atum_private.contacts_reach_s10_prelock(p);'
    in pg_get_functiondef('atum_private.account_deletion_erase_principal(uuid,uuid,text)'::regprocedure)
  ) > 0,
  '0644 preserves 0643 contacts_reach_s10_prelock marker'
);
select ok(
  position(
    'perform atum_private.chat_memory_erase_principal(p);' || E'\n perform atum_private.drive_write_erase_principal(p);'
    in pg_get_functiondef('atum_private.account_deletion_erase_principal(uuid,uuid,text)'::regprocedure)
  ) > 0,
  '0644 splices drive_write_erase_principal right after 0642 chat_memory_erase_principal'
);

-- ── 2. Fixtures: Alice, Bob, Charlie (with active Drive mappings) ───────────

select set_config('w.issuer', 'https://auth.atumplatform.com/', true);
select set_config('w.sub_a', '01J0644A00000000000000000A', true);
select set_config('w.sub_b', '01J0644B00000000000000000B', true);
select set_config('w.sub_c', '01J0644C00000000000000000C', true);
select set_config('w.storage', '1284d238-aa92-42ce-bdc4-0b0000009157', true);
select set_config('w.space_a', current_setting('w.storage') || '$aaaaaaaa-0644-4000-8000-00000000000a', true);
select set_config('w.space_b', current_setting('w.storage') || '$bbbbbbbb-0644-4000-8000-00000000000b', true);
select set_config('w.space_c', current_setting('w.storage') || '$cccccccc-0644-4000-8000-00000000000c', true);
select set_config('w.root_a', current_setting('w.space_a') || '!aaaaaaaa-0644-4000-8000-00000000000a', true);
select set_config('w.root_b', current_setting('w.space_b') || '!bbbbbbbb-0644-4000-8000-00000000000b', true);
select set_config('w.root_c', current_setting('w.space_c') || '!cccccccc-0644-4000-8000-00000000000c', true);
select set_config('w.sha1', 'sha1 2fd4e1c67a2d28fced849ee1bb76e7391b93eb12', true);

select
  (atum.matrix_resolve_principal(current_setting('w.issuer'), current_setting('w.sub_a'))->>'principal') as alice,
  (atum.matrix_resolve_principal(current_setting('w.issuer'), current_setting('w.sub_b'))->>'principal') as bob,
  (atum.matrix_resolve_principal(current_setting('w.issuer'), current_setting('w.sub_c'))->>'principal') as charlie
\gset

select atum.drive_mapping_provision_begin(current_setting('w.issuer'), current_setting('w.sub_a'));
select atum.drive_mapping_provision_finish(:'alice'::uuid, 'oc-user-0644-a', current_setting('w.space_a'));
select atum.drive_mapping_provision_begin(current_setting('w.issuer'), current_setting('w.sub_b'));
select atum.drive_mapping_provision_finish(:'bob'::uuid, 'oc-user-0644-b', current_setting('w.space_b'));
select atum.drive_mapping_provision_begin(current_setting('w.issuer'), current_setting('w.sub_c'));
select atum.drive_mapping_provision_finish(:'charlie'::uuid, 'oc-user-0644-c', current_setting('w.space_c'));

-- ── 3. Open, replay, key_reused, own-space, 128-intent cap, 64-claim cap ────

-- Execute as actual atum_drive_ingress role!
set local role atum_drive_ingress;

select set_config('w.op1', '06440000-0000-4000-8000-000000000001', true);
select set_config('w.fp1', repeat('1', 64), true);
select set_config('w.fp2', repeat('2', 64), true);
select set_config('w.leaf1', repeat('a', 64), true);
select set_config('w.leaf2', repeat('b', 64), true);

select set_config('w.r_open1', atum.drive_write_open(
  current_setting('w.issuer'), current_setting('w.sub_a'),
  jsonb_build_object(
    'operationKey', current_setting('w.op1'),
    'fingerprintHex', current_setting('w.fp1'),
    'kind', 'upload',
    'spaceId', current_setting('w.space_a'),
    'parentId', current_setting('w.root_a'),
    'onConflict', 'keep_both',
    'declaredLength', 80 * 1024 * 1024,
    'checksum', current_setting('w.sha1'),
    'templateVersion', null
  )
)::text, true);

reset role;
select is(current_setting('w.r_open1')::jsonb->>'status', 'ok', 'drive_write_open succeeds as atum_drive_ingress');
set local role atum_drive_ingress;
reset role;
select is((current_setting('w.r_open1')::jsonb->>'created')::boolean, true, 'first open reports created=true');
set local role atum_drive_ingress;
reset role;
select is(current_setting('w.r_open1')::jsonb->'row'->>'phase', 'opened', 'new row starts as uncharged opened intent');
set local role atum_drive_ingress;
reset role;
select ok(not ((current_setting('w.r_open1')::jsonb->'row') ? 'principal'), 'open response never leaks principal ID');
set local role atum_drive_ingress;

-- Idempotent replay returns same row with created=false.
reset role;
select is(
  atum.drive_write_open(
    current_setting('w.issuer'), current_setting('w.sub_a'),
    jsonb_build_object(
      'operationKey', current_setting('w.op1'),
      'fingerprintHex', current_setting('w.fp1'),
      'kind', 'upload',
      'spaceId', current_setting('w.space_a'),
      'parentId', current_setting('w.root_a'),
      'onConflict', 'keep_both',
      'declaredLength', 80 * 1024 * 1024,
      'checksum', current_setting('w.sha1'),
      'templateVersion', null
    )
  )->>'created',
  'false',
  'identical fingerprint replay returns existing row (created=false)'
);
set local role atum_drive_ingress;

-- Different fingerprint for same key => key_reused.
reset role;
select is(
  atum.drive_write_open(
    current_setting('w.issuer'), current_setting('w.sub_a'),
    jsonb_build_object(
      'operationKey', current_setting('w.op1'),
      'fingerprintHex', current_setting('w.fp2'),
      'kind', 'upload',
      'spaceId', current_setting('w.space_a'),
      'parentId', current_setting('w.root_a'),
      'onConflict', 'keep_both',
      'declaredLength', 80 * 1024 * 1024,
      'checksum', current_setting('w.sha1'),
      'templateVersion', null
    )
  )->>'status',
  'key_reused',
  'mismatched fingerprint on existing key returns key_reused'
);
set local role atum_drive_ingress;

-- Foreign space / parent refused (own-space invariant §7).
reset role;
select throws_ok(
  format($$select atum.drive_write_open(%L, %L, jsonb_build_object(
    'operationKey', '06440000-0000-4000-8000-000000000009',
    'fingerprintHex', repeat('9', 64),
    'kind', 'folder',
    'spaceId', %L,
    'parentId', %L,
    'onConflict', 'fail',
    'declaredLength', 0,
    'checksum', null,
    'templateVersion', null
  ))$$, current_setting('w.issuer'), current_setting('w.sub_a'), current_setting('w.space_b'), current_setting('w.root_b')),
  '42501', null,
  'foreign spaceId is refused with 42501'
);
set local role atum_drive_ingress;

-- Bob cannot read Alice's operation row.
reset role;
select is(
  atum.drive_write_read(current_setting('w.issuer'), current_setting('w.sub_b'), current_setting('w.op1')::uuid),
  null::jsonb,
  'cross-owner drive_write_read returns null'
);
set local role atum_drive_ingress;

-- Uncharged intent does NOT appear in live_reservations().
reset role;
select is(
  jsonb_array_length(atum.drive_write_live_reservations()),
  0,
  'opened intent is uncharged and absent from live_reservations'
);
set local role atum_drive_ingress;

-- Claim op1 (80 MiB against 100 MiB remaining) => claimed.
reset role;
select throws_ok(
  format($$select atum.drive_write_claim(%L, %L, jsonb_build_object(
    'operationKey', %L, 'expectedVersion', 1, 'leafKeyHex', %L
  ))$$, current_setting('w.issuer'), current_setting('w.sub_a'), current_setting('w.op1'), current_setting('w.leaf1')),
  '22023', 'drive_write_invalid_budget', 'claim requires an explicit ledger budget'
);
set local role atum_drive_ingress;
select set_config('w.r_claim1', atum.drive_write_claim(
  current_setting('w.issuer'), current_setting('w.sub_a'),
  jsonb_build_object(
    'operationKey', current_setting('w.op1'),
    'expectedVersion', 1,
    'suffixN', null,
    'leafKeyHex', current_setting('w.leaf1'),
    'folderNodeId', null,
    'budgetBytes', 1024 * 1024 * 1024,
    'providerRemainingBytes', 100 * 1024 * 1024
  )
)::text, true);

reset role;
select is(current_setting('w.r_claim1')::jsonb->>'status', 'claimed', 'claim transitions opened -> reserved');
set local role atum_drive_ingress;
reset role;
select is(current_setting('w.r_claim1')::jsonb->'row'->>'version', '2', 'claim increments version');
set local role atum_drive_ingress;
reset role;
select is(jsonb_array_length(atum.drive_write_live_reservations()), 1, 'claimed row appears in live_reservations');
set local role atum_drive_ingress;
reset role;
select ok(
  not ((atum.drive_write_live_reservations()->0) ? 'principal')
  and (atum.drive_write_live_reservations()->0->>'subject') = current_setting('w.sub_a'),
  'live_reservations exposes subject without leaking principal'
);
set local role atum_drive_ingress;

-- Second 80 MiB upload against 100 MiB remaining => quota_exceeded (§4.9)!
select set_config('w.op2', '06440000-0000-4000-8000-000000000002', true);
select atum.drive_write_open(
  current_setting('w.issuer'), current_setting('w.sub_a'),
  jsonb_build_object(
    'operationKey', current_setting('w.op2'),
    'fingerprintHex', current_setting('w.fp2'),
    'kind', 'upload',
    'spaceId', current_setting('w.space_a'),
    'parentId', current_setting('w.root_a'),
    'onConflict', 'keep_both',
    'declaredLength', 80 * 1024 * 1024,
    'checksum', current_setting('w.sha1'),
    'templateVersion', null
  )
);
-- Same live leaf_key => name_taken!
reset role;
select is(
  atum.drive_write_claim(
    current_setting('w.issuer'), current_setting('w.sub_a'),
    jsonb_build_object(
      'operationKey', current_setting('w.op2'),
      'expectedVersion', 1,
      'suffixN', null,
      'leafKeyHex', current_setting('w.leaf1'),
      'folderNodeId', null,
      'budgetBytes', 1024 * 1024 * 1024,
      'providerRemainingBytes', 1024 * 1024 * 1024
    )
  )->>'status',
  'name_taken',
  'duplicate live leaf_key is refused as name_taken'
);
set local role atum_drive_ingress;
-- Distinct leaf_key, 80+80 > 100 MiB providerRemainingBytes => quota_exceeded!
reset role;
select is(
  atum.drive_write_claim(
    current_setting('w.issuer'), current_setting('w.sub_a'),
    jsonb_build_object(
      'operationKey', current_setting('w.op2'),
      'expectedVersion', 1,
      'suffixN', 2,
      'leafKeyHex', current_setting('w.leaf2'),
      'folderNodeId', null,
      'budgetBytes', 1024 * 1024 * 1024,
      'providerRemainingBytes', 100 * 1024 * 1024
    )
  )->>'status',
  'quota_exceeded',
  'two 80 MiB uploads against 100 MiB remaining cannot both pass (quota_exceeded)'
);
set local role atum_drive_ingress;
-- Budget cap check: 80+80 > 120 MiB budgetBytes => too_many_operations!
reset role;
select is(
  atum.drive_write_claim(
    current_setting('w.issuer'), current_setting('w.sub_a'),
    jsonb_build_object(
      'operationKey', current_setting('w.op2'),
      'expectedVersion', 1,
      'suffixN', 2,
      'leafKeyHex', current_setting('w.leaf2'),
      'folderNodeId', null,
      'budgetBytes', 120 * 1024 * 1024,
      'providerRemainingBytes', null
    )
  )->>'status',
  'too_many_operations',
  'combined reserved bytes exceeding budgetBytes returns too_many_operations'
);
set local role atum_drive_ingress;

-- ── 4. Binding Amendment D: Atomic Unclaimed-Intent Invalidation vs Claim ───

-- op2 is still `opened` at version 1. Atomically invalidate it via drive_write_settle(requiredPhase='opened').
reset role;
select is(
  atum.drive_write_settle(
    current_setting('w.issuer'), current_setting('w.sub_a'),
    jsonb_build_object(
      'operationKey', current_setting('w.op2'),
      'expectedVersion', 1,
      'outcome', 'failed',
      'ground', 'no_finish_possible',
      'reason', 'claim_invalidated',
      'requiredPhase', 'opened'
    )
  )->>'status',
  'settled',
  'Binding Amendment D: atomic invalidation of unclaimed opened intent succeeds'
);
set local role atum_drive_ingress;
-- A delayed SQL claim arriving afterwards at version 1 MUST fail with version_conflict!
reset role;
select is(
  atum.drive_write_claim(
    current_setting('w.issuer'), current_setting('w.sub_a'),
    jsonb_build_object(
      'operationKey', current_setting('w.op2'),
      'expectedVersion', 1,
      'suffixN', 2,
      'leafKeyHex', current_setting('w.leaf2'),
      'folderNodeId', null,
      'budgetBytes', 1024 * 1024 * 1024,
      'providerRemainingBytes', null
    )
  )->>'status',
  'version_conflict',
  'Binding Amendment D: delayed claim after atomic invalidation returns version_conflict and never claims'
);
set local role atum_drive_ingress;
-- Conversely, attempting requiredPhase='opened' invalidation on ALREADY-claimed op1 MUST fail with version_conflict!
reset role;
select is(
  atum.drive_write_settle(
    current_setting('w.issuer'), current_setting('w.sub_a'),
    jsonb_build_object(
      'operationKey', current_setting('w.op1'),
      'expectedVersion', 2,
      'outcome', 'failed',
      'ground', 'no_finish_possible',
      'reason', 'claim_invalidated',
      'requiredPhase', 'opened'
    )
  )->>'status',
  'version_conflict',
  'Binding Amendment D: requiredPhase=opened invalidation refuses already-claimed reserved row'
);
set local role atum_drive_ingress;

-- ── 5. Forward-only state machine, §5.3 races & sealed unknown upgrade ──────

-- Advance op1: session -> (second session rejected) -> bind -> finalize vs cancel race.
reset role;
select is(
  atum.drive_write_advance(
    current_setting('w.issuer'), current_setting('w.sub_a'),
    jsonb_build_object('operationKey', current_setting('w.op1'), 'expectedVersion', 2, 'step', 'session', 'transferUrl', '/data/tus-op1')
  )->>'status',
  'advanced',
  'advance(session) stores transferUrl at version 3'
);
set local role atum_drive_ingress;
reset role;
select is(
  atum.drive_write_advance(
    current_setting('w.issuer'), current_setting('w.sub_a'),
    jsonb_build_object('operationKey', current_setting('w.op1'), 'expectedVersion', 3, 'step', 'session', 'transferUrl', '/data/tus-op1-second')
  )->>'status',
  'invalid_phase',
  '§5.3: one finishable provider session per operation, ever (second session rejected)'
);
set local role atum_drive_ingress;

select set_config('w.node1', current_setting('w.space_a') || '!11111111-0644-4000-8000-000000000001', true);
reset role;
select is(
  atum.drive_write_advance(
    current_setting('w.issuer'), current_setting('w.sub_a'),
    jsonb_build_object(
      'operationKey', current_setting('w.op1'),
      'expectedVersion', 3,
      'step', 'bind',
      'nodeId', current_setting('w.node1'),
      'providerSessionId', 'sess-0644-op1',
      'sessionDeadlineMs', floor(extract(epoch from (clock_timestamp() + interval '24 hours')) * 1000)::bigint
    )
  )->>'status',
  'advanced',
  'advance(bind) records nodeId, providerSessionId, and enters uploading (v4)'
);
set local role atum_drive_ingress;

-- authoritative_refusal from uploading is rejected (ground 2 requires finalizing/dispatched).
reset role;
select throws_ok(
  format($$select atum.drive_write_advance(%L, %L, jsonb_build_object(
    'operationKey', %L, 'step', 'cancel'
  ))$$, current_setting('w.issuer'), current_setting('w.sub_a'), current_setting('w.op1')),
  '22023', 'drive_write_invalid_version', 'advance requires a compare-and-set version'
);
set local role atum_drive_ingress;
reset role;
select throws_ok(
  format($$select atum.drive_write_advance(%L, %L, jsonb_build_object(
    'operationKey', %L, 'expectedVersion', 4, 'step', 'finalize'
  ))$$, current_setting('w.issuer'), current_setting('w.sub_a'), current_setting('w.op1')),
  '22023', 'drive_write_invalid_deadline', 'a finalizer must have a deadline for S10'
);
set local role atum_drive_ingress;
reset role;
select is(
  atum.drive_write_settle(
    current_setting('w.issuer'), current_setting('w.sub_a'),
    jsonb_build_object(
      'operationKey', current_setting('w.op1'),
      'expectedVersion', 4,
      'outcome', 'failed',
      'ground', 'authoritative_refusal',
      'reason', 'stale_parent'
    )
  )->>'reason',
  'invalid_ground',
  'authoritative_refusal is rejected outside finalizing/dispatched'
);
set local role atum_drive_ingress;

-- Advance uploading -> finalizing (v5).
reset role;
select is(
  atum.drive_write_advance(
    current_setting('w.issuer'), current_setting('w.sub_a'),
    jsonb_build_object(
      'operationKey', current_setting('w.op1'),
      'expectedVersion', 4,
      'step', 'finalize',
      'finalizeDeadlineMs', floor(extract(epoch from (clock_timestamp() + interval '5 minutes')) * 1000)::bigint
    )
  )->>'status',
  'advanced',
  'advance(finalize) transitions uploading -> finalizing (v5)'
);
set local role atum_drive_ingress;

-- Cancel racing against finalize fails with version_conflict (at v4) and invalid_phase (at v5).
reset role;
select is(
  atum.drive_write_advance(
    current_setting('w.issuer'), current_setting('w.sub_a'),
    jsonb_build_object('operationKey', current_setting('w.op1'), 'expectedVersion', 4, 'step', 'cancel')
  )->>'status',
  'version_conflict',
  '§5.3: cancel with stale version loses to finalize claim'
);
set local role atum_drive_ingress;
reset role;
select is(
  atum.drive_write_advance(
    current_setting('w.issuer'), current_setting('w.sub_a'),
    jsonb_build_object('operationKey', current_setting('w.op1'), 'expectedVersion', 5, 'step', 'cancel')
  )->>'status',
  'invalid_phase',
  '§5.3: cancel is refused once finalizing'
);
set local role atum_drive_ingress;

-- Two GETs straddling final PATCH: ground=no_finish_possible MUST be rejected in finalizing!
reset role;
select throws_ok(
  format($$select atum.drive_write_settle(%L, %L, jsonb_build_object(
    'operationKey', %L, 'expectedVersion', 5, 'outcome', 'failed', 'reason', 'expired'
  ))$$, current_setting('w.issuer'), current_setting('w.sub_a'), current_setting('w.op1')),
  '22023', 'drive_write_invalid_ground', 'a missing ground cannot fail a finishable upload'
);
set local role atum_drive_ingress;
reset role;
select is(
  atum.drive_write_settle(
    current_setting('w.issuer'), current_setting('w.sub_a'),
    jsonb_build_object(
      'operationKey', current_setting('w.op1'),
      'expectedVersion', 5,
      'outcome', 'failed',
      'ground', 'no_finish_possible',
      'reason', 'upload_lost'
    )
  )->>'reason',
  'finish_was_possible',
  '§4.7/§5.3: no_finish_possible is strictly rejected once finalizing'
);
set local role atum_drive_ingress;

-- Seal op1 as unknown_sealed (v6): clears transferUrl, KEEPS providerSessionId, releases live reservation!
select set_config('w.r_seal1', atum.drive_write_settle(
  current_setting('w.issuer'), current_setting('w.sub_a'),
  jsonb_build_object(
    'operationKey', current_setting('w.op1'),
    'expectedVersion', 5,
    'outcome', 'unknown_sealed',
    'reason', 'deadline_elapsed'
  )
)::text, true);
reset role;
select is(current_setting('w.r_seal1')::jsonb->>'status', 'settled', 'finalizing -> unknown_sealed succeeds (v6)');
set local role atum_drive_ingress;
reset role;
select is(current_setting('w.r_seal1')::jsonb->'row'->>'transferUrl', null, 'sealing nulls transferUrl authority');
set local role atum_drive_ingress;
reset role;
select is(current_setting('w.r_seal1')::jsonb->'row'->>'providerSessionId', 'sess-0644-op1', 'sealing retains providerSessionId for S10 purge');
set local role atum_drive_ingress;
reset role;
select is(jsonb_array_length(atum.drive_write_live_reservations()), 0, 'sealing releases live reservation');
set local role atum_drive_ingress;

-- Sealed unknown CANNOT become failed or conflict!
reset role;
select is(
  atum.drive_write_settle(
    current_setting('w.issuer'), current_setting('w.sub_a'),
    jsonb_build_object(
      'operationKey', current_setting('w.op1'),
      'expectedVersion', 6,
      'outcome', 'failed',
      'ground', 'authoritative_refusal',
      'reason', 'stale_parent'
    )
  )->>'reason',
  'sealed_unknown_cannot_fail',
  '§4.7: sealed unknown NEVER transitions to failed'
);
set local role atum_drive_ingress;

-- Sealed unknown rejects mismatched proof (wrong parent or wrong size/checksum).
reset role;
select is(
  atum.drive_write_settle(
    current_setting('w.issuer'), current_setting('w.sub_a'),
    jsonb_build_object(
      'operationKey', current_setting('w.op1'),
      'expectedVersion', 6,
      'outcome', 'committed',
      'nodeId', current_setting('w.node1'),
      'parentIdAtCreation', current_setting('w.space_a') || '!99999999-0644-4000-8000-000000000099',
      'publishedSize', 80 * 1024 * 1024,
      'publishedChecksum', current_setting('w.sha1'),
      'publishedAt', '2026-12-13T12:00:00Z'
    )
  )->>'reason',
  'parent_mismatch',
  '§4.5: commit rejects proof whose parentIdAtCreation differs from requested parent'
);
set local role atum_drive_ingress;

-- Sealed unknown UPGRADES to committed on positive proof (v7)!
reset role;
select is(
  atum.drive_write_settle(
    current_setting('w.issuer'), current_setting('w.sub_a'),
    jsonb_build_object(
      'operationKey', current_setting('w.op1'),
      'expectedVersion', 6,
      'outcome', 'committed',
      'nodeId', current_setting('w.node1'),
      'parentIdAtCreation', current_setting('w.root_a'),
      'publishedSize', 80 * 1024 * 1024,
      'publishedChecksum', current_setting('w.sha1'),
      'publishedAt', '2026-12-13T12:00:00Z'
    )
  )->>'status',
  'settled',
  '§4.7: sealed unknown upgrades to committed on valid provider proof (v7)'
);
set local role atum_drive_ingress;

-- Committed is immutable.
reset role;
select is(
  atum.drive_write_settle(
    current_setting('w.issuer'), current_setting('w.sub_a'),
    jsonb_build_object(
      'operationKey', current_setting('w.op1'),
      'expectedVersion', 7,
      'outcome', 'unknown_sealed',
      'reason', 'late_retry'
    )
  )->>'reason',
  'already_immutable',
  'committed state is immutable'
);
set local role atum_drive_ingress;

-- ── 6. 65-open / 64-claim / 128-intent cap verification (on Charlie) ────────

do $cap_test$
declare
  i      integer;
  v_key  uuid;
  v_res  jsonb;
  v_iss  text := current_setting('w.issuer');
  v_sub  text := current_setting('w.sub_c');
  v_spc  text := current_setting('w.space_c');
  v_root text := current_setting('w.root_c');
begin
  -- Open 65 folder intents: all 65 succeed!
  for i in 1..65 loop
    v_key := ('06446500-0000-4000-8000-' || lpad(i::text, 12, '0'))::uuid;
    v_res := atum.drive_write_open(v_iss, v_sub, jsonb_build_object(
      'operationKey', v_key,
      'fingerprintHex', md5('fp-' || i::text) || md5('fp2-' || i::text),
      'kind', 'folder',
      'spaceId', v_spc,
      'parentId', v_root,
      'onConflict', 'fail',
      'declaredLength', 0,
      'checksum', null,
      'templateVersion', null
    ));
    if v_res->>'status' <> 'ok' then
      raise exception 'expected open #% to succeed, got %', i, v_res;
    end if;
  end loop;

  -- Claim first 64: all 64 succeed!
  for i in 1..64 loop
    v_key := ('06446500-0000-4000-8000-' || lpad(i::text, 12, '0'))::uuid;
    v_res := atum.drive_write_claim(v_iss, v_sub, jsonb_build_object(
      'operationKey', v_key,
      'expectedVersion', 1,
      'suffixN', null,
      'leafKeyHex', md5('leaf-' || i::text) || md5('leaf2-' || i::text),
      'folderNodeId', v_spc || '!' || v_key::text,
      'budgetBytes', 1024 * 1024 * 1024,
      'providerRemainingBytes', null
    ));
    if v_res->>'status' <> 'claimed' then
      raise exception 'expected claim #% to succeed, got %', i, v_res;
    end if;
  end loop;

  -- 65th claim gets too_many_operations, keeping its opened intent.
  v_key := '06446500-0000-4000-8000-000000000065'::uuid;
  v_res := atum.drive_write_claim(v_iss, v_sub, jsonb_build_object(
    'operationKey', v_key,
    'expectedVersion', 1,
    'suffixN', null,
    'leafKeyHex', md5('leaf-65') || md5('leaf2-65'),
    'folderNodeId', v_spc || '!' || v_key::text,
    'budgetBytes', 1024 * 1024 * 1024,
    'providerRemainingBytes', null
  ));
  if v_res->>'status' <> 'too_many_operations' then
    raise exception 'expected 65th claim too_many_operations, got %', v_res;
  end if;

  -- Settle #1 as failed(no_finish_possible, cancelled); now #65 claims cleanly!
  v_res := atum.drive_write_settle(v_iss, v_sub, jsonb_build_object(
    'operationKey', '06446500-0000-4000-8000-000000000001',
    'expectedVersion', 2,
    'outcome', 'failed',
    'ground', 'no_finish_possible',
    'reason', 'cancelled'
  ));
  if v_res->>'status' <> 'settled' then
    raise exception 'expected settle #1 to succeed, got %', v_res;
  end if;

  v_res := atum.drive_write_claim(v_iss, v_sub, jsonb_build_object(
    'operationKey', v_key,
    'expectedVersion', 1,
    'suffixN', null,
    'leafKeyHex', md5('leaf-65') || md5('leaf2-65'),
    'folderNodeId', v_spc || '!' || v_key::text,
    'budgetBytes', 1024 * 1024 * 1024,
    'providerRemainingBytes', null
  ));
  if v_res->>'status' <> 'claimed' then
    raise exception 'expected 65th claim after release to succeed, got %', v_res;
  end if;

  -- Open 128 unclaimed intents (succeeds); 129th returns too_many_intents!
  for i in 1..128 loop
    v_key := ('06441280-0000-4000-8000-' || lpad(i::text, 12, '0'))::uuid;
    v_res := atum.drive_write_open(v_iss, v_sub, jsonb_build_object(
      'operationKey', v_key,
      'fingerprintHex', md5('u-' || i::text) || md5('u2-' || i::text),
      'kind', 'folder',
      'spaceId', v_spc,
      'parentId', v_root,
      'onConflict', 'fail',
      'declaredLength', 0,
      'checksum', null,
      'templateVersion', null
    ));
    if v_res->>'status' <> 'ok' then
      raise exception 'expected unclaimed intent #% to succeed, got %', i, v_res;
    end if;
  end loop;

  v_res := atum.drive_write_open(v_iss, v_sub, jsonb_build_object(
    'operationKey', '06441280-0000-4000-8000-000000000129',
    'fingerprintHex', repeat('e', 64),
    'kind', 'folder',
    'spaceId', v_spc,
    'parentId', v_root,
    'onConflict', 'fail',
    'declaredLength', 0,
    'checksum', null,
    'templateVersion', null
  ));
  if v_res->>'status' <> 'too_many_intents' then
    raise exception 'expected 129th unclaimed intent too_many_intents, got %', v_res;
  end if;
end $cap_test$;

reset role;
select pass('§4.9: 65 opens, 64-reservation cap with recovery, and 128 unclaimed-intent cap all enforced');
set local role atum_drive_ingress;

-- ── 7. Reap (abandon / expire / seal / physical purge / S10 preserve) ───────

-- Create rows in Bob's account for reap testing + bystander preservation later.
select atum.drive_write_open(current_setting('w.issuer'), current_setting('w.sub_b'), jsonb_build_object(
  'operationKey', '0644b000-0000-4000-8000-000000000001',
  'fingerprintHex', repeat('3', 64), 'kind', 'folder',
  'spaceId', current_setting('w.space_b'), 'parentId', current_setting('w.root_b'),
  'onConflict', 'fail', 'declaredLength', 0, 'checksum', null, 'templateVersion', null
));
select atum.drive_write_open(current_setting('w.issuer'), current_setting('w.sub_b'), jsonb_build_object(
  'operationKey', '0644b000-0000-4000-8000-000000000002',
  'fingerprintHex', repeat('4', 64), 'kind', 'upload',
  'spaceId', current_setting('w.space_b'), 'parentId', current_setting('w.root_b'),
  'onConflict', 'keep_both', 'declaredLength', 1024, 'checksum', current_setting('w.sha1'), 'templateVersion', null
));
select atum.drive_write_claim(current_setting('w.issuer'), current_setting('w.sub_b'), jsonb_build_object(
  'operationKey', '0644b000-0000-4000-8000-000000000002',
  'expectedVersion', 1, 'suffixN', null, 'leafKeyHex', repeat('4', 64),
  'folderNodeId', null, 'budgetBytes', 1024 * 1024 * 1024, 'providerRemainingBytes', null
));
select atum.drive_write_advance(current_setting('w.issuer'), current_setting('w.sub_b'), jsonb_build_object(
  'operationKey', '0644b000-0000-4000-8000-000000000002',
  'expectedVersion', 2, 'step', 'session', 'transferUrl', '/data/tus-b2'
));
select atum.drive_write_advance(current_setting('w.issuer'), current_setting('w.sub_b'), jsonb_build_object(
  'operationKey', '0644b000-0000-4000-8000-000000000002',
  'expectedVersion', 3, 'step', 'bind',
  'nodeId', current_setting('w.space_b') || '!bbbb0000-0644-4000-8000-000000000002',
  'providerSessionId', 'sess-bob-keep',
  'sessionDeadlineMs', floor(extract(epoch from (clock_timestamp() + interval '24 hours')) * 1000)::bigint
));

-- Create an abandoned reserved row and an expired finalizing row on Bob to test reap.
select atum.drive_write_open(current_setting('w.issuer'), current_setting('w.sub_b'), jsonb_build_object(
  'operationKey', '0644b000-0000-4000-8000-000000000003',
  'fingerprintHex', repeat('5', 64), 'kind', 'folder',
  'spaceId', current_setting('w.space_b'), 'parentId', current_setting('w.root_b'),
  'onConflict', 'fail', 'declaredLength', 0, 'checksum', null, 'templateVersion', null
));
select atum.drive_write_claim(current_setting('w.issuer'), current_setting('w.sub_b'), jsonb_build_object(
  'operationKey', '0644b000-0000-4000-8000-000000000003',
  'expectedVersion', 1, 'suffixN', null, 'leafKeyHex', repeat('5', 64),
  'folderNodeId', current_setting('w.space_b') || '!bbbb0000-0644-4000-8000-000000000003',
  'budgetBytes', 1024 * 1024 * 1024, 'providerRemainingBytes', null
));
select atum.drive_write_open(current_setting('w.issuer'), current_setting('w.sub_b'), jsonb_build_object(
  'operationKey', '0644b000-0000-4000-8000-000000000004',
  'fingerprintHex', repeat('6', 64), 'kind', 'upload',
  'spaceId', current_setting('w.space_b'), 'parentId', current_setting('w.root_b'),
  'onConflict', 'keep_both', 'declaredLength', 2048, 'checksum', current_setting('w.sha1'), 'templateVersion', null
));
select atum.drive_write_claim(current_setting('w.issuer'), current_setting('w.sub_b'), jsonb_build_object(
  'operationKey', '0644b000-0000-4000-8000-000000000004',
  'expectedVersion', 1, 'suffixN', null, 'leafKeyHex', repeat('6', 64),
  'folderNodeId', null, 'budgetBytes', 1024 * 1024 * 1024, 'providerRemainingBytes', null
));
select atum.drive_write_advance(current_setting('w.issuer'), current_setting('w.sub_b'), jsonb_build_object(
  'operationKey', '0644b000-0000-4000-8000-000000000004',
  'expectedVersion', 2, 'step', 'session', 'transferUrl', '/data/tus-b4'
));
select atum.drive_write_advance(current_setting('w.issuer'), current_setting('w.sub_b'), jsonb_build_object(
  'operationKey', '0644b000-0000-4000-8000-000000000004',
  'expectedVersion', 3, 'step', 'bind',
  'nodeId', current_setting('w.space_b') || '!bbbb0000-0644-4000-8000-000000000004',
  'providerSessionId', 'sess-bob-fin',
  'sessionDeadlineMs', floor(extract(epoch from (clock_timestamp() + interval '24 hours')) * 1000)::bigint
));
select atum.drive_write_advance(current_setting('w.issuer'), current_setting('w.sub_b'), jsonb_build_object(
  'operationKey', '0644b000-0000-4000-8000-000000000004',
  'expectedVersion', 4, 'step', 'finalize',
  'finalizeDeadlineMs', floor(extract(epoch from (clock_timestamp() - interval '1 minute')) * 1000)::bigint
));

-- Backdate b1 (ambiguous claim still opened) and b3 (abandoned reserved).
reset role;
update atum_private.drive_write_operations
   set updated_at = clock_timestamp() - interval '20 minutes',
       created_at = clock_timestamp() - interval '20 minutes'
 where principal = :'bob'::uuid
   and operation_key in ('0644b000-0000-4000-8000-000000000001', '0644b000-0000-4000-8000-000000000003');

set local role atum_drive_ingress;
select set_config('w.reap', atum.drive_write_reap(256)::text, true);
reset role;
select is(
  jsonb_array_length(current_setting('w.reap')::jsonb->'released'),
  3,
  'reap releases abandoned intents and reservations plus expired finalizers'
);
set local role atum_drive_ingress;
reset role;
select ok(
  current_setting('w.reap')::jsonb->'released' @> jsonb_build_array(jsonb_build_object(
    'subject', current_setting('w.sub_b'), 'operationKey', '0644b000-0000-4000-8000-000000000001'))
  and atum.drive_write_read(current_setting('w.issuer'), current_setting('w.sub_b'),
    '0644b000-0000-4000-8000-000000000001'::uuid)->>'state' = 'failed',
  'reap releases an ambiguous hold after atomically invalidating the opened version'
);
set local role atum_drive_ingress;
reset role;
select is(
  atum.drive_write_read(current_setting('w.issuer'), current_setting('w.sub_b'), '0644b000-0000-4000-8000-000000000003'::uuid)->>'reason',
  'abandoned',
  'reap marks >15m reserved row as failed:abandoned'
);
set local role atum_drive_ingress;
reset role;
select is(
  atum.drive_write_read(current_setting('w.issuer'), current_setting('w.sub_b'), '0644b000-0000-4000-8000-000000000004'::uuid)->>'state',
  'unknown',
  '§4.7/§4.9: reap seals expired finalizing row as unknown (NEVER failed)'
);
set local role atum_drive_ingress;
reset role;
select is(
  (atum.drive_write_read(current_setting('w.issuer'), current_setting('w.sub_b'), '0644b000-0000-4000-8000-000000000004'::uuid)->>'sealed')::boolean,
  true,
  'reap sets sealed=true on expired finalizing row'
);
set local role atum_drive_ingress;
reset role;
select is(
  atum.drive_write_read(current_setting('w.issuer'), current_setting('w.sub_b'), '0644b000-0000-4000-8000-000000000004'::uuid)->>'providerSessionId',
  'sess-bob-fin',
  'reap preserves providerSessionId on sealed row'
);
set local role atum_drive_ingress;

-- ── 8. S10 Account Deletion + Binding Amendment E ───────────────────────────

-- Populate Alice with rows across EVERY phase (opened, reserved, dispatched, uploading,
-- finalizing, cancelling, conflict, unknown_sealed; committed & failed already present from §3-5).
select atum.drive_write_open(current_setting('w.issuer'), current_setting('w.sub_a'), jsonb_build_object(
  'operationKey', '0644a000-0000-4000-8000-000000000010',
  'fingerprintHex', md5('a10') || md5('b10'), 'kind', 'folder',
  'spaceId', current_setting('w.space_a'), 'parentId', current_setting('w.root_a'),
  'onConflict', 'fail', 'declaredLength', 0, 'checksum', null, 'templateVersion', null
));
-- reserved folder
select atum.drive_write_open(current_setting('w.issuer'), current_setting('w.sub_a'), jsonb_build_object(
  'operationKey', '0644a000-0000-4000-8000-000000000011',
  'fingerprintHex', md5('a11') || md5('b11'), 'kind', 'folder',
  'spaceId', current_setting('w.space_a'), 'parentId', current_setting('w.root_a'),
  'onConflict', 'fail', 'declaredLength', 0, 'checksum', null, 'templateVersion', null
));
select atum.drive_write_claim(current_setting('w.issuer'), current_setting('w.sub_a'), jsonb_build_object(
  'operationKey', '0644a000-0000-4000-8000-000000000011',
  'expectedVersion', 1, 'suffixN', null, 'leafKeyHex', md5('l11') || md5('k11'),
  'folderNodeId', current_setting('w.space_a') || '!aaaa0000-0644-4000-8000-000000000011',
  'budgetBytes', 1024 * 1024 * 1024, 'providerRemainingBytes', null
));
-- dispatched folder
select atum.drive_write_open(current_setting('w.issuer'), current_setting('w.sub_a'), jsonb_build_object(
  'operationKey', '0644a000-0000-4000-8000-000000000012',
  'fingerprintHex', md5('a12') || md5('b12'), 'kind', 'folder',
  'spaceId', current_setting('w.space_a'), 'parentId', current_setting('w.root_a'),
  'onConflict', 'fail', 'declaredLength', 0, 'checksum', null, 'templateVersion', null
));
select atum.drive_write_claim(current_setting('w.issuer'), current_setting('w.sub_a'), jsonb_build_object(
  'operationKey', '0644a000-0000-4000-8000-000000000012',
  'expectedVersion', 1, 'suffixN', null, 'leafKeyHex', md5('l12') || md5('k12'),
  'folderNodeId', current_setting('w.space_a') || '!aaaa0000-0644-4000-8000-000000000012',
  'budgetBytes', 1024 * 1024 * 1024, 'providerRemainingBytes', null
));
select atum.drive_write_advance(current_setting('w.issuer'), current_setting('w.sub_a'), jsonb_build_object(
  'operationKey', '0644a000-0000-4000-8000-000000000012',
  'expectedVersion', 2, 'step', 'dispatch',
  'dispatchDeadlineMs', floor(extract(epoch from (clock_timestamp() + interval '1 minute')) * 1000)::bigint
));
-- uploading upload (sess-0644-up)
select atum.drive_write_open(current_setting('w.issuer'), current_setting('w.sub_a'), jsonb_build_object(
  'operationKey', '0644a000-0000-4000-8000-000000000013',
  'fingerprintHex', md5('a13') || md5('b13'), 'kind', 'upload',
  'spaceId', current_setting('w.space_a'), 'parentId', current_setting('w.root_a'),
  'onConflict', 'keep_both', 'declaredLength', 4096, 'checksum', current_setting('w.sha1'), 'templateVersion', null
));
select atum.drive_write_claim(current_setting('w.issuer'), current_setting('w.sub_a'), jsonb_build_object(
  'operationKey', '0644a000-0000-4000-8000-000000000013',
  'expectedVersion', 1, 'suffixN', null, 'leafKeyHex', md5('l13') || md5('k13'),
  'folderNodeId', null, 'budgetBytes', 1024 * 1024 * 1024, 'providerRemainingBytes', null
));
select atum.drive_write_advance(current_setting('w.issuer'), current_setting('w.sub_a'), jsonb_build_object(
  'operationKey', '0644a000-0000-4000-8000-000000000013',
  'expectedVersion', 2, 'step', 'session', 'transferUrl', '/data/tus-a13'
));
select atum.drive_write_advance(current_setting('w.issuer'), current_setting('w.sub_a'), jsonb_build_object(
  'operationKey', '0644a000-0000-4000-8000-000000000013',
  'expectedVersion', 3, 'step', 'bind',
  'nodeId', current_setting('w.space_a') || '!aaaa0000-0644-4000-8000-000000000013',
  'providerSessionId', 'sess-0644-up',
  'sessionDeadlineMs', floor(extract(epoch from (clock_timestamp() + interval '24 hours')) * 1000)::bigint
));
-- finalizing upload (sess-0644-fin, deadline in future!)
select atum.drive_write_open(current_setting('w.issuer'), current_setting('w.sub_a'), jsonb_build_object(
  'operationKey', '0644a000-0000-4000-8000-000000000014',
  'fingerprintHex', md5('a14') || md5('b14'), 'kind', 'upload',
  'spaceId', current_setting('w.space_a'), 'parentId', current_setting('w.root_a'),
  'onConflict', 'keep_both', 'declaredLength', 4096, 'checksum', current_setting('w.sha1'), 'templateVersion', null
));
select atum.drive_write_claim(current_setting('w.issuer'), current_setting('w.sub_a'), jsonb_build_object(
  'operationKey', '0644a000-0000-4000-8000-000000000014',
  'expectedVersion', 1, 'suffixN', null, 'leafKeyHex', md5('l14') || md5('k14'),
  'folderNodeId', null, 'budgetBytes', 1024 * 1024 * 1024, 'providerRemainingBytes', null
));
select atum.drive_write_advance(current_setting('w.issuer'), current_setting('w.sub_a'), jsonb_build_object(
  'operationKey', '0644a000-0000-4000-8000-000000000014',
  'expectedVersion', 2, 'step', 'session', 'transferUrl', '/data/tus-a14'
));
select atum.drive_write_advance(current_setting('w.issuer'), current_setting('w.sub_a'), jsonb_build_object(
  'operationKey', '0644a000-0000-4000-8000-000000000014',
  'expectedVersion', 3, 'step', 'bind',
  'nodeId', current_setting('w.space_a') || '!aaaa0000-0644-4000-8000-000000000014',
  'providerSessionId', 'sess-0644-fin',
  'sessionDeadlineMs', floor(extract(epoch from (clock_timestamp() + interval '24 hours')) * 1000)::bigint
));
select atum.drive_write_advance(current_setting('w.issuer'), current_setting('w.sub_a'), jsonb_build_object(
  'operationKey', '0644a000-0000-4000-8000-000000000014',
  'expectedVersion', 4, 'step', 'finalize',
  'finalizeDeadlineMs', floor(extract(epoch from (clock_timestamp() + interval '5 minutes')) * 1000)::bigint
));
-- cancelling upload (sess-0644-can)
select atum.drive_write_open(current_setting('w.issuer'), current_setting('w.sub_a'), jsonb_build_object(
  'operationKey', '0644a000-0000-4000-8000-000000000015',
  'fingerprintHex', md5('a15') || md5('b15'), 'kind', 'upload',
  'spaceId', current_setting('w.space_a'), 'parentId', current_setting('w.root_a'),
  'onConflict', 'keep_both', 'declaredLength', 4096, 'checksum', current_setting('w.sha1'), 'templateVersion', null
));
select atum.drive_write_claim(current_setting('w.issuer'), current_setting('w.sub_a'), jsonb_build_object(
  'operationKey', '0644a000-0000-4000-8000-000000000015',
  'expectedVersion', 1, 'suffixN', null, 'leafKeyHex', md5('l15') || md5('k15'),
  'folderNodeId', null, 'budgetBytes', 1024 * 1024 * 1024, 'providerRemainingBytes', null
));
select atum.drive_write_advance(current_setting('w.issuer'), current_setting('w.sub_a'), jsonb_build_object(
  'operationKey', '0644a000-0000-4000-8000-000000000015',
  'expectedVersion', 2, 'step', 'session', 'transferUrl', '/data/tus-a15'
));
select atum.drive_write_advance(current_setting('w.issuer'), current_setting('w.sub_a'), jsonb_build_object(
  'operationKey', '0644a000-0000-4000-8000-000000000015',
  'expectedVersion', 3, 'step', 'bind',
  'nodeId', current_setting('w.space_a') || '!aaaa0000-0644-4000-8000-000000000015',
  'providerSessionId', 'sess-0644-can',
  'sessionDeadlineMs', floor(extract(epoch from (clock_timestamp() + interval '24 hours')) * 1000)::bigint
));
select atum.drive_write_advance(current_setting('w.issuer'), current_setting('w.sub_a'), jsonb_build_object(
  'operationKey', '0644a000-0000-4000-8000-000000000015',
  'expectedVersion', 4, 'step', 'cancel'
));
-- conflict + unknown_sealed
select atum.drive_write_open(current_setting('w.issuer'), current_setting('w.sub_a'), jsonb_build_object(
  'operationKey', '0644a000-0000-4000-8000-000000000016',
  'fingerprintHex', md5('a16') || md5('b16'), 'kind', 'folder',
  'spaceId', current_setting('w.space_a'), 'parentId', current_setting('w.root_a'),
  'onConflict', 'fail', 'declaredLength', 0, 'checksum', null, 'templateVersion', null
));
select atum.drive_write_settle(current_setting('w.issuer'), current_setting('w.sub_a'), jsonb_build_object(
  'operationKey', '0644a000-0000-4000-8000-000000000016',
  'expectedVersion', 1, 'outcome', 'conflict', 'ground', 'no_finish_possible', 'reason', 'name_taken'
));
select atum.drive_write_open(current_setting('w.issuer'), current_setting('w.sub_a'), jsonb_build_object(
  'operationKey', '0644a000-0000-4000-8000-000000000017',
  'fingerprintHex', md5('a17') || md5('b17'), 'kind', 'folder',
  'spaceId', current_setting('w.space_a'), 'parentId', current_setting('w.root_a'),
  'onConflict', 'fail', 'declaredLength', 0, 'checksum', null, 'templateVersion', null
));
select atum.drive_write_settle(current_setting('w.issuer'), current_setting('w.sub_a'), jsonb_build_object(
  'operationKey', '0644a000-0000-4000-8000-000000000017',
  'expectedVersion', 1, 'outcome', 'unknown_sealed', 'reason', 'missing_echo'
));

reset role;

-- Prepare Alice's S10 account deletion request and advance to drive step running.
create function pg_temp.prepare_deletion_0644(p_principal uuid, p_subject text, p_tok text) returns uuid
language plpgsql as $$
declare
  req  uuid := gen_random_uuid();
  prep jsonb;
begin
  insert into atum_private.account_deletion_requests(
    id, principal, idempotency_key, body_digest, recovery_bearer_hash,
    status_token_hash, mas_subject, completes_by, apple_code_presented
  )
  values (
    req, p_principal, gen_random_uuid()::text, repeat('1', 64), md5(req::text) || md5(p_principal::text),
    p_tok, p_subject, clock_timestamp() + interval '29 days', false
  );
  update atum.principals set state = 'deleting' where id = p_principal;
  perform atum.account_deletion_confirm_lock(req, p_tok);
  insert into atum_private.account_deletion_steps(request, system, ordinal, state)
    select req, s, o,
      case
        when s in ('turns_and_cloud', 'apps_and_agents', 'knowledge', 'storage', 'commerce', 'apple_and_google', 'matrix', 'telemetry') then 'done'
        when s = 'drive' then 'running'
        else 'pending'
      end
    from unnest(array[
      'turns_and_cloud','apps_and_agents','drive','knowledge','storage',
      'commerce','apple_and_google','matrix','telemetry','principal'
    ]) with ordinality t(s, o);
  prep := atum_private.account_deletion_operator_prepare(req, 'ops.drivewrite.0644');
  perform atum_private.account_deletion_operator_shutdown(
    req, 'ops.drivewrite.0644', prep,
    '{"drained":true,"stopped":true,"credentialsRevoked":true,"storageFenced":true,"workspaceReconciled":true}'
  );
  return req;
end $$;

select pg_temp.prepare_deletion_0644(:'alice'::uuid, current_setting('w.sub_a'), repeat('a', 64)) as alice_req \gset

-- Before Drive fence (mapping still 'active'): scope MUST fail closed!
select throws_ok(
  format('select atum_private.account_deletion_operator_drive_write_scope(%L)', :'alice_req'),
  'PT409', 'account_deletion_drive_fence_required',
  '§6: drive_write_scope is refused before the Drive fence'
);

-- Also confirm reap does NOT purge Alice's expired row while deletion is pending and session is unverified!
update atum_private.drive_write_operations
   set purge_after = clock_timestamp() - interval '1 day'
 where principal = :'alice'::uuid
   and operation_key = current_setting('w.op1')::uuid;
set local role atum_drive_ingress;
select set_config('w.reap0', atum.drive_write_reap(256)::text, true);
reset role;
select is(
  (current_setting('w.reap0')::jsonb->>'purgedCount')::integer,
  0,
  '§5.4: reap never physically purges an unverified session row while deletion is pending'
);

-- Execute Drive fence via operator external_scope ('drive') as account_deletion_runner!
set local session authorization account_deletion_runner;
select set_config('w.ext_scope', atum_private.account_deletion_operator_external_scope(:'alice_req'::uuid, 'drive')::text, true);
select set_config('w.scope_a', atum_private.account_deletion_operator_drive_write_scope(:'alice_req'::uuid)::text, true);
reset session authorization;

select is(
  current_setting('w.ext_scope')::jsonb->'drive'->>'state',
  'deleting',
  'S10 Drive fence transitions Alice mapping to deleting'
);

-- Read drive_write_scope: returns all 4 distinct sorted sessions & readyForPurge=false (active finalizer).
select is(
  current_setting('w.scope_a')::jsonb->'sessionIds',
  '["sess-0644-can","sess-0644-fin","sess-0644-op1","sess-0644-up"]'::jsonb,
  '§6: drive_write_scope returns exact sorted distinct unverified provider session IDs'
);
select is(
  current_setting('w.scope_a')::jsonb->>'replayGeneration',
  'initial',
  'initial deletion request carries replayGeneration=initial'
);
select is(
  (current_setting('w.scope_a')::jsonb->>'readyForPurge')::boolean,
  false,
  '§6: readyForPurge is false while a finalize_deadline has not elapsed'
);

-- Attest refused while finalizer deadline is active!
select throws_ok(
  format($$set local session authorization account_deletion_runner; select atum_private.account_deletion_operator_drive_write_attest(%L, jsonb_build_object(
    'schemaVersion', 1, 'purgedCount', 4, 'remainingForScope', 0, 'remainingForSpace', 0,
    'scopeDigest', repeat('0', 64)
  ))$$, :'alice_req'),
  'PT409', 'account_deletion_drive_write_finalizer_active',
  '§6: attest refuses while finalize_deadline + margin has not elapsed'
);

-- Transactional fence check: while mapping is deleting, ingress open/claim/advance/settle MUST return suspended!
set local role atum_drive_ingress;
select set_config('w.open_susp', atum.drive_write_open(current_setting('w.issuer'), current_setting('w.sub_a'), jsonb_build_object(
    'operationKey', '0644a000-0000-4000-8000-000000000099',
    'fingerprintHex', repeat('f', 64), 'kind', 'folder',
    'spaceId', current_setting('w.space_a'), 'parentId', current_setting('w.root_a'),
    'onConflict', 'fail', 'declaredLength', 0, 'checksum', null, 'templateVersion', null
  ))::text, true);
reset role;
select is(
  current_setting('w.open_susp')::jsonb->>'status',
  'suspended',
  '§6: drive_write_open refuses once Drive fence is up (mapping=deleting)'
);

-- Advance all of Alice's recorded finalize_deadlines past margin so purge is allowed.
update atum_private.drive_write_operations
   set finalize_deadline = clock_timestamp() - interval '1 minute'
 where principal = :'alice'::uuid
   and finalize_deadline is not null;

-- Unverified-row eraser refusal (§6)!
select throws_ok(
  format('select atum_private.drive_write_erase_principal(%L)', :'alice'),
  'PT409', 'account_deletion_drive_write_staging_unpurged',
  '§6: drive_write_erase_principal refuses while any provider session lacks staging_purged_at'
);

-- Compute digests for Binding Amendment E tests!
select
  atum_private.drive_write_purge_scope_digest(
    :'alice_req'::uuid, 'initial', current_setting('w.space_a'),
    array['sess-0644-can','sess-0644-fin','sess-0644-op1','sess-0644-up']
  ) as good_digest_g0,
  atum_private.drive_write_purge_scope_digest(
    gen_random_uuid(), 'initial', current_setting('w.space_a'),
    array['sess-0644-can','sess-0644-fin','sess-0644-op1','sess-0644-up']
  ) as wrong_req_digest,
  atum_private.drive_write_purge_scope_digest(
    :'alice_req'::uuid, 'initial', current_setting('w.space_b'),
    array['sess-0644-can','sess-0644-fin','sess-0644-op1','sess-0644-up']
  ) as wrong_space_digest,
  atum_private.drive_write_purge_scope_digest(
    :'alice_req'::uuid, 'initial', current_setting('w.space_a'),
    array['sess-0644-can','sess-0644-fin','sess-0644-op1','sess-OTHER']
  ) as wrong_sessions_digest
\gset

-- Binding Amendment E: equal-count wrong-request, wrong-space, wrong-sessions digests ALL rejected!
select throws_ok(
  format($$set local session authorization account_deletion_runner; select atum_private.account_deletion_operator_drive_write_attest(%L, jsonb_build_object(
    'schemaVersion', 1, 'purgedCount', 4, 'remainingForScope', 0, 'remainingForSpace', 0,
    'scopeDigest', %L
  ))$$, :'alice_req', :'wrong_req_digest'),
  'PT409', 'account_deletion_drive_write_digest_mismatch',
  'Binding Amendment E: equal-count receipt for another deletion_request_id is rejected'
);
select throws_ok(
  format($$set local session authorization account_deletion_runner; select atum_private.account_deletion_operator_drive_write_attest(%L, jsonb_build_object(
    'schemaVersion', 1, 'purgedCount', 4, 'remainingForScope', 0, 'remainingForSpace', 0,
    'scopeDigest', %L
  ))$$, :'alice_req', :'wrong_space_digest'),
  'PT409', 'account_deletion_drive_write_digest_mismatch',
  'Binding Amendment E: equal-count receipt for another space_id is rejected'
);
select throws_ok(
  format($$set local session authorization account_deletion_runner; select atum_private.account_deletion_operator_drive_write_attest(%L, jsonb_build_object(
    'schemaVersion', 1, 'purgedCount', 4, 'remainingForScope', 0, 'remainingForSpace', 0,
    'scopeDigest', %L
  ))$$, :'alice_req', :'wrong_sessions_digest'),
  'PT409', 'account_deletion_drive_write_digest_mismatch',
  'Binding Amendment E: equal-count receipt for different session_ids is rejected'
);
-- Extra keys (raw IDs/names) rejected!
select throws_ok(
  format($$set local session authorization account_deletion_runner; select atum_private.account_deletion_operator_drive_write_attest(%L, jsonb_build_object(
    'schemaVersion', 1, 'purgedCount', 4, 'remainingForScope', 0, 'remainingForSpace', 0,
    'scopeDigest', %L, 'sessionIds', '["sess-0644-up"]'::jsonb
  ))$$, :'alice_req', :'good_digest_g0'),
  '22023', 'account_deletion_drive_write_receipt_invalid',
  'Binding Amendment E: receipt containing raw sessionIds or extra keys is rejected'
);
-- Non-zero remaining count rejected!
select throws_ok(
  format($$set local session authorization account_deletion_runner; select atum_private.account_deletion_operator_drive_write_attest(%L, jsonb_build_object(
    'schemaVersion', 1, 'purgedCount', 4, 'remainingForScope', 0, 'remainingForSpace', 1,
    'scopeDigest', %L
  ))$$, :'alice_req', :'good_digest_g0'),
  'PT409', 'account_deletion_drive_write_sessions_remaining',
  '§6: non-zero remainingForSpace is rejected'
);

-- Valid scoped canonical digest attests and stamps staging_purged_at!
select throws_ok(
  format($$set local session authorization account_deletion_runner; select atum_private.account_deletion_operator_drive_write_attest(%L, jsonb_build_object(
    'schemaVersion', 1, 'purgedCount', 4, 'remainingForScope', 0, 'scopeDigest', %L
  ))$$, :'alice_req', :'good_digest_g0'),
  '22023', 'account_deletion_drive_write_receipt_invalid',
  'missing space readback cannot attest an otherwise valid digest'
);
set local session authorization account_deletion_runner;
select set_config('w.attest_g0', atum_private.account_deletion_operator_drive_write_attest(
    :'alice_req'::uuid,
    jsonb_build_object(
      'schemaVersion', 1, 'purgedCount', 4, 'remainingForScope', 0, 'remainingForSpace', 0,
      'scopeDigest', :'good_digest_g0'
    )
  )::text, true);
reset session authorization;
select is(
  current_setting('w.attest_g0')::jsonb->>'verified',
  'true',
  'Binding Amendment E: valid canonical digest attests and stamps staging_purged_at'
);

-- Binding Amendment E: Stale earlier-generation restore receipt MUST be rejected!
select gen_random_uuid() as replay_gen_2 \gset
update atum_private.account_deletion_requests
   set external_replay_pending = true,
       external_replay_generation = :'replay_gen_2'::uuid
 where id = :'alice_req'::uuid;

select throws_ok(
  format($$set local session authorization account_deletion_runner; select atum_private.account_deletion_operator_drive_write_attest(%L, jsonb_build_object(
    'schemaVersion', 1, 'purgedCount', 4, 'remainingForScope', 0, 'remainingForSpace', 0,
    'scopeDigest', %L
  ))$$, :'alice_req', :'good_digest_g0'),
  'PT409', 'account_deletion_drive_write_digest_mismatch',
  'Binding Amendment E: stale earlier-generation restore receipt is rejected'
);

-- Eraser also refuses until re-attested under replay_gen_2!
select throws_ok(
  format('select atum_private.drive_write_erase_principal(%L)', :'alice'),
  'PT409', 'account_deletion_drive_write_staging_unpurged',
  'Binding Amendment E: eraser refuses stale-generation rows until re-attested'
);

-- Re-attest under replay_gen_2 -> succeeds!
select atum_private.drive_write_purge_scope_digest(
  :'alice_req'::uuid, :'replay_gen_2', current_setting('w.space_a'),
  array['sess-0644-can','sess-0644-fin','sess-0644-op1','sess-0644-up']
) as good_digest_g2 \gset

set local session authorization account_deletion_runner;
select set_config('w.attest_g2', atum_private.account_deletion_operator_drive_write_attest(
    :'alice_req'::uuid,
    jsonb_build_object(
      'schemaVersion', 1, 'purgedCount', 4, 'remainingForScope', 0, 'remainingForSpace', 0,
      'scopeDigest', :'good_digest_g2'
    )
  )::text, true);
select set_config('w.tomb_a', atum_private.account_deletion_operator_drive_tombstone(:'alice_req'::uuid)::text, true);
reset session authorization;
select is(
  current_setting('w.attest_g2')::jsonb->>'verified',
  'true',
  're-attestation under new replay_generation succeeds'
);
select is(
  current_setting('w.tomb_a')::jsonb->>'state',
  'deleted',
  'Drive tombstone succeeds after purge attestation'
);

-- Execute full deployed account_deletion_erase_principal (with 0644 spliced hook)!
update atum_private.account_deletion_steps
   set state = 'done'
 where request = :'alice_req'::uuid and system = 'drive';
update atum_private.account_deletion_steps
   set state = 'running'
 where request = :'alice_req'::uuid and system = 'principal';

set local session authorization account_deletion_verifier;
select atum_private.account_deletion_attest_legacy(:'alice_req'::uuid, :'alice'::uuid, null, null, repeat('c', 64));
reset session authorization;

set local session authorization account_deletion_operator;
select atum_private.account_deletion_operator_legacy(:'alice_req'::uuid, 'ops.drivewrite.0644', null, null);
reset session authorization;

select lives_ok(
  format('select atum_private.account_deletion_erase_principal(%L, %L, %L)', :'alice_req', :'alice', 'ops.drivewrite.0644'),
  'S10 account_deletion_erase_principal runs deployed 0644 drive_write_erase_principal cleanly'
);

-- Every phase of Alice erased; Bob untouched; replay after erase refused!
select is(
  (select count(*)::integer from atum_private.drive_write_operations where principal = :'alice'::uuid),
  0,
  'S10: every phase of erased principal is deleted (zero rows remaining)'
);
select is(
  (select count(*)::integer from atum_private.drive_write_operations where principal = :'bob'::uuid),
  4,
  'S10: untouched second principal (Bob) rows are 100% preserved'
);

set local role atum_drive_ingress;
select set_config('w.open_after_erase', atum.drive_write_open(current_setting('w.issuer'), current_setting('w.sub_a'), jsonb_build_object(
    'operationKey', current_setting('w.op1'),
    'fingerprintHex', current_setting('w.fp1'),
    'kind', 'upload',
    'spaceId', current_setting('w.space_a'),
    'parentId', current_setting('w.root_a'),
    'onConflict', 'keep_both',
    'declaredLength', 80 * 1024 * 1024,
    'checksum', current_setting('w.sha1'),
    'templateVersion', null
  ))::text, true);
reset role;
select is(
  current_setting('w.open_after_erase')::jsonb->>'status',
  'suspended',
  'S10: replay after erase is refused (suspended)'
);

select * from finish();
rollback;
