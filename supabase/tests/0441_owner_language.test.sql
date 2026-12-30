-- 0441: the current-owner language the cloud controller words fallback bodies in. One row per owner; an
-- explicit choice beats a reported system language and the latest explicit choice wins; the FIRST reported
-- language is kept; a value outside the five shipped languages is ignored; a changed language advances the
-- owner's cloud-enrollment change_id exactly once and a no-op writes nothing; the assignment gains only
-- ownerLanguage; erasure is explicit, reaches 0337's account-erasure step and leaves the principal in place.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

create function pg_temp.err(p_sql text) returns text language plpgsql as $$
begin execute p_sql; return 'no error';
exception when others then return sqlstate||'/'||sqlerrm||'/'; end $$;
create function pg_temp.err_detail(p_sql text) returns text language plpgsql as $$
declare d text;
begin execute p_sql; return 'no error';
exception when others then get stacked diagnostics d = pg_exception_detail; return sqlerrm||'/'||coalesce(d,''); end $$;
create function pg_temp.change_id(p_enrollment text) returns bigint language sql as $$
  select change_id from atum_private.cloud_enrollments where id=p_enrollment::uuid $$;

-- ── Fixture: offer, disclosure, controller, owners A, B (enrolled) and C, D (principals only) ──
insert into atum.cloud_trial_offers(
  version,disclosure_version,enabled,model_alias,model_micro_protons,compute_seconds,concurrent_tasks)
values(439,1,true,'default',3000,120,1);
insert into atum_private.cloud_disclosures(kind,version,active) values('cloud',1,true);
insert into atum_private.cloud_controllers(id,active,capacity)
values('43900000-0000-4000-8000-000000000001',true,6);
insert into atum_private.cloud_controller_credentials(controller,digest)
values('43900000-0000-4000-8000-000000000001',repeat('d',64));
select set_config('s.controller','43900000-0000-4000-8000-000000000001',true);
select set_config('s.a',atum.matrix_resolve_principal('https://language.test/','LANG-OWNER-A')->>'principal',true);
select set_config('s.b',atum.matrix_resolve_principal('https://language.test/','LANG-OWNER-B')->>'principal',true);
select set_config('s.c',atum.matrix_resolve_principal('https://language.test/','LANG-OWNER-C')->>'principal',true);
select set_config('s.d',atum.matrix_resolve_principal('https://language.test/','LANG-OWNER-D')->>'principal',true);
select set_config('s.a_agent',atum.matrix_assign_agent(current_setting('s.a')::uuid,
  'https://language.test/','lang-a','@lang-a:language.test')::text,true);
select set_config('s.b_agent',atum.matrix_assign_agent(current_setting('s.b')::uuid,
  'https://language.test/','lang-b','@lang-b:language.test')::text,true);
select set_config('s.req_a','43900000-0000-4000-8000-0000000000a1',true);
select set_config('s.req_b','43900000-0000-4000-8000-0000000000b1',true);
select atum.cloud_trial_decide(current_setting('s.a')::uuid,gen_random_uuid(),'accept',439,1);
select atum.cloud_trial_decide(current_setting('s.b')::uuid,gen_random_uuid(),'accept',439,1);
create temporary table s_enroll_a on commit drop as select atum.cloud_enrollment_create(
  current_setting('s.a')::uuid,jsonb_build_object('requestId',current_setting('s.req_a'),'kind','cloud',
    'agentPrincipal',current_setting('s.a_agent'),'ownerDevice','lang-a-device','disclosureVersion',1)) r;
create temporary table s_enroll_b on commit drop as select atum.cloud_enrollment_create(
  current_setting('s.b')::uuid,jsonb_build_object('requestId',current_setting('s.req_b'),'kind','cloud',
    'agentPrincipal',current_setting('s.b_agent'),'ownerDevice','lang-b-device','disclosureVersion',1)) r;
select set_config('s.a_enrollment',(select r->'enrollment'->>'enrollmentId' from s_enroll_a),true);
select set_config('s.b_enrollment',(select r->'enrollment'->>'enrollmentId' from s_enroll_b),true);

-- 0333's output before any language: 0441 is the only thing that changes this function.
create temporary table s_baseline on commit drop as
  select atum.cloud_controller_assignments(current_setting('s.controller')::uuid,repeat('d',64),null) feed;
