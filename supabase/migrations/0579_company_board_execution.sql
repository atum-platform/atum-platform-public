-- Company board cards stay the shared ledger. One fenced execution per dispatch ID.
begin;
set local lock_timeout = '5s';

create table atum_private.company_board_execution_policy (
  company uuid primary key references atum_private.company_workspaces(principal) on delete cascade,
  enabled boolean not null default false
);

create table atum_private.company_board_execution_categories (
  company uuid not null references atum_private.company_board_execution_policy(company) on delete cascade,
  category text not null check (category ~ '^[a-z][a-z0-9_-]{0,47}$'),
  label text not null check (length(label) between 1 and 120),
  cos_enabled boolean not null default false,
  spends_money boolean not null default false,
  external_send boolean not null default false,
  primary key (company, category)
);

create table atum_private.company_board_executions (
  dispatch uuid primary key,
  company uuid not null,
  card uuid not null,
  card_revision bigint not null,
  audience text not null check (audience in ('company','channel')),
  channel uuid,
  channel_generation bigint,
  category text not null,
  agent uuid not null references atum.principals(id),
  actor uuid not null references atum.principals(id),
  actor_kind text not null check (actor_kind in ('human','cos')),
  requester uuid not null references atum.principals(id),
  requester_epoch bigint not null,
  cos_binding jsonb,
  placement jsonb not null,
  state text not null default 'queued' check (state in ('queued','enqueued','running','succeeded','failed','revoked')),
  native_task text,
  receipt jsonb,
  error text,
  created_at timestamptz not null default clock_timestamp(),
  deadline timestamptz,
  unique (agent,native_task),
  foreign key (company,card) references atum_private.company_board_cards(company,id) on delete cascade,
  foreign key (company,category) references atum_private.company_board_execution_categories(company,category),
  check ((audience='channel') = (channel is not null and channel_generation is not null)),
  check ((actor_kind='cos') = (cos_binding is not null))
);
create unique index company_board_execution_one_active
  on atum_private.company_board_executions(company,card) where state in ('queued','enqueued','running');
create index company_board_execution_card on atum_private.company_board_executions(company,card,created_at desc);
create index company_board_execution_work on atum_private.company_board_executions(agent,created_at)
  where state in ('queued','enqueued','running');

alter table atum_private.company_board_execution_policy enable row level security;
alter table atum_private.company_board_execution_categories enable row level security;
alter table atum_private.company_board_executions enable row level security;
revoke all on atum_private.company_board_execution_policy,atum_private.company_board_execution_categories,
  atum_private.company_board_executions from public,anon,authenticated,service_role;

-- Shape of the public projection is independent of internal host IDs and requester epochs.
create function atum_private.board_execution_document(e atum_private.company_board_executions) returns jsonb
language sql stable set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object('dispatchId',e.dispatch,'companyId',e.company,'cardId',e.card,
    'cardRevision',e.card_revision,'audience',jsonb_build_object('kind',e.audience,'channelId',e.channel),
    'category',e.category,'agentId',e.agent,'createdBy',
    case when e.actor_kind='cos' then jsonb_build_object('kind','cos','agentId',e.actor)
      else jsonb_build_object('kind','human','memberRef',atum_private.company_member_ref(e.company,e.actor)) end,
    'state',e.state,'nativeTaskId',e.native_task,'receipt',e.receipt,'error',e.error,'createdAt',e.created_at)
$$;

create function atum_private.board_execution_placement(p_company uuid,p_agent uuid) returns jsonb
language plpgsql set search_path=pg_catalog,pg_temp as $$
declare b jsonb;
begin
  b := atum_private.company_host_agent_binding(p_agent);
  if b->>'companyId' is distinct from p_company::text or b#>>'{audience,kind}' <> 'company_agent'
    then return null; end if;
  perform 1 from atum_private.agent_runtime_hosts h where h.computer=(b->>'computer')::uuid
    and h.incarnation=(b->>'incarnation')::uuid for share;
  if not found then return null; end if;
  perform 1 from atum_private.company_agent_hires h
    join atum_private.company_hire_policy p on p.company=h.company and p.enabled
    join atum_private.cloud_enrollments ce on ce.agent=h.agent and ce.owner=h.company
      and ce.executor=h.executor and ce.kind='company_agent' and ce.state='active' and ce.trust='trusted'
    where h.id=(b->>'hireId')::uuid and h.entitlement is not null and h.paid_through_at>clock_timestamp()
    for share of p,ce;
  if not found then return null; end if;
  return b;
