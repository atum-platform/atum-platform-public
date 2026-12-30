/** Operator-only inputs. Never used by an HTTP route or accepted from a Store client. */
export const HOUSE_GRANT_ITEMS = Object.freeze([
  "pet/gigi",
  "pet/cookie",
  "pet/mochi",
  "pet/bailey",
]);
export interface GrantInput {
  principal: string;
  itemId: string;
  reason: "rollout_gift" | "compensation" | "promo";
  idempotencyKey: string;
  grantedBy: string;
  note: string;
}
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
export function validateGrant(input: GrantInput): GrantInput {
  if (!input || typeof input !== "object")
    throw new Error("grant_input_denied");
  if (
    !UUID.test(input.principal) ||
    !HOUSE_GRANT_ITEMS.includes(input.itemId) ||
    !["rollout_gift", "compensation", "promo"].includes(input.reason) ||
    !/^[a-zA-Z0-9][a-zA-Z0-9._:/-]{0,127}$/.test(input.idempotencyKey) ||
    !/^[a-z][a-z0-9:_-]{0,63}$/.test(input.grantedBy) ||
    typeof input.note !== "string" ||
    Buffer.byteLength(input.note) > 512
  )
    throw new Error("grant_input_denied");
  if (
    input.reason === "rollout_gift" &&
    input.idempotencyKey !== `rollout-gift/${input.itemId.slice(4)}`
  )
    throw new Error("grant_input_denied");
  return input;
}
export function giftExport(value: unknown): GrantInput[] {
  if (!Array.isArray(value) || value.length > 100000)
    throw new Error("gift_export_denied");
  const seen = new Set<string>();
  return value.map((row) => {
    if (
      !row ||
      typeof row !== "object" ||
      Object.keys(row).sort().join(",") !== "principal,slug"
    )
      throw new Error("gift_export_denied");
    const input = validateGrant({
      principal: row.principal,
      itemId: `pet/${row.slug}`,
      reason: "rollout_gift",
      idempotencyKey: `rollout-gift/${row.slug}`,
      grantedBy: "store_operator",
      note: "rollout-gift-backfill",
    });
    const key = `${input.principal}/${input.itemId}`;
    if (seen.has(key)) throw new Error("gift_export_denied");
    seen.add(key);
    return input;
  });
}