select ok(exists(select 1 from jsonb_array_elements((select feed from s_baseline)->'assignments') item
    where item->>'ownerPrincipal'=current_setting('s.a') and item->>'executorId' is not null),
  'fixture: both owners have a controller assignment');

-- ── Shape and privileges ──
select has_table('atum_private','owner_languages','the owner-keyed table exists');
select is((select string_agg(column_name,',' order by ordinal_position) from information_schema.columns
    where table_schema='atum_private' and table_name='owner_languages'),'owner,language,source',
  'exactly owner, language and source: no timestamp, history or per-device column');
select ok((select relrowsecurity from pg_class where oid='atum_private.owner_languages'::regclass),
  'RLS is enabled');
select ok(not exists(select 1 from unnest(array['public','anon','authenticated','service_role']) r
    where has_table_privilege(r,'atum_private.owner_languages','SELECT')
      or has_table_privilege(r,'atum_private.owner_languages','INSERT')
      or has_table_privilege(r,'atum_private.owner_languages','UPDATE')
      or has_table_privilege(r,'atum_private.owner_languages','DELETE')),
  'every role is revoked from the table directly');
select ok((select exists(select 1 from pg_constraint where conrelid='atum_private.owner_languages'::regclass
    and contype='f' and confrelid='atum.principals'::regclass)),'owner references atum.principals');
select is(left(pg_temp.err(format($q$insert into atum_private.owner_languages(owner,language,source)
    values(%L,'fr','explicit')$q$,current_setting('s.a'))),5),'23514','a language outside the five fails');
select is(left(pg_temp.err(format($q$insert into atum_private.owner_languages(owner,language,source)
    values(%L,'zh-Hant','explicit')$q$,current_setting('s.a'))),5),'23514','the wire id is lowercase zh-hant');
select is(left(pg_temp.err(format($q$insert into atum_private.owner_languages(owner,language,source)
    values(%L,'en','guess')$q$,current_setting('s.a'))),5),'23514','the source is a closed set');

select has_function('atum','owner_language_report',array['uuid','text','text'],'the report function exists');
select has_function('atum','owner_language_erase',array['uuid'],'the erase function exists');
select ok(has_function_privilege('service_role','atum.owner_language_report(uuid,text,text)','EXECUTE')
    and not exists(select 1 from unnest(array['public','anon','authenticated']) r
      where has_function_privilege(r,'atum.owner_language_report(uuid,text,text)'::regprocedure,'EXECUTE')),
  'only service_role may report a language');
select ok(has_function_privilege('service_role','atum.owner_language_erase(uuid)','EXECUTE')
    and not exists(select 1 from unnest(array['public','anon','authenticated']) r
      where has_function_privilege(r,'atum.owner_language_erase(uuid)'::regprocedure,'EXECUTE')),
  'only service_role may erase a language');
select ok((select prosecdef and proconfig='{"search_path=pg_catalog, pg_temp"}' from pg_proc
    where oid='atum.owner_language_report(uuid,text,text)'::regprocedure),
  'the report is security definer with the pinned search path');
select ok((select prosecdef and proconfig='{"search_path=pg_catalog, pg_temp"}' from pg_proc
    where oid='atum.owner_language_erase(uuid)'::regprocedure),
  'the erase is security definer with the pinned search path');

-- ── Reported: the FIRST confirmed supported language is kept ──
-- change_id comes from one sequence shared by every enrollment, so "exactly once" is one nextval of it.
select set_config('s.seq_before',(select last_value::text from atum_private.cloud_enrollments_change_id_seq),true);
set local role service_role;
select atum.owner_language_report(current_setting('s.a')::uuid,'en','reported') as first \gset
reset role;
select is(:'first'::text,'en','the first reported language is stored and returned');
select is((select row(language,source) from atum_private.owner_languages where owner=current_setting('s.a')::uuid),
  row('en'::text,'reported'::text),'it is stored as reported');
select is(pg_temp.change_id(current_setting('s.a_enrollment')),current_setting('s.seq_before')::bigint+1,
  'a first report advances the enrollment change_id exactly once');

select set_config('s.change_before',pg_temp.change_id(current_setting('s.a_enrollment'))::text,true);
select set_config('s.updated_before',(select updated_at::text from atum_private.cloud_enrollments
  where id=current_setting('s.a_enrollment')::uuid),true);