exception when raise_exception then
  if sqlerrm='matrix_denied' then return null; end if;
  raise;
end $$;

-- Matrix turns and board executions share the specialist's inference slot.
create function atum_private.board_execution_slot_busy(p_company uuid,p_agent uuid) returns boolean
language sql set search_path=pg_catalog,pg_temp as $$
  select exists(select 1 from atum_private.s2_company_turn_receipts
    where payer=p_company and agent=p_agent and completed_at is null and not expired
      and opened_at>=clock_timestamp()-interval '5 minutes')
$$;

-- Lock the current grant and card under the same transaction as each execution transition.
create function atum_private.board_execution_error(e atum_private.company_board_executions,b jsonb) returns text
language plpgsql set search_path=pg_catalog,pg_temp as $$
declare c atum_private.company_board_cards;
begin
  if b is null or b is distinct from e.placement then return 'placement_withdrawn'; end if;
  if e.deadline<=clock_timestamp() and (e.state='running'
    or not atum_private.board_execution_slot_busy(e.company,e.agent)) then
    return case when e.state='running' then 'outcome_unknown' else 'executor_unreachable' end;
  end if;
  perform 1 from atum_private.company_board_execution_policy p
    join atum_private.company_board_execution_categories q on q.company=p.company
    where p.company=e.company and p.enabled and q.category=e.category
      and not q.spends_money and not q.external_send and (e.actor_kind='human' or q.cos_enabled)
    for share of p,q;
  if not found then return 'policy_withdrawn'; end if;
  perform 1 from atum_private.company_memberships m join atum.principals h on h.id=m.member
    where m.company=e.company and m.member=e.requester and m.state='active'
      and m.admission_epoch=e.requester_epoch and h.kind='human' and h.state='active' for share of m,h;
  if not found then return 'membership_withdrawn'; end if;
  select * into c from atum_private.company_board_cards where company=e.company and id=e.card for share;
  if not found or c.revision<>e.card_revision or c.archived or not c.source_valid
    or c.status in ('done','suggested') or c.project is not null
    or (c.publication_kind,c.publication_channel) is distinct from (e.audience,e.channel)
    then return 'card_changed'; end if;
  if e.actor_kind='cos' and not exists(
    select 1 from atum_private.company_ai_agents ai
    where ai.company=e.company and ai.agent=e.actor and ai.enabled and ai.state='ready'
      and ai.revision=(e.cos_binding->>'bindingRevision')::bigint for share
  ) then return 'cos_authority_withdrawn'; end if;
  if e.channel is not null then
    perform 1 from atum_private.company_channels ch
      join atum_private.company_channel_admissions ca on ca.company=ch.company and ca.channel=ch.id
      where ch.company=e.company and ch.id=e.channel and ch.generation=e.channel_generation
        and ch.state='active' and ch.visibility='public' and ca.member=e.requester and ca.state='active'
        and ca.membership_epoch=e.requester_epoch
        and ch.id=(b->>'channelId')::uuid for share of ch,ca;
    if not found then return 'audience_withdrawn'; end if;
  end if;
  if e.state='running' and not exists(
    select 1 from atum_private.company_funding_policy p
    join atum_private.s2_company_turn_receipts t on t.payer=p.company and t.policy_revision=p.revision
    where p.company=e.company and p.enabled and t.agent=e.agent
      and t.room='board-execution' and t.event=e.dispatch::text and not t.expired
  ) then return 'funding_unavailable'; end if;
  return null;
end $$;

create function atum_private.board_execution_assign(
  p_requester uuid,p_company uuid,p_card uuid,p_dispatch uuid,p_revision bigint,p_agent uuid,p_category text,p_cos jsonb
) returns jsonb language plpgsql set search_path=pg_catalog,pg_temp as $$
declare c atum_private.company_board_cards; e atum_private.company_board_executions;
  b jsonb; v_actor uuid; v_role text; v_epoch bigint; v_channel_generation bigint; v_error text;
