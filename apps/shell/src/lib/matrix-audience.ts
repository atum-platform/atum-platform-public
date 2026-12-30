import {
  AudienceDigestSchema, AudienceEditSchema, AudienceProposalCardSchema, AudienceReplySchema,
  AudienceRequestCardSchema, canonicalAudienceDigestInput,
} from "@atum/protocol";
import { createHash } from "node:crypto";
import { uuid } from "./contract-shape";
import { CloudAuthorityError } from "./cloud-execution-authority";
import { cloudBody, cloudFailure, cloudReply } from "./matrix-cloud-domain";
import { MatrixAuthorityError, type DomainIdentity, type MasAuthority, type Rpc } from "./matrix-authority";
import { googleOwnerTurn } from "./google/owner-turn";

export type MatrixAudienceResource = { kind: "audience"; id: string } & (
  | { action: "settings" | "preview" | "proposals" | "requests" }
  | { action: "approve" | "decline" | "reply"; cardId: string }
);

export function matrixAudience(rpc: Rpc, mas: MasAuthority) {
  return async (owner: DomainIdentity, request: Request, resource: MatrixAudienceResource): Promise<Response> => {
    try {
      if (process.env.ATUM_AUDIENCE_SCOPES_ENABLED !== "true") throw new CloudAuthorityError(503);
      if (!uuid(resource.id) || new URL(request.url).search || ("cardId" in resource && !uuid(resource.cardId))) {
        throw new CloudAuthorityError(400, "invalid");
      }
      const binding = { p_owner: owner.principal, p_agent: resource.id };
      if (request.method === "GET") {
        switch (resource.action) {
          case "settings": return cloudReply(await rpc("audience_owner_view", binding));
          case "preview": return cloudReply(await rpc("audience_owner_preview", binding));
          case "proposals": {
            const cards = AudienceProposalCardSchema.array().parse(await rpc("audience_proposal_cards", binding));
            for (const card of cards) {
              const digest = createHash("sha256").update(canonicalAudienceDigestInput(card.display)).digest("hex");
              if (digest !== card.digest) throw new CloudAuthorityError(503);
            }
            return cloudReply({ proposals: cards });
          }
          case "requests": return cloudReply({
            requests: AudienceRequestCardSchema.array().parse(await rpc("audience_request_cards", binding)),
          });
        }
      }
      if (request.method !== "POST") throw new CloudAuthorityError(400, "invalid");
      const body = await cloudBody(request, 20_000);
      if (resource.action === "settings" || resource.action === "preview") {
        const edit = AudienceEditSchema.safeParse(body);
        if (!edit.success) throw new CloudAuthorityError(400, "invalid");
        return cloudReply(await rpc("audience_owner_edit", {
          ...binding, p_base: edit.data.base, p_operations: edit.data.operations, p_preview: resource.action === "preview",
        }));
      }
      if (resource.action === "reply" && "cardId" in resource) {
        const reply = AudienceReplySchema.safeParse(body);
        if (!reply.success) throw new CloudAuthorityError(400, "invalid");
        return cloudReply(await rpc("audience_request_reply", {
          ...binding, p_request: resource.cardId, p_digest: reply.data.digest, p_reply: reply.data.reply,
        }));
      }
      if ((resource.action === "approve" || resource.action === "decline") && "cardId" in resource) {
        const parsed = AudienceDigestSchema.safeParse(body.digest);
        if (!parsed.success || Object.keys(body).length !== 1) throw new CloudAuthorityError(400, "invalid");
        if (resource.action === "approve") {
          const cards = AudienceProposalCardSchema.array().parse(await rpc("audience_proposal_cards", binding));
          const card = cards.find(item => item.proposalId === resource.cardId && item.digest === parsed.data);
          if (!card || card.display.binding.owner !== owner.principal || card.display.binding.agent !== resource.id) {
            throw new CloudAuthorityError(409, "stale");
          }
          const { room, event, generation } = card.display.subject;
          const evidence = await googleOwnerTurn(mas, rpc, { owner: owner.principal, agent: resource.id,
            issuer: owner.issuer, masUser: owner.subject, ownerMasUser: owner.subject }, { room, event }, "none",
          { cardApproved: true }).catch(() => null);
          // Synapse checks the original event and membership again. The apply RPC
          // serializes the durable stop, generation, Google latch and revision checks.
          if (!evidence || evidence.generation !== generation) throw new CloudAuthorityError(409, "stale");
        }
        return cloudReply(await rpc("audience_proposal_decide", {
          ...binding, p_proposal: resource.cardId, p_digest: parsed.data, p_approve: resource.action === "approve",
        }));
      }
      throw new CloudAuthorityError(400, "invalid");
    } catch (error) {
      return cloudFailure(error instanceof CloudAuthorityError || error instanceof MatrixAuthorityError ? error : new CloudAuthorityError(503));
    }
  };
}