set local role service_role;
select atum.owner_language_report(current_setting('s.a')::uuid,'en','reported') as same \gset
select atum.owner_language_report(current_setting('s.a')::uuid,'ja','reported') as later \gset
reset role;
select is(:'same'::text,'en','a same-language re-send returns the stored language');
select is(:'later'::text,'en','a later reported language does not replace the first: the stored one is returned');
select is((select language from atum_private.owner_languages where owner=current_setting('s.a')::uuid),'en',
  'the first reported language is still stored');
select is(pg_temp.change_id(current_setting('s.a_enrollment')),current_setting('s.change_before')::bigint,
  'neither re-send advances change_id');
select is((select updated_at::text from atum_private.cloud_enrollments
    where id=current_setting('s.a_enrollment')::uuid),current_setting('s.updated_before'),
  'and neither writes the enrollment at all');

-- ── Explicit: beats a report, and the latest explicit choice wins ──
set local role service_role;
select atum.owner_language_report(current_setting('s.a')::uuid,'ja','explicit') as chosen \gset
reset role;
select is(:'chosen'::text,'ja','an explicit choice replaces a reported language');
select is((select row(language,source) from atum_private.owner_languages where owner=current_setting('s.a')::uuid),
  row('ja'::text,'explicit'::text),'and is stored as explicit');
select is(pg_temp.change_id(current_setting('s.a_enrollment')),current_setting('s.change_before')::bigint+1,
  'a changed language advances change_id exactly once');

select set_config('s.change_before',pg_temp.change_id(current_setting('s.a_enrollment'))::text,true);
set local role service_role;
select atum.owner_language_report(current_setting('s.a')::uuid,'vi','reported') as guess \gset
select atum.owner_language_report(current_setting('s.a')::uuid,'ja','explicit') as again \gset
reset role;
select is(:'guess'::text,'ja','a reported language never overwrites an explicit choice: the choice is returned');
select is(:'again'::text,'ja','a repeated explicit choice is accepted');
select is((select row(language,source) from atum_private.owner_languages where owner=current_setting('s.a')::uuid),
  row('ja'::text,'explicit'::text),'the explicit choice is intact');
select is(pg_temp.change_id(current_setting('s.a_enrollment')),current_setting('s.change_before')::bigint,
  'neither a guess nor a repeated choice advances change_id');

set local role service_role;
select atum.owner_language_report(current_setting('s.a')::uuid,'zh-hant','explicit') as latest \gset
reset role;
select is(:'latest'::text,'zh-hant','the latest explicit choice wins, in the desktop''s lowercase wire id');
select is(pg_temp.change_id(current_setting('s.a_enrollment')),current_setting('s.change_before')::bigint+1,
  'and advances change_id once');
select is((select count(*) from atum_private.owner_languages where owner=current_setting('s.a')::uuid),1::bigint,
  'one row per owner');

-- Every one of the five shipped languages is accepted as an explicit choice.
set local role service_role;
select string_agg(atum.owner_language_report(current_setting('s.a')::uuid,l,'explicit'),',' order by n) as five
  from unnest(array['en','vi','ja','zh','zh-hant']) with ordinality as t(l,n) \gset
reset role;
select is(:'five'::text,'en,vi,ja,zh,zh-hant','all five shipped languages are accepted');

-- Promoting a reported language to explicit is bookkeeping: the language is unchanged, so no wake-up.
set local role service_role;
select atum.owner_language_report(current_setting('s.b')::uuid,'en','reported') as b_first \gset
reset role;
select set_config('s.b_change',pg_temp.change_id(current_setting('s.b_enrollment'))::text,true);
set local role service_role;
select atum.owner_language_report(current_setting('s.b')::uuid,'en','explicit') as b_promote \gset
reset role;
select is(:'b_promote'::text,'en','the same language promoted to explicit is accepted');
select is((select source from atum_private.owner_languages where owner=current_setting('s.b')::uuid),'explicit',
  'the source becomes explicit');
select is(pg_temp.change_id(current_setting('s.b_enrollment')),current_setting('s.b_change')::bigint,
  'but the controller is not woken: the language did not change');