begin
  if p_dispatch is null or p_agent is null or p_revision is null or p_category is null
    then raise exception 'matrix_invalid'; end if;
  v_role := atum_private.company_role_v13(p_requester,p_company);
  v_actor := coalesce((p_cos->>'agent')::uuid,p_requester);
  b := atum_private.board_execution_placement(p_company,p_agent);
  perform pg_advisory_xact_lock(hashtextextended('board-execution:'||p_company::text||':'||p_card::text,579));
  select * into c from atum_private.company_board_cards where company=p_company and id=p_card for share;
  if not found or not atum_private.company_board_card_visible(p_requester,c) then raise exception 'matrix_not_found'; end if;
  if p_cos is null and v_role not in ('owner','admin') and not exists(
    select 1 from atum_private.company_board_card_members
      where company=p_company and card=p_card and member=p_requester and relation='owner'
  ) then raise exception 'matrix_denied'; end if;
  if p_cos is not null and (c.publication_kind<>'company' or p_cos->>'companyId' is distinct from p_company::text
    or p_cos#>>'{audience,kind}' is distinct from 'company') then raise exception 'matrix_denied'; end if;

  select * into e from atum_private.company_board_executions where dispatch=p_dispatch;
  if found then
    if (e.company,e.card,e.actor,e.card_revision,e.agent,e.category)
        is distinct from (p_company,p_card,v_actor,p_revision,p_agent,p_category)
      then raise exception 'matrix_request_conflict' using errcode='PT409'; end if;
    return atum_private.board_execution_document(e);
  end if;

  if b is null then raise exception 'matrix_denied'; end if;
  perform 1 from atum_private.company_board_execution_categories q
    where q.company=p_company and q.category=p_category for share;
  if not found then raise exception 'matrix_denied'; end if;
  if c.revision<>p_revision then raise exception 'matrix_conflict'; end if;
  select * into e from atum_private.company_board_executions where company=p_company and card=p_card
    and state in ('queued','enqueued','running') for update;
  if found then
    -- A human can revoke a live dispatch before reassigning. A timed-out dispatch
    -- can be retried with a fresh ID against the current card revision.
    if e.deadline is null or e.deadline>clock_timestamp() or (e.state<>'running'
      and atum_private.board_execution_slot_busy(e.company,e.agent)) then raise exception 'matrix_conflict'; end if;
    update atum_private.company_board_executions set state='failed',
      error=case when e.state='running' then 'outcome_unknown' else 'executor_unreachable' end
      where dispatch=e.dispatch;
  end if;

  if p_cos is not null and exists(select 1 from atum_private.company_board_executions x
    where x.company=p_company and x.card=p_card and x.card_revision=p_revision
      and x.state in ('succeeded','failed','revoked'))
    then raise exception 'matrix_conflict'; end if;

  select admission_epoch into v_epoch from atum_private.company_memberships
    where company=p_company and member=p_requester and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  select generation into v_channel_generation from atum_private.company_channels
    where company=p_company and id=c.publication_channel for share;
  insert into atum_private.company_board_executions(dispatch,company,card,card_revision,audience,channel,
    channel_generation,category,agent,actor,actor_kind,requester,requester_epoch,cos_binding,placement)
  values(p_dispatch,p_company,p_card,p_revision,c.publication_kind,c.publication_channel,v_channel_generation,
    p_category,p_agent,v_actor,case when p_cos is null then 'human' else 'cos' end,p_requester,v_epoch,p_cos,b)
  on conflict(dispatch) do nothing returning * into e;
  if not found then raise exception 'matrix_request_conflict' using errcode='PT409'; end if;
  v_error := atum_private.board_execution_error(e,b);
  if v_error is not null then raise exception 'matrix_denied'; end if;
  return atum_private.board_execution_document(e);
end $$;

create function atum.company_board_execution_capability(p_actor uuid,p_company uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare enabled boolean; categories jsonb; agents jsonb;
begin
  perform atum_private.company_role_v13(p_actor,p_company);
  select p.enabled into enabled from atum_private.company_board_execution_policy p where p.company=p_company;
  if enabled then
    select jsonb_agg(jsonb_build_object('category',q.category,'label',q.label) order by q.category) into categories
      from atum_private.company_board_execution_categories q where q.company=p_company
        and not q.spends_money and not q.external_send;
    select jsonb_agg(h.agent order by h.agent) into agents from atum_private.company_agent_hires h
      where h.company=p_company and atum_private.board_execution_placement(p_company,h.agent) is not null;
  end if;
  return jsonb_build_object('assignToAgent',coalesce(enabled and categories is not null and agents is not null,false),
    'categories',coalesce(categories,'[]'::jsonb),'agentIds',coalesce(agents,'[]'::jsonb));
end $$;

create function atum.company_board_execution_human(p_actor uuid,p_company uuid,p_card uuid,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare c atum_private.company_board_cards; e atum_private.company_board_executions;
  v_role text; v_dispatch uuid; v_error text; b jsonb;
begin
  if p_input->>'operation'='assign' then
    return atum_private.board_execution_assign(p_actor,p_company,p_card,(p_input->>'dispatchId')::uuid,
      (p_input->>'cardRevision')::bigint,(p_input->>'agentId')::uuid,p_input->>'category',null);
  end if;
  v_role := atum_private.company_role_v13(p_actor,p_company);
  perform 1 from atum_private.company_memberships m join atum.principals h on h.id=m.member
    where m.company=p_company and m.member=p_actor and m.state='active'
      and h.kind='human' and h.state='active' for share of m,h;
  if not found then raise exception 'matrix_denied'; end if;
  select * into c from atum_private.company_board_cards where company=p_company and id=p_card for share;
  if not found or not atum_private.company_board_card_visible(p_actor,c) then raise exception 'matrix_not_found'; end if;
  if p_input->>'operation'='list' then
    -- Resolve the placement before taking execution-row locks, as the host does.
    select * into e from atum_private.company_board_executions where company=p_company and card=p_card
      and state in ('queued','enqueued','running');
    if found then
      b := atum_private.board_execution_placement(p_company,e.agent);
      select * into e from atum_private.company_board_executions where dispatch=e.dispatch for update;
      if e.state in ('queued','enqueued','running') then
        v_error := atum_private.board_execution_error(e,b);
        if v_error is not null then
          update atum_private.company_board_executions set state='failed',error=v_error where dispatch=e.dispatch;
        end if;
      end if;
    end if;
    return jsonb_build_object('assignments',coalesce((
      select jsonb_agg(atum_private.board_execution_document(x) order by x.created_at desc)
      from (select * from atum_private.company_board_executions where company=p_company and card=p_card
        order by created_at desc limit 30) x
      where x.audience=c.publication_kind and x.channel is not distinct from c.publication_channel
        and (x.channel is null or x.channel_generation=(select generation from atum_private.company_channels
          where company=p_company and id=x.channel))
    ),'[]'::jsonb));
  end if;
  if p_input->>'operation' is distinct from 'revoke' then raise exception 'matrix_invalid'; end if;
  if v_role not in ('owner','admin') and not exists(
    select 1 from atum_private.company_board_card_members
      where company=p_company and card=p_card and member=p_actor and relation='owner'
  ) then raise exception 'matrix_denied'; end if;
  v_dispatch := (p_input->>'dispatchId')::uuid;
  select * into e from atum_private.company_board_executions where company=p_company and card=p_card
    and dispatch=v_dispatch and audience=c.publication_kind and channel is not distinct from c.publication_channel for update;
  if not found then raise exception 'matrix_not_found'; end if;
  if e.state in ('queued','enqueued','running') then
    update atum_private.company_board_executions set state='revoked',error='revoked'
      where dispatch=v_dispatch returning * into e;
  end if;
  return atum_private.board_execution_document(e);
end $$;

-- Reuse native company inference funding, including mutual exclusion with Matrix
-- turns, the existing company/requester daily caps, and cumulative key metering.
-- The receipt namespace below is internal and cannot be passed as a Matrix room.
create function atum_private.board_execution_fund(e atum_private.company_board_executions) returns text
language plpgsql set search_path=pg_catalog,pg_temp as $$
declare p atum_private.company_funding_policy; m atum_private.hermes_usage_keys;
  v_balance bigint; v_budget bigint; v_company_used bigint; v_requester_used bigint;
begin
  select * into p from atum_private.company_funding_policy where company=e.company for update;
  if not found or not p.enabled or p.task_limit<40500 then return 'funding_unavailable'; end if;
  v_balance := atum_private.hermes_wallet_lock(e.company);
  if v_balance<50000::bigint*40500 then return 'funding_unavailable'; end if;
  if atum_private.board_execution_slot_busy(e.company,e.agent) then return 'busy'; end if;
  v_budget := (p.task_limit/40500)*40500;
  if p.company_daily_limit_micro_protons is not null or p.requester_daily_limit_micro_protons is not null then
    select u.company_used,u.requester_used into v_company_used,v_requester_used
      from atum_private.company_funding_usage_0395(e.company,e.requester) u;
    if v_company_used>p.company_daily_limit_micro_protons-v_budget
      or v_requester_used>p.requester_daily_limit_micro_protons-v_budget then return 'funding_unavailable'; end if;
  end if;
  select * into m from atum_private.hermes_usage_keys where payer=e.company and agent=e.agent
    and audience_type='company' and purpose='chat' and (state->>'final')::boolean is not true for update;
  if not found then return 'funding_unavailable'; end if;
  insert into atum_private.s2_company_turn_receipts(payer,agent,room,event,source,amount,
    usage_ceiling,policy_revision,daily_budget_micro_protons)
  values(e.company,e.agent,'board-execution',e.dispatch::text,jsonb_build_object('memberPrincipal',e.requester),0,
    greatest((m.state->>'settled')::bigint,ceil(coalesce((m.state->>'raw_highwater')::numeric,0)*1000000)::bigint)
      + v_budget/40500,p.revision,v_budget);
  update atum_private.hermes_cap_outbox set revision=revision+1 where key_hash=m.key_hash;
  return null;
end $$;

create or replace function atum.company_usage_ceiling_pre_0542(p_payer uuid,p_agent uuid) returns bigint
language sql security definer set search_path=pg_catalog,pg_temp as $$
 select max(t.usage_ceiling) from atum_private.s2_company_turn_receipts t
 join atum_private.company_funding_policy p on p.company=t.payer and p.enabled
 where t.payer=p_payer and t.agent=p_agent and not t.expired
 and (t.completed_at is null or t.completed_at>clock_timestamp()-interval '60 seconds')
 and p.revision=t.policy_revision and t.opened_at>=clock_timestamp()-interval '2 hours'
 and (exists(select 1 from atum_private.s2_company_turn_tariffs e where e.agent=t.agent and e.room=t.room)
   or (t.room='board-execution' and exists(
     select 1 from atum_private.company_board_executions e
     where e.company=t.payer and e.agent=t.agent and e.dispatch::text=t.event
       and (e.state='succeeded' or (e.state='running' and atum_private.board_execution_error(
         e,atum_private.board_execution_placement(e.company,e.agent)) is null)))))
$$;

create function atum_private.board_execution_close_funding() returns trigger
language plpgsql set search_path=pg_catalog,pg_temp as $$
begin
  update atum_private.s2_company_turn_receipts set completed_at=clock_timestamp()
    where payer=old.company and agent=old.agent and room='board-execution' and event=old.dispatch::text;
  update atum_private.hermes_cap_outbox set revision=revision+1 where key_hash in (
    select key_hash from atum_private.hermes_usage_keys where payer=old.company and agent=old.agent
  );
  return null;
end $$;
create trigger board_execution_close_funding after update of state on atum_private.company_board_executions
  for each row when (old.state='running' and new.state<>'running')
  execute function atum_private.board_execution_close_funding();
create trigger board_execution_delete_funding after delete on atum_private.company_board_executions
  for each row when (old.state='running') execute function atum_private.board_execution_close_funding();

create function atum.company_board_execution_host(p_credential text,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b jsonb; placement jsonb; v_company uuid; v_agent uuid; v_dispatch uuid;
  e atum_private.company_board_executions; c atum_private.company_board_cards;
  v_op text; v_native text; v_summary text; v_error text; grant_start boolean := false; funding_ready boolean := false;
begin
  b := atum.company_host_binding(p_credential);
  v_company := (b->>'companyId')::uuid;
  v_agent := (b->>'agent')::uuid;
  v_op := p_input->>'operation';
  if v_op='capability' then
    if b#>>'{audience,kind}' is distinct from 'company' then raise exception 'matrix_denied'; end if;
    return atum.company_board_execution_capability((b->>'memberPrincipal')::uuid,v_company)
      || jsonb_build_object('categories',coalesce((
        select jsonb_agg(jsonb_build_object('category',q.category,'label',q.label) order by q.category)
        from atum_private.company_board_execution_categories q
        join atum_private.company_board_execution_policy p on p.company=q.company and p.enabled
        where q.company=v_company and q.cos_enabled and not q.spends_money and not q.external_send
      ),'[]'::jsonb),'cards',coalesce((
        select jsonb_agg(jsonb_build_object('cardId',candidate.id,'cardRevision',candidate.revision,'title',candidate.title)
          order by candidate.updated_at desc,candidate.id)
        from (select bc.* from atum_private.company_board_cards bc
          join atum_private.company_board_execution_policy p on p.company=bc.company and p.enabled
          where bc.company=v_company and bc.publication_kind='company' and bc.project is null
            and not bc.archived and bc.source_valid and bc.status not in ('done','suggested')
            and not exists(select 1 from atum_private.company_board_executions x
              where x.company=bc.company and x.card=bc.id and (x.state in ('queued','enqueued','running')
                or (x.card_revision=bc.revision and x.state in ('succeeded','failed','revoked'))))
          order by bc.updated_at desc,bc.id limit 30) candidate
      ),'[]'::jsonb));
  end if;
  if v_op='assign' then
    if b#>>'{audience,kind}' is distinct from 'company' then raise exception 'matrix_denied'; end if;
    return atum_private.board_execution_assign((b->>'memberPrincipal')::uuid,v_company,(p_input->>'cardId')::uuid,
      (p_input->>'dispatchId')::uuid,(p_input->>'cardRevision')::bigint,(p_input->>'agentId')::uuid,p_input->>'category',b);
  end if;
  if b#>>'{audience,kind}' is distinct from 'company_agent' then raise exception 'matrix_denied'; end if;
  placement := atum_private.board_execution_placement(v_company,v_agent);
  if v_op='poll' then
    select dispatch into v_dispatch from atum_private.company_board_executions
      where company=v_company and agent=v_agent and state in ('queued','enqueued','running')
      order by (state='running') desc,created_at,dispatch limit 1;
  else
    v_dispatch := (p_input->>'dispatchId')::uuid;
  end if;
  select * into e from atum_private.company_board_executions
    where dispatch=v_dispatch and company=v_company and agent=v_agent for update;
  if not found then
    if v_op in ('poll','inspect') then return jsonb_build_object('dispatch',null); end if;
    raise exception 'matrix_not_found';
  end if;
  if v_op='poll' and e.state in ('queued','enqueued') then
    if atum_private.board_execution_slot_busy(e.company,e.agent) then
      if e.deadline is not null then
        update atum_private.company_board_executions set deadline=null where dispatch=e.dispatch returning * into e;
      end if;
    elsif e.deadline is null then
      update atum_private.company_board_executions set deadline=clock_timestamp()+interval '10 minutes'
        where dispatch=e.dispatch returning * into e;
    end if;
  end if;
  if e.state in ('queued','enqueued','running') then
    v_error := atum_private.board_execution_error(e,placement);
    if v_error is not null then
      update atum_private.company_board_executions set state='failed',error=v_error
        where dispatch=e.dispatch returning * into e;
    end if;
  end if;

  v_native := p_input->>'nativeTaskId';
  if v_op in ('enqueue','claim','check','receipt')
    and (v_native is null or v_native !~ '^t_[a-z0-9]{6,32}$'
      or (e.native_task is not null and e.native_task<>v_native))
    then raise exception 'matrix_conflict'; end if;

  if v_op='enqueue' and e.state='queued' then
    update atum_private.company_board_executions set native_task=v_native,state='enqueued'
      where dispatch=e.dispatch returning * into e;
  elsif v_op='claim' and e.state='enqueued' then
    v_error := atum_private.board_execution_fund(e);
    if v_error is null then
      update atum_private.company_board_executions set state='running',deadline=clock_timestamp()+interval '4 minutes'
        where dispatch=e.dispatch returning * into e;
      grant_start := true;
    elsif v_error='busy' then
      -- This is not an execution attempt; a live chat can postpone eligibility.
      if e.deadline is not null then
        update atum_private.company_board_executions set deadline=null where dispatch=e.dispatch returning * into e;
      end if;
    else
      update atum_private.company_board_executions set state='failed',error=v_error
        where dispatch=e.dispatch returning * into e;
    end if;
  elsif v_op='check' and e.state='running' then
    -- Cap sync records the provider-observed limit on the live company key.
    -- The outbox's delivered marker can also mean disabled, and an already
    -- sufficient cap can require no write. Verify the actual observed state.
    select exists(
      select 1 from atum_private.s2_company_turn_receipts t
      join atum_private.hermes_usage_keys k on k.payer=t.payer and k.agent=t.agent
        and k.audience_type='company' and k.purpose='chat'
      where t.payer=e.company and t.agent=e.agent and t.room='board-execution' and t.event=e.dispatch::text
        and k.state->>'write_state'='idle' and (k.state->>'provider_disabled')::boolean is false
        and k.state->>'disable_reason' is null and (k.state->>'final')::boolean is not true
        and (k.state->>'applied_limit')::bigint>=t.usage_ceiling
        and (k.state->>'applied_limit')::bigint>greatest((k.state->>'settled')::bigint,
          ceil(coalesce((k.state->>'raw_highwater')::numeric,0)*1000000)::bigint)
    ) into funding_ready;
  elsif v_op='receipt' and e.state='running' then
    v_summary := p_input->>'summary';
    if p_input->>'outcome'='succeeded' and length(btrim(v_summary)) between 1 and 8000 then
      update atum_private.company_board_executions set state='succeeded',receipt=jsonb_build_object(
        'dispatchId',e.dispatch,'nativeTaskId',e.native_task,'summary',v_summary,'completedAt',clock_timestamp(),
        'evidence',jsonb_build_array(jsonb_build_object('kind','hermes_kanban','taskId',e.native_task)))
        where dispatch=e.dispatch returning * into e;
    elsif p_input->>'outcome'='failed' and p_input->'summary'='null'::jsonb then
      update atum_private.company_board_executions set state='failed',error='worker_failed'
        where dispatch=e.dispatch returning * into e;
    else
      raise exception 'matrix_invalid';
    end if;
  elsif v_op='receipt' and e.state='succeeded'
    and (p_input->>'outcome' is distinct from 'succeeded' or e.receipt->>'summary' is distinct from p_input->>'summary')
    then raise exception 'matrix_request_conflict' using errcode='PT409';
  end if;

  if grant_start then
    select * into strict c from atum_private.company_board_cards where company=e.company and id=e.card;
  end if;
  -- Only the one granted start receives card content. Other operations return
  -- native identifiers and state, including after revocation.
  return jsonb_build_object('dispatch',jsonb_build_object('dispatchId',e.dispatch,'state',e.state,
    'nativeTaskId',e.native_task,'error',e.error),'start',grant_start,'fundingReady',funding_ready,
    'card',case when grant_start then jsonb_build_object('title',c.title,'description',c.description) end);
end $$;

revoke all on function atum_private.board_execution_document(atum_private.company_board_executions),
  atum_private.board_execution_placement(uuid,uuid),
  atum_private.board_execution_slot_busy(uuid,uuid),
  atum_private.board_execution_error(atum_private.company_board_executions,jsonb),
  atum_private.board_execution_assign(uuid,uuid,uuid,uuid,bigint,uuid,text,jsonb),
  atum_private.board_execution_close_funding(),
  atum_private.board_execution_fund(atum_private.company_board_executions)
  from public,anon,authenticated,service_role;
revoke all on function atum.company_board_execution_capability(uuid,uuid),
  atum.company_board_execution_human(uuid,uuid,uuid,jsonb),atum.company_board_execution_host(text,jsonb)
  from public,anon,authenticated;
grant execute on function atum.company_board_execution_capability(uuid,uuid),
  atum.company_board_execution_human(uuid,uuid,uuid,jsonb),atum.company_board_execution_host(text,jsonb)
  to service_role;
notify pgrst,'reload schema';
commit;
