import sharp from "sharp";
import { signStoreAssertion } from "@atum/store-contract/service-assertion";
import { storeUuid, storeList, storeItem, storeEntitlement } from "@atum/store-contract";
import { MatrixAuthorityError, type DomainIdentity, type Rpc } from "./matrix-authority.ts";
import { matrixStoreConfig, boundedText, type MatrixStoreConfig } from "./matrix-store.ts";
import { validAccountPreferencesSnapshot } from "./account-preferences.ts";
import { ACCOUNT_PET_BUCKET, MAX_ACCOUNT_PET_REQUEST_BYTES, validateAccountPetBundle, type AccountPetBundle } from "./account-pet-content.ts";
import type { createServiceRoleClient } from "./supabase/service";

export interface MatrixPetsResource {
  kind: "pets";
  action: "catalog" | "visit" | "library" | "content" | "personal" | "selection" | "chat" | "chat_history"
    | "work_selection" | "work_visit" | "work_catalog";
  assistantId?: string;
  sha256?: string;
}
export type MatrixPetsDomain = (owner: DomainIdentity, request: Request, resource: MatrixPetsResource) => Promise<unknown>;
interface PetAsset { entitlementId: string; itemId: string; petId: string | null; sha256: string | null; requestId: string | null }
const house = ["gigi", "cookie", "mochi", "bailey"];
const hash = (v: unknown): v is string => typeof v === "string" && /^[a-f0-9]{64}$/u.test(v);
const object = (v: unknown): v is Record<string, unknown> => !!v && typeof v === "object" && !Array.isArray(v);
function exact(v: Record<string, unknown>, keys: string[]) { return Object.keys(v).length === keys.length && keys.every(k => Object.hasOwn(v, k)); }
function unavailable(): never { throw new MatrixAuthorityError(503); }
function isMissingRpcError(error: unknown): boolean {
  const code = object(error) ? error.code : undefined;
  return code === "42883" || code === "PGRST202";
}

function petAssets(v: unknown): PetAsset[] {
  try {
    return storeList(v, "assets", a => {
      if (!object(a) || !storeUuid(a.entitlementId) || typeof a.itemId !== "string"
        || !(storeUuid(a.petId) || typeof a.petId === "string" && house.includes(a.petId)) || !hash(a.sha256)
        || !(a.requestId === null || storeUuid(a.requestId))) throw new Error();
      if (house.includes(a.petId as string) ? a.itemId !== `pet/${a.petId}` || a.requestId !== null
        : !["pet/hatch", "pet/hatch-first"].includes(a.itemId) || !a.sha256 || !a.requestId) throw new Error();
      // Projection only: discard every private provider field.
      return { entitlementId: a.entitlementId, itemId: a.itemId, petId: a.petId, sha256: a.sha256, requestId: a.requestId };
    });
  } catch { return unavailable(); }
}

/** The Store's usable hatch credit ({credit: null} or {credit: {entitlementId, itemId}}).
 * Anything else, or no answer, is "unknown" (SQL null): SQL then neither records nor
 * withdraws a proof and answers from the one on file. */
function hatchCreditProof(v: unknown): { credit: { entitlementId: string; itemId: string } | null } | null {
  if (!object(v) || !exact(v, ["credit"])) return null;
  if (v.credit === null) return { credit: null };
  const c = v.credit;
  if (!object(c) || !exact(c, ["entitlementId", "itemId"]) || !storeUuid(c.entitlementId)
    || !["pet/hatch", "pet/hatch-first"].includes(c.itemId as string)) return null;
  return { credit: { entitlementId: c.entitlementId as string, itemId: c.itemId as string } };
}

/** Free and paid-credit draft rounds (SQL 0193).  roundsLeft stays the 0..3 integer that
 * installed desktops validate and gate "Generate drafts" on: the rounds usable now. */
function hatchRounds(v: unknown) {
  if (!object(v) || !Number.isInteger(v.free) || Number(v.free) < 0 || Number(v.free) > 3
    || !Number.isInteger(v.credit) || Number(v.credit) < 0 || Number(v.credit) > 100) return unavailable();
  const free = Number(v.free), credit = Number(v.credit);
  return { roundsLeft: Math.min(3, free + credit), freeRoundsLeft: free, creditRoundsLeft: credit };
}

