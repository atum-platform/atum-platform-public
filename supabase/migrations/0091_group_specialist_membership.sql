-- G3 group-specialist membership. Human G1/G2 contracts remain byte-stable;
-- addressing itself remains disabled until the following lifecycle migration.

alter table atum_private.group_runtime_settings
  add column addressing_enabled boolean not null default false;

alter table atum.apps
  add column room_context_profile text,
  add column room_avatar text not null default '';
alter table atum.apps add constraint apps_room_context_profile_check
  check (room_context_profile is null or room_context_profile = 'atum.turn-room/1');

-- A capability is not rollout enablement. Moon is the only currently profiled
-- app; other registered apps can still be members and report an explicit state.
update atum.apps
set room_context_profile = 'atum.turn-room/1', room_avatar = '☾'
where slug = 'moon';

-- Group rows use the same immutable participant identity and epoch semantics as
-- human rows. G1's initial non-human rejection was a rollout gate, not a
-- permanent shape invariant.
create or replace function atum.enforce_group_participant_shape()
returns trigger language plpgsql security definer set search_path = '' as $$
declare room_kind atum.conversation_kind;
begin
  if tg_op = 'UPDATE' and exists(select 1 from atum.conversations c
      where c.id in (new.conversation_id,old.conversation_id) and c.kind = 'group')
      and (new.conversation_id, new.participant_type, new.user_id, new.specialist)
      is distinct from (old.conversation_id, old.participant_type, old.user_id, old.specialist) then
    raise exception 'membership_identity_immutable' using errcode = '42501';
  end if;
  select kind into room_kind from atum.conversations where id = new.conversation_id;
  if room_kind <> 'group' and (new.role <> 'member' or new.left_at is not null or new.membership_epoch <> 1) then
    raise exception 'invalid_non_group_membership' using errcode = '23514';
  end if;
  if new.role = 'owner' and new.participant_type <> 'user' then
    raise exception 'group_owner_must_be_human' using errcode = '23514';
  end if;
  if tg_op = 'INSERT' then
    new.membership_epoch := 1;
  elsif new.left_at is distinct from old.left_at then
    new.membership_epoch := old.membership_epoch + 1;
  else
    new.membership_epoch := old.membership_epoch;
  end if;
  return new;
end; $$;

-- Specialist reports retain their canonical public slug when an app changes
-- state or leaves a room. It is deliberately not a live foreign key.
alter table atum.reports add column reported_specialist text;
alter table atum.reports add constraint reports_one_reported_subject_check
  check (reported_user_id is null or reported_specialist is null);

create or replace function atum.enforce_report_evidence_immutability()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if new.id is distinct from old.id
    or new.client_report_id is distinct from old.client_report_id
    or new.reason is distinct from old.reason
    or new.note is distinct from old.note
    or new.auto_blocked is distinct from old.auto_blocked
    or new.created_at is distinct from old.created_at
    or new.reported_specialist is distinct from old.reported_specialist
  then
    raise exception 'report evidence is immutable' using errcode = '22023';
  end if;
  if (new.reporter_user_id is distinct from old.reporter_user_id
      and not (old.reporter_user_id is not null and new.reporter_user_id is null))
    or (new.reported_user_id is distinct from old.reported_user_id
      and not (old.reported_user_id is not null and new.reported_user_id is null))
    or (new.conversation_id is distinct from old.conversation_id
      and not (old.conversation_id is not null and new.conversation_id is null))
    or (new.message_id is distinct from old.message_id
      and not (old.message_id is not null and new.message_id is null))
  then
    raise exception 'report evidence references are immutable' using errcode = '22023';
  end if;
  return new;
end; $$;

create function atum.group_specialist_catalog()
returns jsonb language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(jsonb_build_object(
    'specialist', app.slug,
    'display_name', app.display_name,
    'avatar', app.room_avatar,
    'room_supported', coalesce(app.room_context_profile = 'atum.turn-room/1', false)
  ) order by app.slug), '[]'::jsonb)
  from atum.apps app
  where app.status = 'active' and app.slug not in ('troly', 'legacy');
$$;

-- This is intentionally service-only: link authority must never be resolved
-- from a client claim. Unavailable/corrupt resolver states are errors, not an
-- empty specialist projection.
create function atum.group_specialist_availability(actor_user_id uuid, target_specialist text)
returns text language plpgsql stable security definer set search_path = '' as $$
declare app atum.apps%rowtype; link_state jsonb; resolved_state text;
begin
  select * into app from atum.apps
    where slug = lower(btrim(target_specialist)) and slug not in ('troly', 'legacy');
  if not found then
    raise exception 'specialist_not_registered' using errcode = 'P0001';
  end if;
  if app.status<>'active' or app.room_context_profile is distinct from 'atum.turn-room/1' then
    return 'specialist_room_unsupported';
  end if;
  link_state := atum_private.app_link_state(actor_user_id, app.id);
  resolved_state := link_state ->> 'state';
  if resolved_state = 'linked' then return 'available'; end if;
  if resolved_state in ('never_linked', 'unlinked')
    or (resolved_state = 'unavailable' and link_state ->> 'reason' = 'membership_inactive') then
    return 'specialist_not_linked';
  end if;
  raise exception 'specialist_link_state_invalid' using errcode = 'P0001',
    detail = coalesce(link_state ->> 'reason', resolved_state, 'missing_state');
