begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

select ok(relrowsecurity,'workspace RLS remains enabled') from pg_class
  where oid='atum_private.company_workspaces'::regclass;
select ok(not has_any_column_privilege(r,'atum_private.company_workspaces','INSERT,UPDATE')
  and not has_table_privilege(r,'atum_private.company_workspaces','DELETE'),r||' has no direct writes')
  from unnest(array['anon','authenticated','service_role']) r;
select ok(p.prosecdef and p.proconfig @> array['search_path=pg_catalog, pg_temp']
  and (select array_agg(a.grantee) from aclexplode(p.proacl) a where a.grantee<>p.proowner)
    = array['service_role'::regrole::oid],p.proname||' is service-only with pinned path')
  from pg_proc p where p.oid in ('atum.company_workspace_theme_read(uuid,uuid)'::regprocedure,
    'atum.company_workspace_theme_write(uuid,uuid,jsonb,integer[])'::regprocedure);

create temp table actors(k text primary key, id uuid);
create function pg_temp.uid(text) returns uuid language sql as $$ select id from actors where k=$1 $$;
select set_config('t0658.issuer','https://theme.invalid/'||gen_random_uuid(),true);
insert into actors select k,(atum.matrix_resolve_principal(current_setting('t0658.issuer'),k)->>'principal')::uuid
  from unnest(array['owner','admin','member','outsider']) k;
with org as (insert into atum.principals(kind) values('organization') returning id)
  insert into actors select 'company',id from org;
insert into atum_private.company_workspaces(principal,issuer,display_name,created_by,owner,onboarding_locale)
  values(pg_temp.uid('company'),current_setting('t0658.issuer'),'Theme fixture',pg_temp.uid('owner'),pg_temp.uid('owner'),'vi');
insert into atum_private.company_memberships(company,member,role,state,invited_by,accepted_at,admission_epoch)
  select pg_temp.uid('company'),id,case when k='member' then 'member' else 'admin' end,
    'active',pg_temp.uid('owner'),clock_timestamp(),1 from actors where k in ('owner','admin','member');

create function pg_temp.view_theme(actor text default 'member') returns jsonb language sql as $$
  select atum.company_workspace_theme_read(pg_temp.uid(actor),pg_temp.uid('company'))->'theme'
$$;
create function pg_temp.logo(n integer) returns void language sql as $$
  select atum.company_set_avatar(pg_temp.uid('owner'),pg_temp.uid('company'),
    jsonb_build_object('requestId',gen_random_uuid(),'operation','set_avatar','avatarUri','mxc://matrix.example/logo'||n))
$$;
-- Same selected swatch and packed sRGB values as the Shell contract fixture.
create function pg_temp.submit(actor text, patch jsonb default '{}', rgb integer[] default
  array[17262,16777215,29108,14807551,37091,15989247,8833279,1579293,37862,1517622,28591,1317666])
returns jsonb language sql as $$
  select atum.company_workspace_theme_write(pg_temp.uid(actor),pg_temp.uid('company'),
    '{"requestId":"theme-set-1","action":"set","expectedAvatarRevision":1,"expectedThemeRevision":0,
      "swatches":[{"l":0.5,"c":0.2,"h":90},{"l":0.61,"c":0.18,"h":245}],"selection":1}'::jsonb || patch,rgb)
$$;
select is(pg_temp.view_theme(),'{"avatarRevision":0,"themeRevision":0,"state":"neutral","tokens":null}'::jsonb,
  'no backfill required');
select pg_temp.logo(1);
select throws_ok($$select pg_temp.view_theme('outsider')$$,'P0001','matrix_denied','nonmember cannot read');
select throws_ok(format('select pg_temp.submit(%L)',actor),'P0001','matrix_denied',actor||' cannot set')
  from unnest(array['member','outsider']) actor;
