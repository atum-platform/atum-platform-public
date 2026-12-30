import {
  signStoreAssertion,
  parseStoreCapabilities,
  satisfiesStoreRequirements,
  STORE_CAPABILITIES_HEADER,
  storeIntent,
  storeUuid,
  storeList,
  storeItem,
  storeEntitlement,
  storeEntitlementWithSource,
  storePurchase,
  storeResult,
  projectOwnership,
  type MatrixStoreItem,
} from "@atum/protocol/store-contract";
import { storeSender } from "./matrix-store-transport.ts";
import { storePetAccess } from "./matrix-store-pet-access.ts";
import {
  MatrixAuthorityError,
  type DomainIdentity,
  type Rpc,
} from "./matrix-authority.ts";
import { isGiftEntitlementId } from "./matrix-store-gifts.ts";
import { readBoundedText } from "./http-body.ts";

export interface MatrixStoreResource {
  kind: "store";
  action:
    | "catalog"
    | "entitlements"
    | "purchases"
    | "purchase"
    | "cancel"
    | "tasks";
  id?: string;
}
export type MatrixStoreDomain = (
  owner: DomainIdentity,
  request: Request,
  resource: MatrixStoreResource,
) => Promise<unknown>;
export interface MatrixStoreConfig {
  origin: string;
  key: string;
}
export function matrixStoreConfig(
  env: Record<string, string | undefined>,
): MatrixStoreConfig | null {
  if (env.ATUM_STORE_MATRIX_ENABLED !== "true") return null;
  try {
    const origin = env.ATUM_STORE_API_ORIGIN!,
      key = env.ATUM_STORE_SERVICE_KEY!;
    const url = new URL(origin);
    if (
      url.protocol !== "https:" ||
      url.origin + "/" !== url.href ||
      url.username ||
      url.password ||
      !key ||
      Buffer.byteLength(key) < 32 ||
      Buffer.byteLength(key) > 256 ||
      key.trim() !== key ||
      /[\r\n\0]/.test(key)
    )
      throw new Error();
    return { origin: url.origin, key };
  } catch {
    throw new MatrixAuthorityError(503);
  }
}
export async function boundedText(
  message: Request | Response,
  limit: number,
): Promise<string> {
  try {
    return await readBoundedText(message, limit, { fatalUtf8: "stream" });
  } catch {
    throw new MatrixAuthorityError(message instanceof Request ? 400 : 503);
  }
}
/** REQ-ASC-2519-REJECT-01 §3.2 (owner, 2026-12-09): personal Store hires (`agent` items)
 * stay off until the owner's legal P5 check and a new App Review submission. Default-off;
 * only the exact operator value "true" lists or sells them. Owned hires are unaffected. */
