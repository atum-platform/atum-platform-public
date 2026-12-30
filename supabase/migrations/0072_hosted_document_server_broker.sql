-- Hosted ONLYOFFICE Document Server broker registry. Document Server secrets
-- and storage authority remain platform-only; clients can address only their
-- own document identifiers through the desktop bearer surface.

create table atum.demo_documents (
  id uuid primary key default gen_random_uuid(),
  owner_user_id uuid not null references auth.users(id) on delete cascade,
  filename text not null check (char_length(filename) between 1 and 255),
  document_kind text not null check (document_kind in ('word', 'cell')),
  current_version bigint not null default 1 check (current_version >= 1),
  current_document_key text not null check (char_length(current_document_key) between 16 and 128),
  storage_bucket text not null default 'atum-demo-documents-v1'
    check (storage_bucket = 'atum-demo-documents-v1'),
  storage_path text not null check (storage_path like owner_user_id::text || '/%'),
  byte_size bigint not null default 0 check (byte_size between 0 and 52428800),
  content_type text not null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (owner_user_id, storage_path),
  unique (id, current_document_key)
);

create index demo_documents_owner_updated_idx
  on atum.demo_documents(owner_user_id, updated_at desc);

alter table atum.demo_documents enable row level security;
revoke all on atum.demo_documents from public, anon, authenticated, service_role;
grant all on atum.demo_documents to service_role;

insert into storage.buckets (id, name, public, file_size_limit)
values ('atum-demo-documents-v1', 'atum-demo-documents-v1', false, 52428800)
on conflict (id) do update
set public = false, file_size_limit = excluded.file_size_limit;

-- No storage.objects policy is created. The service-role broker is the only
-- storage principal; it mints narrow, short-lived URLs after registry checks.

create function atum.promote_demo_document_save(
  target_document_id uuid,
  expected_document_key text,
  next_document_key text,
  next_storage_path text,
  next_byte_size bigint,
  next_content_type text
) returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  promoted atum.demo_documents%rowtype;
begin
  if char_length(next_document_key) not between 16 and 128
    or next_byte_size not between 0 and 52428800
    or next_storage_path is null
    or next_content_type is null then
    raise exception 'invalid_document_save' using errcode = '22023';
  end if;

  update atum.demo_documents document
  set current_version = document.current_version + 1,
      current_document_key = next_document_key,
      storage_path = next_storage_path,
      byte_size = next_byte_size,
      content_type = next_content_type,
      updated_at = now()
  where document.id = target_document_id
    and document.current_document_key = expected_document_key
  returning document.* into promoted;

  if promoted.id is null then
    return jsonb_build_object('promoted', false, 'reason', 'stale_document_key');
  end if;
  return jsonb_build_object(
    'promoted', true,
    'document_id', promoted.id,
    'version', promoted.current_version,
    'document_key', promoted.current_document_key,
    'storage_path', promoted.storage_path
  );
end;
$$;

revoke all on function atum.promote_demo_document_save(uuid,text,text,text,bigint,text)
  from public, anon, authenticated, service_role;
grant execute on function atum.promote_demo_document_save(uuid,text,text,text,bigint,text)
  to service_role;
