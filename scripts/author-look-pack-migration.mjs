import { readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");
const migrationPath = join(root, "supabase/migrations/0318_look_packs.sql");
const seed = JSON.parse(readFileSync(join(root, "supabase/seeds/look-packs/seed-packs.json"), "utf8"));
const compact = JSON.stringify(seed).replaceAll("$look_pack_seed$", "");
const block = `-- BEGIN GENERATED LOOK PACK SEEDS
do $seed_block$
declare seed jsonb := $look_pack_seed$${compact}$look_pack_seed$::jsonb; entry jsonb; published jsonb;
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
-- END GENERATED LOOK PACK SEEDS`;

const source = readFileSync(migrationPath, "utf8");
const pattern = /-- BEGIN GENERATED LOOK PACK SEEDS[\s\S]*?-- END GENERATED LOOK PACK SEEDS/u;
if (!pattern.test(source)) throw new Error("0318 seed markers are missing");
const generated = source.replace(pattern, block);
if (process.argv.includes("--check")) {
  if (generated !== source) throw new Error("0318 generated Look Pack seeds changed");
} else writeFileSync(migrationPath, generated);
process.stdout.write(`LOOK_PACK_MIGRATION_SEEDS_OK packs=${seed.packs.length}\n`);
