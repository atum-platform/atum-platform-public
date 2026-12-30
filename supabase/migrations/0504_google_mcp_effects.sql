begin;
-- Server-only durable confirmation/effect journal. No client grants or write policies.
create table atum_private.google_mcp_effects (
 operation_id uuid primary key default gen_random_uuid(),
 owner uuid not null references atum.principals(id) on delete cascade, agent uuid not null references atum.principals(id) on delete cascade,
 generation bigint not null, source text not null, payload_digest text not null check(payload_digest ~ '^[a-f0-9]{64}$'),
 room text not null, proposal_event text not null, confirmation_event text,
 stream_boundary bigint not null, state text not null check(state in ('proposed','confirmed','dispatched','succeeded','outcome_unknown','failed','superseded')),
 draft jsonb, draft_digest text not null check(draft_digest ~ '^[a-f0-9]{64}$'), delivered_at timestamptz, delivery_boundary bigint,
 decision text check(decision in ('approved','declined')), decided_by uuid references atum.principals(id), decided_at timestamptz,
 provider_receipt jsonb,
 created_at timestamptz not null default clock_timestamp(), updated_at timestamptz not null default clock_timestamp(),
 unique(agent,room,proposal_event,payload_digest), unique(agent,room,confirmation_event)
);
create unique index google_mcp_one_open_proposal on atum_private.google_mcp_effects(agent,room) where state in ('proposed','confirmed');
alter table atum_private.google_mcp_effects enable row level security;
revoke all on atum_private.google_mcp_effects from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
create table atum_private.google_mcp_used_turns (
 owner uuid not null references atum.principals(id) on delete cascade,
 agent uuid not null references atum.principals(id) on delete cascade, room text not null, event text not null, effect_key text not null,
 used_at timestamptz not null default clock_timestamp(), primary key(agent,room,event,effect_key)
);
alter table atum_private.google_mcp_used_turns enable row level security;
revoke all on atum_private.google_mcp_used_turns from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
create function atum.google_mcp_claim_turn(p_agent uuid,p_room text,p_event text,p_effect_key text) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 insert into atum_private.google_mcp_used_turns(agent,owner,room,event,effect_key) values(p_agent,(select owner from atum.matrix_agents where principal=p_agent),p_room,p_event,p_effect_key) on conflict do nothing;
 return found;
end $$;
revoke all on function atum.google_mcp_claim_turn(uuid,text,text,text) from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.google_mcp_claim_turn(uuid,text,text,text) to service_role;
create function atum.google_mcp_owner_facts(p_owner uuid,p_agent uuid) returns jsonb
language sql security definer set search_path=pg_catalog,pg_temp as $$
 select jsonb_build_object('ownerUser',h.matrix_user,'agentUser',a.matrix_user,'generation',r.generation,'runtimeUpdatedAt',floor(extract(epoch from r.updated_at)*1000),
  'room',coalesce(p.room_id,(select room_id from atum_private.mobile_agent_lifecycle_requests
    where owner=p_owner and agent=p_agent and room_id is not null order by created_at desc,request desc limit 1)))
 from atum.matrix_agents a join atum_private.human_matrix_users h on h.principal=a.owner
 join atum_private.agent_runtime r on r.owner=a.owner and r.agent=a.principal
 join atum_private.agent_runtime_placements p on p.owner=r.owner and p.agent=r.agent and p.computer=r.computer
 where a.owner=p_owner and a.principal=p_agent and a.app_id is null and r.state='active'
 and r.desired='running' and p.state='active' and atum_private.google_main_agent(p_owner,p_agent)
$$;
-- Journal lookup precedes owner evidence; only proposed operations need confirmation.
create function atum.google_mcp_proposal(p_owner uuid,p_agent uuid,p_operation uuid) returns jsonb
language sql security definer set search_path=pg_catalog,pg_temp as $$
 select jsonb_build_object('room',e.room,'ownerUser',h.matrix_user,
  'state',case when e.state in ('proposed','confirmed') and e.created_at<=clock_timestamp()-interval '24 hours' then 'expired' else e.state end,'source',e.source,'payloadDigest',e.payload_digest,'receipt',e.provider_receipt,
  'event',e.proposal_event,'delivered',e.delivered_at is not null,'boundary',e.delivery_boundary,
  'proposalId',e.operation_id,'operationId',e.operation_id,'draft',e.draft,'digest',e.draft_digest)
 from atum_private.google_mcp_effects e join atum_private.human_matrix_users h on h.principal=e.owner
 where e.operation_id=p_operation and e.owner=p_owner and e.agent=p_agent and e.state<>'superseded'
