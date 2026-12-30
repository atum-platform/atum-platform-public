-- Wave A extends the Master Board and the native execution ledger.
begin;
set local lock_timeout = '5s';

alter table atum_private.company_boards
  add column key_prefix text not null default 'TSK' check (key_prefix ~ '^[A-Z0-9]{2,6}$'),
  add column next_card_number bigint not null default 1 check (next_card_number > 0);

create function atum_private.wave_a_labels_valid(p_labels text[]) returns boolean
language sql immutable set search_path=pg_catalog,pg_temp as $$
  select coalesce(array_ndims(p_labels),1)=1 and cardinality(p_labels)<=10
    and not exists(select 1 from unnest(p_labels) l where l is null or length(btrim(l)) not between 1 and 32
      or length(l)>32 or l ~ '[[:cntrl:]]')
$$;

alter table atum_private.company_board_cards
  drop constraint company_board_cards_status_check,
  add constraint company_board_cards_status_check
    check (status in ('suggested','to_do','in_progress','blocked','done','cancelled')),
  drop constraint company_board_cards_priority_check,
  alter column priority set default 'none',
  add constraint company_board_cards_priority_check check (priority in ('none','low','medium','high','urgent')) not valid,
  add column short_key text check (short_key ~ '^[A-Z0-9]{2,6}-[1-9][0-9]{0,18}$'),
  add column state_group text generated always as (case status
    when 'suggested' then 'triage' when 'to_do' then 'backlog' when 'in_progress' then 'started'
    when 'blocked' then 'blocked' when 'done' then 'completed' when 'cancelled' then 'cancelled' end) stored,
  add column labels text[] not null default '{}' check (atum_private.wave_a_labels_valid(labels)),
  add column sort_rank text collate "C" not null default 'U' check (sort_rank ~ '^[0-9A-Za-z]{1,64}$'),
  add column snoozed_until timestamptz check (snoozed_until is null or isfinite(snoozed_until)),
  add column duplicate_of_card uuid,
  add column parent_card uuid,
  add column ball_holder_kind text not null default 'unassigned' check (ball_holder_kind in ('human','bot','unassigned')),
  add column ball_holder_actor uuid references atum.principals(id) on delete set null,
  add column ball_reason text not null default 'needs_action' check (ball_reason in
    ('triage','needs_action','approval_needed','review_needed','bot_running','blocked_dependency','waiting_funding','done','cancelled')),
  add column ball_followup_reason text check (ball_followup_reason in ('review_needed','waiting_funding')),
  add column executor_bot uuid,
  add column acceptance_criteria text check (length(acceptance_criteria) between 1 and 4000),
  add column spend_ceiling_micro_usd bigint check (spend_ceiling_micro_usd between 0 and 9007199254740991),
  add column execution_category text,
  add column requires_approval boolean not null default false,
  add constraint wave_a_parent_fk foreign key (company,parent_card)
    references atum_private.company_board_cards(company,id) on delete set null (parent_card),
  add constraint wave_a_duplicate_fk foreign key (company,duplicate_of_card)
    references atum_private.company_board_cards(company,id) on delete set null (duplicate_of_card),
  add constraint wave_a_executor_fk foreign key (company,executor_bot)
    references atum_private.company_bots(company,id) on delete set null (executor_bot),
  add constraint wave_a_card_category_fk foreign key (company,execution_category)
    references atum_private.company_board_execution_categories(company,category) on delete set null (execution_category),
  add constraint wave_a_no_self_reference check (id is distinct from parent_card and id is distinct from duplicate_of_card);
alter table atum_private.company_board_execution_categories add column auto_complete boolean not null default false;

with numbered as (
  select company,id,row_number() over (partition by company order by created_at,id) n
  from atum_private.company_board_cards
)
update atum_private.company_board_cards c set short_key='TSK-'||numbered.n,
  priority=case when c.priority='normal' then 'none' else c.priority end,
  ball_reason=case c.status when 'suggested' then 'triage' when 'done' then 'done' else 'needs_action' end
from numbered where (numbered.company,numbered.id)=(c.company,c.id);
update atum_private.company_boards b set next_card_number=counts.n+1
from (select company,count(*) n from atum_private.company_board_cards group by company) counts
where b.company=counts.company;
alter table atum_private.company_board_cards
  alter column short_key set not null,
  add unique (company,short_key),
  validate constraint company_board_cards_priority_check;
create index wave_a_rank on atum_private.company_board_cards(company,state_group,sort_rank,id) where not archived;
create index wave_a_parent on atum_private.company_board_cards(company,parent_card) where parent_card is not null;
create index wave_a_duplicate on atum_private.company_board_cards(company,duplicate_of_card) where duplicate_of_card is not null;

-- Applies to old and new create paths, including CoS intake and welcome cards.
create function atum_private.wave_a_card_defaults() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if tg_op='INSERT' then
    update atum_private.company_boards set next_card_number=next_card_number+1 where company=new.company
    returning key_prefix||'-'||(next_card_number-1) into new.short_key;
  end if;
  if new.priority='normal' then new.priority:='none'; end if;
  if tg_op='INSERT' or new.status is distinct from old.status then
    new.ball_reason:=case new.status when 'suggested' then 'triage' when 'done' then 'done'
      when 'cancelled' then 'cancelled' else 'needs_action' end;
    new.ball_holder_kind:='unassigned';
    new.ball_holder_actor:=null;
    new.ball_followup_reason:=null;
  end if;
  if new.ball_holder_actor is null then new.ball_holder_kind:='unassigned'; end if;
  return new;
end $$;
create trigger wave_a_card_defaults before insert or update on atum_private.company_board_cards
for each row execute function atum_private.wave_a_card_defaults();

create table atum_private.company_board_card_blocks (
  company uuid not null,
  blocker_card uuid not null,
  blocked_card uuid not null,
  primary key (company,blocker_card,blocked_card),
  foreign key (company,blocker_card) references atum_private.company_board_cards(company,id) on delete cascade,
  foreign key (company,blocked_card) references atum_private.company_board_cards(company,id) on delete cascade,
  check (blocker_card<>blocked_card)
);
create index wave_a_blocked on atum_private.company_board_card_blocks(company,blocked_card);

create table atum_private.company_card_approvals (
  id uuid primary key default gen_random_uuid(),
  company uuid not null,
  card uuid not null,
  card_revision bigint not null,
  approval_kind text not null check (approval_kind in ('workspace_tools','shared_publish','spend_override','external_send')),
  requested_by uuid references atum.principals(id) on delete set null,
  requested_bot uuid,
  action_payload jsonb not null,
  payload_digest text not null check (payload_digest ~ '^[a-f0-9]{64}$'),
  summary text not null check (length(btrim(summary)) between 1 and 400),
  required_tier text not null check (required_tier in ('owner_admin','leadership')),
  state text not null default 'pending' check (state in ('pending','approved','rejected','expired','consumed')),
  decided_by uuid references atum.principals(id) on delete set null,
  decided_at timestamptz,
  expires_at timestamptz not null default (clock_timestamp()+interval '15 minutes'),
  consumed_by_dispatch uuid references atum_private.company_board_executions(dispatch) on delete cascade,
  foreign key (company,card) references atum_private.company_board_cards(company,id) on delete cascade,
  foreign key (company,requested_bot) references atum_private.company_bots(company,id) on delete cascade,
  check ((state='consumed')=(consumed_by_dispatch is not null))
);
create index wave_a_approval_card on atum_private.company_card_approvals(company,card,card_revision,expires_at);
create unique index wave_a_approval_dispatch on atum_private.company_card_approvals(consumed_by_dispatch);

create table atum_private.company_board_saved_views (
  company uuid not null references atum_private.company_boards(company) on delete cascade,
  id uuid not null default gen_random_uuid(),
  scope text not null check (scope in ('personal','channel','company')),
  channel uuid,
  created_by uuid not null references atum.principals(id) on delete cascade,
  name text not null check (length(btrim(name)) between 1 and 100),
  definition jsonb not null,
  revision bigint not null default 1,
  primary key (company,id),
  foreign key (company,channel) references atum_private.company_channels(company,id) on delete cascade,
  check ((scope='channel')=(channel is not null))
);

create index wave_a_saved_views_creator on atum_private.company_board_saved_views(company,created_by);

create table atum_private.company_gbrain_doc_card_links (
  company uuid not null,
  doc_path text not null,
  card uuid not null,
  link_kind text not null check (link_kind in ('source','artifact','reference')),
  primary key (company,doc_path,card,link_kind),
  foreign key (company,card) references atum_private.company_board_cards(company,id) on delete cascade
);
create index wave_a_backlinks_card on atum_private.company_gbrain_doc_card_links(company,card);

alter table atum_private.company_board_card_blocks enable row level security;
alter table atum_private.company_card_approvals enable row level security;
alter table atum_private.company_board_saved_views enable row level security;
alter table atum_private.company_gbrain_doc_card_links enable row level security;
revoke all on atum_private.company_board_card_blocks,atum_private.company_card_approvals,
  atum_private.company_board_saved_views,atum_private.company_gbrain_doc_card_links
  from public,anon,authenticated,service_role;

create function atum_private.wave_a_primary_owner(c atum_private.company_board_cards) returns uuid
language sql stable set search_path=pg_catalog,pg_temp as $$
  select cm.member from atum_private.company_board_card_members cm
  where (cm.company,cm.card)=(c.company,c.id) and cm.relation='owner'
    and atum_private.company_board_card_visible(cm.member,c)
  order by cm.primary_owner desc,cm.added_at,cm.member limit 1
$$;

create function atum_private.wave_a_can_approve(
  p_actor uuid,c atum_private.company_board_cards,p_tier text
) returns boolean language sql stable set search_path=pg_catalog,pg_temp as $$
  select atum_private.company_board_card_visible(p_actor,c) and exists(
    select 1 from atum_private.company_memberships m
    join atum_private.company_workspaces w on w.principal=m.company
    where m.company=c.company and m.member=p_actor and m.state='active'
      and (m.role='admin' or w.owner=p_actor or (
        p_tier='leadership' and exists(select 1 from atum_private.company_channel_leads l
          join atum_private.company_channels ch on (ch.company,ch.id)=(l.company,l.channel)
          where l.company=c.company and l.channel=c.publication_channel and l.member=p_actor and l.active
            and ch.state='active' and ch.bot_audience_tier in ('members','leadership')))))
$$;

create function atum_private.wave_a_approval_state(a atum_private.company_card_approvals,p_revision bigint) returns text
language sql stable set search_path=pg_catalog,pg_temp as $$
  select case when a.state in ('pending','approved') and
    (a.expires_at<=statement_timestamp() or a.card_revision<>p_revision) then 'expired' else a.state end
$$;

