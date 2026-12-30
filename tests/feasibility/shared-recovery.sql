-- Recover an interrupted owned group turn from the existing job, reservation
-- and provider evidence. No caller-supplied price, new attempt or model resend.
-- Unknown provider outcomes still require the existing operator correction.
-- The service can also recover an orphan by its financial record, without a
-- live device. Its group origin survives deletion of the source/job. No public
-- endpoint is exposed and normal/private managed reservations are ineligible.
create function atum_private.proof_recover_reservation(actor uuid,reservation_id uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
declare reservation atum.owner_managed_reservations%rowtype; job atum.addressed_turn_jobs%rowtype; outcome jsonb;
begin
 select * into reservation from atum.owner_managed_reservations where id=reservation_id;
 if reservation.subject_id is distinct from actor or reservation.shared_job_id is null then
  raise exception 'execution_denied' using errcode='42501'; end if;
 job:=atum_private.lock_addressed_job(reservation.shared_job_id);
 if job.status='processing' and job.lease_expires_at>clock_timestamp() then
  return jsonb_build_object('state','in_progress'); end if;
 outcome:=atum.finalize_owner_managed_unbilled_reservation(reservation_id,actor,'shared_runtime_recovery');
 if outcome->>'state'='settlement_required' then
  outcome:=atum.settle_owner_managed_provider_run(reservation_id);
 elsif outcome->>'state'='in_flight' then
  if job.id is null and reservation.expires_at>clock_timestamp() then return jsonb_build_object('state','in_progress'); end if;
  perform atum.mark_owner_managed_reconciliation(reservation_id,'shared_runtime_lost_after_dispatch');
  outcome:=jsonb_build_object('state','reconciliation_pending');
 end if;
 return outcome;
end $$;
revoke all on function atum_private.proof_recover_reservation(uuid,uuid) from public,anon,authenticated;
grant execute on function atum_private.proof_recover_reservation(uuid,uuid) to service_role;

create function atum_private.proof_recover(actor uuid,credential bytea,job_id uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
declare job atum.addressed_turn_jobs%rowtype; device uuid; outcome jsonb; reason text;
begin
 device:=atum_private.proof_device(actor,credential);
 job:=atum_private.lock_addressed_job(job_id);
 if job.user_id is distinct from actor or job.execution_venue is distinct from 'owner_device'
  or job.execution_binding->>'device' is distinct from device::text then
  raise exception 'execution_denied' using errcode='42501';
 end if;
 if job.status='completed' then
  reason:=atum_private.addressed_job_revocation_reason(job);
  if reason is not null then return jsonb_build_object('state','denied','error',reason); end if;
  if not exists(select 1 from atum.messages where id=job.terminal_reply_id and recalled_at is null) then
   return jsonb_build_object('state','failed','error','reply_unavailable'); end if;
  return jsonb_build_object('state','completed','reply_id',job.terminal_reply_id);
 end if;
 if job.shared_attempt_id is null then
  return case when job.status in ('pending','processing') then jsonb_build_object('state','retryable')
   else jsonb_build_object('state','failed','error',job.last_error_code) end;
 end if;
 if job.status='processing' and job.lease_expires_at>clock_timestamp() then
  return jsonb_build_object('state','in_progress');
 end if;
 outcome:=atum_private.proof_recover_reservation(actor,job.shared_reservation_id);
 if outcome->>'state'='in_progress' then return outcome; end if;
 reason:=case outcome->>'state'
  when 'settled' then 'provider_reply_unavailable'
  when 'released' then 'provider_unbilled'
  else 'provider_reconciliation_pending' end;
 update atum.addressed_turn_jobs set status='dead_lettered',last_error_code=reason,
  lease_token=null,lease_expires_at=null,updated_at=now() where id=job.id;
 return jsonb_build_object('state',case when reason='provider_reconciliation_pending'
  then 'reconciliation_pending' else 'failed' end,'error',reason,'settlement',outcome);
end $$;
revoke all on function atum_private.proof_recover(uuid,bytea,uuid) from public,anon,authenticated;
grant execute on function atum_private.proof_recover(uuid,bytea,uuid) to service_role;
