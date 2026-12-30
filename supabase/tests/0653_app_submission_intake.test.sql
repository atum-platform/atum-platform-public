-- 0653 self-serve submission intake (Plug-and-Play Wave C, Slice C2). PG17, self-contained.
-- Runs as a superuser (CI: supabase_admin; see the case list in .github/workflows/ci.yml): it
-- creates operator logins and assumes the authority role, which Supabase's migration login
-- cannot SET ROLE to. Superuser calls of the executor-only lock function model the promotion
-- executor (the function owner). Storage fixtures only insert object metadata.
-- The two-session races (atomic origin claim, concurrent acceptance, budgets, withdrawal vs
-- apply) need two real connections and run in scripts/test-app-intake-c2-native.sh.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select no_plan();

\set dev_a '65300000-0000-4000-8000-00000000000a'
\set dev_b '65300000-0000-4000-8000-00000000000b'
\set dev_c '65300000-0000-4000-8000-00000000000c'
\set agent '65300000-0000-4000-8000-00000000000d'
\set admin 'admin:65300000-0000-4000-8000-0000000000ad'
\set admin2 'admin:65300000-0000-4000-8000-0000000000ae'
\set lotus 'https://lotus.example'
\set app_lotus '65300000-0000-4000-8000-000000000a01'
\set app_cee '65300000-0000-4000-8000-000000000a02'

insert into atum.principals(id, kind) values
  (:'dev_a', 'human'), (:'dev_b', 'human'), (:'dev_c', 'organization'), (:'agent', 'agent');

create function pg_temp.h(t text) returns text language sql immutable as $$
  select encode(sha256(convert_to(t, 'UTF8')), 'hex') $$;
create function pg_temp.sub(p_origin text, p_slug text, p_rev text default repeat('a', 40)) returns text language sql as $$
  select jsonb_build_object('profile', 'atum.app-submission/2', 'declared_origin', p_origin, 'app_revision', p_rev,
    'identity', jsonb_build_object('requested_slug', p_slug, 'icon', jsonb_build_object(
      'file', 'icon.png', 'sha256', pg_temp.h('icon:' || p_slug), 'bytes', octet_length('icon:' || p_slug))))::text $$;
