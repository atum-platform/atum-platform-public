-- Fence conversational self-assigned tasks against membership changes at the
-- actual write. Scheduled evidence keeps the existing S5 writer unchanged.
begin;
set local lock_timeout = '5s';
-- Forward fix: disable the pilot tariff first, then restore predecessor function
-- bodies from 0467/0495/0522 in a new migration; retain receipts for audit.

create function atum_private.company_channel_task_receipt(
  p_binding jsonb, p_source jsonb, p_input jsonb, p_verified jsonb
) returns jsonb
language plpgsql set search_path=pg_catalog,pg_temp as $$
declare
  company_id uuid := (p_binding->>'companyId')::uuid;
  agent_id uuid := (p_binding->>'agent')::uuid;
  channel_id uuid := (p_input->>'channelId')::uuid;
  member_id uuid := (p_verified->>'memberPrincipal')::uuid;
  request_id uuid := (p_input->>'requestId')::uuid;
  member_ref text := p_verified->>'memberRef';
  v_membership_epoch bigint;
  prior atum_private.company_board_evidence_v11_requests;
begin
  if p_binding#>>'{audience,kind}' is distinct from 'company'
    or p_input->>'schemaVersion' is distinct from '1'
    or p_input->>'operation' is distinct from 'propose'
    or request_id is null
    or p_input->>'companyId' is distinct from company_id::text
    or p_input->>'eventId' is distinct from p_source->>'event'
    or p_input->'cardId' is distinct from 'null'::jsonb
    or p_input->'expectedCardRevision' is distinct from 'null'::jsonb
    or not coalesce(atum_private.company_board_verified_event_valid(p_input,p_verified - 'nativeCompanyTask' - 'nativeCompanyPilot'),false)
    or p_verified->>'agentPrincipal' is distinct from agent_id::text
    or p_verified->>'acceptanceKind' is distinct from 'explicit_self'
    or p_verified->>'authorityGeneration' is distinct from p_binding->>'authorityGeneration'
    or not coalesce(atum_private.json_keys_exact(p_input->'proposal',
      array['title','status','owners','primaryOwner']),false)
    or nullif(btrim(p_input#>>'{proposal,title}'),'') is null
    or p_input#>>'{proposal,status}' is distinct from 'to_do'
    or p_input#>'{proposal,owners}' is distinct from jsonb_build_array(member_ref)
    or p_input#>>'{proposal,primaryOwner}' is distinct from member_ref
    then raise exception 'matrix_denied'; end if;

  -- The existing dispatcher already holds the answering and company binding
  -- fences. Extend its lock scope to the actual human who sent this event.
  select m.admission_epoch into v_membership_epoch
    from atum_private.company_memberships m join atum.principals h on h.id=m.member
    where m.company=company_id and m.member=member_id and m.state='active'
      and h.kind='human' and h.state='active' for share of m,h;
  if not found or atum_private.company_member_ref(company_id,member_id) is distinct from member_ref
    then raise exception 'matrix_denied'; end if;
  perform 1 from atum_private.company_channels c
    where c.company=company_id and c.id=channel_id and c.state='active' and c.visibility='public'
      and c.generation=(p_verified->>'channelGeneration')::bigint for share;
  if not found then raise exception 'matrix_denied'; end if;
  perform 1 from atum_private.company_channel_admissions a
    where a.company=company_id and a.channel=channel_id and a.member=member_id and a.state='active'
      and a.membership_epoch=v_membership_epoch and a.generation=(p_verified->>'admissionGeneration')::bigint
    for share;
  if not found then raise exception 'matrix_denied'; end if;
  perform 1 from atum_private.company_channel_rooms cr
    where cr.company=company_id and cr.channel=channel_id and cr.room=p_source->>'room' for share;
  if not found or atum_private.company_project_reader_ready_room(company_id,channel_id)
    is distinct from p_source->>'room' then raise exception 'matrix_denied'; end if;

  -- Use the evidence writer's own lock and receipt. A lost acknowledgement can
  -- recover a committed card without resubmitting mutable Synapse facts to the
  -- evidence writer. A changed intent is still a conflict.
  perform pg_advisory_xact_lock(hashtextextended(
    'company-board-evidence-v11:'||agent_id::text||':'||request_id::text,351));
  select * into prior from atum_private.company_board_evidence_v11_requests r
    where r.host_agent=agent_id and r.request=request_id;
  if not found then return null; end if;
  if prior.input is distinct from p_input then
    raise exception 'matrix_request_conflict' using errcode='PT409';
  end if;
  return jsonb_build_object('schemaVersion',1,'state','duplicate','card',case when prior.card is not null
    then atum_private.company_board_card_document(member_id,company_id,prior.card) end);
end $$;
revoke all on function atum_private.company_channel_task_receipt(jsonb,jsonb,jsonb,jsonb)
  from public,anon,authenticated,service_role;

-- Preserve grants and all other dispatch branches. The anchor is present once
-- in the 0467 dispatcher. Fail assembly if that implementation has drifted.
do $migration$
declare definition text; revised text;
  anchor text := '   v_result:=atum_private.ch_board_evidence_v11(a,p_credential,input,p_verified);';
begin
  select pg_get_functiondef('atum.company_host_execute(text,jsonb,jsonb)'::regprocedure) into definition;
  if cardinality(string_to_array(definition,anchor)) is distinct from 2 then
    raise exception '0525 expected one native board evidence dispatch';
  end if;
  revised := replace(definition,anchor,
$form$
   if source->>'kind'='owner_turn' and p_verified->>'nativeCompanyTask'='true' then
     v_result:=atum_private.company_channel_task_receipt(b,source,input,p_verified);
     if v_result is not null then return v_result; end if;
   end if;
$form$ || anchor);
  revised:=replace(revised,anchor,'   v_result:=atum_private.ch_board_evidence_v11(a,p_credential,input,p_verified - ''nativeCompanyTask'' - ''nativeCompanyPilot'');');
  execute revised;
end
$migration$;
notify pgrst,'reload schema';
commit;
