import "server-only";
import {
  COMPANY_FUNDING_WIRE_HEADER,
  COMPANY_FUNDING_WIRE_VALUE,
  CompanyMemberFundRequestV21Schema,
  CompanyMemberFundV21Schema,
  CompanyProtonOrderCreateRequestV2Schema,
  CompanyProtonOrderV2Schema,
  CompanyProtonPackCatalogV2Schema,
  CompanyWalletV2Schema,
  type CompanyFundingNativeHandlers,
  type CompanyMemberFundRequestV21,
  type CompanyProtonOrderCreateRequestV2,
  type CompanyProtonOrderV2,
  type CompanyWalletV2,
} from "@atum/protocol";
import { MatrixAuthorityError, type Rpc } from "./matrix-authority.ts";
import { readBoundedEmpty, readBoundedJson } from "./http-body.ts";
import { NO_STORE_JSON_HEADERS, UUID_LOWER_RE, isPlainObject as object } from "./http-guards.ts";

const UUID = UUID_LOWER_RE;
const PROVIDER_ID = /^[A-Za-z0-9_-]{1,128}$/u;
const ORIGIN = /^https:\/\/[A-Za-z0-9.-]+(?::[0-9]+)?$/u;

const integer = (value: unknown): value is number =>
  typeof value === "number" && Number.isSafeInteger(value);

export interface CompanyTopUpAdapterOrder {
  orderId: string;
  orderCode: number;
  amountVnd: number;
  state: "creating" | "pending" | "paid" | "cancelled" | "expired";
  lifecycleState: "pending" | "paid" | "failed" | "refunded";
  checkoutOrigin: string;
  creationExpiresAt?: string;
  providerId?: string;
  checkoutUrl?: string;
}

export type CompanyTopUpAdapterResult =
  | { kind: "unknown" }
  | {
      kind: "creation_rejected";
      reason:
        | "provider_unauthorized"
        | "provider_forbidden"
        | "deadline_elapsed_before_post";
    }
  | {
      /** The adapter authenticates and verifies this provider state first. */
      kind: "verified_payment";
      providerId: string;
      amountVnd: number;
      state: "pending" | "paid" | "cancelled" | "expired";
      checkoutUrl?: string;
    };

/**
 * Provider-neutral checkout seam. The native handlers own no PayOS logic;
 * matrix-proton-checkout adapts the established signed personal checkout flow
 * to this interface while tests can provide a deterministic local double.
 */
export interface CompanyTopUpAdapter {
  synchronize(input: Readonly<{
    order: CompanyTopUpAdapterOrder;
    allowCreate: boolean;
  }>): Promise<CompanyTopUpAdapterResult>;
}

interface FundingEnvelope {
  order: CompanyProtonOrderV2;
  adapter: CompanyTopUpAdapterOrder;
  claimed?: boolean;
}

export interface CompanyAIFundingOptions {
  actorPrincipal: string;
  rpc: Rpc;
  checkoutOrigin: string | null;
  topUpAdapter?: CompanyTopUpAdapter | null;
}

export type CompanyAIFundingRouteResource =
  | { action: "wallet" | "packs"; companyId: string }
  | { action: "create-order" | "fund"; companyId: string }
  | { action: "order"; companyId: string; orderId: string };

const routeHeaders = { ...NO_STORE_JSON_HEADERS, Vary: COMPANY_FUNDING_WIRE_HEADER };

function canonicalUuid(value: string): string {
  if (!UUID.test(value)) throw new MatrixAuthorityError(400);
  return value;
}

function parse<T>(
  schema: {
    safeParse(value: unknown): { success: boolean; data?: T };
  },
  value: unknown,
): T {
  const result = schema.safeParse(value);
  if (!result.success) throw new MatrixAuthorityError(503);
  return result.data as T;
}

function adapterOrder(value: unknown): CompanyTopUpAdapterOrder {
  if (
    !object(value) ||
    typeof value.orderId !== "string" ||
    !UUID.test(value.orderId) ||
    !integer(value.orderCode) ||
    value.orderCode < 1 ||
    !integer(value.amountVnd) ||
    value.amountVnd < 1 ||
    !["creating", "pending", "paid", "cancelled", "expired"].includes(
      String(value.state),
    ) ||
    !["pending", "paid", "failed", "refunded"].includes(
      String(value.lifecycleState),
    ) ||
    typeof value.checkoutOrigin !== "string" ||
    !ORIGIN.test(value.checkoutOrigin) ||
    (value.creationExpiresAt !== undefined &&
      (typeof value.creationExpiresAt !== "string" ||
        !Number.isFinite(Date.parse(value.creationExpiresAt)))) ||
    (value.providerId !== undefined &&
      (typeof value.providerId !== "string" ||
        !PROVIDER_ID.test(value.providerId))) ||
    (value.checkoutUrl !== undefined &&
      typeof value.checkoutUrl !== "string")
  )
    throw new MatrixAuthorityError(503);
  return value as unknown as CompanyTopUpAdapterOrder;
}