-- An explicit choice that arrives before any report is never replaced by a later report.
set local role service_role;
select atum.owner_language_report(current_setting('s.c')::uuid,'ja','explicit') as c_first \gset
select atum.owner_language_report(current_setting('s.c')::uuid,'en','reported') as c_later \gset
reset role;
select is(:'c_first'::text,'ja','an explicit choice with no prior row is stored');
select is(:'c_later'::text,'ja','and a later report returns it unchanged');

-- ── Closed sets, boundaries and denials ──
select set_config('s.change_before',pg_temp.change_id(current_setting('s.a_enrollment'))::text,true);
set local role service_role;
select coalesce(atum.owner_language_report(current_setting('s.a')::uuid,'fr','explicit'),'<null>') as french \gset
select coalesce(atum.owner_language_report(current_setting('s.a')::uuid,'zh-Hant','explicit'),'<null>') as mixed \gset
select coalesce(atum.owner_language_report(current_setting('s.a')::uuid,'zh-CN','explicit'),'<null>') as region \gset
select coalesce(atum.owner_language_report(current_setting('s.a')::uuid,'','explicit'),'<null>') as empty \gset
select coalesce(atum.owner_language_report(current_setting('s.a')::uuid,null,'explicit'),'<null>') as missing \gset
select coalesce(atum.owner_language_report(current_setting('s.a')::uuid,'en','guess'),'<null>') as badsource \gset
select coalesce(atum.owner_language_report(current_setting('s.a')::uuid,'en',null),'<null>') as nosource \gset
reset role;
select is(:'french'::text,'<null>','an unsupported language is ignored and nothing is kept');
select is(:'mixed'::text,'<null>','a mixed-case id is not the wire id');
select is(:'region'::text,'<null>','a region tag is not a shipped language');
select is(:'empty'::text,'<null>','an empty value is ignored');
select is(:'missing'::text,'<null>','a missing language is ignored');
select is(:'badsource'::text,'<null>','an unknown source is ignored');
select is(:'nosource'::text,'<null>','a missing source is ignored');
select is((select language from atum_private.owner_languages where owner=current_setting('s.a')::uuid),'zh-hant',
  'none of the refused values changed the stored language');
select is(pg_temp.change_id(current_setting('s.a_enrollment')),current_setting('s.change_before')::bigint,
  'and none of them advanced change_id');
select is(pg_temp.err_detail(format($q$select atum.owner_language_report(null,'en','explicit')$q$)),
  'matrix_invalid/','a null owner is invalid');
select is(pg_temp.err_detail(format($q$select atum.owner_language_report(%L,'en','explicit')$q$,gen_random_uuid())),
  'matrix_denied/','an unknown owner is refused');

-- ── Assignments: only an owner with a stored language gains the field ──
create temporary table s_after on commit drop as
  select atum.cloud_controller_assignments(current_setting('s.controller')::uuid,repeat('d',64),null) feed;
select is((select item - 'ownerLanguage' - 'changeId' from jsonb_array_elements((select feed from s_after)->'assignments') item
    where item->>'ownerPrincipal'=current_setting('s.a')),
  (select item - 'changeId' from jsonb_array_elements((select feed from s_baseline)->'assignments') item
    where item->>'ownerPrincipal'=current_setting('s.a')),
  'a reported owner''s assignment gains only ownerLanguage');
select is((select item->>'ownerLanguage' from jsonb_array_elements((select feed from s_after)->'assignments') item
    where item->>'ownerPrincipal'=current_setting('s.a')),'zh-hant','and the field is the stored language');
select is((select item->>'ownerLanguage' from jsonb_array_elements((select feed from s_after)->'assignments') item
    where item->>'ownerPrincipal'=current_setting('s.b')),'en','each owner gets their own language: no cross-owner bleed');
-- An owner with no row keeps a byte-identical assignment, so the controller keeps its configured default.
delete from atum_private.owner_languages where owner=current_setting('s.b')::uuid;
create temporary table s_cleared on commit drop as
  select atum.cloud_controller_assignments(current_setting('s.controller')::uuid,repeat('d',64),null) feed;
select ok(not exists(select 1 from jsonb_array_elements((select feed from s_cleared)->'assignments') item
    where item->>'ownerPrincipal'=current_setting('s.b') and item ? 'ownerLanguage'),
  'an owner with no stored language carries no ownerLanguage key');
