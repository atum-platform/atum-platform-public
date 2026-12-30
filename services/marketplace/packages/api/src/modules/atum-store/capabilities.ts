/** Store v1.1 declarations are understanding hints, never delivery/price authority. */
export const STORE_CAPABILITIES_HEADER = "Atum-Store-Capabilities";
export const STORE_CAPABILITIES = [
  "store.ownership.1",
  "skills.prefix.1",
  "agents.schedules.1",
  "skills.hub.1",
  "pets.art.2",
] as const;
const token = (v: unknown): v is string =>
  typeof v === "string" &&
  /^[a-z][a-z0-9-]*(\.[a-z0-9-]+)*\.[0-9]{1,3}$/.test(v);

export function parseStoreCapabilities(header: string | null): string[] {
  if (!header || Buffer.byteLength(header, "utf8") > 256) return [];
  const values = header.split(",").map((v) => v.trim());
  // Count before deduplication. One malformed token invalidates the whole declaration.
  if (values.length > 16 || !values.every(token)) return [];
  return [
    ...new Set(
      values.filter((v) =>
        (STORE_CAPABILITIES as readonly string[]).includes(v),
      ),
    ),
  ].sort();
}

/** Invalid stored requirements fail closed, rather than making an item appear ungated. */
export function satisfiesStoreRequirements(
  requires: unknown,
  caps: readonly string[] = [],
): boolean {
  if (requires === undefined) return true; // Rolling upgrade: old Marketplace responses.
  if (
    !Array.isArray(requires) ||
    requires.length > 16 ||
    !requires.every(token)
  )
    throw new Error("store_requirements_invalid");
  return requires.every((v) => caps.includes(v));
}