function envelope(value: unknown): FundingEnvelope {
  if (!object(value) || !("order" in value) || !("adapter" in value))
    throw new MatrixAuthorityError(503);
  const order = parse(CompanyProtonOrderV2Schema, value.order);
  const internal = adapterOrder(value.adapter);
  if (order.orderId !== internal.orderId) throw new MatrixAuthorityError(503);
  if (value.claimed !== undefined && typeof value.claimed !== "boolean")
    throw new MatrixAuthorityError(503);
  return {
    order,
    adapter: internal,
    ...(value.claimed === undefined ? {} : { claimed: value.claimed }),
  };
}

function checkoutOrigin(value: string | null): string | null {
  if (value === null) return null;
  if (!ORIGIN.test(value)) throw new MatrixAuthorityError(503);
  const parsed = new URL(value);
  if (
    parsed.origin !== value ||
    parsed.username ||
    parsed.password ||
    parsed.search ||
    parsed.hash
  )
    throw new MatrixAuthorityError(503);
  return value;
}

function verifiedUpdate(
  result: CompanyTopUpAdapterResult,
  order: CompanyTopUpAdapterOrder,
  allowCreate: boolean,
): CompanyTopUpAdapterResult {
  if (result.kind === "unknown") return result;
  if (result.kind === "creation_rejected") {
    if (!allowCreate) throw new MatrixAuthorityError(503);
    return result;
  }
  if (
    !PROVIDER_ID.test(result.providerId) ||
    !integer(result.amountVnd) ||
    result.amountVnd !== order.amountVnd ||
    !["pending", "paid", "cancelled", "expired"].includes(result.state) ||
    (result.checkoutUrl !== undefined &&
      result.checkoutUrl !==
        `https://pay.payos.vn/web/${result.providerId}`)
  )
    throw new MatrixAuthorityError(503);
  return result;
}

async function emptyBody(request: Request): Promise<void> {
  try {
    await readBoundedEmpty(request);
  } catch {
    throw new MatrixAuthorityError(400);
  }
}

async function boundedJson(request: Request): Promise<unknown> {
  if (request.headers.get("content-type") !== "application/json")
    throw new MatrixAuthorityError(400);
  try {
    return await readBoundedJson(request, 4096);
  } catch {
    throw new MatrixAuthorityError(400);
  }
}

function routeFailure(error: unknown): Response {
  const status = error instanceof MatrixAuthorityError ? error.status : 503;
  const code = status === 403 ? "denied"
    : status === 409 ? (error instanceof MatrixAuthorityError && error.reason === "insufficient_protons"
      ? "insufficient_protons" : "conflict")
    : status === 503 ? "unavailable" : null;
  return new Response(
    JSON.stringify(code === null ? { error: `matrix_${status}` } : { schemaVersion: 2, error: { code } }),
    { status, headers: routeHeaders },
  );
}

/**
 * Frozen native HTTP boundary. Authentication and MAS principal resolution
 * happen before this function; SQL remains the role authority for every call.
 */
export async function companyAIFundingRoute(
  request: Request,
  resource: CompanyAIFundingRouteResource,
  handlers: () => CompanyFundingNativeHandlers,
): Promise<Response> {
  try {
    if (
      request.headers.get(COMPANY_FUNDING_WIRE_HEADER) !==
        COMPANY_FUNDING_WIRE_VALUE ||
      new URL(request.url).search
    )
      throw new MatrixAuthorityError(400);
    const funding = handlers();
    let result;
    if (resource.action === "wallet" || resource.action === "packs") {
      if (request.method !== "GET") throw new MatrixAuthorityError(400);
      await emptyBody(request);
      result = await funding[resource.action](resource.companyId);
    } else if (resource.action === "create-order") {
      if (request.method !== "POST") throw new MatrixAuthorityError(400);
      const input = await boundedJson(request);
      result = await funding.createOrder(
        resource.companyId,
        input as CompanyProtonOrderCreateRequestV2,
      );
    } else if (resource.action === "fund") {
      if (request.method !== "POST") throw new MatrixAuthorityError(400);
      const input = await boundedJson(request);
      result = await funding.fundFromMember(
        resource.companyId,
        input as CompanyMemberFundRequestV21,
      );
    } else if ("orderId" in resource) {
      if (request.method !== "GET") throw new MatrixAuthorityError(400);
      await emptyBody(request);
      result = await funding.order(resource.companyId, resource.orderId);
    } else {
      throw new MatrixAuthorityError(400);
    }
    return new Response(JSON.stringify(result), { status: 200, headers: routeHeaders });
  } catch (error) {
    return routeFailure(error);
  }
}

