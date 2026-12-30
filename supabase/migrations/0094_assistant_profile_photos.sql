-- Owner-scoped assistant photos. Symbol/profile lifecycle remains independent.
-- Old immutable photo objects are retained for historical message snapshots.
alter table atum.assistants
  add column avatar_url text,
  add column avatar_storage_path text,
  add column avatar_revision bigint not null default 0,
  add constraint assistant_photo_url_valid check (avatar_url is null or
    (length(avatar_url) <= 2048 and avatar_url ~ '^https://'));
alter table atum.addressed_turn_jobs add column avatar_url text;

create table atum.assistant_avatar_uploads (
  id uuid primary key default gen_random_uuid(),
  owner_user_id uuid not null references auth.users(id) on delete cascade,
  assistant_id uuid not null references atum.assistants(id) on delete cascade,
  photo_revision bigint not null,
  storage_bucket text not null default 'atum-avatars-v1',
  storage_path text not null unique,
  content_type text not null check (content_type in ('image/jpeg','image/png','image/webp')),
  created_at timestamptz not null default now(),
  expires_at timestamptz not null default now() + interval '2 hours',
  completed_at timestamptz
);
create index assistant_avatar_uploads_owner_idx on atum.assistant_avatar_uploads(owner_user_id,created_at desc);
create index assistant_avatar_uploads_assistant_idx on atum.assistant_avatar_uploads(assistant_id);
alter table atum.assistant_avatar_uploads enable row level security;
revoke all on atum.assistant_avatar_uploads from public,anon,authenticated;
grant select,insert,update,delete on atum.assistant_avatar_uploads to service_role;

create function atum_private.assistant_profile_json(a atum.assistants)
returns jsonb language sql immutable set search_path='' as $$
  select jsonb_build_object('id',a.id,'identity_id',a.identity_id,
    'display_name',a.display_name,'avatar',a.avatar,'avatar_url',a.avatar_url,
    'is_default',a.is_default,'lifecycle_revision',a.lifecycle_revision,'status',a.status);
$$;
revoke all on function atum_private.assistant_profile_json(atum.assistants) from public,anon,authenticated,service_role;

