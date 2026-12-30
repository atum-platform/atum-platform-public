begin;
create extension if not exists pgtap with schema extensions;
select plan(30);

-- ── Shape ───────────────────────────────────────────────────────────────────

select has_column('atum', 'assistants', 'slug', 'the default assistant has a sayable address');
-- Partial (`where slug is not null`), because only the default assistant carries
-- one — so `col_is_unique`, which looks for an unconditional unique index, is
-- the wrong assertion. Name the index, then prove the behaviour below.
select has_index('atum', 'assistants', 'assistants_slug_key', 'the slug is indexed for uniqueness');
select has_function('atum_private', 'default_assistant_slug', array['uuid'], 'the slug is derived, not invented per call site');
select has_trigger('atum', 'assistants', 'assistants_default_slug', 'a new default row mints its slug');
select has_trigger('atum', 'handles', 'handles_rename_default_assistant_slug', 'the slug follows a handle rename');
select ok(
  not has_function_privilege('authenticated', 'atum_private.default_assistant_slug(uuid)', 'EXECUTE'),
  'clients cannot mint assistant addresses'
);

-- ── Fixtures ────────────────────────────────────────────────────────────────

insert into auth.users(id,instance_id,aud,role,email,encrypted_password,email_confirmed_at,
  raw_app_meta_data,raw_user_meta_data,created_at,updated_at) values
('a1000000-0000-4000-8000-000000000001','00000000-0000-0000-0000-000000000000','authenticated','authenticated','lan@example.test','',now(),'{}','{}',now(),now()),
('a1000000-0000-4000-8000-000000000002','00000000-0000-0000-0000-000000000000','authenticated','authenticated','minh@example.test','',now(),'{}','{}',now(),now());

insert into atum.handles (user_id, handle, display_name, assistant_name, assistant_naming_state) values
  ('a1000000-0000-4000-8000-000000000001', 'hien-sao-4821', 'Lan', null, 'unprompted'),
  ('a1000000-0000-4000-8000-000000000002', 'minh-nguyen', 'Minh', 'Trợ lý Minh', 'done');

insert into atum.assistants (owner_user_id, identity_id, display_name, is_default, lifecycle_revision) values
  ('a1000000-0000-4000-8000-000000000001', gen_random_uuid(), 'Atum', true, 1),
  ('a1000000-0000-4000-8000-000000000002', gen_random_uuid(), 'Trợ lý Minh', true, 1);

-- ── The default assistant may be called Atum; nobody else may ───────────────

select is(
  (select display_name from atum.assistants where owner_user_id = 'a1000000-0000-4000-8000-000000000001'),
  'Atum',
  'the default row carries the product name'
);

select throws_ok(
  $$insert into atum.assistants (owner_user_id, identity_id, display_name, is_default, lifecycle_revision)
    values ('a1000000-0000-4000-8000-000000000001', gen_random_uuid(), 'Atum', false, 1)$$,
  '23514',
  null,
  'an assistant a person makes still cannot call itself Atum'
);

select throws_ok(
  $$insert into atum.assistants (owner_user_id, identity_id, display_name, is_default, lifecycle_revision)
    values ('a1000000-0000-4000-8000-000000000001', gen_random_uuid(), 'atum', false, 1)$$,
  '23514',
  null,
  'the reservation is case-insensitive'
);

select throws_ok(
  $$update atum.assistants set display_name = 'Moon'
    where owner_user_id = 'a1000000-0000-4000-8000-000000000001' and is_default$$,
  '23514',
  null,
  'the default row cannot borrow another first-party identity'
);

select lives_ok(
  $$update atum.handles set assistant_name = 'Atum'
    where user_id = 'a1000000-0000-4000-8000-000000000001'$$,
  'the mirrored handle column accepts what the default row accepts'
);

-- ── The address ─────────────────────────────────────────────────────────────

select is(
  (select slug from atum.assistants where owner_user_id = 'a1000000-0000-4000-8000-000000000001'),
  'hien-sao-4821-atum',
  'the default assistant is addressable as <handle>-atum'
);

select is(
  (select count(*)::int from atum.assistants where slug is not null and not is_default),
  0,
  'only the default assistant is addressed by slug'
);