/**
 * Supplies the functions frozen by CompanyFundingNativeHandlers (/2 and 2.1). The MAS
 * actor is closed over by the route owner; no request body can nominate actor,
 * company payer, VND price, Proton buckets or provider URLs.
 */
export function companyAIFundingHandlers(
  options: CompanyAIFundingOptions,
): CompanyFundingNativeHandlers {
  const actor = canonicalUuid(options.actorPrincipal);
  const origin = checkoutOrigin(options.checkoutOrigin);
  const adapter = options.topUpAdapter ?? null;

  async function synchronize(
    initial: FundingEnvelope,
    allowCreate: boolean,
  ): Promise<CompanyProtonOrderV2> {
    if (!adapter || ["paid", "cancelled", "expired"].includes(initial.adapter.state))
      return initial.order;
    let raw: CompanyTopUpAdapterResult;
    try {
      raw = await adapter.synchronize({ order: initial.adapter, allowCreate });
    } catch {
      return initial.order;
    }
    const result = verifiedUpdate(raw, initial.adapter, allowCreate);
    if (result.kind === "unknown") return initial.order;
    if (result.kind === "creation_rejected") {
      return envelope(
        await options.rpc("company_proton_topup_record_creation_rejection", {
          p_order: initial.adapter.orderId,
          p_reason: result.reason,
        }),
      ).order;
    }
    return envelope(
      await options.rpc("company_proton_topup_record_payment", {
        p_order_code: initial.adapter.orderCode,
        p_provider_id: result.providerId,
        p_amount_vnd: result.amountVnd,
        p_status: result.state,
        p_checkout_url: result.checkoutUrl ?? null,
      }),
    ).order;
  }

  /** Checkout is open only when this Shell also has a provider wired. */
  function providerGated(value: CompanyWalletV2) {
    const providerReady = Boolean(origin && adapter);
    return CompanyWalletV2Schema.parse({
      ...value,
      checkoutOpen: value.checkoutOpen && providerReady,
      canTopUp: value.canTopUp && providerReady,
    });
  }

  async function wallet(companyId: string) {
    const company = canonicalUuid(companyId);
    return providerGated(parse(
      CompanyWalletV2Schema,
      await options.rpc("company_wallet_v2", {
        p_actor: actor,
        p_company: company,
      }),
    ));
  }

  /**
   * 2.1: SQL owns the whole decision (owner/admin authority, replay, the promo-then-paid
   * split, the ledger move). The body carries only requestId and whole Protons.
   */
  async function fundFromMember(companyId: string, input: CompanyMemberFundRequestV21) {
    const company = canonicalUuid(companyId);
    const request = CompanyMemberFundRequestV21Schema.safeParse(input);
    if (!request.success) throw new MatrixAuthorityError(400);
    const value = parse(
      CompanyMemberFundV21Schema,
      await options.rpc("company_wallet_fund_from_member", {
        p_actor: actor,
        p_company: company,
        p_input: request.data,
      }),
    );
    if (value.companyId !== company || value.requestId !== request.data.requestId
      || value.protons !== request.data.protons)
      throw new MatrixAuthorityError(503);
    return CompanyMemberFundV21Schema.parse({ ...value, wallet: providerGated(value.wallet) });
  }

  async function packs(companyId: string) {
    const company = canonicalUuid(companyId);
    return parse(
      CompanyProtonPackCatalogV2Schema,
      await options.rpc("company_proton_topup_catalog", {
        p_actor: actor,
        p_company: company,
      }),
    );
  }

  async function createOrder(
    companyId: string,
    input: CompanyProtonOrderCreateRequestV2,
  ) {
    const company = canonicalUuid(companyId);
    const request = CompanyProtonOrderCreateRequestV2Schema.safeParse(input);
    if (!request.success) throw new MatrixAuthorityError(400);
    const authorized = await options.rpc("company_proton_topup_owner_authorize", {
      p_actor: actor,
      p_company: company,
    });
    if (authorized !== true) throw new MatrixAuthorityError(503);
    if (!origin || !adapter) throw new MatrixAuthorityError(503);
    const created = envelope(
      await options.rpc("company_proton_topup_create", {
        p_actor: actor,
        p_company: company,
        p_input: request.data,
        p_checkout_origin: origin,
      }),
    );
    if (["paid", "cancelled", "expired"].includes(created.adapter.state))
      return created.order;
    const claimed = envelope(
      await options.rpc("company_proton_topup_claim_creation", {
        p_order: created.adapter.orderId,
      }),
    );
    return synchronize(claimed, claimed.claimed === true);
  }

  async function order(companyId: string, orderId: string) {
    const company = canonicalUuid(companyId);
    const id = canonicalUuid(orderId);
    const current = envelope(
      await options.rpc("company_proton_topup_order", {
        p_actor: actor,
        p_company: company,
        p_order: id,
      }),
    );
    return synchronize(current, false);
  }

  return { wallet, packs, createOrder, order, fundFromMember };
}
