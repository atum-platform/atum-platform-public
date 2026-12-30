import "server-only";

import { MatrixAuthorityError, unavailable, type DomainIdentity, type MasAuthority } from "./matrix-authority.ts";

const ROOM = /^![!-9;-~]+:[!-~]+$/u;
const USER = /^@[!-9;-~]+:[!-~]+$/u;
const object = (value: unknown): value is Record<string, unknown> =>
  value !== null && typeof value === "object" && !Array.isArray(value);

export interface SynapseRoomSnapshot { state: unknown }

/** Pure proof for the exact room shape accepted by canonical-room/1.1. */
export function verifiedAppBotRoom(
  snapshot: SynapseRoomSnapshot,
  roomId: string,
  ownerUserId: string,
  botUserId: string,
): boolean {
  if (!ROOM.test(roomId) || !USER.test(ownerUserId) || !USER.test(botUserId) || ownerUserId === botUserId
    || !object(snapshot.state) || !Array.isArray(snapshot.state.state)
    || snapshot.state.state.length > 128) return false;

  let createSeen = false;
  let encryptionSeen = false;
  let tombstoneSeen = false;
  let joinRule: string | null = null;
  const activeMembers = new Map<string, "join" | "invite">();
  for (const raw of snapshot.state.state) {
    if (!object(raw) || typeof raw.type !== "string" || typeof raw.state_key !== "string" || !object(raw.content)) return false;
    if (raw.type === "m.room.create" && raw.state_key === "") {
      if (createSeen || raw.sender !== ownerUserId
        || (raw.content.creator !== undefined && raw.content.creator !== ownerUserId)
        || (raw.content.type !== undefined && raw.content.type !== null)) return false;
      createSeen = true;
    } else if (raw.type === "m.room.encryption" && raw.state_key === "") {
      encryptionSeen = true;
    } else if (raw.type === "m.room.tombstone" && raw.state_key === "") {
      tombstoneSeen = true;
    } else if (raw.type === "m.room.join_rules" && raw.state_key === "") {
      if (joinRule !== null || !["invite", "knock"].includes(String(raw.content.join_rule))) return false;
      joinRule = String(raw.content.join_rule);
    } else if (raw.type === "m.room.member") {
      const membership = raw.content.membership;
      if (membership === "join" || membership === "invite") {
        if (!USER.test(raw.state_key) || activeMembers.has(raw.state_key)) return false;
        activeMembers.set(raw.state_key, membership);
      }
    }
  }
  if (!createSeen || encryptionSeen || tombstoneSeen || joinRule === null || activeMembers.size !== 2
    || activeMembers.get(ownerUserId) !== "join"
    || !["join", "invite"].includes(activeMembers.get(botUserId) ?? "")) return false;
  return true;
}

export function appBotRoomVerifier(mas: MasAuthority) {
  return async (owner: DomainIdentity, roomId: string, botUserId: string): Promise<boolean> => {
    if (!mas.userMatrixId || !mas.synapseRoomState) throw unavailable("not_configured");
    let ownerUserId: string;
    let state: unknown | null;
    try {
      ownerUserId = await mas.userMatrixId({ issuer: owner.issuer, masUser: owner.subject });
      state = await mas.synapseRoomState(roomId);
    } catch (error) {
      if (error instanceof MatrixAuthorityError) throw error;
      throw unavailable("mas_unavailable");
    }
    return state !== null && verifiedAppBotRoom({ state }, roomId, ownerUserId, botUserId);
  };
}
