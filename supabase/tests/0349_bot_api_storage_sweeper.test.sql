begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(24);

select has_function('atum','bot_api_storage_sweep_candidates',array['timestamp with time zone','integer'],
  'bounded Bot API storage candidate authority exists');
select has_function('atum','bot_api_storage_retention_receipt',array[]::text[],
  'read-only retention receipt authority exists');
select ok(has_function_privilege('service_role',
  'atum.bot_api_storage_sweep_candidates(timestamp with time zone,integer)','execute')
  and has_function_privilege('service_role','atum.bot_api_storage_retention_receipt()','execute'),
  'service role can select candidates and read the receipt');
select ok(not has_function_privilege('public',
  'atum.bot_api_storage_sweep_candidates(timestamp with time zone,integer)','execute')
  and not has_function_privilege('anon',
    'atum.bot_api_storage_sweep_candidates(timestamp with time zone,integer)','execute')
  and not has_function_privilege('authenticated','atum.bot_api_storage_retention_receipt()','execute'),
  'public client roles cannot inspect retention candidates or receipts');
select is(atum.bot_api_storage_retention_receipt(),jsonb_build_object(
  'bucket','atum-messaging-v1','bot-api-objects/',31,'bot-api-ingress/',31,
  'batch_limit',1000,'schedule_utc','17 3 * * *','mechanism','vercel-cron-storage-api','migration','0349'),
  'receipt freezes the deployed bucket, prefixes, age, batch, schedule and mechanism');
select throws_ok($$select atum.bot_api_storage_sweep_candidates('2026-10-29T00:00:00Z',0)$$,
  '22023','bot_api_invalid','zero batch size is refused');
select throws_ok($$select atum.bot_api_storage_sweep_candidates('2026-10-29T00:00:00Z',1001)$$,
  '22023','bot_api_invalid','Storage API limit cannot be exceeded');

insert into storage.buckets(id,name,public)
values ('0349-unrelated','0349-unrelated',false)
on conflict(id) do nothing;

insert into atum_private.bot_api_apps(app_id,bot_id,transport_mode)
values ('00000000-0000-4000-8000-000000000002','00000000-0000-4000-8000-000000000002','bot_api')
on conflict(app_id) do nothing;

insert into atum_private.bot_api_admissions(
  id,app_id,source_transport,room_ref,event_ref,source_kind,mode,admitted_room_ref,
  chat_id,update_id,public_update,access_epoch,admitted_at
) values (
  '03490000-0000-4000-8000-000000000001','00000000-0000-4000-8000-000000000002',
  'client_sync','room-0349','event-0349','message','bot_api','room-0349',349000,349000,
  '{"update_id":349000,"message":{"photo":[{"file_id":"file_0349pendingingress"}]}}'::jsonb,
  1,'2026-09-01T00:00:00Z'
);
insert into atum_private.bot_api_media(
  app_id,chat_id,file_id,file_unique_id,file_path,object_ref,mime,byte_size,width,height,
  access_epoch,expires_at,created_at
) values (
  '00000000-0000-4000-8000-000000000002',349000,
  'file_0349pendingingress','fu_0349pendingingress','media/0349/pending-ingress.jpg',
  'bot-api-ingress/pending-ingress.jpg','image/jpeg',100,10,10,1,
  '2026-09-02T00:00:00Z','2026-09-01T00:00:00Z'
);
insert into atum_private.bot_api_deliveries(
  delivery_id,admission_id,app_id,chat_id,update_id,config_epoch,state,next_attempt_at,
  exact_body,exact_body_sha256,updated_at
) values (
  '03490000-0000-4000-8000-000000000002','03490000-0000-4000-8000-000000000001',
  '00000000-0000-4000-8000-000000000002',349000,349000,1,'pending','2026-10-29T00:00:00Z',
  '{"update_id":349000,"message":{"photo":[{"file_id":"file_0349pendingingress"}]}}',
  repeat('a',64),'2026-10-29T00:00:00Z'
);
insert into atum_private.bot_api_outbound(
  id,app_id,bot_id,chat_id,room_ref,method,request,message,request_sha256,matrix_txn_id,
  device_generation,state,created_at,updated_at
) values (
  '03490000-0000-4000-8000-000000000003','00000000-0000-4000-8000-000000000002',
  '00000000-0000-4000-8000-000000000002',349001,'room-0349-out','sendPhoto',
  '{"photo_sizes":[{"object_ref":"bot-api-objects/pending-outbound.jpg"}]}'::jsonb,'{}'::jsonb,
  repeat('b',64),'atum-bot-0349pendingoutbound',1,'reserved',
  '2026-09-01T00:00:00Z','2026-10-29T00:00:00Z'
);

