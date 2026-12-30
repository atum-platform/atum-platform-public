-- Additive `apple_pim` device-service scope for `spec/apple-mac/v1` (AtumAppleBridge).
--
-- Extends ONLY the `atum_private.device_services.scopes` check constraint and
-- `atum.device_service_enroll(uuid, jsonb, boolean)` scope validation to permit
-- `'apple_pim'` alongside the four legacy scopes (`'terminal'`, `'files'`,
-- `'computer'`, `'send_file'`).
--
-- Zero changes to existing rows, existing 4-scope behavior, native-SSH
-- `'terminal'` enforcement (`atum_private.device_native_ssh`), frozen `0670`
-- hot-path functions, or I1A Andy canary functions.
--
-- Rollback: supabase/rollbacks/0671_apple_pim_device_scope.down.sql
begin;
set local lock_timeout = '5s';

alter table atum_private.device_services
  drop constraint if exists device_services_scopes_check,
  add constraint device_services_scopes_check
    check (
      cardinality(scopes) between 1 and 5
      and scopes <@ array['terminal', 'files', 'computer', 'send_file', 'apple_pim']::text[]
    );

create or replace function atum.device_service_enroll(
  p_owner uuid,
  p_body jsonb,
  p_previous_verified boolean
) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  d atum_private.device_services;
  v_id uuid;
  v_identity bytea;
  v_approval bytea;
  v_epoch integer;
  v_scopes text[];
  v_keys text[];
  v_now timestamptz := clock_timestamp();
  v_matrix jsonb := p_body->'matrix';
