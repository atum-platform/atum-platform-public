-- 0096 shipped this function with an ambiguous request_digest reference in
-- its UPDATE assignment. Keep the deployed migration immutable and replace
-- only the affected routine on upgrade.
create or replace function atum.freeze_private_advisory_turn_request(target_job_id uuid,target_lease_token uuid,request_payload jsonb,request_digest text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare job atum.private_advisory_turn_jobs%rowtype;
begin
  select * into job from atum.private_advisory_turn_jobs where id=target_job_id for update;
  if not found or job.status<>'running' or job.lease_token is distinct from target_lease_token or job.lease_expires_at<=clock_timestamp() then return null; end if;
  if job.request_snapshot is not null then return job.request_snapshot; end if;
  if request_payload is null or jsonb_typeof(request_payload)<>'object' or request_digest !~ '^[0-9a-f]{64}$'
    or octet_length(request_payload::text)>2000000 then raise exception 'invalid_advisory_request_snapshot' using errcode='22023'; end if;
  update atum.private_advisory_turn_jobs
    set request_snapshot=request_payload,request_digest=$4,updated_at=clock_timestamp()
    where id=job.id;
  return request_payload;
end; $$;
