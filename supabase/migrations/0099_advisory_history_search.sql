-- Bounded canonical history source for the existing Hermes session_search tool.
-- References are navigation hints, never grants. Every read authorizes anew.
create function atum_private.advisory_history_reference(value jsonb)
returns text language sql immutable set search_path='' as $$
  select 'atum-advisory:' || rtrim(translate(replace(encode(convert_to(value::text,'UTF8'),'base64'),E'\n',''),'+/','-_'),'=');
$$;
revoke all on function atum_private.advisory_history_reference(jsonb) from public,anon,authenticated,service_role;

create function atum.desktop_private_advisory_search(
  actor_user_id uuid, target_assistant_id uuid, target_conversation_id uuid default null,
  query_text text default '', reference text default null, requested_limit integer default 3
) returns jsonb language plpgsql security definer set search_path='' as $$
declare
  token jsonb; base jsonb; room atum.conversations%rowtype; item record; hit record; candidate_room record;
  candidate jsonb; messages jsonb; results jsonb := '[]'::jsonb; response jsonb;
  message_value jsonb; encoded text; term text := btrim(regexp_replace(coalesce(query_text,''),'[[:cntrl:]]',' ','g'));
  start_at integer := 0; next_at integer; total integer; taken integer := 0;
  room_limit integer := greatest(1,least(coalesce(requested_limit,3),5));
  last_room uuid; last_match timestamptz; read_room uuid; next_ref text; previous_ref text; read_ref text;
  mode text := 'd'; search_query tsquery;
