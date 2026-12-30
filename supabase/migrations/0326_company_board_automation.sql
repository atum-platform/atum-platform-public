-- 0326: deterministic board evidence intake and due/overdue reminders.
-- Template reminders make no model call. Company AI identity is consumed when
-- 0321 is assembled; this migration remains replayable before that lane lands.
begin;
set local lock_timeout='10s';

do $guard$ begin
  if to_regclass('atum_private.company_board_channel_checkpoints') is not null
    or to_regprocedure('atum.company_board_evidence(uuid,text,jsonb,jsonb)') is not null
  then raise exception '0326 apply refused: already applied or partial 0326 state'; end if;
  if to_regclass('atum_private.company_board_cards') is null
    or to_regclass('atum_private.company_project_summary_sets_v4') is null
  then raise exception '0326 refused: apply 0324 and 0325 first'; end if;
end $guard$;

create table atum_private.company_board_channel_checkpoints(
  company uuid not null,
  channel uuid not null,
  activation_cursor text not null check(length(activation_cursor) between 1 and 512
    and activation_cursor~'^[A-Za-z0-9_-]+$'),
  observed_stream_position bigint not null default 0 check(observed_stream_position between 0 and 9007199254740991),
  facts_stream_position bigint not null default 0 check(facts_stream_position between 0 and 9007199254740991),
  last_event text check(last_event is null or char_length(last_event) between 2 and 512 and last_event~'^\$[!-~]+$'),
  updated_at timestamptz not null default clock_timestamp(),
  primary key(company,channel),
  foreign key(company,channel) references atum_private.company_channels(company,id) on delete cascade,
  check(facts_stream_position>=observed_stream_position)
);

create table atum_private.company_board_evidence_requests(
  controller uuid not null references atum_private.cloud_controllers(id),
  request uuid not null,
  company uuid not null,
  channel uuid not null,
  source_event text not null check(char_length(source_event) between 2 and 512 and source_event~'^\$[!-~]+$'),
  action_digest text not null check(action_digest~'^[a-f0-9]{64}$'),
  input jsonb not null,
  verified_digest text not null check(verified_digest~'^[a-f0-9]{64}$'),
  state text not null check(state in ('applied','suggested','ignored','invalidated')),
  card uuid,
  created_at timestamptz not null default clock_timestamp(),
  primary key(controller,request),
  unique(company,channel,source_event,action_digest),
  foreign key(company,channel) references atum_private.company_channels(company,id),
  foreign key(company,card) references atum_private.company_board_cards(company,id)
);

create table atum_private.company_board_reminder_occurrences(
  id uuid primary key default gen_random_uuid(),
  company uuid not null,
  board uuid not null,
  card uuid not null,
  card_revision bigint not null check(card_revision between 1 and 9007199254740991),
  due_revision bigint not null check(due_revision between 1 and 9007199254740991),
  kind text not null check(kind in ('due','overdue')),
  occurrence_at timestamptz not null,
  target_kind text not null check(target_kind in ('source_thread','board_attention')),
  target_channel uuid,
  target_thread text,
  recipients jsonb not null check(jsonb_typeof(recipients)='array' and jsonb_array_length(recipients) between 1 and 100),
  state text not null default 'pending' check(state in ('pending','published','suppressed')),
  published_event text check(published_event is null or char_length(published_event) between 2 and 512
    and published_event~'^\$[!-~]+$'),
  delivery_day date,
  created_at timestamptz not null default clock_timestamp(),
  committed_at timestamptz,
  unique(company,card,due_revision,kind),
  foreign key(company,board) references atum_private.company_boards(company,id),
  foreign key(company,card) references atum_private.company_board_cards(company,id),
  foreign key(company,target_channel) references atum_private.company_channels(company,id),
  check((target_kind='source_thread')=(target_channel is not null and target_thread is not null)),
  check((state='published')=(published_event is not null)),
  check((state='pending')=(committed_at is null))
);
create unique index company_board_reminder_thread_day_idx
  on atum_private.company_board_reminder_occurrences(company,target_channel,target_thread,delivery_day)
  where state='published' and target_kind='source_thread';
create index company_board_reminder_due_idx
  on atum_private.company_board_reminder_occurrences(occurrence_at,id) where state='pending';

