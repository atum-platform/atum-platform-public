-- Plan1 Groups: one budget over the canonical invocation rows, never a second
-- turn ledger or wallet. The owner SDK supplies private room policy; the existing
-- authenticated Matrix route supplies p_owner. No activation/default change.
begin;
create table atum_private.matrix_group_room_policies (
  owner uuid not null references atum.principals(id),
  room text not null check(room ~ '^!.+' and length(room)<=1024),
  daily_turns integer not null default 30 check(daily_turns between 1 and 200),
  primary key(owner,room)
);
alter table atum_private.matrix_group_room_policies enable row level security;
revoke all on atum_private.matrix_group_room_policies from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
alter table atum.matrix_invocations
  add column group_budget_day date,
  add column group_mode text check(group_mode in ('meeting','shared')),
  add column group_origin text check(group_origin ~ '^\$.+' and length(group_origin)<=1024),
  add column group_depth smallint check(group_depth between 0 and 3),
  add column group_parent text check(group_parent ~ '^\$.+' and length(group_parent)<=1024),
  add constraint matrix_invocation_group_shape check (
    (group_mode is null and group_origin is null and group_depth is null and group_parent is null) or
    (group_mode is not null and group_origin is not null and group_depth is not null and
      ((group_depth=0 and group_parent is null and group_origin=event) or
       (group_mode='meeting' and group_depth>0 and group_parent is not null)))
  );
create index matrix_invocations_room_day on atum.matrix_invocations(owner,room,created_at);
create index matrix_invocations_group_budget_day on atum.matrix_invocations(owner,room,group_budget_day);
create index matrix_invocations_group_origin on atum.matrix_invocations(owner,room,group_origin)
  where group_origin is not null;

-- A known group is capped even when an older canonical caller omits the new
-- group field. The private/local-record path is unchanged; the rollout gate
-- requires every group answerer to use canonical admission before activation.
create function atum_private.matrix_group_claim_cap() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare cap integer; today date; used bigint; existing atum.matrix_invocations;
begin
  select daily_turns into cap from atum_private.matrix_group_room_policies
    where owner=new.owner and room=new.room;
  if not found then return new; end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.room-cap:'||new.owner::text||':'||new.room,0));
  -- Read after the room lock: another agent/Mac may have committed meanwhile.
  select daily_turns into cap from atum_private.matrix_group_room_policies
    where owner=new.owner and room=new.room;
  today:=(clock_timestamp() at time zone 'UTC')::date;
  select * into existing from atum.matrix_invocations where room=new.room and event=new.event and agent=new.agent;
  if found and (existing.state<>'claimed' or
    coalesce(existing.group_budget_day,(existing.created_at at time zone 'UTC')::date)=today) then
    return new; -- The mature ledger still validates replay identity/hash/fence.
  end if;
  select count(*) into used from atum.matrix_invocations where owner=new.owner and room=new.room
    and (group_budget_day=today or (group_budget_day is null and
      created_at>=today::timestamp at time zone 'UTC' and created_at<(today+1)::timestamp at time zone 'UTC'));
  if used>=cap then raise exception 'room_cap' using errcode='PT429',detail='room_cap'; end if;
  if tg_op='INSERT' and existing.agent is not null then
    -- A never-dispatched claim retried on a new day reserves that day,
    -- without rewriting creation provenance or creating another invocation row.
    update atum.matrix_invocations set group_budget_day=today
      where room=existing.room and event=existing.event and agent=existing.agent;
  end if;
  new.group_budget_day:=today;
  return new;
end $$;
create trigger matrix_group_claim_cap before insert on atum.matrix_invocations
  for each row execute function atum_private.matrix_group_claim_cap();
create trigger matrix_group_dispatch_cap before update of state on atum.matrix_invocations
  for each row when (old.state='claimed' and new.state='dispatched')
  execute function atum_private.matrix_group_claim_cap();
revoke all on function atum_private.matrix_group_claim_cap() from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

