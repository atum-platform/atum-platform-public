-- Restores the pre-0194 handoff implementation. This reintroduces the early
-- handoff/session race; disable new enrollment before an owner-approved rollback.
create or replace function atum.cloud_enrollment_handoff(p_owner uuid,p_enrollment uuid,p_owner_device text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments;
begin
  if p_owner_device !~ '^[!-~]{1,255}$' then raise exception 'matrix_invalid'; end if;
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  select * into e from atum_private.cloud_enrollments where id=p_enrollment and owner=p_owner for update;
  if not found then raise exception 'matrix_denied'; end if;
  if e.state not in ('provisioning','awaiting_trust') then raise exception 'matrix_denied' using detail='wrong_state'; end if;
  update atum_private.cloud_enrollments set owner_device=p_owner_device,handoff_until=clock_timestamp()+interval '10 minutes',
    state='awaiting_trust',updated_at=clock_timestamp() where id=e.id returning * into e;
return jsonb_build_object('enrollment',atum_private.cloud_enrollment_json(e));
end $$;