create function pg_temp.files(p_sub text, p_bundle text) returns jsonb language sql as $$
  select jsonb_build_array(
    jsonb_build_object('role', 'asset', 'path', 'assets/icon.png', 'sha256', (p_sub::jsonb) #>> '{identity,icon,sha256}',
      'bytes', (p_sub::jsonb) #> '{identity,icon,bytes}'),
    jsonb_build_object('role', 'input', 'path', 'atum/app.json', 'sha256', pg_temp.h('input:' || p_bundle), 'bytes', 100),
    jsonb_build_object('role', 'report', 'path', 'conformance-report.json', 'sha256', pg_temp.h('report:' || p_bundle), 'bytes', 200),
    jsonb_build_object('role', 'source', 'path', 'source.tar', 'sha256', pg_temp.h('source:' || p_bundle), 'bytes', 300),
    jsonb_build_object('role', 'submission', 'path', 'submission.json', 'sha256', pg_temp.h(p_sub || E'\n'),
      'bytes', octet_length(p_sub) + 1)) $$;
create function pg_temp.man(p_sub text, p_bundle text, p_files jsonb default null) returns text language sql as $$
  select jsonb_build_object('profile', 'atum.app-submission-bundle/2', 'bundle_id', pg_temp.h('bundle:' || p_bundle),
    'submission_digest', pg_temp.h(p_sub), 'submission_sha256', pg_temp.h(p_sub || E'\n'),
    'app_revision', (p_sub::jsonb) ->> 'app_revision',
    'bundle_files', coalesce(p_files, pg_temp.files(p_sub, p_bundle)))::text || E'\n' $$;
create function pg_temp.begin_sub(p_dev uuid, p_origin text, p_slug text, p_bundle text,
  p_supersedes uuid default null, p_pred uuid default null) returns uuid language sql as $$
  select (atum.app_submission_begin(p_dev, pg_temp.sub(p_origin, p_slug),
    pg_temp.man(pg_temp.sub(p_origin, p_slug), p_bundle), p_pred, p_supersedes) ->> 'id')::uuid $$;
create function pg_temp.put(p_sub uuid, p_sha text) returns void language sql as $$
  insert into storage.objects(id, bucket_id, name)
  select gen_random_uuid(), 'app-submission-quarantine', p_sub::text || '/' || p_sha
  where not exists (select 1 from storage.objects o
    where o.bucket_id = 'app-submission-quarantine' and o.name = p_sub::text || '/' || p_sha) $$;
create function pg_temp.upload_all(p_dev uuid, p_sub uuid) returns jsonb language plpgsql as $$
declare f record;
begin
  for f in select path, sha256, bytes from atum_private.app_submission_files where submission_id = p_sub order by path loop
    perform pg_temp.put(p_sub, f.sha256);
    perform atum.app_submission_file_stored(p_dev, p_sub, f.path, f.sha256, f.bytes);
  end loop;
  return atum.app_submission_complete(p_dev, p_sub);
end $$;
create function pg_temp.prove(p_dev uuid, p_sub uuid) returns jsonb language plpgsql as $$
begin
  perform atum.app_submission_challenge_issue(p_dev, p_sub, pg_temp.h('token:' || p_sub), false);
  return atum.app_submission_domain_verified(p_dev, p_sub, pg_temp.h('token:' || p_sub));
end $$;
create function pg_temp.ts(p timestamptz) returns text language sql as $$
  select to_char(p at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"') $$;
create function pg_temp.rechecks(p_age interval default '0 seconds') returns jsonb language sql volatile as $$
  select jsonb_build_object(
    'sign', jsonb_build_object('checked_at', pg_temp.ts(clock_timestamp() - p_age), 'outcome', 'passed'),
    'apply', jsonb_build_object('checked_at', pg_temp.ts(clock_timestamp() - p_age), 'outcome', 'passed')) $$;
create function pg_temp.record(p_sub uuid, p_evidence text) returns jsonb language sql as $$
  select jsonb_build_object('profile', 'atum.app-review-record/1', 'submission_id', s.id,
    'submission_digest', s.submission_digest, 'bundle_id', s.bundle_id, 'manifest_sha256', s.manifest_sha256,
    'files', (select jsonb_agg(jsonb_build_object('path', f.path, 'role', f.role, 'sha256', f.sha256, 'bytes', f.bytes)
      order by f.path collate "C") from atum_private.app_submission_files f where f.submission_id = s.id),
    'normalized_origin', s.normalized_origin, 'developer', s.developer,
    'app_id', atum.app_submission_read_for_stage(s.id) -> 'app_id',
    'app_revision', (s.submission::jsonb) ->> 'app_revision',
    'supersedes_submission_id', s.supersedes_submission_id, 'predecessor_version_id', s.predecessor_version_id,
    'operator_fields_sha256', repeat('0', 64),
    'grants', jsonb_build_object('capabilities', '[]'::jsonb, 'memory_categories', '[]'::jsonb, 'tier', 'unverified',
      'roster', 'listed', 'open', null),
    'attestation', jsonb_build_object('evidence_digest', p_evidence,
      'deployed_revision', (s.submission::jsonb) ->> 'app_revision', 'target_origin', s.normalized_origin,
      'protocol_tree_sha256', repeat('1', 64), 'run_id', '1234567'),
    'domain_proof', jsonb_build_object('token_digest', c.token_digest, 'proven_at', atum_private.app_intake_ts(c.consumed_at)),
    'reviewed_by', s.reviewed_by, 'reviewed_at', atum_private.app_intake_ts(s.reviewed_at))
  from atum_private.app_submissions s
  left join atum_private.app_submission_challenges c on c.submission_id = s.id where s.id = p_sub $$;
create function pg_temp.stmt(p_record text, p_app text, p_evidence text) returns text language sql as $$
  select jsonb_build_object('profile', 'atum.app-registration-approval/1', 'environment', 'atum-nonprod',
    'project', 'c2-pgtap', 'approval_id', gen_random_uuid(), 'generation', 1, 'supersedes', null,
    'key_id', 'reg-test-a', 'signer', 'signer@atum.test', 'origin', 'submission', 'slug', 'lotus',
    'app_id', p_app, 'app_version_id', gen_random_uuid(), 'manifest_digest', repeat('a', 64),
    'runtime_kind', 'remote', 'runtime_base_url', 'https://lotus.example', 'protocol_version', 0,
    'config_digest', repeat('c', 64), 'declarations_digest', repeat('b', 64), 'evidence_digest', p_evidence,
    'review_digest', pg_temp.h(p_record), 'issued_at', '2026-12-15T00:00:00Z')::text $$;
create function pg_temp.apply(p_sub uuid, p_rec jsonb, p_op uuid default gen_random_uuid(),
  p_rechecks jsonb default null, p_statement text default null) returns jsonb language sql volatile as $$
  select atum_private.app_submission_lock_for_apply(p_op, p_sub, p_rec::text,
    coalesce(p_statement, pg_temp.stmt(p_rec::text, p_rec ->> 'app_id', p_rec #>> '{attestation,evidence_digest}')),
    coalesce(p_rechecks, pg_temp.rechecks())) $$;

-- 1. Privileges ------------------------------------------------------------------------------
select ok((select relrowsecurity from pg_class where oid = ('atum_private.' || t)::regclass), t || ' has row security')
from unnest(array['app_developers','app_developer_tokens','app_submissions','app_submission_files','app_origin_owners',
  'app_submission_challenges','app_submission_domain_rechecks','app_review_records','app_developer_budgets',
  'app_intake_failures','app_intake_events']) t;
select ok(not has_table_privilege(r, 'atum_private.' || t, 'select,insert,update,delete,truncate,references,trigger'),
  r || ' has no privilege on ' || t)
from unnest(array['anon','authenticated','service_role','atum_app_registry_authority']) r,
  unnest(array['app_developers','app_developer_tokens','app_submissions','app_submission_files','app_origin_owners',
    'app_submission_challenges','app_submission_domain_rechecks','app_review_records','app_developer_budgets',
    'app_intake_failures','app_intake_events']) t;

create temp table service_fns(sig text);
insert into service_fns values
  ('atum.app_developer_create(text,text,uuid)'), ('atum.app_developer_set_state(text,text,uuid,text)'),
  ('atum.app_developer_token_issue(text,text,uuid,text,text,timestamptz)'),
  ('atum.app_developer_token_rotate(text,text,uuid,text,text,text,timestamptz,timestamptz)'),
  ('atum.app_developer_token_revoke(text,text,text)'), ('atum.app_developer_token_authenticate(text,text)'),
  ('atum.app_intake_failure_check(text,text,integer)'), ('atum.app_submission_begin(uuid,text,text,uuid,uuid)'),
  ('atum.app_developer_budget(uuid)'), ('atum.app_submission_file_stored(uuid,uuid,text,text,bigint)'),
  ('atum.app_submission_complete(uuid,uuid)'), ('atum.app_submission_status(uuid,uuid)'),
  ('atum.app_submission_list(uuid)'), ('atum.app_submission_challenge_issue(uuid,uuid,text,boolean)'),
  ('atum.app_submission_domain_verified(uuid,uuid,text)'), ('atum.app_submission_withdraw(uuid,uuid)'),
  ('atum.app_submission_admin_list(text,integer)'), ('atum.app_submission_admin_read(uuid)'),
  ('atum.app_submission_review(text,text,uuid,text,text)'), ('atum.app_submission_cleanup(timestamptz,integer)');
create temp table authority_fns(sig text);
insert into authority_fns values ('atum.app_submission_read_for_stage(uuid)'), ('atum.app_submission_mark(text,uuid,text)'),
  ('atum.app_origin_bind_app(text,text,uuid,text)'), ('atum.app_origin_transfer(text,text,uuid,text)');
select ok(has_function_privilege('service_role', sig, 'execute')
  and not has_function_privilege('anon', sig, 'execute') and not has_function_privilege('authenticated', sig, 'execute')
  and not has_function_privilege('atum_app_registry_authority', sig, 'execute')
  and not has_function_privilege('public', sig, 'execute'), sig || ' is service_role only') from service_fns;
select ok(has_function_privilege('atum_app_registry_authority', sig, 'execute')
  and not has_function_privilege('service_role', sig, 'execute') and not has_function_privilege('anon', sig, 'execute')
  and not has_function_privilege('authenticated', sig, 'execute'), sig || ' is authority only') from authority_fns;
select ok(not has_function_privilege(r, 'atum_private.app_submission_lock_for_apply(uuid,uuid,text,text,jsonb)', 'execute'),
  'lock_for_apply is not granted to ' || r)
from unnest(array['public','anon','authenticated','service_role','atum_app_registry_authority']) r;
select is((select count(*)::integer from pg_proc p
  where p.oid in (select sig::regprocedure from service_fns union all select sig::regprocedure from authority_fns
                  union all select 'atum_private.app_submission_lock_for_apply(uuid,uuid,text,text,jsonb)'::regprocedure)
    and p.prosecdef and p.proconfig = array['search_path=""']), 25,
  'all 25 entry points are SECURITY DEFINER with an empty search_path');
select ok(not pg_has_role('service_role', 'atum_app_registry_authority', 'member'), 'service_role is not an authority member');
select is((select public from storage.buckets where id = 'app-submission-quarantine'), false, 'the quarantine bucket is private');
select is((select count(*)::integer from pg_policies where schemaname = 'storage'
  and (coalesce(qual, '') || coalesce(with_check, '')) like '%app-submission-quarantine%'), 0,
  'no storage policy reaches the quarantine bucket');

-- 2. Developers and tokens ----------------------------------------------------------------
select throws_ok(format('select atum.app_developer_create(%L, null, %L)', 'admin:nobody', :'dev_a'),
  '42501', 'app_intake:unauthorized:admin', 'the admin actor must be a verified admin principal');
select throws_ok(format('select atum.app_developer_create(%L, null, %L)', :'admin', :'agent'),
  'P0002', 'app_intake:not_found:principal', 'an agent principal cannot become a developer');
select is(atum.app_developer_create(:'admin', 'onboard', :'dev_a') ->> 'replayed', 'false', 'developer A created');
select is(atum.app_developer_create(:'admin', 'onboard', :'dev_a') ->> 'replayed', 'true', 'a repeated create replays');
select atum.app_developer_create(:'admin', null, :'dev_b') as created_b, atum.app_developer_create(:'admin2', null, :'dev_c') as created_c \gset
select is((select authenticated_actor || '|' || coalesce(operator_label, '') from atum_private.app_developers
  where principal = :'dev_a'), :'admin' || '|onboard', 'the developer row carries the session admin and the label separately');

select atum.app_developer_token_issue(:'admin', null, :'dev_a', 'keyAAAAAAAA1', pg_temp.h('token-a1'), null) as tok_a1 \gset
select ok(not (:'tok_a1'::jsonb ? 'digest'), 'token issue never returns the stored digest');
select is((atum.app_developer_token_authenticate('keyAAAAAAAA1', pg_temp.h('token-a1')) ->> 'principal')::uuid,
  :'dev_a'::uuid, 'a valid token authenticates to its principal');
select throws_ok($$select atum.app_developer_token_authenticate('keyAAAAAAAA1', pg_temp.h('wrong'))$$,
  '42501', 'app_intake:unauthorized', 'a wrong token is refused');
select throws_ok($$select atum.app_developer_token_authenticate('keyUNKNOWN12', pg_temp.h('token-a1'))$$,
  '42501', 'app_intake:unauthorized', 'an unknown key id is refused with the same answer');
select throws_ok(format($$select atum.app_developer_token_rotate(%L, null, %L, 'keyAAAAAAAA1', 'keyAAAAAAAA2',
  pg_temp.h('token-a2'), null, clock_timestamp() + interval '25 hours')$$, :'admin', :'dev_a'),
  '22023', 'app_intake:invalid_request:token', 'rotation overlap above 24 hours is refused');
select atum.app_developer_token_rotate(:'admin', 'rotate', :'dev_a', 'keyAAAAAAAA1', 'keyAAAAAAAA2', pg_temp.h('token-a2'),
  null, clock_timestamp() + interval '1 hour');
select ok(atum.app_developer_token_authenticate('keyAAAAAAAA1', pg_temp.h('token-a1')) ? 'principal'
  and atum.app_developer_token_authenticate('keyAAAAAAAA2', pg_temp.h('token-a2')) ? 'principal',
  'predecessor and successor both work during the overlap');
select throws_ok(format($$select atum.app_developer_token_rotate(%L, null, %L, 'keyAAAAAAAA1', 'keyAAAAAAAA3',
  pg_temp.h('token-a3'), null, null)$$, :'admin', :'dev_a'),
  'P0002', 'app_intake:not_found:predecessor', 'a predecessor already rotated cannot be rotated again');
select atum.app_developer_token_issue(:'admin', null, :'dev_a', 'keyAAAAAAAA4', pg_temp.h('token-a4'), null);
select is(atum.app_developer_token_revoke(:'admin', null, 'keyAAAAAAAA4') ->> 'replayed', 'false', 'revoke');
select is(atum.app_developer_token_revoke(:'admin', null, 'keyAAAAAAAA4') ->> 'replayed', 'true', 'revoke replays');
select throws_ok($$select atum.app_developer_token_authenticate('keyAAAAAAAA4', pg_temp.h('token-a4'))$$,
  '42501', 'app_intake:unauthorized', 'a revoked token is refused');
select atum.app_developer_token_issue(:'admin', null, :'dev_b', 'keyBBBBBBBB1', pg_temp.h('token-b1'), clock_timestamp() + interval '1 day');
select atum.app_developer_set_state(:'admin', null, :'dev_b', 'suspended');
select throws_ok($$select atum.app_developer_token_authenticate('keyBBBBBBBB1', pg_temp.h('token-b1'))$$,
  '42501', 'app_intake:unauthorized', 'a suspended developer''s token is refused');
select throws_ok(format('select pg_temp.begin_sub(%L, %L, %L, %L)', :'dev_b', 'https://b.example', 'bee', 'b0'),
  '42501', 'app_intake:unauthorized', 'a suspended developer cannot begin');
select atum.app_developer_set_state(:'admin', null, :'dev_b', 'active');
update atum.principals set state = 'suspended' where id = :'dev_b';
select throws_ok($$select atum.app_developer_token_authenticate('keyBBBBBBBB1', pg_temp.h('token-b1'))$$,
  '42501', 'app_intake:unauthorized', 'a suspended platform principal''s token is refused');
select throws_ok(format('select pg_temp.begin_sub(%L, %L, %L, %L)', :'dev_b', 'https://b.example', 'bee', 'b0'),
  '42501', 'app_intake:unauthorized', 'a suspended platform principal cannot begin');
select is(atum.app_developer_create(:'admin', null, :'dev_b') ->> 'replayed', 'true',
  'an existing developer replays even if their platform principal is suspended');
select is(atum.app_developer_set_state(:'admin', null, :'dev_b', 'suspended') ->> 'state', 'suspended',
  'an admin can still suspend a developer whose platform principal is suspended');
update atum.principals set state = 'active' where id = :'dev_b';
select atum.app_developer_set_state(:'admin', null, :'dev_b', 'active');
select is((select array_agg(event || ':' || subject || ':' || authenticated_actor order by id)
  from atum_private.app_intake_events where event like 'token%' and subject like 'keyAAAAAAAA%'),
  array['token_issue:keyAAAAAAAA1:' || :'admin', 'token_rotate:keyAAAAAAAA2:' || :'admin',
        'token_issue:keyAAAAAAAA4:' || :'admin', 'token_revoke:keyAAAAAAAA4:' || :'admin'],
  'token operations are attributed to the session admin');

-- 3. Begin: manifest checks, idempotency, early stale check -----------------------------
select pg_temp.sub(:'lotus', 'lotus') as sub_lotus \gset
select throws_ok(format('select atum.app_submission_begin(%L, %L, %L, null, null)', :'dev_a', :'sub_lotus',
  pg_temp.man(:'sub_lotus', 'x', (select jsonb_agg(e) from jsonb_array_elements(pg_temp.files(:'sub_lotus', 'x')) e
    where e ->> 'role' <> 'source') || jsonb_build_array(jsonb_build_object('role', 'input', 'path', 'atum/extra.json',
    'sha256', pg_temp.h('extra'), 'bytes', 5)))), '22023', 'app_intake:invalid_request:manifest.bundle_files.source',
  'a manifest missing a required file is refused at begin');
select throws_ok(format('select atum.app_submission_begin(%L, %L, %L, null, null)', :'dev_a', :'sub_lotus',
  pg_temp.man(:'sub_lotus', 'x', pg_temp.files(:'sub_lotus', 'x') || jsonb_build_array(jsonb_build_object(
    'role', 'input', 'path', 'atum/app.json', 'sha256', pg_temp.h('input:x'), 'bytes', 100)))),
  '22023', 'app_intake:invalid_request:manifest.bundle_files.duplicate', 'a manifest naming a file twice is refused');
select throws_ok(format('select atum.app_submission_begin(%L, %L, %L, null, null)', :'dev_a', :'sub_lotus',
  pg_temp.man(:'sub_lotus', 'x', pg_temp.files(:'sub_lotus', 'x') || jsonb_build_array(jsonb_build_object(
    'role', 'input', 'path', 'MANIFEST.json', 'sha256', pg_temp.h('m'), 'bytes', 1)))),
  '22023', 'app_intake:invalid_request:manifest.bundle_files.duplicate', 'the manifest cannot list itself');
select throws_ok(format('select atum.app_submission_begin(%L, %L, %L, null, null)', :'dev_a', :'sub_lotus',
  pg_temp.man(pg_temp.sub(:'lotus', 'other'), 'x')), '22023', 'app_intake:invalid_request:manifest.submission_digest',
  'a manifest for another submission is refused');
select throws_ok(format('select atum.app_submission_begin(%L, %L, %L, null, null)', :'dev_a', :'sub_lotus',
  pg_temp.man(:'sub_lotus', 'x', (select jsonb_agg(case when e ->> 'role' = 'asset'
    then jsonb_set(e, '{sha256}', to_jsonb(pg_temp.h('other icon'))) else e end) from jsonb_array_elements(pg_temp.files(:'sub_lotus', 'x')) e))),
  '22023', 'app_intake:invalid_request:manifest.bundle_files.icon', 'the icon the submission names must be carried');
select throws_ok(format('select pg_temp.begin_sub(%L, %L, %L, %L, %L)', :'dev_a', :'lotus', 'lotus', 'x', gen_random_uuid()),
  'PT409', 'app_intake:stale_revision', 'supersedes must name a submission for this origin');

select pg_temp.begin_sub(:'dev_a', :'lotus', 'lotus', 'a1') as a1 \gset
select is((select state from atum_private.app_submissions where id = :'a1'), 'uploading', 'A1 begins uploading');
select is((select array_agg(path || ':' || role || ':' || storage_state order by path collate "C")
  from atum_private.app_submission_files where submission_id = :'a1'),
  array['MANIFEST.json:manifest:expected', 'assets/icon.png:asset:expected', 'atum/app.json:input:expected',
    'conformance-report.json:report:expected', 'source.tar:source:expected', 'submission.json:submission:expected'],
  'one frozen expected row per manifest entry plus MANIFEST.json');
select is(atum.app_submission_begin(:'dev_a', :'sub_lotus', pg_temp.man(:'sub_lotus', 'a1'), null, null) ->> 'id',
  :'a1', 'a retry of the same open bundle returns the same submission');
select is((select submissions from atum_private.app_developer_budgets where developer = :'dev_a'), 1,
  'a retry reserves nothing');
select throws_ok(format('update atum_private.app_submissions set submission = %L where id = %L', '{}', :'a1'),
  '22023', 'app_submission_input_frozen', 'the submission document is frozen from the first insert');
select throws_ok(format('update atum_private.app_submissions set supersedes_submission_id = %L where id = %L', :'a1', :'a1'),
  '22023', 'app_submission_input_frozen', 'supersedes is frozen');
select throws_ok(format('update atum_private.app_submission_files set sha256 = repeat(%L, 64) where submission_id = %L', '0', :'a1'),
  '22023', 'app_submission_input_frozen', 'expected entries cannot be updated while uploading');
select throws_ok(format($$insert into atum_private.app_submission_files(submission_id, path, role, sha256, bytes)
  values (%L, 'atum/extra.json', 'input', repeat('0', 64), 1)$$, :'a1'),
  '22023', 'app_submission_input_frozen', 'no expected entry can be added after begin');
select throws_ok(format('delete from atum_private.app_submissions where id = %L', :'a1'),
  '22023', 'app_intake_row_immutable', 'submissions are never deleted');
select throws_ok(format($$update atum_private.app_submissions set state = 'live' where id = %L$$, :'a1'),
  '22023', 'app_submission_state_transition:uploading->live', 'state cannot skip forward');

-- 4. Upload, complete, missing and repair -------------------------------------------------
select throws_ok(format($$select atum.app_submission_file_stored(%L, %L, 'atum/other.json', repeat('0', 64), 1)$$, :'dev_a', :'a1'),
  '22023', 'app_intake:file_not_expected', 'a path not in the manifest is refused');
select throws_ok(format($$select atum.app_submission_file_stored(%L, %L, 'atum/app.json', repeat('0', 64), 100)$$, :'dev_a', :'a1'),
  '22023', 'app_intake:file_mismatch', 'a wrong hash is refused');
select throws_ok(format($$select atum.app_submission_file_stored(%L, %L, 'atum/app.json', %L, 101)$$, :'dev_a', :'a1', pg_temp.h('input:a1')),
  '22023', 'app_intake:file_mismatch', 'a wrong size is refused');
select throws_ok(format($$select atum.app_submission_file_stored(%L, %L, 'atum/app.json', %L, 100)$$, :'dev_a', :'a1', pg_temp.h('input:a1')),
  'PT503', 'app_intake:temporarily_unavailable:object_missing', 'a receipt needs the object in quarantine first');
select throws_ok(format($$select atum.app_submission_file_stored(%L, %L, 'atum/app.json', %L, 100)$$, :'dev_b', :'a1', pg_temp.h('input:a1')),
  'P0002', 'app_intake:not_found', 'another developer cannot name the submission');
select throws_ok(format('select atum.app_submission_status(%L, %L)', :'dev_b', :'a1'),
  'P0002', 'app_intake:not_found', 'status is own-resource only');
select pg_temp.put(:'a1', pg_temp.h('input:a1'));
select is(atum.app_submission_file_stored(:'dev_a', :'a1', 'atum/app.json', pg_temp.h('input:a1'), 100) ->> 'replayed', 'false',
  'a verified receipt stores the file');
select is(atum.app_submission_file_stored(:'dev_a', :'a1', 'atum/app.json', pg_temp.h('input:a1'), 100) ->> 'replayed', 'true',
  'a repeated receipt is idempotent');
select is((select bytes from atum_private.app_developer_budgets where developer = :'dev_a'), 100::bigint,
  'bytes count once per stored object');
select atum.app_submission_complete(:'dev_a', :'a1') as incomplete \gset
select is(:'incomplete'::jsonb ->> 'complete', 'false', 'complete refuses while any file is not stored');
select is(jsonb_array_length(:'incomplete'::jsonb -> 'missing'), 5, 'and lists the five files still missing');
select is((select state from atum_private.app_submissions where id = :'a1'), 'uploading', 'and changes nothing');
-- An object lost while uploading is marked missing by cleanup and repaired with the same bytes only.
-- Model the receipt left after a loss without renaming or deleting a Storage row.
update atum_private.app_submission_files
set storage_state = 'stored', stored_at = clock_timestamp(), verified_at = clock_timestamp()
where submission_id = :'a1' and path = 'source.tar';
select is((atum.app_submission_cleanup(clock_timestamp(), 1000) ->> 'missing')::integer, 1, 'cleanup marks the lost object missing');
select is((select storage_state from atum_private.app_submission_files where submission_id = :'a1' and path = 'source.tar'),
  'missing', 'the file is missing');
select throws_ok(format($$select atum.app_submission_file_stored(%L, %L, 'source.tar', repeat('1', 64), 300)$$, :'dev_a', :'a1'),
  '22023', 'app_intake:file_mismatch', 'a repair with other bytes is refused');
select is(pg_temp.upload_all(:'dev_a', :'a1') ->> 'complete', 'true', 'resume uploads exactly the expected bytes and completes');
select is((select state || ':' || (received_at is not null)::text from atum_private.app_submissions where id = :'a1'),
  'received:true', 'A1 is received');
select throws_ok(format($$select atum.app_submission_file_stored(%L, %L, 'atum/app.json', %L, 100)$$, :'dev_a', :'a1', pg_temp.h('input:a1')),
  'PT409', 'app_intake:invalid_state', 'no receipt after received');
select throws_ok(format($$update atum_private.app_submission_files set storage_state = 'missing', verified_at = null
  where submission_id = %L and path = 'atum/app.json'$$, :'a1'),
  '22023', 'app_submission_files_frozen', 'storage receipts are frozen from received on');
select throws_ok(format($$update atum_private.app_submission_files set bytes = 1 where submission_id = %L and path = 'atum/app.json'$$, :'a1'),
  '22023', 'app_submission_input_frozen', 'expected entries cannot be updated after received');
select is(atum.app_submission_complete(:'dev_a', :'a1') ->> 'replayed', 'true', 'complete replays after received');

-- 5. Domain proof and the atomic origin claim ---------------------------------------------
select throws_ok(format('select atum.app_submission_domain_verified(%L, %L, %L)', :'dev_a', :'a1', pg_temp.h('x')),
  'PT409', 'app_intake:invalid_state', 'no proof before a challenge');
select is(atum.app_submission_challenge_issue(:'dev_a', :'a1', pg_temp.h('token:' || :'a1'), false) ->> 'issued', 'true',
  'a received submission gets a challenge');
select is(atum.app_submission_status(:'dev_a', :'a1') #>> '{domain_proof,attempts_remaining}', '10', 'ten attempts');
select is(atum.app_submission_domain_verified(:'dev_a', :'a1', pg_temp.h('wrong body')) ->> 'outcome', 'mismatch',
  'a wrong body is a recorded mismatch');
select is(atum.app_submission_domain_verified(:'dev_a', :'a1', null) ->> 'outcome', 'mismatch',
  'a failed fetch is a recorded mismatch');
select is(atum.app_submission_status(:'dev_a', :'a1') #>> '{problems,0,code}', 'domain_proof_mismatch',
  'the developer sees the proof problem');
select is(atum.app_submission_domain_verified(:'dev_a', :'a1', pg_temp.h('token:' || :'a1')) ->> 'outcome', 'verified',
  'the exact token proves the origin');
select is((select developer::text || '|' || first_proof_submission::text || '|' || coalesce(latest_accepted_submission::text, 'null')
  from atum_private.app_origin_owners where normalized_origin = :'lotus'),
  :'dev_a' || '|' || :'a1' || '|null', 'the first valid proof claims the origin');
select is((select state from atum_private.app_submissions where id = :'a1'), 'pending_review', 'A1 awaits review');
select is(atum.app_submission_status(:'dev_a', :'a1') -> 'problems', '[]'::jsonb, 'problems clear on proof');
select is(atum.app_submission_domain_verified(:'dev_a', :'a1', pg_temp.h('token:' || :'a1')) ->> 'replayed', 'true',
  'a repeated proof replays');
select throws_ok(format($$update atum_private.app_submission_challenges set consumed_at = now() where submission_id = %L$$, :'a1'),
  '22023', 'app_submission_challenge_frozen', 'consumed_at is set once');

-- Developer B proves the same origin: the token matches but the origin is owned.
select pg_temp.begin_sub(:'dev_b', :'lotus', 'lotus', 'b1') as b1 \gset
select pg_temp.upload_all(:'dev_b', :'b1');
select is(pg_temp.prove(:'dev_b', :'b1') ->> 'outcome', 'origin_owned', 'another developer gets origin_owned');
select ok((select matched_at is not null and consumed_at is null from atum_private.app_submission_challenges
  where submission_id = :'b1'), 'the match is recorded for a transfer and nothing is consumed');
select is((select developer from atum_private.app_origin_owners where normalized_origin = :'lotus'), :'dev_a'::uuid,
  'ownership is unchanged');

-- Expiry and exhaustion.
select pg_temp.begin_sub(:'dev_c', 'https://c3.example', 'cthree', 'c3') as c3 \gset
-- Daily bytes: the next new object would pass 32 MiB.
update atum_private.app_developer_budgets set bytes = 33554432 - 50 where developer = :'dev_c';
select pg_temp.put(:'c3', pg_temp.h('input:c3'));
select throws_ok(format($$select atum.app_submission_file_stored(%L, %L, 'atum/app.json', %L, 100)$$, :'dev_c', :'c3', pg_temp.h('input:c3')),
  'PT429', 'app_intake:budget_exceeded:daily_bytes', 'the daily byte budget holds');
update atum_private.app_developer_budgets set bytes = 0 where developer = :'dev_c';
select pg_temp.upload_all(:'dev_c', :'c3');
select atum.app_submission_challenge_issue(:'dev_c', :'c3', pg_temp.h('c3 token'), false);
update atum_private.app_submission_challenges set issued_at = now() - interval '31 minutes',
  expires_at = now() - interval '1 minute' where submission_id = :'c3';
select is(atum.app_submission_domain_verified(:'dev_c', :'c3', pg_temp.h('c3 token')) ->> 'outcome', 'expired',
  'a proof after 30 minutes is expired');
select is(atum.app_submission_challenge_issue(:'dev_c', :'c3', pg_temp.h('c3 token 2'), true) ->> 'issued', 'true',
  'a reissue rotates the token');
select is((select token_digest from atum_private.app_submission_challenges where submission_id = :'c3'), pg_temp.h('c3 token 2'),
  'the stored digest is the new token''s');
do $$ begin for i in 1..9 loop perform atum.app_submission_domain_verified(
  '65300000-0000-4000-8000-00000000000c', (select id from atum_private.app_submissions
    where normalized_origin = 'https://c3.example'), null); end loop; end $$;
select is(atum.app_submission_status(:'dev_c', :'c3') #>> '{domain_proof,attempts_remaining}', '0', 'ten attempts used');
select throws_ok(format('select atum.app_submission_domain_verified(%L, %L, %L)', :'dev_c', :'c3', pg_temp.h('c3 token 2')),
  'PT409', 'app_intake:invalid_state:proof_attempts_exhausted', 'at most ten attempts');

-- 6. Budgets ------------------------------------------------------------------------------
select pg_temp.begin_sub(:'dev_c', 'https://copen.example', 'copen', 'co1') as co1 \gset
select pg_temp.begin_sub(:'dev_c', 'https://copen.example', 'copen', 'co2') as co2 \gset
select throws_ok(format('select pg_temp.begin_sub(%L, %L, %L, %L)', :'dev_c', 'https://copen.example', 'copen', 'co3'),
  'PT429', 'app_intake:budget_exceeded:open_submissions', 'at most three open submissions');
select atum.app_submission_withdraw(:'dev_c', :'co1'), atum.app_submission_withdraw(:'dev_c', :'co2');
select is((atum.app_developer_budget(:'dev_c') ->> 'submissions')::integer, 3, 'a refused begin reserved nothing');
do $$
declare i integer;
begin
  for i in 1..9 loop
    perform atum.app_submission_withdraw('65300000-0000-4000-8000-00000000000b', (atum.app_submission_begin(
      '65300000-0000-4000-8000-00000000000b', pg_temp.sub('https://bday.example', 'bday'),
      pg_temp.man(pg_temp.sub('https://bday.example', 'bday'), 'bd' || i), null, null) ->> 'id')::uuid);
  end loop;
end $$;
select is((atum.app_developer_budget(:'dev_b') ->> 'remaining_submissions')::integer, 0, 'B used ten today');
select throws_ok(format('select pg_temp.begin_sub(%L, %L, %L, %L)', :'dev_b', 'https://bday.example', 'bday', 'bd10'),
  'PT429', 'app_intake:budget_exceeded:daily_submissions', 'at most ten submissions per day');
select pg_temp.begin_sub(:'dev_c', 'https://copen.example', 'copen', 'co1') as co1_again \gset
select isnt(:'co1_again'::uuid, :'co1'::uuid, 'a closed submission does not block a resubmission of the same bundle');
select atum.app_submission_withdraw(:'dev_c', :'co1_again') ->> 'state' as co1_again_state \gset

-- 7. Review, the accepted-revision pointer and the early stale check ---------------------
select throws_ok(format('select atum.app_submission_review(%L, null, %L, %L, null)', :'admin', :'b1', 'accept'),
  'PT409', 'app_intake:invalid_state', 'only pending_review can be decided');
select throws_ok(format('select atum.app_submission_review(%L, null, %L, %L, %L)', :'admin', :'a1', 'accept', 'policy'),
  '22023', 'app_intake:invalid_request:decision', 'an acceptance has no reason');
select throws_ok(format('select atum.app_submission_review(%L, null, %L, %L, null)', :'admin', :'a1', 'reject'),
  '22023', 'app_intake:invalid_request:decision', 'a rejection needs a closed reason');
select is(atum.app_submission_review(:'admin', 'first review', :'a1', 'accept', null) ->> 'state', 'accepted', 'A1 accepted');
select is((select latest_accepted_submission from atum_private.app_origin_owners where normalized_origin = :'lotus'),
  :'a1'::uuid, 'acceptance advances the pointer');
select is((select reviewed_by || '|' || review_operator_label from atum_private.app_submissions where id = :'a1'),
  :'admin' || '|first review', 'the reviewer is the session admin; the label is separate');
select is(atum.app_submission_review(:'admin', 'first review', :'a1', 'accept', null) ->> 'replayed', 'true',
  'the same decision replays');
select throws_ok(format('select atum.app_submission_review(%L, null, %L, %L, %L)', :'admin2', :'a1', 'reject', 'policy'),
  'PT409', 'app_intake:invalid_state', 'a decided submission cannot be decided again');
select throws_ok(format('select pg_temp.begin_sub(%L, %L, %L, %L)', :'dev_a', :'lotus', 'lotus', 'a2x'),
  'PT409', 'app_intake:stale_revision', 'an update must name the latest accepted submission');
select throws_ok(format('select pg_temp.begin_sub(%L, %L, %L, %L, %L)', :'dev_b', :'lotus', 'lotus', 'b_probe', :'a1'),
  'PT409', 'app_intake:stale_revision', 'another developer cannot name the owner''s submission as supersedes');
select pg_temp.begin_sub(:'dev_a', :'lotus', 'lotus', 'a2a', :'a1') as a2a \gset
select pg_temp.begin_sub(:'dev_a', :'lotus', 'lotus', 'a2b', :'a1') as a2b \gset
select pg_temp.upload_all(:'dev_a', :'a2a'), pg_temp.upload_all(:'dev_a', :'a2b');
select pg_temp.prove(:'dev_a', :'a2a'), pg_temp.prove(:'dev_a', :'a2b');

-- 8. Authority: binding, staging, attribution ---------------------------------------------
create role c2_intake_operator_one login;
create role c2_intake_operator_two login;
grant atum_app_registry_authority to c2_intake_operator_one, c2_intake_operator_two;
select atum.app_registry_reserve('tap', :'app_lotus', 'lotus', 'Lotus');
select atum.app_registry_reserve('tap', :'app_cee', 'cee', 'Cee');

-- The registry role need not have USAGE on the schema containing pgTAP.
-- Run calls as the operators and assert their results after resetting the role.
create function pg_temp.try_call(stmt text) returns text language plpgsql as $$
begin
  execute stmt;
  return 'unexpected success';
exception when others then
  return sqlstate || ':' || sqlerrm;
end $$;
set local session authorization c2_intake_operator_one;
set local role atum_app_registry_authority;
select pg_temp.try_call(format($$select atum.app_submission_mark('shared label', %L, 'staged')$$, :'a1')) as unbound \gset
select atum.app_origin_bind_app('shared label', :'lotus', :'app_lotus', 'lotus') ->> 'replayed' as bound \gset
select atum.app_origin_bind_app('shared label', :'lotus', :'app_lotus', 'lotus') ->> 'replayed' as replay \gset
select pg_temp.try_call(format($$select atum.app_origin_bind_app('shared label', %L, %L, 'cee')$$, :'lotus', :'app_cee')) as rebound \gset
select pg_temp.try_call(format($$select atum.app_submission_mark('shared label', %L, 'rolled_back')$$, :'a1')) as mark_error \gset
select pg_temp.try_call(format($$select atum.app_submission_review(%L, null, %L, 'accept', null)$$, :'admin', :'a2a')) as review_error \gset
select pg_temp.try_call(format($$select atum_private.app_submission_lock_for_apply(gen_random_uuid(), %L, '{}', '{}', '{}')$$, :'a1')) as apply_error \gset
select pg_temp.try_call('select count(*) from atum_private.app_submissions') as read_error \gset
select atum.app_submission_read_for_stage(:'a1') #>> '{challenge,token_digest}' as stage_digest \gset
reset role;
reset session authorization;
set local session authorization c2_intake_operator_two;
set local role atum_app_registry_authority;
select atum.app_submission_mark('shared label', :'a1', 'staged') ->> 'state' as staged \gset
reset role;
reset session authorization;
select is(:'unbound'::text, 'PT409:refused:submission_not_bound', 'staging needs the origin bound to a reserved app');
select is(:'bound'::text, 'false', 'origin bound');
select is(:'replay'::text, 'true', 'binding replays');
select is(:'rebound'::text, 'PT409:refused:origin_bound', 'a bound origin is never rebound');
select is(:'mark_error'::text, '42501:app_registry_executor_required', 'the authority cannot mark rolled_back');
select is(left(:'review_error', 6), '42501:', 'the authority cannot decide reviews');
select is(left(:'apply_error', 6), '42501:', 'the authority cannot run the executor lock');
select is(left(:'read_error', 6), '42501:', 'the authority cannot read the tables');
select is(:'stage_digest'::text, pg_temp.h('token:' || :'a1'), 'read_for_stage returns the stored challenge digest');
select is(:'staged'::text, 'staged', 'A1 staged');
select is((select array_agg(event || '|' || authenticated_actor || '|' || operator_label order by id)
  from atum_private.app_intake_events where event in ('origin_bind_app','submission_mark')),
  array['origin_bind_app|c2_intake_operator_one|shared label', 'submission_mark|c2_intake_operator_two|shared label'],
  'two logins with one label keep distinct authenticated actors');
select is((select app_id from atum_private.app_submissions where id = :'a1'), :'app_lotus'::uuid, 'staging copies the bound app');

-- 9. The apply lock (2.12 steps 1-6) ------------------------------------------------------
select atum.app_attestation_evidence_put('tap', :'app_lotus', '{"local_conformance":"passed","live_probes":"passed","run":"a1"}')
  ->> 'evidence_digest' as ev \gset
select pg_temp.record(:'a1', :'ev') as rec_a1 \gset
select throws_ok(format('select pg_temp.apply(%L, %L::jsonb, gen_random_uuid(), null, pg_temp.stmt(%L, %L, %L))',
    :'a1', :'rec_a1', (:'rec_a1'::jsonb || '{"run":"x"}')::text, :'app_lotus', :'ev'),
  '22023', 'refused:review_digest_mismatch', 'a record whose digest differs from the statement''s is refused');
create temp table drift(field text, rec jsonb);
insert into drift
select 'submission_digest', jsonb_set(:'rec_a1'::jsonb, '{submission_digest}', to_jsonb(repeat('0', 64))) union all
select 'bundle_id', jsonb_set(:'rec_a1'::jsonb, '{bundle_id}', to_jsonb(repeat('0', 64))) union all
select 'manifest_sha256', jsonb_set(:'rec_a1'::jsonb, '{manifest_sha256}', to_jsonb(repeat('0', 64))) union all
select 'files', jsonb_set(:'rec_a1'::jsonb, '{files,1,sha256}', to_jsonb(repeat('0', 64))) union all
select 'files', jsonb_set(:'rec_a1'::jsonb, '{files,2,bytes}', '1') union all
select 'files', jsonb_set(:'rec_a1'::jsonb, '{files}', (:'rec_a1'::jsonb -> 'files') - 0) union all
select 'normalized_origin', jsonb_set(:'rec_a1'::jsonb, '{normalized_origin}', '"https://other.example"') union all
select 'developer', jsonb_set(:'rec_a1'::jsonb, '{developer}', to_jsonb(:'dev_b'::text)) union all
select 'app_id', jsonb_set(:'rec_a1'::jsonb, '{app_id}', to_jsonb(:'app_cee'::text)) union all
select 'app_revision', jsonb_set(:'rec_a1'::jsonb, '{app_revision}', to_jsonb(repeat('b', 40))) union all
select 'supersedes_submission_id', jsonb_set(:'rec_a1'::jsonb, '{supersedes_submission_id}', to_jsonb(:'b1'::text)) union all
select 'predecessor_version_id', jsonb_set(:'rec_a1'::jsonb, '{predecessor_version_id}', to_jsonb(gen_random_uuid())) union all
select 'domain_proof.token_digest', jsonb_set(:'rec_a1'::jsonb, '{domain_proof,token_digest}', to_jsonb(repeat('0', 64))) union all
select 'domain_proof.proven_at', jsonb_set(:'rec_a1'::jsonb, '{domain_proof,proven_at}', '"2020-01-01T00:00:00.000Z"') union all
select 'reviewed_by', jsonb_set(:'rec_a1'::jsonb, '{reviewed_by}', to_jsonb(:'admin2'::text)) union all
select 'reviewed_at', jsonb_set(:'rec_a1'::jsonb, '{reviewed_at}', '"2020-01-01T00:00:00.000Z"') union all
select 'attestation.evidence_digest', jsonb_set(:'rec_a1'::jsonb, '{attestation,evidence_digest}', to_jsonb(repeat('9', 64))) union all
select 'attestation.target_origin', jsonb_set(:'rec_a1'::jsonb, '{attestation,target_origin}', '"https://other.example"') union all
select 'attestation.deployed_revision', jsonb_set(:'rec_a1'::jsonb, '{attestation,deployed_revision}', to_jsonb(repeat('b', 40)));
select throws_ok(format('select pg_temp.apply(%L, %L::jsonb)', :'a1', rec::text), '22023',
  'refused:review_record_drift:' || field, 'one bound input differs: ' || field) from drift;
select throws_ok(format('select pg_temp.apply(%L, %L::jsonb, gen_random_uuid(), pg_temp.rechecks(%L))', :'a1', :'rec_a1', '10 minutes'),
  'PT409', 'refused:recheck_stale', 'an apply recheck older than five minutes is refused');
select throws_ok(format($$select pg_temp.apply(%L, %L::jsonb, gen_random_uuid(),
    jsonb_set(pg_temp.rechecks(), '{apply,outcome}', '"failed"'))$$, :'a1', :'rec_a1'),
  '22023', 'refused:recheck_invalid', 'a failed recheck is refused');
select is((select count(*)::integer from atum_private.app_review_records), 0, 'no refusal stored a record');

-- Two updates that name the same accepted revision: the first acceptance wins.
select is(atum.app_submission_review(:'admin', null, :'a2a', 'accept', null) ->> 'state', 'accepted', 'A2a accepted');
select throws_ok(format('select atum.app_submission_review(%L, null, %L, %L, null)', :'admin', :'a2b', 'accept'),
  'PT409', 'app_intake:stale_revision', 'A2b names the same previous revision and gets stale_revision');
select is((select state from atum_private.app_submissions where id = :'a2b'), 'pending_review', 'A2b is unchanged');
select throws_ok(format('select pg_temp.apply(%L, %L::jsonb)', :'a1', :'rec_a1'),
  'PT409', 'refused:stale_revision', 'a later accepted revision refuses the earlier signed one');

-- Direct application of an accepted revision resolves the binding without a stage write.
savepoint direct_apply;
select pg_temp.record(:'a2a', :'ev') as accepted_record \gset
select pg_temp.apply(:'a2a', :'accepted_record') as direct_result \gset
select is((select state || ':' || app_id::text from atum_private.app_submissions where id = :'a2a'),
  'live:' || :'app_lotus', 'accepted goes directly to live with the bound app');
rollback to savepoint direct_apply;
select atum.app_submission_mark('tap', :'a2a', 'staged');
select pg_temp.record(:'a2a', :'ev') as rec_a2a \gset
select is(:'rec_a2a'::text, :'accepted_record'::text, 'staging leaves the frozen record unchanged');
select gen_random_uuid() as op1 \gset
savepoint before_apply;
select is(pg_temp.apply(:'a2a', :'rec_a2a', :'op1') ->> 'state', 'live', 'the apply lock moves staged to live');
rollback to savepoint before_apply;
select is((select count(*)::integer from atum_private.app_review_records), 0, 'a rolled-back promotion leaves no record');
select is((select state from atum_private.app_submissions where id = :'a2a'), 'staged', 'and no state change');
select is(pg_temp.apply(:'a2a', :'rec_a2a', :'op1') ->> 'reactivation', 'false', 'A2a goes live');
select is((select count(*)::integer from atum_private.app_review_records where submission_id = :'a2a'
  and review_digest = pg_temp.h(record) and record = :'rec_a2a' and review_digest = pg_temp.h(:'rec_a2a')
  and operation_id = :'op1' and authenticated_actor = session_user), 1,
  'exactly one stored record whose bytes hash to the signed digest');
select is((select array_agg(phase || ':' || outcome || ':' || (authenticated_actor = session_user)::text order by phase)
  from atum_private.app_submission_domain_rechecks where operation_id = :'op1'),
  array['apply:passed:true', 'sign:passed:true'], 'both rechecks are stored beside it');
select throws_ok(format($$update atum_private.app_review_records set operation_id = gen_random_uuid() where submission_id = %L$$, :'a2a'),
  '22023', 'app_registry_row_immutable', 'review records are insert-only');
select throws_ok($$insert into atum_private.app_review_records(review_digest, submission_id, operation_id, record, authenticated_actor)
  values (repeat('0', 64), gen_random_uuid(), gen_random_uuid(), '{}', 'x')$$, '23514', null,
  'the stored record must hash to its digest');

-- Racing withdrawal after live: recorded, never undoes the deployment.
select is(atum.app_submission_withdraw(:'dev_a', :'a2a') ->> 'state', 'live', 'a withdrawal after live keeps live state');
select ok((select withdrawal_requested_at is not null from atum_private.app_submissions where id = :'a2a'),
  'and records withdrawal_requested');

-- Rollback and reactivation with a fresh operation; a later recheck changes neither record nor digest.
select atum.app_submission_mark('tap', :'a2a', 'rolled_back');
select throws_ok(format('select pg_temp.apply(%L, %L::jsonb, %L)', :'a2a', :'rec_a2a', :'op1'),
  'PT409', 'refused:operation_conflict', 'reactivation needs a fresh operation id');
select throws_ok(format('select pg_temp.apply(%L, %L::jsonb)', :'a2a', (:'rec_a2a'::jsonb || '{"grants":{"tier":"x"}}')::text),
  '22023', 'refused:review_record_drift:stored_record', 'reactivation needs the byte-equal stored record');
select is(pg_temp.apply(:'a2a', :'rec_a2a') ->> 'reactivation', 'true', 'reactivation from rolled_back');
select is((select count(*)::integer || ':' || min(review_digest) from atum_private.app_review_records where submission_id = :'a2a'),
  '1:' || pg_temp.h(:'rec_a2a'), 'reactivation adds no record and keeps the digest');
select is((select count(*)::integer from atum_private.app_submission_domain_rechecks where submission_id = :'a2a'), 4,
  'its rechecks are recorded apart from the record');

-- A withdrawal that commits first: the lock refuses before any comparison.
select pg_temp.begin_sub(:'dev_c', 'https://cee.example', 'cee', 'c1') as c1 \gset
select pg_temp.upload_all(:'dev_c', :'c1'), pg_temp.prove(:'dev_c', :'c1');
select atum.app_submission_review(:'admin', null, :'c1', 'accept', null);
select atum.app_origin_bind_app('tap', 'https://cee.example', :'app_cee', 'cee');
select atum.app_submission_mark('tap', :'c1', 'staged');
select pg_temp.record(:'c1', :'ev') as rec_c1 \gset
select is(atum.app_submission_withdraw(:'dev_c', :'c1') ->> 'state', 'withdrawn', 'a staged submission can be withdrawn');
select throws_ok(format('select pg_temp.apply(%L, %L::jsonb)', :'c1', :'rec_c1'),
  'PT409', 'refused:submission_withdrawn', 'apply after a committed withdrawal is refused');
-- A predecessor claim that is not the pinned version is refused at stage and apply.
select pg_temp.begin_sub(:'dev_c', 'https://cee.example', 'cee', 'c2', :'c1', gen_random_uuid()) as c2 \gset
select pg_temp.upload_all(:'dev_c', :'c2'), pg_temp.prove(:'dev_c', :'c2');
select atum.app_submission_review(:'admin', null, :'c2', 'accept', null);
select throws_ok(format($$select atum.app_submission_mark('tap', %L, 'staged')$$, :'c2'),
  '22023', 'refused:review_record_drift:predecessor_version_id', 'staging refuses the wrong pinned predecessor');
select atum.app_attestation_evidence_put('tap', :'app_cee', '{"run":"c2"}') ->> 'evidence_digest' as ev_c \gset
select pg_temp.record(:'c2', :'ev_c') as rec_c2 \gset
select throws_ok(format('select pg_temp.apply(%L, %L::jsonb)', :'c2', :'rec_c2'),
  '22023', 'refused:review_record_drift:predecessor_version_id', 'a predecessor that is not the pinned version is refused');
select is((select state from atum_private.app_submissions where id = :'c2'), 'accepted', 'neither refusal advanced the submission');
select pg_temp.begin_sub(:'dev_c', 'https://cee.example', 'cee', 'c4', :'c2') as c4 \gset
select pg_temp.upload_all(:'dev_c', :'c4');
select pg_temp.prove(:'dev_c', :'c4');
select atum.app_submission_review(:'admin', null, :'c4', 'accept', null);
select atum.app_submission_mark('tap', :'c4', 'staged');

-- 10. Lists, admin reads, failures ---------------------------------------------------------
select is((select count(*)::integer from jsonb_array_elements(atum.app_submission_list(:'dev_a')) e
  where (e ->> 'id')::uuid in (select id from atum_private.app_submissions where developer = :'dev_a')),
  (select count(*)::integer from atum_private.app_submissions where developer = :'dev_a'), 'a developer lists exactly their own');
select ok(not (atum.app_submission_status(:'dev_a', :'a2a') ?| array['app_id','developer','reviewed_by','token_digest']),
  'the developer view carries no app id, developer, reviewer or token material');
select ok(atum.app_submission_admin_read(:'a2a') ?& array['developer','app_id','reviewed_by','submission','manifest','owner'],
  'the admin read is the full record');
select throws_ok($$select atum.app_submission_admin_list('nope', 10)$$, '22023', 'app_intake:invalid_request:filter', 'closed filter');
do $$ begin for i in 1..60 loop perform atum.app_intake_failure_check('failed_auth_ip', '203.0.113.9', 1); end loop; end $$;
select is(atum.app_intake_failure_check('failed_auth_ip', '203.0.113.9', 0) ->> 'allowed', 'false',
  'a source with 60 failed requests this hour is refused');
select is(atum.app_intake_failure_check('failed_auth_ip', '203.0.113.10', 0) ->> 'allowed', 'true', 'another source is not');
do $$ begin for i in 1..20 loop perform atum.app_intake_failure_check('failed_auth_key', 'keyAAAAAAAA2', 1); end loop; end $$;
select is(atum.app_intake_failure_check('failed_auth_key', 'keyAAAAAAAA2', 0) ->> 'allowed', 'false',
  'a key id with 20 failed authentications this hour is refused');

-- 11. Transfer after a fresh proof ---------------------------------------------------------
select throws_ok(format($$select atum.app_origin_transfer('tap', %L, %L, 'new owner')$$, :'lotus', :'dev_c'),
  'PT409', 'refused:transfer_proof_required', 'a transfer needs the new developer''s fresh proof');
select is((atum.app_origin_transfer('tap', :'lotus', :'dev_b', 'domain sold') ->> 'superseded')::integer, 2,
  'transfer supersedes the previous owner''s open submissions');
select is((select developer::text || '|' || transferred_from::text || '|' || transferred_authenticated_actor
    || '|' || coalesce(latest_accepted_submission::text, 'null') from atum_private.app_origin_owners where normalized_origin = :'lotus'),
  :'dev_b' || '|' || :'dev_a' || '|' || session_user || '|null', 'transfer records the actor and restarts the revision chain');
select is((select array_agg(state order by begun_at) from atum_private.app_submissions where id in (:'a1', :'a2a', :'a2b')),
  array['superseded','live','superseded'], 'A1 and A2b superseded; the live A2a is untouched');
select is(atum.app_submission_domain_verified(:'dev_b', :'b1', pg_temp.h('token:' || :'b1')) ->> 'outcome', 'verified',
  'the new owner proves directly after transfer without reissuing');
select ok((select consumed_at is not null and matched_at is null from atum_private.app_submission_challenges
  where submission_id = :'b1'), 'proving after transfer consumes the challenge and clears matched_at');

-- 12. Cleanup: expiry, byte deletion and audit retention ----------------------------------
select pg_temp.put(gen_random_uuid(), repeat('e', 64));
insert into storage.objects(id, bucket_id, name) values (gen_random_uuid(), 'app-submission-quarantine', :'a1' || '/renditions/icon-256.png');
select count(*) as rows_before from atum_private.app_submissions \gset
select count(*) as files_before from atum_private.app_submission_files \gset
select atum.app_submission_cleanup(clock_timestamp() + interval '31 days', 1000) as swept \gset
select ok((:'swept'::jsonb ->> 'expired')::integer >= 1, 'stale open submissions expire');
select is((select state from atum_private.app_submissions where id = :'b1'), 'expired', 'a review without a decision for 30 days expires');
select ok((select bool_and(name ~ '^[0-9a-f-]{36}/[0-9a-f]{64}$') from jsonb_array_elements_text(:'swept'::jsonb -> 'delete') name),
  'only <submission>/<sha256> keys are listed');
select ok((select count(*) from jsonb_array_elements_text(:'swept'::jsonb -> 'delete') name
  where split_part(name, '/', 1)::uuid = :'c1'::uuid) = 6, 'a withdrawn submission''s bytes are listed');
select ok(exists (select 1 from jsonb_array_elements_text(:'swept'::jsonb -> 'delete') name where name like '%/' || repeat('e', 64)),
  'an orphan object with no file row is listed');
select ok(not exists (select 1 from jsonb_array_elements_text(:'swept'::jsonb -> 'delete') name
  where split_part(name, '/', 1)::uuid in (:'a2a'::uuid, :'c2'::uuid, :'c4'::uuid)), 'live, accepted and staged bytes are kept');
select is((select count(*) from atum_private.app_submissions), :'rows_before'::bigint, 'submission rows are kept as audit');
select is((select count(*) from atum_private.app_submission_files), :'files_before'::bigint, 'file rows are kept as audit');
select throws_ok($$select atum.app_submission_cleanup(now(), 0)$$, '22023', 'app_intake:invalid_request:cleanup', 'bounded cleanup');

select * from finish();
rollback;