begin
  perform atum.group_assert_actor(actor_user_id);
  if not coalesce((select enabled from atum_private.private_advisory_runtime_settings where singleton),false) then
    return jsonb_build_object('status','unavailable','results','[]'::jsonb);
  end if;
  -- Lock the identity row through source return, so retirement cannot race a read.
  perform 1 from atum.assistants where id=target_assistant_id and owner_user_id=actor_user_id and status='active' for share;
  if not found or char_length(term)>500 then
    return jsonb_build_object('status','denied','results','[]'::jsonb);
  end if;
  if reference is not null then
    if char_length(reference)>4110 or reference !~ '^atum-advisory:[A-Za-z0-9_-]+$' then
      return jsonb_build_object('status','denied','results','[]'::jsonb);
    end if;
    begin
      encoded:=translate(substr(reference,15),'-_','+/');
      token:=convert_from(decode(rpad(encoded,((length(encoded)+3)/4)*4,'='),'base64'),'UTF8')::jsonb;
      if jsonb_typeof(token)<>'object' or token->>'v' is distinct from '1'
        or token->>'o' is distinct from actor_user_id::text
        or token->>'a' is distinct from target_assistant_id::text
        or token->>'s' is distinct from target_conversation_id::text
        or token->>'k' not in ('r','d') or token->>'k' is null
        or jsonb_typeof(token->'q') is distinct from 'string' or char_length(token->>'q')>500 then
        return jsonb_build_object('status','denied','results','[]'::jsonb);
      end if;
      term:=token->>'q'; mode:=token->>'k';
      if mode='r' then
        read_room:=(token->>'c')::uuid; start_at:=(token->>'i')::integer;
        if read_room is null or start_at is null or start_at<0 or start_at>1000000000
          or token->>'r' is null or token->>'x' is null then
          return jsonb_build_object('status','denied','results','[]'::jsonb);
        end if;
      else
        last_room:=(token->>'l')::uuid; last_match:=(token->>'t')::timestamptz;
        if last_room is null or last_match is null then
          return jsonb_build_object('status','denied','results','[]'::jsonb);
        end if;
      end if;
    exception when others then
      return jsonb_build_object('status','denied','results','[]'::jsonb);
    end;
  end if;
  base:=jsonb_build_object('v',1,'o',actor_user_id,'a',target_assistant_id,'s',target_conversation_id,'q',term);
  if mode='r' then
    if target_conversation_id is not null and read_room<>target_conversation_id then
      return jsonb_build_object('status','denied','results','[]'::jsonb);
    end if;
    perform atum_private.private_advisory_assert_owner(actor_user_id,read_room);
    select * into room from atum.conversations where id=read_room;
    if not exists(select 1 from atum.private_advisory_advisors where conversation_id=read_room
      and assistant_id=target_assistant_id and target_type='assistant' and removed_at is null) then
      return jsonb_build_object('status','denied','results','[]'::jsonb);
    end if;
    if token->>'r' is distinct from room.audience_revision::text or token->>'x' is distinct from room.advisory_context_revision::text then
      return jsonb_build_object('status','stale','results','[]'::jsonb);
    end if;
    -- Rebuild navigation from validated fields. Untrusted extra cursor fields
    -- and the discovery query must not inflate every read window's metadata.
    token:=jsonb_build_object('v',1,'o',actor_user_id,'a',target_assistant_id,'s',target_conversation_id,
      'q','','k','r','c',room.id,'r',room.audience_revision,'x',room.advisory_context_revision,'i',start_at);
    read_ref:=atum_private.advisory_history_reference(token);
    select count(*)::integer into total from atum.messages where conversation_id=read_room and recalled_at is null;
    messages:='[]'::jsonb; next_at:=start_at;
    if start_at>0 then previous_ref:=atum_private.advisory_history_reference(token||jsonb_build_object('i',greatest(0,start_at-6))); end if;
    candidate:=jsonb_build_object('session_id',read_ref,'conversation_id',room.id,'title',left(room.title,80),
      'audience_revision',room.audience_revision,'context_revision',room.advisory_context_revision,'messages',messages);
    for item in select m.* from atum.messages m where m.conversation_id=read_room and m.recalled_at is null
      order by m.created_at,m.id offset start_at limit 12
    loop
      message_value:=jsonb_build_object('id',item.id,'version',item.version,'created_at',item.created_at,
        'speaker',jsonb_build_object('kind',case when item.sender_type in ('user','human') then 'owner' else item.sender_type::text end,'id',item.sender_id),
        'text',left(atum_private.private_advisory_context_text(item.content),2200),
        'truncated',char_length(item.content)>2200);
      next_ref:=case when next_at+1<total then atum_private.advisory_history_reference(token||jsonb_build_object('i',next_at+1)) else null end;
      response:=jsonb_build_object('status','ok','results',jsonb_build_array(candidate||jsonb_build_object('messages',messages||jsonb_build_array(message_value))),
        'next_reference',next_ref,'previous_reference',previous_ref);
      -- Reserve room for consumer source attribution; bound metadata as well as text.
      if char_length(response::text)>5800 and messages<>'[]'::jsonb then exit; end if;
      while char_length(response::text)>5800 loop
        if char_length(message_value->>'text')=0 then
          return jsonb_build_object('status','unavailable','results','[]'::jsonb);
        end if;
        message_value:=message_value||jsonb_build_object('text',left(message_value->>'text',char_length(message_value->>'text')/2),'truncated',true);
        response:=jsonb_build_object('status','ok','results',jsonb_build_array(candidate||jsonb_build_object('messages',jsonb_build_array(message_value))),
          'next_reference',next_ref,'previous_reference',previous_ref);
      end loop;
      messages:=messages||jsonb_build_array(message_value); next_at:=next_at+1;
    end loop;
    next_ref:=case when next_at<total then atum_private.advisory_history_reference(token||jsonb_build_object('i',next_at)) else null end;
    return jsonb_build_object('status',case when messages='[]'::jsonb then 'empty' else 'ok' end,
      'results',case when messages='[]'::jsonb then '[]'::jsonb else jsonb_build_array(candidate||jsonb_build_object('messages',messages)) end,
      'next_reference',next_ref,'previous_reference',previous_ref);
  end if;

  search_query:=plainto_tsquery('simple',term);
  if target_conversation_id is not null then
    perform atum_private.private_advisory_assert_owner(actor_user_id,target_conversation_id);
    if not exists(select 1 from atum.private_advisory_advisors where conversation_id=target_conversation_id
      and assistant_id=target_assistant_id and target_type='assistant' and removed_at is null) then
      return jsonb_build_object('status','denied','results','[]'::jsonb);
    end if;
  end if;
  for candidate_room in select c.*, newest.created_at as match_at from atum.conversations c
    join atum.private_advisory_advisors a on a.conversation_id=c.id and a.assistant_id=target_assistant_id and a.target_type='assistant' and a.removed_at is null
    join atum.conversation_participants p on p.conversation_id=c.id and p.user_id=actor_user_id and p.role='owner' and p.left_at is null
    cross join lateral (select m.created_at from atum.messages m
      where m.conversation_id=c.id and m.recalled_at is null
        and (term='' or to_tsvector('simple',m.content) @@ search_query)
      order by m.created_at desc,m.id desc limit 1) newest
    where c.context_mode='private_advisory' and c.retired_at is null and c.user_id=actor_user_id
      and (target_conversation_id is null or c.id=target_conversation_id)
      and (last_room is null or (newest.created_at,c.id)<(last_match,last_room))
    order by newest.created_at desc,c.id desc limit room_limit+1
  loop
    if taken=room_limit then
      next_ref:=atum_private.advisory_history_reference(base||jsonb_build_object('k','d','l',last_room,'t',last_match)); exit;
    end if;
    perform atum_private.private_advisory_assert_owner(actor_user_id,candidate_room.id);
    -- Re-read after acquiring the same room lock used by source/roster changes.
    select * into room from atum.conversations where id=candidate_room.id;
    if not exists(select 1 from atum.private_advisory_advisors where conversation_id=room.id
      and assistant_id=target_assistant_id and target_type='assistant' and removed_at is null) then
      return jsonb_build_object('status','denied','results','[]'::jsonb);
    end if;
    select m.* into hit from atum.messages m where m.conversation_id=room.id and m.recalled_at is null
      and (term='' or to_tsvector('simple',m.content) @@ search_query) order by m.created_at desc,m.id desc limit 1;
    if not found then continue; end if;
    select greatest(0,count(*)::integer-3) into start_at from atum.messages m where m.conversation_id=room.id
      and m.recalled_at is null and (m.created_at,m.id)<(hit.created_at,hit.id);
    read_ref:=atum_private.advisory_history_reference(base||jsonb_build_object('q','','k','r','c',room.id,'r',room.audience_revision,'x',room.advisory_context_revision,'i',start_at));
    candidate:=jsonb_build_object('session_id',read_ref,'conversation_id',room.id,'title',left(room.title,80),
      'audience_revision',room.audience_revision,'context_revision',room.advisory_context_revision,
      'messages',jsonb_build_array(jsonb_build_object('id',hit.id,'version',hit.version,'created_at',hit.created_at,
        'speaker',jsonb_build_object('kind',case when hit.sender_type in ('user','human') then 'owner' else hit.sender_type::text end,'id',hit.sender_id),
        'text',left(atum_private.private_advisory_context_text(hit.content),400),'truncated',char_length(hit.content)>400)));
    -- If a large query/reference consumes the budget, continue from the last
    -- included room rather than dropping the first unreturned candidate.
    response:=jsonb_build_object('status','ok','results',results||jsonb_build_array(candidate),
      'next_reference',atum_private.advisory_history_reference(base||jsonb_build_object('k','d','l',room.id,'t',candidate_room.match_at)));
    if char_length(response::text)>5800 and results<>'[]'::jsonb then
      next_ref:=atum_private.advisory_history_reference(base||jsonb_build_object('k','d','l',last_room,'t',last_match)); exit;
    end if;
    while char_length(response::text)>5800 loop
      if char_length(candidate#>>'{messages,0,text}')=0 then
        return jsonb_build_object('status','unavailable','results','[]'::jsonb);
      end if;
      candidate:=jsonb_set(candidate,'{messages,0,text}',to_jsonb(left(candidate#>>'{messages,0,text}',char_length(candidate#>>'{messages,0,text}')/2)));
      candidate:=jsonb_set(candidate,'{messages,0,truncated}','true'::jsonb);
      response:=jsonb_build_object('status','ok','results',jsonb_build_array(candidate),
        'next_reference',atum_private.advisory_history_reference(base||jsonb_build_object('k','d','l',room.id,'t',candidate_room.match_at)));
    end loop;
    results:=results||jsonb_build_array(candidate); taken:=taken+1; last_room:=room.id; last_match:=candidate_room.match_at;
  end loop;
  return jsonb_build_object('status',case when results='[]'::jsonb then 'empty' else 'ok' end,
    'results',results,'next_reference',next_ref,'previous_reference',null);
exception when insufficient_privilege then
  return jsonb_build_object('status','denied','results','[]'::jsonb);
end; $$;
revoke all on function atum.desktop_private_advisory_search(uuid,uuid,uuid,text,text,integer) from public,anon,authenticated;
grant execute on function atum.desktop_private_advisory_search(uuid,uuid,uuid,text,text,integer) to service_role;
