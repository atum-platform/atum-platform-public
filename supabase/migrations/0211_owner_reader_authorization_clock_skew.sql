begin;

-- The shell and controller reject a reader grant more than five seconds in the
-- future. Leave one second for ordinary clock skew and request transit instead
-- of issuing at that exact outer bound.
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

commit;
