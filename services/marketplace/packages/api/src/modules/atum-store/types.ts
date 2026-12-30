/** Public projection is deliberately smaller than the durable purchase record. */
export type StoreKind = "skill" | "agent" | "pet";
export type StoreScope = "account" | "agent";
export type StorePurchaseState =
  | "delivery_pending"
  | "granted"
  | "completed"
  | "reversed";
export type StoreRefusal =
  | "insufficient_protons"
  | "offer_unavailable"
  | "delivery_unavailable"
  | "feature_unavailable"
  | "pet_credit_reserved"
  | "forbidden";

export interface StoreOffer {
  id: string;
  version: number;
  renewalPriceMicroProtons?: bigint;
  priceMicroProtons: bigint;
  scope: StoreScope;
  billingInterval: "one_time" | "month";
  delivery: "cloud" | "bundled";
}

export interface StoreItem {
  itemId: string;
  audiences?: string[];
  /** Internal only: stripped by the Shell public projection. */
  requires?: string[];
  /** Free official skill installed through the existing Hub confirmation flow. */
  install?: { source: "hermes_hub"; id: string };
  kind: StoreKind;
  title: Record<string, string>;
  summary: Record<string, string>;
  description: Record<string, string>;
  tryPrompt: Record<string, string>;
  needs: string[];
  glyph: string;
  accent: string;
  featured: boolean;
  sortOrder: number;
  offer: StoreOffer | null;
  /** Active offer readiness for callers that negotiate store.ownership.1. */
  deliverable?: boolean;
}

export interface PurchaseIntent {
  offerId: string;
  offerVersion: number;
  assistantId?: string;
  idempotencyKey: string;
  consentRenewal?: true;
}

export interface StorePurchase {
  id: string;
  state: StorePurchaseState;
  itemId: string;
  offerId: string;
  offerVersion: number;
  idempotencyKey: string;
  assistantId: string | null;
  amountMicroProtons: bigint;
  createdAt: string;
}

export interface StoreEntitlement {
  source?: "purchase" | "gift" | "compensation" | "promo";
  id: string;
  itemId: string;
  kind: StoreKind;
  state: "active" | "revoked";
  assistantId: string | null;
  delivery: "cloud" | "bundled";
  grantedAt: string;
  subscription: null | {
    state: "active" | "cancelled" | "lapsed";
    renewAt: string;
    priceMicroProtons: bigint;
    offerVersion: number;
  };
}

export type StoreResult =
  | {
      outcome: "purchased";
      purchase: StorePurchase;
      entitlement: StoreEntitlement | null;
    }
  | { outcome: "already_owned"; purchase: null; entitlement: StoreEntitlement }
  | { outcome: "already_owned"; pending: true; purchase: StorePurchase; entitlement: StoreEntitlement | null }
  | { outcome: "offer_changed"; offer: StoreOffer }
  | { outcome: "refused"; code: StoreRefusal };

export interface StoreAssertion {
  principal: string;
  assistantId: string | null;
  caps?: string[];
}
