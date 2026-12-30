import { z } from "zod";
import {
  CHAT_MEMORY_VERSION,
  ChatMemoryAdmissionDecisionSchema,
  ChatMemoryEffectKindSchema,
  ChatMemoryEffectOutcomeSchema,
  ChatMemoryRequestIdSchema,
  ChatMemoryRoomIdSchema,
  ChatMemoryRoomStateSchema,
  ChatMemorySafeIntSchema,
  type ChatMemoryAdmissionDecision,
} from "@atum/protocol";
import { parseChatMemoryListPayload } from "./chat-memory-shared.ts";
import { activeCloudParticipants } from "./cloud-controller-definition.ts";
import { BoundaryError, failure, reply, type SupervisorAuthority } from "./connection-device-flow.ts";
import {
  admitHostBackend,
  boundaryOf,
  hostIdentityFields,
  isRecord,
  reauthenticateHost,
  type HostBackendDeps,
} from "./host-backend.ts";
import { MatrixAuthorityError, type MasAuthority, type Rpc } from "./matrix-authority.ts";

export type HostChatMemoryAction =
  | "check"
  | "list"
  | "effect_open"
  | "effect_close"
  | "capability_observe";

export interface HostChatMemoryDeps extends HostBackendDeps {
  issuer: string;
  rpc: Rpc;
  mas: Pick<MasAuthority, "userStatus">;
}

interface HostChatsBinding extends SupervisorAuthority {
  issuer: string;
  masUser: string;
  ownerMasUser: string;
}

const HOST_CHAT_MEMORY_ENVELOPE_KEYS = [
  "agent",
  "generation",
  "operationId",
  "owner",
  "payload",
  "processCredentialId",
] as const;

const CheckPayloadSchema = z.strictObject({
  roomId: ChatMemoryRoomIdSchema,
  position: ChatMemorySafeIntSchema.nullable(),
  replyTargetPosition: ChatMemorySafeIntSchema.nullable().optional(),
});

const ListPayloadSchema = z.strictObject({});

const EffectOpenPayloadSchema = z.strictObject({
  roomId: ChatMemoryRoomIdSchema,
  position: ChatMemorySafeIntSchema.nullable(),
  kind: ChatMemoryEffectKindSchema,
});

const EffectClosePayloadSchema = z.strictObject({
  effectId: ChatMemoryRequestIdSchema,
  outcome: ChatMemoryEffectOutcomeSchema,
});

const CapabilityObservePayloadSchema = z.strictObject({
  roomId: ChatMemoryRoomIdSchema.optional(),
});

export function resolveHostChatMemoryAction(segments: readonly string[]): HostChatMemoryAction | null {
  if (segments.length === 1) {
    if (segments[0] === "check") return "check";
    if (segments[0] === "list") return "list";
    return null;
  }
  if (segments.length === 2) {
    if (segments[0] === "effect") {
      if (segments[1] === "open") return "effect_open";
      if (segments[1] === "close") return "effect_close";
      return null;
    }
    if (segments[0] === "capability" && segments[1] === "observe") {
      return "capability_observe";
    }
  }
  return null;
}

function evaluateReplyTargetDecision(
  roomState: "included" | "excluded" | "resuming",
  generation: number,
  resumePosition: number | null,
  replyTargetPosition: number | null,
): ChatMemoryAdmissionDecision {
  if (generation === 0) return "eligible";
  if (roomState === "excluded") return "excluded";
  if (roomState === "resuming") return "resuming";
  if (replyTargetPosition === null || resumePosition === null) return "unknown";
  return replyTargetPosition > resumePosition ? "eligible" : "stale";
}

function parseOpenEffectsList(raw: unknown): Array<Record<string, unknown>> | null {
  if (!isRecord(raw) || !Array.isArray(raw.effects)) return null;
  const out: Array<Record<string, unknown>> = [];
  for (const item of raw.effects) {
    if (!isRecord(item) || typeof item.effectId !== "string") return null;
    out.push(item);
  }
  return out;
}

