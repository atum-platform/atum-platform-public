-- Private, immutable cosmetic pet content and owner-scoped portable records.
insert into storage.buckets(id,name,public,file_size_limit,allowed_mime_types)
values ('account-pets','account-pets',false,4300000,array['application/json'])
on conflict(id) do update set public=false,file_size_limit=excluded.file_size_limit,allowed_mime_types=excluded.allowed_mime_types;

create table atum_private.account_pet_blobs (
  account_id uuid not null references auth.users(id) on delete cascade,
  sha256 text not null check (sha256 ~ '^[a-f0-9]{64}$'), byte_size integer not null check (byte_size between 1 and 4300000), created_at timestamptz not null default now(),
  primary key(account_id,sha256)
);
create table atum_private.account_pets (
  pet_id uuid primary key, account_id uuid not null references auth.users(id) on delete cascade, revision bigint not null check(revision>=1),
  display_name text not null check(octet_length(display_name) between 1 and 400), description text not null check(octet_length(description)<=8000),
  content_sha256 text not null check(content_sha256 ~ '^[a-f0-9]{64}$'), byte_size integer not null check(byte_size between 1 and 4300000),
  deleted_at timestamptz, updated_at timestamptz not null default now()
);
create index account_pets_account_updated_idx on atum_private.account_pets(account_id,updated_at desc);
alter table atum_private.account_pet_blobs enable row level security; alter table atum_private.account_pets enable row level security;
revoke all on atum_private.account_pet_blobs,atum_private.account_pets from public,anon,authenticated,service_role;

create function atum_private.account_pet_record(row_value atum_private.account_pets)
returns jsonb language sql stable security definer set search_path='' as $$
  select jsonb_build_object('pet_id',row_value.pet_id,'revision',row_value.revision,'display_name',row_value.display_name,'description',row_value.description,'content_sha256',row_value.content_sha256,'byte_size',row_value.byte_size,'deleted_at',row_value.deleted_at,'updated_at',row_value.updated_at)
$$;

create function atum_private.account_pet_content_catalog_owned(content_sha256 text)
returns boolean language plpgsql stable set search_path='' as $$
declare catalog_owned boolean := false;
begin
  if pg_catalog.to_regclass('atum_private.catalog_item_hashes') is null then return false; end if;
  execute 'select exists (select 1 from atum_private.catalog_item_hashes c where c.sha256 = $1)'
    into catalog_owned using content_sha256;
  return catalog_owned;
end;
$$;

create function atum.desktop_reserve_account_pet_content(target_account_id uuid, content_sha256 text, content_bytes integer)
returns jsonb language plpgsql security definer set search_path='' as $$
declare existing_size integer; total_bytes bigint;
begin
  if content_sha256 is null or content_sha256 !~ '^[a-f0-9]{64}$' or content_bytes is null or content_bytes not between 1 and 4300000 then raise exception 'invalid_pet_content' using errcode='22023'; end if;
  if atum_private.account_pet_content_catalog_owned(content_sha256) then raise exception 'catalog_owned' using errcode='42501'; end if;
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(target_account_id::text,125));
  select byte_size into existing_size from atum_private.account_pet_blobs where account_id=target_account_id and sha256=content_sha256;
  if found and existing_size<>content_bytes then raise exception 'invalid_pet_content' using errcode='22023'; end if;
  if existing_size is null then
    select coalesce(sum(byte_size),0) into total_bytes from atum_private.account_pet_blobs where account_id=target_account_id;
    if total_bytes+content_bytes>134217728 then raise exception 'payload_too_large' using errcode='54000'; end if;
    insert into atum_private.account_pet_blobs(account_id,sha256,byte_size) values(target_account_id,content_sha256,content_bytes);
  end if;
  return jsonb_build_object('storage_path',target_account_id::text||'/'||content_sha256||'.json');
end;
$$;
create function atum.desktop_read_account_pet_content(target_account_id uuid, content_sha256 text)
returns jsonb language plpgsql security definer stable set search_path='' as $$
begin
  if atum_private.account_pet_content_catalog_owned(content_sha256) then raise exception 'catalog_owned' using errcode='42501'; end if;
  if not exists(select 1 from atum_private.account_pet_blobs where account_id=target_account_id and sha256=content_sha256) then raise exception 'pet_content_not_found' using errcode='P0002'; end if;
  return jsonb_build_object('storage_path',target_account_id::text||'/'||content_sha256||'.json');
