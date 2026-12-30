\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;

select plan(12);

-- 1. Function exists & least-privilege grants enforced
select has_function('atum', 'drive_capture_owner_space', array['uuid'], 'drive_capture_owner_space(uuid) exists');
select ok(
  not has_function_privilege('public', 'atum.drive_capture_owner_space(uuid)', 'execute')
  and not has_function_privilege('anon', 'atum.drive_capture_owner_space(uuid)', 'execute')
  and not has_function_privilege('authenticated', 'atum.drive_capture_owner_space(uuid)', 'execute'),
  'public, anon, and authenticated cannot execute drive_capture_owner_space'
);
select ok(
  has_function_privilege('service_role', 'atum.drive_capture_owner_space(uuid)', 'execute')
  and has_function_privilege('atum_drive_ingress', 'atum.drive_capture_owner_space(uuid)', 'execute'),
  'service_role and atum_drive_ingress can execute drive_capture_owner_space'
);

-- 2. Null & unknown owner return null
select is(atum.drive_capture_owner_space(null), null::jsonb, 'null owner returns null');
select is(atum.drive_capture_owner_space(gen_random_uuid()), null::jsonb, 'unknown owner returns null');

-- 3. Active human principal with active personal Drive mapping resolves {userId, spaceId}
select set_config(
  'p3.owner',
  atum.matrix_resolve_principal('https://p3-capture.invalid', '01HP3000000000000000000001')->>'principal',
  true
);
insert into atum_private.drive_mappings(principal, issuer, subject, opencloud_user_id, personal_space_id, state)
values (
  current_setting('p3.owner')::uuid,
  'https://p3-capture.invalid',
  '01HP3000000000000000000001',
  'oc-user-p3-1',
  'storage-p3$space-p3-1',
  'active'
);

select is(
  atum.drive_capture_owner_space(current_setting('p3.owner')::uuid),
  jsonb_build_object('userId', 'oc-user-p3-1', 'spaceId', 'storage-p3$space-p3-1'),
  'active human owner with active mapping resolves userId and spaceId'
);

-- 4. Callable under atum_drive_ingress role
set local role atum_drive_ingress;
select set_config(
  'p3.ingress_res',
  atum.drive_capture_owner_space(current_setting('p3.owner')::uuid)::text,
  true
);
reset role;
select is(
  current_setting('p3.ingress_res')::jsonb,
  jsonb_build_object('userId', 'oc-user-p3-1', 'spaceId', 'storage-p3$space-p3-1'),
  'atum_drive_ingress role resolves active owner mapping'
);

-- 5. Suspended mapping returns null
savepoint sp_state;
update atum_private.drive_mappings set state = 'suspended' where principal = current_setting('p3.owner')::uuid;
select is(
  atum.drive_capture_owner_space(current_setting('p3.owner')::uuid),
  null::jsonb,
  'suspended drive mapping fails closed with null'
);
rollback to sp_state;

-- 6. Deleting mapping returns null
update atum_private.drive_mappings set state = 'deleting' where principal = current_setting('p3.owner')::uuid;
select is(
  atum.drive_capture_owner_space(current_setting('p3.owner')::uuid),
  null::jsonb,
  'deleting drive mapping fails closed with null'
);
rollback to sp_state;

-- 7. Suspended principal returns null
update atum.principals set state = 'suspended' where id = current_setting('p3.owner')::uuid;
select is(
  atum.drive_capture_owner_space(current_setting('p3.owner')::uuid),
  null::jsonb,
  'suspended principal fails closed with null'
);
rollback to sp_state;

-- 8. Provisioning mapping (no opencloud_user_id/personal_space_id) returns null
select set_config(
  'p3.prov',
  atum.matrix_resolve_principal('https://p3-capture.invalid', '01HP3000000000000000000002')->>'principal',
  true
);
insert into atum_private.drive_mappings(principal, issuer, subject, opencloud_user_id, personal_space_id, state)
values (
  current_setting('p3.prov')::uuid,
  'https://p3-capture.invalid',
  '01HP3000000000000000000002',
  null,
  null,
  'provisioning'
);
select is(
  atum.drive_capture_owner_space(current_setting('p3.prov')::uuid),
  null::jsonb,
  'provisioning drive mapping fails closed with null'
);

-- 9. Agent-bound subject fails closed with null
select set_config(
  'p3.agent',
  atum.matrix_assign_agent(
    current_setting('p3.owner')::uuid,
    'https://p3-capture.invalid',
    'p3-agent',
    '@p3-agent:p3-capture.invalid'
  )::text,
  true
);
select is(
  atum.drive_capture_owner_space(current_setting('p3.agent')::uuid),
  null::jsonb,
  'agent principal fails closed with null'
);

select * from finish();
rollback;
