import { storeList, storeUuid, type StorePetAccess } from "@atum/protocol/store-contract";
import type { Rpc } from "./matrix-authority.ts";

const HOUSE_PETS = ["gigi", "cookie", "mochi", "bailey"];
const object = (v: unknown): v is Record<string, unknown> => !!v && typeof v === "object" && !Array.isArray(v);
const hash = (v: unknown): v is string => typeof v === "string" && /^[a-f0-9]{64}$/.test(v);
const timestamp = (v: unknown): v is string => typeof v === "string" && v.length <= 40
  && /^\d{4}-\d{2}-\d{2}T/.test(v) && Number.isFinite(Date.parse(v));

/** Read-only Store seam into the existing owner/assistant pet authority. SQL's
 * owned state is deliberately ignored; only Marketplace grants establish ownership. */
export async function storePetAccess(
  rpc: Rpc,
  principal: string,
  readAssets: () => Promise<unknown>,
): Promise<Map<string, StorePetAccess>> {
  const roster: unknown = await rpc("matrix_agents_projection", { p_owner: principal });
  if (!Array.isArray(roster) || roster.length > 1000) throw new Error("matrix_pet_invalid");
  const active: Array<{ id: string; principal: string }> = [];
  for (const row of roster) {
    if (!object(row) || typeof row.status !== "string") throw new Error("matrix_pet_invalid");
    if (row.status !== "active") continue;
    if (!storeUuid(row.id) || !storeUuid(row.principal)) throw new Error("matrix_pet_invalid");
    active.push({ id: row.id, principal: row.principal });
  }
  active.sort((a, b) => a.id < b.id ? -1 : a.id > b.id ? 1 : 0);
  const assistant = active[0];
  if (!assistant) return new Map();
  // Match the current matrix-pets proof boundary without importing its native
  // image dependencies or changing the Plan3-owned pet adapter.
  const assets = storeList(await readAssets(), "assets", a => {
    if (!object(a) || !storeUuid(a.entitlementId) || typeof a.itemId !== "string"
      || !(storeUuid(a.petId) || typeof a.petId === "string" && HOUSE_PETS.includes(a.petId))
      || !hash(a.sha256) || !(a.requestId === null || storeUuid(a.requestId)))
      throw new Error("matrix_pet_invalid");
    if (HOUSE_PETS.includes(a.petId as string)
      ? a.itemId !== `pet/${a.petId}` || a.requestId !== null
      : !["pet/hatch", "pet/hatch-first"].includes(a.itemId) || !a.requestId)
      throw new Error("matrix_pet_invalid");
    return { entitlementId: a.entitlementId, itemId: a.itemId, petId: a.petId,
      sha256: a.sha256, requestId: a.requestId };
  });
  const result: unknown = await rpc("matrix_pet_catalog", {
    p_owner: principal, p_assistant: assistant.id, p_assets: assets,
  });
  if (!object(result) || result.owner !== principal || result.agent !== assistant.principal
    || !Array.isArray(result.items) || result.items.length !== HOUSE_PETS.length)
    throw new Error("matrix_pet_invalid");
  const seen = new Set<string>(), visits = new Map<string, StorePetAccess>();
  for (const row of result.items) {
    if (!object(row) || typeof row.slug !== "string" || !HOUSE_PETS.includes(row.slug)
      || seen.has(row.slug) || !["owned", "visiting", "available"].includes(row.access as string)
      || (row.access === "visiting" ? !timestamp(row.visitEndsAt) : row.visitEndsAt !== null))
      throw new Error("matrix_pet_invalid");
    seen.add(row.slug);
    if (row.access === "visiting") visits.set(`pet/${row.slug}`, { state: "visiting", until: row.visitEndsAt as string });
  }
  return visits;
}
