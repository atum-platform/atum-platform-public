import "server-only";
import { createHash } from "node:crypto";
import { TurnRoomRequestSchema, specialistEventIsNegotiated } from "@atum/protocol";
import { MatrixAuthorityError, type MatrixAppProxies, type Rpc } from "./matrix-authority";
import { remoteTurn } from "./provider-turn";
import { getSpecialistServiceConfig } from "./specialists/server";

/** Delivery of one already-dispatched Matrix invocation, not a chat/job engine. */
export function matrixAppTurn(rpc: Rpc, resolve = getSpecialistServiceConfig): NonNullable<MatrixAppProxies["turn"]> {
  return async (owner, slug, approved, input, requestSignal) => {
    const config = await resolve(slug, undefined, approved.appVersionId);
    if (!config || config.kind !== "remote" || config.appId !== approved.appId || config.appVersionId !== approved.appVersionId
      || config.roomProfile !== "atum.turn-room/1") throw new MatrixAuthorityError(403);
    requestSignal.throwIfAborted();
    const started = performance.now();
    const grant = await rpc("matrix_app_provider_begin", { p_owner: owner.principal, p_app: approved.appId,
      p_version: approved.appVersionId, p_invocation: input.invocationId,
      // Match the shipped native app-text-v1 binding, including explicit mentions.
      // These Matrix IDs stay at the platform authority; never forward them.
      p_request_hash: createHash("sha256").update(JSON.stringify([
        "app-text-v1", input.text, [...new Set(input.mentionedUserIds)].sort(),
      ]), "utf8").digest("hex") });
    // All scope comes from SQL. Each invocation is stateless at the provider;
    // the opaque fence supplies its existing UUID fields, never a Matrix ID.
    const turn = TurnRoomRequestSchema.parse({ profile: "atum.turn-room/1", turn_id: input.invocationId,
      conversation_id: input.invocationId, subject: { subject_id: grant?.subjectId,
        installation_id: grant?.installationId, link_epoch: grant?.linkEpoch, locale: "vi", display_name: "Atum user" },
      invocation: { kind: "mention", text: input.text }, quote: null,
      context: { channel: "atum", client: "desktop", room: { policy: "addressed_only" }, capabilities: { version: 1, enabled: [] } },
    });
    // Use a DB-computed duration, not a comparison between two wall clocks.
    // Conservatively subtract the whole RPC interval so transit never renews it.
    const remaining = Number(grant?.validForMs) - Math.ceil(performance.now() - started);
    if (!Number.isSafeInteger(grant?.validForMs) || grant.validForMs > 120000 || remaining <= 0) throw new MatrixAuthorityError(503);
    const signal = AbortSignal.any([requestSignal, AbortSignal.timeout(remaining)]);
    signal.throwIfAborted();
    let complete: string | null = null;
    let streamed = "";
    for await (const event of remoteTurn(config, turn, true, { signal, maxBytes: 256 * 1024, requireEventStream: true })) {
      if (complete !== null || !specialistEventIsNegotiated(event, turn.context.capabilities)) throw new MatrixAuthorityError(503);
      if (event.event === "error") throw new MatrixAuthorityError(503);
      if (event.event === "delta") {
        streamed += event.data.text;
        if (streamed.length > 16000) throw new MatrixAuthorityError(503);
      }
      if (event.event === "message.complete") {
        if (!event.data.text.trim() || event.data.text.length > 16000
          || (streamed && streamed !== event.data.text)) throw new MatrixAuthorityError(503);
        complete = event.data.text;
      }
    }
    signal.throwIfAborted();
    if (complete === null) throw new MatrixAuthorityError(503);
    return { text: complete };
  };
}
