-- Atum Store purchase lookup and the publisher's pre-flight read. The owner-
-- bound purchase lookup backs GET /api/desktop/v1/protons/purchases/{id}
-- (W5.4's recovery after a timeout); the publication state read gives
-- scripts/catalog-publish.mjs the current head and live rows so its dry-run
-- diff is real without granting any table to any role. Same privilege
-- discipline as 0120/0121: security definer, service_role only.
-- Plan of record: atum-app:docs/plans/2026-09-10-atum-store.md (decisions 2, 9).
-- Ledger note: the plan proposed 0122 for Track B operations; Track B moves to
-- 0123 (docs/PLAN-OF-RECORD.md, "Atum Store — 2026-09-10").

create function atum.desktop_catalog_purchase(target_user_id uuid, target_purchase_id uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  purchase atum_private.catalog_purchases%rowtype;
  entitlement atum_private.catalog_entitlements%rowtype;
begin
  if target_purchase_id is null then raise exception 'invalid_request' using errcode = '22023'; end if;
  select * into purchase from atum_private.catalog_purchases p
    where p.id = target_purchase_id and p.user_id = target_user_id;
  if purchase.id is null then raise exception 'not_found' using errcode = 'P0002'; end if;
  select * into entitlement from atum_private.catalog_entitlements e
    where e.purchase_id = purchase.id;
  return pg_catalog.jsonb_build_object(
    'purchase',atum_private.catalog_purchase_projection(purchase),
    'entitlement',case when entitlement.purchase_id is null then null
      else atum_private.catalog_entitlement_projection(entitlement) end);
end;
$$;

-- The publish script's whole pre-flight picture: the current publication head
-- (null when the catalog has never been published through the RPC) and the
-- live item/offer rows, so --dry-run can print a real diff. Nothing here is
-- writable and no table is granted to anyone.
create function atum.store_catalog_publication_state()
returns jsonb language plpgsql security definer stable set search_path = '' as $$
begin
  return pg_catalog.jsonb_build_object(
    'head',(
      select pg_catalog.jsonb_build_object(
        'publication_id',p.id,'published_at',p.published_at,'publisher',p.publisher,
        'reason',p.reason,'document_sha256',p.document_sha256,'diff',p.diff)
      from atum_private.catalog_publications p
      order by p.seq desc limit 1),
    'items',coalesce((
      select pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
        'kind',i.kind,'id',i.id,'title',i.title,'summary',i.summary,'detail',i.detail,
        'glyph',i.glyph,'accent',i.accent,'source',i.source,
        'featured',i.featured,'sort_order',i.sort_order,'state',i.state,
        'hashes',coalesce((
          select pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
            'sha256',h.sha256,'hermes_release',h.hermes_release) order by h.sha256)
          from atum_private.catalog_item_hashes h
          where h.kind = i.kind and h.item_id = i.id), '[]'::jsonb)
      ) order by i.sort_order, i.id)
      from atum_private.catalog_items i), '[]'::jsonb),
    'offers',coalesce((
      select pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
        'id',o.id,'kind',o.kind,'item_id',o.item_id,'operation',o.operation,
        'price_protons',o.price_protons,'version',o.version,'active',o.active)
        order by o.kind, o.item_id, o.operation)
      from atum_private.catalog_offers o), '[]'::jsonb));
end;
$$;

revoke all on function atum.desktop_catalog_purchase(uuid,uuid),
  atum.store_catalog_publication_state()
  from public, anon, authenticated;
grant execute on function atum.desktop_catalog_purchase(uuid,uuid),
  atum.store_catalog_publication_state()
  to service_role;
