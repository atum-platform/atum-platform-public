-- 0683 pins the approved document hash. The independently signed Matrix
-- frame pins the encrypted wire bytes, which are different after Megolm.
-- Only the private receiver can bind those bytes, once, at fresh admission.
begin;
set local lock_timeout = '5s';
alter table atum_private.personal_mac_turns add column wire_sha256 text
  check (wire_sha256 is null or (wire_sha256 ~ '^[0-9a-f]{64}$' and publish <> 'not_started'));
create index personal_mac_turns_executor on atum_private.personal_mac_turns(agent,(binding->>'leaseId'));

create function atum_private.personal_mac_start_send(o uuid,id uuid,envelope jsonb,wire text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare decision jsonb; t atum_private.personal_mac_turns;
begin
  -- Read back the verified event even if the outbox acknowledgement was
  -- lost. The same locked authority check still gates this projection.
  if envelope is null and wire is null then
    decision:=atum_private.personal_mac_check(o,id,null);
    select * into strict t from atum_private.personal_mac_turns where request_id=id;
    return decision||jsonb_build_object('wireSha256',t.wire_sha256,'publishedEvent',t.published_event);
  end if;
  if envelope#>>'{check,phase}' is distinct from 'publish' or wire is null or wire !~ '^[0-9a-f]{64}$'
    then raise exception 'personal_conflict'; end if;
  decision:=atum_private.personal_mac_check(o,id,envelope);
  if decision->>'outcome'='admit' then
    update atum_private.personal_mac_turns set wire_sha256=wire
      where request_id=id and owner_id=o and publish='started' and wire_sha256 is null;
    if not found then raise exception 'personal_conflict'; end if;
  elsif not exists(select from atum_private.personal_mac_turns
      where request_id=id and owner_id=o and wire_sha256=wire) then
    -- The initial read can race another envelope binding the wire bytes.
    raise exception 'personal_conflict';
  end if;
  return decision;
end $$;

-- Keep the native placement, move, key, retry and worker lease checks in one
-- place. A general sweep and a targeted worker must hit the same final gate.
alter function atum.agent_home_publication_lease(uuid,text,uuid,integer) set schema atum_private;
alter function atum_private.agent_home_publication_lease(uuid,text,uuid,integer)
  rename to agent_home_publication_lease_pre_0685;

create function atum.agent_home_publication_lease(
  p_outbox uuid,p_worker text,p_lease uuid,p_lease_seconds integer default 45
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare o atum_private.agent_home_publication_outbox; t atum_private.personal_mac_turns;
  prior jsonb; permitted boolean:=false;
begin
  select * into o from atum_private.agent_home_publication_outbox where outbox_id=p_outbox;
  -- The isolated executor lease is dedicated to personal documents. A different
  -- operation id or a job label cannot turn its publication into a general one.
  if found and (exists(select from atum_private.personal_mac_turns where request_id=o.operation_id)
      or exists(select from atum_private.personal_mac_turns where agent=o.agent_principal
        and binding->>'leaseId'=o.lease_id::text)) then
    -- Same lock order as admission: owner, home, turn, outbox. Stop needs only
    -- the turn. Keep every successful lock through the lease decision.
    begin
      perform atum_private.personal_mac_check(o.owner_principal,o.operation_id,null);
      select * into strict t from atum_private.personal_mac_turns where request_id=o.operation_id;
      permitted:=t.publish='started' and t.agent=o.agent_principal and t.room=o.room_id
        and o.operation_kind='invocation' and t.binding->>'leaseId'=o.lease_id::text
        and t.file_receipt->>'outboxId'=o.outbox_id::text
        and t.file_receipt->>'transactionId'=o.transaction_id
        and t.wire_sha256=o.payload_sha256 and o.event_type='m.room.encrypted'
        and o.part_index=0 and o.part_count=1;
    exception when no_data_found or raise_exception or insufficient_privilege then
      permitted:=false;
    end;
    -- Re-read after waits. Never demote an ambiguous, already released send to
    -- a known failure, or let a stale worker settle another worker's claim.
    select * into strict o from atum_private.agent_home_publication_outbox where outbox_id=p_outbox for update;
    if o.state='sending' then
      -- A duplicate lease request is not a transport failure. Preserve
      -- the original worker's ability to finish an in-flight PUT.
      return '{"outcome":"refused","reason":"stale_authority"}'::jsonb;
    end if;
    if o.state='admitted' and (permitted is not true or t.expires_at<=clock_timestamp()) then
      perform atum.agent_home_publication_fail(p_outbox,p_worker,p_lease,'permanent');
      return '{"outcome":"refused","reason":"stale_authority"}'::jsonb;
    end if;
    prior:=atum_private.agent_home_publication_lease_pre_0685(p_outbox,p_worker,p_lease,p_lease_seconds);
    if prior->>'outcome'='sending' then
      -- Recheck even expiry after any wait inside the native function. An
      -- exception rolls back the release, leaving no event bytes with a worker.
      perform atum_private.personal_mac_check(o.owner_principal,o.operation_id,null);
    end if;
    return prior;
  end if;
  return atum_private.agent_home_publication_lease_pre_0685(p_outbox,p_worker,p_lease,p_lease_seconds);
end $$;

revoke all on function atum_private.agent_home_publication_lease_pre_0685(uuid,text,uuid,integer),
  atum.agent_home_publication_lease(uuid,text,uuid,integer),
  atum_private.personal_mac_start_send(uuid,uuid,jsonb,text)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.agent_home_publication_lease(uuid,text,uuid,integer),
  atum_private.personal_mac_start_send(uuid,uuid,jsonb,text) to service_role;

-- A successful PUT can reach the trusted reconciler while the outbox RPC
-- loses its write. Close that same lease together with the private receipt.
-- Otherwise the next document on this home waits behind an abandoned send.
create function atum_private.personal_mac_close_send() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare o atum_private.agent_home_publication_outbox;
begin
  select * into strict o from atum_private.agent_home_publication_outbox
    where outbox_id=(new.file_receipt->>'outboxId')::uuid and operation_kind='invocation'
      and operation_id=new.request_id and owner_principal=new.owner_id and agent_principal=new.agent
      and transaction_id=new.file_receipt->>'transactionId' and room_id=new.room
      and payload_sha256=new.wire_sha256 for update;
  if o.state='sending' and o.lease_token is not null then
    perform atum.agent_home_publication_complete(o.outbox_id,o.lease_owner,o.lease_token,new.published_event);
  elsif o.state='published' and o.event_id is distinct from new.published_event then
    raise exception 'personal_conflict';
  end if;
  return new;
end $$;
revoke all on function atum_private.personal_mac_close_send()
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
create trigger personal_mac_close_send after update of publish on atum_private.personal_mac_turns
  for each row when (new.publish='completed' and new.wire_sha256 is not null)
  execute function atum_private.personal_mac_close_send();
commit;
