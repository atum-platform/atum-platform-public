import "server-only";
import {
  protonPayOS,
  createProtonCheckout,
  reconcileProtonOrder,
  synchronizeClaimedProtonCheckout,
  type ProtonDatabase,
  type ProtonOrder,
  type ProtonPayOS,
} from "./proton-payos.ts";
import type { CompanyTopUpAdapter } from "./company-ai-funding.ts";
import {
  MatrixAuthorityError,
  type DomainIdentity,
  type Rpc,
} from "./matrix-authority.ts";
import { readBoundedText } from "./http-body.ts";

/** The authority seam is called only after MAS introspection and SQL principal resolution. */
export type MatrixProtonCheckoutResource = {
  kind: "proton-checkout";
  action: "catalog" | "create" | "order";
  id?: string;
};
export type MatrixProtonCheckoutDomain = (
  owner: DomainIdentity,
  request: Request,
  resource: MatrixProtonCheckoutResource,
) => Promise<unknown>;
export interface MatrixProtonCheckoutConfig {
  checkoutOrigin: string;
}

const UUID = /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/i;
const object = (value: unknown): value is Record<string, unknown> =>
  value !== null && typeof value === "object" && !Array.isArray(value);
const integer = (value: unknown): value is number =>
  typeof value === "number" && Number.isSafeInteger(value);

/** A return URL is server configuration, never a URL supplied by a mobile client. */
export function matrixProtonCheckoutConfig(
  env: Record<string, string | undefined>,
): MatrixProtonCheckoutConfig | null {
  const origin = env.ATUM_MATRIX_CHECKOUT_ORIGIN;
  if (!origin) return null;
  try {
    const url = new URL(origin);
    if (
      url.protocol !== "https:" ||
      url.origin !== origin ||
      url.username ||
      url.password ||
      url.search ||
      url.hash
    )
      throw new Error();
    return { checkoutOrigin: origin };
  } catch {
    throw new MatrixAuthorityError(503);
  }
}

async function boundedText(request: Request, maximum: number): Promise<string> {
  try {
    return await readBoundedText(request, maximum);
  } catch {
    throw new MatrixAuthorityError(400);
  }
}

const RPC_NAMES: Record<string, string> = {
  claim_proton_order_creation: "matrix_proton_topup_claim_creation",
  record_proton_creation_rejection:
    "matrix_proton_topup_record_creation_rejection",
  record_proton_payment_details: "matrix_proton_topup_record_payment_details",
  record_proton_payment: "matrix_proton_topup_record_payment",
};

function matrixArgs(
  name: string,
  args: Record<string, unknown>,
): Record<string, unknown> {
  if (name === "claim_proton_order_creation")
    return { p_order_id: args.target_order_id };
  if (name === "record_proton_creation_rejection")
    return { p_order_id: args.target_order_id, p_reason: args.target_reason };
  if (name === "record_proton_payment_details")
    return {
      p_order_id: args.target_order_id,
      p_order_code: args.target_order_code,
      p_amount_vnd: args.target_amount_vnd,
      p_qr_code: args.target_qr_code,
      p_bank_bin: args.target_bank_bin,
      p_account_number: args.target_account_number,
      p_account_name: args.target_account_name,
      p_description: args.target_description,
    };
  if (name === "record_proton_payment")
    return {
      p_order_code: args.target_order_code,
      p_provider_id: args.target_provider_id,
      p_amount_vnd: args.target_amount_vnd,
      p_status: args.target_status,
      p_checkout_url: args.target_checkout_url,
    };
  return args;
}

/** Adapts the proven SDK 2.0.5 PayOS flow without duplicating its signed-status rules. */
export function matrixProtonDatabase(rpc: Rpc): ProtonDatabase {
  return {
    async rpc(name, args) {
      try {
        return {
          data: await rpc(RPC_NAMES[name] ?? name, matrixArgs(name, args)),
          error: null,
        };
      } catch (error) {
        return {
          data: null,
          error: {
            message: error instanceof Error ? error.message : "rpc_failed",
          },
        };
      }
    },
  };
}

function companyProviderId(order: ProtonOrder): string | null {
  if (!order.checkout_url) return null;
  const matched = /^https:\/\/pay[.]payos[.]vn\/web\/([A-Za-z0-9_-]{1,128})$/u.exec(
    order.checkout_url,
  );
  return matched?.[1] ?? null;
}

/**
 * Thin company-payee adapter over the same reviewed PayOS create/reconcile
 * implementation used by personal Proton checkout. SQL has already granted
 * the company order's once-only claim before allowCreate is true; the adapter
 * never creates a second payment intent and never invents settlement evidence.
 */
export function matrixCompanyProtonCheckout(
  rpc: Rpc,
  payos: () => ProtonPayOS | null = protonPayOS,
): CompanyTopUpAdapter | null {
  const client = payos();
  if (!client) return null;
  const database = matrixProtonDatabase(rpc);
  return {
    async synchronize({ order, allowCreate }) {
      const protonOrder: ProtonOrder & {
        checkout_origin: string;
        creation_expires_at?: string;
      } = {
        id: order.orderId,
        package_id: "company-proton-pack",
        amount_vnd: order.amountVnd,
        paid_protons: 0,
        bonus_protons: 0,
        total_protons: 0,
        order_code: order.orderCode,
        status: order.state,
        checkout_url: order.checkoutUrl ?? null,
        created_at: "1970-01-01T00:00:00.000Z",
        paid_at: null,
        checkout_origin: order.checkoutOrigin,
        ...(order.creationExpiresAt === undefined
          ? {}
          : { creation_expires_at: order.creationExpiresAt }),
      };
      const synchronized = allowCreate
        ? await synchronizeClaimedProtonCheckout(database, client, protonOrder)
        : { kind: "order" as const, ...(await reconcileProtonOrder(database, client, protonOrder)) };
      if (synchronized.kind === "creation_rejected") return synchronized;
      if (synchronized.reconciliation_pending) return { kind: "unknown" };
      const providerId = companyProviderId(synchronized.order);
      if (!providerId || synchronized.order.status === "creating")
        return { kind: "unknown" };
      return {
        kind: "verified_payment",
        providerId,
        amountVnd: synchronized.order.amount_vnd,
        state: synchronized.order.status,
        ...(synchronized.order.checkout_url === null
          ? {}
          : { checkoutUrl: synchronized.order.checkout_url }),
      };
    },
  };
}