export function storeAgentHiresEnabled(
  env: Record<string, string | undefined>,
): boolean {
  return env.ATUM_STORE_AGENT_HIRES_ENABLED === "true";
}
export function matrixStore(
  rpc: Rpc,
  config: () => MatrixStoreConfig | null = () => matrixStoreConfig(process.env),
  transport: typeof fetch = fetch,
  agentHires: () => boolean = () => storeAgentHiresEnabled(process.env),
): MatrixStoreDomain {
  return async (owner, request, resource) => {
    if (new URL(request.url).search || !storeUuid(owner.principal))
      throw new MatrixAuthorityError(400);
    const method =
      resource.action === "cancel" ||
      resource.action === "tasks" ||
      (resource.action === "purchases" && request.method === "POST")
        ? "POST"
        : "GET";
    if (
      method !== request.method ||
      (resource.id !== undefined && !storeUuid(resource.id)) ||
      ["purchase", "cancel"].includes(resource.action) !==
        (resource.id !== undefined)
    )
      throw new MatrixAuthorityError(400);
    // Cached historical synthetic IDs are not Marketplace entitlements.
    if (
      resource.action === "cancel" &&
      isGiftEntitlementId(owner.principal, resource.id!)
    )
      throw new MatrixAuthorityError(409);
    const raw = await boundedText(request, 4096);
    let input: Record<string, unknown> | undefined,
      assistantId: string | null = null;
    if (method === "GET") {
      if (raw !== "") throw new MatrixAuthorityError(400);
    } else {
      if (request.headers.get("content-type") !== "application/json")
        throw new MatrixAuthorityError(400);
      try {
        const value = JSON.parse(raw);
        if (!value || typeof value !== "object" || Array.isArray(value))
          throw new Error();
        if (resource.action === "tasks") {
          if (
            Object.keys(value).some(
              (k) =>
                ![
                  "assistantId",
                  "conversationId",
                  "executorId",
                  "leaseToken",
                  "invocationId",
                ].includes(k),
            ) ||
            !storeUuid(value.assistantId) ||
            !storeUuid(value.executorId) ||
            typeof value.conversationId !== "string" ||
            !/^![^\s]+:[^\s]+$/.test(value.conversationId) ||
            Buffer.byteLength(value.conversationId) > 512 ||
            Boolean(value.leaseToken) === Boolean(value.invocationId) ||
            (value.leaseToken !== undefined && !storeUuid(value.leaseToken)) ||
            (value.invocationId !== undefined && !storeUuid(value.invocationId))
          )
            throw new Error();
          input = value;
          assistantId = value.assistantId;
        } else if (resource.action === "cancel") {
          if (Object.keys(value).length) throw new Error();
          input = {};
        } else {
          if (
            !storeUuid(value.idempotencyKey) ||
            request.headers.get("idempotency-key") !== value.idempotencyKey
          )
            throw new Error();
          const { idempotencyKey, ...intent } = value;
          const parsed = storeIntent(intent);
          input = { ...parsed, idempotencyKey };
          assistantId = parsed.assistantId ?? null;
        }
      } catch {
        throw new MatrixAuthorityError(400);
      }
    }
    const configured = config();
    if (!configured) {
      if (resource.action === "purchases" && method === "POST")
        return { outcome: "refused", code: "feature_unavailable" };
      throw new MatrixAuthorityError(503);
    }
    const caps = parseStoreCapabilities(request.headers.get(STORE_CAPABILITIES_HEADER));
    const ownership = caps.includes("store.ownership.1");
    const entitlement = ownership ? storeEntitlementWithSource : storeEntitlement;
    console.info(`store_request caps=${caps.length ? "declared" : "none"}`);
    if (assistantId) {
      // The existing agent definition RPC checks active owner, principal and assistant.
      // This request sends no definition bytes to Marketplace, only the verified ID.
      if (resource.action === "tasks") {
        const record = await rpc("matrix_store_model_binding", {
          p_owner: owner.principal,
          p_assistant: assistantId,
          p_executor: input!.executorId,
          p_room: input!.conversationId,
          p_lease: input!.leaseToken ?? null,
          p_invocation: input!.invocationId ?? null,
        });
        if (
          record?.assistantId !== assistantId ||
          record.conversationId !== input!.conversationId ||
          record.executorId !== input!.executorId
        )
          throw new MatrixAuthorityError(403);
        input = { assistantId, conversationId: record.conversationId };
      } else {
        const record = await rpc("matrix_read_agent_definition", {
          p_owner: owner.principal,
          p_assistant: assistantId,
        });
        if (record?.assistant?.id !== assistantId)
          throw new MatrixAuthorityError(403);
      }
    }
    const send = storeSender(configured, owner.principal, request, caps, transport);
    const hires = agentHires();
    // The personal catalog lists no hire while hires are off; entitlements are untouched.
    const listed = (items: MatrixStoreItem[]) =>
      hires ? items : items.filter((item) => item.kind !== "agent");
    if (resource.action === "purchases" && method === "POST") {
      // The delivery guard reads the catalog (read-only: no hold, no order) before the
      // Marketplace is asked to sell. Fails closed: when the catalog can't be read, nothing
      // is bought.
      const { item, agent } = await catalogOffer(input!.offerId as string, send, caps);
      // Only an offer this personal client's catalog lists is sold here. Unknown, archived,
      // company-only, requirement-gated or future-shape offers fail closed before any POST.
      if (!item) return { outcome: "refused", code: "offer_unavailable" };
      // An assistant is only delivered by desktops that install its schedules and bind its
      // runs (0.18.3 and later send their version); anything else is refused as unavailable,
      // a refusal every installed 0.18.x Store already shows without dropping its list.
      // While hires are off, every client is refused the same way. `agent` is read from the
      // raw rows, so no projection can hide a hire from this guard.
      if (
        agent &&
        (!hires || !deliversAssistants(request.headers.get(DESKTOP_VERSION_HEADER)))
      )
        return { outcome: "refused", code: "offer_unavailable" };
    }
    if (resource.action === "catalog" && ownership) {
      const read = async (path: string): Promise<unknown> => {
        const response = await send("GET", path, "", null);
        if (response.status !== 200 || !response.headers.get("content-type")?.startsWith("application/json")) {
          await response.body?.cancel();
          throw new MatrixAuthorityError(503);
        }
        try { return JSON.parse(await boundedText(response, 1024 * 1024)); }
        catch { throw new MatrixAuthorityError(503); }
      };
      let items, entitlements;
      try {
        const [catalog, inventory] = await Promise.all([
          read("/atum-store/catalog"), read("/atum-store/entitlements"),
        ]);
        items = listed(projectStoreCatalog(catalog, caps));
        entitlements = storeList(inventory, "entitlements", (v) => v)
          .filter(legacyStoreRow).map(storeEntitlementWithSource);
      } catch { throw new MatrixAuthorityError(503); }
      const visits = items.some(item => item.kind === "pet")
        ? await storePetAccess(rpc, owner.principal, () => read("/atum-store/pets/assets"))
          .catch(() => {
            console.warn("atum_matrix_pet_visit_unavailable");
            return new Map();
          })
        : new Map();
      return { items: items.map(item => ({ ...item,
        ownership: projectOwnership(item, entitlements, visits.get(item.itemId) ?? null),
      })) };
    }
    const path =
      "/atum-store/" +
      (resource.action === "purchase"
        ? `purchases/${resource.id}`
        : resource.action === "cancel"
          ? `entitlements/${resource.id}/cancel`
          : resource.action);
    const body = input ? JSON.stringify(input) : "";
    const response = await send(
      method,
      path,
      body,
      assistantId,
      // Checked above to equal the desktop's Idempotency-Key header.
      resource.action === "purchases" && method === "POST"
        ? (input!.idempotencyKey as string)
        : undefined,
    );
    if (
      response.status !== 200 ||
      !response.headers.get("content-type")?.startsWith("application/json")
    ) {
      await response.body?.cancel();
      throw new MatrixAuthorityError(
        response.status === 403
          ? 403
          : response.status === 404
            ? 404
            : response.status === 409
              ? 409
              : 503,
      );
    }
    let value: any;
    try {
      value = JSON.parse(await boundedText(response, 1024 * 1024));
    } catch {
      throw new MatrixAuthorityError(503);
    }
    if (resource.action === "entitlements") {
      let entitlements;
      try {
        entitlements = storeList(value, "entitlements", (v) => v)
          .filter(legacyStoreRow).map(entitlement);
      } catch {
        throw new MatrixAuthorityError(503);
      }
      return { entitlements };
    }
    try {
      if (resource.action === "tasks") {
        if (!storeUuid(value?.taskId)) throw new Error();
        return { taskId: value.taskId };
      }
      // These projections deliberately discard private bodies and provider metadata.
      if (resource.action === "catalog")
        return { items: listed(projectStoreCatalog(value, caps)) };
      if (resource.action === "purchases" && method === "GET")
        return { purchases: storeList(value, "purchases", storePurchase) };
      if (resource.action === "cancel") {
        const cancelled = entitlement(value);
        if (
          cancelled.id !== resource.id ||
          cancelled.subscription?.state !== "cancelled"
        )
          throw new Error();
        return cancelled;
      }
      const result = storeResult(value);
      if (
        resource.action === "purchase" &&
        (result.outcome !== "purchased" || result.purchase.id !== resource.id)
      )
        throw new Error();
      if (
        input &&
        result.outcome === "purchased" &&
        (result.purchase.idempotencyKey !== input.idempotencyKey ||
          result.purchase.offerId !== input.offerId ||
          result.purchase.offerVersion !== input.offerVersion ||
          result.purchase.assistantId !== assistantId)
      )
        throw new Error();
      if (ownership && (result.outcome === "already_owned" || result.outcome === "purchased") && result.entitlement)
        return { ...result, entitlement: storeEntitlementWithSource(value.entitlement) };
      return result;
    } catch {
      throw new MatrixAuthorityError(503);
    }
  };
}