$$;
revoke all on function atum.google_mcp_proposal(uuid,uuid,uuid) from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.google_mcp_proposal(uuid,uuid,uuid) to service_role;
-- p_event/position/boundary are fetched from verified Synapse by Shell, never MCP arguments.
create function atum.google_mcp_effect(p_owner uuid,p_agent uuid,p_generation bigint,p_source text,
 p_digest text,p_room text,p_event text,p_position bigint,p_boundary bigint,p_operation uuid,p_draft jsonb,p_draft_digest text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.google_mcp_effects; facts jsonb;
begin
 perform pg_advisory_xact_lock_shared(hashtextextended('atum.answering:'||p_agent::text,0));
 perform pg_advisory_xact_lock(hashtextextended('atum.google-effect:'||p_agent::text,0));
 facts:=atum.google_mcp_owner_facts(p_owner,p_agent);
 if facts is null or facts->>'room' is distinct from p_room
 or (facts->>'generation')::bigint is distinct from p_generation then raise exception 'owner_turn_required'; end if;
 if p_operation is null then
  if exists(select 1 from atum_private.google_mcp_effects where agent=p_agent and room=p_room
   and ((proposal_event=p_event and payload_digest=p_digest) or confirmation_event=p_event)) then raise exception 'owner_turn_required'; end if;
  if not atum.google_mcp_claim_turn(p_agent,p_room,p_event,'effect:'||p_digest) then raise exception 'owner_turn_required'; end if;
  update atum_private.google_mcp_effects set state='superseded',draft=null,updated_at=clock_timestamp() where agent=p_agent and room=p_room and state in ('proposed','confirmed');
  insert into atum_private.google_mcp_effects(owner,agent,generation,source,payload_digest,room,proposal_event,
   stream_boundary,state,draft,draft_digest) values(p_owner,p_agent,p_generation,p_source,p_digest,p_room,p_event,
   p_boundary,case when p_draft->>'action' in ('mailbox','create_label','create_draft','update_draft') then 'dispatched' else 'proposed' end,p_draft,p_draft_digest) returning * into e;
  if e.state='dispatched' then return jsonb_build_object('dispatch',true,'operationId',e.operation_id); end if;
  return jsonb_build_object('confirmationRequired',true,'proposalId',e.operation_id,'operationId',e.operation_id,'draft',e.draft,'digest',e.draft_digest,'status','awaiting_owner');
 end if;
 select * into e from atum_private.google_mcp_effects where operation_id=p_operation and owner=p_owner and agent=p_agent for update;
 if not found or e.generation<>p_generation or e.room<>p_room or e.source<>p_source
 or e.payload_digest<>p_digest then raise exception 'owner_turn_required'; end if;
 if e.state in ('failed','superseded') then raise exception 'owner_turn_required'; end if;
 if e.state='succeeded' then return jsonb_build_object('result',e.provider_receipt); end if;
 if e.state in ('dispatched','outcome_unknown') then return jsonb_build_object('error','outcome_unknown'); end if;
 if e.draft is distinct from p_draft then raise exception 'owner_turn_required'; end if;
 if e.created_at<clock_timestamp()-interval '24 hours' then raise exception 'owner_turn_required'; end if;
 if e.state<>'confirmed' then
 if e.delivered_at is null or p_position<=e.delivery_boundary or e.proposal_event=p_event
 or exists(select 1 from atum_private.google_mcp_effects where agent=p_agent and room=p_room
   and ((proposal_event=p_event and payload_digest=p_digest) or confirmation_event=p_event)) then raise exception 'owner_turn_required'; end if;
 if not atum.google_mcp_claim_turn(p_agent,p_room,p_event,'confirmation') then raise exception 'owner_turn_required'; end if;
 update atum_private.google_mcp_effects set state='confirmed',decision='approved',decided_by=p_owner,decided_at=clock_timestamp(),confirmation_event=p_event,updated_at=clock_timestamp() where operation_id=p_operation;
 end if;
 -- Consume before external dispatch. A lost reply to this transaction also fails closed.
 update atum_private.google_mcp_effects set state='dispatched',updated_at=clock_timestamp() where operation_id=p_operation;
 return jsonb_build_object('dispatch',true,'operationId',p_operation);
end $$;
create function atum.google_mcp_effect_finish(p_owner uuid,p_agent uuid,p_operation uuid,p_receipt jsonb) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 update atum_private.google_mcp_effects set draft=null,state=case when p_receipt is null then 'outcome_unknown' when p_receipt ? 'error' then 'failed' else 'succeeded' end,
 provider_receipt=p_receipt,updated_at=clock_timestamp()
 where operation_id=p_operation and owner=p_owner and agent=p_agent and state='dispatched';
 return found;
end $$;
revoke all on function atum.google_mcp_owner_facts(uuid,uuid),atum.google_mcp_effect(uuid,uuid,bigint,text,text,text,text,bigint,bigint,uuid,jsonb,text),
 atum.google_mcp_effect_finish(uuid,uuid,uuid,jsonb) from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.google_mcp_owner_facts(uuid,uuid),atum.google_mcp_effect(uuid,uuid,bigint,text,text,text,text,bigint,bigint,uuid,jsonb,text),
 atum.google_mcp_effect_finish(uuid,uuid,uuid,jsonb) to service_role;
-- Owner endpoints use verified human identity, never the agent bearer.
create function atum.google_mcp_owner_cards(p_owner uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied' using errcode='42501'; end if;
 return coalesce((select jsonb_agg(jsonb_build_object('proposalId',e.operation_id,'operationId',e.operation_id,
  'agent',e.agent,'room',e.room,'draft',e.draft,'digest',e.draft_digest,'status','awaiting_owner'))
  from atum_private.google_mcp_effects e where owner=p_owner and state='proposed' and created_at>clock_timestamp()-interval '24 hours'),'[]'::jsonb);
end $$;
create function atum.google_mcp_owner_decide(p_owner uuid,p_operation uuid,p_digest text,p_action text,p_boundary bigint)
returns boolean language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.google_mcp_effects;
begin
 if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied' using errcode='42501'; end if;
 select * into e from atum_private.google_mcp_effects where operation_id=p_operation and owner=p_owner;
 if not found then return false; end if;
 perform pg_advisory_xact_lock(hashtextextended('atum.google-effect:'||e.agent::text,0));
 select * into e from atum_private.google_mcp_effects where operation_id=p_operation and owner=p_owner for update;
 if not found or e.state<>'proposed' or e.created_at<=clock_timestamp()-interval '24 hours' or e.draft_digest is distinct from p_digest then return false; end if;
 if p_action='delivered' then
  if e.delivered_at is not null or p_boundary is null or p_boundary<e.stream_boundary then return false; end if;
  update atum_private.google_mcp_effects set delivered_at=clock_timestamp(),delivery_boundary=p_boundary where operation_id=p_operation;
 elsif p_action in ('approve','decline') then
  update atum_private.google_mcp_effects set state=case when p_action='approve' then 'confirmed' else 'failed' end,
   decision=case when p_action='approve' then 'approved' else 'declined' end,decided_by=p_owner,decided_at=clock_timestamp(),
   draft=case when p_action='decline' then null else draft end,updated_at=clock_timestamp() where operation_id=p_operation;
 else return false;
 end if;
 return true;
end $$;
revoke all on function atum.google_mcp_owner_cards(uuid),atum.google_mcp_owner_decide(uuid,uuid,text,text,bigint)
 from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.google_mcp_owner_cards(uuid),atum.google_mcp_owner_decide(uuid,uuid,text,text,bigint) to service_role;
-- Erasure/disconnect/revoke removes both journals, including retained digests.
create function atum_private.google_mcp_purge_connection() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 if tg_op='DELETE' or new.state is distinct from 'ready' then
  delete from atum_private.google_mcp_used_turns where owner=old.owner;
  delete from atum_private.google_mcp_effects where owner=old.owner;
 end if;
 return null;
end $$;
create trigger google_mcp_connection_purge after update or delete on atum_private.google_connections
 for each row execute function atum_private.google_mcp_purge_connection();
-- Requires slice 4's 0500 wrapper after 0492 in the assembled migration order.
-- Pin its exact prosrc, matching the predecessor-drift pattern in 0441/0492.
do $$ begin
 if md5((select prosrc from pg_proc where oid=to_regprocedure('atum_private.operator_erase_account_provider_location_state(uuid)'))) is distinct from '37d7948b8251b44af060f96f020877a6' then
  raise exception '0504 predecessor drift: 0500 drive mount account eraser';
 end if;
end $$;
-- Predecessor chain authorizes the fenced inactive owner.
alter function atum_private.operator_erase_account_provider_location_state(uuid)
 rename to operator_erase_account_provider_location_state_pre_0504;
create function atum_private.operator_erase_account_provider_location_state(p_owner uuid) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare prior boolean; had boolean;
begin
 perform atum_private.cloud_owner_serial(p_owner);
 prior:=atum_private.operator_erase_account_provider_location_state_pre_0504(p_owner);
 select exists(select 1 from atum_private.google_mcp_effects where owner=p_owner)
  or exists(select 1 from atum_private.google_mcp_used_turns where owner=p_owner) into had;
 delete from atum_private.google_mcp_effects where owner=p_owner;
 delete from atum_private.google_mcp_used_turns where owner=p_owner;
 return prior or had;
end $$;
revoke all on function atum_private.operator_erase_account_provider_location_state(uuid),
 atum_private.operator_erase_account_provider_location_state_pre_0504(uuid)
 from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
-- Used-turn rows also purge for read-only download callers without effects.
create function atum_private.google_mcp_prune() returns void
language sql security definer set search_path=pg_catalog,pg_temp as $$
 update atum_private.google_mcp_effects set state='failed',draft=null where state in ('proposed','confirmed') and created_at<now()-interval '24 hours';
 update atum_private.google_mcp_effects set state='outcome_unknown',draft=null where state='dispatched' and updated_at<now()-interval '10 minutes';
 delete from atum_private.google_mcp_effects where updated_at<now()-interval '7 days';
 delete from atum_private.google_mcp_used_turns where used_at<now()-interval '7 days';
$$;
revoke all on function atum_private.google_mcp_prune(),atum_private.google_mcp_purge_connection() from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
do $$ begin
 if to_regclass('cron.job') is not null and to_regprocedure('cron.schedule(text,text,text)') is not null then
  execute $cron$select cron.schedule('atum-google-mcp-prune','45 * * * *','select atum_private.google_mcp_prune()')$cron$;
 end if;
end $$;
commit;
