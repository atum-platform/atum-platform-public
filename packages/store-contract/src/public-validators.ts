import type {
  MatrixStoreEntitlement,
  MatrixStoreIntent,
  MatrixStoreItem,
  MatrixStoreOffer,
  MatrixStorePurchase,
  MatrixStoreResult,
} from "./public.ts";

export const storeUuid = (v: unknown): v is string =>
  typeof v === "string" &&
  /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/i.test(v);
const object = (v: unknown): v is Record<string, unknown> =>
  !!v && typeof v === "object" && !Array.isArray(v);
const count = (v: unknown): v is number =>
  typeof v === "number" && Number.isSafeInteger(v) && v >= 0;
const text = (v: unknown, max = 200): v is string =>
  typeof v === "string" &&
  v.length > 0 &&
  v.length <= max &&
  !/[\u0000-\u0008\u000b\u000c\u000e-\u001f]/.test(v);
const time = (v: unknown): v is string =>
  text(v, 40) &&
  /^\d{4}-\d{2}-\d{2}T/.test(v) &&
  Number.isFinite(Date.parse(v));
const kind = (v: unknown) => v === "skill" || v === "agent" || v === "pet";
const delivery = (v: unknown) => v === "cloud" || v === "bundled";
const install = (v: unknown): v is { source: "hermes_hub"; id: string } =>
  object(v) &&
  Object.keys(v).length === 2 &&
  v.source === "hermes_hub" &&
  text(v.id, 200) &&
  /^official\/[a-z0-9_-]+\/[a-z0-9_-]+$/.test(v.id);
function invalid(): never {
  throw new Error("matrix_store_invalid");
}
function copy(v: unknown): Record<string, string> {
  if (!object(v) || !text(v.vi, 12000) || Object.keys(v).length > 10) invalid();
  const r: Record<string, string> = {};
  for (const [k, value] of Object.entries(v)) {
    if (!/^[a-z]{2}(?:-[A-Za-z]{2})?$/.test(k) || !text(value, 12000))
      invalid();
    r[k] = value;
  }
  return r;
}
export function storeIntent(v: unknown): MatrixStoreIntent {
  if (
    !object(v) ||
    Object.keys(v).some(
      (k) =>
        !["offerId", "offerVersion", "assistantId", "consentRenewal"].includes(
          k,
        ),
    ) ||
    !storeUuid(v.offerId) ||
    !count(v.offerVersion) ||
    v.offerVersion === 0 ||
    (v.assistantId !== undefined && !storeUuid(v.assistantId)) ||
    (v.consentRenewal !== undefined && v.consentRenewal !== true)
  )
    invalid();
  return {
    offerId: v.offerId,
    offerVersion: v.offerVersion,
    ...(v.assistantId ? { assistantId: v.assistantId as string } : {}),
    ...(v.consentRenewal ? { consentRenewal: true as const } : {}),
  };
}
export function storeOffer(v: unknown): MatrixStoreOffer {
  if (
    !object(v) ||
    !storeUuid(v.id) ||
    !count(v.version) ||
    v.version === 0 ||
    !count(v.priceMicroProtons) ||
    !["account", "agent"].includes(v.scope as string) ||
    !["one_time", "month"].includes(v.billingInterval as string) ||
    !delivery(v.delivery)
  )
    invalid();
  if (
    (v.billingInterval === "month" && !count(v.renewalPriceMicroProtons)) ||
    (v.billingInterval === "one_time" &&
      v.renewalPriceMicroProtons !== undefined)
  )
    invalid();
  return {
    id: v.id,
    version: v.version,
    priceMicroProtons: v.priceMicroProtons,
    scope: v.scope as MatrixStoreOffer["scope"],
    billingInterval: v.billingInterval as MatrixStoreOffer["billingInterval"],
    delivery: v.delivery as MatrixStoreOffer["delivery"],
    ...(v.billingInterval === "month"
      ? { renewalPriceMicroProtons: v.renewalPriceMicroProtons as number }
      : {}),
  };
}
export function storeItem(v: unknown): MatrixStoreItem {
  if (
    !object(v) ||
    !text(v.itemId, 128) ||
    !/^(skill|agent|pet)\/[a-z0-9][a-z0-9_/-]{0,119}$/.test(v.itemId) ||
    !kind(v.kind) ||
    !v.itemId.startsWith(`${v.kind}/`) ||
    !Array.isArray(v.needs) ||
    v.needs.length > 20 ||
    !v.needs.every((n) => text(n, 128)) ||
    !text(v.glyph, 8) ||
    !text(v.accent, 7) ||
    !/^#[a-f0-9]{6}$/i.test(v.accent) ||
    typeof v.featured !== "boolean" ||
    !count(v.sortOrder)
  )
    invalid();
  const hubInstall = v.install === undefined || v.install === null ? undefined : install(v.install) ? v.install : invalid();
  if (
    hubInstall &&
    (v.kind !== "skill" || v.offer !== null || v.itemId !== `skill/${hubInstall.id}`)
  )
    invalid();
  return {
    itemId: v.itemId,
    kind: v.kind as MatrixStoreItem["kind"],
    title: copy(v.title),
    summary: copy(v.summary),
    description: copy(v.description),
    tryPrompt: copy(v.tryPrompt),
    needs: v.needs as string[],
    glyph: v.glyph,
    accent: v.accent,
    featured: v.featured,
    sortOrder: v.sortOrder,
    offer: v.offer === null ? null : storeOffer(v.offer),
    ...(hubInstall ? { install: hubInstall } : {}),
  };
}
export function storeEntitlement(v: unknown): MatrixStoreEntitlement {
  if (
    !object(v) ||
    !storeUuid(v.id) ||
    !text(v.itemId, 128) ||
    !kind(v.kind) ||
    !/^(skill|agent|pet)\/[a-z0-9][a-z0-9_/-]{0,119}$/.test(v.itemId) ||
    !v.itemId.startsWith(`${v.kind}/`) ||
    !["active", "revoked"].includes(v.state as string) ||
    !(v.assistantId === null || storeUuid(v.assistantId)) ||
    !delivery(v.delivery) ||
    !time(v.grantedAt)
  )
    invalid();
  if (v.kind === "pet" ? v.assistantId !== null : !storeUuid(v.assistantId))
    invalid();
  let subscription: MatrixStoreEntitlement["subscription"] = null;
  if (v.subscription !== null) {
    const s = v.subscription;
    if (
      !object(s) ||
      !["active", "cancelled", "lapsed"].includes(s.state as string) ||
      !time(s.renewAt) ||
      !count(s.priceMicroProtons) ||
      !count(s.offerVersion) ||
      s.offerVersion === 0
    )
      invalid();
    subscription = {
      state: s.state as "active" | "cancelled" | "lapsed",
      renewAt: s.renewAt,
      priceMicroProtons: s.priceMicroProtons,
      offerVersion: s.offerVersion,
    };
  }
  if ((v.kind === "agent") !== (subscription !== null)) invalid();
  return {
    id: v.id,
    itemId: v.itemId,
    kind: v.kind as MatrixStoreEntitlement["kind"],
    state: v.state as MatrixStoreEntitlement["state"],
    assistantId: v.assistantId as string | null,
    delivery: v.delivery as MatrixStoreEntitlement["delivery"],
    grantedAt: v.grantedAt,
    subscription,
  };
}
/** The source-aware projection is explicit so legacy decoding keeps ignoring
 * unknown metadata, as installed v1 clients do. */
