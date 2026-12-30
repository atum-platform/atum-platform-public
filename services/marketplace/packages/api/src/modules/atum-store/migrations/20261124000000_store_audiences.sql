-- Marketplace-local. Existing listings retain their personal audience.
ALTER TABLE atum_store.catalog_item ADD COLUMN IF NOT EXISTS audiences jsonb
  NOT NULL DEFAULT '["personal"]'::jsonb
  CHECK (jsonb_typeof(audiences)='array' AND jsonb_array_length(audiences) BETWEEN 1 AND 2
    AND audiences <@ '["personal","company"]'::jsonb);
