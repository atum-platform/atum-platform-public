-- 0351: negotiated company-board/1.1 platform authority.
--
-- The frozen company-board/1 entry points and serializers are not replaced.
-- New native/controller RPCs are selected only after the Shell negotiates 1.1.
begin;
set local lock_timeout='10s';

do $guard$ begin
  if to_regclass('atum_private.company_board_notification_occurrences') is not null
    or to_regclass('atum_private.company_board_requests_v11') is not null
    or to_regprocedure('atum.company_board_list_v11(uuid,uuid,jsonb)') is not null
  then raise exception '0351 apply refused: already applied or partial 0351 state'; end if;
  if to_regprocedure('atum.company_board_view(uuid,uuid)') is null
    or to_regprocedure('atum_private.company_board_welcome_seed(uuid)') is null
    or to_regprocedure('atum.company_board_reminders_v11(uuid,text,uuid)') is null
    or to_regprocedure('atum.company_drive_file_download_grant_v12(uuid,jsonb)') is null
  then raise exception '0351 refused: board live/welcome, reminder claim and Company Drive authority are required'; end if;
  if exists(select 1 from information_schema.columns
    where table_schema='atum_private' and table_name='company_board_cards'
      and column_name in ('priority','checklist','attachments','extension_provenance','search_document'))
  then raise exception '0351 apply refused: company_board_cards extension columns already exist'; end if;
end $guard$;

create function atum_private.company_board_actor_valid_v11(p_actor jsonb) returns boolean
language sql immutable set search_path='' as $$
  select jsonb_typeof(p_actor)='object' and (
    ((select array_agg(k order by k) from jsonb_object_keys(p_actor) k)=array['kind','memberRef']
      and p_actor->>'kind'='human' and p_actor->>'memberRef'~'^[A-Za-z0-9_-]{43}$')
    or ((select array_agg(k order by k) from jsonb_object_keys(p_actor) k)=array['agentPrincipal','kind']
      and p_actor->>'kind'='cos'
      and p_actor->>'agentPrincipal'~'^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'))
$$;

create function atum_private.company_board_file_ref_valid_v11(p_file jsonb) returns boolean
language plpgsql immutable set search_path='' as $$
declare v_keys text[];v_audience_keys text[];
begin
  if p_file is null or jsonb_typeof(p_file)<>'object' then return false; end if;
  select array_agg(k order by k) into v_keys from jsonb_object_keys(p_file) k;
  if p_file->>'v'='1' then
    if v_keys<>array['channel_id','company_id','content_type','file_id','name','revision','sha256','size','v']
      or p_file->>'company_id'!~'^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
      or p_file->>'channel_id'!~'^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$' then return false; end if;
  elsif p_file->>'v'='2' then
    if v_keys<>array['audience','company_id','content_type','file_id','name','revision','sha256','size','v']
      or jsonb_typeof(p_file->'audience')<>'object' then return false; end if;
    select array_agg(k order by k) into v_audience_keys from jsonb_object_keys(p_file->'audience') k;
    if v_audience_keys<>array['channel_id','kind','visibility']
      or p_file#>>'{audience,kind}'<>'channel'
      or p_file#>>'{audience,channel_id}'!~'^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
      or p_file#>>'{audience,visibility}' not in ('public','private') then return false; end if;
  else return false; end if;
  return p_file->>'file_id'~'^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    and p_file->>'revision'='1'
    and jsonb_typeof(p_file->'name')='string' and char_length(p_file->>'name') between 1 and 255
    and p_file->>'content_type'~'^[A-Za-z0-9!#$&^_.+-]{1,64}/[A-Za-z0-9!#$&^_.+-]{1,63}$'
    and jsonb_typeof(p_file->'size')='number' and (p_file->>'size')::bigint between 0 and 20971520
    and p_file->>'sha256'~'^[a-f0-9]{64}$';
exception when others then return false;
end $$;

create function atum_private.company_board_checklist_valid_v11(p_checklist jsonb) returns boolean
language plpgsql immutable set search_path='' as $$
declare v_item jsonb;v_ids uuid[]:='{}';v_orders integer[]:='{}';v_count integer;v_order integer;
begin
  if p_checklist is null or jsonb_typeof(p_checklist)<>'array'
    or jsonb_array_length(p_checklist)>50 then return false; end if;
  v_count:=jsonb_array_length(p_checklist);
  for v_item in select value from jsonb_array_elements(p_checklist) loop
    if (select array_agg(k order by k) from jsonb_object_keys(v_item) k)
        <>array['completedAt','completedBy','done','itemId','order','text']
      or v_item->>'itemId'!~'^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
      or jsonb_typeof(v_item->'text')<>'string' or char_length(v_item->>'text') not between 1 and 240
      or jsonb_typeof(v_item->'done')<>'boolean' or jsonb_typeof(v_item->'order')<>'number'
      or (v_item->>'order')::integer not between 0 and 49
      or ((v_item->>'done')::boolean and (v_item->'completedBy'='null'::jsonb
        or not atum_private.company_board_actor_valid_v11(v_item->'completedBy')
        or jsonb_typeof(v_item->'completedAt')<>'string'
        or v_item->>'completedAt'!~'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}([.]\d{1,9})?Z$'))
      or (not (v_item->>'done')::boolean
        and (v_item->'completedBy'<>'null'::jsonb or v_item->'completedAt'<>'null'::jsonb))
    then return false; end if;
    v_ids:=array_append(v_ids,(v_item->>'itemId')::uuid);
    v_orders:=array_append(v_orders,(v_item->>'order')::integer);
  end loop;
  if cardinality(v_ids)<>(select count(distinct x) from unnest(v_ids) x)
    or cardinality(v_orders)<>(select count(distinct x) from unnest(v_orders) x) then return false; end if;
  for v_order in 0..greatest(v_count-1,0) loop
    if v_count>0 and not v_order=any(v_orders) then return false; end if;
  end loop;
  return true;
exception when others then return false;
end $$;

