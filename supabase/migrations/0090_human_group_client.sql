-- G2 human-room projection/reporting. Creation remains disabled.
alter table atum.desktop_messaging_cursors drop constraint desktop_messaging_cursors_cursor_kind_check;
alter table atum.desktop_messaging_cursors add constraint desktop_messaging_cursors_cursor_kind_check
  check(cursor_kind in ('sync','conversations','messages','search','p2p_history','group_events'));
alter table atum.conversations add column group_revision bigint not null default 1 check(group_revision > 0);

create function atum_private.group_revision_changed()
returns trigger language plpgsql security definer set search_path='' as $$
begin
  update atum.conversations set group_revision=group_revision+1 where id=new.conversation_id;
  return new;
end; $$;
create trigger group_revision_changed after insert on atum.conversation_membership_events
  for each row execute function atum_private.group_revision_changed();

create function atum.desktop_group_capabilities()
returns jsonb language sql stable security definer set search_path='' as $$
  select jsonb_build_object('contract','atum.group-conversations/1',
    'creation_enabled',coalesce((select creation_enabled from atum_private.group_runtime_settings where singleton),false),
    'human_member_limit',32);
$$;

create function atum.desktop_group_detail(actor_user_id uuid,target_conversation_id uuid,
  before_created_at timestamptz default null,before_event_id uuid default null,requested_limit integer default 100)
returns jsonb language plpgsql security definer set search_path='' as $$
declare room atum.conversations%rowtype; viewer atum.conversation_participants%rowtype;
  members jsonb; events jsonb; state atum.conversation_personal_state%rowtype;
begin
  if (before_created_at is null)<>(before_event_id is null) or requested_limit is null or requested_limit not between 1 and 101 then
    raise exception 'invalid_request' using errcode='22023';
  end if;
  perform atum.lock_group_conversation(target_conversation_id);
  if not atum.desktop_is_conversation_member(actor_user_id,target_conversation_id) then
    raise exception 'forbidden' using errcode='42501';
  end if;
  select * into room from atum.conversations where id=target_conversation_id and kind='group';
  if not found then raise exception 'not_found' using errcode='P0001'; end if;
  select * into viewer from atum.conversation_participants p
    where p.conversation_id=room.id and p.user_id=actor_user_id and p.left_at is null;
  select coalesce(jsonb_agg(jsonb_build_object('user_id',p.user_id,
    'display_name',coalesce(nullif(h.display_name,''),nullif(p.display_name,''),h.handle,'Member'),
    'handle',coalesce(h.handle,''),'role',p.role,'membership_epoch',p.membership_epoch)
    order by p.created_at,p.id),'[]'::jsonb) into members
    from atum.conversation_participants p left join atum.handles h on h.user_id=p.user_id
    where p.conversation_id=room.id and p.participant_type='user' and p.left_at is null;
  select coalesce(jsonb_agg(to_jsonb(e) order by e.created_at desc,e.id desc),'[]'::jsonb) into events
    from (select source.id,source.conversation_id,source.actor_user_id,source.subject_user_id,source.specialist,source.kind,source.created_at,source.identity_snapshot
      from atum.conversation_membership_events source where source.conversation_id=room.id
        and (before_created_at is null or (source.created_at,source.id)<(before_created_at,before_event_id))
      order by source.created_at desc,source.id desc limit requested_limit) e;
  select * into state from atum.conversation_personal_state p where p.conversation_id=room.id and p.user_id=actor_user_id;
  return jsonb_build_object('group',jsonb_build_object('conversation_id',room.id,'title',room.title,
    'revision',room.group_revision,'retired_at',room.retired_at,'membership_epoch',viewer.membership_epoch,
    'members',members,'updated_at',room.updated_at),'events',events,
    'created_at',room.created_at,'read_state',jsonb_build_object('last_read_message_id',viewer.last_read_message_id,'read_at',viewer.read_at),
    'state',jsonb_build_object('pinned',state.pinned_at is not null,'muted',state.muted_at is not null,'archived',state.archived_at is not null));