end;
$$;
create function atum.desktop_list_account_pets(target_account_id uuid)
returns jsonb language sql security definer stable set search_path='' as $$
  select jsonb_build_object('pets',coalesce(jsonb_agg(atum_private.account_pet_record(p) order by p.updated_at desc,p.pet_id),'[]'::jsonb)) from atum_private.account_pets p where p.account_id=target_account_id
$$;
create function atum.desktop_write_account_pet(target_account_id uuid,target_pet_id uuid,expected_revision bigint,new_display_name text,new_description text,new_content_sha256 text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare current_pet atum_private.account_pets%rowtype; duplicate_pet atum_private.account_pets%rowtype; blob_size integer; count_records integer;
begin
  if target_pet_id is null or expected_revision is null or expected_revision<0 or new_display_name is null or btrim(new_display_name)='' or octet_length(new_display_name)>400 or new_description is null or octet_length(new_description)>8000 or new_content_sha256 is null or new_content_sha256 !~ '^[a-f0-9]{64}$' then raise exception 'invalid_pet' using errcode='22023'; end if;
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(target_account_id::text,125));
  if atum_private.account_pet_content_catalog_owned(new_content_sha256) then raise exception 'catalog_owned' using errcode='42501'; end if;
  select byte_size into blob_size from atum_private.account_pet_blobs where account_id=target_account_id and sha256=new_content_sha256;
  if blob_size is null then raise exception 'pet_content_not_found' using errcode='P0002'; end if;
  select * into current_pet from atum_private.account_pets where pet_id=target_pet_id and account_id=target_account_id for update;
  if found then
    if current_pet.revision<>expected_revision then raise exception 'revision_conflict' using errcode='PT409'; end if;
    if current_pet.deleted_at is not null then raise exception 'pet_deleted' using errcode='PT409'; end if;
    update atum_private.account_pets set revision=revision+1,display_name=new_display_name,description=new_description,content_sha256=new_content_sha256,byte_size=blob_size,updated_at=now() where pet_id=target_pet_id returning * into current_pet;
    return atum_private.account_pet_record(current_pet);
  end if;
  if expected_revision<>0 then raise exception 'revision_conflict' using errcode='PT409'; end if;
  select * into duplicate_pet from atum_private.account_pets where account_id=target_account_id and content_sha256=new_content_sha256 and deleted_at is null and display_name=new_display_name and description=new_description order by updated_at desc limit 1 for update;
  if found then return atum_private.account_pet_record(duplicate_pet); end if;
  select count(*) into count_records from atum_private.account_pets where account_id=target_account_id;
  if count_records>=500 then raise exception 'payload_too_large' using errcode='54000'; end if;
  insert into atum_private.account_pets(pet_id,account_id,revision,display_name,description,content_sha256,byte_size) values(target_pet_id,target_account_id,1,new_display_name,new_description,new_content_sha256,blob_size) returning * into current_pet;
  return atum_private.account_pet_record(current_pet);
end;
$$;
create function atum.desktop_delete_account_pet(target_account_id uuid,target_pet_id uuid,expected_revision bigint)
returns jsonb language plpgsql security definer set search_path='' as $$
declare current_pet atum_private.account_pets%rowtype;
begin
  if expected_revision is null or expected_revision<0 then raise exception 'invalid_pet' using errcode='22023'; end if;
  select * into current_pet from atum_private.account_pets where pet_id=target_pet_id and account_id=target_account_id for update;
  if not found then raise exception 'pet_not_found' using errcode='P0002'; end if;
  if current_pet.revision<>expected_revision then raise exception 'revision_conflict' using errcode='PT409'; end if;
  if current_pet.deleted_at is null then update atum_private.account_pets set revision=revision+1,deleted_at=now(),updated_at=now() where pet_id=target_pet_id returning * into current_pet; end if;
  return atum_private.account_pet_record(current_pet);
end;
$$;
revoke all on function atum_private.account_pet_record(atum_private.account_pets) from public,anon,authenticated,service_role;
revoke all on function atum_private.account_pet_content_catalog_owned(text) from public,anon,authenticated,service_role;
revoke all on function atum.desktop_reserve_account_pet_content(uuid,text,integer),atum.desktop_read_account_pet_content(uuid,text),atum.desktop_list_account_pets(uuid),atum.desktop_write_account_pet(uuid,uuid,bigint,text,text,text),atum.desktop_delete_account_pet(uuid,uuid,bigint) from public,anon,authenticated;
grant execute on function atum.desktop_reserve_account_pet_content(uuid,text,integer),atum.desktop_read_account_pet_content(uuid,text),atum.desktop_list_account_pets(uuid),atum.desktop_write_account_pet(uuid,uuid,bigint,text,text,text),atum.desktop_delete_account_pet(uuid,uuid,bigint) to service_role;
