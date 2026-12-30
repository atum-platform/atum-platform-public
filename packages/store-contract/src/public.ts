import type { MatrixStoreOwnership } from "./ownership.ts";
export type { MatrixStoreOwnership } from "./ownership.ts";

/** Public Store contract. Exact micro-Protons; no private bodies or credentials. */
export type MatrixStoreKind = "skill" | "agent" | "pet";
export interface MatrixStoreOffer {
  id: string;
  version: number;
  priceMicroProtons: number;
  /** Explicit price for subsequent monthly periods. */
  renewalPriceMicroProtons?: number;
  scope: "account" | "agent";
  billingInterval: "one_time" | "month";
  delivery: "cloud" | "bundled";
}
export interface MatrixStoreItem {
  itemId: string;
  kind: MatrixStoreKind;
  title: Record<string, string>;
  summary: Record<string, string>;
  description: Record<string, string>;
  tryPrompt: Record<string, string>;
  needs: string[];
  glyph: string;
  accent: string;
  featured: boolean;
  sortOrder: number;
  offer: MatrixStoreOffer | null;
  /** Present only for free official skills that open the existing Hermes Skills Hub. */
  install?: { source: "hermes_hub"; id: string };
  /** Display projection, emitted only to store.ownership.1 clients. */
  ownership?: MatrixStoreOwnership;
  /** Validated Marketplace delivery readiness, when supplied. */
  deliverable?: boolean;
}
export interface MatrixStoreEntitlement {
  id: string;
  itemId: string;
  kind: MatrixStoreKind;
  state: "active" | "revoked";
  assistantId: string | null;
  delivery: "cloud" | "bundled";
  grantedAt: string;
  /** Marketplace origin, emitted by the Shell only to store.ownership.1 clients.
   * Older Marketplace records without it are purchases. */
  source?: "purchase" | "gift" | "compensation" | "promo";
  subscription: null | {
    state: "active" | "cancelled" | "lapsed";
    renewAt: string;
    priceMicroProtons: number;
    offerVersion: number;
  };
}
export interface MatrixStorePurchase {
  id: string;
  state: "delivery_pending" | "granted" | "completed" | "reversed";
  itemId: string;
  offerId: string;
  offerVersion: number;
  idempotencyKey: string;
  assistantId: string | null;
  amountMicroProtons: number;
  createdAt: string;
}
export interface MatrixStoreIntent {
  offerId: string;
  offerVersion: number;
  assistantId?: string;
  consentRenewal?: true;
}
export type MatrixStoreResult =
  | {
      outcome: "purchased";
      purchase: MatrixStorePurchase;
      entitlement: MatrixStoreEntitlement | null;
    }
  | {
      outcome: "already_owned";
      purchase: null;
      entitlement: MatrixStoreEntitlement;
    }
  | { outcome: "already_owned"; pending: true; purchase: MatrixStorePurchase; entitlement: MatrixStoreEntitlement | null }
  | { outcome: "offer_changed"; offer: MatrixStoreOffer }
  | {
      outcome: "refused";
      code:
        | "insufficient_protons"
        | "offer_unavailable"
        | "delivery_unavailable"
  | "feature_unavailable"
        | "pet_credit_reserved"
        | "forbidden";
    };
export interface MatrixStorePending extends MatrixStoreIntent {
  idempotencyKey: string;
  purchaseId: string | null;
  /** Saved before creating the hired agent, using a stable platform request. */
  provision?: { requestId: string; name: string };
}
export interface MatrixStoreSnapshot {
  state: "loading" | "ready" | "stale" | "unavailable";
  items: MatrixStoreItem[];
  entitlements: MatrixStoreEntitlement[];
  purchases: MatrixStorePurchase[];
  pending: MatrixStorePending[];
}
export interface MatrixStoreBridge {
  refresh(): Promise<void>;
  purchase(
    input: MatrixStoreIntent,
  ): Promise<MatrixStoreResult | { outcome: "uncertain" }>;
  resume(
    idempotencyKey: string,
  ): Promise<MatrixStoreResult | { outcome: "uncertain" }>;
  cancel(entitlementId: string): Promise<void>;
}