create function atum.desktop_reserve_assistant_avatar_upload(
  actor_user_id uuid,target_assistant_id uuid,requested_content_type text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare a atum.assistants%rowtype; reserved atum.assistant_avatar_uploads%rowtype;
  upload_id uuid := gen_random_uuid(); extension text;
begin
  if actor_user_id is null then raise exception 'forbidden' using errcode='42501'; end if;
  select * into a from atum.assistants where id=target_assistant_id
    and owner_user_id=actor_user_id and status='active' for update;
  if not found or atum.social_account_epoch(actor_user_id) is null then
    raise exception 'not_found' using errcode='P0002'; end if;
  extension:=case requested_content_type when 'image/jpeg' then 'jpg' when 'image/png' then 'png' when 'image/webp' then 'webp' end;
  if extension is null then raise exception 'upload_invalid' using errcode='22023'; end if;
  update atum.assistants set avatar_revision=avatar_revision+1 where id=a.id returning * into a;
  insert into atum.assistant_avatar_uploads(id,owner_user_id,assistant_id,photo_revision,storage_path,content_type)
    values(upload_id,actor_user_id,a.id,a.avatar_revision,
      'assistants/'||actor_user_id::text||'/'||a.id::text||'/'||upload_id::text||'.'||extension,requested_content_type)
    returning * into reserved;
  return jsonb_build_object('upload_id',reserved.id,'storage_bucket',reserved.storage_bucket,
    'storage_path',reserved.storage_path,'content_type',reserved.content_type,'expires_at',reserved.expires_at);
end; $$;

create function atum.desktop_complete_assistant_avatar_upload(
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
    raise exception 'version_conflict' using errcode='40001'; end if;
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

create function atum.desktop_clear_assistant_avatar(actor_user_id uuid,target_assistant_id uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
declare a atum.assistants%rowtype;
begin
  if actor_user_id is null then raise exception 'forbidden' using errcode='42501'; end if;
  select * into a from atum.assistants where id=target_assistant_id
    and owner_user_id=actor_user_id and status='active' for update;
  if not found or atum.social_account_epoch(actor_user_id) is null then
    raise exception 'not_found' using errcode='P0002'; end if;
  update atum.assistants set avatar_url=null,avatar_storage_path=null,avatar_revision=avatar_revision+1
    where id=a.id returning * into a;
  return jsonb_build_object('assistant',atum_private.assistant_profile_json(a));
end; $$;

-- Retirement/revival cannot revive an old signed reservation.
create function atum_private.assistant_revoke_photo_reservations()
returns trigger language plpgsql security definer set search_path='' as $$
begin
  if new.status is distinct from old.status or new.owner_user_id is distinct from old.owner_user_id then
    new.avatar_revision:=old.avatar_revision+1;
  end if;
  return new;
end; $$;
create trigger assistant_revoke_photo_reservations before update of status,owner_user_id on atum.assistants
  for each row execute function atum_private.assistant_revoke_photo_reservations();
revoke all on function atum_private.assistant_revoke_photo_reservations() from public,anon,authenticated,service_role;

-- Capture the photo exactly when a turn is enqueued, for both existing DM and
-- room enqueue paths. Updating a profile later never changes that snapshot.
create function atum_private.addressed_snapshot_photo()
returns trigger language plpgsql security definer set search_path='' as $$
begin
  if new.target_type='assistant' then
    select a.avatar_url into new.avatar_url from atum.assistants a
      where a.id=new.assistant_id and a.owner_user_id=new.user_id;
  else new.avatar_url:=null; end if;
  return new;
end; $$;
create trigger addressed_snapshot_photo before insert on atum.addressed_turn_jobs
  for each row execute function atum_private.addressed_snapshot_photo();
revoke all on function atum_private.addressed_snapshot_photo() from public,anon,authenticated,service_role;

revoke all on function atum.desktop_reserve_assistant_avatar_upload(uuid,uuid,text),
  atum.desktop_complete_assistant_avatar_upload(uuid,uuid,uuid,text,text,bigint),
  atum.desktop_clear_assistant_avatar(uuid,uuid) from public,anon,authenticated,service_role;
grant execute on function atum.desktop_reserve_assistant_avatar_upload(uuid,uuid,text),
  atum.desktop_complete_assistant_avatar_upload(uuid,uuid,uuid,text,text,bigint),
  atum.desktop_clear_assistant_avatar(uuid,uuid) to service_role;

create or replace function atum.desktop_assistants_projection(target_user_id uuid)
returns jsonb
language sql
security definer
stable
set search_path = ''
set timezone = 'UTC'
as $$
  select coalesce(jsonb_agg(jsonb_build_object(
    'id', a.id,
    'identity_id', a.identity_id,
    'display_name', a.display_name,
    'avatar', a.avatar,
    'avatar_url', a.avatar_url,
    'is_default', a.is_default,
    'lifecycle_revision', a.lifecycle_revision,
    'status', a.status
  ) order by a.is_default desc, a.display_name), '[]'::jsonb)
  from atum.assistants a
  where a.owner_user_id = target_user_id;
$$;

create or replace function atum.desktop_register_assistant(
  target_user_id uuid,
  target_identity_id uuid,
  new_display_name text,
  new_avatar text,
  as_default boolean,
  new_lifecycle_revision integer
)
returns jsonb
language plpgsql
security definer
set search_path = ''
set timezone = 'UTC'
as $$
declare
  requested_name text := btrim(new_display_name);
  requested_avatar text := coalesce(btrim(new_avatar), '');
  existing atum.assistants%rowtype;
  outcome text := 'registered';
begin
  if target_user_id is null then
    raise exception 'authentication_required' using errcode = '42501';
  end if;
  if target_identity_id is null then
    raise exception 'identity_required' using errcode = '22023';
  end if;
  if requested_name is null
    or char_length(requested_name) < 1
    or char_length(requested_name) > 40
    or requested_name ~ '[\x00-\x1F\x7F]'
    or lower(requested_name) in ('moon', 'ben', 'andy', 'taylor', 'atum', 'admin') then
    raise exception 'invalid' using errcode = '22023';
  end if;
  if new_lifecycle_revision is null or new_lifecycle_revision < 1 then
    raise exception 'invalid_revision' using errcode = '22023';
  end if;
  if not exists (select 1 from atum.handles where user_id = target_user_id) then
    raise exception 'identity_not_found' using errcode = 'P0002';
  end if;

  if as_default then
    select * into existing from atum.assistants
      where owner_user_id = target_user_id and is_default for update;
    if not found then
      insert into atum.assistants (owner_user_id, identity_id, display_name, avatar, is_default, lifecycle_revision)
        select target_user_id, target_identity_id,
          coalesce(nullif(btrim(h.assistant_name), ''), requested_name),
          requested_avatar, true, new_lifecycle_revision
        from atum.handles h where h.user_id = target_user_id
        returning * into existing;
    elsif existing.identity_id is null then
      -- Claim identity without letting a stale first-device snapshot erase
      -- shell renames or regress the hosted revision.
      update atum.assistants
        set identity_id = target_identity_id,
            display_name = case when new_lifecycle_revision > existing.lifecycle_revision
              then requested_name else existing.display_name end,
            avatar = case when new_lifecycle_revision > existing.lifecycle_revision
              then requested_avatar else existing.avatar end,
            lifecycle_revision = greatest(existing.lifecycle_revision, new_lifecycle_revision),
            updated_at = now()
        where id = existing.id returning * into existing;
    elsif existing.identity_id <> target_identity_id then
      -- Another machine already holds the default's identity: the caller adopts it.
      outcome := 'adopt';
    elsif new_lifecycle_revision > existing.lifecycle_revision then
      update atum.assistants
        set display_name = requested_name, avatar = requested_avatar,
            lifecycle_revision = new_lifecycle_revision, updated_at = now()
        where id = existing.id returning * into existing;
    else
      outcome := 'stale';
    end if;
  else
    select * into existing from atum.assistants
      where owner_user_id = target_user_id and identity_id = target_identity_id for update;
    if not found then
      insert into atum.assistants (owner_user_id, identity_id, display_name, avatar, is_default, lifecycle_revision)
        values (target_user_id, target_identity_id, requested_name, requested_avatar, false, new_lifecycle_revision)
        returning * into existing;
    elsif existing.is_default then
      -- The identity is the owner's default; a non-default registration of it is a client error.
      raise exception 'identity_is_default' using errcode = '22023';
    elsif new_lifecycle_revision > existing.lifecycle_revision then
      update atum.assistants
        set display_name = requested_name, avatar = requested_avatar, status = 'active',
            lifecycle_revision = new_lifecycle_revision, updated_at = now()
        where id = existing.id returning * into existing;
    else
      outcome := 'stale';
    end if;
  end if;

  return jsonb_build_object(
    'outcome', outcome,
    'assistant', jsonb_build_object(
      'id', existing.id, 'identity_id', existing.identity_id, 'display_name', existing.display_name,
      'avatar', existing.avatar, 'avatar_url', existing.avatar_url, 'is_default', existing.is_default,
      'lifecycle_revision', existing.lifecycle_revision, 'status', existing.status)
  );
end;
$$;

create or replace function atum.desktop_mention_targets(actor_user_id uuid,target_conversation_id uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
begin
  if not atum_private.addressed_conversation_allowed(actor_user_id,target_conversation_id) then
    raise exception 'forbidden' using errcode='42501';
  end if;
  return jsonb_build_object('contract','atum.addressed-mentions/1','mention_cardinality',8,'targets',
    coalesce((select jsonb_agg(jsonb_build_object('target',jsonb_build_object('type','assistant','id',a.id),
      'revision',a.lifecycle_revision,'display_name',a.display_name,'avatar',a.avatar,'avatar_url',a.avatar_url)
      order by a.is_default desc,a.display_name,a.id)
      from atum.assistants a where a.owner_user_id=actor_user_id and a.status='active'),'[]'::jsonb));
end; $$;

create or replace function atum.desktop_room_mention_targets(actor_user_id uuid,target_conversation_id uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
begin
  if not atum_private.addressed_room_allowed(actor_user_id,target_conversation_id) then
    raise exception 'forbidden' using errcode='42501';
  end if;
  return jsonb_build_object('contract','atum.addressed-mentions/1','mention_cardinality',8,'targets',
    coalesce((select jsonb_agg(entry order by rank,name,id) from (
      select 0 rank,a.display_name name,a.id::text id,jsonb_build_object(
        'target',jsonb_build_object('type','assistant','id',a.id),'revision',a.lifecycle_revision,
        'display_name',a.display_name,'avatar',a.avatar,'avatar_url',a.avatar_url,'availability','available') entry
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
    'display_name',j.display_name,'avatar',j.avatar,'avatar_url',j.avatar_url,'revision',j.target_revision,'job_id',j.id,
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
      'owner_user_id',job.user_id,'display_name',job.display_name,'avatar',job.avatar,'avatar_url',job.avatar_url,'revision',job.target_revision))
    else jsonb_build_object('specialist_identity',jsonb_build_object('specialist',job.specialist_id,
      'display_name',job.display_name,'avatar',job.avatar,'avatar_url',job.avatar_url,'revision',job.target_revision)) end;
  insert into atum.messages(id,conversation_id,sender_type,sender_id,content,reply_to_message_id,metadata)
    values(target_reply_id,job.conversation_id,job.target_type::atum.message_sender_type,coalesce(job.assistant_id::text,job.specialist_id),btrim(reply_text),job.source_message_id,
      jsonb_build_object('addressed_job_id',job.id,'mention_job_id',job.id,'mention_message_id',job.source_message_id,
        'turn_id',job.source_message_id,'dispatch_job_id',job.id)||identity) returning id into reply_id;
  update atum.addressed_turn_jobs set status='completed',terminal_reply_id=reply_id,lease_token=null,lease_expires_at=null,
    completed_at=now(),updated_at=now(),last_error_code=null where id=job.id;
  return jsonb_build_object('state','completed','reply_id',reply_id,'deduplicated',false);
end; $$;

create or replace function atum.desktop_message_metadata_0088_json(source jsonb)
returns jsonb language sql immutable set search_path='' as $$
  select nullif(coalesce(atum.desktop_message_metadata_0083_json(source),'{}'::jsonb)
    || case when jsonb_typeof(source->'assistant_identity')='object' then
      jsonb_build_object('assistant_identity',(select coalesce(jsonb_object_agg(key,value),'{}'::jsonb)
        from jsonb_each(source->'assistant_identity') where key in ('id','owner_user_id','display_name','avatar','avatar_url','revision')))
      else '{}'::jsonb end
    || case when jsonb_typeof(source->'target_dispatches')='array' then
      jsonb_build_object('target_dispatches',(select coalesce(jsonb_agg(projected),'[]'::jsonb) from (
        select (select coalesce(jsonb_object_agg(key,value),'{}'::jsonb) from jsonb_each(case when jsonb_typeof(entry.value)='object' then entry.value else '{}'::jsonb end)
          where key in ('target_type','target_id','display_name','avatar','avatar_url','revision','job_id','state','error_code','reply_id')) as projected
        from jsonb_array_elements(source->'target_dispatches') with ordinality entry(value,position)
        where jsonb_typeof(entry.value)='object' and position<=8 order by position) rows)) else '{}'::jsonb end,'{}'::jsonb);
$$;
