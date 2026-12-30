-- Canonical, billed Jev decision per owner room event. No room text is retained.
begin;

create table atum.matrix_group_routes (
  owner uuid not null references atum.principals(id),
  room text not null check (room like '!%' and length(room) <= 1024),
  event text not null check (event like '$%' and length(event) <= 1024),
  version integer not null default 1 check (version = 1),
  candidates jsonb not null,
  request_sha256 text not null check (request_sha256 ~ '^[a-f0-9]{64}$'),
  token uuid not null default gen_random_uuid(),
  state text not null default 'pending' check (state in ('pending','completed','failed')),
  response jsonb,
  created_at timestamptz not null default clock_timestamp(),
  deadline_at timestamptz not null default clock_timestamp() + interval '60 seconds',
  finished_at timestamptz,
  primary key(owner, room, event, version),
  check ((state = 'completed') = (response is not null))
);
alter table atum.matrix_group_routes enable row level security;
revoke all on atum.matrix_group_routes from public, anon, authenticated, service_role, ledger_service;

create function atum.matrix_group_route_claim(
  p_owner uuid, p_room text, p_event text, p_candidates jsonb, p_request_sha256 text
) returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_row atum.matrix_group_routes;
  v_token uuid := gen_random_uuid();
  v_canonical jsonb;
begin
  if p_owner is null or p_room is null or p_room not like '!%' or length(p_room)>1024
     or p_event is null or p_event not like '$%' or length(p_event)>1024
     or p_request_sha256 is null or p_request_sha256 !~ '^[a-f0-9]{64}$'
     or jsonb_typeof(p_candidates) is distinct from 'array' then
    raise exception 'matrix_invalid';
  end if;
  if jsonb_array_length(p_candidates) not between 1 and 5
     or exists (select 1 from jsonb_array_elements(p_candidates) x where jsonb_typeof(x)<>'string') then
    raise exception 'matrix_invalid';
  end if;
  select jsonb_agg(x order by x collate "C") into v_canonical
    from (select distinct jsonb_array_elements_text(p_candidates) x) c;
  if p_candidates <> v_canonical then raise exception 'matrix_invalid'; end if;
  if not exists (select 1 from atum.principals where id=p_owner and kind='human' and state='active')
     or exists (
       select 1 from jsonb_array_elements_text(p_candidates) c
       where not exists (select 1 from atum.matrix_agents a join atum.principals p on p.id=a.principal
         where a.owner=p_owner and a.matrix_user=c and a.app_id is null and p.state='active')
     ) then
    raise insufficient_privilege using message='matrix_group_routing_denied';
  end if;

  insert into atum.matrix_group_routes(owner,room,event,candidates,request_sha256,token)
    values(p_owner,p_room,p_event,p_candidates,p_request_sha256,v_token)
    on conflict do nothing;
  select * into strict v_row from atum.matrix_group_routes
    where owner=p_owner and room=p_room and event=p_event and version=1 for update;
  if v_row.candidates <> p_candidates then return jsonb_build_object('state','conflict'); end if;
  if v_row.token = v_token then return jsonb_build_object('state','claimed','token',v_token); end if;
  if v_row.state='completed' then
    return jsonb_build_object('state','completed','response',v_row.response);
  end if;
  if v_row.state='pending' and v_row.deadline_at <= clock_timestamp() then
    update atum.matrix_group_routes set state='failed',finished_at=clock_timestamp()
      where owner=p_owner and room=p_room and event=p_event and version=1;
    return jsonb_build_object('state','failed');
  end if;
  return jsonb_build_object('state',v_row.state);
end;
$$;

create function atum.matrix_group_route_resolve(
  p_owner uuid, p_room text, p_event text, p_token uuid, p_response jsonb,
  p_hold uuid, p_actual bigint, p_charge boolean, p_key text
) returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_row atum.matrix_group_routes;
  v_answer jsonb;
  v_count integer;
  v_i integer;
begin
  select * into v_row from atum.matrix_group_routes
    where owner=p_owner and room=p_room and event=p_event and version=1 and token=p_token for update;
  if not found then raise insufficient_privilege using message='matrix_group_routing_denied'; end if;
  if v_row.state='completed' and v_row.response=p_response then
    return jsonb_build_object('state','completed','response',v_row.response);
  end if;
  if v_row.state='failed' and (p_response is null or p_response='null'::jsonb) then
    return jsonb_build_object('state','failed');
  end if;
  if v_row.state<>'pending' or v_row.deadline_at <= clock_timestamp() then
    raise exception 'matrix_group_routing_expired';
  end if;
  if p_actual is null or p_actual<0 or p_key is null or length(p_key) not between 1 and 200 then
    raise exception 'matrix_invalid';
  end if;
  if p_hold is null then
    if p_charge or p_actual<>0 or (p_response is not null and p_response<>'null'::jsonb) then
      raise exception 'matrix_invalid';
    end if;
  elsif not exists (
    select 1 from ledger.holds h where h.id=p_hold and h.principal=p_owner and h.purpose='usage'
  ) then
    raise exception 'matrix_invalid';
  end if;

  -- Validate before touching the ledger.  The successful path below settles the hold and
  -- publishes the replayable decision in this one database transaction, so a caller can
  -- never be charged for a decision the canonical claim did not retain.
  if p_response is not null and p_response<>'null'::jsonb then
    if p_hold is null or not p_charge
       or jsonb_typeof(p_response) is distinct from 'object'
       or (select count(*) from jsonb_object_keys(p_response))<>1
       or jsonb_typeof(p_response->'answers') is distinct from 'object' then
      raise exception 'matrix_invalid';
    end if;
    v_count := jsonb_array_length(v_row.candidates);
    if (select count(*) from jsonb_object_keys(p_response->'answers'))<>v_count then
      raise exception 'matrix_invalid';
    end if;
    for v_i in 0..v_count-1 loop
      v_answer := p_response->'answers'->('agent_'||v_i);
      if jsonb_typeof(v_answer) is distinct from 'object'
         or (select count(*) from jsonb_object_keys(v_answer))<>2
         or v_answer->>'type' is distinct from 'noul'
         or jsonb_typeof(v_answer->'noul') is distinct from 'number' then
        raise exception 'matrix_invalid';
      end if;
      if (v_answer->>'noul')::numeric not between 0 and 1 then raise exception 'matrix_invalid'; end if;
    end loop;
  end if;

  if p_hold is not null then
    if p_charge then
      perform ledger.settle_usage(p_hold,p_actual,p_key||':settle');
    else
      perform ledger.release(p_hold,p_key||':release');
    end if;
  end if;

  if p_response is null or p_response='null'::jsonb then
    update atum.matrix_group_routes set state='failed',response=null,finished_at=clock_timestamp()
      where owner=p_owner and room=p_room and event=p_event and version=1;
    return jsonb_build_object('state','failed');
  end if;

  update atum.matrix_group_routes set state='completed',response=p_response,finished_at=clock_timestamp()
    where owner=p_owner and room=p_room and event=p_event and version=1;
  return jsonb_build_object('state','completed','response',p_response);
end;
$$;
revoke all on function atum.matrix_group_route_claim(uuid,text,text,jsonb,text) from public,anon,authenticated,service_role;
revoke all on function atum.matrix_group_route_resolve(uuid,text,text,uuid,jsonb,uuid,bigint,boolean,text) from public,anon,authenticated,service_role;
grant execute on function atum.matrix_group_route_claim(uuid,text,text,jsonb,text) to ledger_service;
grant execute on function atum.matrix_group_route_resolve(uuid,text,text,uuid,jsonb,uuid,bigint,boolean,text) to ledger_service;
commit;
