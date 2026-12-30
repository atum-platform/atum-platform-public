-- 0.20 shave-down (owner decision D1, 2026-10-09/10): agent and bot chats are
-- plain Matrix rooms, so trust is no longer a readiness gate.
--   * cloud: a trusted report no longer needs cross-signing, key backup or a
--     live Mac hand-off window. The agent becomes active/trusted on its own.
--   * owner_reader: the first session makes the reader active, and an active
--     reader may read (readAllowed). A trusted report still needs real
--     cross-signing and a readable backup; it only adds keys for encrypted rooms.
--     The hand-off is unchanged (provisioning or awaiting_trust only), so an
--     active reader is never rebound to another Mac and restarted.
-- From here, trust='trusted' on a cloud row no longer means the controller
-- holds key custody. The note below records when that started, so the
-- rollback can send agents promoted since back to the 0.19 hand-off.
-- Every change loosens a rule, so a controller still reporting true/true keeps
-- working. CREATE OR REPLACE keeps the existing service_role-only grants.
begin;

create table atum_private.cloud_plain_trust_since (
  singleton boolean primary key default true check(singleton),
  applied_at timestamptz not null
);
insert into atum_private.cloud_plain_trust_since(applied_at) values(clock_timestamp());
alter table atum_private.cloud_plain_trust_since enable row level security;
revoke all on atum_private.cloud_plain_trust_since from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

create or replace function atum.cloud_enrollment_trust(p_controller uuid,p_executor uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments; x atum.matrix_executors; access jsonb;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object' or p_input->>'report' not in ('trusted','recovery_needed')
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('report','crossSigned','backupReadable'))
    or jsonb_typeof(p_input->'crossSigned')<>'boolean' or jsonb_typeof(p_input->'backupReadable')<>'boolean'
  then raise exception 'matrix_invalid'; end if;
  if not atum_private.cloud_owner_serial((select owner from atum_private.cloud_enrollments where executor=p_executor and controller=p_controller)) then raise exception 'matrix_denied'; end if;
  select * into e from atum_private.cloud_enrollments where executor=p_executor and controller=p_controller for update;
  if not found or e.state in ('revoking','revoked') then raise exception 'matrix_denied'; end if;
  if e.kind='owner_reader' then
    -- The owner reader's trusted report still means real cross-signing and a
    -- readable key backup: that is what unlocks encrypted people chats.
    if p_input->>'report'='trusted' and (p_input->>'crossSigned'<>'true' or p_input->>'backupReadable'<>'true') then raise exception 'matrix_invalid'; end if;
    select * into x from atum.matrix_executors where id=e.executor and owner=e.owner for share;
    access:=atum.cloud_entitlement(e.owner);
    if e.state not in ('awaiting_trust','active') or x.id is null or x.state<>'active' or x.expires_at is null or x.expires_at<=clock_timestamp()
      or access->>'effective'='none' or not atum_private.cloud_consent_current(e.owner,'owner_reader',e.disclosure_version)
    then raise exception 'matrix_denied'; end if;
  elsif p_input->>'report'='trusted' and e.state not in ('awaiting_trust','active') then
    -- 0.20: a cloud agent answers in plain rooms, where the homeserver's sender
    -- is the identity, so it needs neither cross-signing nor a Mac hand-off.
    -- It still needs its first Matrix session (session_finish owns that step).
    raise exception 'matrix_denied' using detail='wrong_state';
  end if;
  if p_input->>'report'='trusted' then
    update atum_private.cloud_enrollments set state='active',trust='trusted',updated_at=clock_timestamp() where id=e.id returning * into e;
  else update atum_private.cloud_enrollments set state='awaiting_trust',trust='recovery_needed',updated_at=clock_timestamp() where id=e.id returning * into e; end if;
  return jsonb_build_object('enrollmentId',e.id,'executorId',e.executor,'state',e.state,'trust',e.trust);
end $$;

