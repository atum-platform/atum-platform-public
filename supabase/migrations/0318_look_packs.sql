-- Atum Look Pack v1: reviewed, finite presentation data and immutable assets.
-- 0315 Bot API, 0316 agent sweep and 0317 company avatar are held by their
-- concurrent lanes; this migration is deliberately independent of them.

insert into storage.buckets(id,name,public,file_size_limit,allowed_mime_types)
values('look-assets','look-assets',true,1500000,array['image/svg+xml','image/webp','image/png'])
on conflict(id) do update set public=true,file_size_limit=excluded.file_size_limit,
  allowed_mime_types=excluded.allowed_mime_types;

create table atum.look_packs(
  id uuid primary key,
  publisher_kind text not null check(publisher_kind in('app','atum')),
  app_id uuid references atum.apps(id),
  pack_key text not null check(pack_key ~ '^[a-z][a-z0-9_-]{0,63}$'),
  name jsonb not null check(jsonb_typeof(name)='object' and name<>'{}'::jsonb and octet_length(name::text)<=2048),
  current_version integer,
  gallery_order integer check(gallery_order between 1 and 24),
  replacement_pending boolean not null default false,
  created_at timestamptz not null default clock_timestamp(),
  updated_at timestamptz not null default clock_timestamp(),
  check((publisher_kind='app')=(app_id is not null)),
  check((publisher_kind='atum')=(gallery_order is not null))
);
create unique index look_packs_app_unique on atum.look_packs(app_id) where publisher_kind='app';
create unique index look_packs_atum_key_unique on atum.look_packs(pack_key) where publisher_kind='atum';
create unique index look_packs_gallery_order_unique on atum.look_packs(gallery_order) where gallery_order is not null;

create table atum.look_assets(
  sha256 text primary key check(sha256 ~ '^[a-f0-9]{64}$'),
  mime text not null check(mime in('image/svg+xml','image/webp','image/png')),
  byte_size integer not null check(byte_size between 1 and 1500000),
  width integer not null check(width between 1 and 4096),
  height integer not null check(height between 1 and 4096 and width::bigint*height<=12000000),
  storage_path text not null unique check(storage_path=sha256),
  approved_by text,
  approved_at timestamptz,
  stored_at timestamptz,
  created_at timestamptz not null default clock_timestamp(),
  check((approved_by is null)=(approved_at is null))
);

create table atum.look_asset_variants(
  canonical_sha256 text not null references atum.look_assets(sha256) deferrable initially deferred,
  sha256 text not null references atum.look_assets(sha256) deferrable initially deferred,
  kind text not null check(kind in('vector','raster')),
  variant_use text not null check(variant_use in('full','thumb')),
  primary key(canonical_sha256,sha256)
);
create index look_asset_variants_blob_idx on atum.look_asset_variants(sha256);

create table atum.look_asset_approvals(
  id bigint generated always as identity primary key,
  canonical_sha256 text not null references atum.look_assets(sha256),
  publisher_kind text not null check(publisher_kind in('app','atum')),
  app_id uuid references atum.apps(id),
  approved_by text,
  approved_at timestamptz,
  created_at timestamptz not null default clock_timestamp(),
  check((publisher_kind='app')=(app_id is not null)),
  check((approved_by is null)=(approved_at is null))
);
create unique index look_asset_approvals_publisher_unique on atum.look_asset_approvals(
  canonical_sha256,publisher_kind,coalesce(app_id,'00000000-0000-0000-0000-000000000000'::uuid));

create table atum.look_pack_versions(
  pack_id uuid not null references atum.look_packs(id),
  version integer not null check(version between 1 and 2147483647),
  state text not null check(state in('pending_review','published','rejected','withdrawn')),
  submission jsonb not null check(octet_length(submission::text)<=16384),
  published jsonb not null check(octet_length(published::text)<=16384),
  digest text not null check(digest ~ '^[a-f0-9]{64}$' and published->>'digest'=digest),
  asset_digests text[] not null default '{}',
  blob_digests text[] not null default '{}',
  new_asset_digests text[] not null default '{}',
  problems jsonb not null default '[]' check(jsonb_typeof(problems)='array'),
  source text not null default 'submission' check(source in('submission','seed','rollback')),
  submitted_by text not null check(length(btrim(submitted_by)) between 3 and 200),
  reviewed_by text,
  review_reason text check(review_reason is null or review_reason in('imagery_not_allowed','imagery_misleading','imagery_quality')),
  created_at timestamptz not null default clock_timestamp(),
  reviewed_at timestamptz,
  published_at timestamptz,
  withdrawn_at timestamptz,
  primary key(pack_id,version),
  unique(digest),
  check(cardinality(asset_digests)<=6 and cardinality(blob_digests)<=36),
  check(asset_digests <@ blob_digests),
  check(state<>'pending_review' or cardinality(new_asset_digests)>0),
  check((reviewed_by is null)=(reviewed_at is null)),
  check((state='published')=(published_at is not null) or state in('withdrawn')),
  check((state='withdrawn')=(withdrawn_at is not null))
);
alter table atum.look_packs add constraint look_packs_current_version_fk
  foreign key(id,current_version) references atum.look_pack_versions(pack_id,version) deferrable initially deferred;

