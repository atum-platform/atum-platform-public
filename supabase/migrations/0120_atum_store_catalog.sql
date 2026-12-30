-- The Atum Store catalog: server-owned items, hashes, offers, offer history,
-- and the publish audit. No table is granted to any role; clients never see a
-- price outside an offer, and only the owner's publish path writes rows.
-- Plan of record: atum-app:docs/plans/2026-09-10-atum-store.md (decisions 1, 6, 9).
-- Fix round FX-P (review 2026-09-11), in place: the install identifier
-- (catalog_item_identifier) is unique per kind across every state, publish
-- rejects a hermes_optional skill whose id differs from its identifier and
-- any identifier collision, and an offer absent from the document is
-- withdrawn (its open version closes) instead of staying purchasable.
--
-- Offer lineage note: catalog_offers.id is the immutable lineage key and the
-- live row carries the current (price, version); a price change closes the open
-- history row, updates the live row in place (version+1) and appends the next
-- catalog_offer_versions row. The immutable history therefore owns
-- (offer_id, version) as its own primary key and references catalog_offers(id)
-- only — an immutable row can never depend on the live row's mutable version.
-- Purchases reference that primary key, so a captured price can never be
-- rewritten. `unique (id, version)` on the live table is declared per the plan
-- and is implied by the primary key; it is kept for the audit reader.

create function atum_private.valid_store_copy(value jsonb)
returns boolean language plpgsql immutable set search_path = '' as $$
declare locale text; entry text;
begin
  -- A locale map: vi is required and non-blank; every locale string is bounded.
  if value is null or pg_catalog.jsonb_typeof(value) <> 'object'
    or not (value ? 'vi') then return false; end if;
  for locale in select pg_catalog.jsonb_object_keys(value) loop
    if locale !~ '^[a-z]{2}$' then return false; end if;
    if pg_catalog.jsonb_typeof(value->locale) <> 'string' then return false; end if;
    entry := value->>locale;
    if pg_catalog.char_length(entry) > 2000 then return false; end if;
  end loop;
  if pg_catalog.char_length(pg_catalog.btrim(value->>'vi')) = 0 then return false; end if;
  return true;
end;
$$;

create function atum_private.valid_store_detail(value jsonb)
returns boolean language plpgsql immutable set search_path = '' as $$
declare need jsonb;
begin
  -- detail = {description: copy, try_prompt: copy, needs: bounded known tags}.
  if value is null or pg_catalog.jsonb_typeof(value) <> 'object'
    or value - array['description','try_prompt','needs'] <> '{}'::jsonb
    or not (value ?& array['description','try_prompt','needs']) then return false; end if;
  if not atum_private.valid_store_copy(value->'description')
    or not atum_private.valid_store_copy(value->'try_prompt') then return false; end if;
  if pg_catalog.jsonb_typeof(value->'needs') <> 'array'
    or pg_catalog.jsonb_array_length(value->'needs') > 8 then return false; end if;
  for need in select pg_catalog.jsonb_array_elements(value->'needs') loop
    if pg_catalog.jsonb_typeof(need) <> 'string'
      or need #>> '{}' not in ('internet','runs-scripts') then return false; end if;
  end loop;
  return true;
end;
$$;

create function atum_private.valid_catalog_source(kind text, source jsonb)
returns boolean language plpgsql immutable set search_path = '' as $$
begin
  -- skill: {type:'hermes_optional', identifier} | {type:'catalog_bundle', sha256}
  -- pet:   {type:'bundled', slug} | {type:'catalog_asset', sha256}
  -- agent: null (reserved)
  if kind = 'agent' then return source is null; end if;
  if source is null or pg_catalog.jsonb_typeof(source) <> 'object' then return false; end if;
  if kind = 'skill' then
    if source->>'type' = 'hermes_optional' then
      return source - array['type','identifier'] = '{}'::jsonb
        and pg_catalog.jsonb_typeof(source->'identifier') = 'string'
        and source->>'identifier' ~ '^[a-z0-9][a-z0-9/_-]{0,127}$';
    end if;
    if source->>'type' = 'catalog_bundle' then
      return source - array['type','sha256'] = '{}'::jsonb
        and pg_catalog.jsonb_typeof(source->'sha256') = 'string'
        and source->>'sha256' ~ '^[a-f0-9]{64}$';
    end if;
    return false;
  end if;
  if kind = 'pet' then
    if source->>'type' = 'bundled' then
      return source - array['type','slug'] = '{}'::jsonb
        and pg_catalog.jsonb_typeof(source->'slug') = 'string'
        and pg_catalog.char_length(pg_catalog.btrim(source->>'slug')) between 1 and 128;
    end if;
    if source->>'type' = 'catalog_asset' then
      return source - array['type','sha256'] = '{}'::jsonb
        and pg_catalog.jsonb_typeof(source->'sha256') = 'string'
        and source->>'sha256' ~ '^[a-f0-9]{64}$';
    end if;
    return false;
  end if;
  return false;
end;
$$;