/**
 * The desktop's version, sent by Atum desktops from 0.18.3 (atum-app electron/matrix/store.ts).
 * 0.18.2 and earlier send none.
 */
export const DESKTOP_VERSION_HEADER = "X-Atum-Desktop-Version";
/** The first desktop the Shell sells a paid assistant to (0.18.2 shipped hire delivery, but
 * only 0.18.3 identifies itself, so the fence starts there). */
export const ASSISTANT_DESKTOP_MINIMUM = [0, 18, 3] as const;

/** Whether `version` (an X-Atum-Desktop-Version value) is a release that delivers a paid
 * assistant. Absent, malformed (anything but MAJOR.MINOR.PATCH) or older: false. */
export function deliversAssistants(version: string | null): boolean {
  const match = /^(0|[1-9]\d{0,3})\.(0|[1-9]\d{0,3})\.(0|[1-9]\d{0,5})$/.exec(version ?? "");
  if (!match) return false;
  for (let i = 0; i < 3; i++) {
    const part = Number(match[i + 1]);
    if (part !== ASSISTANT_DESKTOP_MINIMUM[i]) return part > ASSISTANT_DESKTOP_MINIMUM[i]!;
  }
  return true;
}

/** The personal catalog item that sells `offerId` (undefined when none), and whether it,
 * or any raw catalog row selling the same offer, is a hire.
 * Throws 503 when the catalog cannot be read. */