/** Fully decode only the known pet sprite formats before consuming a credit.
 * Header-only validation would accept truncated files and decompression bombs. */
export async function validPetSpritesheet(bundle: AccountPetBundle): Promise<boolean> {
  try {
    const file = bundle.files.find(f => f.path === "spritesheet.png" || f.path === "spritesheet.webp")!;
    const raw = Buffer.from(file.content_base64, "base64");
    const image = sharp(raw, { limitInputPixels: 4096 * 4096, failOn: "warning", animated: false });
    const meta = await image.metadata();
    if (meta.format !== (file.path === "spritesheet.png" ? "png" : "webp") || (meta.pages ?? 1) !== 1
      || !meta.width || !meta.height || meta.width < 192 || meta.height < 208 || meta.width > 4096 || meta.height > 4096
      || meta.width % 192 !== 0 || meta.height % 208 !== 0) return false;
    await image.raw().toBuffer();
    return true;
  } catch { return false; }
}

/** MAS principal authority, fresh signed Store proofs and immutable private
 * content. Storage has no public URL and publication cannot charge the wallet. */
export function matrixPets(rpc: Rpc, service: typeof createServiceRoleClient,
  config: () => MatrixStoreConfig | null = () => matrixStoreConfig(process.env),
  transport: typeof fetch = fetch): MatrixPetsDomain {
  return async (owner, request, resource) => {
    if (!storeUuid(owner.principal) || new URL(request.url).search || request.headers.has("cookie")
      || request.headers.has("x-atum-principal")) throw new MatrixAuthorityError(400);
    const agentAction = ["catalog", "visit", "selection"].includes(resource.action);
    if (agentAction !== (resource.assistantId !== undefined) || (agentAction && !storeUuid(resource.assistantId))
      || (resource.action === "content") !== (resource.sha256 !== undefined) || (resource.sha256 !== undefined && !hash(resource.sha256)))
      throw new MatrixAuthorityError(400);
    const method = resource.action === "personal" || resource.action === "visit" || resource.action === "work_visit" ? "POST"
      : (resource.action === "selection" || resource.action === "work_selection") && request.method === "PUT" ? "PUT" : "GET";
    if (request.method !== method) throw new MatrixAuthorityError(400);
    const raw = await boundedText(request, resource.action === "personal" ? MAX_ACCOUNT_PET_REQUEST_BYTES : 4096);
    let input: Record<string, unknown> | undefined;
    if (method === "GET") { if (raw) throw new MatrixAuthorityError(400); }
    else {
      if (request.headers.get("content-type") !== "application/json") throw new MatrixAuthorityError(400);
      try { const value = JSON.parse(raw); if (!object(value)) throw new Error(); input = value; }
      catch { throw new MatrixAuthorityError(400); }
    }
    const configured = config();
    if (!configured) throw new MatrixAuthorityError(503);
    const store = async (path: string, body?: Record<string, unknown>): Promise<unknown> => {
      const text = body === undefined ? "" : JSON.stringify(body);
      const method = body === undefined ? "GET" : "POST";
      let response: Response;
      try { response = await transport(configured.origin + path, { method, redirect: "error", cache: "no-store",
        signal: AbortSignal.any([request.signal, AbortSignal.timeout(20_000)]),
        headers: { ...(body === undefined ? {} : { "Content-Type": "application/json" }),
          "X-Atum-Store-Assertion": signStoreAssertion({ principal: owner.principal, assistantId: null, method, path, body: text }, configured.key) },
        ...(body === undefined ? {} : { body: text }) }); }
      catch { return unavailable(); }
      if (!response.ok || !response.headers.get("content-type")?.startsWith("application/json")) {
        await response.body?.cancel();
        throw new MatrixAuthorityError(response.status === 400 ? 400 : response.status === 403 ? 403 : response.status === 404 ? 404 : response.status === 409 ? 409 : 503);
      }
      try { return JSON.parse(await boundedText(response, 1024 * 1024)); } catch { return unavailable(); }
    };
    const assets = async () => petAssets(await store("/atum-store/pets/assets"));
    const args = { p_owner: owner.principal, p_assistant: resource.assistantId };
    if (resource.action === "visit") {
      if (!input || !exact(input, [])) throw new MatrixAuthorityError(400);
      return rpc("matrix_pet_visit_start", args);
    }
    if (resource.action === "work_visit") {
      if (!input || !exact(input, [])) throw new MatrixAuthorityError(400);
      return rpc("matrix_work_pet_visit_start", { p_owner: owner.principal });
    }
    if (resource.action === "selection") {
      if (method === "GET") return rpc("matrix_pet_read", { ...args, p_assets: await assets() });
      if (!input || !exact(input, ["expected_revision", "pet"]) || !Number.isSafeInteger(input.expected_revision)
        || Number(input.expected_revision) < 0 || !validAccountPreferencesSnapshot({ schema_version: 1,
          assistants: { [resource.assistantId!.toLowerCase()]: { pet: input.pet } } })) throw new MatrixAuthorityError(400);
      return rpc("matrix_pet_write", { ...args, expected_revision: input.expected_revision, new_pet: input.pet, p_assets: await assets() });
    }
    if (resource.action === "work_selection") {
      const result = method === "GET"
        ? await rpc("matrix_work_pet_read", { p_owner: owner.principal, p_assets: await assets() })
        : await (async () => {
          if (!input || !exact(input, ["expected_revision", "pet"]) || !Number.isSafeInteger(input.expected_revision)
            || Number(input.expected_revision) < 0 || !validAccountPreferencesSnapshot({ schema_version: 1,
              work: { pet: input.pet } })) throw new MatrixAuthorityError(400);
          return rpc("matrix_work_pet_write", { p_owner: owner.principal, expected_revision: input.expected_revision,
            new_pet: input.pet, p_assets: await assets() });
        })();
      if (!object(result) || result.owner !== owner.principal || !Number.isSafeInteger(result.revision) || Number(result.revision) < 0
        || typeof result.serverTime !== "string") return unavailable();
      return result;
    }
    if (resource.action === "library") return rpc("matrix_pet_library", { p_owner: owner.principal, p_assets: await assets() });
    if (resource.action === "catalog" || resource.action === "work_catalog") {
      if (resource.action === "catalog") {
        // SQL verifies the real assistant before any catalog data is projected.
        await rpc("matrix_read_agent_definition", args);
      }
      // The Store's credit projection records (or withdraws) the proof SQL uses to fund
      // draft rounds from a paid hatch credit.  A Store without the route (older image) or
      // a failed read is "unknown", never a refusal of the whole catalog.
      const credit = store("/atum-store/pets/credit").then(hatchCreditProof, () => null);
      // If the two-argument form is absent (0193 not applied or rolled back: PGRST202 / 42883),
      // fall back to the one-argument free-rounds form. For Work catalog, genuine provider/DB
      // failures (e.g. 503) must propagate rather than collapse creditRoundsLeft to zero.
      const counted = credit.then(p_credit => rpc("matrix_pet_rounds_left", { p_owner: owner.principal, p_credit })
        .catch(async (error: unknown) => {
          if (resource.action === "work_catalog" && !isMissingRpcError(error)) throw error;
          console.warn("atum_matrix_pet_credit_rounds_unavailable");
          return { free: await rpc("matrix_pet_rounds_left", { p_owner: owner.principal }), credit: 0 };
        }));
      const [proofs, catalog, inventory, rounded] = await Promise.all([assets(), store("/atum-store/catalog"),
        store("/atum-store/entitlements"), counted]);
      let items, entitlements;
      try { items = storeList(catalog, "items", storeItem); entitlements = storeList(inventory, "entitlements", storeEntitlement); }
      catch { return unavailable(); }
      const rounds = hatchRounds(rounded);
      const result = resource.action === "catalog"
        ? await rpc("matrix_pet_catalog", { ...args, p_assets: proofs })
        : await rpc("matrix_work_pet_catalog", { p_owner: owner.principal, p_assets: proofs });
      if (!object(result) || result.owner !== owner.principal || !Array.isArray(result.items) || result.items.length !== 4)
        return unavailable();
      const enriched = result.items.map(row => {
        if (!object(row) || typeof row.slug !== "string" || !house.includes(row.slug)) return unavailable();
        const { visitEndsAt, ...fields } = row;
        return { ...fields, ...(visitEndsAt === null ? {} : { visitEndsAt }), offer: items.find(item => item.itemId === `pet/${row.slug}`)?.offer ?? null };
      });
      const owned = entitlements.find(e => ["pet/hatch-first", "pet/hatch"].includes(e.itemId) && e.state === "active");
      const hatch = items.find(item => item.itemId === "pet/hatch-first" && item.offer) ?? items.find(item => item.itemId === "pet/hatch" && item.offer);
      return { ...result, items: enriched, hatch: { offer: hatch?.offer ?? null, creditEntitlementId: owned?.id ?? null, ...rounds } };
    }
    const storage = service();
    if (!storage) return unavailable();
    const read = async (path: string, sha256: string) => {
      const { data, error } = await storage.storage.from(ACCOUNT_PET_BUCKET).download(path);
      if (error || !data || data.size > MAX_ACCOUNT_PET_REQUEST_BYTES) return unavailable();
      try {
        const bundle = validateAccountPetBundle(JSON.parse(await data.text()));
        if (!bundle || bundle.sha256 !== sha256 || !await validPetSpritesheet(bundle)) return unavailable();
        return bundle;
      } catch { return unavailable(); }
    };
    if (resource.action === "content") {
      const grant = await rpc("matrix_pet_content", { p_owner: owner.principal, p_sha256: resource.sha256, p_assets: await assets(), p_confirm: false });
      const path = `p/${owner.principal}/${resource.sha256}.json`;
      if (!object(grant) || grant.storage_path !== path) return unavailable();
      return read(path, resource.sha256!);
    }
    if (!input || !exact(input, ["requestId", "creditEntitlementId", "display_name", "description", "bundle"])
      || !storeUuid(input.requestId) || !storeUuid(input.creditEntitlementId) || typeof input.display_name !== "string"
      || !input.display_name.trim() || input.display_name.length > 100 || Buffer.byteLength(input.display_name) > 400
      || /[\u0000-\u001f]/u.test(input.display_name) || Buffer.from(input.display_name).toString("utf8") !== input.display_name || typeof input.description !== "string"
      || input.description.length > 2000 || Buffer.byteLength(input.description) > 8000 || input.description.includes("\0")
      || Buffer.from(input.description).toString("utf8") !== input.description) throw new MatrixAuthorityError(400);
    const bundle = validateAccountPetBundle(input.bundle);
    if (!bundle || !await validPetSpritesheet(bundle)) throw new MatrixAuthorityError(400);
    bundle.files.sort((a,b) => Buffer.compare(Buffer.from(a.path), Buffer.from(b.path)));
    const bytes = Buffer.from(JSON.stringify(bundle), "utf8");
    const metadata = { requestId: input.requestId, creditEntitlementId: input.creditEntitlementId,
      sha256: bundle.sha256, displayName: input.display_name, description: input.description };
    const publication = (value: unknown, state?: string) => {
      if (!object(value) || Object.keys(metadata).some(key => value[key] !== metadata[key as keyof typeof metadata])
        || !["reserved", "completed"].includes(String(value.state)) || (state && value.state !== state)) return unavailable();
    };
    publication(await store("/atum-store/pets/publications/begin", metadata));
    await rpc("matrix_pet_stage", { p_owner: owner.principal, p_pet: input.requestId, p_sha256: bundle.sha256,
      p_bytes: bytes.length, p_name: input.display_name, p_description: input.description });
    const path = `p/${owner.principal}/${bundle.sha256}.json`;
    // A failed/ambiguous upload is reconciled by a full immutable readback.
    await storage.storage.from(ACCOUNT_PET_BUCKET).upload(path, bytes, { contentType: "application/json", upsert: false });
    await read(path, bundle.sha256);
    await rpc("matrix_pet_content", { p_owner: owner.principal, p_sha256: bundle.sha256, p_assets: [], p_confirm: true });
    publication(await store("/atum-store/pets/publications/finish", { requestId: input.requestId }), "completed");
    const library = await rpc("matrix_pet_library", { p_owner: owner.principal, p_assets: await assets() });
    if (!object(library) || !Array.isArray(library.pets)) return unavailable();
    const pet = library.pets.find(p => object(p) && p.pet_id === input!.requestId && p.content_sha256 === bundle.sha256);
    if (!pet) return unavailable();
    return { pet };
  };
}
