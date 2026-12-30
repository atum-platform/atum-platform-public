-- Marketplace-owned principal-native store. Apply with `medusa exec src/scripts/migrate-atum-store.ts`.
-- This schema intentionally has no foreign keys into Medusa/Mercur: those modules remain independently migratable.
CREATE SCHEMA IF NOT EXISTS atum_store;
REVOKE ALL ON SCHEMA atum_store FROM PUBLIC;

CREATE TABLE IF NOT EXISTS atum_store.principal_customer (
  principal uuid PRIMARY KEY,
  customer_id text NOT NULL UNIQUE,
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE IF NOT EXISTS atum_store.seller_binding (
  seller_id text PRIMARY KEY,
  seller_principal uuid NOT NULL UNIQUE,
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE IF NOT EXISTS atum_store.catalog_item (
  item_id text PRIMARY KEY,
  kind text NOT NULL CHECK (kind IN ('skill','agent','pet')),
  title jsonb NOT NULL, summary jsonb NOT NULL, description jsonb NOT NULL, try_prompt jsonb NOT NULL,
  needs jsonb NOT NULL DEFAULT '[]'::jsonb, glyph text NOT NULL, accent text NOT NULL,
  featured boolean NOT NULL DEFAULT false, sort_order integer NOT NULL DEFAULT 0, active boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE IF NOT EXISTS atum_store.offer_version (
  offer_id uuid NOT NULL, version integer NOT NULL CHECK (version > 0), item_id text NOT NULL,
  medusa_offer_id text NOT NULL, medusa_variant_id text NOT NULL, seller_id text NOT NULL,
  seller_principal uuid NOT NULL, price_micro_protons bigint NOT NULL CHECK (price_micro_protons >= 0),
  renewal_price_micro_protons bigint NULL CHECK (renewal_price_micro_protons IS NULL OR renewal_price_micro_protons >= 0),
  scope text NOT NULL CHECK (scope IN ('account','agent')), billing_interval text NOT NULL CHECK (billing_interval IN ('one_time','month')),
  delivery text NOT NULL CHECK (delivery IN ('cloud','bundled')), protected_revision text NULL, review_metadata jsonb NOT NULL DEFAULT '{}'::jsonb, runtime_metadata jsonb NOT NULL DEFAULT '{}'::jsonb, active boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now(), PRIMARY KEY (offer_id, version)
);
CREATE TABLE IF NOT EXISTS atum_store.purchase (
  id uuid PRIMARY KEY, principal uuid NOT NULL, idempotency_key uuid NOT NULL, offer_id uuid NOT NULL,
  offer_version integer NOT NULL, assistant_id uuid NULL, item_id text NOT NULL, kind text NULL,
  delivery text NULL, billing_interval text NULL, amount_micro_protons bigint NOT NULL DEFAULT 0,
  seller_id text NULL, seller_principal uuid NULL, medusa_offer_id text NULL, medusa_variant_id text NULL,
  medusa_customer_id text NULL, medusa_order_id text NULL, transaction_id text NOT NULL UNIQUE,
  ledger_settlement_id uuid NULL, reversal_reason text NULL, reversal_actor text NULL, ledger_hold_id text NULL, ledger_hold_key text NULL, ledger_settled boolean NOT NULL DEFAULT false,
  state text NOT NULL CHECK (state IN ('delivery_pending','granted','completed','reversed')) DEFAULT 'delivery_pending',
  refusal_code text NULL CHECK (refusal_code IN ('insufficient_protons','offer_unavailable','feature_unavailable','forbidden','offer_changed')),
  renewal_consent boolean NOT NULL DEFAULT false, renewal_price_micro_protons bigint NULL, renewal_offer_version integer NULL,
  refusal_offer jsonb NULL, created_at timestamptz NOT NULL DEFAULT now(), updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (principal, idempotency_key)
);
CREATE TABLE IF NOT EXISTS atum_store.entitlement (
  id uuid PRIMARY KEY, purchase_id uuid NOT NULL UNIQUE, principal uuid NOT NULL, item_id text NOT NULL,
  kind text NOT NULL CHECK (kind IN ('skill','agent','pet')), assistant_id uuid NULL, delivery text NOT NULL,
  state text NOT NULL CHECK (state IN ('active','revoked')) DEFAULT 'active', granted_at timestamptz NOT NULL DEFAULT now(),
  subscription_state text NULL CHECK (subscription_state IN ('active','cancelled','lapsed')),
  renew_at timestamptz NULL, renewal_price_micro_protons bigint NULL, renewal_offer_version integer NULL,
  renewal_anchor_day integer NULL CHECK (renewal_anchor_day BETWEEN 1 AND 31), cancelled_at timestamptz NULL
);
CREATE TABLE IF NOT EXISTS atum_store.renewal_receipt (
  id uuid PRIMARY KEY, entitlement_id uuid NOT NULL REFERENCES atum_store.entitlement(id), period_start timestamptz NOT NULL,
  purchase_id uuid NOT NULL REFERENCES atum_store.purchase(id), medusa_order_id text NULL, refusal_code text NULL, ledger_hold_id text NULL, settled boolean NOT NULL DEFAULT false, created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (entitlement_id, period_start)
);
-- Immutable protected content. This table is intentionally not exposed through Medusa's Store API.
CREATE TABLE IF NOT EXISTS atum_store.protected_revision (
  revision text PRIMARY KEY, item_id text NOT NULL, body text NOT NULL CHECK (octet_length(body) <= 524288),
  created_at timestamptz NOT NULL DEFAULT now(), retired_at timestamptz NULL
);
CREATE TABLE IF NOT EXISTS atum_store.conversation_pin (
  principal uuid NOT NULL, assistant_id uuid NOT NULL, conversation_id text NOT NULL CHECK (octet_length(conversation_id) BETWEEN 1 AND 512),
  context_key text NOT NULL, task_id uuid NOT NULL UNIQUE DEFAULT gen_random_uuid(), revision text NULL, prefix text NULL CHECK (prefix IS NULL OR octet_length(prefix) <= 1048576), created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (principal, assistant_id, conversation_id, context_key)
);
CREATE TABLE IF NOT EXISTS atum_store.purchase_protected_revision (
  purchase_id uuid NOT NULL REFERENCES atum_store.purchase(id), revision text NOT NULL REFERENCES atum_store.protected_revision(revision),
  PRIMARY KEY (purchase_id, revision)
);
CREATE TABLE IF NOT EXISTS atum_store.conversation_pin_entitlement (
  task_id uuid NOT NULL REFERENCES atum_store.conversation_pin(task_id) ON DELETE CASCADE, entitlement_id uuid NOT NULL REFERENCES atum_store.entitlement(id),
  PRIMARY KEY (task_id, entitlement_id)
);
CREATE UNIQUE INDEX IF NOT EXISTS entitlement_owned_once ON atum_store.entitlement (principal, item_id, COALESCE(assistant_id::text, '')) WHERE state = 'active';
CREATE INDEX IF NOT EXISTS purchase_recovery ON atum_store.purchase (state, ledger_settled, created_at) WHERE refusal_code IS NULL;
REVOKE ALL ON ALL TABLES IN SCHEMA atum_store FROM PUBLIC;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA atum_store FROM PUBLIC;

-- Financial snapshots and protected bodies cannot be edited after publication.
CREATE OR REPLACE FUNCTION atum_store.immutable_snapshot() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF TG_TABLE_NAME='offer_version' AND (to_jsonb(NEW)-'active') IS DISTINCT FROM (to_jsonb(OLD)-'active') THEN RAISE EXCEPTION 'immutable_offer'; END IF;
  IF TG_TABLE_NAME='protected_revision' AND (to_jsonb(NEW)-'retired_at') IS DISTINCT FROM (to_jsonb(OLD)-'retired_at') THEN RAISE EXCEPTION 'immutable_revision'; END IF;
  IF TG_TABLE_NAME='principal_customer' AND NEW IS DISTINCT FROM OLD THEN RAISE EXCEPTION 'immutable_customer'; END IF;
  IF TG_TABLE_NAME='seller_binding' AND NEW IS DISTINCT FROM OLD THEN RAISE EXCEPTION 'immutable_seller'; END IF;
  RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS immutable_offer ON atum_store.offer_version;
CREATE TRIGGER immutable_offer BEFORE UPDATE ON atum_store.offer_version FOR EACH ROW EXECUTE FUNCTION atum_store.immutable_snapshot();
DROP TRIGGER IF EXISTS immutable_revision ON atum_store.protected_revision;
CREATE TRIGGER immutable_revision BEFORE UPDATE ON atum_store.protected_revision FOR EACH ROW EXECUTE FUNCTION atum_store.immutable_snapshot();
DROP TRIGGER IF EXISTS immutable_customer ON atum_store.principal_customer;
CREATE TRIGGER immutable_customer BEFORE UPDATE ON atum_store.principal_customer FOR EACH ROW EXECUTE FUNCTION atum_store.immutable_snapshot();
DROP TRIGGER IF EXISTS immutable_seller ON atum_store.seller_binding;
CREATE TRIGGER immutable_seller BEFORE UPDATE ON atum_store.seller_binding FOR EACH ROW EXECUTE FUNCTION atum_store.immutable_snapshot();
