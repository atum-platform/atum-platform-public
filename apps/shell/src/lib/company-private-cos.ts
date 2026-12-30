import {
  CompanyPrivateCosAdminSpendSchema,
  CompanyPrivateCosBudgetRequestSchema,
  CompanyPrivateCosBudgetResponseSchema,
  CompanyPrivateCosEnsureRequestSchema,
  CompanyPrivateCosEnsureAcceptedSchema,
  CompanyPrivateCosEnsureResponseSchema,
  CompanyPrivateCosOwnerReceiptSchema,
  CompanyPrivateCosUnfundedStopReceiptSchema,
  CompanyPrivateCosStopRequestSchema,
  CompanyPrivateCosViewSchema,
} from "@atum/protocol/company-private-cos";
import { COMPANY_WORKSPACE_WIRE_HEADER } from "@atum/protocol/company-workspace";
import {
  CompanyAIHandlerError,
  companyAIBody,
  companyAIReply,
  type CompanyAIDomainIdentity,
  type CompanyAIRpc,
} from "./company-ai-identity.ts";

const UUID = /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/u;
const DATE = /^\d{4}-\d{2}-\d{2}$/u;
export const COMPANY_PRIVATE_COS_RETENTION_NOTICE =
  "Your private Chief of Staff is retired when you leave. After the 30-day retention period, its private home and memory are erased automatically, and backup copies are removed as they expire. We record completion only after we verify every copy is gone." as const;

type PrivateCosCode = "invalid" | "denied" | "not_found" | "conflict" | "update_required"
  | "unavailable" | "budget_exhausted";
type ObjectValue = Record<string, unknown>;
const object = (value: unknown): value is ObjectValue =>
  value !== null && typeof value === "object" && !Array.isArray(value);

function codeOf(error: unknown): PrivateCosCode {
  if (error instanceof CompanyAIHandlerError) {
    return error.code;
  }
  if (object(error)) {
    if (error.code === "PT409") return "conflict";
    if (error.status === 400) return "invalid";
    if (error.status === 403) return "denied";
    if (error.status === 404) return "not_found";
    if (error.status === 409) return "conflict";
    if (error.status === 402) return "budget_exhausted";
  }
  return "unavailable";
}

function failure(error: unknown): Response {
  const code = codeOf(error);
  const status = ({ invalid: 400, denied: 403, not_found: 404, conflict: 409,
    update_required: 426, unavailable: 503, budget_exhausted: 402 } as const)[code];
  const response = companyAIReply({ schemaVersion: 1, error: { code } }, status);
  response.headers.set("Vary", COMPANY_WORKSPACE_WIRE_HEADER);
  return response;
}

function wire(request: Request): "1" | "1.1" | "1.2" | "1.3" {
  const value = request.headers.get(COMPANY_WORKSPACE_WIRE_HEADER);
  if (value === null || value === "1") return "1";
  if (value === "1.1") return "1.1";
  if (value === "1.2") return "1.2";
  if (value === "1.3") return "1.3";
  throw new CompanyAIHandlerError(426, "update_required");
}

function reply(value: unknown, status = 200): Response {
  const response = companyAIReply(value, status);
  response.headers.set("Vary", COMPANY_WORKSPACE_WIRE_HEADER);
  return response;
}

export type CompanyPrivateCosNativeAction =
  | "private-cos-view"
  | "private-cos-ensure"
  | "private-cos-receipt"
  | "private-cos-stop"
  | "private-cos-budget"
  | "private-cos-spend";

export interface CompanyPrivateCosNativeResource {
  action: CompanyPrivateCosNativeAction;
  companyId: string;
  runId?: string;
}