end; $$;

create function atum.report_group_conversation(actor_user_id uuid,target_conversation_id uuid,
  client_operation_id uuid,target_member_user_id uuid,target_message_id uuid,
  requested_reason atum.report_reason,requested_note text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare request_body jsonb; replay jsonb; report_id uuid; reported uuid; source atum.messages%rowtype;
begin
  if (target_member_user_id is null)=(target_message_id is null) or requested_reason is null
    or char_length(coalesce(requested_note,''))>2000 then raise exception 'invalid_request' using errcode='22023'; end if;
  perform atum.group_assert_actor(actor_user_id);
  -- Reject outsiders before looking up evidence or taking another member's
  -- account locks. Repeat authorization under the room lock for departures.
  if not atum.desktop_is_conversation_member(actor_user_id,target_conversation_id)
    or not atum.is_group_conversation(target_conversation_id) then
    raise exception 'forbidden' using errcode='42501';
  end if;
  perform atum.lock_group_conversation(target_conversation_id);
  if not atum.desktop_is_conversation_member(actor_user_id,target_conversation_id) then
    raise exception 'forbidden' using errcode='42501';
  end if;
  request_body:=jsonb_build_object('conversation_id',target_conversation_id,'member_user_id',target_member_user_id,
    'message_id',target_message_id,'reason',requested_reason,'note',nullif(btrim(requested_note),''));
  replay:=atum.group_operation_replay(actor_user_id,client_operation_id,'group_report',request_body);
  if replay is not null then return replay; end if;
  -- A former author can still have an account FK. NOWAIT prevents a lock
  -- cycle with account deletion while this transaction owns the room lock.
  reported:=target_member_user_id;
  if target_message_id is not null then
    select * into source from atum.messages where id=target_message_id and conversation_id=target_conversation_id;
    if not found then raise exception 'invalid_request' using errcode='22023'; end if;
    if source.sender_type='user' and source.sender_id ~* '^[0-9a-f-]{36}$' then reported:=source.sender_id::uuid; end if;
  end if;
  begin
    perform id from auth.users where id=reported for key share nowait;
    if not found then reported:=null; end if;
  exception when lock_not_available then
    raise exception 'temporarily_unavailable' using errcode='40001';
  end;
  if reported=actor_user_id or (target_member_user_id is not null and not atum.is_active_conversation_member(target_member_user_id,target_conversation_id)) then
    raise exception 'invalid_request' using errcode='22023';
  end if;
  if target_message_id is not null then
    perform id from atum.messages where id=target_message_id and conversation_id=target_conversation_id for key share;
    if not found then raise exception 'invalid_request' using errcode='22023'; end if;
  end if;
  insert into atum.reports(client_report_id,reporter_user_id,reported_user_id,conversation_id,message_id,reason,note,auto_blocked)
    values(client_operation_id,actor_user_id,reported,target_conversation_id,target_message_id,requested_reason,nullif(btrim(requested_note),''),false)
    returning id into report_id;
  return atum.group_operation_commit(actor_user_id,client_operation_id,'group_report',request_body,
    jsonb_build_object('conversation_id',target_conversation_id,'report_id',report_id,'replayed',false,'blocked',false));
end; $$;

create function atum.desktop_sync_v2(actor_user_id uuid,requested_cursor uuid,requested_limit integer,include_groups boolean)
returns jsonb language plpgsql security definer set search_path='' as $$
declare result jsonb; position jsonb; filtered jsonb;
begin
  if include_groups is null then raise exception 'invalid_request' using errcode='22023'; end if;
  if requested_cursor is not null then
    select c.position into position from atum.desktop_messaging_cursors c
      where c.token=requested_cursor and c.user_id=actor_user_id and c.cursor_kind='sync' and c.expires_at>now();
    if not found or coalesce(position->>'group_contract','0')<>(case when include_groups then '1' else '0' end) then
      raise exception 'sync_cursor_expired' using errcode='P0001';
    end if;
  end if;
  result:=atum.desktop_sync(actor_user_id,requested_cursor,requested_limit);
  update atum.desktop_messaging_cursors set position=desktop_messaging_cursors.position || jsonb_build_object('group_contract',case when include_groups then '1' else '0' end)
    where token=(result->>'next_cursor_token')::uuid and user_id=actor_user_id;
  if not include_groups then
    select coalesce(jsonb_agg(change),'[]'::jsonb) into filtered from jsonb_array_elements(result->'changes') change
      where not atum.is_group_conversation((change->>'conversation_id')::uuid);
    result:=jsonb_set(result,'{changes}',filtered);
  end if;
  return result;
end; $$;

revoke all on function atum_private.group_revision_changed() from public,anon,authenticated,service_role;
revoke all on function atum.desktop_group_capabilities() from public,anon,authenticated,service_role;
revoke all on function atum.desktop_group_detail(uuid,uuid,timestamptz,uuid,integer) from public,anon,authenticated,service_role;
revoke all on function atum.report_group_conversation(uuid,uuid,uuid,uuid,uuid,atum.report_reason,text) from public,anon,authenticated,service_role;
revoke all on function atum.desktop_sync_v2(uuid,uuid,integer,boolean) from public,anon,authenticated,service_role;
grant execute on function atum.desktop_group_capabilities(), atum.desktop_group_detail(uuid,uuid,timestamptz,uuid,integer),
  atum.report_group_conversation(uuid,uuid,uuid,uuid,uuid,atum.report_reason,text),atum.desktop_sync_v2(uuid,uuid,integer,boolean) to service_role;

create function atum.desktop_search_messages_v2(
  actor_user_id uuid,
  search_query text,
  target_conversation_id uuid,
  target_kind text,
  after_created_at timestamptz,
  after_message_id uuid,
  requested_limit integer,
  include_groups boolean
)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(jsonb_agg(jsonb_build_object(
    'message', atum.desktop_message_json(result.id),
    'match', case when result.content_match then
      jsonb_build_object('field', 'content', 'query', search_query)
    else jsonb_build_object(
      'field', 'filename', 'query', search_query,
      'attachment_ids', result.filename_attachment_ids
    ) end
  ) order by result.created_at desc, result.id desc), '[]'::jsonb)
  from (
    select message.id, message.created_at,
      to_tsvector('simple'::regconfig, message.content)
        @@ plainto_tsquery('simple'::regconfig, search_query) as content_match,
      coalesce((select jsonb_agg(attachment.id order by attachment.id)
        from atum.messaging_attachments attachment
        where attachment.message_id = message.id and attachment.status = 'ready'
          and lower(attachment.filename) like '%' || lower(search_query) || '%'), '[]'::jsonb)
        as filename_attachment_ids
    from atum.messages message
    where message.recalled_at is null
      and (coalesce(include_groups,false) or not atum.is_group_conversation(message.conversation_id))
      and atum.desktop_is_conversation_member(actor_user_id, message.conversation_id)
      and (target_conversation_id is null or message.conversation_id = target_conversation_id)
      and (target_kind is null or message.kind = target_kind)
      and (
        to_tsvector('simple'::regconfig, message.content)
          @@ plainto_tsquery('simple'::regconfig, search_query)
        or exists (
          select 1 from atum.messaging_attachments attachment
          where attachment.message_id = message.id and attachment.status = 'ready'
            and lower(attachment.filename) like '%' || lower(search_query) || '%'
        )
      )
      and (after_created_at is null or (message.created_at, message.id) < (after_created_at, after_message_id))
    order by message.created_at desc, message.id desc
    limit requested_limit
  ) result;
$$;

revoke all on function atum.desktop_search_messages_v2(uuid,text,uuid,text,timestamptz,uuid,integer,boolean) from public,anon,authenticated,service_role;
grant execute on function atum.desktop_search_messages_v2(uuid,text,uuid,text,timestamptz,uuid,integer,boolean) to service_role;