select throws_ok(
  $$insert into atum.assistants (owner_user_id, identity_id, display_name, is_default, lifecycle_revision, slug)
    values ('a1000000-0000-4000-8000-000000000002', gen_random_uuid(), 'Borrowed', false, 1, 'hien-sao-4821-atum')$$,
  '23505',
  null,
  'no two assistants answer to one slug'
);

update atum.handles set handle = 'lan-pham' where user_id = 'a1000000-0000-4000-8000-000000000001';

select is(
  (select slug from atum.assistants where owner_user_id = 'a1000000-0000-4000-8000-000000000001'),
  'lan-pham-atum',
  'renaming the account moves the assistant address with it'
);

select throws_ok(
  $$update atum.assistants set slug = 'Not A Slug'
    where owner_user_id = 'a1000000-0000-4000-8000-000000000001' and is_default$$,
  '23514',
  null,
  'a slug keeps the handle format'
);

-- ── A chosen name is never overwritten ──────────────────────────────────────

select is(
  (select display_name from atum.assistants where owner_user_id = 'a1000000-0000-4000-8000-000000000002'),
  'Trợ lý Minh',
  'an owner who named their assistant keeps that name'
);

select is(
  (select slug from atum.assistants where owner_user_id = 'a1000000-0000-4000-8000-000000000002'),
  'minh-nguyen-atum',
  'a named default assistant is still addressable'
);

-- ── Registration ────────────────────────────────────────────────────────────

select throws_ok(
  $$select atum.desktop_register_assistant(
      'a1000000-0000-4000-8000-000000000001', gen_random_uuid(), 'Atum', '', false, 1)$$,
  '22023',
  'invalid',
  'registering a non-default assistant as Atum is refused'
);

select throws_ok(
  $$select atum.desktop_register_assistant(
      'a1000000-0000-4000-8000-000000000001', gen_random_uuid(), 'Moon', '', true, 2)$$,
  '22023',
  'invalid',
  'the default assistant still cannot take another first-party name'
);

select is(
  (select atum.desktop_assistants_projection('a1000000-0000-4000-8000-000000000001')
    -> 0 ->> 'slug'),
  'lan-pham-atum',
  'the desktop projection carries the address'
);

-- ── Naming state ────────────────────────────────────────────────────────────
--
-- The repair gave a placeholder the product name. That is not the owner
-- answering the naming question, so an account that had not been asked must
-- still be asked.

select is(
  (select assistant_naming_state from atum.handles where user_id = 'a1000000-0000-4000-8000-000000000002'),
  'done',
  'an owner who answered the naming question stays answered'
);

select lives_ok(
  $$select atum.desktop_register_assistant(
      'a1000000-0000-4000-8000-000000000001',
      (select identity_id from atum.assistants
        where owner_user_id = 'a1000000-0000-4000-8000-000000000001' and is_default),
      'Atum', '', true, 9)$$,
  'a device may register the default assistant under the product name'
);

select is(
  (select assistant_naming_state from atum.handles where user_id = 'a1000000-0000-4000-8000-000000000001'),
  'unprompted',
  'registering the placeholder name does not answer the naming question'
);

update atum.assistants set display_name = 'Cún'
  where owner_user_id = 'a1000000-0000-4000-8000-000000000001' and is_default;

select is(
  (select assistant_naming_state from atum.handles where user_id = 'a1000000-0000-4000-8000-000000000001'),
  'done',
  'a real rename still counts as the owner answering'
);

select has_function('atum', 'desktop_register_assistant',
  array['uuid', 'uuid', 'text', 'text', 'boolean', 'integer'],
  'registration keeps its signature');
select has_function('atum', 'desktop_assistants_projection', array['uuid'],
  'the projection keeps its signature');
select ok(
  has_function_privilege('service_role', 'atum.desktop_register_assistant(uuid,uuid,text,text,boolean,integer)', 'EXECUTE'),
  'the service role still registers assistants'
);
select ok(
  not has_function_privilege('authenticated', 'atum.desktop_register_assistant(uuid,uuid,text,text,boolean,integer)', 'EXECUTE'),
  'clients still cannot register assistants directly'
);
select ok(
  not has_table_privilege('authenticated', 'atum.assistants', 'UPDATE'),
  'the assistant registry stays a read projection for clients'
);

select * from finish();
rollback;