-- What the gateway installs an item as: the value the signed proof's
-- catalog_owned matches on (fix-round contract C2; review B3/B4). A
-- hermes_optional skill installs as its hub identifier, a bundled pet as its
-- slug; catalog bundles/assets (Track B) and reserved agents install as the
-- catalog id itself. The proof lists it for every item in every state, so it
-- must be unique per kind across every state — made structural by the unique
-- index below and pre-checked by publish for a readable error.
create function atum_private.catalog_item_identifier(kind text, item_id text, source jsonb)
returns text language sql immutable set search_path = '' as $$
  select case
    when kind = 'skill' and source->>'type' = 'hermes_optional' then source->>'identifier'
    when kind = 'pet' and source->>'type' = 'bundled' then source->>'slug'
    else item_id end;
$$;

create table atum_private.catalog_items (
  kind text not null check (kind in ('skill','pet','agent')),
  id text not null check (pg_catalog.length(pg_catalog.btrim(id)) between 1 and 128),
  title jsonb not null check (atum_private.valid_store_copy(title)),
  summary jsonb not null check (atum_private.valid_store_copy(summary)),
  detail jsonb not null check (atum_private.valid_store_detail(detail)),
  glyph text not null check (pg_catalog.length(pg_catalog.btrim(glyph)) between 1 and 16),
  accent text not null check (pg_catalog.length(pg_catalog.btrim(accent)) between 1 and 128),
  source jsonb check (atum_private.valid_catalog_source(kind, source)),
  featured boolean not null default false,
  sort_order integer not null,
  state text not null default 'draft' check (state in ('draft','listed','delisted')),
  updated_reason text not null check (pg_catalog.length(pg_catalog.btrim(updated_reason)) between 3 and 500),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  primary key (kind, id)
);

-- Enforcement matches an install against the identifier alone, so it is
-- unique per kind across every state — delisted and draft included (review:
-- two items sharing one identifier made enforcement ambiguous).
create unique index catalog_item_identifier_unique
  on atum_private.catalog_items(kind, (atum_private.catalog_item_identifier(kind, id, source)));

create table atum_private.catalog_item_hashes (
  sha256 text primary key check (sha256 ~ '^[a-f0-9]{64}$'),
  kind text not null,
  item_id text not null,
  hermes_release text check (hermes_release is null
    or pg_catalog.length(pg_catalog.btrim(hermes_release)) between 1 and 128),
  created_at timestamptz not null default now(),
  foreign key (kind, item_id) references atum_private.catalog_items(kind, id)
);

create table atum_private.catalog_offers (
  id uuid primary key default gen_random_uuid(),
  kind text,
  item_id text,
  operation text check (operation is null or operation in ('hatch_voxel','hatch_illustrated','remix')),
  price_protons bigint not null check (price_protons >= 0),
  version integer not null check (version >= 1),
  active boolean not null default true,
  updated_reason text not null check (pg_catalog.length(pg_catalog.btrim(updated_reason)) between 3 and 500),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check ((item_id is not null) <> (operation is not null)),
  check ((item_id is null) = (kind is null)),
  foreign key (kind, item_id) references atum_private.catalog_items(kind, id),
  unique (id, version)
);
create unique index catalog_one_active_item_offer
  on atum_private.catalog_offers(kind, item_id) where active and item_id is not null;
create unique index catalog_one_active_operation_offer
  on atum_private.catalog_offers(operation) where active and operation is not null;

create table atum_private.catalog_offer_versions (
  offer_id uuid not null,
  version integer not null,
  price_protons bigint not null check (price_protons >= 0),
  activated_at timestamptz not null default now(),
  deactivated_at timestamptz,
  primary key (offer_id, version),
  foreign key (offer_id) references atum_private.catalog_offers(id)
);

-- Immutable history: only closing an open version (deactivated_at null -> now)
-- is allowed; price, identity and timestamps can never change, and no row is
-- ever deleted.
create function atum_private.guard_catalog_offer_version_history()
returns trigger language plpgsql set search_path = '' as $$
begin
  if tg_op = 'DELETE'
    or (pg_catalog.to_jsonb(new) - 'deactivated_at') is distinct from
       (pg_catalog.to_jsonb(old) - 'deactivated_at')
    or (old.deactivated_at is not null and new.deactivated_at is distinct from old.deactivated_at) then
    raise exception 'catalog_offer_version_immutable' using errcode = '22023';
  end if;
  return new;
end;
$$;
create trigger catalog_offer_versions_append_only before update or delete
  on atum_private.catalog_offer_versions
  for each row execute function atum_private.guard_catalog_offer_version_history();

-- seq is the publication order: monotonic, unique, assigned on insert. The
-- head is always the greatest seq. published_at stays human-readable only —
-- now() is transaction-stable, so publishes in one transaction tie on it and
-- a timestamp order would fall back to the random uuid (review finding).
create table atum_private.catalog_publications (
  id uuid primary key default gen_random_uuid(),
  seq bigint not null generated always as identity unique,
  published_at timestamptz not null default now(),
  publisher text not null check (pg_catalog.length(pg_catalog.btrim(publisher)) between 1 and 128),
  reason text not null check (pg_catalog.length(pg_catalog.btrim(reason)) between 3 and 500),
  document_sha256 text not null check (document_sha256 ~ '^[a-f0-9]{64}$'),
  diff jsonb not null
);

