import { AgentChatsRequestSchema } from "@atum/protocol";
import { activeCloudParticipants } from "./cloud-controller-definition.ts";
import { CloudAuthorityError } from "./cloud-execution-authority.ts";
import { MatrixAuthorityError, type MasAuthority, type Rpc } from "./matrix-authority.ts";
import { BoundaryError, checkRequest, failure, objectBody, reply,
  type ConnectionServices, type SupervisorAuthority } from "./connection-device-flow.ts";
import type { MatrixChatsDomain } from "./matrix-chats.ts";

interface HostChatsDeps {
  issuer: string;
  authenticateSupervisor: ConnectionServices["authenticateSupervisor"];
  rpc: Rpc;
  mas: Pick<MasAuthority, "userStatus">;
  chats: MatrixChatsDomain;
}
interface ChatsBinding extends SupervisorAuthority {
  issuer: string;
  masUser: string;
  ownerMasUser: string;
}
const identityFields = ["owner", "agent", "generation", "computer", "incarnation", "audience"] as const;
const id = (value: unknown): value is string => typeof value === "string" && value.length > 0 && value.length <= 512;
const record = (value: unknown): value is Record<string, unknown> => !!value && typeof value === "object" && !Array.isArray(value);
function sourceKind(value: unknown): "schedule" | "owner_turn" {
  if (record(value)) {
    if (value.kind === "schedule" && Object.keys(value).sort().join(",") === "job,kind,scheduledAt"
      && id(value.job) && Number.isSafeInteger(value.scheduledAt) && Number(value.scheduledAt) >= 0) return "schedule";
    if (value.kind === "owner_turn" && Object.keys(value).sort().join(",") === "event,kind,room"
      && id(value.room) && value.room.startsWith("!") && id(value.event) && value.event.startsWith("$")) return "owner_turn";
  }
  throw new BoundaryError(400);
}

/** Enrolled host attests G14's live operation; G12, not an owner event, authorizes the read.
 * Keep payload validation, Matrix reads, visibility and rate limits in the existing owner reader. */
export function hostChats(deps: HostChatsDeps) {
  return async (request: Request): Promise<Response> => {
    try {
      checkRequest(request);
      if (["origin", "cookie", "x-atum-principal", "x-atum-controller"].some(header => request.headers.has(header)))
        throw new BoundaryError(403);
      // Do not admit the supervisor's snapshot-only token-pull fallback on this route.
      const credential = request.headers.get("x-atum-runtime-credential");
      if (!credential || !/^[A-Za-z0-9_-]{1,8192}$/.test(credential)) throw new BoundaryError(401);
      if (request.headers.get("content-type")?.split(";", 1)[0]?.trim().toLowerCase() !== "application/json")
        throw new BoundaryError(400);
      const authority = await deps.authenticateSupervisor(request);
      const body = await objectBody(request);
      if (Object.keys(body).sort().join(",") !== "agent,effectId,generation,operationId,owner,payload,processCredentialId,source"
        || !id(body.operationId) || !id(body.effectId) || typeof body.processCredentialId !== "string"
        || !/^[a-f0-9]{64}$/.test(body.processCredentialId)) throw new BoundaryError(400);
      if (authority.audience !== "owner" || !Number.isSafeInteger(authority.generation) || authority.generation < 1
        || body.owner !== authority.owner || body.agent !== authority.agent || body.generation !== authority.generation)
        throw new BoundaryError(403);
      const source = sourceKind(body.source);
      const payload = AgentChatsRequestSchema.safeParse(body.payload);
      if (!payload.success) throw new BoundaryError(400);

      const readBinding = async (): Promise<ChatsBinding> => {
        const current = await deps.rpc("agent_runtime_chats_binding", { p_credential: credential, p_issuer: deps.issuer });
        if (!record(current)) throw new BoundaryError(503);
        if (identityFields.some(field => current[field] !== authority[field]) || current.issuer !== deps.issuer)
          throw new BoundaryError(403);
        if (![current.ownerMasUser, current.masUser].every(value => typeof value === "string" && /^[A-Za-z0-9]{1,64}$/.test(value)))
          throw new BoundaryError(503);
        return { ...current } as unknown as ChatsBinding;
      };
      const before = await readBinding();
      await activeCloudParticipants(deps.mas, deps.issuer, before);
      const answer = await deps.chats({ principal: before.owner, issuer: before.issuer, masUser: before.ownerMasUser },
        payload.data, { route: "cloud", agent: before.agent, source });
      // Reauthenticate the host enrollment too: same-epoch process replacement/revocation,
      // identity change or access loss during Matrix I/O must never release the old result.
      const host = await deps.authenticateSupervisor(request);
      if (identityFields.some(field => host[field] !== authority[field])) throw new BoundaryError(403);
      const after = await readBinding();
      if (after.ownerMasUser !== before.ownerMasUser || after.masUser !== before.masUser) throw new BoundaryError(403);
      await activeCloudParticipants(deps.mas, deps.issuer, after);
      const response = reply(answer.body, answer.status);
      if (answer.headers?.["Retry-After"]) response.headers.set("Retry-After", answer.headers["Retry-After"]);
      return response;
    } catch (error) {
      return failure(error instanceof MatrixAuthorityError || error instanceof CloudAuthorityError
        ? new BoundaryError(error.status) : error);
    }
  };
}