alter table atum_private.company_board_channel_checkpoints enable row level security;
alter table atum_private.company_board_evidence_requests enable row level security;
alter table atum_private.company_board_reminder_occurrences enable row level security;
revoke all on atum_private.company_board_channel_checkpoints,
  atum_private.company_board_evidence_requests,atum_private.company_board_reminder_occurrences
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

create function atum_private.company_board_checkpoint_ensure() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  insert into atum_private.company_board_channel_checkpoints(company,channel,activation_cursor)
    values(new.company,new.id,'board_'||replace(new.id::text,'-','')) on conflict(company,channel) do nothing;
  return new;
end $$;
create trigger company_board_checkpoint_channel_insert
after insert on atum_private.company_channels for each row
execute function atum_private.company_board_checkpoint_ensure();
insert into atum_private.company_board_channel_checkpoints(company,channel,activation_cursor)
select company,id,'board_'||replace(id::text,'-','') from atum_private.company_channels
on conflict(company,channel) do nothing;

create function atum_private.company_board_ai_binding(p_company uuid)
returns jsonb language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare v_result jsonb;
begin
  if to_regclass('atum_private.company_ai_agents') is null
    or to_regclass('atum_private.company_ai_identity_jobs') is null then return null; end if;
  execute 'select jsonb_build_object(''agent'',a.agent,''executor'',a.executor,
      ''assignmentEpoch'',a.assignment_epoch,''enabled'',a.enabled,''state'',a.state,
      ''controller'',j.controller) from atum_private.company_ai_agents a
      join atum_private.company_ai_identity_jobs j on j.company=a.company
      where a.company=$1 and j.controller is not null'
    into v_result using p_company;
  return v_result;
end $$;

create function atum_private.company_board_reminder_recipients_current(
  p_company uuid,p_card uuid,p_recipients jsonb
) returns boolean language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select jsonb_typeof(p_recipients)='array' and jsonb_array_length(p_recipients)>0
    and not exists(select 1 from jsonb_array_elements_text(p_recipients) ref
      where not exists(select 1 from atum_private.company_member_refs mr
        join atum_private.company_memberships m
          on m.company=mr.company and m.member=mr.member and m.state='active'
        join atum.principals h on h.id=m.member and h.kind='human' and h.state='active'
        join atum_private.company_board_cards c on c.company=mr.company and c.id=p_card
        where mr.company=p_company and mr.member_ref=ref
          and (c.publication_channel is null
            or atum_private.company_channel_audience(mr.member,p_company,c.publication_channel))))
$$;

create function atum_private.company_board_work_item_current(
  p_controller uuid,p_company uuid,p_channel uuid
) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare cp atum_private.company_board_channel_checkpoints;w atum_private.company_workspaces;
  ch atum_private.company_channels;m atum_private.company_channel_manager;v_room text;v_ai jsonb;
begin
  select * into m from atum_private.company_channel_manager where singleton and controller=p_controller
    and assignment_state='active' and trust='active' and session_state='active'
    and session_expires>clock_timestamp();
  select * into w from atum_private.company_workspaces where principal=p_company and retired_at is null;
  select * into ch from atum_private.company_channels where company=p_company and id=p_channel and state='active';
  select * into cp from atum_private.company_board_channel_checkpoints where company=p_company and channel=p_channel;
  v_room:=atum_private.company_project_reader_ready_room(p_company,p_channel);
  v_ai:=atum_private.company_board_ai_binding(p_company);
  if m.singleton is null or w.principal is null or ch.id is null or cp.channel is null or v_room is null
    or v_ai is null or v_ai->>'controller'<>p_controller::text
    or not (v_ai->>'enabled')::boolean or v_ai->>'state'<>'ready'
    or cp.facts_stream_position<cp.observed_stream_position then return null; end if;
  return jsonb_build_object('companyId',p_company,'channelId',p_channel,'roomId',v_room,
    'assignmentEpoch',(v_ai->>'assignmentEpoch')::bigint,'authorityGeneration',w.generation,
    'channelGeneration',ch.generation,'activationCursor',cp.activation_cursor,
    'observedStreamPosition',cp.observed_stream_position,'factsStreamPosition',cp.facts_stream_position,
    'validUntil',to_char((clock_timestamp()+interval '5 minutes') at time zone 'UTC',
      'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'));