alter table atum_private.catalog_items enable row level security;
alter table atum_private.catalog_item_hashes enable row level security;
alter table atum_private.catalog_offers enable row level security;
alter table atum_private.catalog_offer_versions enable row level security;
alter table atum_private.catalog_publications enable row level security;
revoke all on atum_private.catalog_items, atum_private.catalog_item_hashes,
  atum_private.catalog_offers, atum_private.catalog_offer_versions,
  atum_private.catalog_publications
  from public, anon, authenticated, service_role;
revoke all on function atum_private.valid_store_copy(jsonb),
  atum_private.valid_store_detail(jsonb), atum_private.valid_catalog_source(text,jsonb),
  atum_private.catalog_item_identifier(text,text,jsonb),
  atum_private.guard_catalog_offer_version_history()
  from public, anon, authenticated, service_role;

-- Declarative whole-document publish (plan decision 9). The document is
-- validated before any write; the apply is one transaction. Items absent from
-- the document are delisted, never deleted. A price change closes the current
-- immutable version row and opens the next. An offer absent from the document
-- is withdrawn: the live row goes inactive and its open version closes.
-- expected_publication_id fences two publishers: it must equal the current
-- head (null when none), and the head is the publication with the greatest
-- seq — never published_at, which ties within one transaction.
create function atum.publish_store_catalog(document jsonb, reason text, expected_publication_id uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  item_entry jsonb; offer_entry jsonb; hash_entry jsonb;
  item_kind text; item_id text; item_key text; item_identifier text;
  doc_keys text[] := '{}'; doc_identifiers text[] := '{}'; doc_offer_keys text[] := '{}';
  seen_hashes text[] := '{}';
  existing_hash atum_private.catalog_item_hashes%rowtype;
  offer_row atum_private.catalog_offers%rowtype;
  head_id uuid; publication_id uuid; price bigint; target_version integer;
  n_inserted integer := 0; n_updated integer := 0; n_delisted integer := 0;
  n_activated integer := 0; n_deactivated integer := 0; n_hashes integer := 0;
  n_withdrawn integer := 0;
  diff jsonb;
begin
  if reason is null or pg_catalog.char_length(pg_catalog.btrim(reason)) not between 3 and 500 then
    raise exception 'invalid_request' using errcode = '22023',
      detail = 'reason must be 3 to 500 non-blank characters';
  end if;
  if document is null or pg_catalog.jsonb_typeof(document) <> 'object'
    or document - array['version','publisher','items','offers'] <> '{}'::jsonb
    or not (document ?& array['version','publisher','items','offers']) then
    raise exception 'invalid_request' using errcode = '22023',
      detail = 'document must be an object with exactly version, publisher, items, offers';
  end if;
  if pg_catalog.jsonb_typeof(document->'version') <> 'number' or document->>'version' <> '1' then
    raise exception 'invalid_request' using errcode = '22023', detail = 'document version must be 1';
  end if;
  if pg_catalog.jsonb_typeof(document->'publisher') <> 'string'
    or pg_catalog.char_length(pg_catalog.btrim(document->>'publisher')) not between 1 and 128 then
    raise exception 'invalid_request' using errcode = '22023', detail = 'publisher must be a non-blank bounded string';
  end if;
  if pg_catalog.jsonb_typeof(document->'items') <> 'array'
    or pg_catalog.jsonb_typeof(document->'offers') <> 'array' then
    raise exception 'invalid_request' using errcode = '22023', detail = 'items and offers must be arrays';
  end if;

  for item_entry in select pg_catalog.jsonb_array_elements(document->'items') loop
    if pg_catalog.jsonb_typeof(item_entry) <> 'object'
      or item_entry - array['kind','id','title','summary','detail','glyph','accent','source',
                            'featured','sort_order','state','hashes'] <> '{}'::jsonb
      or not (item_entry ?& array['kind','id','title','summary','detail','glyph','accent','source',
                                  'featured','sort_order','state','hashes']) then
      raise exception 'invalid_request' using errcode = '22023',
        detail = 'item must carry exactly the documented fields';
    end if;
    if pg_catalog.jsonb_typeof(item_entry->'kind') <> 'string'
      or item_entry->>'kind' not in ('skill','pet','agent')
      or pg_catalog.jsonb_typeof(item_entry->'id') <> 'string'
      or pg_catalog.char_length(pg_catalog.btrim(item_entry->>'id')) not between 1 and 128 then
      raise exception 'invalid_request' using errcode = '22023', detail = 'item kind or id is invalid';
    end if;
    item_kind := item_entry->>'kind'; item_id := item_entry->>'id';
    if not atum_private.valid_store_copy(item_entry->'title')
      or not atum_private.valid_store_copy(item_entry->'summary')
      or not atum_private.valid_store_detail(item_entry->'detail') then
      raise exception 'invalid_request' using errcode = '22023',
        detail = 'item copy is invalid for ' || item_kind || '/' || item_id;
    end if;
    if pg_catalog.jsonb_typeof(item_entry->'glyph') <> 'string'
      or pg_catalog.char_length(pg_catalog.btrim(item_entry->>'glyph')) not between 1 and 16
      or pg_catalog.jsonb_typeof(item_entry->'accent') <> 'string'
      or pg_catalog.char_length(pg_catalog.btrim(item_entry->>'accent')) not between 1 and 128 then
      raise exception 'invalid_request' using errcode = '22023',
        detail = 'item glyph or accent is invalid for ' || item_kind || '/' || item_id;
    end if;
    if not atum_private.valid_catalog_source(item_kind, item_entry->'source') then
      raise exception 'invalid_request' using errcode = '22023',
        detail = 'item source is incompatible with its kind for ' || item_kind || '/' || item_id;
    end if;
    -- Enforcement matches an install on the identifier, so a hermes_optional
    -- skill's id IS its identifier, and an identifier belongs to one item per
    -- kind — in the document and in the catalog, whatever the states.
    if item_kind = 'skill' and item_entry->'source'->>'type' = 'hermes_optional'
      and item_id <> item_entry->'source'->>'identifier' then
      raise exception 'invalid_request' using errcode = '22023',
        detail = 'a hermes_optional skill id must equal its install identifier';
    end if;
    item_identifier := atum_private.catalog_item_identifier(item_kind, item_id, item_entry->'source');
    if item_kind || pg_catalog.chr(31) || item_identifier = any(doc_identifiers) then
      raise exception 'invalid_request' using errcode = '22023',
        detail = 'two items in a document share one install identifier';
    end if;
    doc_identifiers := doc_identifiers || (item_kind || pg_catalog.chr(31) || item_identifier);
    if exists(select 1 from atum_private.catalog_items i
      where i.kind = item_kind and i.id <> item_id
        and atum_private.catalog_item_identifier(i.kind, i.id, i.source) = item_identifier) then
      raise exception 'invalid_request' using errcode = '22023',
        detail = 'the install identifier already belongs to another catalog item';
    end if;
    if pg_catalog.jsonb_typeof(item_entry->'featured') <> 'boolean' then
      raise exception 'invalid_request' using errcode = '22023',
        detail = 'item featured must be a boolean for ' || item_kind || '/' || item_id;
    end if;
    if pg_catalog.jsonb_typeof(item_entry->'sort_order') <> 'number' then
      raise exception 'invalid_request' using errcode = '22023',
        detail = 'item sort_order must be an integer for ' || item_kind || '/' || item_id;
    end if;
    if pg_catalog.floor((item_entry->>'sort_order')::numeric) <> (item_entry->>'sort_order')::numeric then
      raise exception 'invalid_request' using errcode = '22023',
        detail = 'item sort_order must be an integer for ' || item_kind || '/' || item_id;
    end if;
    if pg_catalog.jsonb_typeof(item_entry->'state') <> 'string'
      or item_entry->>'state' not in ('draft','listed','delisted') then
      raise exception 'invalid_request' using errcode = '22023',
        detail = 'item state is invalid for ' || item_kind || '/' || item_id;
    end if;
    if pg_catalog.jsonb_typeof(item_entry->'hashes') <> 'array' then
      raise exception 'invalid_request' using errcode = '22023',
        detail = 'item hashes must be an array for ' || item_kind || '/' || item_id;
    end if;
    for hash_entry in select pg_catalog.jsonb_array_elements(item_entry->'hashes') loop
      if pg_catalog.jsonb_typeof(hash_entry) <> 'object'
        or hash_entry - array['sha256','hermes_release'] <> '{}'::jsonb
        or not (hash_entry ? 'sha256')
        or pg_catalog.jsonb_typeof(hash_entry->'sha256') <> 'string'
        or hash_entry->>'sha256' !~ '^[a-f0-9]{64}$' then
        raise exception 'invalid_request' using errcode = '22023',
          detail = 'hash entry is invalid for ' || item_kind || '/' || item_id;
      end if;
      if hash_entry ? 'hermes_release'
        and (pg_catalog.jsonb_typeof(hash_entry->'hermes_release') <> 'string'
          or pg_catalog.char_length(pg_catalog.btrim(hash_entry->>'hermes_release')) not between 1 and 128) then
        raise exception 'invalid_request' using errcode = '22023',
          detail = 'hermes_release is invalid for ' || item_kind || '/' || item_id;
      end if;
      if hash_entry->>'sha256' = any(seen_hashes) then
        raise exception 'invalid_request' using errcode = '22023',
          detail = 'a hash may appear only once in a document';
      end if;
      seen_hashes := seen_hashes || (hash_entry->>'sha256');
    end loop;
    item_key := item_kind || pg_catalog.chr(31) || item_id;
    if item_key = any(doc_keys) then
      raise exception 'invalid_request' using errcode = '22023', detail = 'an item may appear only once in a document';
    end if;
    doc_keys := doc_keys || item_key;
  end loop;

  for offer_entry in select pg_catalog.jsonb_array_elements(document->'offers') loop
    if pg_catalog.jsonb_typeof(offer_entry) <> 'object' then
      raise exception 'invalid_request' using errcode = '22023', detail = 'offer must be an object';
    end if;
    if offer_entry ? 'operation' then
      if offer_entry - array['operation','price_protons'] <> '{}'::jsonb
        or pg_catalog.jsonb_typeof(offer_entry->'operation') <> 'string'
        or offer_entry->>'operation' not in ('hatch_voxel','hatch_illustrated','remix') then
        raise exception 'invalid_request' using errcode = '22023', detail = 'operation offer is invalid';
      end if;
      doc_offer_keys := doc_offer_keys || (pg_catalog.chr(30) || (offer_entry->>'operation'));
    else
      if offer_entry - array['kind','item_id','price_protons'] <> '{}'::jsonb
        or not (offer_entry ?& array['kind','item_id'])
        or pg_catalog.jsonb_typeof(offer_entry->'kind') <> 'string'
        or pg_catalog.jsonb_typeof(offer_entry->'item_id') <> 'string' then
        raise exception 'invalid_request' using errcode = '22023', detail = 'item offer is invalid';
      end if;
      item_key := (offer_entry->>'kind') || pg_catalog.chr(31) || (offer_entry->>'item_id');
      if not (item_key = any(doc_keys)) and not exists(
        select 1 from atum_private.catalog_items i
        where i.kind = offer_entry->>'kind' and i.id = offer_entry->>'item_id') then
        raise exception 'invalid_request' using errcode = '22023',
          detail = 'offer references an unknown item';
      end if;
      doc_offer_keys := doc_offer_keys || item_key;
    end if;
    if pg_catalog.jsonb_typeof(offer_entry->'price_protons') <> 'number' then
      raise exception 'invalid_request' using errcode = '22023', detail = 'offer price_protons must be an integer';
    end if;
    if pg_catalog.floor((offer_entry->>'price_protons')::numeric) <> (offer_entry->>'price_protons')::numeric
      or (offer_entry->>'price_protons')::numeric < 0
      or (offer_entry->>'price_protons')::numeric > 1000000000000 then
      raise exception 'invalid_request' using errcode = '22023',
        detail = 'offer price_protons must be a non-negative integer within bounds';
    end if;
  end loop;

  -- The document is valid. Serialize publishers, then fence on the head.
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('atum.publish_store_catalog', 0));
  select p.id into head_id from atum_private.catalog_publications p
    order by p.seq desc limit 1;
  if expected_publication_id is distinct from head_id then
    raise exception 'publication_conflict' using errcode = '40001',
      detail = 'expected_publication_id is not the current head publication';
  end if;

  for item_entry in select pg_catalog.jsonb_array_elements(document->'items') loop
    item_kind := item_entry->>'kind'; item_id := item_entry->>'id';
    if exists(select 1 from atum_private.catalog_items i where i.kind = item_kind and i.id = item_id) then
      n_updated := n_updated + 1;
    else
      n_inserted := n_inserted + 1;
    end if;
    insert into atum_private.catalog_items(
      kind,id,title,summary,detail,glyph,accent,source,featured,sort_order,state,updated_reason)
    values(
      item_kind,item_id,item_entry->'title',item_entry->'summary',item_entry->'detail',
      item_entry->>'glyph',item_entry->>'accent',item_entry->'source',
      (item_entry->>'featured')::boolean,(item_entry->>'sort_order')::integer,
      item_entry->>'state',pg_catalog.btrim(reason))
    on conflict (kind,id) do update set
      title = excluded.title, summary = excluded.summary, detail = excluded.detail,
      glyph = excluded.glyph, accent = excluded.accent, source = excluded.source,
      featured = excluded.featured, sort_order = excluded.sort_order, state = excluded.state,
      updated_reason = excluded.updated_reason, updated_at = pg_catalog.now();
    for hash_entry in select pg_catalog.jsonb_array_elements(item_entry->'hashes') loop
      select * into existing_hash from atum_private.catalog_item_hashes h
        where h.sha256 = hash_entry->>'sha256';
      if existing_hash.sha256 is not null then
        -- A hash belongs to exactly one item, forever.
        if existing_hash.kind <> item_kind or existing_hash.item_id <> item_id then
          raise exception 'invalid_request' using errcode = '22023',
            detail = 'hash already belongs to another catalog item';
        end if;
        update atum_private.catalog_item_hashes h set hermes_release = hash_entry->>'hermes_release'
          where h.sha256 = existing_hash.sha256;
      else
        insert into atum_private.catalog_item_hashes(sha256,kind,item_id,hermes_release)
          values(hash_entry->>'sha256',item_kind,item_id,hash_entry->>'hermes_release');
        n_hashes := n_hashes + 1;
      end if;
    end loop;
  end loop;

  -- Absence means delisted, never deleted (plan decision 10).
  update atum_private.catalog_items i
    set state = 'delisted', updated_reason = pg_catalog.btrim(reason), updated_at = pg_catalog.now()
    where i.state <> 'delisted'
      and not (i.kind || pg_catalog.chr(31) || i.id = any(doc_keys));
  get diagnostics n_delisted = row_count;

  for offer_entry in select pg_catalog.jsonb_array_elements(document->'offers') loop
    price := pg_catalog.floor((offer_entry->>'price_protons')::numeric);
    if offer_entry ? 'operation' then
      select * into offer_row from atum_private.catalog_offers o
        where o.operation = offer_entry->>'operation'
        order by o.version desc limit 1 for update;
    else
      select * into offer_row from atum_private.catalog_offers o
        where o.kind = offer_entry->>'kind' and o.item_id = offer_entry->>'item_id'
        order by o.version desc limit 1 for update;
    end if;
    if offer_row.id is null then
      insert into atum_private.catalog_offers(kind,item_id,operation,price_protons,version,active,updated_reason)
      values(offer_entry->>'kind',offer_entry->>'item_id',offer_entry->>'operation',
        price,1,true,pg_catalog.btrim(reason))
      returning id into offer_row.id;
      insert into atum_private.catalog_offer_versions(offer_id,version,price_protons)
        values(offer_row.id,1,price);
      n_activated := n_activated + 1;
    elsif offer_row.price_protons <> price or not offer_row.active then
      update atum_private.catalog_offer_versions v set deactivated_at = pg_catalog.now()
        where v.offer_id = offer_row.id and v.version = offer_row.version;
      n_deactivated := n_deactivated + 1;
      target_version := offer_row.version + 1;
      update atum_private.catalog_offers o
        set price_protons = price, version = target_version, active = true,
          updated_reason = pg_catalog.btrim(reason), updated_at = pg_catalog.now()
        where o.id = offer_row.id;
      insert into atum_private.catalog_offer_versions(offer_id,version,price_protons)
        values(offer_row.id,target_version,price);
      n_activated := n_activated + 1;
    end if;
  end loop;

  -- An offer absent from the document is withdrawn: the live row goes inactive
  -- and its open immutable version closes (review: publish could never
  -- withdraw an offer, so a removed offer stayed purchasable and the dry run
  -- showed no diff). Absence from the document delists an item but never
  -- revokes ownership; an absent offer is simply no longer for sale.
  for offer_row in select o.* from atum_private.catalog_offers o where o.active loop
    if (case when offer_row.operation is not null
        then pg_catalog.chr(30) || offer_row.operation
        else offer_row.kind || pg_catalog.chr(31) || offer_row.item_id end) = any(doc_offer_keys) then
      continue;
    end if;
    update atum_private.catalog_offer_versions v set deactivated_at = pg_catalog.now()
      where v.offer_id = offer_row.id and v.version = offer_row.version;
    update atum_private.catalog_offers o
      set active = false, updated_reason = pg_catalog.btrim(reason), updated_at = pg_catalog.now()
      where o.id = offer_row.id;
    n_deactivated := n_deactivated + 1;
    n_withdrawn := n_withdrawn + 1;
  end loop;

  diff := pg_catalog.jsonb_build_object(
    'items_inserted',n_inserted,'items_updated',n_updated,'items_delisted',n_delisted,
    'offer_versions_activated',n_activated,'offer_versions_deactivated',n_deactivated,
    'offers_withdrawn',n_withdrawn,'hashes_registered',n_hashes);
  insert into atum_private.catalog_publications(publisher,reason,document_sha256,diff)
  values(pg_catalog.btrim(document->>'publisher'),pg_catalog.btrim(reason),
    pg_catalog.encode(extensions.digest(document::text,'sha256'),'hex'),diff)
  returning id into publication_id;
  return pg_catalog.jsonb_build_object('publication_id',publication_id,'changed',diff);
