-- Reconcile the exact hosted-only security remediation already recorded on
-- atum-dev-isolated. Clean Atum databases do not contain Moon's legacy
-- profile_birth_data_health view, so the replay is intentionally a no-op
-- there. This timestamped file is migration-history reconciliation, not a
-- canonical four-digit Atum allocation.

do $reconciliation$
declare
  selectable_columns text;
begin
  if to_regclass('public.profile_birth_data_health') is null then
    return;
  end if;

  execute 'alter view public.profile_birth_data_health set (security_invoker = true)';
  execute 'revoke all on table public.profile_birth_data_health from public, anon, authenticated';
  select string_agg(quote_ident(attribute.attname), ', ' order by attribute.attnum)
  into selectable_columns
  from pg_attribute attribute
  where attribute.attrelid = 'public.profile_birth_data_health'::regclass
    and attribute.attnum > 0
    and not attribute.attisdropped;
  execute format(
    'revoke all privileges (%s) on table public.profile_birth_data_health from public, anon, authenticated',
    selectable_columns
  );
  execute 'grant select on table public.profile_birth_data_health to service_role';
  execute $comment$
    comment on view public.profile_birth_data_health is
      'Service-only operational health view for onboarded profile birth-data completeness and profile/self-chart drift.'
  $comment$;

  if has_table_privilege('anon', 'public.profile_birth_data_health', 'select')
     or has_table_privilege('authenticated', 'public.profile_birth_data_health', 'select')
     or has_any_column_privilege('anon', 'public.profile_birth_data_health', 'select')
     or has_any_column_privilege('authenticated', 'public.profile_birth_data_health', 'select') then
    raise exception 'profile_birth_data_health remains readable by a browser role';
  end if;

  if not has_table_privilege('service_role', 'public.profile_birth_data_health', 'select') then
    raise exception 'profile_birth_data_health is not readable by service_role';
  end if;

  if not exists (
    select 1
    from pg_class class
    join pg_namespace namespace on namespace.oid = class.relnamespace
    where namespace.nspname = 'public'
      and class.relname = 'profile_birth_data_health'
      and class.relkind = 'v'
      and coalesce(class.reloptions, array[]::text[])
        @> array['security_invoker=true']
  ) then
    raise exception 'profile_birth_data_health is not security_invoker';
  end if;
end;
$reconciliation$;
