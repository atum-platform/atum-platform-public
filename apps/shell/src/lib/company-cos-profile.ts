import {
  CompanyAIProfileViewSchema, CompanyPrivateCosProfileViewSchema,
  CompanyAIProfileWriteRequestSchema, CompanyPrivateCosProfileWriteRequestSchema,
} from "@atum/protocol/company-cos-profile";
import { CompanyAIHandlerError, companyAIBody, companyAIReply, companyAIFailure,
  type CompanyAIRpc, type CompanyAIDomainIdentity } from "./company-ai-identity.ts";

export function companyCosProfileNative(rpc: CompanyAIRpc, enabled: () => boolean) {
  return async (actor: CompanyAIDomainIdentity, request: Request, companyId: string,
    privateCos = false): Promise<Response> => {
    try {
      if (!enabled()) throw new CompanyAIHandlerError(503, "unavailable");
      if (!/^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/u.test(companyId)
        || new URL(request.url).search) throw new CompanyAIHandlerError(400, "invalid");
      const prefix = privateCos ? "company_private_cos" : "company_ai";
      let raw: unknown;
      if (request.method === "GET") {
        if ((await request.text()).length) throw new CompanyAIHandlerError(400, "invalid");
        raw = await rpc(`${prefix}_profile_read`, { p_actor: actor.principal, p_company: companyId });
      } else if (request.method === "POST") {
        const schema = privateCos ? CompanyPrivateCosProfileWriteRequestSchema : CompanyAIProfileWriteRequestSchema;
        const input = schema.safeParse(await companyAIBody(request, 100000));
        if (!input.success) throw new CompanyAIHandlerError(400, "invalid");
        raw = await rpc(`${prefix}_profile_write`, { p_actor: actor.principal,
          p_company: companyId, p_input: input.data });
      } else throw new CompanyAIHandlerError(400, "invalid");
      if (privateCos) {
        const parsed = CompanyPrivateCosProfileViewSchema.safeParse(raw);
        if (!parsed.success || parsed.data.pair.companyPrincipal !== companyId
          || parsed.data.pair.memberPrincipal !== actor.principal) throw new CompanyAIHandlerError(503, "unavailable");
        return companyAIReply(parsed.data);
      }
      const parsed = CompanyAIProfileViewSchema.safeParse(raw);
      if (!parsed.success || parsed.data.companyId !== companyId
        || parsed.data.agent.displayName !== parsed.data.displayName) throw new CompanyAIHandlerError(503, "unavailable");
      return companyAIReply(parsed.data);
    } catch (error) {
      const e = error as { code?: string; message?: string };
      if (e.code === "PT409") return companyAIFailure(new CompanyAIHandlerError(409, "conflict"));
      if (e.message === "matrix_denied") return companyAIFailure(new CompanyAIHandlerError(403, "denied"));
      if (e.message === "matrix_invalid") return companyAIFailure(new CompanyAIHandlerError(400, "invalid"));
      return companyAIFailure(error);
    }
  };
}