end;
$$;

revoke all on function atum.publish_store_catalog(jsonb,text,uuid) from public, anon, authenticated;
grant execute on function atum.publish_store_catalog(jsonb,text,uuid) to service_role;

-- Catalog-owned bytes never enter the owner-private CAS (plan decision 6,
-- review B1). Bodies are the 0118 functions with one rule added first; 0118
-- itself is append-only lineage and is not edited.
create or replace function atum.desktop_reserve_assistant_skill_bundle(
  target_user_id uuid, target_assistant_id uuid, content_sha256 text, content_bytes integer
) returns jsonb language plpgsql security definer set search_path = '' as $$
declare a atum.assistants%rowtype; existing_size integer; total_bytes bigint;
begin
  if content_sha256 is not null and exists(
    select 1 from atum_private.catalog_item_hashes h where h.sha256 = content_sha256) then
    raise exception 'catalog_owned' using errcode = '42501';
  end if;
  select * into a from atum.assistants where id = target_assistant_id
    and owner_user_id = target_user_id and status = 'active' for update;
  if not found then raise exception 'assistant_not_found' using errcode = 'P0002'; end if;
  if content_sha256 is null or content_sha256 !~ '^[a-f0-9]{64}$'
    or content_bytes is null or content_bytes not between 1 and 3145728 then
    raise exception 'invalid_bundle' using errcode = '22023'; end if;
  -- All assistants of this owner share the same immutable cache/quota.
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(target_user_id::text, 118));
  select byte_size into existing_size from atum_private.assistant_skill_bundles
    where owner_user_id = target_user_id and sha256 = content_sha256;
  if found and existing_size <> content_bytes then
    raise exception 'invalid_bundle' using errcode = '22023';
  end if;
  if existing_size is null then
    select coalesce(sum(byte_size),0) into total_bytes from atum_private.assistant_skill_bundles
      where owner_user_id = target_user_id;
    if total_bytes + content_bytes > 134217728 then
      raise exception 'payload_too_large' using errcode = '54000'; end if;
    insert into atum_private.assistant_skill_bundles (owner_user_id,sha256,byte_size)
      values (target_user_id,content_sha256,content_bytes);
  end if;
  return jsonb_build_object('storage_path',target_user_id::text || '/' || content_sha256 || '.json');