create function atum_private.wave_a_ball(c atum_private.company_board_cards)
returns table(kind text,actor uuid,reason text)
language sql stable set search_path=pg_catalog,pg_temp as $$
  select case when f.actor is null then 'unassigned' when f.reason='bot_running' then 'bot' else 'human' end,
    f.actor,f.reason
  from (select
    case when c.status in ('done','cancelled') or c.archived then null
      when c.status='suggested' then atum_private.wave_a_primary_owner(c)
      when a.id is not null then r.member
      else coalesce(e.agent,atum_private.wave_a_primary_owner(c)) end actor,
    case when c.status in ('done','cancelled') then c.status
      when c.status='suggested' then 'triage'
      when c.archived then 'needs_action'
      when a.id is not null then 'approval_needed'
      when e.agent is not null then 'bot_running'
      when coalesce(c.ball_followup_reason,c.ball_reason) in ('review_needed','waiting_funding')
        then coalesce(c.ball_followup_reason,c.ball_reason)
      when c.status='blocked' then 'blocked_dependency'
      else 'needs_action' end reason
    from (select 1) singleton
    left join lateral (
      select x.id,x.required_tier from atum_private.company_card_approvals x
      where (x.company,x.card)=(c.company,c.id) and atum_private.wave_a_approval_state(x,c.revision)='pending'
      order by x.expires_at,x.id limit 1
    ) a on true
    left join lateral (
      select m.member from atum_private.company_memberships m
      join atum_private.company_workspaces w on w.principal=m.company
      where m.company=c.company and a.id is not null and atum_private.wave_a_can_approve(m.member,c,a.required_tier)
      order by (m.member=w.owner) desc,m.member limit 1
    ) r on true
    left join atum_private.company_board_executions e on (e.company,e.card,e.card_revision)=(c.company,c.id,c.revision)
      and e.state in ('queued','enqueued','running')
  ) f
$$;

create function atum_private.wave_a_editable(p_actor uuid,c atum_private.company_board_cards) returns boolean
language sql stable set search_path=pg_catalog,pg_temp as $$
  select atum_private.wave_a_can_approve(p_actor,c,'owner_admin') or c.created_actor=p_actor or exists(
    select 1 from atum_private.company_board_card_members m
    where (m.company,m.card,m.member)=(c.company,c.id,p_actor) and m.relation='owner')
$$;

-- The board lock serializes graph edits as well as key assignment.
create function atum_private.wave_a_lock_board(p_company uuid) returns void
language plpgsql set search_path=pg_catalog,pg_temp as $$
begin
  perform 1 from atum_private.company_boards where company=p_company for update;
  if not found then raise exception 'matrix_denied'; end if;
end $$;

create function atum_private.wave_a_touch_board(p_company uuid) returns void
language sql set search_path=pg_catalog,pg_temp as $$
  update atum_private.company_boards set revision=revision+1,updated_at=clock_timestamp() where company=p_company
$$;

create function atum_private.wave_a_path_channel(p_path text) returns uuid
language sql immutable set search_path=pg_catalog,pg_temp as $$
  select case when p_path ~ '^/Channels/[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}/'
    then split_part(p_path,'/',3)::uuid end
$$;

-- A canonical path, with no alternate encodings, dot components or glob syntax.
create function atum_private.wave_a_doc_path_valid(p_path text) returns boolean
language sql immutable set search_path=pg_catalog,pg_temp as $$
  select length(p_path) between 9 and 768
    and p_path ~ '^/(Shared|Leadership|OwnerAdmin|Channels/[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12})(/[[:alnum:]_. -]+)+$'
    and p_path !~ '/[.]{1,2}(/|$)'
$$;

create function atum_private.wave_a_doc_visible(p_actor uuid,p_company uuid,p_path text) returns boolean
language plpgsql stable set search_path=pg_catalog,pg_temp as $$
declare v_channel uuid:=atum_private.wave_a_path_channel(p_path); v_folder text:=split_part(p_path,'/',2);
begin
  if not coalesce(atum_private.wave_a_doc_path_valid(p_path),false) then return false; end if;
  perform atum_private.company_role_v13(p_actor,p_company);
  if not exists(select 1 from atum.principals where id=p_company and state='active') then return false; end if;
  if v_folder='Shared' then return true; end if;
  if v_channel is not null and not atum_private.company_channel_audience(p_actor,p_company,v_channel) then return false; end if;
  return case when v_folder in ('Leadership','OwnerAdmin') then
    atum.company_effective_tier(p_company,p_actor,null)='owner_admin'
    else atum.company_effective_tier(p_company,p_actor,v_channel) in ('members','team_lead','owner_admin') end;
exception when raise_exception then
  if sqlerrm='matrix_denied' then return false; end if;
  raise;
end $$;

create function atum_private.wave_a_card_document(p_actor uuid,c atum_private.company_board_cards) returns jsonb
language sql stable set search_path=pg_catalog,pg_temp as $$
  select case when atum_private.company_board_card_visible(p_actor,c) then
    atum_private.company_board_card_document_v11(p_actor,c.company,c.id)||jsonb_build_object(
      'shortKey',c.short_key,'status',c.status,'stateGroup',c.state_group,'priority',c.priority,
      'labels',c.labels,'sortRank',c.sort_rank,'snoozedUntil',c.snoozed_until,'executorBot',c.executor_bot,
      'acceptanceCriteria',c.acceptance_criteria,'spendCeilingMicroUsd',c.spend_ceiling_micro_usd,
      'executionCategory',c.execution_category,'requiresApproval',c.requires_approval,'ball',(
        select jsonb_build_object('kind',b.kind,'reason',b.reason,'actor',case when b.kind='human'
          then atum_private.company_member_ref(c.company,b.actor) else b.actor::text end)
        from atum_private.wave_a_ball(c) b),
      'parentCard',(select r.id from atum_private.company_board_cards r
        where (r.company,r.id)=(c.company,c.parent_card) and atum_private.company_board_card_visible(p_actor,r)),
      'duplicateOfCard',(select r.id from atum_private.company_board_cards r
        where (r.company,r.id)=(c.company,c.duplicate_of_card) and atum_private.company_board_card_visible(p_actor,r)),
      'children',coalesce((select jsonb_agg(r.id order by r.id) from atum_private.company_board_cards r
        where (r.company,r.parent_card)=(c.company,c.id) and atum_private.company_board_card_visible(p_actor,r)),'[]'),
      'blocks',coalesce((select jsonb_agg(r.id order by r.id) from atum_private.company_board_card_blocks k
        join atum_private.company_board_cards r on (r.company,r.id)=(k.company,k.blocked_card)
        where (k.company,k.blocker_card)=(c.company,c.id) and atum_private.company_board_card_visible(p_actor,r)),'[]'),
      'blockedBy',coalesce((select jsonb_agg(r.id order by r.id) from atum_private.company_board_card_blocks k
        join atum_private.company_board_cards r on (r.company,r.id)=(k.company,k.blocker_card)
        where (k.company,k.blocked_card)=(c.company,c.id) and atum_private.company_board_card_visible(p_actor,r)),'[]'),
      'approvals',coalesce((select jsonb_agg(jsonb_build_object('id',a.id,'kind',a.approval_kind,
        'summary',a.summary,'payloadDigest',a.payload_digest,
        'payload',case when a.requested_by=p_actor or atum_private.wave_a_can_approve(p_actor,c,a.required_tier)
          then a.action_payload end,'state',atum_private.wave_a_approval_state(a,c.revision),
        'requiredTier',a.required_tier,'expiresAt',a.expires_at,'decidedAt',a.decided_at,
        'canDecide',atum_private.wave_a_can_approve(p_actor,c,a.required_tier)) order by a.expires_at desc,a.id)
        from (select * from atum_private.company_card_approvals x where (x.company,x.card,x.card_revision)=(c.company,c.id,c.revision)
          order by x.expires_at desc,x.id limit 30) a),'[]'),
      'documents',coalesce((select jsonb_agg(jsonb_build_object('path',d.doc_path,'kind',d.link_kind)
        order by d.doc_path,d.link_kind) from atum_private.company_gbrain_doc_card_links d
        where (d.company,d.card)=(c.company,c.id) and atum_private.wave_a_doc_visible(p_actor,c.company,d.doc_path)),'[]'))
  end
$$;

create function atum_private.wave_a_closed(p_value jsonb,p_keys text[]) returns boolean
language sql immutable set search_path=pg_catalog,pg_temp as $$
  select case when jsonb_typeof(p_value)='object' then not exists(
    select 1 from jsonb_object_keys(p_value) k where not (k=any(p_keys))) else false end
$$;