export interface MatrixProtonCatalogPack {
  id: string;
  amountVnd: number;
  paidMicroProtons: number;
  bonusMicroProtons: number;
  totalMicroProtons: number;
}
export interface MatrixProtonCatalog {
  packs: MatrixProtonCatalogPack[];
  checkoutOpen: boolean;
}

function catalog(value: unknown, enabled: boolean): MatrixProtonCatalog {
  if (
    !object(value) ||
    !Array.isArray(value.packs) ||
    typeof value.checkout_open !== "boolean"
  )
    throw new MatrixAuthorityError(503);
  const packs = value.packs.map((pack) => {
    if (
      !object(pack) ||
      typeof pack.id !== "string" ||
      !/^[a-z0-9][a-z0-9-]{0,63}$/.test(pack.id) ||
      !integer(pack.amount_vnd) ||
      pack.amount_vnd <= 0 ||
      !integer(pack.paid_micro_protons) ||
      pack.paid_micro_protons <= 0 ||
      !integer(pack.bonus_micro_protons) ||
      pack.bonus_micro_protons < 0 ||
      !integer(pack.total_micro_protons) ||
      pack.total_micro_protons !==
        pack.paid_micro_protons + pack.bonus_micro_protons
    )
      throw new MatrixAuthorityError(503);
    return {
      id: pack.id,
      amountVnd: pack.amount_vnd,
      paidMicroProtons: pack.paid_micro_protons,
      bonusMicroProtons: pack.bonus_micro_protons,
      totalMicroProtons: pack.total_micro_protons,
    };
  });
  return { packs, checkoutOpen: value.checkout_open && enabled };
}

function orderId(resource: MatrixProtonCheckoutResource): string {
  if (resource.action !== "order" || !resource.id || !UUID.test(resource.id))
    throw new MatrixAuthorityError(400);
  return resource.id;
}

function createInput(
  value: string,
  request: Request,
): { packId: string; idempotencyKey: string } {
  if (request.headers.get("content-type") !== "application/json")
    throw new MatrixAuthorityError(400);
  try {
    const body: unknown = JSON.parse(value);
    if (
      !object(body) ||
      Object.keys(body).length !== 2 ||
      typeof body.packId !== "string" ||
      !/^[a-z0-9][a-z0-9-]{0,63}$/.test(body.packId) ||
      typeof body.idempotencyKey !== "string" ||
      !UUID.test(body.idempotencyKey) ||
      request.headers.get("idempotency-key") !== body.idempotencyKey
    )
      throw new Error();
    return { packId: body.packId, idempotencyKey: body.idempotencyKey };
  } catch {
    throw new MatrixAuthorityError(400);
  }
}

/**
 * Returns the established ProtonOrder projection plus reconciliation_pending.
 * The caller intentionally never receives a credit acknowledgement: credits are
 * only recorded by the service-only RPC after the PayOS SDK verifies a status.
 */
export function matrixProtonCheckout(
  rpc: Rpc,
  config: () => MatrixProtonCheckoutConfig | null = () =>
    matrixProtonCheckoutConfig(process.env),
  payos: () => ProtonPayOS | null = protonPayOS,
): MatrixProtonCheckoutDomain {
  const database = matrixProtonDatabase(rpc);
  return async (owner, request, resource) => {
    if (new URL(request.url).search) throw new MatrixAuthorityError(400);
    if (resource.action === "catalog") {
      if (
        request.method !== "GET" ||
        resource.id !== undefined ||
        (await boundedText(request, 1)) !== ""
      )
        throw new MatrixAuthorityError(400);
      return catalog(
        await rpc("matrix_proton_topup_catalog", { p_owner: owner.principal }),
        Boolean(config() && payos()),
      );
    }
    if (resource.action === "create") {
      if (request.method !== "POST" || resource.id !== undefined)
        throw new MatrixAuthorityError(400);
      const input = createInput(await boundedText(request, 4096), request);
      const configured = config(),
        client = payos();
      // Do not persist an intent when this instance cannot actually create or reconcile it.
      if (!configured || !client) throw new MatrixAuthorityError(503);
      const order = (await rpc("matrix_proton_topup_create", {
        p_owner: owner.principal,
        p_pack_id: input.packId,
        p_idempotency_key: input.idempotencyKey,
        p_checkout_origin: configured.checkoutOrigin,
      })) as ProtonOrder;
      try {
        return await createProtonCheckout(database, client, order);
      } catch {
        throw new MatrixAuthorityError(503);
      }
    }
    const id = orderId(resource);
    if (request.method !== "GET" || (await boundedText(request, 1)) !== "")
      throw new MatrixAuthorityError(400);
    const order = (await rpc("matrix_proton_topup_order", {
      p_owner: owner.principal,
      p_order_id: id,
    })) as ProtonOrder;
    const client = payos();
    return client
      ? reconcileProtonOrder(database, client, order)
      : { order, reconciliation_pending: order.status !== "paid" };
  };
}
