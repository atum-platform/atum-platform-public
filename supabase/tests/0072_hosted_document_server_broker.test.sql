begin;
create extension if not exists pgtap with schema extensions;
select plan(18);

select has_table('atum', 'demo_documents', 'document registry exists');
select has_column('atum', 'demo_documents', 'owner_user_id', 'registry carries server-owned owner');
select has_column('atum', 'demo_documents', 'document_kind', 'registry carries word or cell kind');
select has_column('atum', 'demo_documents', 'current_document_key', 'registry carries stale-callback key');
select has_column('atum', 'demo_documents', 'current_version', 'registry carries monotonic version');
select ok((select not public from storage.buckets where id = 'atum-demo-documents-v1'), 'document bucket is private');
select is((select file_size_limit from storage.buckets where id = 'atum-demo-documents-v1'), 52428800::bigint, 'bucket has demo size ceiling');
select ok(not has_table_privilege('authenticated', 'atum.demo_documents', 'SELECT'), 'desktop clients cannot read registry directly');
select ok(not has_table_privilege('authenticated', 'atum.demo_documents', 'INSERT'), 'desktop clients cannot forge ownership');
select ok(not has_function_privilege('authenticated', 'atum.promote_demo_document_save(uuid,text,text,text,bigint,text)', 'EXECUTE'), 'clients cannot promote saves');
select ok(has_function_privilege('service_role', 'atum.promote_demo_document_save(uuid,text,text,text,bigint,text)', 'EXECUTE'), 'broker may promote saves');
select is((select count(*)::integer from pg_policies where schemaname = 'storage' and tablename = 'objects' and (qual like '%atum-demo-documents-v1%' or with_check like '%atum-demo-documents-v1%')), 0, 'bucket has no direct object policy');

insert into auth.users(id, email, created_at, updated_at)
values ('72000000-0000-4000-8000-000000000001', 'ds-owner@example.test', now(), now());
insert into atum.demo_documents(id, owner_user_id, filename, document_kind, current_document_key, storage_path, byte_size, content_type)
values ('72000000-0000-4000-8000-000000000010', '72000000-0000-4000-8000-000000000001', 'Demo.docx', 'word',
  'document-key-version-1', '72000000-0000-4000-8000-000000000001/72000000-0000-4000-8000-000000000010/v1.docx', 4,
  'application/vnd.openxmlformats-officedocument.wordprocessingml.document');

select is((atum.promote_demo_document_save('72000000-0000-4000-8000-000000000010', 'document-key-version-1',
  'document-key-version-2', '72000000-0000-4000-8000-000000000001/72000000-0000-4000-8000-000000000010/v2.docx', 8,
  'application/vnd.openxmlformats-officedocument.wordprocessingml.document')->>'promoted')::boolean, true, 'current callback promotes');
select is((select current_version from atum.demo_documents where id = '72000000-0000-4000-8000-000000000010'), 2::bigint, 'promotion advances version');
select is((atum.promote_demo_document_save('72000000-0000-4000-8000-000000000010', 'document-key-version-1',
  'attacker-key-version-3', '72000000-0000-4000-8000-000000000001/72000000-0000-4000-8000-000000000010/stale.docx', 9,
  'application/vnd.openxmlformats-officedocument.wordprocessingml.document')->>'promoted')::boolean, false, 'stale callback is fenced');
select is((select current_version from atum.demo_documents where id = '72000000-0000-4000-8000-000000000010'), 2::bigint, 'stale callback cannot advance version');
select is((select current_document_key from atum.demo_documents where id = '72000000-0000-4000-8000-000000000010'), 'document-key-version-2', 'stale callback cannot replace key');
select is((select storage_path from atum.demo_documents where id = '72000000-0000-4000-8000-000000000010'), '72000000-0000-4000-8000-000000000001/72000000-0000-4000-8000-000000000010/v2.docx', 'stale callback cannot replace bytes pointer');

select * from finish();
rollback;