create function atum_private.wave_a_filters_valid(p_filters jsonb) returns boolean
language sql immutable set search_path=pg_catalog,pg_temp as $$
  select atum_private.wave_a_closed(p_filters,array['priority','channelId','projectId','executorBot','label'])
    and not exists(select 1 from jsonb_each(case when jsonb_typeof(p_filters)='object' then p_filters else '{}' end) e
      where jsonb_typeof(e.value)<>'string' or case e.key
        when 'priority' then e.value#>>'{}' not in ('none','low','medium','high','urgent')
        when 'label' then length(e.value#>>'{}') not between 1 and 32
        else e.value#>>'{}' !~ '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$' end)
$$;

create function atum.company_board_wave_a_read(p_actor uuid,p_company uuid,p_input jsonb) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare c atum_private.company_board_cards; b atum_private.company_boards; v_data jsonb;
  v_lens text:=coalesce(p_input->>'lens','board'); v_sort text:=coalesce(p_input->>'sort','rank');
  v_limit integer;
  v_group_by text:=coalesce(p_input->>'groupBy','state_group');
  v_filters jsonb:=coalesce(p_input->'filters','{}'); v_cursors jsonb:=coalesce(p_input->'cursors','{}');
  v_groups text[];
begin
  perform atum_private.company_role_v13(p_actor,p_company);
  if not atum_private.wave_a_closed(p_input,array['cardId','shortKey','docPath','lens','sort','groupBy','limit','filters','cursors'])
    or octet_length(p_input::text)>8192 then raise exception 'matrix_invalid'; end if;
  v_limit:=coalesce((p_input->>'limit')::integer,25);
  if p_input ? 'cardId' or p_input ? 'shortKey' then
    select * into c from atum_private.company_board_cards x where x.company=p_company
      and (x.id=(p_input->>'cardId')::uuid or x.short_key=p_input->>'shortKey');
    if not found or not atum_private.company_board_card_visible(p_actor,c) then raise exception 'matrix_not_found'; end if;
    return jsonb_build_object('card',atum_private.wave_a_card_document(p_actor,c));
  end if;
  if p_input ? 'docPath' then
    if not atum_private.wave_a_doc_visible(p_actor,p_company,p_input->>'docPath')
      then raise exception 'matrix_not_found'; end if;
    return jsonb_build_object('cards',coalesce((select jsonb_agg(jsonb_build_object(
      'id',x.id,'shortKey',x.short_key,'title',x.title,'kind',d.link_kind) order by x.id,d.link_kind)
      from atum_private.company_gbrain_doc_card_links d
      join atum_private.company_board_cards x on (x.company,x.id)=(d.company,d.card)
      where d.company=p_company and d.doc_path=p_input->>'docPath'
        and atum_private.company_board_card_visible(p_actor,x)),'[]'));
  end if;
  v_groups:=case v_group_by when 'state_group' then array['triage','backlog','started','blocked','completed','cancelled']
    when 'priority' then array['none','low','medium','high','urgent'] end;
  if v_groups is null or v_lens not in ('board','needs_me','running','waiting','triage')
    or v_sort not in ('rank','due','priority','updated') or v_limit not between 1 and 100
    or not atum_private.wave_a_filters_valid(v_filters) or not atum_private.wave_a_closed(v_cursors,v_groups)
    then raise exception 'matrix_invalid'; end if;
  if exists(select 1 from jsonb_each(v_cursors) e where jsonb_typeof(e.value)<>'string'
    or length(e.value#>>'{}')>103 or e.value#>>'{}' !~ '^[0-9A-Za-z._:-]{1,65}/[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$')
    then raise exception 'matrix_invalid'; end if;
  select * into b from atum_private.company_boards where company=p_company;
  with visible as materialized (
    select x.*,case v_group_by when 'priority' then x.priority else x.state_group end grp,
      ((case v_sort
        when 'rank' then x.sort_rank
        when 'due' then coalesce(to_char(x.due_at at time zone 'UTC','YYYYMMDDHH24MISS.US'),'Z')
        when 'priority' then (array_position(array['urgent','high','medium','low','none'],x.priority))::text
        when 'updated' then to_char(999999999999999999-extract(epoch from x.updated_at)*1000000,'FM000000000000000000')
      end)||'/'||x.id::text) collate "C" page_key
    from atum_private.company_board_cards x
    cross join lateral atum_private.wave_a_ball(x) ball
    where x.company=p_company and not x.archived and atum_private.company_board_card_visible(p_actor,x)
      and (not (v_filters ? 'priority') or x.priority=v_filters->>'priority')
      and (not (v_filters ? 'channelId') or x.publication_channel=(v_filters->>'channelId')::uuid)
      and (not (v_filters ? 'executorBot') or x.executor_bot=(v_filters->>'executorBot')::uuid)
      and (not (v_filters ? 'label') or x.labels @> array[v_filters->>'label'])
      and (not (v_filters ? 'projectId') or (x.project=(v_filters->>'projectId')::uuid and exists(
        select 1 from atum_private.company_project_members pm where (pm.company,pm.project,pm.member)=(p_company,x.project,p_actor))))
      and case v_lens
        when 'board' then true
        when 'running' then ball.reason='bot_running'
        when 'triage' then x.status='suggested' and (x.snoozed_until is null or x.snoozed_until<=statement_timestamp())
        when 'needs_me' then (ball.actor=p_actor and ball.reason in ('needs_action','review_needed','blocked_dependency'))
          or exists(select 1 from atum_private.company_card_approvals a where (a.company,a.card)=(x.company,x.id)
            and x.status not in ('suggested','done','cancelled')
            and atum_private.wave_a_approval_state(a,x.revision)='pending' and atum_private.wave_a_can_approve(p_actor,x,a.required_tier))
        when 'waiting' then ball.reason in ('approval_needed','waiting_funding','blocked_dependency')
          or (ball.reason in ('needs_action','review_needed') and ball.actor is distinct from p_actor)
      end
  ), counts as (select grp,count(*) n from visible group by grp)
  select jsonb_agg(jsonb_build_object('group',g.grp,'count',coalesce(counts.n,0),
    'cards',page.cards,'nextCursor',page.cursor) order by g.ord) into v_data
  from unnest(v_groups) with ordinality g(grp,ord) left join counts using (grp)
  cross join lateral (
    select coalesce(jsonb_agg(atum_private.wave_a_card_document(p_actor,x) order by q.page_key)
        filter(where q.rn<=v_limit),'[]') cards,
      case when count(*)>v_limit then max(q.page_key) filter(where q.rn=v_limit) end cursor
    from (select v.id,v.page_key,row_number() over (order by v.page_key) rn from visible v
      where v.grp=g.grp and (not (v_cursors ? g.grp) or v.page_key>v_cursors->>g.grp)
      order by v.page_key limit v_limit+1) q
    join atum_private.company_board_cards x on (x.company,x.id)=(p_company,q.id)
  ) page;
  return jsonb_build_object('boardId',b.id,'revision',b.revision,'keyPrefix',b.key_prefix,'groups',v_data);
exception when invalid_text_representation or numeric_value_out_of_range then raise exception 'matrix_invalid';
end $$;

alter table atum_private.company_board_events
  drop constraint company_board_events_operation_check,
  add constraint company_board_events_operation_check
    check (operation in ('create','patch','checklist','attachment','accept','archive','undo','derive','remind','wave_a_status'));

create function atum_private.wave_a_status_event(
  c atum_private.company_board_cards,p_status text,p_actor uuid,p_origin text,p_dispatch uuid default null
) returns jsonb language plpgsql set search_path=pg_catalog,pg_temp as $$
declare v_event uuid:=gen_random_uuid(); v_at timestamptz:=clock_timestamp(); v_provenance jsonb;
begin
  v_provenance:=atum_private.company_board_provenance(c.company,p_actor,p_origin,v_event,v_at);
  insert into atum_private.company_board_events(id,company,board,card,card_revision,request,operation,origin,actor,changes,created_at)
  values(v_event,c.company,c.board,c.id,c.revision+1,coalesce(p_dispatch,v_event),'wave_a_status',p_origin,p_actor,
    jsonb_build_array(jsonb_build_object('field','wave_a_status','before',c.status,'after',p_status,'provenance',v_provenance)),v_at);
  return jsonb_set(c.field_provenance,'{status}',v_provenance);
end $$;

create function atum.company_board_wave_a_card(p_actor uuid,p_company uuid,p_card uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare c atum_private.company_board_cards; r atum_private.company_board_cards;
  v_patch jsonb:=p_input->'patch'; v_target uuid; v_op text:=p_input->>'operation';
  v_status text; v_field text; v_role text;
begin
  v_role:=atum_private.company_role_v13(p_actor,p_company);
  perform atum_private.wave_a_lock_board(p_company);
  select * into c from atum_private.company_board_cards where (company,id)=(p_company,p_card) for update;
  if not found or not atum_private.company_board_card_visible(p_actor,c) then raise exception 'matrix_not_found'; end if;
  if not atum_private.wave_a_editable(p_actor,c) then raise exception 'matrix_denied'; end if;
  if c.archived or c.revision is distinct from (p_input->>'expectedRevision')::bigint
    then raise exception 'matrix_conflict' using errcode='PT409'; end if;

  if v_op='patch' then
    if not atum_private.wave_a_closed(p_input,array['operation','expectedRevision','patch'])
      or not atum_private.wave_a_closed(v_patch,array['status','priority','labels','sortRank','snoozedUntil','duplicateOfCard',
        'parentCard','executorBot','acceptanceCriteria','spendCeilingMicroUsd','executionCategory','requiresApproval'])
      or v_patch='{}' or exists(select 1 from jsonb_each(v_patch) e where case
        when e.key='labels' then jsonb_typeof(e.value)<>'array'
        when e.key='requiresApproval' then jsonb_typeof(e.value)<>'boolean'
        when e.key='spendCeilingMicroUsd' then jsonb_typeof(e.value) not in ('null','number')
        when e.key in ('priority','sortRank','status') then jsonb_typeof(e.value)<>'string'
        else jsonb_typeof(e.value) not in ('null','string') end)
      then raise exception 'matrix_invalid'; end if;
    if v_patch ? 'labels' and exists(select 1 from jsonb_array_elements(v_patch->'labels') l
      where jsonb_typeof(l)<>'string') then raise exception 'matrix_invalid'; end if;
    if v_patch->>'spendCeilingMicroUsd' is not null and not exists(
      select 1 from atum_private.company_funding_policy f where f.company=p_company and f.enabled
        and (v_patch->>'spendCeilingMicroUsd')::bigint between 0 and f.task_limit/40500)
      then raise exception 'matrix_denied'; end if;
    -- Only the company budget authority writes delegation policy.
    if v_patch ?| array['executorBot','spendCeilingMicroUsd','executionCategory','requiresApproval']
      and v_role not in ('owner','admin') then raise exception 'matrix_denied'; end if;
    foreach v_field in array array['parentCard','duplicateOfCard'] loop
      if not (v_patch ? v_field) then continue; end if;
      v_target:=(v_patch->>v_field)::uuid;
      if v_target is not null then
        select * into r from atum_private.company_board_cards where (company,id)=(p_company,v_target);
        if not found or not atum_private.company_board_card_visible(p_actor,r) then raise exception 'matrix_not_found'; end if;
        if v_field='parentCard' and (r.publication_kind,r.publication_channel) is distinct from
          (c.publication_kind,c.publication_channel) then raise exception 'matrix_denied'; end if;
        if v_target=p_card or (v_field='parentCard' and (r.parent_card is not null or exists(
          select 1 from atum_private.company_board_cards x where (x.company,x.parent_card)=(p_company,p_card))))
          or (v_field='duplicateOfCard' and c.status<>'suggested')
          then raise exception 'matrix_conflict' using errcode='PT409'; end if;
      end if;
      if v_field='parentCard' then c.parent_card:=v_target; else c.duplicate_of_card:=v_target; end if;
    end loop;
    v_status:=coalesce(v_patch->>'status',c.status);
    -- Acceptance, ordinary moves and human completion keep their existing
    -- provenance in the legacy command. This seam owns cancellation and reopening.
    if v_patch ? 'status' and not (v_status='cancelled' or (c.status='cancelled' and v_status='to_do'))
      then raise exception 'matrix_invalid'; end if;
    if v_patch ? 'snoozedUntil' and c.status<>'suggested' then raise exception 'matrix_invalid'; end if;
    if v_patch ? 'executorBot' and v_patch->>'executorBot' is not null and not exists(
      select 1 from atum_private.company_bots bot where (bot.company,bot.id)=(p_company,(v_patch->>'executorBot')::uuid)
        and bot.state in ('active','provisioning')) then raise exception 'matrix_not_found'; end if;
    update atum_private.company_board_cards set status=v_status,
      field_provenance=case when v_status<>c.status
        then atum_private.wave_a_status_event(c,v_status,p_actor,'human') else c.field_provenance end,
      priority=case when v_patch ? 'priority' then v_patch->>'priority' else c.priority end,
      labels=case when v_patch ? 'labels' then array(select jsonb_array_elements_text(v_patch->'labels')) else c.labels end,
      sort_rank=case when v_patch ? 'sortRank' then v_patch->>'sortRank' else c.sort_rank end,
      snoozed_until=case when v_patch ? 'snoozedUntil' then (v_patch->>'snoozedUntil')::timestamptz else c.snoozed_until end,
      duplicate_of_card=c.duplicate_of_card,parent_card=c.parent_card,
      executor_bot=case when v_patch ? 'executorBot' then (v_patch->>'executorBot')::uuid else c.executor_bot end,
      acceptance_criteria=case when v_patch ? 'acceptanceCriteria' then v_patch->>'acceptanceCriteria' else c.acceptance_criteria end,
      spend_ceiling_micro_usd=case when v_patch ? 'spendCeilingMicroUsd' then (v_patch->>'spendCeilingMicroUsd')::bigint else c.spend_ceiling_micro_usd end,
      execution_category=case when v_patch ? 'executionCategory' then v_patch->>'executionCategory' else c.execution_category end,
      requires_approval=case when v_patch ? 'requiresApproval' then (v_patch->>'requiresApproval')::boolean else c.requires_approval end
    where (company,id)=(p_company,p_card);
  elsif v_op in ('block','unblock') then
    if not atum_private.wave_a_closed(p_input,array['operation','expectedRevision','targetCard'])
      then raise exception 'matrix_invalid'; end if;
    v_target:=(p_input->>'targetCard')::uuid;
    select * into r from atum_private.company_board_cards where (company,id)=(p_company,v_target);
    if not found or not atum_private.company_board_card_visible(p_actor,r) then raise exception 'matrix_not_found'; end if;
    if v_op='block' then
      if (r.publication_kind,r.publication_channel) is distinct from (c.publication_kind,c.publication_channel)
        then raise exception 'matrix_denied'; end if;
      if v_target=p_card or exists(with recursive descendants(id) as (
        select v_target union select k.blocked_card from atum_private.company_board_card_blocks k
          join descendants d on d.id=k.blocker_card where k.company=p_company
      ) select 1 from descendants where id=p_card) then raise exception 'matrix_conflict' using errcode='PT409'; end if;
      insert into atum_private.company_board_card_blocks values(p_company,p_card,v_target) on conflict do nothing;
    else
      delete from atum_private.company_board_card_blocks where (company,blocker_card,blocked_card)=(p_company,p_card,v_target);
    end if;
  elsif v_op in ('link_doc','unlink_doc') then
    if not atum_private.wave_a_closed(p_input,array['operation','expectedRevision','docPath','linkKind'])
      or coalesce(p_input->>'linkKind','') not in ('source','artifact','reference') then raise exception 'matrix_invalid'; end if;
    if not atum_private.wave_a_doc_visible(p_actor,p_company,p_input->>'docPath') then raise exception 'matrix_not_found'; end if;
    if v_op='link_doc' then
      insert into atum_private.company_gbrain_doc_card_links values(p_company,p_input->>'docPath',p_card,p_input->>'linkKind')
        on conflict do nothing;
    else
      delete from atum_private.company_gbrain_doc_card_links where (company,doc_path,card,link_kind)=
        (p_company,p_input->>'docPath',p_card,p_input->>'linkKind');
    end if;
  else raise exception 'matrix_invalid'; end if;

  update atum_private.company_board_cards set revision=revision+1,updated_actor=p_actor,updated_at=clock_timestamp()
    where (company,id)=(p_company,p_card) returning * into c;
  perform atum_private.wave_a_touch_board(p_company);
  return jsonb_build_object('card',atum_private.wave_a_card_document(p_actor,c));
exception when data_exception or check_violation or not_null_violation or foreign_key_violation then
  raise exception 'matrix_invalid';
end $$;

create function atum_private.wave_a_view_valid(p_view jsonb) returns boolean
language sql immutable set search_path=pg_catalog,pg_temp as $$
  select atum_private.wave_a_closed(p_view,array['layout','group_by','sort','filters','display_properties'])
    and coalesce(p_view->>'layout' in ('board','list'),false)
    and coalesce(p_view->>'group_by' in ('state_group','priority'),false)
    and coalesce(p_view->>'sort' in ('rank','due','priority','updated'),false)
    and atum_private.wave_a_filters_valid(p_view->'filters')
    and case when jsonb_typeof(p_view->'display_properties')='array' then
      jsonb_array_length(p_view->'display_properties')<=8 and not exists(
        select 1 from jsonb_array_elements(p_view->'display_properties') d
        where jsonb_typeof(d)<>'string' or d#>>'{}' not in ('short_key','status','priority','owners','due','labels','executor','ball')
      ) else false end
$$;
alter table atum_private.company_board_saved_views add check (atum_private.wave_a_view_valid(definition));
alter table atum_private.company_gbrain_doc_card_links add check (atum_private.wave_a_doc_path_valid(doc_path));

create function atum_private.wave_a_view_scope(p_actor uuid,p_company uuid,p_scope text,p_channel uuid) returns boolean
language sql stable set search_path=pg_catalog,pg_temp as $$
  select case p_scope when 'personal' then true when 'company' then true when 'channel' then
    exists(select 1 from atum_private.company_channels ch where (ch.company,ch.id)=(p_company,p_channel)
      and ch.state='active' and atum_private.company_channel_audience(p_actor,p_company,p_channel))
    else false end
$$;

create function atum.company_board_wave_a_views(p_actor uuid,p_company uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_role text; v_op text:=p_input->>'operation'; v atum_private.company_board_saved_views;
  v_channel uuid; v_scope text:=p_input->>'scope'; v_id uuid;
begin
  v_role:=atum_private.company_role_v13(p_actor,p_company);
  if not atum_private.wave_a_closed(p_input,array['operation','id','scope','channelId','name','definition','expectedRevision'])
    or octet_length(p_input::text)>4096 then raise exception 'matrix_invalid'; end if;
  v_channel:=(p_input->>'channelId')::uuid; v_id:=(p_input->>'id')::uuid;
  if v_op='list' then return jsonb_build_object('views',coalesce((
    select jsonb_agg(to_jsonb(x)-'created_by'-'company' order by x.name,x.id)
    from (select * from atum_private.company_board_saved_views s where s.company=p_company
      and (s.scope<>'personal' or s.created_by=p_actor)
      and atum_private.wave_a_view_scope(p_actor,p_company,s.scope,s.channel) order by s.name,s.id limit 100) x
  ),'[]')); end if;
  perform atum_private.wave_a_lock_board(p_company);
  if v_op='create' then
    if not atum_private.wave_a_view_scope(p_actor,p_company,v_scope,v_channel) then raise exception 'matrix_not_found'; end if;
    if v_scope='company' and v_role not in ('owner','admin') then raise exception 'matrix_denied'; end if;
    if v_scope='channel' and atum.company_effective_tier(p_company,p_actor,v_channel) not in ('owner_admin','team_lead')
      then raise exception 'matrix_denied'; end if;
    if not atum_private.wave_a_view_valid(p_input->'definition')
      or (v_scope<>'personal' and (p_input#>'{definition,filters}') ?| array['channelId','projectId','executorBot'])
      then raise exception 'matrix_invalid'; end if;
    -- The transaction holds the board lock across quota check and insert.
    if exists(select 1 from atum_private.company_board_saved_views
      where company=p_company and created_by=p_actor offset 99)
      then raise exception 'matrix_limit' using errcode='PT429'; end if;
    insert into atum_private.company_board_saved_views(company,scope,channel,created_by,name,definition)
      values(p_company,v_scope,v_channel,p_actor,p_input->>'name',p_input->'definition') returning * into v;
  elsif v_op in ('update','delete') then
    select * into v from atum_private.company_board_saved_views where (company,id)=(p_company,v_id) for update;
    if not found or (v.scope='personal' and v.created_by<>p_actor)
      or not atum_private.wave_a_view_scope(p_actor,p_company,v.scope,v.channel) then raise exception 'matrix_not_found'; end if;
    if (v.scope='company' and v_role not in ('owner','admin')) or (
      v.scope='channel' and atum.company_effective_tier(p_company,p_actor,v.channel) not in ('owner_admin','team_lead'))
      then raise exception 'matrix_denied'; end if;
    if v.revision is distinct from (p_input->>'expectedRevision')::bigint then raise exception 'matrix_conflict' using errcode='PT409'; end if;
    if v_op='delete' then
      delete from atum_private.company_board_saved_views where (company,id)=(p_company,v.id);
      return jsonb_build_object('deleted',v.id);
    end if;
    if not atum_private.wave_a_view_valid(p_input->'definition') or (
      v.scope<>'personal' and (p_input#>'{definition,filters}') ?| array['channelId','projectId','executorBot'])
      then raise exception 'matrix_invalid'; end if;
    update atum_private.company_board_saved_views set name=p_input->>'name',definition=p_input->'definition',revision=revision+1
      where (company,id)=(p_company,v.id) returning * into v;
  else raise exception 'matrix_invalid'; end if;
  return jsonb_build_object('view',to_jsonb(v)-'created_by'-'company');
exception when data_exception or check_violation or not_null_violation or foreign_key_violation then raise exception 'matrix_invalid';
end $$;

-- Only a current company-owned S2 placement can impersonate a fleet bot.
create function atum_private.wave_a_bot_placement(p_agent uuid) returns jsonb
language plpgsql set search_path=pg_catalog,pg_temp as $$
declare b jsonb;
begin
  perform pg_advisory_xact_lock_shared(hashtextextended('atum.answering:'||p_agent::text,0));
  select jsonb_build_object('agent',r.agent,'owner',r.owner,'companyId',r.owner,'payer',r.owner,
    'computer',r.computer,'incarnation',r.incarnation,'generation',r.generation,'botId',f.id,
    'audienceTier',f.audience_tier,'bindingRevision',f.revision,'authorityGeneration',w.generation,
    'executor',e.id,'hostDigest',h.digest,'audience',jsonb_build_object('kind','company_bot','id',f.id))
    into b
  from atum_private.agent_runtime r
  join atum_private.agent_runtime_hosts h on (h.computer,h.incarnation)=(r.computer,r.incarnation)
  join atum_private.company_bots f on (f.company,f.agent)=(r.owner,r.agent)
  join atum_private.company_workspaces w on w.principal=f.company and w.retired_at is null
  join atum.principals p on p.id=f.agent and p.kind='agent' and p.state='active'
  join atum.principals org on org.id=f.company and org.kind='organization' and org.state='active'
  join atum.matrix_agents ma on (ma.owner,ma.principal)=(f.company,f.agent)
  join atum.matrix_executors e on (e.id,e.owner,e.agent)=(f.executor,f.company,f.agent)
  join atum_private.cloud_enrollments ce on (ce.owner,ce.agent,ce.executor)=(f.company,f.agent,e.id)
  where r.agent=p_agent and r.runtime='hermes' and r.state='active' and r.desired='running' and r.generation>0
    and f.state='active' and e.kind='company_bot' and e.state='active'
    and ce.kind='company_bot' and ce.state='active' and ce.trust='trusted'
  for share of r,h,f,w,p,org,ma,e,ce;
  return b;
end $$;

create function atum_private.wave_a_bot_channel(p_company uuid,p_bot uuid,p_tier text,p_channel uuid) returns bigint
language sql set search_path=pg_catalog,pg_temp as $$
  select a.revision from atum_private.company_bot_channel_admissions a
  join atum_private.company_channels ch on (ch.company,ch.id)=(a.company,a.channel)
  where (a.company,a.bot,a.channel)=(p_company,p_bot,p_channel) and a.active and ch.state='active'
    and ch.bot_audience_tier=p_tier for share of a,ch
$$;

create function atum_private.wave_a_host_binding(p_credential text) returns jsonb
language plpgsql set search_path=pg_catalog,pg_temp as $$
declare c atum_private.agent_runtime_credentials; b jsonb;
  v_digest text:=encode(sha256(convert_to(p_credential,'UTF8')),'hex');
begin
  select * into c from atum_private.agent_runtime_credentials where digest=v_digest and expires_at>clock_timestamp();
  if not found then raise exception 'matrix_denied'; end if;
  if not exists(select 1 from atum_private.company_bots where agent=c.agent) then
    return atum.company_host_binding(p_credential);
  end if;
  b:=atum_private.wave_a_bot_placement(c.agent);
  if b is null or ((b->>'generation')::bigint,(b->>'computer')::uuid,(b->>'incarnation')::uuid)
    is distinct from (c.generation,c.computer,c.incarnation) then raise exception 'matrix_denied'; end if;
  perform 1 from atum_private.agent_runtime_credentials x where x.digest=v_digest and x.expires_at>clock_timestamp()
    and (x.agent,x.generation,x.computer,x.incarnation)=(c.agent,c.generation,c.computer,c.incarnation) for share;
  if not found then raise exception 'matrix_denied'; end if;
  return b;
end $$;

create function atum_private.wave_a_payload_digest(p_payload jsonb) returns text
language sql immutable strict set search_path=pg_catalog,pg_temp as $$
  select encode(sha256(convert_to(p_payload::text,'UTF8')),'hex')
$$;

create function atum.company_board_wave_a_approval(p_actor uuid,p_company uuid,p_card uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare c atum_private.company_board_cards; a atum_private.company_card_approvals;
  b record; v_op text:=p_input->>'operation'; v_kind text:=p_input->>'kind';
  v_payload jsonb:=p_input->'payload'; v_bot uuid;
begin
  perform atum_private.company_role_v13(p_actor,p_company);
  perform atum_private.wave_a_lock_board(p_company);
  select * into c from atum_private.company_board_cards where (company,id)=(p_company,p_card) for update;
  if not found or not atum_private.company_board_card_visible(p_actor,c) then raise exception 'matrix_not_found'; end if;
  if c.archived or c.status in ('suggested','done','cancelled') then raise exception 'matrix_conflict' using errcode='PT409'; end if;
  v_bot:=(p_input->>'requestedBot')::uuid;
  if v_op='request' then
    if not atum_private.wave_a_editable(p_actor,c) then raise exception 'matrix_denied'; end if;
    if not atum_private.wave_a_closed(p_input,array['operation','expectedRevision','kind','requestedBot','summary','payload'])
      or coalesce(v_kind,'') not in ('workspace_tools','shared_publish','spend_override','external_send')
      or jsonb_typeof(v_payload) is distinct from 'object' or octet_length(v_payload::text)>16384
      or coalesce(v_payload->>'agentId','') !~ '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'
      or coalesce(v_payload->>'category','') !~ '^[a-z][a-z0-9_-]{0,47}$'
      then raise exception 'matrix_invalid'; end if;
    if c.revision is distinct from (p_input->>'expectedRevision')::bigint then raise exception 'matrix_conflict' using errcode='PT409'; end if;
    if v_bot is not null and not exists(select 1 from atum_private.company_bots bot
      where (bot.company,bot.id,bot.agent)=(p_company,v_bot,(v_payload->>'agentId')::uuid)
        and bot.state='active') then raise exception 'matrix_not_found'; end if;
    insert into atum_private.company_card_approvals(company,card,card_revision,approval_kind,requested_by,
      requested_bot,action_payload,payload_digest,summary,required_tier)
    values(p_company,p_card,c.revision,v_kind,p_actor,v_bot,v_payload,atum_private.wave_a_payload_digest(v_payload),p_input->>'summary',
      case when v_kind in ('spend_override','external_send') then 'owner_admin' else 'leadership' end)
    returning * into a;
  elsif v_op in ('approve','reject') then
    if not atum_private.wave_a_closed(p_input,array['operation','id']) then raise exception 'matrix_invalid'; end if;
    select * into a from atum_private.company_card_approvals where (company,card,id)=(p_company,p_card,(p_input->>'id')::uuid) for update;
    if not found then raise exception 'matrix_not_found'; end if;
    perform 1 from atum_private.company_memberships where company=p_company and member=p_actor for share;
    perform 1 from atum_private.company_channel_leads
      where (company,channel,member)=(p_company,c.publication_channel,p_actor) for share;
    if not atum_private.wave_a_can_approve(p_actor,c,a.required_tier) then raise exception 'matrix_denied'; end if;
    if a.state in ('pending','approved') and (a.expires_at<=clock_timestamp() or a.card_revision<>c.revision) then
      update atum_private.company_card_approvals set state='expired' where id=a.id returning * into a;
    elsif a.state='pending' then
      update atum_private.company_card_approvals set state=case when v_op='approve' then 'approved' else 'rejected' end,
        decided_by=p_actor,decided_at=clock_timestamp() where id=a.id returning * into a;
    elsif a.state<>(case when v_op='approve' then 'approved' else 'rejected' end) then
      raise exception 'matrix_conflict' using errcode='PT409';
    end if;
  else raise exception 'matrix_invalid'; end if;
  select * into b from atum_private.wave_a_ball(c);
  update atum_private.company_board_cards set ball_holder_kind=b.kind,ball_holder_actor=b.actor,ball_reason=b.reason,
    ball_followup_reason=case when b.reason='approval_needed'
      then coalesce(c.ball_followup_reason,case when c.ball_reason in ('review_needed','waiting_funding') then c.ball_reason end) end
    where (company,id)=(p_company,p_card);
  perform atum_private.wave_a_touch_board(p_company);
  return jsonb_build_object('id',a.id,'state',a.state,'payloadDigest',a.payload_digest,'expiresAt',a.expires_at);
exception when data_exception or check_violation or not_null_violation or foreign_key_violation then raise exception 'matrix_invalid';
end $$;

alter table atum_private.company_board_executions
  add column fleet_admission_revision bigint,
  add column action_payload jsonb;

create function atum_private.wave_a_consume_approval(
  e atum_private.company_board_executions,c atum_private.company_board_cards,p_id uuid,p_kind text
) returns void language plpgsql set search_path=pg_catalog,pg_temp as $$
declare a atum_private.company_card_approvals;
begin
  select * into a from atum_private.company_card_approvals x where x.id=p_id
    and (x.company,x.card,x.card_revision)=(e.company,e.card,e.card_revision)
    and x.approval_kind=p_kind and x.payload_digest=atum_private.wave_a_payload_digest(e.action_payload)
    and (x.requested_bot is null or x.requested_bot=(e.placement->>'botId')::uuid)
    and x.state='approved' and x.expires_at>clock_timestamp() for update;
  if not found or a.decided_by is null then raise exception 'matrix_denied'; end if;
  perform 1 from atum_private.company_memberships where company=e.company and member=a.decided_by for share;
  perform 1 from atum_private.company_channel_leads
    where (company,channel,member)=(e.company,e.channel,a.decided_by) for share;
  if not atum_private.wave_a_can_approve(a.decided_by,c,a.required_tier) then raise exception 'matrix_denied'; end if;
  update atum_private.company_card_approvals set state='consumed',consumed_by_dispatch=e.dispatch where id=a.id
    and expires_at>clock_timestamp();
  if not found then raise exception 'matrix_denied'; end if;
end $$;

create or replace function atum_private.board_execution_error(e atum_private.company_board_executions,b jsonb) returns text
language plpgsql set search_path=pg_catalog,pg_temp as $$
declare c atum_private.company_board_cards; q atum_private.company_board_execution_categories;
  v_fleet boolean:=b#>>'{audience,kind}'='company_bot'; v_kind text;
begin
  if b is null or b is distinct from e.placement then return 'placement_withdrawn'; end if;
  if e.deadline<=clock_timestamp() and (e.state='running'
    or not atum_private.board_execution_slot_busy(e.company,e.agent)) then
    return case when e.state='running' then 'outcome_unknown' else 'executor_unreachable' end;
  end if;
  select cat.* into q from atum_private.company_board_execution_policy p
    join atum_private.company_board_execution_categories cat on cat.company=p.company
    where p.company=e.company and p.enabled and cat.category=e.category and (e.actor_kind='human' or cat.cos_enabled)
    for share of p,cat;
  if not found then return 'policy_withdrawn'; end if;
  perform 1 from atum_private.company_memberships m join atum.principals h on h.id=m.member
    where m.company=e.company and m.member=e.requester and m.state='active'
      and m.admission_epoch=e.requester_epoch and h.kind='human' and h.state='active' for share of m,h;
  if not found then return 'membership_withdrawn'; end if;
  select * into c from atum_private.company_board_cards where (company,id)=(e.company,e.card) for share;
  if not found or c.revision<>e.card_revision or c.archived or not c.source_valid
    or c.status in ('done','suggested','cancelled')
    or (c.publication_kind,c.publication_channel) is distinct from (e.audience,e.channel)
    or (c.execution_category is not null and c.execution_category<>e.category)
    or (c.executor_bot is not null and c.executor_bot is distinct from (b->>'botId')::uuid)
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
        and ch.state='active' and ca.member=e.requester and ca.state='active' and ca.membership_epoch=e.requester_epoch
        and (v_fleet or (ch.visibility='public' and ch.id=(b->>'channelId')::uuid)) for share of ch,ca;
    if not found then return 'audience_withdrawn'; end if;
    if v_fleet and (e.fleet_admission_revision is null or e.fleet_admission_revision is distinct from
      atum_private.wave_a_bot_channel(e.company,(b->>'botId')::uuid,b->>'audienceTier',e.channel))
      then return 'audience_withdrawn'; end if;
  elsif v_fleet and b->>'audienceTier'<>'members' then
    return 'audience_withdrawn';
  end if;
  if q.spends_money and (q.external_send or coalesce(c.spend_ceiling_micro_usd,0)=0)
    then return 'policy_withdrawn'; end if;
  if q.spends_money or q.external_send or c.requires_approval or e.action_payload is not null then
    v_kind:=case when q.spends_money then 'spend_override' when q.external_send then 'external_send' end;
    if e.action_payload is null or not exists(select 1 from atum_private.company_card_approvals a
      where a.consumed_by_dispatch=e.dispatch and (a.company,a.card,a.card_revision)=(e.company,e.card,e.card_revision)
        and (case when v_kind is null then a.approval_kind in ('workspace_tools','shared_publish') else a.approval_kind=v_kind end)
        and a.state='consumed' and a.payload_digest=atum_private.wave_a_payload_digest(e.action_payload)
        and (e.state='running' or a.expires_at>clock_timestamp())
        and atum_private.wave_a_can_approve(a.decided_by,c,a.required_tier))
      then return case when e.action_payload is null and (q.spends_money or q.external_send)
        then 'policy_withdrawn' else 'approval_required' end; end if;
  end if;
  if e.state='running' and not exists(
    select 1 from atum_private.company_funding_policy p
    join atum_private.s2_company_turn_receipts t on t.payer=p.company and t.policy_revision=p.revision
    where p.company=e.company and p.enabled and t.agent=e.agent
      and t.room='board-execution' and t.event=e.dispatch::text and not t.expired
  ) then return 'funding_unavailable'; end if;
  return null;
end $$;

-- The prior machine retains its legacy API and gets a separate Wave A assign
-- entry point for payload-bearing dispatches. Dispatch still uses the original
-- ledger and provider-cap receipt namespace.
do $patch$
declare f text;
begin
  select pg_get_functiondef(oid) into f from pg_proc where oid='atum_private.board_execution_placement(uuid,uuid)'::regprocedure
    and md5(prosrc)='098c8edbc5c3be0520988f608288fdee';
  if f is null then raise exception '0614 predecessor drift: atum_private.board_execution_placement'; end if;
  f:=replace(f,$from$  b := atum_private.company_host_agent_binding(p_agent);$from$,$to$  if exists(select 1 from atum_private.company_bots where agent=p_agent) then
    b:=atum_private.wave_a_bot_placement(p_agent);
    if b->>'companyId' is distinct from p_company::text or not exists(
      select 1 from atum_private.company_funding_policy where company=p_company and enabled)
      then return null; end if;
    return b;
  end if;
  b := atum_private.company_host_agent_binding(p_agent);$to$);
  execute f;
end
$patch$;

create function atum_private.wave_a_assign(
  p_requester uuid,p_company uuid,p_card uuid,p_dispatch uuid,p_revision bigint,p_agent uuid,p_category text,p_cos jsonb,
  p_action jsonb,p_fleet boolean
) returns jsonb language plpgsql set search_path=pg_catalog,pg_temp as $$
declare c atum_private.company_board_cards; e atum_private.company_board_executions;
  b jsonb; v_actor uuid; v_role text; v_epoch bigint; v_channel_generation bigint; v_error text;
  v_approval uuid:=(p_action->>'approvalId')::uuid;
  v_payload jsonb:=p_action->'actionPayload'; v_kind text:=p_action->>'approvalKind';
  v_admission bigint;
begin
  if p_dispatch is null or p_agent is null or p_revision is null or p_category is null
    then raise exception 'matrix_invalid'; end if;
  v_role := atum_private.company_role_v13(p_requester,p_company);
  v_actor := coalesce((p_cos->>'agent')::uuid,p_requester);
  b := atum_private.board_execution_placement(p_company,p_agent);
  perform atum_private.wave_a_lock_board(p_company);
  select * into c from atum_private.company_board_cards where company=p_company and id=p_card for update;
  if not found or not atum_private.company_board_card_visible(p_requester,c) then raise exception 'matrix_not_found'; end if;
  if p_cos is null and v_role not in ('owner','admin') and not exists(
    select 1 from atum_private.company_board_card_members
      where company=p_company and card=p_card and member=p_requester and relation='owner'
  ) then raise exception 'matrix_denied'; end if;
  if p_cos is not null and (c.publication_kind<>'company' or p_cos->>'companyId' is distinct from p_company::text
    or p_cos#>>'{audience,kind}' is distinct from 'company') then raise exception 'matrix_denied'; end if;

  if not p_fleet and b#>>'{audience,kind}'='company_bot' then raise exception 'matrix_denied'; end if;
  if p_action is not null and (not p_fleet or p_cos is not null
    or not atum_private.wave_a_closed(p_action,array['approvalId','approvalKind','actionPayload'])
    or v_approval is null or coalesce(v_kind,'') not in ('workspace_tools','shared_publish','spend_override','external_send')
    or jsonb_typeof(v_payload) is distinct from 'object' or octet_length(v_payload::text)>16384
    or v_payload->>'agentId' is distinct from p_agent::text or v_payload->>'category' is distinct from p_category)
    then raise exception 'matrix_invalid'; end if;
  select * into e from atum_private.company_board_executions where dispatch=p_dispatch;
  if found then
    if (e.company,e.card,e.actor,e.card_revision,e.agent,e.category)
        is distinct from (p_company,p_card,v_actor,p_revision,p_agent,p_category)
      or atum_private.wave_a_payload_digest(e.action_payload) is distinct from atum_private.wave_a_payload_digest(v_payload)
      or (v_payload is not null and not exists(select 1 from atum_private.company_card_approvals
        where consumed_by_dispatch=e.dispatch and id=v_approval and approval_kind=v_kind))
      or (e.audience,e.channel) is distinct from (c.publication_kind,c.publication_channel)
      or (e.channel is not null and e.channel_generation is distinct from (select generation
        from atum_private.company_channels where (company,id)=(p_company,e.channel)))
      then raise exception 'matrix_request_conflict' using errcode='PT409'; end if;
    return atum_private.board_execution_document(e);
  end if;

  if b is null then raise exception 'matrix_denied'; end if;
  perform 1 from atum_private.company_board_execution_categories q
    where q.company=p_company and q.category=p_category for share;
  if not found then raise exception 'matrix_denied'; end if;
  if c.revision<>p_revision then raise exception 'matrix_conflict' using errcode='PT409'; end if;
  select * into e from atum_private.company_board_executions where company=p_company and card=p_card
    and state in ('queued','enqueued','running') for update;
  if found then
    -- A human can revoke a live dispatch before reassigning. A timed-out dispatch
    -- can be retried with a fresh ID against the current card revision.
    if e.deadline is null or e.deadline>clock_timestamp() or (e.state<>'running'
      and atum_private.board_execution_slot_busy(e.company,e.agent)) then raise exception 'matrix_conflict' using errcode='PT409'; end if;
    update atum_private.company_board_executions set state='failed',
      error=case when e.state='running' then 'outcome_unknown' else 'executor_unreachable' end
      where dispatch=e.dispatch;
  end if;

  if p_cos is not null and exists(select 1 from atum_private.company_board_executions x
    where x.company=p_company and x.card=p_card and x.card_revision=p_revision
      and x.state in ('succeeded','failed','revoked'))
    then raise exception 'matrix_conflict' using errcode='PT409'; end if;

  select admission_epoch into v_epoch from atum_private.company_memberships
    where company=p_company and member=p_requester and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  select generation into v_channel_generation from atum_private.company_channels
    where company=p_company and id=c.publication_channel for share;
  if b#>>'{audience,kind}'='company_bot' and c.publication_channel is not null then
    v_admission:=atum_private.wave_a_bot_channel(p_company,(b->>'botId')::uuid,b->>'audienceTier',c.publication_channel);
  end if;
  insert into atum_private.company_board_executions(dispatch,company,card,card_revision,audience,channel,
    channel_generation,category,agent,actor,actor_kind,requester,requester_epoch,cos_binding,placement,fleet_admission_revision,action_payload)
  values(p_dispatch,p_company,p_card,p_revision,c.publication_kind,c.publication_channel,v_channel_generation,
    p_category,p_agent,v_actor,case when p_cos is null then 'human' else 'cos' end,p_requester,v_epoch,p_cos,b,v_admission,v_payload)
  on conflict(dispatch) do nothing returning * into e;
  if not found then raise exception 'matrix_request_conflict' using errcode='PT409'; end if;
  if v_payload is not null then perform atum_private.wave_a_consume_approval(e,c,v_approval,v_kind); end if;
  v_error := atum_private.board_execution_error(e,b);
  if v_error is not null then raise exception 'matrix_denied'; end if;
  return atum_private.board_execution_document(e);
end $$;

create or replace function atum_private.board_execution_assign(
  p_requester uuid,p_company uuid,p_card uuid,p_dispatch uuid,p_revision bigint,p_agent uuid,p_category text,p_cos jsonb
) returns jsonb language sql set search_path=pg_catalog,pg_temp as $$
  select atum_private.wave_a_assign(p_requester,p_company,p_card,p_dispatch,p_revision,p_agent,p_category,p_cos,null,false)
$$;

create function atum_private.wave_a_execution_options(p_actor uuid,p_company uuid,p_card uuid) returns jsonb
language plpgsql set search_path=pg_catalog,pg_temp as $$
declare c atum_private.company_board_cards;
begin
  perform atum_private.company_role_v13(p_actor,p_company);
  select * into c from atum_private.company_board_cards where (company,id)=(p_company,p_card);
  if not found or not atum_private.company_board_card_visible(p_actor,c) then raise exception 'matrix_not_found'; end if;
  if not atum_private.wave_a_editable(p_actor,c) then raise exception 'matrix_denied'; end if;
  if c.archived or c.status in ('suggested','done','cancelled') or not exists(
    select 1 from atum_private.company_board_execution_policy where company=p_company and enabled)
    then return jsonb_build_object('agentIds','[]'::jsonb,'categories','[]'::jsonb); end if;
  return jsonb_build_object('agentIds',coalesce((
    select jsonb_agg(agent order by agent) from (
      select h.agent from atum_private.company_agent_hires h
        cross join lateral atum_private.board_execution_placement(p_company,h.agent) b
        where h.company=p_company and c.executor_bot is null and b#>>'{audience,kind}'='company_agent'
          and (c.publication_channel is null or c.publication_channel=(b->>'channelId')::uuid)
      union
      select f.agent from atum_private.company_bots f
        where f.company=p_company and (c.executor_bot is null or f.id=c.executor_bot)
          and case when c.publication_channel is null then f.audience_tier='members' else
            atum_private.wave_a_bot_channel(p_company,f.id,f.audience_tier,c.publication_channel) is not null end
          and atum_private.board_execution_placement(p_company,f.agent) is not null
    ) choices
  ),'[]'),'categories',coalesce((
    select jsonb_agg(jsonb_build_object('category',q.category,'label',q.label,'autoComplete',q.auto_complete,
      'spendsMoney',q.spends_money,'externalSend',q.external_send) order by q.category)
    from atum_private.company_board_execution_categories q where q.company=p_company
      and (c.execution_category is null or c.execution_category=q.category)
  ),'[]'));
end $$;

create function atum.company_board_wave_a_dispatch(p_actor uuid,p_company uuid,p_card uuid,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if p_input='{"operation":"execution_options"}'::jsonb then
    return atum_private.wave_a_execution_options(p_actor,p_company,p_card);
  end if;
  if not atum_private.wave_a_closed(p_input,array['operation','dispatchId','cardRevision','agentId','category','action'])
    or p_input->>'operation' is distinct from 'assign' then raise exception 'matrix_invalid'; end if;
  return atum_private.wave_a_assign(p_actor,p_company,p_card,(p_input->>'dispatchId')::uuid,
    (p_input->>'cardRevision')::bigint,(p_input->>'agentId')::uuid,p_input->>'category',null,p_input->'action',true);
exception when data_exception then raise exception 'matrix_invalid';
end $$;

do $patch$
declare f text;
begin
  select pg_get_functiondef(oid) into f from pg_proc where oid='atum.company_board_execution_host(text,jsonb)'::regprocedure
    and md5(prosrc)='2658ccf281ce9e2c7a1408d610423f61';
  if f is null then raise exception '0614 predecessor drift: atum.company_board_execution_host'; end if;
  f:=replace(f,$from$  b := atum.company_host_binding(p_credential);$from$,$to$  b := case when p_input->'fleetEnabled'='true'::jsonb then atum_private.wave_a_host_binding(p_credential)
    else atum.company_host_binding(p_credential) end;
  if b#>>'{audience,kind}'='company_bot' and b->>'hostDigest' is distinct from p_input->>'hostDigest'
    then raise exception 'matrix_denied'; end if;$to$);
  f:=replace(f,$from$and bc.publication_kind='company' and bc.project is null$from$,$to$and bc.publication_kind='company' and not bc.requires_approval$to$);
  f:=replace(f,$from$bc.status not in ('done','suggested')$from$,$to$bc.status not in ('done','suggested','cancelled')$to$);
  f:=replace(f,$from$return atum_private.board_execution_assign($from$,$to$return atum_private.wave_a_assign($to$);
  f:=replace(f,$from$p_input->>'category',b);$from$,$to$p_input->>'category',b,null,coalesce(p_input->'fleetEnabled'='true'::jsonb,false));$to$);
  f:=replace(f,$from$if b#>>'{audience,kind}' is distinct from 'company_agent' then raise exception 'matrix_denied'; end if;$from$,$to$
  if b#>>'{audience,kind}' not in ('company_agent','company_bot') then raise exception 'matrix_denied'; end if;
  -- A host can inspect an old dispatch after the board was deleted.$to$);
  f:=replace(f,$from$    where dispatch=v_dispatch and company=v_company and agent=v_agent for update;$from$,$to$    where dispatch=v_dispatch and company=v_company and agent=v_agent;
  if found then
    perform atum_private.wave_a_lock_board(v_company);
    perform 1 from atum_private.company_board_cards where (company,id)=(e.company,e.card) for update;
    select * into e from atum_private.company_board_executions where dispatch=v_dispatch for update;
    if found and e.action_payload is not null and p_input->'fleetEnabled' is distinct from 'true'::jsonb
      then raise exception 'matrix_denied'; end if;
  end if;$to$);
  f:=replace(f,$from$jsonb_build_object('title',c.title,'description',c.description) end$from$,$to$jsonb_build_object('title',c.title,'description',c.description)
      || case when p_input->'fleetEnabled'='true'::jsonb then jsonb_build_object(
        'shortKey',c.short_key,'acceptanceCriteria',c.acceptance_criteria,'spendCeilingMicroUsd',c.spend_ceiling_micro_usd,
        'executionCategory',e.category,'actionPayload',e.action_payload,
        'approvalKind',(select approval_kind from atum_private.company_card_approvals where consumed_by_dispatch=e.dispatch))
      else '{}'::jsonb end end$to$);
  execute f;
end
$patch$;

do $patch$
declare f text;
begin
  select pg_get_functiondef(oid) into f from pg_proc where oid='atum.company_board_execution_human(uuid,uuid,uuid,jsonb)'::regprocedure
    and md5(prosrc)='bed42e57052a7462b1ef1b06e0fe95aa';
  if f is null then raise exception '0614 predecessor drift: atum.company_board_execution_human'; end if;
  f:=replace(f,$from$  select * into c from atum_private.company_board_cards where company=p_company and id=p_card for share;$from$,$to$  -- Match the host's placement-before-board lock order.
  if p_input->>'operation'='list' then
    select * into e from atum_private.company_board_executions where company=p_company and card=p_card
      and state in ('queued','enqueued','running');
    if found then b:=atum_private.board_execution_placement(p_company,e.agent); end if;
  end if;
  perform atum_private.wave_a_lock_board(p_company);
  select * into c from atum_private.company_board_cards where company=p_company and id=p_card for update;$to$);
  f:=replace(f,$from$    select * into e from atum_private.company_board_executions where company=p_company and card=p_card
      and state in ('queued','enqueued','running');
    if found then
      b := atum_private.board_execution_placement(p_company,e.agent);$from$,$to$    if e.dispatch is not null then$to$);
  execute f;
end
$patch$;

do $patch$
declare f text;
begin
  select pg_get_functiondef(oid) into f from pg_proc where oid='atum_private.board_execution_fund(atum_private.company_board_executions)'::regprocedure
    and md5(prosrc)='36f09eaa1c91c3aaa695ab4a933e92fd';
  if f is null then raise exception '0614 predecessor drift: atum_private.board_execution_fund'; end if;
  f:=replace(f,$from$  v_budget := (p.task_limit/40500)*40500;$from$,$to$  v_budget := (p.task_limit/40500)*40500;
  -- The card ceiling can only reduce the existing policy-derived budget.
  select least(v_budget,least(c.spend_ceiling_micro_usd,v_budget/40500)*40500) into v_budget
    from atum_private.company_board_cards c where (c.company,c.id)=(e.company,e.card);
  if coalesce(v_budget,0)<40500 then return 'funding_unavailable'; end if;$to$);
  execute f;
end
$patch$;

create function atum_private.wave_a_execution_handoff() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare c atum_private.company_board_cards; v_owner uuid; v_reason text; v_auto boolean;
begin
  if tg_op='UPDATE' and old.state=new.state then return null; end if;
  select * into c from atum_private.company_board_cards where (company,id,revision)=(new.company,new.card,new.card_revision);
  if not found then return null; end if;
  if new.state='succeeded' then
    select auto_complete into v_auto from atum_private.company_board_execution_categories
      where (company,category)=(new.company,new.category);
    if v_auto then
      update atum_private.company_board_cards set status='done',revision=revision+1,
        field_provenance=atum_private.wave_a_status_event(c,'done',new.agent,'cos',new.dispatch),
        updated_actor=new.agent,updated_at=clock_timestamp() where (company,id)=(c.company,c.id);
      perform atum_private.wave_a_touch_board(c.company);
      return null;
    end if;
    v_reason:='review_needed';
  elsif new.state='failed' and new.error='funding_unavailable' then
    v_reason:='waiting_funding';
  elsif new.state in ('queued','enqueued','running') then
    v_reason:='bot_running';
  else
    v_reason:='needs_action';
  end if;
  v_owner:=case when v_reason='bot_running' then new.agent else atum_private.wave_a_primary_owner(c) end;
  update atum_private.company_board_cards set ball_reason=v_reason,ball_holder_actor=v_owner,ball_followup_reason=null,
    ball_holder_kind=case when v_owner is null then 'unassigned' when v_reason='bot_running' then 'bot' else 'human' end
    where (company,id)=(c.company,c.id);
  perform atum_private.wave_a_touch_board(c.company);
  return null;
end $$;

create trigger wave_a_execution_handoff after insert or update of state on atum_private.company_board_executions
for each row execute function atum_private.wave_a_execution_handoff();

create function atum.company_board_wave_a_host_binding(p_credential text,p_host_digest text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b jsonb:=atum_private.wave_a_host_binding(p_credential);
begin
  if b#>>'{audience,kind}'='company_bot' and b->>'hostDigest' is distinct from p_host_digest
    then raise exception 'matrix_denied'; end if;
  return b-'hostDigest';
end $$;

-- A dedicated OpenCloud account is configured by an operator for each company.
-- Its bearer stays in ingress custody and the token can only address one folder.
create table atum_private.company_drive_mount_authority (
  company uuid primary key references atum_private.company_drive_spaces(company) on delete cascade,
  enabled boolean not null default false,
  opencloud_user_id text not null unique check (opencloud_user_id ~ '^[A-Za-z0-9-]{1,255}$'),
  revision bigint not null default 1 check (revision>0)
);
create table atum_private.company_drive_mount_tokens (
  digest text primary key check (digest ~ '^[a-f0-9]{64}$'),
  company uuid not null references atum_private.company_drive_mount_authority(company) on delete cascade,
  bot uuid not null,
  agent uuid not null,
  channel uuid,
  folder text not null,
  binding jsonb not null,
  credential_digest text not null,
  admission_revision bigint,
  space_id text not null,
  space_generation bigint not null,
  account_id text not null,
  policy_revision bigint not null,
  expires_at timestamptz not null,
  foreign key (company,bot) references atum_private.company_bots(company,id) on delete cascade,
  foreign key (company,channel) references atum_private.company_channels(company,id) on delete cascade
);
create index wave_a_mount_expiry on atum_private.company_drive_mount_tokens(company,bot,expires_at);
alter table atum_private.company_drive_mount_authority enable row level security;
alter table atum_private.company_drive_mount_tokens enable row level security;
revoke all on atum_private.company_drive_mount_authority,atum_private.company_drive_mount_tokens
  from public,anon,authenticated,service_role,atum_drive_ingress;

create function atum_private.wave_a_mount_policy_revision() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if (new.enabled,new.opencloud_user_id) is distinct from (old.enabled,old.opencloud_user_id)
    then new.revision:=greatest(new.revision,old.revision+1); end if;
  return new;
end $$;
create trigger wave_a_mount_policy_revision before update on atum_private.company_drive_mount_authority
for each row execute function atum_private.wave_a_mount_policy_revision();

create function atum.company_board_wave_a_mount(p_credential text,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b jsonb; s atum_private.company_drive_spaces; policy atum_private.company_drive_mount_authority;
  v_company uuid; v_bot uuid; v_channel uuid; v_admission bigint;
  v_tier text; v_folder text; v_token text; v_expiry timestamptz; v_digest text;
begin
  if not atum_private.wave_a_closed(p_input,array['channelId','hostDigest']) then raise exception 'matrix_invalid'; end if;
  v_channel:=(p_input->>'channelId')::uuid;
  b:=atum_private.wave_a_host_binding(p_credential);
  if b#>>'{audience,kind}' is distinct from 'company_bot' or b->>'audienceTier'='external'
    or b->>'hostDigest' is distinct from p_input->>'hostDigest'
    then raise exception 'matrix_denied'; end if;
  v_company:=(b->>'companyId')::uuid; v_bot:=(b->>'botId')::uuid; v_tier:=b->>'audienceTier';
  if v_channel is not null then
    v_admission:=atum_private.wave_a_bot_channel(v_company,v_bot,v_tier,v_channel);
    if v_admission is null then raise exception 'matrix_denied'; end if;
    v_folder:='Channels/'||v_channel;
  else
    v_folder:=case v_tier when 'members' then 'Shared' when 'leadership' then 'Leadership' when 'owner_admin' then 'OwnerAdmin' end;
  end if;
  select * into s from atum_private.company_drive_spaces where company=v_company and state='active'
    and desired_generation=reconciled_generation for share;
  if not found or s.space_id !~ '^[A-Za-z0-9$._:-]+$' then raise exception 'matrix_denied'; end if;
  select * into policy from atum_private.company_drive_mount_authority where company=v_company and enabled for update;
  if not found or exists(select 1 from atum_private.drive_mappings m where m.opencloud_user_id=policy.opencloud_user_id
    or m.personal_space_id=s.space_id) then raise exception 'matrix_denied'; end if;
  v_digest:=encode(sha256(convert_to(p_credential,'UTF8')),'hex');
  select least(expires_at,clock_timestamp()+interval '15 minutes') into v_expiry
    from atum_private.agent_runtime_credentials where digest=v_digest;
  delete from atum_private.company_drive_mount_tokens where company=v_company and bot=v_bot and expires_at<=clock_timestamp();
  if (select count(*) from atum_private.company_drive_mount_tokens where company=v_company and bot=v_bot)>=25
    then raise exception 'matrix_conflict' using errcode='PT409'; end if;
  v_token:='atd2_'||encode(extensions.gen_random_bytes(32),'hex');
  insert into atum_private.company_drive_mount_tokens values(encode(sha256(convert_to(v_token,'UTF8')),'hex'),
    v_company,v_bot,(b->>'agent')::uuid,v_channel,v_folder,b,v_digest,v_admission,s.space_id,s.reconciled_generation,
    policy.opencloud_user_id,policy.revision,v_expiry);
  return jsonb_build_object('token',v_token,'path','/dav/spaces/'||s.space_id||'/'||v_folder||'/',
    'expiresAt',v_expiry,'readOnly',true);
exception when invalid_text_representation then raise exception 'matrix_invalid';
end $$;

create function atum.company_drive_mount_token_verify(p_digest text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare t atum_private.company_drive_mount_tokens; b jsonb;
begin
  select * into t from atum_private.company_drive_mount_tokens x where x.digest=p_digest and x.expires_at>clock_timestamp();
  if not found then return null; end if;
  b:=atum_private.wave_a_bot_placement(t.agent);
  if b is distinct from t.binding or not exists(select 1 from atum_private.agent_runtime_credentials r
      where r.digest=t.credential_digest and r.agent=t.agent and r.expires_at>clock_timestamp()
        and r.generation=(b->>'generation')::bigint and r.computer=(b->>'computer')::uuid
        and r.incarnation=(b->>'incarnation')::uuid)
    or (t.channel is not null and t.admission_revision is distinct from
      atum_private.wave_a_bot_channel(t.company,t.bot,b->>'audienceTier',t.channel))
    or not exists(select 1 from atum_private.company_drive_spaces s
      join atum_private.company_drive_mount_authority p on p.company=s.company and p.enabled
      where s.company=t.company and s.state='active' and s.space_id=t.space_id and p.opencloud_user_id=t.account_id
        and p.revision=t.policy_revision and s.desired_generation=s.reconciled_generation
        and s.reconciled_generation=t.space_generation)
    or exists(select 1 from atum_private.drive_mappings m where m.opencloud_user_id=t.account_id or m.personal_space_id=t.space_id)
    then return null; end if;
  return jsonb_build_object('subject',t.bot,'userId',t.account_id,'spaceId',t.space_id,'folder',t.folder);
end $$;

-- Translate the additive states for the frozen board contract and its 0467 host copies.
do $patch$
declare f text; predecessor record;
begin
  for predecessor in select * from (values
    ('atum_private.company_board_card_document(uuid,uuid,uuid)','bdd8be34712f9d2272fb5448ed2ad1e4'),
    ('atum_private.ch_board_card_document(uuid,uuid,uuid)','f5c4bc776fc73f63c24d04a573aad9a2')
  ) as functions(signature,hash) loop
    select pg_get_functiondef(oid) into f from pg_proc where oid=predecessor.signature::regprocedure
      and md5(prosrc)=predecessor.hash;
    if f is null then raise exception '0614 predecessor drift: %',predecessor.signature; end if;
    f:=replace(f,$from$  return v_document;$from$,$to$  return case when v_document->>'status'='cancelled'
    then jsonb_set(v_document,'{status}','"done"'::jsonb) else v_document end;$to$);
    execute f;
  end loop;
end
$patch$;

do $patch$
declare f text; predecessor record;
begin
  for predecessor in select * from (values
    ('atum_private.company_board_card_document_v11(uuid,uuid,uuid)','ace44d78b1c0a47fb233acbce6c96069'),
    ('atum_private.ch_board_card_document_v11(uuid,uuid,uuid)','9cbd47eb60b894373e91c6d90e15f652')
  ) as functions(signature,hash) loop
    select pg_get_functiondef(oid) into f from pg_proc where oid=predecessor.signature::regprocedure
      and md5(prosrc)=predecessor.hash;
    if f is null then raise exception '0614 predecessor drift: %',predecessor.signature; end if;
    f:=replace(f,$from$'priority',c.priority$from$,$to$'priority',case when c.priority in ('none','medium') then 'normal' else c.priority end$to$);
    execute f;
  end loop;
end
$patch$;

do $patch$
declare f text; predecessor record;
begin
  for predecessor in select * from (values
    ('atum.company_board_list_v11(uuid,uuid,jsonb)','709d4991aa2e3ed8d635e371f533600e'),
    ('atum_private.ch_board_list_v11(uuid,uuid,jsonb)','35b17348d2ad476d565d637d0d4532a9')
  ) as functions(signature,hash) loop
    select pg_get_functiondef(oid) into f from pg_proc where oid=predecessor.signature::regprocedure
      and md5(prosrc)=predecessor.hash;
    if f is null then raise exception '0614 predecessor drift: %',predecessor.signature; end if;
    f:=replace(f,$from$c.priority=v_priority$from$,$to$(case when c.priority in ('none','medium') then 'normal' else c.priority end)=v_priority$to$);
    f:=replace(f,$from$c.status not in ('suggested','done')$from$,$to$c.status not in ('suggested','done','cancelled')$to$);
    execute f;
  end loop;
end
$patch$;

do $patch$
declare f text; predecessor record;
begin
  for predecessor in select * from (values
    ('atum.company_board_search_v11(uuid,uuid,jsonb)','1c7cf9a0b25343c56a769004fa6f844b'),
    ('atum_private.ch_board_search_v11(uuid,uuid,jsonb)','f2bdb7d6aaa34f808fbe289275f7968b')
  ) as functions(signature,hash) loop
    select pg_get_functiondef(oid) into f from pg_proc where oid=predecessor.signature::regprocedure
      and md5(prosrc)=predecessor.hash;
    if f is null then raise exception '0614 predecessor drift: %',predecessor.signature; end if;
    f:=replace(f,$from$'status',visible.status,'priority',visible.priority$from$,$to$'status',case when visible.status='cancelled' then 'done' else visible.status end,
        'priority',case when visible.priority in ('none','medium') then 'normal' else visible.priority end$to$);
    f:=replace(f,$from$c.priority=v_priority$from$,$to$(case when c.priority in ('none','medium') then 'normal' else c.priority end)=v_priority$to$);
    f:=replace(f,$from$c.status not in ('suggested','done')$from$,$to$c.status not in ('suggested','done','cancelled')$to$);
    execute f;
  end loop;
end
$patch$;

do $patch$
declare f text;
begin
  select pg_get_functiondef(oid) into f from pg_proc where oid='atum_private.company_board_current_field_v11(atum_private.company_board_cards,text)'::regprocedure
    and md5(prosrc)='368da177a07dca08170bff6c99048011';
  if f is null then raise exception '0614 predecessor drift: atum_private.company_board_current_field_v11'; end if;
  f:=replace(f,$from$'field','priority','value',c.priority$from$,$to$'field','priority','value',case when c.priority in ('none','medium') then 'normal' else c.priority end$to$);
  execute f;
end
$patch$;

do $patch$
declare f text;
begin
  select pg_get_functiondef(oid) into f from pg_proc where oid='atum.company_board_command_v11(uuid,uuid,jsonb)'::regprocedure
    and md5(prosrc)='9b3a35e4e90dadafbe1aaaff62ff977f';
  if f is null then raise exception '0614 predecessor drift: atum.company_board_command_v11'; end if;
  f:=replace(f,$from$'field','priority','value',c.priority$from$,$to$'field','priority','value',case when c.priority in ('none','medium') then 'normal' else c.priority end$to$);
  execute f;
end
$patch$;

do $patch$
declare f text; predecessor record;
begin
  for predecessor in select * from (values
    ('atum.company_board_evidence_v11(uuid,text,jsonb,jsonb)','479d25d3c4246fc5509acff6a1d3ef58'),
    ('atum_private.ch_board_evidence_v11(uuid,text,jsonb,jsonb)','f2c2c97cdbb5a71f2ed8d0820adced90')
  ) as functions(signature,hash) loop
    select pg_get_functiondef(oid) into f from pg_proc where oid=predecessor.signature::regprocedure
      and md5(prosrc)=predecessor.hash;
    if f is null then raise exception '0614 predecessor drift: %',predecessor.signature; end if;
    f:=replace(f,$from$'field','priority','value',c.priority$from$,$to$'field','priority','value',case when c.priority in ('none','medium') then 'normal' else c.priority end$to$);
    execute f;
  end loop;
end
$patch$;

do $patch$
declare f text; predecessor record;
begin
  for predecessor in select * from (values
    ('atum_private.company_board_activity_event_document_v11(uuid,atum_private.company_board_cards,atum_private.company_board_events)','9fc61e11a4eaa16a8c7159fbd19be1eb'),
    ('atum_private.ch_board_activity_event_document_v11(uuid,atum_private.company_board_cards,atum_private.company_board_events)','0bd1ba51569a11ec1b1e871fe26e6f35')
  ) as functions(signature,hash) loop
    select pg_get_functiondef(oid) into f from pg_proc where oid=predecessor.signature::regprocedure
      and md5(prosrc)=predecessor.hash;
    if f is null then raise exception '0614 predecessor drift: %',predecessor.signature; end if;
    execute replace(f,$from$begin
  -- A pre-0351$from$,$to$begin
  if e.operation='wave_a_status' then return null; end if;
  -- A pre-0351$to$);
  end loop;
end
$patch$;

-- Project summaries share the frozen task status vocabulary.
do $patch$
declare f text;
begin
  select pg_get_functiondef(oid) into f from pg_proc where oid='atum_private.company_project_task_ref_v4(atum_private.company_board_cards)'::regprocedure
    and md5(prosrc)='97528f175f5b231827869469d29488a3';
  if f is null then raise exception '0614 predecessor drift: atum_private.company_project_task_ref_v4'; end if;
  execute replace(f,$from$'status',c.status$from$,$to$'status',case when c.status='cancelled' then 'done' else c.status end$to$);
end
$patch$;

do $patch$
declare f text;
begin
  select pg_get_functiondef(oid) into f from pg_proc where oid='atum_private.company_project_board_snapshot_v4(uuid,uuid)'::regprocedure
    and md5(prosrc)='9bfe5462cd459c6d63f0f01fd6695a2c';
  if f is null then raise exception '0614 predecessor drift: atum_private.company_project_board_snapshot_v4'; end if;
  execute replace(f,$from$c.status not in ('suggested','done')$from$,$to$c.status not in ('suggested','done','cancelled')$to$);
end
$patch$;

do $patch$
declare f text;
begin
  select pg_get_functiondef(oid) into f from pg_proc where oid='atum_private.company_board_reminders_sync()'::regprocedure
    and md5(prosrc)='09b939eba76fb2ecad4b904556ae9a8f';
  if f is null then raise exception '0614 predecessor drift: atum_private.company_board_reminders_sync'; end if;
  execute replace(f,$from$new.status in ('suggested','done')$from$,$to$new.status in ('suggested','done','cancelled')$to$);
end
$patch$;

-- Explicit allowlists preserve the existing dedicated ingress login and keep
-- every private helper off the PostgREST surface.
do $grants$
declare f record;
begin
  for f in select p.oid::regprocedure signature,n.nspname from pg_proc p
    join pg_namespace n on n.oid=p.pronamespace
    where (n.nspname='atum_private' and starts_with(p.proname,'wave_a_'))
      or (n.nspname='atum' and starts_with(p.proname,'company_board_wave_a_'))
      or p.oid='atum.company_drive_mount_token_verify(text)'::regprocedure
  loop
    execute format('revoke all on function %s from public,anon,authenticated,service_role,atum_drive_ingress',f.signature);
    if f.nspname='atum' then
      if f.signature='atum.company_drive_mount_token_verify(text)'::regprocedure then
        execute format('grant execute on function %s to atum_drive_ingress',f.signature);
      else
        execute format('grant execute on function %s to service_role',f.signature);
      end if;
    end if;
  end loop;
end
$grants$;
notify pgrst,'reload schema';
commit;