end $$;

create function atum.company_board_work(
  p_controller uuid,p_credential_digest text,p_after_company uuid default null,p_after_channel uuid default null
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_items jsonb;v_count integer;v_next text;
begin
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest)
    or (p_after_company is null)<>(p_after_channel is null) then raise exception 'matrix_denied'; end if;
  with candidates as (
    select cp.company,cp.channel,atum_private.company_board_work_item_current(
      p_controller,cp.company,cp.channel) value
    from atum_private.company_board_channel_checkpoints cp
    where p_after_company is null or (cp.company,cp.channel)>(p_after_company,p_after_channel)
    order by cp.company,cp.channel limit 101
  ), numbered as (select *,row_number() over(order by company,channel) position
    from candidates where value is not null)
  select coalesce(jsonb_agg(value order by company,channel) filter(where position<=100),'[]'::jsonb),count(*),
    translate(rtrim(encode(convert_to(max((company::text||','||channel::text)) filter(where position=100),'UTF8'),'base64'),'='),'+/','-_')
    into v_items,v_count,v_next from numbered;
  return jsonb_build_object('schemaVersion',1,'items',v_items,
    'nextCursor',case when v_count>100 then v_next else null end);
end $$;

create function atum_private.company_board_verified_event_valid(
  p_input jsonb,p_verified jsonb
) returns boolean language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
begin
  return jsonb_typeof(p_verified)='object'
    and (select array_agg(k order by k) from jsonb_object_keys(p_verified) k)=array[
      'acceptanceKind','admissionGeneration','agentPrincipal','at','authorityGeneration','channelGeneration',
      'channelId','companyId','eventId','factsStreamPosition','memberPrincipal','memberRef',
      'observedStreamPosition','revisionEventId','scopeDigest','threadRootEventId']
    and p_verified->>'companyId'=p_input->>'companyId'
    and p_verified->>'channelId'=p_input->>'channelId'
    and p_verified->>'eventId'=p_input->>'eventId'
    and p_verified->>'acceptanceKind' in ('explicit_self','structured_action','owner_admin_assignment',
      'peer_request','ambiguous','status_update','completion','redacted')
    and p_verified->>'scopeDigest'~'^[a-f0-9]{64}$'
    and p_verified->>'eventId'~'^\$[!-~]+' and p_verified->>'threadRootEventId'~'^\$[!-~]+'
    and p_verified->>'memberRef'~'^[A-Za-z0-9_-]{43}$'
    and p_verified->>'agentPrincipal'~'^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    and (p_verified->'revisionEventId'='null'::jsonb or p_verified->>'revisionEventId'~'^\$[!-~]+')
    and (p_verified->>'factsStreamPosition')::bigint>=(p_verified->>'observedStreamPosition')::bigint;
exception when others then return false;
end $$;