insert into storage.objects(id,bucket_id,name,created_at) values
  ('03490000-0000-4000-8000-000000000010','atum-messaging-v1','bot-api-objects/exact-boundary.jpg','2026-09-28T00:00:00Z'),
  ('03490000-0000-4000-8000-000000000011','atum-messaging-v1','bot-api-objects/older-by-microsecond.jpg','2026-09-27T23:59:59.999999Z'),
  ('03490000-0000-4000-8000-000000000012','atum-messaging-v1','bot-api-objects/young.jpg','2026-09-28T00:00:00.000001Z'),
  ('03490000-0000-4000-8000-000000000013','atum-messaging-v1','bot-api-objects/expired-object.jpg','2026-09-01T00:00:00Z'),
  ('03490000-0000-4000-8000-000000000014','atum-messaging-v1','bot-api-ingress/expired-ingress.jpg','2026-09-01T00:00:00Z'),
  ('03490000-0000-4000-8000-000000000015','atum-messaging-v1','agent-home/never-delete.bin','2026-09-01T00:00:00Z'),
  ('03490000-0000-4000-8000-000000000016','0349-unrelated','bot-api-objects/wrong-bucket.jpg','2026-09-01T00:00:00Z'),
  ('03490000-0000-4000-8000-000000000017','atum-messaging-v1','bot-api-objects/pending-outbound.jpg','2026-09-01T00:00:00Z'),
  ('03490000-0000-4000-8000-000000000018','atum-messaging-v1','bot-api-ingress/pending-ingress.jpg','2026-09-01T00:00:00Z');
select ok(not ('bot-api-objects/exact-boundary.jpg'=any(
  atum.bot_api_storage_sweep_candidates('2026-10-29T00:00:00Z',1000))),
  'an object exactly 31 days old is retained');
select ok('bot-api-objects/older-by-microsecond.jpg'=any(
  atum.bot_api_storage_sweep_candidates('2026-10-29T00:00:00Z',1000)),
  'the first instant older than 31 days is eligible');
select ok(not ('bot-api-objects/young.jpg'=any(
  atum.bot_api_storage_sweep_candidates('2026-10-29T00:00:00Z',1000))),
  'a younger object is retained');
select ok('bot-api-objects/expired-object.jpg'=any(
  atum.bot_api_storage_sweep_candidates('2026-10-29T00:00:00Z',1000)),
  'an expired object-prefix object is eligible');
select ok('bot-api-ingress/expired-ingress.jpg'=any(
  atum.bot_api_storage_sweep_candidates('2026-10-29T00:00:00Z',1000)),
  'an expired ingress-prefix object is eligible');
select ok(not ('agent-home/never-delete.bin'=any(
  atum.bot_api_storage_sweep_candidates('2026-10-29T00:00:00Z',1000))),
  'an unrelated prefix in the shared bucket is isolated');
select ok(not ('bot-api-objects/wrong-bucket.jpg'=any(
  atum.bot_api_storage_sweep_candidates('2026-10-29T00:00:00Z',1000))),
  'the same prefix in another bucket is isolated');
select ok(not ('bot-api-objects/pending-outbound.jpg'=any(
  atum.bot_api_storage_sweep_candidates('2026-10-29T00:00:00Z',1000))),
  'an object referenced by an active outbound delivery is retained');
select ok(not ('bot-api-ingress/pending-ingress.jpg'=any(
  atum.bot_api_storage_sweep_candidates('2026-10-29T00:00:00Z',1000))),
  'an object referenced by an active webhook delivery is retained');

update atum_private.bot_api_outbound set state='confirmed'
where id='03490000-0000-4000-8000-000000000003';
update atum_private.bot_api_deliveries
set state='accepted',terminal_at='2026-10-29T00:00:00Z'
where delivery_id='03490000-0000-4000-8000-000000000002';
select ok('bot-api-objects/pending-outbound.jpg'=any(
  atum.bot_api_storage_sweep_candidates('2026-10-29T00:00:00Z',1000)),
  'a completed outbound delivery no longer pins its object');
select ok('bot-api-ingress/pending-ingress.jpg'=any(
  atum.bot_api_storage_sweep_candidates('2026-10-29T00:00:00Z',1000)),
  'an accepted webhook delivery no longer pins its object');

insert into storage.objects(id,bucket_id,name,created_at)
select extensions.gen_random_uuid(),'atum-messaging-v1',
  'bot-api-objects/bulk-'||lpad(i::text,4,'0')||'.jpg','2026-09-01T00:00:00Z'::timestamptz
from generate_series(1,1001) i;
select is(cardinality(atum.bot_api_storage_sweep_candidates('2026-10-29T00:00:00Z',1000)),1000,
  'each candidate batch is bounded to the Storage API maximum');
select ok((select bool_and(path like 'bot-api-objects/%' or path like 'bot-api-ingress/%')
  from unnest(atum.bot_api_storage_sweep_candidates('2026-10-29T00:00:00Z',1000)) path),
  'every returned path remains inside one of the two exact prefixes');

select is(
  atum.bot_api_storage_sweep_candidates('2026-10-29T00:00:00Z',1000),
  atum.bot_api_storage_sweep_candidates('2026-10-29T00:00:00Z',1000),
  'a read-only rerun returns the same deterministic bounded batch');
select is(cardinality(atum.bot_api_storage_sweep_candidates('2026-10-29T00:00:00Z',1000)),1000,
  'a rerun remains bounded until the Storage API removes the selected objects');
select is((select count(*) from storage.objects
  where bucket_id='atum-messaging-v1'
    and (name like 'bot-api-objects/%' or name like 'bot-api-ingress/%')),1008::bigint,
  'candidate selection never deletes Storage metadata');
select ok((select position('delete from storage.' in lower(prosrc))=0
  from pg_proc where oid=
    'atum.bot_api_storage_sweep_candidates(timestamp with time zone,integer)'::regprocedure),
  'the selector body contains no direct Storage deletion');

select * from finish();
rollback;