end;
$$;

create or replace function atum.desktop_read_assistant_skill_bundle(
  target_user_id uuid, target_assistant_id uuid, content_sha256 text
) returns jsonb language plpgsql security definer stable set search_path = '' as $$
begin
  if content_sha256 is not null and exists(
    select 1 from atum_private.catalog_item_hashes h where h.sha256 = content_sha256) then
    raise exception 'catalog_owned' using errcode = '42501';
  end if;
  if not exists (select 1 from atum.assistants where id = target_assistant_id
    and owner_user_id = target_user_id and status = 'active') then
    raise exception 'assistant_not_found' using errcode = 'P0002'; end if;
  if not exists (select 1 from atum_private.assistant_skill_bundles
    where owner_user_id = target_user_id and sha256 = content_sha256) then
    raise exception 'bundle_not_found' using errcode = 'P0002'; end if;
  return jsonb_build_object('storage_path',target_user_id::text || '/' || content_sha256 || '.json');
end;
$$;

revoke all on function atum.desktop_reserve_assistant_skill_bundle(uuid,uuid,text,integer) from public, anon, authenticated;
revoke all on function atum.desktop_read_assistant_skill_bundle(uuid,uuid,text) from public, anon, authenticated;
grant execute on function atum.desktop_reserve_assistant_skill_bundle(uuid,uuid,text,integer) to service_role;
grant execute on function atum.desktop_read_assistant_skill_bundle(uuid,uuid,text) to service_role;