create function atum.company_board_evidence(
  p_controller uuid,p_credential_digest text,p_input jsonb,p_verified_event jsonb
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_request uuid;v_company uuid;v_channel uuid;v_card uuid;v_agent uuid;v_member uuid;
  v_prior atum_private.company_board_evidence_requests;c atum_private.company_board_cards;
  b atum_private.company_boards;v_role text;v_status text;v_state text;v_now timestamptz:=clock_timestamp();
  v_event uuid:=gen_random_uuid();v_citation jsonb;v_provenance jsonb;v_changes jsonb;
  v_digest text;v_acceptance text;v_proposal jsonb;v_owner uuid;v_completion jsonb;
begin
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest)
    or p_input is null or jsonb_typeof(p_input)<>'object' or p_input->>'schemaVersion'<>'1'
    or p_input->>'operation'<>'propose' or not atum_private.company_board_verified_event_valid(p_input,p_verified_event)
    then raise exception 'matrix_denied'; end if;
  v_request:=(p_input->>'requestId')::uuid;v_company:=(p_input->>'companyId')::uuid;
  v_channel:=(p_input->>'channelId')::uuid;v_member:=(p_verified_event->>'memberPrincipal')::uuid;
  v_agent:=(p_verified_event->>'agentPrincipal')::uuid;v_acceptance:=p_verified_event->>'acceptanceKind';
  if atum_private.company_board_ai_binding(v_company)#>>'{agent}' is distinct from v_agent::text
    or atum_private.company_board_ai_binding(v_company)#>>'{controller}' is distinct from p_controller::text
    or not atum_private.company_channel_audience(v_member,v_company,v_channel)
    or atum_private.company_member_ref(v_company,v_member)<>p_verified_event->>'memberRef'
    or (select generation from atum_private.company_workspaces where principal=v_company)
      <>(p_verified_event->>'authorityGeneration')::bigint
    or (select generation from atum_private.company_channels where company=v_company and id=v_channel)
      <>(p_verified_event->>'channelGeneration')::bigint then raise exception 'matrix_denied'; end if;
  v_digest:=encode(extensions.digest(convert_to(p_verified_event::text,'UTF8'),'sha256'),'hex');
  perform pg_advisory_xact_lock(hashtextextended('company-board-evidence:'||p_controller::text||':'||v_request::text,326));
  select * into v_prior from atum_private.company_board_evidence_requests
    where controller=p_controller and request=v_request;
  if found then
    if v_prior.input<>p_input or v_prior.verified_digest<>v_digest then
      raise exception 'matrix_request_conflict' using errcode='PT409'; end if;
    return jsonb_build_object('schemaVersion',1,'state','duplicate','card',case when v_prior.card is null then null
        else atum_private.company_board_card_document(v_member,v_company,v_prior.card) end);
  end if;
  update atum_private.company_board_channel_checkpoints set
    observed_stream_position=(p_verified_event->>'observedStreamPosition')::bigint,
    facts_stream_position=(p_verified_event->>'factsStreamPosition')::bigint,
    last_event=p_verified_event->>'eventId',updated_at=v_now
    where company=v_company and channel=v_channel;
  if v_acceptance='redacted' then
    update atum_private.company_board_evidence set valid=false,invalidated_at=v_now
      where company=v_company and source_channel=v_channel and source_event=p_input->>'eventId' and valid;
    update atum_private.company_board_cards card set source_valid=false,revision=revision+1,
      updated_actor=v_agent,updated_at=v_now where company=v_company and exists(select 1
        from atum_private.company_board_evidence e where e.company=card.company and e.card=card.id
          and e.source_channel=v_channel and e.source_event=p_input->>'eventId');
    insert into atum_private.company_board_suppressions(company,channel,source_event,action_digest,card,reason)
      select v_company,v_channel,p_input->>'eventId',p_input->>'actionDigest',e.card,'redacted'
      from atum_private.company_board_evidence e where e.company=v_company and e.source_channel=v_channel
        and e.source_event=p_input->>'eventId'
      on conflict(company,channel,source_event,action_digest) where channel is not null
        and source_event is not null and action_digest is not null do nothing;
    insert into atum_private.company_board_evidence_requests(controller,request,company,channel,source_event,
      action_digest,input,verified_digest,state,card)
    values(p_controller,v_request,v_company,v_channel,p_input->>'eventId',p_input->>'actionDigest',
      p_input,v_digest,'invalidated',null);
    return jsonb_build_object('schemaVersion',1,'state','ignored','card',null);
  end if;
  if exists(select 1 from atum_private.company_board_suppressions where company=v_company
      and channel=v_channel and source_event=p_input->>'eventId' and action_digest=p_input->>'actionDigest') then
    return jsonb_build_object('schemaVersion',1,'state','ignored','card',null);
  end if;
  select * into v_prior from atum_private.company_board_evidence_requests
    where company=v_company and channel=v_channel and source_event=p_input->>'eventId'
      and action_digest=p_input->>'actionDigest';
  if found then
    return jsonb_build_object('schemaVersion',1,'state','duplicate','card',case when v_prior.card is null then null
      else atum_private.company_board_card_document(v_member,v_company,v_prior.card) end);
  end if;
  v_role:=atum_private.company_role_v13(v_member,v_company);v_proposal:=p_input->'proposal';
  v_status:=coalesce(v_proposal->>'status','suggested');
  if p_input->'cardId'='null'::jsonb and v_status='done' then v_status:='suggested'; end if;
  if v_acceptance in ('peer_request','ambiguous') then v_status:='suggested';
  elsif v_acceptance='owner_admin_assignment' and v_role not in ('owner','admin') then v_status:='suggested';
  elsif v_status='done' and v_acceptance<>'completion' then v_status:='suggested'; end if;
  v_citation:=jsonb_strip_nulls(jsonb_build_object('kind','channel','sourceId',gen_random_uuid(),
    'channelId',v_channel,'eventId',p_verified_event->>'eventId',
    'revisionEventId',case when p_verified_event->'revisionEventId'='null'::jsonb then null
      else p_verified_event->>'revisionEventId' end,'at',p_verified_event->>'at'));
  v_provenance:=jsonb_build_object('origin','cos','actor',jsonb_build_object('kind','cos','agentPrincipal',v_agent),
    'at',to_char(v_now at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
    'references',jsonb_build_array(v_citation));
  select * into b from atum_private.company_boards where company=v_company for update;
  if p_input->'cardId'='null'::jsonb then
    if not (v_proposal ? 'title') then
      insert into atum_private.company_board_evidence_requests(controller,request,company,channel,source_event,
        action_digest,input,verified_digest,state,card)
      values(p_controller,v_request,v_company,v_channel,p_input->>'eventId',p_input->>'actionDigest',
        p_input,v_digest,'ignored',null);
      return jsonb_build_object('schemaVersion',1,'state','ignored','card',null);
    end if;
    v_card:=gen_random_uuid();
    if v_acceptance='explicit_self' and not (v_proposal ? 'owners') then
      v_proposal:=v_proposal||jsonb_build_object('owners',jsonb_build_array(p_verified_event->>'memberRef'),
        'primaryOwner',p_verified_event->>'memberRef');
    end if;
    if v_proposal ? 'primaryOwner' and v_proposal->'primaryOwner'<>'null'::jsonb then
      v_owner:=atum_private.company_board_member_from_ref(v_company,v_proposal->>'primaryOwner');
      if v_owner is null or not atum_private.company_channel_audience(v_owner,v_company,v_channel)
        then v_status:='suggested';v_owner:=null; end if;
    end if;
    if v_proposal ? 'projectId' and v_proposal->'projectId'<>'null'::jsonb
      and not atum_private.company_project_channel_publishable(v_company,
        (v_proposal->>'projectId')::uuid,v_channel) then v_proposal:=v_proposal-'projectId'; end if;
    v_changes:=jsonb_build_array(
      atum_private.company_board_event_change('title',null,jsonb_build_object('field','title','value',v_proposal->>'title'),v_provenance),
      atum_private.company_board_event_change('status',null,jsonb_build_object('field','status','value',v_status),v_provenance));
    insert into atum_private.company_board_cards(company,board,id,display_key,title,status,due,due_at,due_revision,
      project,publication_kind,publication_channel,publication_admission_generation,publication_scope_digest,
      conversation_thread,field_provenance,origin,created_actor,initiating_member,updated_actor)
    values(v_company,b.id,v_card,'tsk_'||substr(replace(v_card::text,'-',''),1,12),v_proposal->>'title',v_status,
      v_proposal->'due',atum_private.company_board_due_at(v_proposal->'due'),
      case when v_proposal ? 'due' then 1 else 0 end,
      case when v_proposal ? 'projectId' then (v_proposal->>'projectId')::uuid end,
      'channel',v_channel,(p_verified_event->>'admissionGeneration')::bigint,
      p_verified_event->>'scopeDigest',p_verified_event->>'threadRootEventId',
      jsonb_build_object('title',v_provenance,'description',null,'owners',v_provenance,'due',v_provenance,
        'status',v_provenance,'projectTag',case when v_proposal ? 'projectId' then v_provenance else null end),
      'cos',v_agent,v_member,v_agent) returning * into c;
    if v_owner is not null then
      insert into atum_private.company_board_card_members(company,card,member,relation,primary_owner)
        values(v_company,v_card,v_owner,'owner',true);
    end if;
    insert into atum_private.company_board_evidence(company,card,ordinal,citation,source_channel,source_event,revision_event)
      values(v_company,v_card,1,v_citation,v_channel,p_verified_event->>'eventId',
        case when p_verified_event->'revisionEventId'='null'::jsonb then null else p_verified_event->>'revisionEventId' end);
  else
    v_card:=(p_input->>'cardId')::uuid;
    select * into c from atum_private.company_board_cards where company=v_company and id=v_card for update;
    if not found or c.publication_kind<>'channel' or c.publication_channel<>v_channel
      or c.revision is distinct from (p_input->>'expectedCardRevision')::bigint then raise exception 'matrix_denied'; end if;
    if v_status='done' then
      if v_acceptance<>'completion' or not (v_role in ('owner','admin') or exists(select 1
        from atum_private.company_board_card_members where company=v_company and card=v_card
          and member=v_member and relation='owner')) then v_status:=c.status;v_state:='suggested';
      else v_completion:=jsonb_build_object('kind',case when v_role in ('owner','admin') then 'owner_admin' else 'assignee' end,
        'memberRef',p_verified_event->>'memberRef','signal',jsonb_build_object('kind','matrix_event',
          'memberRef',p_verified_event->>'memberRef','citation',v_citation)); end if;
    end if;
    v_changes:=jsonb_build_array(atum_private.company_board_event_change('status',
      jsonb_build_object('field','status','value',c.status),jsonb_build_object('field','status','value',v_status),v_provenance));
    update atum_private.company_board_cards set status=v_status,revision=revision+1,
      field_provenance=jsonb_set(field_provenance,'{status}',v_provenance),updated_actor=v_agent,updated_at=v_now
      where company=v_company and id=v_card returning * into c;
    insert into atum_private.company_board_evidence(company,card,ordinal,citation,source_channel,source_event,revision_event)
      values(v_company,v_card,coalesce((select max(ordinal)+1 from atum_private.company_board_evidence
        where company=v_company and card=v_card),1),v_citation,v_channel,p_verified_event->>'eventId',
        case when p_verified_event->'revisionEventId'='null'::jsonb then null else p_verified_event->>'revisionEventId' end);
  end if;
  update atum_private.company_boards set revision=revision+1,updated_at=v_now where company=v_company;
  insert into atum_private.company_board_events(id,company,board,card,card_revision,request,operation,origin,
    actor,initiating_human_event,action_digest,changes,completion_authority,created_at)
  values(v_event,v_company,b.id,v_card,c.revision,v_request,'derive','cos',v_agent,v_citation,
    p_input->>'actionDigest',v_changes,v_completion,v_now);
  v_state:=coalesce(v_state,case when v_status='suggested' then 'suggested' else 'applied' end);
  insert into atum_private.company_board_evidence_requests(controller,request,company,channel,source_event,
    action_digest,input,verified_digest,state,card)
  values(p_controller,v_request,v_company,v_channel,p_input->>'eventId',p_input->>'actionDigest',
    p_input,v_digest,v_state,v_card);
  return jsonb_build_object('schemaVersion',1,'state',v_state,
    'card',atum_private.company_board_card_document(v_member,v_company,v_card));
end $$;

create function atum_private.company_board_overdue_at(p_due jsonb,p_due_at timestamptz)
returns timestamptz language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare v_zone text:=coalesce(p_due->>'timeZone','Asia/Ho_Chi_Minh');v_date date;
begin
  v_date:=(p_due_at at time zone v_zone)::date+1;
  while extract(isodow from v_date) in (6,7) loop v_date:=v_date+1; end loop;
  return (v_date+time '09:00') at time zone v_zone;
end $$;

create function atum_private.company_board_reminder_permitted_at(p_due jsonb,p_due_at timestamptz)
returns timestamptz language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare v_zone text:=coalesce(p_due->>'timeZone','Asia/Ho_Chi_Minh');v_local timestamp;v_date date;v_time time;
begin
  v_local:=p_due_at at time zone v_zone;v_date:=v_local::date;v_time:=v_local::time;
  if extract(isodow from v_date) in (6,7) or v_time>=time '18:00' then
    v_date:=v_date+1;v_time:=time '09:00';
  elsif v_time<time '09:00' then v_time:=time '09:00'; end if;
  while extract(isodow from v_date) in (6,7) loop v_date:=v_date+1; end loop;
  return (v_date+v_time) at time zone v_zone;
end $$;

create function atum_private.company_board_reminders_sync() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b atum_private.company_boards;v_recipients jsonb;v_target text;v_overdue timestamptz;
begin
  if new.due is null or new.due_revision=0 or new.status in ('suggested','done') or new.archived or not new.source_valid then
    update atum_private.company_board_reminder_occurrences set state='suppressed',committed_at=clock_timestamp()
      where company=new.company and card=new.id and state='pending';
    return new;
  end if;
  select coalesce(jsonb_agg(distinct mr.member_ref order by mr.member_ref),'[]'::jsonb) into v_recipients
    from atum_private.company_board_card_members cm
    join atum_private.company_memberships m on m.company=cm.company and m.member=cm.member and m.state='active'
    join atum_private.company_member_refs mr on mr.company=cm.company and mr.member=cm.member
    where cm.company=new.company and cm.card=new.id and cm.relation in ('owner','participant')
      and (new.publication_channel is null
        or atum_private.company_channel_audience(cm.member,new.company,new.publication_channel));
  if jsonb_array_length(v_recipients)=0 then return new; end if;
  select * into b from atum_private.company_boards where company=new.company;
  insert into atum_private.company_board_reminder_occurrences(company,board,card,card_revision,due_revision,
    kind,occurrence_at,target_kind,target_channel,target_thread,recipients)
  values(new.company,b.id,new.id,new.revision,new.due_revision,'due',
    atum_private.company_board_reminder_permitted_at(new.due,new.due_at),
    case when new.publication_kind='channel' then 'source_thread' else 'board_attention' end,
    new.publication_channel,new.conversation_thread,v_recipients)
  on conflict(company,card,due_revision,kind) do nothing;
  v_overdue:=atum_private.company_board_overdue_at(new.due,new.due_at);
  insert into atum_private.company_board_reminder_occurrences(company,board,card,card_revision,due_revision,
    kind,occurrence_at,target_kind,target_channel,target_thread,recipients)
  values(new.company,b.id,new.id,new.revision,new.due_revision,'overdue',v_overdue,
    case when new.publication_kind='channel' then 'source_thread' else 'board_attention' end,
    new.publication_channel,new.conversation_thread,v_recipients)
  on conflict(company,card,due_revision,kind) do nothing;
  return new;
end $$;
create trigger company_board_reminders_card_change
after insert or update of due,due_revision,status,archived,source_valid,revision
on atum_private.company_board_cards for each row
execute function atum_private.company_board_reminders_sync();

create function atum.company_board_reminders(
  p_controller uuid,p_credential_digest text,p_after uuid default null
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_items jsonb;v_count integer;v_next text;
begin
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest) then raise exception 'matrix_denied'; end if;
  update atum_private.company_board_reminder_occurrences o set state='suppressed',committed_at=clock_timestamp()
    from atum_private.company_board_cards c
    where o.company=c.company and o.card=c.id and o.state='pending'
      and (o.due_revision<>c.due_revision or c.status in ('suggested','done') or c.archived or not c.source_valid
        or not atum_private.company_board_reminder_recipients_current(o.company,o.card,o.recipients));
  with candidates as (
    select o.*,c.revision current_card_revision,atum_private.company_board_ai_binding(o.company) binding
    from atum_private.company_board_reminder_occurrences o
    join atum_private.company_board_cards c on c.company=o.company and c.id=o.card
    where o.state='pending' and o.occurrence_at<=clock_timestamp() and (p_after is null or o.id>p_after)
      and atum_private.company_board_ai_binding(o.company) is not null
      and (atum_private.company_board_ai_binding(o.company)->>'enabled')::boolean
      and atum_private.company_board_ai_binding(o.company)->>'state'='ready'
      and atum_private.company_board_ai_binding(o.company)->>'controller'=p_controller::text
      and atum_private.company_board_reminder_recipients_current(o.company,o.card,o.recipients)
    order by o.id limit 101
  ), numbered as (select *,row_number() over(order by id) position from candidates)
  select coalesce(jsonb_agg(jsonb_build_object('companyId',company,'boardId',board,'cardId',card,
      'cardRevision',current_card_revision,'dueRevision',due_revision,'reminderKind',kind,'occurrenceId',id,
      'dueAt',to_char(occurrence_at at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
      'recipientMemberRefs',recipients,'target',case when target_kind='source_thread' then jsonb_build_object(
        'kind','source_thread','channelId',target_channel,'threadRootEventId',target_thread)
        else jsonb_build_object('kind','board_attention','memberRefs',recipients) end,
      'assignmentEpoch',(binding->>'assignmentEpoch')::bigint,
      'validUntil',to_char((clock_timestamp()+interval '5 minutes') at time zone 'UTC',
        'YYYY-MM-DD"T"HH24:MI:SS.US"Z"')) order by id) filter(where position<=100),'[]'::jsonb),
    count(*),translate(rtrim(encode(convert_to(max(id::text) filter(where position=100),'UTF8'),'base64'),'='),'+/','-_')
    into v_items,v_count,v_next from numbered;
  return jsonb_build_object('schemaVersion',1,'items',v_items,
    'nextCursor',case when v_count>100 then v_next else null end);
end $$;

create function atum.company_board_reminder_commit(
  p_controller uuid,p_credential_digest text,p_input jsonb
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare o atum_private.company_board_reminder_occurrences;c atum_private.company_board_cards;
begin
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest)
    or p_input is null or jsonb_typeof(p_input)<>'object'
    or (select array_agg(k order by k) from jsonb_object_keys(p_input) k) is distinct from
      array['cardId','cardRevision','occurrenceId','outcome','publishedEvent','reminderKind','schemaVersion']
    or p_input->>'schemaVersion'<>'1' or p_input->>'outcome' not in ('published','suppressed')
    then raise exception 'matrix_invalid'; end if;
  select * into o from atum_private.company_board_reminder_occurrences
    where id=(p_input->>'occurrenceId')::uuid for update;
  if not found or o.card<>(p_input->>'cardId')::uuid or o.kind<>p_input->>'reminderKind'
    then raise exception 'matrix_denied'; end if;
  if o.state<>'pending' then
    if o.state=p_input->>'outcome' and o.published_event is not distinct from nullif(p_input->>'publishedEvent','')
      then return jsonb_build_object('schemaVersion',1,'recorded',true,'occurrenceId',o.id); end if;
    raise exception 'matrix_request_conflict' using errcode='PT409';
  end if;
  select * into c from atum_private.company_board_cards where company=o.company and id=o.card for share;
  if p_input->>'outcome'='published' and (p_input->>'publishedEvent'!~'^\$[!-~]+'
    or c.revision<>(p_input->>'cardRevision')::bigint or c.due_revision<>o.due_revision
    or c.status in ('suggested','done') or c.archived or not c.source_valid
    or not atum_private.company_board_reminder_recipients_current(o.company,o.card,o.recipients)
    or atum_private.company_board_ai_binding(o.company) is null
    or atum_private.company_board_ai_binding(o.company)->>'controller'<>p_controller::text)
    then raise exception 'matrix_denied'; end if;
  update atum_private.company_board_reminder_occurrences set state=p_input->>'outcome',
    published_event=case when p_input->>'outcome'='published' then p_input->>'publishedEvent' end,
    delivery_day=case when p_input->>'outcome'='published' then
      (clock_timestamp() at time zone coalesce(c.due->>'timeZone','Asia/Ho_Chi_Minh'))::date end,
    committed_at=clock_timestamp() where id=o.id;
  return jsonb_build_object('schemaVersion',1,'recorded',true,'occurrenceId',o.id);
end $$;

revoke all on function atum_private.company_board_checkpoint_ensure(),
  atum_private.company_board_ai_binding(uuid),
  atum_private.company_board_reminder_recipients_current(uuid,uuid,jsonb),
  atum_private.company_board_work_item_current(uuid,uuid,uuid),
  atum_private.company_board_verified_event_valid(jsonb,jsonb),
  atum_private.company_board_overdue_at(jsonb,timestamptz),
  atum_private.company_board_reminder_permitted_at(jsonb,timestamptz),
  atum_private.company_board_reminders_sync(),
  atum.company_board_work(uuid,text,uuid,uuid),
  atum.company_board_evidence(uuid,text,jsonb,jsonb),
  atum.company_board_reminders(uuid,text,uuid),
  atum.company_board_reminder_commit(uuid,text,jsonb)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.company_board_work(uuid,text,uuid,uuid),
  atum.company_board_evidence(uuid,text,jsonb,jsonb),
  atum.company_board_reminders(uuid,text,uuid),
  atum.company_board_reminder_commit(uuid,text,jsonb) to service_role;

commit;
