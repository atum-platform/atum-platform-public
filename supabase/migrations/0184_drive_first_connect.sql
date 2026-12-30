-- Drive for every signed-in person (FD1, the soft launch): first-connect provisioning through
-- the ingress, and one more isolation invariant. Extends 0160 and changes none of its functions.
--
-- 1. atum.drive_ingress_provision_begin is the public ingress's second, and last, function. When
--    a person's Drive engine makes its first authenticated request and the ingress's facts say
--    "a known, active human without a mapping", the ingress records the canonical pending mapping
--    here: exactly drive_mapping_provision_begin, as the shell's POST drive/account does (one
--    mapping and one provisioning event per principal, under its per-subject advisory lock, so
--    concurrent first requests and the shell's route converge on one row). The private
--    provisioner then creates the OpenCloud account and personal space; the ingress never calls
--    Graph or CS3. It answers only the mapping's state: no principal, storage identity or
--    OpenCloud ID reaches the ingress. Someone who doesn't qualify (unknown to the platform, not
--    an active human, an agent's MAS account, malformed, or a deletion tombstone) answers
--    `refused`, and nothing is recorded.
-- 2. A published personal space belongs to exactly one mapping, a tombstone's included: the
--    ingress authorizes every space path by comparing it with personal_space_id.
begin;

create function atum.drive_ingress_provision_begin(p_issuer text, p_subject text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_mapping jsonb;
begin
  begin
    v_mapping := atum.drive_mapping_provision_begin(p_issuer, p_subject);
  exception when raise_exception then
    if sqlerrm in ('matrix_denied', 'matrix_invalid') then
      return jsonb_build_object('state', 'refused');
    end if;
    raise;
  end;
  return jsonb_build_object('state', v_mapping->>'state');
end $$;

revoke all on function atum.drive_ingress_provision_begin(text,text) from public, anon, authenticated;
grant execute on function atum.drive_ingress_provision_begin(text,text) to service_role, atum_drive_ingress;

create unique index drive_mappings_personal_space_idx on atum_private.drive_mappings (personal_space_id)
  where personal_space_id is not null;

commit;