create function atum_private.look_pack_version_guard() returns trigger
language plpgsql set search_path='' as $$
begin
  if tg_op='DELETE' then raise exception 'look_pack_version_immutable' using errcode='22023'; end if;
  if (to_jsonb(new)-array['state','reviewed_by','review_reason','reviewed_at','published_at','withdrawn_at'])
      is distinct from
     (to_jsonb(old)-array['state','reviewed_by','review_reason','reviewed_at','published_at','withdrawn_at']) then
    raise exception 'look_pack_version_immutable' using errcode='22023';
  end if;
  if not ((old.state='pending_review' and new.state in('published','rejected'))
       or (old.state='published' and new.state='withdrawn')) then
    raise exception 'look_pack_state_transition_invalid' using errcode='22023';
  end if;
  return new;
end $$;
create trigger look_pack_versions_immutable before update or delete on atum.look_pack_versions
  for each row execute function atum_private.look_pack_version_guard();

create function atum_private.look_pack_sha_array_valid(value text[],maximum integer) returns boolean
language sql immutable set search_path='' as $$
  select value is not null and cardinality(value)<=maximum
    and cardinality(value)=cardinality(array(select distinct x from unnest(value) x))
    and not exists(select 1 from unnest(value) x where x !~ '^[a-f0-9]{64}$')
$$;

create function atum_private.look_pack_published_digests(value jsonb,include_variants boolean) returns text[]
language sql immutable set search_path='' as $$
  select coalesce(array_agg(distinct digest order by digest),'{}') from (
    select asset->>'sha256' digest from jsonb_path_query(value,'$.**.asset') asset where not include_variants
    union all
    select variant->>'sha256' digest from jsonb_path_query(value,'$.**.asset.variants[*]') variant where include_variants
  ) d where digest ~ '^[a-f0-9]{64}$'
$$;