create or replace function atum.cloud_controller_session_finish(p_controller uuid,p_executor uuid,p_credential_digest text,p_operation uuid,p_session text,p_expires timestamptz) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments; x atum.matrix_executors; access jsonb;
begin
  if p_session is null or p_session !~ '^[A-Za-z0-9]+$' or length(p_session)>255 or p_expires is null or p_expires<=clock_timestamp() or p_expires>clock_timestamp()+interval '3605 seconds'
    or not atum_private.cloud_controller_current(p_controller,p_credential_digest) then raise exception 'matrix_denied'; end if;
  if not atum_private.cloud_owner_serial((select owner from atum_private.cloud_enrollments where executor=p_executor and controller=p_controller)) then raise exception 'matrix_denied'; end if;
  select * into e from atum_private.cloud_enrollments where executor=p_executor and controller=p_controller for update;
  if not found then raise exception 'matrix_denied'; end if;
  access:=atum.cloud_entitlement(e.owner);
  if access->>'effective'='none' then raise exception 'matrix_denied' using detail=coalesce(access->>'reason','entitlement_required'); end if;
  if not atum_private.cloud_consent_current(e.owner,e.kind,e.disclosure_version) then raise exception 'matrix_denied' using detail='consent_required'; end if;
  if e.kind='cloud' then
    if atum.matrix_executor_finish(e.owner,e.executor,p_operation,p_session,p_expires) then
      update atum_private.cloud_enrollments set state='awaiting_trust',updated_at=clock_timestamp() where id=e.id and state='provisioning';
      return true;
    end if;
    return false;
  end if;
  if p_expires>clock_timestamp()+interval '3600 seconds' then raise exception 'matrix_invalid'; end if;
  select * into x from atum.matrix_executors where id=e.executor and owner=e.owner for update;
  if not found or e.session_attempted_at is null or x.operation_id<>p_operation or x.state='revoked' then raise exception 'matrix_denied'; end if;
  if (x.state='creating' and e.state<>'provisioning') or
    (x.state='rotating' and e.state not in ('awaiting_trust','active')) or
    x.state not in ('creating','rotating') then raise exception 'matrix_denied'; end if;
  if x.session_id is not null and x.session_id<>p_session then raise exception 'matrix_conflict'; end if;
  if x.state in ('creating','rotating') then update atum.matrix_executors set state='active',session_id=p_session,expires_at=p_expires,updated_at=clock_timestamp() where id=x.id; end if;
  -- 0.20: the reader's first session makes it active. Trust only adds keys for
  -- encrypted rooms, so there is no number-comparison wait. Rotation preserves
  -- whichever nonterminal state the reader already held.
  if e.state='provisioning' then update atum_private.cloud_enrollments set state='active',updated_at=clock_timestamp() where id=e.id; end if;
  return true;
end $$;

create or replace function atum.cloud_owner_reader_authorization(p_controller uuid,p_executor uuid,p_credential_digest text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments; x atum.matrix_executors; b atum_private.cloud_owner_reader_bindings; access jsonb; until_at timestamptz; trial_until timestamptz;
begin
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest) then raise exception 'matrix_denied'; end if;
  if not atum_private.cloud_owner_serial((select owner from atum_private.cloud_enrollments where executor=p_executor and controller=p_controller)) then raise exception 'matrix_denied'; end if;
  select * into e from atum_private.cloud_enrollments where executor=p_executor and controller=p_controller for share;
  if not found or e.kind<>'owner_reader' or e.state in ('revoking','revoked') then raise exception 'matrix_denied'; end if;
  access:=atum.cloud_entitlement(e.owner);
  if access->>'effective'='none' or not atum_private.cloud_consent_current(e.owner,'owner_reader',e.disclosure_version) then raise exception 'matrix_denied'; end if;
  select * into x from atum.matrix_executors where id=e.executor and owner=e.owner for share;
  select * into b from atum_private.cloud_owner_reader_bindings where enrollment=e.id;
  if not found or x.id is null or x.kind<>'owner_reader' or x.agent is not null or x.device<>'ATUM_COMPANION_'||e.executor::text
    or x.state<>'active' or x.expires_at is null or x.expires_at<=clock_timestamp() or b.enrollment is null
    or not exists(select 1 from atum.principal_identities oi where oi.principal=e.owner and oi.issuer=b.issuer and oi.subject=b.subject)
  then raise exception 'matrix_denied'; end if;
  -- cloud_entitlement omits the trial end, so fetch its canonical bound here.
  if access->>'effective'='trial' then
    select ends_at into trial_until from atum.cloud_trials where owner=e.owner and state='active' order by offer_version desc limit 1;
  elsif access->>'effective'='paid' then
    trial_until:=to_timestamp((access->>'paidThrough')::bigint/1000.0);
  end if;
  until_at:=least(x.expires_at,coalesce(trial_until,x.expires_at),clock_timestamp()+interval '4 seconds');
  return jsonb_build_object('executorId',e.executor,'deviceId',x.device,'readAllowed',e.state='active',
    'validUntil',floor(extract(epoch from until_at)*1000));
end $$;

-- One-time: readers parked for the number-comparison hand-off become active.
-- recovery_needed readers stay where they are (readAllowed stays false).
update atum_private.cloud_enrollments set state='active',updated_at=clock_timestamp()
  where kind='owner_reader' and state='awaiting_trust' and trust='pending';

commit;
