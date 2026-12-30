-- Pet Store delivery extensions. The original Store migration is immutable.
-- Personal pet bytes stay in the owner-private Supabase ledger; this table only
-- records the paid Store credit and the opaque immutable bundle hash.
ALTER TABLE atum_store.entitlement
  ADD COLUMN IF NOT EXISTS consumed_at timestamptz NULL;

ALTER TABLE atum_store.purchase
  DROP CONSTRAINT IF EXISTS purchase_refusal_code_check;
ALTER TABLE atum_store.purchase
  ADD CONSTRAINT purchase_refusal_code_check CHECK (
    refusal_code IN ('insufficient_protons','offer_unavailable','feature_unavailable',
      'forbidden','offer_changed','pet_credit_reserved'));

DROP INDEX IF EXISTS atum_store.entitlement_owned_once;
CREATE UNIQUE INDEX IF NOT EXISTS entitlement_owned_once
  ON atum_store.entitlement (principal, item_id, COALESCE(assistant_id::text, ''))
  WHERE state = 'active' AND consumed_at IS NULL;

CREATE TABLE IF NOT EXISTS atum_store.pet_publication (
  request_id uuid PRIMARY KEY,
  credit_entitlement_id uuid NOT NULL UNIQUE REFERENCES atum_store.entitlement(id),
  principal uuid NOT NULL,
  sha256 text NOT NULL CHECK (sha256 ~ '^[a-f0-9]{64}$'),
  display_name text NOT NULL CHECK (octet_length(display_name) BETWEEN 1 AND 400 AND char_length(display_name) <= 100),
  description text NOT NULL CHECK (octet_length(description) <= 8000 AND char_length(description) <= 2000),
  state text NOT NULL CHECK (state IN ('reserved','completed')) DEFAULT 'reserved',
  created_at timestamptz NOT NULL DEFAULT now(),
  completed_at timestamptz NULL
);
CREATE INDEX IF NOT EXISTS pet_publication_owner_state
  ON atum_store.pet_publication (principal, state);
REVOKE ALL ON atum_store.pet_publication FROM PUBLIC;