end; $$;

create function atum.group_record_specialist_event(
  target_conversation_id uuid,
  actor_user_id uuid,
  target_specialist text,
  event_kind text,
  target_display_name text,
  target_avatar text
)
returns uuid language plpgsql security definer set search_path = '' as $$
declare event_id uuid;
begin
  insert into atum.conversation_membership_events(
    conversation_id, actor_user_id, specialist, kind, identity_snapshot
  ) values (
    target_conversation_id, actor_user_id, target_specialist, event_kind,
    jsonb_build_object('display_name', coalesce(target_display_name, ''), 'avatar', coalesce(target_avatar, ''))
  ) returning id into event_id;
  update atum.conversations set updated_at = clock_timestamp() where id = target_conversation_id;
  return event_id;
end; $$;

create function atum.group_mutate_specialist(
  actor_user_id uuid,
  target_conversation_id uuid,
  target_specialist text,
  client_operation_id uuid,
  mutation_kind text
)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  normalized_specialist text;
  request_body jsonb;
  replay jsonb;
  app atum.apps%rowtype;
  participant atum.conversation_participants%rowtype;
  event_id uuid;
begin
  normalized_specialist := lower(btrim(target_specialist));
  if normalized_specialist is null or normalized_specialist = ''
    or mutation_kind not in ('member_added', 'member_removed') then
    raise exception 'invalid_request' using errcode = '22023';
  end if;
  -- Match G1's account -> operation -> room lock order.
  perform atum.group_assert_actor(actor_user_id);
  request_body := jsonb_build_object('conversation_id', target_conversation_id, 'specialist', normalized_specialist);
  replay := atum.group_operation_replay(actor_user_id, client_operation_id, mutation_kind || '_specialist', request_body);
  if replay is not null then return replay; end if;
  perform atum.lock_group_conversation(target_conversation_id);
  if not exists (
    select 1 from atum.conversations room join atum.conversation_participants owner
      on owner.conversation_id = room.id
    where room.id = target_conversation_id and room.kind = 'group' and room.retired_at is null
      and owner.participant_type = 'user' and owner.user_id = actor_user_id
      and owner.role = 'owner' and owner.left_at is null
  ) then
    if exists(select 1 from atum.conversations room where room.id = target_conversation_id and room.retired_at is not null) then
      raise exception 'group_retired' using errcode = '55000';
    end if;
    raise exception 'forbidden' using errcode = '42501';
  end if;
  select * into participant from atum.conversation_participants p
    where p.conversation_id = target_conversation_id and p.participant_type = 'specialist'
      and p.specialist = normalized_specialist for update;
  if mutation_kind = 'member_added' then
    select * into app from atum.apps
      where slug = normalized_specialist and status = 'active' and slug not in ('troly', 'legacy');
    if not found then raise exception 'specialist_not_registered' using errcode = 'P0001'; end if;
    if participant.id is not null and participant.left_at is null then
      return atum.group_operation_commit(actor_user_id, client_operation_id, mutation_kind || '_specialist', request_body,
        jsonb_build_object('conversation_id', target_conversation_id, 'specialist', normalized_specialist, 'replayed', false));
    end if;
    if participant.id is null then
      insert into atum.conversation_participants(conversation_id, participant_type, specialist, display_name)
        values(target_conversation_id, 'specialist', normalized_specialist, app.display_name);
    else
      update atum.conversation_participants set left_at = null, role = 'member', display_name = app.display_name
        where id = participant.id;
    end if;
    if (select count(*) from atum.conversation_participants p where p.conversation_id = target_conversation_id
        and p.participant_type = 'specialist' and p.left_at is null) > 4 then
      raise exception 'specialist_member_limit' using errcode = '22023';
    end if;
    event_id := atum.group_record_specialist_event(target_conversation_id, actor_user_id, normalized_specialist,
      'member_added', app.display_name, app.room_avatar);
  else
    if participant.id is null or participant.left_at is not null then
      raise exception 'not_found' using errcode = 'P0001';
    end if;
    select * into app from atum.apps where slug = normalized_specialist;
    update atum.conversation_participants set left_at = clock_timestamp() where id = participant.id;
    event_id := atum.group_record_specialist_event(target_conversation_id, actor_user_id, normalized_specialist,
      'member_removed', coalesce(app.display_name, participant.display_name, normalized_specialist), coalesce(app.room_avatar, ''));
  end if;
  return atum.group_operation_commit(actor_user_id, client_operation_id, mutation_kind || '_specialist', request_body,
    jsonb_build_object('conversation_id', target_conversation_id, 'specialist', normalized_specialist,
      'event_id', event_id, 'replayed', false));
