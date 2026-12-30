-- Agent-home 2.5: durable request-id replay admission for bearer-only owner writes.
begin;

do $guard$
begin
  if to_regclass('atum_private.agent_home_owner_requests') is null
    or to_regprocedure('atum_private.agent_home_owned(uuid,uuid)') is null
    or to_regprocedure('atum_private.json_keys_exact(jsonb,text[],text[])') is null
    or to_regprocedure('atum_private.agent_home_owner_effect_hash(jsonb)') is null then
    raise exception '0304 requires agent-home placement authority through 0303';
  end if;
end $guard$;

create table atum_private.agent_home_owner_bearer_replays (
  owner_principal uuid not null references atum.principals(id) on delete restrict,
  agent_principal uuid not null references atum.principals(id) on delete restrict,
  message text not null check(message in
    ('owner.home.move.preflight-request','owner.home.move.request','owner.home.move.cancel',
     'owner.home.model-choice.write')),
  request_id uuid not null,
  request_hash text not null check(request_hash ~ '^[a-f0-9]{64}$'),
  created_at timestamptz not null default clock_timestamp(),
  primary key(owner_principal,request_id)
);

alter table atum_private.agent_home_owner_bearer_replays enable row level security;
revoke all on atum_private.agent_home_owner_bearer_replays
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

create function atum.agent_home_owner_bearer_replay_admit(
  p_owner uuid,p_agent uuid,p_message text,p_request uuid,p_input jsonb
) returns text language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare v_hash text; v_prior_hash text; v_prior_agent uuid; v_prior_message text; v_inserted boolean;
begin
  if p_owner is null or p_agent is null or p_request is null
    or p_message not in ('owner.home.move.preflight-request','owner.home.move.request',
      'owner.home.move.cancel','owner.home.model-choice.write')
    or p_input is null or jsonb_typeof(p_input) is distinct from 'object'
    or jsonb_typeof(p_input->'meta') is distinct from 'object'
    or not atum_private.json_keys_exact(p_input->'meta',array['requestId','surface','authenticatedChannel'])
    or not atum_private.json_uuid(p_input->'meta'->'requestId')
    or (p_input->'meta'->>'requestId')::uuid<>p_request
    or p_input->'meta'->>'surface' not in ('phone','desktop')
    or p_input->'meta'->>'authenticatedChannel' is distinct from p_input->'meta'->>'surface' then
    raise exception 'agent_home_invalid' using errcode='22023';
  end if;
  if not atum_private.agent_home_owned(p_owner,p_agent) then
    raise exception 'agent_home_denied' using errcode='42501';
  end if;
  v_hash:=atum_private.agent_home_owner_effect_hash(p_input);
  insert into atum_private.agent_home_owner_bearer_replays(
    owner_principal,agent_principal,message,request_id,request_hash
  ) values(p_owner,p_agent,p_message,p_request,v_hash)
  on conflict do nothing returning true into v_inserted;
  if coalesce(v_inserted,false) then return 'accepted'; end if;
  select agent_principal,message,request_hash into v_prior_agent,v_prior_message,v_prior_hash
    from atum_private.agent_home_owner_bearer_replays
    where owner_principal=p_owner and request_id=p_request;
  if v_prior_agent is distinct from p_agent or v_prior_message is distinct from p_message
    or v_prior_hash is distinct from v_hash then
    raise exception 'agent_home_idempotency_conflict' using errcode='PT409';
  end if;
  return 'replay';
end $fn$;

revoke all on function atum.agent_home_owner_bearer_replay_admit(uuid,uuid,text,uuid,jsonb)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.agent_home_owner_bearer_replay_admit(uuid,uuid,text,uuid,jsonb)
  to service_role;

commit;
