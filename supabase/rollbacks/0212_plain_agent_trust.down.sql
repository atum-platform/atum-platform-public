-- Restores the pre-0212 trust rules: a trusted report needs cross-signing and
-- a readable backup for every kind, a cloud report also needs a live Mac
-- hand-off window, the reader's first session waits in awaiting_trust and only
-- an active trusted reader may read. 0212 never changed the hand-off.
-- Roll back only after every controller and desktop is back on a 0.19 build:
-- 0.20 controllers report trusted with false facts, which this refuses.
--
-- Under 0212 trust='trusted' on a cloud row stopped meaning the controller
-- holds key custody. A 0.19 controller finds no custody record for an agent
-- promoted since, refuses to start it, and only a hand-off can repair that.
-- So every cloud row whose last promotion to active/trusted happened while
-- 0212 was live (updated_at at or after the note's applied_at; nothing else
-- updates an active trusted cloud row) goes back to awaiting_trust/pending,
-- where the 0.19 desktop reopens the hand-off. An agent that did hold custody
-- costs one more Mac comparison. Agents promoted before 0212 keep their state.
-- Before applying, read the time and the count (the count is what this demotes):
--   select applied_at from atum_private.cloud_plain_trust_since;
--   select count(*) from atum_private.cloud_enrollments
--    where kind='cloud' and state='active' and trust='trusted'
--      and updated_at>=(select applied_at from atum_private.cloud_plain_trust_since);
-- After applying, the same count with that time written in gives 0.
-- Readers that are active without trust (moved by 0212 or by a first session
-- since) go back to awaiting_trust.
begin;

create or replace function atum.cloud_enrollment_trust(p_controller uuid,p_executor uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments; x atum.matrix_executors; access jsonb;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object' or p_input->>'report' not in ('trusted','recovery_needed')
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('report','crossSigned','backupReadable'))
    or jsonb_typeof(p_input->'crossSigned')<>'boolean' or jsonb_typeof(p_input->'backupReadable')<>'boolean'
    or (p_input->>'report'='trusted' and (p_input->>'crossSigned'<>'true' or p_input->>'backupReadable'<>'true'))
  then raise exception 'matrix_invalid'; end if;
  if not atum_private.cloud_owner_serial((select owner from atum_private.cloud_enrollments where executor=p_executor and controller=p_controller)) then raise exception 'matrix_denied'; end if;
  select * into e from atum_private.cloud_enrollments where executor=p_executor and controller=p_controller for update;
  if not found or e.state in ('revoking','revoked') then raise exception 'matrix_denied'; end if;
  if e.kind='owner_reader' then
    select * into x from atum.matrix_executors where id=e.executor and owner=e.owner for share;
    access:=atum.cloud_entitlement(e.owner);
    if e.state not in ('awaiting_trust','active') or x.id is null or x.state<>'active' or x.expires_at is null or x.expires_at<=clock_timestamp()
      or access->>'effective'='none' or not atum_private.cloud_consent_current(e.owner,'owner_reader',e.disclosure_version)
    then raise exception 'matrix_denied'; end if;
  end if;
  if p_input->>'report'='trusted' then
    if e.kind='cloud' and (e.handoff_until is null or e.handoff_until<clock_timestamp()) then raise exception 'matrix_denied' using detail='handoff_expired'; end if;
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
  -- Creation alone advances to awaiting_trust. Rotation preserves whichever
  -- nonterminal trust state the reader already held.
  if e.state='provisioning' then update atum_private.cloud_enrollments set state='awaiting_trust',updated_at=clock_timestamp() where id=e.id; end if;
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
  return jsonb_build_object('executorId',e.executor,'deviceId',x.device,'readAllowed',e.state='active' and e.trust='trusted',
    'validUntil',floor(extract(epoch from until_at)*1000));
end $$;

update atum_private.cloud_enrollments set state='awaiting_trust',updated_at=clock_timestamp()
  where kind='owner_reader' and state='active' and trust='pending';

update atum_private.cloud_enrollments set state='awaiting_trust',trust='pending',updated_at=clock_timestamp()
  where kind='cloud' and state='active' and trust='trusted'
    and updated_at>=(select applied_at from atum_private.cloud_plain_trust_since);

drop table atum_private.cloud_plain_trust_since;

commit;