end; $$;

create function atum.add_group_specialist(actor_user_id uuid, target_conversation_id uuid, target_specialist text, client_operation_id uuid)
returns jsonb language sql security definer set search_path = '' as $$
  select atum.group_mutate_specialist(actor_user_id, target_conversation_id, target_specialist, client_operation_id, 'member_added');
$$;

create function atum.remove_group_specialist(actor_user_id uuid, target_conversation_id uuid, target_specialist text, client_operation_id uuid)
returns jsonb language sql security definer set search_path = '' as $$
  select atum.group_mutate_specialist(actor_user_id, target_conversation_id, target_specialist, client_operation_id, 'member_removed');
$$;

create function atum.create_group_with_specialists(
  actor_user_id uuid,
  requested_title text,
  member_user_ids uuid[],
  specialist_ids text[],
  client_operation_id uuid
)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  normalized_members uuid[];
  normalized_specialists text[];
  specialist_id text;
  request_body jsonb;
  replay jsonb;
  group_result jsonb;
  child_result jsonb;
  event_ids jsonb := '[]'::jsonb;
begin
  if member_user_ids is null or cardinality(member_user_ids) not between 1 and 31
    or array_position(member_user_ids, null) is not null
    or actor_user_id = any(member_user_ids)
    or specialist_ids is null or cardinality(specialist_ids) not between 0 and 4
    or array_position(specialist_ids, null) is not null then
    raise exception 'invalid_request' using errcode = '22023';
  end if;
  select array_agg(distinct candidate order by candidate) into normalized_members from unnest(member_user_ids) candidate;
  if cardinality(normalized_members) <> cardinality(member_user_ids) then
    raise exception 'invalid_request' using errcode = '22023';
  end if;
  select coalesce(array_agg(distinct lower(btrim(candidate)) order by lower(btrim(candidate))), '{}'::text[]) into normalized_specialists
    from unnest(specialist_ids) candidate;
  if cardinality(normalized_specialists) <> cardinality(specialist_ids)
    or exists(select 1 from unnest(normalized_specialists) candidate where candidate = '') then
    raise exception 'invalid_request' using errcode = '22023';
  end if;
  perform atum.group_assert_actor(actor_user_id);
  request_body := jsonb_build_object('title', btrim(requested_title), 'members', normalized_members, 'specialists', normalized_specialists);
  replay := atum.group_operation_replay(actor_user_id, client_operation_id, 'create_group_with_specialists', request_body);
  if replay is not null then return replay; end if;
  -- Validate all app admissions before child creation so this is all-or-nothing.
  if exists(select 1 from unnest(normalized_specialists) candidate
      where not exists(select 1 from atum.apps app where app.slug = candidate and app.status = 'active'
        and app.slug not in ('troly', 'legacy'))) then
    raise exception 'specialist_not_registered' using errcode = 'P0001';
  end if;
  group_result := atum.create_group_conversation(actor_user_id, requested_title, normalized_members, gen_random_uuid());
  foreach specialist_id in array normalized_specialists loop
    child_result := atum.add_group_specialist(actor_user_id, (group_result ->> 'conversation_id')::uuid, specialist_id, gen_random_uuid());
    event_ids := event_ids || jsonb_build_array(child_result -> 'event_id');
  end loop;
  return atum.group_operation_commit(actor_user_id, client_operation_id, 'create_group_with_specialists', request_body,
    jsonb_build_object('conversation_id', group_result ->> 'conversation_id', 'event_id', group_result ->> 'event_id',
      'specialist_event_ids', event_ids, 'specialists', normalized_specialists, 'replayed', false));
end; $$;

create function atum.desktop_group_addressing_capabilities()
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'contract', 'atum.group-addressing/1',
    'enabled', coalesce((select addressing_enabled from atum_private.group_runtime_settings where singleton), false),
    'mention_cardinality', 8,
    'quote_limit', 4000,
    'specialist_member_limit', 4,
    'specialist_catalog', atum.group_specialist_catalog()
  );
$$;

create function atum.desktop_group_detail_v2(actor_user_id uuid, target_conversation_id uuid,
  before_created_at timestamptz default null, before_event_id uuid default null, requested_limit integer default 100)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare base jsonb; specialists jsonb;
