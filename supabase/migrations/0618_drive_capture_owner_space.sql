-- W5A-VOICE-WIDGETS Lane P3: Narrow read-only owner personal Drive space lookup
-- for the internal capture file broker (PUT /internal/capture-files).
--
-- Reuses atum.drive_ingress_subject_check(issuer, subject) (0160_drive_identity)
-- so suspended, agent-bound, tombstoned, deleting, or unprovisioned principals
-- fail closed (NULL). Executable only by service_role and atum_drive_ingress.

create function atum.drive_capture_owner_space(p_owner uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  m atum_private.drive_mappings;
  facts jsonb;
begin
  if p_owner is null then
    return null;
  end if;

  select * into m
  from atum_private.drive_mappings
  where principal = p_owner
    and state = 'active'
    and opencloud_user_id is not null
    and personal_space_id is not null;

  if not found then
    return null;
  end if;

  facts := atum.drive_ingress_subject_check(m.issuer, m.subject);
  if facts->>'kind' is distinct from 'human'
     or facts->>'state' is distinct from 'active'
     or facts->>'boundAsAgent' is distinct from 'false'
     or facts->>'mappingState' is distinct from 'active' then
    return null;
  end if;

  return jsonb_build_object(
    'userId', m.opencloud_user_id,
    'spaceId', m.personal_space_id
  );
end $$;

revoke all on function atum.drive_capture_owner_space(uuid) from public, anon, authenticated;
grant execute on function atum.drive_capture_owner_space(uuid) to service_role, atum_drive_ingress;
