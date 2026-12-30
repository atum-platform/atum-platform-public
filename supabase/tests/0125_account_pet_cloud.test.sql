begin;
create extension if not exists pgtap with schema extensions;
select plan(19);
select has_table('atum_private','account_pets','personal pet records are private');
select is((select public from storage.buckets where id='account-pets'),false,'pet bundle bucket is private');
select ok(not has_table_privilege('service_role','atum_private.account_pets','SELECT'),'service cannot read pet rows directly');
select ok(has_function_privilege('service_role','atum.desktop_write_account_pet(uuid,uuid,bigint,text,text,text)','EXECUTE') and not has_function_privilege('authenticated','atum.desktop_write_account_pet(uuid,uuid,bigint,text,text,text)','EXECUTE'),'pet RPCs are service-only');
insert into auth.users(id,instance_id,aud,role,email,encrypted_password,email_confirmed_at,raw_app_meta_data,raw_user_meta_data,created_at,updated_at) values
('12400000-0000-4000-8000-000000000001','00000000-0000-0000-0000-000000000000','authenticated','authenticated','pet-owner@example.test','',now(),'{}','{}',now(),now());
select is((atum.desktop_reserve_account_pet_content('12400000-0000-4000-8000-000000000001',repeat('a',64),100))->>'storage_path','12400000-0000-4000-8000-000000000001/'||repeat('a',64)||'.json','content path derives from owner');
select is((atum.desktop_reserve_account_pet_content('12400000-0000-4000-8000-000000000001',repeat('a',64),100))->>'storage_path','12400000-0000-4000-8000-000000000001/'||repeat('a',64)||'.json','immutable reservation retries');
select throws_ok($$select atum.desktop_reserve_account_pet_content('12400000-0000-4000-8000-000000000001',repeat('a',64),101)$$,'22023','invalid_pet_content','hash byte mismatch rejected');
create temporary table saved_pet as select atum.desktop_write_account_pet('12400000-0000-4000-8000-000000000001','12500000-0000-4000-8000-000000000001',0,'Mèo','',repeat('a',64)) result;
select is((select result->>'revision' from saved_pet),'1','first pet record starts at revision one');
select is((select result->>'byte_size' from saved_pet),'100','record derives bytes from reserved blob');
select is((atum.desktop_write_account_pet('12400000-0000-4000-8000-000000000001','12500000-0000-4000-8000-000000000002',0,'Mèo','',repeat('a',64)))->>'pet_id','12500000-0000-4000-8000-000000000001','same owner hash dedupes to original record');
select is((atum.desktop_write_account_pet('12400000-0000-4000-8000-000000000001','12500000-0000-4000-8000-000000000004',0,'Another pet','',repeat('a',64)))->>'pet_id','12500000-0000-4000-8000-000000000004','same artwork with distinct cosmetics retains a separate identity');
select throws_ok($$select atum.desktop_write_account_pet('12400000-0000-4000-8000-000000000001','12500000-0000-4000-8000-000000000001',0,'Changed','',repeat('a',64))$$,'PT409','revision_conflict','stale write conflicts');
select atum.desktop_reserve_account_pet_content('12400000-0000-4000-8000-000000000001',repeat('c',64),100);
-- This used to stub `atum_private.catalog_item_hashes`, because on main the
-- store did not exist yet. Migration 0120 creates it for real, with a foreign
-- key to `catalog_items`, so the stub now collides and a positional insert no
-- longer fits. Register a real catalog item and hang the hashes off it — the
-- whole file runs inside a transaction that rolls back.
insert into atum_private.catalog_items(
  kind,id,title,summary,detail,glyph,accent,source,featured,sort_order,state,updated_reason)
  values('pet','test/account-pet-cloud',
    '{"vi":"Thú cưng kiểm tra"}','{"vi":"Vật phẩm cho kiểm tra"}',
    '{"description":{"vi":"Vật phẩm cho kiểm tra."},"try_prompt":{"vi":"Chào."},"needs":[]}',
    '🐾','var(--atum-pet-test)',jsonb_build_object('type','bundled','slug','test-account-pet-cloud'),
    false,99,'listed','0125 pet cloud test fixture');
insert into atum_private.catalog_item_hashes(sha256,kind,item_id)
  values(repeat('a',64),'pet','test/account-pet-cloud'),(repeat('b',64),'pet','test/account-pet-cloud');
select throws_ok($$select atum.desktop_read_account_pet_content('12400000-0000-4000-8000-000000000001',repeat('a',64))$$,'42501','catalog_owned','a previously reserved hash becomes unreadable once catalog-owned');
select throws_ok($$select atum.desktop_write_account_pet('12400000-0000-4000-8000-000000000001','12500000-0000-4000-8000-000000000003',0,'Catalog','',repeat('a',64))$$,'42501','catalog_owned','a catalog-owned existing blob cannot publish another record');
select throws_ok($$select atum.desktop_reserve_account_pet_content('12400000-0000-4000-8000-000000000001',repeat('b',64),100)$$,'42501','catalog_owned','known catalog hashes are denied at reservation') ;
select is((atum.desktop_delete_account_pet('12400000-0000-4000-8000-000000000001','12500000-0000-4000-8000-000000000001',1))->>'revision','2','delete creates a newer tombstone');
select ok((atum.desktop_delete_account_pet('12400000-0000-4000-8000-000000000001','12500000-0000-4000-8000-000000000001',2))->>'deleted_at' is not null,'tombstone is positive and idempotent');
select throws_ok($$select atum.desktop_write_account_pet('12400000-0000-4000-8000-000000000001','12500000-0000-4000-8000-000000000001',2,'No restore','',repeat('c',64))$$,'PT409','pet_deleted','tombstoned pet cannot auto-resurrect');
delete from atum_private.catalog_item_hashes;
select is((atum.desktop_write_account_pet('12400000-0000-4000-8000-000000000001','12500000-0000-4000-8000-000000000005',0,'Mèo','',repeat('a',64)))->>'pet_id','12500000-0000-4000-8000-000000000005','a new identity may reuse artwork from a tombstoned pet');
select * from finish(); rollback;
