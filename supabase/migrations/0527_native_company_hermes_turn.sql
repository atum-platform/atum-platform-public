-- S2 presentation of the company audience, over the existing G12 placement and bearer.
begin;
set local lock_timeout = '5s';
-- Forward fix: disable the pilot tariff first, then restore predecessor function
-- bodies from 0466/0467/0495/0522 in a new migration; retain receipts for audit.

create function atum_private.s2_native_runtime_scope(r jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b jsonb;
begin
  if r is null or not atum_private.company_runtime_eligible((r->>'owner')::uuid,(r->>'agent')::uuid)
    then return r; end if;
  b:=atum_private.company_runtime_scope((r->>'agent')::uuid);
  return r || jsonb_build_object('audience',b#>>'{audience,kind}','company_binding',b);
end $$;
revoke all on function atum_private.s2_native_runtime_scope(jsonb) from public,anon,authenticated,service_role;

do $migration$
declare definition text; anchor text := 'select coalesce(jsonb_agg((row-''ratelimit_override_receipt'')||jsonb_build_object(';
begin
 select pg_get_functiondef('atum.agent_runtime_host_snapshot(uuid,uuid,text)'::regprocedure) into definition;
 if cardinality(string_to_array(definition,anchor)) is distinct from 2
   or cardinality(string_to_array(definition,'atum_private.ratelimit_pre_host_snapshot')) is distinct from 2
   or position('atum_private.s2_native_runtime_scope' in definition)>0 then
   raise exception '0527 snapshot predecessor drift'; end if;
 execute $definition$create or replace function atum.agent_runtime_host_snapshot(p_computer uuid,p_incarnation uuid,p_digest text)
returns jsonb language sql security definer set search_path=pg_catalog,pg_temp as $$
 select coalesce(jsonb_agg(atum_private.s2_native_runtime_scope((row-'ratelimit_override_receipt')||jsonb_build_object(
   'ratelimit_override_applied',atum_private.agent_ratelimit_verified((row->>'agent')::uuid))) order by row->>'agent'),'[]'::jsonb)
 from jsonb_array_elements(atum_private.ratelimit_pre_host_snapshot(p_computer,p_incarnation,p_digest)) row
$$;

$definition$;
end $migration$;

-- Stored audience remains the G12 storage discriminator. The host-facing
-- start checks the derived audience before issuing that same native bearer.
do $migration$
declare definition text; anchor text;
begin
  select pg_get_functiondef('atum.host_bridge_start(uuid,uuid,text,uuid,uuid,text,bigint,uuid)'::regprocedure) into definition;
  definition:=replace(definition,
    ' r:=atum_private.host_bridge_binding(p_computer,p_incarnation,p_digest,p_owner,p_agent);',
    ' r:=atum_private.host_bridge_binding(p_computer,p_incarnation,p_digest,p_owner,p_agent);
      if r->>''audience'' is distinct from p_audience then raise exception ''runtime_stale'' using errcode=''55000''; end if;');
  anchor:=' result:=atum.agent_runtime_start(p_computer,p_incarnation,p_digest,p_agent,p_audience,p_generation);';
  if cardinality(string_to_array(definition,anchor)) is distinct from 2 then
    raise exception '0527 host start predecessor drift'; end if;
  execute replace(definition,anchor,$body$
   result:=atum.agent_runtime_start(p_computer,p_incarnation,p_digest,p_agent,'owner',p_generation);
   result:=jsonb_set(result,'{binding}',atum_private.s2_native_runtime_scope(result->'binding'));
$body$);
  select pg_get_functiondef('atum.agent_runtime_credential_check(text)'::regprocedure) into definition;
  anchor:=' return result;';
  if cardinality(string_to_array(definition,anchor)) is distinct from 2 then
    raise exception '0527 credential predecessor drift'; end if;
  execute replace(definition,anchor,' return atum_private.s2_native_runtime_scope(result);');
  select pg_get_functiondef('atum.host_bridge_lease(uuid,uuid,text,uuid,uuid,bigint,uuid,text)'::regprocedure) into definition;
  anchor:='return jsonb_build_object(''lease_id'',p_lease_id,''expires_at'',deadline,''binding'',r);';
  if cardinality(string_to_array(definition,anchor)) is distinct from 2 then
    raise exception '0527 lease predecessor drift'; end if;
  execute replace(definition,anchor,'return jsonb_build_object(''lease_id'',p_lease_id,''expires_at'',deadline,
    ''binding'',atum_private.s2_native_runtime_scope(r));');
end
$migration$;

-- Native turns reuse the funding ledger, policy revision and shared daily locks.
-- A native Matrix source has no legacy project or cloud AI task/admission row.
alter table atum_private.company_funding_reservations drop constraint company_funding_reservations_scope_0395;
alter table atum_private.company_funding_reservations add constraint company_funding_reservations_scope_0395
 check(scope_kind in ('legacy_project','company_channel','company_private_cos','native_turn'));
do $$
declare shape text;
begin
 select pg_get_constraintdef(oid) into shape from pg_constraint
 where conrelid='atum_private.company_funding_reservations'::regclass and conname='company_funding_reservations_shape_0395';
 execute 'alter table atum_private.company_funding_reservations drop constraint company_funding_reservations_shape_0395';
 execute 'alter table atum_private.company_funding_reservations add constraint company_funding_reservations_shape_0395 check (' ||
   substr(shape,8,length(shape)-8) || ' or (scope_kind=''native_turn'' and requester is not null and agent is not null
   and task is null and cloud_admission_reservation is null and project is null and actor is null
   and request is null and audience_generation is null))';
end $$;
create function atum_private.company_daily_budget_available(p_company uuid,p_requester uuid,p_ceiling bigint)
returns boolean language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare policy atum_private.company_funding_policy; company_used bigint; requester_used bigint;
begin
 select * into policy from atum_private.company_funding_policy where company=p_company for update;
 if not found or not policy.enabled or p_ceiling>policy.task_limit then return false; end if;
 perform pg_advisory_xact_lock(hashtextextended('company-ai-daily:'||p_company::text||':'||current_date::text,323));
 perform pg_advisory_xact_lock(hashtextextended('company-ai-requester-daily:'||p_requester::text||':'||current_date::text,323));
 select u.company_used,u.requester_used into company_used,requester_used from atum_private.company_funding_usage_0395(p_company,p_requester) u;
 return (policy.company_daily_limit_micro_protons is null or company_used+p_ceiling<=policy.company_daily_limit_micro_protons)
 and (requester_used+p_ceiling<=coalesce(policy.requester_daily_limit_micro_protons,policy.task_limit));
end $$;
revoke all on function atum_private.company_daily_budget_available(uuid,uuid,bigint) from public,anon,authenticated,service_role;
-- All existing funding callers count native holds through their existing reader.
do $$
declare definition text; anchor text := '''company_private_cos''';
begin
 select pg_get_functiondef('atum_private.company_funding_usage_0395(uuid,uuid)'::regprocedure) into definition;
 if cardinality(string_to_array(definition,anchor)) is distinct from 2 then raise exception '0527 usage predecessor drift'; end if;
 execute replace(definition,anchor,anchor||',''native_turn''');
end $$;

-- An operator-enrolled pilot tariff gives the single managed-turn reservation
-- a server-side ceiling. A guest can neither select the payer nor quote a price.
create table atum_private.s2_company_turn_tariffs (
  agent uuid primary key references atum.principals(id),
  room text not null,
  micro_protons bigint not null check (micro_protons > 0)
);
create table atum_private.s2_company_turn_receipts (
  payer uuid not null references atum.principals(id),
  agent uuid not null references atum.principals(id),
  room text not null,
  event text not null,
  source jsonb not null,
  hold uuid not null unique references ledger.holds(id),
  amount bigint not null,
  funding uuid not null references atum_private.company_funding_reservations(id),
  opened_at timestamptz not null default clock_timestamp(),
  settlement uuid,
  expired boolean not null default false,
  primary key(payer,agent,room,event)
);
alter table atum_private.s2_company_turn_tariffs enable row level security;
alter table atum_private.s2_company_turn_receipts enable row level security;
revoke all on atum_private.s2_company_turn_tariffs,atum_private.s2_company_turn_receipts
  from public,anon,authenticated,service_role;

create function atum.s2_company_turn(p_credential text,p_room text,p_event text,p_source jsonb,p_phase text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b jsonb; payer_id uuid; agent_id uuid; member_id uuid; channel_id uuid;
  policy atum_private.company_funding_policy; funding_id uuid;
  price bigint; stamp text; wallet_result jsonb; turn atum_private.s2_company_turn_receipts;
begin
  b:=atum.company_host_binding(p_credential);
  if b#>>'{audience,kind}' is distinct from 'company'
    or p_room is null or length(p_room)>512 or p_room !~ '^![^[:space:]]+$'
    or p_event is null or length(p_event)>512 or p_event !~ '^\$[^[:space:]]+$'
    or coalesce(p_phase,'') not in ('reserve','settle','check')
    or not coalesce(atum_private.json_keys_exact(p_source,array[
      'channelId','memberPrincipal','admissionGeneration','channelGeneration','threadRootEventId']),false)
    or length(p_source->>'threadRootEventId')>512
    or coalesce(p_source->>'threadRootEventId','') !~ '^\$[^[:space:]]+$'
    then raise exception 'matrix_denied'; end if;
  payer_id:=(b->>'payer')::uuid;
  agent_id:=(b->>'agent')::uuid;
  member_id:=(p_source->>'memberPrincipal')::uuid;
  channel_id:=(p_source->>'channelId')::uuid;
  perform 1 from atum_private.company_memberships m
    join atum.principals h on h.id=m.member and h.kind='human' and h.state='active'
    join atum_private.company_channel_admissions a on a.company=m.company and a.member=m.member
    join atum_private.company_channels c on c.company=a.company and c.id=a.channel
    join atum_private.company_channel_rooms cr on cr.company=c.company and cr.channel=c.id and cr.room=p_room
    where m.company=payer_id and m.member=member_id and m.state='active'
      and a.channel=channel_id and a.state='active' and a.membership_epoch=m.admission_epoch
      and a.generation=(p_source->>'admissionGeneration')::bigint
      and c.generation=(p_source->>'channelGeneration')::bigint
      and c.state='active' and c.visibility='public' for share of m,h,a,c,cr;
  if not found or atum_private.company_project_reader_ready_room(payer_id,channel_id) is distinct from p_room
    then raise exception 'matrix_denied'; end if;
  select t.micro_protons into price from atum_private.s2_company_turn_tariffs t
    where t.agent=agent_id and t.room=p_room for share;
  if not found then raise exception 'matrix_denied'; end if;
  if p_phase='check' then return jsonb_build_object('state','checked'); end if;
  perform atum_private.hermes_wallet_lock(payer_id);
  stamp:='hermes-company-turn:'||encode(sha256(convert_to(
    jsonb_build_array(payer_id,agent_id,p_room,p_event)::text,'UTF8')),'hex');
  select * into turn from atum_private.s2_company_turn_receipts r
    where (r.payer,r.agent,r.room,r.event)=(payer_id,agent_id,p_room,p_event) for update;
  if found then
    if turn.source is distinct from p_source then raise exception 'matrix_denied'; end if;
    if p_phase='reserve' then return jsonb_build_object('state','duplicate'); end if;
    if turn.settlement is not null then return jsonb_build_object('state','settled','operation',turn.settlement); end if;
    if turn.expired or turn.opened_at < clock_timestamp()-interval '2 hours' then raise exception 'matrix_denied'; end if;
    select * into policy from atum_private.company_funding_policy where company=payer_id for share;
    if not policy.enabled or policy.revision is distinct from (select funding_revision
      from atum_private.company_funding_reservations where id=turn.funding)
      then return jsonb_build_object('state','policy_refused'); end if;
    wallet_result:=ledger.settle_usage(turn.hold,turn.amount,stamp||':settle');
    update atum_private.company_funding_reservations set charged=turn.amount where id=turn.funding;
    update atum_private.s2_company_turn_receipts set settlement=(wallet_result->>'operation')::uuid
      where hold=turn.hold;
    return jsonb_build_object('state','settled','operation',wallet_result->>'operation');
  end if;
  if p_phase<>'reserve' then raise exception 'matrix_denied'; end if;
  if not atum_private.company_daily_budget_available(payer_id,member_id,price)
    then return jsonb_build_object('state','policy_refused'); end if;
  select * into policy from atum_private.company_funding_policy where company=payer_id for share;
  begin
    wallet_result:=ledger._hold(payer_id,price,'usage',stamp||':reserve',atum_private.company_ledger_accounts(payer_id));
  exception when raise_exception then
    if sqlerrm='ledger_insufficient_protons' then return jsonb_build_object('state','insufficient_funds'); end if;
    raise;
  end;
  insert into atum_private.company_funding_reservations(company,funding_revision,ceiling,hold,scope_kind,requester,agent,model_ceiling,compute_seconds)
   values(payer_id,policy.revision,price,(wallet_result->>'hold')::uuid,'native_turn',member_id,agent_id,price,1)
   returning id into funding_id;
  insert into atum_private.s2_company_turn_receipts(payer,agent,room,event,source,hold,amount,funding)
    values(payer_id,agent_id,p_room,p_event,p_source,(wallet_result->>'hold')::uuid,price,funding_id);
  return jsonb_build_object('state','reserved');
end $$;
revoke all on function atum.s2_company_turn(text,text,text,jsonb,text) from public,anon,authenticated;
grant execute on function atum.s2_company_turn(text,text,text,jsonb,text) to service_role;
-- Any conversational board effect in the enrolled pilot shares the source
-- and membership incarnation that was reserved before inference.
create function atum_private.s2_company_board_turn_current(p_binding jsonb, p_source jsonb, p_proof jsonb)
returns boolean language sql security definer set search_path=pg_catalog,pg_temp as $$
  select exists(select 1 from atum_private.s2_company_turn_tariffs
    where agent=(p_binding->>'agent')::uuid and room=p_source->>'room')
  and exists(select 1 from atum_private.s2_company_turn_receipts t
    where t.payer=(p_binding->>'payer')::uuid and t.agent=(p_binding->>'agent')::uuid
      and t.room=p_source->>'room' and t.event=p_source->>'event' and not t.expired
      and t.opened_at>=clock_timestamp()-interval '2 hours'
      and exists(select 1 from atum_private.company_memberships m
       join atum_private.company_channel_admissions a on a.company=m.company and a.member=m.member
       where m.company=t.payer and m.member=(t.source->>'memberPrincipal')::uuid and m.state='active'
       and a.channel=(t.source->>'channelId')::uuid and a.state='active' and a.membership_epoch=m.admission_epoch
       and a.generation=(t.source->>'admissionGeneration')::bigint)
      and exists(select 1 from atum_private.company_funding_reservations f
       join atum_private.company_funding_policy p on p.company=f.company
       where f.id=t.funding and p.enabled and p.revision=f.funding_revision)
      and p_proof @> t.source)
$$;
revoke all on function atum_private.s2_company_board_turn_current(jsonb,jsonb,jsonb)
  from public,anon,authenticated,service_role;
do $migration$
declare definition text; anchor text := 'v_result:=atum_private.company_channel_task_receipt(b,source,input,p_verified);';
begin
  select pg_get_functiondef('atum.company_host_execute(text,jsonb,jsonb)'::regprocedure) into definition;
  if cardinality(string_to_array(definition,anchor)) is distinct from 2 then
    raise exception '0527 board predecessor drift'; end if;
  execute replace(definition,anchor,$body$
    if source->>'kind'='owner_turn' and exists (select 1 from atum_private.s2_company_turn_tariffs
      where agent=(b->>'agent')::uuid) and not atum_private.s2_company_board_turn_current(b,source,p_verified)
      then raise exception 'matrix_denied'; end if;
  $body$ || anchor);
end
$migration$;

-- Generic wallet sweepers skip hermes-* holds, so the S2 billing service
-- closes abandoned pilot reservations in its own normal polling loop.
create function atum_private.s2_company_turn_expire_one() returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare turn atum_private.s2_company_turn_receipts;
begin
  select * into turn from atum_private.s2_company_turn_receipts
    where settlement is null and not expired and opened_at < clock_timestamp()-interval '2 hours'
    order by opened_at limit 1;
  if not found then return false; end if;
  perform atum_private.hermes_wallet_lock(turn.payer);
  perform 1 from atum_private.s2_company_turn_receipts where hold=turn.hold and settlement is null
    and not expired for update;
  if not found then return true; end if; -- another sweeper won; keep draining
  perform ledger.release(turn.hold,'hermes-company-turn-expire:'||turn.hold::text);
  update atum_private.s2_company_turn_receipts set expired=true where hold=turn.hold;
  return true;
end $$;
revoke all on function atum_private.s2_company_turn_expire_one() from public,anon,authenticated;
grant execute on function atum_private.s2_company_turn_expire_one() to service_role;
notify pgrst,'reload schema';
commit;
