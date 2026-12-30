begin;

-- Work uses the same effect journal, with a human owner and no Matrix agent turn.
-- Its generation is the Google connection revision, and its private draft
-- envelope keeps the exact request (including attachment bytes) off the card API.
alter table atum_private.google_mcp_effects
  alter column agent drop not null,
  alter column room drop not null,
  alter column proposal_event drop not null,
  alter column stream_boundary drop not null,
  add constraint google_mcp_effect_origin check (
    (agent is null and room is null and proposal_event is null and stream_boundary is null and confirmation_event is null)
    or (agent is not null and room is not null and proposal_event is not null and stream_boundary is not null)
  );
create unique index google_mcp_one_open_work_proposal on atum_private.google_mcp_effects(owner)
  where agent is null and state in ('proposed','confirmed');

create function atum.google_mcp_work_propose(p_owner uuid,p_revision bigint,p_request jsonb,
  p_digest text,p_draft jsonb,p_draft_digest text) returns uuid
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare operation uuid;
begin
  if atum.google_mcp_human_confirm(p_owner,p_revision) is distinct from true then
    raise exception 'owner_turn_required';
  end if;
  if jsonb_typeof(p_draft) is distinct from 'object'
    or coalesce(p_request->>'action','') not in
      ('send_email','create_event','update_event','mailbox','create_label','create_draft','update_draft')
    or p_request->>'sourceId' is null or p_request ? 'operationId' then
    raise exception 'owner_turn_required';
  end if;
  update atum_private.google_mcp_effects set state='superseded',draft=null,updated_at=clock_timestamp()
    where owner=p_owner and agent is null and state in ('proposed','confirmed');
  insert into atum_private.google_mcp_effects(owner,generation,source,payload_digest,state,draft,draft_digest)
    values(p_owner,p_revision,p_request->>'sourceId',p_digest,'proposed',
      jsonb_build_object('display',p_draft,'request',p_request),p_draft_digest)
    returning operation_id into operation;
  return operation;
end $$;

create or replace function atum.google_mcp_owner_cards(p_owner uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied' using errcode='42501'; end if;
 return coalesce((select jsonb_agg(jsonb_build_object('proposalId',e.operation_id,'operationId',e.operation_id,
  'agent',e.agent,'room',e.room,'draft',case when e.agent is null then e.draft->'display' else e.draft end,
  'digest',e.draft_digest,'status','awaiting_owner') ||
  case when e.agent is null then jsonb_build_object('source','work') else '{}'::jsonb end)
  from atum_private.google_mcp_effects e where owner=p_owner and state='proposed' and created_at>clock_timestamp()-interval '24 hours'),'[]'::jsonb);
end $$;

-- Only the existing owner card approval handler calls this RPC. Reuse the same
-- decision, then consume it in the same transaction before any external write.
create function atum.google_mcp_work_approve(p_owner uuid,p_operation uuid,p_digest text,p_revision bigint)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.google_mcp_effects;
begin
  if atum.google_mcp_human_confirm(p_owner,p_revision) is distinct from true then return null; end if;
  select * into e from atum_private.google_mcp_effects
    where owner=p_owner and operation_id=p_operation and agent is null and generation=p_revision
      and state='proposed' for update;
  if not found or atum.google_mcp_owner_decide(p_owner,p_operation,p_digest,'approve',null) is distinct from true then
    return null;
  end if;
  update atum_private.google_mcp_effects set state='dispatched',draft=null,updated_at=clock_timestamp()
    where operation_id=e.operation_id;
  return e.draft || jsonb_build_object('payloadDigest',e.payload_digest);
end $$;

create or replace function atum.google_mcp_effect_finish(p_owner uuid,p_agent uuid,p_operation uuid,p_receipt jsonb) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 update atum_private.google_mcp_effects set draft=null,state=case when p_receipt is null then 'outcome_unknown' when p_receipt ? 'error' then 'failed' else 'succeeded' end,
 provider_receipt=p_receipt,updated_at=clock_timestamp()
 where operation_id=p_operation and owner=p_owner and agent is not distinct from p_agent and state='dispatched';
 return found;
end $$;

revoke all on function atum.google_mcp_work_propose(uuid,bigint,jsonb,text,jsonb,text),
  atum.google_mcp_work_approve(uuid,uuid,text,bigint)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.google_mcp_work_propose(uuid,bigint,jsonb,text,jsonb,text),
  atum.google_mcp_work_approve(uuid,uuid,text,bigint) to service_role;

commit;
