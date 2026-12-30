\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select no_plan();

-- ── 1. Schema, RLS, empty table grants, and RPC security boundaries ──────────

select ok(
  c.relrowsecurity
  and not has_table_privilege('anon', c.oid, 'SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('authenticated', c.oid, 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE')
  and not has_table_privilege('service_role', c.oid, 'SELECT,INSERT,UPDATE,DELETE'),
  c.relname || ' has RLS enabled and empty client/service table grants'
)
from pg_class c
join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'atum_private'
  and c.relkind = 'r'
  and c.relname in ('personal_contact_books', 'personal_contacts')
order by c.relname;

select ok(
  p.prosecdef
  and p.proconfig @> array['search_path=pg_catalog, pg_temp']
  and has_function_privilege('service_role', p.oid, 'EXECUTE')
  and not has_function_privilege('anon', p.oid, 'EXECUTE')
  and not has_function_privilege('authenticated', p.oid, 'EXECUTE')
  and not has_function_privilege('atum_ratelimit_preparer', p.oid, 'EXECUTE'),
  'atum.' || p.proname || ' has pinned SECURITY DEFINER service_role-only boundary'
)
from pg_proc p
join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'atum'
  and p.proname in ('contact_list', 'contact_read', 'contact_save', 'contact_update', 'contact_remove')
order by p.proname;

select ok(
  not has_function_privilege('service_role', p.oid, 'EXECUTE')
  and not has_function_privilege('anon', p.oid, 'EXECUTE')
  and not has_function_privilege('authenticated', p.oid, 'EXECUTE'),
  'atum_private.' || p.proname || ' has empty execute grants'
)
from pg_proc p
join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'atum_private'
  and starts_with(p.proname, 'contacts_')
order by p.proname;

-- Verify 0635 preserves 0617's contiguous capture_erase_principal + guest_contacts sequence
-- and registers contacts_erase_principal right after guest_contacts.
select ok(
  position(
    'perform atum_private.capture_erase_principal(p);' || E'\n delete from atum_private.guest_contacts where owner=p;'
    in pg_get_functiondef('atum_private.account_deletion_erase_principal(uuid,uuid,text)'::regprocedure)
  ) > 0,
  '0635 preserves 0617 contiguous capture_erase_principal + guest_contacts sequence'
);
select ok(
  position(
    'delete from atum_private.guest_contacts where owner=p;' || E'\n perform atum_private.contacts_erase_principal(p);'
    in pg_get_functiondef('atum_private.account_deletion_erase_principal(uuid,uuid,text)'::regprocedure)
  ) > 0,
  '0635 registers contacts_erase_principal right after guest_contacts marker'
);

-- ── 2. Synthetic principals (A, B, C, D, E, suspended, agent) ────────────────

select set_config('c.issuer', 'https://auth.atumplatform.com/', true);
select
  (atum.matrix_resolve_principal(current_setting('c.issuer'), 'UserA0635')->>'principal') as owner_a,
  (atum.matrix_resolve_principal(current_setting('c.issuer'), 'UserB0635')->>'principal') as user_b,
  (atum.matrix_resolve_principal(current_setting('c.issuer'), 'UserC0635')->>'principal') as owner_c,
  (atum.matrix_resolve_principal(current_setting('c.issuer'), 'UserD0635')->>'principal') as user_d,
  (atum.matrix_resolve_principal(current_setting('c.issuer'), 'UserE0635')->>'principal') as owner_e,
  (atum.matrix_resolve_principal(current_setting('c.issuer'), 'UserSusp0635')->>'principal') as user_susp
\gset

select atum.matrix_human_user_record(:'owner_a', current_setting('c.issuer'), 'UserA0635', '@usera0635:atumplatform.com');
select atum.matrix_human_user_record(:'user_b', current_setting('c.issuer'), 'UserB0635', '@userb0635:atumplatform.com');
select atum.matrix_human_user_record(:'owner_c', current_setting('c.issuer'), 'UserC0635', '@userc0635:atumplatform.com');
select atum.matrix_human_user_record(:'user_d', current_setting('c.issuer'), 'UserD0635', '@userd0635:atumplatform.com');
select atum.matrix_human_user_record(:'owner_e', current_setting('c.issuer'), 'UserE0635', '@usere0635:atumplatform.com');
select atum.matrix_human_user_record(:'user_susp', current_setting('c.issuer'), 'UserSusp0635', '@usersusp0635:atumplatform.com');
select atum.matrix_assign_agent(:'owner_a', current_setting('c.issuer'), 'AgentA0635', '@agent-06350000000000000001:atumplatform.com') as agent_a \gset
update atum.principals set state = 'suspended' where id = :'user_susp';

