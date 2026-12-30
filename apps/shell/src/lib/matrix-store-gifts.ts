import { createHash } from "node:crypto";
import { storeUuid } from "@atum/protocol/store-contract";

/** Historical UUIDs cached by installed clients before permanent grants.
 * Recognition only: these IDs must never be forwarded to Marketplace cancel.
 * The Shell no longer fabricates ownership or reads gift snapshots. */
export const GIFTABLE_PETS = ["gigi", "cookie", "mochi", "bailey"] as const;
export type GiftablePet = (typeof GIFTABLE_PETS)[number];

/** RFC 4122 version 5 (SHA-1, name-based) UUID of `name` in the `namespace` UUID. */
export function uuidV5(namespace: string, name: string): string {
  if (!storeUuid(namespace)) throw new Error("uuid_v5_namespace");
  const hash = createHash("sha1")
    .update(Buffer.from(namespace.replace(/-/g, ""), "hex"))
    .update(name, "utf8")
    .digest();
  hash[6] = (hash[6]! & 0x0f) | 0x50;
  hash[8] = (hash[8]! & 0x3f) | 0x80;
  const hex = hash.subarray(0, 16).toString("hex");
  return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20)}`;
}

export function giftEntitlementId(principal: string, slug: GiftablePet): string {
  return uuidV5(principal, `gift:pet/${slug}`);
}

/** Whether `id` is one of this principal's synthetic gift IDs (whether or not it was given). */
export function isGiftEntitlementId(principal: string, id: string): boolean {
  return GIFTABLE_PETS.some((slug) => giftEntitlementId(principal, slug) === id.toLowerCase());
}
