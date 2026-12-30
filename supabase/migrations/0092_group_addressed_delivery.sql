-- G3/G4: room targets extend the S2 ledger. Every addressed job is stateless;
-- legacy direct invocations never become an owner-memory execution path.
alter table atum.addressed_turn_jobs
  add column context_policy text not null default 'addressed_only' check (context_policy='addressed_only'),
  add column invocation_kind text not null default 'mention' check (invocation_kind in ('mention','reply')),
  add column actor_membership_epoch bigint,
  add column specialist_membership_epoch bigint,
  add column reply_target_message_id uuid,
  add column reply_target_version integer,
  add column quoted_message_id uuid,
  add column quoted_source_version integer,
  add column app_id uuid references atum.apps(id),
  add column invocation_app_version_id uuid,
  add column invocation_installation_id uuid,
  add column invocation_link_epoch integer,
  add constraint addressed_room_authority_shape check (
    (actor_membership_epoch is null and specialist_membership_epoch is null
      and invocation_kind='mention' and reply_target_message_id is null
      and quoted_message_id is null and app_id is null
      and invocation_app_version_id is null and invocation_installation_id is null and invocation_link_epoch is null)
    or (actor_membership_epoch is not null and actor_membership_epoch>=1
      and (target_type<>'specialist' or (specialist_membership_epoch is not null and specialist_membership_epoch>=1 and app_id is not null)))
  ),
  add constraint addressed_room_quote_shape check (
    (quoted_message_id is null)=(quoted_source_version is null) and (quoted_source_version is null or quoted_source_version>=1)
  ),
  add constraint addressed_room_reply_shape check (
    (invocation_kind='mention' and reply_target_message_id is null and reply_target_version is null)
    or (invocation_kind='reply' and target_type='specialist' and reply_target_message_id is not null and reply_target_version is not null and reply_target_version>=1)
  );
create index addressed_quote_source_idx on atum.addressed_turn_jobs(quoted_message_id)
  where quoted_message_id is not null and status in ('pending','processing');
create index addressed_reply_source_idx on atum.addressed_turn_jobs(reply_target_message_id)
  where reply_target_message_id is not null and status in ('pending','processing');
create unique index message_mentions_specialist_span_key
  on atum.message_mentions(message_id,source_version,specialist_id,start_offset) where target_type='specialist';

-- A row trigger may already own its message when it reaches the room. It must
-- never block in that order. Normal API callers own the room first; reentry is
-- successful. Claims use this same non-blocking boundary before source rows.
create function atum_private.try_lock_group_conversation(target_conversation_id uuid)
returns boolean language plpgsql security definer set search_path='' as $$
begin
  if not atum.is_group_conversation(target_conversation_id) then return true; end if;
  perform a.id from auth.users a join atum.conversation_participants p on p.user_id=a.id
    where p.conversation_id=target_conversation_id and p.participant_type='user' and p.left_at is null
    order by a.id for key share of a nowait;
  if not pg_try_advisory_xact_lock(hashtextextended('atum.group-room:'||target_conversation_id::text,0)) then
    return false;
  end if;
  perform a.id from auth.users a join atum.conversation_participants p on p.user_id=a.id
    where p.conversation_id=target_conversation_id and p.participant_type='user' and p.left_at is null
    order by a.id for key share of a nowait;
  return true;
exception when lock_not_available then return false;
end; $$;

create function atum_private.addressed_lock_conversation(target_conversation_id uuid)
returns void language plpgsql security definer set search_path='' as $$
begin
  if atum.is_group_conversation(target_conversation_id) then
    perform atum.lock_group_conversation(target_conversation_id);
  else
    perform pg_advisory_xact_lock(hashtextextended('addressed-conversation:'||target_conversation_id::text,0));
  end if;
end; $$;

create function atum_private.addressed_room_allowed(actor uuid,conversation uuid)
returns boolean language sql stable security definer set search_path='' as $$
  select actor is not null and atum.is_group_conversation(conversation)
    and atum.desktop_is_conversation_member(actor,conversation)
    and exists(select 1 from atum.conversations c where c.id=conversation and c.retired_at is null)
    and coalesce((select s.addressing_enabled from atum_private.group_runtime_settings s where singleton),false)
    and not exists(select 1 from atum.account_memberships m where m.user_id=actor and m.status<>'active')
    and (not coalesce((select s.data_access_enforced from atum_private.account_membership_runtime_settings s where singleton),true)
      or exists(select 1 from atum.account_memberships m where m.user_id=actor and m.status='active'));
$$;

-- Retain the exact direct S2 predicate behind a differently named helper.
create function atum_private.addressed_direct_job_valid(job atum.addressed_turn_jobs)
returns boolean language sql stable security definer set search_path='' as $$
  select job.target_type='assistant'
    and atum_private.addressed_conversation_allowed(job.user_id,job.conversation_id)
    and exists(select 1 from atum.assistants a where a.id=job.assistant_id
      and a.owner_user_id=job.user_id and a.status='active')
    and exists(select 1 from atum.messages m where m.id=job.source_message_id
      and m.sender_type='user' and m.sender_id=job.user_id::text and m.conversation_id=job.conversation_id
      and m.version=job.source_version and m.recalled_at is null
      and (m.reply_to_message_id is null or exists(select 1 from atum.messages r
        where r.id=m.reply_to_message_id and r.conversation_id=m.conversation_id and r.recalled_at is null)))
    and exists(select 1 from atum.message_mentions mm join atum.messages m on m.id=mm.message_id
      where mm.message_id=job.source_message_id and mm.conversation_id=job.conversation_id
        and mm.target_type=job.target_type and mm.assistant_id=job.assistant_id
        and mm.owner_user_id=job.user_id and mm.source_version=job.source_version
        and mm.revision=job.target_revision
        and substring(m.content from mm.start_offset+1 for mm.end_offset-mm.start_offset)=mm.mention_token);
$$;

-- Null means valid. Retained terminal reason codes are visible per target.
create function atum_private.addressed_job_revocation_reason(job atum.addressed_turn_jobs)
returns text language plpgsql stable security definer set search_path='' as $$
declare source atum.messages%rowtype; reply atum.messages%rowtype; quoted atum.messages%rowtype;
  link_state jsonb; current_app atum.apps%rowtype; availability text;