create function atum.look_asset_register(p_operator text,p_asset jsonb) returns jsonb
language plpgsql security definer set search_path='' as $$
declare existing atum.look_assets; target_app uuid; target_kind text;
begin
  if p_operator is null or length(btrim(p_operator)) not between 3 and 200
    or p_asset is null or jsonb_typeof(p_asset)<>'object'
    or p_asset-array['sha256','canonical_sha256','kind','mime','bytes','width','height','use','publisher']<>'{}'::jsonb
    or not(p_asset?&array['sha256','canonical_sha256','kind','mime','bytes','width','height','use','publisher']) then
    raise exception 'look_pack_invalid' using errcode='22023';
  end if;
  target_kind:=p_asset#>>'{publisher,kind}';
  target_app:=nullif(p_asset#>>'{publisher,app_id}','')::uuid;
  insert into atum.look_assets(sha256,mime,byte_size,width,height,storage_path,stored_at)
  values(p_asset->>'sha256',p_asset->>'mime',(p_asset->>'bytes')::integer,(p_asset->>'width')::integer,
    (p_asset->>'height')::integer,p_asset->>'sha256',clock_timestamp())
  on conflict(sha256) do nothing;
  select * into existing from atum.look_assets where sha256=p_asset->>'sha256' for update;
  if not found or existing.mime<>p_asset->>'mime' or existing.byte_size<>(p_asset->>'bytes')::integer
    or existing.width<>(p_asset->>'width')::integer or existing.height<>(p_asset->>'height')::integer
    then
    raise exception 'look_asset_digest_conflict' using errcode='PT409';
  end if;
  update atum.look_assets set stored_at=coalesce(stored_at,clock_timestamp()) where sha256=existing.sha256;
  insert into atum.look_asset_variants(canonical_sha256,sha256,kind,variant_use)
  values(p_asset->>'canonical_sha256',p_asset->>'sha256',p_asset->>'kind',p_asset->>'use')
  on conflict(canonical_sha256,sha256) do update set kind=excluded.kind,variant_use=excluded.variant_use
  where atum.look_asset_variants.kind=excluded.kind and atum.look_asset_variants.variant_use=excluded.variant_use;
  if not found and not exists(select 1 from atum.look_asset_variants where canonical_sha256=p_asset->>'canonical_sha256'
      and sha256=p_asset->>'sha256' and kind=p_asset->>'kind' and variant_use=p_asset->>'use') then
    raise exception 'look_asset_digest_conflict' using errcode='PT409'; end if;
  insert into atum.look_asset_approvals(canonical_sha256,publisher_kind,app_id)
  values(p_asset->>'canonical_sha256',target_kind,target_app) on conflict do nothing;
  return jsonb_build_object('sha256',existing.sha256,'stored',true);
end $$;

create function atum.look_pack_submit(p_operator text,p_publisher_kind text,p_app_id uuid,p_pack_key text,
  p_submission jsonb,p_published jsonb,p_asset_digests text[],p_blob_digests text[],p_replacement_pending boolean default false)
returns jsonb language plpgsql security definer set search_path='' as $$
declare target atum.look_packs; next_version integer; target_pack uuid; new_assets text[]; target_state text;
  published_assets text[]; published_blobs text[];
begin
  if p_operator is null or length(btrim(p_operator)) not between 3 and 200 or p_publisher_kind not in('app','atum')
    or (p_publisher_kind='app')<>(p_app_id is not null) or p_pack_key !~ '^[a-z][a-z0-9_-]{0,63}$'
    or p_submission->>'profile'<>'atum.look-pack/1' or p_published->>'profile'<>'atum.look-pack/1'
    or p_published->>'digest' !~ '^[a-f0-9]{64}$'
    or not atum_private.look_pack_sha_array_valid(p_asset_digests,6)
    or not atum_private.look_pack_sha_array_valid(p_blob_digests,36)
    or not(p_asset_digests<@p_blob_digests) then raise exception 'look_pack_invalid' using errcode='22023'; end if;
  published_assets:=atum_private.look_pack_published_digests(p_published,false);
  published_blobs:=atum_private.look_pack_published_digests(p_published,true);
  if published_assets<>p_asset_digests or published_blobs<>p_blob_digests then
    raise exception 'look_pack_asset_manifest_mismatch' using errcode='22023'; end if;
  target_pack:=(p_published->>'pack_id')::uuid;
  if p_publisher_kind='app' and p_published#>>'{publisher,kind}'<>'app'
    or p_publisher_kind='app' and (p_published#>>'{publisher,app_id}')::uuid<>p_app_id
    or p_publisher_kind='atum' and p_published#>>'{publisher,kind}'<>'atum' then
    raise exception 'look_pack_publisher_mismatch' using errcode='22023'; end if;
  perform pg_advisory_xact_lock(hashtextextended('look-pack:'||p_publisher_kind||':'||coalesce(p_app_id::text,p_pack_key),0));
  select * into target from atum.look_packs where
    (p_publisher_kind='app' and publisher_kind='app' and app_id=p_app_id)
    or (p_publisher_kind='atum' and publisher_kind='atum' and pack_key=p_pack_key) for update;
  if not found then
    insert into atum.look_packs(id,publisher_kind,app_id,pack_key,name,gallery_order,replacement_pending)
    values(target_pack,p_publisher_kind,p_app_id,p_pack_key,p_published->'name',
      case when p_publisher_kind='atum' then coalesce((select max(gallery_order)+1 from atum.look_packs where publisher_kind='atum'),1) end,
      p_replacement_pending) returning * into target;
  elsif target.id<>target_pack then raise exception 'look_pack_id_mismatch' using errcode='PT409'; end if;
  select coalesce(max(version),0)+1 into next_version from atum.look_pack_versions where pack_id=target.id;
  if (p_published->>'version')::integer<>next_version then raise exception 'look_pack_version_conflict' using errcode='PT409'; end if;
  if exists(select 1 from unnest(p_blob_digests) d left join atum.look_assets a on a.sha256=d
      where a.sha256 is null) then
    raise exception 'look_asset_unknown' using errcode='22023'; end if;
  if exists(
    select 1 from jsonb_path_query(p_published,'$.**.asset') asset
    cross join lateral jsonb_array_elements(asset->'variants') variant
    left join atum.look_assets a on a.sha256=variant->>'sha256'
      and a.mime=variant->>'mime' and a.byte_size=(variant->>'bytes')::integer
      and a.width=(variant->>'width')::integer and a.height=(variant->>'height')::integer
    left join atum.look_asset_variants r on r.canonical_sha256=asset->>'sha256' and r.sha256=a.sha256
      and r.kind=asset->>'kind' and r.variant_use=variant->>'use'
    where a.sha256 is null or r.sha256 is null
  ) then raise exception 'look_asset_manifest_mismatch' using errcode='22023'; end if;
  if exists(select 1 from unnest(p_asset_digests) d left join atum.look_asset_approvals a
      on a.canonical_sha256=d and a.publisher_kind=p_publisher_kind and a.app_id is not distinct from p_app_id
      where a.id is null) then raise exception 'look_asset_unknown' using errcode='22023'; end if;
  select coalesce(array_agg(d order by d),'{}') into new_assets from unnest(p_asset_digests) d
    left join atum.look_asset_approvals a on a.canonical_sha256=d and a.publisher_kind=p_publisher_kind
      and a.app_id is not distinct from p_app_id and a.approved_at is not null where a.id is null;
  target_state:=case when cardinality(new_assets)>0 then 'pending_review' else 'published' end;
  insert into atum.look_pack_versions(pack_id,version,state,submission,published,digest,asset_digests,blob_digests,
    new_asset_digests,submitted_by,published_at)
  values(target.id,next_version,target_state,p_submission,p_published,p_published->>'digest',p_asset_digests,p_blob_digests,
    new_assets,p_operator,case when target_state='published' then clock_timestamp() end);
  update atum.look_packs set name=p_published->'name',replacement_pending=p_replacement_pending,
    current_version=case when target_state='published' then next_version else current_version end,updated_at=clock_timestamp()
    where id=target.id;
  return jsonb_build_object('state',target_state,'pack_id',target.id,'version',next_version,'problems','[]'::jsonb);
end $$;

create function atum.look_pack_review(p_operator text,p_pack_id uuid,p_version integer,p_decision text,p_reason text default null)
returns jsonb language plpgsql security definer set search_path='' as $$
declare candidate atum.look_pack_versions; target atum.look_packs;
begin
  if p_operator is null or length(btrim(p_operator)) not between 3 and 200 or p_decision not in('approve','reject')
    or (p_decision='approve' and p_reason is not null)
    or (p_decision='reject' and p_reason not in('imagery_not_allowed','imagery_misleading','imagery_quality')) then
    raise exception 'look_pack_review_invalid' using errcode='22023'; end if;
  select * into candidate from atum.look_pack_versions where pack_id=p_pack_id and version=p_version for update;
  if not found then raise exception 'look_pack_not_found' using errcode='P0002'; end if;
  if candidate.state<>'pending_review' then raise exception 'look_pack_not_pending' using errcode='PT409'; end if;
  select * into target from atum.look_packs where id=p_pack_id for update;
  if p_decision='approve' then
    update atum.look_asset_approvals set approved_by=p_operator,approved_at=clock_timestamp()
      where canonical_sha256=any(candidate.new_asset_digests) and publisher_kind=target.publisher_kind
        and app_id is not distinct from target.app_id and approved_at is null;
    update atum.look_assets set approved_by=coalesce(approved_by,p_operator),approved_at=coalesce(approved_at,clock_timestamp())
      where sha256 in(select sha256 from atum.look_asset_variants where canonical_sha256=any(candidate.new_asset_digests));
    update atum.look_pack_versions set state='published',reviewed_by=p_operator,reviewed_at=clock_timestamp(),
      published_at=clock_timestamp() where pack_id=p_pack_id and version=p_version;
    update atum.look_packs set current_version=p_version,updated_at=clock_timestamp() where id=p_pack_id;
    return jsonb_build_object('state','published','pack_id',p_pack_id,'version',p_version);
  end if;
  update atum.look_pack_versions set state='rejected',reviewed_by=p_operator,reviewed_at=clock_timestamp(),review_reason=p_reason
    where pack_id=p_pack_id and version=p_version;
  return jsonb_build_object('state','rejected','pack_id',p_pack_id,'version',p_version,'reason',p_reason);
end $$;

create function atum.look_pack_withdraw(p_operator text,p_pack_id uuid) returns jsonb
language plpgsql security definer set search_path='' as $$
declare target atum.look_packs;
begin
  if p_operator is null or length(btrim(p_operator)) not between 3 and 200 then raise exception 'look_pack_invalid' using errcode='22023'; end if;
  select * into target from atum.look_packs where id=p_pack_id for update;
  if not found or target.current_version is null then raise exception 'look_pack_not_found' using errcode='P0002'; end if;
  update atum.look_pack_versions set state='withdrawn',withdrawn_at=clock_timestamp()
    where pack_id=target.id and version=target.current_version and state='published';
  update atum.look_packs set current_version=null,updated_at=clock_timestamp() where id=target.id;
  return jsonb_build_object('state','withdrawn','pack_id',target.id);
end $$;

create function atum.look_pack_for_apps(p_app_ids uuid[]) returns jsonb
language sql security definer stable set search_path='' as $$
  select coalesce(jsonb_agg(jsonb_build_object('app_id',p.app_id,'look',v.published) order by p.app_id),'[]'::jsonb)
  from atum.look_packs p join atum.look_pack_versions v on(v.pack_id,v.version)=(p.id,p.current_version)
  where p.publisher_kind='app' and p.app_id=any(coalesce(p_app_ids,'{}')) and v.state='published'
    and not exists(select 1 from unnest(v.blob_digests) d left join atum.look_assets a on a.sha256=d
      where a.sha256 is null or a.stored_at is null)
$$;

create function atum.look_gallery() returns jsonb language sql security definer stable set search_path='' as $$
  select jsonb_build_object('profile','atum.look-gallery/1','items',coalesce(jsonb_agg(v.published order by p.gallery_order),'[]'::jsonb))
  from atum.look_packs p join atum.look_pack_versions v on(v.pack_id,v.version)=(p.id,p.current_version)
  where p.publisher_kind='atum' and v.state='published'
    and not exists(select 1 from unnest(v.blob_digests) d left join atum.look_assets a on a.sha256=d
      where a.sha256 is null or a.stored_at is null)
$$;

create function atum.look_asset_resolve(p_sha256 text) returns jsonb language sql security definer stable set search_path='' as $$
  select jsonb_build_object('sha256',sha256,'mime',mime,'bytes',byte_size,'width',width,'height',height,
    'storage_path',storage_path) from atum.look_assets where sha256=p_sha256 and stored_at is not null
$$;

create function atum.look_pack_pending_reviews() returns jsonb language sql security definer stable set search_path='' as $$
  select coalesce(jsonb_agg(jsonb_build_object('pack_id',p.id,'key',p.pack_key,'publisher_kind',p.publisher_kind,
    'app_id',p.app_id,'version',v.version,'published',v.published,'new_asset_digests',v.new_asset_digests,
    'created_at',v.created_at) order by v.created_at),'[]'::jsonb)
  from atum.look_packs p join atum.look_pack_versions v on v.pack_id=p.id where v.state='pending_review'
$$;

create function atum.look_pack_status(p_publisher_kind text,p_app_id uuid,p_pack_key text) returns jsonb
language sql security definer stable set search_path='' as $$
  select jsonb_build_object('pack_id',p.id,'next_version',coalesce((select max(version)+1 from atum.look_pack_versions where pack_id=p.id),1),
    'published',case when p.current_version is null then null else (select published from atum.look_pack_versions
      where pack_id=p.id and version=p.current_version) end,
    'pending',coalesce((select jsonb_build_object('version',version,'state',state,'problems',problems)
      from atum.look_pack_versions where pack_id=p.id and state in('pending_review','rejected') order by version desc limit 1),'null'::jsonb))
  from atum.look_packs p where (p_publisher_kind='app' and p.publisher_kind='app' and p.app_id=p_app_id)
    or (p_publisher_kind='atum' and p.publisher_kind='atum' and p.pack_key=p_pack_key)
$$;

alter table atum.look_packs enable row level security;
alter table atum.look_assets enable row level security;
alter table atum.look_asset_variants enable row level security;
alter table atum.look_asset_approvals enable row level security;
alter table atum.look_pack_versions enable row level security;
revoke all on atum.look_packs,atum.look_assets,atum.look_asset_variants,atum.look_asset_approvals,atum.look_pack_versions
  from public,anon,authenticated,service_role;
revoke all on function atum_private.look_pack_version_guard(),atum_private.look_pack_sha_array_valid(text[],integer),
  atum_private.look_pack_published_digests(jsonb,boolean),
  atum.look_asset_register(text,jsonb),
  atum.look_pack_submit(text,text,uuid,text,jsonb,jsonb,text[],text[],boolean),
  atum.look_pack_review(text,uuid,integer,text,text),atum.look_pack_withdraw(text,uuid),
  atum.look_pack_for_apps(uuid[]),atum.look_gallery(),atum.look_asset_resolve(text),atum.look_pack_pending_reviews(),
  atum.look_pack_status(text,uuid,text)
  from public,anon,authenticated,service_role;
grant execute on function atum.look_asset_register(text,jsonb),
  atum.look_pack_submit(text,text,uuid,text,jsonb,jsonb,text[],text[],boolean),
  atum.look_pack_review(text,uuid,integer,text,text),atum.look_pack_withdraw(text,uuid),
  atum.look_pack_for_apps(uuid[]),atum.look_gallery(),atum.look_asset_resolve(text),atum.look_pack_pending_reviews(),
  atum.look_pack_status(text,uuid,text)
  to service_role;

comment on table atum.look_packs is '0318: stable publisher Look Pack identities and current published heads';
comment on table atum.look_pack_versions is '0318: immutable reviewed atum.look-pack/1 versions';
comment on table atum.look_assets is '0318: content-addressed immutable Look Pack asset metadata; bytes live in Storage';
comment on table atum.look_asset_approvals is '0318: per-publisher approval memory for canonical Look Pack imagery';

-- BEGIN GENERATED LOOK PACK SEEDS
do $seed_block$
declare seed jsonb := $look_pack_seed${"profile":"atum.look-pack-seeds/1","packs":[{"key":"moon","gallery_order":null,"replacement_pending":false,"submission":{"profile":"atum.look-pack/1","name":{"vi":"Moon","en":"Moon"},"accent":{"light":"#D8612F","dark":null},"chat":{"background":{"light":{"tone":"dark","base":"#0E1D60","layers":[{"asset":{"file":"moon-gravity-well-atum.svg"},"fit":"cover","tile_px":null,"position":"center","opacity":0.38}]},"dark":null},"tokens":{"colors":{"foreground":"#FFFFFF","background":"#0E1D60","owner_bubble":"#F7F6F2","app_bubble":"#FFFFFF","bubble_foreground":"#151515","border":"#DDDFE7"},"radii":{"owner_bubble":"xl-tail-end","app_bubble":"xl-tail-start","composer":"pill"},"fonts":{"ui":"be-vietnam-pro","body":"literata"},"composer":{"fill":"#F7F6F2","ink":"#151515","action":"#0E1D60","action_ink":"#FFFFFF"}}},"start_card":{"band":{"tone":"dark","base":"#0E1D60","layers":[{"asset":{"file":"moon-gravity-well-atum.svg"},"fit":"cover","tile_px":null,"position":"center","opacity":0.45}]}},"regions":{}},"published":{"profile":"atum.look-pack/1","pack_id":"18f735cb-b7d1-4d55-9a27-350522573426","version":1,"publisher":{"kind":"app","app_id":"00000000-0000-4000-8000-000000000002"},"name":{"vi":"Moon","en":"Moon"},"accent":{"light":"#D8612F","dark":null},"chat":{"background":{"light":{"tone":"dark","base":"#0E1D60","layers":[{"asset":{"sha256":"7b6e946ecb9cbbe0dd1fe6ea799150b2394694f608f5350223265509d34c62dc","kind":"vector","width":600,"height":600,"variants":[{"mime":"image/svg+xml","sha256":"7b6e946ecb9cbbe0dd1fe6ea799150b2394694f608f5350223265509d34c62dc","bytes":40182,"width":600,"height":600,"use":"full"},{"mime":"image/webp","sha256":"d641c5f367275faf52797a8895054d764603692dc7dbb111260c78d8a35b99c2","bytes":88666,"width":1440,"height":1440,"use":"full"},{"mime":"image/webp","sha256":"e2eb38a09fdc6f2f281d21105e8a3203352d9eab73070532b4fd4484e75800d1","bytes":186522,"width":2880,"height":2880,"use":"full"},{"mime":"image/webp","sha256":"a1e49e7d056adb62e9e4fee67f81079ce76c736942a50fb71edc84c5920027ab","bytes":7980,"width":240,"height":160,"use":"thumb"}]},"fit":"cover","tile_px":null,"position":"center","opacity":0.38}]},"dark":null},"tokens":{"colors":{"foreground":"#FFFFFF","background":"#0E1D60","owner_bubble":"#F7F6F2","app_bubble":"#FFFFFF","bubble_foreground":"#151515","border":"#DDDFE7"},"radii":{"owner_bubble":"xl-tail-end","app_bubble":"xl-tail-start","composer":"pill"},"fonts":{"ui":"be-vietnam-pro","body":"literata"},"composer":{"fill":"#F7F6F2","ink":"#151515","action":"#0E1D60","action_ink":"#FFFFFF"}}},"start_card":{"band":{"tone":"dark","base":"#0E1D60","layers":[{"asset":{"sha256":"7b6e946ecb9cbbe0dd1fe6ea799150b2394694f608f5350223265509d34c62dc","kind":"vector","width":600,"height":600,"variants":[{"mime":"image/svg+xml","sha256":"7b6e946ecb9cbbe0dd1fe6ea799150b2394694f608f5350223265509d34c62dc","bytes":40182,"width":600,"height":600,"use":"full"},{"mime":"image/webp","sha256":"d641c5f367275faf52797a8895054d764603692dc7dbb111260c78d8a35b99c2","bytes":88666,"width":1440,"height":1440,"use":"full"},{"mime":"image/webp","sha256":"e2eb38a09fdc6f2f281d21105e8a3203352d9eab73070532b4fd4484e75800d1","bytes":186522,"width":2880,"height":2880,"use":"full"},{"mime":"image/webp","sha256":"a1e49e7d056adb62e9e4fee67f81079ce76c736942a50fb71edc84c5920027ab","bytes":7980,"width":240,"height":160,"use":"thumb"}]},"fit":"cover","tile_px":null,"position":"center","opacity":0.45}]}},"regions":{},"derived":{"light":{"worst":"#606A96","ink":"#FFFFFFFF","ink_soft":"#FFFFFFF2","ink_muted":"#FFFFFFE6","ink_faint":"#FFFFFFB3","line":"#FFFFFFA6","scrim":"#0E1D60"}},"digest":"0af489681150a7cc503fa8cd4e9e9413c573ae1ea0a04d0823f88e2dcb816d71"}},{"key":"andy","gallery_order":null,"replacement_pending":false,"submission":{"profile":"atum.look-pack/1","name":{"vi":"Andy","en":"Andy"},"accent":{"light":"#2C8078","dark":null},"chat":null,"start_card":null,"regions":{}},"published":{"profile":"atum.look-pack/1","pack_id":"9bf42c2e-7531-4439-b5e9-a39320ebef8d","version":1,"publisher":{"kind":"app","app_id":"00000000-0000-4000-8000-000000000003"},"name":{"vi":"Andy","en":"Andy"},"accent":{"light":"#2C8078","dark":null},"chat":null,"start_card":null,"regions":{},"derived":{},"digest":"3a37659786a7caedf2de7d291ecfdfaf2b0115b09b6af9bc57a5d12f75e608ee"}},{"key":"skinexa","gallery_order":null,"replacement_pending":false,"submission":{"profile":"atum.look-pack/1","name":{"vi":"Skinexa","en":"Skinexa"},"accent":{"light":"#691AA5","dark":"#8E51FF"},"chat":null,"start_card":null,"regions":{}},"published":{"profile":"atum.look-pack/1","pack_id":"bf1b33d4-54dc-4bcf-9759-dacf9c8fef6b","version":1,"publisher":{"kind":"app","app_id":"337ead93-5add-4977-b4c9-88a6cdc531bc"},"name":{"vi":"Skinexa","en":"Skinexa"},"accent":{"light":"#691AA5","dark":"#8E51FF"},"chat":null,"start_card":null,"regions":{},"derived":{},"digest":"baabf2a9f2276a6c267c6f9d9459bbda1ace287f7afe4ac744d7809897d5c41b"}},{"key":"paper","gallery_order":1,"replacement_pending":true,"submission":{"profile":"atum.look-pack/1","name":{"vi":"Giấy","en":"Paper"},"accent":null,"chat":{"background":{"light":{"tone":"light","base":"#EEE8DC","layers":[]},"dark":{"tone":"dark","base":"#242321","layers":[]}},"tokens":null},"start_card":null,"regions":{}},"published":{"profile":"atum.look-pack/1","pack_id":"5e952dad-5c95-4b93-b63d-8f3fb4b29616","version":1,"publisher":{"kind":"atum"},"name":{"vi":"Giấy","en":"Paper"},"accent":null,"chat":{"background":{"light":{"tone":"light","base":"#EEE8DC","layers":[]},"dark":{"tone":"dark","base":"#242321","layers":[]}},"tokens":null},"start_card":null,"regions":{},"derived":{"light":{"worst":"#EEE8DC","ink":"#151515FF","ink_soft":"#151515B3","ink_muted":"#151515A6","ink_faint":"#1515158C","line":"#15151580","scrim":"#EEE8DC"},"dark":{"worst":"#242321","ink":"#FFFFFFFF","ink_soft":"#FFFFFF8C","ink_muted":"#FFFFFF80","ink_faint":"#FFFFFF66","line":"#FFFFFF59","scrim":"#242321"}},"digest":"b5bbd08c0991319e3a8d2209414093eec87b45f3caf537a8761a4f6853381a22"}},{"key":"mist","gallery_order":2,"replacement_pending":true,"submission":{"profile":"atum.look-pack/1","name":{"vi":"Sương","en":"Mist"},"accent":null,"chat":{"background":{"light":{"tone":"light","base":"#E7EEF2","layers":[]},"dark":{"tone":"dark","base":"#20292F","layers":[]}},"tokens":null},"start_card":null,"regions":{}},"published":{"profile":"atum.look-pack/1","pack_id":"1b70d3a3-687c-4d6d-b0d8-8ab58316d40a","version":1,"publisher":{"kind":"atum"},"name":{"vi":"Sương","en":"Mist"},"accent":null,"chat":{"background":{"light":{"tone":"light","base":"#E7EEF2","layers":[]},"dark":{"tone":"dark","base":"#20292F","layers":[]}},"tokens":null},"start_card":null,"regions":{},"derived":{"light":{"worst":"#E7EEF2","ink":"#151515FF","ink_soft":"#151515A6","ink_muted":"#15151599","ink_faint":"#1515158C","line":"#15151580","scrim":"#E7EEF2"},"dark":{"worst":"#20292F","ink":"#FFFFFFFF","ink_soft":"#FFFFFF8C","ink_muted":"#FFFFFF80","ink_faint":"#FFFFFF66","line":"#FFFFFF59","scrim":"#20292F"}},"digest":"305a858597bb0a6a0001332aa5a4c53f14879531f1ca6af2be3b25341bb65d77"}},{"key":"silk","gallery_order":3,"replacement_pending":true,"submission":{"profile":"atum.look-pack/1","name":{"vi":"Lụa","en":"Silk"},"accent":null,"chat":{"background":{"light":{"tone":"light","base":"#F0E7EC","layers":[]},"dark":{"tone":"dark","base":"#292127","layers":[]}},"tokens":null},"start_card":null,"regions":{}},"published":{"profile":"atum.look-pack/1","pack_id":"6d9f0274-4499-4e95-a803-94849627ea43","version":1,"publisher":{"kind":"atum"},"name":{"vi":"Lụa","en":"Silk"},"accent":null,"chat":{"background":{"light":{"tone":"light","base":"#F0E7EC","layers":[]},"dark":{"tone":"dark","base":"#292127","layers":[]}},"tokens":null},"start_card":null,"regions":{},"derived":{"light":{"worst":"#F0E7EC","ink":"#151515FF","ink_soft":"#151515B3","ink_muted":"#151515A6","ink_faint":"#1515158C","line":"#15151580","scrim":"#F0E7EC"},"dark":{"worst":"#292127","ink":"#FFFFFFFF","ink_soft":"#FFFFFF8C","ink_muted":"#FFFFFF80","ink_faint":"#FFFFFF66","line":"#FFFFFF59","scrim":"#292127"}},"digest":"c626deacb0fa66f6eee60d8eef8ff08eb837e735980284a4cb64bbd8796e37b2"}},{"key":"grain","gallery_order":4,"replacement_pending":true,"submission":{"profile":"atum.look-pack/1","name":{"vi":"Hạt","en":"Grain"},"accent":null,"chat":{"background":{"light":{"tone":"light","base":"#ECEBE7","layers":[]},"dark":{"tone":"dark","base":"#242526","layers":[]}},"tokens":null},"start_card":null,"regions":{}},"published":{"profile":"atum.look-pack/1","pack_id":"777d5ae7-801e-49df-9634-1e5dca4dfe3d","version":1,"publisher":{"kind":"atum"},"name":{"vi":"Hạt","en":"Grain"},"accent":null,"chat":{"background":{"light":{"tone":"light","base":"#ECEBE7","layers":[]},"dark":{"tone":"dark","base":"#242526","layers":[]}},"tokens":null},"start_card":null,"regions":{},"derived":{"light":{"worst":"#ECEBE7","ink":"#151515FF","ink_soft":"#151515B3","ink_muted":"#151515A6","ink_faint":"#1515158C","line":"#15151580","scrim":"#ECEBE7"},"dark":{"worst":"#242526","ink":"#FFFFFFFF","ink_soft":"#FFFFFF8C","ink_muted":"#FFFFFF80","ink_faint":"#FFFFFF66","line":"#FFFFFF59","scrim":"#242526"}},"digest":"de20599bd24eea82920599acb3c68c2cbf2b0115882b2c718fbc23bb44f05c9b"}},{"key":"night","gallery_order":5,"replacement_pending":true,"submission":{"profile":"atum.look-pack/1","name":{"vi":"Đêm","en":"Night"},"accent":null,"chat":{"background":{"light":{"tone":"dark","base":"#0C1526","layers":[]},"dark":{"tone":"dark","base":"#080E19","layers":[]}},"tokens":null},"start_card":null,"regions":{}},"published":{"profile":"atum.look-pack/1","pack_id":"1eca254e-4590-4597-a156-2a25422bf335","version":1,"publisher":{"kind":"atum"},"name":{"vi":"Đêm","en":"Night"},"accent":null,"chat":{"background":{"light":{"tone":"dark","base":"#0C1526","layers":[]},"dark":{"tone":"dark","base":"#080E19","layers":[]}},"tokens":null},"start_card":null,"regions":{},"derived":{"light":{"worst":"#0C1526","ink":"#FFFFFFFF","ink_soft":"#FFFFFF8C","ink_muted":"#FFFFFF80","ink_faint":"#FFFFFF66","line":"#FFFFFF59","scrim":"#0C1526"},"dark":{"worst":"#080E19","ink":"#FFFFFFFF","ink_soft":"#FFFFFF8C","ink_muted":"#FFFFFF80","ink_faint":"#FFFFFF66","line":"#FFFFFF59","scrim":"#080E19"}},"digest":"dc0a6e5f08a75b06f3d9dab48b1add36b678c4bf9e19f73fc561cba5e23f7c72"}},{"key":"forest","gallery_order":6,"replacement_pending":true,"submission":{"profile":"atum.look-pack/1","name":{"vi":"Rừng","en":"Forest"},"accent":null,"chat":{"background":{"light":{"tone":"light","base":"#E1E9E0","layers":[]},"dark":{"tone":"dark","base":"#1D2A20","layers":[]}},"tokens":null},"start_card":null,"regions":{}},"published":{"profile":"atum.look-pack/1","pack_id":"d47689b4-0389-46ca-ab2d-b4471db0db60","version":1,"publisher":{"kind":"atum"},"name":{"vi":"Rừng","en":"Forest"},"accent":null,"chat":{"background":{"light":{"tone":"light","base":"#E1E9E0","layers":[]},"dark":{"tone":"dark","base":"#1D2A20","layers":[]}},"tokens":null},"start_card":null,"regions":{},"derived":{"light":{"worst":"#E1E9E0","ink":"#151515FF","ink_soft":"#151515B3","ink_muted":"#151515A6","ink_faint":"#1515158C","line":"#15151580","scrim":"#E1E9E0"},"dark":{"worst":"#1D2A20","ink":"#FFFFFFFF","ink_soft":"#FFFFFF8C","ink_muted":"#FFFFFF80","ink_faint":"#FFFFFF66","line":"#FFFFFF59","scrim":"#1D2A20"}},"digest":"19107fc422cde95e97f58e5087aef6f111cdbfb9c4a6b40cece87ff107c2903a"}}]}$look_pack_seed$::jsonb; entry jsonb; published jsonb;
  target_app uuid; canonical jsonb; variant jsonb; canonical_digests text[]; blob_digests text[];
begin
  for entry in select value from jsonb_array_elements(seed->'packs') loop
    published:=entry->'published';
    target_app:=case when published#>>'{publisher,kind}'='app' then (published#>>'{publisher,app_id}')::uuid end;
    if target_app is not null and not exists(select 1 from atum.apps where id=target_app) then continue; end if;
    insert into atum.look_packs(id,publisher_kind,app_id,pack_key,name,current_version,gallery_order,replacement_pending)
    values((published->>'pack_id')::uuid,published#>>'{publisher,kind}',target_app,entry->>'key',published->'name',null,
      (entry->>'gallery_order')::integer,(entry->>'replacement_pending')::boolean);
    select coalesce(array_agg(distinct a->>'sha256' order by a->>'sha256'),'{}'),
      coalesce(array_agg(distinct v->>'sha256' order by v->>'sha256'),'{}')
      into canonical_digests,blob_digests
    from jsonb_path_query(published,'$.**.asset') a
    left join lateral jsonb_array_elements(a->'variants') v on true;
    insert into atum.look_pack_versions(pack_id,version,state,submission,published,digest,asset_digests,
      blob_digests,new_asset_digests,source,submitted_by,published_at)
    values((published->>'pack_id')::uuid,1,'published',entry->'submission',
      published,published->>'digest',canonical_digests,blob_digests,'{}','seed','seed:owner-authorized-2026-10-26',clock_timestamp());
    for canonical in select distinct asset from jsonb_path_query(published,'$.**.asset') asset loop
      for variant in select value from jsonb_array_elements(canonical->'variants') loop
        insert into atum.look_assets(sha256,mime,byte_size,width,height,storage_path,approved_by,approved_at)
        values(variant->>'sha256',variant->>'mime',(variant->>'bytes')::integer,
          (variant->>'width')::integer,(variant->>'height')::integer,variant->>'sha256',
          'seed:owner-authorized-2026-10-26',clock_timestamp())
        on conflict(sha256) do nothing;
        insert into atum.look_asset_variants(canonical_sha256,sha256,kind,variant_use)
        values(canonical->>'sha256',variant->>'sha256',canonical->>'kind',variant->>'use') on conflict do nothing;
      end loop;
      insert into atum.look_asset_approvals(canonical_sha256,publisher_kind,app_id,approved_by,approved_at)
      values(canonical->>'sha256',published#>>'{publisher,kind}',target_app,
        'seed:owner-authorized-2026-10-26',clock_timestamp()) on conflict do nothing;
    end loop;
    update atum.look_packs set current_version=1 where id=(published->>'pack_id')::uuid;
  end loop;
end $seed_block$;
-- END GENERATED LOOK PACK SEEDS