-- The first catalog: the seven official optional skills previously compiled
-- into the desktop as ATUM_SKILL_CATALOG (atum-app
-- apps/desktop/src/lib/atum-skill-catalog.ts). Delivery is not a download:
-- these identifiers resolve to the Hermes optional-skills tree, so no hashes
-- are claimed yet; each carries one active free offer. Plain inserts, as 0062.
insert into atum_private.catalog_items(
  kind,id,title,summary,detail,glyph,accent,source,featured,sort_order,state,updated_reason
) values
('skill','official/creative/concept-diagrams',
 '{"vi":"Sơ đồ giải thích","en":"Concept diagrams"}',
 '{"vi":"Vẽ sơ đồ minh hoạ phẳng, rõ ràng cho bất kỳ khái niệm nào, mở ngay trong Atum","en":"Draw clear, flat explanatory diagrams for any concept and open them right in Atum"}',
 '{"description":{"vi":"Biến một ý tưởng khó hình dung thành sơ đồ sáng rõ, dễ theo dõi. Trợ lý sẽ sắp xếp câu chuyện và tạo tệp bạn có thể mở ngay trong Atum.","en":"Turn an idea into a clean visual explanation. Your assistant structures the story and creates a diagram you can open directly in Atum."},"try_prompt":{"vi":"Vẽ sơ đồ giải thích vòng tuần hoàn của nước cho học sinh lớp 5.","en":"Draw a diagram explaining the water cycle for a fifth-grade student."},"needs":[]}',
 '🔷','var(--atum-skill-concept-diagrams)',
 '{"type":"hermes_optional","identifier":"official/creative/concept-diagrams"}',
 true,1,'listed','atum_store_initial_seed'),
