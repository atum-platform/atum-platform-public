-- Private advisory specialists use their own roster, not ordinary room
-- participants. Keep ordinary groups excluded and derive app authority from
-- a completed canonical reply before the existing linked-subject artifact read.
create or replace function atum.resolve_desktop_artifact_ref(
  target_user_id uuid,
  target_conversation_id uuid,
  target_resource_id text,
  target_revision text default null
)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  with direct_specialist as (
    select pg_catalog.min(participant.specialist) as specialist
    from atum.conversation_participants participant
    where participant.conversation_id = target_conversation_id and participant.left_at is null
      and not atum.is_group_conversation(target_conversation_id)
      and atum.desktop_is_conversation_member(target_user_id,target_conversation_id)
      and (
        (participant.participant_type = 'user' and participant.user_id = target_user_id)
        or participant.participant_type = 'specialist'
      )
    having pg_catalog.count(*) filter (
      where participant.participant_type = 'user' and participant.user_id = target_user_id
    ) = 1
      and pg_catalog.count(*) filter (where participant.participant_type = 'specialist') = 1
  ), private_room as (
    select room.id
    from atum.conversations room
    where room.id = target_conversation_id
      and room.context_mode = 'private_advisory'
      and room.user_id = target_user_id and room.retired_at is null
      and atum.desktop_is_conversation_member(target_user_id,room.id)
      and exists (
        select 1 from atum.conversation_participants owner
        where owner.conversation_id = room.id and owner.participant_type = 'user'
          and owner.user_id = target_user_id and owner.role = 'owner' and owner.left_at is null
      )
      and (select pg_catalog.count(*) from atum.conversation_participants human
        where human.conversation_id = room.id and human.participant_type = 'user'
          and human.left_at is null) = 1
  ), private_refs as (
    select message.sender_id as specialist, reference.value as resource_ref,
      message.created_at, message.id
    from private_room room
    join atum.messages message on message.conversation_id = room.id
      and message.sender_type = 'specialist' and message.recalled_at is null
    join atum.private_advisory_turn_jobs job on job.conversation_id = room.id
      and job.id::text = message.metadata ->> 'private_advisory_job_id'
      and job.target_type = 'specialist' and job.specialist_id = message.sender_id
      and job.owner_user_id = target_user_id and job.status = 'completed'
      and job.terminal_reply_id = message.id and job.source_message_id = message.reply_to_message_id
    cross join lateral pg_catalog.jsonb_array_elements(
      coalesce(atum.desktop_resource_refs_json(message.metadata -> 'resource_refs'), '[]'::jsonb)
    ) reference(value)
    where target_revision is null and reference.value ->> 'resource_id' = target_resource_id
  ), candidates as (
    select authority.specialist, reference.value as resource_ref, message.created_at, message.id
    from direct_specialist authority
    join atum.messages message on message.conversation_id = target_conversation_id
      and message.sender_type = 'specialist' and message.sender_id = authority.specialist
    cross join lateral pg_catalog.jsonb_array_elements(
      coalesce(atum.desktop_resource_refs_json(message.metadata -> 'resource_refs'), '[]'::jsonb)
    ) reference(value)
    where target_revision is null and reference.value ->> 'resource_id' = target_resource_id
    union all
    select reference.specialist, reference.resource_ref, reference.created_at, reference.id
    from private_refs reference
    where exists (
      select 1 from atum.private_advisory_advisors advisor
      where advisor.conversation_id = target_conversation_id and advisor.target_type = 'specialist'
        and advisor.specialist_id = reference.specialist and advisor.removed_at is null
    )
      and atum.private_advisory_specialist_availability(target_user_id,reference.specialist) = 'available'
      -- The URL-free request has no caller-selected app. Never guess an app
      -- when two canonical advisors published the same opaque resource id.
      and (select pg_catalog.count(distinct source.specialist) from private_refs source) = 1
  )
  select pg_catalog.jsonb_build_object('specialist',candidate.specialist,'resource_ref',candidate.resource_ref)
  from candidates candidate
  order by candidate.created_at desc, candidate.id desc
  limit 1;
$$;

comment on function atum.resolve_desktop_artifact_ref(uuid,uuid,text,text) is
  'Resolves URL-free artifacts in a direct specialist chat or an active owner-private advisory room; app authority comes from the canonical source reply.';
revoke all on function atum.resolve_desktop_artifact_ref(uuid,uuid,text,text)
  from public, anon, authenticated;
grant execute on function atum.resolve_desktop_artifact_ref(uuid,uuid,text,text) to service_role;
