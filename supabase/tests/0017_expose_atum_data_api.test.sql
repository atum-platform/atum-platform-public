begin;

create extension if not exists pgtap with schema extensions;
select plan(1);

select ok(
  exists (
    select 1
    from pg_roles role
    cross join unnest(coalesce(role.rolconfig, array[]::text[])) setting
    where role.rolname = 'authenticator'
      and setting = 'pgrst.db_schemas=public, graphql_public, atum'
  ),
  'hosted PostgREST exposes the Atum schema used by the server API'
);

select * from finish();
rollback;