-- New group claims pass the fresh owner account-data cap and SDK-derived mode.
-- All provenance in the ledger remains server-written. Chain ancestry must
-- exist in this same canonical ledger, with a real published parent answer.
create function atum_private.matrix_group_invocation(p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare g jsonb:=p_input->'group'; chain jsonb; a atum.matrix_agents; r jsonb;
  i atum.matrix_invocations; parent_row atum.matrix_invocations; root_row atum.matrix_invocations;
  depth integer:=0; origin text:=p_input->>'eventId'; parent_id text; cap integer; used bigint;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object' or jsonb_typeof(g) is distinct from 'object'
    or p_input->>'operation' not in ('claim','dispatch','complete','published')
    or g->>'mode' is null or g->>'mode' not in ('meeting','shared')
    or exists(select 1 from jsonb_object_keys(g) k where k not in ('mode','dailyTurns','chain'))
    or coalesce(p_input->>'roomId','') !~ '^!.+' or length(p_input->>'roomId')>1024
    or coalesce(p_input->>'eventId','') !~ '^\$.+' or length(p_input->>'eventId')>1024
    or coalesce(p_input->>'executorId','') !~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
    then raise exception 'matrix_invalid'; end if;
  cap:=30;
  if g ? 'dailyTurns' then
    if jsonb_typeof(g->'dailyTurns')<>'number' or g->>'dailyTurns' !~ '^[0-9]{1,3}$'
      then raise exception 'matrix_invalid'; end if;
    cap:=(g->>'dailyTurns')::integer;
    if cap not between 1 and 200 then raise exception 'matrix_invalid'; end if;
  end if;
  select m.* into a from atum.matrix_executors x join atum.matrix_agents m on m.principal=x.agent and m.owner=x.owner
    where x.id=(p_input->>'executorId')::uuid and x.owner=p_owner and m.app_id is null;
  if not found then raise exception 'matrix_denied'; end if;
  if g ? 'chain' then
    chain:=g->'chain';
    if g->>'mode'<>'meeting' or jsonb_typeof(chain) is distinct from 'object'
      or exists(select 1 from jsonb_object_keys(chain) k where k not in ('origin','depth','parent'))
      or coalesce(chain->>'origin','') !~ '^\$.+' or length(chain->>'origin')>1024
      or coalesce(chain->>'parent','') !~ '^\$.+' or length(chain->>'parent')>1024
      or jsonb_typeof(chain->'depth') is distinct from 'number' or chain->>'depth' !~ '^[1-3]$'
      then raise exception 'matrix_invalid'; end if;
    origin:=chain->>'origin'; depth:=(chain->>'depth')::integer; parent_id:=chain->>'parent';
  end if;
  if p_input->>'operation'='claim' then
    -- This is the authenticated owner's fresh policy projection, not a grant.
    -- Never update a policy while dispatching/recovering an already claimed turn.
    insert into atum_private.matrix_group_room_policies(owner,room,daily_turns)
      values(p_owner,p_input->>'roomId',cap) on conflict(owner,room) do update set daily_turns=excluded.daily_turns;
  end if;
  -- Existing agent/executor/lease/local-vs-cloud/admission/hash checks run first.
  -- Any later chain refusal rolls back the claim and cap reservation together.
  r:=atum_private.matrix_invocation_selected(p_owner,p_input-'group',false);
  select * into i from atum.matrix_invocations where agent=a.principal and room=p_input->>'roomId'
    and event=p_input->>'eventId';
  if i.group_origin is not null then
    if i.group_mode is distinct from g->>'mode' or i.group_origin is distinct from origin
      or i.group_depth is distinct from depth or i.group_parent is distinct from parent_id
      then raise exception 'matrix_denied' using detail='invalid_chain'; end if;
    return r;
  end if;
  if p_input->>'operation'<>'claim' then raise exception 'matrix_denied' using detail='invalid_chain'; end if;
  if depth>0 then
    -- The trigger is the parent's published answer. Its stamped parent is the
    -- event that parent answered, so the walked depth/origin cannot be invented.
    select * into parent_row from atum.matrix_invocations where owner=p_owner and room=i.room
      and published_event=i.event and state='completed' and group_mode='meeting';
    if not found or parent_row.event<>parent_id or parent_row.group_origin is distinct from origin
      or parent_row.group_depth is distinct from depth-1 or parent_row.agent=a.principal
      then raise exception 'matrix_denied' using detail='invalid_chain'; end if;
    select * into root_row from atum.matrix_invocations where owner=p_owner and room=i.room
      and event=origin and group_origin=origin and group_depth=0 and group_mode='meeting'
      order by created_at,agent limit 1;
    if not found or root_row.created_at>clock_timestamp() or root_row.created_at<=clock_timestamp()-interval '10 minutes'
      then raise exception 'matrix_denied' using detail='stale_origin'; end if;
  end if;
  if exists(select 1 from atum.matrix_invocations where owner=p_owner and room=i.room and group_origin=origin
    and agent=a.principal) then raise exception 'matrix_denied' using detail='repeat_agent'; end if;
  select count(*) into used from atum.matrix_invocations where owner=p_owner and room=i.room and group_origin=origin;
  if used>=6 then raise exception 'matrix_denied' using detail='origin_cap'; end if;
  update atum.matrix_invocations set group_mode=g->>'mode',group_origin=origin,group_depth=depth,group_parent=parent_id
    where agent=i.agent and room=i.room and event=i.event;
  return r;
end $$;
revoke all on function atum_private.matrix_group_invocation(uuid,jsonb) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

-- A group-only read-only handshake: new Shell group requests fail closed
-- against pre-0200 databases, without making any private route require this SQL.
create function atum.matrix_group_budget_capabilities(p_owner uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  return '{"version":1}'::jsonb;
end $$;
revoke all on function atum.matrix_group_budget_capabilities(uuid) from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.matrix_group_budget_capabilities(uuid) to service_role;

-- Preserve 0179's mandatory local/cloud answering fence and every old signature.
create or replace function atum.matrix_invocation(p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if atum_private.matrix_answering_fenced(atum_private.matrix_answering_executor_agent(p_owner,p_input->>'executorId')) then
    raise exception 'matrix_denied' using detail='cloud_answering';
  end if;
  if p_input ? 'group' then return atum_private.matrix_group_invocation(p_owner,p_input); end if;
  return atum_private.matrix_invocation_selected(p_owner,p_input,false);
end $$;
commit;