select throws_ok(format('select pg_temp.submit(''owner'',%L)',patch),'P0001','matrix_invalid','reject '||patch)
  from unnest(array['{"tokens":{"accent":"#112233"}}','{"themeRevision":7}','{"theme_updated_by":"user"}',
    '{"swatches":[{"l":0,"c":0,"h":0,"css":"url(x)"}]}','{"swatches":[{"l":1,"c":0.5,"h":1}]}',
    '{"selection":2}','{"expectedThemeRevision":"0"}','{"requestId":"https://evil.invalid"}']) patch;
select throws_ok($$select pg_temp.submit('owner','{}',array[1])$$,'P0001','matrix_invalid','incomplete palette');
select throws_ok($$select pg_temp.submit('owner','{}',array_fill(16777216,array[12]))$$,
  'P0001','matrix_invalid','out of range RGB');
select is(pg_temp.submit('owner')->'theme','{
  "state":"derived","avatarRevision":1,"themeRevision":1,"tokens":{
    "light":{"accent":"#00436e","onAccent":"#ffffff","accentText":"#0071b4","accentSoft":"#e1f1ff",
      "focusRing":"#0090e3","sidebarWash":"#f3f9ff"},
    "dark":{"accent":"#86c8ff","onAccent":"#18191d","accentText":"#0093e6","accentSoft":"#172836",
      "focusRing":"#006faf","sidebarWash":"#141b22"}}}'::jsonb,'owner stores only fixed server tokens');
select ok(theme_updated_by=pg_temp.uid('owner') and theme_updated_at is not null and theme_avatar_revision=1
  and theme_seed='{"l":0.61,"c":0.18,"h":245,"selection":1}'::jsonb,'server provenance and selected seed only')
  from atum_private.company_workspaces where principal=pg_temp.uid('company');
select is(pg_temp.submit('owner')->'theme',pg_temp.view_theme(),'exact retry still returns current theme');
select is(pg_temp.submit('owner','{"selection":0,"expectedThemeRevision":1}')->>'error','matrix_409',
  'changed request cannot reuse journal key');
select is(pg_temp.submit('admin','{"requestId":"race"}'),
  '{"error":"matrix_409","avatarRevision":1,"themeRevision":1}'::jsonb,'competing write lost on theme revision');
select pg_temp.logo(2);
select is(pg_temp.view_theme(),'{"state":"neutral","avatarRevision":2,"themeRevision":1,"tokens":null}'::jsonb,
  'new avatar invalidates old seed without consuming theme revision');
select is(pg_temp.submit('owner')->>'error','matrix_409','avatar change invalidates even an exact retry');
select is(pg_temp.submit('admin','{"requestId":"race","expectedThemeRevision":1}'),
  '{"error":"matrix_409","avatarRevision":2,"themeRevision":1}'::jsonb,'stale logo alone conflicts');
select is(atum.company_workspace_theme_write(pg_temp.uid('admin'),pg_temp.uid('company'),
  '{"requestId":"theme-reset-1","action":"reset","expectedAvatarRevision":2,"expectedThemeRevision":1}',null)->'theme',
  '{"state":"off","avatarRevision":2,"themeRevision":2,"tokens":null}'::jsonb,'admin resets current theme');
select pg_temp.logo(3);
select is(pg_temp.view_theme(),'{"state":"off","avatarRevision":3,"themeRevision":2,"tokens":null}'::jsonb,
  'off survives a logo change');
select ok(theme_seed is null and theme_tokens is null and theme_avatar_revision is null
  and theme_updated_by=pg_temp.uid('admin'),'reset clears derived data')
  from atum_private.company_workspaces where principal=pg_temp.uid('company');
select is(pg_temp.submit('admin','{"requestId":"mono","expectedAvatarRevision":3,"expectedThemeRevision":2,
  "selection":0,"swatches":[{"l":0.5,"c":0,"h":15}]}',null)#>>'{theme,state}','neutral','monochrome is neutral');
select is(pg_temp.submit('owner','{"requestId":"empty","expectedAvatarRevision":3,"expectedThemeRevision":3,
  "selection":0,"swatches":[]}',null)#>>'{theme,themeRevision}','4','empty swatches accepted and revision advanced');
select * from finish();
rollback;
