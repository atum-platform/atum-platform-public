-- Harness-only proof: fixtures captured before and after applying 0432.
begin;
set local role service_role;
set local search_path=public,extensions;
select plan(7);
create function pg_temp.f(text) returns uuid language sql as $$ select value::uuid from public.cos_profile_fixture where key=$1 $$;
select is(atum.company_ai_profile_read(pg_temp.f('owner'),pg_temp.f('company'))->>'displayName','SKINEXA CoS',
 'populated upgrade backfills the existing company CoS, preserving casing');
select is(atum.company_private_cos_profile_read(pg_temp.f('member'),pg_temp.f('company'))->>'displayName','SKINEXA CoS',
 'pre-existing private CoS pair inherits the backfilled name');
select ok((select count(*)=2 and bool_and(pre.agent=post.agent) from public.cos_profile_pre pre join public.cos_profile_post post using(company)),
 'upgrade retains both populated CoS identities');
select is((select display_name from public.cos_profile_post where company=pg_temp.f('retired')),'Chief of Staff',
 'retired company is not renamed');
select ok((select bool_and(pre.welcomes=post.welcomes and pre.greetings=post.greetings)
 from public.cos_profile_pre pre join public.cos_profile_post post using(company)),
 'upgrade creates no welcome or private greeting for active or retired companies');
select ok((select not post.welcome_publishable and pre.welcome_state=post.welcome_state
 from public.cos_profile_pre pre join public.cos_profile_post post using(company) where company=pg_temp.f('retired')),
 'retired company pending welcome stays unchanged and is not publishable');
select ok((select count(*)=3 and bool_and(b.body_md5=md5(p.prosrc)) from public.cos_private_legacy_bodies b
 join pg_proc p on p.oid=to_regprocedure(b.signature)),'B1 deployed private controller seam bodies remain byte-identical');
select * from finish();
rollback;