begin
  if not atum.is_group_conversation(job.conversation_id) then
    if atum_private.addressed_direct_job_valid(job) then return null; end if;
    return 'mention_revoked';
  end if;
  if job.context_policy is distinct from 'addressed_only' or job.actor_membership_epoch is null
    or not atum_private.addressed_room_allowed(job.user_id,job.conversation_id)
    or not exists(select 1 from atum.conversation_participants p where p.conversation_id=job.conversation_id
      and p.participant_type='user' and p.user_id=job.user_id and p.left_at is null
      and p.membership_epoch=job.actor_membership_epoch) then return 'membership_revoked'; end if;
  select * into source from atum.messages where id=job.source_message_id;
  if source.id is null or source.sender_type<>'user' or source.sender_id<>job.user_id::text
    or source.conversation_id<>job.conversation_id or source.version<>job.source_version
    or source.recalled_at is not null then return 'mention_revoked'; end if;
  if job.target_type='assistant' then
    if not exists(select 1 from atum.assistants a where a.id=job.assistant_id
      and a.owner_user_id=job.user_id and a.status='active') then return 'assistant_retired'; end if;
  else
    if job.specialist_membership_epoch is null or not exists(select 1 from atum.conversation_participants p
      where p.conversation_id=job.conversation_id and p.participant_type='specialist'
      and p.specialist=job.specialist_id and p.left_at is null
      and p.membership_epoch=job.specialist_membership_epoch) then return 'specialist_revoked'; end if;
    availability:=atum.group_specialist_availability(job.user_id,job.specialist_id);
    if availability<>'available' then return availability; end if;
    select * into current_app from atum.apps where id=job.app_id and slug=job.specialist_id and status='active';
    if current_app.id is null or current_app.room_context_profile is distinct from 'atum.turn-room/1'
      or current_app.active_version_id is distinct from job.invocation_app_version_id then return 'specialist_room_unsupported'; end if;
    link_state:=atum_private.app_link_state(job.user_id,job.app_id);
    if link_state->>'state' is distinct from 'linked'
      or (link_state->>'installation_id')::uuid is distinct from job.invocation_installation_id
      or (link_state->>'link_epoch')::integer is distinct from job.invocation_link_epoch then return 'specialist_not_linked'; end if;
  end if;
  if job.invocation_kind='reply' then
    select * into reply from atum.messages where id=job.reply_target_message_id;
    if reply.id is null or source.reply_to_message_id is distinct from reply.id
      or reply.conversation_id<>job.conversation_id or reply.recalled_at is not null
      or reply.version<>job.reply_target_version or reply.sender_type<>'specialist'
      or reply.sender_id<>job.specialist_id then return 'invocation_revoked'; end if;
  elsif not exists(select 1 from atum.message_mentions mm
    where mm.message_id=source.id and mm.conversation_id=job.conversation_id and mm.owner_user_id=job.user_id
      and mm.target_type=job.target_type and mm.assistant_id is not distinct from job.assistant_id
      and mm.specialist_id is not distinct from job.specialist_id and mm.source_version=job.source_version
      and mm.revision=job.target_revision
      and substring(source.content from mm.start_offset+1 for mm.end_offset-mm.start_offset)=mm.mention_token) then
    return 'mention_revoked';
  end if;
  if job.quoted_message_id is not null then
    select * into quoted from atum.messages where id=job.quoted_message_id;
    if quoted.id is null or quoted.conversation_id<>job.conversation_id or quoted.recalled_at is not null
      or quoted.version<>job.quoted_source_version or char_length(quoted.content) not between 1 and 4000 then
      return 'quote_revoked';
    end if;
  end if;
  return null;
end; $$;

create or replace function atum_private.addressed_job_valid(job atum.addressed_turn_jobs)
returns boolean language sql stable security definer set search_path='' as $$
  select atum_private.addressed_job_revocation_reason(job) is null;
$$;

