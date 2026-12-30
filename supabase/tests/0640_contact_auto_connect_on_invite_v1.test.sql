-- Wave W1 (Migration 0640 / Track 1A): Contact Auto-Connect on Invitation Acceptance.
-- Covers plan §4.1–§4.5, §10.3, §11 (C-1, C-2, C-4, C-7, C-8, C-9, C-10, C-14, C-15),
-- server-owned origin guard, quota exemption, v1 wire invariance, and least-privilege ACLs.
-- Multi-session races (C-5, C-6, C-13) and down/re-up/data-drop (C-11, C-12) are verified
-- on real PostgreSQL 17.11 alongside this suite.
\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select no_plan();

-- ── 1. Schema, RLS, SECURITY DEFINER, search_path & least-privilege ACLs ────

select ok(
  c.relrowsecurity
  and not has_table_privilege('public', c.oid, 'SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('anon', c.oid, 'SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('authenticated', c.oid, 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE')
  and not has_table_privilege('service_role', c.oid, 'SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('atum_ratelimit_preparer', c.oid, 'SELECT,INSERT,UPDATE,DELETE'),
  c.relname || ' has RLS enabled and empty non-owner table grants'
)
from pg_class c
join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'atum_private'
  and c.relkind = 'r'
  and c.relname in ('personal_contact_books', 'personal_contacts', 'personal_contact_removals')
order by c.relname;

select ok(
  p.prosecdef
  and p.proconfig @> array['search_path=pg_catalog, pg_temp']
  and has_function_privilege('service_role', p.oid, 'EXECUTE')
  and not has_function_privilege('public', p.oid, 'EXECUTE')
  and not has_function_privilege('anon', p.oid, 'EXECUTE')
  and not has_function_privilege('authenticated', p.oid, 'EXECUTE')
  and not has_function_privilege('atum_ratelimit_preparer', p.oid, 'EXECUTE')
  and not has_function_privilege('ledger_service', p.oid, 'EXECUTE')
  and not has_function_privilege('atum_drive_ingress', p.oid, 'EXECUTE'),
  'atum.' || p.proname || ' has pinned SECURITY DEFINER service_role-only boundary'
)
from pg_proc p
join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'atum'
  and p.proname in ('contact_invitation_peek', 'contact_invitation_accept_connect', 'contact_keep')
order by p.proname;

select is(
  (select provolatile::text from pg_proc where oid = 'atum.contact_invitation_peek(uuid,text)'::regprocedure),
  's',
  'contact_invitation_peek is STABLE (read-only, cannot write or lock FOR UPDATE)'
);

select ok(
  p.proconfig @> array['search_path=pg_catalog, pg_temp']
  and not has_function_privilege('public', p.oid, 'EXECUTE')
  and not has_function_privilege('anon', p.oid, 'EXECUTE')
  and not has_function_privilege('authenticated', p.oid, 'EXECUTE')
  and not has_function_privilege('service_role', p.oid, 'EXECUTE'),
  'atum_private.' || p.proname || ' has pinned search_path and empty execute grants'
)
from pg_proc p
join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'atum_private'
  and p.proname in (
    'contacts_guard_update',
    'contacts_record_removal',
    'contacts_clear_removal_on_manual_save',
    'contacts_erase_principal',
    'contacts_auto_add_pair'
  )
order by p.proname;

-- ── 2. Synthetic principals & helpers ────────────────────────────────────────

select set_config('t.issuer', 'https://auth.atumplatform.com/', true);
select
  (atum.matrix_resolve_principal(current_setting('t.issuer'), 'UserA0640')->>'principal') as user_a,
  (atum.matrix_resolve_principal(current_setting('t.issuer'), 'UserB0640')->>'principal') as user_b,
  (atum.matrix_resolve_principal(current_setting('t.issuer'), 'UserC0640')->>'principal') as user_c,
  (atum.matrix_resolve_principal(current_setting('t.issuer'), 'UserD0640')->>'principal') as user_d,
  (atum.matrix_resolve_principal(current_setting('t.issuer'), 'UserE0640')->>'principal') as user_e,
  (atum.matrix_resolve_principal(current_setting('t.issuer'), 'UserF0640')->>'principal') as user_f,
  (atum.matrix_resolve_principal(current_setting('t.issuer'), 'UserSusp0640')->>'principal') as user_susp,
  (atum.matrix_resolve_principal(current_setting('t.issuer'), 'UserNoMas0640')->>'principal') as user_nomas
\gset

select atum.matrix_human_user_record(:'user_a', current_setting('t.issuer'), 'UserA0640', '@usera0640:atumplatform.com');
select atum.matrix_human_user_record(:'user_b', current_setting('t.issuer'), 'UserB0640', '@userb0640:atumplatform.com');
select atum.matrix_human_user_record(:'user_c', current_setting('t.issuer'), 'UserC0640', '@userc0640:atumplatform.com');
select atum.matrix_human_user_record(:'user_d', current_setting('t.issuer'), 'UserD0640', '@userd0640:atumplatform.com');
select atum.matrix_human_user_record(:'user_e', current_setting('t.issuer'), 'UserE0640', '@usere0640:atumplatform.com');
select atum.matrix_human_user_record(:'user_f', current_setting('t.issuer'), 'UserF0640', '@userf0640:atumplatform.com');
select atum.matrix_human_user_record(:'user_susp', current_setting('t.issuer'), 'UserSusp0640', '@usersusp0640:atumplatform.com');
-- user_nomas has NO human_matrix_users row -> fails MAS identity join.
select atum.matrix_assign_agent(:'user_a', current_setting('t.issuer'), 'AgentA0640', '@agent-06400000000000000001:atumplatform.com') as agent_a \gset
update atum.principals set state = 'suspended' where id = :'user_susp';

create function pg_temp.make_invite_0640(p_inviter uuid, p_fp_byte text, p_digest text) returns jsonb
language sql as $$
  select atum.contact_invitation_create(
    p_inviter,
    gen_random_uuid(),
    decode(repeat(p_fp_byte, 32), 'hex'),
    1,
    p_digest,
    '\x010203'::bytea,
    '\x040506'::bytea,
    'en'
  )
$$;

-- ── 3. Input validation (22023) ──────────────────────────────────────────────

select throws_ok($$select atum.contact_invitation_peek(null, repeat('a', 64))$$,
  '22023', 'contact_invitation_invalid', 'peek rejects null actor');
select throws_ok(format('select atum.contact_invitation_peek(%L, %L)', :'user_b', 'bad'),
  '22023', 'contact_invitation_invalid', 'peek rejects malformed digest');
select throws_ok(format('select atum.contact_invitation_accept_connect(%L, %L, null, %L)', :'user_b', repeat('a', 64), '@usera0640:atumplatform.com'),
  '22023', 'contact_invitation_invalid', 'accept_connect rejects null p_connect');
select throws_ok(format('select atum.contact_invitation_accept_connect(%L, %L, true, %L)', :'user_b', 'bad', '@usera0640:atumplatform.com'),
  '22023', 'contact_invitation_invalid', 'accept_connect rejects malformed digest');
select throws_ok(format('select atum.contact_keep(%L, %L, 0, %L)', :'user_a', gen_random_uuid(), 'desktop'),
  '22023', 'matrix_invalid', 'contact_keep rejects expected_revision < 1');
select throws_ok(format('select atum.contact_keep(%L, %L, 1, %L)', :'user_a', gen_random_uuid(), 'server'),
  '22023', 'matrix_invalid', 'contact_keep rejects server transport');
select throws_ok(format('select atum.contact_save(%L, 0, %L, null, null, null, %L)', :'user_a', '@userb0640:atumplatform.com', 'server'),
  '22023', 'matrix_invalid', 'contact_save still rejects server transport');
select throws_ok(format('select atum_private.contacts_auto_add_pair(%L, %L)', :'user_a', :'user_a'),
  '22023', 'matrix_invalid', 'contacts_auto_add_pair rejects self pair');

-- ── 4. Peek semantics & C-1 happy path + quota exemption + v1 wire invariance ─

select pg_temp.make_invite_0640(:'user_a', '01', repeat('1', 64));

-- Non-claimable cases all return {schemaVersion:1, state:'none'}.
select is(atum.contact_invitation_peek(:'user_b', repeat('9', 64)),
  '{"schemaVersion":1,"state":"none"}'::jsonb, 'peek unknown token returns none');
select is(atum.contact_invitation_peek(:'user_a', repeat('1', 64)),
  '{"schemaVersion":1,"state":"none"}'::jsonb, 'peek self invitation returns none');
select is(atum.contact_invitation_peek(:'user_susp', repeat('1', 64)),
  '{"schemaVersion":1,"state":"none"}'::jsonb, 'peek by suspended actor returns none');
select is(atum.contact_invitation_peek(:'agent_a', repeat('1', 64)),
  '{"schemaVersion":1,"state":"none"}'::jsonb, 'peek by agent principal returns none');
select is(atum.contact_invitation_peek(:'user_nomas', repeat('1', 64)),
  '{"schemaVersion":1,"state":"none"}'::jsonb, 'peek by actor failing MAS identity join returns none');

-- Expired invitation returns none.
savepoint expired_peek;
update atum_private.contact_invitations set expires_at = clock_timestamp() - interval '1 minute' where token_digest = repeat('1', 64);
select is(atum.contact_invitation_peek(:'user_b', repeat('1', 64)),
  '{"schemaVersion":1,"state":"none"}'::jsonb, 'peek expired invitation returns none');
rollback to savepoint expired_peek;

-- Claimable peek returns both MXIDs and does NOT consume or write.
select is(
  atum.contact_invitation_peek(:'user_b', repeat('1', 64)),
  jsonb_build_object(
    'schemaVersion', 1,
    'state', 'claimable',
    'inviterMatrixUser', '@usera0640:atumplatform.com',
    'actorMatrixUser', '@userb0640:atumplatform.com'
  ),
  'peek returns claimable with inviterMatrixUser and actorMatrixUser'
);
select is(
  (select claimed_by from atum_private.contact_invitations where token_digest = repeat('1', 64)),
  null::uuid,
  'peek never consumes the invitation'
);

-- Exhaust both users' manual create & write rate-limit buckets to prove auto-add is quota-exempt (§4.2).
savepoint quota_check;
select count(*) from (
  select atum.check_rate_limit('contacts:' || :'user_a' || ':create', 60, 3600),
         atum.check_rate_limit('contacts:' || :'user_a' || ':write', 120, 3600),
         atum.check_rate_limit('contacts:' || :'user_b' || ':create', 60, 3600),
         atum.check_rate_limit('contacts:' || :'user_b' || ':write', 120, 3600)
  from generate_series(1, 120)
) q;
select is(
  atum.contact_invitation_accept_connect(:'user_b', repeat('1', 64), true, '@usera0640:atumplatform.com'),
  '{"schemaVersion":1,"state":"accepted","inviterMatrixUser":"@usera0640:atumplatform.com","replayed":false}'::jsonb,
  'C-1: accept_connect succeeds even when both users manual contacts rate buckets are full'
);
select is(
  (select count(*) from atum_private.personal_contacts where (owner = :'user_a' and subject = :'user_b') or (owner = :'user_b' and subject = :'user_a')),
  2::bigint,
  'C-1: auto-add still inserts both directions under exhausted manual rate buckets'
);
rollback to savepoint quota_check;

-- Real C-1 accept_connect on clean state.
select is(
  atum.contact_invitation_accept_connect(:'user_b', repeat('1', 64), true, '@usera0640:atumplatform.com'),
  '{"schemaVersion":1,"state":"accepted","inviterMatrixUser":"@usera0640:atumplatform.com","replayed":false}'::jsonb,
  'C-1: accept_connect returns exact 0558 accepted payload with replayed=false'
);
select is(
  (select count(*) from atum_private.personal_contacts
    where ((owner = :'user_a' and subject = :'user_b') or (owner = :'user_b' and subject = :'user_a'))
      and origin = 'invite' and updated_via = 'server'
      and alias is null and relationship is null and note is null),
  2::bigint,
  'C-1: both directions inserted with origin=invite, updated_via=server, null alias/relationship/note'
);
select is(
  (select revision from atum_private.personal_contact_books where owner = :'user_a'),
  1::bigint,
  'C-1: inviter book revision bumped to 1'
);
select is(
  (select revision from atum_private.personal_contact_books where owner = :'user_b'),
  1::bigint,
  'C-1: invitee book revision bumped to 1'
);
select is(
  (select count(*) from atum.rate_limits where bucket like 'contacts:' || :'user_a' || ':%' or bucket like 'contacts:' || :'user_b' || ':%'),
  0::bigint,
  'C-1: auto-connect charges zero contacts rate-limit buckets'
);

-- v1 wire invariance (§4.4): contact_list never exposes origin or updatedVia.
select ok(
  not ((atum.contact_list(:'user_a')->'contacts'->0) ?| array['origin', 'updatedVia']),
  'v1 contact_list wire bytes never expose origin or updatedVia'
);

-- After claim, peek returns none and replay adds nothing.
select is(atum.contact_invitation_peek(:'user_b', repeat('1', 64)),
  '{"schemaVersion":1,"state":"none"}'::jsonb, 'peek after claim returns none');
select is(
  atum.contact_invitation_accept_connect(:'user_b', repeat('1', 64), true, '@usera0640:atumplatform.com'),
  '{"schemaVersion":1,"state":"accepted","inviterMatrixUser":"@usera0640:atumplatform.com","replayed":true}'::jsonb,
  'replay returns replayed=true'
);

-- ── 5. Server-owned origin guard & edit invariance (§4.5) ───────────────────

select id as ab_contact_id from atum_private.personal_contacts where owner = :'user_a' and subject = :'user_b' \gset
select id as ba_contact_id from atum_private.personal_contacts where owner = :'user_b' and subject = :'user_a' \gset

select throws_ok(
  format('update atum_private.personal_contacts set origin = %L where id = %L', 'manual', :'ab_contact_id'),
  '22023', 'matrix_invalid',
  'origin guard rejects direct invite -> manual mutation outside contact_keep'
);

-- Ordinary contact_update changes alias and updated_via but preserves origin = 'invite'.
select is(
  atum.contact_update(:'user_a', :'ab_contact_id', 1, '{"alias":"Binh"}'::jsonb, 'desktop')->>'outcome',
  'ok',
  'contact_update succeeds on invite-origin contact'
);
select is(
  (select row(origin, updated_via, alias, revision)::text from atum_private.personal_contacts where id = :'ab_contact_id'),
  '(invite,desktop,Binh,2)',
  'contact_update changes updated_via to desktop and bumps revision while preserving origin=invite'
);

-- ── 6. C-9: contact_keep CAS, idempotency, ACLs & GUC cleanup ───────────────

-- Stale expectedRevision -> 409 conflict with current state carrying origin=invite.
select atum.contact_keep(:'user_a', :'ab_contact_id', 1, 'desktop') as keep_stale \gset
select is(:'keep_stale'::jsonb->>'outcome', 'conflict', 'C-9: keep with stale revision returns conflict');
select is(:'keep_stale'::jsonb->>'scope', 'contact', 'C-9: keep stale conflict uses scope=contact');
select is((:'keep_stale'::jsonb#>>'{current,revision}')::bigint, 2::bigint, 'C-9: keep stale conflict carries current revision 2');
select is(:'keep_stale'::jsonb#>>'{current,origin}', 'invite', 'C-9: keep stale conflict carries current origin=invite');

-- Cross-owner keep -> not_found; suspended / agent owner -> 42501.
select is(atum.contact_keep(:'user_c', :'ab_contact_id', 2, 'desktop'),
  '{"outcome":"not_found"}'::jsonb, 'other owner cannot keep contact');
select throws_ok(format('select atum.contact_keep(%L, %L, 2, %L)', :'user_susp', :'ab_contact_id', 'desktop'),
  '42501', 'matrix_denied', 'suspended owner denied on contact_keep');
select throws_ok(format('select atum.contact_keep(%L, %L, 2, %L)', :'agent_a', :'ab_contact_id', 'desktop'),
  '42501', 'matrix_denied', 'agent principal denied on contact_keep');

-- Matching revision -> promotes invite -> manual, bumps contact & book revisions.
select atum.contact_keep(:'user_a', :'ab_contact_id', 2, 'ios') as keep_ok \gset
select is(:'keep_ok'::jsonb->>'outcome', 'ok', 'C-9: keep with matching revision succeeds');
select is((:'keep_ok'::jsonb->>'bookRevision')::bigint, 3::bigint, 'C-9: keep bumps bookRevision 2 -> 3');
select is((:'keep_ok'::jsonb#>>'{contact,revision}')::bigint, 3::bigint, 'C-9: keep bumps contact revision 2 -> 3');
select is(:'keep_ok'::jsonb#>>'{contact,origin}', 'manual', 'C-9: keep transitions origin to manual');
select is(
  (select row(origin, updated_via)::text from atum_private.personal_contacts where id = :'ab_contact_id'),
  '(manual,ios)',
  'C-9: persisted row has origin=manual and updated_via=ios'
);

-- GUC was reset immediately after contact_keep: direct origin mutation on another invite row STILL fails!
select throws_ok(
  format('update atum_private.personal_contacts set origin = %L where id = %L', 'manual', :'ba_contact_id'),
  '22023', 'matrix_invalid',
  'origin writer GUC is cleared immediately after contact_keep; subsequent direct update still refused'
);
-- Manual -> invite mutation is always forbidden.
select throws_ok(
  format('update atum_private.personal_contacts set origin = %L where id = %L', 'invite', :'ab_contact_id'),
  '22023', 'matrix_invalid',
  'origin guard forbids manual -> invite downgrade'
);

-- C-9: Keep twice -> second call (even at current revision 3!) is a no-op conflict.
select atum.contact_keep(:'user_a', :'ab_contact_id', 3, 'desktop') as keep_twice \gset
select is(:'keep_twice'::jsonb->>'outcome', 'conflict', 'C-9: keep on already-manual contact returns conflict');
select is(:'keep_twice'::jsonb#>>'{current,origin}', 'manual', 'C-9: second keep returns current origin=manual');
select is((:'keep_twice'::jsonb->>'bookRevision')::bigint, 3::bigint, 'C-9: second keep does not bump bookRevision');
select is((select revision from atum_private.personal_contacts where id = :'ab_contact_id'), 3::bigint, 'C-9: second keep does not bump contact revision');

-- ── 7. C-2 (p_connect=false + replay) & C-4 (expected_inviter mismatch) ─────

-- C-2: p_connect = false consumes without adding; replay with p_connect = true adds nothing.
select pg_temp.make_invite_0640(:'user_a', '02', repeat('2', 64));
select is(
  atum.contact_invitation_accept_connect(:'user_c', repeat('2', 64), false, '@usera0640:atumplatform.com'),
  '{"schemaVersion":1,"state":"accepted","inviterMatrixUser":"@usera0640:atumplatform.com","replayed":false}'::jsonb,
  'C-2: accept_connect with p_connect=false accepts cleanly'
);
select is(
  (select count(*) from atum_private.personal_contacts where (owner = :'user_a' and subject = :'user_c') or (owner = :'user_c' and subject = :'user_a')),
  0::bigint,
  'C-2: p_connect=false inserts zero contact rows'
);
select is(
  atum.contact_invitation_accept_connect(:'user_c', repeat('2', 64), true, '@usera0640:atumplatform.com'),
  '{"schemaVersion":1,"state":"accepted","inviterMatrixUser":"@usera0640:atumplatform.com","replayed":true}'::jsonb,
  'C-2: replay with p_connect=true returns replayed=true'
);
select is(
  (select count(*) from atum_private.personal_contacts where (owner = :'user_a' and subject = :'user_c') or (owner = :'user_c' and subject = :'user_a')),
  0::bigint,
  'C-2: replay never inserts contact rows'
);

-- C-4: p_expected_inviter mismatch accepts cleanly and inserts zero rows.
select pg_temp.make_invite_0640(:'user_a', '03', repeat('3', 64));
select is(
  atum.contact_invitation_accept_connect(:'user_d', repeat('3', 64), true, '@userb0640:atumplatform.com'),
  '{"schemaVersion":1,"state":"accepted","inviterMatrixUser":"@usera0640:atumplatform.com","replayed":false}'::jsonb,
  'C-4: mismatched expected_inviter still accepts invitation'
);
select is(
  (select count(*) from atum_private.personal_contacts where (owner = :'user_a' and subject = :'user_d') or (owner = :'user_d' and subject = :'user_a')),
  0::bigint,
  'C-4: mismatched expected_inviter inserts zero contact rows'
);

-- ── 8. C-7 (manual save -> remove -> invite claim), C-8 (opposite invites), C-10 (re-save clears marker) ─

-- C-7: C saves D manually, removes D (marker written), then D claims C's first invitation.
select atum.contact_save(:'user_c', 0, '@userd0640:atumplatform.com', 'Dinh', null, null, 'desktop') as c_save_d \gset
select is((:'c_save_d'::jsonb->>'outcome'), 'ok', 'C-7: C saves D manually');
select atum.contact_remove(:'user_c', (:'c_save_d'::jsonb#>>'{contact,contactId}')::uuid, 1);
select ok(
  exists(select 1 from atum_private.personal_contact_removals where owner = :'user_c' and subject = :'user_d'),
  'C-7: removing D writes owner-direction removal marker (C, D)'
);

select pg_temp.make_invite_0640(:'user_c', '04', repeat('4', 64));
select is(
  atum.contact_invitation_accept_connect(:'user_d', repeat('4', 64), true, '@userc0640:atumplatform.com')->>'state',
  'accepted',
  'C-7: D claims C first invitation'
);
select is(
  (select count(*) from atum_private.personal_contacts where owner = :'user_c' and subject = :'user_d'),
  0::bigint,
  'C-7: C book has NO D (removal marker prevents resurrection)'
);
select is(
  (select origin from atum_private.personal_contacts where owner = :'user_d' and subject = :'user_c'),
  'invite',
  'C-7: D book still gets C with origin=invite'
);

-- C-10: C manually re-saves D -> marker cleared -> D claims a new invitation from C -> manual row untouched.
select atum.contact_save(:'user_c', 2, '@userd0640:atumplatform.com', 'Dinh Back', 'friend', null, 'desktop') as c_resave_d \gset
select is(:'c_resave_d'::jsonb->>'outcome', 'ok', 'C-10: C manually re-saves D');
select ok(
  not exists(select 1 from atum_private.personal_contact_removals where owner = :'user_c' and subject = :'user_d'),
  'C-10: manual re-save clears removal marker (C, D)'
);
select pg_temp.make_invite_0640(:'user_c', '05', repeat('5', 64));
select is(
  atum.contact_invitation_accept_connect(:'user_d', repeat('5', 64), true, '@userc0640:atumplatform.com')->>'state',
  'accepted',
  'C-10: D claims second invitation from C'
);
select is(
  (select row(origin, alias, relationship, revision)::text from atum_private.personal_contacts where owner = :'user_c' and subject = :'user_d'),
  '(manual,"Dinh Back",friend,1)',
  'C-10: manual row in C book is completely untouched by subsequent invitation claim'
);

-- C-8: Opposite-direction invitations between E and F, both claimed -> one row per direction.
select pg_temp.make_invite_0640(:'user_e', '06', repeat('6', 64));
select pg_temp.make_invite_0640(:'user_f', '07', repeat('7', 64));
select is(
  atum.contact_invitation_accept_connect(:'user_f', repeat('6', 64), true, '@usere0640:atumplatform.com')->>'state',
  'accepted',
  'C-8: F claims E invitation'
);
select is(
  atum.contact_invitation_accept_connect(:'user_e', repeat('7', 64), true, '@userf0640:atumplatform.com')->>'state',
  'accepted',
  'C-8: E claims F opposite-direction invitation'
);
select is(
  (select count(*) from atum_private.personal_contacts where (owner = :'user_e' and subject = :'user_f') or (owner = :'user_f' and subject = :'user_e')),
  2::bigint,
  'C-8: opposite-direction claims leave exactly one row per direction'
);

-- ── 9. C-15: Subject failing MAS identity join & 500-contact cap ────────────

savepoint c15_mas_join;
select atum_private.contacts_auto_add_pair(:'user_e', :'user_nomas');
select is(
  (select count(*) from atum_private.personal_contacts where owner = :'user_e' and subject = :'user_nomas'),
  0::bigint,
  'C-15: direction whose subject fails MAS identity join is skipped'
);
select is(
  (select origin from atum_private.personal_contacts where owner = :'user_nomas' and subject = :'user_e'),
  'invite',
  'C-15: opposite direction whose subject passes MAS identity join still inserts'
);
rollback to savepoint c15_mas_join;

savepoint c15_cap_500;
select set_config('cap.owner', :'user_e', true);
do $$
declare
  v_owner uuid := current_setting('cap.owner')::uuid;
  v_existing integer;
  v_sub uuid;
  i integer;
begin
  select count(*) into v_existing from atum_private.personal_contacts where owner = v_owner;
  for i in 1..(500 - v_existing) loop
    insert into atum.principals(kind, state) values ('human', 'active') returning id into v_sub;
    insert into atum_private.personal_contacts(owner, subject, alias, updated_via)
    values (v_owner, v_sub, 'Peer ' || i::text, 'desktop');
  end loop;
end $$;
select pg_temp.make_invite_0640(:'user_e', '08', repeat('8', 64));
select is(
  atum.contact_invitation_accept_connect(:'user_a', repeat('8', 64), true, '@usere0640:atumplatform.com')->>'state',
  'accepted',
  'C-15: accept succeeds even when inviter book is at 500 cap'
);
select is(
  (select count(*) from atum_private.personal_contacts where owner = :'user_e'),
  500::bigint,
  'C-15: full book stays capped at 500 (inviter direction skipped)'
);
select is(
  (select origin from atum_private.personal_contacts where owner = :'user_a' and subject = :'user_e'),
  'invite',
  'C-15: non-full invitee book still receives inviter contact'
);
rollback to savepoint c15_cap_500;

-- ── 10. C-14: Real 0573 S10 erasure clears contacts AND removal markers ──────

-- Setup for erasing user_b:
--   - user_a holds contact (user_a -> user_b) [already exists, book rev 3]
--   - user_b holds contact (user_b -> user_a) [already exists, book rev 1]
--   - user_c saves & removes user_b -> removal marker (user_c, user_b) exists (no contact row)
--   - user_b saves & removes user_e -> removal marker (user_b, user_e) exists (no contact row)
--   - user_a also saves user_f -> surviving contact intact after user_b erased
select atum.contact_save(:'user_a', 3, '@userf0640:atumplatform.com', 'F Survives', null, null, 'desktop');
select atum.contact_save(:'user_c', 3, '@userb0640:atumplatform.com', 'B Temp', null, null, 'desktop') as c_save_b \gset
select atum.contact_remove(:'user_c', (:'c_save_b'::jsonb#>>'{contact,contactId}')::uuid, 1);
select atum.contact_save(:'user_b', 1, '@usere0640:atumplatform.com', 'E Temp', null, null, 'desktop') as b_save_e \gset
select atum.contact_remove(:'user_b', (:'b_save_e'::jsonb#>>'{contact,contactId}')::uuid, 1);

select ok(
  exists(select 1 from atum_private.personal_contact_removals where owner = :'user_c' and subject = :'user_b')
  and exists(select 1 from atum_private.personal_contact_removals where owner = :'user_b' and subject = :'user_e'),
  'C-14 setup: removal markers exist in both directions (C->B and B->E) before S10'
);

select (atum.contact_list(:'user_a')->>'bookRevision')::bigint as a_rev_before,
       (atum.contact_list(:'user_c')->>'bookRevision')::bigint as c_rev_before,
       (atum.contact_list(:'user_e')->>'bookRevision')::bigint as e_rev_before \gset

create function pg_temp.prepare_erasure_0640(p_id uuid, p_subject text, p_token text) returns uuid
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
  prep := atum_private.account_deletion_operator_prepare(req, 'ops.contacts.0640');
  perform atum_private.account_deletion_operator_shutdown(
    req, 'ops.contacts.0640', prep,
    '{"drained":true,"stopped":true,"credentialsRevoked":true,"storageFenced":true,"workspaceReconciled":true}'
  );
  return req;
end $$;

select pg_temp.prepare_erasure_0640(:'user_b', 'UserB0640', repeat('b', 64)) as b_erase_req \gset

set local session authorization account_deletion_verifier;
select atum_private.account_deletion_attest_legacy(:'b_erase_req', :'user_b', null, null, repeat('c', 64));
reset session authorization;
set local session authorization account_deletion_operator;
select atum_private.account_deletion_operator_legacy(:'b_erase_req', 'ops.contacts.0640', null, null);
reset session authorization;

select lives_ok(
  format('select atum_private.account_deletion_erase_principal(%L,%L,%L)', :'b_erase_req', :'user_b', 'ops.contacts.0640'),
  'C-14: S10 account_deletion_erase_principal runs cleanly with 0640 marker erasure'
);

select is(
  (select count(*) from atum_private.personal_contacts where owner = :'user_b' or subject = :'user_b'),
  0::bigint,
  'C-14: zero personal_contacts rows remain for erased user_b in either direction'
);
select is(
  (select count(*) from atum_private.personal_contact_removals where owner = :'user_b' or subject = :'user_b'),
  0::bigint,
  'C-14: zero personal_contact_removals markers remain for erased user_b in either direction (including post-delete trigger writes)'
);
select is(
  (select count(*) from atum_private.personal_contact_books where owner = :'user_b'),
  0::bigint,
  'C-14: erased user_b book row removed'
);
select is(
  (atum.contact_list(:'user_a')->>'bookRevision')::bigint,
  (:'a_rev_before'::bigint + 1),
  'C-14: surviving owner user_a bookRevision bumped by 1'
);
select is(
  jsonb_array_length(atum.contact_list(:'user_a')->'contacts'),
  1,
  'C-14: surviving owner user_a retains its unrelated contact (user_f)'
);
select is(
  atum.contact_list(:'user_a')#>>'{contacts,0,subject,matrixUser}',
  '@userf0640:atumplatform.com',
  'C-14: surviving contact in user_a book is user_f'
);
select is(
  (atum.contact_list(:'user_c')->>'bookRevision')::bigint,
  :'c_rev_before'::bigint,
  'C-14: owner user_c holding only a removal marker for B does not get spurious bookRevision bump'
);
select is(
  (atum.contact_list(:'user_e')->>'bookRevision')::bigint,
  :'e_rev_before'::bigint,
  'C-14: unrelated owner user_e bookRevision untouched'
);

select * from finish();
rollback;
