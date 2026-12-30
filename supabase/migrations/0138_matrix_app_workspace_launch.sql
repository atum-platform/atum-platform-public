-- Native Matrix launch intent must name the exact approved version read by main.
-- Reuse the existing owner lock and issuance body; no new launch/signing engine.
begin;
-- A live attempt is current even if the wall clock stepped backwards since a
-- cancelled attempt. The existing partial unique index allows only one live
-- principal/app row; do not infer lifecycle authority from historical time.
create or replace function atum.matrix_app_link_status(target_principal uuid,target_app_id uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
declare initiation atum.app_link_initiations; step text;
begin
  perform atum_private.require_app_owner(null,target_principal);
  select * into initiation from atum.app_link_initiations
    where principal=target_principal and app_id=target_app_id
    order by (state in ('issued','bound')) desc,issued_at desc,id desc limit 1;
  if not found then return jsonb_build_object('step','idle'); end if;
  step:=case
    when initiation.state='consumed' then 'consumed'
    when initiation.state='issued' and initiation.ticket_expires_at>clock_timestamp() then 'in_progress'
    when initiation.state='bound' and initiation.binding_expires_at>clock_timestamp() then
      case when initiation.attached_claim_id is null then 'in_progress'
        when exists(select 1 from atum.app_claims where id=initiation.attached_claim_id
          and status='pending' and expires_at>clock_timestamp()) then 'awaiting_confirmation'
        else 'incomplete' end
    else 'incomplete' end;
  return jsonb_build_object('step',step,'initiation_id',initiation.id);
end $$;
revoke all on function atum.matrix_app_link_status(uuid,uuid) from public,anon,authenticated;
grant execute on function atum.matrix_app_link_status(uuid,uuid) to service_role;

create function atum.matrix_issue_app_launch_code_for_version(
  target_principal uuid,
  target_app_id uuid,
  expected_app_version_id uuid,
  target_route_id text,
  target_desktop_generation integer,
  candidate_code_hash text,
  target_issuer text,
  target_audience text
)
returns jsonb language plpgsql security definer set search_path='' as $$
declare actual_version uuid;
begin
  if target_principal is null or target_app_id is null or expected_app_version_id is null then
    raise exception 'app_launch_invalid_request' using errcode='22023';
  end if;
  perform atum_private.require_app_owner(null::uuid,target_principal);
  -- Same ordering as the canonical issuer: principal -> identity -> app -> launch.
  perform pg_advisory_xact_lock(atum_private.app_owner_lock_key('identity',target_app_id,null::uuid,target_principal));
  select active_version_id into actual_version from atum.apps where id=target_app_id for share;
  if actual_version is distinct from expected_app_version_id then
    raise exception 'matrix_app_version_changed' using errcode='42501';
  end if;
  -- This repeats eligibility, link/receipt, route, key and owner checks and holds
  -- the app row until commit. A concurrent version replacement cannot slip in.
  return atum.matrix_issue_app_launch_code(target_principal,target_app_id,target_route_id,
    target_desktop_generation,candidate_code_hash,target_issuer,target_audience);
end;
$$;
revoke all on function atum.matrix_issue_app_launch_code_for_version(uuid,uuid,uuid,text,integer,text,text,text)
  from public,anon,authenticated;
grant execute on function atum.matrix_issue_app_launch_code_for_version(uuid,uuid,uuid,text,integer,text,text,text)
  to service_role;
commit;
