-- Ordinary and shared jobs already pin a provider version. Private remote jobs
-- need the same invariant before runtime selection moves to the registry.
alter table atum.private_advisory_turn_jobs
  add column invocation_app_version_id uuid references atum.app_versions(id);

create function atum_private.guard_private_advisory_version()
returns trigger language plpgsql security definer set search_path='' as $$
declare approved_version uuid;
begin
  if tg_op='UPDATE' and new.invocation_app_version_id is distinct from old.invocation_app_version_id then
    raise exception 'private_advisory_version_is_immutable' using errcode='22023';
  end if;
  if new.target_type<>'specialist' then
    if new.invocation_app_version_id is not null then
      raise exception 'private_advisory_version_invalid' using errcode='22023';
    end if;
    return new;
  end if;
  if tg_op='INSERT' or (new.status='completed' and old.status is distinct from 'completed') then
    select version.id into approved_version from atum.apps app
    join atum.app_versions version on version.id=app.active_version_id and version.app_id=app.id
    where app.id=new.app_id and app.slug=new.specialist_id and app.status='active'
      and app.advisory_context_profile='atum.turn-advisory/1'
      and version.status='approved' and version.conformance_status='passed'
    for share of app, version;
    if approved_version is null then
      raise exception 'private_advisory_version_unavailable' using errcode='55000';
    end if;
    if tg_op='INSERT' then
      if new.invocation_app_version_id is not null and new.invocation_app_version_id<>approved_version then
        raise exception 'private_advisory_version_unavailable' using errcode='55000';
      end if;
      new.invocation_app_version_id:=approved_version;
    elsif new.invocation_app_version_id is distinct from approved_version then
      raise exception 'private_advisory_version_changed' using errcode='55000';
    end if;
  end if;
  return new;
end;
$$;
revoke all on function atum_private.guard_private_advisory_version() from public,anon,authenticated,service_role;
create trigger guard_private_advisory_version before insert or update on atum.private_advisory_turn_jobs
  for each row execute function atum_private.guard_private_advisory_version();

-- Historical completed jobs remain historical. Unpinned in-flight jobs are not
-- retargeted to today's version; dispatch refuses them and the user may retry.
