-- Atum Store fix round (review 2026-09-12), new migration per the append-only
-- migration rule — 0120/0121/0122 are already applied and are not edited.
--
-- P1: an existing catalog item's install identifier is IMMUTABLE. Hermes
-- matches an install against catalog_item_identifier(kind, id, source), and
-- entitlements reference (kind, id), so letting a republish rebind the source
-- (a bundled pet's slug, a hermes_optional skill's identifier) would strand
-- the buyer: the old identifier is named by no catalog item, every install of
-- it goes free, and the entitlement's item now names a different identifier.
-- publish_store_catalog is replaced with its exact 0120 signature plus one
-- check in the existing dry-run/validation pass: for an item already present
-- in catalog_items, the document's identifier must equal the stored row's.
-- Everything else about the item (title, copy, price, state, featured,
-- sort_order, hashes) stays mutable.
--
-- P2: store copy locales accept a two-letter language optionally followed by
-- a four-letter script subtag, all lowercase (^[a-z]{2}(-[a-z]{4})?$), so the
-- desktop's Traditional Chinese locale id zh-hant is publishable. vi stays
-- required and non-blank and the 2000-character bound stays.
-- valid_store_detail needs no change: it delegates its locale rule to
-- valid_store_copy and applies no locale rule of its own.

create or replace function atum_private.valid_store_copy(value jsonb)
returns boolean language plpgsql immutable set search_path = '' as $$
declare locale text; entry text;
begin
  -- A locale map: vi is required and non-blank; every locale string is bounded.
  -- A locale key is a two-letter language, optionally followed by a four-letter
  -- script subtag, all lowercase (the desktop's Traditional Chinese locale id
  -- is zh-hant).
  if value is null or pg_catalog.jsonb_typeof(value) <> 'object'
    or not (value ? 'vi') then return false; end if;
  for locale in select pg_catalog.jsonb_object_keys(value) loop
    if locale !~ '^[a-z]{2}(-[a-z]{4})?$' then return false; end if;
    if pg_catalog.jsonb_typeof(value->locale) <> 'string' then return false; end if;
    entry := value->>locale;
    if pg_catalog.char_length(entry) > 2000 then return false; end if;
  end loop;
  if pg_catalog.char_length(pg_catalog.btrim(value->>'vi')) = 0 then return false; end if;
  return true;
end;
$$;

-- create or replace preserves the 0120 ACL; the revokes are restated so the
-- privilege discipline is visible in this migration too.
revoke all on function atum_private.valid_store_copy(jsonb)
  from public, anon, authenticated, service_role;

-- Declarative whole-document publish (plan decision 9). The document is
-- validated before any write; the apply is one transaction. Items absent from
-- the document are delisted, never deleted. A price change closes the current
-- immutable version row and opens the next. An offer absent from the document
-- is withdrawn: the live row goes inactive and its open version closes.
-- expected_publication_id fences two publishers: it must equal the current
-- head (null when none), and the head is the publication with the greatest
-- seq — never published_at, which ties within one transaction.
-- Body identical to 0120 except for the install-identifier immutability check
-- in the validation pass (marked below).
create or replace function atum.publish_store_catalog(document jsonb, reason text, expected_publication_id uuid)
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
    -- 0123: an existing catalog item's install identifier is IMMUTABLE.
    -- Enforcement matches installs against the identifier and entitlements
    -- reference the item id, so rebinding it would free every paid install
    -- under the old identifier and strand the buyer. Everything else about
    -- the item stays mutable. This runs in the validation pass, so a dry run
    -- reports the refusal and nothing is written.
    if exists(select 1 from atum_private.catalog_items i
      where i.kind = item_kind and i.id = item_id
        and atum_private.catalog_item_identifier(i.kind, i.id, i.source) is distinct from item_identifier) then
      raise exception 'invalid_request' using errcode = '22023',
        detail = 'the install identifier of an existing catalog item cannot change; publish a new item id';
    end if;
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
