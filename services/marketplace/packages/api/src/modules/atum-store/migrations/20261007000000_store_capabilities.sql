-- Marketplace-local; no Supabase allocation. Explicit owner go is required to apply live.
ALTER TABLE atum_store.catalog_item
  ADD COLUMN IF NOT EXISTS requires jsonb NOT NULL DEFAULT '[]'::jsonb;
