-- Permanent operator grants. No orders, Proton movements or protected-content grants.
CREATE TABLE IF NOT EXISTS atum_store.grant_policy (
  reason text PRIMARY KEY CHECK (reason IN ('rollout_gift','compensation','promo')),
  kinds text[] NOT NULL CHECK (kinds = ARRAY['pet']::text[]),
  max_per_principal integer NOT NULL CHECK (max_per_principal BETWEEN 1 AND 4)
);
-- Four existing house pets; the policy never admits hatch credits or future species.
INSERT INTO atum_store.grant_policy(reason,kinds,max_per_principal)
VALUES ('rollout_gift',ARRAY['pet'],4),('compensation',ARRAY['pet'],4),('promo',ARRAY['pet'],4)
ON CONFLICT (reason) DO NOTHING;
CREATE TABLE IF NOT EXISTS atum_store."grant" (
  id uuid PRIMARY KEY,
  principal uuid NOT NULL,
  item_id text NOT NULL REFERENCES atum_store.catalog_item(item_id)
    CHECK (item_id IN ('pet/gigi','pet/cookie','pet/mochi','pet/bailey')),
  assistant_id uuid NULL CHECK (assistant_id IS NULL),
  reason text NOT NULL REFERENCES atum_store.grant_policy(reason),
  idempotency_key text NOT NULL CHECK (octet_length(idempotency_key) BETWEEN 1 AND 128),
  granted_by text NOT NULL CHECK (granted_by ~ '^[a-z][a-z0-9:_-]{0,63}$'),
  note text NOT NULL CHECK (octet_length(note) <= 512),
  state text NOT NULL DEFAULT 'active' CHECK (state IN ('active','revoked')),
  created_at timestamptz NOT NULL DEFAULT now(),
  revoked_at timestamptz NULL,
  CHECK ((state='active' AND revoked_at IS NULL) OR (state='revoked' AND revoked_at IS NOT NULL)),
  UNIQUE (principal,idempotency_key)
);
ALTER TABLE atum_store.entitlement ALTER COLUMN purchase_id DROP NOT NULL;
ALTER TABLE atum_store.entitlement ADD COLUMN IF NOT EXISTS grant_id uuid NULL UNIQUE REFERENCES atum_store."grant"(id);
ALTER TABLE atum_store.entitlement ADD COLUMN IF NOT EXISTS source text NOT NULL DEFAULT 'purchase';
DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='atum_store.entitlement'::regclass AND conname='entitlement_origin') THEN
    ALTER TABLE atum_store.entitlement ADD CONSTRAINT entitlement_origin CHECK (
      num_nonnulls(purchase_id,grant_id)=1 AND
      ((purchase_id IS NOT NULL AND source='purchase') OR
       (grant_id IS NOT NULL AND source IN ('gift','compensation','promo') AND kind='pet' AND assistant_id IS NULL AND subscription_state IS NULL))
    );
  END IF;
END $$;
REVOKE ALL ON atum_store.grant_policy,atum_store."grant" FROM PUBLIC;