create function atum_private.company_board_attachments_valid_v11(p_attachments jsonb) returns boolean
language plpgsql immutable set search_path='' as $$
declare v_item jsonb;v_ids uuid[]:='{}';v_files text[]:='{}';
begin
  if p_attachments is null or jsonb_typeof(p_attachments)<>'array'
    or jsonb_array_length(p_attachments)>20 then return false; end if;
  for v_item in select value from jsonb_array_elements(p_attachments) loop
    if (select array_agg(k order by k) from jsonb_object_keys(v_item) k)
        <>array['addedAt','addedBy','attachmentId','file']
      or v_item->>'attachmentId'!~'^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
      or not atum_private.company_board_file_ref_valid_v11(v_item->'file')
      or not atum_private.company_board_actor_valid_v11(v_item->'addedBy')
      or jsonb_typeof(v_item->'addedAt')<>'string'
      or v_item->>'addedAt'!~'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}([.]\d{1,9})?Z$'
    then return false; end if;
    v_ids:=array_append(v_ids,(v_item->>'attachmentId')::uuid);
    v_files:=array_append(v_files,(v_item#>>'{file,v}')||':'||(v_item#>>'{file,file_id}')||':'||
      (v_item#>>'{file,revision}'));
  end loop;
  return cardinality(v_ids)=(select count(distinct x) from unnest(v_ids) x)
    and cardinality(v_files)=(select count(distinct x) from unnest(v_files) x);
exception when others then return false;
end $$;

create function atum_private.company_board_checklist_text_v11(p_checklist jsonb) returns text
language sql immutable set search_path='' as $$
  select coalesce(string_agg(item->>'text',' ' order by (item->>'order')::integer),'')
    from jsonb_array_elements(p_checklist) item
$$;

create function atum_private.company_board_extension_provenance_valid_v11(p_value jsonb) returns boolean
language sql immutable set search_path='' as $$
  select jsonb_typeof(p_value)='object'
    and (select array_agg(k order by k) from jsonb_object_keys(p_value) k)
      =array['attachments','checklist','priority']
$$;

alter table atum_private.company_board_cards
  add column priority text not null default 'normal' check(priority in ('low','normal','high','urgent')),
  add column checklist jsonb not null default '[]'::jsonb,
  add column attachments jsonb not null default '[]'::jsonb,
  add column extension_provenance jsonb,
  add column search_document tsvector not null default ''::tsvector;
update atum_private.company_board_cards set extension_provenance=jsonb_build_object(
  'priority',field_provenance->'title','checklist',field_provenance->'title','attachments',field_provenance->'title');
alter table atum_private.company_board_cards
  alter column extension_provenance set not null,
  add constraint company_board_cards_checklist_v11_check
    check(atum_private.company_board_checklist_valid_v11(checklist)),
  add constraint company_board_cards_attachments_v11_check
    check(atum_private.company_board_attachments_valid_v11(attachments)),
  add constraint company_board_cards_extension_provenance_v11_check
    check(atum_private.company_board_extension_provenance_valid_v11(extension_provenance));

create function atum_private.company_board_search_sync_v11() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if new.extension_provenance is null then
    new.extension_provenance:=jsonb_build_object('priority',new.field_provenance->'title',
      'checklist',new.field_provenance->'title','attachments',new.field_provenance->'title');
  end if;
  new.search_document:=to_tsvector('simple'::regconfig,
    coalesce(new.title,'')||' '||coalesce(new.description,'')||' '||
      atum_private.company_board_checklist_text_v11(new.checklist));
  return new;
end $$;
create trigger company_board_search_sync_v11
before insert or update of title,description,checklist on atum_private.company_board_cards
for each row execute function atum_private.company_board_search_sync_v11();
update atum_private.company_board_cards set search_document=to_tsvector('simple'::regconfig,
  coalesce(title,'')||' '||coalesce(description,'')||' '||atum_private.company_board_checklist_text_v11(checklist));
create index company_board_cards_search_v11_idx on atum_private.company_board_cards using gin(search_document);
create index company_board_cards_priority_v11_idx
  on atum_private.company_board_cards(company,priority,archived,id);

alter table atum_private.company_board_events
  drop constraint company_board_events_operation_check,
  drop constraint company_board_events_changes_check,
  add constraint company_board_events_operation_check
    check(operation in ('create','patch','checklist','attachment','accept','archive','undo','derive','remind')),
  add constraint company_board_events_changes_check
    check(jsonb_typeof(changes)='array' and jsonb_array_length(changes) between 1 and 12);
alter table atum_private.company_board_requests
  drop constraint company_board_requests_operation_check,
  add constraint company_board_requests_operation_check
    check(operation in ('create','patch','checklist','attachment','accept','archive','undo'));

create table atum_private.company_board_requests_v11(
  actor uuid not null references atum.principals(id),request uuid not null,
  company uuid not null,card uuid not null,
  operation text not null check(operation in ('create','patch','checklist','attachment','accept','archive','undo')),
  input jsonb not null,event uuid not null references atum_private.company_board_events(id),
  created_at timestamptz not null default clock_timestamp(),
  primary key(actor,request),unique(request),
  foreign key(company,card) references atum_private.company_board_cards(company,id)
);

create table atum_private.company_board_evidence_v11_requests(
  controller uuid not null references atum_private.cloud_controllers(id),request uuid not null,
  company uuid not null,card uuid,event uuid references atum_private.company_board_events(id),
  state text not null check(state in ('applied','suggested','ignored')),
  input jsonb not null,verified_digest text not null check(verified_digest~'^[a-f0-9]{64}$'),
  created_at timestamptz not null default clock_timestamp(),
  primary key(controller,request),unique(request),
  foreign key(company,card) references atum_private.company_board_cards(company,id)
);

create table atum_private.company_board_notification_occurrences(
  id uuid primary key default gen_random_uuid(),company uuid not null,board uuid not null,card uuid not null,
  card_revision bigint not null check(card_revision between 1 and 9007199254740991),
  event uuid not null references atum_private.company_board_events(id),
  recipient uuid not null references atum.principals(id),
  recipient_ref text not null check(recipient_ref~'^[A-Za-z0-9_-]{43}$'),
  trigger_key text not null check(char_length(trigger_key) between 1 and 96),
  trigger jsonb not null check(jsonb_typeof(trigger)='object'),
  source_citations jsonb not null check(jsonb_typeof(source_citations)='array'
    and jsonb_array_length(source_citations) between 1 and 20),
  occurrence_at timestamptz not null default clock_timestamp(),
  valid_until timestamptz not null default clock_timestamp()+interval '1 hour',
  state text not null default 'pending' check(state in ('pending','published','suppressed')),
  published_event text check(published_event is null or char_length(published_event) between 2 and 512
    and published_event~'^\$[!-~]+$'),
  claim_controller uuid references atum_private.cloud_controllers(id),
  claim_generation bigint not null default 0 check(claim_generation between 0 and 9007199254740991),
  claim_expires_at timestamptz,claimed_at timestamptz,committed_at timestamptz,
  created_at timestamptz not null default clock_timestamp(),
  unique(event,recipient,trigger_key),
  foreign key(company,board) references atum_private.company_boards(company,id),
  foreign key(company,card) references atum_private.company_board_cards(company,id),
  check(valid_until>occurrence_at),
  check((state='published')=(published_event is not null)),
  check((state='pending')=(committed_at is null)),
  check((claim_controller is null)=(claim_expires_at is null)
    and (claim_controller is null or claim_generation>=1)
    and (claim_controller is null or claimed_at is not null))
);
create index company_board_notifications_pending_v11_idx
  on atum_private.company_board_notification_occurrences(occurrence_at,id) where state='pending';

alter table atum_private.company_board_requests_v11 enable row level security;
alter table atum_private.company_board_evidence_v11_requests enable row level security;
alter table atum_private.company_board_notification_occurrences enable row level security;
revoke all on atum_private.company_board_requests_v11,
  atum_private.company_board_evidence_v11_requests,
  atum_private.company_board_notification_occurrences
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

create function atum_private.company_board_card_document_v11(
  p_actor uuid,p_company uuid,p_card uuid
) returns jsonb language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare v_document jsonb;c atum_private.company_board_cards;
begin
  v_document:=atum_private.company_board_card_document(p_actor,p_company,p_card);
  select * into c from atum_private.company_board_cards where company=p_company and id=p_card;
  if not found then raise exception 'matrix_not_found'; end if;
  return v_document||jsonb_build_object('priority',c.priority,'checklist',c.checklist,
    'attachments',c.attachments,'extensionProvenance',c.extension_provenance);
end $$;

create function atum.company_board_card_read_v11(p_actor uuid,p_company uuid,p_card uuid) returns jsonb
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select atum_private.company_board_card_document_v11(p_actor,p_company,p_card)
$$;

create function atum.company_board_list_v11(p_actor uuid,p_company uuid,p_input jsonb) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare b atum_private.company_boards;v_cards jsonb;v_cursor uuid;v_project uuid;v_owner text;
  v_due text;v_archived boolean;v_priority text;v_limit integer;v_next text;v_count integer;
begin
  perform atum_private.company_role_v13(p_actor,p_company);
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or (select array_agg(k order by k) from jsonb_object_keys(p_input) k) is distinct from
      array['cursor','due','includeArchived','limit','ownerMemberRef','priority','projectId','schemaVersion']
    or p_input->>'schemaVersion'<>'1' or p_input->>'due' not in ('all','due_soon','overdue','no_due')
    or jsonb_typeof(p_input->'includeArchived')<>'boolean' or jsonb_typeof(p_input->'limit')<>'number'
    or (p_input->>'limit')::integer not between 1 and 100
    or p_input->'priority'<>'null'::jsonb and p_input->>'priority' not in ('low','normal','high','urgent')
  then raise exception 'matrix_invalid'; end if;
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
  if p_input->'priority'<>'null'::jsonb then v_priority:=p_input->>'priority'; end if;
  v_due:=p_input->>'due';v_archived:=(p_input->>'includeArchived')::boolean;v_limit:=(p_input->>'limit')::integer;
  select coalesce(jsonb_agg(q.document order by q.id) filter(where q.position<=v_limit),'[]'::jsonb),count(*),
    translate(rtrim(encode(convert_to(max(q.id::text) filter(where q.position=v_limit),'UTF8'),'base64'),'='),'+/','-_')
    into v_cards,v_count,v_next from (
      select visible.id,atum_private.company_board_card_document_v11(p_actor,p_company,visible.id) document,
        row_number() over(order by visible.id) position
      from (
        select c.id from atum_private.company_board_cards c
        where c.company=p_company and atum_private.company_board_card_visible(p_actor,c)
          and (v_cursor is null or c.id>v_cursor) and (v_archived or not c.archived)
          and (v_project is null or c.project=v_project) and (v_priority is null or c.priority=v_priority)
          and (v_owner is null or exists(select 1 from atum_private.company_board_card_members cm
            join atum_private.company_member_refs mr on mr.company=cm.company and mr.member=cm.member
            where cm.company=c.company and cm.card=c.id and cm.relation='owner' and mr.member_ref=v_owner))
          and (v_due='all' or v_due='no_due' and c.due_at is null
            or v_due='overdue' and c.due_at<clock_timestamp() and c.status not in ('suggested','done')
            or v_due='due_soon' and c.due_at between clock_timestamp() and clock_timestamp()+interval '7 days'
              and c.status not in ('suggested','done'))
        order by c.id limit v_limit+1
      ) visible
    ) q;
  select * into b from atum_private.company_boards where company=p_company;
  return jsonb_build_object('schemaVersion',1,'board',jsonb_build_object('schemaVersion',1,
    'companyId',p_company,'boardId',b.id,'revision',b.revision,
    'columns',jsonb_build_array('suggested','to_do','in_progress','blocked','done')),
    'cards',v_cards,'nextCursor',case when v_count>v_limit then v_next else null end);
exception when invalid_text_representation or numeric_value_out_of_range then raise exception 'matrix_invalid';
end $$;

create function atum.company_board_evidence_v11(
  p_controller uuid,p_credential_digest text,p_input jsonb,p_verified_event jsonb
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_request uuid;v_company uuid;v_prior atum_private.company_board_evidence_v11_requests;
  v_base_input jsonb;v_base_result jsonb;v_state text;v_card uuid;c atum_private.company_board_cards;
  b atum_private.company_boards;v_base_event atum_private.company_board_events;
  v_event uuid:=gen_random_uuid();v_event_result uuid;v_now timestamptz:=clock_timestamp();
  v_provenance jsonb;v_references jsonb;v_changes jsonb:='[]'::jsonb;v_checklist jsonb;v_verified_digest text;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object' or p_input->>'schemaVersion'<>'1'
    or p_input->>'operation'<>'propose'
    or p_input->>'requestId'!~'^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or p_input->>'companyId'!~'^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or jsonb_typeof(p_input->'proposal')<>'object'
    or exists(select 1 from jsonb_object_keys(p_input->'proposal') k where k not in
      ('title','description','owners','primaryOwner','due','status','projectId','priority','checklist'))
    or p_input->'proposal' ? 'priority' and p_input#>>'{proposal,priority}' not in ('low','normal','high','urgent')
  then raise exception 'matrix_invalid'; end if;
  if p_input->'proposal' ? 'checklist' then
    perform atum_private.company_board_checklist_from_draft_v11(p_input#>'{proposal,checklist}');
  end if;
  v_request:=(p_input->>'requestId')::uuid;v_company:=(p_input->>'companyId')::uuid;
  v_verified_digest:=encode(extensions.digest(convert_to(p_verified_event::text,'UTF8'),'sha256'),'hex');
  perform pg_advisory_xact_lock(hashtextextended('company-board-evidence-v11:'||p_controller::text||':'||v_request::text,351));
  select * into v_prior from atum_private.company_board_evidence_v11_requests
    where controller=p_controller and request=v_request;
  if found then
    if v_prior.input<>p_input or v_prior.verified_digest<>v_verified_digest
      then raise exception 'matrix_request_conflict' using errcode='PT409'; end if;
    return jsonb_build_object('schemaVersion',1,'state','duplicate','card',case when v_prior.card is null then null
      else atum_private.company_board_card_document(
        atum_private.company_board_member_from_ref(v_prior.company,p_verified_event->>'memberRef'),
        v_prior.company,v_prior.card) end);
  end if;
  if exists(select 1 from atum_private.company_board_evidence_requests where request=v_request)
    then raise exception 'matrix_request_conflict' using errcode='PT409'; end if;
  v_base_input:=jsonb_set(p_input,'{proposal}',(p_input->'proposal')-'priority'-'checklist');
  v_base_result:=atum.company_board_evidence(p_controller,p_credential_digest,v_base_input,p_verified_event);
  v_state:=v_base_result->>'state';
  if v_base_result->'card'='null'::jsonb then
    insert into atum_private.company_board_evidence_v11_requests(
      controller,request,company,card,event,state,input,verified_digest)
    values(p_controller,v_request,v_company,null,null,'ignored',p_input,v_verified_digest);
    return v_base_result;
  end if;
  v_card:=(v_base_result#>>'{card,cardId}')::uuid;
  select * into c from atum_private.company_board_cards where company=v_company and id=v_card for update;
  select * into b from atum_private.company_boards where company=v_company for update;
  select * into v_base_event from atum_private.company_board_events
    where company=v_company and card=v_card and request=v_request order by created_at desc,id desc limit 1;
  if not found or v_base_event.origin<>'cos' then raise exception 'matrix_denied'; end if;
  v_now:=clock_timestamp();
  v_event_result:=v_base_event.id;
  v_references:=coalesce(v_base_event.initiating_human_event,
    v_base_event.changes#>'{0,provenance,references,0}');
  v_references:=case when jsonb_typeof(v_references)='array' then v_references else jsonb_build_array(v_references) end;
  v_provenance:=jsonb_build_object('origin','cos',
    'actor',atum_private.company_board_actor_json(v_company,v_base_event.actor,'cos'),
    'at',to_char(v_now at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
    'references',v_references);
  if p_input->'proposal' ? 'priority' and c.priority is distinct from p_input#>>'{proposal,priority}' then
    v_changes:=v_changes||jsonb_build_array(atum_private.company_board_event_change('priority',
      jsonb_build_object('field','priority','value',c.priority),
      jsonb_build_object('field','priority','value',p_input#>>'{proposal,priority}'),v_provenance));
    c.priority:=p_input#>>'{proposal,priority}';c.extension_provenance:=jsonb_set(c.extension_provenance,'{priority}',v_provenance);
  end if;
  if p_input->'proposal' ? 'checklist' then
    v_checklist:=atum_private.company_board_checklist_from_draft_v11(p_input#>'{proposal,checklist}');
    if c.checklist is distinct from v_checklist then
      v_changes:=v_changes||jsonb_build_array(atum_private.company_board_event_change('checklist',
        jsonb_build_object('field','checklist','value',c.checklist),
        jsonb_build_object('field','checklist','value',v_checklist),v_provenance));
      c.checklist:=v_checklist;c.extension_provenance:=jsonb_set(c.extension_provenance,'{checklist}',v_provenance);
    end if;
  end if;
  if jsonb_array_length(v_changes)>0 then
    update atum_private.company_board_cards set priority=c.priority,checklist=c.checklist,
      extension_provenance=c.extension_provenance,revision=revision+1,
      updated_actor=v_base_event.actor,updated_at=v_now
      where company=v_company and id=v_card returning * into c;
    update atum_private.company_boards set revision=revision+1,updated_at=v_now
      where company=v_company returning * into b;
    insert into atum_private.company_board_events(id,company,board,card,card_revision,request,operation,
      origin,actor,initiating_human_event,action_digest,changes,created_at)
    values(v_event,v_company,b.id,v_card,c.revision,v_request,'derive','cos',v_base_event.actor,
      v_base_event.initiating_human_event,v_base_event.action_digest,v_changes,v_now);
    v_event_result:=v_event;
  end if;
  insert into atum_private.company_board_evidence_v11_requests(
    controller,request,company,card,event,state,input,verified_digest)
  values(p_controller,v_request,v_company,v_card,v_event_result,
    case when v_state='suggested' then 'suggested' else 'applied' end,p_input,v_verified_digest);
  return jsonb_build_object('schemaVersion',1,'state',v_state,
    'card',atum_private.company_board_card_document(
      (p_verified_event->>'memberPrincipal')::uuid,v_company,v_card));
end $$;

create function atum_private.company_board_undo_availability_v11(
  p_actor uuid,c atum_private.company_board_cards,e atum_private.company_board_events
) returns jsonb language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare v_role text;v_change jsonb;v_matches integer:=0;
begin
  if c.archived then return jsonb_build_object('state','unavailable','reason','card_archived'); end if;
  if e.operation in ('create','undo','remind') then
    return jsonb_build_object('state','unavailable','reason','not_reversible');
  end if;
  if exists(select 1 from atum_private.company_board_events compensation
    where compensation.company=e.company and compensation.card=e.card
      and compensation.operation='undo' and compensation.compensates=e.id) then
    return jsonb_build_object('state','unavailable','reason','already_compensated');
  end if;
  v_role:=atum_private.company_role_v13(p_actor,c.company);
  if not (v_role in ('owner','admin') or e.origin='human' and e.actor=p_actor) then
    return jsonb_build_object('state','unavailable','reason','not_authorized');
  end if;
  for v_change in select value from jsonb_array_elements(e.changes) loop
    if atum_private.company_board_current_field_v11(c,v_change->>'field') is not distinct from v_change->'after'
      then v_matches:=v_matches+1; end if;
  end loop;
  if v_matches=0 then return jsonb_build_object('state','unavailable','reason','superseded'); end if;
  return jsonb_build_object('state','available','targetEventId',e.id,'expectedCardRevision',c.revision);
end $$;

create function atum_private.company_board_activity_event_document_v11(
  p_actor uuid,c atum_private.company_board_cards,e atum_private.company_board_events
) returns jsonb language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare v_changes jsonb;v_sources jsonb;v_change jsonb;
begin
  -- A pre-0351 CoS welcome card may have been initially placed in Done without
  -- claiming human completion. Keep its title/description audit, but do not
  -- fabricate a completion authority the contract explicitly reserves to a human.
  select coalesce(jsonb_agg(change_value),'[]'::jsonb) into v_changes
    from jsonb_array_elements(e.changes) change_value
    where not (change_value->>'field'='status' and change_value#>>'{after,value}'='done'
      and e.completion_authority is null);
  if jsonb_array_length(v_changes)=0 then return null; end if;
  v_sources:=v_changes#>'{0,provenance,references}';
  if v_sources is null or jsonb_typeof(v_sources)<>'array' or jsonb_array_length(v_sources)=0 then
    v_sources:=jsonb_build_array(jsonb_build_object('kind','board_event','eventId',e.id,
      'at',to_char(e.created_at at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"')));
  end if;
  return jsonb_build_object('schemaVersion',1,'eventId',e.id,'companyId',e.company,
    'boardId',e.board,'cardId',e.card,'cardRevision',e.card_revision,'requestId',e.request,
    'operation',e.operation,'origin',e.origin,
    'actor',atum_private.company_board_actor_json(e.company,e.actor,e.origin),
    'sourceCitations',v_sources,'changes',v_changes,'compensatesEventId',e.compensates,
    'completionAuthority',e.completion_authority,
    'undo',atum_private.company_board_undo_availability_v11(p_actor,c,e),
    'at',to_char(e.created_at at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'));
end $$;

create function atum.company_board_activity_v11(p_actor uuid,p_company uuid,p_input jsonb) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare c atum_private.company_board_cards;v_card uuid;v_limit integer;v_cursor_at timestamptz;v_cursor_id uuid;
  v_raw text;v_events jsonb;v_count integer;v_next text;
begin
  perform atum_private.company_role_v13(p_actor,p_company);
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or (select array_agg(k order by k) from jsonb_object_keys(p_input) k)
      is distinct from array['cardId','cursor','limit','schemaVersion']
    or p_input->>'schemaVersion'<>'1'
    or p_input->>'cardId'!~'^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or jsonb_typeof(p_input->'limit')<>'number' or (p_input->>'limit')::integer not between 1 and 100
  then raise exception 'matrix_invalid'; end if;
  v_card:=(p_input->>'cardId')::uuid;v_limit:=(p_input->>'limit')::integer;
  select * into c from atum_private.company_board_cards where company=p_company and id=v_card;
  if not found or not atum_private.company_board_card_visible(p_actor,c) then raise exception 'matrix_not_found'; end if;
  if p_input->'cursor'<>'null'::jsonb then
    begin
      v_raw:=convert_from(decode(translate(p_input->>'cursor','-_','+/')||
        repeat('=',(4-char_length(p_input->>'cursor')%4)%4),'base64'),'UTF8');
      v_cursor_at:=split_part(v_raw,',',1)::timestamptz;v_cursor_id:=split_part(v_raw,',',2)::uuid;
      if split_part(v_raw,',',3)<>'' then raise exception 'bad cursor'; end if;
    exception when others then raise exception 'matrix_invalid'; end;
  end if;
  select coalesce(jsonb_agg(q.document order by q.created_at desc,q.id desc)
      filter(where q.position<=v_limit),'[]'::jsonb),count(*),
    translate(rtrim(replace(encode(convert_to(max(q.cursor_value) filter(where q.position=v_limit),
      'UTF8'),'base64'),E'\n',''),'='),'+/','-_')
    into v_events,v_count,v_next from (
      select visible.id,visible.created_at,visible.cursor_value,visible.document,
        row_number() over(order by visible.created_at desc,visible.id desc) position
      from (
        select e.id,e.created_at,
          to_char(e.created_at at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"')||','||e.id::text cursor_value,
          atum_private.company_board_activity_event_document_v11(p_actor,c,e) document
        from atum_private.company_board_events e
        where e.company=p_company and e.card=v_card
          and (v_cursor_at is null or (e.created_at,e.id)<(v_cursor_at,v_cursor_id))
        order by e.created_at desc,e.id desc
      ) visible where visible.document is not null
      order by visible.created_at desc,visible.id desc limit v_limit+1
    ) q;
  return jsonb_build_object('schemaVersion',1,'cardId',v_card,'events',v_events,
    'nextCursor',case when v_count>v_limit then v_next else null end);
end $$;

create function atum_private.company_board_event_sources_v11(e atum_private.company_board_events)
returns jsonb language plpgsql immutable set search_path='' as $$
declare v_sources jsonb;
begin
  v_sources:=e.changes#>'{0,provenance,references}';
  if v_sources is null or jsonb_typeof(v_sources)<>'array' or jsonb_array_length(v_sources)=0 then
    v_sources:=jsonb_build_array(jsonb_build_object('kind','board_event','eventId',e.id,
      'at',to_char(e.created_at at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"')));
  end if;
  return v_sources;
end $$;

create function atum_private.company_board_notification_add_v11(
  e atum_private.company_board_events,c atum_private.company_board_cards,
  p_recipient uuid,p_key text,p_trigger jsonb,p_sources jsonb
) returns void language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_ref text;
begin
  if p_recipient is null or e.origin='human' and e.actor=p_recipient
    or not atum_private.company_board_member_current(c.company,p_recipient,c.publication_channel) then return; end if;
  select member_ref into v_ref from atum_private.company_member_refs
    where company=c.company and member=p_recipient;
  if v_ref is null then return; end if;
  insert into atum_private.company_board_notification_occurrences(
    company,board,card,card_revision,event,recipient,recipient_ref,trigger_key,trigger,source_citations,
    occurrence_at,valid_until)
  values(e.company,e.board,e.card,e.card_revision,e.id,p_recipient,v_ref,p_key,p_trigger,p_sources,
    e.created_at,e.created_at+interval '1 hour')
  on conflict(event,recipient,trigger_key) do nothing;
end $$;

create function atum_private.company_board_notifications_enqueue_v11() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare c atum_private.company_board_cards;v_change jsonb;v_sources jsonb;v_ref text;v_member uuid;
  v_text text;v_match text[];v_surface text;v_material text[]:='{}';
begin
  select * into c from atum_private.company_board_cards where company=new.company and id=new.card;
  if not found then return new; end if;
  v_sources:=atum_private.company_board_event_sources_v11(new);
  for v_change in select value from jsonb_array_elements(new.changes) loop
    if v_change->>'field'='owners' then
      for v_ref in select value from jsonb_array_elements_text(v_change#>'{after,owners}')
        except select value from jsonb_array_elements_text(coalesce(v_change#>'{before,owners}','[]'::jsonb)) loop
        v_member:=atum_private.company_board_member_from_ref(new.company,v_ref);
        perform atum_private.company_board_notification_add_v11(new,c,v_member,'assignment:'||v_ref,
          jsonb_build_object('kind','assignment','ownerMemberRef',v_ref),v_sources);
      end loop;
      v_material:=array_append(v_material,'owner');
    elsif v_change->>'field'='due' then v_material:=array_append(v_material,'due');
    elsif v_change->>'field'='status' then v_material:=array_append(v_material,'status');
    end if;
    if v_change->>'field' in ('title','description','checklist') then
      v_surface:=case when v_change->>'field'='checklist' then 'checklist' else v_change->>'field' end;
      if v_change->>'field'='checklist' then
        select coalesce(string_agg(item->>'text',' '),'') into v_text
          from jsonb_array_elements(coalesce(v_change#>'{after,value}','[]'::jsonb)) item;
      else v_text:=coalesce(v_change#>>'{after,value}',''); end if;
      for v_match in select regexp_matches(v_text,'(^|[^A-Za-z0-9_])@([a-z][a-z0-9_]{2,31})','g') loop
        v_member:=atum_private.company_resolve_handle(new.company,v_match[2]);
        perform atum_private.company_board_notification_add_v11(new,c,v_member,
          'mention:'||v_surface||':'||v_match[2],jsonb_build_object('kind','mention','surface',v_surface),v_sources);
      end loop;
    end if;
  end loop;
  -- The pre-0351 derive-create event omitted its owner field even though the
  -- assignee row already existed. Preserve that authority without rewriting the event.
  if new.operation='derive' and new.card_revision=1
    and not exists(select 1 from jsonb_array_elements(new.changes) change where change->>'field'='owners') then
    for v_member,v_ref in select cm.member,mr.member_ref from atum_private.company_board_card_members cm
      join atum_private.company_member_refs mr on mr.company=cm.company and mr.member=cm.member
      where cm.company=new.company and cm.card=new.card and cm.relation='owner' loop
      perform atum_private.company_board_notification_add_v11(new,c,v_member,'assignment:'||v_ref,
        jsonb_build_object('kind','assignment','ownerMemberRef',v_ref),v_sources);
    end loop;
  end if;
  select array_agg(distinct field order by field) into v_material from unnest(v_material) field;
  if coalesce(cardinality(v_material),0)>0 then
    for v_member in select distinct cm.member from atum_private.company_board_card_members cm
      where cm.company=new.company and cm.card=new.card and cm.relation in ('owner','participant') loop
      perform atum_private.company_board_notification_add_v11(new,c,v_member,
        'material:'||array_to_string(v_material,','),
        jsonb_build_object('kind','material_change','fields',to_jsonb(v_material)),v_sources);
    end loop;
  end if;
  return new;
end $$;
create trigger company_board_notifications_enqueue_v11
after insert on atum_private.company_board_events for each row
execute function atum_private.company_board_notifications_enqueue_v11();

create function atum_private.company_board_notification_current_v11(
  o atum_private.company_board_notification_occurrences
) returns boolean language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare c atum_private.company_board_cards;
begin
  select * into c from atum_private.company_board_cards where company=o.company and id=o.card;
  if not found or c.revision<>o.card_revision or c.archived or not c.source_valid
    or o.valid_until<=clock_timestamp()
    or not atum_private.company_board_member_current(o.company,o.recipient,c.publication_channel)
    or not exists(select 1 from atum_private.human_matrix_users h where h.principal=o.recipient)
    then return false; end if;
  if o.trigger->>'kind'='assignment' then
    return exists(select 1 from atum_private.company_board_card_members cm
      where cm.company=o.company and cm.card=o.card and cm.member=o.recipient and cm.relation='owner');
  elsif o.trigger->>'kind'='material_change' then
    return exists(select 1 from atum_private.company_board_card_members cm
      where cm.company=o.company and cm.card=o.card and cm.member=o.recipient
        and cm.relation in ('owner','participant'));
  end if;
  return o.trigger->>'kind'='mention';
end $$;

create function atum_private.company_board_notification_claim_token_v11(
  p_occurrence uuid,p_generation bigint,p_controller uuid
) returns text language sql immutable set search_path=pg_catalog,pg_temp as $$
  select encode(extensions.digest(convert_to(
    'atum.company-board.notification-claim/1.1:'||p_occurrence::text||':'||p_generation::text||
      ':'||p_controller::text,'UTF8'),'sha256'),'hex')
$$;

create function atum.company_board_notifications_v11(
  p_controller uuid,p_credential_digest text,p_after uuid default null
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_ids uuid[];v_id uuid;v_items jsonb:='[]'::jsonb;v_next uuid;v_more boolean:=false;
  o atum_private.company_board_notification_occurrences;v_binding jsonb;v_matrix_user text;v_token text;
begin
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest)
    then raise exception 'matrix_denied'; end if;
  update atum_private.company_board_notification_occurrences pending
    set state='suppressed',committed_at=clock_timestamp()
    where pending.state='pending' and not atum_private.company_board_notification_current_v11(pending);
  select array_agg(id order by id) into v_ids from (
    select candidate.id from atum_private.company_board_notification_occurrences candidate
    where candidate.state='pending' and candidate.occurrence_at<=clock_timestamp()
      and (p_after is null or candidate.id>p_after)
      and atum_private.company_board_notification_current_v11(candidate)
      and atum_private.company_board_ai_binding(candidate.company) is not null
      and (atum_private.company_board_ai_binding(candidate.company)->>'enabled')::boolean
      and atum_private.company_board_ai_binding(candidate.company)->>'state'='ready'
      and atum_private.company_board_ai_binding(candidate.company)->>'controller'=p_controller::text
    order by candidate.id limit 101
  ) candidates;
  if v_ids is not null and array_length(v_ids,1)>100 then
    v_more:=true;v_next:=v_ids[100];v_ids:=v_ids[1:100];
  end if;
  foreach v_id in array coalesce(v_ids,array[]::uuid[]) loop
    select * into o from atum_private.company_board_notification_occurrences where id=v_id for update;
    if not found or o.state<>'pending' or not atum_private.company_board_notification_current_v11(o) then continue; end if;
    if o.claim_controller is not null and o.claim_controller<>p_controller
      and o.claim_expires_at>clock_timestamp() then continue; end if;
    if o.claim_controller is null or o.claim_controller<>p_controller
      or o.claim_expires_at<=clock_timestamp() then
      update atum_private.company_board_notification_occurrences set
        claim_controller=p_controller,claim_generation=claim_generation+1,
        claimed_at=clock_timestamp(),claim_expires_at=clock_timestamp()+interval '90 seconds'
        where id=o.id returning * into o;
    end if;
    v_binding:=atum_private.company_board_ai_binding(o.company);
    if v_binding is null or v_binding->>'controller'<>p_controller::text then continue; end if;
    select matrix_user into v_matrix_user from atum_private.human_matrix_users where principal=o.recipient;
    if v_matrix_user is null then continue; end if;
    v_token:=atum_private.company_board_notification_claim_token_v11(o.id,o.claim_generation,p_controller);
    v_items:=v_items||jsonb_build_object('schemaVersion',1,'occurrenceId',o.id,
      'companyId',o.company,'boardId',o.board,'cardId',o.card,'cardRevision',o.card_revision,
      'eventId',o.event,'recipient',jsonb_build_object('memberRef',o.recipient_ref,
        'matrixUserId',v_matrix_user,'muted',false,'dnd',false,'preferenceSource','company_default'),
      'trigger',o.trigger,'sourceCitations',o.source_citations,
      'target',jsonb_build_object('kind','board_attention','memberRef',o.recipient_ref),
      'assignmentEpoch',(v_binding->>'assignmentEpoch')::bigint,
      'validUntil',to_char(o.valid_until at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
      'claim',jsonb_build_object('holderId',p_controller,'leaseToken',v_token,
        'leaseExpiresAt',to_char(o.claim_expires_at at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"')));
  end loop;
  return jsonb_build_object('schemaVersion',1,'items',v_items,
    'nextCursor',case when v_more then translate(rtrim(encode(convert_to(v_next::text,'UTF8'),'base64'),'='),
      '+/','-_') else null end);
end $$;

create function atum.company_board_notification_commit_v11(
  p_controller uuid,p_credential_digest text,p_input jsonb
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare o atum_private.company_board_notification_occurrences;v_binding jsonb;
begin
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest)
    or p_input is null or jsonb_typeof(p_input)<>'object'
    or (select array_agg(k order by k) from jsonb_object_keys(p_input) k) is distinct from
      array['cardId','cardRevision','claimGeneration','claimHolderId','claimToken','eventId',
        'occurrenceId','outcome','publishedEvent','recipientMemberRef','schemaVersion']
    or p_input->>'schemaVersion'<>'1' or p_input->>'outcome' not in ('published','suppressed')
    or p_input->>'claimHolderId'<>p_controller::text
    or p_input->>'recipientMemberRef'!~'^[A-Za-z0-9_-]{43}$'
    or (p_input->>'outcome'='published')<>(p_input->'publishedEvent'<>'null'::jsonb)
  then raise exception 'matrix_invalid'; end if;
  select * into o from atum_private.company_board_notification_occurrences
    where id=(p_input->>'occurrenceId')::uuid for update;
  if not found or o.card<>(p_input->>'cardId')::uuid or o.event<>(p_input->>'eventId')::uuid
    or o.card_revision<>(p_input->>'cardRevision')::bigint
    or o.recipient_ref<>p_input->>'recipientMemberRef'
    or o.claim_controller is not null and o.claim_controller<>p_controller
    then raise exception 'matrix_denied'; end if;
  if o.state<>'pending' then
    if o.state=p_input->>'outcome'
      and o.published_event is not distinct from nullif(p_input->>'publishedEvent','') then
      return jsonb_build_object('schemaVersion',1,'recorded',true,'occurrenceId',o.id,
        'recipientMemberRef',o.recipient_ref); end if;
    raise exception 'matrix_request_conflict' using errcode='PT409';
  end if;
  if o.claim_controller is distinct from p_controller
    or o.claim_generation<>(p_input->>'claimGeneration')::bigint
    or o.claim_expires_at is null or o.claim_expires_at<=clock_timestamp()
    or p_input->>'claimToken'<>atum_private.company_board_notification_claim_token_v11(
      o.id,o.claim_generation,p_controller)
    then raise exception 'matrix_denied'; end if;
  v_binding:=atum_private.company_board_ai_binding(o.company);
  if p_input->>'outcome'='published' and (p_input->>'publishedEvent'!~'^\$[!-~]+'
    or not atum_private.company_board_notification_current_v11(o)
    or v_binding is null or v_binding->>'controller'<>p_controller::text)
    then raise exception 'matrix_denied'; end if;
  update atum_private.company_board_notification_occurrences set state=p_input->>'outcome',
    published_event=case when p_input->>'outcome'='published' then p_input->>'publishedEvent' end,
    claim_controller=null,claim_expires_at=null,claimed_at=null,committed_at=clock_timestamp()
    where id=o.id;
  return jsonb_build_object('schemaVersion',1,'recorded',true,'occurrenceId',o.id,
    'recipientMemberRef',o.recipient_ref);
exception when invalid_text_representation or numeric_value_out_of_range then raise exception 'matrix_invalid';
end $$;

create function atum_private.company_board_checklist_from_draft_v11(p_draft jsonb) returns jsonb
language plpgsql immutable set search_path='' as $$
declare v_item jsonb;v_ids uuid[]:='{}';v_orders integer[]:='{}';v_result jsonb;v_count integer;v_order integer;
begin
  if p_draft is null or jsonb_typeof(p_draft)<>'array' or jsonb_array_length(p_draft)>50
    then raise exception 'matrix_invalid'; end if;
  v_count:=jsonb_array_length(p_draft);
  for v_item in select value from jsonb_array_elements(p_draft) loop
    if (select array_agg(k order by k) from jsonb_object_keys(v_item) k)<>array['itemId','order','text']
      or v_item->>'itemId'!~'^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
      or jsonb_typeof(v_item->'text')<>'string' or char_length(v_item->>'text') not between 1 and 240
      or jsonb_typeof(v_item->'order')<>'number' or (v_item->>'order')::integer not between 0 and 49
    then raise exception 'matrix_invalid'; end if;
    v_ids:=array_append(v_ids,(v_item->>'itemId')::uuid);
    v_orders:=array_append(v_orders,(v_item->>'order')::integer);
  end loop;
  if cardinality(v_ids)<>(select count(distinct x) from unnest(v_ids) x)
    or cardinality(v_orders)<>(select count(distinct x) from unnest(v_orders) x)
    then raise exception 'matrix_invalid'; end if;
  for v_order in 0..greatest(v_count-1,0) loop
    if v_count>0 and not v_order=any(v_orders) then raise exception 'matrix_invalid'; end if;
  end loop;
  select coalesce(jsonb_agg(jsonb_build_object('itemId',item->>'itemId','text',item->>'text',
      'done',false,'order',(item->>'order')::integer,'completedBy',null,'completedAt',null)
      order by (item->>'order')::integer),'[]'::jsonb)
    into v_result from jsonb_array_elements(p_draft) item;
  return v_result;
exception when invalid_text_representation or numeric_value_out_of_range then raise exception 'matrix_invalid';
end $$;

create function atum_private.company_board_checklist_apply_v11(
  p_current jsonb,p_mutation jsonb,p_actor jsonb,p_at timestamptz
) returns jsonb language plpgsql set search_path=pg_catalog,pg_temp as $$
declare v_action text;v_item jsonb;v_patch jsonb;v_target jsonb;v_result jsonb;
  v_count integer:=jsonb_array_length(p_current);v_old integer;v_new integer;v_done boolean;
  v_completed_by jsonb;v_completed_at jsonb;
begin
  if not atum_private.company_board_checklist_valid_v11(p_current)
    or p_mutation is null or jsonb_typeof(p_mutation)<>'object' then raise exception 'matrix_invalid'; end if;
  v_action:=p_mutation->>'action';
  if v_action='add' then
    if (select array_agg(k order by k) from jsonb_object_keys(p_mutation) k)<>array['action','item']
      or v_count>=50 then raise exception 'matrix_invalid'; end if;
    v_item:=p_mutation->'item';
    if (select array_agg(k order by k) from jsonb_object_keys(v_item) k)<>array['itemId','order','text']
      or v_item->>'itemId'!~'^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
      or jsonb_typeof(v_item->'text')<>'string' or char_length(v_item->>'text') not between 1 and 240
      or jsonb_typeof(v_item->'order')<>'number' or (v_item->>'order')::integer not between 0 and v_count
      or exists(select 1 from jsonb_array_elements(p_current) item where item->>'itemId'=v_item->>'itemId')
    then raise exception 'matrix_invalid'; end if;
    v_new:=(v_item->>'order')::integer;
    select jsonb_agg(value order by (value->>'order')::integer) into v_result from (
      select case when (item->>'order')::integer>=v_new then
          jsonb_set(item,'{order}',to_jsonb((item->>'order')::integer+1)) else item end value
        from jsonb_array_elements(p_current) item
      union all select jsonb_build_object('itemId',v_item->>'itemId','text',v_item->>'text',
        'done',false,'order',v_new,'completedBy',null,'completedAt',null)
    ) added;
  elsif v_action='update' then
    if (select array_agg(k order by k) from jsonb_object_keys(p_mutation) k)<>array['action','itemId','patch']
      or p_mutation->>'itemId'!~'^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
      or jsonb_typeof(p_mutation->'patch')<>'object' then raise exception 'matrix_invalid'; end if;
    v_patch:=p_mutation->'patch';
    if (select count(*) from jsonb_object_keys(v_patch))=0
      or exists(select 1 from jsonb_object_keys(v_patch) k where k not in ('text','done','order'))
      or v_patch ? 'text' and (jsonb_typeof(v_patch->'text')<>'string'
        or char_length(v_patch->>'text') not between 1 and 240)
      or v_patch ? 'done' and jsonb_typeof(v_patch->'done')<>'boolean'
      or v_patch ? 'order' and (jsonb_typeof(v_patch->'order')<>'number'
        or (v_patch->>'order')::integer not between 0 and greatest(v_count-1,0))
    then raise exception 'matrix_invalid'; end if;
    select item into v_target from jsonb_array_elements(p_current) item
      where item->>'itemId'=p_mutation->>'itemId';
    if v_target is null then raise exception 'matrix_not_found'; end if;
    v_old:=(v_target->>'order')::integer;v_new:=coalesce((v_patch->>'order')::integer,v_old);
    v_done:=coalesce((v_patch->>'done')::boolean,(v_target->>'done')::boolean);
    if v_done then
      if not (v_target->>'done')::boolean then
        v_completed_by:=p_actor;v_completed_at:=to_jsonb(to_char(p_at at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'));
      else v_completed_by:=v_target->'completedBy';v_completed_at:=v_target->'completedAt'; end if;
    else v_completed_by:='null'::jsonb;v_completed_at:='null'::jsonb; end if;
    v_target:=jsonb_build_object('itemId',v_target->>'itemId',
      'text',coalesce(v_patch->>'text',v_target->>'text'),'done',v_done,'order',v_new,
      'completedBy',v_completed_by,'completedAt',v_completed_at);
    select jsonb_agg(value order by (value->>'order')::integer) into v_result from (
      select case when item->>'itemId'=p_mutation->>'itemId' then v_target
        when v_old<v_new and (item->>'order')::integer>v_old and (item->>'order')::integer<=v_new
          then jsonb_set(item,'{order}',to_jsonb((item->>'order')::integer-1))
        when v_new<v_old and (item->>'order')::integer>=v_new and (item->>'order')::integer<v_old
          then jsonb_set(item,'{order}',to_jsonb((item->>'order')::integer+1))
        else item end value from jsonb_array_elements(p_current) item
    ) updated;
  elsif v_action='remove' then
    if (select array_agg(k order by k) from jsonb_object_keys(p_mutation) k)<>array['action','itemId']
      or p_mutation->>'itemId'!~'^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    then raise exception 'matrix_invalid'; end if;
    select item into v_target from jsonb_array_elements(p_current) item
      where item->>'itemId'=p_mutation->>'itemId';
    if v_target is null then raise exception 'matrix_not_found'; end if;
    v_old:=(v_target->>'order')::integer;
    select coalesce(jsonb_agg(case when (item->>'order')::integer>v_old
        then jsonb_set(item,'{order}',to_jsonb((item->>'order')::integer-1)) else item end
        order by case when (item->>'order')::integer>v_old then (item->>'order')::integer-1
          else (item->>'order')::integer end),'[]'::jsonb)
      into v_result from jsonb_array_elements(p_current) item
      where item->>'itemId'<>p_mutation->>'itemId';
  else raise exception 'matrix_invalid'; end if;
  if not atum_private.company_board_checklist_valid_v11(v_result) then raise exception 'matrix_invalid'; end if;
  return v_result;
exception when invalid_text_representation or numeric_value_out_of_range then raise exception 'matrix_invalid';
end $$;

create function atum_private.company_board_file_current_v11(
  p_actor uuid,c atum_private.company_board_cards,p_file jsonb
) returns boolean language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare f1 atum_private.company_drive_files;f2 atum_private.company_drive_files_v12;
  v_epoch bigint;v_generation bigint;v_channel uuid;
begin
  if not atum_private.company_board_file_ref_valid_v11(p_file)
    or p_file->>'company_id'<>c.company::text then return false; end if;
  if p_file->>'v'='1' then
    v_channel:=(p_file->>'channel_id')::uuid;
    select * into f1 from atum_private.company_drive_files
      where company=c.company and channel=v_channel and id=(p_file->>'file_id')::uuid
        and state in ('ready','published') for share;
    if not found or atum_private.company_drive_file_ref(f1)<>p_file
      or c.publication_channel is not null and c.publication_channel<>v_channel then return false; end if;
    perform atum_private.company_drive_authority(p_actor,c.company,v_channel,false);
  else
    v_channel:=(p_file#>>'{audience,channel_id}')::uuid;
    if c.publication_channel is not null and c.publication_channel<>v_channel then return false; end if;
    select admission_epoch into v_epoch from atum_private.company_memberships
      where company=c.company and member=p_actor and state='active';
    select generation into v_generation from atum_private.company_channels
      where company=c.company and id=v_channel;
    if v_epoch is null or v_generation is null then return false; end if;
    f2:=atum_private.company_drive_file_assert_v12(p_actor,p_file,v_epoch,v_generation,false);
    if f2.state<>'ready' then return false; end if;
  end if;
  return true;
exception when others then return false;
end $$;

create function atum_private.company_board_attachments_current_v11(
  p_actor uuid,c atum_private.company_board_cards,p_attachments jsonb
) returns boolean language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare v_item jsonb;
begin
  if not atum_private.company_board_attachments_valid_v11(p_attachments) then return false; end if;
  for v_item in select value from jsonb_array_elements(p_attachments) loop
    if not atum_private.company_board_file_current_v11(p_actor,c,v_item->'file') then return false; end if;
  end loop;
  return true;
end $$;

create function atum_private.company_board_current_field_v11(
  c atum_private.company_board_cards,p_field text
) returns jsonb language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare v_value jsonb;
begin
  if p_field='title' then return jsonb_build_object('field','title','value',c.title);
  elsif p_field='description' then return jsonb_build_object('field','description','value',c.description);
  elsif p_field='due' then return jsonb_build_object('field','due','value',c.due);
  elsif p_field='status' then return jsonb_build_object('field','status','value',c.status);
  elsif p_field='project_tag' then return jsonb_build_object('field','project_tag','value',c.project);
  elsif p_field='archived' then return jsonb_build_object('field','archived','value',c.archived);
  elsif p_field='priority' then return jsonb_build_object('field','priority','value',c.priority);
  elsif p_field='checklist' then return jsonb_build_object('field','checklist','value',c.checklist);
  elsif p_field='attachments' then return jsonb_build_object('field','attachments','value',c.attachments);
  elsif p_field='owners' then
    select jsonb_build_object('field','owners',
      'owners',coalesce(jsonb_agg(mr.member_ref order by mr.member_ref)
        filter(where cm.relation='owner'),'[]'::jsonb),
      'primaryOwner',min(mr.member_ref) filter(where cm.primary_owner),
      'participants',coalesce(jsonb_agg(mr.member_ref order by mr.member_ref)
        filter(where cm.relation='participant'),'[]'::jsonb)) into v_value
      from atum_private.company_board_card_members cm
      join atum_private.company_member_refs mr on mr.company=cm.company and mr.member=cm.member
      where cm.company=c.company and cm.card=c.id;
    return v_value;
  end if;
  return null;
end $$;

create function atum_private.company_board_conflict_v11(
  p_actor uuid,p_company uuid,p_card uuid,p_expected bigint
) returns jsonb language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object('schemaVersion',1,'state','conflict','reason','stale_card_revision',
    'cardId',c.id,'expectedCardRevision',p_expected,'currentCardRevision',c.revision,
    'currentCard',atum_private.company_board_card_document_v11(p_actor,p_company,c.id))
  from atum_private.company_board_cards c where c.company=p_company and c.id=p_card
$$;

create function atum.company_board_command_v11(p_actor uuid,p_company uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_role text;v_request uuid;v_operation text;v_card uuid;v_expected bigint;v_keys text[];
  v_prior atum_private.company_board_requests_v11;c atum_private.company_board_cards;
  b atum_private.company_boards;v_event uuid:=gen_random_uuid();v_event_result uuid;v_now timestamptz:=clock_timestamp();
  v_provenance jsonb;v_changes jsonb:='[]'::jsonb;v_patch jsonb;v_base_patch jsonb;v_base_input jsonb;
  v_checklist jsonb;v_attachments jsonb;v_attachment jsonb;v_file jsonb;v_mutation jsonb;
  v_target atum_private.company_board_events;v_change jsonb;v_field text;v_before jsonb;v_after jsonb;
  v_current jsonb;v_applied integer:=0;v_can_edit boolean;v_completion jsonb;
begin
  v_role:=atum_private.company_role_v13(p_actor,p_company);
  if p_input is null or jsonb_typeof(p_input)<>'object' or octet_length(p_input::text)>32768
    or p_input->>'schemaVersion'<>'1'
    or p_input->>'requestId'!~'^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or p_input->>'cardId'!~'^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or p_input->>'operation' not in ('create','patch','checklist','attachment','accept','archive','undo')
  then raise exception 'matrix_invalid'; end if;
  v_request:=(p_input->>'requestId')::uuid;v_operation:=p_input->>'operation';v_card:=(p_input->>'cardId')::uuid;
  select array_agg(k order by k) into v_keys from jsonb_object_keys(p_input) k;
  if v_operation='create' then
    if not (p_input ?& array['schemaVersion','requestId','operation','cardId','title'])
      or exists(select 1 from jsonb_object_keys(p_input) k
        where k not in ('schemaVersion','requestId','operation','cardId','title','description','projectId','priority','checklist'))
      or jsonb_typeof(p_input->'title')<>'string' or char_length(p_input->>'title') not between 1 and 160
      or p_input ? 'description' and p_input->'description'<>'null'::jsonb
        and (jsonb_typeof(p_input->'description')<>'string' or char_length(p_input->>'description') not between 1 and 2000)
      or p_input ? 'priority' and p_input->>'priority' not in ('low','normal','high','urgent')
    then raise exception 'matrix_invalid'; end if;
    if p_input ? 'checklist' then perform atum_private.company_board_checklist_from_draft_v11(p_input->'checklist'); end if;
  elsif v_operation='patch' then
    if v_keys<>array['cardId','expectedCardRevision','operation','patch','requestId','schemaVersion']
      or jsonb_typeof(p_input->'patch')<>'object' or (select count(*) from jsonb_object_keys(p_input->'patch'))=0
      or exists(select 1 from jsonb_object_keys(p_input->'patch') k where k not in
        ('title','description','owners','primaryOwner','participants','due','status','projectId','priority'))
      or p_input->'patch' ? 'priority' and p_input#>>'{patch,priority}' not in ('low','normal','high','urgent')
    then raise exception 'matrix_invalid'; end if;
  elsif v_operation='checklist' then
    if v_keys<>array['cardId','expectedCardRevision','mutation','operation','requestId','schemaVersion']
      or jsonb_typeof(p_input->'mutation')<>'object' then raise exception 'matrix_invalid'; end if;
  elsif v_operation='attachment' then
    if v_keys<>array['cardId','expectedCardRevision','mutation','operation','requestId','schemaVersion']
      or jsonb_typeof(p_input->'mutation')<>'object' then raise exception 'matrix_invalid'; end if;
  elsif v_operation='accept' then
    if v_keys<>array['cardId','expectedCardRevision','operation','requestId','schemaVersion','status']
      or p_input->>'status' not in ('to_do','in_progress','blocked') then raise exception 'matrix_invalid'; end if;
  elsif v_operation='archive' then
    if v_keys<>array['archived','cardId','expectedCardRevision','operation','requestId','schemaVersion']
      or jsonb_typeof(p_input->'archived')<>'boolean' then raise exception 'matrix_invalid'; end if;
  elsif v_operation='undo' and v_keys<>array['cardId','expectedCardRevision','operation','requestId','schemaVersion','targetEventId']
    then raise exception 'matrix_invalid';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('company-board-v11-request:'||p_actor::text||':'||v_request::text,351));
  select * into v_prior from atum_private.company_board_requests_v11 where actor=p_actor and request=v_request;
  if found then
    if (v_prior.company,v_prior.card,v_prior.operation,v_prior.input) is distinct from
      (p_company,v_card,v_operation,p_input) then raise exception 'matrix_request_conflict' using errcode='PT409'; end if;
    return jsonb_build_object('schemaVersion',1,'state','applied','duplicate',true,'eventId',v_prior.event,
      'card',atum_private.company_board_card_document_v11(p_actor,p_company,v_card));
  end if;
  if exists(select 1 from atum_private.company_board_requests where request=v_request)
    then raise exception 'matrix_request_conflict' using errcode='PT409'; end if;
  select * into b from atum_private.company_boards where company=p_company for update;
  if not found then raise exception 'matrix_denied'; end if;
  if v_operation<>'create' then
    if jsonb_typeof(p_input->'expectedCardRevision')<>'number' then raise exception 'matrix_invalid'; end if;
    v_expected:=(p_input->>'expectedCardRevision')::bigint;
    select * into c from atum_private.company_board_cards where company=p_company and id=v_card for update;
    if not found or not atum_private.company_board_card_visible(p_actor,c) then raise exception 'matrix_not_found'; end if;
    if c.revision<>v_expected then return atum_private.company_board_conflict_v11(p_actor,p_company,v_card,v_expected); end if;
    v_can_edit:=v_role in ('owner','admin') or c.created_actor=p_actor or exists(
      select 1 from atum_private.company_board_card_members where company=p_company and card=v_card
        and member=p_actor and relation='owner');
  end if;
  -- Delegate unchanged /1 mechanics to their frozen authority, using the same
  -- request id so activity continues to expose the caller's id.
  if v_operation='create' then
    v_base_input:=jsonb_build_object('schemaVersion',1,'requestId',v_request,'operation','create',
      'cardId',v_card,'title',p_input->>'title');
    if p_input ? 'projectId' then v_base_input:=v_base_input||jsonb_build_object('projectId',p_input->'projectId'); end if;
    perform atum.company_board_command(p_actor,p_company,v_base_input);
  elsif v_operation='patch' then
    v_patch:=p_input->'patch';v_base_patch:=v_patch-'priority';
    if v_base_patch<>'{}'::jsonb then
      v_base_input:=jsonb_build_object('schemaVersion',1,'requestId',v_request,'operation','patch',
        'cardId',v_card,'expectedCardRevision',v_expected,'patch',v_base_patch);
      perform atum.company_board_command(p_actor,p_company,v_base_input);
    end if;
  elsif v_operation in ('accept','archive') then
    perform atum.company_board_command(p_actor,p_company,p_input);
  end if;
  if v_operation in ('create','patch','accept','archive') then
    select * into c from atum_private.company_board_cards where company=p_company and id=v_card for update;
    select id into v_event_result from atum_private.company_board_events
      where company=p_company and card=v_card and request=v_request order by created_at desc,id desc limit 1;
  end if;
  v_now:=clock_timestamp();
  v_provenance:=atum_private.company_board_provenance(p_company,p_actor,'human',v_event,v_now);

  if v_operation='create' then
    if p_input ? 'description' and p_input->'description'<>'null'::jsonb then
      v_changes:=v_changes||jsonb_build_array(atum_private.company_board_event_change('description',null,
        jsonb_build_object('field','description','value',p_input->>'description'),v_provenance));
      c.description:=p_input->>'description';c.field_provenance:=jsonb_set(c.field_provenance,'{description}',v_provenance);
    end if;
    if p_input ? 'priority' then
      v_changes:=v_changes||jsonb_build_array(atum_private.company_board_event_change('priority',null,
        jsonb_build_object('field','priority','value',p_input->>'priority'),v_provenance));
      c.priority:=p_input->>'priority';c.extension_provenance:=jsonb_set(c.extension_provenance,'{priority}',v_provenance);
    end if;
    if p_input ? 'checklist' then
      v_checklist:=atum_private.company_board_checklist_from_draft_v11(p_input->'checklist');
      v_changes:=v_changes||jsonb_build_array(atum_private.company_board_event_change('checklist',
        jsonb_build_object('field','checklist','value','[]'::jsonb),
        jsonb_build_object('field','checklist','value',v_checklist),v_provenance));
      c.checklist:=v_checklist;c.extension_provenance:=jsonb_set(c.extension_provenance,'{checklist}',v_provenance);
    end if;
  elsif v_operation='patch' and p_input->'patch' ? 'priority' then
    if c.priority is distinct from p_input#>>'{patch,priority}' then
      v_changes:=jsonb_build_array(atum_private.company_board_event_change('priority',
        jsonb_build_object('field','priority','value',c.priority),
        jsonb_build_object('field','priority','value',p_input#>>'{patch,priority}'),v_provenance));
      c.priority:=p_input#>>'{patch,priority}';c.extension_provenance:=jsonb_set(c.extension_provenance,'{priority}',v_provenance);
    end if;
  elsif v_operation='checklist' then
    if not v_can_edit then raise exception 'matrix_denied'; end if;
    v_checklist:=atum_private.company_board_checklist_apply_v11(c.checklist,p_input->'mutation',
      atum_private.company_board_actor_json(p_company,p_actor,'human'),v_now);
    if v_checklist=c.checklist then raise exception 'matrix_conflict' using errcode='PT409'; end if;
    v_changes:=jsonb_build_array(atum_private.company_board_event_change('checklist',
      jsonb_build_object('field','checklist','value',c.checklist),
      jsonb_build_object('field','checklist','value',v_checklist),v_provenance));
    c.checklist:=v_checklist;c.extension_provenance:=jsonb_set(c.extension_provenance,'{checklist}',v_provenance);
  elsif v_operation='attachment' then
    if not v_can_edit then raise exception 'matrix_denied'; end if;
    v_mutation:=p_input->'mutation';
    if v_mutation->>'action'='add' then
      if (select array_agg(k order by k) from jsonb_object_keys(v_mutation) k)<>array['action','file']
        or not atum_private.company_board_file_ref_valid_v11(v_mutation->'file')
        or jsonb_array_length(c.attachments)>=20
        or exists(select 1 from jsonb_array_elements(c.attachments) item where
          item#>>'{file,v}'=v_mutation#>>'{file,v}' and item#>>'{file,file_id}'=v_mutation#>>'{file,file_id}'
          and item#>>'{file,revision}'=v_mutation#>>'{file,revision}')
        or not atum_private.company_board_file_current_v11(p_actor,c,v_mutation->'file')
      then raise exception 'matrix_invalid'; end if;
      v_attachment:=jsonb_build_object('attachmentId',gen_random_uuid(),'file',v_mutation->'file',
        'addedBy',atum_private.company_board_actor_json(p_company,p_actor,'human'),
        'addedAt',to_char(v_now at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'));
      v_attachments:=c.attachments||v_attachment;
    elsif v_mutation->>'action'='remove' then
      if (select array_agg(k order by k) from jsonb_object_keys(v_mutation) k)<>array['action','attachmentId']
        or v_mutation->>'attachmentId'!~'^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
        or not exists(select 1 from jsonb_array_elements(c.attachments) item
          where item->>'attachmentId'=v_mutation->>'attachmentId') then raise exception 'matrix_not_found'; end if;
      select coalesce(jsonb_agg(item),'[]'::jsonb) into v_attachments from jsonb_array_elements(c.attachments) item
        where item->>'attachmentId'<>v_mutation->>'attachmentId';
    else raise exception 'matrix_invalid'; end if;
    v_changes:=jsonb_build_array(atum_private.company_board_event_change('attachments',
      jsonb_build_object('field','attachments','value',c.attachments),
      jsonb_build_object('field','attachments','value',v_attachments),v_provenance));
    c.attachments:=v_attachments;c.extension_provenance:=jsonb_set(c.extension_provenance,'{attachments}',v_provenance);
  elsif v_operation='undo' then
    if p_input->>'targetEventId'!~'^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$' then raise exception 'matrix_invalid'; end if;
    select * into v_target from atum_private.company_board_events
      where id=(p_input->>'targetEventId')::uuid and company=p_company and card=v_card for share;
    if not found or v_target.operation in ('create','undo','remind')
      or not (v_role in ('owner','admin') or v_target.origin='human' and v_target.actor=p_actor)
      then raise exception 'matrix_denied'; end if;
    if exists(select 1 from atum_private.company_board_events e
      where e.company=p_company and e.card=v_card and e.operation='undo' and e.compensates=v_target.id)
      then return atum_private.company_board_conflict_v11(p_actor,p_company,v_card,v_target.card_revision); end if;
    for v_change in select value from jsonb_array_elements(v_target.changes) loop
      v_field:=v_change->>'field';v_before:=v_change->'before';v_after:=v_change->'after';
      v_current:=atum_private.company_board_current_field_v11(c,v_field);
      if v_current is not distinct from v_after then
        if v_field='title' and v_before is not null then c.title:=v_before->>'value';c.field_provenance:=jsonb_set(c.field_provenance,'{title}',v_provenance);
        elsif v_field='description' and v_before is not null then c.description:=v_before->>'value';c.field_provenance:=jsonb_set(c.field_provenance,'{description}',v_provenance);
        elsif v_field='due' and v_before is not null then c.due:=v_before->'value';c.due_at:=atum_private.company_board_due_at(c.due);
          c.due_revision:=c.due_revision+1;c.field_provenance:=jsonb_set(c.field_provenance,'{due}',v_provenance);
        elsif v_field='status' and v_before is not null and v_before->>'value'<>'done' then c.status:=v_before->>'value';c.field_provenance:=jsonb_set(c.field_provenance,'{status}',v_provenance);
        elsif v_field='project_tag' and v_before is not null then c.project:=(v_before->>'value')::uuid;
          c.field_provenance:=jsonb_set(c.field_provenance,'{projectTag}',case when v_before->'value'='null'::jsonb then 'null'::jsonb else v_provenance end);
        elsif v_field='archived' and v_before is not null then c.archived:=(v_before->>'value')::boolean;
        elsif v_field='priority' and v_before is not null then c.priority:=v_before->>'value';c.extension_provenance:=jsonb_set(c.extension_provenance,'{priority}',v_provenance);
        elsif v_field='checklist' and v_before is not null then c.checklist:=v_before->'value';c.extension_provenance:=jsonb_set(c.extension_provenance,'{checklist}',v_provenance);
        elsif v_field='attachments' and v_before is not null
          and atum_private.company_board_attachments_current_v11(p_actor,c,v_before->'value') then
          c.attachments:=v_before->'value';c.extension_provenance:=jsonb_set(c.extension_provenance,'{attachments}',v_provenance);
        elsif v_field='owners' and v_before is not null and not exists(
          select 1 from jsonb_array_elements_text(v_before->'owners') ref
          where atum_private.company_board_member_from_ref(p_company,ref) is null
            or c.publication_channel is not null and not atum_private.company_channel_audience(
              atum_private.company_board_member_from_ref(p_company,ref),p_company,c.publication_channel))
          and not exists(select 1 from jsonb_array_elements_text(v_before->'participants') ref
          where atum_private.company_board_member_from_ref(p_company,ref) is null
            or c.publication_channel is not null and not atum_private.company_channel_audience(
              atum_private.company_board_member_from_ref(p_company,ref),p_company,c.publication_channel)) then
          delete from atum_private.company_board_card_members where company=p_company and card=v_card;
          insert into atum_private.company_board_card_members(company,card,member,relation,primary_owner)
            select p_company,v_card,atum_private.company_board_member_from_ref(p_company,ref),'owner',
              v_before->'primaryOwner'<>'null'::jsonb and ref=v_before->>'primaryOwner'
            from jsonb_array_elements_text(v_before->'owners') ref;
          insert into atum_private.company_board_card_members(company,card,member,relation)
            select p_company,v_card,atum_private.company_board_member_from_ref(p_company,ref),'participant'
            from jsonb_array_elements_text(v_before->'participants') ref;
          c.field_provenance:=jsonb_set(c.field_provenance,'{owners}',v_provenance);
        else continue; end if;
        v_changes:=v_changes||jsonb_build_array(atum_private.company_board_event_change(
          v_field,v_after,v_before,v_provenance));v_applied:=v_applied+1;
      end if;
    end loop;
    if v_applied=0 then
      if v_target.card_revision=c.revision then raise exception 'matrix_conflict' using errcode='PT409'; end if;
      return atum_private.company_board_conflict_v11(p_actor,p_company,v_card,v_target.card_revision);
    end if;
  end if;

  if jsonb_array_length(v_changes)>0 then
    update atum_private.company_board_cards set title=c.title,description=c.description,status=c.status,
      due=c.due,due_at=c.due_at,due_revision=c.due_revision,project=c.project,archived=c.archived,
      priority=c.priority,checklist=c.checklist,attachments=c.attachments,
      field_provenance=c.field_provenance,extension_provenance=c.extension_provenance,
      revision=revision+1,updated_actor=p_actor,updated_at=v_now
      where company=p_company and id=v_card returning * into c;
    update atum_private.company_boards set revision=revision+1,updated_at=v_now
      where company=p_company returning * into b;
    insert into atum_private.company_board_events(id,company,board,card,card_revision,request,operation,
      origin,actor,changes,compensates,completion_authority,created_at)
    values(v_event,p_company,b.id,v_card,c.revision,v_request,
      case when v_operation='create' then 'patch' else v_operation end,'human',p_actor,v_changes,
      case when v_operation='undo' then v_target.id end,v_completion,v_now);
    v_event_result:=v_event;
  elsif v_event_result is null then
    raise exception 'matrix_conflict' using errcode='PT409';
  end if;
  insert into atum_private.company_board_requests_v11(actor,request,company,card,operation,input,event)
    values(p_actor,v_request,p_company,v_card,v_operation,p_input,v_event_result);
  return jsonb_build_object('schemaVersion',1,'state','applied','duplicate',false,'eventId',v_event_result,
    'card',atum_private.company_board_card_document_v11(p_actor,p_company,v_card));
exception when invalid_text_representation or numeric_value_out_of_range then raise exception 'matrix_invalid';
end $$;


create function atum.company_board_search_v11(p_actor uuid,p_company uuid,p_input jsonb) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare b atum_private.company_boards;v_results jsonb;v_cursor uuid;v_project uuid;v_owner text;
  v_due text;v_archived boolean;v_priority text;v_limit integer;v_query text;v_tsquery tsquery;
  v_next text;v_count integer;
begin
  perform atum_private.company_role_v13(p_actor,p_company);
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or (select array_agg(k order by k) from jsonb_object_keys(p_input) k) is distinct from
      array['cursor','due','fields','includeArchived','limit','ownerMemberRef','priority','projectId','query','schemaVersion']
    or p_input->>'schemaVersion'<>'1' or jsonb_typeof(p_input->'query')<>'string'
    or char_length(p_input->>'query') not between 1 and 160
    or p_input->'fields'<>jsonb_build_array('title','description','checklist_text')
    or p_input->>'due' not in ('all','due_soon','overdue','no_due')
    or jsonb_typeof(p_input->'includeArchived')<>'boolean' or jsonb_typeof(p_input->'limit')<>'number'
    or (p_input->>'limit')::integer not between 1 and 50
    or p_input->'priority'<>'null'::jsonb and p_input->>'priority' not in ('low','normal','high','urgent')
  then raise exception 'matrix_invalid'; end if;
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
  if p_input->'priority'<>'null'::jsonb then v_priority:=p_input->>'priority'; end if;
  v_due:=p_input->>'due';v_archived:=(p_input->>'includeArchived')::boolean;
  v_limit:=(p_input->>'limit')::integer;v_query:=p_input->>'query';v_tsquery:=plainto_tsquery('simple'::regconfig,v_query);
  select coalesce(jsonb_agg(q.document order by q.id) filter(where q.position<=v_limit),'[]'::jsonb),count(*),
    translate(rtrim(encode(convert_to(max(q.id::text) filter(where q.position=v_limit),'UTF8'),'base64'),'='),'+/','-_')
    into v_results,v_count,v_next from (
      select visible.id,jsonb_build_object('cardId',visible.id,'displayKey',visible.display_key,
        'revision',visible.revision,'title',visible.title,'description',visible.description,
        'status',visible.status,'priority',visible.priority,
        'checklistProgress',jsonb_build_object('done',(select count(*) from jsonb_array_elements(visible.checklist) item
          where (item->>'done')::boolean),'total',jsonb_array_length(visible.checklist)),
        'owners',doc->'owners','primaryOwner',doc->'primaryOwner','due',visible.due,'archived',visible.archived,
        'matchedFields',(select jsonb_agg(field order by ordinal) from (values
          ('title',1,to_tsvector('simple'::regconfig,visible.title)@@v_tsquery),
          ('description',2,to_tsvector('simple'::regconfig,coalesce(visible.description,''))@@v_tsquery),
          ('checklist_text',3,to_tsvector('simple'::regconfig,
            atum_private.company_board_checklist_text_v11(visible.checklist))@@v_tsquery)
        ) match(field,ordinal,matched) where matched)) document,
        row_number() over(order by visible.id) position
      from (
        select c.* from atum_private.company_board_cards c
        where c.company=p_company and atum_private.company_board_card_visible(p_actor,c)
          and c.search_document@@v_tsquery and (v_cursor is null or c.id>v_cursor)
          and (v_archived or not c.archived) and (v_project is null or c.project=v_project)
          and (v_priority is null or c.priority=v_priority)
          and (v_owner is null or exists(select 1 from atum_private.company_board_card_members cm
            join atum_private.company_member_refs mr on mr.company=cm.company and mr.member=cm.member
            where cm.company=c.company and cm.card=c.id and cm.relation='owner' and mr.member_ref=v_owner))
          and (v_due='all' or v_due='no_due' and c.due_at is null
            or v_due='overdue' and c.due_at<clock_timestamp() and c.status not in ('suggested','done')
            or v_due='due_soon' and c.due_at between clock_timestamp() and clock_timestamp()+interval '7 days'
              and c.status not in ('suggested','done'))
        order by c.id limit v_limit+1
      ) visible
      cross join lateral (select atum_private.company_board_card_document_v11(p_actor,p_company,visible.id) doc) card_doc
    ) q;
  select * into b from atum_private.company_boards where company=p_company;
  return jsonb_build_object('schemaVersion',1,'board',jsonb_build_object('schemaVersion',1,
    'companyId',p_company,'boardId',b.id,'revision',b.revision,
    'columns',jsonb_build_array('suggested','to_do','in_progress','blocked','done')),
    'results',v_results,'nextCursor',case when v_count>v_limit then v_next else null end);
exception when invalid_text_representation or numeric_value_out_of_range then raise exception 'matrix_invalid';
end $$;

revoke all on function
  atum_private.company_board_actor_valid_v11(jsonb),
  atum_private.company_board_file_ref_valid_v11(jsonb),
  atum_private.company_board_checklist_valid_v11(jsonb),
  atum_private.company_board_attachments_valid_v11(jsonb),
  atum_private.company_board_checklist_text_v11(jsonb),
  atum_private.company_board_extension_provenance_valid_v11(jsonb),
  atum_private.company_board_search_sync_v11(),
  atum_private.company_board_card_document_v11(uuid,uuid,uuid),
  atum_private.company_board_checklist_from_draft_v11(jsonb),
  atum_private.company_board_checklist_apply_v11(jsonb,jsonb,jsonb,timestamptz),
  atum_private.company_board_file_current_v11(uuid,atum_private.company_board_cards,jsonb),
  atum_private.company_board_attachments_current_v11(uuid,atum_private.company_board_cards,jsonb),
  atum_private.company_board_current_field_v11(atum_private.company_board_cards,text),
  atum_private.company_board_conflict_v11(uuid,uuid,uuid,bigint),
  atum_private.company_board_undo_availability_v11(uuid,atum_private.company_board_cards,atum_private.company_board_events),
  atum_private.company_board_activity_event_document_v11(uuid,atum_private.company_board_cards,atum_private.company_board_events),
  atum_private.company_board_event_sources_v11(atum_private.company_board_events),
  atum_private.company_board_notification_add_v11(atum_private.company_board_events,atum_private.company_board_cards,uuid,text,jsonb,jsonb),
  atum_private.company_board_notifications_enqueue_v11(),
  atum_private.company_board_notification_current_v11(atum_private.company_board_notification_occurrences),
  atum_private.company_board_notification_claim_token_v11(uuid,bigint,uuid)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function
  atum.company_board_card_read_v11(uuid,uuid,uuid),
  atum.company_board_list_v11(uuid,uuid,jsonb),
  atum.company_board_search_v11(uuid,uuid,jsonb),
  atum.company_board_command_v11(uuid,uuid,jsonb),
  atum.company_board_evidence_v11(uuid,text,jsonb,jsonb),
  atum.company_board_activity_v11(uuid,uuid,jsonb),
  atum.company_board_notifications_v11(uuid,text,uuid),
  atum.company_board_notification_commit_v11(uuid,text,jsonb)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function
  atum.company_board_card_read_v11(uuid,uuid,uuid),
  atum.company_board_list_v11(uuid,uuid,jsonb),
  atum.company_board_search_v11(uuid,uuid,jsonb),
  atum.company_board_command_v11(uuid,uuid,jsonb),
  atum.company_board_evidence_v11(uuid,text,jsonb,jsonb),
  atum.company_board_activity_v11(uuid,uuid,jsonb),
  atum.company_board_notifications_v11(uuid,text,uuid),
  atum.company_board_notification_commit_v11(uuid,text,jsonb)
  to service_role;

commit;