('skill','official/creative/meme-generation',
 '{"vi":"Tạo meme","en":"Meme maker"}',
 '{"vi":"Làm ảnh meme từ hơn 100 mẫu quen thuộc, có chữ sẵn","en":"Make captioned memes from more than 100 familiar templates"}',
 '{"description":{"vi":"Kể cho trợ lý một tình huống vui, trợ lý sẽ chọn mẫu meme quen thuộc phù hợp. Câu chữ được đặt sẵn lên ảnh để bạn xem và chia sẻ ngay.","en":"Give your assistant a joke or situation and it will choose a familiar meme format. It adds the captions and returns a ready-to-share image."},"try_prompt":{"vi":"Làm một meme về việc sáng thứ Hai đi làm.","en":"Make a meme about going to work on Monday morning."},"needs":["internet"]}',
 '😂','var(--atum-skill-meme-generation)',
 '{"type":"hermes_optional","identifier":"official/creative/meme-generation"}',
 true,2,'listed','atum_store_initial_seed'),
('skill','official/creative/pixel-art',
 '{"vi":"Pixel art","en":"Pixel art"}',
 '{"vi":"Vẽ pixel art theo bảng màu NES, Game Boy, PICO-8","en":"Draw pixel art with NES, Game Boy, and PICO-8 palettes"}',
 '{"description":{"vi":"Tạo những bức pixel art gợi nhớ các máy chơi game cổ điển. Chỉ cần mô tả cảnh bạn muốn, trợ lý sẽ chọn bảng màu và dựng hình thật gọn gàng.","en":"Create charming pixel illustrations in classic game-console palettes. Your assistant can work from a simple scene or transform the feel of an existing image."},"try_prompt":{"vi":"Vẽ pixel art một chú mèo theo phong cách Game Boy.","en":"Draw pixel art of a cat in Game Boy style."},"needs":[]}',
 '👾','var(--atum-skill-pixel-art)',
 '{"type":"hermes_optional","identifier":"official/creative/pixel-art"}',
 false,3,'listed','atum_store_initial_seed'),
