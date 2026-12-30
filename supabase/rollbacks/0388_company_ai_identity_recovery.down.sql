-- Safe only before an operator recovery has executed. A completed recovery is
-- forward-only: fence the repaired identity with the owner off switch instead
-- of restoring a revoked provider session or an old assignment epoch.
begin;
set local lock_timeout = '10s';

do $guard$
begin
  if exists(select 1 from atum_private.company_ai_session_operations where recovery_request is not null) then
    raise exception '0388 rollback refused: a Company AI recovery receipt exists';
  end if;
end
$guard$;

drop function atum.company_ai_identity_recover(text,uuid,uuid,uuid,uuid,text);
drop function atum.company_ai_identity_recovery_plan(text,uuid,uuid,uuid,uuid,text);

alter table atum_private.company_ai_session_operations
  drop constraint company_ai_session_recovery_receipt_check,
  drop column recovered_at,
  drop column recovery_result,
  drop column recovery_reason,
  drop column recovery_operator,
  drop column recovery_request;

-- Restore the exact 0321 predecessor body. This is a schema rollback only; it
-- is not an operational rollback for an identity that was already recovered.
create or replace function atum.company_ai_configure(p_actor uuid,p_company uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum_private.company_ai_agents; prior atum_private.company_ai_config_requests;
  request_id uuid; expected_revision bigint; enabled_value boolean; result_value jsonb;
begin
  if p_input is null or not atum_private.json_keys_exact(
      p_input,array['schemaVersion','requestId','expectedRevision','enabled'])
    or p_input->>'schemaVersion'<>'1' or not atum_private.json_uuid(p_input->'requestId')
    or atum_private.json_int(p_input->'expectedRevision',1,9007199254740991) is null
    or jsonb_typeof(p_input->'enabled')<>'boolean' then raise exception 'matrix_invalid'; end if;
  perform atum_private.company_role_v13(p_actor,p_company);
  perform 1 from atum_private.company_workspaces where principal=p_company and owner=p_actor for update;
  if not found then raise exception 'matrix_denied'; end if;
  request_id:=(p_input->>'requestId')::uuid;
  expected_revision:=(p_input->>'expectedRevision')::bigint;
  enabled_value:=(p_input->>'enabled')::boolean;
  perform pg_advisory_xact_lock(hashtextextended(
    'company-ai-config:'||p_actor::text||':'||request_id::text,321));
  select * into prior from atum_private.company_ai_config_requests
    where actor=p_actor and request=request_id;
  if found then
    if prior.company<>p_company or prior.input<>p_input then
      raise exception 'matrix_request_conflict' using errcode='PT409';
    end if;
    return prior.result;
  end if;
  select * into a from atum_private.company_ai_agents where company=p_company for update;
  if not found then raise exception 'matrix_unavailable' using errcode='PT503'; end if;
  if a.revision<>expected_revision then raise exception 'matrix_request_conflict' using errcode='PT409'; end if;
  if a.enabled is distinct from enabled_value then
    update atum_private.company_ai_agents set enabled=enabled_value,revision=revision+1,
      assignment_epoch=assignment_epoch+1,
      state=case when not enabled_value then 'paused'
        when state='attention' then 'attention' else 'preparing' end
      where company=p_company returning * into a;
    delete from atum_private.company_ai_leases where executor=a.executor;
    update atum_private.cloud_lease_generations set generation=generation+1 where agent=a.agent;
    update atum_private.cloud_enrollments set state='provisioning',trust='pending'
      where executor=a.executor and kind='company_ai';
    update atum_private.company_ai_channel_memberships membership set
      assignment_epoch=a.assignment_epoch,
      desired=enabled_value and exists(select 1 from atum_private.company_channels c
        where c.company=membership.company and c.id=membership.channel and c.state='active'),
      updated_at=clock_timestamp() where membership.company=p_company;
  end if;
  result_value:=atum_private.company_ai_view(p_actor,p_company);
  insert into atum_private.company_ai_config_requests(actor,request,company,input,result)
    values(p_actor,request_id,p_company,p_input,result_value);
  return result_value;
end $$;

commit;
