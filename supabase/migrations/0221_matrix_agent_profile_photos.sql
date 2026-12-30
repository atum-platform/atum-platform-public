-- Canonical profile photos for principal-owned Matrix agents. This extends the existing
-- assistant avatar reservation/storage path; it does not create a second avatar store.
begin;

do $$
begin
  if exists(select 1 from information_schema.columns where table_schema='atum'
      and table_name='assistant_avatar_uploads' and column_name='owner_principal')
    or not exists(select 1 from information_schema.columns where table_schema='atum'
      and table_name='assistant_avatar_uploads' and column_name='owner_user_id' and is_nullable='NO')
    or to_regprocedure('atum.matrix_reserve_agent_avatar_upload(uuid,uuid,uuid,text)') is not null
  then
    raise exception '0221 apply refused: avatar storage shape changed after review';
  end if;
end $$;

alter table atum.assistant_avatar_uploads alter column owner_user_id drop not null;
alter table atum.assistant_avatar_uploads
  add column owner_principal uuid references atum.principals(id) on delete restrict,
  add constraint assistant_avatar_uploads_one_owner
    check (num_nonnulls(owner_user_id,owner_principal)=1);
create index assistant_avatar_uploads_principal_idx
  on atum.assistant_avatar_uploads(owner_principal,created_at desc);

create function atum_private.matrix_agent_avatar_target(
  p_owner uuid,p_origin uuid,p_target uuid,p_lock boolean default true)
returns atum.assistants language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare origin atum.assistants; target atum.assistants;
begin
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;

  -- A null origin is the signed-in owner acting through the native UI. The transport derives
  -- p_owner from MAS; it never accepts an owner principal from the request body. Agent calls
  -- always carry a non-null origin and retain the self/current-Main policy below.
  if p_origin is null then
    if p_lock then
      select * into target from atum.assistants where owner_principal=p_owner and principal=p_target
        and status='active' for update;
    else
      select * into target from atum.assistants where owner_principal=p_owner and principal=p_target
        and status='active';
    end if;
    if target.id is null then raise exception 'matrix_not_found'; end if;
    perform 1 from atum.principals where id=target.principal and kind='agent' and state='active' for share;
    if not found then raise exception 'matrix_denied'; end if;
    return target;
  end if;

  if p_lock then
    select * into origin from atum.assistants where owner_principal=p_owner and principal=p_origin
      and status='active' for update;
  else
    select * into origin from atum.assistants where owner_principal=p_owner and principal=p_origin
      and status='active';
  end if;
  if not found then raise exception 'matrix_denied'; end if;

  perform 1 from atum.principals where id=origin.principal and kind='agent' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;

  if p_target=origin.principal then
    target:=origin;
  elsif p_lock then
    select * into target from atum.assistants where owner_principal=p_owner and principal=p_target
      and status='active' for update;
  else
    select * into target from atum.assistants where owner_principal=p_owner and principal=p_target
      and status='active';
  end if;
  if target.id is null then raise exception 'matrix_not_found'; end if;
  if target.principal<>origin.principal and not origin.is_default then
    raise exception 'matrix_denied';
  end if;
  perform 1 from atum.principals where id=target.principal and kind='agent' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  return target;
end $$;

create function atum.matrix_reserve_agent_avatar_upload(
  p_owner uuid,p_origin uuid,p_target uuid,p_content_type text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare target atum.assistants; reserved atum.assistant_avatar_uploads;
  upload_id uuid:=gen_random_uuid(); extension text;
begin
  target:=atum_private.matrix_agent_avatar_target(p_owner,p_origin,p_target,true);
  extension:=case p_content_type when 'image/jpeg' then 'jpg' when 'image/png' then 'png'
    when 'image/webp' then 'webp' end;
  if extension is null then raise exception 'matrix_invalid'; end if;
  update atum.assistants set avatar_revision=avatar_revision+1 where id=target.id returning * into target;
  insert into atum.assistant_avatar_uploads(
    id,owner_principal,assistant_id,photo_revision,storage_path,content_type)
  values(upload_id,p_owner,target.id,target.avatar_revision,
    'assistants/principals/'||p_owner::text||'/'||target.id::text||'/'||upload_id::text||'.'||extension,
    p_content_type)
  returning * into reserved;
  return jsonb_build_object('uploadId',reserved.id,'storageBucket',reserved.storage_bucket,
    'storagePath',reserved.storage_path,'contentType',reserved.content_type,'expiresAt',reserved.expires_at);
end $$;

create function atum.matrix_complete_agent_avatar_upload(
  p_owner uuid,p_origin uuid,p_target uuid,p_upload uuid,p_public_url text,
  p_observed_content_type text,p_observed_byte_size bigint)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare target atum.assistants; reserved atum.assistant_avatar_uploads;
begin
  target:=atum_private.matrix_agent_avatar_target(p_owner,p_origin,p_target,true);
  select * into reserved from atum.assistant_avatar_uploads where id=p_upload
    and owner_principal=p_owner and assistant_id=target.id for update;
  if not found then raise exception 'matrix_not_found'; end if;
  if reserved.photo_revision<>target.avatar_revision then
    raise exception 'matrix_conflict' using errcode='PT409',detail='avatar_changed';
  end if;
  if reserved.completed_at is not null then
    return jsonb_build_object('avatarUrl',target.avatar_url);
  end if;
  if reserved.expires_at<=now() or p_observed_content_type is distinct from reserved.content_type
    or p_public_url is null or p_public_url !~ '^https://' or length(p_public_url)>2048
    or right(p_public_url,length(reserved.storage_path))<>reserved.storage_path
    or p_observed_byte_size is null or p_observed_byte_size<1 or p_observed_byte_size>2097152 then
    raise exception 'matrix_invalid';
  end if;
  update atum.assistant_avatar_uploads set completed_at=now() where id=reserved.id;
  update atum.assistants set avatar_url=p_public_url,avatar_storage_path=reserved.storage_path
    where id=target.id returning * into target;
  return jsonb_build_object('avatarUrl',target.avatar_url);
end $$;

create function atum.matrix_clear_agent_avatar(
  p_owner uuid,p_origin uuid,p_target uuid)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare target atum.assistants;
begin
  target:=atum_private.matrix_agent_avatar_target(p_owner,p_origin,p_target,true);
  update atum.assistants set avatar_url=null,avatar_storage_path=null,avatar_revision=avatar_revision+1
    where id=target.id returning * into target;
  return jsonb_build_object('avatarUrl',target.avatar_url);
end $$;

revoke all on function atum_private.matrix_agent_avatar_target(uuid,uuid,uuid,boolean)
  from public,anon,authenticated,service_role;
revoke all on function atum.matrix_reserve_agent_avatar_upload(uuid,uuid,uuid,text),
  atum.matrix_complete_agent_avatar_upload(uuid,uuid,uuid,uuid,text,text,bigint),
  atum.matrix_clear_agent_avatar(uuid,uuid,uuid) from public,anon,authenticated;
grant execute on function atum.matrix_reserve_agent_avatar_upload(uuid,uuid,uuid,text),
  atum.matrix_complete_agent_avatar_upload(uuid,uuid,uuid,uuid,text,text,bigint),
  atum.matrix_clear_agent_avatar(uuid,uuid,uuid) to service_role;

commit;