begin
  base := atum.desktop_group_detail(actor_user_id, target_conversation_id,
    before_created_at, before_event_id, requested_limit);
  select coalesce(jsonb_agg(jsonb_build_object(
    'specialist', participant.specialist,
    'display_name', coalesce(app.display_name, participant.display_name, participant.specialist),
    'avatar', coalesce(app.room_avatar, ''),
    'membership_epoch', participant.membership_epoch,
    'availability', atum.group_specialist_availability(actor_user_id, participant.specialist)
  ) order by participant.created_at, participant.id), '[]'::jsonb) into specialists
  from atum.conversation_participants participant
  left join atum.apps app on app.slug = participant.specialist
  where participant.conversation_id = target_conversation_id and participant.participant_type = 'specialist'
    and participant.left_at is null;
  return jsonb_set(base, '{group,specialists}', specialists, true)
    || jsonb_build_object('specialist_catalog', atum.group_specialist_catalog());
end; $$;

create function atum.report_group_specialist(actor_user_id uuid, target_conversation_id uuid,
  client_operation_id uuid, target_specialist text, requested_reason atum.report_reason, requested_note text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare normalized_specialist text; request_body jsonb; replay jsonb; report_id uuid;
begin
  normalized_specialist := lower(btrim(target_specialist));
  if normalized_specialist is null or normalized_specialist = '' or requested_reason is null
    or char_length(coalesce(requested_note, '')) > 2000 then
    raise exception 'invalid_request' using errcode = '22023';
  end if;
  perform atum.group_assert_actor(actor_user_id);
  -- Authorize before inspecting specialist evidence; repeat under the room lock.
  if not atum.desktop_is_conversation_member(actor_user_id, target_conversation_id)
    or not atum.is_group_conversation(target_conversation_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  perform atum.lock_group_conversation(target_conversation_id);
  if not atum.desktop_is_conversation_member(actor_user_id, target_conversation_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  request_body := jsonb_build_object('conversation_id', target_conversation_id, 'specialist', normalized_specialist,
    'reason', requested_reason, 'note', nullif(btrim(requested_note), ''));
  replay := atum.group_operation_replay(actor_user_id, client_operation_id, 'group_specialist_report', request_body);
  if replay is not null then return replay; end if;
  if not exists(select 1 from atum.conversation_participants participant
      where participant.conversation_id = target_conversation_id and participant.participant_type = 'specialist'
        and participant.specialist = normalized_specialist and participant.left_at is null) then
    raise exception 'invalid_request' using errcode = '22023';
  end if;
  insert into atum.reports(client_report_id, reporter_user_id, reported_specialist, conversation_id, reason, note, auto_blocked)
    values(client_operation_id, actor_user_id, normalized_specialist, target_conversation_id,
      requested_reason, nullif(btrim(requested_note), ''), false)
    returning id into report_id;
  return atum.group_operation_commit(actor_user_id, client_operation_id, 'group_specialist_report', request_body,
    jsonb_build_object('conversation_id', target_conversation_id, 'report_id', report_id, 'replayed', false, 'blocked', false));
end; $$;

revoke all on function atum.group_specialist_catalog() from public, anon, authenticated, service_role;
revoke all on function atum.group_specialist_availability(uuid,text) from public, anon, authenticated, service_role;
revoke all on function atum.group_record_specialist_event(uuid,uuid,text,text,text,text) from public, anon, authenticated, service_role;
revoke all on function atum.group_mutate_specialist(uuid,uuid,text,uuid,text) from public, anon, authenticated, service_role;
revoke all on function atum.add_group_specialist(uuid,uuid,text,uuid) from public, anon, authenticated, service_role;
revoke all on function atum.remove_group_specialist(uuid,uuid,text,uuid) from public, anon, authenticated, service_role;
revoke all on function atum.create_group_with_specialists(uuid,text,uuid[],text[],uuid) from public, anon, authenticated, service_role;
revoke all on function atum.desktop_group_addressing_capabilities() from public, anon, authenticated, service_role;
revoke all on function atum.desktop_group_detail_v2(uuid,uuid,timestamptz,uuid,integer) from public, anon, authenticated, service_role;
revoke all on function atum.report_group_specialist(uuid,uuid,uuid,text,atum.report_reason,text) from public, anon, authenticated, service_role;
grant execute on function atum.add_group_specialist(uuid,uuid,text,uuid),
  atum.remove_group_specialist(uuid,uuid,text,uuid),
  atum.create_group_with_specialists(uuid,text,uuid[],text[],uuid),
  atum.desktop_group_addressing_capabilities(),
  atum.desktop_group_detail_v2(uuid,uuid,timestamptz,uuid,integer),
  atum.report_group_specialist(uuid,uuid,uuid,text,atum.report_reason,text),
  atum.group_specialist_availability(uuid,text)
  to service_role;