select is((select item - 'changeId' from jsonb_array_elements((select feed from s_cleared)->'assignments') item
    where item->>'ownerPrincipal'=current_setting('s.b')),
  (select item - 'changeId' from jsonb_array_elements((select feed from s_baseline)->'assignments') item
    where item->>'ownerPrincipal'=current_setting('s.b')),
  'and their assignment is byte-identical to 0333''s output');
select throws_ok(format($q$select atum.cloud_controller_assignments(%L,repeat('0',64),null)$q$,current_setting('s.controller')),
  'matrix_denied','a wrong controller credential reads nothing');

-- ── Direct reads are closed; anon and authenticated cannot execute ──
set local role authenticated;
select is(left(pg_temp.err($$select language from atum_private.owner_languages$$),5),'42501',
  'authenticated cannot read the table directly');
select is(left(pg_temp.err(format($q$select atum.owner_language_report(%L,'en','explicit')$q$,current_setting('s.a'))),5),
  '42501','authenticated cannot execute the report');
select is(left(pg_temp.err(format($q$select atum.owner_language_erase(%L)$q$,current_setting('s.a'))),5),
  '42501','authenticated cannot execute the erase');
reset role;
set local role anon;
select is(left(pg_temp.err($$select language from atum_private.owner_languages$$),5),'42501',
  'anon cannot read the table directly');
select is(left(pg_temp.err(format($q$select atum.owner_language_report(%L,'en','explicit')$q$,current_setting('s.a'))),5),
  '42501','anon cannot execute the report');
reset role;
set local role service_role;
select is(left(pg_temp.err($$select language from atum_private.owner_languages$$),5),'42501',
  'even service_role cannot read the table directly');
reset role;

-- ── Explicit erasure with a retained (tombstoned) principal ──
update atum.principals set state='suspended' where id=current_setting('s.a')::uuid;
set local role service_role;
select atum.owner_language_report(current_setting('s.d')::uuid,'vi','explicit') as seed_d \gset
select atum.owner_language_erase(current_setting('s.a')::uuid) as erased \gset
select atum.owner_language_erase(current_setting('s.a')::uuid) as erased_again \gset
reset role;
select ok(:'erased'::boolean,'erasure removes a stored row');
select ok(not exists(select 1 from atum_private.owner_languages where owner=current_setting('s.a')::uuid),
  'the owner has no language row after erasure');
select ok(exists(select 1 from atum.principals where id=current_setting('s.a')::uuid),
  'the principal is retained as a tombstone');
select ok(not :'erased_again'::boolean,'a repeated erasure reports nothing removed');
select is((select language from atum_private.owner_languages where owner=current_setting('s.d')::uuid),'vi',
  'another owner''s language is untouched');

-- ── 0337's account-erasure step reaches the language row ──
insert into atum_private.apple_account_tokens(environment,app_account_token,owner)
values('sandbox','44100000-0000-4000-8000-000000000099',current_setting('s.c')::uuid);
update atum.principals set state='suspended' where id=current_setting('s.c')::uuid;
select is(atum_private.operator_erase_account_provider_location_state(current_setting('s.c')::uuid),true,
  'the operator account-erasure step reports the language row as owned state');
select ok(not exists(select 1 from atum_private.owner_languages where owner=current_setting('s.c')::uuid),
  'and removes it');
select ok(exists(select 1 from atum_private.apple_account_tokens
  where app_account_token='44100000-0000-4000-8000-000000000099'
    and owner is null and tombstoned_at is not null),
  'language account erasure preserves Apple token tombstoning');
select is(atum_private.operator_erase_account_provider_location_state(current_setting('s.c')::uuid),false,
  'repeating it is an idempotent no-op');
select is(pg_temp.err_detail(format($q$select atum_private.operator_erase_account_provider_location_state(%L)$q$,
    current_setting('s.d'))),'matrix_denied/','it still refuses an account that is not fenced out of active state');
select ok(not has_function_privilege('service_role',
    'atum_private.operator_erase_account_provider_location_state(uuid)','EXECUTE')
  and not has_function_privilege('public',
    'atum_private.operator_erase_account_provider_location_state(uuid)','EXECUTE'),
  'the aggregate eraser stays reachable only by the direct database operator');

select * from finish();
rollback;