/**
 * REQ-AGENT-INCOGNITO-01 Wave P2d — Host-to-Shell Chat-Memory Bridge
 * (`/api/matrix/v1/cloud/host/chat-memory/*`).
 *
 * Modelled on `host-chats.ts`: enrolled host supervisor authentication + live runtime
 * credential binding verified via `agent_runtime_chats_binding` and MAS participant status
 * both BEFORE and AFTER SQL I/O. Owner, agent, binding generation, computer, and incarnation
 * always come from the verified binding, never from request payload fields.
 *
 * Enforces §7.2, §7.3, §9.4, and §16 Binding Amendment #4 (serialized note-effect claim vs
 * cancel, owner-scoped close, verified completion/termination only — never timer-only closure).
 */
export function hostChatMemory(deps: HostChatMemoryDeps) {
  return async (request: Request, actionSegments: readonly string[]): Promise<Response> => {
    let openedEffectId: string | null = null;
    try {
      const action = resolveHostChatMemoryAction(actionSegments);
      if (!action) throw new BoundaryError(404);

      const { authority, credential, body } = await admitHostBackend(
        request,
        deps,
        HOST_CHAT_MEMORY_ENVELOPE_KEYS,
      );

      const readBinding = async (): Promise<HostChatsBinding> => {
        const current = await deps.rpc("agent_runtime_chats_binding", {
          p_credential: credential,
          p_issuer: deps.issuer,
        });
        if (!isRecord(current)) throw new BoundaryError(503);
        if (hostIdentityFields.some((field) => current[field] !== authority[field]) || current.issuer !== deps.issuer) {
          throw new BoundaryError(403);
        }
        if (
          ![current.ownerMasUser, current.masUser].every(
            (value) => typeof value === "string" && /^[A-Za-z0-9]{1,64}$/u.test(value),
          )
        ) {
          throw new BoundaryError(503);
        }
        return { ...current } as unknown as HostChatsBinding;
      };

      const before = await readBinding();
      await activeCloudParticipants(deps.mas, deps.issuer, before);

      // §9.4: Best-effort capability observation on live runtime bridge traffic for eligible
      // personal rooms; non-personal/ineligible denials never disrupt check/list/effect calls.
      const observeCapabilityBestEffort = async (): Promise<void> => {
        try {
          await deps.rpc("chat_memory_capability_observe", {
            p_owner: before.owner,
            p_agent: before.agent,
            p_room_id: null,
            p_binding_generation: before.generation,
            p_computer: before.computer,
            p_incarnation: before.incarnation,
          });
        } catch (error) {
          if (error instanceof MatrixAuthorityError && (error.status === 403 || error.status === 400)) {
            return;
          }
          // Transient DB errors are surfaced by the primary RPC call immediately below.
        }
      };

      let result: unknown;

      switch (action) {
        case "check": {
          const parsed = CheckPayloadSchema.safeParse(body.payload);
          if (!parsed.success) throw new BoundaryError(400);
          await observeCapabilityBestEffort();
          const raw = await deps.rpc("chat_memory_check", {
            p_owner: before.owner,
            p_room_id: parsed.data.roomId,
            p_position: parsed.data.position,
          });
          if (!isRecord(raw)) throw new BoundaryError(503);
          const decision = ChatMemoryAdmissionDecisionSchema.safeParse(raw.decision);
          const state = ChatMemoryRoomStateSchema.safeParse(raw.state);
          const generation = ChatMemorySafeIntSchema.safeParse(raw.generation);
          const resumePosition = raw.resumePosition === null || raw.resumePosition === undefined
            ? null
            : ChatMemorySafeIntSchema.safeParse(raw.resumePosition).success
              ? Number(raw.resumePosition)
              : undefined;
          if (!decision.success || !state.success || !generation.success || resumePosition === undefined) {
            throw new BoundaryError(503);
          }
          result = {
            decision: decision.data,
            state: state.data,
            generation: generation.data,
            resumePosition,
            ...(parsed.data.replyTargetPosition !== undefined
              ? {
                replyTargetDecision: evaluateReplyTargetDecision(
                  state.data,
                  generation.data,
                  resumePosition,
                  parsed.data.replyTargetPosition,
                ),
              }
              : {}),
          };
          break;
        }

        case "list": {
          const parsed = ListPayloadSchema.safeParse(body.payload);
          if (!parsed.success) throw new BoundaryError(400);
          await observeCapabilityBestEffort();
          const raw = await deps.rpc("chat_memory_list", { p_owner: before.owner });
          const list = parseChatMemoryListPayload(raw);
          if (!list) throw new BoundaryError(503);
          result = {
            v: CHAT_MEMORY_VERSION,
            revision: list.revision,
            rooms: list.collectorRooms.map((room) => ({
              roomId: room.roomId,
              state: room.state,
              generation: room.generation,
              resumePosition: room.resumePosition,
            })),
          };
          break;
        }

        case "effect_open": {
          const parsed = EffectOpenPayloadSchema.safeParse(body.payload);
          if (!parsed.success) throw new BoundaryError(400);
          await observeCapabilityBestEffort();
          const raw = await deps.rpc("chat_memory_effect_open", {
            p_owner: before.owner,
            p_room_id: parsed.data.roomId,
            p_position: parsed.data.position,
            p_kind: parsed.data.kind,
          });
          if (!isRecord(raw) || typeof raw.allowed !== "boolean") throw new BoundaryError(503);
          if (raw.allowed) {
            if (typeof raw.effectId !== "string" || !ChatMemoryRequestIdSchema.safeParse(raw.effectId).success) {
              throw new BoundaryError(503);
            }
            openedEffectId = raw.effectId;
          }
          result = raw;
          break;
        }

        case "effect_close": {
          const parsed = EffectClosePayloadSchema.safeParse(body.payload);
          if (!parsed.success) throw new BoundaryError(400);
          // Owner-scoping check: `chat_memory_effect_close(effect_id, outcome)` does not take
          // `p_owner`, so verify via `chat_memory_effect_list_open(before.owner)` that this
          // open/claimed effect belongs to the authenticated owner before closing it.
          const openEffects = parseOpenEffectsList(
            await deps.rpc("chat_memory_effect_list_open", {
              p_owner: before.owner,
              p_room_id: null,
            }),
          );
          if (!openEffects) throw new BoundaryError(503);
          const ownedEffect = openEffects.find((item) => item.effectId === parsed.data.effectId);
          if (!ownedEffect) {
            result = { closed: false, reason: "not_found" };
            break;
          }
          // §16 Binding Amendment #4 guards ahead of SQL as defense-in-depth.
          if (ownedEffect.kind !== "note" && parsed.data.outcome === "cancelled") {
            result = {
              closed: false,
              reason: "cannot_cancel_non_note",
              kind: ownedEffect.kind,
              state: ownedEffect.state,
            };
            break;
          }
          if (ownedEffect.state === "claimed" && parsed.data.outcome === "cancelled") {
            result = {
              closed: false,
              reason: "cannot_cancel_claimed",
              state: ownedEffect.state,
              claimedBy: ownedEffect.claimedBy ?? null,
            };
            break;
          }
          const raw = await deps.rpc("chat_memory_effect_close", {
            p_effect_id: parsed.data.effectId,
            p_outcome: parsed.data.outcome,
          });
          if (!isRecord(raw) || typeof raw.closed !== "boolean") throw new BoundaryError(503);
          result = raw;
          break;
        }

        case "capability_observe": {
          const parsed = CapabilityObservePayloadSchema.safeParse(body.payload);
          if (!parsed.success) throw new BoundaryError(400);
          const raw = await deps.rpc("chat_memory_capability_observe", {
            p_owner: before.owner,
            p_agent: before.agent,
            p_room_id: parsed.data.roomId ?? null,
            p_binding_generation: before.generation,
            p_computer: before.computer,
            p_incarnation: before.incarnation,
          });
          if (!isRecord(raw) || raw.outcome !== "ok" || raw.enforced !== true) {
            throw new BoundaryError(503);
          }
          result = raw;
          break;
        }
      }

      // Post-I/O fence: reauthenticate host enrollment, re-read binding, and confirm MAS status
      // so a revoked or rotated runtime never receives an effect or policy decision.
      try {
        await reauthenticateHost(request, deps, authority);
        const after = await readBinding();
        if (after.ownerMasUser !== before.ownerMasUser || after.masUser !== before.masUser) {
          throw new BoundaryError(403);
        }
        await activeCloudParticipants(deps.mas, deps.issuer, after);
      } catch (postError) {
        if (openedEffectId) {
          // Effect was just opened and never returned to the host; abort cleanly so the room
          // is not stranded in `applying` by a revoked host.
          await deps.rpc("chat_memory_effect_close", {
            p_effect_id: openedEffectId,
            p_outcome: "aborted",
          }).catch(() => {});
        }
        throw postError;
      }

      return reply(result, 200);
    } catch (error) {
      return failure(boundaryOf(error));
    }
  };
}
