-- Rollback 0604: restore 0557/0433 unattended managed fallback behavior.
begin;
set local lock_timeout='10s';

create or replace function atum_private.matrix_model_apply_grant(p_result jsonb,p_invocation uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare g atum_private.cloud_model_grants; unattended boolean; resolved jsonb;
begin
  select * into strict g from atum_private.cloud_model_grants where invocation=p_invocation for update;
  perform pg_advisory_xact_lock_shared(hashtextextended('atum.model-choice:'||g.agent::text,0));
  if exists(select 1 from atum_private.matrix_subscription_model_choices
    where owner=g.owner and agent=g.agent and provider='openrouter_free') then
    raise exception 'matrix_denied' using detail='native_s2_required';
  end if;
  if exists(select 1 from atum_private.matrix_chatgpt_model_choices where owner=g.owner and agent=g.agent)
    or exists(select 1 from atum_private.matrix_subscription_model_choices where owner=g.owner and agent=g.agent) then
    unattended:=exists(select 1 from atum_private.cloud_occurrences where id=p_invocation)
      or exists(select 1 from atum_private.cloud_agent_queue q join atum.matrix_invocations i on i.fence=p_invocation
        where q.agent_principal=g.agent and q.room_id=i.room and q.event_id=i.event and q.origin_kind='schedule');
    if unattended then return atum_private.matrix_model_apply_managed_fallback(p_result,p_invocation,'unattended'); end if;
    resolved:=atum_private.matrix_model_grant_resolve(g.owner,g.agent);
    if resolved->>'state' is distinct from 'active' then
      return atum_private.matrix_model_apply_managed_fallback(p_result,p_invocation,'subscription_unavailable');
    end if;
  end if;
  return atum_private.matrix_model_apply_grant_pre_0433(p_result,p_invocation);
end $$;

create or replace function atum.cloud_controller_model_fallback(p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare g atum_private.cloud_model_grants; token text; result jsonb; b atum.cloud_admission_reservations; owner_id uuid; resolved jsonb;
begin
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest) then raise exception 'matrix_denied'; end if;
  if p_input is null or jsonb_typeof(p_input)<>'object' or
    (select array_agg(k order by k) from jsonb_object_keys(p_input) k) <> array['executorId','invocationId','leaseToken','reason','token'] or
    p_input->>'executorId' is distinct from p_executor::text or coalesce(p_input->>'token','') !~ '^[A-Za-z0-9_-]{43}$' or
    coalesce(p_input->>'reason','') not in ('subscription_unavailable','subscription_grant_invalid','subscription_refused','subscription_timeout','subscription_rate_limited')
    then raise exception 'matrix_invalid'; end if;
  select owner into owner_id from atum_private.cloud_model_grants where invocation=(p_input->>'invocationId')::uuid;
  if owner_id is null or not atum_private.cloud_owner_serial(owner_id) then raise exception 'matrix_denied'; end if;
  select * into g from atum_private.cloud_model_grants where invocation=(p_input->>'invocationId')::uuid
    and controller=p_controller and executor=p_executor and lease_token=(p_input->>'leaseToken')::uuid for update;
  if not found or g.model_source not in ('chatgpt_plan','opencode_go') or g.expires_at<=clock_timestamp()
    or not atum_private.cloud_digest_equal(g.token_digest,encode(extensions.digest(p_input->>'token','sha256'),'hex')) then
    raise exception 'matrix_denied' using detail='wrong_state'; end if;
  select * into strict b from atum.cloud_admission_reservations where id=g.reservation for update;
  if b.state<>'open' or b.subscription_fallback_reason is not null then raise exception 'matrix_denied' using detail='wrong_state'; end if;
  if g.stopped_at is not null then
    resolved:=atum_private.matrix_model_grant_resolve(g.owner,g.agent);
    if resolved->>'state'='active' and
      ((g.model_source='chatgpt_plan' and resolved->>'source'='chatgpt_plan'
        and (resolved->>'relayRevision')::bigint=g.relay_revision)
      or (g.model_source='opencode_go' and resolved->>'source'='opencode_go'
        and (resolved->>'connectionRevision')::bigint=g.subscription_connection_revision)) then
      raise exception 'matrix_denied' using detail='wrong_state';
    end if;
  end if;
  token:=replace(translate(encode(extensions.gen_random_bytes(32),'base64'),'+/','-_'),'=','');
  -- Connection disable stops subscription tokens too. Rotate that token and recheck the
  -- actual turn Stop/enrollment/lease ledgers below; subscription revocation alone is not a turn Stop.
  update atum_private.cloud_model_grants set token_digest=encode(extensions.digest(token,'sha256'),'hex'),stopped_at=null where invocation=g.invocation;
  result:=jsonb_build_object('invocationId',g.invocation,'state','dispatched','expiresAt',floor(extract(epoch from g.expires_at)*1000),
    'grants',jsonb_build_object('model',jsonb_build_object('token',token)),
    'budget',jsonb_build_object('reservationId',b.id,'funding',b.funding,'ceilingMicroProtons',b.ceiling_micro_protons,
      'computeSeconds',b.compute_seconds,'firstAdmission',false));
  result:=atum_private.matrix_model_apply_managed_fallback(result,g.invocation,p_input->>'reason');
  -- Native live check includes lease/Stop/access/Google/policy; gateway will check again per call.
  if atum.cloud_model_grant_check(encode(extensions.digest(token,'sha256'),'hex'),p_controller,p_credential_digest)->>'state' is distinct from 'active' then
    raise exception 'matrix_denied' using detail='stale_term'; end if;
  return result;
end $$;

create or replace function atum.matrix_agent_job_occurrence(p_owner uuid,p_assistant uuid,p_input jsonb,
  p_signer_key_id text,p_signature_valid boolean)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum.assistants; p atum_private.agent_home_placements; e record; verdict jsonb; result jsonb; reason text;
begin
  if not atum_private.json_keys_exact(p_input,array['meta','home','request'])
    or p_input#>>'{meta,signer}' is distinct from 'mac_executor'
    or p_input#>>'{meta,signerKeyId}' is distinct from p_signer_key_id
    or not coalesce(p_signature_valid,false)
    or p_input#>>'{request,operation}' not in ('claim','dispatch','complete','published')
    or (p_input#>>'{request,operation}' in ('claim','dispatch') and p_input#>>'{request,leaseToken}' is distinct from p_input#>>'{home,leaseId}')
  then raise exception 'matrix_denied' using detail='request_invalid'; end if;
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  select * into a from atum.assistants where id=p_assistant and owner_principal=p_owner and status='active';
  if not found then raise exception 'matrix_denied'; end if;
  select * into p from atum_private.agent_home_placements
    where owner_principal=p_owner and agent_principal=a.principal for update;
  if not found or p.location_kind<>'mac'
    or p.location_device_service_id::text is distinct from p_input#>>'{meta,deviceServiceId}'
  then return jsonb_build_object('profile','atum.mac-job-fire/1','code','lease_lost','detail',jsonb_build_object('kind','placement_authority','reason','wrong_signer_location')); end if;
  -- Use D1's existing operation-free fence predicate; this does not publish anything.
  perform 1 from atum_private.matrix_executor_leases where agent=a.principal for share;
  verdict:=atum.agent_home_authority_admit(p_owner,a.principal,'unledgered_publication',
    p_input->'home',p_signer_key_id,p_signature_valid);
  if verdict->>'outcome' is distinct from 'accepted' then
    return jsonb_build_object('profile','atum.mac-job-fire/1','code',case when verdict->>'reason' in ('stale_home_epoch','stale_executor_term','wrong_lease','lease_expired','wrong_signer_location','move_in_progress') then 'lease_lost' else verdict->>'reason' end,'detail',jsonb_build_object('kind','placement_authority','reason',verdict->>'reason'));
  end if;
  select * into e from atum_private.agent_home_current_executor(p_owner,a.principal);
  result:=atum_private.job_occurrence(p_owner,a.principal,e.executor,null,null,p_input->'request');
  if result#>'{grants,model}' is not null then
    result:=atum_private.matrix_model_apply_grant(result,(result->>'occurrenceId')::uuid);
  end if;
  return result;
exception when raise_exception then
 get stacked diagnostics reason=pg_exception_detail;
 if reason in ('stale_home_epoch','stale_executor_term','wrong_lease','lease_expired','wrong_signer_location','move_in_progress','lease_lost') then
   return jsonb_build_object('profile','atum.mac-job-fire/1','code','lease_lost',
     'detail',jsonb_build_object('kind','placement_authority','reason',reason));
 end if;
 raise;
end $$;

revoke all on function atum_private.matrix_model_apply_grant(jsonb,uuid),
  atum.cloud_controller_model_fallback(uuid,text,uuid,jsonb),
  atum.matrix_agent_job_occurrence(uuid,uuid,jsonb,text,boolean)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.cloud_controller_model_fallback(uuid,text,uuid,jsonb),
  atum.matrix_agent_job_occurrence(uuid,uuid,jsonb,text,boolean) to service_role;

drop function if exists atum_private.cloud_invocation_unattended(uuid,uuid);

commit;
