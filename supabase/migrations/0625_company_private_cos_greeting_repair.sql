-- REQ-TEAMSPACE-SLACK-UX-NAMED-BOT-01 P0: duplicate private welcome repair.
-- The legacy `greeting` claim returns its stored receipt before any logic (0395:1832-1837,
-- 2186-2189), so "claimed" replayed forever under a deterministic request ID. These two entry
-- points wrap the md5-guarded legacy controller without editing it: the claim is answered from
-- the greeting row and bound to the publishing device; a publication is recorded only for a
-- Shell-verified welcome event. No timestamp, no expiry. Inert until the Shell routes to them.
-- Rollback: supabase/rollbacks/0625_company_private_cos_greeting_repair.down.sql.
begin;
set local lock_timeout='10s';

-- Server-owned: copied from the identity-job row on first issue, never from a request.
alter table atum_private.company_private_cos_greetings
  add column device text check(device is null or device ~ '^[A-Z0-9_-]{1,128}$');

create function atum.company_private_cos_greeting_claim(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare j atum_private.company_private_cos_identity_jobs;g atum_private.company_private_cos_greetings;
  prior atum_private.company_private_cos_controller_receipts;request_id uuid;
begin
  if p_input is null or not atum_private.cloud_controller_current(p_controller,p_credential_digest)
    or not atum_private.json_uuid(p_input->'requestId')
    or not atum_private.json_uuid(p_input->'membershipIncarnation') then raise exception 'matrix_invalid';end if;
  request_id:=(p_input->>'requestId')::uuid;
  select * into j from atum_private.company_private_cos_identity_jobs
    where executor=p_executor and controller=p_controller;
  if not found then raise exception 'matrix_denied';end if;
  -- A reused request ID must still carry the same executor and input.
  select * into prior from atum_private.company_private_cos_controller_receipts where request=request_id;
  if found and (prior.executor<>p_executor or prior.resource<>'greeting'
      or prior.input_digest<>ledger._fingerprint(p_input))
    then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
  select * into g from atum_private.company_private_cos_greetings
    where membership_incarnation=j.membership_incarnation
      and membership_incarnation=(p_input->>'membershipIncarnation')::uuid for update;
  if not found then raise exception 'matrix_denied';end if;
  -- Look again under the greeting lock (0395's order: greeting row, then receipt) and hold the
  -- receipt: one committed since the first look, for any resource or executor, still refuses.
  select * into prior from atum_private.company_private_cos_controller_receipts
    where request=request_id for update;
  if found and (prior.executor<>p_executor or prior.resource<>'greeting'
      or prior.input_digest<>ledger._fingerprint(p_input))
    then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
  -- One device per incarnation: an intent already issued to another device is not re-issued.
  if g.state<>'published' and g.device<>j.device then
    raise warning '0625 private greeting device mismatch executor=%',p_executor;
    return jsonb_build_object('schemaVersion',1,'requestId',request_id,'executorId',p_executor,
      'resource','greeting','claimed',false,'membershipIncarnation',g.membership_incarnation,
      '_deviceMismatch',true);
  end if;
  -- The stored result is never an answer. Dropping this claim's own locked receipt, and only
  -- that, makes the legacy body decide from the locked greeting row (published -> not claimed,
  -- otherwise the same intent) and store it anew.
  delete from atum_private.company_private_cos_controller_receipts where request=request_id
    and executor=p_executor and resource='greeting' and input_digest=ledger._fingerprint(p_input);
  update atum_private.company_private_cos_greetings set device=j.device
    where membership_incarnation=g.membership_incarnation and state<>'published' and device is null;
  return atum.company_private_cos_controller(p_controller,p_credential_digest,p_executor,'greeting',p_input);
end $$;

-- p_verified_event is what the Shell read for that exact event. It is never part of p_input,
-- so the acknowledgement's request fingerprint is unchanged.
create function atum.company_private_cos_greeting_published(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb,p_verified_event jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare j atum_private.company_private_cos_identity_jobs;g atum_private.company_private_cos_greetings;
  member_user text;board text;card text;body text:=p_verified_event->>'body';
begin
  if p_input is null or not atum_private.cloud_controller_current(p_controller,p_credential_digest)
    or not atum_private.json_uuid(p_input->'intentId') then raise exception 'matrix_invalid';end if;
  select * into j from atum_private.company_private_cos_identity_jobs
    where executor=p_executor and controller=p_controller;
  select * into g from atum_private.company_private_cos_greetings
    where membership_incarnation=j.membership_incarnation and intent=(p_input->>'intentId')::uuid for update;
  if not found then raise exception 'matrix_denied';end if;
  -- A recorded publication needs no evidence: the legacy body replays the same event and
  -- refuses a different one (PT409). Anything else must be this pair's welcome.
  if g.state<>'published' then
    select min(h.matrix_user) into member_user from atum_private.human_matrix_users h
      join atum_private.company_workspaces w on w.principal=g.company and w.issuer=h.issuer
      where h.principal=g.member;
    select 'https://atumplatform.com/#atum-board/'||g.company::text||'/'||id::text into board
      from atum_private.company_boards where company=g.company;
    card:=board||'/card/'||md5('atum.company-board.welcome/2:card:'||g.company::text||':getting_started')::uuid::text;
    if not coalesce(member_user is not null and p_verified_event->>'eventId'=p_input->>'publishedEventId'
        and p_verified_event->>'roomId'=(select room from atum_private.company_private_cos_bindings
          where membership_incarnation=g.membership_incarnation)
        and p_verified_event->>'senderUserId'=j.matrix_user
        and p_verified_event->>'eventType'='m.room.message' and p_verified_event->>'messageType'='m.text'
        and p_verified_event->'redacted'='false'::jsonb
        and p_verified_event->'mentionedUserIds'=jsonb_build_array(member_user)
        and position('<a href="https://matrix.to/#/'||j.matrix_user||'">@Chief of Staff</a>'
          in p_verified_event->>'formattedBody')>0
        and (starts_with(body,'Chào mừng bạn! Tôi là Chief of Staff riêng của bạn—hãy hỏi @Chief of Staff tại đây hoặc mở bảng công ty.'||E'\n\n')
          or starts_with(body,'Welcome! I’m your private Chief of Staff—ask @Chief of Staff here, or open your company board.'||E'\n\n'))
        and (right(body,length(board)+2)=': '||board or right(body,length(card)+2)=': '||card),false)
      then raise exception 'matrix_denied';end if;
  end if;
  return atum.company_private_cos_controller(p_controller,p_credential_digest,p_executor,'published',p_input);
end $$;

revoke all on function atum.company_private_cos_greeting_claim(uuid,text,uuid,jsonb),
  atum.company_private_cos_greeting_published(uuid,text,uuid,jsonb,jsonb)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.company_private_cos_greeting_claim(uuid,text,uuid,jsonb),
  atum.company_private_cos_greeting_published(uuid,text,uuid,jsonb,jsonb) to service_role;
do $grant_operator$
begin
  if exists(select 1 from pg_roles where rolname='ledger_operator') then
    execute 'grant execute on function atum.company_private_cos_greeting_claim(uuid,text,uuid,jsonb), atum.company_private_cos_greeting_published(uuid,text,uuid,jsonb,jsonb) to ledger_operator';
  end if;
end $grant_operator$;

commit;
