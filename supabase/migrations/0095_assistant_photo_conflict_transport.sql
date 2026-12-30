-- A stale photo reservation is a permanent application conflict, not an MVCC
-- serialization failure. Older hosted PostgREST retries 40001 indefinitely.
-- PT409 returns HTTP 409 promptly while preserving rollback and all existing ACLs.
create or replace function atum.desktop_complete_assistant_avatar_upload(
  actor_user_id uuid,target_assistant_id uuid,target_upload_id uuid,
  public_url text,observed_content_type text,observed_byte_size bigint)
returns jsonb language plpgsql security definer set search_path='' as $$
declare a atum.assistants%rowtype; reserved atum.assistant_avatar_uploads%rowtype;
begin
  if actor_user_id is null then raise exception 'forbidden' using errcode='42501'; end if;
  -- Same lock order for reserve, complete and remove; completion rechecks retirement.
  select * into a from atum.assistants where id=target_assistant_id
    and owner_user_id=actor_user_id and status='active' for update;
  if not found or atum.social_account_epoch(actor_user_id) is null then
    raise exception 'not_found' using errcode='P0002'; end if;
  select * into reserved from atum.assistant_avatar_uploads where id=target_upload_id
    and owner_user_id=actor_user_id and assistant_id=a.id for update;
  if not found then raise exception 'not_found' using errcode='P0002'; end if;
  if reserved.photo_revision<>a.avatar_revision then
    raise exception 'version_conflict' using errcode='PT409'; end if;
  if reserved.completed_at is not null then
    return jsonb_build_object('assistant',atum_private.assistant_profile_json(a));
  end if;
  if reserved.expires_at<=now() or observed_content_type is distinct from reserved.content_type
    or public_url is null or public_url !~ '^https://' or length(public_url)>2048
    or right(public_url,length(reserved.storage_path))<>reserved.storage_path
    or observed_byte_size is null or observed_byte_size<1 then
    raise exception 'upload_invalid' using errcode='22023'; end if;
  if observed_byte_size>2097152 then raise exception 'payload_too_large' using errcode='22023'; end if;
  update atum.assistant_avatar_uploads set completed_at=now() where id=reserved.id;
  update atum.assistants set avatar_url=public_url,avatar_storage_path=reserved.storage_path
    where id=a.id returning * into a;
  return jsonb_build_object('assistant',atum_private.assistant_profile_json(a));
end; $$;
