-- 0324: one permission-filtered master board per company.
begin;
set local lock_timeout='10s';

do $guard$ begin
  if to_regclass('atum_private.company_boards') is not null
    or to_regprocedure('atum.company_board_command(uuid,uuid,jsonb)') is not null
  then raise exception '0324 apply refused: already applied or partial 0324 state'; end if;
  if to_regclass('atum_private.company_workspaces') is null
    or to_regclass('atum_private.company_channel_admissions') is null
    or to_regprocedure('atum_private.company_role_v13(uuid,uuid)') is null
  then raise exception '0324 refused: current Team Space authority is required'; end if;
end $guard$;

create table atum_private.company_boards(
  company uuid primary key references atum_private.company_workspaces(principal) on delete cascade,
  id uuid not null unique default gen_random_uuid(),
  revision bigint not null default 1 check(revision between 1 and 9007199254740991),
  created_at timestamptz not null default clock_timestamp(),
  updated_at timestamptz not null default clock_timestamp(),
  unique(company,id)
);

create table atum_private.company_board_cards(
  company uuid not null,
  board uuid not null,
  id uuid not null,
  display_key text not null check(display_key~'^tsk_[A-Za-z0-9_-]{8,32}$'),
  revision bigint not null default 1 check(revision between 1 and 9007199254740991),
  title text not null check(char_length(title) between 1 and 160),
  description text check(description is null or char_length(description) between 1 and 2000),
  status text not null check(status in ('suggested','to_do','in_progress','blocked','done')),
  due jsonb,
  due_at timestamptz,
  due_revision bigint not null default 0 check(due_revision between 0 and 9007199254740991),
  project uuid,
  publication_kind text not null check(publication_kind in ('company','channel')),
  publication_channel uuid,
  publication_admission_generation bigint,
  publication_scope_digest text,
  conversation_thread text check(conversation_thread is null or
    char_length(conversation_thread) between 2 and 512 and conversation_thread~'^\$[!-~]+$'),
  source_valid boolean not null default true,
  field_provenance jsonb not null,
  origin text not null check(origin in ('human','cos')),
  created_actor uuid not null references atum.principals(id),
  initiating_member uuid references atum.principals(id),
  created_at timestamptz not null default clock_timestamp(),
  updated_actor uuid not null references atum.principals(id),
  updated_at timestamptz not null default clock_timestamp(),
  archived boolean not null default false,
  primary key(company,id),
  foreign key(company,board) references atum_private.company_boards(company,id),
  foreign key(company,project) references atum_private.company_projects(company,id),
  foreign key(company,publication_channel) references atum_private.company_channels(company,id),
  unique(company,display_key),
  check((status='suggested')=(origin='cos' and status='suggested') or status<>'suggested'),
  check((publication_kind='company' and publication_channel is null
      and publication_admission_generation is null and publication_scope_digest is null
      and conversation_thread is null)
    or (publication_kind='channel' and publication_channel is not null
      and publication_admission_generation between 1 and 9007199254740991
      and publication_scope_digest~'^[a-f0-9]{64}$' and conversation_thread is not null)),
  check(due is null or jsonb_typeof(due)='object')
);
create index company_board_cards_page_idx
  on atum_private.company_board_cards(company,archived,status,updated_at desc,id);
create index company_board_cards_project_idx
  on atum_private.company_board_cards(company,project,archived,status,id);
create index company_board_cards_due_idx
  on atum_private.company_board_cards(due_at,company,id)
  where due_at is not null and not archived and status not in ('suggested','done') and source_valid;

create table atum_private.company_board_card_members(
  company uuid not null,
  card uuid not null,
  member uuid not null,
  relation text not null check(relation in ('owner','participant')),
  primary_owner boolean not null default false,
  added_at timestamptz not null default clock_timestamp(),
  primary key(company,card,member,relation),
  foreign key(company,card) references atum_private.company_board_cards(company,id) on delete restrict,
  foreign key(company,member) references atum_private.company_memberships(company,member),
  check(not primary_owner or relation='owner')
);
create unique index company_board_card_one_primary_owner_idx
  on atum_private.company_board_card_members(company,card) where primary_owner;

create table atum_private.company_board_evidence(
  company uuid not null,
  card uuid not null,
  ordinal smallint not null check(ordinal between 1 and 20),
  citation jsonb not null,
  source_channel uuid,
  source_event text,
  revision_event text,
  source_file_v1 uuid references atum_private.company_drive_files(id),
  source_file_v2 uuid references atum_private.company_drive_files_v12(id),
  valid boolean not null default true,
  invalidated_at timestamptz,
  primary key(company,card,ordinal),
  foreign key(company,card) references atum_private.company_board_cards(company,id) on delete restrict,
  foreign key(company,source_channel) references atum_private.company_channels(company,id),
  check((valid and invalidated_at is null) or (not valid and invalidated_at is not null)),
  check((source_event is not null)::integer+(source_file_v1 is not null)::integer+
    (source_file_v2 is not null)::integer=1)
);

create table atum_private.company_board_events(
  id uuid primary key default gen_random_uuid(),
  company uuid not null,
  board uuid not null,
  card uuid not null,
  card_revision bigint not null check(card_revision between 1 and 9007199254740991),
  request uuid not null,
  operation text not null check(operation in ('create','patch','accept','archive','undo','derive','remind')),
  origin text not null check(origin in ('human','cos')),
  actor uuid not null references atum.principals(id),
  initiating_human_event jsonb,
  action_digest text check(action_digest is null or action_digest~'^[a-f0-9]{64}$'),
  changes jsonb not null check(jsonb_typeof(changes)='array' and jsonb_array_length(changes) between 1 and 8),
  compensates uuid references atum_private.company_board_events(id),
  completion_authority jsonb,
  created_at timestamptz not null default clock_timestamp(),
  foreign key(company,board) references atum_private.company_boards(company,id),
  foreign key(company,card) references atum_private.company_board_cards(company,id),
  unique(company,card,id),
  check((operation='undo')=(compensates is not null)),
  check((operation='undo') or compensates is null)
);
create index company_board_events_card_idx
  on atum_private.company_board_events(company,card,created_at desc,id);