-- ── 3. Fresh book, save, read, list, sanitization, edit, trigger guard ───────

select is(
  atum.contact_list(:'owner_a'),
  '{"outcome":"ok","bookRevision":0,"contacts":[]}'::jsonb,
  'fresh owner book starts at revision 0 with an empty array'
);

-- Save with canonical NFC Vietnamese, single-spaced relationship, and multiline note.
select atum.contact_save(
  :'owner_a', 0, '@userb0635:atumplatform.com',
  U&'B\00ECnh Nguy\1EC5n',
  'close friend',
  E'Met in Hanoi\nCoffee at 9',
  'desktop'
) as saved_b \gset

select is(:'saved_b'::jsonb->>'outcome', 'ok', 'save succeeds at expectedBookRevision 0');
select is((:'saved_b'::jsonb->>'bookRevision')::bigint, 1::bigint, 'first save advances bookRevision to 1');
select is(:'saved_b'::jsonb#>>'{contact,alias}', U&'B\00ECnh Nguy\1EC5n', 'save stores canonical NFC alias verbatim');
select is(:'saved_b'::jsonb#>>'{contact,relationship}', 'close friend', 'save stores canonical relationship verbatim');
select is(:'saved_b'::jsonb#>>'{contact,note}', E'Met in Hanoi\nCoffee at 9', 'save preserves LF in canonical note');
select is(:'saved_b'::jsonb#>>'{contact,subject,matrixUser}', '@userb0635:atumplatform.com', 'subject carries matrixUser');
select is(:'saved_b'::jsonb#>>'{contact,subject,state}', 'active', 'active subject reports state=active');
select is((:'saved_b'::jsonb#>>'{contact,revision}')::bigint, 1::bigint, 'initial contact revision is 1');
select ok(
  not (:'saved_b'::jsonb->'contact' ?| array['principal','principalId','owner','subjectPrincipal','handle','displayName','updatedVia']),
  'wire contact object exposes no principal UUID, handle, displayName, or updatedVia'
);
select (:'saved_b'::jsonb#>>'{contact,contactId}') as contact_b_id \gset

select is(
  atum.contact_read(:'owner_a', :'contact_b_id')#>>'{contact,contactId}',
  :'contact_b_id',
  'contact_read returns the saved contact'
);
select is(
  jsonb_array_length(atum.contact_list(:'owner_a')->'contacts'),
  1,
  'contact_list returns the saved contact'
);

-- Duplicate save at current bookRevision returns typed conflict with scope=contact and current.
select atum.contact_save(:'owner_a', 1, '@userb0635:atumplatform.com', 'Dup', null, null, 'ios') as dup_b \gset
select is(:'dup_b'::jsonb->>'outcome', 'conflict', 'duplicate subject at current bookRevision returns conflict');
select is(:'dup_b'::jsonb->>'scope', 'contact', 'duplicate subject conflict uses scope=contact');
select is(:'dup_b'::jsonb#>>'{current,contactId}', :'contact_b_id', 'duplicate subject conflict carries current contact');
select is((:'dup_b'::jsonb->>'bookRevision')::bigint, 1::bigint, 'duplicate subject conflict preserves bookRevision');

-- Edit partial fields & explicit null clear; monotonic contact & book revisions.
select atum.contact_update(
  :'owner_a', :'contact_b_id', 1,
  '{"relationship":"mentor","note":null}'::jsonb,
  'ios'
) as edited_b \gset
select is(:'edited_b'::jsonb->>'outcome', 'ok', 'edit succeeds with matching expectedRevision');
select is((:'edited_b'::jsonb->>'bookRevision')::bigint, 2::bigint, 'edit advances bookRevision to 2');
select is((:'edited_b'::jsonb#>>'{contact,revision}')::bigint, 2::bigint, 'edit advances contact revision to 2');
select is(:'edited_b'::jsonb#>>'{contact,alias}', U&'B\00ECnh Nguy\1EC5n', 'omitted alias stays unchanged on edit');
select is(:'edited_b'::jsonb#>>'{contact,relationship}', 'mentor', 'edited relationship updates');
select ok(:'edited_b'::jsonb#>'{contact,note}' = 'null'::jsonb, 'explicit null clears note');

-- Stale edit returns typed conflict with current (not PT409 exception).
select atum.contact_update(:'owner_a', :'contact_b_id', 1, '{"alias":"Stale"}'::jsonb, 'desktop') as stale_edit \gset
select is(:'stale_edit'::jsonb->>'outcome', 'conflict', 'stale edit returns typed conflict');
select is(:'stale_edit'::jsonb->>'scope', 'contact', 'stale edit conflict uses scope=contact');
select is((:'stale_edit'::jsonb#>>'{current,revision}')::bigint, 2::bigint, 'stale edit conflict carries current revision 2');
select is(:'stale_edit'::jsonb#>>'{current,relationship}', 'mentor', 'stale edit conflict carries current fields');

-- Stale remove returns typed conflict with current.
select atum.contact_remove(:'owner_a', :'contact_b_id', 1) as stale_remove \gset
select is(:'stale_remove'::jsonb->>'outcome', 'conflict', 'stale remove returns typed conflict');
select is(:'stale_remove'::jsonb->>'scope', 'contact', 'stale remove conflict uses scope=contact');
select is((:'stale_remove'::jsonb#>>'{current,revision}')::bigint, 2::bigint, 'stale remove conflict carries current contact');

-- BEFORE UPDATE trigger guards immutable server-owned columns and forces revision = old + 1.
select throws_ok(
  format('update atum_private.personal_contacts set owner = %L where id = %L', :'owner_c', :'contact_b_id'),
  '22023', 'matrix_invalid', 'before update trigger rejects owner mutation'
);
select throws_ok(
  format('update atum_private.personal_contacts set subject = %L where id = %L', :'user_d', :'contact_b_id'),
  '22023', 'matrix_invalid', 'before update trigger rejects subject mutation'
);
select throws_ok(
  format('update atum_private.personal_contacts set created_at = clock_timestamp() - interval ''1 day'' where id = %L', :'contact_b_id'),
  '22023', 'matrix_invalid', 'before update trigger rejects created_at mutation'
);
savepoint trigger_rev_check;
update atum_private.personal_contacts set revision = 999, alias = 'ForceRev' where id = :'contact_b_id';
select is(
  (select revision from atum_private.personal_contacts where id = :'contact_b_id'),
  3::bigint,
  'before update trigger forces revision = old.revision + 1 even if caller supplies 999'
);
rollback to savepoint trigger_rev_check;

-- ── 4. Cross-owner isolation ─────────────────────────────────────────────────

select is(atum.contact_read(:'owner_c', :'contact_b_id'), '{"outcome":"not_found"}'::jsonb, 'other owner cannot read contact');
select is(
  atum.contact_update(:'owner_c', :'contact_b_id', 2, '{"alias":"Hijack"}'::jsonb, 'desktop'),
  '{"outcome":"not_found"}'::jsonb,
  'other owner cannot edit contact'
);
select is(atum.contact_remove(:'owner_c', :'contact_b_id', 2), '{"outcome":"not_found"}'::jsonb, 'other owner cannot remove contact');

-- ── 5. Hard delete & re-save allocates new contactId at revision 1 ──────────

select atum.contact_remove(:'owner_a', :'contact_b_id', 2) as removed_b \gset
select is(:'removed_b'::jsonb->>'outcome', 'ok', 'remove succeeds at revision 2');
select is((:'removed_b'::jsonb->>'bookRevision')::bigint, 3::bigint, 'remove advances bookRevision to 3');
select is(:'removed_b'::jsonb->>'contactId', :'contact_b_id', 'remove returns deleted contactId');
select is((:'removed_b'::jsonb->>'removed')::boolean, true, 'remove returns removed=true');
select is(atum.contact_read(:'owner_a', :'contact_b_id'), '{"outcome":"not_found"}'::jsonb, 'hard delete removes row completely');
select is(atum.contact_remove(:'owner_a', :'contact_b_id', 2), '{"outcome":"not_found"}'::jsonb, 'repeated remove returns not_found');

select atum.contact_save(:'owner_a', 3, '@userb0635:atumplatform.com', 'Binh Again', null, null, 'desktop') as resaved_b \gset
select is(:'resaved_b'::jsonb->>'outcome', 'ok', 're-saving removed subject succeeds');
select isnt(:'resaved_b'::jsonb#>>'{contact,contactId}', :'contact_b_id', 're-save allocates a new contactId');
select is((:'resaved_b'::jsonb#>>'{contact,revision}')::bigint, 1::bigint, 're-saved contact starts at revision 1');
select (:'resaved_b'::jsonb#>>'{contact,contactId}') as contact_b2_id \gset
select is(atum.contact_update(:'owner_a', :'contact_b_id', 2, '{"alias":"OldId"}'::jsonb, 'desktop'),
  '{"outcome":"not_found"}'::jsonb, 'stale request against old contactId returns not_found');

-- ── 6. Save retries: BOTH R2 Blocker 4 interleavings + first-attempt retry ──

-- Interleaving 1: Desktop saves D at book N (4 -> 5), response lost; Mobile removes D (5 -> 6);
-- Desktop repeats the save with N=4 -> 409 scope=book, current=null, zero row created.
select atum.contact_save(:'owner_a', 4, '@userd0635:atumplatform.com', 'Dinh', 'peer', null, 'desktop') as int1_save \gset
select is((:'int1_save'::jsonb->>'bookRevision')::bigint, 5::bigint, 'interleaving 1: initial save commits at book 5');
select atum.contact_remove(:'owner_a', (:'int1_save'::jsonb#>>'{contact,contactId}')::uuid, 1) as int1_del \gset
select is((:'int1_del'::jsonb->>'bookRevision')::bigint, 6::bigint, 'interleaving 1: mobile removal commits at book 6');
select atum.contact_save(:'owner_a', 4, '@userd0635:atumplatform.com', 'Dinh', 'peer', null, 'desktop') as int1_retry \gset
select is(:'int1_retry'::jsonb->>'outcome', 'conflict', 'interleaving 1: retry returns conflict');
select is(:'int1_retry'::jsonb->>'scope', 'book', 'interleaving 1: retry returns scope=book');
select ok(:'int1_retry'::jsonb->'current' = 'null'::jsonb, 'interleaving 1: retry returns current=null');
select is((:'int1_retry'::jsonb->>'bookRevision')::bigint, 6::bigint, 'interleaving 1: retry returns current bookRevision 6');
select is(
  (select count(*) from atum_private.personal_contacts where owner = :'owner_a' and subject = :'user_d'),
  0::bigint,
  'interleaving 1: retry creates no resurrected row'
);

-- Interleaving 2: Desktop saves D at book N (6 -> 7), response lost; Mobile edits note (7 -> 8);
-- Desktop repeats save with N=6 -> 409 scope=book, current=Mobile edited contact, edit intact.
select atum.contact_save(:'owner_a', 6, '@userd0635:atumplatform.com', 'Dinh', 'peer', 'initial', 'desktop') as int2_save \gset
select atum.contact_update(
  :'owner_a', (:'int2_save'::jsonb#>>'{contact,contactId}')::uuid, 1,
  '{"note":"Mobile edit wins"}'::jsonb, 'ios'
) as int2_edit \gset
select atum.contact_save(:'owner_a', 6, '@userd0635:atumplatform.com', 'Dinh', 'peer', 'initial', 'desktop') as int2_retry \gset
select is(:'int2_retry'::jsonb->>'outcome', 'conflict', 'interleaving 2: retry returns conflict');
select is(:'int2_retry'::jsonb->>'scope', 'book', 'interleaving 2: retry returns scope=book');
select is(:'int2_retry'::jsonb#>>'{current,note}', 'Mobile edit wins', 'interleaving 2: current carries Mobile edited note');
select is((:'int2_retry'::jsonb#>>'{current,revision}')::bigint, 2::bigint, 'interleaving 2: current carries revision 2');
select is((:'int2_retry'::jsonb->>'bookRevision')::bigint, 8::bigint, 'interleaving 2: bookRevision is 8');

-- First-attempt unrelated book conflict: another device saves user_e (8 -> 9);
-- Desktop tries to save owner_c at stale book 8 -> 409 book current=null bookRevision=9; re-issues once with 9 -> succeeds.
select atum.contact_save(:'owner_a', 8, '@usere0635:atumplatform.com', 'Em', null, null, 'ios') as other_dev_save \gset
select atum.contact_save(:'owner_a', 8, '@userc0635:atumplatform.com', 'Chi', null, null, 'desktop') as first_conflict \gset
select is(:'first_conflict'::jsonb->>'outcome', 'conflict', 'first-attempt unrelated move returns conflict');
select is(:'first_conflict'::jsonb->>'scope', 'book', 'first-attempt unrelated move uses scope=book');
select ok(:'first_conflict'::jsonb->'current' = 'null'::jsonb, 'first-attempt unrelated move returns current=null');
select is((:'first_conflict'::jsonb->>'bookRevision')::bigint, 9::bigint, 'first-attempt unrelated move reports bookRevision 9');
select atum.contact_save(:'owner_a', 9, '@userc0635:atumplatform.com', 'Chi', null, null, 'desktop') as reissue_ok \gset
select is(:'reissue_ok'::jsonb->>'outcome', 'ok', 're-issuing once with returned bookRevision 9 succeeds');

-- ── 7. Uniform subject_unavailable refusal & owner state fence ───────────────

select is(atum.contact_save(:'owner_a', 10, '@usera0635:atumplatform.com', 'Self', null, null, 'desktop'),
  '{"outcome":"subject_unavailable"}'::jsonb, 'self MXID returns uniform subject_unavailable');
select is(atum.contact_save(:'owner_a', 10, '@agent-06350000000000000001:atumplatform.com', 'Bot', null, null, 'desktop'),
  '{"outcome":"subject_unavailable"}'::jsonb, 'agent MXID returns uniform subject_unavailable');
select is(atum.contact_save(:'owner_a', 10, '@usersusp0635:atumplatform.com', 'Susp', null, null, 'desktop'),
  '{"outcome":"subject_unavailable"}'::jsonb, 'suspended human MXID returns uniform subject_unavailable');
select is(atum.contact_save(:'owner_a', 10, '@nobody0635:atumplatform.com', 'Ghost', null, null, 'desktop'),
  '{"outcome":"subject_unavailable"}'::jsonb, 'unknown MXID returns uniform subject_unavailable');

-- Owner who is suspended or an agent raises 42501 on every RPC.
select throws_ok(format('select atum.contact_list(%L)', :'user_susp'), '42501', 'matrix_denied', 'suspended owner denied on list');
select throws_ok(format('select atum.contact_list(%L)', :'agent_a'), '42501', 'matrix_denied', 'agent principal denied on list');
select throws_ok(format('select atum.contact_save(%L,0,%L,null,null,null,%L)', :'user_susp', '@userb0635:atumplatform.com', 'desktop'),
  '42501', 'matrix_denied', 'suspended owner denied on save');

-- Unavailable subject (suspended after save): still readable (state=unavailable), editable, removable.
savepoint unavailable_subject_check;
update atum.principals set state = 'suspended' where id = :'user_d';
select is(
  atum.contact_read(:'owner_a', (:'int2_save'::jsonb#>>'{contact,contactId}')::uuid)#>>'{contact,subject,state}',
  'unavailable',
  'suspended subject renders state=unavailable on read'
);
select is(
  atum.contact_update(
    :'owner_a', (:'int2_save'::jsonb#>>'{contact,contactId}')::uuid, 2,
    '{"alias":"Dinh (offline)"}'::jsonb, 'desktop'
  )#>>'{contact,subject,state}',
  'unavailable',
  'owner can still edit a contact whose subject is unavailable'
);
select is(
  atum.contact_remove(:'owner_a', (:'int2_save'::jsonb#>>'{contact,contactId}')::uuid, 3)->>'outcome',
  'ok',
  'owner can still remove a contact whose subject is unavailable'
);
rollback to savepoint unavailable_subject_check;

-- ── 8. Malformed input & canonical text validation (22023) ───────────────────

-- 61 emojis (61 Unicode scalar values <= 120) is accepted, aligning 1:1 with spec/contacts/v1 & Zod.
savepoint emoji_61_check;
select is(
  atum.contact_update(
    :'owner_a', :'contact_b2_id', 1,
    jsonb_build_object('alias', repeat(U&'\+01F600', 61)),
    'desktop'
  )->>'outcome',
  'ok',
  '61-emoji alias (61 code points <= 120) is accepted 1:1 with contract pack & Zod'
);
rollback to savepoint emoji_61_check;

select throws_ok(format('select atum.contact_save(%L,10,%L,%L,null,null,%L)', :'owner_a', '@userb0635:atumplatform.com', '   ', 'desktop'),
  '22023', 'matrix_invalid', 'whitespace-only alias rejected');
select throws_ok(format('select atum.contact_save(%L,10,%L,%L,null,null,%L)', :'owner_a', '@userb0635:atumplatform.com', U&' B\00ECnh ', 'desktop'),
  '22023', 'matrix_invalid', 'untrimmed alias rejected');
select throws_ok(format('select atum.contact_save(%L,10,%L,%L,null,null,%L)', :'owner_a', '@userb0635:atumplatform.com', U&'Bi\0300nh', 'desktop'),
  '22023', 'matrix_invalid', 'decomposed NFD alias rejected');
select throws_ok(format('select atum.contact_save(%L,10,%L,%L,null,null,%L)', :'owner_a', '@userb0635:atumplatform.com', E'Line\nBreak', 'desktop'),
  '22023', 'matrix_invalid', 'newline in alias rejected');
select throws_ok(format('select atum.contact_save(%L,10,%L,null,%L,null,%L)', :'owner_a', '@userb0635:atumplatform.com', U&'Bi\202Edi', 'desktop'),
  '22023', 'matrix_invalid', 'bidi override in relationship rejected');
select throws_ok(format('select atum.contact_save(%L,10,%L,%L,null,null,%L)', :'owner_a', '@userb0635:atumplatform.com', repeat(U&'\+01F600', 121), 'desktop'),
  '22023', 'matrix_invalid', '121-emoji alias (121 code points > 120) rejected');
select throws_ok(format('select atum.contact_update(%L,%L,1,%L,%L)', :'owner_a', :'contact_b2_id', '{}', 'desktop'),
  '22023', 'matrix_invalid', 'empty patch rejected');
select throws_ok(format('select atum.contact_update(%L,%L,1,%L,%L)', :'owner_a', :'contact_b2_id', '{"unknown":"x"}', 'desktop'),
  '22023', 'matrix_invalid', 'unknown patch key rejected');
select throws_ok(format('select atum.contact_save(%L,10,%L,null,null,null,%L)', :'owner_a', '@userb0635:atumplatform.com', 'web'),
  '22023', 'matrix_invalid', 'non-desktop/ios transport rejected');

-- ── 9. Cap at 500 contacts (dedicated error code limit_reached) ──────────────

savepoint cap_500_test;
select set_config('cap.owner', :'owner_e', true);
do $$
declare
  v_owner uuid := current_setting('cap.owner')::uuid;
  v_sub uuid;
  i integer;
begin
  insert into atum_private.personal_contact_books(owner, revision)
  values (v_owner, 500) on conflict (owner) do update set revision = 500;
  for i in 1..500 loop
    insert into atum.principals(kind, state) values ('human', 'active') returning id into v_sub;
    insert into atum_private.personal_contacts(owner, subject, alias, updated_via)
    values (v_owner, v_sub, 'Peer ' || i::text, 'desktop');
  end loop;
end $$;
select atum.contact_save(:'owner_e', 500, '@userb0635:atumplatform.com', 'Overflow', null, null, 'desktop') as cap_res \gset
select is(:'cap_res'::jsonb->>'outcome', 'limit_reached', '501st contact returns limit_reached');
select is((:'cap_res'::jsonb->>'limit')::int, 500, 'limit_reached reports limit=500');
select is((:'cap_res'::jsonb->>'bookRevision')::bigint, 500::bigint, 'limit_reached preserves bookRevision 500');
select is((select count(*) from atum_private.personal_contacts where owner = :'owner_e'), 500::bigint, 'cap leaves row count at 500');
rollback to savepoint cap_500_test;

-- ── 10. Rate limit enforcement (60 creates/hr, 120 writes/hr) ────────────────

savepoint rl_test;
select count(*) from (
  select atum.check_rate_limit('contacts:' || :'owner_e' || ':create', 60, 3600)
  from generate_series(1, 60)
) s;
select throws_ok(
  format('select atum.contact_save(%L,0,%L,%L,null,null,%L)', :'owner_e', '@userb0635:atumplatform.com', 'Throttled', 'desktop'),
  'PT429', 'contacts_rate_limited', '61st create in window raises PT429'
);
rollback to savepoint rl_test;

savepoint rl_write_test;
select count(*) from (
  select atum.check_rate_limit('contacts:' || :'owner_a' || ':write', 120, 3600)
  from generate_series(1, 120)
) s;
select throws_ok(
  format('select atum.contact_update(%L,%L,1,%L,%L)', :'owner_a', :'contact_b2_id', '{"alias":"Throttled"}', 'desktop'),
  'PT429', 'contacts_rate_limited', '121st write in window raises PT429'
);
rollback to savepoint rl_write_test;

-- ── 11. Real S10 bidirectional erasure with surviving third owner C ──────────

-- Setup:
--   owner_c saves user_b (book 0 -> 1) and user_d (book 1 -> 2)
--   user_b saves user_d (book 0 -> 1) and has rate-limit buckets
--   owner_e saves user_d (book 0 -> 1, does NOT save user_b)
select atum.contact_save(:'owner_c', 0, '@userb0635:atumplatform.com', 'Binh from C', 'teammate', null, 'desktop');
select atum.contact_save(:'owner_c', 1, '@userd0635:atumplatform.com', 'Dinh from C', 'friend', null, 'desktop');
select atum.contact_save(:'user_b', 0, '@userd0635:atumplatform.com', 'Dinh from B', 'neighbor', null, 'ios');
select atum.contact_save(:'owner_e', 0, '@userd0635:atumplatform.com', 'Dinh from E', 'colleague', null, 'desktop');

select is((atum.contact_list(:'owner_c')->>'bookRevision')::bigint, 2::bigint, 'owner_c starts at bookRevision 2 before erasing B');
select is((atum.contact_list(:'owner_e')->>'bookRevision')::bigint, 1::bigint, 'owner_e starts at bookRevision 1 before erasing B');
select ok(
  exists(select 1 from atum.rate_limits where bucket like 'contacts:' || :'user_b' || ':%'),
  'user_b has contacts rate-limit buckets before erasure'
);

-- Real 0573 S10 erasure preparation & execution for user_b.
create function pg_temp.prepare_erasure_0635(p_id uuid, p_subject text, p_token text) returns uuid
language plpgsql as $$
declare req uuid := gen_random_uuid(); prep jsonb;
begin
  insert into atum_private.account_deletion_requests(
    id, principal, idempotency_key, body_digest, recovery_bearer_hash,
    status_token_hash, mas_subject, completes_by, apple_code_presented
  )
  values (
    req, p_id, gen_random_uuid()::text, repeat('1', 64), md5(req::text) || md5(p_id::text),
    p_token, p_subject, clock_timestamp() + interval '29 days', false
  );
  update atum.principals set state = 'deleting' where id = p_id;
  perform atum.account_deletion_confirm_lock(req, p_token);
  insert into atum_private.account_deletion_steps(request, system, ordinal, state)
    select req, s, o, case when s = 'principal' then 'running' else 'done' end
    from unnest(array[
      'turns_and_cloud','apps_and_agents','drive','knowledge','storage',
      'commerce','apple_and_google','matrix','telemetry','principal'
    ]) with ordinality t(s, o);
  prep := atum_private.account_deletion_operator_prepare(req, 'ops.contacts.test');
  perform atum_private.account_deletion_operator_shutdown(
    req, 'ops.contacts.test', prep,
    '{"drained":true,"stopped":true,"credentialsRevoked":true,"storageFenced":true,"workspaceReconciled":true}'
  );
  return req;
end $$;

select pg_temp.prepare_erasure_0635(:'user_b', 'UserB0635', repeat('7', 64)) as b_erase_req \gset

-- While user_b is deleting (pre-S10), saving user_b is refused and owner_c sees state=unavailable.
select is(
  atum.contact_save(:'owner_e', 1, '@userb0635:atumplatform.com', 'LateSave', null, null, 'desktop'),
  '{"outcome":"subject_unavailable"}'::jsonb,
  'deleting subject cannot be newly saved'
);
select is(
  (select elem#>>'{subject,state}' from jsonb_array_elements(atum.contact_list(:'owner_c')->'contacts') elem
   where elem#>>'{subject,matrixUser}' = '@userb0635:atumplatform.com'),
  'unavailable',
  'deleting subject shows state=unavailable before S10 completes'
);
select throws_ok(format('select atum.contact_list(%L)', :'user_b'), '42501', 'matrix_denied', 'deleting owner denied on list');

set local session authorization account_deletion_verifier;
select atum_private.account_deletion_attest_legacy(:'b_erase_req', :'user_b', null, null, repeat('c', 64));
reset session authorization;
set local session authorization account_deletion_operator;
select atum_private.account_deletion_operator_legacy(:'b_erase_req', 'ops.contacts.test', null, null);
reset session authorization;

select lives_ok(
  format('select atum_private.account_deletion_erase_principal(%L,%L,%L)', :'b_erase_req', :'user_b', 'ops.contacts.test'),
  'S10 account_deletion_erase_principal runs deployed 0635 contacts_erase_principal hook cleanly'
);

-- Verify bidirectional erasure effects:
select is((select count(*) from atum_private.personal_contacts where owner = :'user_b'), 0::bigint, 'erased user_b own contacts removed');
select is((select count(*) from atum_private.personal_contacts where subject = :'user_b'), 0::bigint, 'all contacts naming user_b as subject removed (owner_a and owner_c)');
select is((select count(*) from atum_private.personal_contact_books where owner = :'user_b'), 0::bigint, 'erased user_b book row removed');
select is((select count(*) from atum.rate_limits where bucket like 'contacts:' || :'user_b' || ':%'), 0::bigint, 'erased user_b contacts rate-limit buckets removed');

-- Surviving owner_c: contact about B gone, bookRevision bumped 2 -> 3, contact about D intact!
select is((atum.contact_list(:'owner_c')->>'bookRevision')::bigint, 3::bigint, 'surviving owner_c bookRevision bumped 2 -> 3 by S10 erasure');
select is(jsonb_array_length(atum.contact_list(:'owner_c')->'contacts'), 1, 'surviving owner_c retains its other contact (D)');
select is(atum.contact_list(:'owner_c')#>>'{contacts,0,subject,matrixUser}', '@userd0635:atumplatform.com', 'surviving owner_c remaining contact is D');
select ok(exists(select 1 from atum.rate_limits where bucket like 'contacts:' || :'owner_c' || ':%'), 'surviving owner_c rate-limit buckets preserved');

-- Unrelated owner_e (never held a contact about B): bookRevision untouched at 1!
select is((atum.contact_list(:'owner_e')->>'bookRevision')::bigint, 1::bigint, 'unrelated owner_e bookRevision untouched by B erasure');

-- ── 12. Sol R1 P1 #1 regression: erasure never recreates a deleted owner's book ─

-- Mutual contacts: owner_a has contact about user_d (already saved) and user_d saves owner_a.
select atum.contact_save(:'user_d', 0, '@usera0635:atumplatform.com', 'OwnerA', null, null, 'desktop');
-- Simulate concurrent erasure of owner_a having already deleted owner_a's book before erase(user_d) finishes:
delete from atum_private.personal_contact_books where owner = :'owner_a';
select atum_private.contacts_erase_principal(:'user_d');
select is(
  (select count(*) from atum_private.personal_contact_books where owner in (:'owner_a', :'user_d')),
  0::bigint,
  'Sol R1 P1 #1: contacts_erase_principal never recreates an already-deleted owner book'
);
select is(
  (select count(*) from atum_private.personal_contacts where (owner = :'owner_a' and subject = :'user_d') or owner = :'user_d' or subject = :'user_d'),
  0::bigint,
  'Sol R1 P1 #1: all mutual and subject contacts for erased user_d removed'
);
select is(
  (atum.contact_list(:'owner_c')->>'bookRevision')::bigint,
  4::bigint,
  'Sol R1 P1 #1: surviving third owner_c bookRevision still advances 3 -> 4 when D is erased'
);

select * from finish();
rollback;