async function catalogOffer(
  offerId: string,
  send: (
    method: "GET",
    path: string,
    body: string,
    assistantId: null,
  ) => Promise<Response>,
  caps: readonly string[],
) {
  const response = await send("GET", "/atum-store/catalog", "", null);
  if (
    response.status !== 200 ||
    !response.headers.get("content-type")?.startsWith("application/json")
  ) {
    await response.body?.cancel();
    throw new MatrixAuthorityError(503);
  }
  const wanted = offerId.toLowerCase();
  let items: MatrixStoreItem[], raw: any[];
  try {
    const value = JSON.parse(await boundedText(response, 1024 * 1024));
    raw = storeList(value, "items", (v: any) => v).filter(
      (v: any) => typeof v?.offer?.id === "string" && v.offer.id.toLowerCase() === wanted,
    );
    items = projectStoreCatalog(value, caps);
  } catch {
    throw new MatrixAuthorityError(503);
  }
  const item = items.find((i) => i.offer?.id.toLowerCase() === wanted);
  return {
    item,
    agent: item?.kind === "agent" || raw.some((v) => v?.kind === "agent"),
  };
}

// Future shapes cannot blank an installed client's whole list. Their public projection
// joins in the later Store slices; the existing v1 validators remain the final boundary.
function legacyStoreRow(v: any): boolean {
  return !(v && typeof v === "object" && (
    v.delivery === "hub" || v.delivery === "install" ||
    v.offer?.delivery === "hub" || v.offer?.delivery === "install" ||
    (v.kind === "pet" && v.assistantId !== undefined && v.assistantId !== null)
  ));
}
export function projectStoreCatalog(value: unknown, caps: readonly string[], audience: "personal" | "company" = "personal"): MatrixStoreItem[] {
  return storeList(value, "items", (v) => v)
    .filter((v: any) => (v?.audiences === undefined ? audience === "personal" : Array.isArray(v.audiences) && v.audiences.includes(audience)) && satisfiesStoreRequirements(v?.requires, caps) && legacyStoreRow(v))
    .map((v: any) => {
      const item = storeItem(v);
      if (!caps.includes("store.ownership.1") || v.deliverable === undefined) return item;
      if (typeof v.deliverable !== "boolean") throw new Error("matrix_store_invalid");
      return { ...item, deliverable: v.deliverable };
    });
}

export interface StoreCloudInvocation {
  conversationId: string;
  executorId: string;
  invocationId: string;
}
export interface StoreCloudOptions {
  config?: () => MatrixStoreConfig | null;
  transport?: typeof fetch;
  signal?: AbortSignal;
  env?: Record<string, string | undefined>;
}
interface StoreCloudUnchanged {
  mode: "unaffected";
}
interface StoreCloudMacOnly {
  mode: "mac_only";
  reason: "paid_content" | "binding_unavailable";
}
interface StoreCloudBound {
  mode: "cloud";
  binding: StoreCloudInvocation & {
    principal: string;
    assistantId: string;
    taskId: string;
  };
  headers: Record<string, string>;
}
export type StoreCloudAdmission =
  StoreCloudUnchanged | StoreCloudMacOnly | StoreCloudBound;