('skill','official/creative/creative-ideation',
 '{"vi":"Kho phương pháp sáng tạo","en":"Creative methods"}',
 '{"vi":"Lên ý tưởng bằng các phương pháp sáng tạo có tên tuổi, không chỉ liệt kê","en":"Develop ideas with named creative methods, not just make a list"}',
 '{"description":{"vi":"Đi xa hơn một danh sách ý tưởng thông thường bằng những phương pháp sáng tạo đã được kiểm chứng. Trợ lý cũng nói rõ cách đã dùng để bạn dễ chọn và phát triển hướng tốt nhất.","en":"Move beyond a plain brainstorm with proven creative frameworks. Your assistant explains which methods it used so you can understand and develop the strongest directions."},"try_prompt":{"vi":"Cho mình 10 ý tưởng tên quán cà phê, dùng 3 phương pháp sáng tạo khác nhau.","en":"Give me 10 names for a coffee shop using three different creative methods."},"needs":[]}',
 '💡','var(--atum-skill-creative-ideation)',
 '{"type":"hermes_optional","identifier":"official/creative/creative-ideation"}',
 false,4,'listed','atum_store_initial_seed'),
('skill','official/finance/stocks',
 '{"vi":"Giá cổ phiếu","en":"Stock prices"}',
 '{"vi":"Tra giá, lịch sử và so sánh cổ phiếu, tiền mã hoá","en":"Look up prices, history, and comparisons for stocks and cryptocurrencies"}',
 '{"description":{"vi":"Hỏi giá thị trường hiện tại hoặc so sánh biến động trong một khoảng thời gian. Trợ lý sẽ gom các con số thành phần giải thích ngắn gọn, dễ hiểu.","en":"Ask for current market prices or compare performance over time. Your assistant can turn the figures into a concise, understandable summary."},"try_prompt":{"vi":"So sánh giá cổ phiếu VNM.VN và VCB.VN trong 6 tháng qua.","en":"Compare VNM.VN and VCB.VN stock prices over the past six months."},"needs":["internet"]}',
 '📈','var(--atum-skill-stocks)',
 '{"type":"hermes_optional","identifier":"official/finance/stocks"}',
 false,5,'listed','atum_store_initial_seed'),
('skill','official/health/fitness-nutrition',
 '{"vi":"Tập luyện và dinh dưỡng","en":"Fitness and nutrition"}',
 '{"vi":"Lập lịch tập, tra bài tập theo nhóm cơ, tính BMI, TDEE và macro","en":"Plan workouts, find exercises by muscle group, and calculate BMI, TDEE, and macros"}',
 '{"description":{"vi":"Lập kế hoạch tập luyện vừa sức theo kinh nghiệm và mục tiêu của bạn. Trợ lý cũng có thể tra bài tập phù hợp và giúp ước tính các chỉ số dinh dưỡng hằng ngày.","en":"Build a practical workout plan around your experience and goals. Your assistant can also look up exercises and help estimate everyday nutrition targets."},"try_prompt":{"vi":"Lập lịch tập gym 3 buổi một tuần cho người mới, tập trung ngực và lưng.","en":"Make a three-day-a-week beginner gym plan focused on chest and back."},"needs":["internet"]}',
 '🏋️','var(--atum-skill-fitness-nutrition)',
 '{"type":"hermes_optional","identifier":"official/health/fitness-nutrition"}',
 false,6,'listed','atum_store_initial_seed'),
('skill','official/productivity/memento-flashcards',
 '{"vi":"Thẻ ghi nhớ","en":"Flashcards"}',
 '{"vi":"Tạo thẻ ghi nhớ từ tài liệu và kiểm tra bạn theo lịch lặp lại ngắt quãng","en":"Make flashcards from documents and quiz you with spaced repetition"}',
 '{"description":{"vi":"Biến nội dung đang học thành những thẻ hỏi đáp ngắn gọn. Trợ lý lưu bộ thẻ và kiểm tra lại vào những thời điểm phù hợp để bạn nhớ lâu hơn.","en":"Turn material you are learning into focused question-and-answer cards. Your assistant keeps the deck and quizzes you again at useful intervals."},"try_prompt":{"vi":"Tạo 10 thẻ ghi nhớ về các thì trong tiếng Anh rồi kiểm tra mình.","en":"Make 10 flashcards about English verb tenses, then quiz me."},"needs":["runs-scripts"]}',
 '🗂️','var(--atum-skill-memento-flashcards)',
 '{"type":"hermes_optional","identifier":"official/productivity/memento-flashcards"}',
 false,7,'listed','atum_store_initial_seed');

with seeded_offers as (
  insert into atum_private.catalog_offers(kind,item_id,price_protons,version,active,updated_reason)
  select kind, id, 0, 1, true, 'atum_store_initial_seed' from atum_private.catalog_items
  where kind = 'skill'
  returning id, version, price_protons
)
insert into atum_private.catalog_offer_versions(offer_id,version,price_protons)
select id, version, price_protons from seeded_offers;