export function storeEntitlementWithSource(v: unknown): MatrixStoreEntitlement {
  const entitlement = storeEntitlement(v);
  if (!object(v)) invalid();
  const source = v.source === undefined ? "purchase" : v.source;
  if (!["purchase", "gift", "compensation", "promo"].includes(source as string)) invalid();
  return { ...entitlement, source: source as NonNullable<MatrixStoreEntitlement["source"]> };
}
export function storePurchase(v: unknown): MatrixStorePurchase {
  if (
    !object(v) ||
    !storeUuid(v.id) ||
    !["delivery_pending", "granted", "completed", "reversed"].includes(
      v.state as string,
    ) ||
    !text(v.itemId, 128) ||
    !storeUuid(v.offerId) ||
    !count(v.offerVersion) ||
    v.offerVersion === 0 ||
    !storeUuid(v.idempotencyKey) ||
    !(v.assistantId === null || storeUuid(v.assistantId)) ||
    !count(v.amountMicroProtons) ||
    !time(v.createdAt)
  )
    invalid();
  return {
    id: v.id,
    state: v.state as MatrixStorePurchase["state"],
    itemId: v.itemId,
    offerId: v.offerId,
    offerVersion: v.offerVersion,
    idempotencyKey: v.idempotencyKey,
    assistantId: v.assistantId as string | null,
    amountMicroProtons: v.amountMicroProtons,
    createdAt: v.createdAt,
  };
}
export function storeResult(v: unknown): MatrixStoreResult {
  if (!object(v)) invalid();
  if (v.outcome === "offer_changed")
    return { outcome: v.outcome, offer: storeOffer(v.offer) };
  if (
    v.outcome === "refused" &&
    [
      "insufficient_protons",
      "offer_unavailable",
      "feature_unavailable",
      "delivery_unavailable",
      "pet_credit_reserved",
      "forbidden",
    ].includes(v.code as string)
  )
    return {
      outcome: v.outcome,
      code: v.code as
        | "insufficient_protons"
        | "offer_unavailable"
        | "delivery_unavailable"
  | "feature_unavailable"
        | "pet_credit_reserved"
        | "forbidden",
    };
  if (v.outcome === "already_owned" && v.pending === true) {
    const purchase = storePurchase(v.purchase);
    const entitlement = v.entitlement === null ? null : storeEntitlement(v.entitlement);
    if (!["delivery_pending", "granted"].includes(purchase.state) ||
        (purchase.state === "granted" && !entitlement) ||
        entitlement && (entitlement.assistantId !== purchase.assistantId || entitlement.itemId !== purchase.itemId)) invalid();
    return { outcome: "already_owned", pending: true, purchase, entitlement };
  }
  if (v.outcome === "already_owned" && v.purchase === null)
    return {
      outcome: v.outcome,
      purchase: null,
      entitlement: storeEntitlement(v.entitlement),
    };
  if (v.outcome === "purchased") {
    const purchase = storePurchase(v.purchase);
    const entitlement =
      v.entitlement === null ? null : storeEntitlement(v.entitlement);
    if (
      (purchase.state === "completed" || purchase.state === "granted") &&
      !entitlement
    )
      invalid();
    if (
      entitlement &&
      (entitlement.itemId !== purchase.itemId ||
        entitlement.assistantId !== purchase.assistantId)
    )
      invalid();
    return { outcome: v.outcome, purchase, entitlement };
  }
  invalid();
}
export function storeList<T>(
  v: unknown,
  key: string,
  parse: (entry: unknown) => T,
): T[] {
  if (
    !object(v) ||
    !Array.isArray(v[key]) ||
    (v[key] as unknown[]).length > 1000
  )
    invalid();
  return (v[key] as unknown[]).map(parse);
}