create table atum_private.company_board_requests(
  actor uuid not null references atum.principals(id),
  request uuid not null,
  company uuid not null,
  card uuid not null,
  operation text not null check(operation in ('create','patch','accept','archive','undo')),
  input jsonb not null,
  created_at timestamptz not null default clock_timestamp(),
  primary key(actor,request),
  unique(request),
  foreign key(company,card) references atum_private.company_board_cards(company,id)
);

create table atum_private.company_board_suppressions(
  company uuid not null,
  channel uuid,
  source_event text,
  action_digest text,
  card uuid not null,
  reason text not null check(reason in ('archived','rejected','undone','withdrawn','redacted')),
  event uuid references atum_private.company_board_events(id),
  created_at timestamptz not null default clock_timestamp(),
  primary key(company,card,reason,created_at),
  foreign key(company,card) references atum_private.company_board_cards(company,id),
  foreign key(company,channel) references atum_private.company_channels(company,id),
  check(source_event is null or char_length(source_event) between 2 and 512 and source_event~'^\$[!-~]+$'),
  check(action_digest is null or action_digest~'^[a-f0-9]{64}$')
);
create unique index company_board_suppression_derivation_idx
  on atum_private.company_board_suppressions(company,channel,source_event,action_digest)
  where channel is not null and source_event is not null and action_digest is not null;

alter table atum_private.company_boards enable row level security;
alter table atum_private.company_board_cards enable row level security;
alter table atum_private.company_board_card_members enable row level security;
alter table atum_private.company_board_evidence enable row level security;
alter table atum_private.company_board_events enable row level security;
alter table atum_private.company_board_requests enable row level security;
alter table atum_private.company_board_suppressions enable row level security;
revoke all on atum_private.company_boards,atum_private.company_board_cards,
  atum_private.company_board_card_members,atum_private.company_board_evidence,
  atum_private.company_board_events,atum_private.company_board_requests,
  atum_private.company_board_suppressions
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

create function atum_private.company_board_ensure() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  insert into atum_private.company_boards(company) values(new.principal) on conflict(company) do nothing;
  return new;
end $$;
create trigger company_board_workspace_insert
after insert on atum_private.company_workspaces for each row
execute function atum_private.company_board_ensure();
insert into atum_private.company_boards(company)
select principal from atum_private.company_workspaces on conflict(company) do nothing;

create function atum_private.company_board_append_only() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin raise exception 'matrix_denied'; end $$;
create trigger company_board_events_append_only
before update or delete on atum_private.company_board_events
for each row execute function atum_private.company_board_append_only();
create trigger company_board_suppressions_append_only
before update or delete on atum_private.company_board_suppressions
for each row execute function atum_private.company_board_append_only();

create function atum_private.company_board_due_valid(p_due jsonb) returns boolean
language plpgsql immutable set search_path='' as $$
declare v_keys text[];
begin
  if p_due is null then return true; end if;
  if jsonb_typeof(p_due)<>'object' then return false; end if;
  select array_agg(k order by k) into v_keys from jsonb_object_keys(p_due) k;
  if p_due->>'kind'='date' then
    return v_keys=array['date','kind','originalText','timeZone']
      and p_due->>'date'~'^\d{4}-\d{2}-\d{2}$'
      and char_length(p_due->>'originalText') between 1 and 160
      and char_length(p_due->>'timeZone') between 3 and 64;
  elsif p_due->>'kind'='instant' then
    return v_keys=array['at','kind','originalText','timeZone']
      and char_length(p_due->>'originalText') between 1 and 160
      and char_length(p_due->>'timeZone') between 3 and 64
      and p_due->>'at'~'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}([.]\d{1,9})?Z$';
  end if;
  return false;
exception when others then return false;
end $$;
alter table atum_private.company_board_cards
  add constraint company_board_cards_due_shape_check check(atum_private.company_board_due_valid(due));

create function atum_private.company_board_due_at(p_due jsonb) returns timestamptz
language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare v_result timestamptz;
begin
  if p_due is null then return null; end if;
  if not exists(select 1 from pg_timezone_names where name=p_due->>'timeZone') then
    raise exception 'matrix_invalid'; end if;
  if p_due->>'kind'='date' then
    v_result:=((p_due->>'date')::date+time '09:00') at time zone (p_due->>'timeZone');
  else v_result:=(p_due->>'at')::timestamptz; end if;
  return v_result;
exception when others then raise exception 'matrix_invalid';
end $$;

create function atum_private.company_board_actor_json(p_company uuid,p_actor uuid,p_origin text)
returns jsonb language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select case when p_origin='human' then jsonb_build_object('kind','human','memberRef',
      (select member_ref from atum_private.company_member_refs where company=p_company and member=p_actor))
    else jsonb_build_object('kind','cos','agentPrincipal',p_actor) end
$$;