create function atum.desktop_room_mention_targets(actor_user_id uuid,target_conversation_id uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
begin
  if not atum_private.addressed_room_allowed(actor_user_id,target_conversation_id) then
    raise exception 'forbidden' using errcode='42501';
  end if;
  return jsonb_build_object('contract','atum.addressed-mentions/1','mention_cardinality',8,'targets',
    coalesce((select jsonb_agg(entry order by rank,name,id) from (
      select 0 rank,a.display_name name,a.id::text id,jsonb_build_object(
        'target',jsonb_build_object('type','assistant','id',a.id),'revision',a.lifecycle_revision,
        'display_name',a.display_name,'avatar',a.avatar,'availability','available') entry
      from atum.assistants a where a.owner_user_id=actor_user_id and a.status='active'
      union all
      select 1,app.display_name,app.slug,jsonb_build_object(
        'target',jsonb_build_object('type','specialist','id',app.slug),'revision',p.membership_epoch,
        'display_name',app.display_name,'avatar',app.room_avatar,
        'availability',atum.group_specialist_availability(actor_user_id,app.slug))
      from atum.conversation_participants p join atum.apps app on app.slug=p.specialist
      where p.conversation_id=target_conversation_id and p.participant_type='specialist' and p.left_at is null
    ) entries),'[]'::jsonb));
end; $$;

create or replace function atum_private.addressed_refresh_source()
returns trigger language plpgsql security definer set search_path='' as $$
declare rows jsonb; aggregate_state text;
begin
  select jsonb_agg(jsonb_strip_nulls(jsonb_build_object(
    'target_type',j.target_type,'target_id',coalesce(j.assistant_id::text,j.specialist_id),
    'display_name',j.display_name,'avatar',j.avatar,'revision',j.target_revision,'job_id',j.id,
    'state',j.status,'error_code',j.last_error_code,'reply_id',j.terminal_reply_id)) order by j.created_at,j.id),
    case when bool_or(j.status='processing') then 'processing'
      when bool_or(j.status='pending') then 'pending'
      when bool_and(j.status='completed') then 'completed' else 'dead_lettered' end
    into rows,aggregate_state from atum.addressed_turn_jobs j where j.source_message_id=new.source_message_id;
  if atum.is_group_conversation(new.conversation_id) then
    update atum.messages set metadata=(metadata-'mention_dispatch')||jsonb_build_object('target_dispatches',rows)
      where id=new.source_message_id;
  else
    update atum.messages set metadata=metadata||jsonb_build_object('target_dispatches',rows,
      'mention_dispatch',jsonb_build_object('agent','binh-minh','revision',0,'state',aggregate_state))
      where id=new.source_message_id;
  end if;
  return new;
end; $$;

create function atum.desktop_enqueue_room_addressed_message(
  actor_user_id uuid,target_conversation_id uuid,target_message_id uuid,target_content text,
  target_locale text,target_mentions jsonb,target_reply_to_message_id uuid,target_quoted_message jsonb
) returns jsonb language plpgsql security definer set search_path='' as $$
declare source atum.messages%rowtype; assistant atum.assistants%rowtype; app atum.apps%rowtype;
  replied atum.messages%rowtype; quoted atum.messages%rowtype; item jsonb; items jsonb:='[]'::jsonb;
  selected jsonb:='{}'::jsonb; entry jsonb; fingerprint text; start_pos integer; end_pos integer;
  previous_end integer:=0; revision integer; token text; target_id text; target_type text;
  actor_epoch bigint; member_epoch bigint; link_state jsonb; availability text; rate_allowed boolean;
begin
  if actor_user_id is null or target_message_id is null or target_conversation_id is null
    or target_content is null or char_length(btrim(target_content)) not between 1 and 20000
    or target_locale is null or target_locale not in ('vi','en') then
    raise exception 'invalid_mention' using errcode='22023';
  end if;
  if not atum.is_group_conversation(target_conversation_id) then raise exception 'forbidden' using errcode='42501'; end if;
  perform atum.lock_group_conversation(target_conversation_id);
  perform atum.group_assert_writable(actor_user_id,target_conversation_id);
  if target_mentions is not null then
    if jsonb_typeof(target_mentions) is distinct from 'object'
      or target_mentions->>'contract' is distinct from 'atum.addressed-mentions/1'
      or jsonb_typeof(target_mentions->'targets') is distinct from 'array'
      or (select count(*) from jsonb_object_keys(target_mentions))<>2 then
      raise exception 'invalid_mention' using errcode='22023';
    end if;
    items:=target_mentions->'targets';
    if jsonb_array_length(items) not between 1 and 8 then raise exception 'invalid_mention' using errcode='22023'; end if;
  end if;
  fingerprint:=encode(extensions.digest(jsonb_build_object('content',btrim(target_content),'locale',target_locale,
    'mentions',target_mentions,'reply_to_message_id',target_reply_to_message_id,'quoted_message',target_quoted_message)::text,'sha256'),'hex');
  perform pg_advisory_xact_lock(hashtextextended('desktop-message:'||actor_user_id::text||':'||
    target_conversation_id::text||':'||target_message_id::text,0));
  select * into source from atum.messages m where m.id=target_message_id or
    (m.conversation_id=target_conversation_id and m.sender_type='user' and m.sender_id=actor_user_id::text
      and m.client_message_id=target_message_id) for update;
  if found then
    if source.sender_type<>'user' or source.sender_id<>actor_user_id::text or source.conversation_id<>target_conversation_id
      or source.request_fingerprint is distinct from fingerprint then
      raise exception 'message_idempotency_conflict' using errcode='23505';
    end if;
    return jsonb_build_object('message',atum.desktop_message_json(source.id),'replayed',true);
  end if;
  if target_reply_to_message_id is not null then
    select * into replied from atum.messages where id=target_reply_to_message_id
      and conversation_id=target_conversation_id;
    if not found then raise exception 'invalid_mention' using errcode='22023'; end if;
    -- An ordinary human reply keeps G2 semantics, including a recalled human
    -- target. A recalled non-human message cannot confer invocation authority.
    if replied.sender_type<>'user' and replied.recalled_at is not null then
      raise exception 'invalid_mention' using errcode='22023';
    end if;
    if replied.sender_type='specialist' then
      selected:=jsonb_build_object('specialist:'||replied.sender_id,
        jsonb_build_object('type','specialist','id',replied.sender_id,'kind','reply'));
    end if;
  end if;
  if target_quoted_message is not null then
    if jsonb_typeof(target_quoted_message) is distinct from 'object'
      or (select count(*) from jsonb_object_keys(target_quoted_message))<>2
      or coalesce(target_quoted_message->>'message_id','') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
      or jsonb_typeof(target_quoted_message->'source_version') is distinct from 'number'
      or coalesce(target_quoted_message->>'source_version','') !~ '^[1-9][0-9]{0,8}$' then
      raise exception 'invalid_quote' using errcode='22023';
    end if;
    select * into quoted from atum.messages where id=(target_quoted_message->>'message_id')::uuid
      and conversation_id=target_conversation_id and recalled_at is null
      and version=(target_quoted_message->>'source_version')::integer;
    if not found or char_length(quoted.content) not between 1 and 4000 then
      raise exception 'invalid_quote' using errcode='22023';
    end if;
  end if;
  for item in select value from jsonb_array_elements(items) loop
    if jsonb_typeof(item) is distinct from 'object' or (select count(*) from jsonb_object_keys(item))<>4
      or jsonb_typeof(item->'target') is distinct from 'object' or (select count(*) from jsonb_object_keys(item->'target'))<>2
      or coalesce(item->'target'->>'type','') not in ('assistant','specialist')
      or jsonb_typeof(item->'target'->'id') is distinct from 'string' then
      raise exception 'unsupported_target' using errcode='22023';
    end if;
    target_id:=item->'target'->>'id'; target_type:=item->'target'->>'type';
    if (target_type='assistant' and target_id !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$')
      or (target_type='specialist' and target_id !~ '^[a-z0-9]+(-[a-z0-9]+)*$')
      or jsonb_typeof(item->'revision') is distinct from 'number'
      or jsonb_typeof(item->'start_offset') is distinct from 'number' or jsonb_typeof(item->'end_offset') is distinct from 'number'
      or coalesce(item->>'revision','') !~ '^[1-9][0-9]{0,8}$'
      or coalesce(item->>'start_offset','') !~ '^[0-9]{1,5}$' or coalesce(item->>'end_offset','') !~ '^[0-9]{1,5}$' then
      raise exception 'invalid_mention' using errcode='22023';
    end if;
    if target_type='assistant' then target_id:=(target_id::uuid)::text; end if;
    selected:=selected||jsonb_build_object(target_type||':'||target_id,
      jsonb_build_object('type',target_type,'id',target_id,'kind','mention','revision',(item->>'revision')::integer));
  end loop;
  if (select count(*) from jsonb_object_keys(selected))>8 then raise exception 'invalid_mention' using errcode='22023'; end if;
  if selected='{}'::jsonb and quoted.id is not null then raise exception 'invalid_quote' using errcode='22023'; end if;
  if selected<>'{}'::jsonb and not atum_private.addressed_room_allowed(actor_user_id,target_conversation_id) then
    raise exception 'group_addressing_unavailable' using errcode='55000';
  end if;
  -- Retirement owns the assistant row before its room revocation trigger.
  -- Never wait on that row while holding the room in the opposite order.
  perform a.id from atum.assistants a where a.id in
    (select (value->>'id')::uuid from jsonb_each(selected) where value->>'type'='assistant')
    order by a.id for share nowait;
  for item in select value from jsonb_array_elements(items) loop
    target_id:=item->'target'->>'id'; target_type:=item->'target'->>'type'; revision:=(item->>'revision')::integer;
    start_pos:=(item->>'start_offset')::integer; end_pos:=(item->>'end_offset')::integer;
    if start_pos<previous_end or end_pos<=start_pos or end_pos>char_length(btrim(target_content))
      or (start_pos>0 and substring(btrim(target_content) from start_pos for 1) !~ '[[:space:],.;:!?()]')
      or (end_pos<char_length(btrim(target_content)) and substring(btrim(target_content) from end_pos+1 for 1) !~ '[[:space:],.;:!?()]') then
      raise exception 'invalid_mention' using errcode='22023';
    end if;
    token:=substring(btrim(target_content) from start_pos+1 for end_pos-start_pos);
    if target_type='assistant' then
      select * into assistant from atum.assistants where id=target_id::uuid and owner_user_id=actor_user_id and status='active';
      if not found then raise exception 'assistant_not_addressable' using errcode='42501'; end if;
      if assistant.lifecycle_revision<>revision then raise exception 'stale_assistant' using errcode='22023'; end if;
      if lower(token)<>lower('@'||assistant.display_name)
        and not (assistant.is_default and lower(token) in ('@atum','@trợ lý')) then
        raise exception 'invalid_mention' using errcode='22023';
      end if;
    else
      select p.membership_epoch into member_epoch from atum.conversation_participants p
        where p.conversation_id=target_conversation_id and p.participant_type='specialist' and p.specialist=target_id and p.left_at is null;
      if not found then raise exception 'specialist_not_addressable' using errcode='42501'; end if;
      select * into app from atum.apps where slug=target_id;
      if not found then raise exception 'specialist_not_addressable' using errcode='42501'; end if;
      if member_epoch<>revision then raise exception 'stale_specialist' using errcode='22023'; end if;
      if lower(token)<>lower('@'||app.display_name) then raise exception 'invalid_mention' using errcode='22023'; end if;
    end if;
    previous_end:=end_pos;
  end loop;
  select membership_epoch into actor_epoch from atum.conversation_participants
    where conversation_id=target_conversation_id and participant_type='user' and user_id=actor_user_id and left_at is null;
  -- Validate an implicit reply target before inserting the source, even if no
  -- explicit mention exists. Duplicate reply+mention uses the mention consent.
  for entry in select value from jsonb_each(selected) loop
    if entry->>'type'='specialist' and not exists(select 1 from atum.conversation_participants p
      join atum.apps a on a.slug=p.specialist
      where p.conversation_id=target_conversation_id and p.participant_type='specialist'
        and p.specialist=entry->>'id' and p.left_at is null) then
      raise exception 'specialist_not_addressable' using errcode='42501';
    end if;
    select allowed into rate_allowed from atum.check_rate_limit('mention:'||actor_user_id::text,30,3600);
    if not coalesce(rate_allowed,false) then raise exception 'rate_limited' using errcode='P0001'; end if;
  end loop;
  insert into atum.messages(id,conversation_id,sender_type,sender_id,content,metadata,reply_to_message_id,client_message_id,request_fingerprint)
    values(target_message_id,target_conversation_id,'user',actor_user_id::text,btrim(target_content),
      jsonb_build_object('client_message_id',target_message_id,'locale',target_locale)
        ||case when quoted.id is null then '{}'::jsonb else jsonb_build_object('quoted_message',target_quoted_message) end,
      target_reply_to_message_id,target_message_id,fingerprint) returning * into source;
  for item in select value from jsonb_array_elements(items) loop
    target_type:=item->'target'->>'type'; target_id:=item->'target'->>'id';
    start_pos:=(item->>'start_offset')::integer; end_pos:=(item->>'end_offset')::integer;
    insert into atum.message_mentions(message_id,conversation_id,mentioned_agent,owner_user_id,revision,
      start_offset,end_offset,source_version,mention_token,target_type,assistant_id,specialist_id)
      values(source.id,target_conversation_id,null,actor_user_id,(item->>'revision')::integer,start_pos,end_pos,
        source.version,substring(source.content from start_pos+1 for end_pos-start_pos),target_type,
        case when target_type='assistant' then target_id::uuid end,case when target_type='specialist' then target_id end);
  end loop;
  for entry in select value from jsonb_each(selected) order by key loop
    target_type:=entry->>'type'; target_id:=entry->>'id';
    if target_type='assistant' then
      select * into assistant from atum.assistants where id=target_id::uuid;
      insert into atum.addressed_turn_jobs(source_message_id,conversation_id,user_id,target_type,assistant_id,
        target_revision,source_version,display_name,avatar,actor_membership_epoch,quoted_message_id,quoted_source_version)
      values(source.id,target_conversation_id,actor_user_id,'assistant',assistant.id,
        assistant.lifecycle_revision,source.version,assistant.display_name,assistant.avatar,actor_epoch,quoted.id,quoted.version);
    else
      select * into app from atum.apps where slug=target_id;
      select membership_epoch into member_epoch from atum.conversation_participants where conversation_id=target_conversation_id
        and participant_type='specialist' and specialist=target_id and left_at is null;
      availability:=atum.group_specialist_availability(actor_user_id,target_id);
      link_state:=case when availability='available' then atum_private.app_link_state(actor_user_id,app.id) else '{}'::jsonb end;
      insert into atum.addressed_turn_jobs(source_message_id,conversation_id,user_id,target_type,specialist_id,
        target_revision,source_version,display_name,avatar,actor_membership_epoch,specialist_membership_epoch,
        invocation_kind,reply_target_message_id,reply_target_version,quoted_message_id,quoted_source_version,
        app_id,invocation_app_version_id,invocation_installation_id,invocation_link_epoch,status,last_error_code)
      values(source.id,target_conversation_id,actor_user_id,'specialist',app.slug,
        member_epoch,source.version,app.display_name,app.room_avatar,actor_epoch,member_epoch,
        entry->>'kind',case when entry->>'kind'='reply' then replied.id end,case when entry->>'kind'='reply' then replied.version end,
        quoted.id,quoted.version,app.id,app.active_version_id,(link_state->>'installation_id')::uuid,(link_state->>'link_epoch')::integer,
        case when availability='available' then 'pending' else 'dead_lettered' end,
        case when availability='available' then null else availability end);
    end if;
  end loop;
  return jsonb_build_object('message',atum.desktop_message_json(source.id),'replayed',false);
exception when lock_not_available then
  raise exception 'temporarily_unavailable' using errcode='40001',detail='group_authority_changing';
end; $$;

-- Claims never wait for a room after taking any source/job row. The actor lane
-- only spends for owned assistants; cron only drains room specialists.
create function atum_private.claim_addressed_jobs(actor uuid,room_specialists boolean,batch_size integer,lease_seconds integer)
returns setof atum.addressed_turn_jobs language plpgsql security definer set search_path='' as $$
declare candidate record; job atum.addressed_turn_jobs%rowtype; claimed integer:=0; reason text;
begin
  for candidate in select j.id,j.source_message_id,j.conversation_id from atum.addressed_turn_jobs j
    where (case when room_specialists then j.target_type='specialist' and j.actor_membership_epoch is not null
      else j.user_id=actor and j.target_type='assistant' end)
      and (j.status='pending' or (j.status='processing' and j.lease_expires_at<=clock_timestamp()))
    order by j.next_attempt_at,j.created_at,j.id limit 64
  loop
    if atum.is_group_conversation(candidate.conversation_id) then
      if not atum_private.try_lock_group_conversation(candidate.conversation_id) then continue; end if;
    elsif not pg_try_advisory_xact_lock(hashtextextended('addressed-conversation:'||candidate.conversation_id::text,0)) then
      continue;
    end if;
    perform m.id from atum.messages m where m.id=candidate.source_message_id for update skip locked;
    if not found then continue; end if;
    select * into job from atum.addressed_turn_jobs where id=candidate.id for update;
    if not found or job.status not in ('pending','processing')
      or (job.status='processing' and job.lease_expires_at>clock_timestamp()) then continue; end if;
    reason:=atum_private.addressed_job_revocation_reason(job);
    if reason is not null or job.attempts>=job.max_attempts then
      update atum.addressed_turn_jobs set status='dead_lettered',lease_token=null,lease_expires_at=null,
        last_error_code=coalesce(reason,'lease_expired'),updated_at=now() where id=job.id;
      continue;
    end if;
    if job.next_attempt_at>now() then continue; end if;
    update atum.addressed_turn_jobs set status='processing',attempts=attempts+1,lease_token=gen_random_uuid(),
      lease_expires_at=clock_timestamp()+make_interval(secs=>greatest(30,least(coalesce(lease_seconds,150),300))),
      last_error_code=null,updated_at=now() where id=job.id returning * into job;
    return next job; claimed:=claimed+1;
    exit when claimed>=greatest(1,least(coalesce(batch_size,1),case when room_specialists then 3 else 2 end));
  end loop;
end; $$;
create or replace function atum.claim_addressed_turn_jobs(target_user_id uuid,batch_size integer default 1,lease_seconds integer default 150)
returns setof atum.addressed_turn_jobs language sql security definer set search_path='' as $$
  select * from atum_private.claim_addressed_jobs(target_user_id,false,batch_size,lease_seconds);
$$;
create function atum.claim_addressed_room_jobs(batch_size integer default 1,lease_seconds integer default 150)
returns setof atum.addressed_turn_jobs language sql security definer set search_path='' as $$
  select * from atum_private.claim_addressed_jobs(null,true,batch_size,lease_seconds);
$$;

-- One discovery read, then room -> source -> job. All entrypoints share this
-- ordering, including failure and retry paths that update visible source state.
create function atum_private.lock_addressed_job(target_job_id uuid)
returns atum.addressed_turn_jobs language plpgsql security definer set search_path='' as $$
declare room_id uuid; source_id uuid; job atum.addressed_turn_jobs%rowtype;
begin
  select conversation_id,source_message_id into room_id,source_id from atum.addressed_turn_jobs where id=target_job_id;
  if not found then return null; end if;
  perform atum_private.addressed_lock_conversation(room_id);
  perform id from atum.messages where id=source_id for update;
  select * into job from atum.addressed_turn_jobs where id=target_job_id for update;
  return job;
end; $$;
create or replace function atum.preflight_addressed_turn_job(target_job_id uuid,target_lease_token uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
declare job atum.addressed_turn_jobs%rowtype; source atum.messages%rowtype; quoted_content text; reason text; subject jsonb;
begin
  job:=atum_private.lock_addressed_job(target_job_id);
  if job.id is null or job.status<>'processing' or job.lease_token is distinct from target_lease_token
    or job.lease_expires_at<=clock_timestamp() then return null; end if;
  reason:=atum_private.addressed_job_revocation_reason(job);
  if reason is not null then
    update atum.addressed_turn_jobs set status='dead_lettered',lease_token=null,lease_expires_at=null,
      last_error_code=reason,updated_at=now() where id=job.id;
    return null;
  end if;
  select * into source from atum.messages where id=job.source_message_id;
  if job.actor_membership_epoch is null then return jsonb_build_object('content',source.content); end if;
  if job.quoted_message_id is not null then select content into quoted_content from atum.messages where id=job.quoted_message_id; end if;
  if job.target_type='specialist' then
    subject:=atum_private.app_link_state(job.user_id,job.app_id);
    subject:=jsonb_build_object('subject_id',subject->>'pairwise_subject','installation_id',subject->>'installation_id','link_epoch',job.invocation_link_epoch,
      'locale',coalesce(source.metadata->>'locale','vi'),
      'display_name',coalesce((select h.display_name from atum.handles h where h.user_id=job.user_id),'Member'));
  end if;
  return jsonb_build_object('content',source.content,'quoted_content',quoted_content,'invocation_kind',job.invocation_kind,
    'target_type',job.target_type,'specialist_id',job.specialist_id,'app_id',job.app_id,
    'context_policy',job.context_policy,'subject',subject);
end; $$;
create or replace function atum.fail_addressed_turn_job(target_job_id uuid,target_lease_token uuid,error_code text,retryable boolean)
returns jsonb language plpgsql security definer set search_path='' as $$
declare job atum.addressed_turn_jobs%rowtype; terminal boolean; reason text;
begin
  job:=atum_private.lock_addressed_job(target_job_id);
  if job.id is null or job.status<>'processing' or job.lease_token is distinct from target_lease_token
    or job.lease_expires_at<=clock_timestamp() then return null; end if;
  reason:=atum_private.addressed_job_revocation_reason(job);
  terminal:=not coalesce(retryable,false) or job.attempts>=job.max_attempts or reason is not null;
  update atum.addressed_turn_jobs set status=case when terminal then 'dead_lettered' else 'pending' end,
    lease_token=null,lease_expires_at=null,last_error_code=left(coalesce(reason,error_code,'provider_failed'),64),
    next_attempt_at=now()+make_interval(secs=>least(60,5*job.attempts)),updated_at=now() where id=job.id;
  return jsonb_build_object('state',case when terminal then 'dead_lettered' else 'pending' end);
end; $$;
create or replace function atum.persist_addressed_turn_reply(target_job_id uuid,target_lease_token uuid,target_reply_id uuid,reply_text text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare job atum.addressed_turn_jobs%rowtype; reply_id uuid; reason text; identity jsonb;
begin
  job:=atum_private.lock_addressed_job(target_job_id);
  if job.id is null then return null; end if;
  if job.status='completed' then return jsonb_build_object('state','completed','reply_id',job.terminal_reply_id,'deduplicated',true); end if;
  if job.status<>'processing' or job.lease_token is distinct from target_lease_token or job.lease_expires_at<=clock_timestamp() then return null; end if;
  reason:=atum_private.addressed_job_revocation_reason(job);
  if reason is not null then
    update atum.addressed_turn_jobs set status='dead_lettered',lease_token=null,lease_expires_at=null,
      last_error_code=reason,updated_at=now() where id=job.id;
    return jsonb_build_object('state','dead_lettered','error_code',reason);
  end if;
  if target_reply_id is null or reply_text is null or char_length(btrim(reply_text)) not between 1 and 50000 then
    raise exception 'invalid_reply' using errcode='22023';
  end if;
  identity:=case when job.target_type='assistant' then
    jsonb_build_object('assistant_of',job.user_id,'assistant_identity',jsonb_build_object('id',job.assistant_id,
      'owner_user_id',job.user_id,'display_name',job.display_name,'avatar',job.avatar,'revision',job.target_revision))
    else jsonb_build_object('specialist_identity',jsonb_build_object('specialist',job.specialist_id,
      'display_name',job.display_name,'avatar',job.avatar,'revision',job.target_revision)) end;
  insert into atum.messages(id,conversation_id,sender_type,sender_id,content,reply_to_message_id,metadata)
    values(target_reply_id,job.conversation_id,job.target_type::atum.message_sender_type,coalesce(job.assistant_id::text,job.specialist_id),btrim(reply_text),job.source_message_id,
      jsonb_build_object('addressed_job_id',job.id,'mention_job_id',job.id,'mention_message_id',job.source_message_id,
        'turn_id',job.source_message_id,'dispatch_job_id',job.id)||identity) returning id into reply_id;
  update atum.addressed_turn_jobs set status='completed',terminal_reply_id=reply_id,lease_token=null,lease_expires_at=null,
    completed_at=now(),updated_at=now(),last_error_code=null where id=job.id;
  return jsonb_build_object('state','completed','reply_id',reply_id,'deduplicated',false);
end; $$;

create function atum_private.revoke_addressed_jobs(source_id uuid,reason text,target_actor uuid default null,
  target_assistant uuid default null,target_specialist text default null)
returns void language plpgsql security definer set search_path='' as $$
declare room_id uuid;
begin
  select conversation_id into room_id from atum.messages where id=source_id;
  if room_id is null then return; end if;
  perform atum_private.addressed_lock_conversation(room_id);
  perform id from atum.messages where id=source_id for update;
  update atum.addressed_turn_jobs set status='dead_lettered',lease_token=null,lease_expires_at=null,
    last_error_code=reason,updated_at=now() where source_message_id=source_id and status in ('pending','processing')
      and (target_actor is null or user_id=target_actor)
      and (target_assistant is null or assistant_id=target_assistant)
      and (target_specialist is null or specialist_id=target_specialist);
end; $$;
create or replace function atum_private.revoke_addressed_source(source_id uuid,reason text,target_assistant_id uuid default null)
returns void language sql security definer set search_path='' as $$
  select atum_private.revoke_addressed_jobs(source_id,reason,null,target_assistant_id,null);
$$;

-- A quote/reply dependency is never copied into the job. Changing or deleting
-- it revokes referencing jobs, retaining their visible terminal status.
create or replace function atum_private.addressed_source_changed()
returns trigger language plpgsql security definer set search_path='' as $$
declare dependency record;
begin
  if tg_op='DELETE' or new.content is distinct from old.content or new.version is distinct from old.version
    or new.recalled_at is distinct from old.recalled_at or new.reply_to_message_id is distinct from old.reply_to_message_id then
    if atum.is_group_conversation(old.conversation_id) and not atum_private.try_lock_group_conversation(old.conversation_id) then
      raise exception 'temporarily_unavailable' using errcode='40001',detail='group_room_busy';
    end if;
    if tg_op<>'DELETE' then perform atum_private.revoke_addressed_source(old.id,'mention_revoked'); end if;
    for dependency in select distinct j.source_message_id,
      case when j.quoted_message_id=old.id then 'quote_revoked' else 'invocation_revoked' end reason
      from atum.addressed_turn_jobs j where (j.quoted_message_id=old.id or j.reply_target_message_id=old.id)
        and j.status in ('pending','processing') order by j.source_message_id loop
      perform atum_private.revoke_addressed_source(dependency.source_message_id,dependency.reason);
    end loop;
  end if;
  if tg_op='DELETE' then return old; end if;
  return new;
end; $$;
drop trigger addressed_source_changed on atum.messages;
create trigger addressed_source_changed after update of content,version,recalled_at,reply_to_message_id on atum.messages
  for each row execute function atum_private.addressed_source_changed();
create trigger addressed_source_deleted before delete on atum.messages
  for each row execute function atum_private.addressed_source_changed();

create or replace function atum_private.addressed_authority_changed()
returns trigger language plpgsql security definer set search_path='' as $$
declare source_id uuid; room_id uuid;
begin
  if tg_table_name='assistants' then
    if new.status='active' and new.owner_user_id is not distinct from old.owner_user_id then return new; end if;
    for room_id in select distinct conversation_id from atum.addressed_turn_jobs
      where assistant_id=old.id and status in ('pending','processing') order by conversation_id loop
      perform atum_private.addressed_lock_conversation(room_id);
    end loop;
    for source_id in select distinct source_message_id from atum.addressed_turn_jobs
      where assistant_id=old.id and status in ('pending','processing') order by source_message_id loop
      perform atum_private.revoke_addressed_source(source_id,'assistant_retired',old.id);
    end loop;
  elsif tg_table_name='conversation_participants' then
    if atum.is_group_conversation(old.conversation_id) then
      if tg_op='UPDATE' and new.left_at is not distinct from old.left_at
        and new.membership_epoch is not distinct from old.membership_epoch then return new; end if;
      if not atum_private.try_lock_group_conversation(old.conversation_id) then
        raise exception 'temporarily_unavailable' using errcode='40001',detail='group_room_busy';
      end if;
      for source_id in select distinct j.source_message_id from atum.addressed_turn_jobs j
        where j.conversation_id=old.conversation_id and j.status in ('pending','processing')
          and ((old.participant_type='user' and j.user_id=old.user_id)
            or (old.participant_type='specialist' and j.specialist_id=old.specialist)) order by j.source_message_id loop
        perform atum_private.revoke_addressed_jobs(source_id,
          case when old.participant_type='specialist' then 'specialist_revoked' else 'membership_revoked' end,
          old.user_id,null,old.specialist);
      end loop;
    else
      if tg_op='UPDATE' and new.conversation_id=old.conversation_id and new.user_id is not distinct from old.user_id
        and new.participant_type=old.participant_type then return new; end if;
      perform atum_private.addressed_lock_conversation(old.conversation_id);
      for source_id in select distinct j.source_message_id from atum.addressed_turn_jobs j
        where j.conversation_id=old.conversation_id and j.status in ('pending','processing') order by j.source_message_id loop
        perform atum_private.revoke_addressed_source(source_id,'membership_revoked');
      end loop;
    end if;
  elsif tg_table_name='blocks' then
    for room_id in select distinct p.conversation_id from atum.conversation_participants p
      join atum.conversation_participants q on q.conversation_id=p.conversation_id
      where p.user_id=new.blocker_user_id and q.user_id=new.blocked_user_id
        and not atum.is_group_conversation(p.conversation_id) order by p.conversation_id loop
      perform atum_private.addressed_lock_conversation(room_id);
    end loop;
    for source_id in select distinct j.source_message_id from atum.addressed_turn_jobs j
      where j.status in ('pending','processing') and j.user_id in (new.blocker_user_id,new.blocked_user_id)
        and not atum.is_group_conversation(j.conversation_id)
        and atum.conversation_has_block(j.conversation_id,j.user_id) order by j.source_message_id loop
      perform atum_private.revoke_addressed_source(source_id,'conversation_blocked');
    end loop;
  elsif tg_table_name='account_memberships' then
    if new.status='active' and new.user_id is not distinct from old.user_id then return new; end if;
    for room_id in select distinct conversation_id from atum.addressed_turn_jobs
      where user_id=old.user_id and status in ('pending','processing') order by conversation_id loop
      perform atum_private.addressed_lock_conversation(room_id);
    end loop;
    for source_id in select distinct source_message_id from atum.addressed_turn_jobs
      where user_id=old.user_id and status in ('pending','processing') order by source_message_id loop
      perform atum_private.revoke_addressed_jobs(source_id,'membership_revoked',old.user_id);
    end loop;
  end if;
  if tg_op='DELETE' then return old; end if;
  return new;
end; $$;

create function atum_private.addressed_room_retired()
returns trigger language plpgsql security definer set search_path='' as $$
declare source_id uuid;
begin
  if new.retired_at is not null and new.retired_at is distinct from old.retired_at and new.kind='group' then
    if not atum_private.try_lock_group_conversation(new.id) then
      raise exception 'temporarily_unavailable' using errcode='40001',detail='group_room_busy';
    end if;
    for source_id in select distinct j.source_message_id from atum.addressed_turn_jobs j
      where j.conversation_id=new.id and j.status in ('pending','processing') order by j.source_message_id loop
      perform atum_private.revoke_addressed_source(source_id,'room_retired');
    end loop;
  end if;
  return new;
end; $$;
create trigger addressed_room_retired after update of retired_at on atum.conversations
  for each row execute function atum_private.addressed_room_retired();

-- Relinking and app disable/version changes terminally revoke old invocations.
-- Taking all affected rooms first prevents source -> room and cross-room cycles.
create function atum_private.addressed_app_authority_changed()
returns trigger language plpgsql security definer set search_path='' as $$
declare changed_app_id uuid; actor_id uuid; changed_installation_id uuid; room_id uuid; candidate record;
begin
  if tg_table_name='apps' then
    changed_app_id:=old.id;
    if (new.status,new.active_version_id,new.room_context_profile) is not distinct from
      (old.status,old.active_version_id,old.room_context_profile) then return new; end if;
  elsif tg_table_name='app_installations' then
    changed_app_id:=old.app_id; actor_id:=old.user_id; changed_installation_id:=old.id;
    if (new.status,new.link_epoch,new.user_id,new.subject_id) is not distinct from
      (old.status,old.link_epoch,old.user_id,old.subject_id) then return new; end if;
  elsif tg_table_name='app_subjects' then
    changed_app_id:=old.app_id; actor_id:=old.user_id;
    if (new.status,new.user_id,new.is_primary) is not distinct from (old.status,old.user_id,old.is_primary) then return new; end if;
  else
    changed_app_id:=old.app_id; changed_installation_id:=old.installation_id;
    if (new.authority_state,new.external_account_ref) is not distinct from (old.authority_state,old.external_account_ref) then return new; end if;
  end if;
  for room_id in select distinct j.conversation_id from atum.addressed_turn_jobs j
    where j.app_id=changed_app_id and j.actor_membership_epoch is not null and j.status in ('pending','processing')
      and (actor_id is null or j.user_id=actor_id)
      and (changed_installation_id is null or j.invocation_installation_id=changed_installation_id) order by j.conversation_id loop
    perform atum_private.addressed_lock_conversation(room_id);
  end loop;
  for candidate in select distinct j.source_message_id,j.user_id,j.specialist_id from atum.addressed_turn_jobs j
    where j.app_id=changed_app_id and j.actor_membership_epoch is not null and j.status in ('pending','processing')
      and (actor_id is null or j.user_id=actor_id)
      and (changed_installation_id is null or j.invocation_installation_id=changed_installation_id) order by j.source_message_id loop
    perform atum_private.revoke_addressed_jobs(candidate.source_message_id,
      case when tg_table_name='apps' then 'specialist_room_unsupported' else 'specialist_not_linked' end,
      candidate.user_id,null,candidate.specialist_id);
  end loop;
  return new;
end; $$;
create trigger addressed_app_authority_changed after update of status,active_version_id,room_context_profile on atum.apps
  for each row execute function atum_private.addressed_app_authority_changed();
create trigger addressed_installation_authority_changed after update of status,link_epoch,user_id,subject_id on atum.app_installations
  for each row execute function atum_private.addressed_app_authority_changed();
create trigger addressed_link_authority_changed after update of authority_state,external_account_ref on atum.app_account_links
  for each row execute function atum_private.addressed_app_authority_changed();
create trigger addressed_subject_authority_changed after update of status,user_id,is_primary on atum.app_subjects
  for each row execute function atum_private.addressed_app_authority_changed();

create function atum_private.addressed_room_rollback()
returns trigger language plpgsql security definer set search_path='' as $$
declare room_id uuid; source_id uuid;
begin
  if not new.addressing_enabled and old.addressing_enabled then
    for room_id in select distinct j.conversation_id from atum.addressed_turn_jobs j
      where j.actor_membership_epoch is not null and j.status in ('pending','processing') order by j.conversation_id loop
      perform atum_private.addressed_lock_conversation(room_id);
    end loop;
    for source_id in select distinct j.source_message_id from atum.addressed_turn_jobs j
      where j.actor_membership_epoch is not null and j.status in ('pending','processing') order by j.source_message_id loop
      perform atum_private.revoke_addressed_source(source_id,'group_addressing_unavailable');
    end loop;
  end if;
  return new;
end; $$;
create trigger addressed_room_rollback after update of addressing_enabled on atum_private.group_runtime_settings
  for each row execute function atum_private.addressed_room_rollback();

-- Extend only the group insert provenance boundary; preserve direct/anonymous safety.
create or replace function atum.enforce_message_safety()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  sender_user_id uuid;
  peer_user_ids uuid[];
  peer_user_id uuid;
  target_mode atum.conversation_mode;
  user_participant_count integer;
  specialist_participant_count integer;
  anonymous_settings_count integer;
  provenance atum.addressed_turn_jobs%rowtype;
begin
  if atum.is_group_conversation(new.conversation_id) then
    if not atum_private.try_lock_group_conversation(new.conversation_id) then
      raise exception 'temporarily_unavailable' using errcode='40001',detail='group_room_busy';
    end if;
    if tg_op='INSERT' then
      if new.forwarded_from_message_id is not null or new.kind<>'text' or new.payload is not null then
        raise exception 'group_media_unavailable' using errcode='55000';
      end if;
      if new.sender_type='user' then
        perform atum.group_assert_writable(new.sender_id::uuid,new.conversation_id);
      else
        select * into provenance from atum.addressed_turn_jobs j
          where j.id::text=new.metadata->>'addressed_job_id' and j.conversation_id=new.conversation_id
            and j.status='processing' and j.lease_token is not null and j.lease_expires_at>clock_timestamp()
            and j.actor_membership_epoch is not null and j.target_type=new.sender_type::text
            and coalesce(j.assistant_id::text,j.specialist_id)=new.sender_id
            and j.source_message_id=new.reply_to_message_id;
        if not found or not atum_private.addressed_job_valid(provenance) then
          raise exception 'group_target_delivery_unavailable' using errcode='55000';
        end if;
      end if;
    end if;
    return new;
  end if;
  if new.forwarded_from_message_id is not null and exists (select 1 from atum.messages m
    where m.id = new.forwarded_from_message_id and atum.is_group_conversation(m.conversation_id)) then
    raise exception 'group_forward_unavailable' using errcode = '55000';
  end if;
  select conversation.mode into target_mode
  from atum.conversations conversation
  where conversation.id = new.conversation_id;

  if target_mode is null then
    raise exception 'conversation not found' using errcode = '23503';
  end if;

  -- UPDATE coverage exists only to keep anonymous identity-bearing fields
  -- constrained after insert. Normal-message updates retain their established
  -- behavior and are not retroactively treated as new sends across a block.
  if tg_op = 'UPDATE' and target_mode = 'normal' then
    return new;
  end if;

  if target_mode = 'anonymous' and new.sender_type <> 'user' then
    raise exception 'anonymous conversations do not allow AI or specialist messages'
      using errcode = '22023';
  end if;

  if new.sender_type <> 'user' then
    return new;
  end if;

  if new.sender_id !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' then
    raise exception 'invalid user sender' using errcode = '22023';
  end if;
  sender_user_id := new.sender_id::uuid;

  if not exists (
    select 1
    from atum.conversation_participants participant
    where participant.conversation_id = new.conversation_id
      and participant.participant_type = 'user'
      and participant.user_id = sender_user_id
  ) then
    raise exception 'message sender is not a participant' using errcode = '42501';
  end if;

  select coalesce(array_agg(participant.user_id order by participant.user_id), '{}'::uuid[])
    into peer_user_ids
  from atum.conversation_participants participant
  where participant.conversation_id = new.conversation_id
    and participant.participant_type = 'user'
    and participant.user_id <> sender_user_id;

  foreach peer_user_id in array peer_user_ids loop
    perform pg_advisory_xact_lock(hashtextextended(
      least(sender_user_id::text, peer_user_id::text) || ':' ||
      greatest(sender_user_id::text, peer_user_id::text),
      0
    ));
  end loop;

  if atum.conversation_has_block(new.conversation_id, sender_user_id) then
    raise exception 'interaction_blocked' using errcode = 'P0001';
  end if;

  if new.forwarded_from_message_id is not null and exists (
    select 1
    from atum.messages source_message
    join atum.conversations source_conversation
      on source_conversation.id = source_message.conversation_id
    where source_message.id = new.forwarded_from_message_id
      and source_conversation.mode = 'anonymous'
  ) then
    raise exception 'anonymous messages cannot leave their conversation'
      using errcode = '22023';
  end if;

  if target_mode = 'anonymous' then
    select
      count(*) filter (where participant.participant_type = 'user'),
      count(*) filter (where participant.participant_type = 'specialist')
      into user_participant_count, specialist_participant_count
    from atum.conversation_participants participant
    where participant.conversation_id = new.conversation_id;

    select count(*) into anonymous_settings_count
    from atum.conversation_participant_settings settings
    where settings.conversation_id = new.conversation_id
      and settings.anon_key is not null;

    if user_participant_count <> 2 or specialist_participant_count <> 0
      or anonymous_settings_count <> 2
      or new.kind <> 'text'
      or new.payload is not null
      or new.forwarded_from_message_id is not null
      or coalesce(new.metadata, '{}'::jsonb) - 'client_message_id' - 'locale' <> '{}'::jsonb
    then
      raise exception 'invalid anonymous message' using errcode = '22023';
    end if;
  end if;

  return new;
end;
$$;

-- Add only public immutable attribution and canonical quote references to the
-- projection. Never publish the selected quote text or private authority IDs.
alter function atum.desktop_message_metadata_json(jsonb) rename to desktop_message_metadata_0088_json;
create function atum.desktop_message_metadata_json(source jsonb)
returns jsonb language sql immutable set search_path='' as $$
  select nullif(coalesce(atum.desktop_message_metadata_0088_json(source),'{}'::jsonb)
    ||case when jsonb_typeof(source->'specialist_identity')='object' then
      jsonb_build_object('specialist_identity',(select coalesce(jsonb_object_agg(key,value),'{}'::jsonb)
        from jsonb_each(source->'specialist_identity') where key in ('specialist','display_name','avatar','revision')))
      else '{}'::jsonb end
    ||case when jsonb_typeof(source->'quoted_message')='object' then
      jsonb_build_object('quoted_message',(select coalesce(jsonb_object_agg(key,value),'{}'::jsonb)
        from jsonb_each(source->'quoted_message') where key in ('message_id','source_version')))
      else '{}'::jsonb end,'{}'::jsonb);
$$;

-- Explicit service-only surfaces; private trigger and lock helpers stay private.
do $$
declare fn record;
begin
  for fn in select p.oid::regprocedure signature from pg_proc p join pg_namespace n on n.oid=p.pronamespace
    where (n.nspname,p.proname) in (
      ('atum_private','try_lock_group_conversation'),
      ('atum_private','addressed_lock_conversation'),
      ('atum_private','addressed_room_allowed'),
      ('atum_private','addressed_direct_job_valid'),
      ('atum_private','addressed_job_revocation_reason'),
      ('atum_private','addressed_job_valid'),
      ('atum','desktop_room_mention_targets'),
      ('atum_private','addressed_refresh_source'),
      ('atum','desktop_enqueue_room_addressed_message'),
      ('atum_private','claim_addressed_jobs'),
      ('atum','claim_addressed_turn_jobs'),
      ('atum','claim_addressed_room_jobs'),
      ('atum_private','lock_addressed_job'),
      ('atum','preflight_addressed_turn_job'),
      ('atum','fail_addressed_turn_job'),
      ('atum','persist_addressed_turn_reply'),
      ('atum_private','revoke_addressed_jobs'),
      ('atum_private','revoke_addressed_source'),
      ('atum_private','addressed_source_changed'),
      ('atum_private','addressed_authority_changed'),
      ('atum_private','addressed_room_retired'),
      ('atum_private','addressed_app_authority_changed'),
      ('atum_private','addressed_room_rollback'),
      ('atum','enforce_message_safety'),
      ('atum','desktop_message_metadata_json')) loop
    execute format('revoke all on function %s from public,anon,authenticated,service_role',fn.signature);
  end loop;
end; $$;
grant execute on function atum.desktop_room_mention_targets(uuid,uuid),
  atum.desktop_enqueue_room_addressed_message(uuid,uuid,uuid,text,text,jsonb,uuid,jsonb),
  atum.claim_addressed_room_jobs(integer,integer),atum.claim_addressed_turn_jobs(uuid,integer,integer),
  atum.preflight_addressed_turn_job(uuid,uuid),atum.fail_addressed_turn_job(uuid,uuid,text,boolean),
  atum.persist_addressed_turn_reply(uuid,uuid,uuid,text),atum.desktop_message_metadata_json(jsonb) to service_role;
