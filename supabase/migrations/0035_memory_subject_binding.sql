-- Subject binding for app-facing shared-memory writes.
--
-- Standing rule 1 (client-trust invariant) was satisfied for provenance on
-- `atum.memory_entries` in 0012 -- `source_app_id` is derived server-side from
-- the authenticated credential -- but never for the *subject*. The app-facing
-- promotion route took `user_id` straight from the request body, so any app
-- holding a `memory.write` credential could write a provenanced entry into any
-- user's shared brain, including `health` category entries.
--
-- The binding chosen here is conversation membership: an app may write for a
-- subject only when that app is a specialist participant of a conversation in
-- which the subject is a user participant. This is the same fence
-- `atum.persist_specialist_turn_reply_v1` already applies to specialist
-- replies, and the same pair `POST /api/platform/messages` already checks when
-- a conversation id is supplied. `atum.app_installations` (0027) and
-- `atum.app_memory_grants` (0014/0028) were rejected as the binding: both are
-- still dormant by design -- 0028 carries an explicit upgrade-time proof that
-- their identity pins remain unpopulated -- so binding to them would fail
-- closed on every write today, and grants describe the *read* direction
-- (category-scoped disclosure consent), not authority to record.
--
-- No blanket trigger is added to `atum.memory_entries`. Trợ lý writes its own
-- notes directly for the turn's server-resolved owner, including in group
-- conversations that deliberately carry no specialist participant, and the
-- owner ruling (power > control) keeps the assistant out of capability jails.
-- The definer procedure below is the enforced path for app-supplied subjects.

create function atum.app_memory_subject_is_bound(
  target_app_id uuid,
  target_user_id uuid
)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select target_app_id is not null
    and target_user_id is not null
    and exists (
      select 1
      from atum.apps app
      join atum.conversation_participants app_participant
        on app_participant.participant_type = 'specialist'
        and app_participant.specialist = app.slug
      join atum.conversation_participants subject_participant
        on subject_participant.conversation_id = app_participant.conversation_id
        and subject_participant.participant_type = 'user'
        and subject_participant.user_id = target_user_id
      where app.id = target_app_id
        and app.status = 'active'
    );
$$;

comment on function atum.app_memory_subject_is_bound(uuid, uuid) is
  'True when the app is a specialist participant of a conversation the subject is a user participant of. The only relationship that authorizes an app-supplied memory subject.';

-- The single app-facing write path. The caller supplies the subject and the
-- entry content; provenance and the binding decision stay server-owned, and
-- the idempotent replay read is bound by the same check so a caller with no
-- relationship to the subject cannot probe it through the replay branch.
create function atum.promote_app_memory_entry(
  writer_app_id uuid,
  subject_user_id uuid,
  entry_content text,
  entry_category text,
  entry_sensitivity text,
  entry_source_kind text,
  entry_source_date date,
  entry_promotion_key text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  writer atum.apps%rowtype;
  category_value atum.memory_category;
  sensitivity_value atum.memory_sensitivity;
  entry atum.memory_entries%rowtype;
  outcome text;
begin
  select * into writer from atum.apps app
  where app.id = writer_app_id and app.status = 'active';
  if writer.id is null then
    raise exception 'unauthorized_memory_app' using errcode = '42501';
  end if;

  -- Fail closed before touching any subject-scoped row. The same error is
  -- raised whether the subject does not exist or exists without a binding, so
  -- the response cannot be used to enumerate users.
  if not atum.app_memory_subject_is_bound(writer.id, subject_user_id) then
    raise exception 'memory_subject_not_bound' using errcode = '42501';
  end if;

  begin
    category_value := entry_category::atum.memory_category;
  exception when invalid_text_representation then
    raise exception 'invalid_memory_category' using errcode = '22023';
  end;
  begin
    sensitivity_value := entry_sensitivity::atum.memory_sensitivity;
  exception when invalid_text_representation then
    raise exception 'invalid_memory_sensitivity' using errcode = '22023';
  end;
  if entry_source_kind not in ('inferred', 'user_stated') then
    raise exception 'invalid_memory_source_kind' using errcode = '22023';
  end if;
  if entry_promotion_key is null or char_length(trim(entry_promotion_key)) = 0 then
    raise exception 'invalid_memory_idempotency_key' using errcode = '22023';
  end if;

  begin
    insert into atum.memory_entries (
      user_id, content, category, sensitivity, source_app_id,
      source_specialist, source_kind, source_date, promotion_key
    ) values (
      subject_user_id, entry_content, category_value, sensitivity_value, writer.id,
      writer.slug, entry_source_kind, entry_source_date, entry_promotion_key
    )
    returning * into entry;
    outcome := 'created';
  exception when unique_violation then
    select * into entry from atum.memory_entries candidate
    where candidate.user_id = subject_user_id
      and candidate.source_app_id = writer.id
      and candidate.promotion_key = entry_promotion_key;
    if entry.id is null then raise; end if;
    outcome := 'replayed';
  end;

  return jsonb_build_object(
    'state', outcome,
    'memory', jsonb_build_object(
      'id', entry.id,
      'user_id', entry.user_id,
      'content', entry.content,
      'category', entry.category,
      'sensitivity', entry.sensitivity,
      'source_app_id', entry.source_app_id,
      'source_specialist', entry.source_specialist,
      'source_kind', entry.source_kind,
      'source_date', entry.source_date,
      'created_at', entry.created_at
    )
  );
end;
$$;

comment on function atum.promote_app_memory_entry(uuid, uuid, text, text, text, text, date, text) is
  'App-facing shared-memory promotion. Derives provenance from the authenticated app and refuses any subject the app has no conversation binding to.';

revoke all on function atum.app_memory_subject_is_bound(uuid, uuid)
  from public, anon, authenticated;
revoke all on function atum.promote_app_memory_entry(uuid, uuid, text, text, text, text, date, text)
  from public, anon, authenticated;
grant execute on function atum.app_memory_subject_is_bound(uuid, uuid) to service_role;
grant execute on function atum.promote_app_memory_entry(uuid, uuid, text, text, text, text, date, text)
  to service_role;
