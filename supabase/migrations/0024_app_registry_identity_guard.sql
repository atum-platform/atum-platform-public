-- R0 registry delta: published app slugs are durable identity, and runtime
-- roles disable registry entries instead of deleting registry history.

create function atum.guard_app_identity()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.slug is distinct from old.slug then
    raise exception 'app_slug_is_immutable' using errcode = '22023';
  end if;
  return new;
end;
$$;

revoke all on function atum.guard_app_identity() from public, anon, authenticated, service_role;

create trigger apps_guard_identity
  before update of slug on atum.apps
  for each row execute function atum.guard_app_identity();

revoke delete, truncate on atum.apps from service_role;
