-- Marketplace-local ST-8. Apply only in an owner-approved Store deploy window.
-- Free official skills are catalog records, never offers, purchases, grants or entitlements.
ALTER TABLE atum_store.catalog_item
  ADD COLUMN IF NOT EXISTS install jsonb NULL;

ALTER TABLE atum_store.catalog_item
  DROP CONSTRAINT IF EXISTS catalog_item_install_check;
ALTER TABLE atum_store.catalog_item
  ADD CONSTRAINT catalog_item_install_check CHECK (
    install IS NULL OR (
      kind = 'skill' AND
      requires = '["skills.hub.1"]'::jsonb AND
      jsonb_typeof(install) = 'object' AND
      install ? 'source' AND install ? 'id' AND
      (install - 'source' - 'id') = '{}'::jsonb AND
      jsonb_typeof(install->'source') = 'string' AND
      jsonb_typeof(install->'id') = 'string' AND
      install->>'source' = 'hermes_hub' AND
      char_length(install->>'id') BETWEEN 1 AND 200 AND
      install->>'id' ~ '^official/[a-z0-9_-]+/[a-z0-9_-]+$' AND
      item_id = 'skill/' || (install->>'id')
    )
  );
