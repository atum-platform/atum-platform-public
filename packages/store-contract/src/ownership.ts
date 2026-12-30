export interface StoreOwnershipItem {
  readonly itemId: string;
  readonly kind: string;
}

export interface StoreEntitlementSubscription {
  readonly state: string;
}

export interface StoreOwnershipEntitlement {
  readonly itemId: string;
  readonly kind: string;
  readonly state: string;
  readonly assistantId: string | null;
  readonly source?: "purchase" | "gift" | "compensation" | "promo";
  readonly subscription: StoreEntitlementSubscription | null;
}

export interface StorePetAccess {
  readonly state: "visiting";
  readonly until: string;
}

export interface MatrixStoreOwnership {
  state: "owned" | "visiting" | "available";
  source: "purchase" | "gift" | "compensation" | "promo" | "visit" | null;
  assistantIds: string[];
  until: string | null;
}

const SOURCE_PRIORITY = {
  purchase: 4,
  gift: 3,
  compensation: 2,
  promo: 1,
} as const;

type OwnershipSource = keyof typeof SOURCE_PRIORITY;

const UUID = /^[a-fA-F0-9]{8}-[a-fA-F0-9]{4}-[a-fA-F0-9]{4}-[a-fA-F0-9]{4}-[a-fA-F0-9]{12}$/;
const ISO_TIMESTAMP_PREFIX = /^\d{4}-\d{2}-\d{2}T/;

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null;
}

function ownershipSource(value: unknown): OwnershipSource | null {
  if (value === undefined) return "purchase";
  return typeof value === "string" && Object.hasOwn(SOURCE_PRIORITY, value)
    ? (value as OwnershipSource)
    : null;
}

function hasValidScope(
  itemKind: string,
  assistantId: unknown,
  subscription: unknown,
): boolean {
  if (itemKind === "pet")
    return assistantId === null && subscription === null;
  if (itemKind === "skill")
    return typeof assistantId === "string" &&
      UUID.test(assistantId) &&
      subscription === null;
  if (itemKind === "agent")
    return typeof assistantId === "string" &&
      UUID.test(assistantId) &&
      isRecord(subscription) &&
      (subscription.state === "active" || subscription.state === "cancelled");
  return false;
}

function validVisit(access: StorePetAccess | null): access is StorePetAccess {
  return (
    access !== null &&
    access.state === "visiting" &&
    typeof access.until === "string" &&
    ISO_TIMESTAMP_PREFIX.test(access.until) &&
    Number.isFinite(Date.parse(access.until))
  );
}

/** Projects an item and its grants into the display-only Store ownership state. */
export function projectOwnership(
  item: StoreOwnershipItem,
  entitlements: readonly StoreOwnershipEntitlement[],
  petAccess: StorePetAccess | null,
): MatrixStoreOwnership {
  const assistantIds = new Set<string>();
  let source: OwnershipSource | null = null;

  for (const entitlement of entitlements) {
    if (!isRecord(entitlement)) continue;
    if (
      entitlement.itemId !== item.itemId ||
      entitlement.kind !== item.kind ||
      entitlement.state !== "active" ||
      !hasValidScope(item.kind, entitlement.assistantId, entitlement.subscription)
    )
      continue;

    const entitlementSource = ownershipSource(entitlement.source);
    if (entitlementSource === null) continue;
    if (
      source === null ||
      SOURCE_PRIORITY[entitlementSource] > SOURCE_PRIORITY[source]
    )
      source = entitlementSource;
    if (item.kind !== "pet") assistantIds.add(entitlement.assistantId as string);
  }

  if (source !== null)
    return {
      state: "owned",
      source,
      assistantIds: [...assistantIds].sort(),
      until: null,
    };

  if (item.kind === "pet" && validVisit(petAccess))
    return {
      state: "visiting",
      source: "visit",
      assistantIds: [],
      until: petAccess.until,
    };

  return { state: "available", source: null, assistantIds: [], until: null };
}