export function companyPrivateCosNative(rpc: CompanyAIRpc, enabled: () => boolean) {
  return async (actor: CompanyAIDomainIdentity, request: Request,
    resource: CompanyPrivateCosNativeResource): Promise<Response> => {
    try {
      if (!enabled()) throw new CompanyAIHandlerError(503, "unavailable");
      if (!UUID.test(resource.companyId) || resource.runId !== undefined && !UUID.test(resource.runId)) {
        throw new CompanyAIHandlerError(400, "invalid");
      }
      const url = new URL(request.url);
      const requestedWire = wire(request);
      let raw: unknown;
      if (resource.action === "private-cos-view") {
        if (request.method !== "GET" || url.search || (await request.text()).length !== 0) {
          throw new CompanyAIHandlerError(400, "invalid");
        }
        raw = await rpc("company_private_cos_read", {
          p_actor: actor.principal, p_company: resource.companyId,
        });
        const parsedV1 = CompanyPrivateCosViewSchema.safeParse(raw);
        if (parsedV1.success) {
          if (parsedV1.data.pair.companyPrincipal !== resource.companyId
            || parsedV1.data.pair.memberPrincipal !== actor.principal) {
            throw new CompanyAIHandlerError(503, "unavailable");
          }
          return reply(parsedV1.data);
        }
        const parsedV11 = CompanyPrivateCosEnsureAcceptedSchema.safeParse(raw);
        if (requestedWire === "1" || !parsedV11.success
          || parsedV11.data.pair.companyPrincipal !== resource.companyId
          || parsedV11.data.pair.memberPrincipal !== actor.principal) {
          if (parsedV11.success) throw new CompanyAIHandlerError(426, "update_required");
          throw new CompanyAIHandlerError(503, "unavailable");
        }
        return reply(parsedV11.data);
      }
      if (resource.action === "private-cos-ensure") {
        if (request.method !== "POST" || url.search) throw new CompanyAIHandlerError(400, "invalid");
        const input = CompanyPrivateCosEnsureRequestSchema.safeParse(await companyAIBody(request));
        if (!input.success) throw new CompanyAIHandlerError(400, "invalid");
        raw = await rpc("company_private_cos_ensure", {
          p_actor: actor.principal, p_company: resource.companyId, p_input: input.data,
        });
        const parsed = CompanyPrivateCosEnsureAcceptedSchema.safeParse(raw);
        if (!parsed.success || parsed.data.pair.companyPrincipal !== resource.companyId
          || parsed.data.pair.memberPrincipal !== actor.principal) {
          throw new CompanyAIHandlerError(503, "unavailable");
        }
        if (requestedWire !== "1") return reply(parsed.data, 202);
        const v1 = CompanyPrivateCosEnsureResponseSchema.safeParse(await rpc("company_private_cos_read", {
          p_actor: actor.principal, p_company: resource.companyId,
        }));
        if (!v1.success) throw new CompanyAIHandlerError(426, "update_required");
        if (v1.data.pair.companyPrincipal !== resource.companyId
          || v1.data.pair.memberPrincipal !== actor.principal
          || v1.data.pair.membershipIncarnation !== parsed.data.pair.membershipIncarnation) {
          throw new CompanyAIHandlerError(503, "unavailable");
        }
        return reply(v1.data);
      }
      if (resource.action === "private-cos-receipt") {
        if (request.method !== "GET" || url.search || !resource.runId
          || (await request.text()).length !== 0) throw new CompanyAIHandlerError(400, "invalid");
        raw = await rpc("company_private_cos_receipt", {
          p_actor: actor.principal, p_company: resource.companyId, p_run: resource.runId,
        });
        const parsed = CompanyPrivateCosOwnerReceiptSchema.safeParse(raw);
        if (!parsed.success || parsed.data.runId !== resource.runId
          || parsed.data.pair.companyPrincipal !== resource.companyId
          || parsed.data.pair.memberPrincipal !== actor.principal) {
          throw new CompanyAIHandlerError(503, "unavailable");
        }
        return companyAIReply(parsed.data);
      }
      if (resource.action === "private-cos-stop") {
        if (request.method !== "POST" || url.search || !resource.runId) {
          throw new CompanyAIHandlerError(400, "invalid");
        }
        const input = CompanyPrivateCosStopRequestSchema.safeParse(await companyAIBody(request));
        if (!input.success) throw new CompanyAIHandlerError(400, "invalid");
        raw = await rpc("company_private_cos_stop", {
          p_actor: actor.principal, p_company: resource.companyId,
          p_run: resource.runId, p_input: input.data,
        });
        const funded = CompanyPrivateCosOwnerReceiptSchema.safeParse(raw);
        const unfunded = CompanyPrivateCosUnfundedStopReceiptSchema.safeParse(raw);
        const parsed = funded.success ? funded.data : unfunded.success ? unfunded.data : null;
        if (!parsed || parsed.runId !== resource.runId || parsed.state !== "stopped"
          || parsed.pair.memberPrincipal !== actor.principal) {
          throw new CompanyAIHandlerError(503, "unavailable");
        }
        return companyAIReply(parsed);
      }
      if (resource.action === "private-cos-budget") {
        if (request.method !== "POST" || url.search) throw new CompanyAIHandlerError(400, "invalid");
        const input = CompanyPrivateCosBudgetRequestSchema.safeParse(await companyAIBody(request));
        if (!input.success) throw new CompanyAIHandlerError(400, "invalid");
        raw = await rpc("company_private_cos_budget_configure", {
          p_actor: actor.principal, p_company: resource.companyId, p_input: input.data,
        });
        const parsed = CompanyPrivateCosBudgetResponseSchema.safeParse(raw);
        if (!parsed.success || parsed.data.companyPrincipal !== resource.companyId
          || parsed.data.memberPrincipal !== input.data.memberPrincipal) {
          throw new CompanyAIHandlerError(503, "unavailable");
        }
        return companyAIReply(parsed.data);
      }
      if (resource.action === "private-cos-spend") {
        if (request.method !== "GET" || [...url.searchParams.keys()].some(key => key !== "localDate")
          || url.searchParams.getAll("localDate").length !== 1 || (await request.text()).length !== 0) {
          throw new CompanyAIHandlerError(400, "invalid");
        }
        const localDate = url.searchParams.get("localDate") ?? "";
        if (!DATE.test(localDate)) throw new CompanyAIHandlerError(400, "invalid");
        raw = await rpc("company_private_cos_spend", {
          p_actor: actor.principal, p_company: resource.companyId, p_local_date: localDate,
        });
        const parsed = CompanyPrivateCosAdminSpendSchema.safeParse(raw);
        if (!parsed.success || parsed.data.companyPrincipal !== resource.companyId
          || parsed.data.localDate !== localDate) throw new CompanyAIHandlerError(503, "unavailable");
        return companyAIReply(parsed.data);
      }
      throw new CompanyAIHandlerError(400, "invalid");
    } catch (error) {
      return failure(error);
    }
  };
}