begin
  -- Shapes first, in separate steps: a missing field is never a NULL that slips past an IF.
  if p_body is null or jsonb_typeof(p_body) is distinct from 'object' or jsonb_typeof(v_matrix) is distinct from 'object'
    or p_previous_verified is null then raise exception 'matrix_invalid' using detail='invalid'; end if;
  if exists(select 1 from jsonb_object_keys(p_body) k where k not in ('deviceServiceId','displayName','platform','osVersion','identityKey',
      'approvalKey','matrix','enrollmentEpoch','scopes','controllerKeys','issuedAt','previousApprovalKid'))
    or exists(select 1 from jsonb_object_keys(v_matrix) k where k not in ('userId','deviceId','fingerprint'))
    or coalesce(p_body->>'deviceServiceId','') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
    or p_body->>'platform' is distinct from 'macos' or jsonb_typeof(p_body->'enrollmentEpoch') is distinct from 'number'
    or jsonb_typeof(p_body->'scopes') is distinct from 'array' or jsonb_typeof(p_body->'controllerKeys') is distinct from 'array'
    or jsonb_typeof(p_body->'issuedAt') is distinct from 'number'
    or (p_body ? 'previousApprovalKid' and coalesce(p_body->>'previousApprovalKid','') !~ '^[A-Za-z0-9_-]{43}$')
  then raise exception 'matrix_invalid' using detail='invalid'; end if;
  v_id := (p_body->>'deviceServiceId')::uuid;
  v_identity := atum_private.p256_spki(p_body->>'identityKey');
  v_approval := atum_private.p256_spki(p_body->>'approvalKey');
  v_epoch := case when (p_body->>'enrollmentEpoch') ~ '^[1-9][0-9]{0,8}$' then (p_body->>'enrollmentEpoch')::integer end;
  select array_agg(value order by ordinality) into v_scopes from jsonb_array_elements_text(p_body->'scopes') with ordinality;
  select array_agg(value order by ordinality) into v_keys from jsonb_array_elements_text(p_body->'controllerKeys') with ordinality;
  if v_identity is null or v_approval is null or v_epoch is null or v_identity = v_approval or v_scopes is null or v_keys is null
    or cardinality(v_scopes) not between 1 and 5
    or not v_scopes <@ array['terminal','files','computer','send_file','apple_pim']::text[]
    or (select count(distinct s) from unnest(v_scopes) s) <> cardinality(v_scopes)
    or cardinality(v_keys) not between 1 and 8 or (select count(distinct k) from unnest(v_keys) k) <> cardinality(v_keys)
    or exists(select 1 from unnest(v_keys) k where k !~ '^[A-Za-z0-9_-]{43}$')
    or coalesce(p_body->>'displayName','') = '' or char_length(p_body->>'displayName') > 64 or p_body->>'displayName' ~ '[\x00-\x1F\x7F]'
    or coalesce(p_body->>'osVersion','') !~ '^[0-9]+(\.[0-9]+)*$' or length(p_body->>'osVersion') > 32
    or coalesce(v_matrix->>'userId','') !~ '^@[!-9;-~]+:[!-~]+$' or length(v_matrix->>'userId') > 1024
    or coalesce(v_matrix->>'deviceId','') !~ '^[!-~]{1,255}$' or coalesce(v_matrix->>'fingerprint','') !~ '^[A-Za-z0-9+/]{43}$'
  then raise exception 'matrix_invalid' using detail='invalid'; end if;
  -- One owner's registry changes serially; the advisory lock precedes every row lock.
  perform pg_advisory_xact_lock(hashtextextended('atum.device-services:'||p_owner::text,0));
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  if exists(select 1 from unnest(v_keys) k where not exists(select 1 from atum_private.cloud_controller_signing_keys c
      where c.key_id=k and c.state='active')) then raise exception 'matrix_invalid' using detail='unknown_controller_key'; end if;
  select * into d from atum_private.device_services where device_service_id=v_id for update;
  if found and d.owner_principal<>p_owner then raise exception 'matrix_conflict' using errcode='PT409',detail='enrollment_conflict'; end if;
  if found and d.state='revoked' then raise exception 'matrix_denied' using detail='revoked'; end if;
  if found and d.enrollment_epoch=v_epoch and d.identity_key_id=atum_private.key_id(v_identity)
      and d.approval_key_id=atum_private.key_id(v_approval) and d.matrix_device_id=v_matrix->>'deviceId' then
    -- A repeat of the request that made this row (a lost response): the same answer.
    return jsonb_build_object('outcome',case when v_epoch=1 then 'enrolled' else 'rotated' end,'record',atum_private.device_service_json(d));
  end if;
  if not found then
    if v_epoch<>1 or p_body ? 'previousApprovalKid' then raise exception 'matrix_denied' using detail='rotation_unauthorized'; end if;
  elsif v_epoch<>d.enrollment_epoch+1 or p_body->>'previousApprovalKid' is distinct from d.approval_key_id or not p_previous_verified then
    raise exception 'matrix_denied' using detail='rotation_unauthorized';
  end if;
  if exists(select 1 from atum_private.device_services o where o.state='active' and o.device_service_id<>v_id
      and o.owner_principal=p_owner and o.matrix_device_id=v_matrix->>'deviceId') then
    raise exception 'matrix_conflict' using errcode='PT409',detail='enrollment_conflict';
  end if;
  if exists(select 1 from atum_private.device_services o where o.state='active' and o.device_service_id<>v_id
      and (o.identity_key_id in (atum_private.key_id(v_identity),atum_private.key_id(v_approval))
        or o.approval_key_id in (atum_private.key_id(v_identity),atum_private.key_id(v_approval)))) then
    raise exception 'matrix_conflict' using errcode='PT409',detail='key_conflict';
  end if;
  if d.device_service_id is null then
    insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,identity_key_spki,identity_key_id,
      approval_key_spki,approval_key_id,matrix_user_id,matrix_device_id,matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state,created_at)
      values(v_id,p_owner,p_body->>'displayName',p_body->>'osVersion',v_identity,atum_private.key_id(v_identity),v_approval,atum_private.key_id(v_approval),
        v_matrix->>'userId',v_matrix->>'deviceId',v_matrix->>'fingerprint',1,v_scopes,v_keys,'active',v_now) returning * into d;
    return jsonb_build_object('outcome','enrolled','record',atum_private.device_service_json(d));
  end if;
  insert into atum_private.device_service_rotations(device_service_id,enrollment_epoch,previous_approval_key_id,approval_key_id,identity_key_id,matrix_device_id,rotated_at)
    values(v_id,v_epoch,d.approval_key_id,atum_private.key_id(v_approval),atum_private.key_id(v_identity),v_matrix->>'deviceId',v_now);
  update atum_private.device_services set display_name=p_body->>'displayName',os_version=p_body->>'osVersion',
    identity_key_spki=v_identity,identity_key_id=atum_private.key_id(v_identity),approval_key_spki=v_approval,approval_key_id=atum_private.key_id(v_approval),
    matrix_user_id=v_matrix->>'userId',matrix_device_id=v_matrix->>'deviceId',matrix_fingerprint=v_matrix->>'fingerprint',
    enrollment_epoch=v_epoch,scopes=v_scopes,pinned_controller_keys=v_keys,rotated_at=v_now
    where device_service_id=v_id returning * into d;
  return jsonb_build_object('outcome','rotated','record',atum_private.device_service_json(d));
end $$;

revoke all on function atum.device_service_enroll(uuid, jsonb, boolean)
  from public, anon, authenticated, ledger_service, atum_drive_ingress;
grant execute on function atum.device_service_enroll(uuid, jsonb, boolean)
  to service_role;

commit;