create function atum_private.company_board_provenance(
  p_company uuid,p_actor uuid,p_origin text,p_event uuid,p_at timestamptz
) returns jsonb language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object('origin',p_origin,'actor',atum_private.company_board_actor_json(p_company,p_actor,p_origin),
    'at',to_char(p_at at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
    'references',jsonb_build_array(jsonb_build_object('kind','board_event','eventId',p_event,
      'at',to_char(p_at at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'))))
$$;

create function atum_private.company_board_card_visible(
  p_actor uuid,c atum_private.company_board_cards
) returns boolean language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select c.source_valid and exists(select 1 from atum_private.company_workspaces w
      join atum_private.company_memberships m on m.company=w.principal and m.member=p_actor
      join atum.principals h on h.id=m.member
      where w.principal=c.company and w.retired_at is null and m.state='active'
        and h.kind='human' and h.state='active')
    and (c.publication_kind='company'
      or atum_private.company_channel_audience(p_actor,c.company,c.publication_channel))
$$;

create function atum_private.company_board_member_current(
  p_company uuid,p_member uuid,p_channel uuid default null
) returns boolean language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select exists(select 1 from atum_private.company_memberships m
      join atum.principals h on h.id=m.member and h.kind='human' and h.state='active'
      where m.company=p_company and m.member=p_member and m.state='active')
    and (p_channel is null or atum_private.company_channel_audience(p_member,p_company,p_channel))
$$;

create function atum_private.company_board_card_document(
  p_actor uuid,p_company uuid,p_card uuid
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare c atum_private.company_board_cards;b atum_private.company_boards;v_role text;
  v_actor_ref text;v_owners jsonb;v_participants jsonb;v_primary text;v_citations jsonb;
  v_project uuid;v_can_edit boolean;v_can_accept boolean;v_can_undo boolean;
begin
  v_role:=atum_private.company_role_v13(p_actor,p_company);
  select * into c from atum_private.company_board_cards where company=p_company and id=p_card;
  if not found or not atum_private.company_board_card_visible(p_actor,c) then raise exception 'matrix_not_found'; end if;
  select * into b from atum_private.company_boards where company=p_company;
  v_actor_ref:=atum_private.company_member_ref(p_company,p_actor);
  select coalesce(jsonb_agg(mr.member_ref order by mr.member_ref),'[]'::jsonb),
    min(mr.member_ref) filter(where cm.primary_owner)
    into v_owners,v_primary
    from atum_private.company_board_card_members cm
    join atum_private.company_memberships membership
      on membership.company=cm.company and membership.member=cm.member and membership.state='active'
    join atum.principals h on h.id=cm.member and h.kind='human' and h.state='active'
    join atum_private.company_member_refs mr on mr.company=cm.company and mr.member=cm.member
    where cm.company=p_company and cm.card=p_card and cm.relation='owner'
      and (c.publication_channel is null
        or atum_private.company_channel_audience(cm.member,p_company,c.publication_channel));
  select coalesce(jsonb_agg(mr.member_ref order by mr.member_ref),'[]'::jsonb)
    into v_participants from atum_private.company_board_card_members cm
    join atum_private.company_memberships membership
      on membership.company=cm.company and membership.member=cm.member and membership.state='active'
    join atum.principals h on h.id=cm.member and h.kind='human' and h.state='active'
    join atum_private.company_member_refs mr on mr.company=cm.company and mr.member=cm.member
    where cm.company=p_company and cm.card=p_card and cm.relation='participant'
      and (c.publication_channel is null
        or atum_private.company_channel_audience(cm.member,p_company,c.publication_channel));
  select coalesce(jsonb_agg(e.citation order by e.ordinal),'[]'::jsonb) into v_citations
    from atum_private.company_board_evidence e
    where e.company=p_company and e.card=p_card and e.valid;
  v_project:=case when c.project is not null and exists(select 1 from atum_private.company_project_members pm
      join atum_private.company_memberships m on m.company=pm.company and m.member=pm.member and m.state='active'
      where pm.company=p_company and pm.project=c.project and pm.member=p_actor) then c.project end;
  v_can_edit:=v_role in ('owner','admin') or c.created_actor=p_actor or exists(
    select 1 from atum_private.company_board_card_members where company=p_company and card=p_card
      and member=p_actor and relation='owner');
  v_can_accept:=c.status='suggested' and (v_role in ('owner','admin') or c.initiating_member=p_actor
    or exists(select 1 from atum_private.company_board_card_members where company=p_company and card=p_card
      and member=p_actor and relation='owner'));
  v_can_undo:=v_role in ('owner','admin') or exists(select 1 from atum_private.company_board_events e
    where e.company=p_company and e.card=p_card and e.origin='human' and e.actor=p_actor);
  return jsonb_build_object('schemaVersion',1,'companyId',p_company,'boardId',b.id,'cardId',c.id,
    'displayKey',c.display_key,'revision',c.revision,'title',c.title,'description',c.description,
    'status',c.status,'accepted',c.status<>'suggested','owners',v_owners,'primaryOwner',to_jsonb(v_primary),
    'participants',v_participants,'due',c.due,'projectId',to_jsonb(v_project),'citations',v_citations,
    'conversation',case when c.publication_kind='channel' then jsonb_build_object(
      'channelId',c.publication_channel,'threadRootEventId',c.conversation_thread) else 'null'::jsonb end,
    'publicationScope',case when c.publication_kind='company' then jsonb_build_object('kind','company')
      else jsonb_build_object('kind','channel','channelId',c.publication_channel,'historyScope','shared',
        'admissionGeneration',c.publication_admission_generation,'scopeDigest',c.publication_scope_digest) end,
    'fieldProvenance',c.field_provenance,'origin',c.origin,
    'createdBy',atum_private.company_board_actor_json(p_company,c.created_actor,c.origin),
    'createdAt',to_char(c.created_at at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
    'updatedBy',atum_private.company_board_actor_json(p_company,c.updated_actor,
      case when exists(select 1 from atum_private.company_member_refs where company=p_company and member=c.updated_actor)
        then 'human' else 'cos' end),
    'updatedAt',to_char(c.updated_at at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
    'archived',c.archived,'canEdit',v_can_edit,'canPropose',true,'canAccept',v_can_accept,
    'canArchive',v_can_edit,'canUndo',v_can_undo);
end $$;

create function atum.company_board_card_read(p_actor uuid,p_company uuid,p_card uuid) returns jsonb
language sql security definer set search_path=pg_catalog,pg_temp as $$
  select atum_private.company_board_card_document(p_actor,p_company,p_card)
$$;

create function atum.company_board_list(p_actor uuid,p_company uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b atum_private.company_boards;v_cards jsonb;v_cursor uuid;v_project uuid;v_owner text;
  v_due text;v_archived boolean;v_next text;v_count integer;
begin
  perform atum_private.company_role_v13(p_actor,p_company);
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or (select array_agg(k order by k) from jsonb_object_keys(p_input) k) is distinct from
      array['cursor','due','includeArchived','ownerMemberRef','projectId']
    or p_input->>'due' not in ('all','due_soon','overdue','no_due')
    or jsonb_typeof(p_input->'includeArchived')<>'boolean' then raise exception 'matrix_invalid'; end if;
  if p_input->'cursor'<>'null'::jsonb then
    begin v_cursor:=convert_from(decode(translate(p_input->>'cursor','-_','+/'),'base64'),'UTF8')::uuid;
    exception when others then raise exception 'matrix_invalid'; end;
  end if;
  if p_input->'projectId'<>'null'::jsonb then
    v_project:=(p_input->>'projectId')::uuid;
    if not exists(select 1 from atum_private.company_project_members pm
      join atum_private.company_memberships m on m.company=pm.company and m.member=pm.member and m.state='active'
      where pm.company=p_company and pm.project=v_project and pm.member=p_actor) then raise exception 'matrix_denied'; end if;
  end if;
  if p_input->'ownerMemberRef'<>'null'::jsonb then v_owner:=p_input->>'ownerMemberRef'; end if;
  v_due:=p_input->>'due';v_archived:=(p_input->>'includeArchived')::boolean;
  select coalesce(jsonb_agg(q.document order by q.id) filter(where q.position<=100),'[]'::jsonb),count(*),
    translate(rtrim(encode(convert_to(max(q.id::text) filter(where q.position=100),'UTF8'),'base64'),'='),'+/','-_')
    into v_cards,v_count,v_next from (
      select c.id,atum_private.company_board_card_document(p_actor,p_company,c.id) document,
        row_number() over(order by c.id) position
      from atum_private.company_board_cards c
      where c.company=p_company and atum_private.company_board_card_visible(p_actor,c)
        and (v_cursor is null or c.id>v_cursor) and (v_archived or not c.archived)
        and (v_project is null or c.project=v_project)
        and (v_owner is null or exists(select 1 from atum_private.company_board_card_members cm
          join atum_private.company_member_refs mr on mr.company=cm.company and mr.member=cm.member
          where cm.company=c.company and cm.card=c.id and cm.relation='owner' and mr.member_ref=v_owner))
        and (v_due='all' or v_due='no_due' and c.due_at is null
          or v_due='overdue' and c.due_at<clock_timestamp() and c.status not in ('suggested','done')
          or v_due='due_soon' and c.due_at between clock_timestamp() and clock_timestamp()+interval '7 days'
            and c.status not in ('suggested','done'))
      order by c.id limit 101
    ) q;
  select * into b from atum_private.company_boards where company=p_company;
  return jsonb_build_object('schemaVersion',1,'board',jsonb_build_object('schemaVersion',1,
    'companyId',p_company,'boardId',b.id,'revision',b.revision,
    'columns',jsonb_build_array('suggested','to_do','in_progress','blocked','done')),
    'cards',v_cards,'nextCursor',case when v_count>100 then v_next else null end);
end $$;

create function atum_private.company_board_event_change(
  p_field text,p_before jsonb,p_after jsonb,p_provenance jsonb
) returns jsonb language sql immutable set search_path='' as $$
  select jsonb_build_object('field',p_field,'before',p_before,'after',p_after,'provenance',p_provenance)
$$;

create function atum_private.company_board_member_from_ref(p_company uuid,p_ref text)
returns uuid language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select r.member from atum_private.company_member_refs r
  join atum_private.company_memberships m on m.company=r.company and m.member=r.member and m.state='active'
  join atum.principals h on h.id=m.member and h.kind='human' and h.state='active'
  where r.company=p_company and r.member_ref=p_ref
$$;

create function atum.company_board_command(p_actor uuid,p_company uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_role text;v_request uuid;v_operation text;v_card uuid;v_expected bigint;
  v_prior atum_private.company_board_requests;c atum_private.company_board_cards;
  b atum_private.company_boards;v_event uuid:=gen_random_uuid();v_now timestamptz:=clock_timestamp();
  v_provenance jsonb;v_changes jsonb:='[]'::jsonb;v_patch jsonb;v_keys text[];
  v_field text;v_before jsonb;v_after jsonb;v_target atum_private.company_board_events;
  v_member uuid;v_members text[];v_primary uuid;v_completion jsonb;v_applied integer:=0;
begin
  v_role:=atum_private.company_role_v13(p_actor,p_company);
  if p_input is null or jsonb_typeof(p_input)<>'object' or octet_length(p_input::text)>32768
    or p_input->>'schemaVersion'<>'1' or p_input->>'requestId'!~'^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or p_input->>'cardId'!~'^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or p_input->>'operation' not in ('create','patch','accept','archive','undo') then raise exception 'matrix_invalid'; end if;
  v_request:=(p_input->>'requestId')::uuid;v_operation:=p_input->>'operation';v_card:=(p_input->>'cardId')::uuid;
  perform pg_advisory_xact_lock(hashtextextended('company-board-request:'||p_actor::text||':'||v_request::text,324));
  select * into v_prior from atum_private.company_board_requests where actor=p_actor and request=v_request;
  if found then
    if v_prior.company<>p_company or v_prior.card<>v_card or v_prior.operation<>v_operation or v_prior.input<>p_input
      then raise exception 'matrix_request_conflict' using errcode='PT409'; end if;
    return jsonb_build_object('schemaVersion',1,'duplicate',true,
      'card',atum_private.company_board_card_document(p_actor,p_company,v_card));
  end if;
  select * into b from atum_private.company_boards where company=p_company for update;
  if not found then raise exception 'matrix_denied'; end if;
  v_provenance:=atum_private.company_board_provenance(p_company,p_actor,'human',v_event,v_now);
  if v_operation='create' then
    select array_agg(k order by k) into v_keys from jsonb_object_keys(p_input) k;
    if v_keys not in (array['cardId','operation','requestId','schemaVersion','title'],
        array['cardId','operation','projectId','requestId','schemaVersion','title'])
      or jsonb_typeof(p_input->'title')<>'string' or char_length(p_input->>'title') not between 1 and 160
      then raise exception 'matrix_invalid'; end if;
    if p_input ? 'projectId' and p_input->'projectId'<>'null'::jsonb then
      if not exists(select 1 from atum_private.company_project_members pm
        where pm.company=p_company and pm.project=(p_input->>'projectId')::uuid and pm.member=p_actor)
        then raise exception 'matrix_denied'; end if;
    end if;
    v_changes:=jsonb_build_array(
      atum_private.company_board_event_change('title',null,jsonb_build_object('field','title','value',p_input->>'title'),v_provenance),
      atum_private.company_board_event_change('status',null,jsonb_build_object('field','status','value','to_do'),v_provenance));
    if p_input ? 'projectId' and p_input->'projectId'<>'null'::jsonb then
      v_changes:=v_changes||jsonb_build_array(atum_private.company_board_event_change('project_tag',null,
        jsonb_build_object('field','project_tag','value',(p_input->>'projectId')::uuid),v_provenance));
    end if;
    insert into atum_private.company_board_cards(company,board,id,display_key,title,status,project,
      publication_kind,field_provenance,origin,created_actor,updated_actor)
    values(p_company,b.id,v_card,'tsk_'||substr(replace(v_card::text,'-',''),1,12),p_input->>'title','to_do',
      case when p_input ? 'projectId' and p_input->'projectId'<>'null'::jsonb then (p_input->>'projectId')::uuid end,
      'company',jsonb_build_object('title',v_provenance,'description',null,'owners',v_provenance,
        'due',v_provenance,'status',v_provenance,'projectTag',case when p_input ? 'projectId'
          and p_input->'projectId'<>'null'::jsonb then v_provenance else null end),
      'human',p_actor,p_actor) returning * into c;
  else
    if jsonb_typeof(p_input->'expectedCardRevision')<>'number' then raise exception 'matrix_invalid'; end if;
    v_expected:=(p_input->>'expectedCardRevision')::bigint;
    select * into c from atum_private.company_board_cards where company=p_company and id=v_card for update;
    if not found or not atum_private.company_board_card_visible(p_actor,c) then raise exception 'matrix_not_found'; end if;
    if c.revision<>v_expected then raise exception 'matrix_conflict' using errcode='PT409'; end if;
    if v_operation='accept' then
      if c.status<>'suggested' or p_input->>'status' not in ('to_do','in_progress','blocked')
        or not (v_role in ('owner','admin') or c.initiating_member=p_actor or exists(select 1
          from atum_private.company_board_card_members where company=p_company and card=v_card
            and member=p_actor and relation='owner')) then raise exception 'matrix_denied'; end if;
      v_changes:=jsonb_build_array(atum_private.company_board_event_change('status',
        jsonb_build_object('field','status','value',c.status),
        jsonb_build_object('field','status','value',p_input->>'status'),v_provenance));
      update atum_private.company_board_cards set status=p_input->>'status',revision=revision+1,
        field_provenance=jsonb_set(field_provenance,'{status}',v_provenance),
        updated_actor=p_actor,updated_at=v_now where company=p_company and id=v_card returning * into c;
    elsif v_operation='archive' then
      if jsonb_typeof(p_input->'archived')<>'boolean' or not (v_role in ('owner','admin')
        or c.created_actor=p_actor or exists(select 1 from atum_private.company_board_card_members
          where company=p_company and card=v_card and member=p_actor and relation='owner'))
        then raise exception 'matrix_denied'; end if;
      v_changes:=jsonb_build_array(atum_private.company_board_event_change('archived',
        jsonb_build_object('field','archived','value',c.archived),
        jsonb_build_object('field','archived','value',(p_input->>'archived')::boolean),v_provenance));
      update atum_private.company_board_cards set archived=(p_input->>'archived')::boolean,
        revision=revision+1,updated_actor=p_actor,updated_at=v_now
        where company=p_company and id=v_card returning * into c;
    elsif v_operation='patch' then
      if not (v_role in ('owner','admin') or c.created_actor=p_actor or exists(select 1
        from atum_private.company_board_card_members where company=p_company and card=v_card
          and member=p_actor and relation='owner')) then raise exception 'matrix_denied'; end if;
      v_patch:=p_input->'patch';
      if jsonb_typeof(v_patch)<>'object' or (select count(*) from jsonb_object_keys(v_patch))=0
        or exists(select 1 from jsonb_object_keys(v_patch) k where k not in
          ('title','description','owners','primaryOwner','participants','due','status','projectId'))
        then raise exception 'matrix_invalid'; end if;
      if v_patch ? 'title' then
        if jsonb_typeof(v_patch->'title')<>'string' or char_length(v_patch->>'title') not between 1 and 160
          then raise exception 'matrix_invalid'; end if;
        v_changes:=v_changes||jsonb_build_array(atum_private.company_board_event_change('title',
          jsonb_build_object('field','title','value',c.title),jsonb_build_object('field','title','value',v_patch->>'title'),v_provenance));
        c.title:=v_patch->>'title';c.field_provenance:=jsonb_set(c.field_provenance,'{title}',v_provenance);
      end if;
      if v_patch ? 'description' then
        if v_patch->'description'<>'null'::jsonb and (jsonb_typeof(v_patch->'description')<>'string'
          or char_length(v_patch->>'description') not between 1 and 2000) then raise exception 'matrix_invalid'; end if;
        v_changes:=v_changes||jsonb_build_array(atum_private.company_board_event_change('description',
          jsonb_build_object('field','description','value',c.description),jsonb_build_object('field','description','value',
            case when v_patch->'description'='null'::jsonb then null else v_patch->>'description' end),v_provenance));
        c.description:=case when v_patch->'description'='null'::jsonb then null else v_patch->>'description' end;
        c.field_provenance:=jsonb_set(c.field_provenance,'{description}',v_provenance);
      end if;
      if v_patch ? 'due' then
        if not atum_private.company_board_due_valid(case when v_patch->'due'='null'::jsonb then null else v_patch->'due' end)
          then raise exception 'matrix_invalid'; end if;
        v_changes:=v_changes||jsonb_build_array(atum_private.company_board_event_change('due',
          jsonb_build_object('field','due','value',c.due),jsonb_build_object('field','due','value',v_patch->'due'),v_provenance));
        c.due:=case when v_patch->'due'='null'::jsonb then null else v_patch->'due' end;
        c.due_at:=atum_private.company_board_due_at(c.due);c.due_revision:=c.due_revision+1;
        c.field_provenance:=jsonb_set(c.field_provenance,'{due}',v_provenance);
      end if;
      if v_patch ? 'status' then
        if v_patch->>'status' not in ('suggested','to_do','in_progress','blocked','done')
          or c.status='suggested' and v_patch->>'status'<>'suggested'
          or v_patch->>'status'='suggested' and c.origin<>'cos' then raise exception 'matrix_invalid'; end if;
        if v_patch->>'status'='done' and not (c.status<>'suggested' and (v_role in ('owner','admin')
          or exists(select 1 from atum_private.company_board_card_members where company=p_company
            and card=v_card and member=p_actor and relation='owner'))) then raise exception 'matrix_denied'; end if;
        if v_patch->>'status'='done' then v_completion:=jsonb_build_object('kind',case when v_role in ('owner','admin')
          then 'owner_admin' else 'assignee' end,'memberRef',atum_private.company_member_ref(p_company,p_actor),
          'signal',jsonb_build_object('kind','native_command','memberRef',atum_private.company_member_ref(p_company,p_actor),
            'requestId',v_request)); end if;
        v_changes:=v_changes||jsonb_build_array(atum_private.company_board_event_change('status',
          jsonb_build_object('field','status','value',c.status),jsonb_build_object('field','status','value',v_patch->>'status'),v_provenance));
        c.status:=v_patch->>'status';c.field_provenance:=jsonb_set(c.field_provenance,'{status}',v_provenance);
      end if;
      if v_patch ? 'projectId' then
        if v_patch->'projectId'<>'null'::jsonb and not exists(select 1 from atum_private.company_project_members pm
          where pm.company=p_company and pm.project=(v_patch->>'projectId')::uuid and pm.member=p_actor)
          then raise exception 'matrix_denied'; end if;
        if v_patch->'projectId'<>'null'::jsonb and c.publication_kind='channel'
          and not atum_private.company_project_channel_publishable(p_company,(v_patch->>'projectId')::uuid,c.publication_channel)
          then raise exception 'matrix_denied'; end if;
        v_changes:=v_changes||jsonb_build_array(atum_private.company_board_event_change('project_tag',
          jsonb_build_object('field','project_tag','value',c.project),jsonb_build_object('field','project_tag','value',
            case when v_patch->'projectId'='null'::jsonb then null else (v_patch->>'projectId')::uuid end),v_provenance));
        c.project:=case when v_patch->'projectId'='null'::jsonb then null else (v_patch->>'projectId')::uuid end;
        c.field_provenance:=jsonb_set(c.field_provenance,'{projectTag}',
          case when c.project is null then 'null'::jsonb else v_provenance end);
      end if;
      if v_patch ? 'owners' or v_patch ? 'primaryOwner' or v_patch ? 'participants' then
        if not (v_patch ? 'owners' and v_patch ? 'primaryOwner' and v_patch ? 'participants')
          or jsonb_typeof(v_patch->'owners')<>'array' or jsonb_array_length(v_patch->'owners')>20
          or jsonb_typeof(v_patch->'participants')<>'array' or jsonb_array_length(v_patch->'participants')>100
          then raise exception 'matrix_invalid'; end if;
        if exists(select 1 from jsonb_array_elements_text(v_patch->'owners') x
          where atum_private.company_board_member_from_ref(p_company,x) is null)
          or exists(select 1 from jsonb_array_elements_text(v_patch->'participants') x
          where atum_private.company_board_member_from_ref(p_company,x) is null) then raise exception 'matrix_denied'; end if;
        if v_role not in ('owner','admin') and exists(select 1 from jsonb_array_elements_text(v_patch->'owners') x
          where atum_private.company_board_member_from_ref(p_company,x)<>p_actor) then raise exception 'matrix_denied'; end if;
        if c.publication_channel is not null and (exists(select 1 from jsonb_array_elements_text(v_patch->'owners') x
          where not atum_private.company_channel_audience(atum_private.company_board_member_from_ref(p_company,x),p_company,c.publication_channel))
          or exists(select 1 from jsonb_array_elements_text(v_patch->'participants') x
          where not atum_private.company_channel_audience(atum_private.company_board_member_from_ref(p_company,x),p_company,c.publication_channel)))
          then raise exception 'matrix_denied'; end if;
        select jsonb_build_object('field','owners',
          'owners',coalesce(jsonb_agg(mr.member_ref order by mr.member_ref)
            filter(where cm.relation='owner'),'[]'::jsonb),
          'primaryOwner',min(mr.member_ref) filter(where cm.primary_owner),
          'participants',coalesce(jsonb_agg(mr.member_ref order by mr.member_ref)
            filter(where cm.relation='participant'),'[]'::jsonb)) into v_before
          from atum_private.company_board_card_members cm
          join atum_private.company_member_refs mr on mr.company=cm.company and mr.member=cm.member
          where cm.company=p_company and cm.card=v_card;
        v_changes:=v_changes||jsonb_build_array(atum_private.company_board_event_change('owners',v_before,
          jsonb_build_object('field','owners','owners',v_patch->'owners','primaryOwner',v_patch->'primaryOwner',
            'participants',v_patch->'participants'),v_provenance));
        delete from atum_private.company_board_card_members where company=p_company and card=v_card;
        insert into atum_private.company_board_card_members(company,card,member,relation,primary_owner)
          select p_company,v_card,atum_private.company_board_member_from_ref(p_company,x),'owner',
            v_patch->'primaryOwner'<>'null'::jsonb and x=v_patch->>'primaryOwner'
          from jsonb_array_elements_text(v_patch->'owners') x;
        insert into atum_private.company_board_card_members(company,card,member,relation)
          select p_company,v_card,atum_private.company_board_member_from_ref(p_company,x),'participant'
          from jsonb_array_elements_text(v_patch->'participants') x;
        c.field_provenance:=jsonb_set(c.field_provenance,'{owners}',v_provenance);
      end if;
      if jsonb_array_length(v_changes)=0 then raise exception 'matrix_conflict' using errcode='PT409'; end if;
      update atum_private.company_board_cards set title=c.title,description=c.description,status=c.status,
        due=c.due,due_at=c.due_at,due_revision=c.due_revision,project=c.project,
        field_provenance=c.field_provenance,revision=revision+1,updated_actor=p_actor,updated_at=v_now
        where company=p_company and id=v_card returning * into c;
    else
      select * into v_target from atum_private.company_board_events
        where id=(p_input->>'targetEventId')::uuid and company=p_company and card=v_card for share;
      if not found or v_target.operation in ('create','undo','remind')
        or not (v_role in ('owner','admin') or v_target.origin='human' and v_target.actor=p_actor)
        then raise exception 'matrix_denied'; end if;
      v_changes:='[]'::jsonb;
      for v_after in select value from jsonb_array_elements(v_target.changes) loop
        v_field:=v_after->>'field';v_before:=v_after->'before';
        if v_field='title' and v_after#>>'{after,value}'=c.title then
          c.title:=v_before->>'value';c.field_provenance:=jsonb_set(c.field_provenance,'{title}',v_provenance);
          v_applied:=v_applied+1;
        elsif v_field='description' and v_after#>'{after,value}' is not distinct from to_jsonb(c.description)
          then c.description:=v_before->>'value';c.field_provenance:=jsonb_set(c.field_provenance,'{description}',v_provenance);
            v_applied:=v_applied+1;
        elsif v_field='status' and v_after#>>'{after,value}'=c.status and v_before#>>'{value}'<>'done'
          then c.status:=v_before#>>'{value}';c.field_provenance:=jsonb_set(c.field_provenance,'{status}',v_provenance);
            v_applied:=v_applied+1;
        elsif v_field='project_tag' and v_after#>'{after,value}' is not distinct from to_jsonb(c.project)
          then c.project:=(v_before->>'value')::uuid;c.field_provenance:=jsonb_set(c.field_provenance,'{projectTag}',
            case when v_before->'value'='null'::jsonb then 'null'::jsonb else v_provenance end);v_applied:=v_applied+1;
        elsif v_field='archived' and (v_after#>>'{after,value}')::boolean=c.archived
          then c.archived:=(v_before#>>'{value}')::boolean;v_applied:=v_applied+1;
        elsif v_field='due' and v_after#>'{after,value}' is not distinct from c.due
          then c.due:=v_before->'value';c.due_at:=atum_private.company_board_due_at(c.due);
            c.due_revision:=c.due_revision+1;c.field_provenance:=jsonb_set(c.field_provenance,'{due}',v_provenance);
            v_applied:=v_applied+1;
        elsif v_field='owners' and (select jsonb_build_object('field','owners',
            'owners',coalesce(jsonb_agg(mr.member_ref order by mr.member_ref)
              filter(where cm.relation='owner'),'[]'::jsonb),
            'primaryOwner',min(mr.member_ref) filter(where cm.primary_owner),
            'participants',coalesce(jsonb_agg(mr.member_ref order by mr.member_ref)
              filter(where cm.relation='participant'),'[]'::jsonb))
          from atum_private.company_board_card_members cm
          join atum_private.company_member_refs mr on mr.company=cm.company and mr.member=cm.member
          where cm.company=p_company and cm.card=v_card) is not distinct from v_after->'after'
          and not exists(select 1 from jsonb_array_elements_text(v_before->'owners') x
            where atum_private.company_board_member_from_ref(p_company,x) is null
              or c.publication_channel is not null and not atum_private.company_channel_audience(
                atum_private.company_board_member_from_ref(p_company,x),p_company,c.publication_channel))
          and not exists(select 1 from jsonb_array_elements_text(v_before->'participants') x
            where atum_private.company_board_member_from_ref(p_company,x) is null
              or c.publication_channel is not null and not atum_private.company_channel_audience(
                atum_private.company_board_member_from_ref(p_company,x),p_company,c.publication_channel)) then
          delete from atum_private.company_board_card_members where company=p_company and card=v_card;
          insert into atum_private.company_board_card_members(company,card,member,relation,primary_owner)
            select p_company,v_card,atum_private.company_board_member_from_ref(p_company,x),'owner',
              v_before->'primaryOwner'<>'null'::jsonb and x=v_before->>'primaryOwner'
            from jsonb_array_elements_text(v_before->'owners') x;
          insert into atum_private.company_board_card_members(company,card,member,relation)
            select p_company,v_card,atum_private.company_board_member_from_ref(p_company,x),'participant'
            from jsonb_array_elements_text(v_before->'participants') x;
          c.field_provenance:=jsonb_set(c.field_provenance,'{owners}',v_provenance);v_applied:=v_applied+1;
        end if;
        if v_applied>jsonb_array_length(v_changes) then
          v_changes:=v_changes||jsonb_build_array(atum_private.company_board_event_change(
            v_field,v_after->'after',v_after->'before',v_provenance));
        end if;
      end loop;
      if v_applied=0 then raise exception 'matrix_conflict' using errcode='PT409'; end if;
      update atum_private.company_board_cards set title=c.title,description=c.description,status=c.status,
        due=c.due,due_at=c.due_at,due_revision=c.due_revision,project=c.project,archived=c.archived,
        field_provenance=c.field_provenance,revision=revision+1,updated_actor=p_actor,updated_at=v_now
        where company=p_company and id=v_card returning * into c;
    end if;
  end if;
  update atum_private.company_boards set revision=revision+1,updated_at=v_now where company=p_company returning * into b;
  insert into atum_private.company_board_events(id,company,board,card,card_revision,request,operation,
    origin,actor,changes,compensates,completion_authority,created_at)
  values(v_event,p_company,b.id,v_card,c.revision,v_request,v_operation,'human',p_actor,v_changes,
    case when v_operation='undo' then (p_input->>'targetEventId')::uuid end,v_completion,v_now);
  if v_operation='archive' and c.archived then
    insert into atum_private.company_board_suppressions(company,card,reason,event)
      values(p_company,v_card,'archived',v_event);
    insert into atum_private.company_board_suppressions(
      company,channel,source_event,action_digest,card,reason,event)
    select p_company,c.publication_channel,e.source_event,derived.action_digest,v_card,'archived',v_event
      from atum_private.company_board_evidence e
      join lateral (select source_event.action_digest from atum_private.company_board_events source_event
        where source_event.company=p_company and source_event.card=v_card
          and source_event.operation='derive' and source_event.action_digest is not null
        order by source_event.created_at desc limit 1) derived on true
      where e.company=p_company and e.card=v_card and e.source_event is not null
      order by e.ordinal limit 1
    on conflict(company,channel,source_event,action_digest) where channel is not null
      and source_event is not null and action_digest is not null do nothing;
  elsif v_operation='undo' and v_target.initiating_human_event is not null then
    insert into atum_private.company_board_suppressions(company,channel,source_event,action_digest,card,reason,event)
      values(p_company,(v_target.initiating_human_event->>'channelId')::uuid,
        v_target.initiating_human_event->>'eventId',v_target.action_digest,v_card,'undone',v_event)
      on conflict(company,channel,source_event,action_digest) where channel is not null
        and source_event is not null and action_digest is not null do nothing;
  end if;
  insert into atum_private.company_board_requests(actor,request,company,card,operation,input)
    values(p_actor,v_request,p_company,v_card,v_operation,p_input);
  return jsonb_build_object('schemaVersion',1,'duplicate',false,
    'card',atum_private.company_board_card_document(p_actor,p_company,v_card));
end $$;

revoke all on function atum_private.company_board_ensure(),
  atum_private.company_board_append_only(),
  atum_private.company_board_due_valid(jsonb),
  atum_private.company_board_due_at(jsonb),
  atum_private.company_board_actor_json(uuid,uuid,text),
  atum_private.company_board_provenance(uuid,uuid,text,uuid,timestamptz),
  atum_private.company_board_card_visible(uuid,atum_private.company_board_cards),
  atum_private.company_board_member_current(uuid,uuid,uuid),
  atum_private.company_board_card_document(uuid,uuid,uuid),
  atum_private.company_board_event_change(text,jsonb,jsonb,jsonb),
  atum_private.company_board_member_from_ref(uuid,text),
  atum.company_board_list(uuid,uuid,jsonb),
  atum.company_board_card_read(uuid,uuid,uuid),
  atum.company_board_command(uuid,uuid,jsonb)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.company_board_list(uuid,uuid,jsonb),
  atum.company_board_card_read(uuid,uuid,uuid),
  atum.company_board_command(uuid,uuid,jsonb) to service_role;

commit;
