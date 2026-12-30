begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select * from no_plan();

select has_table('atum','look_packs','stable pack identities exist');
select has_table('atum','look_pack_versions','immutable pack versions exist');
select has_table('atum','look_assets','content-addressed asset metadata exists');
select has_table('atum','look_asset_approvals','per-publisher imagery approvals exist');
select is((select public from storage.buckets where id='look-assets'),true,'the Look Pack bucket is public-read');
select is((select file_size_limit from storage.buckets where id='look-assets'),1500000::bigint,'the bucket enforces the raster byte ceiling');
select is((select count(*) from atum.look_packs where publisher_kind='atum'),6::bigint,'six Atum gallery packs are seeded');
select is((select count(*) from atum.look_packs where publisher_kind='atum' and replacement_pending),6::bigint,
  'all six stand-in gallery grounds are marked for replacement');
select is((atum.look_gallery()->>'profile'),'atum.look-gallery/1','the gallery uses its frozen profile');
select is(jsonb_array_length(atum.look_gallery()->'items'),6,'the gallery serves six published entries');
select is((atum.look_gallery()#>>'{items,0,name,vi}'),'Giấy','gallery order begins with Giấy');
select is((atum.look_gallery()#>>'{items,5,name,vi}'),'Rừng','gallery order ends with Rừng');

select ok(has_function_privilege('service_role','atum.look_pack_submit(text,text,uuid,text,jsonb,jsonb,text[],text[],boolean)','EXECUTE')
  and not has_function_privilege('authenticated','atum.look_pack_submit(text,text,uuid,text,jsonb,jsonb,text[],text[],boolean)','EXECUTE')
  and not has_function_privilege('anon','atum.look_pack_submit(text,text,uuid,text,jsonb,jsonb,text[],text[],boolean)','EXECUTE'),
  'pack submission is service-role only');
select ok(has_function_privilege('service_role','atum.look_pack_review(text,uuid,integer,text,text)','EXECUTE')
  and not has_function_privilege('public','atum.look_pack_review(text,uuid,integer,text,text)','EXECUTE'),
  'operator review is service-role only');
select ok(has_function_privilege('service_role','atum.look_pack_status(text,uuid,text)','EXECUTE')
  and not has_function_privilege('authenticated','atum.look_pack_status(text,uuid,text)','EXECUTE'),
  'the operator import status read is service-role only');
select is((atum.look_pack_status('app','00000000-0000-4000-8000-000000000002','moon')->>'next_version')::integer,2,
  'the seeded Moon pack reports the next monotonic version');
select ok(not has_table_privilege('service_role','atum.look_pack_versions','SELECT')
  and not has_table_privilege('authenticated','atum.look_assets','SELECT'),
  'clients and service callers use bounded RPCs rather than table grants');

select is(jsonb_array_length(atum.look_pack_for_apps(array['00000000-0000-4000-8000-000000000002'::uuid])),0,
  'Moon is not projected before every seeded blob is stored');
select is((atum.look_pack_for_apps(array['00000000-0000-4000-8000-000000000003'::uuid])#>>'{0,look,accent,light}'),'#2C8078',
  'Andy is seeded as an accent-only pack');
select is((select published#>>'{derived,light,worst}' from atum.look_pack_versions
  where pack_id='18f735cb-b7d1-4d55-9a27-350522573426' and version=1),'#606A96',
  'Moon stores the platform-computed worst pixel');
select is((select published#>>'{derived,light,ink_muted}' from atum.look_pack_versions
  where pack_id='18f735cb-b7d1-4d55-9a27-350522573426' and version=1),'#FFFFFFE6',
  'Moon stores the 0.90 muted ink');
select is((select digest from atum.look_pack_versions
  where pack_id='18f735cb-b7d1-4d55-9a27-350522573426' and version=1),
  '0af489681150a7cc503fa8cd4e9e9413c573ae1ea0a04d0823f88e2dcb816d71','Moon stores the portable L0 digest');

create function pg_temp.mark_moon_stored() returns integer language plpgsql as $$
declare a record; n integer:=0;
begin
  for a in select b.*,v.canonical_sha256,v.kind,v.variant_use,p.app_id from atum.look_asset_approvals p
    join atum.look_asset_variants v on v.canonical_sha256=p.canonical_sha256
    join atum.look_assets b on b.sha256=v.sha256
    where p.app_id='00000000-0000-4000-8000-000000000002' loop
    perform atum.look_asset_register('operator:test',jsonb_build_object(
      'sha256',a.sha256,'canonical_sha256',a.canonical_sha256,'kind',a.kind,'mime',a.mime,'bytes',a.byte_size,
      'width',a.width,'height',a.height,'use',a.variant_use,'publisher',jsonb_build_object('kind','app','app_id',a.app_id)));
    n:=n+1;
  end loop;
  return n;
end $$;
select is(pg_temp.mark_moon_stored(),4,'the four real Moon blobs are registered as stored');
select is(jsonb_array_length(atum.look_pack_for_apps(array['00000000-0000-4000-8000-000000000002'::uuid])),1,
  'Moon projects as soon as every digest-pinned blob is stored');
select is((atum.look_pack_for_apps(array['00000000-0000-4000-8000-000000000002'::uuid])#>>'{0,look,chat,background,light,base}'),
  '#0E1D60','the projected Moon descriptor carries its real navy ground');
select is((atum.look_asset_resolve('7b6e946ecb9cbbe0dd1fe6ea799150b2394694f608f5350223265509d34c62dc')->>'mime'),
  'image/svg+xml','the canonical Moon digest resolves to SVG metadata');

select is((atum.look_asset_register('operator:test',jsonb_build_object(
  'sha256',repeat('b',64),'canonical_sha256',repeat('b',64),'kind','vector','mime','image/svg+xml','bytes',10,
  'width',10,'height',10,'use','full','publisher',jsonb_build_object('kind','app','app_id','00000000-0000-4000-8000-000000000002')))->>'stored'),
  'true','a new canonical image can be registered without approving it');

create function pg_temp.moon_candidate(p_version integer,p_digest text,p_asset text) returns jsonb language sql stable as $$
  with base as(select published from atum.look_pack_versions
    where pack_id='18f735cb-b7d1-4d55-9a27-350522573426' and version=1),
  asset as(select jsonb_build_object('sha256',p_asset,'kind','vector','width',10,'height',10,'variants',jsonb_build_array(
    jsonb_build_object('mime','image/svg+xml','sha256',p_asset,'bytes',10,'width',10,'height',10,'use','full'))) value)
  select jsonb_set(jsonb_set(jsonb_set(jsonb_set(base.published,'{version}',to_jsonb(p_version)),
    '{digest}',to_jsonb(p_digest)), '{chat,background,light,layers,0,asset}',asset.value),
    '{start_card,band,layers,0,asset}',asset.value) from base,asset
$$;

select throws_ok($$select atum.look_pack_submit('operator:test','app','00000000-0000-4000-8000-000000000002',
  'moon',(select submission from atum.look_pack_versions where pack_id='18f735cb-b7d1-4d55-9a27-350522573426' and version=1),
  pg_temp.moon_candidate(2,repeat('c',64),repeat('b',64)),'{}',array[repeat('b',64)],false)$$,
  '22023','look_pack_asset_manifest_mismatch','the RPC derives assets from published bytes instead of trusting an array');

select is((atum.look_pack_submit('operator:test','app','00000000-0000-4000-8000-000000000002','moon',
  (select submission from atum.look_pack_versions where pack_id='18f735cb-b7d1-4d55-9a27-350522573426' and version=1),
  pg_temp.moon_candidate(2,repeat('c',64),repeat('b',64)),array[repeat('b',64)],array[repeat('b',64)],false)->>'state'),
  'pending_review','a genuinely new image waits for operator review');
select is((select current_version from atum.look_packs where pack_key='moon'),1,'pending art does not replace the published head');
select is((atum.look_pack_review('operator:test','18f735cb-b7d1-4d55-9a27-350522573426',2,'approve',null)->>'state'),
  'published','one operator action publishes reviewed imagery');
select ok((select approved_at is not null and approved_by='operator:test' from atum.look_asset_approvals
    where canonical_sha256=repeat('b',64) and app_id='00000000-0000-4000-8000-000000000002'),
  'review remembers the approved publisher asset digest');
select is((select current_version from atum.look_packs where pack_key='moon'),2,'approval advances the published head');

select is((atum.look_asset_register('operator:test',jsonb_build_object(
  'sha256',repeat('b',64),'canonical_sha256',repeat('b',64),'kind','vector','mime','image/svg+xml','bytes',10,
  'width',10,'height',10,'use','full','publisher',jsonb_build_object('kind','app','app_id','00000000-0000-4000-8000-000000000003')))->>'stored'),
  'true','another publisher can reuse identical immutable bytes');
create function pg_temp.andy_candidate() returns jsonb language sql stable as $$
  select jsonb_set(jsonb_set(jsonb_set(jsonb_set(pg_temp.moon_candidate(2,repeat('e',64),repeat('b',64)),
    '{pack_id}',to_jsonb('9bf42c2e-7531-4439-b5e9-a39320ebef8d'::text)),
    '{publisher,app_id}',to_jsonb('00000000-0000-4000-8000-000000000003'::text)),
    '{name}',jsonb_build_object('vi','Andy','en','Andy')),'{accent}',jsonb_build_object('light','#2C8078','dark',null))
$$;
select is((atum.look_pack_submit('operator:test','app','00000000-0000-4000-8000-000000000003','andy',
  (select submission from atum.look_pack_versions where pack_id='9bf42c2e-7531-4439-b5e9-a39320ebef8d' and version=1),
  pg_temp.andy_candidate(),array[repeat('b',64)],array[repeat('b',64)],false)->>'state'),'pending_review',
  'Moon approval does not approve the same art for Andy');
select is((atum.look_pack_review('operator:test','9bf42c2e-7531-4439-b5e9-a39320ebef8d',2,'reject','imagery_misleading')->>'state'),
  'rejected','the second publisher review remains independent');

select is((atum.look_pack_submit('operator:test','app','00000000-0000-4000-8000-000000000002','moon',
  (select submission from atum.look_pack_versions where pack_id='18f735cb-b7d1-4d55-9a27-350522573426' and version=1),
  pg_temp.moon_candidate(3,repeat('d',64),repeat('b',64)),array[repeat('b',64)],array[repeat('b',64)],false)->>'state'),
  'published','a token-only resubmit reusing approved art auto-publishes');
select is((select current_version from atum.look_packs where pack_key='moon'),3,'the token-only publish advances monotonically');
select throws_ok($$update atum.look_pack_versions set digest=repeat('e',64)
  where pack_id='18f735cb-b7d1-4d55-9a27-350522573426' and version=3$$,
  '22023','look_pack_version_immutable','published payload bytes are immutable');
select is((atum.look_pack_withdraw('operator:test','18f735cb-b7d1-4d55-9a27-350522573426')->>'state'),'withdrawn',
  'withdraw removes the pack from descriptors without deleting assets');
select is(jsonb_array_length(atum.look_pack_for_apps(array['00000000-0000-4000-8000-000000000002'::uuid])),0,
  'a withdrawn pack is absent from the app projection');
select ok(atum.look_asset_resolve(repeat('b',64)) is not null,'withdrawal leaves immutable asset digests fetchable');

select * from finish();
rollback;