/** Server-only read. Unknown/error is never returned as false. */
export async function assistantHasPaidContent(
  owner: DomainIdentity,
  assistantId: string,
  rpc: Rpc,
  options: StoreCloudOptions = {},
): Promise<boolean> {
  if (!storeUuid(owner.principal) || !storeUuid(assistantId))
    throw new MatrixAuthorityError(400);
  const record = await rpc("matrix_read_agent_definition", {
    p_owner: owner.principal,
    p_assistant: assistantId,
  });
  if (record?.assistant?.id !== assistantId)
    throw new MatrixAuthorityError(403);
  const configured = (
    options.config ?? (() => matrixStoreConfig(options.env ?? process.env))
  )();
  if (!configured) throw new MatrixAuthorityError(503);
  const path = "/atum-store/paid-content";
  let response: Response;
  try {
    response = await (options.transport ?? fetch)(configured.origin + path, {
      method: "GET",
      redirect: "error",
      signal: AbortSignal.any([
        options.signal ?? new AbortController().signal,
        AbortSignal.timeout(20_000),
      ]),
      headers: {
        Accept: "application/json",
        "X-Atum-Store-Assertion": signStoreAssertion(
          {
            method: "GET",
            path,
            body: "",
            principal: owner.principal,
            assistantId,
          },
          configured.key,
        ),
      },
    });
  } catch {
    throw new MatrixAuthorityError(503);
  }
  if (
    response.status !== 200 ||
    !response.headers.get("content-type")?.startsWith("application/json")
  ) {
    await response.body?.cancel();
    throw new MatrixAuthorityError(response.status === 403 ? 403 : 503);
  }
  try {
    const value = JSON.parse(await boundedText(response, 1024));
    if (
      !value ||
      typeof value.hasPaidContent !== "boolean" ||
      Object.keys(value).length !== 1
    )
      throw new Error();
    return value.hasPaidContent;
  } catch {
    throw new MatrixAuthorityError(503);
  }
}

/** A-PLAT admission seam. The flag cannot manufacture evidence: obtain a fresh tasks
 * binding through the existing owner/assistant/executor/room/invocation authority.
 * A-APP must pass these headers on every broker model call; H2 remains its rollout gate. */
export async function storeCloudAdmission(
  owner: DomainIdentity,
  assistantId: string,
  rpc: Rpc,
  invocation?: StoreCloudInvocation,
  options: StoreCloudOptions = {},
): Promise<StoreCloudAdmission> {
  if (!(await assistantHasPaidContent(owner, assistantId, rpc, options)))
    return { mode: "unaffected" };
  if ((options.env ?? process.env).ATUM_STORE_CLOUD_DELIVERY !== "true")
    return { mode: "mac_only", reason: "paid_content" };
  if (!invocation) return { mode: "mac_only", reason: "binding_unavailable" };
  // Pick fields explicitly: no caller taskId, owner, lease or alternate assistant can be evidence.
  const input = {
    assistantId,
    conversationId: invocation.conversationId,
    executorId: invocation.executorId,
    invocationId: invocation.invocationId,
  };
  let task: any;
  try {
    task = await matrixStore(
      rpc,
      options.config ?? (() => matrixStoreConfig(options.env ?? process.env)),
      options.transport ?? fetch,
    )(
      owner,
      new Request("https://atum.internal/api/matrix/v1/store/tasks", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify(input),
        ...(options.signal ? { signal: options.signal } : {}),
      }),
      { kind: "store", action: "tasks" },
    );
  } catch {
    return { mode: "mac_only", reason: "binding_unavailable" };
  }
  return {
    mode: "cloud",
    binding: { ...input, principal: owner.principal, taskId: task.taskId },
    headers: {
      "X-Atum-Store-Task": task.taskId,
      "X-Atum-Store-Assistant": assistantId,
      "X-Atum-Store-Executor": input.executorId,
      "X-Atum-Store-Conversation": input.conversationId,
      "X-Atum-Store-Invocation": input.invocationId,
    },
  };
}
